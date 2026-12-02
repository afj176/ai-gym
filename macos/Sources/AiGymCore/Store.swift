import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The profile folder and atomic JSON files, laid out exactly as the Windows app lays them out.
public enum Store {
    /// AIGYM_DATA_HOME, then data/ beside the app when portable.flag exists, then ~/Library/Application Support/AiGym.
    public static var root: URL {
        let env = ProcessInfo.processInfo.environment
        if let override = env["AIGYM_DATA_HOME"], !override.isEmpty { return URL(fileURLWithPath: override, isDirectory: true) }
        let app = Bundle.main.bundleURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: app.appendingPathComponent("portable.flag").path) {
            return app.appendingPathComponent("data", isDirectory: true)
        }
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #else
        let base = URL(fileURLWithPath: env["XDG_DATA_HOME"] ?? (NSHomeDirectory() + "/.local/share"), isDirectory: true)
        #endif
        return base.appendingPathComponent("AiGym", isDirectory: true)
    }

    public static func url(_ name: String) -> URL { root.appendingPathComponent(name) }

    public static func writeAtomic(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).\(UUID().uuidString.lowercased()).tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        try Data(text.utf8).write(to: temp)
        try replace(url, with: temp)
    }

    /// Moves a finished temporary file into place.
    static func replace(_ url: URL, with temp: URL) throws {
        // rename(2) replaces the target atomically on macOS and Linux alike.
        guard rename(temp.path, url.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSLocalizedDescriptionKey: "Could not save \(url.lastPathComponent) (\(String(cString: strerror(errno))))."])
        }
    }

    /// GymFiles.Atomic: indented JSON, UTF-8 without BOM, renamed into place.
    public static func writeJSON(_ value: JSON, to url: URL) throws {
        try writeAtomic(NetJSON.write(value, indent: true), to: url)
    }

    public static func readJSON(_ url: URL) throws -> JSON? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONParser.parse(data: Data(contentsOf: url))
    }

    public static func read(_ name: String) throws -> JSON? { try readJSON(url(name)) }

    /// A profile file as Windows' Store.Read sees it: absent (or the JSON literal null) reads as the defaults, and a file that
    /// does not parse or does not have the expected shape is unreadable. An unreadable file is never overwritten: every
    /// writer of a profile file checks `profile` first and refuses until the person repairs it.
    public static func profile(_ name: String, shape: (JSON) -> String? = { _ in nil }) -> ProfileRead {
        let file = url(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return .missing }
        do {
            let value = try JSONParser.parse(data: Data(contentsOf: file))
            if value.isNull { return .missing }
            if let problem = shape(value) { return .unreadable(problem) }
            return .value(value)
        } catch let error as JSONError {
            return .unreadable(error.description)
        } catch {
            return .unreadable((error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }
    public static func write(_ name: String, _ value: JSON) throws { try writeJSON(value, to: url(name)) }

    /// DateTimeOffset as System.Text.Json writes it: seven fractional digits and an explicit offset.
    public static func timestamp(_ date: Date = Date()) -> JSON {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let seconds = date.timeIntervalSince1970
        let ticks = Int(((seconds - seconds.rounded(.down)) * 10_000_000).rounded(.down))
        return .verbatim(formatter.string(from: date) + "." + String(format: "%07d", ticks) + "+00:00")
    }

    public static func parseTime(_ text: String) -> Date? {
        let pattern = #"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func group(_ i: Int) -> String? { Range(match.range(at: i), in: text).map { String(text[$0]) } }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZZZZZ"
        let zone = group(3).flatMap { $0 == "Z" ? "+00:00" : $0 } ?? "+00:00"
        guard let whole = group(1), let date = formatter.date(from: whole + zone) else { return nil }
        let fraction = group(2).map { Double("0." + $0) ?? 0 } ?? 0
        return date.addingTimeInterval(fraction)
    }

    /// char.IsWhiteSpace for every character (Unicode White_Space).
    public static func isBlank(_ text: String?) -> Bool {
        guard let text else { return true }
        return text.unicodeScalars.allSatisfy { whitespace.contains($0.value) }
    }

    static let whitespace: Set<UInt32> = Set([0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000] + Array(0x2000...0x200A))

    /// .NET String.Trim(): Unicode whitespace from both ends.
    public static func trim(_ text: String) -> String {
        var scalars = Substring(text).unicodeScalars[...]
        while let first = scalars.first, whitespace.contains(first.value) { scalars = scalars.dropFirst() }
        while let last = scalars.last, whitespace.contains(last.value) { scalars = scalars.dropLast() }
        return String(String.UnicodeScalarView(scalars))
    }
}

/// What `Store.profile` found.
public enum ProfileRead: Equatable {
    case missing
    case value(JSON)
    case unreadable(String)

    public var json: JSON? { if case let .value(v) = self { return v }; return nil }
    public var error: String? { if case let .unreadable(e) = self { return e }; return nil }
}
