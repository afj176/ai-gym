import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// What large datasets need: refusing work that does not fit, and reading and writing files piece by piece.
// Mirrors Capacity and GymFiles in windows/src/AiGym/GymDatasets.cs; shared/CONTRACTS.md "Memory".

/// Refuses work that this computer's free memory or disk cannot hold, with a reason, instead of running out part way.
public enum Capacity {
    /// Left free for the rest of the computer.
    public static let reserve: Int64 = 512 << 20
    /// Memory needed to open and map a text file, and to import or load a saved dataset, as multiples of the file's size.
    /// Measured (AiGymChecks --measure, x86-64 Linux): a 900 MiB CSV peaks at 1.5 times its size once mapped and 1.9 after the check,
    /// a JSONL of messages at 2.8 and 3.1; loading peaks at 1.2 to 1.4. Files of very short rows cost more per byte but at most
    /// about 1.4 GiB at a million rows; `guardMemory` covers those.
    public static let openFactor: Int64 = 4, loadFactor: Int64 = 2
    /// Free memory in bytes. Replaceable by the checks.
    nonisolated(unsafe) public static var free: @Sendable () -> Int64 = { Capacity.readFree() }

    /// Memory this computer can hand out without swapping; unlimited when it cannot be read.
    public static func readFree() -> Int64 {
        #if canImport(Darwin)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var page: vm_size_t = 0
        guard host_page_size(host, &page) == KERN_SUCCESS else { return .max }
        var stats = vm_statistics64_data_t()
        let statsCount = MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(statsCount)
        let status = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: statsCount) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard status == KERN_SUCCESS else { return .max }
        return (Int64(stats.free_count) + Int64(stats.inactive_count) + Int64(stats.purgeable_count)) * Int64(page)
        #else
        guard let text = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("MemAvailable:") }),
              let kib = Int64(line.filter { $0 >= "0" && $0 <= "9" }) else { return .max }
        return kib << 10
        #endif
    }

    public static func size(_ bytes: Int64) -> String {
        bytes >= 1 << 30 ? String(format: "%.1f GB", Double(bytes) / Double(1 << 30)) : "\(max(0, bytes >> 20)) MB"
    }

    /// Before starting: the estimate must fit in free memory with the reserve left over.
    public static func require(_ what: String, _ bytes: Int64) throws {
        let available = free() - reserve
        if available >= bytes { return }
        throw DatasetError("\(what) needs about \(size(bytes)) of memory, and \(size(max(0, available))) is available. Close other apps, stop a running model, or split the file.")
    }

    /// During long work: stops while there is still memory to say so.
    public static func guardMemory(_ what: String) throws {
        if free() >= reserve / 2 { return }
        #if canImport(Darwin)
        _ = malloc_zone_pressure_relief(nil, 0)
        #endif
        if free() >= reserve / 2 { return }
        throw DatasetError("\(what) was stopped because this computer is almost out of memory. Close other apps, stop a running model, or use a smaller file.")
    }

    public static func requireDisk(_ folder: URL, _ bytes: Int64) throws {
        var at = folder.standardizedFileURL
        while !FileManager.default.fileExists(atPath: at.path) && at.path != "/" && !at.path.isEmpty { at = at.deletingLastPathComponent() }
        guard let free = (try? FileManager.default.attributesOfFileSystem(forPath: at.path))?[.systemFreeSize] as? NSNumber else { return }
        if free.int64Value < bytes { throw DatasetError("This needs about \(size(bytes)) of disk space, and \(size(free.int64Value)) is free. Nothing was saved.") }
    }
}

/// Objects Foundation autoreleases inside long loops are freed as the loop goes, not at its end.
@inline(__always)
func pooled<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    return try autoreleasepool { try body() }
    #else
    return try body()
    #endif
}

/// A run number no other run shares, so a result from a view that was closed never matches a newer one.
enum RunNumber {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last = 0
    static func next() -> Int { lock.lock(); defer { lock.unlock() }; last += 1; return last }
}

/// The bytes of a file from one offset to another, in pieces. Nothing here is autoreleased.
final class ByteFile {
    private let file: UnsafeMutablePointer<FILE>
    private var left: Int64
    private(set) var buffer = [UInt8](repeating: 0, count: 1 << 18)

    init(_ path: String, from start: Int64 = 0, to end: Int64 = .max) throws {
        guard let file = fopen(path, "rb") else {
            throw DatasetError("\((path as NSString).lastPathComponent) could not be opened (\(String(cString: strerror(errno)))).")
        }
        self.file = file
        left = end - start
        if start > 0 { seek(start) }
    }
    deinit { fclose(file) }

