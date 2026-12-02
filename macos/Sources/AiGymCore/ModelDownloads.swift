import Foundation
#if canImport(Glibc)
import Glibc
#endif

func closeDescriptor(_ fd: Int32) { _ = close(fd) }

/// A file whose bytes or integrity metadata are wrong (InvalidDataException on Windows): its message is shown as is.
public struct DownloadIntegrityError: Error, LocalizedError {
    public let description: String
    public init(_ text: String) { description = text }
    public var errorDescription: String? { description }
}

/// One queued download, saved in `model-downloads.json` with the properties ModelDownload.cs serializes, in its order.
public struct ModelDownload: Equatable, Sendable, Identifiable {
    public var id: String
    public var repository = "", revision = "", variant = "", format = "", license = "", storageRoot = ""
    public var files: [HubFile] = []
    public var state = "Queued"
    public var detail = "Waiting for a transfer slot"
    public var received: Int64 = 0
    public var bytesPerSecond = 0.0
    public var currentFile = ""
    public var verifiedFiles = 0
    public var created = Date()
    public var completed: Date?
    public var lastByteAt: Date?

    public init(id: String = UUID().uuidString.lowercased()) { self.id = id }

    public static let states = ["Queued", "Downloading", "Verifying files", "Pausing", "Paused", "Needs attention", "Ready in library", "Cancelled"]
    public var total: Int64 { files.reduce(0) { $0 + $1.size } }
    public var percent: Double { total == 0 ? 0 : min(100, max(0, Double(received) * 100 / Double(total))) }
    public var name: String { String(repository.split(separator: "/").last ?? "") }
    var compactId: String { id.replacingOccurrences(of: "-", with: "") }
    static func existing(_ path: String) -> String? {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue ? path : nil
    }
    /// Downloads saved by earlier releases under "db-cowboy-" names keep them; new ones use "aigym-".
    public var folder: String {
        Self.existing((storageRoot as NSString).appendingPathComponent("db-cowboy-" + compactId)) ?? (storageRoot as NSString).appendingPathComponent("aigym-" + compactId)
    }
    public var staging: String {
        Self.existing(((storageRoot as NSString).appendingPathComponent(".db-cowboy-downloads") as NSString).appendingPathComponent(compactId))
            ?? ((storageRoot as NSString).appendingPathComponent(".aigym-downloads") as NSString).appendingPathComponent(compactId)
    }
    public var active: Bool { ["Downloading", "Verifying files", "Pausing"].contains(state) }
    public var terminal: Bool { state == "Ready in library" || state == "Cancelled" }
    public var progressText: String {
        state == "Verifying files" ? "\(verifiedFiles) / \(files.count) files verified" : HubFormat.size(received) + " / " + HubFormat.size(total)
    }
    public func rateText(now: Date = Date()) -> String {
        if state == "Downloading", bytesPerSecond > 0, let at = lastByteAt, now.timeIntervalSince(at) < 8 {
            let seconds = Int(min(max(Double(total - received) / bytesPerSecond, 0), 864_000))
            return HubFormat.size(Int64(bytesPerSecond)) + "/s · about " + String(format: "%02d:%02d:%02d", (seconds / 3600) % 24, (seconds / 60) % 60, seconds % 60) + " remaining"
        }
        return state == "Downloading" && lastByteAt != nil ? "Waiting for data…" : ""
    }

    var json: JSON {
        .object([("Id", .string(id)), ("Repository", .string(repository)), ("Revision", .string(revision)), ("Variant", .string(variant)),
                 ("Format", .string(format)), ("License", .string(license)), ("StorageRoot", .string(storageRoot)), ("Files", .array(files.map(\.json))),
                 ("State", .string(state)), ("Detail", .string(detail)), ("Received", .int(Int(received))), ("BytesPerSecond", .double(bytesPerSecond)),
                 ("CurrentFile", .string(currentFile)), ("VerifiedFiles", .int(verifiedFiles)), ("Created", Store.timestamp(created)),
                 ("Completed", completed.map(Store.timestamp) ?? .null), ("LastByteAt", lastByteAt.map(Store.timestamp) ?? .null),
                 ("Total", .int(Int(total))), ("Percent", .double(percent)), ("Name", .string(name)), ("Folder", .string(folder)), ("Staging", .string(staging)),
                 ("Active", .bool(active)), ("Terminal", .bool(terminal)), ("ProgressText", .string(progressText)), ("RateText", .string(rateText()))])
    }

