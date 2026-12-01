using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace AiGym;

internal sealed record GymColors(string Canvas, string Chrome, string Panel, string Raised, string Ink,
    string Muted, string Border, string Accent, string OnAccent, string Tint, string HeldOut, string Success, string Warning);

internal sealed record GymPalette(string Name, string Description, GymColors Light, GymColors Dark);

internal static class GymTheme
{
    internal static readonly GymPalette[] Palettes =
    [
        new("Studio", "Porcelain, graphite and cobalt",
            new("#F3F4F7", "#E9ECF2", "#FFF", "#F6F7FB", "#191E2B", "#505A6F", "#DCE1EB", "#354ED2", "#FFF", "#E9EDFF", "#9D3B26", "#15664B", "#91500D"),
            new("#11141C", "#171B25", "#1C2230", "#242C3D", "#F3F5FF", "#B2BDD6", "#363F55", "#A5B3FF", "#111638", "#2D365E", "#FFAE87", "#83DFBB", "#FFC072")),
        new("Ember", "Clay, copper and sea glass",
            new("#F7EEE7", "#F1E3D8", "#FFFAF5", "#F9EEE4", "#37211B", "#6E4E40", "#E6D0C1", "#9C3B26", "#FFF", "#FAE2D7", "#166860", "#176448", "#854600"),
            new("#221712", "#2B1C17", "#35251F", "#402E26", "#FFF0E7", "#D8B9A9", "#62463A", "#FFA98A", "#321A13", "#573226", "#8CDCC7", "#95E1B0", "#FFCA83")),
        new("Ultraviolet", "Iris, aubergine and orchid",
            new("#F3EFFA", "#ECE4F7", "#FFFAFF", "#F5EEFB", "#281B3B", "#645475", "#E0D4EB", "#6938BB", "#FFF", "#EEE1FF", "#A53B6A", "#15664B", "#875018"),
            new("#191326", "#211730", "#2D2040", "#38294D", "#FAF1FF", "#CEBADF", "#514064", "#C9AAFF", "#28183E", "#493367", "#FF9FC9", "#8BE2B9", "#FFD282")),
        new("Alpine", "Glacier white, fir and amber",
            new("#ECF3F0", "#E1EBE7", "#FBFFFD", "#EFF7F3", "#152D29", "#45645B", "#D1E3DA", "#186654", "#FFF", "#DAEEE5", "#974B20", "#185C3E", "#89460D"),
            new("#10211E", "#142A24", "#1C352D", "#254238", "#EFFCF4", "#B1D0C0", "#3C5C50", "#88DFBA", "#143128", "#2C5345", "#FFD190", "#A6E5B9", "#FFCB85")),
        new("Phosphor", "Olive charcoal, chartreuse and lilac",
            new("#F0F2E8", "#E6EADE", "#FCFDF7", "#F2F5E9", "#242A18", "#515C3E", "#D8DFCB", "#4B600D", "#FFF", "#E7EFCB", "#70459C", "#306332", "#854900"),
            new("#171A12", "#1D2117", "#272D1F", "#303827", "#F1F8E6", "#C0CBAE", "#46523A", "#CFF080", "#232A13", "#3D4B26", "#D8B5FF", "#B8E8A2", "#FFD189"))
    ];

    static GymPalette current = Palettes[0];
    internal static event Action? Changed;
    internal static GymColors Colors(bool dark) => dark ? current.Dark : current.Light;
    internal static GymPalette Find(string? name) => Palettes.FirstOrDefault(p => p.Name == name) ?? Palettes[0];

