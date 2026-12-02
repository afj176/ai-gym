using System.Data;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace AiGym;

// Training views share the same retained run and the existing checkpoint protocol.
public sealed partial class MainWindow
{
    Action<string>? useTrainingBundle;
    Action<Guid>? openTrainingRun;
    Action? refreshTrainingInputs;
    Func<IEnumerable<LocalModel>>? availableTrainingModels;
    Func<string>? trainingPythonPath;
    /// <summary>The base model folder chosen in Training lab, for counting tokens in Datasets.</summary>
    Func<string>? trainingBasePath;
    /// <summary>The Python chosen in Training lab, which may differ from the saved one.</summary>
    Func<string>? trainingPythonChoice;

    /// <summary>One retained run folder, summarised from its config.json and status.json.</summary>
    sealed record TrainingRunItem(Guid Id, string State, string Base, DateTime Modified)
    {
        public override string ToString() => $"{Id.ToString()[..8]} · {State}{(Base.Length > 0 ? " · " + Base : "")} · {Modified.ToLocalTime():g}";
    }

    static List<TrainingRunItem> TrainingRuns()
    {
        var folder = Path.Combine(Store.Root, "agent-labs", "training");
        var runs = new List<TrainingRunItem>();
        if (!Directory.Exists(folder)) return runs;
        foreach (var path in Directory.GetDirectories(folder))
        {
            if (!Guid.TryParse(Path.GetFileName(path), out var id)) continue;
            string basis = "";
            try
            {
                var config = Path.Combine(path, "config.json");
                if (File.Exists(config) && JsonSerializer.Deserialize<LocalTrainingSpec>(File.ReadAllText(config)) is { } spec) basis = Path.GetFileName(spec.Base.TrimEnd('\\', '/'));
            }
            catch { }
            runs.Add(new(id, TrainingRunState(path), basis, Directory.GetLastWriteTimeUtc(path)));
        }
        return runs.OrderByDescending(x => x.Modified).ToList();
    }