    static func read(_ j: JSON) throws -> ModelDownload {
        let invalid = DownloadIntegrityError("Invalid saved download manifest. Existing state is preserved.")
        guard j.pairs != nil, let id = j["Id"]?.string, let repository = j["Repository"]?.string, let revision = j["Revision"]?.string,
              let storage = j["StorageRoot"]?.string, let variant = j["Variant"]?.string, let files = j["Files"]?.array else { throw invalid }
        var job = ModelDownload(id: id.lowercased())
        job.repository = repository; job.revision = revision; job.storageRoot = storage; job.variant = variant
        job.format = j["Format"]?.string ?? ""; job.license = j["License"]?.string ?? ""
        job.files = try files.map { f in
            guard let path = f["Path"]?.string, let hash = f["Hash"]?.string, let size = f["Size"]?.int else { throw invalid }
            return HubFile(path: path, size: Int64(size), hash: hash, lfs: f["Lfs"]?.bool ?? false)
        }
        job.state = j["State"]?.string ?? "Queued"; job.detail = j["Detail"]?.string ?? ""
        job.received = Int64(j["Received"]?.int ?? 0); job.bytesPerSecond = j["BytesPerSecond"]?.double ?? 0
        job.currentFile = j["CurrentFile"]?.string ?? ""; job.verifiedFiles = j["VerifiedFiles"]?.int ?? 0
        job.created = (j["Created"]?.string).flatMap(Store.parseTime) ?? Date()
        job.completed = (j["Completed"]?.string).flatMap(Store.parseTime)
        job.lastByteAt = (j["LastByteAt"]?.string).flatMap(Store.parseTime)
        return job
    }
}

/// `model-download-settings.json`: `{"Folder","ProtectedToken"}`. Windows keeps the token DPAPI-protected there;
/// macOS always writes "" and keeps the token in the Keychain (HubToken), as connection keys are kept.
public enum DownloadSettings {
    public static var defaultFolder: String { Store.url("Models").path }

    public static func folder() throws -> String {
        guard let saved = try Store.read("model-download-settings.json") else { return defaultFolder }
        guard let folder = saved["Folder"]?.string, folder.hasPrefix("/") else { throw DownloadIntegrityError("Download folder must be an absolute path.") }
        return folder
    }

    public static func setFolder(_ path: String) throws {
        try HubFormat.noLinks(path)
        let full = (path as NSString).standardizingPath
        // Shell (profile safety): unreadable saved settings are reported and kept, never replaced.
        let saved = try Store.read("model-download-settings.json") ?? .object([])
        guard saved.pairs != nil else { throw DownloadIntegrityError("Saved download settings need repair. Existing files and settings have been preserved.") }
        try Store.write("model-download-settings.json", saved.setting("Folder", .string(full)).setting("ProtectedToken", saved["ProtectedToken"] ?? ""))
    }

    /// Free space on the volume holding `folder`, as Windows words it.
    public static func space(_ folder: String) -> String {
        var probe = folder
        while !FileManager.default.fileExists(atPath: probe), probe != "/" { probe = (probe as NSString).deletingLastPathComponent }
        guard let free = (try? FileManager.default.attributesOfFileSystem(forPath: probe))?[.systemFreeSize] as? NSNumber else { return "Free space unavailable" }
        return HubFormat.size(free.int64Value) + " free on this volume"
    }

    static func freeBytes(_ folder: String) -> Int64? {
        ((try? FileManager.default.attributesOfFileSystem(forPath: folder))?[.systemFreeSize] as? NSNumber)?.int64Value
    }
}

/// ModelDownloads.cs: one durable queue per data folder, independent of any screen. Only verified bundles are published.
public final class ModelDownloads: @unchecked Sendable {
    let gate = NSLock()
    let statePath: URL
    let hub: HubClient
    let ownership: Int32
    let caches: [String]
    var jobs: [ModelDownload]
    var current: Cancellation?
    var currentId: String?
    var stopState = "Paused"
    var working = false
    var stopping = false
    var released = false
    let idle = NSCondition()

