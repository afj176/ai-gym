import Foundation

/// Scope, the five palettes and appearance preferences, read from shared/brand (Resources/brand in the app).
public struct Palette: Identifiable, Sendable {
    public let name, description: String
    public let light, dark: [String: String]
    public var id: String { name }
}

public enum Brand {
    public static var folder: URL {
        let env = ProcessInfo.processInfo.environment
        var candidates: [URL] = []
        if let dir = env["AIGYM_BRAND_DIR"] { candidates.append(URL(fileURLWithPath: dir)) }
        if let resources = Bundle.main.resourceURL { candidates.append(resources.appendingPathComponent("brand")) }
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { folder.deleteLastPathComponent() }
        candidates.append(folder.appendingPathComponent("shared/brand"))
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("../shared/brand"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("scope.json").path) } ?? candidates.last!
    }

    public static let scope: JSON = (try? Store.readJSON(folder.appendingPathComponent("scope.json"))) ?? .object([])

    public static let moments: [String: String] = {
        var table: [String: String] = [:]
        for pose in scope["poses"]?.array ?? [] {
            guard let file = pose["file"]?.string else { continue }
            for moment in pose["moments"]?.array ?? [] { if let m = moment.string { table[m] = file } }
        }
        return table
    }()

    public static var poses: [String] { (scope["poses"]?.array ?? []).compactMap { $0["file"]?.string } }

    public static func poseURL(_ pose: String) -> URL { folder.appendingPathComponent("scope/\(pose).png") }

    public static func momentURL(_ moment: String) -> URL { poseURL(moments[moment] ?? moments["home.welcome"] ?? "20-welcome") }

    public static var iconURL: URL { folder.appendingPathComponent(scope["icon"]?.string ?? "scope-icon.png") }

    public static func trainingMoment(_ state: String) -> String {
        ["Ready", "Interrupted", "Resuming", "Training", "Starting", "Completed", "Error"].contains(state) ? "training.state.\(state)" : "training.state.other"
    }

    public static let palettes: [Palette] = {
        let data = (try? Store.readJSON(folder.appendingPathComponent("palettes.json"))) ?? .object([])
        return (data["palettes"]?.array ?? []).map { p in
            func colors(_ key: String) -> [String: String] { Dictionary((p[key]?.pairs ?? []).compactMap { k, v in v.string.map { (k, $0) } }, uniquingKeysWith: { a, _ in a }) }
            return Palette(name: p["name"]?.string ?? "", description: p["description"]?.string ?? "", light: colors("light"), dark: colors("dark"))
        }
    }()

    public static func palette(_ name: String?) -> Palette? { palettes.first { $0.name == name } ?? palettes.first }
}

/// appearance.json, shared with Windows (AppPreferences). Theme is Default (follow the system), Light or Dark.
public struct Appearance: Equatable, Sendable {
    public var theme: String = "Default"
    public var palette: String = "Studio"
    public var reducedMotion = false
    var extra: JSON = .object([("FontSize", 14), ("Window", .null)])

    public init() {}

    public static func load() -> Appearance {
        var value = Appearance()
        let loaded: JSON? = (try? Store.read("appearance.json")) ?? nil
        guard let raw = loaded, raw.pairs != nil else { return value }
        value.extra = raw
        if let theme = raw["Theme"]?.string, ["Default", "Light", "Dark"].contains(theme) { value.theme = theme }
        value.palette = Brand.palette(raw["Palette"]?.string)?.name ?? "Studio"
        value.reducedMotion = raw["ReducedMotion"]?.bool ?? false
        return value
    }

    /// Keeps fields this client does not use (FontSize, Window) so Windows reads its own values back.
    public func save() {
        var value = extra.setting("Theme", .string(theme)).setting("ReducedMotion", .bool(reducedMotion)).setting("Palette", .string(palette))
        for key in ["FontSize", "Window"] where value[key] == nil { value = value.setting(key, key == "FontSize" ? 14 : .null) }
        let order = ["Theme", "FontSize", "ReducedMotion", "Window", "Palette"]
        let pairs = value.pairs ?? []
        let ordered = order.compactMap { key in pairs.first { $0.0 == key } } + pairs.filter { !order.contains($0.0) }
        try? Store.write("appearance.json", .object(ordered))
    }
}
