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
    /// Where the window was (SavedWindowPlacement on Windows), restored at the next launch.
    public var window: SavedWindowPlacement?
    /// Set when appearance.json exists but could not be read ("Appearance could not be read: …"). The file is kept as it
    /// is and nothing is saved over it until it is repaired, as Windows does (preferencesReadable).
    public private(set) var readError: String?
    var extra: JSON = .object([("FontSize", 14), ("Window", .null)])

    public init() {}

    public static let repairMessage = "Repair appearance.json before changing appearance."

    /// The shape AppPreferences deserializes; anything else makes the file unreadable rather than silently reset.
    static func shape(_ raw: JSON) -> String? {
        guard raw.pairs != nil else { return "The file does not hold appearance settings." }
        for key in ["Theme", "Palette"] { if let v = raw[key], !v.isNull, v.string == nil { return "\(key) must be text." } }
        if let v = raw["FontSize"], v.double == nil { return "FontSize must be a number." }
        if let v = raw["ReducedMotion"], v.bool == nil { return "ReducedMotion must be true or false." }
        if let v = raw["Window"], !v.isNull, SavedWindowPlacement(v) == nil { return "Window must hold X, Y, Width and Height." }
        return nil
    }

    public static func load() -> Appearance {
        var value = Appearance()
        switch Store.profile("appearance.json", shape: shape) {
        case .missing: return value
        case let .unreadable(problem): value.readError = "Appearance could not be read: " + problem; return value
        case let .value(raw):
            value.extra = raw
            if let theme = raw["Theme"]?.string, ["Default", "Light", "Dark"].contains(theme) { value.theme = theme }
            value.palette = Brand.palette(raw["Palette"]?.string)?.name ?? "Studio"
            value.reducedMotion = raw["ReducedMotion"]?.bool ?? false
            value.window = raw["Window"].flatMap(SavedWindowPlacement.init)
            return value
        }
    }

    /// Keeps fields this client does not use (FontSize) so Windows reads its own values back. Refuses while the file
    /// that was found at launch could not be read, or the file on disk has since become unreadable.
    public func save() throws {
        if readError != nil || Store.profile("appearance.json", shape: Appearance.shape).error != nil { throw LabError(Appearance.repairMessage) }
        var value = extra.setting("Theme", .string(theme)).setting("ReducedMotion", .bool(reducedMotion)).setting("Palette", .string(palette))
            .setting("Window", window?.json ?? .null)
        for key in ["FontSize", "Window"] where value[key] == nil { value = value.setting(key, key == "FontSize" ? 14 : (window?.json ?? .null)) }
        let order = ["Theme", "FontSize", "ReducedMotion", "Window", "Palette"]
        let pairs = value.pairs ?? []
        let ordered = order.compactMap { key in pairs.first { $0.0 == key } } + pairs.filter { !order.contains($0.0) }
        try Store.write("appearance.json", .object(ordered))
    }

    /// Saves the window placement with the appearance choice; an unreadable appearance file is left untouched
    /// (SavePlacement). Placement is a convenience, so a failure is not reported.
    public func savePlacement() {
        guard readError == nil, window != nil else { return }
        try? save()
    }
}

/// SavedWindowPlacement: the window's restored frame in screen points (top-left origin, as Windows stores it) and whether it
/// was maximized (zoomed). While maximized the restored frame is kept, so un-maximizing lands in the old place.
public struct SavedWindowPlacement: Equatable, Sendable {
    public var x, y, width, height: Int
    public var maximized: Bool

    public init(x: Int, y: Int, width: Int, height: Int, maximized: Bool = false) {
        self.x = x; self.y = y; self.width = width; self.height = height; self.maximized = maximized
    }

    init?(_ json: JSON) {
        guard json.pairs != nil, let x = json["X"]?.int, let y = json["Y"]?.int, let w = json["Width"]?.int, let h = json["Height"]?.int else { return nil }
        if let m = json["Maximized"], m.bool == nil { return nil }
        self.init(x: x, y: y, width: w, height: h, maximized: json["Maximized"]?.bool ?? false)
    }

    var json: JSON { .object([("X", .int(x)), ("Y", .int(y)), ("Width", .int(width)), ("Height", .int(height)), ("Maximized", .bool(maximized))]) }

    /// RestorePlacement only reuses a saved frame larger than 400 × 300 that still lies on a display.
    public func restorable(on screens: [(x: Int, y: Int, width: Int, height: Int)]) -> Bool {
        guard width > 400, height > 300 else { return false }
        return screens.contains { s in x < s.x + s.width && x + width > s.x && y < s.y + s.height && y + height > s.y }
    }

    /// TrackPlacement: a move or resize records the new frame; while maximized the previous restored frame is kept and
    /// only marked maximized; a minimized window records nothing.
    public static func tracked(_ previous: SavedWindowPlacement?, frame: (x: Int, y: Int, width: Int, height: Int), maximized: Bool, minimized: Bool) -> SavedWindowPlacement? {
        if minimized { return previous }
        if maximized, var kept = previous { kept.maximized = true; return kept }
        return SavedWindowPlacement(x: frame.x, y: frame.y, width: frame.width, height: frame.height, maximized: maximized)
    }
}
