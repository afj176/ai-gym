import Foundation

// The state behind "Add a dataset from your own files": the files, each file's mapping and conversion, the check and the save.
// Mirrors the "Your files" path of windows/src/AiGym/MainWindow.GymAddDataset.cs. Foundation only, so it is checked on Linux;
// the SwiftUI view (macos/Sources/AiGym/AddDatasetView.swift) only draws it and runs its jobs off the main thread.
// Slow work is handed out as a job: run `perform()` anywhere, then give the result back with `finish`. A result that
// arrives after a newer job was handed out is ignored, as Windows ignores stale conversion and check runs.

public struct AddDatasetSession {
    /// One added file: the table, its column profile, the mapping and what the mapping gives.
    public struct Item: Identifiable, @unchecked Sendable {
        public let id: String
        public var table: SourceTable
        public var columns: [SourceColumn]
        public var mapping: SourceMapping
        public var why: String
        public var confident: Bool
        public var header: Bool
        public var conversion: SourceConversion?
        public var error: String?
        /// The conversion this file waits for. Each file has its own, so a change to one never drops another's result.
        var convertRun = 0
        var converting: Cancellation?

        /// Profiles and detects the table, then converts it with the detected mapping.
        public static func make(_ table: SourceTable, header: Bool = true, id: String = UUID().uuidString, cancel: Cancellation? = nil) -> Item {
            let columns = DatasetSources.profile(table)
            let detected = DatasetSources.detect(table, columns)
            var item = Item(id: id, table: table, columns: columns, mapping: detected.mapping, why: detected.why, confident: detected.confident, header: header)
            do { item.conversion = try DatasetSources.convert(table, detected.mapping, cancel: cancel) } catch { item.error = AddDatasetSession.describe(error) }
            return item
        }
    }

    public enum Stage: Equatable, Sendable { case mapping, check }
    /// Where the next data comes from. Hugging Face and Kaggle end in the same mapping step as your own files.
    public enum Source: Equatable, Sendable { case files, hub, kaggle }
    public enum Tone: Equatable, Sendable { case accent, neutral, warn, danger }
    public enum RuleKind: Equatable, Sendable { case exclude, contextOnly }

    /// A column picker in the mapping step: what it is called, which mapping field it sets and whether "None" is allowed.
    public struct ColumnField {
        public let title: String
        public let key: WritableKeyPath<SourceMapping, String?>
        public let optional: Bool
        /// Choosing a speaker column also rebuilds the role list from that column's values.
        public let speaker: Bool
    }

    public struct ConvertJob: @unchecked Sendable {
        public let run: Int
        public let id: String
        let table: SourceTable
        let mapping: SourceMapping
        let cancellation: Cancellation
        public func perform() -> (conversion: SourceConversion?, error: String?) {
            do { return (try DatasetSources.convert(table, mapping, cancel: cancellation), nil) } catch { return (nil, AddDatasetSession.describe(error)) }
        }
    }

    public struct CheckJob: Sendable {
        public let run: Int
        /// The conversations of each file but the held-out one.
        let files: [[Example]]
        /// The held-out file's conversations, when one of the files is chosen as the held-out side.
        let heldOut: [Example]?
        /// That file's name, for the source record.
        public let heldOutFile: String?
        let heldOutID: String?
        public let options: CheckOptions
        /// What to leave out as longer than the training length, when tokens were counted.
        let long: (limit: Int, counts: [Example: Int], tokenizer: String)?
        let cancellation: Cancellation
        public func cancel() { cancellation.cancel() }
        public func perform() -> Result<CheckReport, Error> {
            Result { () throws -> CheckReport in
                guard let long else { return try DatasetSources.check(files: files, heldOutFile: heldOut, options, cancel: cancellation) }
                let fits = { (x: Example) in (long.counts[x] ?? 0) <= long.limit }
                let kept: [[Example]] = files.map { $0.filter(fits) },
                    held: [Example]? = heldOut.map { $0.filter(fits) }
                let before: Int = files.map(\.count).reduce(heldOut?.count ?? 0, +)
                let after: Int = kept.map(\.count).reduce(held?.count ?? 0, +)
                var report = try DatasetSources.check(files: kept, heldOutFile: held, options, cancel: cancellation)
                report.longLeftOut = TokenLimit(limit: long.limit, leftOut: before - after, tokenizer: long.tokenizer)
                return report
            }
        }
    }

    /// Reads the chosen files off the main thread.
    public struct LoadJob: Sendable {
        public let run: Int
        let urls: [URL]
        let skipping: [String]
        let cancellation: Cancellation
        public func perform() -> (items: [Item], failures: [String], cut: [String]) { AddDatasetSession.load(urls, skipping: skipping, cancel: cancellation) }
    }

    /// Reads a CSV or TSV again with another delimiter or header choice.
    public struct RereadJob: Sendable {
        public let run: Int
        public let id: String
        let path: String
        let delimiter: Int
        let header: Bool
        let cancellation: Cancellation
        public func perform() -> Result<Item, Error> {
            Result { () throws -> Item in
                let table = try DatasetSources.readDelimited(URL(fileURLWithPath: path), delimiter: AddDatasetSession.delimiters[delimiter].mark, header: header, cancel: cancellation)
                return Item.make(table, header: header, id: id, cancel: cancellation)
            }
        }
    }

    public struct SaveJob: @unchecked Sendable {
        public let run: Int
        let root: URL, name: String, heldOutFile: String?
        let sources: [(table: SourceTable, mapping: SourceMapping, conversion: SourceConversion)]
        let options: CheckOptions, report: CheckReport, tokens: TokenLimit?
        public func perform() -> Result<Dataset, Error> {
            Result { () throws -> Dataset in
                let dataset = try DatasetSources.save(root: root, name: name, sources: sources, options: options, report: report, tokens: tokens, heldOutFile: heldOutFile)
                // Worked out here so that showing it does no work.
                _ = Datasets.split(dataset)
                return dataset
            }
        }
    }