    /// Takes ownership of the queue in `dataRoot`; a second instance is refused, as on Windows.
    public init(dataRoot: URL = Store.root, hub: HubClient, cacheRoots: [String] = []) throws {
        self.hub = hub
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let fd = open(dataRoot.appendingPathComponent("downloads.lock").path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { closeDescriptor(fd) }
            throw RuntimeError("Another AI Gym instance owns the download queue.")
        }
        ownership = fd
        statePath = dataRoot.appendingPathComponent("model-downloads.json")
        var seen = Set<String>()
        caches = cacheRoots.filter { seen.insert($0.lowercased()).inserted }
        do {
            var loaded: [ModelDownload] = []
            if let saved = try Store.readJSON(statePath) {
                guard let items = saved.array else { throw DownloadIntegrityError("Empty download state.") }
                loaded = try items.map(ModelDownload.read)
            }
            if loaded.count > 500 { throw DownloadIntegrityError("Download history is too large.") }
            for job in loaded { try ModelDownloads.validate(job) }
            if Set(loaded.map(\.id)).count != loaded.count { throw DownloadIntegrityError("Duplicate download IDs.") }
            for i in loaded.indices {
                let job = loaded[i]
                if job.active || job.state == "Queued" {
                    loaded[i].state = "Paused"; loaded[i].detail = "Interrupted by app closure · resume when ready"; loaded[i].bytesPerSecond = 0
                } else if job.state == "Ready in library", job.files.contains(where: { f in
                    guard let path = try? HubFormat.under(job.folder, f.path) else { return true }
                    return ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value != f.size
                }) {
                    loaded[i].state = "Needs attention"; loaded[i].bytesPerSecond = 0
                    loaded[i].detail = "Published files are missing or changed. Check the destination drive; retry verifies retained files without overwriting published models."
                }
            }
            jobs = loaded
            try persist()
        } catch {
            flock(fd, LOCK_UN); closeDescriptor(fd)
            throw error
        }
    }

    deinit { if !released { flock(ownership, LOCK_UN); closeDescriptor(ownership) } }

    /// The downloads `model-downloads.json` lists as ready, without taking the queue (for the library scan).
    public static func readyFolders(dataRoot: URL = Store.root) -> [(repository: String, folder: String, format: String, name: String)] {
        guard let saved = try? Store.readJSON(dataRoot.appendingPathComponent("model-downloads.json")), let items = saved.array else { return [] }
        return items.compactMap { try? ModelDownload.read($0) }.filter { $0.state == "Ready in library" }.map { ($0.repository, $0.folder, $0.format, $0.name) }
    }

    static func validate(_ j: ModelDownload) throws {
        let invalid = DownloadIntegrityError("Invalid saved download manifest. Existing state is preserved.")
        guard ModelDownload.states.contains(j.state) else { throw DownloadIntegrityError("Unknown saved download state. Existing state is preserved.") }
        _ = try HubFormat.repo(j.repository)
        guard UUID(uuidString: j.id) != nil, UUID(uuidString: j.id) != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
              HubFormat.matches("^[a-fA-F0-9]{40}$", j.revision), j.storageRoot.hasPrefix("/"), (1...10000).contains(j.files.count), j.variant.count <= 250 else { throw invalid }
        guard Set(j.files.map { $0.path.lowercased() }).count == j.files.count else { throw DownloadIntegrityError("Conflicting file names.") }
        for f in j.files {
            _ = try HubFormat.relative(f.path)
            guard f.size >= 0, HubFormat.matches(f.lfs ? "^[a-fA-F0-9]{64}$" : "^[a-fA-F0-9]{40}$", f.hash) else { throw DownloadIntegrityError("Invalid saved integrity metadata.") }
        }
        let (_, overflow) = j.files.reduce((Int64(0), false)) { acc, f in let r = acc.0.addingReportingOverflow(f.size); return (r.partialValue, acc.1 || r.overflow) }
        if overflow { throw invalid }
    }

    public func snapshot() -> [ModelDownload] { gate.lock(); defer { gate.unlock() }; return jobs }

    /// Queues a reviewed download. The same repository, commit and variant is never queued twice.
    @discardableResult
    public func enqueue(_ repo: HubRepository, _ variant: HubVariant, destination: String, reviewedId: String? = nil) throws -> ModelDownload {
        var job = ModelDownload(id: (reviewedId ?? UUID().uuidString).lowercased())
        job.repository = repo.id; job.revision = repo.revision; job.variant = variant.name; job.format = variant.format
        job.license = repo.license; job.storageRoot = (destination as NSString).standardizingPath; job.files = variant.files
        try ModelDownloads.validate(job)
        try HubFormat.noLinks(job.storageRoot)
        gate.lock(); defer { gate.unlock() }
        if stopping { throw RuntimeError("Downloads are shutting down.") }
        if let duplicate = jobs.first(where: { $0.repository == job.repository && $0.revision == job.revision && $0.variant == job.variant && $0.state != "Cancelled" }) {
            return duplicate
        }
        if jobs.contains(where: { $0.id == job.id }) { throw RuntimeError("This download review has already been used.") }
        if jobs.count >= 500 { throw RuntimeError("Download history limit reached.") }
        jobs.append(job)
        do { try persist() } catch { jobs.removeLast(); throw error }
        pump()
        return job
    }

