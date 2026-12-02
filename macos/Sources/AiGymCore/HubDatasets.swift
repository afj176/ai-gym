import Foundation

// Hugging Face datasets: search, review before download, then fetch one split as Parquet at a pinned commit.
// Mirrors windows/src/AiGym/HubDatasets.cs. Only metadata and Parquet files are fetched. A dataset's loading script or
// other code is never downloaded or run.

public struct HubDataset: Equatable, Sendable {
    public let id: String
    public let license: String
    public let tags: [String]
    public let downloads: Int64
    public let likes: Int64
    public let updated: String
    public let gated: Bool

    public init(id: String, license: String, tags: [String], downloads: Int64, likes: Int64, updated: String, gated: Bool) {
        self.id = id; self.license = license; self.tags = tags; self.downloads = downloads; self.likes = likes; self.updated = updated; self.gated = gated
    }

    public var name: String { id.split(separator: "/").last.map(String.init) ?? id }
    public var publisher: String { id.contains("/") ? String(id.split(separator: "/")[0]) : "" }
    func tagged(_ prefix: String) -> [String] { tags.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) } }
    /// The Hub's size bucket, such as 10K<n<100K. Search results carry no exact row count.
    public var size: String { tagged("size_categories:").first ?? "" }
    public var tasks: [String] { tagged("task_categories:") }
    public var formats: [String] { tagged("format:") }
    public var languages: [String] { tagged("language:") }
    public var nonCommercial: Bool { license.lowercased().contains("-nc") }
}

public struct HubSplit: Equatable, Sendable {
    public let config: String
    public let split: String
    public let rows: Int64
    public let parquetBytes: Int64
    public init(config: String, split: String, rows: Int64, parquetBytes: Int64) { self.config = config; self.split = split; self.rows = rows; self.parquetBytes = parquetBytes }
    /// As the split picker shows it: subset (unless default), split, rows and size.
    public var title: String {
        (config == "default" ? "" : config + " · ") + split + " · " + AddDatasetSession.n(Int(rows)) + " rows · " + HubDatasetClient.size(parquetBytes)
    }
}

public struct HubParquetFile: Equatable, Sendable {
    public let config: String
    public let split: String
    public let path: String
    public let size: Int64
}

/// Everything known before download. `parquetRevision` is the commit of the Hub's Parquet copy that files are fetched from.
public struct HubReview: Equatable, Sendable {
    public let id: String
    public let revision: String
    public let parquetRevision: String
    public let license: String
    public let gated: Bool
    public let splits: [HubSplit]
    public let files: [HubParquetFile]
}

public struct HubPreview: @unchecked Sendable {
    public let columns: [String]
    public let types: [String]
    public let rows: [[SourceValue]]
}

/// What a download fetched: the files in name order, how many of the split's files that is, and their bytes.
public struct HubDownload: Equatable, Sendable {
    public let paths: [URL]
    public let files: Int
    public let filesAvailable: Int
    public let bytes: Int64
}

public final class HubDatasetClient: @unchecked Sendable {
    /// One split is downloaded up to this size; later Parquet files of a larger split are left on the Hub.
    public static let maxDownloadBytes: Int64 = 256 * 1024 * 1024
    static let api = "https://huggingface.co/api/datasets", viewer = "https://datasets-server.huggingface.co"

    let transport: WebTransport
    let token: () -> String

    /// The token is the saved Hugging Face read token (HubToken), as Windows passes its own; public datasets need none.
    public init(token: @escaping () -> String = HubToken.load, transport: WebTransport = URLSessionTransport.datasetSources()) {
        self.token = token
        self.transport = transport
    }

    /// As Windows shows sizes: 0.0 GB, 0.0 MB, 0 KB, N bytes.
    public static func size(_ bytes: Int64) -> String {
        if bytes >= 1 << 30 { return String(format: "%.1f GB", Double(bytes) / Double(1 << 30)) }
        if bytes >= 1 << 20 { return String(format: "%.1f MB", Double(bytes) / 1_048_576) }
        if bytes >= 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
        return AddDatasetSession.n(Int(bytes)) + " bytes"
    }

