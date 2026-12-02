import AiGymCore
import AppKit
import SwiftUI

extension Color {
    init(hex: String) {
        let value = UInt64(hex.dropFirst(), radix: 16) ?? 0
        self.init(.sRGB, red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255, opacity: 1)
    }
}

/// The palette roles from shared/brand/palettes.json, resolved for the current light or dark appearance.
struct GymColors {
    let canvas, chrome, panel, raised, ink, muted, border, accent, onAccent, tint, heldOut, success, warning, danger: Color

    init(canvas: Color, chrome: Color, panel: Color, raised: Color, ink: Color, muted: Color, border: Color, accent: Color, onAccent: Color,
         tint: Color, heldOut: Color, success: Color, warning: Color, danger: Color) {
        self.canvas = canvas; self.chrome = chrome; self.panel = panel; self.raised = raised; self.ink = ink; self.muted = muted
        self.border = border; self.accent = accent; self.onAccent = onAccent; self.tint = tint; self.heldOut = heldOut
        self.success = success; self.warning = warning; self.danger = danger
    }

    /// macOS "Increase contrast": the brand palette steps aside for the system's own colours, as Windows high-contrast
    /// themes replace the brand brushes (Fluent.FollowContrast, ChartView.HighContrastSurface). These colours follow
    /// light, dark and the increased-contrast variants by themselves.
    static let system = GymColors(
        canvas: Color(nsColor: .windowBackgroundColor), chrome: Color(nsColor: .windowBackgroundColor),
        panel: Color(nsColor: .controlBackgroundColor), raised: Color(nsColor: .textBackgroundColor),
        ink: Color(nsColor: .labelColor), muted: Color(nsColor: .secondaryLabelColor), border: Color(nsColor: .secondaryLabelColor),
        accent: Color(nsColor: .controlAccentColor), onAccent: Color(nsColor: .alternateSelectedControlTextColor),
        tint: Color(nsColor: .unemphasizedSelectedContentBackgroundColor), heldOut: Color(nsColor: .systemPurple),
        success: Color(nsColor: .systemGreen), warning: Color(nsColor: .systemOrange), danger: Color(nsColor: .systemRed))

    init(_ values: [String: String]) {
        func c(_ key: String) -> Color { Color(hex: values[key] ?? "#808080") }
        canvas = c("canvas"); chrome = c("chrome"); panel = c("panel"); raised = c("raised"); ink = c("ink"); muted = c("muted")
        border = c("border"); accent = c("accent"); onAccent = c("onAccent"); tint = c("tint"); heldOut = c("heldOut")
        success = c("success"); warning = c("warning"); danger = c("danger")
    }

    func tone(_ state: String) -> Color {
        switch state {
        case "Completed", "Passed": return success
        case "Ready", "Training", "Running", "AwaitingReview": return accent
        case "Interrupted", "Paused", "Cancelled", "SetupRequired": return warning
        case "Failed", "Error": return danger
        default: return muted
        }
    }
}

private struct GymColorsKey: EnvironmentKey {
    static let defaultValue = GymColors(Brand.palettes.first?.light ?? [:])
}

extension EnvironmentValues {
    var gym: GymColors {
        get { self[GymColorsKey.self] }
        set { self[GymColorsKey.self] = newValue }
    }
}

/// Applies appearance.json: follow the system or force Light/Dark, one of five palettes, reduced motion.
@MainActor
final class ThemeModel: ObservableObject {
    @Published var appearance = Appearance.load()
    /// Why the last change could not be saved ("Appearance could not be saved"); the change is not applied.
    @Published var saveError: String?
    /// The window's placement as it moves; kept out of `appearance` so dragging the window does not redraw every view,
    /// and saved with the appearance (on every appearance change and when the window closes).
    lazy var window: SavedWindowPlacement? = appearance.window

    /// SavePlacement: an unreadable appearance.json is left untouched.
    func savePlacement() {
        var current = appearance
        current.window = window
        current.savePlacement()
    }

    var scheme: ColorScheme? {
        switch appearance.theme { case "Light": return .light; case "Dark": return .dark; default: return nil }
    }

    func colors(for scheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> GymColors {
        if contrast == .increased { return .system }
        let palette = Brand.palette(appearance.palette)
        return GymColors(scheme == .dark ? palette?.dark ?? [:] : palette?.light ?? [:])
    }

    /// Saves first and applies only what was saved, as Windows' SaveAppearance does; an unreadable appearance.json
    /// refuses every change until it is repaired.
    func update(_ change: (inout Appearance) -> Void) {
        var next = appearance
        change(&next)
        next.window = window
        do { try next.save() } catch { saveError = describe(error); objectWillChange.send(); return }
        appearance = next
        NSApp.appearance = scheme.map { $0 == .dark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua) } ?? nil
    }
}

/// Supplies the palette for the effective color scheme to every view below it.
/// With macOS "Increase contrast" on, the system colours replace the palette; motion stops when this app's reduced-motion
/// choice, macOS "Reduce motion" or increased contrast asks for it, as Windows checks its own setting and high contrast.
struct Themed<Content: View>: View {
    @EnvironmentObject var theme: ThemeModel
    @Environment(\.colorScheme) var scheme
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.accessibilityReduceMotion) var systemReduceMotion
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        let colors = theme.colors(for: scheme, contrast: contrast)
        let still = theme.appearance.reducedMotion || systemReduceMotion || contrast == .increased
        content
            .environment(\.gym, colors)
            .tint(colors.accent)
            .foregroundStyle(colors.ink)
            .transaction { if still { $0.animation = nil } }
    }
}