    func seek(_ offset: Int64) { fseeko(file, off_t(offset), SEEK_SET) }

    /// The next piece into `buffer`; its length, 0 at the end.
    func read() throws -> Int {
        let want = Int(min(Int64(buffer.count), left))
        if want <= 0 { return 0 }
        let got = buffer.withUnsafeMutableBytes { fread($0.baseAddress!, 1, want, file) }
        if got < want && ferror(file) != 0 { throw DatasetError("The file could not be read.") }
        left -= Int64(got)
        return got
    }
}

/// Writes a file in pieces, hashing what it writes when asked.
final class ByteWriter {
    private let file: UnsafeMutablePointer<FILE>
    private var open = true
    private(set) var written: Int64 = 0
    var out: [UInt8] = []
    var hasher: SHA256.Hasher?

    init(_ url: URL, hash: Bool = false) throws {
        guard let file = fopen(url.path, "wb") else {
            throw DatasetError("\(url.lastPathComponent) could not be written (\(String(cString: strerror(errno)))).")
        }
        self.file = file
        if hash { hasher = SHA256.Hasher() }
        out.reserveCapacity(1 << 17)
    }
    deinit { if open { fclose(file) } }

    /// Call after adding to `out`: writes it once there is enough.
    func flush(_ all: Bool = false) throws {
        guard all || out.count >= 1 << 16, !out.isEmpty else { return }
        hasher?.update(out)
        let count = out.count
        guard out.withUnsafeBytes({ fwrite($0.baseAddress!, 1, count, file) }) == count else { throw failure() }
        written += Int64(count)
        out.removeAll(keepingCapacity: true)
    }

    func finish() throws {
        try flush(true)
        open = false
        if fclose(file) != 0 { throw failure() }
    }

    private func failure() -> DatasetError { DatasetError("The file could not be saved (\(String(cString: strerror(errno)))).") }
}

/// The bytes between line feeds, one line at a time. The last line is given even when empty.
enum ByteLines {
    static func each(_ path: String, skipMark: Bool = false, _ body: (_ line: [UInt8], _ last: Bool) throws -> Bool) throws {
        let file = try ByteFile(path)
        var line: [UInt8] = [], first = true
        while true {
            let count = try file.read()
            if count == 0 { break }
            var start = 0
            if first {
                first = false
                if skipMark && count >= 3 && file.buffer[0] == 0xEF && file.buffer[1] == 0xBB && file.buffer[2] == 0xBF { start = 3 }
            }
            while let at = file.buffer[start..<count].firstIndex(of: 0x0A) {
                line.append(contentsOf: file.buffer[start..<at])
                if !(try pooled { try body(line, false) }) { return }
                line.removeAll(keepingCapacity: true)
                start = at + 1
            }
            line.append(contentsOf: file.buffer[start..<count])
        }
        _ = try body(line, true)
    }
}

/// A SHA-256 as four words: a small key that sorts as its hex text does.
struct Digest: Hashable, Comparable {
    let a: UInt64, b: UInt64, c: UInt64, d: UInt64
    init(_ bytes: [UInt8]) {
        func word(_ o: Int) -> UInt64 { bytes[o..<o + 8].reduce(0) { $0 << 8 | UInt64($1) } }
        a = word(0); b = word(8); c = word(16); d = word(24)
    }
    init(text: String) { self.init(SHA256.digest(text.utf8)) }
    static func < (x: Digest, y: Digest) -> Bool { x.a != y.a ? x.a < y.a : x.b != y.b ? x.b < y.b : x.c != y.c ? x.c < y.c : x.d < y.d }
    func hash(into h: inout Hasher) { h.combine(a); h.combine(b) }
    var hex: String {
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for w in [a, b, c, d] { for shift in stride(from: 56, through: 0, by: -8) { SHA256.appendHex(UInt8(truncatingIfNeeded: w >> UInt64(shift)), to: &out) } }
        return String(decoding: out, as: UTF8.self)
    }
}

/// A JSON object written in the indented form, with a long list written item by item.
enum JSONFile {
    enum Part {
        case value(JSON)
        case list(count: Int, item: (Int) -> JSON)
    }

