import Foundation

// Bring-your-own data: read a local file, detect its shape, turn its rows into conversations, then check and
// size the result. Mirrors windows/src/AiGym/DatasetSources.cs; Parquet is read by Parquet.swift.
// shared/CONTRACTS.md ("Adding a dataset from your own files") describes the rules; fixtures/sources holds the golden cases.

// MARK: - Cells

/// One cell as System.Text.Json's JsonElement holds it. Numbers, lists and objects keep the text exactly as written.
public indirect enum SourceValue {
    /// A cell the row does not have.
    case undefined
    case null
    case bool(Bool)
    case number(String)
    case string(String)
    case array([SourceValue], raw: String)
    /// Every member, duplicates included, in file order.
    case object([(String, SourceValue)], raw: String)

    public var items: [SourceValue]? { if case let .array(items, _) = self { return items }; return nil }
    public var isObject: Bool { if case .object = self { return true }; return false }
    public var isArray: Bool { if case .array = self { return true }; return false }
    public var isMissing: Bool { switch self { case .undefined, .null: return true; default: return false } }

    /// JsonElement.TryGetProperty: ordinal names; when a name repeats, the last one wins.
    public func property(_ name: String) -> SourceValue? {
        guard case let .object(pairs, _) = self else { return nil }
        return pairs.last(where: { Ordinal.same($0.0, name) })?.1
    }

    /// DatasetSources.Text: strings as they are, null or missing as "", anything else as its JSON text.
    public var text: String {
        switch self {
        case .undefined, .null: return ""
        case let .string(s): return s
        case let .bool(b): return b ? "true" : "false"
        case let .number(raw), let .array(_, raw), let .object(_, raw): return raw
        }
    }
}

/// .NET ordinal string semantics: UTF-16 code units, not Swift's canonical equivalence.
enum Ordinal {
    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
    static func less(_ a: String, _ b: String) -> Bool { a.utf16.lexicographicallyPrecedes(b.utf16) }
    static func index(_ list: [String], _ name: String) -> Int { list.firstIndex(where: { same($0, name) }) ?? -1 }

    /// Simple case folding as OrdinalIgnoreCase does it: each scalar upper-cased when that gives one scalar.
    static func fold(_ s: String) -> [UInt32] {
        s.unicodeScalars.map { sc in
            let v = sc.value
            if v < 0x80 { return (v >= 0x61 && v <= 0x7A) ? v - 0x20 : v }
            if v == 0x131 { return v }
            let mapped = sc.properties.uppercaseMapping.unicodeScalars
            return mapped.count == 1 ? mapped.first!.value : v
        }
    }
    static func sameIgnoringCase(_ a: String, _ b: String) -> Bool { fold(a) == fold(b) }
    static func contains(_ hay: String, ignoringCase needle: String) -> Bool {
        let h = fold(hay), n = fold(needle)
        if n.isEmpty { return true }
        if n.count > h.count { return false }
        for start in 0...(h.count - n.count) where h[start] == n[0] {
            if h[start..<start + n.count].elementsEqual(n) { return true }
        }
        return false
    }
}

/// A string key that compares ordinally.
struct OKey: Hashable {
    let s: String
    init(_ s: String) { self.s = s }
    static func == (a: OKey, b: OKey) -> Bool { a.s.utf8.elementsEqual(b.s.utf8) }
    func hash(into h: inout Hasher) { for b in s.utf8 { h.combine(b) } }
}

/// Stable sort, as LINQ OrderBy is: `before` says whether a goes strictly before b; ties keep their order.
func stableSorted<T>(_ items: [T], by before: (T, T) -> Bool) -> [T] {
    items.enumerated().sorted { x, y in
        if before(x.element, y.element) { return true }
        if before(y.element, x.element) { return false }
        return x.offset < y.offset
    }.map(\.element)
}

/// JsonDocument.Parse with default options, keeping the raw text of every value.
struct SourceJSON {
    let u: [UInt16]
    var i = 0

    /// The deepest nesting allowed, as JsonSerializerOptions.MaxDepth (64 by default; Parquet rows allow 256).
    var maxDepth = 64

    static func parse(_ text: String, maxDepth: Int = 64) throws -> SourceValue {
        var p = SourceJSON(u: Array(text.utf16))
        p.maxDepth = maxDepth
        p.ws()
        let value = try p.value(1)
        p.ws()
        if p.i != p.u.count { throw p.fail("'\(p.char)' is invalid after a single JSON value. Expected end of data.") }
        return value
    }

    var char: String { i < u.count ? String(decoding: [u[i]], as: UTF16.self) : "" }
    func fail(_ text: String) -> DatasetError { DatasetError(text) }
    func raw(_ start: Int) -> String { String(decoding: u[start..<i], as: UTF16.self) }

    mutating func ws() { while i < u.count, u[i] == 0x20 || u[i] == 0x09 || u[i] == 0x0A || u[i] == 0x0D { i += 1 } }

    mutating func literal(_ word: String) throws {
        for unit in word.utf16 {
            guard i < u.count, u[i] == unit else { throw fail("'\(char)' is an invalid JSON literal. Expected the literal '\(word)'.") }
            i += 1
        }
    }

    mutating func value(_ depth: Int) throws -> SourceValue {
        guard i < u.count else { throw fail("Expected a JSON value but reached the end of the data.") }
        let start = i
        switch u[i] {
        case 0x7B:
            if depth > maxDepth { throw fail("The maximum configured depth of \(maxDepth) has been exceeded.") }
            i += 1; ws()
            var pairs: [(String, SourceValue)] = []
            if i < u.count, u[i] == 0x7D { i += 1; return .object(pairs, raw: raw(start)) }
            while true {
                ws()
                guard i < u.count, u[i] == 0x22 else { throw fail("Expected a property name.") }
                let key = try string()
                ws()
                guard i < u.count, u[i] == 0x3A else { throw fail("Expected ':' after a property name.") }
                i += 1; ws()
                pairs.append((key, try value(depth + 1)))
                ws()
                guard i < u.count else { throw fail("Expected ',' or '}' but reached the end of the data.") }
                if u[i] == 0x2C { i += 1; continue }
                if u[i] == 0x7D { i += 1; return .object(pairs, raw: raw(start)) }
                throw fail("'\(char)' is invalid after a property value. Expected ',' or '}'.")
            }
        case 0x5B:
            if depth > maxDepth { throw fail("The maximum configured depth of \(maxDepth) has been exceeded.") }
            i += 1; ws()
            var items: [SourceValue] = []
            if i < u.count, u[i] == 0x5D { i += 1; return .array(items, raw: raw(start)) }
            while true {
                ws()
                items.append(try value(depth + 1))
                ws()
                guard i < u.count else { throw fail("Expected ',' or ']' but reached the end of the data.") }
                if u[i] == 0x2C { i += 1; continue }
                if u[i] == 0x5D { i += 1; return .array(items, raw: raw(start)) }
                throw fail("'\(char)' is invalid after a value. Expected ',' or ']'.")
            }
        case 0x22: return .string(try string())
        case 0x74: try literal("true"); return .bool(true)
        case 0x66: try literal("false"); return .bool(false)
        case 0x6E: try literal("null"); return .null
        default: try number(); return .number(raw(start))
        }
    }

    mutating func string() throws -> String {
        i += 1
        var out: [UInt16] = []
        while true {
            guard i < u.count else { throw fail("Expected end of string, but instead reached end of data.") }
            let c = u[i]
            i += 1
            if c == 0x22 { break }
            if c < 0x20 { throw fail("A control character must be escaped in a JSON string.") }
            if c != 0x5C { out.append(c); continue }
            guard i < u.count else { throw fail("Expected end of string, but instead reached end of data.") }
            let e = u[i]
            i += 1
            switch e {
            case 0x22, 0x5C, 0x2F: out.append(e)
            case 0x62: out.append(0x08)
            case 0x66: out.append(0x0C)
            case 0x6E: out.append(0x0A)
            case 0x72: out.append(0x0D)
            case 0x74: out.append(0x09)
            case 0x75:
                guard i + 4 <= u.count, let code = UInt16(String(decoding: u[i..<i + 4], as: UTF16.self), radix: 16) else { throw fail("Invalid \\u escape in a JSON string.") }
                out.append(code); i += 4
            default: throw fail("'\\' is followed by an invalid escape in a JSON string.")
            }
        }
        return String(decoding: out, as: UTF16.self)
    }

    static func digit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }

    /// RFC 8259 numbers only: no leading zeros, no bare dot, an exponent needs digits.
    mutating func number() throws {
        let bad = fail("'\(char)' is an invalid start of a value.")
        if i < u.count, u[i] == 0x2D { i += 1 }
        guard i < u.count, Self.digit(u[i]) else { throw bad }
        if u[i] == 0x30 { i += 1 } else { while i < u.count, Self.digit(u[i]) { i += 1 } }
        if i < u.count, u[i] == 0x2E {
            i += 1
            guard i < u.count, Self.digit(u[i]) else { throw fail("Expected a digit after the decimal point.") }
            while i < u.count, Self.digit(u[i]) { i += 1 }
        }
        if i < u.count, u[i] == 0x65 || u[i] == 0x45 {
            i += 1
            if i < u.count, u[i] == 0x2B || u[i] == 0x2D { i += 1 }
            guard i < u.count, Self.digit(u[i]) else { throw fail("Expected a digit in the exponent.") }
            while i < u.count, Self.digit(u[i]) { i += 1 }
        }
        if i < u.count, !(u[i] == 0x20 || u[i] == 0x09 || u[i] == 0x0A || u[i] == 0x0D || u[i] == 0x2C || u[i] == 0x5D || u[i] == 0x7D) {
            throw fail("'\(char)' is invalid within a number.")
        }
    }
}

