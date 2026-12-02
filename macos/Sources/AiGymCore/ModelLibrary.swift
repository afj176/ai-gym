import Foundation

/// A folder the library scans (ModelLocation on Windows).
public struct ModelLocation: Hashable, Sendable {
    public let name, path: String
    public let custom: Bool
    public init(name: String, path: String, custom: Bool = false) { self.name = name; self.path = path; self.custom = custom }
}

/// One scan's result (ModelInventory on Windows): models plus what the scan could not read and whether it stopped at a limit.
public struct ModelInventory: Sendable {
    public let models: [LocalModel]
    public let notes: [String]
    public let filesSeen: Int
    public let limited: Bool
    public let cancelled: Bool
    /// macOS privacy controls refused a folder (Windows: links blocked for an installer-launched app).
    public let redirectionBlocked: Bool
    public let at: Date
    public init(models: [LocalModel], notes: [String], filesSeen: Int, limited: Bool, cancelled: Bool = false, redirectionBlocked: Bool = false, at: Date = Date()) {
        self.models = models; self.notes = notes; self.filesSeen = filesSeen; self.limited = limited
        self.cancelled = cancelled; self.redirectionBlocked = redirectionBlocked; self.at = at
    }
}

/// ModelStartupPhase: what Start & connect is doing, shown as Inspect → Load → Check → Ready.
public enum ModelStartupPhase: Int, Sendable, CaseIterable {
    case inspecting = 0, loading, checking, ready
    public static let labels = ["Inspect", "Load", "Check", "Ready"]
    public var label: String { Self.labels[rawValue] }
    /// The phase as Windows names it in the startup detail ("Loading · model").
    public var name: String { ["Inspecting", "Loading", "Checking", "Ready"][rawValue] }
}

/// The startup panel under the library (startupHud on Windows): stage rail, detail, elapsed time.
public struct StartupProgress: Equatable, Sendable {
    public var stage = 0
    /// Every stage is complete (the model is ready).
    public var complete = false
    /// The stage that failed or stopped, with its label ("Load failed", "Check stopped").
    public var failedLabel: String?
    public var detail = ""
    public var startedAt: Date
    /// When startup finished or failed; the elapsed clock stops there.
    public var endedAt: Date?
    public var running = true
    public init(model: String, at: Date = Date()) { startedAt = at; detail = "Inspecting · " + model }

    public mutating func enter(_ phase: ModelStartupPhase, model: String) {
        stage = phase.rawValue
        complete = phase == .ready
        detail = phase.name + " · " + model
    }

    public mutating func fail(cancelled: Bool, message: String) {
        let index = min(3, stage)
        failedLabel = ModelStartupPhase.labels[index] + (cancelled ? " stopped" : " failed")
        detail = message
        running = false
        endedAt = Date()
    }

    /// Startup finished (ready, or started with a check that needs attention).
    public mutating func finish(_ message: String) {
        detail = message
        running = false
        endedAt = Date()
    }

    public func elapsed(now: Date = Date()) -> String { Self.elapsed((endedAt ?? now).timeIntervalSince(startedAt)) }

    /// The rail's labels, with the failed stage renamed.
    public var labels: [String] {
        ModelStartupPhase.labels.enumerated().map { index, label in failedLabel != nil && index == min(3, stage) ? failedLabel! : label }
    }

    /// Stages before `stage` are done; with `complete` all four are.
    public func isDone(_ index: Int) -> Bool { complete || index < stage }

    public static func elapsed(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds))
        return String(format: "Elapsed · %02d:%02d", (whole / 60) % 100, whole % 60)
    }
}

