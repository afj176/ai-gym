using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
namespace AiGym;

public sealed partial class MainWindow
{
    async Task<ContentDialogResult> ModelLaunchChoice(string title, string message, string primary, string secondary = "")
    {
        if (dialogOpen) return ContentDialogResult.None;
        dialogOpen = true;
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = root.XamlRoot,
                RequestedTheme = root.RequestedTheme,
                Title = title,
                Content = new ScrollViewer
                {
                    MaxHeight = 340,
                    Content = new TextBlock
                    {
                        Text = message,
                        TextWrapping = TextWrapping.Wrap,
                        IsTextSelectionEnabled = true
                    }
                },
                PrimaryButtonText = primary,
                SecondaryButtonText = secondary,
                CloseButtonText = "Cancel",
                DefaultButton = ContentDialogButton.Primary
            };
            return await dialog.ShowAsync();
        }
        finally { dialogOpen = false; }
    }

    async Task<bool> OfferModelCpuRetry(string detail) =>
        await ModelLaunchChoice("Try this model on CPU?",
            "CPU inference uses system RAM and may take longer.\n\n" + detail, "Start on CPU") == ContentDialogResult.Primary;

    async Task Notice(string title, string message)
    {
        if (dialogOpen) { status.Text = message; return; } dialogOpen = true;
        try { await new ContentDialog { XamlRoot = root.XamlRoot, Title = title, Content = new ScrollViewer { Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, MaxHeight = 500 }, CloseButtonText = "Close", RequestedTheme = root.RequestedTheme }.ShowAsync(); } finally { dialogOpen = false; }
    }
}