    FrameworkElement BuildGymTraining()
    {
        ModelLibrarySettings? settings = null;
        string? settingsError = null;
        try { settings = Store.Read<ModelLibrarySettings>("model-library.json"); }
        catch (Exception error) { settingsError = "Model settings could not be read: " + error.Message; }

        var (noticeView, notify) = GymNotice();
        if (settingsError != null) notify(settingsError, InfoBarSeverity.Warning);

        var stages = new ViewSwitcher { UseSegments = true };
        const int ConfigureView = 0, PreflightView = 1, RunView = 2, ResultsView = 3;
        void Go(int view) => stages.SelectedIndex = view;

        // Paths remain available for runtimes and files outside the library.
        var python = new TextBox { Header = "Existing Python · optional", Text = settings?.Python ?? "", PlaceholderText = "AI Gym can set up Python for you" };
        var basis = new TextBox { Header = "Local Transformers base model", PlaceholderText = "Folder containing config.json" };
        trainingBasePath = () => basis.Text.Trim();
        trainingPythonChoice = () => python.Text.Trim();
        var bundle = new TextBox { Header = "Reviewed training bundle", PlaceholderText = "Folder exported from Datasets" };
        FrameworkElement Browse(TextBox box, string name, bool folder, string extension = ".jsonl")
        {
            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            var pick = IconButton(folder ? "" : "", name, async (_, _) =>
            {
                try { await GymPick(box, folder, extension); }
                catch (Exception e) { notify(e.Message, InfoBarSeverity.Error); }
            });
            row.Children.Add(box);
            Grid.SetColumn(pick, 1);
            row.Children.Add(pick);
            return row;
        }
        var library = new ComboBox { Header = "Local Transformers base model", PlaceholderText = "Choose a model from Library",
            DisplayMemberPath = nameof(LocalModel.Name), HorizontalAlignment = HorizontalAlignment.Stretch };
        var bundleChoice = new ComboBox { Header = "Reviewed dataset bundle", PlaceholderText = "Choose a retained bundle",
            DisplayMemberPath = nameof(TrainingBundleChoice.Name), HorizontalAlignment = HorizontalAlignment.Stretch };
        library.SelectionChanged += (_, _) => { if (library.SelectedItem is LocalModel model) basis.Text = model.Path; };
        bundleChoice.SelectionChanged += (_, _) => { if (bundleChoice.SelectedItem is TrainingBundleChoice item) bundle.Text = item.Path; };

        void RefreshInputs()
        {
            try
            {
                if (string.IsNullOrWhiteSpace(python.Text) && trainingPythonPath?.Invoke() is { Length: > 0 } discoveredPython)
                    python.Text = discoveredPython;
                var models = availableTrainingModels?.Invoke().ToArray() ?? [];
                library.ItemsSource = models;
                library.SelectedItem = models.FirstOrDefault(x => string.Equals(x.Path, basis.Text, StringComparison.OrdinalIgnoreCase));
                var bundles = (Store.Read<List<TrainingBundleChoice>>("training-bundles.json") ?? [])
                    .Where(x => Directory.Exists(x.Path) && File.Exists(Path.Combine(x.Path, "manifest.json"))).ToList();
                bundleChoice.ItemsSource = bundles;
                bundleChoice.SelectedItem = bundles.FirstOrDefault(x => string.Equals(x.Path, bundle.Text, StringComparison.OrdinalIgnoreCase));
            }
            catch (Exception error) { notify(error.Message, InfoBarSeverity.Warning); }
        }

        var inputs = CardFrame(Stack(Heading("Run inputs", 20), bundleChoice,
            Toolbar(Button("Open Datasets", (_, _) => Navigate("Datasets")), Button("Refresh choices", (_, _) => RefreshInputs())),
            library, new Expander { Header = "Browse local paths", HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch, Content = Stack(
                    Browse(python, "Choose Python", false, ".exe"), Browse(basis, "Choose base model folder", true),
                    Browse(bundle, "Choose training bundle folder", true)) }));

        var preset = new ComboBox { Header = "Preset", ItemsSource = new[] { "Quick check · 20 steps", "Standard · 400 steps", "Custom settings" },
            SelectedIndex = 0, HorizontalAlignment = HorizontalAlignment.Stretch };
        var steps = new NumberBox { Header = "Optimizer steps", Value = 20, Minimum = 1, Maximum = 100000, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact };
        var context = new NumberBox { Header = "Sequence length", Value = 512, Minimum = 16, Maximum = 4096, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact };
        var rank = new NumberBox { Header = "LoRA rank", Value = 8, Minimum = 1, Maximum = 64, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact };
        var trainingGpus = GraphicsAdapters.Detect().Where(gpu => ManagedPythonRuntime.Backend(gpu) != null).ToArray();
        var device = new ComboBox { Header = "Compute", ItemsSource = new[] { "GPU · Automatic", "CPU" }
            .Concat(trainingGpus.Length > 1 ? trainingGpus.Select(gpu => gpu.Name) : []).ToArray(),
            SelectedIndex = trainingGpus.Length == 0 ? 1 : 0, HorizontalAlignment = HorizontalAlignment.Stretch };
        GraphicsAdapter? TrainingGpu() => trainingGpus.ElementAtOrDefault(device.SelectedIndex >= 2 ? device.SelectedIndex - 2 : 0);
        var prepare = Button("Check setup", (_, _) => { }, true);
        var recipe = Muted("", 12);
        var advanced = new Expander { Header = "Advanced settings", HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch, Content = Stack(steps, context, rank) };
        bool applyingPreset = false;
        void ShowRecipe() => recipe.Text = $"{steps.Value:N0} optimizer steps · {context.Value:N0} tokens · rank {rank.Value:N0}";
        preset.SelectionChanged += (_, _) =>
        {
            if (preset.SelectedIndex == 2) { if (!applyingPreset) advanced.IsExpanded = true; return; }
            applyingPreset = true;
            steps.Value = preset.SelectedIndex == 1 ? 400 : 20;
            context.Value = preset.SelectedIndex == 1 ? 1024 : 512;
            rank.Value = 8;
            applyingPreset = false;
            ShowRecipe();
        };
        foreach (var field in new[] { steps, context, rank })
            field.ValueChanged += (_, _) => { if (!applyingPreset) preset.SelectedIndex = 2; ShowRecipe(); };
        ShowRecipe();
        var parameters = CardFrame(Stack(Heading("Training recipe", 20), preset,
            Muted("Use Quick check to try the training path with a short run. Use Standard for a longer experiment."),
            device, advanced, recipe));

        // Step 3 · run and inspect.
        Guid? selected = null;
        Guid? prepared = null;
        bool checking = false, stopping = false;
        int draftRevision = 0;
        var checks = new StackPanel { Spacing = 8 };
        var checkProgress = Muted("", 13);
        var cancelCheck = Button("Cancel setup", (_, _) => gymOperation?.Cancel());
        cancelCheck.Visibility = Visibility.Collapsed;
        var plan = Muted("Choose inputs to check your run.", 14);
        var startPrepared = Button("Start training", (_, _) => { }, true);
        var recheck = Button("Recheck", (_, _) => { });
        var historyOpen = Button("Open run", (_, _) => Go(RunView), true);
        var resultSummary = Label("Choose a completed run to see its adapter and measurements.");
        var resultFolder = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var resultCompare = Button("Compare on held-out prompts", (_, _) => { }, true);
        var heldTile = StatTile("Latest held-out loss");
        var checkpointTile = StatTile("Latest checkpoint");
        Guid? running = null;
        bool updating = false;
        DateTimeOffset lastLiveRefresh = DateTimeOffset.MinValue;

        var history = new ComboBox { Header = "Retained training run", HorizontalAlignment = HorizontalAlignment.Stretch, PlaceholderText = "Choose a run" };
        var statePill = new ContentControl { VerticalAlignment = VerticalAlignment.Center };
        var liveLine = Label("", 13);
        liveLine.VerticalAlignment = VerticalAlignment.Center;
        var progress = BrandControl(new ProgressBar { Minimum = 0, Maximum = 1, Value = 0, Visibility = Visibility.Collapsed });
        AutomationProperties.SetName(progress, "Training progress");
        var start = Button("Train / resume", (_, _) => { }, true);
        var serve = Button("Serve adapter", (_, _) => { });
        var stop = Button("Stop at checkpoint", (_, _) => { });
        ToolTipService.SetToolTip(stop, "Asks the runtime to stop at the next optimizer boundary. Committed checkpoints are kept.");
        var cancelServe = Button("Cancel serving", (_, _) => gymOperation?.Cancel());
        ToolTipService.SetToolTip(cancelServe, "Stops starting the adapter. Its process is ended; the trained adapter stays in the run folder.");
        cancelServe.Visibility = Visibility.Collapsed;
        bool serving = false;
        var actionReason = Muted("", 12);
        var stepReadout = Muted("", 13);
        stepReadout.VerticalAlignment = VerticalAlignment.Center;
        var lossTile = StatTile("Latest training loss");
        var elapsedTile = StatTile("Elapsed");
        var tiles = FlowGrid(130, lossTile.View, heldTile.View, checkpointTile.View);
        var configLine = Muted("", 12);
        var chart = new ChartView(new ChartDefinition(Guid.NewGuid(), Kind: "Line", X: "step", Values: ["training loss", "held-out loss"], Aggregate: "Raw", Axis: "Numeric", Title: "Loss per optimizer step", Palette: "Gym"))
        {
            Telemetry = true, Compact = true, Height = 265, WindowHandle = WinRT.Interop.WindowNative.GetWindowHandle(this)
        };
        var chartFrame = Surface(Stack(chart, tiles), "GymSurfaceBrush", 11, 15);
        var chartArt = ScopePose("01-peek-over", 135);
        chartArt.HorizontalAlignment = HorizontalAlignment.Right;
        chartArt.VerticalAlignment = VerticalAlignment.Top;
        chartArt.Margin = new Thickness(0, -61, 16, 0);
        var chartCard = new Grid { Children = { chartFrame, chartArt } };
        var chartEmpty = Muted("No optimizer steps recorded for this run yet. The loss chart appears after the first step.", 13);
        var checkpoints = new StackPanel { Spacing = 6 };
        var folderHost = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var raw = MonoBlock("", 320);
        var rawExpander = new Expander { Header = "Raw evidence (JSON)", Content = raw, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var activityCard = CardFrame(Stack(Heading("Run activity", 18), checkpoints));
        var detailsCard = CardFrame(Stack(Heading("Run details", 18), configLine, liveLine,
            new Expander { Header = "Evidence and elapsed time", Content = Stack(elapsedTile.View, folderHost, rawExpander),
                HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch }));
        var runName = Heading("Training run", 20);
        var evidence = TwoPane(Stack(chartCard, chartEmpty), Stack(activityCard, detailsCard), 5, 3, 770);
        evidence.Margin = new Thickness(0, 45, 0, 0);

        var empty = EmptyState("11-tune-dial", "No training runs yet", "Fill in the inputs, then choose Check setup. A prepared run can be started, stopped at a checkpoint and resumed later.");
        var actions = new ScrollViewer
        {
            Content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { start, serve, stop, cancelServe } },
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        var actionRow = new Grid { ColumnSpacing = 12 };
        actionRow.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
        actionRow.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var stateArt = ScopePose("13-checkpoint", 84);
        stateArt.VerticalAlignment = VerticalAlignment.Center;
        var runTitle = Row(stateArt, Stack(runName, Row(statePill, stepReadout)));
        actionRow.Children.Add(runTitle);
        Grid.SetColumn(actions, 1);
        actions.VerticalAlignment = VerticalAlignment.Center;
        actionRow.Children.Add(actions);
        var runHeader = CardFrame(Stack(actionRow, progress, actionReason));
        // While a run's evidence is read from disk, a skeleton in its shape stands in (state, figures, chart).
        var evidenceLoading = new StackPanel { Spacing = 14, Visibility = Visibility.Collapsed, Children = { Fluent.Skeleton(.3, .7), FlowGrid(190, Enumerable.Range(0, 4).Select(_ => (FrameworkElement)Surface(Fluent.SkeletonValue(), "GymSurfaceAltBrush", 12, 14, border: false)).ToArray()), Surface(Fluent.Skeleton(.35, .95, .9, .8, .95, .7), "GymSurfaceBrush", 12, 16) } };
        var runCard = Stack(runHeader, evidence, evidenceLoading, empty.View);
        var resultArt = ScopePose("19-finish", 184);
        var resultBanner = new Grid();
        resultArt.HorizontalAlignment = HorizontalAlignment.Right;
        resultArt.VerticalAlignment = VerticalAlignment.Center;
        var cancelResultServe = Button("Cancel serving", (_, _) => gymOperation?.Cancel());
        cancelResultServe.Visibility = Visibility.Collapsed;
        var resultCopy = Stack(Heading("Adapter results", 22), resultSummary,
            Toolbar(resultCompare, cancelResultServe, Button("View run", (_, _) => Go(RunView))));
        resultCopy.Margin = new Thickness(0, 0, 130, 0);
        resultBanner.Children.Add(resultCopy);
        resultBanner.Children.Add(resultArt);
        var resultCard = Stack(Surface(resultBanner, "GymTintBrush", 12, 16), CardFrame(resultFolder));
        var checkArt = ScopePose("25-check-gpu-fit", 117);
        checkArt.HorizontalAlignment = HorizontalAlignment.Right;
        checkArt.VerticalAlignment = VerticalAlignment.Top;
        checkArt.Margin = new Thickness(0, -6, 0, 0);
        var checkCopy = Stack(Heading("Readiness checks", 20), checks);
        checkCopy.Margin = new Thickness(0, 0, 124, 0);
        var checkList = new Grid { MinHeight = 78, Children = { checkCopy, checkArt } };
        var preflight = TwoPane(CardFrame(Stack(checkList, checkProgress,
            Toolbar(Button("Edit inputs", (_, _) => Go(ConfigureView)), recheck, startPrepared, cancelCheck))),
            CardFrame(Stack(Heading("Run plan", 20), plan, Muted("The base weights stay intact. Checkpoints and evidence are saved locally."))), 5, 3, 770);

        static string StatePose(string state) => state switch
        {
            "Ready" => "10-ready-set", "Interrupted" => "14-pause", "Resuming" => "15-resume",
            "Training" => "12-monitor-loss", "Starting" => "22-brace-card-side", "Completed" => "19-finish", "Error" => "05-hang-below",
            _ => "13-checkpoint"
        };
        string RunFolder(Guid id) => LocalTraining.DirectoryFor(Store.Root, id);

        void UpdateActions()
        {
            bool busy = gymOperation != null;
            bool hasRun = selected != null;
            runHeader.Visibility = hasRun ? Visibility.Visible : Visibility.Collapsed;
            bool servable = hasRun && File.Exists(Path.Combine(RunFolder(selected!.Value), "adapter-manifest.json"));
            var folder = hasRun ? RunFolder(selected!.Value) : null;
            var state = folder == null ? "" : TrainingRunState(folder);
            bool resumable = folder != null && File.Exists(Path.Combine(folder, "python.json")) &&
                (state is "Ready" or "Interrupted" or "Training" or "Starting" or "Resuming" or "Error");
            prepare.IsEnabled = recheck.IsEnabled = !busy;
            cancelCheck.Visibility = busy && checking ? Visibility.Visible : Visibility.Collapsed;
            startPrepared.IsEnabled = prepared != null && prepared == selected && state == "Ready" && !busy;
            start.IsEnabled = resumable && !busy;
            start.Visibility = running != null || state == "Completed" ? Visibility.Collapsed : Visibility.Visible;
            start.Content = state == "Ready" ? "Start training" : "Resume training";
            historyOpen.IsEnabled = hasRun && !busy;
            resultCompare.IsEnabled = servable && !busy;
            resultArt.Visibility = servable ? Visibility.Visible : Visibility.Collapsed;
            serve.IsEnabled = servable && !busy;
            stop.IsEnabled = busy && running != null && !checking && !stopping;
            stop.Content = stopping ? "Saving checkpoint…" : "Stop at checkpoint";
            stop.Visibility = running != null && !checking ? Visibility.Visible : Visibility.Collapsed;
            cancelServe.Visibility = cancelResultServe.Visibility = serving ? Visibility.Visible : Visibility.Collapsed;
            resultCompare.Content = serving ? "Starting adapter…" : "Compare on held-out prompts";
            history.IsEnabled = !busy;
            actionReason.Text = busy ? (running != null ? "A run is active. Stop at checkpoint keeps committed work." : serving ? "Starting the adapter. Cancel serving stops it." : "Another lab operation is active.")
                : !hasRun ? "Prepare or choose a retained run to enable training."
                : !servable ? "Serve adapter becomes available once this run has written its adapter."
                : "";
            actionReason.Visibility = actionReason.Text.Length > 0 && running == null ? Visibility.Visible : Visibility.Collapsed;
        }
        gymBusyListeners.Add(UpdateActions);
        stop.Click += (_, _) =>
        {
            if (running == null || checking || stopping) return;
            stopping = true;
            UpdateActions();
            gymOperation?.Cancel();
        };

        // Renders the evidence object the engine already produces; nothing here is derived beyond formatting.
        void ShowEvidence(Guid id, JsonElement e)
        {
            var status = e.GetProperty("Status");
            string state = status.TryGetProperty("state", out var s) ? s.GetString() ?? "Unknown" : "Unknown";
            statePill.Content = Pill(state == "Interrupted" ? "Paused" : state, StateTone(state));
            PlayMascot(stateArt, StatePose(state));
            if (running != id)
            {
                liveLine.Text = status.TryGetProperty("error", out var error) && error.ValueKind == JsonValueKind.String ? error.GetString()!
                    : status.TryGetProperty("detail", out var detail) && detail.ValueKind == JsonValueKind.String ? detail.GetString()! : "";
            }

            int? total = null;
            string config = "";
            runName.Text = "Training run " + id.ToString()[..8];
            try
            {
                var path = Path.Combine(RunFolder(id), "config.json");
                if (File.Exists(path) && JsonSerializer.Deserialize<LocalTrainingSpec>(File.ReadAllText(path)) is { } spec)
                {
                    total = spec.Steps;
                    runName.Text = ModelLibraryCard.FriendlyName(Path.GetFileName(spec.Base.TrimEnd('\\', '/')));
                    config = $"Base {Path.GetFileName(spec.Base.TrimEnd('\\', '/'))} · bundle {Path.GetFileName(spec.Bundle.TrimEnd('\\', '/'))} · {spec.Steps:N0} steps · sequence {spec.SequenceLength} · rank {spec.Rank} · learning rate {spec.LearningRate} · {spec.Device} · seed {spec.Seed}";
                }
            }
            catch { }
            configLine.Text = config;
            configLine.Visibility = config.Length == 0 ? Visibility.Collapsed : Visibility.Visible;

            var metrics = e.GetProperty("Metrics").EnumerateArray().ToArray();
            var validations = e.GetProperty("ValidationMetrics").EnumerateArray().ToDictionary(x => x.GetProperty("step").GetInt32(), x => x.GetProperty("loss").GetDouble());
            int? step = status.TryGetProperty("step", out var st) && st.ValueKind == JsonValueKind.Number ? st.GetInt32() : metrics.Length > 0 ? metrics[^1].GetProperty("step").GetInt32() : null;
            stepReadout.Text = step == null ? "" : total == null ? $"Step {step:N0}" : $"{step:N0} / {total:N0} optimizer steps";
            var heldLatest = validations.OrderBy(x => x.Key).LastOrDefault();
            heldTile.Set(validations.Count > 0 ? heldLatest.Value.ToString("0.0000") : "—",
                validations.Count > 0 ? $"at step {heldLatest.Key:N0}" : "");
            var points = e.GetProperty("Checkpoints").EnumerateArray()
                .Where(x => x.GetProperty("Step").ValueKind == JsonValueKind.Number)
                .Select(x => x.GetProperty("Step").GetInt32()).ToHashSet();
            checkpointTile.Set(points.Count > 0 ? points.Max().ToString("N0") : "—", points.Count > 0 ? "committed" : "");
            chart.TrainingStepLimit = total;
            chart.CheckpointSteps = points;
            lossTile.Set(metrics.Length > 0 ? metrics[^1].GetProperty("loss").GetDouble().ToString("0.0000") : "—", metrics.Length > 0 ? $"at step {metrics[^1].GetProperty("step").GetInt32():N0}" : "");
            double? elapsed = status.TryGetProperty("elapsedSeconds", out var el) && el.ValueKind == JsonValueKind.Number ? el.GetDouble() : metrics.Length > 0 ? metrics[^1].GetProperty("elapsedSeconds").GetDouble() : null;
            elapsedTile.Set(elapsed == null ? "—" : Duration(elapsed.Value), "");

            if (running != id)
            {
                bool measurable = step != null && total is > 0 && state is "Training" or "Interrupted" or "Completed";
                progress.IsIndeterminate = false;
                progress.Visibility = measurable ? Visibility.Visible : Visibility.Collapsed;
                if (measurable) { progress.Maximum = total!.Value; progress.Value = Math.Min(step!.Value, total.Value); }
            }

            // Loss chart: one row per retained optimizer step; held-out loss only where it was measured.
            var table = new DataTable();
            table.Columns.Add("step", typeof(int));
            table.Columns.Add("training loss", typeof(double));
            table.Columns.Add("held-out loss", typeof(double));
            foreach (var m in metrics)
            {
                int at = m.GetProperty("step").GetInt32();
                table.Rows.Add(at, m.GetProperty("loss").GetDouble(), validations.TryGetValue(at, out var held) ? held : DBNull.Value);
            }
            chartCard.Visibility = metrics.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            chartEmpty.Visibility = metrics.Length > 0 ? Visibility.Collapsed : Visibility.Visible;
            chart.CaptionOverride = $"{metrics.Length:N0} optimizer observations · {validations.Count:N0} held-out measurements";
            ToolTipService.SetToolTip(chart, e.GetProperty("MetricsWindow").GetString());
            chart.Bind(table, false, table.Rows.Count);

            checkpoints.Children.Clear();
            foreach (var c in e.GetProperty("Checkpoints").EnumerateArray())
            {
                bool hasStep = c.GetProperty("Step").ValueKind == JsonValueKind.Number;
                string at = hasStep ? $"Checkpoint saved · step {c.GetProperty("Step").GetInt32():N0}" : "Checkpoint details unavailable";
                var name = Label(at, 13);
                name.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
                var savedAt = c.GetProperty("SavedAt").GetDateTime().ToLocalTime();
                var item = Surface(Stack(name, Muted($"Saved {savedAt:g}", 12)), "GymSurfaceAltBrush", 8, 9, border: false);
                ToolTipService.SetToolTip(item, $"{c.GetProperty("Directory").GetString()} · {c.GetProperty("State").GetString()}");
                checkpoints.Children.Add(item);
            }
            if (checkpoints.Children.Count == 0) checkpoints.Children.Add(Muted("No committed checkpoint observed yet.", 13));

            string evidenceFolder = e.GetProperty("Folder").GetString() ?? "";
            folderHost.Content = ValueRow("Evidence folder", evidenceFolder, folder: true);
            resultFolder.Content = ValueRow("Run artifacts", evidenceFolder, folder: true);
            resultSummary.Text = state == "Completed"
                ? $"{step:N0} optimizer steps completed. " +
                    (metrics.Length == 0 ? "" : $"Training loss {metrics[^1].GetProperty("loss").GetDouble():0.0000}. ") +
                    (validations.Count == 0 ? "" : $"Held-out loss {heldLatest.Value:0.0000} at step {heldLatest.Key:N0}.")
                : "Results appear when the adapter finishes training.";
            SetMono(raw, JsonSerializer.Serialize(e, new JsonSerializerOptions { WriteIndented = true }));
        }

        Guid? shownRun = null;
        async Task ShowRun(Guid? id)
        {
            // The previous run's evidence never shows under a new selection: a skeleton holds its place until the read
            // lands. Re-reading the run already on screen (after an operation) keeps it in place.
            bool same = id != null && id == shownRun && evidence.Visibility == Visibility.Visible;
            if (!same)
            {
                evidence.Visibility = Visibility.Collapsed;
                resultSummary.Text = id == null ? "Choose a completed run to see its adapter and measurements." : "Reading run results…";
                resultFolder.Content = null;
            }
            evidenceLoading.Visibility = id == null || same ? Visibility.Collapsed : Visibility.Visible;
            empty.View.Visibility = id == null ? Visibility.Visible : Visibility.Collapsed;
            if (id == null) shownRun = null;
            UpdateActions();
            if (id is not { } run) return;
            try
            {
                var element = await Task.Run(() => JsonSerializer.SerializeToElement(LocalTraining.Evidence(Store.Root, run)));
                if (selected == run)
                {
                    ShowEvidence(run, element); shownRun = run;
                    if (evidence.Visibility != Visibility.Visible) { evidence.Visibility = Visibility.Visible; Fluent.Appear(evidence, 6); }
                }
            }
            catch (Exception e) { notify(e.Message, InfoBarSeverity.Error); }
            finally { if (selected == run) evidenceLoading.Visibility = Visibility.Collapsed; }
            UpdateActions();
        }

        void Refresh()
        {
            updating = true;
            try
            {
                var runs = TrainingRuns();
                history.ItemsSource = runs;
                history.SelectedItem = runs.FirstOrDefault(x => x.Id == selected);
                history.Visibility = runs.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
                empty.Title.Text = runs.Count == 0 ? "No training runs yet" : "Choose a run";
                empty.Body.Text = runs.Count == 0
                    ? "Fill in the inputs, then choose Check setup. A prepared run can be started, stopped at a checkpoint and resumed later."
                    : "Select a retained run above to see its state, loss and checkpoints, or prepare a new one.";
            }
            finally { updating = false; }
        }

        history.SelectionChanged += async (_, _) =>
        {
            if (updating) return;
            selected = (history.SelectedItem as TrainingRunItem)?.Id;
            await ShowRun(selected);
        };

        // Live progress from the engine. Evidence (chart, checkpoints) is re-read at most every 1.5 s.
        void Report(string text, int? done, int? total) => DispatcherQueue.TryEnqueue(async () =>
        {
            if (checking) checkProgress.Text = text;
            liveLine.Text = text + (total.HasValue ? $" · {done}/{total}" : "");
            status.Text = "Training lab · " + liveLine.Text;
            progress.Visibility = Visibility.Visible;
            progress.IsIndeterminate = !total.HasValue;
            if (total.HasValue) { progress.Maximum = total.Value; progress.Value = Math.Min(done ?? 0, total.Value); }
            if (running is { } id && selected == id && DateTimeOffset.UtcNow - lastLiveRefresh > TimeSpan.FromSeconds(1.5))
            {
                lastLiveRefresh = DateTimeOffset.UtcNow;
                try
                {
                    var element = await Task.Run(() => JsonSerializer.SerializeToElement(LocalTraining.Evidence(Store.Root, id)));
                    if (selected == id) ShowEvidence(id, element);
                }
                catch { /* The next status change retries; the final read after the run reports errors. */ }
            }
        });

        string script = Path.Combine(AppContext.BaseDirectory, "model-runtime", "Train-LocalAdapter.py");

        void InvalidatePlan()
        {
            draftRevision++;
            prepared = null;
            if (!checking) UpdateActions();
        }
        foreach (var box in new[] { python, basis, bundle }) box.TextChanged += (_, _) => InvalidatePlan();
        foreach (var field in new[] { steps, context, rank }) field.ValueChanged += (_, _) => InvalidatePlan();
        device.SelectionChanged += (_, _) => InvalidatePlan();

        async void CheckSetup(object sender, RoutedEventArgs args)
        {
            if (gymOperation != null) return;
            Go(PreflightView);
            prepared = null;
            bool baseReady = Path.IsPathFullyQualified(basis.Text) && File.Exists(Path.Combine(basis.Text, "config.json"));
            bool bundleReady = File.Exists(Path.Combine(bundle.Text, "manifest.json"));
            checks.Children.Clear();
            var pythonCheck = Label("Checking Python and the selected compute device");
            checks.Children.Add(pythonCheck);
            checks.Children.Add(Label(baseReady ? "Transformers model selected" : "Choose a local Transformers model with config.json."));
            checks.Children.Add(Label(bundleReady ? "Training bundle selected" : "Choose an exported training bundle."));
            plan.Text = recipe.Text + " · " + device.SelectedItem;
            checkProgress.Text = "";
            PlayMascot(checkArt, "25-check-gpu-fit");
            if (!baseReady || !bundleReady)
            {
                checkProgress.Text = "Edit the inputs and recheck.";
                UpdateActions();
                return;
            }
            checking = true;
            int checkedRevision = draftRevision;
            checkProgress.Text = "Checking packages, model and bundle integrity…";
            Guid id = Guid.NewGuid();
            bool ready = false;
            await GymRun(notify, async ct =>
            {
                var folder = RunFolder(id);
                var draft = new LocalTrainingSpec(basis.Text, bundle.Text, folder, GymInteger(steps, "Optimizer steps"), GymInteger(context, "Sequence length"), GymInteger(rank, "LoRA rank"));
                LocalTraining.Validate(draft);
                bool gpuWanted = device.SelectedIndex != 1;
                var gpu = gpuWanted ? TrainingGpu() : null;
                bool soleDevice = gpu != null && trainingGpus.Count(candidate => ManagedPythonRuntime.Backend(candidate) ==
                    ManagedPythonRuntime.Backend(gpu)) == 1;
                var compute = await PreparePythonCompute(gpuWanted, gpu, soleDevice, python.Text,
                    training: true, packed: false, message =>
                    {
                        // Scope fits the runtime while the managed Python environment is prepared or installed.
                        if (message.Contains("Preparing", StringComparison.Ordinal) || message.Contains("Install", StringComparison.OrdinalIgnoreCase))
                            DispatcherQueue.TryEnqueue(() => PlayMascot(checkArt, "26-install-runtime", animate: true));
                        Report(message, null, null);
                    }, ct);
                var spec = draft with { Device = compute.Device, DeviceName = compute.Gpu ? compute.DeviceName : null };
                pythonCheck.Text = "Verified Python runtime · " + compute.DeviceName;
                PlayMascot(checkArt, "25-check-gpu-fit");
                plan.Text = $"{draft.Steps:N0} optimizer steps · {draft.SequenceLength:N0} tokens · rank {draft.Rank} · {compute.DeviceName}";
                running = id;
                UpdateActions();
                try
                {
                    await LocalTraining.Run(compute.Python, script, spec, true, Report, ct);
                    GymFiles.Atomic(Path.Combine(folder, "python.json"), compute.Python);
                    ready = true;
                }
                finally { running = null; }
            });
            checking = false;
            prepared = ready && checkedRevision == draftRevision ? id : null;
            checkProgress.Text = prepared != null ? "Preflight passed. No optimizer steps have run." :
                ready ? "The inputs changed during preflight. Recheck the current draft." : "Preflight did not pass. Review the reported issue.";
            // Keep the run's evidence available when the engine created a folder.
            if (Directory.Exists(RunFolder(id))) selected = id;
            Refresh();
            await ShowRun(selected);
            if (ready) notify("", InfoBarSeverity.Success);
        }
        prepare.Click += CheckSetup;
        recheck.Click += CheckSetup;

        async void StartRun(object sender, RoutedEventArgs args)
        {
            Go(RunView);
            if (selected is not { } id) { notify("Prepare or choose a retained run first.", InfoBarSeverity.Warning); return; }
            bool completed = false;
            await GymRun(notify, async ct =>
            {
                var folder = RunFolder(id);
                var spec = JsonSerializer.Deserialize<LocalTrainingSpec>(File.ReadAllText(Path.Combine(folder, "config.json")))!;
                if (Path.GetFullPath(spec.Output) != Path.GetFullPath(folder)) throw new InvalidDataException("Training output identity changed.");
                var runtime = JsonSerializer.Deserialize<string>(File.ReadAllText(Path.Combine(folder, "python.json")))!;
                running = id;
                UpdateActions();
                try
                {
                    await LocalTraining.Run(runtime, script, spec, false, Report, ct);
                    completed = true;
                }
                finally { running = null; stopping = false; }
            });
            Refresh();
            await ShowRun(selected);
            // Stop at checkpoint ends the run as a cancellation; say that it paused and can resume, not just "Cancelled".
            if (!completed && TrainingRunState(RunFolder(id)) == "Interrupted")
                notify("Training stopped at a checkpoint. Committed checkpoints are kept; choose Resume training to continue from the latest one.", InfoBarSeverity.Informational);
            if (completed)
            {
                notify("", InfoBarSeverity.Success);
                Go(ResultsView);
                Fluent.Appear(resultArt, 5);
            }
        }
        start.Click += StartRun;
        startPrepared.Click += StartRun;

        async Task Serve(bool compareAfter)
        {
            if (selected is not { } id) { notify("Choose a completed training run.", InfoBarSeverity.Warning); return; }
            if (aiOperation != null || gymOperation != null) { notify("Finish the active operation first.", InfoBarSeverity.Warning); return; }
            var spec = JsonSerializer.Deserialize<LocalTrainingSpec>(File.ReadAllText(Path.Combine(RunFolder(id), "config.json")));
            Guid? servedProfile = modelServing.Running.FirstOrDefault(x => x.Owner.IsRunning &&
                string.Equals(x.Model.AdapterPath, Path.Combine(RunFolder(id), "adapter"), StringComparison.OrdinalIgnoreCase))?.Profile.Id;
            serving = true;
            if (servedProfile == null) await GymRun(notify, async ct =>
            {
                // Device and loaded context come from the run itself, not from the settings for a new run.
                var served = await LocalTraining.StartAdapter(Store.Root, id, modelServing, Report, ct);
                var profiles = Store.Read<List<AiEndpointProfile>>("ai-connections.json") ?? [];
                profiles.RemoveAll(x => x.Id == served.Profile.Id);
                profiles.Add(served.Profile);
                Store.Write("ai-connections.json", profiles);
                servedProfile = served.Profile.Id;
                refreshAiConnectionList?.Invoke();
                if (!compareAfter)
                    ReportAdapterReadiness(served.Profile);
            });
            serving = false;
            UpdateActions();
            progress.IsIndeterminate = false;
            progress.Visibility = Visibility.Collapsed;
            await ShowRun(selected);
            if (compareAfter && servedProfile is Guid profile)
            {
                var current = (Store.Read<List<AiEndpointProfile>>("ai-connections.json") ?? []).FirstOrDefault(x => x.Id == profile);
                if (current == null || !ReportAdapterReadiness(current)) return;
                OpenModelInCompare(profile);
                if (spec?.Bundle != null && ReadTrainingBundleId(spec.Bundle) is Guid dataset)
                    selectCompareDataset?.Invoke(dataset);
            }
        }
        bool ReportAdapterReadiness(AiEndpointProfile profile)
        {
            var chat = profile.Checks.LastOrDefault(x => x.Capability == AiCapability.Chat);
            if (chat?.State == "Passed")
            {
                notify("Adapter connected. Stop it from Models & connections when you are finished.", InfoBarSeverity.Success);
                return true;
            }
            notify($"The adapter is serving, but its chat check did not pass. {chat?.Detail} Check the connection in Models & connections.", InfoBarSeverity.Warning);
            return false;
        }

        async void ServeFrom(bool compareAfter)
        {
            try { await Serve(compareAfter); }
            catch (Exception error) { notify(error.Message, InfoBarSeverity.Error); }
        }
        serve.Click += (_, _) => ServeFrom(false);
        resultCompare.Click += (_, _) => ServeFrom(true);
        useTrainingBundle = path => { bundle.Text = path; RefreshInputs(); Go(ConfigureView); };
        refreshTrainingInputs = RefreshInputs;
        openTrainingRun = id =>
        {
            if (gymOperation != null && id != selected) return;
            selected = id;
            Refresh();
            Go(RunView);
            _ = ShowRun(id);
        };

        _ = ShowRun(null);
        try
        {
            Refresh();
            // Start on the most recently touched run; the selection handler loads its evidence.
            if (history.Items.Count > 0) history.SelectedIndex = 0;
        }
        catch (Exception e) { notify(e.Message, InfoBarSeverity.Error); }

        var configure = Stack(TwoPane(inputs, parameters, 5, 3, 770), Toolbar(prepare));
        var historyCard = CardFrame(Stack(Heading("Local runs", 20), history, historyOpen));
        foreach (var (label, view) in new (string, FrameworkElement)[]
        {
            ("Configure", configure), ("Preflight", preflight), ("Run", runCard), ("Results", resultCard), ("History", historyCard)
        })
            stages.Items.Add(new ViewOption { Header = label, Content = VerticalScroll(view) });

        if (selected != null) Go(RunView);
        var newRun = Button("New run", (_, _) => { InvalidatePlan(); RefreshInputs(); Go(ConfigureView); });
        return PageLayout("Training lab", "Prepare, run and evaluate local LoRA adapters.",
            Vertical(noticeView, stages), newRun);
    }

    sealed record TrainingBundleChoice(string Name, string Path);

    static Guid? ReadTrainingBundleId(string bundle)
    {
        try
        {
            using var manifest = JsonDocument.Parse(File.ReadAllText(Path.Combine(bundle, "manifest.json")));
            return manifest.RootElement.TryGetProperty("Id", out var id) && id.TryGetGuid(out var value) ? value : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
        {
            return null;
        }
    }
}
