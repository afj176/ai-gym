using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace AiGym;

public sealed partial class MainWindow
{
    ThemeSwitch? appearanceMode;
    ThemeSwitch? settingsMode;

    ThemeSwitch BuildThemeSwitch(bool compact)
    {
        var control = new ThemeSwitch(root.RequestedTheme, segment => BrandControl(segment), compact)
        {
            Width = compact ? double.NaN : 144,
            HorizontalAlignment = compact ? HorizontalAlignment.Stretch : HorizontalAlignment.Left,
            Margin = compact ? new Thickness(12, 4, 12, 10) : new Thickness(0)
        };
        control.Changed += async chosen =>
        {
            try
            {
                SaveAppearance(preferences with { Theme = chosen.ToString() });
                root.RequestedTheme = chosen;
            }
            catch (Exception error) { await Notice("Appearance could not be saved", error.Message); }
            appearanceMode?.Display(root.RequestedTheme);
            settingsMode?.Display(root.RequestedTheme);
        };
        return control;
    }

    void SaveAppearance(AppPreferences next)
    {
        if (!preferencesReadable) throw new InvalidDataException("Repair appearance.json before changing appearance.");
        Store.Write("appearance.json", next);
        preferences = next;
    }

    FrameworkElement BuildAppearance()
    {
        settingsMode = BuildThemeSwitch(compact: false);
        var reduced = BrandControl(new ToggleSwitch { Header = "Reduce app motion", IsOn = preferences.ReducedMotion });
        bool restoring = false;
        reduced.Toggled += async (_, _) =>
        {
            if (restoring) return;
            try { SaveAppearance(preferences with { ReducedMotion = reduced.IsOn }); }
            catch (Exception error)
            {
                restoring = true;
                reduced.IsOn = preferences.ReducedMotion;
                restoring = false;
                await Notice("Appearance could not be saved", error.Message);
            }
        };

        bool applyingPalette = false;
        var choices = new List<(GymPalette Palette, ToggleButton Button)>();
        foreach (var palette in GymTheme.Palettes)
        {
            var chips = new Grid { ColumnSpacing = 8 };
            foreach (var (mode, colors) in new[] { ("Light", palette.Light), ("Dark", palette.Dark) })
            {
                var strip = new Border { Background = GymTheme.Brush(colors.Accent), Width = 5, CornerRadius = new CornerRadius(3) };
                var label = new TextBlock { Text = mode, Foreground = GymTheme.Brush(colors.Ink), FontSize = 12 };
                var swatch = new Border { Padding = new Thickness(8), CornerRadius = new CornerRadius(6),
                    Background = GymTheme.Brush(colors.Canvas), Child = Row(strip, label) };
                int index = chips.ColumnDefinitions.Count;
                chips.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
                Grid.SetColumn(swatch, index);
                chips.Children.Add(swatch);
            }
            var choice = BrandControl(new ToggleButton
            {
                Content = Stack(Heading(palette.Name, 17), Muted(palette.Description), chips),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                CornerRadius = new CornerRadius(10), Padding = new Thickness(12)
            });
            // The card content has its own theme-aware text brushes.
            foreach (string key in new[] { "Light", "Default" })
            {
                var source = (ResourceDictionary)Application.Current.Resources.ThemeDictionaries[key];
                var resources = (ResourceDictionary)choice.Resources.ThemeDictionaries[key];
                foreach (var name in new[] { "ToggleButtonBackgroundChecked", "ToggleButtonBackgroundCheckedPointerOver", "ToggleButtonBackgroundCheckedPressed" })
                    resources[name] = source["GymTintBrush"];
                foreach (var name in new[] { "ToggleButtonBorderBrushChecked", "ToggleButtonBorderBrushCheckedPointerOver", "ToggleButtonBorderBrushCheckedPressed" })
                    resources[name] = source["GymAccentBrush"];
            }
            choice.IsChecked = GymTheme.Find(preferences.Palette) == palette;
            AutomationProperties.SetName(choice, palette.Name + " palette");
            choices.Add((palette, choice));
            choice.Checked += async (_, _) =>
            {
                if (applyingPalette || GymTheme.Find(preferences.Palette) == palette) return;
                try
                {
                    SaveAppearance(preferences with { Palette = palette.Name });
                    GymTheme.Apply(palette.Name);
                    ApplyTheme();
                }
                catch (Exception error) { await Notice("Appearance could not be saved", error.Message); }
                applyingPalette = true;
                foreach (var (item, button) in choices) button.IsChecked = GymTheme.Find(preferences.Palette) == item;
                applyingPalette = false;
            };
            choice.Click += (_, _) => { if (GymTheme.Find(preferences.Palette) == palette) choice.IsChecked = true; };
        }

        var perch = ScopePose("04-sit-on-tab", 120);
        perch.HorizontalAlignment = HorizontalAlignment.Right;
        perch.VerticalAlignment = VerticalAlignment.Top;
        var modeCard = new Grid { Children = { CardFrame(Stack(Heading("Color mode", 19), settingsMode)), perch } };
        perch.Margin = new Thickness(0, -60, 20, 0);
        modeCard.Margin = new Thickness(0, 60, 0, 0);
        var page = Stack(modeCard,
            FlowGrid(220, choices.Select(x => (FrameworkElement)x.Button).ToArray()),
            CardFrame(reduced));
        return PageLayout("Appearance", "Choose a palette and how AI Gym follows Windows.", VerticalScroll(page));
    }
}