    public struct CheckRow: Equatable, Sendable {
        public let label: String
        public let value: String
        public let strong: Bool
    }

    /// Files the macOS open panel offers.
    public static let fileTypes = ["jsonl", "ndjson", "json", "csv", "tsv", "parquet"]
    public static let presets: [(label: String, size: Int)] = [("1K", 1000), ("5K", 5000), ("10K · default", 10_000), ("25K", 25_000), ("All", Datasets.maxExamples)]
    public static let delimiters: [(label: String, mark: Character)] = [("Comma", ","), ("Tab", "\t"), ("Semicolon", ";"), ("Pipe", "|")]
    public static let roleChoices = ["system", "user", "assistant", "skip"]
    public static let ruleOps = ["=", "!=", "<=", ">=", "empty", "not empty"]
    public static let privacy = "Files are read on this computer. Nothing is uploaded."

    public private(set) var items: [Item] = []
    public private(set) var selectedID: String?
    /// The conversation shown in the result viewer.
    public private(set) var position = 0
    public private(set) var stage = Stage.mapping
    public private(set) var keep = DatasetSources.defaultKeep
    /// The number shown in "Conversations to keep"; a preset caps it at what there is.
    public private(set) var exact = DatasetSources.defaultKeep
    public var seed = "42"
    public var maskPersonal = false
    public var name = ""
    private var loadJob: LoadJob?, rereadJob: RereadJob?, saveJob: SaveJob?, checkWork: Cancellation?, tokenWork: Cancellation?
    /// Files are being read.
    public var loading: Bool { loadJob != nil }
    /// A CSV or TSV is being read again.
    public var rereading: Bool { rereadJob != nil }
    public var saving: Bool { saveJob != nil }
    public private(set) var report: CheckReport?
    public private(set) var checking = false
    public private(set) var saveError: String?
    private var checkRun = 0
    public private(set) var source = Source.files
    /// The held-out side: false is by entity, 80/20; true is one of the files, chosen with `chooseHeldOutFile`.
    public private(set) var ownSplit = false
    private var heldID: String?
    /// The held-out file the last check used, named in the source record.
    public private(set) var checkedHeldOutFile: String?
    private var checkedHeldOutID: String?
    public var hub: HubPanel
    public var kaggle: KagglePanel
    /// Length in tokens: counted with the Training lab base model's tokenizer, the way training counts them.
    public private(set) var tokens: TokenLengths?
    private var tokenCounts: [Example: Int] = [:]
    /// The conversions whose conversations were counted.
    private var countedConversions = Set<UUID>()
    public private(set) var tokenizerName = ""
    public private(set) var tokenLengthIndex = 2
    public private(set) var leaveLong = true
    public private(set) var countingTokens = false
    public private(set) var tokenStats = AddDatasetSession.tokenIntro
    private var tokenRun = 0
    /// What the last check left out as too long, recorded with the saved dataset.
    public private(set) var longLeftOut: TokenLimit?

    public init(hub: HubDatasetClient = HubDatasetClient(), kaggle: KaggleClient = KaggleClient()) {
        self.hub = HubPanel(client: hub)
        self.kaggle = KagglePanel(client: kaggle)
    }

    public static let sources: [(source: Source, title: String, detail: String)] = [
        (.files, "Your files", "Read on this computer"), (.hub, "Hugging Face", "Search public datasets"), (.kaggle, "Kaggle", "Public datasets, one file at a time"),
    ]

    /// Shows another source. Work in flight for the others keeps running until it is stopped or replaced.
    public mutating func choose(_ source: Source) { self.source = source }

    /// Stops any search, review or download, as closing or cancelling does.
    public mutating func stopSources() { hub.stop(); kaggle.stop() }

    /// Closing the view: everything in flight stops, and results that still arrive are ignored. A save is left to finish.
    public mutating func close() {
        stopSources()
        loadJob?.cancellation.cancel()
        rereadJob?.cancellation.cancel()
        checkWork?.cancel()
        tokenWork?.cancel()
        for item in items { item.converting?.cancel() }
        (loadJob, rereadJob, saveJob, checkWork, tokenWork) = (nil, nil, nil, nil, nil)
        checkRun = 0
        tokenRun = 0
        checking = false
        countingTokens = false
    }

    /// A download from Hugging Face joins the files and opens the mapping step. Returns a note to show when the split was
    /// cut short. `originNote` is added to the record's origin, as Autopilot marks the datasets it adds.
    @discardableResult
    public mutating func finishHub(_ job: SourceJob<Result<HubPanel.Download, Error>>, _ result: Result<HubPanel.Download, Error>, originNote: String? = nil) -> String? {
        guard let download = hub.finish(job, result), let review = hub.review else { return nil }
        var item = download.item
        if let originNote { item.table.origin += " · " + originNote }
        join(item, name: review.id.split(separator: "/").last.map(String.init) ?? review.id)
        guard download.files < download.filesAvailable || item.table.truncated else { return nil }
        let took = download.files < download.filesAvailable ? "the first \(download.files) of \(download.filesAvailable) files" : "its files"
        return "\(review.id) is large. AI Gym took \(took) and read \(n(item.table.rows.count)) rows."
    }

