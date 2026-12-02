import Foundation

/// The window's shell, kept free of UI so it can be checked anywhere: the title bar search (MainWindow.Chrome.cs), the
/// running-model indicator, the one lab operation at a time (MainWindow.Gym.cs GymRun), Esc, Ctrl+Tab between views
/// (ViewSwitcher.cs) and what closing the window does (MainWindow.cs).
public enum Shell {
    public static let readyStatus = "Ready · local AI workspace"
    public static let workingStatus = "Working · press Esc to stop at the next safe point"
    public static let busyMessage = "Finish or cancel the current lab operation first."
    public static let cancelledMessage = "Cancelled. Retained evidence and committed checkpoints remain available."
    public static let stoppingStatus = "Stopping active work. Close again when it finishes."

    /// ModelLibraryCard.FriendlyName: the last path part without its quantization suffix, "-Instruct" as a word and
    /// a trailing parameter count set off with a middle dot ("bartowski/Llama-3.2-1B-Q8_0" → "Llama-3.2 · 1B").
    public static func friendlyName(_ name: String) -> String {
        var short = String(name[(name.lastIndex(of: "/").map { name.index(after: $0) } ?? name.startIndex)...])
        if let match = quantization.firstMatch(in: short, range: NSRange(short.startIndex..., in: short)), let range = Range(match.range(at: 1), in: short) {
            short = String(short[range])
        }
        short = short.replacingOccurrences(of: "-Instruct", with: " Instruct")
        return parameters.stringByReplacingMatches(in: short, range: NSRange(short.startIndex..., in: short), withTemplate: " · $1")
    }

    static let quantization = try! NSRegularExpression(pattern: #"^(.*?)-(?:UD-)?(?:Q\d[A-Za-z0-9_]*|IQ\d[A-Za-z0-9_]*)$"#)
    static let parameters = try! NSRegularExpression(pattern: #"-(\d+(?:\.\d+)?[BM])(?=-|$)"#)

    /// The title bar pill for the models AI Gym is serving: nil when none runs.
    public struct Running: Equatable, Sendable {
        public let text, tooltip, accessibility: String
    }

    public static func running(_ servers: [(name: String, endpoint: String)]) -> Running? {
        guard !servers.isEmpty else { return nil }
        let names = servers.map { friendlyName($0.name) }
        return Running(text: servers.count == 1 ? "Running · " + names[0] : "\(servers.count) models running",
                       tooltip: zip(names, servers).map { $0 + " · " + $1.endpoint }.joined(separator: "\n"),
                       accessibility: servers.count == 1 ? "Running in AI Gym: " + names[0] : "\(servers.count) models running in AI Gym")
    }

    /// Ctrl+Tab and Ctrl+Shift+Tab: the next or previous view, wrapping; nil when there is nothing to switch to.
    public static func cycle(_ index: Int, count: Int, reverse: Bool) -> Int? {
        guard count > 1 else { return nil }
        let current = min(max(index, 0), count - 1)
        return (current + (reverse ? count - 1 : 1)) % count
    }

    /// What closing the window does next: active work is cancelled and the close refused; then downloads are paused
    /// cleanly; only then does the window close (and placement is saved).
    public enum CloseStep: Equatable, Sendable { case stopWork, pauseDownloads, close }

    public static func closeStep(workActive: Bool, downloadsOpen: Bool) -> CloseStep {
        workActive ? .stopWork : downloadsOpen ? .pauseDownloads : .close
    }
}

/// Where a title bar search result goes.
public enum SearchTarget: Equatable, Sendable {
    /// A page by its sidebar name: Home, Datasets, Training lab, Compare models, Agent lab, Appearance.
    case page(String)
    /// A Models & connections view by its tab name: Library, Running, Setup, Discover, Downloads, Connections.
    case modelsView(String)
    case model(path: String)
    case connection(id: String)
    case dataset(id: String)
}

/// The title bar search (Ctrl+K on Windows, ⌘K here): every page and view, then scanned chat models and saved chat
/// connections, then saved datasets, with Windows' labels and order.
public enum TitleSearch {
    public static let placeholder = "Search pages, models and datasets"
    public static let help = "Search pages, models and datasets (⌘K)"

    public static func commands(models: [LocalModel], connections: [Connection], datasets: [(id: String, name: String)]) -> [(label: String, target: SearchTarget)] {
        var result: [(label: String, target: SearchTarget)] = []
        var seen = Set<String>()
        func add(_ label: String, _ target: SearchTarget) {
            var key = label
            var n = 2
            while seen.contains(key.lowercased()) { key = "\(label) (\(n))"; n += 1 }
            seen.insert(key.lowercased())
            result.append((key, target))
        }
        add("Home", .page("Home"))
        add("Datasets", .page("Datasets"))
        add("Training lab", .page("Training lab"))
        add("Compare models", .page("Compare models"))
        add("Agent lab", .page("Agent lab"))
        add("Appearance", .page("Appearance"))
        for (label, tab) in [("Model library", "Library"), ("Running models", "Running"), ("Runtime setup", "Setup"),
                             ("Find models on Hugging Face", "Discover"), ("Model downloads", "Downloads")] {
            add("Models · " + label, .modelsView(tab))
        }
        add("Connections", .modelsView("Connections"))
        for m in models where m.task == "Chat" { add("Model · " + Shell.friendlyName(m.name) + " · " + m.format, .model(path: m.path)) }
        for c in connections where c.managedCapability == nil || c.managedCapability == Capability.chat.rawValue {
            add("Connection · " + c.name, .connection(id: c.id))
        }
        for d in datasets { add("Dataset · " + d.name, .dataset(id: d.id)) }
        return result
    }

    /// The suggestions for what has been typed: every label containing it, ignoring case, at most 40.
    public static func filter(_ labels: [String], _ text: String) -> [String] {
        let needle = Store.trim(text)
        return Array(labels.filter { needle.isEmpty || $0.range(of: needle, options: .caseInsensitive) != nil }.prefix(40))
    }

    /// Return in the search field: the chosen suggestion, otherwise the first label containing the text.
    public static func submit(_ labels: [String], text: String, chosen: String? = nil) -> String? {
        if let chosen, labels.contains(chosen) { return chosen }
        return labels.first { text.isEmpty || $0.range(of: text, options: .caseInsensitive) != nil }
    }
}

/// One lab operation at a time across pages (GymRun): a second one is refused with `Shell.busyMessage`, Esc and closing
/// the window cancel the one that runs. Used from the main thread.
public final class OperationGate: @unchecked Sendable {
    public private(set) var current: Cancellation?
    public init() {}

    public var isActive: Bool { current != nil }

    /// The new operation's cancellation, or nil when another one owns the window. `onCancel` runs when it is cancelled,
    /// for work that stops another way (a training run pauses at its next checkpoint).
    public func begin(onCancel: (() -> Void)? = nil) -> Cancellation? {
        guard current == nil else { return nil }
        let token = Cancellation()
        if let onCancel { token.onCancel(onCancel) }
        current = token
        return token
    }

    /// Takes an operation whose cancellation the caller already made; false when another one owns the window.
    @discardableResult
    public func adopt(_ token: Cancellation) -> Bool {
        guard current == nil || current === token else { return false }
        current = token
        return true
    }

    /// Ends the operation; a token that is no longer current changes nothing.
    public func end(_ token: Cancellation?) {
        guard let token, current === token else { return }
        current = nil
    }

    public func cancel() { current?.cancel() }
}
