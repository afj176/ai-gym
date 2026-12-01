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

    var scheme: ColorScheme? {
        switch appearance.theme { case "Light": return .light; case "Dark": return .dark; default: return nil }
    }

    func colors(for scheme: ColorScheme) -> GymColors {
        let palette = Brand.palette(appearance.palette)
        return GymColors(scheme == .dark ? palette?.dark ?? [:] : palette?.light ?? [:])
    }

    func update(_ change: (inout Appearance) -> Void) {
        change(&appearance)
        appearance.save()
        NSApp.appearance = scheme.map { $0 == .dark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua) } ?? nil
    }
}

/// Supplies the palette for the effective color scheme to every view below it.
struct Themed<Content: View>: View {
    @EnvironmentObject var theme: ThemeModel
    @Environment(\.colorScheme) var scheme
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        let colors = theme.colors(for: scheme)
        content
            .environment(\.gym, colors)
            .tint(colors.accent)
            .foregroundStyle(colors.ink)
            .transaction { if theme.appearance.reducedMotion { $0.animation = nil } }
    }
}
