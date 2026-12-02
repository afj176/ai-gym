import Foundation
#if canImport(Glibc)
import Glibc
#endif

// Shared plumbing for the managed llama.cpp and Python installs: running helper programs with a log and a time limit,
// fetching pinned release files from GitHub, and unpacking .tar.gz archives without letting an entry escape its folder.
// Checks replace the runner and the transport, so nothing here needs a real network or real binaries to be tested.

/// A model-runtime failure with the message a person sees.
public struct RuntimeError: Error, LocalizedError, CustomStringConvertible {
    public let description: String
    public init(_ text: String) { description = text }
    public var errorDescription: String? { description }
}

/// A helper program ran past its time limit.
public struct RuntimeTimeout: Error, LocalizedError {
    public let description: String
    public init(_ text: String) { description = text }
    public var errorDescription: String? { description }
}

public struct ProcessResult: Sendable {
    public let code: Int32
    /// Standard output and error together, the last 128 KiB.
    public let output: String
    public init(code: Int32, output: String) { self.code = code; self.output = output }
}

/// Runs one program to completion. `environment` values of nil remove a variable; output goes to `log` when given.
public protocol ProcessRunner: AnyObject, Sendable {
    func run(_ executable: String, _ arguments: [String], environment: [String: String?], directory: URL?, log: URL?,
             timeout: TimeInterval, cancel: Cancellation?) throws -> ProcessResult
}

public final class SystemProcessRunner: ProcessRunner, @unchecked Sendable {
    public init() {}

    public func run(_ executable: String, _ arguments: [String], environment: [String: String?], directory: URL?, log: URL?,
                    timeout: TimeInterval, cancel: Cancellation?) throws -> ProcessResult {
        if cancel?.isCancelled == true { throw RuntimeError(ModelRuntimes.cancelled) }
        let fm = FileManager.default
        let output = log ?? fm.temporaryDirectory.appendingPathComponent("aigym-run-\(UUID().uuidString).log")
        try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: output.path, contents: nil)
        defer { if log == nil { try? fm.removeItem(at: output) } }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let process = try OwnedProcess.make(executable, arguments) // Shell: stops if AI Gym quits.
        process.currentDirectoryURL = directory ?? URL(fileURLWithPath: executable).deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        for (key, value) in environment { env[key] = value }
        process.environment = env
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if cancel?.isCancelled == true || Date() > deadline {
                Serving.terminate(process)
                if cancel?.isCancelled == true { throw RuntimeError(ModelRuntimes.cancelled) }
                throw RuntimeTimeout("\(URL(fileURLWithPath: executable).lastPathComponent) exceeded its time limit. See \(output.path)")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return ProcessResult(code: process.terminationStatus, output: ModelRuntimes.tail(output))
    }
}

public enum ModelRuntimes {
    public static let cancelled = "Runtime setup cancelled."
    nonisolated(unsafe) public static var runner: ProcessRunner = SystemProcessRunner()
    nonisolated(unsafe) public static var transport: WebTransport = URLSessionTransport()
    /// The app bundle's resources, where a packaged build could carry a CPU llama.cpp as Windows packages do.
    nonisolated(unsafe) public static var bundled: URL? = Bundle.main.resourceURL