    /// A Kaggle download joins the files and opens the mapping step. Returns a note to show when only part of the file was read.
    @discardableResult
    public mutating func finishKaggle(_ job: SourceJob<Result<Item, Error>>, _ result: Result<Item, Error>) -> String? {
        guard let item = kaggle.finish(job, result), let dataset = kaggle.dataset else { return nil }
        join(item, name: dataset.ref.split(separator: "/").last.map(String.init) ?? dataset.ref)
        guard item.table.truncated else { return nil }
        return "\(kaggle.file?.name ?? item.table.file) is large. AI Gym read its first \(n(item.table.rows.count)) rows."
    }

    /// Replaces an earlier read of the same source, adds the item, names the dataset if it has no name yet and shows the mapping step.
    mutating func join(_ item: Item, name suggested: String) {
        if !item.table.origin.isEmpty { items.removeAll { $0.table.origin == item.table.origin } }
        items.append(item)
        if name.isEmpty { name = suggested }
        source = .files
        stage = .mapping
        select(item.id)
    }

    // MARK: - Formatting

    public static func describe(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? "\(error)" }

    /// ToString("N0") in the invariant culture: thousands separated by commas.
    public static func n(_ value: Int) -> String {
        let digits = String(abs(value))
        var out = ""
        for (i, c) in digits.enumerated() {
            if i > 0 && (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(c)
        }
        return (value < 0 ? "-" : "") + out
    }
    func n(_ value: Int) -> String { Self.n(value) }

    /// One decimal place at most, as .NET's "0.#".
    static func oneDecimal(_ value: Double) -> String {
        let tenths = (value * 10).rounded()
        return tenths.truncatingRemainder(dividingBy: 10) == 0 ? String(Int(tenths / 10)) : String(format: "%.1f", tenths / 10)
    }

    public static func fileSize(_ bytes: Int64) -> String {
        bytes >= 1 << 20 ? oneDecimal(Double(bytes) / 1_048_576) + " MB" : bytes >= 1024 ? oneDecimal(Double(bytes) / 1024) + " KB" : n(Int(bytes)) + " bytes"
    }

    public static func shapeTitle(_ id: String) -> String { SourceShapes.all.first { $0.id == id }?.title ?? id }

    /// The role label over a message in the conversation viewer.
    public static func label(_ message: Message) -> String { message.weight == 0 ? "\(message.role) · not learned from" : message.role }

    /// A preview cell: on one line and cut at 90 characters.
    public static func cell(_ text: String) -> String {
        let units = Array(lineEndingsToSpaces(text).utf16)
        return units.count > 90 ? String(decoding: units.prefix(90), as: UTF16.self) + "…" : String(decoding: units, as: UTF16.self)
    }

    static func lineEndingsToSpaces(_ text: String) -> String {
        var out = String.UnicodeScalarView(), previousCR = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A where previousCR: previousCR = false; continue
            case 0x0D: out.append(" "); previousCR = true; continue
            case 0x0A, 0x0C, 0x85, 0x2028, 0x2029: out.append(" ")
            default: out.append(scalar)
            }
            previousCR = false
        }
        return String(out)
    }

    // MARK: - Opening files

    /// An AI Gym JSONL file chosen on its own imports as it always has. Nil means: open the mapping step instead.
    public static func directImport(_ urls: [URL], adding: Bool) -> Dataset? {
        guard !adding, urls.count == 1, urls[0].pathExtension.lowercased() == "jsonl" else { return nil }
        return try? Datasets.importJSONL(urls[0])
    }

    /// Reads, profiles, detects and converts each file not already in `skipping`. Files that cannot be read are reported, not
    /// thrown, and so are files that were cut short.
    public static func load(_ urls: [URL], skipping: [String] = [], cancel: Cancellation? = nil) -> (items: [Item], failures: [String], cut: [String]) {
        var items: [Item] = [], failures: [String] = [], cut: [String] = [], seen = skipping
        for url in urls {
            if seen.contains(where: { $0.caseInsensitiveCompare(url.path) == .orderedSame }) { continue }
            seen.append(url.path)
            do {
                let item = Item.make(try DatasetSources.read(url, cancel: cancel), cancel: cancel)
                items.append(item)
                if let note = cutNote(item) { cut.append(note) }
            } catch { failures.append("\(url.lastPathComponent) was not added. \(describe(error))") }
            if cancel?.isCancelled == true { break }
        }
        return (items, failures, cut)
    }

    /// Said when a file was not read whole.
    public static func cutNote(_ item: Item) -> String? {
        item.table.truncated ? "\(item.table.file) is too large to read whole. AI Gym read its first \(n(item.table.rows.count)) rows; the rest are not included. Split the file to use all of it." : nil
    }

    /// Hands out the reading of chosen files. Nil while other files are being read or the dataset is being saved.
    public mutating func startLoad(_ urls: [URL]) -> LoadJob? {
        guard !loading, !saving else { return nil }
        let job = LoadJob(run: RunNumber.next(), urls: urls, skipping: paths, cancellation: Cancellation())
        loadJob = job
        return job
    }

    /// Adds the files read and returns what to tell the user. A result that arrives after the view was closed is ignored.
    public mutating func finish(_ job: LoadJob, _ result: (items: [Item], failures: [String], cut: [String])) -> (text: String, tone: Tone)? {
        guard job.run == loadJob?.run else { return nil }
        loadJob = nil
        if !result.items.isEmpty {
            // The check no longer describes the files, so it is run again from the mapping step.
            if stage == .check { back() }
            add(result.items)
        }
        let notes = result.failures + result.cut
        return notes.isEmpty ? nil : (notes.joined(separator: " "), result.failures.isEmpty ? .warn : .danger)
    }

    public var paths: [String] { items.map(\.table.path) }

    public mutating func add(_ loaded: [Item]) {
        for item in loaded where !items.contains(where: { $0.table.path.caseInsensitiveCompare(item.table.path) == .orderedSame }) { items.append(item) }
        if name.isEmpty, let first = items.first { name = (first.table.file as NSString).deletingPathExtension }
        select(loaded.last(where: { l in items.contains { $0.id == l.id } })?.id ?? selectedID ?? items.first?.id)
    }

    public mutating func select(_ id: String?) {
        selectedID = id.flatMap { id in items.contains { $0.id == id } ? id : nil }
        position = 0
    }

    public mutating func removeSelected() {
        guard let i = index else { return }
        items[i].converting?.cancel()
        if rereadJob?.id == items[i].id { rereadJob?.cancellation.cancel(); rereadJob = nil }
        items.remove(at: i)
        select(items.first?.id)
    }

    /// Reads a CSV or TSV again with another delimiter or header choice. The new reading replaces the old one, mapping included.
    public static func reread(_ item: Item, delimiter: Character, header: Bool) throws -> Item {
        let table = try DatasetSources.readDelimited(URL(fileURLWithPath: item.table.path), delimiter: delimiter, header: header)
        return Item.make(table, header: header, id: item.id)
    }

    /// Replaces the file's earlier reading, if the file is still there. The selection does not move.
    public mutating func replace(_ item: Item) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i].converting?.cancel()
        items[i] = item
        if selectedID == item.id { position = 0 }
    }

    /// Hands out a new reading with another delimiter or header choice. It takes the place of one still running.
    public mutating func startReread(_ id: String, delimiter: Int? = nil, header: Bool? = nil) -> RereadJob? {
        guard !saving, let item = items.first(where: { $0.id == id }), Self.isDelimited(item) else { return nil }
        let mark = max(0, min(delimiter ?? delimiterIndex(item), Self.delimiters.count - 1))
        rereadJob?.cancellation.cancel()
        let job = RereadJob(run: RunNumber.next(), id: id, path: item.table.path, delimiter: mark, header: header ?? self.header(item), cancellation: Cancellation())
        rereadJob = job
        return job
    }

    /// Takes the new reading, unless a newer choice, a removed file or a closed view made it stale. Returns an error to show.
    public mutating func finish(_ job: RereadJob, _ result: Result<Item, Error>) -> String? {
        guard job.run == rereadJob?.run else { return nil }
        rereadJob = nil
        switch result {
        case let .success(item):
            replace(item)
            return Self.cutNote(item)
        case let .failure(error): return Self.describe(error)
        }
    }

    /// The choices to show: the ones being read, or the ones the file was read with.
    public func delimiterIndex(_ item: Item) -> Int { rereadJob?.id == item.id ? rereadJob!.delimiter : Self.delimiterIndex(item) }
    public func header(_ item: Item) -> Bool { rereadJob?.id == item.id ? rereadJob!.header : item.header }

    // MARK: - The selected file

    var index: Int? { items.firstIndex { $0.id == selectedID } }
    public var current: Item? { index.map { items[$0] } }

    public static func isDelimited(_ item: Item) -> Bool { item.table.format == "CSV" || item.table.format == "TSV" }
    public static func delimiterIndex(_ item: Item) -> Int { delimiters.firstIndex { $0.label == item.table.delimiter } ?? 0 }

    public static func whyText(_ item: Item) -> String {
        (item.confident ? "Looks like " + shapeTitle(item.mapping.shape).lowercased() + ". " : "") + item.why
    }

    /// Name, size and rows, for the file list.
    public static func fileSummary(_ item: Item) -> String { "\(fileSize(item.table.bytes)) · \(n(item.table.rows.count)) rows" }

    public static func pills(_ item: Item) -> [(text: String, tone: Tone)] {
        var out: [(String, Tone)] = [(shapeTitle(item.mapping.shape), item.confident ? .accent : .neutral)]
        let bad = item.table.issueCount
        if bad > 0 { out.append(("\(n(bad)) bad line\(bad == 1 ? "" : "s")", .warn)) }
        if let done = item.conversion { out.append(("\(n(done.examples.count)) conversations", done.examples.isEmpty ? .danger : .neutral)) }
        return out
    }

    /// The first eight columns: name and a note of kind, distinct values and blanks.
    public static func previewColumns(_ item: Item) -> [(name: String, note: String)] {
        let sampled = min(item.table.rows.count, DatasetSources.profileRows)
        return item.columns.prefix(8).map { c in
            var note = "\(c.kind) · \(n(c.distinct))\(c.distinctCapped ? "+" : "") values"
            if c.empty > 0 && sampled > 0 { note += " · \(Int((Double(c.empty) * 100 / Double(sampled)).rounded()))% empty" }
            return (c.name, note)
        }
    }

    /// The first six rows of the first eight columns, on one line each and cut at 90 characters.
    public static func previewRows(_ item: Item) -> [[String]] {
        let shown = min(item.table.columns.count, 8)
        return item.table.rows.prefix(6).map { row in
            (0..<shown).map { c in
                let text = lineEndingsToSpaces(row[c].text)
                let units = Array(text.utf16)
                return units.count > 90 ? String(decoding: units.prefix(90), as: UTF16.self) + "…" : text
            }
        }
    }

    public static func previewNote(_ item: Item) -> String {
        let t = item.table, columns = min(t.columns.count, 8), rows = min(t.rows.count, 6)
        return "First \(n(rows)) of \(n(t.rows.count)) rows" + (t.columns.count > columns ? " and \(columns) of \(t.columns.count) columns" : "")
            + " · \(t.format)" + (t.encoding == t.format ? "" : " · " + t.encoding) + " · " + fileSize(t.bytes)
            + (t.truncated ? " · only the first \(n(t.rows.count)) rows were read" : "")
    }

    /// The first five lines that could not be read, or nil when every line was read.
    public static func issuesText(_ item: Item) -> String? {
        let count = item.table.issueCount
        guard count > 0 else { return nil }
        return "\(n(count)) line\(count == 1 ? "" : "s") could not be read and \(count == 1 ? "is" : "are") left out:\n"
            + item.table.issues.prefix(5).map { "Line \(n($0.line)) · \($0.message)" }.joined(separator: "\n") + (count > 5 ? "\n…" : "")
    }

    // MARK: - Mapping

    var shapeIsThreads: Bool { current?.mapping.shape == SourceShapes.threads }
    /// One row per turn and threads: rows are turns, so roles and the context-only rule apply.
    public var turns: Bool { current.map { $0.mapping.shape == SourceShapes.turnPerRow || $0.mapping.shape == SourceShapes.threads } ?? false }
    var lists: Bool { current.map { [SourceShapes.aiGym, SourceShapes.messages, SourceShapes.shareGpt].contains($0.mapping.shape) } ?? false }

    public var columnFields: [ColumnField] {
        guard let map = current?.mapping else { return [] }
        if lists { return [ColumnField(title: "Column with the list of messages", key: \.messagesColumn, optional: false, speaker: false)] }
        if turns {
            var fields: [ColumnField] = shapeIsThreads
                ? [ColumnField(title: "Message ID", key: \.idColumn, optional: false, speaker: false),
                   ColumnField(title: "Parent ID · the message this one replies to", key: \.parentColumn, optional: false, speaker: false)]
                : [ColumnField(title: "Conversation ID · rows with the same value belong together", key: \.conversationColumn, optional: false, speaker: false),
                   ColumnField(title: "Turn order · oldest first", key: \.orderColumn, optional: true, speaker: false)]
            fields.append(ColumnField(title: "Speaker", key: \.speakerColumn, optional: false, speaker: true))
            fields.append(ColumnField(title: "Text", key: \.textColumn, optional: false, speaker: false))
            return fields
        }
        let alpaca = map.shape == SourceShapes.alpaca
        var fields = [ColumnField(title: alpaca ? "Instruction · becomes the user message" : "Prompt · becomes the user message", key: \.userColumn, optional: false, speaker: false)]
        if alpaca { fields.append(ColumnField(title: "Input · added under the instruction", key: \.inputColumn, optional: true, speaker: false)) }
        fields.append(ColumnField(title: "Reply · becomes the assistant message", key: \.assistantColumn, optional: false, speaker: false))
        fields.append(ColumnField(title: "System prompt column", key: \.systemColumn, optional: true, speaker: false))
        return fields
    }

    /// Shown under the column pickers for threads.
    public var threadsNote: String? { shapeIsThreads ? "A message with several replies gives one conversation per reply, each starting from the first message." : nil }

    /// "Who is who": shown for list and turn shapes when there are speaker names.
    public var roles: [SourceMapping.Role] { (lists || turns) ? current?.mapping.roles ?? [] : [] }

    public var entityNone: String { turns ? "None · each conversation is its own entity" : "None · each row is its own entity" }

    public var entityNote: String {
        if let item = current, let chosen = item.mapping.entityColumn, let profile = item.columns.first(where: { $0.name == chosen }) {
            return "\(n(profile.distinct))\(profile.distinctCapped ? "+" : "") values. Everything with the same \(chosen) lands on one side of the split, so held-out examples test values the model never trained on."
        }
        return "Conversations are split one by one. Choose a column such as product or topic to test on groups the model never trained on."
    }

    public var rules: [(kind: RuleKind, title: String, hint: String)] {
        guard current != nil else { return [] }
        var out: [(RuleKind, String, String)] = [(.exclude, "Leave out rows where", turns ? "A matching row leaves out its whole conversation." : "Matching rows are not imported.")]
        if turns { out.append((.contextOnly, "Do not learn from assistant rows where", "Matching replies stay in the conversation as context. Training does not learn from them.")) }
        return out
    }

    public func rule(_ kind: RuleKind) -> SourceRule? { kind == .exclude ? current?.mapping.exclude : current?.mapping.contextOnly }

    /// Changes the selected file's mapping and hands out the conversion to run.
    @discardableResult
    public mutating func edit(_ change: (inout SourceMapping) -> Void) -> ConvertJob? {
        guard let i = index else { return nil }
        change(&items[i].mapping)
        items[i].conversion = nil
        items[i].error = nil
        position = 0
        items[i].converting?.cancel()
        let cancel = Cancellation()
        items[i].converting = cancel
        items[i].convertRun = RunNumber.next()
        return ConvertJob(run: items[i].convertRun, id: items[i].id, table: items[i].table, mapping: items[i].mapping, cancellation: cancel)
    }

    public mutating func finish(_ job: ConvertJob, _ result: (conversion: SourceConversion?, error: String?)) {
        guard let i = items.firstIndex(where: { $0.id == job.id }), items[i].convertRun == job.run else { return }
        items[i].converting = nil
        items[i].conversion = result.conversion
        items[i].error = result.error
    }

    /// Changing the shape starts from what detection suggests for it, keeping the entity and system prompt.
    @discardableResult
    public mutating func chooseShape(_ id: String) -> ConvertJob? {
        guard let item = current, item.mapping.shape != id else { return nil }
        let guess = DatasetSources.detect(item.table, item.columns).mapping
        return edit { m in
            var next = guess.shape == id ? guess : m
            next.shape = id
            next.entityColumn = m.entityColumn
            next.systemPrompt = m.systemPrompt
            m = next
        }
    }

    @discardableResult
    public mutating func setColumn(_ field: ColumnField, _ column: String?) -> ConvertJob? {
        if field.speaker { return setSpeaker(column) }
        return edit { $0[keyPath: field.key] = column }
    }

    /// A different speaker column has different names to give roles to: up to twelve, guessed from the usual words.
    @discardableResult
    public mutating func setSpeaker(_ column: String?) -> ConvertJob? {
        guard let item = current else { return nil }
        let index = item.table.column(column)
        var names: [String] = []
        if index >= 0 {
            for row in item.table.rows.prefix(DatasetSources.profileRows) {
                let name = row[index].text
                if Store.isBlank(name) || names.contains(where: { Ordinal.sameIgnoringCase($0, name) }) { continue }
                names.append(name)
                if names.count == 12 { break }
            }
        }
        let inbound = column.map { Ordinal.sameIgnoringCase($0, "inbound") } ?? false
        let pairs = names.map { name -> (String, String) in
            switch name.lowercased() {
            case "true" where inbound: return (name, "user")
            case "false" where inbound: return (name, "assistant")
            case "user", "human", "customer", "client", "prompter": return (name, "user")
            case "assistant", "agent", "bot", "gpt", "support": return (name, "assistant")
            case "system": return (name, "system")
            default: return (name, "skip")
            }
        }
        return edit { $0.speakerColumn = column; $0.setRoles(pairs) }
    }

    @discardableResult
    public mutating func setRole(_ name: String, _ role: String) -> ConvertJob? { edit { $0[role: name] = role } }

    @discardableResult
    public mutating func setEntity(_ column: String?) -> ConvertJob? { edit { $0.entityColumn = column } }

    /// No column means no rule.
    @discardableResult
    public mutating func setRule(_ kind: RuleKind, column: String?, op: String, value: String) -> ConvertJob? {
        let rule = column.map { SourceRule($0, op, value) }
        return edit { m in if kind == .exclude { m.exclude = rule } else { m.contextOnly = rule } }
    }

    // MARK: - Result of the mapping

    public var result: (title: String, lines: [String], failed: Bool) {
        guard let item = current else { return ("", [], false) }
        if let error = item.error { return ("This mapping does not work yet", [error], true) }
        guard let conversion = item.conversion else { return ("Converting…", [], false) }
        let lines = conversion.removed.isEmpty ? ["Nothing was removed."] : conversion.removed.map { "\(n($0.count)) removed · \($0.reason)" }
        return ("\(n(conversion.examples.count)) conversations from \(item.table.file)", lines, false)
    }

    public var examples: [Example] { current?.conversion?.examples ?? [] }
    public var example: Example? { examples.isEmpty ? nil : examples[min(position, examples.count - 1)] }
    public var counter: String { examples.isEmpty ? "No conversations yet" : "\(n(min(position, examples.count - 1) + 1)) of \(n(examples.count))" }
    public var canGoBack: Bool { position > 0 }
    public var canGoForward: Bool { position < examples.count - 1 }
    public mutating func previous() { position = max(0, position - 1) }
    public mutating func next() { position = max(0, min(examples.count - 1, position + 1)) }

    /// Every file has at least one conversation.
    public var ready: Bool { !items.isEmpty && items.allSatisfy { ($0.conversion?.examples.count ?? 0) > 0 } && !loading && !rereading }

    public var mapReason: String {
        if items.isEmpty { return "Add a file first." }
        if rereading || items.contains(where: { $0.conversion == nil && $0.error == nil }) { return "Reading…" }
        if let blocked = items.first(where: { ($0.conversion?.examples.count ?? 0) == 0 }) { return "\(blocked.table.file) has no conversations yet. Check its mapping." }
        return ""
    }

    // MARK: - Split

    public static let splitChoices: [(own: Bool, title: String, detail: String)] = [
        (false, "By entity, 80/20", "AI Gym holds out a fifth of the entities"), (true, "My own held-out file", "One of your files is the whole held-out side"),
    ]

    /// The file whose conversations are the whole held-out side, when that split is chosen and there are at least two files.
    public var heldOutItem: Item? {
        guard ownSplit, items.count >= 2 else { return nil }
        return items.first { $0.id == heldID } ?? items.last
    }

    /// The "Held-out file" picker shows with your own held-out file and at least two files.
    public var showsHeldOutPicker: Bool { ownSplit && items.count >= 2 }
    public var heldOutIndex: Int? { heldOutItem.flatMap { held in items.firstIndex { $0.id == held.id } } }

    public var splitHint: String? {
        guard ownSplit else { return nil }
        return items.count >= 2
            ? "Every conversation in this file is held out, and nothing else is. Training conversations with an entity in it are removed, so the test stays unseen."
            : "Add the held-out file beside your training files with Back to mapping, then Add files, and choose it here."
    }

    /// Chooses the 80/20 split by entity, or a held-out file of your own (the last file until another is chosen), and checks again.
    public mutating func chooseOwnSplit(_ own: Bool) -> CheckJob {
        ownSplit = own
        if own, heldID == nil || !items.contains(where: { $0.id == heldID }) { heldID = items.last?.id }
        return recheck()
    }

    public mutating func chooseHeldOutFile(_ index: Int) -> CheckJob? {
        guard items.indices.contains(index), items[index].id != heldOutItem?.id else { return nil }
        heldID = items[index].id
        return recheck()
    }

    // MARK: - Check and save

    public var total: Int { items.reduce(0) { $0 + ($1.conversion?.examples.count ?? 0) } }

    public var options: CheckOptions {
        let trimmed = seed.trimmingCharacters(in: .whitespaces)
        return CheckOptions(keep: keep, seed: trimmed.isEmpty ? "42" : trimmed, maskPersonal: maskPersonal)
    }

    /// Moves to the check step and hands out the first check.
    public mutating func startCheck() -> CheckJob {
        if tokens != nil && items.contains(where: { item in item.conversion.map { !countedConversions.contains($0.id) } ?? false }) {
            tokens = nil
            tokenCounts = [:]
            showTokens()
            tokenStats = "The mapping changed since tokens were counted. Count them again."
        }
        stage = .check
        exact = min(keep, max(2, total))
        return recheck()
    }

    public mutating func back() { stage = .mapping }

    public mutating func recheck() -> CheckJob {
        checkWork?.cancel()
        let cancel = Cancellation()
        checkWork = cancel
        checkRun = RunNumber.next()
        checking = true
        saveError = nil
        let own = heldOutItem
        return CheckJob(run: checkRun, files: items.filter { $0.id != own?.id }.map { $0.conversion?.examples ?? [] }, heldOut: own.map { $0.conversion?.examples ?? [] },
                        heldOutFile: own?.table.file, heldOutID: own?.id, options: options,
                        long: tokens != nil && leaveLong ? (tokenLimit, tokenCounts, tokenizerName) : nil, cancellation: cancel)
    }

    public mutating func finish(_ job: CheckJob, _ result: Result<CheckReport, Error>) {
        guard job.run == checkRun else { return }
        checking = false
        checkWork = nil
        switch result {
        case let .success(checked):
            report = checked
            longLeftOut = checked.longLeftOut
            checkedHeldOutFile = job.heldOutFile
            checkedHeldOutID = job.heldOutID
        case let .failure(error):
            report = nil
            longLeftOut = nil
            saveError = Self.describe(error)
        }
    }

    public mutating func choosePreset(_ size: Int) -> CheckJob {
        keep = size
        exact = min(size, max(2, total))
        return recheck()
    }

    /// A typed number. Nil when it changes nothing.
    public mutating func setExact(_ value: Int) -> CheckJob? {
        let value = min(max(value, 2), Datasets.maxExamples)
        exact = value
        if value == keep { return nil }
        keep = value
        return recheck()
    }

    public var checkRows: [CheckRow] {
        guard let r = report else { return [] }
        var rows: [CheckRow] = []
        let own = r.ownHeldOut == nil ? nil : checkedHeldOutID
        for item in items {
            let held = own != nil && item.id == own
            rows.append(CheckRow(label: "\(item.table.file)\(held ? " · held out" : "") · conversations", value: n(item.conversion?.examples.count ?? 0), strong: false))
            for removed in item.conversion?.removed ?? [] { rows.append(CheckRow(label: "    removed · \(removed.reason)", value: n(removed.count), strong: false)) }
        }
        if let dropped = longLeftOut { rows.append(CheckRow(label: "Longer than \(n(dropped.limit)) tokens, left out", value: n(dropped.leftOut), strong: false)) }
        rows.append(CheckRow(label: "Exact duplicates removed (first copy kept)", value: n(r.duplicates), strong: false))
        rows.append(CheckRow(label: "Pass every rule", value: n(r.passed), strong: true))
        if r.ownHeldOut != nil {
            rows.append(CheckRow(label: "Training conversations sharing an entity with the held-out file, removed", value: n(r.sameEntity), strong: false))
            if r.sizeLeftOut > 0 { rows.append(CheckRow(label: "Training conversations left out by the size you chose", value: n(r.sizeLeftOut), strong: false)) }
        } else if r.passed > keep { rows.append(CheckRow(label: "Left out by the size you chose", value: n(r.passed - keep), strong: false)) }
        rows.append(CheckRow(label: "Held-out copies of training conversations removed", value: n(r.leaks), strong: false))
        rows.append(CheckRow(label: "In the dataset", value: n(r.examples.count), strong: true))
        return rows
    }

    public var personalText: String {
        guard let r = report else { return "" }
        if r.emails + r.phones == 0 { return "No email addresses or phone numbers were found." }
        return "Found \(n(r.emails)) email address\(r.emails == 1 ? "" : "es") and \(n(r.phones)) phone number\(r.phones == 1 ? "" : "s") by pattern, on this computer. Names are not detected."
    }

    public var sizeNote: String {
        guard let r = report else { return "" }
        return "\(n(r.examples.count)) conversations · about \(String(format: "%.1f", Double(r.bytes) / 1_048_576)) MiB · spread evenly across entities · longest is \(n(r.longestCharacters)) characters"
    }

    public var sizeWarning: String? {
        guard let r = report, r.examples.count > DatasetSources.defaultKeep else { return nil }
        return "More than the default: review takes longer, and a training run sees each conversation only if its steps are at least the size of the training side."
    }

    public var splitNote: String {
        guard let r = report else { return "" }
        if r.ownHeldOut != nil, let file = checkedHeldOutFile {
            return "Held out: \(n(r.heldOut)) conversations from \(file), \(n(r.heldOutEntities)) entit\(r.heldOutEntities == 1 ? "y" : "ies"). Training is the other files, \(n(r.training)) conversations."
        }
        return "\(n(r.heldOutEntities)) of \(n(r.entities)) entities are held out. An entity's conversations always stay on one side."
    }

    public var blocker: String? { report.flatMap { DatasetSources.blocker($0) } }
    public var canSave: Bool { !checking && !saving && report != nil && blocker == nil }
    public var saveReason: String { checking ? "Checking…" : saving ? "Saving…" : saveError ?? blocker ?? "" }

    /// Hands out the save. Nothing on the check step may change until it is done.
    public mutating func startSave(root: URL = Store.root) -> SaveJob? {
        guard let report, !checking, !saving else { return nil }
        let sources = items.map { (table: $0.table, mapping: $0.mapping, conversion: $0.conversion ?? SourceConversion(examples: [], removed: [], conversations: 0)) }
        let job = SaveJob(run: RunNumber.next(), root: root, name: name, heldOutFile: report.ownHeldOut == nil ? nil : checkedHeldOutFile, sources: sources, options: options,
                          report: report, tokens: longLeftOut)
        saveJob = job
        return job
    }

    /// True while this is the save the session waits for.
    public func isCurrent(_ job: SaveJob) -> Bool { job.run == saveJob?.run }

    /// The saved dataset. A failure is kept as the reason shown beside Save.
    public mutating func finish(_ job: SaveJob, _ result: Result<Dataset, Error>) -> Dataset? {
        let current = isCurrent(job)
        if current { saveJob = nil; saveError = nil }
        switch result {
        case let .success(dataset): return dataset
        case let .failure(error):
            if current { saveError = Self.describe(error) }
            return nil
        }
    }

    /// Saves in one step, for work that is already off the main thread.
    public mutating func save(root: URL = Store.root) -> Dataset? {
        guard let job = startSave(root: root) else { return nil }
        return finish(job, job.perform())
    }

    // MARK: - Length in tokens

    public static let tokenIntro = "Training stops on a conversation longer than its training length instead of cutting it short. Count tokens to see which ones would."
    public static let tokenLengthTitles = DatasetTokens.trainingLengths.map { "\(n($0)) tokens" }
    public static let leaveLongTitle = "Leave out conversations longer than the training length"

    /// Count-Tokens.py over every conversation, run off the main thread.
    public struct TokenJob: Sendable {
        public let run: Int
        let files: [[Example]]
        let conversions: Set<UUID>
        let python: String
        let baseModel: String
        let cancellation = Cancellation()
        /// Each conversation's count, gathered while counting so that finishing does no work.
        final class Table: @unchecked Sendable { var counts: [Example: Int] = [:] }
        let table = Table()
        public func perform() -> Result<TokenLengths, Error> {
            Result { () throws -> TokenLengths in
                let examples = files.flatMap { $0 }
                let lengths = try DatasetTokens.count(python: python, baseModel: baseModel, examples: examples, cancel: cancellation)
                for (i, example) in examples.enumerated() { table.counts[example] = lengths.counts[i] }
                return lengths
            }
        }
        public func cancel() { cancellation.cancel() }
    }

    public var tokenLimit: Int { DatasetTokens.trainingLengths[max(0, min(tokenLengthIndex, DatasetTokens.trainingLengths.count - 1))] }
    public var canCountTokens: Bool { !countingTokens && total > 0 }

    /// Counts tokens with Training lab's base model and Python. Nil when there is nothing to count or a count is running.
    public mutating func countTokens(python: String, baseModel: String) -> TokenJob? {
        guard total > 0, !countingTokens else { return nil }
        tokenRun = RunNumber.next()
        countingTokens = true
        tokenStats = "Counting tokens for \(n(total)) conversations…"
        let job = TokenJob(run: tokenRun, files: items.map { $0.conversion?.examples ?? [] }, conversions: Set(items.compactMap { $0.conversion?.id }), python: python, baseModel: baseModel)
        tokenWork = job.cancellation
        return job
    }

    /// A finished count shows its chart and checks again, leaving out what is too long.
    public mutating func finish(_ job: TokenJob, _ result: Result<TokenLengths, Error>) -> CheckJob? {
        guard job.run == tokenRun else { return nil }
        countingTokens = false
        tokenWork = nil
        switch result {
        case let .success(counted):
            tokenCounts = job.table.counts
            countedConversions = job.conversions
            tokens = counted
            tokenizerName = DatasetTokens.tokenizerName(job.baseModel)
            showTokens()
            return recheck()
        case let .failure(error):
            tokenStats = Self.describe(error)
            return nil
        }
    }

    /// Another training length; in the check step with tokens counted, checks again.
    public mutating func chooseTokenLength(_ index: Int) -> CheckJob? {
        guard DatasetTokens.trainingLengths.indices.contains(index) else { return nil }
        tokenLengthIndex = index
        showTokens()
        return stage == .check && tokens != nil ? recheck() : nil
    }

    public mutating func setLeaveLong(_ on: Bool) -> CheckJob {
        leaveLong = on
        return recheck()
    }

    mutating func showTokens() {
        guard let lengths = tokens else { return }
        let limit = tokenLimit, over = lengths.over(limit)
        tokenStats = "Counted with \(tokenizerName)'s tokenizer. Median \(n(lengths.median)) · 95th percentile \(n(lengths.percentile95)) · longest \(n(lengths.longest)) tokens. "
            + (over == 0 ? "All fit in \(n(limit)) tokens." : "\(n(over)) conversation\(over == 1 ? " is" : "s are") over \(n(limit)) tokens and would stop a run of that length.")
    }

    /// 24 bars from 0 to the longest count, each marked when it starts at or past the training length. Nil before a count.
    public var tokenBars: [(count: Int, over: Bool)]? {
        guard let lengths = tokens else { return nil }
        let bins = lengths.histogram(24), width = Double(max(1, lengths.longest)) / 24, limit = Double(tokenLimit)
        return bins.enumerated().map { ($1, Double($0) * width >= limit) }
    }

    /// The chart's accessible name.
    public var tokenBarsLabel: String {
        guard let lengths = tokens else { return "" }
        return "Token lengths of \(lengths.counts.count) conversations; \(lengths.over(tokenLimit)) are over \(tokenLimit) tokens"
    }
}
