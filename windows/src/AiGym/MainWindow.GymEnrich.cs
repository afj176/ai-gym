using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace AiGym;

// Enrich with AI: a local chat model rewrites the opening user message of training conversations.
// The work is done by DatasetEnrich; this file is only the screen. The result is saved as a new dataset.
public sealed partial class MainWindow
{
    /// <summary>Builds the Enrich view. <paramref name="saved"/> runs after the new dataset is saved, <paramref name="closed"/> when the view is left.</summary>
    (FrameworkElement View, Action<GymDataset> Open) BuildEnrichDataset(Action<string, InfoBarSeverity> notify, Action<GymDataset> saved, Action closed)
    {
        GymDataset? data = null;
        int[] seeds = [];
        int next = 0;
        var items = new List<EnrichItem>();
        AiEndpointProfile[] models = [];
        bool running = false;

        var title = Heading("", 22);
        var model = new ComboBox { Header = "Writer model", MinWidth = 420 };
        var modelNote = Muted("", 12);
        var instructions = new TextBox { Header = "Instructions for the rewrites", AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 96, MaxHeight = 200 };
        var per = new NumberBox { Header = "Rewrites for each conversation", Minimum = 1, Maximum = DatasetEnrich.MaxPerConversation, Value = 2, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, MinWidth = 200 };
        var count = new NumberBox { Header = "Conversations to rewrite", Minimum = 1, Maximum = DatasetEnrich.MaxConversations, Value = 500, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, SmallChange = 50, LargeChange = 500, MinWidth = 200 };
        var grade = BrandControl(new CheckBox { Content = "Let the model score each rewrite, and keep only 4 or 5 out of 5", IsChecked = true });
        var plan = Muted("", 12.5);
        var settings = StepCard("Step 1", "More ways to ask", "The model rewrites the first user message of training conversations in new words. Replies stay exactly as they are.",
            new StackPanel { Spacing = 4, Children = { model, modelNote } }, instructions, new StackPanel { Orientation = Orientation.Horizontal, Spacing = 14, Children = { per, count } }, grade, plan,
            Surface(Muted("Held-out stays clean. Only training conversations are rewritten, and each new row keeps its conversation's entity, so nothing the model writes can reach the side you test on. Check the writer model's licence too: some limit training other models on their output.", 12.5), "GymTintBrush", 12, 12, border: false));

        var trial = Button($"Try {DatasetEnrich.TrialSize} first", (_, _) => { }, true);
        var rest = Button("Run the rest", (_, _) => { });
        var stop = Button("Stop", (_, _) => { });
        var progress = new ProgressBar { Minimum = 0, Maximum = 1, Width = 220, Visibility = Visibility.Collapsed, VerticalAlignment = VerticalAlignment.Center };
        var status = Muted("", 12.5);
        status.VerticalAlignment = VerticalAlignment.Center;
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Children = { trial, rest, stop, progress, status } };