    /// The last 128 KiB of a log, as text.
    static func tail(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 131_072 ? size - 131_072 : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// ModelServing.RuntimeFailure: what failed, the exit code and the end of the log.
    public static func failure(_ log: URL, _ code: Int32, _ what: String) -> String {
        let lines = tail(log).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let detail = lines.suffix(3).joined(separator: " · ")
        return "\(what) failed (exit \(code)).\(detail.isEmpty ? "" : " " + String(detail.prefix(600))) Log: \(log.path)"
    }

    /// Removes a scratch folder, ignoring a folder that is already gone or still held.
    static func removeScratch(_ url: URL) { try? FileManager.default.removeItem(at: url) }

    /// Moves a staged folder into place; a concurrent install that finished first wins.
    static func commit(_ stage: URL, _ target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard rename(stage.path, target.path) == 0 else {
            if FileManager.default.fileExists(atPath: target.path) { return }
            throw RuntimeError("Could not move the verified runtime into place (\(String(cString: strerror(errno)))).")
        }
    }

    // MARK: Pinned GitHub downloads

    /// One release file, pinned by size and SHA-256 (upper-case hex), as LlamaRuntime.json and Bundle-PythonBootstrap.ps1 pin them.
    public struct Pin: Sendable, Equatable {
        public let url: String
        public let size: Int64
        public let sha256: String
        public init(_ url: String, _ size: Int64, _ sha256: String) { self.url = url; self.size = size; self.sha256 = sha256.uppercased() }
        public var name: String { URL(string: url)?.lastPathComponent.removingPercentEncoding ?? url }
    }

    static func githubHost(_ host: String) -> Bool { host == "github.com" || host.hasSuffix(".githubusercontent.com") }

    /// ManagedLlamaRuntime.Download: HTTPS to GitHub only, at most 6 redirects, never more bytes than pinned,
    /// and the size and SHA-256 must match before the file is used.
    public static func download(_ pin: Pin, to file: URL, progress: @escaping (String) -> Void, cancel: Cancellation?) throws {
        guard var url = URL(string: pin.url) else { throw RuntimeError("The runtime address could not be built.") }
        var last = Date.distantPast
        for _ in 0..<6 {
            let (checked, _) = try SourceWeb.checked(url, refusal: "The runtime download redirected outside GitHub.", allowed: githubHost)
            url = checked
            try? FileManager.default.removeItem(at: file)
            let answer: WebAnswer
            do {
                answer = try transport.get(url, headers: ["User-Agent": "AiGym/1.0"], file: file, limit: pin.size, progress: { received, _ in
                    guard Date().timeIntervalSince(last) >= 0.5 else { return }
                    last = Date()
                    progress(String(format: "Downloading %@ · %.0f of %.0f MiB", pin.name, Double(received) / 1_048_576, Double(pin.size) / 1_048_576))
                }, cancel: cancel)
            } catch let error as DatasetError where error.description == SourceWeb.stopped {
                throw RuntimeError(cancelled)
            } catch let error as DatasetError where error.description == "The answer is larger than expected." {
                throw RuntimeError("The runtime download is larger than expected.")
            }
            if (300..<400).contains(answer.status), let location = answer.location { url = try SourceWeb.next(location, from: url); continue }
            guard (200..<300).contains(answer.status) else { throw RuntimeError("The runtime download failed (HTTP \(answer.status)). Retry when your connection is available.") }
            let size = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? -1
            guard size == pin.size, (try? SHA256.hex(file: file)) == pin.sha256 else {
                try? FileManager.default.removeItem(at: file)
                throw RuntimeError("The downloaded runtime did not match the pinned size and SHA-256.")
            }
            return
        }
        throw RuntimeError("Too many redirects while downloading the runtime.")
    }
}

// MARK: - .tar.gz archives

/// Reads ustar/pax/GNU tar archives and unpacks only chosen entries. Nothing in the archive picks where a file lands
/// outside the target folder: names with "..", absolute names, hard links, devices and links that climb out are refused.
public enum TarArchive {
    public enum Kind: Equatable, Sendable { case file, directory, symlink, other }

    public struct Entry: Equatable, Sendable {
        public let name: String
        public let kind: Kind
        public let mode: Int
        public let size: Int64
        /// Where the entry's bytes start in the uncompressed tar.
        public let offset: Int64
        public let link: String
    }

    public static let maxEntries = 20_000
    public static let maxBytes: Int64 = 3 << 30

