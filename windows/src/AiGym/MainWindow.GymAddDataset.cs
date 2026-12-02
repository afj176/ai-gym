using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Rectangle = Microsoft.UI.Xaml.Shapes.Rectangle;
using Microsoft.Windows.Storage.Pickers;

namespace AiGym;

// Add a dataset from your own files: choose files, map their rows to conversations, then check and save.
// The work is done by DatasetSources; this file is only the screens. The result is an ordinary saved dataset.
public sealed partial class MainWindow
{
    Func<AutopilotShow, Task>? autopilotShow;
    void AutopilotShowLater(AutopilotShow shown) => DispatcherQueue.TryEnqueue(async () => { if (autopilotShow != null) await autopilotShow(shown); });

    sealed class SourceItem
    {
        public required SourceTable Table;
        public SourceColumn[] Columns = [];
        public SourceMapping Map = new();
        public string Why = "";
        public bool Sure;
        public bool Header = true;
        public SourceConversion? Conversion;
        public string? Error;
    }

    static string FileSize(long bytes) => bytes >= 1 << 20 ? $"{bytes / 1048576d:0.#} MB" : bytes >= 1024 ? $"{bytes / 1024d:0.#} KB" : $"{bytes:N0} bytes";
    static string ShapeTitle(string id) => SourceShapes.All.First(s => s.Id == id).Title;

    /// <summary>Builds the Add dataset view. <paramref name="saved"/> runs after a dataset is saved, <paramref name="closed"/> when the view is left.</summary>
    (FrameworkElement View, Func<IReadOnlyList<string>, Task> Open, Func<AutopilotShow, Task> Autopilot) BuildAddDataset(Action<string, InfoBarSeverity> notify, Action<GymDataset> saved, Action closed)
    {
        var items = new List<SourceItem>();
        SourceItem? current = null;
        CheckReport? report = null;
        int position = 0, convertRun = 0, checkRun = 0, keep = DatasetSources.DefaultKeep;
        bool loading = false, building = false;
        // Reading and converting a large file takes a while, so newer choices cancel older work, and a visit that ended is not added to.
        CancellationTokenSource? rereading = null, converting = null;
        int visit = 0;

        // A choice shown as a card: a title with one line under it.
        ToggleButton Tile(string title, string hint)
        {
            var heading = new TextBlock { Text = title, FontSize = 14, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap };
            var detail = new TextBlock { Text = hint, FontSize = 12, Opacity = 0.78, TextWrapping = TextWrapping.Wrap };
            var tile = new ToggleButton
            {
                Content = new StackPanel { Spacing = 2, Children = { heading, detail } },
                HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Stretch, Padding = new Thickness(14, 10, 14, 10),
            };
            AutomationProperties.SetName(tile, title + ", " + hint);
            return tile;
        }

        // A sideways-scrolling preview would otherwise swallow the mouse wheel; pass it on to the page.
        void ForwardWheel(UIElement inner) => inner.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler((sender, e) =>
        {
            var at = VisualTreeHelper.GetParent((DependencyObject)sender);
            while (at != null && at is not ScrollViewer) at = VisualTreeHelper.GetParent(at);
            if (at is not ScrollViewer page) return;
            page.ChangeView(null, page.VerticalOffset - e.GetCurrentPoint(page).Properties.MouseWheelDelta, null, true);
            e.Handled = true;
        }), true);

