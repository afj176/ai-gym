import Foundation

// Kaggle datasets: search, list the files of a dataset, then download one file at a pinned version.
// Mirrors windows/src/AiGym/KaggleDatasets.cs. A Kaggle dataset is a bundle of files with no row preview, so a file is
// previewed only after it is downloaded. Public datasets need no account. Nothing in a dataset is ever run.

public struct KaggleDataset: Equatable, Sendable {
    public var ref: String
    public let title: String
    public let subtitle: String
    public let bytes: Int64
    public let license: String
    public let usability: Double
    public let downloads: Int64
    public let updated: String
    public let version: Int

    public var nonCommercial: Bool {
        guard let regex = try? NSRegularExpression(pattern: "\\bNC\\b|non-?commercial", options: [.caseInsensitive]) else { return false }
        return regex.firstMatch(in: license, range: NSRange(location: 0, length: license.utf16.count)) != nil
    }
}

public struct KaggleFile: Equatable, Sendable {
    public let name: String
    public let bytes: Int64
    public init(name: String, bytes: Int64) { self.name = name; self.bytes = bytes }
    /// Whether Add dataset can read this kind of file: JSONL, JSON, CSV, TSV or Parquet.
    public var readable: Bool {
        let ext = (name.replacingOccurrences(of: "\\", with: "/") as NSString).pathExtension.lowercased()
        return DatasetSources.extensions.contains("." + ext)
    }
    /// Whether the name can be stored as a file here; a name that climbs out of its folder cannot.
    public var safe: Bool { (try? KaggleClient.parts(name)) != nil }
}

public final class KaggleClient: @unchecked Sendable {
    /// The most one file may take to download, and the most it may unpack to.
    public static let maxDownloadBytes: Int64 = 2048 * 1024 * 1024, maxFileBytes = DatasetSources.maxFileBytes
    static let api = "https://www.kaggle.com/api/v1/datasets"
    /// Info-ZIP's unzip, which macOS and most Linux systems ship. Only `-Z1` (list names) and `-p` (one entry to standard output) are used.
    public static var unzip = "/usr/bin/unzip"

    let transport: WebTransport

    public init(transport: WebTransport = URLSessionTransport.datasetSources()) { self.transport = transport }