/// Library presentation (MainWindow.ModelLibrary.cs Render/State/Selection, ModelLibraryPresentation.cs and
/// ModelResourceEntry.cs): local chat models and saved chat connections in one list, filtered, sorted and described
/// in Windows' words.
public enum ModelLibrary {
    public static let kinds = ["All resources", "Local weights", "Connections"]
    public static let sorts = ["Suggested order", "Name", "Size · largest first", "Size · smallest first"]
    public static let capabilityNames = ["Models", "Chat", "Embeddings", "Reranking"]
    public static let scanIntro = "Scanning reads names, sizes and model metadata. It never downloads, moves or loads weights."
    public static let scanning = "Discovering model files… You can cancel at any time."
    public static let scanCancelled = "Scan cancelled. Previous results retained."
    public static let stoppedDetail = "Server stopped. The connection remains saved; its capability checks were cleared."
    public static let stoppedNotice = "Model stopped. Its saved connection is kept for next time."
    public static let folderExcluded = "Folder excluded. Files, running models and saved connections are unchanged."
    public static let tooManyFolders = "Keep at most 30 custom folders."
    public static let runningCaption = "Models started here stay private to this computer and stop when you close the app. Models served by other apps are managed under Connections."

    public static func capabilityName(_ value: Int?) -> String {
        guard let value, capabilityNames.indices.contains(value) else { return "Unknown" }
        return capabilityNames[value]
    }

    // MARK: Dates

    /// Reads a saved DateTimeOffset ("2026-12-01T10:00:00.1234567+00:00", any fraction, Z or ±hh:mm).
    public static func date(_ value: JSON?) -> Date? {
        guard let text = value?.string, text.count >= 19 else { return nil }
        let base = String(text.prefix(19))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        guard var date = formatter.date(from: base) else { return nil }
        var rest = Substring(text.dropFirst(19))
        if rest.hasPrefix(".") {
            let digits = rest.dropFirst().prefix { $0.isNumber }
            if let fraction = Double("0." + digits) { date += fraction }
            rest = rest.dropFirst(1 + digits.count)
        }
        if rest == "Z" || rest.isEmpty { return date }
        guard rest.count == 6, let sign = rest.first, sign == "+" || sign == "-",
              let hours = Int(rest.dropFirst().prefix(2)), let minutes = Int(rest.suffix(2)) else { return nil }
        let offset = TimeInterval((hours * 60 + minutes) * 60)
        return sign == "+" ? date - offset : date + offset
    }