        // ---- Files
        var files = BrandControl(new ListView { SelectionMode = ListViewSelectionMode.Single, MaxHeight = 220 });
        AutomationProperties.SetName(files, "Files in this dataset");
        var addFiles = Button("Add files", (_, _) => { });
        var removeFile = Button("Remove file", (_, _) => { });
        var chooseFiles = Button("Choose files", (_, _) => { }, true);
        var privacy = Muted("Files are read on this computer. Nothing is uploaded.", 12);
        var dropTitle = Heading("Drop files here", 18);
        dropTitle.HorizontalAlignment = HorizontalAlignment.Center;
        var dropHint = Muted("JSONL · JSON · CSV · TSV · Parquet. Several files can be combined into one dataset.", 13);
        dropHint.HorizontalAlignment = HorizontalAlignment.Center;
        dropHint.TextAlignment = TextAlignment.Center;
        chooseFiles.HorizontalAlignment = HorizontalAlignment.Center;
        var dropZone = new Grid
        {
            MinHeight = 180,
            Children =
            {
                Xaml<Rectangle>($"<Rectangle {XamlNs} RadiusX='14' RadiusY='14' StrokeThickness='2' StrokeDashArray='4 3' Stroke='{{ThemeResource GymAccentBrush}}' Fill='{{ThemeResource GymTintBrush}}' Opacity='0.55'/>"),
                new StackPanel { Spacing = 10, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(20), Children = { dropTitle, dropHint, chooseFiles } },
            },
        };
        FrameworkElement Known(string title, string example)
        {
            var heading = Label(title, 13);
            heading.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
            var sample = Muted(example, 11.5);
            sample.FontFamily = new FontFamily("Cascadia Mono, Consolas");
            return Surface(new StackPanel { Spacing = 4, Children = { heading, sample } }, "GymSurfaceAltBrush", 12, 12);
        }
        var knownShapes = new StackPanel
        {
            Spacing = 8,
            Children =
            {
                Label("Shapes AI Gym recognises", 14), Muted("Detected from the columns or keys. Anything else is mapped by hand.", 12),
                FlowGrid(250, Known("Messages", "{\"messages\":[{\"role\":\"user\",…},{\"role\":\"assistant\",…}]}"), Known("ShareGPT", "{\"conversations\":[{\"from\":\"human\",…},{\"from\":\"gpt\",…}]}"),
                    Known("Alpaca", "{\"instruction\":…,\"input\":…,\"output\":…}"), Known("Prompt and response columns", "question, answer · prompt, completion"),
                    Known("One row per turn", "ticket_id, sent_at, speaker, text"), Known("Threads by parent ID", "message_id, parent_id, role, text")),
            },
        };
        var fileButtons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { addFiles, removeFile } };
        var filesCard = StepCard("Step 1", "Your files", "Add several files to combine them into one dataset; each is mapped on its own.",
            dropZone, files, fileButtons, privacy, knownShapes);

        // ---- Preview of the selected file
        var why = Label("", 13.5);
        var delimiter = new ComboBox { Header = "Delimiter", ItemsSource = new[] { "Comma", "Tab", "Semicolon", "Pipe" }, MinWidth = 130 };
        var header = BrandControl(new CheckBox { Content = "First row is the header", IsChecked = true, VerticalAlignment = VerticalAlignment.Bottom });
        var csvOptions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 14, Children = { delimiter, header } };
        var previewHost = new ScrollViewer { HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollMode = ScrollMode.Disabled };
        ForwardWheel(previewHost);
        var previewNote = Muted("", 12);
        var issues = Muted("", 12);
        var previewTitle = Heading("", 18);
        var previewCard = Surface(new StackPanel { Spacing = 12, Children = { previewTitle, Surface(why, "GymTintBrush", 12, 12, border: false), csvOptions, previewHost, previewNote, issues } });

        // ---- Mapping
        var shapeTiles = SourceShapes.All.Select(s => Tile(s.Title, s.Hint)).ToArray();
        var shape = new StackPanel { Spacing = 6, Children = { Label("Shape of the data", 13.5), FlowGrid(200, shapeTiles) } };
        var columnsHost = new StackPanel { Spacing = 10 };
        var rolesHost = new StackPanel { Spacing = 6 };
        var entity = new ComboBox { Header = "Entity · decides the train / held-out split", MinWidth = 320 };
        var entityNote = Muted("", 12);
        var system = new TextBox { Header = "System prompt · optional", PlaceholderText = "Added to conversations that have no system message", AcceptsReturn = false };
        var join = BrandControl(new CheckBox { Content = "Join back-to-back turns from the same speaker into one message" });
        var trim = BrandControl(new CheckBox { Content = "Drop turns after the last assistant reply, so every conversation ends on the assistant" });
        var split = BrandControl(new CheckBox { Content = "Split conversations longer than 64 messages after an assistant reply" });
        var rulesHost = new StackPanel { Spacing = 10 };
        var mapCard = StepCard("Step 2", "Turn rows into conversations", "AI Gym fills this in from the columns it recognises. Change anything that is wrong.",
            shape, columnsHost, rolesHost, new StackPanel { Spacing = 4, Children = { entity, entityNote } }, system, new StackPanel { Spacing = 4, Children = { join, trim, split } }, rulesHost);

        // ---- Result of the mapping
        var resultTitle = Heading("", 18);
        var removedHost = new StackPanel { Spacing = 2 };
        var previous = IconButton("", "Previous conversation", (_, _) => { });
        var next = IconButton("", "Next conversation", (_, _) => { });
        var counter = Label("", 13);
        counter.VerticalAlignment = VerticalAlignment.Center;
        var exampleEntity = Muted("", 12);
        exampleEntity.VerticalAlignment = VerticalAlignment.Center;
        var bubbles = new StackPanel { Spacing = 10 };
        var resultCard = Surface(new StackPanel
        {
            Spacing = 12,
            Children = { resultTitle, removedHost, new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { previous, counter, next, exampleEntity } },
                new ScrollViewer { Content = bubbles, MaxHeight = 560, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Padding = new Thickness(0, 0, 14, 0) } }
        });

        var toCheck = Button("Check and save", (_, _) => { }, true);
        var cancel = Button("Cancel", (_, _) => { });
        var mapReason = Muted("", 12);
        mapReason.VerticalAlignment = VerticalAlignment.Center;
        resultCard.VerticalAlignment = VerticalAlignment.Top;
        var mapStage = new StackPanel { Spacing = 16, Children = { filesCard, previewCard, TwoPane(mapCard, resultCard, 6, 5, 760), new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Children = { toCheck, cancel, mapReason } } } };

        // ---- Check and save
        var checkRows = new StackPanel { Spacing = 6 };
        var mask = new ToggleSwitch { Header = "Emails and phone numbers", OnContent = "Replace with [EMAIL] and [PHONE]", OffContent = "Keep as written" };
        var personal = Muted("", 12);
        var checkCard = StepCard("Step 3", "Check", "The same rules as a JSONL import, applied to every file together.", checkRows, mask, personal);
        var presets = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var exact = new NumberBox { Header = "Conversations to keep", Minimum = 2, Maximum = GymDatasets.MaxExamples, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, SmallChange = 500, LargeChange = 5000, MinWidth = 180 };
        var seed = new TextBox { Header = "Seed", Text = "42", MaxLength = 40, MinWidth = 100 };
        var sizeNote = Muted("", 12);
        var sizeWarning = Label("", 12.5, "GymWarnBrush");
        var sizeCard = Surface(new StackPanel { Spacing = 12, Children = { Heading("How many to keep", 18), presets, new StackPanel { Orientation = Orientation.Horizontal, Spacing = 14, Children = { exact, seed } }, sizeNote, sizeWarning } });
        var splitHost = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var splitNote = Muted("", 12);
        // The held-out side: a fifth of the entities, or a file of the user's own.
        var splitEntity = Tile("By entity, 80/20", "AI Gym holds out a fifth of the entities");
        var splitOwn = Tile("My own held-out file", "One of your files is the whole held-out side");
        var heldFile = new ComboBox { Header = "Held-out file", MinWidth = 260, Visibility = Visibility.Collapsed };
        var heldHint = Muted("", 12);
        heldHint.Visibility = Visibility.Collapsed;
        SourceItem? heldItem = null;
        bool ownSplit = false;
        var splitCard = Surface(new StackPanel { Spacing = 10, Children = { Heading("Split", 18), FlowGrid(200, splitEntity, splitOwn), heldFile, heldHint, splitHost, splitNote } });
        void ShowSplitChoice()
        {
            splitEntity.IsChecked = !ownSplit;
            splitOwn.IsChecked = ownSplit;
            if (heldItem != null && !items.Contains(heldItem)) heldItem = null;
            bool several = items.Count >= 2;
            if (ownSplit && several && heldItem == null) heldItem = items[^1];
            heldFile.Visibility = ownSplit && several ? Visibility.Visible : Visibility.Collapsed;
            heldHint.Visibility = ownSplit ? Visibility.Visible : Visibility.Collapsed;
            heldHint.Text = several
                ? "Every conversation in this file is held out, and nothing else is. Training conversations with an entity in it are removed, so the test stays unseen."
                : "Add the held-out file beside your training files with Back to mapping, then Add files, and choose it here.";
            building = true;
            heldFile.ItemsSource = items.Select(x => x.Table.File).ToArray();
            heldFile.SelectedIndex = heldItem == null ? -1 : items.IndexOf(heldItem);
            building = false;
        }
        var name = new TextBox { Header = "Dataset name", MaxLength = 120 };
        var save = Button("Save and review examples", (_, _) => { }, true);
        var back = Button("Back to mapping", (_, _) => { });
        var saveReason = Muted("", 12);
        saveReason.VerticalAlignment = VerticalAlignment.Center;
        var saveCard = Surface(new StackPanel { Spacing = 12, Children = { name, new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Children = { save, back, saveReason } },
            Muted("The dataset opens in Step 2 for the usual review. A record of its files, mapping and seed is kept beside it, so the same dataset can be built again.", 12) } });
        // ---- Length in tokens: counted with the Training lab base model's tokenizer, the way training counts them.
        TokenLengths? tokens = null;
        var tokenCounts = new Dictionary<GymExample, int>(ReferenceEqualityComparer.Instance);
        string tokenizerName = "";
        var countTokens = Button("Count tokens", (_, _) => { }, false);
        var tokenLength = new ComboBox { Header = "Training length", ItemsSource = DatasetTokens.TrainingLengths.Select(n => $"{n:N0} tokens").ToArray(), SelectedIndex = 2, MinWidth = 150 };
        var tokenBars = new Grid { Height = 72, ColumnSpacing = 3 };
        var tokenStats = Muted("Training stops on a conversation longer than its training length instead of cutting it short. Count tokens to see which ones would.", 12.5);
        var leaveLong = BrandControl(new CheckBox { Content = "Leave out conversations longer than the training length", IsChecked = true, Visibility = Visibility.Collapsed });
        var tokenProgress = new ProgressRing { IsActive = false, Width = 20, Height = 20, Visibility = Visibility.Collapsed };
        tokenBars.Visibility = Visibility.Collapsed;
        var tokenCard = Surface(new StackPanel { Spacing = 10, Children = { Heading("Length in tokens", 18), new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, Children = { tokenLength, countTokens, tokenProgress } }, tokenBars, tokenStats, leaveLong } });
        int TokenLimit() => DatasetTokens.TrainingLengths[Math.Max(0, tokenLength.SelectedIndex)];

        void ShowTokens()
        {
            tokenBars.Children.Clear();
            tokenBars.ColumnDefinitions.Clear();
            if (tokens is not { } lengths) { tokenBars.Visibility = leaveLong.Visibility = Visibility.Collapsed; return; }
            int limit = TokenLimit();
            var bins = lengths.Histogram(24);
            int peak = Math.Max(1, bins.Max());
            double width = Math.Max(1, lengths.Longest) / 24.0;
            for (int i = 0; i < bins.Length; i++)
            {
                tokenBars.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
                bool over = i * width >= limit;
                var bar = Surface(null, over ? "GymHeldOutBrush" : "GymAccentBrush", 2, 0, border: false);
                bar.VerticalAlignment = VerticalAlignment.Bottom;
                bar.Height = Math.Max(bins[i] == 0 ? 0 : 2, 72.0 * bins[i] / peak);
                Grid.SetColumn(bar, i);
                tokenBars.Children.Add(bar);
            }
            AutomationProperties.SetName(tokenBars, $"Token lengths of {lengths.Counts.Length} conversations; {lengths.Over(limit)} are over {limit} tokens");
            tokenBars.Visibility = leaveLong.Visibility = Visibility.Visible;
            int over2 = lengths.Over(limit);
            tokenStats.Text = $"Counted with {tokenizerName}'s tokenizer. Median {lengths.Median:N0} · 95th percentile {lengths.Percentile95:N0} · longest {lengths.Longest:N0} tokens. "
                + (over2 == 0 ? $"All fit in {limit:N0} tokens." : $"{over2:N0} conversation{(over2 == 1 ? " is" : "s are")} over {limit:N0} tokens and would stop a run of that length.");
        }

        checkCard.VerticalAlignment = VerticalAlignment.Top;
        var checkStage = new StackPanel { Spacing = 16, Visibility = Visibility.Collapsed, Children = { TwoPane(new StackPanel { Spacing = 16, Children = { checkCard, tokenCard } }, new StackPanel { Spacing = 16, Children = { sizeCard, splitCard, saveCard } }, 6, 5, 760) } };

        // ---- Hugging Face: search, review, then download one split into the same mapping step
        var hubDatasets = new HubDatasetClient(() => hubToken);
        CancellationTokenSource? hubWork = null;
        HubDatasetReview? hubReview = null;
        bool hubMode = false, checking = false;
        var fromFiles = Tile("Your files", "Read on this computer");
        var fromHub = Tile("Hugging Face", "Search public datasets");
        var fromKaggle = Tile("Kaggle", "Public datasets, one file at a time");
        fromFiles.IsChecked = true;
        var sourceRow = FlowGrid(220, fromFiles, fromHub, fromKaggle);
        var hubQuery = new TextBox { PlaceholderText = "Search datasets, or paste owner/name", MinWidth = 320 };
        AutomationProperties.SetName(hubQuery, "Search Hugging Face datasets");
        string[] taskNames = ["Any task", "Text generation", "Question answering", "Summarization", "Translation"], taskIds = ["", "text-generation", "question-answering", "summarization", "translation"];
        string[] licenseNames = ["Any licence", "Apache-2.0", "MIT", "CC BY 4.0", "CC BY-SA 4.0", "CC0 1.0"], licenseIds = ["", "apache-2.0", "mit", "cc-by-4.0", "cc-by-sa-4.0", "cc0-1.0"];
        var hubTask = new ComboBox { ItemsSource = taskNames, SelectedIndex = 0, MinWidth = 170 };
        var hubLicense = new ComboBox { ItemsSource = licenseNames, SelectedIndex = 0, MinWidth = 150 };
        AutomationProperties.SetName(hubTask, "Task");
        AutomationProperties.SetName(hubLicense, "Licence");
        var hubOpen = BrandControl(new CheckBox { Content = "Hide gated", VerticalAlignment = VerticalAlignment.Center });
        var hubSearch = Button("Search", (_, _) => { }, true);
        var hubStatus = Muted("Results come from the Hub's own tags, sorted by downloads. Columns and rows are checked when you open a dataset.", 12);
        var hubResults = BrandControl(new ListView { SelectionMode = ListViewSelectionMode.Single, MaxHeight = 320 });
        AutomationProperties.SetName(hubResults, "Hugging Face datasets");
        var hubSearchCard = StepCard("Step 1", "Find a dataset on Hugging Face", "Only the dataset's description and its Parquet files are fetched. Nothing in a dataset is ever run.",
            new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { hubQuery, hubSearch } }, new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { hubTask, hubLicense, hubOpen } }, hubStatus, hubResults);
        var hubTitle = Heading("", 18);
        var hubPage = new HyperlinkButton { Content = "Open on Hugging Face", Padding = new Thickness(0) };
        var hubFacts = new StackPanel { Spacing = 4 };
        var hubSplit = new ComboBox { Header = "Subset and split", MinWidth = 360 };
        var hubPreview = new ScrollViewer { HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollMode = ScrollMode.Disabled };
        ForwardWheel(hubPreview);
        var hubPreviewNote = Muted("", 12);
        var hubDownload = Button("Download and map columns", (_, _) => { }, true);
        var hubProgress = new ProgressBar { Minimum = 0, Maximum = 1, Width = 220, Visibility = Visibility.Collapsed, VerticalAlignment = VerticalAlignment.Center };
        var hubDownloadNote = Muted("", 12);
        hubDownloadNote.VerticalAlignment = VerticalAlignment.Center;
        var hubReviewCard = Surface(new StackPanel { Spacing = 12, Children = { hubTitle, hubPage, hubFacts, hubSplit, hubPreview, hubPreviewNote, new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, Children = { hubDownload, hubProgress, hubDownloadNote } } } });
        hubReviewCard.Visibility = Visibility.Collapsed;
        var hubStage = new StackPanel { Spacing = 16, Visibility = Visibility.Collapsed, Children = { hubSearchCard, hubReviewCard } };

        // ---- Kaggle: search, pick one file of a dataset, download it, then the same mapping step
        var kaggle = new KaggleClient();
        KaggleDataset? kaggleDataset = null;
        KaggleFile[] kaggleFiles = [];
        bool kaggleMode = false;
        var kaggleQuery = new TextBox { PlaceholderText = "Search datasets, or paste owner/name", MinWidth = 320 };
        AutomationProperties.SetName(kaggleQuery, "Search Kaggle datasets");
        var kaggleSearch = Button("Search", (_, _) => { }, true);
        var kaggleStatus = Muted("Kaggle search returns names, sizes and licences. Rows are seen after a file is downloaded.", 12);
        var kaggleResults = BrandControl(new ListView { SelectionMode = ListViewSelectionMode.Single, MaxHeight = 320 });
        AutomationProperties.SetName(kaggleResults, "Kaggle datasets");
        var kaggleSearchCard = StepCard("Step 1", "Find a dataset on Kaggle", "Public datasets need no Kaggle account. Only the file you choose is downloaded, and nothing in it is ever run.",
            new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { kaggleQuery, kaggleSearch } }, kaggleStatus, kaggleResults);
        var kaggleTitle = Heading("", 18);
        var kagglePage = new HyperlinkButton { Content = "Open on Kaggle", Padding = new Thickness(0) };
        var kaggleFacts = new StackPanel { Spacing = 4 };
        var kaggleFileList = BrandControl(new ListView { SelectionMode = ListViewSelectionMode.Single, MaxHeight = 240 });
        AutomationProperties.SetName(kaggleFileList, "Files in this Kaggle dataset");
        var kaggleDownload = Button("Download and preview", (_, _) => { }, true);
        var kaggleProgress = new ProgressBar { Minimum = 0, Maximum = 1, Width = 220, Visibility = Visibility.Collapsed, VerticalAlignment = VerticalAlignment.Center };
        var kaggleNote = Muted("", 12);
        kaggleNote.VerticalAlignment = VerticalAlignment.Center;
        var kaggleDetail = Surface(new StackPanel { Spacing = 12, Children = { kaggleTitle, kagglePage, kaggleFacts, Label("Choose the file to import", 13.5), kaggleFileList,
            Muted("Kaggle has no row preview. The file opens in the same preview as your own files once it is downloaded; try a small sample file first if there is one.", 12),
            new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, Children = { kaggleDownload, kaggleProgress, kaggleNote } } } });
        kaggleDetail.Visibility = Visibility.Collapsed;
        var kaggleStage = new StackPanel { Spacing = 16, Visibility = Visibility.Collapsed, Children = { kaggleSearchCard, kaggleDetail } };

        var titleRow = new StackPanel { Spacing = 2, Children = { Eyebrow("Add a dataset"), Heading("Where do the conversations come from?", 22) } };
        var view = new StackPanel { Spacing = 16, Children = { titleRow, sourceRow, hubStage, kaggleStage, mapStage, checkStage } };

        void Top()
        {
            for (var at = VisualTreeHelper.GetParent(view); at != null; at = VisualTreeHelper.GetParent(at))
                if (at is ScrollViewer page) { page.ChangeView(null, 0, null, true); return; }
        }

        void Layout()
        {
            Top();
            sourceRow.Visibility = checking ? Visibility.Collapsed : Visibility.Visible;
            hubStage.Visibility = !checking && hubMode ? Visibility.Visible : Visibility.Collapsed;
            kaggleStage.Visibility = !checking && kaggleMode ? Visibility.Visible : Visibility.Collapsed;
            mapStage.Visibility = !checking && !hubMode && !kaggleMode ? Visibility.Visible : Visibility.Collapsed;
            checkStage.Visibility = checking ? Visibility.Visible : Visibility.Collapsed;
            fromFiles.IsChecked = !hubMode && !kaggleMode;
            fromHub.IsChecked = hubMode;
            fromKaggle.IsChecked = kaggleMode;
        }

        // ---- Behaviour

        string[] Columns() => current?.Table.Columns ?? [];

        ComboBox ColumnBox(string title, string? selected, Action<string?> changed, bool optional)
        {
            var names = Columns();
            var box = new ComboBox { Header = title, MinWidth = 320, ItemsSource = optional ? ["None", .. names] : names };
            box.SelectedIndex = selected != null && Array.IndexOf(names, selected) is >= 0 and var i ? i + (optional ? 1 : 0) : optional ? 0 : -1;
            box.SelectionChanged += (_, _) =>
            {
                if (building) return;
                int index = box.SelectedIndex - (optional ? 1 : 0);
                changed(index >= 0 && index < names.Length ? names[index] : null);
            };
            return box;
        }

        FrameworkElement RuleEditor(string title, string hint, SourceRule? rule, Action<SourceRule?> changed)
        {
            string[] names = Columns(), ops = ["=", "!=", "<=", ">=", "empty", "not empty"];
            var column = new ComboBox { Header = title, MinWidth = 220, ItemsSource = (string[])["None", .. names] };
            var op = new ComboBox { ItemsSource = ops, MinWidth = 110, VerticalAlignment = VerticalAlignment.Bottom };
            var value = new TextBox { PlaceholderText = "Value", MinWidth = 120, VerticalAlignment = VerticalAlignment.Bottom, Text = rule?.Value ?? "" };
            column.SelectedIndex = rule != null && Array.IndexOf(names, rule.Column) is >= 0 and var i ? i + 1 : 0;
            op.SelectedIndex = Math.Max(0, Array.IndexOf(ops, rule?.Op ?? "="));
            AutomationProperties.SetName(op, title + ": comparison");
            AutomationProperties.SetName(value, title + ": value");
            void Push()
            {
                if (building) return;
                bool chosen = column.SelectedIndex > 0;
                op.IsEnabled = chosen;
                value.IsEnabled = chosen && op.SelectedIndex < 4;
                changed(chosen ? new(names[column.SelectedIndex - 1], ops[Math.Max(0, op.SelectedIndex)], value.Text) : null);
            }
            column.SelectionChanged += (_, _) => Push();
            op.SelectionChanged += (_, _) => Push();
            value.TextChanged += (_, _) => Push();
            op.IsEnabled = column.SelectedIndex > 0;
            value.IsEnabled = column.SelectedIndex > 0 && op.SelectedIndex < 4;
            return new StackPanel { Spacing = 4, Children = { new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { column, op, value } }, Muted(hint, 12) } };
        }

        void ShowExample()
        {
            bubbles.Children.Clear();
            var examples = current?.Conversion?.Examples;
            int count = examples?.Count ?? 0;
            position = Math.Clamp(position, 0, Math.Max(0, count - 1));
            previous.IsEnabled = position > 0;
            next.IsEnabled = position < count - 1;
            counter.Text = count == 0 ? "No conversations yet" : $"{position + 1:N0} of {count:N0}";
            exampleEntity.Text = count == 0 ? "" : "Entity · " + examples![position].entity;
            if (count == 0) return;
            foreach (var message in examples![position].messages) bubbles.Children.Add(Bubble(message.role, message.content, message.weight == 0));
        }

        void ShowResult()
        {
            removedHost.Children.Clear();
            if (current == null) { resultTitle.Text = ""; ShowExample(); return; }
            if (current.Error != null)
            {
                resultTitle.Text = "This mapping does not work yet";
                removedHost.Children.Add(Label(current.Error, 13, "GymDangerBrush"));
            }
            else if (current.Conversion is { } conversion)
            {
                resultTitle.Text = $"{conversion.Examples.Count:N0} conversations from {current.Table.File}";
                foreach (var (reason, count) in conversion.Removed) removedHost.Children.Add(Muted($"{count:N0} removed · {reason}", 13));
                if (conversion.Removed.Count == 0) removedHost.Children.Add(Muted("Nothing was removed.", 13));
            }
            else resultTitle.Text = "Converting…";
            ShowExample();
            UpdateActions();
        }

        void UpdateActions()
        {
            removeFile.IsEnabled = current != null;
            dropZone.Visibility = knownShapes.Visibility = items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            files.Visibility = fileButtons.Visibility = items.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
            bool ready = items.Count > 0 && items.All(x => x.Conversion is { Examples.Count: > 0 });
            toCheck.IsEnabled = ready && !loading && rereading == null;
            mapReason.Text = items.Count == 0 ? "Add a file first."
                : rereading != null || items.Any(x => x.Conversion is null && x.Error is null) ? "Reading…"
                : items.FirstOrDefault(x => x.Conversion is null or { Examples.Count: 0 }) is { } blocked ? $"{blocked.Table.File} has no conversations yet. Check its mapping."
                : "";
        }

        async void Reconvert()
        {
            if (current is not { } item) return;
            int run = ++convertRun;
            item.Conversion = null;
            item.Error = null;
            var (table, map) = (item.Table, item.Map);
            converting?.Cancel();
            var stop = (converting = new CancellationTokenSource()).Token;
            UpdateActions();
            try
            {
                var conversion = await Task.Run(() => DatasetSources.Convert(table, map, stop));
                if (run != convertRun) return;
                item.Conversion = conversion;
            }
            catch (OperationCanceledException) { return; }
            catch (Exception error)
            {
                if (run != convertRun) return;
                item.Error = error.Message;
            }
            RefreshFiles();
            ShowResult();
        }

        void Change(Func<SourceMapping, SourceMapping> edit, bool rebuild = false)
        {
            if (building || current == null) return;
            current.Map = edit(current.Map);
            // The control that raised this change may sit in the panel being rebuilt, so rebuild after its event ends.
            if (rebuild) DispatcherQueue.TryEnqueue(ShowMapping);
            position = 0;
            Reconvert();
        }

        void ShowMapping()
        {
            building = true;
            columnsHost.Children.Clear();
            rolesHost.Children.Clear();
            rulesHost.Children.Clear();
            if (current is { } item)
            {
                var map = item.Map;
                for (int i = 0; i < shapeTiles.Length; i++) shapeTiles[i].IsChecked = SourceShapes.All[i].Id == map.Shape;
                bool threads = map.Shape == SourceShapes.Threads, turns = map.Shape == SourceShapes.TurnPerRow || threads, lists = map.Shape is SourceShapes.AiGym or SourceShapes.Messages or SourceShapes.ShareGpt;
                if (lists) columnsHost.Children.Add(ColumnBox("Column with the list of messages", map.MessagesColumn, v => Change(m => m with { MessagesColumn = v }), false));
                else if (turns)
                {
                    if (threads)
                    {
                        columnsHost.Children.Add(ColumnBox("Message ID", map.IdColumn, v => Change(m => m with { IdColumn = v }), false));
                        columnsHost.Children.Add(ColumnBox("Parent ID · the message this one replies to", map.ParentColumn, v => Change(m => m with { ParentColumn = v }), false));
                    }
                    else
                    {
                        columnsHost.Children.Add(ColumnBox("Conversation ID · rows with the same value belong together", map.ConversationColumn, v => Change(m => m with { ConversationColumn = v }), false));
                        columnsHost.Children.Add(ColumnBox("Turn order · oldest first", map.OrderColumn, v => Change(m => m with { OrderColumn = v }), true));
                    }
                    columnsHost.Children.Add(ColumnBox("Speaker", map.SpeakerColumn, v =>
                    {
                        // A different speaker column has different names to give roles to.
                        int index = item.Table.Column(v);
                        var names = index < 0 ? [] : item.Table.Rows.Take(DatasetSources.ProfileRows).Select(r => DatasetSources.Text(r[index])).Where(n => !string.IsNullOrWhiteSpace(n)).Distinct(StringComparer.OrdinalIgnoreCase).Take(12);
                        Change(m => m with { SpeakerColumn = v, Roles = names.ToDictionary(n => n, n => n.ToLowerInvariant() switch { "true" when string.Equals(v, "inbound", StringComparison.OrdinalIgnoreCase) => "user", "false" when string.Equals(v, "inbound", StringComparison.OrdinalIgnoreCase) => "assistant", "user" or "human" or "customer" or "client" or "prompter" => "user", "assistant" or "agent" or "bot" or "gpt" or "support" => "assistant", "system" => "system", _ => "skip" }, StringComparer.OrdinalIgnoreCase) }, rebuild: true);
                    }, false));
                    columnsHost.Children.Add(ColumnBox("Text", map.TextColumn, v => Change(m => m with { TextColumn = v }), false));
                }
                else
                {
                    columnsHost.Children.Add(ColumnBox(map.Shape == SourceShapes.Alpaca ? "Instruction · becomes the user message" : "Prompt · becomes the user message", map.UserColumn, v => Change(m => m with { UserColumn = v }), false));
                    if (map.Shape == SourceShapes.Alpaca) columnsHost.Children.Add(ColumnBox("Input · added under the instruction", map.InputColumn, v => Change(m => m with { InputColumn = v }), true));
                    columnsHost.Children.Add(ColumnBox("Reply · becomes the assistant message", map.AssistantColumn, v => Change(m => m with { AssistantColumn = v }), false));
                    columnsHost.Children.Add(ColumnBox("System prompt column", map.SystemColumn, v => Change(m => m with { SystemColumn = v }), true));
                }
                if ((lists || turns) && map.Roles.Count > 0)
                {
                    rolesHost.Children.Add(Label("Who is who", 13));
                    string[] choices = ["system", "user", "assistant", "skip"];
                    foreach (var (speaker, role) in map.Roles.ToArray())
                    {
                        var pick = new ComboBox { ItemsSource = choices, SelectedIndex = Math.Max(0, Array.IndexOf(choices, role)), MinWidth = 140 };
                        AutomationProperties.SetName(pick, "Role for " + speaker);
                        pick.SelectionChanged += (_, _) => Change(m => m with { Roles = new(m.Roles, StringComparer.OrdinalIgnoreCase) { [speaker] = choices[Math.Max(0, pick.SelectedIndex)] } });
                        var label = Label(speaker, 13.5);
                        label.Width = 180;
                        label.VerticalAlignment = VerticalAlignment.Center;
                        label.TextTrimming = TextTrimming.CharacterEllipsis;
                        label.TextWrapping = TextWrapping.NoWrap;
                        rolesHost.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Children = { label, pick } });
                    }
                }
                string own = turns ? "None · each conversation is its own entity" : "None · each row is its own entity";
                if (threads) columnsHost.Children.Add(Muted("A message with several replies gives one conversation per reply, each starting from the first message.", 12));
                entity.ItemsSource = (string[])[own, .. item.Table.Columns];
                entity.SelectedIndex = Array.IndexOf(item.Table.Columns, map.EntityColumn ?? "") + 1;
                entityNote.Text = map.EntityColumn is { } chosen && item.Columns.FirstOrDefault(c => c.Name == chosen) is { } profile
                    ? $"{profile.Distinct:N0}{(profile.DistinctCapped ? "+" : "")} values. Everything with the same {chosen} lands on one side of the split, so held-out examples test values the model never trained on."
                    : "Conversations are split one by one. Choose a column such as product or topic to test on groups the model never trained on.";
                system.Text = map.SystemPrompt;
                join.IsChecked = map.JoinTurns;
                trim.IsChecked = map.TrimTrailing;
                split.IsChecked = map.SplitLong;
                rulesHost.Children.Add(RuleEditor("Leave out rows where", turns ? "A matching row leaves out its whole conversation." : "Matching rows are not imported.", map.Exclude, rule => Change(m => m with { Exclude = rule })));
                if (turns) rulesHost.Children.Add(RuleEditor("Do not learn from assistant rows where", "Matching replies stay in the conversation as context. Training does not learn from them.", map.ContextOnly, rule => Change(m => m with { ContextOnly = rule })));
            }
            building = false;
        }

        void ShowPreview()
        {
            previewCard.Visibility = mapCard.Visibility = resultCard.Visibility = current == null ? Visibility.Collapsed : Visibility.Visible;
            if (current is not { } item) return;
            building = true;
            var table = item.Table;
            previewTitle.Text = table.File;
            why.Text = (item.Sure ? "Looks like " + ShapeTitle(item.Map.Shape).ToLowerInvariant() + ". " : "") + item.Why;
            bool delimited = table.Format is "CSV" or "TSV";
            csvOptions.Visibility = delimited ? Visibility.Visible : Visibility.Collapsed;
            delimiter.SelectedItem = table.Delimiter;
            header.IsChecked = item.Header;
            int shownColumns = Math.Min(table.Columns.Length, 8), shownRows = Math.Min(table.Rows.Count, 6);
            var grid = new Grid { ColumnSpacing = 18, RowSpacing = 6 };
            for (int c = 0; c < shownColumns; c++) grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto, MaxWidth = 320 });
            for (int r = 0; r <= shownRows; r++) grid.RowDefinitions.Add(new() { Height = GridLength.Auto });
            for (int c = 0; c < shownColumns; c++)
            {
                var column = item.Columns[c];
                var head = new StackPanel { Spacing = 0, Children = { Label(column.Name, 13), Muted($"{column.Kind} · {column.Distinct:N0}{(column.DistinctCapped ? "+" : "")} values{(column.Empty > 0 ? $" · {column.Empty * 100.0 / Math.Min(table.Rows.Count, DatasetSources.ProfileRows):0}% empty" : "")}", 11) } };
                ((TextBlock)head.Children[0]).FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
                Grid.SetColumn(head, c);
                grid.Children.Add(head);
                for (int r = 0; r < shownRows; r++)
                {
                    string text = DatasetSources.Text(table.Rows[r][c]).ReplaceLineEndings(" ");
                    var cell = Label(text.Length > 90 ? text[..90] + "…" : text, 12.5);
                    cell.TextWrapping = TextWrapping.NoWrap;
                    cell.TextTrimming = TextTrimming.CharacterEllipsis;
                    Grid.SetColumn(cell, c);
                    Grid.SetRow(cell, r + 1);
                    grid.Children.Add(cell);
                }
            }
            AutomationProperties.SetName(grid, "First rows of " + table.File);
            previewHost.Content = grid;
            previewNote.Text = $"First {shownRows:N0} of {table.Rows.Count:N0} rows{(table.Columns.Length > shownColumns ? $" and {shownColumns} of {table.Columns.Length} columns" : "")} · {table.Format}{(table.Encoding == table.Format ? "" : " · " + table.Encoding)} · {FileSize(table.Bytes)}{(table.Truncated ? $" · only the first {table.Rows.Count:N0} rows were read" : "")}";
            issues.Text = table.IssueCount == 0 ? "" : $"{table.IssueCount:N0} line{(table.IssueCount == 1 ? "" : "s")} could not be read and {(table.IssueCount == 1 ? "is" : "are")} left out:\n" + string.Join("\n", table.Issues.Take(5).Select(i => $"Line {i.Line:N0} · {i.Message}")) + (table.IssueCount > 5 ? "\n…" : "");
            issues.Visibility = table.IssueCount == 0 ? Visibility.Collapsed : Visibility.Visible;
            building = false;
            ShowMapping();
            ShowResult();
        }

        void RefreshFiles()
        {
            building = true;
            var selected = current;
            files.Items.Clear();
            foreach (var item in items)
            {
                var title = Label(item.Table.File, 14);
                title.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
                title.TextTrimming = TextTrimming.CharacterEllipsis;
                title.TextWrapping = TextWrapping.NoWrap;
                var pills = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Children = { Pill(ShapeTitle(item.Map.Shape), item.Sure ? GymTone.Accent : GymTone.Neutral) } };
                if (item.Table.IssueCount > 0) pills.Children.Add(Pill($"{item.Table.IssueCount:N0} bad line{(item.Table.IssueCount == 1 ? "" : "s")}", GymTone.Warn));
                if (item.Conversion is { } done) pills.Children.Add(Pill($"{done.Examples.Count:N0} conversations", done.Examples.Count == 0 ? GymTone.Danger : GymTone.Neutral));
                var row = new ListViewItem { Tag = item, Padding = new Thickness(12, 8, 12, 8), Content = new StackPanel { Spacing = 3, Children = { title, Muted($"{FileSize(item.Table.Bytes)} · {item.Table.Rows.Count:N0} rows", 12), pills } } };
                AutomationProperties.SetName(row, $"{item.Table.File}, {item.Table.Rows.Count} rows");
                files.Items.Add(row);
            }
            files.SelectedItem = files.Items.OfType<ListViewItem>().FirstOrDefault(x => x.Tag == selected);
            building = false;
            UpdateActions();
        }

        void Select(SourceItem? item, bool fromList = false)
        {
            current = item;
            position = 0;
            // The list is not rebuilt while it is reporting its own selection.
            if (fromList) UpdateActions(); else RefreshFiles();
            ShowPreview();
            if (item is { Conversion: null, Error: null }) Reconvert();
        }

        async Task Open(IReadOnlyList<string> paths)
        {
            if (loading) return;
            loading = true;
            int opened = visit;
            UpdateActions();
            SourceItem? last = null;
            try
            {
                foreach (var path in paths)
                {
                    if (items.Any(x => string.Equals(x.Table.Path, path, StringComparison.OrdinalIgnoreCase))) continue;
                    try
                    {
                        var item = await Task.Run(() =>
                        {
                            var table = DatasetSources.Read(path);
                            var columns = DatasetSources.Profile(table);
                            var (map, reason, sure) = DatasetSources.Detect(table, columns);
                            SourceConversion? conversion = null;
                            try { conversion = DatasetSources.Convert(table, map); } catch (InvalidDataException) { }
                            return new SourceItem { Table = table, Columns = columns, Map = map, Why = reason, Sure = sure, Conversion = conversion };
                        });
                        if (opened != visit) return;
                        items.Add(last = item);
                        if (item.Table.Truncated) notify($"{item.Table.File} is too large to read whole. AI Gym read its first {item.Table.Rows.Count:N0} rows; the rest are not included. Split the file to use all of it.", InfoBarSeverity.Warning);
                    }
                    catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException or OutOfMemoryException)
                    {
                        notify($"{Path.GetFileName(path)} was not added. {error.Message}", InfoBarSeverity.Error);
                    }
                }
            }
            finally { loading = false; }
            if (name.Text.Length == 0 && items.Count > 0) name.Text = Path.GetFileNameWithoutExtension(items[0].Table.File);
            Select(last ?? current ?? items.FirstOrDefault());
        }

        (int Limit, int LeftOut, string Tokenizer)? lastLongLeftOut = null;
        string? lastHeldFile = null;
        async void Recheck()
        {
            int run = ++checkRun;
            var own = ownSplit && heldItem != null && items.Count >= 2 ? heldItem : null;
            var all = items.Where(x => x != own).SelectMany(x => x.Conversion?.Examples ?? []).ToList();
            var heldConversations = own?.Conversion?.Examples.ToList();
            int limit = TokenLimit(), longLeftOut = 0;
            if (tokens != null && leaveLong.IsChecked == true)
            {
                longLeftOut = all.RemoveAll(x => tokenCounts.TryGetValue(x, out int n) && n > limit) + (heldConversations?.RemoveAll(x => tokenCounts.TryGetValue(x, out int n) && n > limit) ?? 0);
                lastLongLeftOut = (limit, longLeftOut, tokenizerName);
            }
            else lastLongLeftOut = null;
            lastHeldFile = own?.Table.File;
            var options = new CheckOptions(keep, seed.Text.Trim().Length == 0 ? "42" : seed.Text.Trim(), mask.IsOn);
            save.IsEnabled = false;
            saveReason.Text = "Checking…";
            CheckReport result;
            try { result = await Task.Run(() => DatasetSources.Check(all, heldConversations, options)); }
            catch (Exception error) { if (run == checkRun) saveReason.Text = error.Message; return; }
            if (run != checkRun) return;
            report = result;
            checkRows.Children.Clear();
            void Row(string label, string value, bool strong = false)
            {
                var grid = new Grid { ColumnSpacing = 16 };
                grid.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
                var left = strong ? Label(label, 13.5) : Muted(label, 13.5);
                var right = Label(value, 13.5);
                if (strong) left.FontWeight = right.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
                Grid.SetColumn(right, 1);
                grid.Children.Add(left);
                grid.Children.Add(right);
                checkRows.Children.Add(grid);
            }
            foreach (var item in items)
            {
                Row($"{item.Table.File}{(item == own ? " · held out" : "")} · conversations", (item.Conversion?.Examples.Count ?? 0).ToString("N0"));
                foreach (var (reason, count) in item.Conversion?.Removed ?? []) Row($"    removed · {reason}", count.ToString("N0"));
            }
            if (lastLongLeftOut is { } dropped) Row($"Longer than {dropped.Limit:N0} tokens, left out", dropped.LeftOut.ToString("N0"));
            Row("Exact duplicates removed (first copy kept)", result.Duplicates.ToString("N0"));
            Row("Pass every rule", result.Passed.ToString("N0"), strong: true);
            if (result.OwnHeldOut != null)
            {
                Row("Training conversations sharing an entity with the held-out file, removed", result.SameEntity.ToString("N0"));
                if (result.SizeLeftOut > 0) Row("Training conversations left out by the size you chose", result.SizeLeftOut.ToString("N0"));
            }
            else if (result.Passed > keep) Row($"Left out by the size you chose", (result.Passed - keep).ToString("N0"));
            Row("Held-out copies of training conversations removed", result.Leaks.ToString("N0"));
            Row("In the dataset", result.Examples.Length.ToString("N0"), strong: true);
            personal.Text = result.Emails + result.Phones == 0 ? "No email addresses or phone numbers were found."
                : $"Found {result.Emails:N0} email address{(result.Emails == 1 ? "" : "es")} and {result.Phones:N0} phone number{(result.Phones == 1 ? "" : "s")} by pattern, on this computer. Names are not detected.";
            sizeNote.Text = $"{result.Examples.Length:N0} conversations · about {result.Bytes / 1048576d:0.0} MiB · spread evenly across entities · longest is {result.LongestCharacters:N0} characters";
            sizeWarning.Text = result.Examples.Length > DatasetSources.DefaultKeep ? "More than the default: review takes longer, and a training run sees each conversation only if its steps are at least the size of the training side." : "";
            sizeWarning.Visibility = sizeWarning.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            splitHost.Content = SplitBar(result.Training, result.HeldOut);
            splitNote.Text = own != null
                ? $"Held out: {result.HeldOut:N0} conversations from {own.Table.File}, {result.HeldOutEntities:N0} entit{(result.HeldOutEntities == 1 ? "y" : "ies")}. Training is the other files, {result.Training:N0} conversations."
                : $"{result.HeldOutEntities:N0} of {result.Entities:N0} entities are held out. An entity's conversations always stay on one side.";
            string? blocker = DatasetSources.Blocker(result);
            save.IsEnabled = blocker == null;
            saveReason.Text = blocker ?? "";
        }

        void ShowPresets()
        {
            if (presets.Children.Count > 0)
            {
                foreach (var existing in presets.Children.OfType<ToggleButton>()) existing.IsChecked = (int)existing.Tag == keep;
                return;
            }
            foreach (var (label, size) in new[] { ("1K", 1000), ("5K", 5000), ("10K · default", 10000), ("25K", 25000), ("All", GymDatasets.MaxExamples) })
            {
                var toggle = new ToggleButton { Content = label, Tag = size, IsChecked = keep == size, Padding = new Thickness(14, 7, 14, 7) };
                AutomationProperties.SetName(toggle, size == GymDatasets.MaxExamples ? "Keep all, up to 1,000,000" : $"Keep {size:N0}");
                toggle.Click += (_, _) =>
                {
                    keep = size;
                    building = true;
                    exact.Value = Math.Min(size, Math.Max(2, items.Sum(x => x.Conversion?.Examples.Count ?? 0)));
                    building = false;
                    ShowPresets();
                    Recheck();
                };
                presets.Children.Add(toggle);
            }
        }

        void Stage(bool check)
        {
            if (check && tokens != null && items.SelectMany(x => x.Conversion?.Examples ?? []).Any(x => !tokenCounts.ContainsKey(x)))
            {
                tokens = null;
                tokenCounts.Clear();
                ShowTokens();
                tokenStats.Text = "The mapping changed since tokens were counted. Count them again.";
            }
            checking = check;
            Layout();
            if (!check) return;
            building = true;
            exact.Value = Math.Min(keep, Math.Max(2, items.Sum(x => x.Conversion?.Examples.Count ?? 0)));
            building = false;
            ShowPresets();
            ShowSplitChoice();
            Recheck();
            Fluent.Appear(checkStage, 6);
        }

        CancellationToken HubToken()
        {
            hubWork?.Cancel();
            hubWork = new CancellationTokenSource();
            return hubWork.Token;
        }

        FrameworkElement Grid6(string[] names, string[] notes, IReadOnlyList<string[]> rows)
        {
            int columns = Math.Min(names.Length, 8);
            var grid = new Grid { ColumnSpacing = 18, RowSpacing = 6 };
            for (int c = 0; c < columns; c++) grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto, MaxWidth = 320 });
            for (int r = 0; r <= rows.Count; r++) grid.RowDefinitions.Add(new() { Height = GridLength.Auto });
            for (int c = 0; c < columns; c++)
            {
                var title = Label(names[c], 13);
                title.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
                var head = new StackPanel { Children = { title, Muted(notes[c], 11) } };
                Grid.SetColumn(head, c);
                grid.Children.Add(head);
                for (int r = 0; r < rows.Count; r++)
                {
                    string text = rows[r][c].ReplaceLineEndings(" ");
                    var cell = Label(text.Length > 90 ? text[..90] + "…" : text, 12.5);
                    cell.TextWrapping = TextWrapping.NoWrap;
                    cell.TextTrimming = TextTrimming.CharacterEllipsis;
                    Grid.SetColumn(cell, c);
                    Grid.SetRow(cell, r + 1);
                    grid.Children.Add(cell);
                }
            }
            return grid;
        }

        bool showRows = true;
        async Task HubShowRows()
        {
            if (hubReview is not { } review || hubSplit.SelectedIndex < 0 || !showRows) return;
            var split = review.Splits[hubSplit.SelectedIndex];
            var files = review.Files.Where(f => f.Config == split.Config && f.Split == split.Split).ToArray();
            hubDownloadNote.Text = split.ParquetBytes > HubDatasetClient.MaxDownloadBytes && files.Length > 1
                ? $"This split is {HubDatasetClient.Size(split.ParquetBytes)} in {files.Length} files. The first files, up to 256 MB, are downloaded."
                : $"{HubDatasetClient.Size(split.ParquetBytes)} over HTTPS from huggingface.co, at commit {review.ParquetRevision[..7]}";
            hubPreview.Content = null;
            hubPreviewNote.Text = "Loading the first rows…";
            var token = HubToken();
            try
            {
                var preview = await hubDatasets.FirstRows(review.Id, split.Config, split.Split, token);
                if (token.IsCancellationRequested) return;
                HubShowRowsGiven(preview);
            }
            catch (OperationCanceledException) { }
            catch (Exception error) when (error is IOException or InvalidDataException or HttpRequestException) { hubPreviewNote.Text = error.Message; }
        }

        async Task HubOpen(HubDataset dataset)
        {
            hubReview = null;
            hubReviewCard.Visibility = Visibility.Visible;
            hubTitle.Text = dataset.Id;
            hubPage.NavigateUri = HubDatasetClient.Page(dataset.Id);
            hubFacts.Children.Clear();
            hubFacts.Children.Add(Muted("Reading the dataset's details…", 13));
            hubSplit.ItemsSource = null;
            hubPreview.Content = null;
            hubPreviewNote.Text = "";
            hubDownloadNote.Text = "";
            hubDownload.IsEnabled = false;
            var token = HubToken();
            try
            {
                var review = await hubDatasets.Review(dataset.Id, token);
                if (token.IsCancellationRequested) return;
                HubShowReview(dataset, review);
            }
            catch (OperationCanceledException) { }
            catch (Exception error) when (error is IOException or InvalidDataException or HttpRequestException)
            {
                hubFacts.Children.Clear();
                hubFacts.Children.Add(Label(error.Message, 13, "GymDangerBrush"));
            }
        }

        void HubShowReview(HubDataset dataset, HubDatasetReview review, bool loadRows = true)
        {
            {
                hubReviewCard.Visibility = Visibility.Visible;
                hubTitle.Text = dataset.Id;
                hubPage.NavigateUri = HubDatasetClient.Page(dataset.Id);
                hubReview = review;
                hubFacts.Children.Clear();
                var pills = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                pills.Children.Add(Pill(review.License.Length == 0 ? "No licence stated" : review.License, review.License.Length == 0 || dataset.NonCommercial ? GymTone.Warn : GymTone.Neutral));
                pills.Children.Add(Pill(review.Gated ? "Gated" : "Public", review.Gated ? GymTone.Warn : GymTone.Neutral));
                pills.Children.Add(Pill("Commit " + review.Revision[..7]));
                hubFacts.Children.Add(pills);
                if (dataset.NonCommercial) hubFacts.Children.Add(Muted("Non-commercial licence: an adapter trained on this data inherits that limit.", 12.5));
                if (review.License.Length == 0) hubFacts.Children.Add(Muted("The dataset states no licence. Read its page before you use it.", 12.5));
                if (review.Gated) hubFacts.Children.Add(Muted("Gated: accept the terms on the dataset's page, then add a Hugging Face read token under Models › Find models.", 12.5));
                if (review.Splits.Any(x => !x.Split.StartsWith("train", StringComparison.OrdinalIgnoreCase))) hubFacts.Children.Add(Muted("Import a training split. AI Gym makes its own held-out side by entity, or read the test split too and choose it as your own held-out file in the Split step.", 12.5));
                showRows = loadRows;
                hubSplit.ItemsSource = review.Splits.Select(x => x.ToString()).ToArray();
                hubSplit.SelectedIndex = 0;
                showRows = true;
                hubDownload.IsEnabled = true;
            }
        }

        void HubShowRowsGiven(HubPreview preview)
        {
            var rows = preview.Rows.Take(6).Select(r => r.Select(DatasetSources.Text).ToArray()).ToArray();
            hubPreview.Content = Grid6(preview.Columns, preview.Types, rows);
            hubPreviewNote.Text = $"First {rows.Length} rows, served by the Hub's dataset viewer. Nothing has been downloaded.";
        }

        async Task HubFind()
        {
            string query = hubQuery.Text.Trim();
            if (query.Length == 0) { hubStatus.Text = "Type what the conversations are about, such as customer support."; return; }
            hubSearch.IsEnabled = false;
            hubStatus.Text = "Searching Hugging Face…";
            var token = HubToken();
            try
            {
                var found = await hubDatasets.Search(query, taskIds[Math.Max(0, hubTask.SelectedIndex)], licenseIds[Math.Max(0, hubLicense.SelectedIndex)], token);
                if (token.IsCancellationRequested) return;
                if (hubOpen.IsChecked == true) found = [.. found.Where(x => !x.Gated)];
                HubShowResults(found);
            }
            catch (OperationCanceledException) { }
            catch (Exception error) when (error is IOException or InvalidDataException or HttpRequestException) { hubStatus.Text = error.Message; }
            finally { hubSearch.IsEnabled = true; }
        }

        void HubShowResults(HubDataset[] found)
        {
            {
                hubResults.Items.Clear();
                foreach (var dataset in found)
                {
                    var title = Label(dataset.Id, 14);
                    title.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
                    title.TextTrimming = TextTrimming.CharacterEllipsis;
                    title.TextWrapping = TextWrapping.NoWrap;
                    var pills = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                    if (dataset.Size.Length > 0) pills.Children.Add(Pill(dataset.Size.Replace("<n<", " to ").Replace("n<", "under ").Replace("n>", "over ") + " rows"));
                    pills.Children.Add(Pill(dataset.License.Length == 0 ? "No licence stated" : dataset.License, dataset.License.Length == 0 || dataset.NonCommercial ? GymTone.Warn : GymTone.Neutral));
                    if (dataset.Gated) pills.Children.Add(Pill("Gated", GymTone.Warn));
                    foreach (var format in dataset.Formats.Take(2)) pills.Children.Add(Pill(format));
                    string detail = $"{dataset.Downloads:N0} downloads last month" + (dataset.Tasks.Length > 0 ? " · " + string.Join(", ", dataset.Tasks.Take(2)) : "") + (dataset.Updated.Length >= 10 ? " · updated " + dataset.Updated[..10] : "");
                    var row = new ListViewItem { Tag = dataset, Padding = new Thickness(12, 8, 12, 8), Content = new StackPanel { Spacing = 3, Children = { title, Muted(detail, 12), pills } } };
                    AutomationProperties.SetName(row, dataset.Id);
                    hubResults.Items.Add(row);
                }
                hubStatus.Text = found.Length == 0 ? "Nothing matched. Try fewer words or another filter." : $"{found.Length} dataset{(found.Length == 1 ? "" : "s")}, most downloaded first. Size is the Hub's own bucket; exact rows show when you open one.";
            }
        }

        // Autopilot: show on these screens what an approved Agent lab step just did, as if it had been typed and clicked here.
        async Task ShowAutopilot(AutopilotShow shown)
        {
            hubWork?.Cancel();
            checking = false;
            hubMode = true;
            kaggleMode = false;
            Layout();
            switch (shown)
            {
                case AutopilotSearch search:
                    hubReviewCard.Visibility = Visibility.Collapsed;
                    hubResults.Items.Clear();
                    hubStatus.Text = "Autopilot is searching…";
                    hubQuery.Text = "";
                    foreach (char c in search.Query) { hubQuery.Text += c; await Task.Delay(35); }
                    HubShowResults(search.Results);
                    Fluent.Appear(hubResults, 6);
                    break;
                case AutopilotReview review:
                    hubQuery.Text = review.Dataset.Id;
                    hubResults.SelectedItem = hubResults.Items.OfType<ListViewItem>().FirstOrDefault(x => ((HubDataset)x.Tag).Id == review.Dataset.Id);
                    HubShowReview(review.Dataset, review.Review, loadRows: false);
                    if (review.Preview is { } preview) HubShowRowsGiven(preview);
                    Fluent.Appear(hubReviewCard, 6);
                    break;
            }
        }

        async Task HubGet()
        {
            if (hubReview is not { } review || hubSplit.SelectedIndex < 0) return;
            var split = review.Splits[hubSplit.SelectedIndex];
            hubDownload.IsEnabled = false;
            hubProgress.Value = 0;
            hubProgress.Visibility = Visibility.Visible;
            var token = HubToken();
            try
            {
                var queue = DispatcherQueue;
                var download = await hubDatasets.Download(review, split, Store.Root, (done, total) => queue.TryEnqueue(() => hubProgress.Value = total == 0 ? 0 : (double)done / total), token);
                hubDownloadNote.Text = "Reading the rows…";
                string label = review.Id + " · " + (split.Config == "default" ? "" : split.Config + " · ") + split.Split;
                string origin = $"Hugging Face · {review.Id} · {split.Config}/{split.Split} · commit {review.ParquetRevision} (Parquet copy of {review.Revision})";
                var item = await Task.Run(() =>
                {
                    var table = DatasetSources.ReadParts(download.Paths, label, origin, token);
                    var columns = DatasetSources.Profile(table);
                    var (map, reason, sure) = DatasetSources.Detect(table, columns);
                    SourceConversion? conversion = null;
                    try { conversion = DatasetSources.Convert(table, map, token); } catch (InvalidDataException) { }
                    return new SourceItem { Table = table, Columns = columns, Map = map, Why = reason, Sure = sure, Conversion = conversion };
                }, token);
                items.RemoveAll(x => x.Table.Origin == origin);
                items.Add(item);
                if (name.Text.Length == 0) name.Text = review.Id.Split('/').Last();
                if (download.Files < download.FilesAvailable || item.Table.Truncated)
                    notify($"{review.Id} is large. AI Gym took {(download.Files < download.FilesAvailable ? $"the first {download.Files} of {download.FilesAvailable} files" : "its files")} and read {item.Table.Rows.Count:N0} rows.", InfoBarSeverity.Informational);
                hubMode = false;
                Layout();
                Select(item);
                hubDownloadNote.Text = "";
            }
            catch (OperationCanceledException) { hubDownloadNote.Text = "Download stopped."; }
            catch (Exception error) when (error is IOException or InvalidDataException or HttpRequestException or UnauthorizedAccessException) { hubDownloadNote.Text = error.Message; }
            finally { hubProgress.Visibility = Visibility.Collapsed; hubDownload.IsEnabled = hubReview != null; }
        }

        async Task KaggleFind()
        {
            string query = kaggleQuery.Text.Trim();
            if (query.Length == 0) { kaggleStatus.Text = "Type what the conversations are about, such as customer support."; return; }
            kaggleSearch.IsEnabled = false;
            kaggleStatus.Text = "Searching Kaggle…";
            var token = HubToken();
            try
            {
                var found = await kaggle.Search(query, token);
                if (token.IsCancellationRequested) return;
                kaggleResults.Items.Clear();
                foreach (var dataset in found)
                {
                    var title = Label(dataset.Title.Length > 0 ? dataset.Title : dataset.Ref, 14);
                    title.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
                    title.TextTrimming = TextTrimming.CharacterEllipsis;
                    title.TextWrapping = TextWrapping.NoWrap;
                    var pills = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                    pills.Children.Add(Pill(HubDatasetClient.Size(dataset.Bytes)));
                    pills.Children.Add(Pill(dataset.License.Length == 0 ? "No licence stated" : dataset.License, dataset.License.Length == 0 || dataset.NonCommercial ? GymTone.Warn : GymTone.Neutral));
                    var row = new ListViewItem { Tag = dataset, Padding = new Thickness(12, 8, 12, 8), Content = new StackPanel { Spacing = 3, Children = { title, Muted($"{dataset.Ref} · {dataset.Downloads:N0} downloads · usability {dataset.Usability * 10:0.0} of 10", 12), pills } } };
                    AutomationProperties.SetName(row, dataset.Ref);
                    kaggleResults.Items.Add(row);
                }
                kaggleStatus.Text = found.Length == 0 ? "Nothing matched. Try fewer words." : $"{found.Length} dataset{(found.Length == 1 ? "" : "s")} from Kaggle's first page of results.";
            }
            catch (OperationCanceledException) { }
            catch (Exception error) when (error is IOException or InvalidDataException or HttpRequestException) { kaggleStatus.Text = error.Message; }
            finally { kaggleSearch.IsEnabled = true; }
        }

        async Task KaggleOpen(KaggleDataset chosen)
        {
            kaggleDataset = null;
            kaggleFiles = [];
            kaggleDetail.Visibility = Visibility.Visible;
            kaggleTitle.Text = chosen.Title.Length > 0 ? chosen.Title : chosen.Ref;
            kagglePage.NavigateUri = KaggleClient.Page(chosen.Ref);
            kaggleFacts.Children.Clear();
            kaggleFacts.Children.Add(Muted("Reading the dataset's files…", 13));
            kaggleFileList.Items.Clear();
            kaggleDownload.IsEnabled = false;
            kaggleNote.Text = "";
            var token = HubToken();
            try
            {
                var dataset = await kaggle.View(chosen.Ref, token);
                var listed = await kaggle.Files(chosen.Ref, token);
                if (token.IsCancellationRequested) return;
                kaggleDataset = dataset;
                kaggleFiles = listed;
                kaggleFacts.Children.Clear();
                var pills = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                pills.Children.Add(Pill(dataset.License.Length == 0 ? "No licence stated" : dataset.License, dataset.License.Length == 0 || dataset.NonCommercial ? GymTone.Warn : GymTone.Neutral));
                pills.Children.Add(Pill("Version " + dataset.Version));
                pills.Children.Add(Pill($"Usability {dataset.Usability * 10:0.0} of 10"));
                kaggleFacts.Children.Add(Muted(dataset.Ref + (dataset.Subtitle.Length > 0 ? " · " + dataset.Subtitle : ""), 12.5));
                kaggleFacts.Children.Add(pills);
                if (dataset.NonCommercial) kaggleFacts.Children.Add(Muted("Non-commercial licence: an adapter trained on this data inherits that limit.", 12.5));
                foreach (var file in listed)
                {
                    var title = Label(file.Name, 13.5);
                    title.TextTrimming = TextTrimming.CharacterEllipsis;
                    title.TextWrapping = TextWrapping.NoWrap;
                    var row = new ListViewItem { Tag = file, IsEnabled = file.Readable, Padding = new Thickness(12, 6, 12, 6), Content = new StackPanel { Spacing = 1, Children = { title, Muted(HubDatasetClient.Size(file.Bytes) + (file.Readable ? "" : " · this file type cannot be imported"), 12) } } };
                    AutomationProperties.SetName(row, file.Name);
                    kaggleFileList.Items.Add(row);
                }
                // Start on the smallest readable file: it is the cheapest way to see the columns.
                kaggleFileList.SelectedItem = kaggleFileList.Items.OfType<ListViewItem>().Where(x => ((KaggleFile)x.Tag).Readable).OrderBy(x => ((KaggleFile)x.Tag).Bytes).FirstOrDefault();
                if (!listed.Any(x => x.Readable)) kaggleNote.Text = "None of this dataset's files is JSONL, JSON, CSV, TSV or Parquet.";
            }
            catch (OperationCanceledException) { }
            catch (Exception error) when (error is IOException or InvalidDataException or HttpRequestException)
            {
                kaggleFacts.Children.Clear();
                kaggleFacts.Children.Add(Label(error.Message, 13, "GymDangerBrush"));
            }
        }

        async Task KaggleGet()
        {
            if (kaggleDataset is not { } dataset || kaggleFileList.SelectedItem is not ListViewItem { Tag: KaggleFile file }) return;
            kaggleDownload.IsEnabled = false;
            kaggleProgress.Value = 0;
            kaggleProgress.Visibility = Visibility.Visible;
            kaggleNote.Text = "";
            var token = HubToken();
            try
            {
                var queue = DispatcherQueue;
                string path = await kaggle.Download(dataset, file, Store.Root, (done, total) => queue.TryEnqueue(() => kaggleProgress.Value = total == 0 ? 0 : (double)done / total), token);
                kaggleNote.Text = "Reading the rows…";
                string origin = $"Kaggle · {dataset.Ref} · version {dataset.Version} · {file.Name}";
                var item = await Task.Run(() =>
                {
                    var table = DatasetSources.Named(DatasetSources.Read(path, token), dataset.Ref + " · " + Path.GetFileName(file.Name), origin);
                    var columns = DatasetSources.Profile(table);
                    var (map, reason, sure) = DatasetSources.Detect(table, columns);
                    SourceConversion? conversion = null;
                    try { conversion = DatasetSources.Convert(table, map, token); } catch (InvalidDataException) { }
                    return new SourceItem { Table = table, Columns = columns, Map = map, Why = reason, Sure = sure, Conversion = conversion };
                }, token);
                items.RemoveAll(x => x.Table.Origin == origin);
                items.Add(item);
                if (name.Text.Length == 0) name.Text = dataset.Ref.Split('/').Last();
                if (item.Table.Truncated) notify($"{file.Name} is large. AI Gym read its first {item.Table.Rows.Count:N0} rows.", InfoBarSeverity.Informational);
                kaggleMode = false;
                Layout();
                Select(item);
                kaggleNote.Text = "";
            }
            catch (OperationCanceledException) { kaggleNote.Text = "Download stopped."; }
            catch (Exception error) when (error is IOException or InvalidDataException or HttpRequestException or UnauthorizedAccessException) { kaggleNote.Text = error.Message; }
            finally { kaggleProgress.Visibility = Visibility.Collapsed; kaggleDownload.IsEnabled = kaggleFileList.SelectedItem != null; }
        }

        fromFiles.Click += (_, _) => { hubMode = kaggleMode = false; Layout(); };
        fromHub.Click += (_, _) => { hubMode = true; kaggleMode = false; Layout(); };
        fromKaggle.Click += (_, _) => { kaggleMode = true; hubMode = false; Layout(); };
        kaggleSearch.Click += async (_, _) => await KaggleFind();
        kaggleQuery.KeyDown += async (_, e) => { if (e.Key == Windows.System.VirtualKey.Enter) { e.Handled = true; await KaggleFind(); } };
        kaggleResults.SelectionChanged += async (_, _) => { if (kaggleResults.SelectedItem is ListViewItem { Tag: KaggleDataset dataset }) await KaggleOpen(dataset); };
        kaggleFileList.SelectionChanged += (_, _) => kaggleDownload.IsEnabled = kaggleDataset != null && kaggleFileList.SelectedItem is ListViewItem { Tag: KaggleFile { Readable: true } };
        kaggleDownload.Click += async (_, _) => await KaggleGet();
        hubSearch.Click += async (_, _) => await HubFind();
        hubQuery.KeyDown += async (_, e) => { if (e.Key == Windows.System.VirtualKey.Enter) { e.Handled = true; await HubFind(); } };
        hubResults.SelectionChanged += async (_, _) => { if (hubResults.SelectedItem is ListViewItem { Tag: HubDataset dataset }) await HubOpen(dataset); };
        hubSplit.SelectionChanged += async (_, _) => await HubShowRows();
        hubDownload.Click += async (_, _) => await HubGet();

        void Reset()
        {
            hubWork?.Cancel();
            visit++;
            rereading?.Cancel();
            converting?.Cancel();
            hubMode = kaggleMode = false;
            items.Clear();
            current = null;
            report = null;
            keep = DatasetSources.DefaultKeep;
            name.Text = "";
            seed.Text = "42";
            mask.IsOn = false;
            ownSplit = false;
            heldItem = null;
            Stage(false);
            Select(null);
        }

        files.SelectionChanged += (_, _) => { if (!building && files.SelectedItem is ListViewItem { Tag: SourceItem item } && item != current) Select(item, fromList: true); };
        async void PickFiles(object sender, RoutedEventArgs e)
        {
            try
            {
                var picker = new FileOpenPicker(AppWindow.Id);
                foreach (var extension in DatasetSources.Extensions) picker.FileTypeFilter.Add(extension);
                var chosen = await picker.PickMultipleFilesAsync();
                if (chosen.Count > 0) await Open([.. chosen.Select(x => x.Path)]);
            }
            catch (Exception error) { notify(error.Message, InfoBarSeverity.Error); }
        }
        addFiles.Click += PickFiles;
        chooseFiles.Click += PickFiles;
        removeFile.Click += (_, _) => { if (current != null) { items.Remove(current); Select(items.FirstOrDefault()); } };
        for (int i = 0; i < shapeTiles.Length; i++)
        {
            string id = SourceShapes.All[i].Id;
            shapeTiles[i].Click += (_, _) =>
            {
                if (building || current == null) return;
                // Changing the shape starts from what detection would suggest for it, keeping the choices that still apply.
                var guess = DatasetSources.Detect(current.Table, current.Columns).Mapping;
                Change(m => (guess.Shape == id ? guess : m) with { Shape = id, EntityColumn = m.EntityColumn, SystemPrompt = m.SystemPrompt }, rebuild: true);
            };
        }
        entity.SelectionChanged += (_, _) => { if (!building && current != null) Change(m => m with { EntityColumn = entity.SelectedIndex > 0 ? current.Table.Columns[entity.SelectedIndex - 1] : null }, rebuild: true); };
        system.TextChanged += (_, _) => Change(m => m with { SystemPrompt = system.Text });
        join.Click += (_, _) => Change(m => m with { JoinTurns = join.IsChecked == true });
        trim.Click += (_, _) => Change(m => m with { TrimTrailing = trim.IsChecked == true });
        split.Click += (_, _) => Change(m => m with { SplitLong = split.IsChecked == true });
        async void Reread()
        {
            if (building || current is not { } item || item.Table.Format is not ("CSV" or "TSV")) return;
            char mark = delimiter.SelectedIndex switch { 1 => '\t', 2 => ';', 3 => '|', _ => ',' };
            bool first = header.IsChecked == true;
            rereading?.Cancel();
            var work = rereading = new CancellationTokenSource();
            UpdateActions();
            try
            {
                var replacement = await Task.Run(() =>
                {
                    var table = DatasetSources.ReadDelimited(item.Table.Path, mark, first, work.Token);
                    var columns = DatasetSources.Profile(table);
                    var (map, reason, sure) = DatasetSources.Detect(table, columns);
                    // Converted here too: another file may be selected by the time this one is ready.
                    SourceConversion? conversion = null;
                    try { conversion = DatasetSources.Convert(table, map, work.Token); } catch (InvalidDataException) { }
                    return new SourceItem { Table = table, Columns = columns, Map = map, Why = reason, Sure = sure, Header = first, Conversion = conversion };
                });
                // The file may have been removed, or the view closed, while it was being read.
                int at = items.IndexOf(item);
                if (work.IsCancellationRequested || at < 0) return;
                items[at] = replacement;
                if (heldItem == item) heldItem = replacement;
                if (current == item) Select(replacement); else RefreshFiles();
            }
            catch (OperationCanceledException) { }
            catch (Exception error) { if (rereading == work) notify(error.Message, InfoBarSeverity.Error); }
            finally { if (rereading == work) { rereading = null; UpdateActions(); } }
        }
        delimiter.SelectionChanged += (_, _) => Reread();
        header.Click += (_, _) => Reread();
        previous.Click += (_, _) => { position--; ShowExample(); };
        next.Click += (_, _) => { position++; ShowExample(); };
        toCheck.Click += (_, _) => Stage(true);
        back.Click += (_, _) => Stage(false);
        cancel.Click += (_, _) => { Reset(); closed(); };
        mask.Toggled += (_, _) => { if (checkStage.Visibility == Visibility.Visible) Recheck(); };
        splitEntity.Click += (_, _) => { ownSplit = false; ShowSplitChoice(); Recheck(); };
        splitOwn.Click += (_, _) => { ownSplit = true; ShowSplitChoice(); Recheck(); };
        heldFile.SelectionChanged += (_, _) =>
        {
            if (building || heldFile.SelectedIndex < 0 || heldFile.SelectedIndex >= items.Count) return;
            heldItem = items[heldFile.SelectedIndex];
            Recheck();
        };
        tokenLength.SelectionChanged += (_, _) => { ShowTokens(); if (checkStage.Visibility == Visibility.Visible && tokens != null) Recheck(); };
        leaveLong.Click += (_, _) => Recheck();
        countTokens.Click += async (_, _) =>
        {
            var all = items.SelectMany(x => x.Conversion?.Examples ?? []).ToList();
            if (all.Count == 0) return;
            string baseModel = trainingBasePath?.Invoke() ?? "";
            string python = trainingPythonChoice?.Invoke() is { Length: > 0 } chosen ? chosen : trainingPythonPath?.Invoke() ?? "";
            // A Python that AI Gym set up for training works too.
            if (python.Length == 0)
                foreach (var backend in new[] { "cuda", "cpu", "xpu", "rocm" })
                    try { if (ManagedPythonRuntime.Installed(ManagedPythonRuntime.For(backend), false) is { } installed) { python = installed; break; } } catch (ArgumentException) { }
            countTokens.IsEnabled = false;
            tokenProgress.IsActive = true;
            tokenProgress.Visibility = Visibility.Visible;
            tokenStats.Text = $"Counting tokens for {all.Count:N0} conversations…";
            try
            {
                var counted = await DatasetTokens.Count(python, Path.Combine(ManagedPythonRuntime.Scripts, "Count-Tokens.py"), baseModel, all, CancellationToken.None);
                tokenCounts.Clear();
                for (int i = 0; i < all.Count; i++) tokenCounts[all[i]] = counted.Counts[i];
                tokens = counted;
                tokenizerName = Path.GetFileName(baseModel.TrimEnd('\\', '/'));
                ShowTokens();
                Recheck();
            }
            catch (Exception error) when (error is InvalidOperationException or InvalidDataException or IOException or System.ComponentModel.Win32Exception or System.Text.Json.JsonException) { tokenStats.Text = error.Message; }
            finally { countTokens.IsEnabled = true; tokenProgress.IsActive = false; tokenProgress.Visibility = Visibility.Collapsed; }
        };
        seed.LostFocus += (_, _) => { if (checkStage.Visibility == Visibility.Visible) Recheck(); };
        exact.ValueChanged += (_, _) =>
        {
            if (building || double.IsNaN(exact.Value) || checkStage.Visibility != Visibility.Visible) return;
            int value = (int)Math.Clamp(exact.Value, 2, GymDatasets.MaxExamples);
            if (value == keep) return;
            keep = value;
            ShowPresets();
            Recheck();
        };
        save.Click += async (_, _) =>
        {
            if (report is not { } result) return;
            try
            {
                var options = new CheckOptions(keep, seed.Text.Trim().Length == 0 ? "42" : seed.Text.Trim(), mask.IsOn);
                var sources = items.Select(x => (x.Table, x.Map, x.Conversion!)).ToArray();
                var (title, tokenLimit, heldName) = (name.Text, lastLongLeftOut, lastHeldFile);
                int started = visit;
                save.IsEnabled = back.IsEnabled = cancel.IsEnabled = checkStage.IsHitTestVisible = false;
                saveReason.Text = "Saving…";
                GymDataset dataset;
                try { dataset = await Task.Run(() => DatasetSources.Save(Store.Root, title, sources, options, result, tokenLimit, heldName)); }
                finally { save.IsEnabled = back.IsEnabled = cancel.IsEnabled = checkStage.IsHitTestVisible = true; }
                saveReason.Text = "";
                if (started == visit) Reset();
                saved(dataset);
            }
            catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException or OutOfMemoryException) { saveReason.Text = error.Message; }
        };

        Select(null);
        return (view, Open, ShowAutopilot);
    }
}