    /// GymFiles.Atomic for a large object: renamed into place, or not written at all when it passes `limit`.
    static func write(_ pairs: [(String, Part)], to url: URL, limit: Int64 = .max, over: String = "") throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).\(UUID().uuidString.lowercased()).tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        let writer = try ByteWriter(temp)
        func put(_ text: String) { writer.out.append(contentsOf: text.utf8) }
        put("{\n")
        for (i, pair) in pairs.enumerated() {
            if i > 0 { put(",\n") }
            put("  ")
            NetJSON.escape(pair.0, into: &writer.out)
            put(": ")
            switch pair.1 {
            case let .value(value): NetJSON.write(value, 1, into: &writer.out)
            case let .list(count, item):
                if count == 0 { put("[]"); continue }
                put("[\n")
                for at in 0..<count {
                    if at > 0 { put(",\n") }
                    put("    ")
                    pooled { NetJSON.write(item(at), 2, into: &writer.out) }
                    try writer.flush()
                    if writer.written > limit { throw DatasetError(over) }
                }
                put("\n  ]")
            }
        }
        put("\n}")
        try writer.finish()
        if writer.written > limit { throw DatasetError(over) }
        try Store.replace(url, with: temp)
    }

    /// Reads an object whose `key` member is a long list, giving its items one at a time. The rest of the object is
    /// returned without it. `restart` is called when the member appears (again), as the last one wins.
    static func read(_ url: URL, list key: String, restart: () -> Void, item: (JSON) throws -> Void) throws -> JSON {
        let scan = try JSONScan(url)
        try scan.space()
        guard scan.peek == 0x7B else {
            let only = try JSONScan.parse(try scan.value(), depth: 64)
            try scan.end()
            return only
        }
        var pairs: [(String, JSON)] = []
        try scan.next(); try scan.space()
        if scan.peek == 0x7D { try scan.next(); try scan.end(); return .object(pairs) }
        while true {
            try scan.space()
            guard scan.peek == 0x22, let name = try JSONScan.parse(try scan.value(), depth: 64).string else { throw JSONError(description: "Expected a property name.") }
            try scan.space()
            guard scan.peek == 0x3A else { throw JSONError(description: "Expected ':'.") }
            try scan.next(); try scan.space()
            if name == key { restart() }
            if name == key && scan.peek == 0x5B {
                try scan.next(); try scan.space()
                if scan.peek == 0x5D { try scan.next() } else {
                    while true {
                        try scan.space()
                        let bytes = try scan.value()
                        try pooled { try item(try JSONScan.parse(bytes, depth: 62)) }
                        try scan.space()
                        if scan.peek == 0x2C { try scan.next(); continue }
                        if scan.peek == 0x5D { try scan.next(); break }
                        throw JSONError(description: "Expected ',' or ']'.")
                    }
                }
            } else { pairs.append((name, try JSONScan.parse(try scan.value(), depth: 63))) }
            try scan.space()
            if scan.peek == 0x2C { try scan.next(); continue }
            if scan.peek == 0x7D { try scan.next(); try scan.end(); return .object(pairs) }
            throw JSONError(description: "Expected ',' or '}'.")
        }
    }
}

/// Finds where each JSON value ends without holding the file. The pieces are then parsed strictly.
private final class JSONScan {
    let file: ByteFile
    var count = 0, at = 0
    init(_ url: URL) throws {
        file = try ByteFile(url.path)
        count = try file.read()
        if count >= 3 && file.buffer[0] == 0xEF && file.buffer[1] == 0xBB && file.buffer[2] == 0xBF { at = 3 }
    }

    /// The next byte, or nil at the end.
    var peek: UInt8? { at < count ? file.buffer[at] : nil }
    func next() throws {
        at += 1
        if at >= count { count = try file.read(); at = 0 }
    }
    func space() throws { while let c = peek, c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D { try next() } }
    func end() throws { try space(); if peek != nil { throw JSONError(description: "Unexpected text after the JSON value.") } }

    static func parse(_ bytes: [UInt8], depth: Int) throws -> JSON {
        guard let text = String(bytes: bytes, encoding: .utf8) else { throw JSONError(description: "The file is not UTF-8 text.") }
        return try JSONParser.parse(text, maxDepth: depth)
    }

    /// The bytes of one value: up to its closing bracket or quote, or up to a delimiter for anything else.
    func value() throws -> [UInt8] {
        var out: [UInt8] = [], depth = 0, quoted = false, escaped = false
        while let c = peek {
            if quoted {
                out.append(c)
                try next()
                if escaped { escaped = false } else if c == 0x5C { escaped = true } else if c == 0x22 { quoted = false; if depth == 0 { return out } }
                continue
            }
            switch c {
            case 0x22: if depth == 0 && !out.isEmpty { return out }; quoted = true
            case 0x7B, 0x5B: if depth == 0 && !out.isEmpty { return out }; depth += 1
            case 0x7D, 0x5D:
                if depth == 0 { return out }
                depth -= 1
                if depth == 0 { out.append(c); try next(); return out }
            case 0x2C, 0x3A, 0x20, 0x09, 0x0A, 0x0D: if depth == 0 { return out }
            default: break
            }
            out.append(c)
            try next()
        }
        return out
    }
}