    public func resume(_ id: String) throws {
        gate.lock(); defer { gate.unlock() }
        if stopping { throw RuntimeError("Downloads are shutting down.") }
        guard let index = jobs.firstIndex(where: { $0.id == id }), ["Paused", "Needs attention"].contains(jobs[index].state) else { return }
        jobs[index].state = "Queued"; jobs[index].detail = "Waiting for a transfer slot"; jobs[index].bytesPerSecond = 0
        try persist()
        pump()
    }

    public func pause(_ id: String, cancel: Bool = false) throws {
        gate.lock(); defer { gate.unlock() }
        guard let index = jobs.firstIndex(where: { $0.id == id }), !jobs[index].terminal else { return }
        if currentId == id {
            stopState = cancel ? "Cancelled" : "Paused"
            jobs[index].state = "Pausing"; jobs[index].detail = "Stopping safely · partial files retained"; jobs[index].bytesPerSecond = 0
            try persist()
            current?.cancel()
        } else {
            jobs[index].state = cancel ? "Cancelled" : "Paused"; jobs[index].detail = "Partial files retained"; jobs[index].bytesPerSecond = 0
            try persist()
        }
    }

    /// Stops the worker, keeping partial files, waits for it and gives up the queue.
    public func close() {
        gate.lock(); stopping = true; stopState = "Paused"; current?.cancel(); gate.unlock()
        idle.lock(); while working { idle.wait() }; idle.unlock()
        gate.lock(); defer { gate.unlock() }
        if !released { released = true; flock(ownership, LOCK_UN); closeDescriptor(ownership) }
    }

    /// Waits until no transfer is running (checks).
    public func waitIdle(timeout: TimeInterval = 30) {
        let deadline = Date().addingTimeInterval(timeout)
        idle.lock(); while working && Date() < deadline { _ = idle.wait(until: deadline) }; idle.unlock()
    }

    func persist() throws { try Store.writeJSON(.array(jobs.map(\.json)), to: statePath) }

    func update(_ id: String, persist save: Bool = false, _ change: (inout ModelDownload) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
        if save { try? persist() }
    }

    /// Starts the worker when it is not running. Called with the gate held.
    func pump() {
        guard !stopping, !working else { return }
        idle.lock(); working = true; idle.unlock()
        Thread.detachNewThread { [self] in self.run() }
    }

    func run() {
        while true {
            gate.lock()
            guard !stopping, let next = jobs.first(where: { $0.state == "Queued" }) else {
                gate.unlock()
                idle.lock(); working = false; idle.broadcast(); idle.unlock()
                return
            }
            let cancel = Cancellation()
            current = cancel; currentId = next.id; stopState = "Paused"
            update(next.id) { $0.state = "Downloading"; $0.detail = "Preparing pinned files"; $0.bytesPerSecond = 0; $0.lastByteAt = nil; $0.verifiedFiles = 0 }
            let job = jobs.first { $0.id == next.id }!
            gate.unlock()
            do { try transfer(job, cancel) }
            catch {
                gate.lock()
                let state = cancel.isCancelled ? stopState : "Needs attention"
                // Raw transport messages are never saved: they can carry signed storage URLs.
                let detail: String
                if cancel.isCancelled { detail = "Partial files retained · " + (state == "Cancelled" ? "download cancelled" : "resume when ready") }
                else if let integrity = error as? DownloadIntegrityError { detail = integrity.description }
                else if let failure = error as? RuntimeError { detail = ModelDownloads.safeIO(failure.description) }
                else if let status = error as? WebStatusError { detail = ModelDownloads.safeIO(status.description) }
                else { detail = "Connection interrupted or timed out · partial files retained. Retry when available." }
                update(job.id) { $0.state = state; $0.detail = detail; $0.bytesPerSecond = 0 }
                do { try persist() } catch {
                    update(job.id) { $0.state = "Needs attention"; $0.detail = "Cannot save download state. Check free space and access to the app data folder. Partial files retained." }
                    stopping = true
                }
                gate.unlock()
            }
            gate.lock(); current = nil; currentId = nil; gate.unlock()
        }
    }

