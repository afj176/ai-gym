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

    /// What each ASCII byte is written as, or nothing when it is written as it is.
    static let escapes: [[UInt8]] = (0..<128).map { (code: UInt32) -> [UInt8] in
        switch code {
        case 0x5C: return Array("\\\\".utf8)
        case 0x08: return Array("\\b".utf8)
        case 0x09: return Array("\\t".utf8)
        case 0x0A: return Array("\\n".utf8)
        case 0x0C: return Array("\\f".utf8)
        case 0x0D: return Array("\\r".utf8)
        default: return html.contains(code) || code < 0x20 || code >= 0x7F ? unit(UInt16(code)) : []
        }
    }

    static func unit(_ code: UInt16) -> [UInt8] {
        let digits = Array("0123456789ABCDEF".utf8)
        return [0x5C, 0x75] + [12, 8, 4, 0].map { digits[Int(code >> UInt16($0) & 15)] }
    }

    public static func escape(_ text: String) -> String {
        var out: [UInt8] = []
        escape(text, into: &out)
        return String(decoding: out, as: UTF8.self)
    }

    static func escape(_ text: String, into out: inout [UInt8]) {
        out.append(0x22)
        var text = text
        text.withUTF8 { bytes in
            var i = 0, plain = 0
            escapes.withUnsafeBufferPointer { table in
                while i < bytes.count {
                    let c = bytes[i]
                    if c < 0x80 {
                        if !table[Int(c)].isEmpty { out.append(contentsOf: bytes[plain..<i]); out.append(contentsOf: table[Int(c)]); plain = i + 1 }
                        i += 1
                        continue
                    }
                    // Swift strings are valid UTF-8, so the lead byte gives the length.
                    out.append(contentsOf: bytes[plain..<i])
                    let length = c >= 0xF0 ? 4 : c >= 0xE0 ? 3 : 2
                    var scalar = UInt32(c) & (length == 4 ? 0x07 : length == 3 ? 0x0F : 0x1F)
                    for k in 1..<length { scalar = scalar << 6 | UInt32(bytes[i + k] & 0x3F) }
                    if scalar > 0xFFFF {
                        out.append(contentsOf: unit(UInt16(0xD800 + ((scalar - 0x10000) >> 10))))
                        out.append(contentsOf: unit(UInt16(0xDC00 + ((scalar - 0x10000) & 0x3FF))))
                    } else { out.append(contentsOf: unit(UInt16(scalar))) }
                    i += length
                    plain = i
                }
            }
            out.append(contentsOf: bytes[plain..<bytes.count])
        }
        out.append(0x22)
    }

    public static func number(_ value: Double) -> String {
        if value == value.rounded() && abs(value) < 1e15 { return String(Int(value)) }
        var text = "\(value)"
        if text.contains("e") { text = text.replacingOccurrences(of: "e", with: "E") }
        return text
    }

    /// JsonSerializer.Serialize, or with `indent` the WriteIndented form (two spaces, "key": value).
    public static func write(_ value: JSON, indent: Bool = false) -> String {
        var out: [UInt8] = []
        write(value, indent ? 0 : nil, into: &out)
        return String(decoding: out, as: UTF8.self)
    }

    static func write(_ value: JSON, _ depth: Int?, into out: inout [UInt8]) {
        func put(_ text: String) { out.append(contentsOf: text.utf8) }
        switch value {
        case .null: put("null")
        case let .bool(b): put(b ? "true" : "false")
        case let .int(i): put(String(i))
        case let .double(d): put(number(d))
        case let .string(s): escape(s, into: &out)
        case let .verbatim(s): put("\"" + s + "\"")
        case let .array(items):
            if items.isEmpty { put("[]"); return }
            guard let depth else {
                put("[")
                for (i, item) in items.enumerated() { if i > 0 { put(",") }; write(item, nil, into: &out) }
                put("]"); return
            }
            let pad = String(repeating: "  ", count: depth), inner = pad + "  "
            put("[\n")
            for (i, item) in items.enumerated() { if i > 0 { put(",\n") }; put(inner); write(item, depth + 1, into: &out) }
            put("\n" + pad + "]")
        case let .object(pairs):
            if pairs.isEmpty { put("{}"); return }
            guard let depth else {
                put("{")
                for (i, pair) in pairs.enumerated() { if i > 0 { put(",") }; escape(pair.0, into: &out); put(":"); write(pair.1, nil, into: &out) }
                put("}"); return
            }
            let pad = String(repeating: "  ", count: depth), inner = pad + "  "
            put("{\n")
            for (i, pair) in pairs.enumerated() { if i > 0 { put(",\n") }; put(inner); escape(pair.0, into: &out); put(": "); write(pair.1, depth + 1, into: &out) }
            put("\n" + pad + "}")
        }
    }
}

// MARK: - Reading

public struct JSONError: Error, CustomStringConvertible {
    public let description: String
}

public struct JSONParser {
    let bytes: [UInt8]
    var index = 0
    let maxDepth: Int
    let rejectDuplicates: Bool

