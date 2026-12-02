import Foundation

// The Hugging Face and Kaggle panels of "Add a dataset": search, review, choose a split or a file, then download it.
// Mirrors the Hugging Face and Kaggle parts of windows/src/AiGym/MainWindow.GymAddDataset.cs. A finished read becomes an
// ordinary AddDatasetSession.Item and joins the same mapping and check steps as your own files.
// As elsewhere in AddDatasetSession, network work is handed out as a job: run `perform()` off the main thread, then hand
// the result back with `finish`. Each new job stops the one before it, and a result from a stopped job is ignored.

/// One piece of network work. Progress is reported as a fraction, at most once per whole percent.
public struct SourceJob<Value>: @unchecked Sendable {
    public let run: Int
    let cancellation: Cancellation
    let work: (Cancellation, @escaping (Double) -> Void) -> Value
    init<T>(run: Int, cancellation: Cancellation, _ body: @escaping (Cancellation, @escaping (Double) -> Void) throws -> T) where Value == Result<T, Error> {
        self.run = run
        self.cancellation = cancellation
        self.work = { cancel, progress in Result { try body(cancel, progress) } }
    }

    public func perform(progress: @escaping (Double) -> Void = { _ in }) -> Value {
        var last = -1.0
        return work(cancellation) { fraction in
            let value = max(0, min(1, fraction))
            if value - last >= 0.01 || (value == 1 && last < 1) { last = value; progress(value) }
        }
    }

    public func cancel() { cancellation.cancel() }
    public var isCancelled: Bool { cancellation.isCancelled }
}

/// Hands out jobs and remembers which one is current.
struct JobClock {
    var run = 0
    var current: Cancellation?
    mutating func next() -> (Int, Cancellation) {
        current?.cancel()
        // Unique across sessions, so a result of a closed view is never taken for one of a newer view.
        run = RunNumber.next()
        let cancellation = Cancellation()
        current = cancellation
        return (run, cancellation)
    }
    mutating func stop() { current?.cancel(); current = nil; run = RunNumber.next() }
}

func message(_ error: Error) -> String { AddDatasetSession.describe(error) }

// MARK: - Hugging Face

public struct HubPanel {
    public static let tasks: [(label: String, id: String)] = [("Any task", ""), ("Text generation", "text-generation"), ("Question answering", "question-answering"),
                                                             ("Summarization", "summarization"), ("Translation", "translation")]
    public static let licenses: [(label: String, id: String)] = [("Any licence", ""), ("Apache-2.0", "apache-2.0"), ("MIT", "mit"), ("CC BY 4.0", "cc-by-4.0"),
                                                                ("CC BY-SA 4.0", "cc-by-sa-4.0"), ("CC0 1.0", "cc0-1.0")]
    public static let intro = "Results come from the Hub's own tags, sorted by downloads. Columns and rows are checked when you open a dataset."
    public static let about = "Only the dataset's description and its Parquet files are fetched. Nothing in a dataset is ever run."

    public let client: HubDatasetClient
    public var query = ""
    public var task = 0
    public var license = 0
    public var hideGated = false
    public private(set) var status = HubPanel.intro
    public private(set) var searching = false
    public private(set) var results: [HubDataset] = []
    /// The dataset being reviewed, as search found it.
    public private(set) var opened: HubDataset?
    public private(set) var review: HubReview?
    public private(set) var reviewError: String?
    public private(set) var splitIndex = 0
    public private(set) var preview: HubPreview?
    public private(set) var previewNote = ""
    public private(set) var reading = false
    public private(set) var progress = 0.0
    public private(set) var note = ""
    var clock = JobClock()

    public init(client: HubDatasetClient = HubDatasetClient()) { self.client = client }

    mutating func next() -> (Int, Cancellation) {
        searching = false
        reading = false
        return clock.next()
    }

    /// Stops the search, review or read in flight. A stopped read says so.
    public mutating func stop() { if reading { note = SourceWeb.stopped }; clock.stop(); searching = false; reading = false }

    // Search

    public mutating func search() -> SourceJob<Result<[HubDataset], Error>>? {
        let query = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { status = "Type what the conversations are about, such as customer support."; return nil }
        let (run, cancel) = next()
        searching = true
        status = "Searching Hugging Face…"
        let client = self.client, task = Self.tasks[max(0, min(self.task, Self.tasks.count - 1))].id
        let license = Self.licenses[max(0, min(self.license, Self.licenses.count - 1))].id
        return SourceJob(run: run, cancellation: cancel) { cancel, _ in try client.search(query, task: task, license: license, cancel: cancel) }
    }