    static func safeIO(_ text: String) -> String {
        text.lowercased().contains("http") && !text.hasPrefix("Hugging Face") ? "Transfer failed · partial files retained. Check connection, access and storage, then retry." : text
    }

    public static func size(_ path: String) -> Int64? { ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value }

    static func truncate(_ path: String) { if let handle = FileHandle(forWritingAtPath: path) { try? handle.truncate(atOffset: 0); try? handle.close() } }

    func transfer(_ job: ModelDownload, _ cancel: Cancellation) throws {
        let fm = FileManager.default
        try HubFormat.noLinks(job.storageRoot)
        try fm.createDirectory(atPath: job.storageRoot, withIntermediateDirectories: true)
        let published = ModelDownload.existing(job.folder) != nil
        let work = published ? job.folder : job.staging
        try HubFormat.noLinks(work)
        try fm.createDirectory(atPath: work, withIntermediateDirectories: true)
        var received: Int64 = 0, network: Int64 = 0
        let started = Date()
        var saved = Date()
        func progress(_ file: String, _ bytes: Int64) {
            gate.lock(); defer { gate.unlock() }
            let save = Date().timeIntervalSince(saved) >= 3
            if save { saved = Date() }
            update(job.id, persist: save) {
                $0.received = bytes; $0.currentFile = file; $0.bytesPerSecond = Double(network) / max(0.1, Date().timeIntervalSince(started))
                $0.lastByteAt = Date(); $0.detail = "Downloading pinned files"
            }
        }
        for file in job.files {
            if cancel.isCancelled { throw RuntimeError(SourceWeb.stopped) }
            let path = try HubFormat.under(work, file.path)
            try HubFormat.noLinks(path)
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if ModelDownloads.size(path) == file.size {
                if try ModelDownloads.verify(path, file, cancel) { received += file.size; progress(file.path, received); continue }
                if published { throw DownloadIntegrityError("A published file has changed. Existing library files were preserved; choose a fresh download after inspecting storage.") }
                // Only this job's staging file is invalidated. Other verified files remain intact.
                ModelDownloads.truncate(path)
            }
            if published { throw DownloadIntegrityError("A published file is missing or incomplete. Existing library files were preserved.") }
            if !fm.fileExists(atPath: path), try reuseCache(job, file, path, cancel) { received += file.size; progress(file.path, received); continue }
            var offset = ModelDownloads.size(path) ?? 0
            if offset > file.size { throw DownloadIntegrityError("Partial file is larger than its manifest. Inspect the staging folder before retrying.") }
            if let free = DownloadSettings.freeBytes(work), free < file.size - offset + 16 * 1024 * 1024 {
                throw RuntimeError("Not enough disk space. Free space on the destination drive, then retry. Partial files were retained.")
            }
            if !fm.fileExists(atPath: path) { fm.createFile(atPath: path, contents: nil) }
            // Each ranged answer lands beside the staging folder, then is appended: a pause keeps what arrived.
            let range = URL(fileURLWithPath: work + ".range")
            defer { try? fm.removeItem(at: range) }
            let before = received, networkBefore = network
            var answer: WebAnswer?
            do {
                answer = try hub.send(try HubClient.fileURL(job.repository, job.revision, file.path), offset: offset, file: range, limit: max(1, file.size - offset),
                                      progress: { bytes, _ in network = networkBefore + bytes; progress(file.path, before + offset + bytes) }, cancel: cancel)
            } catch let error as DatasetError where error.description == "The answer is larger than expected." {
                throw DownloadIntegrityError("File exceeds the pinned size. Download stopped.")
            } catch {
                // What arrived continues the partial file; the final hash check catches a server that ignored the range.
                try? ModelDownloads.append(range, to: path, at: offset, limit: file.size)
                throw error
            }
            if answer?.status == 206 {
                guard let r = HubClient.contentRange(answer?.headers["content-range"]), r.from == offset, r.length == file.size, r.to == file.size - 1 else {
                    throw DownloadIntegrityError("Server returned a mismatched byte range. Partial data was preserved.")
                }
            } else { offset = 0 } // Servers may ignore Range. Restart safely instead of appending a second full file.
            network = networkBefore + (ModelDownloads.size(range.path) ?? 0)
            try ModelDownloads.append(range, to: path, at: offset, limit: file.size)
            let transferred = ModelDownloads.size(path) ?? 0
            if transferred != file.size { throw RuntimeError("Connection interrupted before the file was complete · partial files retained.") }
            received += transferred
        }
        gate.lock()
        update(job.id, persist: true) { $0.state = "Verifying files"; $0.received = job.total; $0.bytesPerSecond = 0; $0.verifiedFiles = 0; $0.detail = "Transfer complete · checking file integrity" }
        gate.unlock()
        var verified = 0
        for file in job.files {
            let path = try HubFormat.under(work, file.path)
            try HubFormat.noLinks(path)
            if !(try ModelDownloads.verify(path, file, cancel)) {
                if !published { ModelDownloads.truncate(path) }
                throw DownloadIntegrityError("Integrity check failed: " + file.path + ". Retry downloads this file again; other verified files are retained.")
            }
            verified += 1
            gate.lock()
            update(job.id, persist: true) { $0.currentFile = file.path; $0.verifiedFiles = verified; $0.detail = "Verified \(verified) of \(job.files.count) files" }
            gate.unlock()
        }
        if cancel.isCancelled { throw RuntimeError(SourceWeb.stopped) }
        if !published {
            try HubFormat.noLinks(job.folder)
            guard rename(work, job.folder) == 0 else { throw RuntimeError("The verified files could not be moved into the library folder.") }
        }
        gate.lock(); defer { gate.unlock() }
        if cancel.isCancelled { throw RuntimeError(SourceWeb.stopped) }
        update(job.id, persist: true) { $0.state = "Ready in library"; $0.detail = "All selected files verified. Model has not been started."; $0.completed = Date(); $0.bytesPerSecond = 0 }
    }