        var summary = Label("", 14);
        summary.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        var filter = new ComboBox { ItemsSource = new[] { "Show all", "Kept", "Filtered" }, SelectedIndex = 0, MinWidth = 140 };
        AutomationProperties.SetName(filter, "Filter rewrites");
        var list = new StackPanel { Spacing = 10 };
        var listNote = Muted("", 12);
        var results = Surface(new StackPanel { Spacing = 12, Children = { Eyebrow("Step 2"), Heading("Review what the model wrote", 20), new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, Children = { filter, summary } }, list, listNote } });
        results.Visibility = Visibility.Collapsed;

        var name = new TextBox { Header = "Name of the new dataset", MaxLength = 120 };
        var save = Button("Save as a new dataset", (_, _) => { }, true);
        var cancel = Button("Cancel", (_, _) => { });
        var saveReason = Muted("", 12);
        saveReason.VerticalAlignment = VerticalAlignment.Center;
        var saveCard = Surface(new StackPanel { Spacing = 12, Children = { name, new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Children = { save, cancel, saveReason } },
            Muted("The original dataset is not changed. New rows are marked as generated, and the dataset opens in Step 2 for the usual review.", 12) } });

        var view = new StackPanel { Spacing = 16, Children = { new StackPanel { Spacing = 2, Children = { Eyebrow("Enrich with AI"), title } }, settings, actions, results, saveCard } };

        EnrichOptions Options() => new(instructions.Text, double.IsNaN(per.Value) ? 2 : (int)per.Value, double.IsNaN(count.Value) ? 500 : (int)count.Value, "42", grade.IsChecked == true);

        void UpdateActions()
        {
            bool ready = data != null && model.SelectedIndex >= 0 && !running && gymOperation == null;
            trial.IsEnabled = ready && items.Count == 0;
            rest.IsEnabled = ready && items.Count > 0 && next < seeds.Length;
            stop.IsEnabled = running;
            int kept = items.Count(x => x.Keep);
            save.IsEnabled = !running && kept > 0;
            saveReason.Text = running ? "" : items.Count == 0 ? "Run a trial first." : kept == 0 ? "No rewrites are marked to keep." : $"{kept:N0} new conversation{(kept == 1 ? "" : "s")} will be added to {data?.Examples.Length:N0}.";
            model.IsEnabled = instructions.IsEnabled = per.IsEnabled = count.IsEnabled = grade.IsEnabled = !running && items.Count == 0;
            if (data != null && !running)
            {
                var options = Options();
                int planned = DatasetEnrich.Seeds(data, options).Length;
                plan.Text = $"{planned:N0} training conversation{(planned == 1 ? "" : "s")} × {options.PerConversation} = up to {planned * options.PerConversation:N0} new, in about {planned * (options.Grade ? 1 + options.PerConversation : 1):N0} model calls. Nothing leaves this computer."
                    + (items.Count > 0 ? " Start over to change these settings." : "");
            }
        }
        gymBusyListeners.Add(UpdateActions);

        void ShowItems()
        {
            list.Children.Clear();
            results.Visibility = items.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
            int kept = items.Count(x => x.Keep);
            summary.Text = $"Keeping {kept:N0} of {items.Count:N0}" + string.Concat(items.Where(x => x.Status != "Kept").GroupBy(x => x.Status).Select(g => $" · {g.Count():N0} {g.Key.ToLowerInvariant()}"));
            var shown = items.Where(x => filter.SelectedIndex switch { 1 => x.Keep, 2 => !x.Keep, _ => true }).ToList();
            // A long run is reviewed from its first 200; the counts above cover everything.
            foreach (var item in shown.Take(200))
            {
                var grid = new Grid { ColumnSpacing = 16 };
                grid.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new() { Width = new GridLength(200) });
                var original = new StackPanel { Spacing = 2, Children = { Eyebrow("Original"), Label(item.Original.Length > 600 ? item.Original[..600] + "…" : item.Original, 13) } };
                var rewrite = new StackPanel { Spacing = 2, Children = { Eyebrow("Rewrite"), Label(item.Rewrite.Length > 600 ? item.Rewrite[..600] + "…" : item.Rewrite, 13) } };
                var keep = BrandControl(new CheckBox { Content = "Keep", IsChecked = item.Keep });
                AutomationProperties.SetName(keep, "Keep this rewrite");
                keep.Click += (_, _) => { item.Keep = keep.IsChecked == true; DispatcherQueue.TryEnqueue(() => { ShowItems(); UpdateActions(); }); };
                var verdict = new StackPanel { Spacing = 4, Children = { Pill(item.Status + (item.Score is { } score ? $" · {score} of 5" : ""), item.Status == "Kept" ? GymTone.Accent : GymTone.Warn) } };
                if (item.Reason.Length > 0) verdict.Children.Add(Muted(item.Reason, 12));
                verdict.Children.Add(keep);
                Grid.SetColumn(rewrite, 1);
                Grid.SetColumn(verdict, 2);
                grid.Children.Add(original);
                grid.Children.Add(rewrite);
                grid.Children.Add(verdict);
                list.Children.Add(Surface(grid, item.Keep ? "GymSurfaceAltBrush" : "GymSurfaceBrush", 12, 12));
            }
            listNote.Text = shown.Count > 200 ? $"Showing the first 200 of {shown.Count:N0}." : "";
        }

        async Task Run(int howMany)
        {
            if (data is not { } dataset || model.SelectedIndex < 0 || running) return;
            var profile = models[model.SelectedIndex];
            var options = Options();
            if (items.Count == 0) { seeds = DatasetEnrich.Seeds(dataset, options); next = 0; }
            var batch = seeds.Skip(next).Take(howMany).ToArray();
            if (batch.Length == 0) return;
            string key = aiSessionKeys.GetValueOrDefault(profile.Id) ?? Store.Unprotect(profile.Secret);
            async Task<string> Ask(IReadOnlyList<(string Role, string Content)> messages, int maxTokens, CancellationToken ct)
            {
                var text = new StringBuilder();
                using var client = new LocalAiClient();
                AiMessage[] request = [.. messages.Select(m => new AiMessage(m.Role, m.Content))];
                var answer = await client.StreamChat(profile, key, request, await client.FitOutput(profile, key, request, maxTokens, ct), part => text.Append(part), ct);
                if (answer.ObservedModel is { } observed && observed != profile.Model) throw new InvalidDataException("The answer came from a different model than the one selected.");
                return text.ToString();
            }
            running = true;
            progress.Value = 0;
            progress.Visibility = Visibility.Visible;
            status.Text = $"Rewriting {batch.Length:N0} conversation{(batch.Length == 1 ? "" : "s")}…";
            UpdateActions();
            var queue = DispatcherQueue;
            int finished = 0;
            await GymRun(notify, async ct =>
            {
                // Each conversation is its own call, so stopping keeps everything written so far.
                foreach (int seed in batch)
                {
                    string[] earlier = [.. items.Where(x => x.Keep).Select(x => x.Rewrite)];
                    var written = await Task.Run(() => DatasetEnrich.Rewrite(dataset, [seed], options, Ask, null, ct, earlier), ct);
                    items.AddRange(written);
                    next++;
                    finished++;
                    queue.TryEnqueue(() => { progress.Value = (double)finished / batch.Length; status.Text = $"{finished:N0} of {batch.Length:N0} conversations rewritten"; });
                }
            });
            running = false;
            progress.Visibility = Visibility.Collapsed;
            status.Text = finished == batch.Length ? (next >= seeds.Length ? "All chosen conversations are rewritten." : $"{seeds.Length - next:N0} conversations left. Run the rest, or save what you have.") : $"Stopped after {finished:N0}. What was written is kept.";
            ShowItems();
            UpdateActions();
        }

        void Reset()
        {
            data = null;
            seeds = [];
            next = 0;
            items.Clear();
            status.Text = "";
            ShowItems();
        }

        void Open(GymDataset dataset)
        {
            Reset();
            data = dataset;
            title.Text = dataset.Name;
            name.Text = dataset.Name + " + rewrites";
            instructions.Text = DatasetEnrich.DefaultInstructions;
            models = AiModelChoices.For(Store.Read<List<AiEndpointProfile>>("ai-connections.json") ?? [], AiCapability.Chat);
            model.ItemsSource = models.Select(m => $"{m.Name} · {m.Model}").ToArray();
            model.SelectedIndex = models.Length > 0 ? 0 : -1;
            modelNote.Text = models.Length == 0 ? "No chat model is connected. Start a model or add a connection under Models & connections, then come back." : "A chat model you run on this computer. Stronger models write better rewrites.";
            int training = DatasetEnrich.Seeds(dataset, new("", Conversations: DatasetEnrich.MaxConversations)).Length;
            count.Maximum = Math.Max(1, training);
            count.Value = Math.Min(500, Math.Max(1, training));
            UpdateActions();
        }

        trial.Click += async (_, _) => await Run(DatasetEnrich.TrialSize);
        rest.Click += async (_, _) => await Run(int.MaxValue);
        stop.Click += (_, _) => gymOperation?.Cancel();
        filter.SelectionChanged += (_, _) => ShowItems();
        model.SelectionChanged += (_, _) => UpdateActions();
        per.ValueChanged += (_, _) => UpdateActions();
        count.ValueChanged += (_, _) => UpdateActions();
        grade.Click += (_, _) => UpdateActions();
        cancel.Click += (_, _) => { if (running) gymOperation?.Cancel(); Reset(); closed(); };
        save.Click += (_, _) =>
        {
            if (data is not { } dataset || model.SelectedIndex < 0) return;
            try
            {
                var enriched = DatasetEnrich.Build(dataset, items, name.Text);
                DatasetEnrich.Save(Store.Root, dataset, enriched, Options(), models[model.SelectedIndex].Model, items);
                Reset();
                saved(enriched);
            }
            catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException) { saveReason.Text = error.Message; }
        };
        return (view, Open);
    }
}
