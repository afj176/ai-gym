import Foundation

/// An ordered JSON value. Writing matches System.Text.Json defaults byte for byte (see shared/CONTRACTS.md),
/// because AI Gym hashes serialized JSON; reading is strict (no NaN, no trailing commas, duplicate keys reported).
public indirect enum JSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    /// Text written inside quotes without escaping, as .NET writes dates, times and GUIDs.
    case verbatim(String)
    case array([JSON])
    case object([(String, JSON)])

    public static func == (a: JSON, b: JSON) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case let (.bool(x), .bool(y)): return x == y
        case let (.int(x), .int(y)): return x == y
        case let (.double(x), .double(y)): return x == y
        case let (.int(x), .double(y)), let (.double(y), .int(x)): return Double(x) == y
        case let (.string(x), .string(y)), let (.verbatim(x), .verbatim(y)), let (.string(x), .verbatim(y)), let (.verbatim(x), .string(y)): return x == y
        case let (.array(x), .array(y)): return x == y
        case let (.object(x), .object(y)): return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default: return false
        }
    }

    public subscript(key: String) -> JSON? {
        if case let .object(pairs) = self { return pairs.last(where: { $0.0 == key })?.1 }
        return nil
    }

    public var string: String? {
        switch self { case let .string(s), let .verbatim(s): return s; default: return nil }
    }
    public var int: Int? {
        switch self { case let .int(i): return i; case let .double(d) where d == d.rounded() && abs(d) < 9e15: return Int(d); default: return nil }
    }
    public var double: Double? {
        switch self { case let .int(i): return Double(i); case let .double(d): return d; default: return nil }
    }
    public var bool: Bool? { if case let .bool(b) = self { return b }; return nil }
    public var array: [JSON]? { if case let .array(a) = self { return a }; return nil }
    public var pairs: [(String, JSON)]? { if case let .object(p) = self { return p }; return nil }
    public var isNull: Bool { if case .null = self { return true }; return false }

    public func setting(_ key: String, _ value: JSON) -> JSON {
        guard case var .object(p) = self else { return self }
        if let i = p.firstIndex(where: { $0.0 == key }) { p[i].1 = value } else { p.append((key, value)) }
        return .object(p)
    }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(nilLiteral: ()) { self = .null }
    public static func optional(_ s: String?) -> JSON { s.map { .string($0) } ?? .null }
    public static func optional(_ i: Int?) -> JSON { i.map { .int($0) } ?? .null }
}

// MARK: - Writing

public enum NetJSON {
    static let html: Set<UInt32> = [0x22, 0x26, 0x27, 0x2B, 0x3C, 0x3E, 0x60]

    public static func escape(_ text: String) -> String {
        var out = "\""
        for unit in text.utf16 {
            let code = UInt32(unit)
            switch code {
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            default:
                if html.contains(code) || code < 0x20 || code >= 0x7F {
                    out += "\\u" + String(format: "%04X", code)
                } else {
                    out.unicodeScalars.append(Unicode.Scalar(code)!)
                }
            }
        }
        return out + "\""
    }

    public static func number(_ value: Double) -> String {
        if value == value.rounded() && abs(value) < 1e15 { return String(Int(value)) }
        var text = "\(value)"
        if text.contains("e") { text = text.replacingOccurrences(of: "e", with: "E") }
        return text
    }

    /// JsonSerializer.Serialize, or with `indent` the WriteIndented form (two spaces, "key": value).
    public static func write(_ value: JSON, indent: Bool = false) -> String {
        var out = ""
        write(value, indent ? 0 : nil, into: &out)
        return out
    }

    static func write(_ value: JSON, _ depth: Int?, into out: inout String) {
        switch value {
        case .null: out += "null"
        case let .bool(b): out += b ? "true" : "false"
        case let .int(i): out += String(i)
        case let .double(d): out += number(d)
        case let .string(s): out += escape(s)
        case let .verbatim(s): out += "\"" + s + "\""
        case let .array(items):
            if items.isEmpty { out += "[]"; return }
            guard let depth else {
                out += "["
                for (i, item) in items.enumerated() { if i > 0 { out += "," }; write(item, nil, into: &out) }
                out += "]"; return
            }
            let pad = String(repeating: "  ", count: depth), inner = pad + "  "
            out += "[\n"
            for (i, item) in items.enumerated() { if i > 0 { out += ",\n" }; out += inner; write(item, depth + 1, into: &out) }
            out += "\n" + pad + "]"
        case let .object(pairs):
            if pairs.isEmpty { out += "{}"; return }
            guard let depth else {
                out += "{"
                for (i, pair) in pairs.enumerated() { if i > 0 { out += "," }; out += escape(pair.0) + ":"; write(pair.1, nil, into: &out) }
                out += "}"; return
            }
            let pad = String(repeating: "  ", count: depth), inner = pad + "  "
            out += "{\n"
            for (i, pair) in pairs.enumerated() { if i > 0 { out += ",\n" }; out += inner + escape(pair.0) + ": "; write(pair.1, depth + 1, into: &out) }
            out += "\n" + pad + "}"
        }
    }
}

// MARK: - Reading

public struct JSONError: Error, CustomStringConvertible {
    public let description: String
}