    static func matches(_ pattern: String, _ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    /// Dataset IDs are owner/name; a few old ones have no owner.
    public static func repo(_ value: String) throws -> String {
        if !matches("^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}(/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95})?$", value) || value.contains("..") {
            throw DatasetError("Enter a Hugging Face dataset ID such as owner/name.")
        }
        return value
    }

    static func part(_ value: String) throws -> String {
        guard matches("^[A-Za-z0-9][A-Za-z0-9_.+-]{0,119}$", value), !value.contains("..") else {
            throw DatasetError("The Hub returned a subset, split or file name that cannot be stored safely.")
        }
        return value
    }

    public static func page(_ id: String) -> URL? { (try? repo(id)).flatMap { URL(string: "https://huggingface.co/datasets/" + $0) } }

    // MARK: HTTP

    func send(_ start: String, file: URL? = nil, limit: Int64 = 32 << 20, progress: ((Int64, Int64?) -> Void)? = nil, cancel: Cancellation?) throws -> WebAnswer {
        guard var url = URL(string: start) else { throw DatasetError("The Hub address could not be built.") }
        for _ in 0..<6 {
            let (checked, host) = try SourceWeb.checked(url, refusal: "The Hub returned an unsupported download host.") {
                $0 == "huggingface.co" || $0 == "datasets-server.huggingface.co" || $0.hasSuffix(".huggingface.co") || $0.hasSuffix(".hf.co")
            }
            url = checked
            var headers = ["User-Agent": SourceWeb.userAgent]
            // The token goes to the Hub and its dataset viewer only, never to the storage hosts they redirect to.
            let hub = host == "huggingface.co" || host == "datasets-server.huggingface.co"
            let secret = token()
            if hub && !secret.isEmpty { headers["Authorization"] = "Bearer " + secret }
            let answer = try transport.get(url, headers: headers, file: file, limit: limit, progress: progress, cancel: cancel)
            if (300..<400).contains(answer.status), let location = answer.location { url = try SourceWeb.next(location, from: url); continue }
            guard (200..<300).contains(answer.status) else { throw WebStatusError(answer.status, message(answer.status, host: host)) }
            return answer
        }
        throw DatasetError("Too many download redirects.")
    }

    func message(_ status: Int, host: String) -> String {
        switch status {
        case 401, 403:
            return "This dataset needs access. Open its page on Hugging Face to accept its terms, then add a Hugging Face read token under Models › Find models."
        case 404: return "The dataset was not found, or your account cannot open it."
        case 429: return "Hugging Face rate limit reached. Wait a minute before trying again."
        default:
            if host.hasPrefix("datasets-server") {
                return "Hugging Face has no preview of this dataset, so it cannot be reviewed here. Download its files from the dataset page and add them as your own files."
            }
            return "Hugging Face answered \(status)."
        }
    }

    func json(_ url: String, cancel: Cancellation?) throws -> JSON { try SourceWeb.json(try send(url, cancel: cancel), "Hugging Face") }

    static func text(_ e: JSON?, _ key: String) -> String { e?[key]?.string ?? "" }
    static func number(_ e: JSON?, _ key: String) -> Int64 { e?[key]?.int.map(Int64.init) ?? 0 }
    static func gate(_ e: JSON) -> Bool {
        guard let gate = e["gated"] else { return false }
        if gate.isNull { return false }
        if case .bool(false) = gate { return false }
        return true
    }
    static func license(_ e: JSON, _ tags: [String]) -> String {
        if let license = e["cardData"]?["license"] {
            if let text = license.string { return text }
            if let list = license.array { return list.compactMap(\.string).joined(separator: ", ") }
        }
        return tags.first { $0.hasPrefix("license:") }.map { String($0.dropFirst("license:".count)) } ?? ""
    }
    static func read(_ e: JSON) -> HubDataset {
        let tags = (e["tags"]?.array ?? []).compactMap(\.string)
        return HubDataset(id: text(e, "id"), license: license(e, tags), tags: tags, downloads: number(e, "downloads"), likes: number(e, "likes"),
                          updated: text(e, "lastModified"), gated: gate(e))
    }

    // MARK: Search and review

    /// Searches by words, or opens one dataset when the query is an exact owner/name ID. Sorted by downloads.
    public func search(_ query: String, task: String = "", license: String = "", cancel: Cancellation? = nil) throws -> [HubDataset] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.matches("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", query) {
            return [Self.read(try json(Self.api + "/" + Self.repo(query), cancel: cancel))]
        }
        var url = Self.api + "?limit=50&full=true&sort=downloads&direction=-1&search=" + SourceWeb.escape(query)
        if !task.isEmpty { url += "&filter=" + SourceWeb.escape("task_categories:" + task) }
        if !license.isEmpty { url += "&filter=" + SourceWeb.escape("license:" + license) }
        guard let list = try json(url, cancel: cancel).array else { throw DatasetError("Hugging Face returned an unexpected search result.") }
        return list.map(Self.read).filter { !$0.id.isEmpty }
    }