// MARK: - Types

public struct SourceIssue: Equatable, Sendable {
    public let line: Int
    public let message: String
    public init(line: Int, message: String) { self.line = line; self.message = message }
    public var json: JSON { .object([("Line", .int(line)), ("Message", .string(message))]) }
}

/// What a column holds, for the preview: its kind, how many distinct values, how many blanks.
public struct SourceColumn: Equatable, Sendable {
    public let name: String
    public let kind: String
    public let distinct: Int
    public let distinctCapped: Bool
    public let empty: Int
    public let medianLength: Int
    public var json: JSON {
        .object([("Name", .string(name)), ("Kind", .string(kind)), ("Distinct", .int(distinct)), ("DistinctCapped", .bool(distinctCapped)),
                 ("Empty", .int(empty)), ("MedianLength", .int(medianLength))])
    }
}

/// One local file as a table. A cell that the row does not have is `.undefined`.
public struct SourceTable {
    public var path: String
    /// A name to show instead of the file name, for data that did not start as one local file.
    public var label: String?
    public var file: String { label ?? (path as NSString).lastPathComponent }
    /// Where the data was downloaded from, when it was. Recorded with the saved dataset.
    public var origin = ""
    public var format: String
    public var encoding: String
    public var delimiter = ""
    public var sha256: String
    public var bytes: Int64
    public var columns: [String]
    public var rows: [[SourceValue]]
    /// The first problems found, with their line numbers. `issueCount` counts all of them.
    public var issues: [SourceIssue] = []
    public var issueCount = 0
    /// True when the file holds more rows than were read.
    public var truncated = false
    public func column(_ name: String?) -> Int { name.map { Ordinal.index(columns, $0) } ?? -1 }
}

public struct SourceRule: Equatable, Sendable {
    public var column: String
    public var op: String
    public var value: String
    public init(_ column: String, _ op: String, _ value: String = "") { self.column = column; self.op = op; self.value = value }
    public var json: JSON { .object([("Column", .string(column)), ("Op", .string(op)), ("Value", .string(value))]) }
    public init?(json: JSON?) {
        guard let json, json.pairs != nil else { return nil }
        self.init(json["Column"]?.string ?? "", json["Op"]?.string ?? "", json["Value"]?.string ?? "")
    }
}

public enum SourceShapes {
    public static let aiGym = "AiGym", messages = "Messages", shareGpt = "ShareGPT", alpaca = "Alpaca", promptResponse = "PromptResponse", turnPerRow = "TurnPerRow", threads = "Threads"
    public static let all: [(id: String, title: String, hint: String)] = [
        (aiGym, "AI Gym rows", "entity and messages"),
        (messages, "Messages", "role / content lists"),
        (shareGpt, "ShareGPT", "from / value lists"),
        (alpaca, "Alpaca", "instruction, input, output"),
        (promptResponse, "Prompt + response", "one turn each per row"),
        (turnPerRow, "One row per turn", "grouped by a conversation ID"),
        (threads, "Threads by parent ID", "each reply points at the message it answers"),
    ]
}

/// How one file becomes conversations. Saved beside the dataset so the same import can be repeated.
public struct SourceMapping: Equatable, Sendable {
    public var shape = SourceShapes.promptResponse
    /// Messages and ShareGPT: the column holding the list of turns.
    public var messagesColumn: String?
    /// Row shapes: the prompt, an optional extra input, the reply and an optional per-row system prompt.
    public var userColumn: String?
    public var inputColumn: String?
    public var assistantColumn: String?
    public var systemColumn: String?
    /// One row per turn: which rows belong together, their order, who spoke and what they said.
    public var conversationColumn: String?
    public var orderColumn: String?
    public var speakerColumn: String?
    public var textColumn: String?
    /// Threads: each row's own ID and the ID of the row it replies to.
    public var idColumn: String?
    public var parentColumn: String?
    /// Source speaker or role name to system, user, assistant or skip, in insertion order. Names compare without case.
    public private(set) var roles: [Role] = []
    /// The column that decides the split. Nil gives each conversation its own entity.
    public var entityColumn: String?
    /// Added as the first message of conversations that have no system message.
    public var systemPrompt = ""
    public var joinTurns = true
    public var trimTrailing = true
    public var splitLong = true
    /// Rows that match are left out. For one row per turn, a matching row leaves out its whole conversation.
    public var exclude: SourceRule?
    /// Assistant rows that match stay as context and are not learned from (weight 0).
    public var contextOnly: SourceRule?

    public struct Role: Equatable, Sendable { public let name: String; public var role: String }

    public init() {}

    /// Dictionary<string,string>(OrdinalIgnoreCase): a name already present keeps its first spelling and place.
    public subscript(role name: String) -> String? {
        get { roles.first(where: { Ordinal.sameIgnoringCase($0.name, name) })?.role }
        set {
            if let i = roles.firstIndex(where: { Ordinal.sameIgnoringCase($0.name, name) }) {
                if let newValue { roles[i].role = newValue } else { roles.remove(at: i) }
            } else if let newValue { roles.append(Role(name: name, role: newValue)) }
        }
    }
    public mutating func setRoles(_ pairs: [(String, String)]) { roles = []; for (name, role) in pairs { self[role: name] = role } }

    /// JsonSerializer.Serialize(SourceMapping): record property order.
    public var json: JSON {
        func o(_ s: String?) -> JSON { .optional(s) }
        return .object([
            ("Shape", .string(shape)), ("MessagesColumn", o(messagesColumn)), ("UserColumn", o(userColumn)), ("InputColumn", o(inputColumn)),
            ("AssistantColumn", o(assistantColumn)), ("SystemColumn", o(systemColumn)), ("ConversationColumn", o(conversationColumn)),
            ("OrderColumn", o(orderColumn)), ("SpeakerColumn", o(speakerColumn)), ("TextColumn", o(textColumn)), ("IdColumn", o(idColumn)),
            ("ParentColumn", o(parentColumn)), ("Roles", .object(roles.map { ($0.name, .string($0.role)) })), ("EntityColumn", o(entityColumn)),
            ("SystemPrompt", .string(systemPrompt)), ("JoinTurns", .bool(joinTurns)), ("TrimTrailing", .bool(trimTrailing)), ("SplitLong", .bool(splitLong)),
            ("Exclude", exclude?.json ?? .null), ("ContextOnly", contextOnly?.json ?? .null),
        ])
    }

    public init(json: JSON) {
        func s(_ key: String) -> String? { json[key]?.string }
        shape = s("Shape") ?? SourceShapes.promptResponse
        messagesColumn = s("MessagesColumn"); userColumn = s("UserColumn"); inputColumn = s("InputColumn"); assistantColumn = s("AssistantColumn")
        systemColumn = s("SystemColumn"); conversationColumn = s("ConversationColumn"); orderColumn = s("OrderColumn"); speakerColumn = s("SpeakerColumn")
        textColumn = s("TextColumn"); idColumn = s("IdColumn"); parentColumn = s("ParentColumn"); entityColumn = s("EntityColumn")
        setRoles((json["Roles"]?.pairs ?? []).compactMap { pair in pair.1.string.map { (pair.0, $0) } })
        systemPrompt = s("SystemPrompt") ?? ""
        joinTurns = json["JoinTurns"]?.bool ?? true
        trimTrailing = json["TrimTrailing"]?.bool ?? true
        splitLong = json["SplitLong"]?.bool ?? true
        exclude = SourceRule(json: json["Exclude"])
        contextOnly = SourceRule(json: json["ContextOnly"])
    }
}

public struct SourceConversion: Sendable {
    public let examples: [Example]
    /// Reasons in ordinal order, as SortedDictionary keeps them.
    public let removed: [(reason: String, count: Int)]
    public let conversations: Int
    public var removedJSON: JSON { .object(removed.map { ($0.reason, .int($0.count)) }) }
}

public struct CheckOptions: Equatable, Sendable {
    public var keep: Int
    public var seed: String
    public var maskPersonal: Bool
    public init(keep: Int = DatasetSources.defaultKeep, seed: String = "42", maskPersonal: Bool = false) { self.keep = keep; self.seed = seed; self.maskPersonal = maskPersonal }
    public var json: JSON { .object([("Keep", .int(keep)), ("Seed", .string(seed)), ("MaskPersonal", .bool(maskPersonal))]) }
}