    /// Writes `source` into `path` from `offset`, never past `limit` bytes.
    static func append(_ source: URL, to path: String, at offset: Int64, limit: Int64) throws {
        guard let input = FileHandle(forReadingAtPath: source.path), let output = FileHandle(forWritingAtPath: path) else { return }
        defer { try? input.close(); try? output.close() }
        try output.truncate(atOffset: UInt64(offset))
        try output.seek(toOffset: UInt64(offset))
        var written = offset
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            if written + Int64(chunk.count) > limit { throw DownloadIntegrityError("File exceeds the pinned size. Download stopped.") }
            try output.write(contentsOf: chunk)
            written += Int64(chunk.count)
        }
    }

    func reuseCache(_ job: ModelDownload, _ file: HubFile, _ target: String, _ cancel: Cancellation) throws -> Bool {
        for cache in caches {
            let repo = (cache as NSString).appendingPathComponent("models--" + job.repository.replacingOccurrences(of: "/", with: "--"))
            let snapshot = try? HubFormat.under(((repo as NSString).appendingPathComponent("snapshots") as NSString).appendingPathComponent(job.revision), file.path)
            for candidate in [snapshot, ((repo as NSString).appendingPathComponent("blobs") as NSString).appendingPathComponent(file.hash)].compactMap({ $0 }) {
                guard FileManager.default.isReadableFile(atPath: candidate), (try? ModelDownloads.verify(candidate, file, cancel)) == true else { continue }
                do { try FileManager.default.copyItem(atPath: candidate, toPath: target); return true } catch { continue }
            }
        }
        return false
    }

    /// SHA-256 for LFS files; Git's blob SHA-1 ("blob <size>\0" + bytes) for repository files.
    public static func verify(_ path: String, _ file: HubFile, _ cancel: Cancellation? = nil) throws -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard (try handle.seekToEnd()) == UInt64(file.size) else { return false }
        try handle.seek(toOffset: 0)
        if file.lfs {
            var hasher = SHA256.Hasher()
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                if cancel?.isCancelled == true { throw RuntimeError(SourceWeb.stopped) }
                hasher.update(chunk)
            }
            return hasher.finish().map { String(format: "%02x", $0) }.joined() == file.hash.lowercased()
        }
        var hasher = SHA1.Hasher()
        hasher.update(Array("blob \(file.size)\0".utf8))
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            if cancel?.isCancelled == true { throw RuntimeError(SourceWeb.stopped) }
            hasher.update(chunk)
        }
        return hasher.finish().map { String(format: "%02x", $0) }.joined() == file.hash.lowercased()
    }
}