    public mutating func finish(_ job: SourceJob<Result<[HubDataset], Error>>, _ result: Result<[HubDataset], Error>) {
        guard job.run == clock.run else { return }
        searching = false
        switch result {
        case let .success(found):
            results = hideGated ? found.filter { !$0.gated } : found
            status = results.isEmpty ? "Nothing matched. Try fewer words or another filter."
                : "\(AddDatasetSession.n(results.count)) dataset\(results.count == 1 ? "" : "s"), most downloaded first. Size is the Hub's own bucket; exact rows show when you open one."
        case let .failure(error):
            if !job.cancellation.isCancelled { status = message(error) }
        }
    }

    public static func resultDetail(_ d: HubDataset) -> String {
        "\(AddDatasetSession.n(Int(d.downloads))) downloads last month" + (d.tasks.isEmpty ? "" : " · " + d.tasks.prefix(2).joined(separator: ", "))
            + (d.updated.count >= 10 ? " · updated " + d.updated.prefix(10) : "")
    }

    static func licensePill(_ license: String, nonCommercial: Bool) -> (text: String, tone: AddDatasetSession.Tone) {
        (license.isEmpty ? "No licence stated" : license, license.isEmpty || nonCommercial ? .warn : .neutral)
    }

    public static func resultPills(_ d: HubDataset) -> [(text: String, tone: AddDatasetSession.Tone)] {
        var pills: [(text: String, tone: AddDatasetSession.Tone)] = []
        if !d.size.isEmpty {
            pills.append((d.size.replacingOccurrences(of: "<n<", with: " to ").replacingOccurrences(of: "n<", with: "under ").replacingOccurrences(of: "n>", with: "over ") + " rows", .neutral))
        }
        pills.append(licensePill(d.license, nonCommercial: d.nonCommercial))
        if d.gated { pills.append(("Gated", .warn)) }
        for format in d.formats.prefix(2) { pills.append((format, .neutral)) }
        return pills
    }

    // Review

    public mutating func open(_ dataset: HubDataset) -> SourceJob<Result<HubReview, Error>> {
        let (run, cancel) = next()
        opened = dataset
        review = nil
        reviewError = nil
        preview = nil
        previewNote = ""
        note = ""
        splitIndex = 0
        let client = self.client, id = dataset.id
        return SourceJob(run: run, cancellation: cancel) { cancel, _ in try client.review(id, cancel: cancel) }
    }

    /// A finished review hands out the first rows of the first split.
    public mutating func finish(_ job: SourceJob<Result<HubReview, Error>>, _ result: Result<HubReview, Error>) -> SourceJob<Result<HubPreview, Error>>? {
        guard job.run == clock.run else { return nil }
        switch result {
        case let .success(found):
            review = found
            return chooseSplit(0)
        case let .failure(error):
            if !job.cancellation.isCancelled { reviewError = message(error) }
            return nil
        }
    }

    public var reviewing: Bool { opened != nil && review == nil && reviewError == nil }

    public var factPills: [(text: String, tone: AddDatasetSession.Tone)] {
        guard let review else { return [] }
        return [Self.licensePill(review.license, nonCommercial: opened?.nonCommercial ?? false), (review.gated ? "Gated" : "Public", review.gated ? .warn : .neutral),
                ("Commit " + review.revision.prefix(7), .neutral)]
    }

    public var factNotes: [String] {
        guard let review else { return [] }
        var notes: [String] = []
        if opened?.nonCommercial ?? false { notes.append("Non-commercial licence: an adapter trained on this data inherits that limit.") }
        if review.license.isEmpty { notes.append("The dataset states no licence. Read its page before you use it.") }
        if review.gated { notes.append("Gated: accept the terms on the dataset's page, then add a Hugging Face read token under Models › Find models.") }
        if review.splits.contains(where: { !$0.split.lowercased().hasPrefix("train") }) { notes.append("Import a training split. AI Gym makes its own held-out side by entity, or read the test split too and choose it as your own held-out file in the Split step.") }
        return notes
    }