    internal static Color Color(string hex)
    {
        string value = hex.Length == 4 ? string.Concat(hex.Skip(1).Select(c => new string(c, 2))) : hex[1..];
        uint rgb = Convert.ToUInt32(value, 16);
        return Windows.UI.Color.FromArgb(value.Length == 8 ? (byte)(rgb >> 24) : (byte)255,
            (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb);
    }

    internal static SolidColorBrush Brush(string hex) => new(Color(hex));

    internal static void Apply(string? name)
    {
        current = Find(name);
        foreach ((string key, GymColors colors) in new[] { ("Light", current.Light), ("Default", current.Dark) })
        {
            var dictionary = (ResourceDictionary)Application.Current.Resources.ThemeDictionaries[key];
            var roles = new Dictionary<string, string>
            {
                ["GymPageBrush"] = colors.Canvas, ["GymChromeBrush"] = colors.Chrome,
                ["GymSurfaceBrush"] = colors.Panel, ["GymSurfaceAltBrush"] = colors.Raised,
                ["GymInkBrush"] = colors.Ink, ["GymMutedBrush"] = colors.Muted,
                ["GymAccentBrush"] = colors.Accent, ["GymOnAccentBrush"] = colors.OnAccent,
                ["GymBorderBrush"] = colors.Border, ["GymStrongBorderBrush"] = colors.Muted,
                ["GymTintBrush"] = colors.Tint, ["GymHoverBrush"] = colors.Raised, ["GymPressedBrush"] = colors.Tint,
                ["GymWarnBrush"] = colors.Warning, ["GymWarnTintBrush"] = colors.Raised,
                ["GymDangerBrush"] = key == "Light" ? "#A3302B" : "#FFA59E",
                ["GymDangerTintBrush"] = colors.Raised, ["GymHeldOutBrush"] = colors.HeldOut,
                ["GymSuccessBrush"] = colors.Success
            };
            foreach (var role in roles) Set(dictionary, role.Key, role.Value);
            foreach (string resource in AccentFills) Set(dictionary, resource, colors.Accent);
            foreach (string resource in AccentForegrounds) Set(dictionary, resource, colors.OnAccent);
            Set(dictionary, "NavigationViewContentBackground", colors.Canvas);
            Set(dictionary, "NavigationViewContentGridBorderBrush", colors.Border);
        }
        Changed?.Invoke();
    }

    static readonly string[] AccentFills = [
        "AccentButtonBackground", "AccentButtonBackgroundPointerOver", "AccentButtonBackgroundPressed",
        "AccentFillColorDefaultBrush", "AccentFillColorSecondaryBrush", "AccentFillColorTertiaryBrush",
        "AccentTextFillColorPrimaryBrush", "NavigationViewSelectionIndicatorForeground",
        "ToggleButtonBackgroundChecked", "ToggleButtonBackgroundCheckedPointerOver", "ToggleButtonBackgroundCheckedPressed",
        "ListViewItemSelectionIndicatorBrush", "ProgressBarForeground", "ProgressRingForegroundThemeBrush",
        "CheckBoxCheckBackgroundFillChecked", "CheckBoxCheckBackgroundStrokeChecked",
        "CheckBoxCheckBackgroundFillIndeterminate", "CheckBoxCheckBackgroundStrokeIndeterminate", "TextControlBorderBrushFocused"
    ];
    static readonly string[] AccentForegrounds = [
        "AccentButtonForeground", "AccentButtonForegroundPointerOver", "AccentButtonForegroundPressed",
        "ToggleButtonForegroundChecked", "ToggleButtonForegroundCheckedPointerOver", "ToggleButtonForegroundCheckedPressed",
        "CheckBoxCheckGlyphForegroundChecked", "TextOnAccentFillColorPrimaryBrush"
    ];

    internal static void Attach(FrameworkElement element)
    {
        // Share palette brushes across native templates so an in-place palette change repaints mounted controls.
        foreach (string key in new[] { "Light", "Default" })
        {
            var source = (ResourceDictionary)Application.Current.Resources.ThemeDictionaries[key];
            var target = new ResourceDictionary();
            foreach (string name in AccentFills.Concat(AccentForegrounds))
                target[name] = source[name];
            if (element is Microsoft.UI.Xaml.Controls.NavigationView)
                foreach (string name in new[] { "NavigationViewContentBackground", "NavigationViewContentGridBorderBrush" })
                    target[name] = source[name];
            element.Resources.ThemeDictionaries[key] = target;
        }
        element.Resources.ThemeDictionaries["HighContrast"] = new ResourceDictionary();
    }

    internal static void Set(ResourceDictionary dictionary, string key, string color)
    {
        if (dictionary.TryGetValue(key, out var resource) && resource is SolidColorBrush brush)
            brush.Color = Color(color);
        else dictionary[key] = Brush(color);
    }
}