public struct CheckReport: Sendable {
    public let examples: [Example]
    public let converted, duplicates, passed, leaks, emails, phones, entities, heldOutEntities, training, heldOut: Int
    public let bytes: Int64
    public let longestCharacters: Int
    /// With a held-out file of the user's own: its entities in ordinal order, saved as the dataset's held-out list. Nil for the 80/20 split.
    public var ownHeldOut: [String]? = nil
    /// With a held-out file: training conversations removed because their entity is also in the held-out file.
    public var sameEntity = 0
    /// With a held-out file: training conversations left out by the size choice.
    public var sizeLeftOut = 0
}

// MARK: - Engine

public enum DatasetSources {
    public static let maxFileBytes: Int64 = 4096 * 1024 * 1024
    /// Text files larger than this are read from their start only, and no file gives more than `maxRows` rows.
    public static let maxTextBytes = 96 * 1024 * 1024, maxRows = 200_000
    public static let defaultKeep = 10_000, maxIssues = 50, profileRows = 10_000, distinctCap = 1000
    public static let extensions = [".jsonl", ".ndjson", ".json", ".csv", ".tsv", ".parquet"]

    // MARK: reading

    /// The file's size now. A URL's resource values are cached on macOS, so a file that changed would keep its old size.
    static func fileLength(_ url: URL) throws -> Int64 {
        (try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    public static func read(_ url: URL) throws -> SourceTable {
        let fm = FileManager.default
        let name = url.lastPathComponent
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { throw DatasetError("The file is no longer there.") }
        let length = try fileLength(url)
        if length > maxFileBytes { throw DatasetError("\(name) is larger than 4 GiB. Split it into smaller files first.") }
        if length == 0 { throw DatasetError("\(name) is empty.") }
        let ext = url.pathExtension.isEmpty ? "" : "." + url.pathExtension.lowercased()
        if !extensions.contains(ext) { throw DatasetError("\(name) is not a JSONL, JSON, CSV, TSV or Parquet file.") }
        if ext == ".parquet" { return try readParquet(url, length) }
        if ext == ".json" && length > Int64(maxTextBytes) { throw DatasetError("\(name) is a single JSON document larger than 96 MiB. Save it as JSONL, one row per line, so it can be read from the start.") }
        let loaded = try load(url, length: length)
        switch ext {
        case ".jsonl", ".ndjson": return try readLines(url.path, loaded, length)
        case ".json": return try readArray(url.path, loaded, length)
        default: return try readDelimited(url.path, loaded, length, ext == ".tsv" ? UInt16(0x09) : nil, true)
        }
    }

    typealias Loaded = (units: [UInt16], encoding: String, sha: String, cut: Bool)

    /// The file's text and the hash of the whole file. A file over 96 MiB is read from its start up to the last complete line.
    static func load(_ url: URL, length: Int64) throws -> Loaded {
        let sha = try SHA256.hex(file: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let want = Int(min(length, Int64(maxTextBytes)))
        var bytes: [UInt8] = []
        bytes.reserveCapacity(want)
        while bytes.count < want, let chunk = try handle.read(upToCount: want - bytes.count), !chunk.isEmpty { bytes.append(contentsOf: chunk) }
        let cut = length > Int64(maxTextBytes)
        if cut {
            let wide = bytes.count >= 2 && (bytes[0] == 0xFF && bytes[1] == 0xFE || bytes[0] == 0xFE && bytes[1] == 0xFF)
            // In UTF-8 and Latin-1 a line feed is always one byte, so cutting after it never splits a character.
            let end = wide ? bytes.count & ~1 : (bytes.lastIndex(of: 0x0A) ?? -1) + 1
            if end <= 0 { throw DatasetError("\(url.lastPathComponent) has no line breaks in its first 96 MiB.") }
            bytes = Array(bytes[..<end])
        }
        let (text, encoding) = decode(bytes)
        var units = Array(text.utf16)
        if cut, let last = units.lastIndex(of: 0x0A), last > 0 { units = Array(units[...last]) }
        return (units, encoding, sha, cut)
    }

    /// Reads a CSV or TSV again with a chosen delimiter or without a header row.
    public static func readDelimited(_ url: URL, delimiter: Character?, header: Bool) throws -> SourceTable {
        let length = try fileLength(url)
        return try readDelimited(url.path, try load(url, length: length), length, delimiter.flatMap { $0.utf16.count == 1 ? $0.utf16.first : nil }, header)
    }

    /// UTF-8 and UTF-16 by byte order mark, then UTF-8 if every byte is valid, otherwise Latin-1.
    static func decode(_ b: [UInt8]) -> (String, String) {
        if b.count >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF { return (String(decoding: b[3...], as: UTF8.self), "UTF-8") }
        if b.count >= 2 && (b[0] == 0xFF && b[1] == 0xFE || b[0] == 0xFE && b[1] == 0xFF) {
            let little = b[0] == 0xFF
            var units: [UInt16] = []
            units.reserveCapacity(b.count / 2)
            var i = 2
            while i + 1 < b.count { units.append(little ? UInt16(b[i]) | UInt16(b[i + 1]) << 8 : UInt16(b[i]) << 8 | UInt16(b[i + 1])); i += 2 }
            if i < b.count { units.append(0xFFFD) }
            return (String(decoding: units, as: UTF16.self), "UTF-16")
        }
        let text = String(decoding: b, as: UTF8.self)
        if text.utf8.elementsEqual(b) { return (text, "UTF-8") }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: b.map { Unicode.Scalar($0) })
        return (String(scalars), "Latin-1")
    }

    typealias Row = [(String, SourceValue)]

    static func table(_ path: String, _ format: String, _ encoding: String, _ delimiter: String, _ sha: String, _ bytes: Int64,
                      _ objects: [Row], _ issues: [SourceIssue], _ issueCount: Int, _ cutIn: Bool = false) throws -> SourceTable {
        var objects = objects, cut = cutIn
        if objects.count > maxRows { objects.removeSubrange(maxRows...); cut = true }
        var columns: [String] = [], seen: [OKey: Int] = [:]
        for row in objects { for (key, _) in row where seen[OKey(key)] == nil { seen[OKey(key)] = columns.count; columns.append(key) } }
        let file = (path as NSString).lastPathComponent
        if columns.count > 500 { throw DatasetError("\(file) has more than 500 columns.") }
        let rows: [[SourceValue]] = objects.map { row in
            var cells = [SourceValue](repeating: .undefined, count: columns.count)
            for (key, value) in row { cells[seen[OKey(key)]!] = value }
            return cells
        }
        if rows.isEmpty { throw DatasetError(issueCount > 0 ? "No row of \(file) could be read. \(issues[0].message)" : "\(file) holds no rows.") }
        return SourceTable(path: path, label: nil, format: format, encoding: encoding, delimiter: delimiter, sha256: sha, bytes: bytes, columns: columns, rows: rows,
                           issues: issues, issueCount: issueCount, truncated: cut)
    }

    /// A JSON object as a row: a repeated name keeps its first place and its last value.
    static func object(_ value: SourceValue) -> Row? {
        guard case let .object(pairs, _) = value else { return nil }
        var row: Row = [], at: [OKey: Int] = [:]
        for (key, item) in pairs {
            if let i = at[OKey(key)] { row[i].1 = item } else { at[OKey(key)] = row.count; row.append((key, item)) }
        }
        return row
    }

    static func readLines(_ path: String, _ loaded: Loaded, _ bytes: Int64) throws -> SourceTable {
        var objects: [Row] = [], issues: [SourceIssue] = [], issueCount = 0, number = 0
        for slice in loaded.units.split(separator: 0x0A, omittingEmptySubsequences: false) {
            number += 1
            if objects.count > maxRows { break }
            let line = String(decoding: slice, as: UTF16.self)
            if Store.isBlank(line) { continue }
            var problem: String?
            if let value = try? SourceJSON.parse(line) {
                if let row = object(value) { objects.append(row) } else { problem = "Not a JSON object." }
            } else { problem = "Not valid JSON." }
            if let problem { if issueCount < maxIssues { issues.append(SourceIssue(line: number, message: problem)) }; issueCount += 1 }
        }
        return try table(path, "JSONL", loaded.encoding, "", loaded.sha, bytes, objects, issues, issueCount, loaded.cut)
    }

    static func readArray(_ path: String, _ loaded: Loaded, _ bytes: Int64) throws -> SourceTable {
        let file = (path as NSString).lastPathComponent
        var root: SourceValue
        do { root = try SourceJSON.parse(String(decoding: loaded.units, as: UTF16.self)) }
        catch { throw DatasetError("\(file) is not valid JSON. \(error)") }
        // A top-level object that wraps the rows in one list, such as {"data":[...]}, is unwrapped.
        if case let .object(pairs, _) = root {
            let lists = pairs.filter { $0.1.isArray }
            if lists.count != 1 { throw DatasetError("\(file) needs to be a list of rows, or an object holding one list of rows.") }
            root = lists[0].1
        }
        guard let items = root.items else { throw DatasetError("\(file) needs to be a list of rows.") }
        var objects: [Row] = [], issues: [SourceIssue] = [], issueCount = 0, number = 0
        for item in items {
            number += 1
            if let row = object(item) { objects.append(row) }
            else { if issueCount < maxIssues { issues.append(SourceIssue(line: number, message: "Item is not a JSON object.")) }; issueCount += 1 }
        }
        return try table(path, "JSON", loaded.encoding, "", loaded.sha, bytes, objects, issues, issueCount)
    }

    static func sniff(_ units: [UInt16]) -> UInt16 {
        // The delimiter that splits the first lines into the same number of fields, more than one, wins.
        let sample = units.count > 65536 ? Array(units[..<65536]) : units
        var best: UInt16 = 0x2C, bestScore = 0
        for candidate: UInt16 in [0x2C, 0x09, 0x3B, 0x7C] {
            var counts: [Int] = []
            records(sample, candidate) { fields, _ in counts.append(fields.count); return counts.count < 20 }
            if counts.isEmpty || counts[0] < 2 { continue }
            let score = counts.filter { $0 == counts[0] }.count * counts[0]
            if score > bestScore { best = candidate; bestScore = score }
        }
        return best
    }

    /// RFC 4180 records: quoted fields may hold the delimiter, doubled quotes and line breaks. `body` returns false to stop.
    static func records(_ t: [UInt16], _ delimiter: UInt16, _ body: (_ fields: [String], _ line: Int) -> Bool) {
        var fields: [String] = [], field: [UInt16] = [], quoted = false, any = false, line = 1, start = 1, i = 0
        let n = t.count
        func text(_ f: [UInt16]) -> String { String(decoding: f, as: UTF16.self) }
        while i < n {
            let c = t[i]
            if quoted {
                if c == 0x22 { if i + 1 < n && t[i + 1] == 0x22 { field.append(0x22); i += 1 } else { quoted = false } }
                else { if c == 0x0A { line += 1 }; field.append(c) }
                i += 1
                continue
            }
            if c == 0x22 && field.isEmpty { quoted = true; any = true }
            else if c == delimiter { fields.append(text(field)); field.removeAll(keepingCapacity: true); any = true }
            else if c == 0x0A || c == 0x0D {
                if c == 0x0D && i + 1 < n && t[i + 1] == 0x0A { i += 1 }
                if any || !field.isEmpty {
                    fields.append(text(field))
                    if !body(fields, start) { return }
                    fields = []
                }
                field.removeAll(keepingCapacity: true); any = false; line += 1; start = line
            } else { field.append(c); any = true }
            i += 1
        }
        if any || !field.isEmpty { fields.append(text(field)); _ = body(fields, start) }
    }

    static func readDelimited(_ path: String, _ loaded: Loaded, _ bytes: Int64, _ chosen: UInt16?, _ header: Bool) throws -> SourceTable {
        let delimiter = chosen ?? sniff(loaded.units)
        var names: [String]?, objects: [Row] = [], issues: [SourceIssue] = [], issueCount = 0
        records(loaded.units, delimiter) { fields, line in
            if objects.count > maxRows { return false }
            if names == nil {
                var list = header ? fields.enumerated().map { Store.isBlank($1) ? "column\($0 + 1)" : Store.trim($1) } : fields.indices.map { "column\($0 + 1)" }
                // Two columns with one name would silently lose data.
                for i in list.indices { var n = 2; while Ordinal.index(list, list[i]) != i { list[i] = list[i] + " (\(n))"; n += 1 } }
                names = list
                if header { return true }
            }
            let list = names!
            if fields.count > list.count {
                if issueCount < maxIssues { issues.append(SourceIssue(line: line, message: "Has \(fields.count) fields but the header has \(list.count).")) }
                issueCount += 1
                return true
            }
            objects.append(fields.enumerated().map { (list[$0], .string($1)) })
            return true
        }
        let label = switch delimiter { case 0x2C: "Comma"; case 0x09: "Tab"; case 0x3B: "Semicolon"; case 0x7C: "Pipe"; default: String(decoding: [delimiter], as: UTF16.self) }
        // A file cut at a line break may end inside a quoted field, so its last record is not trusted.
        if loaded.cut && objects.count > 1 { objects.removeLast() }
        var table = try table(path, delimiter == 0x09 ? "TSV" : "CSV", loaded.encoding, label, loaded.sha, bytes, objects, issues, issueCount, loaded.cut)
        // Rows shorter than the header keep their missing cells undefined; make sure every header column exists.
        if let names, table.columns.count < names.count {
            let old = table.columns
            table.rows = table.rows.map { r in
                var cells = [SourceValue](repeating: .undefined, count: names.count)
                for i in old.indices { cells[Ordinal.index(names, old[i])] = r[i] }
                return cells
            }
            table.columns = names
        }
        return table
    }

    /// The same table under a display name and with a note of where it was downloaded from.
    public static func named(_ table: SourceTable, label: String, origin: String) -> SourceTable {
        var copy = table
        copy.label = label
        copy.origin = origin
        return copy
    }

    // MARK: cells and columns

    /// A cell as text: strings as they are, numbers and booleans as written, lists and objects as JSON.
    public static func text(_ value: SourceValue) -> String { value.text }

    /// double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture).
    public static func parseDouble(_ text: String) -> Double? {
        var u = Array(text.utf16)
        func white(_ c: UInt16) -> Bool { c == 0x20 || (c >= 0x09 && c <= 0x0D) }
        while let f = u.first, white(f) { u.removeFirst() }
        while let l = u.last, white(l) || l == 0 { u.removeLast() }
        if u.isEmpty { return nil }
        var sign = 1.0, i = 0
        if u[0] == 0x2B { i = 1 } else if u[0] == 0x2D { sign = -1; i = 1 }
        let rest = String(decoding: u[i...], as: UTF16.self)
        switch rest.lowercased() {
        case "infinity", "∞": return sign * .infinity
        case "nan": return .nan
        default: break
        }
        var j = i, digits = 0
        while j < u.count, JSONDigit.is(u[j]) { j += 1; digits += 1 }
        if j < u.count, u[j] == 0x2E { j += 1; while j < u.count, JSONDigit.is(u[j]) { j += 1; digits += 1 } }
        if digits == 0 { return nil }
        if j < u.count, u[j] == 0x65 || u[j] == 0x45 {
            j += 1
            if j < u.count, u[j] == 0x2B || u[j] == 0x2D { j += 1 }
            var e = 0
            while j < u.count, JSONDigit.is(u[j]) { j += 1; e += 1 }
            if e == 0 { return nil }
        }
        if j != u.count { return nil }
        var number = String(decoding: u[i..<j], as: UTF16.self)
        if number.hasPrefix(".") { number = "0" + number }
        if number.hasSuffix(".") { number += "0" }
        number = number.replacingOccurrences(of: ".e", with: ".0e").replacingOccurrences(of: ".E", with: ".0E")
        guard let value = Double(number) else { return nil }
        return sign * value
    }

    enum JSONDigit { static func `is`(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 } }

    public static func profile(_ table: SourceTable) -> [SourceColumn] {
        let take = min(table.rows.count, profileRows)
        return table.columns.indices.map { c in
            var distinct = Set<OKey>(), lengths: [Int] = [], kinds: [String] = [], empty = 0, capped = false
            for r in 0..<take {
                let cell = table.rows[r][c], text = cell.text
                if Store.isBlank(text) { empty += 1; continue }
                let kind: String
                switch cell {
                case .array: kind = "list"
                case .object: kind = "object"
                case .number: kind = "number"
                case .bool: kind = "yes/no"
                default: kind = parseDouble(text) != nil ? "number" : "text"
                }
                if !kinds.contains(kind) { kinds.append(kind) }
                lengths.append(text.utf16.count)
                if distinct.count < distinctCap { distinct.insert(OKey(text)) } else if !distinct.contains(OKey(text)) { capped = true }
            }
            lengths.sort()
            let kind = kinds.isEmpty ? "empty" : kinds.count == 1 ? kinds[0] : kinds.contains("text") ? "text" : "mixed"
            return SourceColumn(name: table.columns[c], kind: kind, distinct: distinct.count, distinctCapped: capped, empty: empty,
                                medianLength: lengths.isEmpty ? 0 : lengths[lengths.count / 2])
        }
    }

    // MARK: detection

    static let knownRoles: [(String, String)] = [
        ("system", "system"), ("user", "user"), ("human", "user"), ("customer", "user"), ("client", "user"), ("prompter", "user"), ("question", "user"),
        ("assistant", "assistant"), ("gpt", "assistant"), ("bot", "assistant"), ("model", "assistant"), ("agent", "assistant"), ("support", "assistant"),
        ("answer", "assistant"), ("chatgpt", "assistant"), ("bard", "assistant"),
    ]
    static func knownRole(_ name: String) -> String? { knownRoles.first(where: { Ordinal.sameIgnoringCase($0.0, name) })?.1 }

    static func find(_ columns: [SourceColumn], _ names: String...) -> String? {
        for n in names { if let c = columns.first(where: { Ordinal.sameIgnoringCase($0.name, n) }) { return c.name } }
        return nil
    }

    static func isTurnList(_ table: SourceTable, _ column: String, _ role: String, _ content: String) -> Bool {
        let index = table.column(column)
        var seen = 0
        for row in table.rows.prefix(200) {
            let cell = row[index]
            if cell.isMissing { continue }
            guard let items = cell.items else { return false }
            for item in items where !item.isObject || item.property(role) == nil || item.property(content) == nil { return false }
            seen += 1
        }
        return seen > 0
    }

    static func rolesIn<S: Sequence>(_ names: S) -> [(String, String)] where S.Element == String {
        var picked: [String] = []
        for name in names where !Store.isBlank(name) {
            if picked.contains(where: { Ordinal.sameIgnoringCase($0, name) }) { continue }
            picked.append(name)
            if picked.count == 12 { break }
        }
        return picked.map { ($0, knownRole(Store.trim($0)) ?? "skip") }
    }

    static func turnRoles(_ table: SourceTable, _ column: String, _ key: String) -> [String] {
        let index = table.column(column)
        var out: [String] = []
        for row in table.rows.prefix(2000) {
            guard let items = row[index].items else { continue }
            for item in items where item.isObject { if let role = item.property(key) { out.append(role.text) } }
        }
        return out
    }

    static func matches(_ pattern: String, _ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    /// The best guess at how this file maps to conversations, and a sentence saying why.
    public static func detect(_ table: SourceTable, _ columns: [SourceColumn]) -> (mapping: SourceMapping, why: String, confident: Bool) {
        let sample = min(table.rows.count, profileRows)
        // An entity is worth suggesting only when values repeat, so that the split has groups to work with.
        func group(_ skip: [String]) -> String? {
            let words = ["intent", "category", "topic", "product", "label", "type", "source", "task"]
            let candidates = columns.filter { c in
                !skip.contains(where: { Ordinal.same($0, c.name) }) && (c.kind == "text" || c.kind == "number") && c.distinct >= 2 && c.distinct <= 200
                    && c.distinct < sample && !c.distinctCapped && c.empty == 0 && c.medianLength <= 60
            }
            func rank(_ c: SourceColumn) -> Int { words.firstIndex(where: { Ordinal.contains(c.name, ignoringCase: $0) }) ?? 99 }
            return stableSorted(candidates) { a, b in rank(a) != rank(b) ? rank(a) < rank(b) : a.distinct > b.distinct }.first?.name
        }
        func make(_ build: (inout SourceMapping) -> Void) -> SourceMapping { var m = SourceMapping(); build(&m); return m }

        if let messages = find(columns, "messages"), isTurnList(table, messages, "role", "content") {
            let roles = rolesIn(turnRoles(table, messages, "role"))
            if let entity = find(columns, "entity") {
                return (make { $0.shape = SourceShapes.aiGym; $0.messagesColumn = messages; $0.entityColumn = entity; $0.setRoles(roles) },
                        "Rows already have an entity and a list of role / content messages.", true)
            }
            return (make { $0.shape = SourceShapes.messages; $0.messagesColumn = messages; $0.entityColumn = group([messages]); $0.setRoles(roles) },
                    "The messages column holds lists of role / content turns.", true)
        }
        for name in ["conversations", "conversation", "messages", "dialog", "dialogue"] {
            if let list = find(columns, name), isTurnList(table, list, "from", "value") {
                return (make { $0.shape = SourceShapes.shareGpt; $0.messagesColumn = list; $0.entityColumn = group([list]); $0.setRoles(rolesIn(turnRoles(table, list, "from"))) },
                        "The \(list) column holds lists of from / value turns.", true)
            }
        }

        let text = find(columns, "text", "content", "message", "body", "utterance", "tweet")
        var speaker = find(columns, "speaker", "role", "sender", "author", "from", "author_type", "sender_type")
        let parent = columns.first { matches(#"^(parent(_?id)?|in_response_to.*id|in_reply_to.*id|reply_to.*id|parent_message_id)$"#, $0.name) }
        let own = find(columns, "message_id", "tweet_id", "id", "post_id", "comment_id")
        // "inbound" is how support exports mark who wrote a message: true is the customer.
        if speaker == nil { speaker = find(columns, "inbound") }
        if let text, let speaker, let parent, let own, !Ordinal.same(own, parent.name) {
            let index = table.column(speaker)
            var roles = rolesIn(table.rows.prefix(profileRows).lazy.map { $0[index].text })
            if Ordinal.sameIgnoringCase(speaker, "inbound") { roles = [("True", "user"), ("False", "assistant")] }
            return (make {
                $0.shape = SourceShapes.threads; $0.idColumn = own; $0.parentColumn = parent.name; $0.speakerColumn = speaker; $0.textColumn = text
                $0.setRoles(roles); $0.entityColumn = group([own, parent.name, speaker, text])
            }, "Each row has its own \(own) and a \(parent.name) naming the message it answers, so replies form threads.", true)
        }
        let conversation = columns.first { c in
            matches(#"(conversation|ticket|thread|chat|session|dialog|case).*(id|key|number|no)$|^(conversation|ticket|thread|chat|session|dialogue?)$"#, c.name)
                && (c.distinctCapped || c.distinct < sample)
        }
        if let text, let speaker, let conversation, let spoken = columns.first(where: { Ordinal.same($0.name, speaker) }), spoken.distinct >= 2 && spoken.distinct <= 12 {
            let order = find(columns, "sent_at", "created_at", "timestamp", "time", "date", "datetime", "turn", "turn_index", "position", "sequence", "order", "index", "message_index")
            let index = table.column(speaker)
            return (make {
                $0.shape = SourceShapes.turnPerRow; $0.conversationColumn = conversation.name; $0.orderColumn = order; $0.speakerColumn = speaker; $0.textColumn = text
                $0.entityColumn = group([conversation.name, speaker, text, order ?? ""])
                $0.setRoles(rolesIn(table.rows.prefix(profileRows).lazy.map { $0[index].text }))
            }, "\(conversation.name) repeats and \(speaker) says who is talking, so each row looks like one turn of a conversation.", true)
        }

        if let instruction = find(columns, "instruction"), let output = find(columns, "output", "response") {
            return (make {
                $0.shape = SourceShapes.alpaca; $0.userColumn = instruction; $0.inputColumn = find(columns, "input", "context"); $0.assistantColumn = output
                $0.systemColumn = find(columns, "system"); $0.entityColumn = group([instruction, output])
            }, "\(instruction) and \(output) columns: an instruction dataset.", true)
        }
        var user = find(columns, "prompt", "question", "query", "input", "user", "human", "request", "instruction", "source")
        var assistant = find(columns, "response", "answer", "completion", "output", "assistant", "reply", "target", "gpt")
        // Names such as client_question and agent_answer: a text column whose name contains a prompt word, and one with a reply word.
        // A "refined" or "summary" column is a derived copy, so the plain one is preferred.
        func containing(_ words: [String]) -> String? {
            let found = columns.filter { c in c.kind == "text" && words.contains(where: { Ordinal.contains(c.name, ignoringCase: $0) }) }
            func derived(_ c: SourceColumn) -> Int { matches("refined|summary|rewritten|cleaned", c.name) ? 1 : 0 }
            return stableSorted(found) { a, b in derived(a) != derived(b) ? derived(a) < derived(b) : a.name.utf16.count < b.name.utf16.count }.first?.name
        }
        var system = find(columns, "system", "system_prompt")
        if user == nil || assistant == nil {
            // "instruction" beside a question-like column is usually the system prompt, not what the person asked.
            let asked = containing(["question", "prompt", "query", "request", "customer", "client", "user", "human"])
            if let current = user, ["instruction", "Instruction", "input", "source"].contains(where: { Ordinal.same($0, current) }), let asked, !Ordinal.same(asked, current), system == nil {
                system = current; user = asked
            }
            if user == nil { user = asked }
            if assistant == nil { assistant = containing(["answer", "response", "reply", "completion", "agent", "assistant"]) }
        }
        if let user, let assistant, !Ordinal.same(user, assistant) {
            let named = system.map { !Ordinal.same($0, "system") && !Ordinal.same($0, "system_prompt") } ?? false
            return (make { $0.shape = SourceShapes.promptResponse; $0.userColumn = user; $0.assistantColumn = assistant; $0.systemColumn = system; $0.entityColumn = group([user, assistant]) },
                    "\(user) looks like the prompt and \(assistant) like the reply" + (named ? ", with \(system!) as the system prompt." : "."), true)
        }

        // Nothing recognised: offer the two longest text columns so the form starts filled in.
        let longest = stableSorted(columns.filter { $0.kind == "text" }) { $0.medianLength > $1.medianLength }.prefix(2).map(\.name)
        let first = table.columns.first { c in longest.contains { Ordinal.same($0, c) } }
        let second = table.columns.last { c in longest.contains { Ordinal.same($0, c) } }
        return (make {
            $0.shape = SourceShapes.promptResponse; $0.userColumn = first
            $0.assistantColumn = second.flatMap { s in first.map { Ordinal.same($0, s) } ?? false ? nil : s }
            $0.entityColumn = group(Array(longest))
        }, "The columns were not recognised. Choose which column is the prompt and which is the reply.", false)
    }

    // MARK: conversion

    static func matches(_ rule: SourceRule?, _ table: SourceTable, _ row: [SourceValue]) -> Bool {
        guard let rule else { return false }
        let index = table.column(rule.column)
        if index < 0 { return false }
        let cell = Store.trim(row[index].text), value = Store.trim(rule.value)
        let a = parseDouble(cell), b = parseDouble(value)
        let numeric = a != nil && b != nil
        switch rule.op {
        case "empty": return cell.utf16.isEmpty
        case "not empty": return !cell.utf16.isEmpty
        case "=": return numeric ? a! == b! : Ordinal.sameIgnoringCase(cell, value)
        case "!=": return numeric ? a! != b! : !Ordinal.sameIgnoringCase(cell, value)
        case "<=": return numeric && a! <= b!
        case ">=": return numeric && a! >= b!
        default: return false
        }
    }

    /// double.CompareTo: NaN sorts first and equals itself.
    static func compare(_ x: Double, _ y: Double) -> Int {
        if x < y { return -1 }
        if x > y { return 1 }
        if x == y { return 0 }
        return x.isNaN ? (y.isNaN ? 0 : -1) : 1
    }

    /// Turn order: as numbers when both are numbers, as times when both are times, otherwise ordinal text.
    static func order(_ a: String, _ b: String) -> Int {
        if let x = parseDouble(a), let y = parseDouble(b) { return compare(x, y) }
        if let s = parseTime(a), let t = parseTime(b) { return compare(s, t) }
        if a.utf16.elementsEqual(b.utf16) { return 0 }
        return Ordinal.less(a, b) ? -1 : 1
    }

    /// DateTimeOffset.TryParse(InvariantCulture, AssumeUniversal) for the usual forms: ISO 8601 dates and times with
    /// T or a space, optional fractions and a Z or ±hh:mm offset, and the invariant M/d/yyyy [h:mm[:ss] [AM|PM]].
    /// Returns seconds since 1970 UTC.
    public static func parseTime(_ text: String) -> Double? {
        let s = Store.trim(text)
        let iso = #"^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})(?:[T ](\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d{1,7}))?)?)?[ ]?(Z|[+-]\d{1,2}(?::?\d{2})?)?$"#
        let us = #"^(\d{1,2})/(\d{1,2})/(\d{4})(?: (\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d{1,7}))?)?(?: ?([AaPp][Mm]))?)?[ ]?(Z|[+-]\d{1,2}(?::?\d{2})?)?$"#
        func groups(_ pattern: String) -> [String?]? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: s.utf16.count)) else { return nil }
            return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } }
        }
        var year = 0, month = 0, day = 0, hour = 0, minute = 0, second = 0, fraction = 0.0, zone: String?, meridiem: String?
        func int(_ x: String?) -> Int { x.flatMap { Int($0) } ?? 0 }
        if let g = groups(iso) {
            year = int(g[1]); month = int(g[2]); day = int(g[3]); hour = int(g[4]); minute = int(g[5]); second = int(g[6])
            fraction = g[7].flatMap { Double("0." + $0) } ?? 0; zone = g[8]
        } else if let g = groups(us) {
            month = int(g[1]); day = int(g[2]); year = int(g[3]); hour = int(g[4]); minute = int(g[5]); second = int(g[6])
            fraction = g[7].flatMap { Double("0." + $0) } ?? 0; meridiem = g[8]?.uppercased(); zone = g[9]
        } else { return nil }
        if let meridiem {
            guard hour >= 1 && hour <= 12 else { return nil }
            hour = hour % 12 + (meridiem == "PM" ? 12 : 0)
        }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard year >= 1, month >= 1, month <= 12, day >= 1, day <= days[month - 1], hour < 24, minute < 60, second < 60 else { return nil }
        var offset = 0
        if let zone, zone != "Z" {
            let negative = zone.hasPrefix("-")
            let digits = zone.dropFirst().replacingOccurrences(of: ":", with: "")
            let h = Int(digits.count > 2 ? String(digits.prefix(digits.count - 2)) : digits) ?? 0
            let m = digits.count > 2 ? Int(digits.suffix(2)) ?? 0 : 0
            guard h <= 14, m < 60 else { return nil }
            offset = (h * 60 + m) * 60 * (negative ? -1 : 1)
        }
        // Days from civil (Howard Hinnant).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let epochDays = era * 146097 + doe - 719468
        return Double(epochDays * 86400 + hour * 3600 + minute * 60 + second - offset) + fraction
    }

    struct Draft { var entity: String; var messages: [Message]; var problem: String? }

    public static func convert(_ table: SourceTable, _ map: SourceMapping) throws -> SourceConversion {
        var removed: [OKey: (String, Int)] = [:], examples: [Example] = [], conversations = 0
        func remove(_ reason: String) { removed[OKey(reason), default: (reason, 0)].1 += 1 }
        func role(_ name: String) -> String? { let key = Store.trim(name); return map[role: key] ?? knownRole(key) }
        let entityColumn = table.column(map.entityColumn)
        func cell(_ row: [SourceValue], _ column: String?) -> String { let i = table.column(column); return i >= 0 ? row[i].text : "" }
        func isRole(_ r: String) -> Bool { r == "system" || r == "user" || r == "assistant" }

        var drafts: [Draft] = []
        if map.shape == SourceShapes.threads {
            let id = table.column(map.idColumn), up = table.column(map.parentColumn), speaker = table.column(map.speakerColumn), text = table.column(map.textColumn)
            if id < 0 || up < 0 || speaker < 0 || text < 0 { throw DatasetError("Choose the message ID, parent ID, speaker and text columns.") }
            var byId: [OKey: Int] = [:], answered = Set<OKey>()
            for i in table.rows.indices {
                let key = Store.trim(table.rows[i][id].text)
                if !key.isEmpty && byId[OKey(key)] == nil { byId[OKey(key)] = i }
                let above = Store.trim(table.rows[i][up].text)
                if !above.isEmpty { answered.insert(OKey(above)) }
            }
            // One conversation per message that nothing replies to: the path from the first message down to it.
            for leaf in table.rows.indices {
                let key = Store.trim(table.rows[leaf][id].text)
                if key.isEmpty || answered.contains(OKey(key)) || byId[OKey(key)] != leaf { continue }
                var path: [Int] = [], seen = Set<Int>(), at = leaf
                while path.count < 512 && seen.insert(at).inserted {
                    path.append(at)
                    let above = Store.trim(table.rows[at][up].text)
                    guard !above.isEmpty, let next = byId[OKey(above)] else { break }
                    at = next
                }
                path.reverse()
                if path.contains(where: { matches(map.exclude, table, table.rows[$0]) }) { drafts.append(Draft(entity: "", messages: [], problem: "Left out by your filter")); continue }
                var messages: [Message] = [], problem: String?
                for i in path {
                    let row = table.rows[i], r = role(row[speaker].text) ?? ""
                    if r == "skip" { continue }
                    if !isRole(r) { problem = "Speaker has no role"; break }
                    messages.append(Message(role: r, content: row[text].text, weight: r == "assistant" && matches(map.contextOnly, table, row) ? 0 : nil))
                }
                drafts.append(Draft(entity: entityColumn >= 0 ? table.rows[path[0]][entityColumn].text : Store.trim(table.rows[path[0]][id].text), messages: messages, problem: problem))
            }
        } else if map.shape == SourceShapes.turnPerRow {
            let key = table.column(map.conversationColumn), speaker = table.column(map.speakerColumn), text = table.column(map.textColumn), order = table.column(map.orderColumn)
            if key < 0 || speaker < 0 || text < 0 { throw DatasetError("Choose the conversation ID, speaker and text columns.") }
            var groups: [OKey: [Int]] = [:], keys: [String] = []
            for i in table.rows.indices {
                let id = table.rows[i][key].text
                if groups[OKey(id)] == nil { groups[OKey(id)] = []; keys.append(id) }
                groups[OKey(id)]!.append(i)
            }
            for id in keys {
                var rows = groups[OKey(id)]!
                if Store.isBlank(id) { drafts.append(Draft(entity: "", messages: [], problem: "No conversation ID")); continue }
                if rows.contains(where: { matches(map.exclude, table, table.rows[$0]) }) { drafts.append(Draft(entity: "", messages: [], problem: "Left out by your filter")); continue }
                if order >= 0 {
                    rows = rows.sorted { a, b in
                        let c = Self.order(table.rows[a][order].text, table.rows[b][order].text)
                        return c != 0 ? c < 0 : a < b
                    }
                }
                var messages: [Message] = [], problem: String?
                for i in rows {
                    let row = table.rows[i], r = role(row[speaker].text) ?? ""
                    if r == "skip" { continue }
                    if !isRole(r) { problem = "Speaker has no role"; break }
                    messages.append(Message(role: r, content: row[text].text, weight: r == "assistant" && matches(map.contextOnly, table, row) ? 0 : nil))
                }
                drafts.append(Draft(entity: entityColumn >= 0 ? table.rows[rows[0]][entityColumn].text : id, messages: messages, problem: problem))
            }
        } else {
            for i in table.rows.indices {
                let row = table.rows[i]
                if matches(map.exclude, table, row) { drafts.append(Draft(entity: "", messages: [], problem: "Left out by your filter")); continue }
                let entity = entityColumn >= 0 ? row[entityColumn].text : table.file + " · row \(i + 1)"
                var messages: [Message] = [], problem: String?
                if map.shape == SourceShapes.aiGym || map.shape == SourceShapes.messages || map.shape == SourceShapes.shareGpt {
                    let share = map.shape == SourceShapes.shareGpt, column = table.column(map.messagesColumn)
                    if column < 0 { throw DatasetError("Choose the column that holds the messages.") }
                    if let items = row[column].items {
                        for item in items {
                            guard item.isObject, let who = item.property(share ? "from" : "role"), let said = item.property(share ? "value" : "content") else { problem = "Not a list of messages"; break }
                            let r = role(who.text) ?? ""
                            if r == "skip" { continue }
                            if !isRole(r) { problem = "Speaker has no role"; break }
                            var weight: Int?
                            // JsonElement.TryGetInt32: an integer literal that fits in 32 bits; 1.0 and 1e0 do not.
                            if r == "assistant", case let .number(raw)? = item.property("weight"), let n = Int32(raw), n == 0 || n == 1 { weight = Int(n) }
                            messages.append(Message(role: r, content: said.text, weight: weight))
                        }
                    } else { problem = "Not a list of messages" }
                } else {
                    if table.column(map.userColumn) < 0 || table.column(map.assistantColumn) < 0 { throw DatasetError("Choose the prompt and reply columns.") }
                    let system = cell(row, map.systemColumn), prompt = cell(row, map.userColumn), input = cell(row, map.inputColumn)
                    if !Store.isBlank(system) { messages.append(Message(role: "system", content: system)) }
                    messages.append(Message(role: "user", content: Store.isBlank(input) ? prompt : Store.isBlank(prompt) ? input : prompt + "\n\n" + input))
                    messages.append(Message(role: "assistant", content: cell(row, map.assistantColumn)))
                }
                drafts.append(Draft(entity: entity, messages: messages, problem: problem))
            }
        }

        for draft in drafts {
            conversations += 1
            if let problem = draft.problem { remove(problem); continue }
            var messages = draft.messages
            if !Store.isBlank(map.systemPrompt) && (messages.isEmpty || messages[0].role != "system") {
                messages.insert(Message(role: "system", content: Store.trim(map.systemPrompt)), at: 0)
            }
            if map.joinTurns {
                var i = messages.count - 1
                while i > 0 {
                    let a = messages[i - 1], b = messages[i]
                    if b.role == a.role && !Store.isBlank(b.content) && !Store.isBlank(a.content) {
                        // A joined reply is context only when every part of it was.
                        let weight = b.weight == 0 && a.weight == 0 ? 0 : a.weight == 0 ? b.weight : a.weight
                        messages[i - 1] = Message(role: b.role, content: a.content + "\n" + b.content, weight: weight)
                        messages.remove(at: i)
                    }
                    i -= 1
                }
            }
            if map.trimTrailing { while let last = messages.last, last.role != "assistant" { messages.removeLast() } }
            if Store.isBlank(draft.entity) { remove("No entity"); continue }
            if draft.entity.utf16.count > 500 { remove("Entity is over 500 characters"); continue }
            for part in parts(messages, map.splitLong) {
                let problem: String? =
                    !part.contains(where: { $0.role == "assistant" }) ? "No assistant reply"
                    : part.last!.role != "assistant" ? "Last message is not from the assistant"
                    : !part.contains(where: { $0.role == "user" }) ? "No user message"
                    : part.contains(where: { Store.isBlank($0.content) }) ? "A message is blank"
                    : part.contains(where: { $0.content.utf16.count > 32000 }) ? "A message is over 32,000 characters"
                    : part.count > 64 ? "More than 64 messages"
                    : !part.contains(where: { $0.role == "assistant" && $0.weight != 0 }) ? "No reply to learn from"
                    : nil
                if let problem { remove(problem) } else { examples.append(Example(entity: draft.entity, messages: part)) }
            }
        }
        let sorted = removed.values.sorted { Ordinal.less($0.0, $1.0) }.map { (reason: $0.0, count: $0.1) }
        return SourceConversion(examples: examples, removed: sorted, conversations: conversations)
    }

    /// A conversation of up to 64 messages is one part. A longer one is cut after assistant replies, repeating its system message.
    static func parts(_ messages: [Message], _ split: Bool) -> [[Message]] {
        if messages.count <= 64 || !split { return [messages] }
        let system = messages[0].role == "system" ? messages[0] : nil
        var start = system == nil ? 0 : 1, out: [[Message]] = []
        let room = system == nil ? 64 : 63
        while start < messages.count {
            let end = min(messages.count, start + room)
            var cut = end
            if end < messages.count {
                cut = ((start..<end).last(where: { messages[$0].role == "assistant" }) ?? -1) + 1
                if cut <= start { cut = end }
            }
            var part = Array(messages[start..<cut])
            if let system { part.insert(system, at: 0) }
            out.append(part)
            start = cut
        }
        return out
    }

    // MARK: check

    static let email = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}"#)
    static let phone = try! NSRegularExpression(pattern: #"(?<![\w.+-])\+?\(?\d(?:[\s().-]{0,2}\d){9,14}(?![\w-])"#)

    static func count(_ regex: NSRegularExpression, _ text: String) -> Int {
        regex.numberOfMatches(in: text, range: NSRange(location: 0, length: text.utf16.count))
    }
    static func replace(_ regex: NSRegularExpression, _ text: String, _ with: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: text.utf16.count), withTemplate: NSRegularExpression.escapedTemplate(for: with))
    }

    static func hash(_ text: String) -> String { SHA256.hex(text) }

    /// The text of a conversation without case, spacing or punctuation, for spotting copies across the split.
    /// char.IsLetterOrDigit and char.ToLowerInvariant work on UTF-16 code units, so surrogates count as gaps.
    static func normal(_ example: Example) -> [UInt16] {
        var out: [UInt16] = [], gap = false
        for message in example.messages {
            for unit in message.content.utf16 {
                if let lower = letterOrDigit(unit) {
                    if gap && !out.isEmpty { out.append(0x20) }
                    out.append(lower)
                    gap = false
                } else { gap = true }
            }
            out.append(0x0A)
            gap = false
        }
        return out
    }

    /// The lower-cased code unit when it is a letter or decimal digit, otherwise nil.
    static func letterOrDigit(_ unit: UInt16) -> UInt16? {
        if unit < 0x80 {
            if unit >= 0x41 && unit <= 0x5A { return unit + 0x20 }
            return (unit >= 0x61 && unit <= 0x7A) || (unit >= 0x30 && unit <= 0x39) ? unit : nil
        }
        guard let scalar = Unicode.Scalar(unit) else { return nil }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber: break
        default: return nil
        }
        // .NET's invariant casing leaves U+0130 as it is; otherwise the simple (one-to-one) lower-case mapping.
        if unit == 0x130 { return unit }
        let mapped = scalar.properties.lowercaseMapping.unicodeScalars
        guard mapped.count == 1, let first = mapped.first, first.value <= 0xFFFF else { return unit }
        return UInt16(first.value)
    }

    static func heldOutEntities(_ examples: [Example]) -> Set<OKey> {
        var seen = Set<OKey>(), entities: [String] = []
        for x in examples where seen.insert(OKey(x.entity)).inserted { entities.append(x.entity) }
        let take = max(1, Int((Double(entities.count) * 0.2).rounded(.up)))
        let ordered = entities.map { (hash($0), $0) }.sorted { $0.0 < $1.0 }
        return Set(ordered.prefix(take).map { OKey($0.1) })
    }

    /// Removes exact duplicates, optionally masks emails and phone numbers, keeps at most `options.keep`
    /// conversations spread evenly across entities, then removes held-out conversations that also appear in training.
    /// The same input, options and seed give the same result on every computer.
    public static func check(_ converted: [Example], _ options: CheckOptions) -> CheckReport { check(converted, heldOutFile: nil, options) }

    /// Sampling without a random number generator: order by a hash of the seed, then deal one conversation per entity in turn.
    /// The chosen conversations keep their order.
    static func sample(_ unique: [(example: Example, key: String)], keep: Int, seed: String) -> [(example: Example, key: String)] {
        guard unique.count > keep else { return unique }
        var order: [OKey] = [], byEntity: [OKey: [(Example, String)]] = [:]
        for x in unique {
            let k = OKey(x.example.entity)
            if byEntity[k] == nil { order.append(k); byEntity[k] = [] }
            byEntity[k]!.append((x.example, x.key))
        }
        let groups = stableSorted(order.map { (hash(seed + "\n" + $0.s), $0) }) { $0.0 < $1.0 }
        let queues: [[String]] = groups.map { g in
            stableSorted(byEntity[g.1]!.map { (hash(seed + "\n" + $0.1), $0.1) }) { $0.0 < $1.0 }.map(\.1)
        }
        var heads = [Int](repeating: 0, count: queues.count)
        var picked = Set<String>()
        while picked.count < keep {
            for q in queues.indices where heads[q] < queues[q].count && picked.count < keep {
                picked.insert(queues[q][heads[q]]); heads[q] += 1
            }
        }
        return unique.filter { picked.contains($0.key) }
    }

    static func measure(_ examples: [Example]) -> (bytes: Int64, longest: Int) {
        var bytes: Int64 = 0, longest = 0
        for example in examples {
            bytes += Int64(NetJSON.write(example.json).utf8.count + 1)
            longest = max(longest, example.messages.reduce(0) { $0 + $1.content.utf16.count })
        }
        return (bytes, longest)
    }

    /// The check, optionally with a held-out file of the user's own. Its conversations are then the whole held-out side: duplicates
    /// are removed across both (training first), a training conversation whose entity is also in the held-out file is removed, the
    /// size choice applies to training only, and held-out conversations that repeat a sampled training one are removed, once.
    public static func check(_ converted: [Example], heldOutFile: [Example]?, _ options: CheckOptions) -> CheckReport {
        let keep = min(max(options.keep, 2), Datasets.maxExamples)
        var emails = 0, phones = 0
        var unique: [(example: Example, key: String)] = [], seen = Set<String>(), fromFile = Set<String>()
        for (index, source) in (converted + (heldOutFile ?? [])).enumerated() {
            var example = source
            for message in source.messages {
                emails += count(email, message.content)
                phones += count(phone, replace(email, message.content, " "))
            }
            if options.maskPersonal {
                example = Example(entity: source.entity, messages: source.messages.map {
                    Message(role: $0.role, content: replace(phone, replace(email, $0.content, "[EMAIL]"), "[PHONE]"), weight: $0.weight)
                }, origin: source.origin)
            }
            // Two conversations with the same messages are duplicates even under different entities.
            let key = hash(NetJSON.write(example.messagesJSON))
            if seen.insert(key).inserted {
                unique.append((example, key))
                if index >= converted.count { fromFile.insert(key) }
            }
        }
        let passed = unique.count
        if let heldOutFile {
            return checkOwn(unique, fromFile: fromFile, converted: converted.count + heldOutFile.count, passed: passed, keep: keep, emails: emails, phones: phones, seed: options.seed)
        }

        var examples = sample(unique, keep: keep, seed: options.seed).map(\.example)

        // A held-out conversation whose text also sits in training would make the test easier than it is.
        var leaks = 0
        for _ in 0..<8 {
            let held = heldOutEntities(examples)
            let training = Set(examples.filter { !held.contains(OKey($0.entity)) }.map(normal))
            let before = examples.count
            examples.removeAll { held.contains(OKey($0.entity)) && training.contains(normal($0)) }
            leaks += before - examples.count
            // Removing every conversation of an entity changes which entities are held out, so look again.
            if before == examples.count || heldOutEntities(examples) == held { break }
        }

        let heldOut = examples.isEmpty ? Set<OKey>() : heldOutEntities(examples)
        let heldCount = examples.filter { heldOut.contains(OKey($0.entity)) }.count
        let (bytes, longest) = measure(examples)
        return CheckReport(examples: examples, converted: converted.count, duplicates: converted.count - passed, passed: passed, leaks: leaks, emails: emails, phones: phones,
                           entities: Set(examples.map { OKey($0.entity) }).count, heldOutEntities: heldOut.count, training: examples.count - heldCount, heldOut: heldCount,
                           bytes: bytes, longestCharacters: longest)
    }

    static func checkOwn(_ unique: [(example: Example, key: String)], fromFile: Set<String>, converted: Int, passed: Int, keep: Int,
                         emails: Int, phones: Int, seed: String) -> CheckReport {
        let heldEntities = Set(unique.filter { fromFile.contains($0.key) }.map { OKey($0.example.entity) })
        var training = unique.filter { !fromFile.contains($0.key) }
        let before = training.count
        training.removeAll { heldEntities.contains(OKey($0.example.entity)) }
        let sameEntity = before - training.count
        // The size choice applies to training; the held-out file is kept whole.
        let sizeLeftOut = max(0, training.count - keep)
        training = sample(training, keep: keep, seed: seed)
        let trainingText = Set(training.map { normal($0.example) })
        var held = unique.filter { fromFile.contains($0.key) }.map(\.example)
        let heldBefore = held.count
        held.removeAll { trainingText.contains(normal($0)) }
        let examples = training.map(\.example) + held
        var seen = Set<OKey>(), own: [String] = []
        for x in held where seen.insert(OKey(x.entity)).inserted { own.append(x.entity) }
        own.sort(by: Ordinal.less)
        let (bytes, longest) = measure(examples)
        var report = CheckReport(examples: examples, converted: converted, duplicates: converted - passed, passed: passed, leaks: heldBefore - held.count, emails: emails, phones: phones,
                                 entities: Set(examples.map { OKey($0.entity) }).count, heldOutEntities: own.count, training: training.count, heldOut: held.count,
                                 bytes: bytes, longestCharacters: longest)
        report.ownHeldOut = own
        report.sameEntity = sameEntity
        report.sizeLeftOut = sizeLeftOut
        return report
    }

    // MARK: save

    /// Why this result cannot be saved yet, or nil when it can.
    public static func blocker(_ report: CheckReport) -> String? {
        report.examples.count < 2 ? "Fewer than two conversations are left. Check the mapping."
            : report.entities < 2 ? "Every conversation has the same entity. Choose an entity column with at least two values, or none."
            : report.ownHeldOut != nil && report.heldOut == 0 ? "No held-out conversations are left. Check the held-out file's mapping, or that it does not repeat training."
            : report.ownHeldOut != nil && report.training == 0 ? "No training conversations are left: each one shares its entity with the held-out file. In the mapping, choose an entity whose values differ between the files, or none."
            : report.examples.count > Datasets.maxExamples ? "Training and held-out conversations together are over 50,000. Keep fewer for training."
            : report.bytes > Int64(Datasets.maxSourceBytes) ? "The result is larger than 128 MiB. Keep fewer conversations."
            : nil
    }

    /// Path.GetInvalidFileNameChars on Windows, so a name saved here also works there.
    static func invalidName(_ name: String) -> Bool {
        name.unicodeScalars.contains { $0.value < 0x20 || "\"<>|:*?\\/".unicodeScalars.contains($0) }
    }

    /// Saves the checked conversations as a dataset, with a record of where they came from beside it.
    @discardableResult
    public static func save(root: URL = Store.root, name: String, sources: [(table: SourceTable, mapping: SourceMapping, conversion: SourceConversion)],
                            options: CheckOptions, report: CheckReport, tokens: TokenLimit? = nil, heldOutFile: String? = nil) throws -> Dataset {
        if let blocker = blocker(report) { throw DatasetError(blocker) }
        let name = Store.trim(name)
        if name.utf16.isEmpty || name.utf16.count > 120 || invalidName(name) {
            throw DatasetError("Give the dataset a name of up to 120 characters without \\ / : * ? \" < > |.")
        }
        let rows = report.examples
        let dataset = Dataset(id: UUID().uuidString.lowercased(), name: name, imported: Date(), importedText: nil,
                              sourceHash: hash(sources.map(\.table.sha256).joined(separator: "\n")), examples: rows, contentHash: Datasets.contentHash(rows),
                              heldOut: report.ownHeldOut)
        try Datasets.save(dataset, root: root)
        let files: [JSON] = sources.map { s in
            .object([
                ("Name", .string(s.table.file)), ("Origin", .string(s.table.origin)), ("Path", .string(s.table.path)), ("Sha256", .string(s.table.sha256)),
                ("Bytes", .int(Int(s.table.bytes))), ("Format", .string(s.table.format)), ("Encoding", .string(s.table.encoding)), ("Delimiter", .string(s.table.delimiter)),
                ("Rows", .int(s.table.rows.count)), ("Mapping", s.mapping.json), ("Conversations", .int(s.conversion.conversations)),
                ("Converted", .int(s.conversion.examples.count)), ("Removed", s.conversion.removedJSON),
            ])
        }
        try Store.writeJSON(.object([
            ("Version", 1), ("Kind", "ai-gym-dataset-source"), ("DatasetId", .verbatim(dataset.id)), ("Files", .array(files)),
            ("Check", .object([("Keep", .int(options.keep)), ("Seed", .string(options.seed)), ("MaskPersonal", .bool(options.maskPersonal)),
                               ("Converted", .int(report.converted)), ("Duplicates", .int(report.duplicates)), ("Leaks", .int(report.leaks)), ("Saved", .int(rows.count)),
                               ("Split", .string(report.ownHeldOut == nil ? "entity" : "file")), ("HeldOutFile", report.ownHeldOut == nil ? .null : .optional(heldOutFile)),
                               ("SameEntity", .int(report.sameEntity))])),
            // Conversations left out as longer than the training length, with the tokenizer that counted them.
            ("Tokens", tokens.map { .object([("Limit", .int($0.limit)), ("LeftOut", .int($0.leftOut)), ("Tokenizer", .string($0.tokenizer))]) } ?? .null),
        ]), to: Datasets.folder(root).appendingPathComponent("\(dataset.id).source"))
        return dataset
    }
}
