import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Compare models: the same held-out prompts to two connections, kept as evidence. Mirrors MainWindow.GymCompare.cs.
public struct Evidence: Identifiable, Sendable {
    public let url: URL
    public var data: JSON
    public init(url: URL, data: JSON) { self.url = url; self.data = data }
    public var id: String { url.lastPathComponent }
    public var state: String { Compare.displayState(url, data["State"]?.string) }
    public var rows: [JSON] { data["Rows"]?.array ?? [] }
    public var pairs: [(JSON, JSON?)] {
        stride(from: 0, to: rows.count, by: 2).map { (rows[$0], $0 + 1 < rows.count ? Optional(rows[$0 + 1]) : Optional<JSON>.none) }
    }
}

public enum Compare {
    public static let qualification = "Up to ten held-out examples; displayed output, client latency, and exact match are observations, not a general quality score."
    public static let maxPrompts = 10
    public static let outputTokens = 512

    public static var folder: URL { Store.url("comparisons") }

    /// A Running file is live only while its writer holds the lease lock.
    public static func displayState(_ url: URL, _ state: String?) -> String {
        guard state == "Running" else { return state ?? "Unknown" }
        let fd = open(url.path + ".lease", O_RDONLY)
        guard fd >= 0 else { return "Interrupted" }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) != 0 { return errno == EWOULDBLOCK ? "Running" : "Interrupted" }
        flock(fd, LOCK_UN)
        return "Interrupted"
    }

    public static func list() -> [Evidence] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url -> (Evidence, Date)? in
            guard let data = try? Store.readJSON(url), data["State"] != nil, data["Baseline"] != nil, data["Candidate"] != nil else { return nil }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (Evidence(url: url, data: data), date)
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    public static func prompts(_ dataset: Dataset) -> [Example] {
        let held = Datasets.heldOut(dataset)
        return Array(dataset.examples.filter { held.contains($0.entity) }.prefix(maxPrompts))
    }

    static func side(_ c: Connection) -> JSON { .object([("Id", .verbatim(c.id)), ("Model", .string(c.model)), ("Endpoint", .string(c.endpoint))]) }

    public static func sideName(_ side: JSON?, saved: [Connection]) -> String {
        let id = side?["Id"]?.string, model = side?["Model"]?.string
        return saved.first { $0.id == id && $0.model == model }?.displayName ?? (model ?? "")
    }

    public static func run(_ dataset: Dataset, baseline: Connection, candidate: Connection, cancelled: Cancellation,
                           progress: @escaping (String, Evidence) -> Void) throws -> Evidence {
        guard baseline.id != candidate.id else { throw Connections.ChatError("Choose two different connections.") }
        let examples = prompts(dataset)
        guard !examples.isEmpty else { throw Connections.ChatError("This dataset has no held-out examples.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let url = folder.appendingPathComponent("\(id).json")
        let lease = open(url.path + ".lease", O_CREAT | O_EXCL | O_RDWR, 0o600)
        guard lease >= 0 else { throw Connections.ChatError("Could not create the comparison lease.") }
        flock(lease, LOCK_EX)
        defer { flock(lease, LOCK_UN); close(lease) }
        var data: JSON = .object([("Id", .verbatim(id)), ("State", "Running"), ("Dataset", .verbatim(dataset.id)), ("SourceHash", .string(dataset.sourceHash)),
                                  ("Baseline", side(baseline)), ("Candidate", side(candidate)), ("Rows", .array([])), ("Qualification", .string(qualification))])
        var rows: [JSON] = []
        func save() throws { data = data.setting("Rows", .array(rows)); try Store.writeJSON(data, to: url) }
        do {
            try save()
            for (number, example) in examples.enumerated() {
                let request = Array(example.messages.dropLast())
                let expected = example.messages.last!.content
                for (index, connection) in [baseline, candidate].enumerated() {
                    if cancelled.isCancelled { throw CancellationError() }
                    let key = Keys.shared.get(connection.id)
                    let limit = try Connections.fitOutput(connection, key: key, request, wanted: outputTokens)
                    progress("Prompt \(number + 1) of \(examples.count) · \(connection.displayName)", Evidence(url: url, data: data))
                    var text = ""
                    let started = Date()
                    let result = try Connections.streamChat(connection, key: key, request, maxTokens: limit, cancelled: cancelled) { text += $0 }
                    let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
                    if let observed = result.observedModel, observed != connection.model {
                        throw Connections.ChatError("\(connection.displayName) answered as \(observed), not \(connection.model).")
                    }
                    rows.append(.object([
                        ("EntityHash", .string(SHA256.hex(example.entity))), ("Model", .string(connection.model)), ("Expected", .string(expected)),
                        ("Output", .string(text)), ("FinishReason", .string(result.finishReason)), ("Milliseconds", .int(milliseconds)),
                        ("ExactMatch", .bool(Store.trim(text) == Store.trim(expected))),
                        ("Prompt", index == 0 ? .array(request.map { .object([("Role", .string($0.role)), ("Content", .string($0.content))]) }) : .null),
                    ]))
                    try save()
                    progress("Saved prompt \(number + 1) of \(examples.count)", Evidence(url: url, data: data))
                }
            }
            data = data.setting("State", "Completed")
            try save()
        } catch {
            data = data.setting("State", .string(cancelled.isCancelled ? "Cancelled" : "Failed"))
            try? save()
            if !cancelled.isCancelled { throw error }
        }
        return Evidence(url: url, data: data)
    }
}

struct CancellationError: Error {}

/// Compare models' setup help and evidence details, as MainWindow.GymCompare.cs words them. The view only lays these out.
public enum CompareLab {
    /// Why Compare held-out responses is disabled, or "" when it can run.
    public static func setupReason(busy: Bool, comparing: Bool, connections: Int, datasets: Int, baseline: String?, candidate: String?, dataset: String?) -> String {
        busy ? (comparing ? "Comparison in progress." : "Another lab operation is active.")
            : connections < 2 ? "Save at least two model connections to compare."
            : datasets == 0 ? "Import a dataset first; its held-out examples are the prompts."
            : Store.isBlank(baseline) || Store.isBlank(candidate) || Store.isBlank(dataset) ? "Choose a baseline, a candidate and a dataset."
            : baseline == candidate ? "Choose distinct baseline and candidate connections."
            : ""
    }

    /// Open Models & connections and Open Datasets are offered while there is not enough to compare.
    public static func showSetupLinks(busy: Bool, connections: Int, datasets: Int) -> Bool { !busy && (connections < 2 || datasets == 0) }

    public static func datasetFact(_ dataset: Dataset) -> String {
        let held = Datasets.heldOut(dataset)
        let count = dataset.examples.filter { held.contains($0.entity) }.count
        return "\(ChartFormat.n0(count)) held-out examples from \(ChartFormat.n0(held.count)) entities · \(ChartFormat.n0(min(Compare.maxPrompts, count))) will be sent to each model."
    }

    /// "1234ABCD…9F00EE" for a long hash; the full one goes in the tooltip.
    public static func shortHash(_ hash: String) -> String { hash.count > 16 ? String(hash.prefix(8)) + "…" + String(hash.suffix(6)) : hash }
    public static func entity(_ hash: String) -> (text: String, help: String) { ("entity " + shortHash(hash), "Entity SHA-256 · " + hash) }

    /// The finish pill: "finish · length" warns when the model did not stop by itself.
    public static func finish(_ reason: String?) -> (text: String, warn: Bool)? {
        guard let reason, !reason.isEmpty else { return nil }
        return ("finish · " + reason, reason != "stop")
    }

    public static func median(_ rows: [JSON]) -> String {
        let values = rows.compactMap { $0["Milliseconds"]?.int }.sorted()
        guard !values.isEmpty else { return "—" }
        let middle = values.count / 2
        let median = values.count % 2 == 1 ? Double(values[middle]) : Double(values[middle - 1] + values[middle]) / 2
        return "\(ChartFormat.n0(median)) ms"
    }

    public static func matches(_ rows: [JSON]) -> String { rows.isEmpty ? "—" : "\(rows.filter { $0["ExactMatch"]?.bool == true }.count) / \(rows.count)" }

    /// A held-out prompt's title in the list: its last user message, shortened.
    public static func promptTitle(_ row: JSON, _ index: Int) -> String {
        let text = (row["Prompt"]?.array ?? []).last { $0["Role"]?.string == "user" }?["Content"]?.string ?? ""
        if Store.isBlank(text) { return "Example \(index + 1)" }
        return text.count > 78 ? String(text.prefix(75)) + "…" : text
    }

    /// Client latency per held-out example, baseline beside candidate.
    public static let latencyChart = ChartDefinition(kind: "Bar", x: "example", values: ["baseline", "candidate"], aggregate: "Sum", axis: "Category",
                                                     sort: "Result order", title: "Client latency per held-out example", unit: "ms", palette: "Gym")

    public static func latencyTable(_ evidence: Evidence) -> ChartTable {
        let pairs = evidence.pairs
        return ChartTable(columns: ["example", "baseline", "candidate"], rows: pairs.enumerated().map { index, pair in
            [.text(String(index + 1)), .number(Double(pair.0["Milliseconds"]?.int ?? 0)), pair.1.map { .number(Double($0["Milliseconds"]?.int ?? 0)) } ?? .null]
        })
    }

    public static func latencyCaption(_ evidence: Evidence, baseline: String, candidate: String) -> String {
        "\(ChartFormat.n0(evidence.rows.count)) observed responses · baseline \(baseline) · candidate \(candidate) · latency is measured by this client, including streaming"
    }

    /// Shown above the examples of a comparison that ended early.
    public static func interruptedNote(_ evidence: Evidence) -> String? {
        guard evidence.state == "Interrupted" else { return nil }
        return evidence.rows.isEmpty ? "Comparison ended before a response was saved. Run it again to collect new results."
            : "Comparison ended early. Saved responses are shown below. Run it again for a complete comparison."
    }

    /// Before the first response arrives, a placeholder in the shape of an example shows that answers are on their way.
    public static func waiting(_ evidence: Evidence) -> Bool { evidence.rows.isEmpty && evidence.state == "Running" }

    public static func progress(_ evidence: Evidence, prompts: Int) -> String { "Observed \(evidence.rows.count)/\(prompts * 2) responses" }
    public static let completedNotice = "Comparison completed. Both sets of responses are saved with the evidence file below."
}
