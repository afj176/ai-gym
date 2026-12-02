import Foundation

// Autopilot: Agent lab tools that find and add a dataset from Hugging Face. Each runs only after the user approves its step, and
// does what the Add dataset screen does with the same code: the Hugging Face panel of an AddDatasetSession searches, reviews, downloads
// the split's Parquet files and joins the same mapping, check and save steps. Mirrors windows/src/AiGym/AutopilotTools.cs.
// Approving a dataset for export stays with the user.

/// What a tool did, for the Datasets screens to show it happening.
public enum AutopilotShow: @unchecked Sendable {
    case search(query: String, results: [HubDataset])
    case review(dataset: HubDataset, review: HubReview, preview: HubPreview?)
    case imported(dataset: Dataset, mapping: SourceMapping, report: CheckReport)
}

/// A tool's outcome: the step result's summary and data, and what to show.
public struct AutopilotOutcome: @unchecked Sendable {
    public let summary: String
    public let data: JSON
    public let show: AutopilotShow
}

public enum Autopilot {
    public static let searchResults = 8, previewRows = 3
    public static let importQualification = "Saved, not approved. The user reviews the examples and approves export in Datasets."

    static func clip(_ text: String, _ length: Int) -> String {
        let units = Array(text.utf16)
        return units.count <= length ? text : String(decoding: units.prefix(length), as: UTF16.self) + "…"
    }

    static func licence(_ text: String) -> String { text.isEmpty ? "none stated" : text }

    /// Runs one job of the panel to its end and hands the result back, as the screen does, then returns the result itself.
    static func run<T>(_ job: SourceJob<Result<T, Error>>, progress: @escaping (Double) -> Void = { _ in }) -> Result<T, Error> {
        job.perform(progress: progress)
    }

    /// The most downloaded matches, without gated ones, which Autopilot cannot open. Nothing else is filtered.
    public static func search(_ client: HubDatasetClient, query raw: String, cancel: Cancellation? = nil) throws -> AutopilotOutcome {
        let query = Store.trim(raw)
        guard (2...200).contains(query.utf16.count) else { throw LabError("Search for 2–200 characters.") }
        var session = AddDatasetSession(hub: client)
        session.choose(.hub)
        session.hub.query = query
        session.hub.hideGated = true
        guard let job = session.hub.search() else { throw LabError("Search for 2–200 characters.") }
        cancel?.onCancel { job.cancel() }
        let result = run(job)
        session.hub.finish(job, result)
        if case let .failure(error) = result { throw error }
        let found = Array(session.hub.results.prefix(searchResults))
        let data: JSON = .object([("query", .string(query)), ("results", .array(found.map { d in
            .object([("dataset", .string(d.id)), ("license", .string(licence(d.license))), ("nonCommercial", .bool(d.nonCommercial)), ("rows", .string(d.size)),
                     ("downloads", .int(Int(d.downloads))), ("tasks", .array(d.tasks.map { .string($0) }))])
        }))])
        let summary = found.isEmpty ? "No open datasets found for \"\(query)\"."
            : "\(found.count) open datasets for \"\(query)\", most downloaded first: \(found.prefix(3).map(\.id).joined(separator: ", "))."
        return AutopilotOutcome(summary: summary, data: data, show: .search(query: query, results: found))
    }

    /// Opens a dataset in the panel: its review, then the first rows of a split. Throws when the review fails.
    static func open(_ session: inout AddDatasetSession, _ id: String, gated: (String) -> String, cancel: Cancellation?) throws -> HubReview {
        let repo = try HubDatasetClient.repo(Store.trim(id))
        let job = session.hub.open(HubDataset(id: repo, license: "", tags: [], downloads: 0, likes: 0, updated: "", gated: false))
        cancel?.onCancel { job.cancel() }
        let result = run(job)
        let rows = session.hub.finish(job, result)
        if case let .failure(error) = result { throw error }
        guard let review = session.hub.review else { throw LabError("The review was stopped.") }
        if review.gated { throw SetupRequired(reason: gated(review.id)) }
        if let rows { session.hub.finish(rows, run(rows)) }
        return review
    }