    public static func parse(_ text: String, maxDepth: Int = 64, rejectDuplicates: Bool = false) throws -> JSON {
        var parser = JSONParser(bytes: Array(text.utf8), maxDepth: maxDepth, rejectDuplicates: rejectDuplicates)
        parser.skip()
        let value = try parser.value(depth: 1)
        parser.skip()
        if parser.index != parser.bytes.count { throw JSONError(description: "Unexpected text after the JSON value.") }
        return value
    }

    public static func parse(data: Data) throws -> JSON {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        guard let text = String(data: bytes, encoding: .utf8) else { throw JSONError(description: "The file is not UTF-8 text.") }
        return try parse(text)
    }

    mutating func skip() {
        while index < bytes.count, bytes[index] == 0x20 || bytes[index] == 0x09 || bytes[index] == 0x0A || bytes[index] == 0x0D { index += 1 }
    }

    mutating func expect(_ text: String) throws {
        for byte in text.utf8 {
            guard index < bytes.count, bytes[index] == byte else { throw JSONError(description: "Expected '\(text)'.") }
            index += 1
        }
    }

    mutating func value(depth: Int) throws -> JSON {
        if depth > maxDepth { throw JSONError(description: "JSON is nested too deeply.") }
        guard index < bytes.count else { throw JSONError(description: "Unexpected end of JSON.") }
        switch bytes[index] {
        case UInt8(ascii: "{"):
            index += 1; skip()
            var pairs: [(String, JSON)] = []
            if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(pairs) }
            while true {
                skip()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw JSONError(description: "Expected a property name.") }
                let key = try string()
                if rejectDuplicates, pairs.contains(where: { $0.0 == key }) { throw JSONError(description: "Duplicate property '\(key)'.") }
                skip(); try expect(":"); skip()
                pairs.append((key, try value(depth: depth + 1)))
                skip()
                guard index < bytes.count else { throw JSONError(description: "Unexpected end of JSON.") }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(pairs) }
                throw JSONError(description: "Expected ',' or '}'.")
            }
        case UInt8(ascii: "["):
            index += 1; skip()
            var items: [JSON] = []
            if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
            while true {
                skip()
                items.append(try value(depth: depth + 1))
                skip()
                guard index < bytes.count else { throw JSONError(description: "Unexpected end of JSON.") }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                throw JSONError(description: "Expected ',' or ']'.")
            }
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "t"): try expect("true"); return .bool(true)
        case UInt8(ascii: "f"): try expect("false"); return .bool(false)
        case UInt8(ascii: "n"): try expect("null"); return .null
        default: return try number()
        }
    }

    mutating func hex4() throws -> UInt32 {
        guard index + 4 <= bytes.count, let value = UInt32(String(decoding: bytes[index..<index + 4], as: UTF8.self), radix: 16) else {
            throw JSONError(description: "Invalid \\u escape.")
        }
        index += 4
        return value
    }

    mutating func string() throws -> String {
        index += 1
        var units: [UInt16] = [], plain = index, escapedAny = false
        while true {
            guard index < bytes.count else { throw JSONError(description: "Unterminated string.") }
            let byte = bytes[index]
            index += 1
            if byte == 0x22 { break }
            if byte < 0x20 { throw JSONError(description: "Control character in string.") }
            if byte != 0x5C { continue }
            escapedAny = true
            units.append(contentsOf: String(decoding: bytes[plain..<index - 1], as: UTF8.self).utf16)
            guard index < bytes.count else { throw JSONError(description: "Unterminated escape.") }
            let escaped = bytes[index]
            index += 1
            switch escaped {
            case 0x22, 0x5C, 0x2F: units.append(UInt16(escaped))
            case UInt8(ascii: "b"): units.append(0x08)
            case UInt8(ascii: "f"): units.append(0x0C)
            case UInt8(ascii: "n"): units.append(0x0A)
            case UInt8(ascii: "r"): units.append(0x0D)
            case UInt8(ascii: "t"): units.append(0x09)
            case UInt8(ascii: "u"): units.append(UInt16(try hex4()))
            default: throw JSONError(description: "Invalid escape.")
            }
            plain = index
        }
        if !escapedAny { return String(decoding: bytes[plain..<index - 1], as: UTF8.self) }
        units.append(contentsOf: String(decoding: bytes[plain..<index - 1], as: UTF8.self).utf16)
        let text = String(decoding: units, as: UTF16.self)
        if !text.utf16.elementsEqual(units) { throw JSONError(description: "Unpaired surrogate in string.") }
        return text
    }

    mutating func number() throws -> JSON {
        let start = index
        if index < bytes.count, bytes[index] == 0x2D { index += 1 }
        var isDouble = false
        while index < bytes.count {
            let s = bytes[index]
            if s >= 0x30 && s <= 0x39 { index += 1 }
            else if s == 0x2E || s == 0x65 || s == 0x45 || s == 0x2B || s == 0x2D { isDouble = true; index += 1 }
            else { break }
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        if text.isEmpty || text == "-" { throw JSONError(description: "Unexpected character in JSON.") }
        if !isDouble, let value = Int(text) { return .int(value) }
        guard let value = Double(text), value.isFinite else { throw JSONError(description: "Invalid number '\(text)'.") }
        return .double(value)
    }
}