    public var splitTitles: [String] { review?.splits.map(\.title) ?? [] }

    /// What choosing a split downloads: its size, and for a split over 256 MB in several files, that only the first files are.
    public static func sizeNote(_ review: HubReview, _ split: HubSplit) -> String {
        let files = HubDatasetClient.files(review, split).count
        return split.parquetBytes > HubDatasetClient.maxDownloadBytes && files > 1
            ? "This split is \(HubDatasetClient.size(split.parquetBytes)) in \(files) files. The first files, up to 256 MB, are downloaded."
            : "\(HubDatasetClient.size(split.parquetBytes)) over HTTPS from huggingface.co, at commit \(review.parquetRevision.prefix(7))"
    }
    public var split: HubSplit? { review.flatMap { splitIndex < $0.splits.count ? $0.splits[splitIndex] : nil } }

    public mutating func chooseSplit(_ index: Int) -> SourceJob<Result<HubPreview, Error>>? {
        guard let review, review.splits.indices.contains(index) else { return nil }
        let (run, cancel) = next()
        splitIndex = index
        let split = review.splits[index]
        note = Self.sizeNote(review, split)
        preview = nil
        previewNote = "Loading the first rows…"
        let client = self.client, id = review.id
        return SourceJob(run: run, cancellation: cancel) { cancel, _ in try client.firstRows(id, config: split.config, split: split.split, cancel: cancel) }
    }

    public mutating func finish(_ job: SourceJob<Result<HubPreview, Error>>, _ result: Result<HubPreview, Error>) {
        guard job.run == clock.run else { return }
        switch result {
        case let .success(rows):
            preview = rows
            previewNote = "First \(min(rows.rows.count, 6)) rows, served by the Hub's dataset viewer. Nothing has been downloaded."
        case let .failure(error):
            if !job.cancellation.isCancelled { previewNote = message(error) }
        }
    }

    /// The first six rows of the first eight columns, one line per cell and cut at 90 characters, with each column's type.
    public var previewGrid: (columns: [String], types: [String], rows: [[String]]) {
        guard let preview else { return ([], [], []) }
        let shown = min(preview.columns.count, 8)
        let rows = preview.rows.prefix(6).map { row in (0..<shown).map { c in AddDatasetSession.cell(c < row.count ? row[c].text : "") } }
        return (Array(preview.columns.prefix(shown)), Array(preview.types.prefix(shown)), rows)
    }

    // Download

    /// A downloaded split, read as one table, and how many of its files were taken.
    public struct Download: @unchecked Sendable {
        public let item: AddDatasetSession.Item
        public let files: Int
        public let filesAvailable: Int
    }

    public var canRead: Bool { review != nil && !reading }

    /// "Download and map columns": the split's Parquet files, up to 256 MB, then the rows read as one table.
    public mutating func read(root: URL = Store.root) -> SourceJob<Result<Download, Error>>? {
        guard let review, let split, !reading else { return nil }
        let (run, cancel) = next()
        reading = true
        progress = 0
        let client = self.client
        return SourceJob(run: run, cancellation: cancel) { cancel, report in
            let download = try client.download(review, split, root: root, progress: { done, total in report(total == 0 ? 0 : Double(done) / Double(total)) }, cancel: cancel)
            if cancel.isCancelled { throw DatasetError(SourceWeb.stopped) }
            let table = try DatasetSources.readParts(download.paths, label: HubDatasetClient.label(review, split), origin: HubDatasetClient.origin(review, split), cancel: cancel)
            return Download(item: AddDatasetSession.Item.make(table, cancel: cancel), files: download.files, filesAvailable: download.filesAvailable)
        }
    }

    /// Download progress; once every file is there, the rows are being read.
    public mutating func progressed<T>(_ job: SourceJob<T>, _ fraction: Double) {
        guard job.run == clock.run && reading else { return }
        progress = fraction
        if fraction >= 1 { note = "Reading the rows…" }
    }

    // Autopilot

    /// Shows a search an approved Agent lab step ran, with its results.
    mutating func showSearch(_ query: String, _ found: [HubDataset]) {
        clock.stop()
        self.query = query
        searching = false
        reading = false
        results = found
        opened = nil
        review = nil
        reviewError = nil
        preview = nil
        previewNote = ""
        note = ""
        status = found.isEmpty ? "Nothing matched. Try fewer words or another filter."
            : "Autopilot searched for \"\(query)\": \(AddDatasetSession.n(found.count)) open dataset\(found.count == 1 ? "" : "s"), most downloaded first."
    }

