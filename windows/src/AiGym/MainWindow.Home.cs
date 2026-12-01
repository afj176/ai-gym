using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace AiGym;

// Home points to the next step using the current local profile.
// Every figure comes from disk or from state the other pages already loaded; nothing is estimated.
public sealed partial class MainWindow
{
    Action? refreshGymHome;

    /// <summary>What is actually saved in the profile right now. A null count means "could not be read".</summary>
    sealed record GymInventory(int? Datasets, int? Examples, int? TrainingRuns, int? CompletedRuns, int? Connections, int? Comparisons, int? Experiments, int SkippedDatasets = 0);

    GymInventory ReadGymInventory()
    {
        static int? Try(Func<int> read)
        {
            try { return read(); }
            catch { return null; }
        }
        string root = Store.Root;
        GymDataset[]? datasets = null;
        int skipped = 0;
        try { (datasets, var unreadable) = GymDatasets.Load(root); skipped = unreadable.Length; } catch { }

        string training = Path.Combine(root, "agent-labs", "training");
        string[] runs = [];
        try { if (Directory.Exists(training)) runs = Directory.GetDirectories(training).Where(x => Guid.TryParse(Path.GetFileName(x), out _)).ToArray(); } catch { }

        return new(
            datasets?.Length,
            datasets?.Sum(x => x.Examples.Length),
            runs.Length,
            Try(() => runs.Count(x => TrainingRunState(x) == "Completed")),
            Try(() => (Store.Read<List<AiEndpointProfile>>("ai-connections.json") ?? []).Count),
            Try(() => Directory.Exists(Path.Combine(root, "comparisons")) ? Directory.GetFiles(Path.Combine(root, "comparisons"), "*.json").Length : 0),
            Try(() => Directory.Exists(Path.Combine(root, "agent-labs")) ? Directory.GetFiles(Path.Combine(root, "agent-labs"), "*.json").Length : 0),
            skipped);
    }

    Action<Guid>? selectCompareCandidate;

    /// <summary>A served model is tried by comparing it against another: open Compare with it as the candidate.</summary>
    void OpenModelInCompare(Guid profile)
    {
        Navigate("Compare");
        showCompareSetup?.Invoke();
        selectCompareCandidate?.Invoke(profile);
    }

    /// <summary>Reads the state word the training runtime last wrote for a run folder.</summary>
    static string TrainingRunState(string folder)
    {
        try
        {
            string path = Path.Combine(folder, "status.json");
            if (!File.Exists(path)) return "Not started";
            using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var json = JsonDocument.Parse(file);
            return json.RootElement.TryGetProperty("state", out var state) ? state.GetString() ?? "Unknown" : "Unknown";
        }
        catch { return "Unknown"; }
    }

    FrameworkElement BuildGymHome()
    {
        var headline = Heading("Train your first adapter", 29);
        var detail = Muted("Start with JSONL conversations you want your local model to learn from.", 14);
        string nextRoute = "Datasets";
        Guid? nextRun = null;
        var art = ScopePose("20-welcome", 206);
        art.HorizontalAlignment = HorizontalAlignment.Right;
        art.VerticalAlignment = VerticalAlignment.Center;
        var action = Button("Open Datasets", (_, _) =>
        {
            Navigate(nextRoute);
            if (nextRoute == "Training" && nextRun is Guid id) openTrainingRun?.Invoke(id);
        }, true);
        var heroCopy = Stack(headline, detail, Toolbar(action));
        heroCopy.Margin = new Thickness(0, 0, 164, 0);
        var hero = new Grid { Children = { heroCopy, art }, MinHeight = 138 };
        hero.SizeChanged += (_, _) =>
        {
            bool compact = hero.ActualWidth < 560;
            art.Width = compact ? 120 : 206;
            art.Height = art.Width * 2 / 3;
            heroCopy.Margin = new Thickness(0, 0, compact ? 92 : 164, 0);
            headline.FontSize = compact ? 24 : 29;
        };
        var resume = Surface(hero, "GymTintBrush", 12, 20);

        var data = Muted("Review examples and export a training bundle.");
        var training = Muted("Choose a local base model and a reviewed bundle.");
        var comparison = Muted("Read both answers against the same held-out prompt.");
        FrameworkElement Destination(string name, TextBlock line, string route, string link) =>
            FormGrid(560, Stack(Heading(name, 16), line), Button(link, (_, _) => Navigate(route)));
        var workflow = CardFrame(Stack(Heading("Your workflow", 20),
            Destination("Datasets", data, "Datasets", "Review data"),
            Destination("Training lab", training, "Training", "Open training"),
            Destination("Compare models", comparison, "Compare", "Open comparison")));
        var resources = Toolbar(Button("Models & connections", (_, _) => Navigate("Models")),
            Button("Agent lab", (_, _) => Navigate("Agent lab")));

        int reads = 0;
        async void Refresh()
        {
            int read = ++reads;
            (GymInventory Inventory, TrainingRunItem? Run) result;
            try { result = await Task.Run(() => (ReadGymInventory(), TrainingRuns().FirstOrDefault())); }
            catch { return; }
            if (read != reads) return;
            var (have, latest) = result;
            data.Text = have.Datasets is > 0 ? $"{have.Datasets:N0} saved · {have.Examples:N0} conversations" : "Review examples and export a training bundle.";
            training.Text = have.TrainingRuns is > 0 ? $"{have.TrainingRuns:N0} retained · {have.CompletedRuns:N0} completed" : "Choose a local base model and a reviewed bundle.";
            comparison.Text = have.Comparisons is > 0 ? $"{have.Comparisons:N0} saved comparisons" : "Read both answers against the same held-out prompt.";
            nextRun = latest?.Id;
            if (latest != null)
            {
                bool paused = latest.State == "Interrupted";
                headline.Text = paused ? "Pick up where you left off" : "Open your latest run";
                detail.Text = $"{latest.Base} · {(paused ? "Paused at checkpoint" : latest.State)}";
                action.Content = "Open run";
                nextRoute = "Training";
                PlayMascot(art, paused ? "15-resume" : latest.State switch
                {
                    "Completed" => "19-finish", "Training" or "Starting" or "Resuming" => "12-monitor-loss",
                    "Ready" => "10-ready-set", _ => "13-checkpoint"
                });
            }
            else if (have.Datasets is > 0)
            {
                headline.Text = "Set up your first run";
                detail.Text = "Use a reviewed bundle to train a local LoRA adapter.";
                action.Content = "Open Training lab";
                nextRoute = "Training";
                PlayMascot(art, "24-step-onto-card");
            }
        }
        refreshGymHome = Refresh;
        var home = Stack(resume, workflow, resources);
        home.Spacing = 16;
        return PageLayout("Home", "Your datasets, local models and adapter experiments.", VerticalScroll(home));
    }
}