    /// Commit, licence, access, and every subset and split with its row count and Parquet size.
    public func review(_ id: String, cancel: Cancellation? = nil) throws -> HubReview {
        _ = try Self.repo(id)
        let info = try json(Self.api + "/" + id, cancel: cancel)
        let revision = Self.text(info, "sha"), gated = Self.gate(info), license = Self.read(info).license
        let parquetRevision = Self.text(try json(Self.api + "/" + id + "/revision/" + SourceWeb.escape("refs/convert/parquet"), cancel: cancel), "sha")
        if !Self.matches("^[a-f0-9]{40}$", revision) || !Self.matches("^[a-f0-9]{40}$", parquetRevision) {
            throw DatasetError("Hugging Face did not return a commit to pin this dataset to.")
        }
        guard let listed = try json(Self.viewer + "/parquet?dataset=" + SourceWeb.escape(id), cancel: cancel)["parquet_files"]?.array else {
            throw DatasetError("Hugging Face lists no Parquet files for this dataset.")
        }
        var files: [HubParquetFile] = []
        let marker = "/resolve/refs%2Fconvert%2Fparquet/"
        for file in listed {
            // The path is taken from the listed URL but the commit is the pinned one.
            let url = Self.text(file, "url")
            guard let range = url.range(of: marker), range.upperBound < url.endIndex else { continue }
            let path = String(url[range.upperBound...]).removingPercentEncoding ?? ""
            for piece in path.split(separator: "/", omittingEmptySubsequences: false) { _ = try Self.part(String(piece)) }
            files.append(HubParquetFile(config: Self.text(file, "config"), split: Self.text(file, "split"), path: path, size: Self.number(file, "size")))
        }
        var splits: [HubSplit] = []
        for split in try json(Self.viewer + "/size?dataset=" + SourceWeb.escape(id), cancel: cancel)["size"]?["splits"]?.array ?? [] {
            splits.append(HubSplit(config: Self.text(split, "config"), split: Self.text(split, "split"), rows: Self.number(split, "num_rows"),
                                   parquetBytes: Self.number(split, "num_bytes_parquet_files")))
        }
        // Keep only splits the Hub has a copy of, training splits first (a stable order otherwise).
        splits = splits.filter { s in files.contains { $0.config == s.config && $0.split == s.split } }
        splits = splits.filter { $0.split.lowercased().hasPrefix("train") } + splits.filter { !$0.split.lowercased().hasPrefix("train") }
        if splits.isEmpty { throw DatasetError("Hugging Face lists no downloadable split for this dataset.") }
        return HubReview(id: id, revision: revision, parquetRevision: parquetRevision, license: license, gated: gated, splits: splits, files: files)
    }

    static func rowsQuery(_ id: String, _ config: String, _ split: String) -> String {
        "dataset=\(SourceWeb.escape(id))&config=\(SourceWeb.escape(config))&split=\(SourceWeb.escape(split))"
    }

    /// The first rows of a split with their column types, from the Hub's dataset viewer. Nothing is written to disk.
    public func firstRows(_ id: String, config: String, split: String, cancel: Cancellation? = nil) throws -> HubPreview {
        let root = try SourceWeb.sourceJSON(try send(Self.viewer + "/first-rows?" + Self.rowsQuery(try Self.repo(id), config, split), cancel: cancel), "Hugging Face")
        guard let features = root.property("features")?.items, let rows = root.property("rows")?.items else { throw DatasetError("Hugging Face returned no preview rows.") }
        func type(_ value: SourceValue?) -> String {
            guard let value else { return "" }
            if value.isArray { return "list" }
            guard value.isObject else { return "" }
            if case let .string(dtype)? = value.property("dtype") { return dtype }
            if case let .string(kind)? = value.property("_type") { return kind.lowercased() }
            return "struct"
        }
        let columns = features.map { feature -> String in if case let .string(name)? = feature.property("name") { return name }; return "" }
        let types = features.map { type($0.property("type")) }
        let cells = rows.prefix(100).map { row -> [SourceValue] in
            guard let values = row.property("row") else { return Array(repeating: .undefined, count: columns.count) }
            return columns.map { values.property($0) ?? .undefined }
        }
        return HubPreview(columns: columns, types: types, rows: Array(cells))
    }