    /// Shows a review an approved Agent lab step ran, with the first rows of its first split. Nothing is read.
    mutating func showReview(_ dataset: HubDataset, _ found: HubReview, _ rows: HubPreview?) {
        clock.stop()
        searching = false
        reading = false
        if !results.contains(where: { $0.id == dataset.id }) { query = dataset.id }
        opened = results.first { $0.id == dataset.id } ?? dataset
        review = found
        reviewError = nil
        splitIndex = 0
        preview = rows
        let split = found.splits.first
        note = split.map { Self.sizeNote(found, $0) } ?? ""
        previewNote = rows.map { "First \(min($0.rows.count, 6)) rows, served by the Hub's dataset viewer. Nothing has been downloaded." }
            ?? "Hugging Face has no preview of this split."
    }

    mutating func finish(_ job: SourceJob<Result<Download, Error>>, _ result: Result<Download, Error>) -> Download? {
        guard job.run == clock.run else { return nil }
        reading = false
        switch result {
        case let .success(download): note = ""; return download
        case let .failure(error): note = job.cancellation.isCancelled ? SourceWeb.stopped : message(error); return nil
        }
    }
}

// MARK: - Kaggle

public struct KagglePanel {
    public static let intro = "Kaggle search returns names, sizes and licences. Rows are seen after a file is downloaded."
    public static let about = "Public datasets need no Kaggle account. Only the file you choose is downloaded, and nothing in it is ever run."
    public static let noPreview = "Kaggle has no row preview. The file opens in the same preview as your own files once it is downloaded; try a small sample file first if there is one."

    public let client: KaggleClient
    public var query = ""
    public private(set) var status = KagglePanel.intro
    public private(set) var searching = false
    public private(set) var results: [KaggleDataset] = []
    /// The dataset chosen from the results, and what viewing it gave.
    public private(set) var opened: KaggleDataset?
    public private(set) var dataset: KaggleDataset?
    public private(set) var files: [KaggleFile] = []
    public private(set) var viewError: String?
    public private(set) var fileIndex: Int?
    public private(set) var downloading = false
    public private(set) var progress = 0.0
    public private(set) var note = ""
    var clock = JobClock()

    public init(client: KaggleClient = KaggleClient()) { self.client = client }

    mutating func next() -> (Int, Cancellation) {
        searching = false
        downloading = false
        return clock.next()
    }

    /// Stops the search, listing or download in flight. A stopped download says so.
    public mutating func stop() { if downloading { note = SourceWeb.stopped }; clock.stop(); searching = false; downloading = false }

    public mutating func search() -> SourceJob<Result<[KaggleDataset], Error>>? {
        let query = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { status = "Type what the conversations are about, such as customer support."; return nil }
        let (run, cancel) = next()
        searching = true
        status = "Searching Kaggle…"
        let client = self.client
        return SourceJob(run: run, cancellation: cancel) { cancel, _ in try client.search(query, cancel: cancel) }
    }

    public mutating func finish(_ job: SourceJob<Result<[KaggleDataset], Error>>, _ result: Result<[KaggleDataset], Error>) {
        guard job.run == clock.run else { return }
        searching = false
        switch result {
        case let .success(found):
            results = found
            status = found.isEmpty ? "Nothing matched. Try fewer words." : "\(AddDatasetSession.n(found.count)) dataset\(found.count == 1 ? "" : "s") from Kaggle's first page of results."
        case let .failure(error):
            if !job.cancellation.isCancelled { status = message(error) }
        }
    }

    public static func title(_ d: KaggleDataset) -> String { d.title.isEmpty ? d.ref : d.title }
    static func usability(_ d: KaggleDataset) -> String { String(format: "%.1f", d.usability * 10) + " of 10" }
    public static func resultDetail(_ d: KaggleDataset) -> String { "\(d.ref) · \(AddDatasetSession.n(Int(d.downloads))) downloads · usability \(usability(d))" }
    public static func resultPills(_ d: KaggleDataset) -> [(text: String, tone: AddDatasetSession.Tone)] {
        [(HubDatasetClient.size(d.bytes), .neutral), HubPanel.licensePill(d.license, nonCommercial: d.nonCommercial)]
    }