    /// Licence, splits and the first rows with column types, so a plan can choose a split. Nothing is read beyond the preview.
    public static func review(_ client: HubDatasetClient, dataset id: String, cancel: Cancellation? = nil) throws -> AutopilotOutcome {
        var session = AddDatasetSession(hub: client)
        session.choose(.hub)
        let review = try open(&session, id, gated: { "\($0) is gated. Accept its terms on Hugging Face and add a read token, or add it yourself from Datasets." }, cancel: cancel)
        let split = review.splits[0]
        let preview = session.hub.preview
        let columns: [JSON] = preview.map { p in p.columns.enumerated().map { i, c in .object([("name", .string(c)), ("type", .string(i < p.types.count ? p.types[i] : ""))]) } } ?? []
        let samples: [JSON] = preview.map { p in p.rows.prefix(previewRows).map { row in
            .object(p.columns.enumerated().map { i, c in (c, .string(clip(i < row.count ? row[i].text : "", 200))) })
        } } ?? []
        let data: JSON = .object([
            ("dataset", .string(review.id)), ("commit", .string(review.revision)), ("license", .string(licence(review.license))),
            ("splits", .array(review.splits.map { .object([("config", .string($0.config)), ("split", .string($0.split)), ("rows", .int(Int($0.rows))), ("bytes", .int(Int($0.parquetBytes)))]) })),
            ("columns", .array(columns)), ("sampleRows", .array(samples)),
        ])
        let summary = "\(review.id): \(review.splits.count) split\(review.splits.count == 1 ? "" : "s"), first is \(split.split) with \(AddDatasetSession.n(Int(split.rows))) rows; licence \(licence(review.license))"
            + (preview.map { "; columns \($0.columns.prefix(8).joined(separator: ", "))." } ?? ".")
        let dataset = session.hub.opened.map { HubDataset(id: review.id, license: review.license, tags: $0.tags, downloads: $0.downloads, likes: $0.likes, updated: $0.updated, gated: review.gated) }
            ?? HubDataset(id: review.id, license: review.license, tags: [], downloads: 0, likes: 0, updated: "", gated: review.gated)
        return AutopilotOutcome(summary: summary, data: data, show: .review(dataset: dataset, review: review, preview: preview))
    }