    /// Uncompresses a .tar.gz with the system gzip, stopping if the output passes the unpacking limit.
    public static func gunzip(_ archive: URL, to tar: URL, cancel: Cancellation?) throws {
        let gzip = ["/usr/bin/gzip", "/bin/gzip"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let gzip else { throw RuntimeError("gzip was not found on this computer.") }
        FileManager.default.createFile(atPath: tar.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tar)
        defer { try? handle.close() }
        let process = try OwnedProcess.make(gzip, ["-dc", archive.path]) // Shell: stops if AI Gym quits.
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        while process.isRunning {
            let size = ((try? FileManager.default.attributesOfItem(atPath: tar.path)[.size]) as? NSNumber)?.int64Value ?? 0
            if cancel?.isCancelled == true || size > maxBytes {
                Serving.terminate(process)
                throw RuntimeError(cancel?.isCancelled == true ? ModelRuntimes.cancelled : "The runtime archive exceeds unpacking limits.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard process.terminationStatus == 0 else { throw RuntimeError("The runtime archive could not be uncompressed.") }
    }

    static func octal(_ bytes: ArraySlice<UInt8>) throws -> Int64 {
        if let first = bytes.first, first & 0x80 != 0 {
            // GNU base-256: big-endian with the top bit set.
            var value: Int64 = Int64(first & 0x7F)
            for byte in bytes.dropFirst() {
                guard value < (Int64.max >> 8) else { throw RuntimeError("The runtime archive is malformed.") }
                value = value << 8 | Int64(byte)
            }
            return value
        }
        let text = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return 0 }
        guard let value = Int64(text, radix: 8) else { throw RuntimeError("The runtime archive is malformed.") }
        return value
    }

    static func string(_ bytes: ArraySlice<UInt8>) -> String { String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }

    /// Pax records: "<length> <key>=<value>\n".
    static func pax(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        var bytes = [UInt8](data)[...]
        while let space = bytes.firstIndex(of: 0x20), let length = Int(String(decoding: bytes[bytes.startIndex..<space], as: UTF8.self)),
              length > 0, bytes.startIndex + length <= bytes.endIndex {
            let record = bytes[(space + 1)..<(bytes.startIndex + length)]
            if let equals = record.firstIndex(of: 0x3D) {
                var value = record[(equals + 1)...]
                if value.last == 0x0A { value = value.dropLast() }
                result[String(decoding: record[record.startIndex..<equals], as: UTF8.self)] = String(decoding: value, as: UTF8.self)
            }
            bytes = bytes[(bytes.startIndex + length)...]
        }
        return result
    }

    /// Lists every entry. AppleDouble "._" companions and pax global headers are left out.
    public static func entries(_ tar: URL) throws -> [Entry] {
        let handle = try FileHandle(forReadingFrom: tar)
        defer { try? handle.close() }
        let total = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        var entries: [Entry] = []
        var position: Int64 = 0
        var longName: String?, longLink: String?, paxValues: [String: String] = [:]
        var sum: Int64 = 0
        while position + 512 <= Int64(total) {
            try handle.seek(toOffset: UInt64(position))
            guard let block = try handle.read(upToCount: 512), block.count == 512 else { break }
            let header = [UInt8](block)
            if header.allSatisfy({ $0 == 0 }) { break }
            let stored = try octal(header[148..<156])
            let computed = header.enumerated().reduce(Int64(0)) { $0 + Int64(($1.offset >= 148 && $1.offset < 156) ? 0x20 : $1.element) }
            let signed = header.enumerated().reduce(Int64(0)) { $0 + Int64(($1.offset >= 148 && $1.offset < 156) ? 0x20 : Int(Int8(bitPattern: $1.element))) }
            guard stored == computed || stored == signed else { throw RuntimeError("The runtime archive is malformed.") }
            var size = try octal(header[124..<136])
            let type = header[156]
            var name = string(header[0..<100])
            let magic = string(header[257..<263])
            if magic.hasPrefix("ustar") {
                let prefix = string(header[345..<500])
                if !prefix.isEmpty { name = prefix + "/" + name }
            }
            var link = string(header[157..<257])
            let data = position + 512
            if let paxSize = paxValues["size"], let value = Int64(paxSize) { size = value }
            guard size >= 0, data + size <= Int64(total) else { throw RuntimeError("The runtime archive is malformed.") }
            position = data + (size + 511) / 512 * 512
            switch type {
            case 0x4C, 0x4B: // GNU long name / long link
                guard size <= 65_536 else { throw RuntimeError("The runtime archive is malformed.") }
                try handle.seek(toOffset: UInt64(data))
                let value = String(decoding: (try handle.read(upToCount: Int(size)) ?? Data()).prefix { $0 != 0 }, as: UTF8.self)
                if type == 0x4C { longName = value } else { longLink = value }
                continue
            case 0x78: // pax extended header for the next entry
                guard size <= 1 << 20 else { throw RuntimeError("The runtime archive is malformed.") }
                try handle.seek(toOffset: UInt64(data))
                paxValues = pax(try handle.read(upToCount: Int(size)) ?? Data())
                continue
            case 0x67: // pax global header
                continue
            default: break
            }
            if let value = longName ?? paxValues["path"] { name = value }
            if let value = longLink ?? paxValues["linkpath"] { link = value }
            longName = nil; longLink = nil; paxValues = [:]
            let kind: Kind
            switch type {
            case 0x30, 0, 0x37: kind = .file
            case 0x35: kind = .directory
            case 0x32: kind = .symlink
            default: kind = .other
            }
            while name.hasPrefix("./") { name.removeFirst(2) }
            if name.isEmpty || name == "." { continue }
            if (name as NSString).lastPathComponent.hasPrefix("._") { continue }
            sum += kind == .file ? size : 0
            entries.append(Entry(name: name, kind: kind, mode: Int(try octal(header[100..<108])), size: kind == .file ? size : 0, offset: data, link: link))
            guard entries.count <= maxEntries, sum <= maxBytes else { throw RuntimeError("The runtime archive exceeds unpacking limits.") }
        }
        return entries
    }

    /// A relative path of plain components: no "..", no absolute start, no backslashes, colons or control characters.
    public static func safe(_ name: String) -> Bool {
        var trimmed = name
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("\\"), !trimmed.contains(":"),
              !trimmed.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return false }
        return trimmed.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != ".." && $0 != "." }
    }

    /// A link target that stays below its own folder: relative, with no "..".
    public static func safeLink(_ target: String) -> Bool {
        !target.isEmpty && !target.hasPrefix("/") && !target.contains("\\") &&
            target.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != ".." }
    }