    public mutating func open(_ chosen: KaggleDataset) -> SourceJob<Result<(KaggleDataset, [KaggleFile]), Error>> {
        let (run, cancel) = next()
        opened = chosen
        dataset = nil
        files = []
        fileIndex = nil
        viewError = nil
        note = ""
        let client = self.client, ref = chosen.ref
        return SourceJob(run: run, cancellation: cancel) { cancel, _ in (try client.view(ref, cancel: cancel), try client.files(ref, cancel: cancel)) }
    }

    public mutating func finish(_ job: SourceJob<Result<(KaggleDataset, [KaggleFile]), Error>>, _ result: Result<(KaggleDataset, [KaggleFile]), Error>) {
        guard job.run == clock.run else { return }
        switch result {
        case let .success((viewed, listed)):
            dataset = viewed
            files = listed
            // Start on the smallest readable file: it is the cheapest way to see the columns.
            fileIndex = listed.indices.filter { listed[$0].readable && listed[$0].safe }.min { listed[$0].bytes < listed[$1].bytes }
            if !listed.contains(where: \.readable) { note = "None of this dataset's files is JSONL, JSON, CSV, TSV or Parquet." }
        case let .failure(error):
            if !job.cancellation.isCancelled { viewError = message(error) }
        }
    }

    public var viewing: Bool { opened != nil && dataset == nil && viewError == nil }

    public var factLine: String { dataset.map { $0.ref + ($0.subtitle.isEmpty ? "" : " · " + $0.subtitle) } ?? "" }

    public var factPills: [(text: String, tone: AddDatasetSession.Tone)] {
        guard let d = dataset else { return [] }
        return [HubPanel.licensePill(d.license, nonCommercial: d.nonCommercial), ("Version \(d.version)", .neutral), ("Usability " + Self.usability(d), .neutral)]
    }

    public var factNotes: [String] { dataset?.nonCommercial ?? false ? ["Non-commercial licence: an adapter trained on this data inherits that limit."] : [] }

    public static func fileDetail(_ f: KaggleFile) -> String {
        HubDatasetClient.size(f.bytes) + (!f.readable ? " · this file type cannot be imported" : !f.safe ? " · this file name cannot be stored safely" : "")
    }
    public static func choosable(_ f: KaggleFile) -> Bool { f.readable && f.safe }

    public mutating func chooseFile(_ index: Int) {
        guard files.indices.contains(index), Self.choosable(files[index]) else { return }
        fileIndex = index
    }

    public var file: KaggleFile? { fileIndex.flatMap { files.indices.contains($0) ? files[$0] : nil } }
    public var canDownload: Bool { dataset != nil && file != nil && !downloading }

    public static func origin(_ d: KaggleDataset, _ f: KaggleFile) -> String { "Kaggle · \(d.ref) · version \(d.version) · \(f.name)" }

    public mutating func download(root: URL = Store.root) -> SourceJob<Result<AddDatasetSession.Item, Error>>? {
        guard let dataset, let file, !downloading else { return nil }
        let (run, cancel) = next()
        downloading = true
        progress = 0
        note = ""
        let client = self.client
        return SourceJob(run: run, cancellation: cancel) { cancel, report in
            let path = try client.download(dataset, file, root: root, progress: { done, total in report(total > 0 ? Double(done) / Double(total) : 0) }, cancel: cancel)
            let label = dataset.ref + " · " + (file.name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
            return AddDatasetSession.Item.make(DatasetSources.named(try DatasetSources.read(path, cancel: cancel), label: label, origin: Self.origin(dataset, file)), cancel: cancel)
        }
    }

    public mutating func progressed<T>(_ job: SourceJob<T>, _ fraction: Double) { if job.run == clock.run && downloading { progress = fraction } }

    mutating func finish(_ job: SourceJob<Result<AddDatasetSession.Item, Error>>, _ result: Result<AddDatasetSession.Item, Error>) -> AddDatasetSession.Item? {
        guard job.run == clock.run else { return nil }
        downloading = false
        switch result {
        case let .success(item): note = ""; return item
        case let .failure(error): note = job.cancellation.isCancelled ? SourceWeb.stopped : message(error); return nil
        }
    }
}