public struct JSONParser {
    let scalars: [Unicode.Scalar]
    var index = 0
    let maxDepth: Int
    let rejectDuplicates: Bool

    public static func parse(_ text: String, maxDepth: Int = 64, rejectDuplicates: Bool = false) throws -> JSON {
        var parser = JSONParser(scalars: Array(text.unicodeScalars), maxDepth: maxDepth, rejectDuplicates: rejectDuplicates)
        parser.skip()
        let value = try parser.value(depth: 1)
        parser.skip()
        if parser.index != parser.scalars.count { throw JSONError(description: "Unexpected text after the JSON value.") }
        return value
    }

    public static func parse(data: Data) throws -> JSON {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        guard let text = String(data: bytes, encoding: .utf8) else { throw JSONError(description: "The file is not UTF-8 text.") }
        return try parse(text)
    }

    mutating func skip() {
        while index < scalars.count, [" ", "\t", "\n", "\r"].contains(scalars[index]) { index += 1 }
    }

    mutating func expect(_ text: String) throws {
        for scalar in text.unicodeScalars {
            guard index < scalars.count, scalars[index] == scalar else { throw JSONError(description: "Expected '\(text)'.") }
            index += 1
        }
    }

    mutating func value(depth: Int) throws -> JSON {
        if depth > maxDepth { throw JSONError(description: "JSON is nested too deeply.") }
        guard index < scalars.count else { throw JSONError(description: "Unexpected end of JSON.") }
        switch scalars[index] {
        case "{":
            index += 1; skip()
            var pairs: [(String, JSON)] = []
            if index < scalars.count, scalars[index] == "}" { index += 1; return .object(pairs) }
            while true {
                skip()
                guard index < scalars.count, scalars[index] == "\"" else { throw JSONError(description: "Expected a property name.") }
                let key = try string()
                if rejectDuplicates, pairs.contains(where: { $0.0 == key }) { throw JSONError(description: "Duplicate property '\(key)'.") }
                skip(); try expect(":"); skip()
                pairs.append((key, try value(depth: depth + 1)))
                skip()
                guard index < scalars.count else { throw JSONError(description: "Unexpected end of JSON.") }
                if scalars[index] == "," { index += 1; continue }
                if scalars[index] == "}" { index += 1; return .object(pairs) }
                throw JSONError(description: "Expected ',' or '}'.")
            }
        case "[":
            index += 1; skip()
            var items: [JSON] = []
            if index < scalars.count, scalars[index] == "]" { index += 1; return .array(items) }
            while true {
                skip()
                items.append(try value(depth: depth + 1))
                skip()
                guard index < scalars.count else { throw JSONError(description: "Unexpected end of JSON.") }
                if scalars[index] == "," { index += 1; continue }
                if scalars[index] == "]" { index += 1; return .array(items) }
                throw JSONError(description: "Expected ',' or ']'.")
            }
        case "\"": return .string(try string())
        case "t": try expect("true"); return .bool(true)
        case "f": try expect("false"); return .bool(false)
        case "n": try expect("null"); return .null
        default: return try number()
        }
    }

    mutating func hex4() throws -> UInt32 {
        guard index + 4 <= scalars.count, let value = UInt32(String(String.UnicodeScalarView(scalars[index..<index + 4])), radix: 16) else {
            throw JSONError(description: "Invalid \\u escape.")
        }
        index += 4
        return value
    }

    mutating func string() throws -> String {
        index += 1
        var units: [UInt16] = []
        while true {
            guard index < scalars.count else { throw JSONError(description: "Unterminated string.") }
            let scalar = scalars[index]
            index += 1
            if scalar == "\"" { break }
            if scalar.value < 0x20 { throw JSONError(description: "Control character in string.") }
            if scalar != "\\" { units.append(contentsOf: String(scalar).utf16); continue }
            guard index < scalars.count else { throw JSONError(description: "Unterminated escape.") }
            let escaped = scalars[index]
            index += 1
            switch escaped {
            case "\"": units.append(0x22)
            case "\\": units.append(0x5C)
            case "/": units.append(0x2F)
            case "b": units.append(0x08)
            case "f": units.append(0x0C)
            case "n": units.append(0x0A)
            case "r": units.append(0x0D)
            case "t": units.append(0x09)
            case "u": units.append(UInt16(try hex4()))
            default: throw JSONError(description: "Invalid escape.")
            }
        }
        let text = String(decoding: units, as: UTF16.self)
        if !text.utf16.elementsEqual(units) { throw JSONError(description: "Unpaired surrogate in string.") }
        return text
    }

    mutating func number() throws -> JSON {
        let start = index
        if index < scalars.count, scalars[index] == "-" { index += 1 }
        var isDouble = false
        while index < scalars.count {
            let s = scalars[index]
            if ("0"..."9").contains(s) { index += 1 }
            else if s == "." || s == "e" || s == "E" || s == "+" || s == "-" { isDouble = true; index += 1 }
            else { break }
        }
        let text = String(String.UnicodeScalarView(scalars[start..<index]))
        if text.isEmpty || text == "-" { throw JSONError(description: "Unexpected character in JSON.") }
        if !isDouble, let value = Int(text) { return .int(value) }
        guard let value = Double(text), value.isFinite else { throw JSONError(description: "Invalid number '\(text)'.") }
        return .double(value)
    }
}