    static func matches(_ pattern: String, _ text: String, ignoringCase: Bool = false) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: ignoringCase ? [.caseInsensitive] : []) else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    public static func reference(_ value: String) throws -> String {
        if !matches("^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}$", value) || value.contains("..") {
            throw DatasetError("Enter a Kaggle dataset as owner/name.")
        }
        return value
    }

    public static func page(_ reference: String) -> URL? { (try? Self.reference(reference)).flatMap { URL(string: "https://www.kaggle.com/datasets/" + $0) } }

    /// A file name from Kaggle as a safe relative path: no drive, no parent folder, no reserved characters or names.
    public static func parts(_ name: String) throws -> [String] {
        let parts = name.replacingOccurrences(of: "\\", with: "/").split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let bad = name.isEmpty || name.utf16.count > 240 || parts.contains { p in
            p.isEmpty || p == "." || p == ".." || p.hasSuffix(".") || p.hasSuffix(" ")
                || p.unicodeScalars.contains { $0.value < 32 || "<>:\"|?*".unicodeScalars.contains($0) }
                || matches("^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\\.|$)", p, ignoringCase: true)
        }
        if bad { throw DatasetError("Kaggle lists a file name that cannot be stored safely on this computer.") }
        return parts
    }

    // MARK: HTTP

    func send(_ start: String, file: URL? = nil, limit: Int64 = 32 << 20, progress: ((Int64, Int64?) -> Void)? = nil, cancel: Cancellation?) throws -> WebAnswer {
        guard var url = URL(string: start) else { throw DatasetError("The Kaggle address could not be built.") }
        for _ in 0..<6 {
            // Kaggle answers on www.kaggle.com and hands file downloads to Google Cloud Storage.
            url = try SourceWeb.checked(url, refusal: "Kaggle returned an unsupported download host.") { $0 == "www.kaggle.com" || $0 == "storage.googleapis.com" }.url
            let answer = try transport.get(url, headers: ["User-Agent": SourceWeb.userAgent], file: file, limit: limit, progress: progress, cancel: cancel)
            if (300..<400).contains(answer.status), let location = answer.location { url = try SourceWeb.next(location, from: url); continue }
            guard (200..<300).contains(answer.status) else {
                switch answer.status {
                case 401, 403, 404:
                    throw WebStatusError(answer.status, "Kaggle could not open this dataset. It may not exist, be private, or need its rules accepted on Kaggle's website first. Download it there and add the file as your own.")
                case 429: throw WebStatusError(429, "Kaggle's rate limit was reached. Wait a minute before trying again.")
                default: throw WebStatusError(answer.status, "Kaggle answered \(answer.status).")
                }
            }
            return answer
        }
        throw DatasetError("Too many download redirects.")
    }

    func json(_ url: String, cancel: Cancellation?) throws -> JSON { try SourceWeb.json(try send(url, cancel: cancel), "Kaggle") }

    static func text(_ e: JSON, _ key: String) -> String { e[key]?.string ?? "" }
    static func number(_ e: JSON, _ key: String) -> Double { e[key]?.double ?? 0 }
    static func read(_ e: JSON) -> KaggleDataset {
        KaggleDataset(ref: text(e, "ref"), title: text(e, "title"), subtitle: text(e, "subtitle"), bytes: Int64(number(e, "totalBytes")), license: text(e, "licenseName"),
                      usability: number(e, "usabilityRating"), downloads: Int64(number(e, "downloadCount")), updated: text(e, "lastUpdated"),
                      version: Int(number(e, "currentVersionNumber")))
    }

    // MARK: Search, view, files

    /// Searches by words, or opens one dataset when the query is an exact owner/name. Kaggle returns 20 per page.
    public func search(_ query: String, cancel: Cancellation? = nil) throws -> [KaggleDataset] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.matches("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", query) { return [try view(query, cancel: cancel)] }
        guard let list = try json(Self.api + "/list?page=1&search=" + SourceWeb.escape(query), cancel: cancel).array else {
            throw DatasetError("Kaggle returned an unexpected search result.")
        }
        return list.map(Self.read).filter { Self.matches("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", $0.ref) }
    }

    /// Licence, size and the current version, which downloads are pinned to.
    public func view(_ reference: String, cancel: Cancellation? = nil) throws -> KaggleDataset {
        var dataset = Self.read(try json(Self.api + "/view/" + Self.reference(reference), cancel: cancel))
        if dataset.version < 1 { throw DatasetError("Kaggle did not return a version to pin this dataset to.") }
        dataset.ref = reference
        return dataset
    }

    /// The files of a dataset with their sizes, following nextPageToken for up to 20 pages.
    public func files(_ reference: String, cancel: Cancellation? = nil) throws -> [KaggleFile] {
        var files: [KaggleFile] = [], token = ""
        for _ in 0..<20 {
            let page = try json(Self.api + "/list/" + Self.reference(reference) + (token.isEmpty ? "" : "?pageToken=" + SourceWeb.escape(token)), cancel: cancel)
            for file in page["datasetFiles"]?.array ?? [] {
                let name = Self.text(file, "name")
                if !name.isEmpty { files.append(KaggleFile(name: name, bytes: Int64(Self.number(file, "totalBytes")))) }
            }
            token = Self.text(page, "nextPageToken")
            if token.isEmpty { break }
        }
        return files
    }

    // MARK: Download

    /// Where a file of a dataset version is kept: dataset-sources/kaggle/<owner>/<name>/v<version>/<file>.
    public static func target(_ dataset: KaggleDataset, _ file: KaggleFile, root: URL) throws -> URL {
        var folder = root.appendingPathComponent("dataset-sources").appendingPathComponent("kaggle")
        for piece in try reference(dataset.ref).split(separator: "/") { folder.appendPathComponent(String(piece)) }
        folder.appendPathComponent("v\(dataset.version)")
        var target = folder
        for piece in try parts(file.name) { target.appendPathComponent(piece) }
        let base = folder.standardizedFileURL.path, path = target.standardizedFileURL.path
        guard path.hasPrefix(base + "/") else { throw DatasetError("A file would be stored outside the dataset folder.") }
        return target
    }

    static func size(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// Downloads one file of a dataset at its pinned version into `root` and returns where it is.
    /// Kaggle sends large files zipped; then only the entry with the wanted name is unpacked. A file already there is reused.
    public func download(_ dataset: KaggleDataset, _ file: KaggleFile, root: URL = Store.root, progress: ((Int64, Int64) -> Void)? = nil,
                         cancel: Cancellation? = nil) throws -> URL {
        if !file.readable { throw DatasetError("\(file.name) is not a JSONL, JSON, CSV, TSV or Parquet file.") }
        if file.bytes > Self.maxFileBytes { throw DatasetError("\(file.name) is larger than 4 GiB.") }
        let target = try Self.target(dataset, file, root: root)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path), Self.size(target) == file.bytes { progress?(file.bytes, file.bytes); return target }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = URL(fileURLWithPath: target.path + "." + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ".part")
        let unpacked = URL(fileURLWithPath: part.path + ".out")
        defer { try? fm.removeItem(at: part); try? fm.removeItem(at: unpacked) }
        let url = "\(Self.api)/download/\(dataset.ref)/\(SourceWeb.escape(file.name))?datasetVersionNumber=\(dataset.version)"
        let answer: WebAnswer
        do {
            answer = try send(url, file: part, limit: Self.maxDownloadBytes, progress: { done, total in progress?(done, max(total ?? file.bytes, done)) }, cancel: cancel)
        } catch let error as DatasetError where error.description == "The answer is larger than expected." {
            throw DatasetError("\(file.name) is more than 2 GiB to download.")
        }
        let written = Self.size(part) ?? 0
        if let expected = answer.length, written != expected { throw DatasetError("The download ended early. Try again.") }
        // A zip starts with "PK\u{3}\u{4}". Only the entry with the wanted file name is unpacked, to a path chosen here, never one from the archive.
        if Self.isZip(part) && !file.name.lowercased().hasSuffix(".zip") {
            let wanted = (file.name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
            guard let entry = Self.entry(try Self.listZip(part, cancel: cancel), wanted: wanted) else {
                throw DatasetError("The archive Kaggle sent does not hold \(wanted).")
            }
            try Self.unpack(part, entry: entry, to: unpacked, cancel: cancel)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: unpacked, to: target)
        } else {
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: part, to: target)
        }
        return target
    }

    // MARK: Zip

    public static func isZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let magic = (try? handle.read(upToCount: 4)) ?? Data()
        return magic == Data([0x50, 0x4B, 0x03, 0x04])
    }

    /// The archive entry to unpack: the first whose own file name is the wanted one, ignoring case. An entry name that
    /// unzip would read as a pattern (* ? [ ] \) or an option (a leading -) is never chosen, so the entry asked for is exactly the one unpacked.
    public static func entry(_ names: [String], wanted: String) -> String? {
        names.first { name in
            let own = (name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
            return !name.hasSuffix("/") && own.caseInsensitiveCompare(wanted) == .orderedSame && !name.hasPrefix("-") && !name.contains(where: { "*?[]\\".contains($0) })
        }
    }

    /// Runs unzip, sending its output to `file` when given (stopping past `limit` bytes) or returning it.
    static func runUnzip(_ arguments: [String], file: URL?, limit: Int64, cancel: Cancellation?) throws -> Data {
        guard FileManager.default.isExecutableFile(atPath: unzip) else { throw DatasetError("Kaggle sent a zip archive, and \(unzip) is not available to unpack it.") }
        let process = try OwnedProcess.make(unzip, arguments) // Shell: stops if AI Gym quits.
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        var output: FileHandle?
        if let file {
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw DatasetError("The unpacked file could not be written.") }
            output = try FileHandle(forWritingTo: file)
        }
        defer { try? output?.close() }
        try process.run()
        var collected = Data(), total: Int64 = 0, failure: Error?
        let reader = pipe.fileHandleForReading
        while true {
            if cancel?.isCancelled == true { failure = DatasetError(SourceWeb.stopped); break }
            guard let chunk = try reader.read(upToCount: 1 << 16), !chunk.isEmpty else { break }
            total += Int64(chunk.count)
            if total > limit { failure = DatasetError("The file unpacks to more than 4 GiB."); break }
            if let output { try output.write(contentsOf: chunk) } else { collected.append(chunk) }
        }
        if failure != nil && process.isRunning { process.terminate() }
        process.waitUntilExit()
        if let failure { throw failure }
        guard process.terminationStatus == 0 else { throw DatasetError("The archive Kaggle sent could not be unpacked (unzip exit \(process.terminationStatus)).") }
        return collected
    }

    /// The names of the entries in a zip archive, one per line as `unzip -Z1` lists them.
    static func listZip(_ archive: URL, cancel: Cancellation?) throws -> [String] {
        let data = try runUnzip(["-Z1", archive.path], file: nil, limit: 16 << 20, cancel: cancel)
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : String($0) }
    }

    /// One entry of a zip archive, written to `file`. The declared size is not trusted: output past 4 GiB stops it.
    static func unpack(_ archive: URL, entry: String, to file: URL, cancel: Cancellation?) throws {
        _ = try runUnzip(["-p", "-qq", archive.path, entry], file: file, limit: maxFileBytes, cancel: cancel)
    }
}