    // MARK: Download

    /// Where the record says the rows came from: the dataset, subset, split and both commits.
    public static func origin(_ review: HubReview, _ split: HubSplit) -> String {
        "Hugging Face · \(review.id) · \(split.config)/\(split.split) · commit \(review.parquetRevision) (Parquet copy of \(review.revision))"
    }

    public static func label(_ review: HubReview, _ split: HubSplit) -> String {
        review.id + " · " + (split.config == "default" ? "" : split.config + " · ") + split.split
    }

    /// The split's Parquet files in name order.
    public static func files(_ review: HubReview, _ split: HubSplit) -> [HubParquetFile] {
        stableSorted(review.files.filter { $0.config == split.config && $0.split == split.split }) { Ordinal.less($0.path, $1.path) }
    }

    /// The files a download takes: in name order, until the next would pass `maxDownloadBytes` (the first is always taken).
    public static func chosen(_ review: HubReview, _ split: HubSplit) -> (files: [HubParquetFile], bytes: Int64) {
        var chosen: [HubParquetFile] = [], total: Int64 = 0
        for file in files(review, split) {
            if !chosen.isEmpty && total + file.size > maxDownloadBytes { break }
            chosen.append(file); total += file.size
        }
        return (chosen, total)
    }

    /// Downloads a split's Parquet files, in order, into `root` until `maxDownloadBytes` would be passed. Files already there
    /// with the right size are reused. Each file is written beside its target and renamed when complete.
    public func download(_ review: HubReview, _ split: HubSplit, root: URL = Store.root, progress: ((Int64, Int64) -> Void)? = nil,
                         cancel: Cancellation? = nil) throws -> HubDownload {
        let all = Self.files(review, split)
        let (chosen, total) = Self.chosen(review, split)
        if chosen.isEmpty { throw DatasetError("This split has no Parquet files.") }
        if total > 4 * Self.maxDownloadBytes { throw DatasetError("The first file of this split is \(Self.size(total)), which is too large to open here.") }
        var folder = root.appendingPathComponent("dataset-sources/huggingface", isDirectory: true)
        for piece in try Self.repo(review.id).split(separator: "/") { folder.appendPathComponent(String(piece), isDirectory: true) }
        folder.appendPathComponent(review.parquetRevision, isDirectory: true)
        let fm = FileManager.default
        var paths: [URL] = [], done: Int64 = 0
        for file in chosen {
            var target = folder
            for piece in file.path.split(separator: "/", omittingEmptySubsequences: false) { target.appendPathComponent(String(piece)) }
            let base = folder.standardizedFileURL.path, path = target.standardizedFileURL.path
            guard path.lowercased().hasPrefix(base.lowercased() + "/") else { throw DatasetError("A file would be stored outside the dataset folder.") }
            paths.append(target)
            if fm.fileExists(atPath: target.path), KaggleClient.size(target) == file.size { done += file.size; progress?(done, total); continue }
            if cancel?.isCancelled == true { throw DatasetError(SourceWeb.stopped) }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let part = URL(fileURLWithPath: target.path + "." + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ".part")
            defer { try? fm.removeItem(at: part) }
            let escaped = file.path.split(separator: "/", omittingEmptySubsequences: false).map { SourceWeb.escape(String($0)) }.joined(separator: "/")
            let url = "https://huggingface.co/datasets/\(review.id)/resolve/\(review.parquetRevision)/\(escaped)"
            let before = done
            do {
                _ = try send(url, file: part, limit: file.size, progress: { written, _ in progress?(before + min(written, file.size), total) }, cancel: cancel)
            } catch let error as DatasetError where error.description == "The answer is larger than expected." {
                throw DatasetError("A file is larger than Hugging Face listed.")
            }
            if KaggleClient.size(part) != file.size { throw DatasetError("The download ended early. Try again.") }
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: part, to: target)
            done += file.size
        }
        return HubDownload(paths: paths, files: chosen.count, filesAvailable: all.count, bytes: total)
    }
}