    /// Downloads one split, maps it with what detection suggests, checks it, keeps up to `keep` conversations and saves a new
    /// dataset, all through an Add dataset session. Refuses when the columns are not recognised, so nothing is saved on a guess;
    /// the first-rows preview is checked before anything is downloaded. `progress` gets a message and KiB done of KiB to fetch.
    public static func importSplit(_ client: HubDatasetClient, root: URL = Store.root, dataset id: String, split wanted: String, keep: Int,
                                   progress: ((String, Int?, Int?) -> Void)? = nil, cancel: Cancellation? = nil) throws -> AutopilotOutcome {
        guard (2...Datasets.maxExamples).contains(keep) else { throw LabError("Keep between 2 and 1,000,000 conversations.") }
        var session = AddDatasetSession(hub: client)
        session.choose(.hub)
        let review = try open(&session, id, gated: { "\($0) is gated. Add it yourself from Datasets after accepting its terms." }, cancel: cancel)
        let name = Store.trim(wanted)
        guard let index = review.splits.firstIndex(where: { Ordinal.sameIgnoringCase($0.split, name) || Ordinal.sameIgnoringCase($0.config + "/" + $0.split, name) }) else {
            throw LabError("\(review.id) has no split called \(wanted). It has: \(review.splits.map(\.split).joined(separator: ", ")).")
        }
        let split = review.splits[index]
        if index != session.hub.splitIndex, let rows = session.hub.chooseSplit(index) {
            session.hub.finish(rows, run(rows))
        }
        // Check the columns on the free preview first, so a dataset that cannot be mapped is refused before a large download.
        if let preview = session.hub.preview, !preview.rows.isEmpty {
            let sample = SourceTable(path: review.id, label: review.id, format: "Parquet", encoding: "Parquet", sha256: "", bytes: 0, columns: preview.columns, rows: preview.rows)
            if !DatasetSources.detect(sample, DatasetSources.profile(sample)).confident {
                throw SetupRequired(reason: "The columns of \(review.id) were not recognised (\(preview.columns.prefix(8).joined(separator: ", "))), so nothing was downloaded. Add it from Datasets and map the columns yourself.")
            }
        }
        if cancel?.isCancelled == true { throw CancellationError() }
        guard let read = session.hub.read(root: root) else { throw LabError("The split could not be downloaded.") }
        cancel?.onCancel { read.cancel() }
        let total = HubDatasetClient.chosen(review, split).bytes
        var reading = false
        let rows = run(read) { fraction in
            if reading { return }
            if fraction >= 1 { reading = true; progress?("Reading and mapping the rows", nil, nil) }
            else { progress?("Downloading", Int(Int64(fraction * Double(total)) >> 10), Int(total >> 10)) }
        }
        if !reading, case .success = rows { progress?("Reading and mapping the rows", nil, nil) }
        session.finishHub(read, rows, originNote: "added by Autopilot")
        if case let .failure(error) = rows { throw cancel?.isCancelled == true ? CancellationError() : error }
        guard let item = session.current else { throw LabError("The rows could not be added.") }
        if !item.confident {
            throw SetupRequired(reason: "The columns of \(review.id) were not recognised (\(item.table.columns.prefix(8).joined(separator: ", "))). Add it from Datasets and map the columns yourself.")
        }
        if let error = item.error { throw LabError(error) }
        guard let conversion = item.conversion else { throw LabError("The rows could not be turned into conversations.") }
        _ = session.startCheck()
        let check = session.choosePreset(keep)
        if let cancel { cancel.onCancel { check.cancel() } }
        session.finish(check, check.perform())
        if cancel?.isCancelled == true { throw CancellationError() }
        if let failed = session.saveError { throw LabError(failed) }
        if let blocker = session.blocker { throw SetupRequired(reason: blocker) }
        guard let report = session.report else { throw LabError("The check did not finish.") }
        guard let dataset = session.save(root: root) else { throw LabError(session.saveReason) }
        let map = item.mapping
        let data: JSON = .object([
            ("datasetId", .verbatim(dataset.id)), ("name", .string(dataset.name)), ("source", .string(item.table.origin)), ("shape", .string(map.shape)),
            ("entityColumn", .optional(map.entityColumn)), ("why", .string(item.why)), ("rows", .int(item.table.rows.count)), ("conversations", .int(conversion.examples.count)),
            ("removed", conversion.removedJSON), ("duplicates", .int(report.duplicates)), ("leaks", .int(report.leaks)), ("saved", .int(report.examples.count)),
            ("entities", .int(report.entities)), ("heldOutEntities", .int(report.heldOutEntities)), ("training", .int(report.training)), ("heldOut", .int(report.heldOut)),
            ("emails", .int(report.emails)), ("phones", .int(report.phones)),
        ])
        let summary = "Saved \(AddDatasetSession.n(report.examples.count)) conversations as \(dataset.name) (\(AddDatasetSession.shapeTitle(map.shape)), entity \(map.entityColumn ?? "per row")). "
            + "It is not approved for export: review it in Datasets first."
        return AutopilotOutcome(summary: summary, data: data, show: .imported(dataset: dataset, mapping: map, report: report))
    }
}

extension AddDatasetSession {
    /// Shows on the Hugging Face panel what an approved Agent lab step just did, as if it had been typed and clicked here.
    /// Anything the panel was doing is stopped first. The mapping and check steps of files already added are left as they are.
    public mutating func showAutopilot(_ shown: AutopilotShow) {
        switch shown {
        case let .search(query, results):
            stopSources()
            back()
            choose(.hub)
            hub.showSearch(query, results)
        case let .review(dataset, review, preview):
            stopSources()
            back()
            choose(.hub)
            hub.showReview(dataset, review, preview)
        case .imported:
            break
        }
    }
}
