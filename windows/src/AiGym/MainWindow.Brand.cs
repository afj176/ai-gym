using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.UI;
using Windows.UI.ViewManagement;

namespace AiGym;

public sealed partial class MainWindow
{
    static readonly UISettings brandSystemColors = new();
    static void BrandAccent(Button button)
    {
        GymTheme.Attach(button);
        void Dim() => button.Opacity = button.IsEnabled ? 1 : .55;
        button.IsEnabledChanged += (_, _) => Dim();
        Dim();
    }

    static T BrandControl<T>(T control) where T : FrameworkElement
    {
        GymTheme.Attach(control);
        return control;
    }

    /// <summary>Scope's poses, named by the moment each one marks. Keep in step with shared/brand/scope.json.</summary>
    internal static readonly string[] ScopePoses =
    [
        "01-peek-over", "02-lean-left", "03-look-up", "04-sit-on-tab", "05-hang-below",
        "06-tap-next", "07-drop-example", "08-sort-samples", "09-inspect-sample", "10-ready-set",
        "11-tune-dial", "12-monitor-loss", "13-checkpoint", "14-pause", "15-resume",
        "16-compare", "17-connect", "18-review-plan", "19-finish", "20-welcome",
        "21-peek-around-right", "22-brace-card-side", "23-hold-card-up", "24-step-onto-card", "25-check-gpu-fit",
        "26-install-runtime", "27-receive-download", "28-flag-sample", "29-measure-context", "30-first-token"
    ];

    static BitmapImage BrandImage(string relative, int decodeWidth = 0)
    {
        var image = new BitmapImage(new Uri("ms-appx:///Assets/Brand/" + relative));
        if (decodeWidth > 0) { image.DecodePixelType = DecodePixelType.Logical; image.DecodePixelWidth = decodeWidth; }
        return image;
    }

    static Image ScopePose(string pose, double width) => new()
    {
        Width = width, Height = width * 2 / 3, Stretch = Stretch.Uniform, IsHitTestVisible = false,
        Source = BrandImage("scope/" + pose + ".png", (int)Math.Ceiling(width * 2))
    };

    static Image Mascot(string pose, double size) => ScopePose(pose, size * 1.5);

    static void PlayMascot(Image image, string pose, bool animate = false)
    {
        image.Source = BrandImage("scope/" + pose + ".png", (int)Math.Ceiling(image.Width * 2));
        if (animate && AnimationsEnabled()) Fluent.Appear(image, 5);
    }

    /// <summary>One character moment plus a plain statement of what is missing and what to do next.</summary>
    static (FrameworkElement View, Image Art, TextBlock Title, TextBlock Body) EmptyState(string pose, string title, string body, params UIElement[] actions)
    {
        var art = Mascot(pose, 132);
        var heading = Heading(title, 20);
        heading.TextAlignment = TextAlignment.Center;
        heading.HorizontalAlignment = HorizontalAlignment.Center;
        var detail = Muted(body, 13.5);
        detail.TextAlignment = TextAlignment.Center;
        detail.HorizontalAlignment = HorizontalAlignment.Center;
        detail.MaxWidth = 520;
        var panel = new StackPanel { Spacing = 10, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(12, 20, 12, 20), Children = { art, heading, detail } };
        if (actions.Length > 0)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 6, 0, 0) };
            foreach (var action in actions) row.Children.Add(action);
            panel.Children.Add(row);
        }
        return (panel, art, heading, detail);
    }

    FrameworkElement BrandHeader()
    {
        var badge = new Image { Width = 24, Height = 24, Source = BrandImage("scope-icon.png", 48), IsHitTestVisible = false };
        var name = Label("AI Gym", 14);
        name.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        name.VerticalAlignment = VerticalAlignment.Center;
        try { AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "Brand", "app.ico")); } catch { }
        return new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8,
            Margin = new Thickness(2, 0, 16, 0), VerticalAlignment = VerticalAlignment.Center, Children = { badge, name } };
    }
}