    static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & 0o170000) == 0o120000
    }

    /// Unpacks the entries `select` maps to a relative destination (nil skips the entry). Every entry it keeps must
    /// be safe; a destination is never written through a link, and links may only point down within their folder.
    @discardableResult
    public static func extract(_ tar: URL, into root: URL, cancel: Cancellation?, select: (Entry) -> String?) throws -> [String] {
        let fm = FileManager.default
        let all = try entries(tar)
        for entry in all where !safe(entry.name) { throw RuntimeError("The runtime archive contains an unsafe path: \(entry.name)") }
        let handle = try FileHandle(forReadingFrom: tar)
        defer { try? handle.close() }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var written: [String] = []
        for entry in all {
            if cancel?.isCancelled == true { throw RuntimeError(ModelRuntimes.cancelled) }
            guard let relative = select(entry) else { continue }
            guard safe(relative) else { throw RuntimeError("The runtime archive contains an unsafe path: \(entry.name)") }
            let parts = relative.split(separator: "/").map(String.init)
            var current = root.path
            for part in parts.dropLast() {
                current += "/" + part
                if isLink(current) { throw RuntimeError("The runtime archive writes through a link: \(entry.name)") }
            }
            let destination = root.appendingPathComponent(relative)
            if isLink(destination.path) { throw RuntimeError("The runtime archive writes through a link: \(entry.name)") }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch entry.kind {
            case .directory:
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            case .symlink:
                guard safeLink(entry.link) else { throw RuntimeError("The runtime archive contains an unsafe link: \(entry.name)") }
                guard !fm.fileExists(atPath: destination.path) else { throw RuntimeError("The runtime archive repeats \(entry.name).") }
                try fm.createSymbolicLink(atPath: destination.path, withDestinationPath: entry.link)
                written.append(relative)
            case .file:
                // O_EXCL | O_NOFOLLOW: a repeated name or a planted link is refused rather than overwritten or followed.
                let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw RuntimeError("The runtime archive repeats or cannot write \(entry.name).") }
                let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? output.close() }
                try handle.seek(toOffset: UInt64(entry.offset))
                var left = entry.size
                while left > 0 {
                    guard let chunk = try handle.read(upToCount: Int(min(left, 1 << 20))), !chunk.isEmpty else { throw RuntimeError("The runtime archive is truncated.") }
                    try output.write(contentsOf: chunk)
                    left -= Int64(chunk.count)
                }
                chmod(destination.path, mode_t((entry.mode & 0o755) | 0o600))
                clearQuarantine(destination.path)
                written.append(relative)
            case .other:
                throw RuntimeError("The runtime archive contains a hard link or device entry: \(entry.name)")
            }
        }
        return written
    }

    /// Files AI Gym unpacks itself carry no quarantine flag; this clears one a download tool may have added.
    static func clearQuarantine(_ path: String) {
        #if canImport(Darwin)
        removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW)
        #endif
    }
}