    /// Windows' "g": short date and short time in local time.
    public static func general(_ date: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// Windows' "t": short time.
    public static func shortTime(_ date: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    // MARK: Cards (ModelLibraryPresentation.cs)

    /// FriendlyName: the last path part without its quantization suffix, "-Instruct" spaced and "-7B" as " · 7B".
    public static func friendlyName(_ name: String) -> String {
        var short = name.lastIndex(of: "/").map { String(name[name.index(after: $0)...]) } ?? name
        if let match = try? NSRegularExpression(pattern: #"^(.*?)-(?:UD-)?(?:Q\d[A-Za-z0-9_]*|IQ\d[A-Za-z0-9_]*)$"#)
            .firstMatch(in: short, range: NSRange(short.startIndex..., in: short)), let range = Range(match.range(at: 1), in: short) {
            short = String(short[range])
        }
        short = short.replacingOccurrences(of: "-Instruct", with: " Instruct")
        return short.replacingOccurrences(of: #"-(\d+(?:\.\d+)?[BM])(?=-|$)"#, with: " · $1", options: .regularExpression)
    }

    public static func quantization(_ name: String) -> String {
        guard let match = try? NSRegularExpression(pattern: #"(?:^|-)(?:UD-)?((?:Q|IQ)\d[A-Za-z0-9_]*)$"#)
            .firstMatch(in: name, range: NSRange(name.startIndex..., in: name)), let range = Range(match.range(at: 1), in: name) else { return "" }
        return String(name[range])
    }

    /// LocalModel.Size on Windows.
    public static func size(_ bytes: Int64) -> String {
        if bytes >= 1 << 30 { return String(format: "%.1f GiB", Double(bytes) / Double(1 << 30)) }
        if bytes >= 1 << 20 { return String(format: "%.1f MiB", Double(bytes) / 1_048_576) }
        return grouped(Int(bytes)) + " B"
    }

    public static func facts(_ model: LocalModel) -> String {
        let quant = quantization(model.name)
        return "\(size(model.size)) · \(model.format)" + (quant.isEmpty ? "" : " · " + quant)
    }

    public static func task(_ model: LocalModel) -> String { model.task == "Inventory only" ? "Other files" : model.task }

    public static func purpose(_ model: LocalModel) -> String {
        if model.task == "Chat" { return "Write, explain and work with text." }
        return model.note.hasPrefix("Needs local files:") ? "Complete this model's local files before starting." : "Saved locally · see compatibility details."
    }

    /// The library row's state (State on Windows).
    public static func state(_ model: LocalModel, servers: [ModelServer], startup: (path: String, stage: Int)? = nil) -> String {
        if let server = servers.first(where: { $0.model.path == model.path && $0.adapter == nil && $0.process.isRunning }) {
            return server.connection.lastCheck(.chat)?["State"]?.string == "Passed" ? "Running · capability verified" : "Running · check needs attention"
        }
        if let startup, startup.path == model.path { return "Starting · " + ModelStartupPhase.labels[min(max(startup.stage, 0), 3)] + " · not yet verified" }
        return model.task == "Chat" ? "Stopped · check on start" : "Not available for local serving"
    }

    // MARK: Resources (ModelResourceEntry.cs)

    public struct Resource: Identifiable, Sendable {
        public let file: LocalModel?
        public let connection: Connection?
        public let state: String
        /// The connection "Use in Compare" opens, when it should be offered for this row.
        public var chatConnection: String?
        public var id: String { file.map { "file:" + $0.path } ?? "connection:" + connection!.id }
        public var title: String { file.map { friendlyName($0.name) } ?? connection!.name }
        public var task: String {
            if let file { return ModelLibrary.task(file) }
            return connection!.checks.filter { $0["State"]?.string == "Passed" && $0["Capability"]?.int != Capability.models.rawValue }
                .map { capabilityName($0["Capability"]?.int) }.joined(separator: ", ")
        }
        public var facts: String { file.map(ModelLibrary.facts) ?? connection!.endpoint }
        public var kind: String { file.map { "Local model · " + $0.format } ?? "Saved server connection" }
    }

    /// A saved connection's row state: when it was last observed.
    public static func connectionState(_ connection: Connection) -> String {
        guard let last = connection.checks.last else { return "Not checked" }
        return date(last["At"]).map { "Observed " + general($0) } ?? "Observed"
    }

    /// Saved connections the library lists: chat connections, managed or added by hand.
    public static func listed(_ connection: Connection) -> Bool { connection.managedCapability == nil || connection.managedCapability == Capability.chat.rawValue }

    /// Render on Windows: chat models matching the search, sorted, then matching saved chat connections, filtered by kind.
    public static func entries(models: [LocalModel], connections: [Connection], search: String, kind: Int, sort: Int,
                               servers: [ModelServer], startup: (path: String, stage: Int)? = nil) -> [Resource] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ text: String) -> Bool { q.isEmpty || text.range(of: q, options: .caseInsensitive) != nil }
        var found = models.filter { $0.task == "Chat" && matches([$0.name, $0.note, $0.path, $0.format, friendlyName($0.name)].joined(separator: " ")) }
        func byName(_ a: LocalModel, _ b: LocalModel) -> Bool { a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending }
        switch sort {
        case 1: found.sort(by: byName)
        case 2: found.sort { $0.size != $1.size ? $0.size > $1.size : byName($0, $1) }
        case 3: found.sort { $0.size != $1.size ? $0.size < $1.size : byName($0, $1) }
        default: found.sort { ($0.task == "Chat") != ($1.task == "Chat") ? $0.task == "Chat" : byName($0, $1) }
        }
        let live = servers.filter { $0.process.isRunning }
        var rows = found.map { model in
            Resource(file: model, connection: nil, state: state(model, servers: servers, startup: startup),
                     chatConnection: live.first { $0.model.task == "Chat" && $0.model.path == model.path && $0.adapter == nil && $0.chatPassed }?.connection.id)
        }
        rows += connections.filter { listed($0) && matches([$0.name, $0.model, $0.endpoint].joined(separator: " ")) }.map { c in
            // A managed connection's dated check outlives its server, so it is offered only while this session serves it.
            let passed = c.checks.contains { $0["Capability"]?.int == Capability.chat.rawValue && $0["State"]?.string == "Passed" }
            let serving = c.managedCapability == nil || live.contains { $0.connection.id == c.id && $0.connection.endpoint == c.endpoint }
            return Resource(file: nil, connection: c, state: connectionState(c), chatConnection: passed && serving ? c.id : nil)
        }
        return rows.filter { kind == 1 ? $0.file != nil : kind == 2 ? $0.connection != nil : true }
    }

    /// The line above the list (collectionStatus).
    public static func collectionStatus(_ shown: [Resource], lastScan: Date?) -> String {
        let files = shown.filter { $0.file != nil }.count
        return "\(files) local files · \(shown.count - files) saved connections shown" + (lastScan.map { " · Scanned " + shortTime($0) } ?? "")
    }

    /// The library summary line.
    public static func summary(_ models: [LocalModel], running: Int) -> String {
        let chat = models.filter { $0.task == "Chat" }
        return "\(chat.count) local models and files · \(chat.count) supported for local serving · \(running) running"
    }

    /// The empty library: a first-run invitation or "No models match".
    public static func empty(discovered: Int) -> (title: String, detail: String) {
        discovered == 0
            ? ("Your collection starts here", "Scan common folders, or add the folder where your model weights live. Scan warnings appear above.")
            : ("No models match", "Try a different name or capability, or clear your filters.")
    }

    /// A selected connection's latest check per capability, dated ("Chat · Passed · 12/1/26, 3:04 PM").
    public static func connectionChecks(_ connection: Connection) -> String {
        var order: [Int] = [], latest: [Int: JSON] = [:]
        for check in connection.checks {
            let capability = check["Capability"]?.int ?? -1
            if latest[capability] == nil { order.append(capability) }
            latest[capability] = check
        }
        return order.map { capability in
            let check = latest[capability]!
            return capabilityName(capability) + " · " + (check["State"]?.string ?? "") + " · " + (date(check["At"]).map { general($0) } ?? "")
        }.joined(separator: "\n")
    }

    // MARK: Use recommended settings

    /// Shown unless the model is running or the selection already is the recommendation.
    public static func offersRecommendation(running: Bool, context: Int, cpu: Bool, estimate: Int?) -> Bool {
        !running && !(context == 0 && cpu == (estimate == 0))
    }

    /// The compute choice the recommendation picks: CPU when no context fits or there is no GPU, otherwise the GPU.
    public static func recommendedDevice(current: Int, estimate: Int?, hasGpu: Bool) -> Int {
        if estimate == 0 || !hasGpu { return 1 }
        return current == 1 ? 0 : current
    }

    // MARK: Scan results and model locations

    public enum Tone: Sendable { case info, success, warn, error }

    /// The activity message after a scan; `open` is false when the result needs no attention.
    public static func scanResult(_ inventory: ModelInventory, chatModels: Int, locations: Int) -> (tone: Tone, text: String, open: Bool) {
        let entries = grouped(inventory.filesSeen)
        if inventory.redirectionBlocked {
            return (.warn, "macOS blocked access to some model folders. Allow AI Gym under System Settings → Privacy & Security → Files and Folders (or Full Disk Access), then scan again. Details: Library → Model locations → Scan details.", true)
        }
        if chatModels == 0 {
            let tone: Tone = !inventory.notes.isEmpty || inventory.limited ? .warn : .info
            if locations == 0 { return (tone, "No scan locations enabled. Open Library → Model locations to include common folders or add a model folder.", true) }
            if !inventory.notes.isEmpty { return (tone, "No models discovered · \(entries) entries inspected. Some files could not be read. Open Library → Model locations → Scan details for the paths and errors.", true) }
            if inventory.limited { return (tone, "No models discovered before the scan limit. Add a narrower folder in Runtime setup and scan again.", true) }
            return (tone, "No model weights found · \(entries) entries inspected. Check Library → Model locations for found folders, or add the folder containing your weights.", true)
        }
        let attention = inventory.limited || !inventory.notes.isEmpty
        let text = "Found \(chatModels) models · inspected \(entries) entries · \(shortTime(inventory.at)). "
            + (inventory.limited ? "Scan limit reached; add narrower folders for a complete inventory. " : "")
            + (inventory.notes.isEmpty ? "" : "\(inventory.notes.count) access/link notes. ") + "No weights loaded."
        return (attention ? .warn : .success, text, attention)
    }

    /// Scan details: entries inspected, the folders scanned and every note.
    public static func scanDetails(_ inventory: ModelInventory, locations: [ModelLocation]) -> String {
        "Inspected \(grouped(inventory.filesSeen)) entries in \(locations.count) configured folders.\n"
            + locations.map { "\($0.name): \($0.path)" }.joined(separator: "\n") + "\n" + inventory.notes.joined(separator: "\n")
    }

    static func folderExists(_ path: String) -> Bool {
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && folder.boolValue
    }

    /// A custom folder row: name, path and whether it is there.
    public static func customRow(_ location: ModelLocation) -> (title: String, path: String, state: String) {
        (location.name + " · Custom folder", location.path, folderExists(location.path) ? "Included · folder found" : "Included · folder unavailable")
    }

    /// Common folders · availability.
    public static func commonAvailability(_ locations: [ModelLocation]) -> String {
        locations.map { "\($0.name) · \(folderExists($0.path) ? "Found" : "Not found")\n\($0.path)" }.joined(separator: "\n")
    }

    /// Managed model folders: verified downloads, included wherever their storage is.
    public static func managedFolders(_ ready: [(repository: String, folder: String)]) -> String {
        guard !ready.isEmpty else { return "Verified downloads are included automatically. No managed models yet." }
        return ready.map { "\($0.repository) · Managed download\n\($0.folder)\n" + (folderExists($0.folder) ? "Included · folder found" : "Unavailable") }.joined(separator: "\n\n")
    }

    public static func lastScan(_ date: Date?) -> String { date.map { "Last scan · " + general($0) } ?? "Not scanned yet" }

    public static func locationSummary(verified: Int, lastScan date: Date?) -> String {
        "Managed downloads · \(verified) verified bundles\n" + lastScan(date)
    }

    /// Adds a custom folder to the saved settings (at most 30, each once).
    public static func addingLocation(_ settings: JSON, path: String) throws -> JSON {
        var locations = settings["Locations"]?.array ?? []
        let full = (path as NSString).standardizingPath
        if locations.contains(where: { ($0["Path"]?.string).map { ($0 as NSString).standardizingPath } == full }) { return settings }
        guard locations.count < 30 else { throw LabError(tooManyFolders) }
        locations.append(.object([("Name", .string(URL(fileURLWithPath: full).lastPathComponent)), ("Path", .string(full)), ("Custom", true)]))
        return settings.setting("Locations", .array(locations))
    }

    // MARK: Running

    /// The selected server's summary: task, name, address, whether it is alive and each capability state.
    public static func serverSummary(_ server: ModelServer) -> String {
        "\(server.model.task) · \(server.connection.name)\n\(server.connection.endpoint) · \(server.process.isRunning ? "Running locally" : "Stopped unexpectedly")\n"
            + server.connection.checks.map { "\(capabilityName($0["Capability"]?.int)): \($0["State"]?.string ?? "")" }.joined(separator: " · ")
    }

    /// Diagnostics · model ID, process and logs.
    public static func serverDiagnostics(_ server: ModelServer) -> String {
        let reported = server.connection.observedContext?["Tokens"]?.int
        return "\(server.model.name)\n\(server.connection.endpoint)\nExact model ID: \(server.connection.model)\n"
            + "Requested context: \(grouped(server.requestedContext ?? 4096)) tokens\n"
            + "Reported context: \(reported.map { grouped($0) + " tokens" } ?? "Unknown")\n"
            + "PID: \(server.process.processIdentifier)\nRuntime: \(server.runtime)\nRuntime log: \(server.log)\n"
            + server.connection.checks.map { "\(capabilityName($0["Capability"]?.int)): \($0["State"]?.string ?? "") · \($0["Detail"]?.string ?? "")" }.joined(separator: "\n")
    }
}

/// The connection editor's fields (MainWindow.AiConnections.cs).
public struct ConnectionDraft: Equatable, Sendable {
    public var name = "Local AI connection"
    public var endpoint = ""
    public var model = ""
    public var key = ""
    public var remember = false
    /// nil is "Auto · server limits".
    public var budget: Int?
    public init() {}
}

/// Saved-connection editing in Windows' words: request budget, reported models and context, unsaved-changes guard,
/// dated capability rows and check details.
public enum ConnectionEditor {
    public static let caption = "A connection points to a local server. Its process is managed separately."
    public static let budgetNote = "The budget caps prompt and response tokens for this connection. The server controls its own allocation."
    public static let observationsNote = "Independent dated observations of saved settings. Checks send a synthetic prompt only."
    public static let usedBy = "Experiments and comparisons retain their selected model connection. Changes apply to future requests."
    public static let setupHelp = "Start a compatible local server. Save its loopback URL, check Models, choose an exact model ID and save again. Then check the capability you need. Removing a connection never stops its server or deletes weights."
    public static let unsavedTitle = "Unsaved changes"
    public static let unsavedMessage = "Save this connection before running capability checks."
    public static let checkCancelled = "Check cancelled. Previous results retained. The server may still be finishing the request."
    public static let endpointPlaceholder = "Your server URL, including its port"
    public static let modelPlaceholder = "Discover models or enter the exact server model ID"
    public static let capabilities: [Capability] = [.models, .chat]

    /// The fields for a saved connection (or a new one).
    public static func draft(_ saved: Connection?, key: String, remembered: Bool) -> ConnectionDraft {
        var d = ConnectionDraft()
        guard let saved else { return d }
        d.name = saved.name; d.endpoint = saved.endpoint; d.model = saved.model
        d.key = key; d.remember = remembered; d.budget = saved.requestBudget
        return d
    }

    /// Dirty on Windows: a new connection, or any field differing from what is saved.
    public static func dirty(_ d: ConnectionDraft, saved: Connection?, savedKey: String, savedRemember: Bool) -> Bool {
        guard let saved else { return true }
        func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
        return trim(d.name) != saved.name || trim(d.endpoint) != saved.endpoint || trim(d.model) != saved.model
            || d.key != savedKey || d.remember != savedRemember || d.budget != saved.requestBudget
    }

    public static func editStatus(dirty: Bool) -> String {
        dirty ? "Unsaved changes · previous observations describe saved settings. Save before checking."
              : "Saved settings · checks below are dated observations, not live liveness."
    }

    /// Request budget choices: Auto, then context presets up to an exactly counted reported context, plus the saved budget.
    public static func budgetChoices(_ saved: Connection?) -> [Int] {
        let exact = saved?.observedContext?["ExactCounting"]?.bool == true ? saved?.observedContext?["Tokens"]?.int : nil
        var values = ModelMemory.contextChoices(exact, recommended: saved?.requestBudget)
        if let existing = saved?.requestBudget, !values.contains(existing) { values.append(existing) }
        return values
    }

    public static func budgetLabel(_ tokens: Int) -> String { tokens == 0 ? "Auto · server limits" : ModelLibrary.grouped(tokens) + " tokens" }

    /// Models reported by this endpoint: the IDs from the latest passing Models check.
    public static func reportedModels(_ saved: Connection?) -> [String] {
        guard let check = saved?.checks.last(where: { $0["Capability"]?.int == Capability.models.rawValue && $0["State"]?.string == "Passed" }) else { return [] }
        return (check["Models"]?.array ?? []).compactMap(\.string)
    }

    public static func contextFact(_ saved: Connection?) -> String {
        guard let observed = saved?.observedContext, let tokens = observed["Tokens"]?.int else { return "Reported server context · Unknown" }
        return "Reported server context · \(ModelLibrary.grouped(tokens)) tokens" + (ModelLibrary.date(observed["At"]).map { " · " + ModelLibrary.general($0) } ?? "")
    }

    public struct CapabilityRow: Identifiable, Sendable {
        public let name, state, at, help: String
        public var id: String { name }
    }

    /// One dated row per capability: state badge, when, and the detail as a tooltip.
    public static func capabilityRows(_ saved: Connection?) -> [CapabilityRow] {
        capabilities.map { capability in
            let check = saved?.lastCheck(capability)
            let at = ModelLibrary.date(check?["At"]).map { ModelLibrary.general($0) }
            return CapabilityRow(name: ModelLibrary.capabilityName(capability.rawValue), state: check?["State"]?.string ?? "Not checked", at: at ?? "—",
                                 help: check == nil ? "No observation" : (at ?? "") + " · " + (check?["Detail"]?.string ?? ""))
        }
    }

    static func purpose(_ capability: Capability) -> String {
        capability == .models ? "Discover model IDs; this does not test inference" : "Model comparisons and Agent lab experiments"
    }

    /// Check details: "Ready for: …", then each capability's state, purpose and dated detail.
    public static func report(_ saved: Connection?) -> String {
        let ready = (saved?.checks ?? []).filter { $0["State"]?.string == "Passed" && $0["Capability"]?.int != Capability.models.rawValue }
            .map { ModelLibrary.capabilityName($0["Capability"]?.int) }
        return (ready.isEmpty ? "No inference capability verified yet. Save, then check the capability you need." : "Ready for: " + ready.joined(separator: ", "))
            + "\nEach check is a separate dated observation of the saved settings.\n\n"
            + capabilities.map { capability in
                let check = saved?.lastCheck(capability)
                let state: String
                switch check?["State"]?.string {
                case "Passed": state = "Available"
                case "Unavailable": state = "Not available on this endpoint"
                case nil: state = "Not checked"
                case let other?: state = "Needs attention: " + other
                }
                let checked = check.map { c in "\nChecked " + (ModelLibrary.date(c["At"]).map { ModelLibrary.general($0) } ?? "") + "\n" + (c["Detail"]?.string ?? "") } ?? ""
                return "\(ModelLibrary.capabilityName(capability.rawValue)): \(state)\n\(purpose(capability))" + checked
            }.joined(separator: "\n\n")
    }

    /// Save on Windows: checks, budget and the reported context survive only while they still describe the target.
    public static func build(_ d: ConnectionDraft, saved: Connection?, savedKey: String) throws -> Connection {
        let endpoint = try Connections.validate(d.endpoint)
        let name = d.name.trimmingCharacters(in: .whitespacesAndNewlines), model = d.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw EndpointError(description: "Enter a connection name.") }
        var c = Connection(id: saved?.id ?? UUID().uuidString.lowercased(), name: name, endpoint: endpoint, model: model)
        guard let saved else { return c }
        let sameTarget = saved.endpoint == endpoint && d.key == savedKey
        let sameEndpoint = sameTarget && saved.model == model
        c.managedCapability = saved.endpoint == endpoint && saved.model == model ? saved.managedCapability : nil
        c.requestBudget = sameEndpoint ? d.budget : nil
        c.observedContext = sameEndpoint ? saved.observedContext : nil
        c.checks = sameTarget ? saved.checks.filter { $0["Capability"]?.int == Capability.models.rawValue || saved.model == model } : []
        c.extra = saved.extra
        return c
    }

    /// Checks the saved settings; a cancelled check throws so the previous results are kept.
    public static func check(_ saved: Connection, _ capability: Capability, key: String, cancelled: Cancellation) throws -> Connection {
        if capability == .chat && saved.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw LabError(Connections.modelRequired) }
        var updated = saved
        let result = Connections.check(saved, capability, key: key, cancelled: cancelled)
        if cancelled.isCancelled { throw LabError(checkCancelled) }
        Connections.record(&updated, result)
        if cancelled.isCancelled { throw LabError(checkCancelled) }
        return updated
    }
}
