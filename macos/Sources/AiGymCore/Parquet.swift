import Foundation

// Parquet is what Hugging Face serves for every dataset. AI Gym reads it with its own small reader, ported line for line
// from windows/src/AiGym/DatasetSources.Parquet.cs. Its specification is "Reading Parquet" in shared/CONTRACTS.md;
// pyarrow is the reference it is checked against (shared/tools/FixtureGen/parquet).

extension DatasetSources {
    /// Rows read from one Parquet file. Larger files are read up to this many rows and marked as cut short.
    public static var maxParquetRows: Int { rowLimit }
    /// Page bytes one file may unpack to while its rows are read.
    public static let maxParquetUnpackedBytes: Int64 = 1 << 30
    /// Values (one per leaf column per row, list element or null) one file may hold in the rows that are read.
    public static let maxParquetValues: Int64 = 1 << 25

    /// Reads the Parquet files of one split as a single table, up to `maxParquetRows` rows.
    public static func readParts(_ urls: [URL], label: String, origin: String, cancel: Cancellation? = nil) throws -> SourceTable {
        var parts: [SourceTable] = [], rows = 0, truncated = false
        for url in urls {
            if rows >= maxParquetRows { truncated = true; break }
            let part = try read(url, cancel: cancel)
            if !parts.isEmpty && !part.columns.elementsEqual(parts[0].columns, by: Ordinal.same) { throw DatasetError("The files of this split do not have the same columns.") }
            parts.append(part); rows += part.rows.count; truncated = truncated || part.truncated
        }
        if parts.isEmpty { throw DatasetError("There are no files to read.") }
        var all: [[SourceValue]] = []
        all.reserveCapacity(min(rows, maxParquetRows))
        outer: for part in parts {
            for row in part.rows {
                if all.count >= maxParquetRows { truncated = true; break outer }
                all.append(row)
            }
        }
        let sha = parts.count == 1 ? parts[0].sha256 : SHA256.hex(parts.map(\.sha256).joined(separator: "\n"))
        return SourceTable(path: parts[0].path, label: label, origin: origin, format: "Parquet", encoding: "Parquet", delimiter: "", sha256: sha,
                           bytes: parts.reduce(0) { $0 + $1.bytes }, columns: parts[0].columns, rows: all, truncated: truncated)
    }

    static func readParquet(_ url: URL, _ bytes: Int64, _ cancel: Cancellation? = nil) throws -> SourceTable {
        let name = url.lastPathComponent
        let sha = try SHA256.hex(file: url)
        var rows: [[SourceValue]] = []
        let reader: ParquetReader
        do {
            reader = try ParquetReader(url)
            defer { reader.close() }
            try reader.read(maxRows: maxParquetRows) { line in
                // Each row arrives as one JSON array of its cells, in column order.
                guard let cells = (try? SourceJSON.parse(line, maxDepth: 256))?.items, cells.count == reader.columns.count else {
                    throw ParquetError(.damaged, "a row could not be written")
                }
                if rows.count & 1023 == 0 { try stopped(cancel) }
                if rows.count & 8191 == 8191 { try Capacity.guardMemory("Reading " + name) }
                rows.append(cells)
            }
        } catch let error as ParquetError {
            switch error.kind {
            case .notParquet: throw DatasetError("\(name) is not a Parquet file.")
            case .unsupported: throw DatasetError("\(name) could not be read as Parquet. It uses \(error.detail), which AI Gym does not read. Save it again with pyarrow's defaults, or as JSONL or CSV.")
            case .unpacked: throw DatasetError("\(name) could not be read as Parquet. Its first rows unpack to more than 1 GiB.")
            case .values: throw DatasetError("\(name) could not be read as Parquet. Its first rows hold more than 33,554,432 values.")
            case .columns: throw DatasetError("\(name) has more than 500 columns.")
            case .damaged: throw DatasetError("\(name) could not be read as Parquet. It looks damaged: \(error.detail).")
            }
        }
        if rows.isEmpty { throw DatasetError("\(name) holds no rows.") }
        return SourceTable(path: url.path, label: nil, format: "Parquet", encoding: "Parquet", delimiter: "", sha256: sha, bytes: bytes,
                           columns: reader.columns, rows: rows, truncated: reader.truncated)
    }
}

/// Why a Parquet file could not be read. `detail` is the detail or the feature.
public struct ParquetError: Error, CustomStringConvertible {
    public enum Kind: Sendable { case damaged, notParquet, unsupported, unpacked, values, columns }
    public let kind: Kind
    public let detail: String
    init(_ kind: Kind, _ detail: String) { self.kind = kind; self.detail = detail }
    public var description: String { detail }
}

/// Thrift compact values, read without a schema.
indirect enum Thrift {
    case int(Int64)
    case bool(Bool)
    case double(Double)
    case binary([UInt8])
    case list([Thrift])
    case object([Int: Thrift])
}

/// Reads the rows of one Parquet file as JSON text, one array of cells per row. Every length and offset is checked
/// against the bytes that hold it, so a damaged file ends in a `ParquetError`, never a crash or a hang.
final class ParquetReader {
    // Physical types, repetitions and annotations (what a leaf's values mean).
    static let BOOLEAN = 0, INT32 = 1, INT64 = 2, INT96 = 3, FLOAT = 4, DOUBLE = 5, BYTE_ARRAY = 6, FIXED = 7
    static let REQUIRED = 0, OPTIONAL = 1, REPEATED = 2
    enum As { case plain, string, decimal, date, time, timestamp, unsigned, uuid, float16 }
    static let maxDepth = 32, maxFooterBytes = 64 << 20, maxHeaderBytes = 16 << 20, maxColumns = 500, maxDecimalBytes = 32
    // Days from 1970-01-01 to 0001-01-01 and to 9999-12-31: dates outside them stay numbers.
    static let firstDay: Int64 = -719162, lastDay: Int64 = 2932896

    private(set) var columns: [String] = []
    /// True when the file holds more rows than were read.
    private(set) var truncated = false

    let handle: FileHandle
    var fileLength: Int64 = 0, footerStart: Int64 = 0, unpacked: Int64 = 0, values: Int64 = 0

    init(_ url: URL) throws {
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw ParquetError(.damaged, "it could not be opened") }
        fileLength = (try? DatasetSources.fileLength(url)) ?? 0
    }

    func close() { try? handle.close() }

    final class Field {
        var name = ""
        var repetition = 0, type = -1, length = 0, converted = -1, scale = 0, def = 0, rep = 0
        var logical: [Int: Thrift]?
        var group = false
        var children: [Field] = []
        var leaf: Leaf?
    }

    final class Leaf {
        var path: [String] = []
        var type = 0, length = 0, maxDef = 0, maxRep = 0, scale = 0, digits = 0
        var kind = As.plain
        var utc = false
        // The entries of the row group being read: levels and, where the value is present, its JSON text.
        var def: [UInt8] = [], rep: [UInt8] = []
        var cells: [String?] = []
        var starts: [Int] = []
        var index = 0
    }

    // What a schema node becomes in JSON. Leaves under one node are numbered first ..< first + count.
    final class Node {
        var kind = 0 // 0 value, 1 struct, 2 list, 3 map
        var key = ""
        var nullDef = -1 // when not -1, the node is null where the first leaf's definition level is below it
        var repLevel = 0, repDef = 0 // lists and maps: the repetition level of the repeated field, and the level at which an element exists
        var first = 0, count = 0
        var children: [Node] = []
    }

    static func damaged(_ detail: String) -> ParquetError { ParquetError(.damaged, detail) }
    static func unsupported(_ feature: String) -> ParquetError { ParquetError(.unsupported, feature) }

    // MARK: file and footer

    func read(maxRows: Int, _ row: (String) throws -> Void) throws {
        if fileLength < 12 { throw ParquetError(.notParquet, "") }
        let head = try readAt(0, 4), tail = try readAt(fileLength - 8, 8)
        let tailMagic = String(decoding: tail[4..<8], as: UTF8.self)
        if tailMagic == "PARE" { throw Self.unsupported("encryption") }
        if String(decoding: head, as: UTF8.self) != "PAR1" || tailMagic != "PAR1" { throw ParquetError(.notParquet, "") }
        let footerLength = Int64(UInt32(tail[0]) | UInt32(tail[1]) << 8 | UInt32(tail[2]) << 16 | UInt32(tail[3]) << 24)
        if footerLength > fileLength - 12 { throw Self.damaged("its footer is longer than the file") }
        if footerLength > Int64(Self.maxFooterBytes) { throw Self.unsupported("a footer over 64 MiB") }
        footerStart = fileLength - 8 - footerLength
        let footer = try readAt(footerStart, Int(footerLength))
        var meta: [Int: Thrift]
        do { var compact = Compact(footer); meta = try compact.object(0) }
        catch is CompactEnd { throw Self.damaged("its footer is cut short") }
        if meta[8] != nil { throw Self.unsupported("encryption") }

        // The schema is a tree written depth first; its leaves are the columns of every row group, in order.
        guard let elements = try Self.list(meta, 2), !elements.isEmpty else { throw Self.damaged("it has no schema") }
        var leaves: [Leaf] = []
        var index = 0
        let root = try element(elements, &index, 0, 0, 0, [], &leaves)
        if index != elements.count { throw Self.damaged("its schema has elements outside the tree") }
        if !root.group { throw Self.damaged("its schema has no columns") }
        if root.children.count > Self.maxColumns { throw ParquetError(.columns, "") }
        var top: [Node] = []
        var names = Set<OKey>()
        for child in root.children {
            if !names.insert(OKey(child.name)).inserted { throw Self.damaged("two columns are named \(child.name)") }
            top.append(Self.value(child))
        }
        columns = root.children.map(\.name)

        let groups = try Self.list(meta, 4) ?? []
        var total: Int64 = 0, read = 0
        for item in groups {
            guard case let .object(group) = item else { throw Self.damaged("a row group is not a structure") }
            guard let count = try Self.int(group, 3) else { throw Self.damaged("a row group has no row count") }
            if count < 0 { throw Self.damaged("a row group has a negative row count") }
            total = Self.add(total, count)
        }
        for item in groups {
            guard case let .object(group) = item else { continue }
            let count = try Self.int(group, 3)!
            guard let chunks = try Self.list(group, 1) else { throw Self.damaged("a row group has no columns") }
            if chunks.count != leaves.count { throw Self.damaged("a row group does not match the schema") }
            if count == 0 { continue }
            if read >= maxRows { break }
            var metas: [[Int: Thrift]] = []
            var groupBytes: Int64 = 0, groupValues: Int64 = 0
            for c in leaves.indices {
                guard case let .object(chunk) = chunks[c] else { throw Self.damaged("a column is not a structure") }
                if chunk[8] != nil || chunk[9] != nil { throw Self.unsupported("encryption") }
                if chunk[1] != nil { throw Self.unsupported("columns kept in another file") }
                guard let cm = try Self.object(chunk, 3) else { throw Self.damaged("a column has no metadata") }
                guard let path = try Self.list(cm, 3) else { throw Self.damaged("a column has no path") }
                let samePath = path.count == leaves[c].path.count && path.indices.allSatisfy { i in
                    if case let .binary(b) = path[i] { return String(decoding: b, as: UTF8.self) == leaves[c].path[i] } else { return false }
                }
                if !samePath { throw Self.damaged("a column does not match the schema") }
                if try Self.int(cm, 1) != Int64(leaves[c].type) { throw Self.damaged("a column's type does not match the schema") }
                groupBytes = Self.add(groupBytes, max(0, try Self.int(cm, 6) ?? 0)); groupValues = Self.add(groupValues, max(0, try Self.int(cm, 5) ?? 0))
                metas.append(cm)
            }
            // A later row group that would pass a limit is left out, and the table is marked as cut short.
            if read > 0 && (Self.add(unpacked, groupBytes) > DatasetSources.maxParquetUnpackedBytes || Self.add(values, groupValues) > DatasetSources.maxParquetValues) { break }
            let need = Int(min(count, Int64(maxRows - read)))
            for c in leaves.indices { try chunk(leaves[c], metas[c], need) }
            var from = [Int](repeating: 0, count: leaves.count), to = [Int](repeating: 0, count: leaves.count)
            for r in 0..<need {
                for c in leaves.indices { from[c] = leaves[c].starts[r]; to[c] = leaves[c].starts[r + 1] }
                var line = "["
                for i in top.indices {
                    if i > 0 { line += "," }
                    try Self.write(&line, top[i], leaves, from, to)
                }
                line += "]"
                try pooled { try row(line) }
            }
            read += need
            for leaf in leaves { leaf.def = []; leaf.rep = []; leaf.cells = []; leaf.starts = [] }
        }
        truncated = total > Int64(read)
    }

    static func add(_ a: Int64, _ b: Int64) -> Int64 { a > Int64.max - b ? Int64.max : a + b }

    func readAt(_ offset: Int64, _ count: Int) throws -> [UInt8] {
        if count == 0 { return [] }
        do {
            try handle.seek(toOffset: UInt64(offset))
            var buffer: [UInt8] = []
            buffer.reserveCapacity(count)
            while buffer.count < count {
                let got = try pooled { () throws -> Int in
                    let chunk = try handle.read(upToCount: count - buffer.count) ?? Data()
                    buffer.append(contentsOf: chunk)
                    return chunk.count
                }
                if got == 0 { break }
            }
            if buffer.count != count { throw Self.damaged("the file is shorter than it says") }
            return buffer
        } catch let error as ParquetError { throw error } catch { throw Self.damaged("the file could not be read") }
    }

    // MARK: schema

    func element(_ elements: [Thrift], _ index: inout Int, _ depth: Int, _ parentDef: Int, _ parentRep: Int, _ parentPath: [String], _ leaves: inout [Leaf]) throws -> Field {
        if index >= elements.count { throw Self.damaged("its schema is cut short") }
        if depth > Self.maxDepth { throw Self.unsupported("columns nested more than 32 deep") }
        guard case let .object(e) = elements[index] else { throw Self.damaged("a schema element is not a structure") }
        index += 1
        let field = Field()
        guard let name = try Self.bytes(e, 4) else { throw Self.damaged("a schema element has no name") }
        field.name = String(decoding: name, as: UTF8.self)
        field.repetition = try depth == 0 ? Self.REQUIRED : Self.int32(e, 3) ?? Self.REQUIRED
        field.type = try Self.int32(e, 1) ?? -1
        field.length = try Self.int32(e, 2) ?? 0
        field.converted = try Self.int32(e, 6) ?? -1
        field.scale = try Self.int32(e, 7) ?? 0
        field.logical = try Self.object(e, 10)
        if field.repetition < Self.REQUIRED || field.repetition > Self.REPEATED { throw Self.damaged("a schema element has an unknown repetition") }
        field.def = parentDef + (field.repetition == Self.REQUIRED ? 0 : 1)
        field.rep = parentRep + (field.repetition == Self.REPEATED ? 1 : 0)
        let path = depth == 0 ? [] : parentPath + [field.name]
        let children = try Self.int32(e, 5)
        if children != nil || depth == 0 {
            field.group = true
            guard let n = children, n > 0 else { throw Self.damaged("a group in its schema has no fields") }
            for _ in 0..<n { field.children.append(try element(elements, &index, depth + 1, field.def, field.rep, path, &leaves)) }
            return field
        }
        if field.type < Self.BOOLEAN || field.type > Self.FIXED { throw Self.damaged("a column has an unknown type") }
        if field.type == Self.FIXED && field.length <= 0 { throw Self.damaged("a fixed-length column has no length") }
        let leaf = Leaf()
        leaf.path = path; leaf.type = field.type; leaf.length = field.length; leaf.maxDef = field.def; leaf.maxRep = field.rep
        try Self.annotate(field, leaf)
        leaf.index = leaves.count
        field.leaf = leaf
        leaves.append(leaf)
        return field
    }

    // The logical type, when there is one, says what the values mean; otherwise the older converted type does.
    static func annotate(_ f: Field, _ leaf: Leaf) throws {
        let t = f.type
        if let logical = f.logical {
            if logical[1] != nil || logical[4] != nil || logical[12] != nil { if t == BYTE_ARRAY { leaf.kind = .string } }
            else if let dec = try object(logical, 5) { decimal(leaf, t, try int32(dec, 1) ?? 0) }
            else if logical[6] != nil { if t == INT32 { leaf.kind = .date } }
            else if let time = try object(logical, 7) { let d = try unit(time); if (d == 3 && t == INT32) || (d >= 6 && t == INT64) { leaf.kind = .time; leaf.digits = d } }
            else if let stamp = try object(logical, 8) { let d = try unit(stamp); if d > 0 && t == INT64 { leaf.kind = .timestamp; leaf.digits = d; leaf.utc = try bool(stamp, 1) ?? false } }
            else if let integer = try object(logical, 10) { if try bool(integer, 2) == false && (t == INT32 || t == INT64) { leaf.kind = .unsigned } }
            else if logical[14] != nil { if t == FIXED && f.length == 16 { leaf.kind = .uuid } }
            else if logical[15] != nil { if t == FIXED && f.length == 2 { leaf.kind = .float16 } }
            return
        }
        switch f.converted {
        case 0, 4, 19: if t == BYTE_ARRAY { leaf.kind = .string }
        case 5: decimal(leaf, t, f.scale)
        case 6: if t == INT32 { leaf.kind = .date }
        case 7: if t == INT32 { leaf.kind = .time; leaf.digits = 3 }
        case 8: if t == INT64 { leaf.kind = .time; leaf.digits = 6 }
        case 9, 10: if t == INT64 { leaf.kind = .timestamp; leaf.digits = f.converted == 9 ? 3 : 6; leaf.utc = true }
        case 11, 12, 13, 14: if t == INT32 || t == INT64 { leaf.kind = .unsigned }
        default: break
        }
    }

    static func decimal(_ leaf: Leaf, _ type: Int, _ scale: Int) {
        if (type == INT32 || type == INT64 || type == BYTE_ARRAY || type == FIXED) && scale >= 0 && scale <= 1000 { leaf.kind = .decimal; leaf.scale = scale }
    }

    static func unit(_ time: [Int: Thrift]) throws -> Int {
        guard let unit = try object(time, 2) else { return 0 }
        return unit[1] != nil ? 3 : unit[2] != nil ? 6 : unit[3] != nil ? 9 : 0
    }

    static func isList(_ f: Field) -> Bool { if let l = f.logical { return l[3] != nil }; return f.converted == 3 }
    static func isMap(_ f: Field) -> Bool { if let l = f.logical { return l[2] != nil }; return f.converted == 1 || f.converted == 2 }

    // A field as it appears in its parent: a repeated field is a list of its values, which are never null.
    static func value(_ f: Field) -> Node {
        if f.repetition == REPEATED {
            let element = inner(f)
            let node = Node()
            node.kind = 2; node.key = str(f.name); node.repLevel = f.rep; node.repDef = f.def; node.first = element.first; node.count = element.count; node.children = [element]
            return node
        }
        let node = inner(f)
        node.key = str(f.name)
        node.nullDef = f.repetition == OPTIONAL ? f.def : -1
        return node
    }

    // What a field holds, leaving aside whether it is optional or repeated.
    static func inner(_ f: Field) -> Node {
        let node = Node()
        if !f.group { node.kind = 0; node.first = f.leaf!.index; node.count = 1; return node }
        if isList(f) && f.children.count == 1 && f.children[0].repetition == REPEATED {
            let r = f.children[0]
            // Older writers put the element itself in the repeated field (two-level lists); the rules are parquet-format's.
            let twoLevel = !r.group || r.children.count > 1 || r.name == "array" || r.name == f.name + "_tuple"
            let element = twoLevel ? inner(r) : value(r.children[0])
            node.kind = 2; node.repLevel = r.rep; node.repDef = r.def; node.first = element.first; node.count = element.count; node.children = [element]
            return node
        }
        if isMap(f) && f.children.count == 1, f.children[0].repetition == REPEATED, f.children[0].group, f.children[0].children.count == 2 {
            let kv = f.children[0]
            let key = value(kv.children[0]), item = value(kv.children[1])
            node.kind = 3; node.repLevel = kv.rep; node.repDef = kv.def; node.first = key.first; node.count = key.count + item.count; node.children = [key, item]
            return node
        }
        let fields = f.children.map(value)
        node.kind = 1; node.first = fields[0].first; node.count = fields.reduce(0) { $0 + $1.count }; node.children = fields
        return node
    }

    // MARK: rows

    // Writes the value of one node for the entries from[c] ..< to[c] of each leaf c beneath it.
    static func write(_ line: inout String, _ node: Node, _ leaves: [Leaf], _ from: [Int], _ to: [Int]) throws {
        let first = leaves[node.first]
        let at = from[node.first]
        if at >= to[node.first] { throw damaged("its nested columns do not agree") }
        let def = Int(first.def[at])
        if node.nullDef >= 0 && def < node.nullDef { line += "null"; return }
        switch node.kind {
        case 0:
            line += first.cells[at] ?? "null"
            return
        case 1:
            line += "{"
            for i in node.children.indices {
                if i > 0 { line += "," }
                line += node.children[i].key
                line += ":"
                try write(&line, node.children[i], leaves, from, to)
            }
            line += "}"
            return
        default: break
        }
        if def < node.repDef { line += "[]"; return }
        line += "["
        var cursor = from, subFrom = from, subTo = to
        var firstElement = true
        let range = node.first..<node.first + node.count
        while cursor[node.first] < to[node.first] {
            // An element runs until the next entry repeated at this list's level.
            for c in range {
                if cursor[c] >= to[c] { throw damaged("its nested columns do not agree") }
                var end = cursor[c] + 1
                let rep = leaves[c].rep
                while end < to[c] && Int(rep[end]) > node.repLevel { end += 1 }
                subFrom[c] = cursor[c]; subTo[c] = end
            }
            if !firstElement { line += "," }
            firstElement = false
            if node.kind == 2 { try write(&line, node.children[0], leaves, subFrom, subTo) }
            else {
                line += "{\"key\":"; try write(&line, node.children[0], leaves, subFrom, subTo)
                line += ",\"value\":"; try write(&line, node.children[1], leaves, subFrom, subTo)
                line += "}"
            }
            for c in range { cursor[c] = subTo[c] }
        }
        for c in range where cursor[c] != to[c] { throw damaged("its nested columns do not agree") }
        line += "]"
    }

    // MARK: column chunks and pages

    // Reads the pages of one column chunk until it holds `need` whole rows, then notes where each row starts.
    func chunk(_ leaf: Leaf, _ meta: [Int: Thrift], _ need: Int) throws {
        let codec = try Self.int32(meta, 4) ?? 0
        if !(codec == 0 || codec == 1 || codec == 2 || codec == 6) {
            throw Self.unsupported(codec == 3 ? "LZO compression" : codec == 4 ? "Brotli compression" : codec == 5 || codec == 7 ? "LZ4 compression" : "compression codec \(codec)")
        }
        guard var start = try Self.int(meta, 9) else { throw Self.damaged("a column has no data offset") }
        if let dictionaryAt = try Self.int(meta, 11), dictionaryAt > 0 && dictionaryAt < start { start = dictionaryAt }
        guard let size = try Self.int(meta, 7) else { throw Self.damaged("a column has no size") }
        if start < 4 || size < 0 || start > footerStart || size > footerStart - start { throw Self.damaged("a column lies outside the file") }
        var pos = start
        let end = start + size
        var dictionary: [String]?
        var rows = 0
        while pos < end && (rows < need || (leaf.maxRep > 0 && rows == need)) {
            let (header, headerLength) = try pageHeader(pos, end)
            pos += Int64(headerLength)
            guard let type = try Self.int32(header, 1) else { throw Self.damaged("a page has no type") }
            guard let full = try Self.int32(header, 2) else { throw Self.damaged("a page has no size") }
            guard let packed = try Self.int32(header, 3) else { throw Self.damaged("a page has no size") }
            if full < 0 || packed < 0 || Int64(packed) > end - pos { throw Self.damaged("a page is larger than its column") }
            let body = pos
            pos += Int64(packed)
            if type == 1 { continue } // index pages are not needed
            if type == 2 {
                if dictionary != nil || !leaf.def.isEmpty { throw Self.damaged("a dictionary page is out of place") }
                guard let dh = try Self.object(header, 7) else { throw Self.damaged("a dictionary page has no header") }
                guard let n = try Self.int32(dh, 1) else { throw Self.damaged("a dictionary page has no count") }
                let encoding = try Self.int32(dh, 2) ?? 0
                if !(encoding == 0 || encoding == 2) { throw Self.unsupported("\(Self.feature(encoding)) for dictionary pages") }
                if n < 0 { throw Self.damaged("a dictionary page has a negative count") }
                try count(Int64(n))
                let data = try unpack(codec, body, packed, full)
                var entries = [String](repeating: "", count: n)
                try Self.plain(leaf, data, 0, data.count, n, &entries)
                dictionary = entries
                continue
            }
            if type != 0 && type != 3 { throw Self.damaged("a page has unknown type \(type)") }
            var count: Int, valueEncoding: Int, values: [UInt8], at: Int
            var rep: [Int] = [], def: [Int] = []
            if type == 0 {
                guard let dh = try Self.object(header, 5) else { throw Self.damaged("a data page has no header") }
                guard let n = try Self.int32(dh, 1) else { throw Self.damaged("a data page has no count") }
                guard let e = try Self.int32(dh, 2) else { throw Self.damaged("a data page has no encoding") }
                count = n; valueEncoding = e
                if count < 0 { throw Self.damaged("a data page has a negative count") }
                try self.count(Int64(count))
                values = try unpack(codec, body, packed, full)
                at = 0
                rep = [Int](repeating: 0, count: count); def = [Int](repeating: 0, count: count)
                if leaf.maxRep > 0 { at = try Self.levelsV1(values, at, try Self.int32(dh, 4) ?? 3, leaf.maxRep, &rep) }
                if leaf.maxDef > 0 { at = try Self.levelsV1(values, at, try Self.int32(dh, 3) ?? 3, leaf.maxDef, &def) }
            } else {
                guard let dh = try Self.object(header, 8) else { throw Self.damaged("a data page has no header") }
                guard let n = try Self.int32(dh, 1) else { throw Self.damaged("a data page has no count") }
                guard let e = try Self.int32(dh, 4) else { throw Self.damaged("a data page has no encoding") }
                count = n; valueEncoding = e
                let defLength = try Self.int32(dh, 5) ?? 0, repLength = try Self.int32(dh, 6) ?? 0
                let compressed = try Self.bool(dh, 7) ?? true
                if count < 0 || defLength < 0 || repLength < 0 || defLength + repLength > packed || defLength + repLength > full { throw Self.damaged("a page's levels do not fit in it") }
                try self.count(Int64(count))
                try budget(Int64(full))
                let raw = try readAt(body, packed)
                rep = [Int](repeating: 0, count: count); def = [Int](repeating: 0, count: count)
                if leaf.maxRep > 0 { try Self.hybrid(raw, 0, repLength, Self.bitWidth(leaf.maxRep), count, &rep, Int64(leaf.maxRep)) }
                if leaf.maxDef > 0 { try Self.hybrid(raw, repLength, repLength + defLength, Self.bitWidth(leaf.maxDef), count, &def, Int64(leaf.maxDef)) }
                let levels = repLength + defLength
                if compressed && codec != 0 { values = try Self.decompress(codec, Array(raw[levels...]), full - levels) }
                else if packed == full { values = Array(raw[levels...]) }
                else { throw Self.damaged("a page is not the size its header says") }
                at = 0
            }
            var present = 0
            for d in def where d == leaf.maxDef { present += 1 }
            var cells = [String](repeating: "", count: present)
            try Self.decode(leaf, valueEncoding, values, at, values.count, present, dictionary, &cells)
            var next = 0
            leaf.rep.reserveCapacity(leaf.rep.count + count); leaf.def.reserveCapacity(leaf.def.count + count); leaf.cells.reserveCapacity(leaf.cells.count + count)
            for i in 0..<count {
                if leaf.def.isEmpty && rep[i] != 0 { throw Self.damaged("a column does not start at a row") }
                if rep[i] == 0 { rows += 1 }
                leaf.rep.append(UInt8(rep[i])); leaf.def.append(UInt8(def[i]))
                if def[i] == leaf.maxDef { leaf.cells.append(cells[next]); next += 1 } else { leaf.cells.append(nil) }
            }
        }
        if rows < need { throw Self.damaged("a column has fewer rows than its row group") }
        // Note where each of the first `need` rows starts; the entries after them are not needed.
        var starts = [Int](repeating: 0, count: need + 1)
        var found = 0, cut = leaf.rep.count
        for i in leaf.rep.indices where leaf.rep[i] == 0 {
            if found == need { cut = i; break }
            starts[found] = i; found += 1
        }
        starts[need] = cut
        leaf.starts = starts
    }

    func count(_ n: Int64) throws {
        if n > DatasetSources.maxParquetValues - values { throw ParquetError(.values, "") }
        values += n
    }

    func budget(_ bytes: Int64) throws {
        if bytes > DatasetSources.maxParquetUnpackedBytes - unpacked { throw ParquetError(.unpacked, "") }
        unpacked += bytes
    }

    // A page header's length is only known once it is parsed, so it is parsed from a window that grows until it fits.
    func pageHeader(_ pos: Int64, _ end: Int64) throws -> ([Int: Thrift], Int) {
        var window = Int(min(end - pos, 1 << 16))
        while true {
            let bytes = try readAt(pos, window)
            do { var reader = Compact(bytes); let header = try reader.object(0); return (header, reader.pos) }
            catch is CompactEnd {
                if Int64(window) >= end - pos { throw Self.damaged("a page header is cut short") }
                if window >= Self.maxHeaderBytes { throw Self.unsupported("a page header over 16 MiB") }
                window = Int(min(min(end - pos, Int64(Self.maxHeaderBytes)), Int64(window) * 4))
            }
        }
    }

    func unpack(_ codec: Int, _ at: Int64, _ packed: Int, _ full: Int) throws -> [UInt8] {
        try budget(Int64(full))
        let raw = try readAt(at, packed)
        if codec == 0 {
            if packed == full { return raw }
            throw Self.damaged("a page is not the size its header says")
        }
        return try Self.decompress(codec, raw, full)
    }

    // The unpacked size comes from the page header; it is checked against what the packed data says before the output is
    // made, so a damaged header cannot make a large buffer for nothing.
    static func decompress(_ codec: Int, _ input: [UInt8], _ full: Int) throws -> [UInt8] {
        if full < 0 { throw damaged("a page has a negative size") }
        if input.isEmpty && full == 0 { return [] }
        switch codec {
        case 1:
            var p = 0
            if try varint(input, &p, input.count) != UInt64(full) { throw damaged("a snappy page does not unpack to the size its header says") }
            var output = [UInt8](repeating: 0, count: full)
            try snappy(input, p, &output)
            return output
        case 2:
            let output: [UInt8]
            do { output = try Inflate.gunzip(input, limit: full) }
            catch let error as InflateError {
                if error.detail == "too long" { throw damaged("a page does not unpack to the size its header says") }
                throw damaged("a gzip page is broken")
            }
            if output.count != full { throw damaged("a page does not unpack to the size its header says") }
            return output
        default:
            if let declared = Zstd.declaredSize(input), declared != UInt64(full) { throw damaged("a page does not unpack to the size its header says") }
            let output: [UInt8]
            do { output = try Zstd.decompress(input, limit: full) }
            catch { throw damaged("a zstd page is broken or unpacks to more than its header says") }
            if output.count != full { throw damaged("a page does not unpack to the size its header says") }
            return output
        }
    }

    // Snappy's raw block format, after its unpacked length: literals and copies of earlier output.
    static func snappy(_ input: [UInt8], _ start: Int, _ output: inout [UInt8]) throws {
        var p = start, o = 0
        while p < input.count {
            let tag = Int(input[p]); p += 1
            var length: Int, offset: Int
            switch tag & 3 {
            case 0:
                length = tag >> 2
                if length >= 60 {
                    let extra = length - 59
                    if extra > input.count - p { throw damaged("a snappy page is cut short") }
                    length = 0
                    for i in 0..<extra { length |= Int(input[p + i]) << (8 * i) }
                    p += extra
                }
                length += 1
                if length > input.count - p || length > output.count - o { throw damaged("a snappy page is broken") }
                output.replaceSubrange(o..<o + length, with: input[p..<p + length])
                p += length; o += length
                continue
            case 1:
                if p >= input.count { throw damaged("a snappy page is cut short") }
                length = 4 + ((tag >> 2) & 7); offset = ((tag >> 5) << 8) | Int(input[p]); p += 1
            case 2:
                if 2 > input.count - p { throw damaged("a snappy page is cut short") }
                length = (tag >> 2) + 1; offset = Int(input[p]) | Int(input[p + 1]) << 8; p += 2
            default:
                if 4 > input.count - p { throw damaged("a snappy page is cut short") }
                length = (tag >> 2) + 1; offset = Int(input[p]) | Int(input[p + 1]) << 8 | Int(input[p + 2]) << 16 | Int(input[p + 3]) << 24; p += 4
            }
            if offset == 0 || offset > o || length > output.count - o { throw damaged("a snappy page is broken") }
            for _ in 0..<length { output[o] = output[o - offset]; o += 1 }
        }
        if o != output.count { throw damaged("a snappy page does not unpack to the size its header says") }
    }

    // MARK: levels and values

    static func bitWidth(_ max: Int) -> Int { var width = 0, m = max; while m > 0 { width += 1; m >>= 1 }; return width }

    // Version 1 pages prefix each level run with its length in 4 bytes.
    static func levelsV1(_ page: [UInt8], _ at: Int, _ encoding: Int, _ max: Int, _ output: inout [Int]) throws -> Int {
        if encoding != 3 { throw unsupported("\(feature(encoding)) for levels") }
        if 4 > page.count - at { throw damaged("levels are cut short") }
        let length = Int(le32(page, at))
        if length > page.count - at - 4 { throw damaged("levels are cut short") }
        try hybrid(page, at + 4, at + 4 + length, bitWidth(max), output.count, &output, Int64(max))
        return at + 4 + length
    }

    // The RLE / bit-packed hybrid: runs of one repeated value, and groups of 8 values packed least significant bit first.
    static func hybrid(_ data: [UInt8], _ lo: Int, _ hi: Int, _ width: Int, _ count: Int, _ output: inout [Int], _ max: Int64) throws {
        var p = lo, n = 0
        while n < count {
            if p >= hi { throw damaged("levels or indices are cut short") }
            let header = try varint(data, &p, hi)
            if header & 1 == 0 {
                let run = header >> 1, bytes = (width + 7) / 8
                if bytes > hi - p { throw damaged("levels or indices are cut short") }
                var value: UInt64 = 0
                for i in 0..<bytes { value |= UInt64(data[p + i]) << (8 * UInt64(i)) }
                p += bytes
                if value > UInt64(max) { throw damaged("a level or index is out of range") }
                let take = run > UInt64(count - n) ? count - n : Int(run)
                for _ in 0..<take { output[n] = Int(value); n += 1 }
            } else {
                let groups = header >> 1
                let take = groups > UInt64(count - n) / 8 + 1 ? count - n : Int(min(UInt64(count - n), groups * 8))
                let bit = p * 8
                for i in 0..<take {
                    let value = try bits(data, 0, hi, bit + i * width, width)
                    if value > UInt64(max) { throw damaged("a level or index is out of range") }
                    output[n] = Int(value); n += 1
                }
                let runBytes = groups > UInt64(hi - lo) ? UInt64.max : groups * UInt64(width)
                p = runBytes >= UInt64(hi - p) ? hi : p + Int(runBytes)
            }
        }
    }

    // Reads `width` bits (at most 64) starting at bit `offset` after `base`, least significant bit first; bytes from `end` on are not there.
    static func bits(_ data: [UInt8], _ base: Int, _ end: Int, _ offset: Int, _ width: Int) throws -> UInt64 {
        if width == 0 { return 0 }
        let first = base + (offset >> 3), last = base + ((offset + width - 1) >> 3)
        if last >= end { throw damaged("packed values are cut short") }
        let shift = offset & 7
        var value = UInt64(data[first] >> UInt8(shift))
        var filled = 8 - shift
        if first < last {
            for i in first + 1...last { value |= UInt64(data[i]) << UInt64(filled); filled += 8 }
        }
        return width == 64 ? value : value & ((1 << UInt64(width)) - 1)
    }

    static func varint(_ data: [UInt8], _ p: inout Int, _ end: Int) throws -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<10 {
            if p >= end { throw damaged("a number is cut short") }
            let b = data[p]; p += 1
            value |= UInt64(b & 0x7F) << UInt64(7 * i)
            if b & 0x80 == 0 { return value }
        }
        throw damaged("a number is too long")
    }

    static func zigzag(_ v: UInt64) -> Int64 { Int64(bitPattern: v >> 1) ^ -Int64(bitPattern: v & 1) }

    static func encodingName(_ encoding: Int) -> String {
        switch encoding {
        case 0: return "PLAIN"; case 1: return "GROUP_VAR_INT"; case 2: return "PLAIN_DICTIONARY"; case 3: return "RLE"; case 4: return "BIT_PACKED"
        case 5: return "DELTA_BINARY_PACKED"; case 6: return "DELTA_LENGTH_BYTE_ARRAY"; case 7: return "DELTA_BYTE_ARRAY"; case 8: return "RLE_DICTIONARY"
        case 9: return "BYTE_STREAM_SPLIT"; default: return ""
        }
    }

    static func feature(_ encoding: Int) -> String {
        let name = encodingName(encoding)
        return name.isEmpty ? "an unknown encoding (\(encoding))" : "the \(name) encoding"
    }

    static func typeName(_ type: Int) -> String {
        switch type {
        case BOOLEAN: return "BOOLEAN"; case INT32: return "INT32"; case INT64: return "INT64"; case INT96: return "INT96"
        case FLOAT: return "FLOAT"; case DOUBLE: return "DOUBLE"; case BYTE_ARRAY: return "BYTE_ARRAY"; default: return "FIXED_LEN_BYTE_ARRAY"
        }
    }

    static func width(_ leaf: Leaf) -> Int {
        switch leaf.type { case INT32, FLOAT: return 4; case INT64, DOUBLE: return 8; case INT96: return 12; default: return leaf.length }
    }

    static func le32(_ d: [UInt8], _ at: Int) -> UInt32 { UInt32(d[at]) | UInt32(d[at + 1]) << 8 | UInt32(d[at + 2]) << 16 | UInt32(d[at + 3]) << 24 }
    static func le64(_ d: [UInt8], _ at: Int) -> UInt64 { UInt64(le32(d, at)) | UInt64(le32(d, at + 4)) << 32 }

    // Decodes `count` present values of one page into their JSON text.
    static func decode(_ leaf: Leaf, _ encoding: Int, _ data: [UInt8], _ start: Int, _ end: Int, _ count: Int, _ dictionary: [String]?, _ output: inout [String]) throws {
        if count == 0 { return }
        var p = start
        func wrong() -> ParquetError { unsupported("\(feature(encoding)) for \(typeName(leaf.type)) values") }
        switch encoding {
        case 0:
            try plain(leaf, data, p, end, count, &output)
        case 2, 8:
            guard let dictionary else { throw damaged("a page uses a dictionary its column does not have") }
            if p >= end { throw damaged("dictionary indices are cut short") }
            let width = Int(data[p])
            if width > 32 { throw damaged("dictionary indices are wider than 32 bits") }
            var indices = [Int](repeating: 0, count: count)
            try hybrid(data, p + 1, end, width, count, &indices, Int64(Int32.max))
            for i in 0..<count {
                if indices[i] >= dictionary.count { throw damaged("a dictionary index is out of range") }
                output[i] = dictionary[indices[i]]
            }
        case 3:
            if leaf.type != BOOLEAN { throw wrong() }
            if 4 > end - p { throw damaged("values are cut short") }
            let length = Int(le32(data, p))
            if length > end - p - 4 { throw damaged("values are cut short") }
            var bits = [Int](repeating: 0, count: count)
            try hybrid(data, p + 4, p + 4 + length, 1, count, &bits, 1)
            for i in 0..<count { output[i] = bits[i] != 0 ? "true" : "false" }
        case 5:
            if leaf.type != INT32 && leaf.type != INT64 { throw wrong() }
            let numbers = try deltaBinary(data, &p, end, count, leaf.type == INT32)
            for i in 0..<count {
                let x = UInt64(bitPattern: numbers[i])
                let buffer = (0..<(leaf.type == INT32 ? 4 : 8)).map { UInt8(truncatingIfNeeded: x >> (8 * UInt64($0))) }
                output[i] = try json(leaf, buffer, 0, buffer.count)
            }
        case 6:
            if leaf.type != BYTE_ARRAY { throw wrong() }
            let lengths = try deltaBinary(data, &p, end, count, true)
            for i in 0..<count {
                if lengths[i] < 0 || lengths[i] > Int64(end - p) { throw damaged("values are cut short") }
                output[i] = try json(leaf, data, p, Int(lengths[i]))
                p += Int(lengths[i])
            }
        case 7:
            if leaf.type != BYTE_ARRAY && leaf.type != FIXED { throw wrong() }
            let prefixes = try deltaBinary(data, &p, end, count, true)
            let lengths = try deltaBinary(data, &p, end, count, true)
            var previous: [UInt8] = []
            for i in 0..<count {
                if prefixes[i] < 0 || prefixes[i] > Int64(previous.count) { throw damaged("a shared prefix is longer than the value before it") }
                if lengths[i] < 0 || lengths[i] > Int64(end - p) { throw damaged("values are cut short") }
                let prefix = Int(prefixes[i]), length = Int(lengths[i])
                var value = Array(previous[0..<prefix])
                value.append(contentsOf: data[p..<p + length])
                p += length
                if leaf.type == FIXED && value.count != leaf.length { throw damaged("a fixed-length value has the wrong length") }
                output[i] = try json(leaf, value, 0, value.count)
                previous = value
            }
        case 9:
            if ![FLOAT, DOUBLE, INT32, INT64, FIXED].contains(leaf.type) { throw wrong() }
            let width = Self.width(leaf)
            if width * count > end - p { throw damaged("values are cut short") }
            var value = [UInt8](repeating: 0, count: width)
            for i in 0..<count {
                for b in 0..<width { value[b] = data[p + b * count + i] }
                output[i] = try json(leaf, value, 0, width)
            }
        default:
            throw unsupported(feature(encoding))
        }
    }

    static func plain(_ leaf: Leaf, _ data: [UInt8], _ start: Int, _ end: Int, _ count: Int, _ output: inout [String]) throws {
        var p = start
        if leaf.type == BOOLEAN {
            if (count + 7) / 8 > end - p { throw damaged("values are cut short") }
            for i in 0..<count { output[i] = (data[p + i / 8] >> UInt8(i % 8)) & 1 != 0 ? "true" : "false" }
            return
        }
        if leaf.type == BYTE_ARRAY {
            for i in 0..<count {
                if 4 > end - p { throw damaged("values are cut short") }
                let length = Int(le32(data, p))
                if length > end - p - 4 { throw damaged("values are cut short") }
                output[i] = try json(leaf, data, p + 4, length)
                p += 4 + length
            }
            return
        }
        let width = Self.width(leaf)
        if width * count > end - p { throw damaged("values are cut short") }
        for i in 0..<count { output[i] = try json(leaf, data, p + i * width, width) }
    }

    // DELTA_BINARY_PACKED: a header, the first value, then blocks of a minimum delta, one bit width per miniblock and the
    // miniblocks, each packed to its full size. 32-bit values wrap around as 32-bit integers do.
    static func deltaBinary(_ data: [UInt8], _ p: inout Int, _ end: Int, _ expected: Int, _ is32: Bool) throws -> [Int64] {
        let blockSize = try varint(data, &p, end), miniblocks = try varint(data, &p, end), total = try varint(data, &p, end)
        let first = zigzag(try varint(data, &p, end))
        if blockSize == 0 || blockSize % 128 != 0 || blockSize > 1 << 20 || miniblocks == 0 || blockSize % miniblocks != 0 || blockSize / miniblocks % 32 != 0 {
            throw damaged("a delta-encoded block has an invalid size")
        }
        if total != UInt64(expected) { throw damaged("a delta-encoded run does not hold the values its page says") }
        var result = [Int64](repeating: 0, count: expected)
        if expected == 0 { return result }
        result[0] = is32 ? Int64(Int32(truncatingIfNeeded: first)) : first
        let perMiniblock = Int(blockSize / miniblocks), count = Int(miniblocks)
        var filled = 1
        while filled < expected {
            let minDelta = zigzag(try varint(data, &p, end))
            if count > end - p { throw damaged("a delta-encoded block is cut short") }
            let widths = p
            p += count
            var m = 0
            while m < count && filled < expected {
                let width = Int(data[widths + m])
                if width > (is32 ? 32 : 64) { throw damaged("a delta-encoded miniblock is too wide") }
                let bytes = perMiniblock * width / 8
                if bytes > end - p { throw damaged("a delta-encoded miniblock is cut short") }
                var i = 0
                while i < perMiniblock && filled < expected {
                    let delta = try bits(data, p, p + bytes, i * width, width)
                    let value = UInt64(bitPattern: result[filled - 1]) &+ UInt64(bitPattern: minDelta) &+ delta
                    result[filled] = is32 ? Int64(Int32(truncatingIfNeeded: value)) : Int64(bitPattern: value)
                    filled += 1; i += 1
                }
                p += bytes
                m += 1
            }
        }
        return result
    }

    // MARK: values as JSON

    /// One value, in its PLAIN little-endian bytes, as JSON text.
    static func json(_ leaf: Leaf, _ d: [UInt8], _ at: Int, _ length: Int) throws -> String {
        switch leaf.type {
        case BOOLEAN: return d[at] != 0 ? "true" : "false"
        case INT32:
            let x = Int32(bitPattern: le32(d, at))
            switch leaf.kind {
            case .decimal: return str(decimalText(negative: x < 0, magnitude: String(x.magnitude), leaf.scale))
            case .date: return Int64(x) < firstDay || Int64(x) > lastDay ? String(x) : str(dateText(Int64(x)))
            case .time: return timeText(Int64(x), leaf.digits)
            case .unsigned: return String(UInt32(bitPattern: x))
            default: return String(x)
            }
        case INT64:
            let x = Int64(bitPattern: le64(d, at))
            switch leaf.kind {
            case .decimal: return str(decimalText(negative: x < 0, magnitude: String(x.magnitude), leaf.scale))
            case .timestamp: return timestamp(x, leaf.digits, leaf.utc)
            case .time: return timeText(x, leaf.digits)
            case .unsigned: return String(UInt64(bitPattern: x))
            default: return String(x)
            }
        case INT96:
            // Nanoseconds of the day, then the Julian day number; 2440588 is 1970-01-01.
            let nanos = Int64(bitPattern: le64(d, at)), perDay: Int64 = 86_400_000_000_000
            let days = Int64(Int32(bitPattern: le32(d, at + 8))) - 2440588 + floorDiv(nanos, perDay)
            let rest = nanos - floorDiv(nanos, perDay) * perDay
            return days < firstDay || days > lastDay ? "null" : str(clock(days, rest, 9, false))
        case FLOAT: return float(Float(bitPattern: le32(d, at)))
        case DOUBLE: return double(Double(bitPattern: le64(d, at)))
        default: break
        }
        let v = d[at..<at + length]
        switch leaf.kind {
        case .decimal:
            if length > maxDecimalBytes { throw damaged("a decimal value is wider than 32 bytes") }
            return str(bigDecimal(Array(v), leaf.scale))
        case .string: return str(String(decoding: v, as: UTF8.self))
        case .uuid:
            let hex = v.map { String(format: "%02x", $0) }.joined()
            let h = Array(hex)
            return str(String(h[0..<8]) + "-" + String(h[8..<12]) + "-" + String(h[12..<16]) + "-" + String(h[16..<20]) + "-" + String(h[20...]))
        case .float16: return float(half(UInt16(d[at]) | UInt16(d[at + 1]) << 8))
        default: return str(Data(v).base64EncodedString())
        }
    }

    /// IEEE half precision to single, exactly (every half is a float).
    static func half(_ h: UInt16) -> Float {
        let sign: Float = h & 0x8000 != 0 ? -1 : 1
        let exponent = Int((h >> 10) & 0x1F), fraction = Float(h & 0x3FF)
        if exponent == 0 { return sign * fraction * Float(sign: .plus, exponent: -24, significand: 1) }
        if exponent == 31 { return fraction == 0 ? sign * .infinity : .nan }
        return sign * (1 + fraction / 1024) * Float(sign: .plus, exponent: exponent - 15, significand: 1)
    }

    /// A big-endian two's complement integer of up to 32 bytes as decimal text with `scale` digits after the point.
    static func bigDecimal(_ bytes: [UInt8], _ scale: Int) -> String {
        if bytes.isEmpty { return decimalText(negative: false, magnitude: "0", scale) }
        var magnitude = bytes
        let negative = bytes[0] & 0x80 != 0
        if negative {
            // Two's complement: invert and add one.
            var carry = 1
            for i in stride(from: magnitude.count - 1, through: 0, by: -1) {
                let v = Int(~magnitude[i]) + carry
                magnitude[i] = UInt8(v & 0xFF); carry = v >> 8
            }
        }
        // Repeated division by 10 gives the digits, least significant first.
        var digits: [UInt8] = []
        var number = magnitude
        while let firstNonZero = number.firstIndex(where: { $0 != 0 }) {
            number = Array(number[firstNonZero...])
            var remainder = 0
            for i in number.indices {
                let v = remainder << 8 | Int(number[i])
                number[i] = UInt8(v / 10); remainder = v % 10
            }
            digits.append(UInt8(remainder) + 0x30)
        }
        let text = digits.isEmpty ? "0" : String(decoding: digits.reversed(), as: UTF8.self)
        return decimalText(negative: negative && text != "0", magnitude: text, scale)
    }

    static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 { let q = a / b; return a % b < 0 ? q - 1 : q }

    static func power(_ digits: Int) -> Int64 { var p: Int64 = 1; for _ in 0..<digits { p *= 10 }; return p }

    static func pad(_ value: Int64, _ width: Int) -> String {
        let s = String(value)
        return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
    }

    static func timestamp(_ x: Int64, _ digits: Int, _ utc: Bool) -> String {
        let perDay = 86400 * power(digits), days = floorDiv(x, perDay)
        if days < firstDay || days > lastDay { return String(x) }
        return str(clock(days, x - days * perDay, digits, utc))
    }

    static func timeText(_ x: Int64, _ digits: Int) -> String {
        let perSecond = power(digits)
        if x < 0 || x >= 86400 * perSecond { return String(x) }
        let seconds = x / perSecond
        return str("\(pad(seconds / 3600, 2)):\(pad(seconds / 60 % 60, 2)):\(pad(seconds % 60, 2)).\(pad(x % perSecond, digits))")
    }

    static func clock(_ days: Int64, _ rest: Int64, _ digits: Int, _ utc: Bool) -> String {
        let perSecond = power(digits), seconds = rest / perSecond
        return "\(dateText(days))T\(pad(seconds / 3600, 2)):\(pad(seconds / 60 % 60, 2)):\(pad(seconds % 60, 2)).\(pad(rest % perSecond, digits))\(utc ? "Z" : "")"
    }

    // Days since 1970-01-01 to a proleptic Gregorian date (Howard Hinnant's civil_from_days).
    static func dateText(_ days: Int64) -> String {
        let z = days + 719468
        let era = (z >= 0 ? z : z - 146096) / 146097, doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365, doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153, day = doy - (153 * mp + 2) / 5 + 1, month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))"
    }

    static func decimalText(negative: Bool, magnitude: String, _ scale: Int) -> String {
        var digits = magnitude
        if scale > 0 {
            if digits.count < scale + 1 { digits = String(repeating: "0", count: scale + 1 - digits.count) + digits }
            let cut = digits.index(digits.endIndex, offsetBy: -scale)
            digits = digits[..<cut] + "." + digits[cut...]
        }
        return negative ? "-" + digits : digits
    }

    static func double(_ x: Double) -> String {
        if x.isNaN { return "\"NaN\"" }
        if x.isInfinite { return x < 0 ? "\"-Infinity\"" : "\"Infinity\"" }
        if x == 0 { return x.sign == .minus ? "-0" : "0" }
        return shortest(x.description)
    }

    static func float(_ x: Float) -> String {
        if x.isNaN { return "\"NaN\"" }
        if x.isInfinite { return x < 0 ? "\"-Infinity\"" : "\"Infinity\"" }
        if x == 0 { return x.sign == .minus ? "-0" : "0" }
        return shortest(x.description)
    }

    /// Rewrites a shortest round-trip number (any notation) the way ECMAScript's Number::toString does: digits k, point
    /// position n; plain when -6 < n <= 21, otherwise d.ddde±x.
    static func shortest(_ input: String) -> String {
        var text = Substring(input)
        let negative = text.hasPrefix("-")
        if negative { text = text.dropFirst() }
        var exponent = 0
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            exponent = Int(text[text.index(after: e)...].replacingOccurrences(of: "+", with: "")) ?? 0
            text = text[..<e]
        }
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let whole = String(parts[0]), fraction = parts.count > 1 ? String(parts[1]) : ""
        var digits = Array(whole + fraction)
        var n = whole.count + exponent
        while digits.count > 1 && digits[0] == "0" { digits.removeFirst(); n -= 1 }
        while let last = digits.last, last == "0", digits.count > 0 { digits.removeLast() }
        let k = digits.count, d = String(digits)
        var result: String
        if k <= n && n <= 21 { result = d + String(repeating: "0", count: n - k) }
        else if 0 < n && n <= 21 { result = String(digits[0..<n]) + "." + String(digits[n...]) }
        else if -6 < n && n <= 0 { result = "0." + String(repeating: "0", count: -n) + d }
        else { result = (k == 1 ? d : String(digits[0]) + "." + String(digits[1...])) + "e" + (n - 1 < 0 ? "-" : "+") + String(abs(n - 1)) }
        return negative ? "-" + result : result
    }

    /// A JSON string: quote, backslash and control characters escaped, everything else as it is.
    static func str(_ s: String) -> String {
        var b = "\""
        b.reserveCapacity(s.utf8.count + 2)
        for c in s.unicodeScalars {
            switch c {
            case "\"": b += "\\\""
            case "\\": b += "\\\\"
            case "\u{08}": b += "\\b"
            case "\u{0C}": b += "\\f"
            case "\n": b += "\\n"
            case "\r": b += "\\r"
            case "\t": b += "\\t"
            default:
                if c.value < 0x20 { b += "\\u00" + String(format: "%02x", c.value) } else { b.unicodeScalars.append(c) }
            }
        }
        b += "\""
        return b
    }

    // MARK: Thrift metadata

    static func int(_ s: [Int: Thrift], _ id: Int) throws -> Int64? {
        guard let v = s[id] else { return nil }
        guard case let .int(x) = v else { throw damaged("its metadata has a field of the wrong type") }
        return x
    }
    static func int32(_ s: [Int: Thrift], _ id: Int) throws -> Int? {
        guard let v = try int(s, id) else { return nil }
        guard v >= Int64(Int32.min) && v <= Int64(Int32.max) else { throw damaged("its metadata has a number out of range") }
        return Int(v)
    }
    static func bool(_ s: [Int: Thrift], _ id: Int) throws -> Bool? {
        guard let v = s[id] else { return nil }
        guard case let .bool(x) = v else { throw damaged("its metadata has a field of the wrong type") }
        return x
    }
    static func bytes(_ s: [Int: Thrift], _ id: Int) throws -> [UInt8]? {
        guard let v = s[id] else { return nil }
        guard case let .binary(x) = v else { throw damaged("its metadata has a field of the wrong type") }
        return x
    }
    static func list(_ s: [Int: Thrift], _ id: Int) throws -> [Thrift]? {
        guard let v = s[id] else { return nil }
        guard case let .list(x) = v else { throw damaged("its metadata has a field of the wrong type") }
        return x
    }
    static func object(_ s: [Int: Thrift], _ id: Int) throws -> [Int: Thrift]? {
        guard let v = s[id] else { return nil }
        guard case let .object(x) = v else { throw damaged("its metadata has a field of the wrong type") }
        return x
    }

    struct CompactEnd: Error {}

    /// Thrift's compact protocol, read without a schema: a structure is a map from field id to value; integers are Int64,
    /// binary is bytes, lists and sets are lists, maps are a list of keys and values.
    struct Compact {
        let data: [UInt8]
        var pos = 0

        init(_ data: [UInt8]) { self.data = data }

        mutating func next() throws -> UInt8 {
            guard pos < data.count else { throw CompactEnd() }
            pos += 1
            return data[pos - 1]
        }

        mutating func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<10 {
                let b = try next()
                value |= UInt64(b & 0x7F) << UInt64(7 * i)
                if b & 0x80 == 0 { return value }
            }
            throw ParquetReader.damaged("a number in its metadata is too long")
        }

        mutating func zigzag() throws -> Int64 { ParquetReader.zigzag(try varint()) }

        mutating func object(_ depth: Int) throws -> [Int: Thrift] {
            if depth > ParquetReader.maxDepth { throw ParquetReader.damaged("its metadata is nested too deeply") }
            var fields: [Int: Thrift] = [:]
            var last = 0
            while true {
                let header = try next()
                if header == 0 { return fields }
                let type = Int(header & 0x0F), delta = Int(header >> 4)
                if delta == 0 {
                    let id = try zigzag()
                    if id < Int64(Int16.min) || id > Int64(Int16.max) { throw ParquetReader.damaged("its metadata has a field id out of range") }
                    last = Int(id)
                } else { last += delta }
                fields[last] = type == 1 ? .bool(true) : type == 2 ? .bool(false) : try value(type, depth)
            }
        }

        mutating func value(_ type: Int, _ depth: Int) throws -> Thrift {
            switch type {
            case 3: return .int(Int64(Int8(bitPattern: try next())))
            case 4, 5, 6: return .int(try zigzag())
            case 7:
                guard data.count - pos >= 8 else { throw CompactEnd() }
                let bits = ParquetReader.le64(data, pos)
                pos += 8
                return .double(Double(bitPattern: bits))
            case 8:
                let n = try varint()
                guard n <= UInt64(data.count - pos) else { throw CompactEnd() }
                let bytes = Array(data[pos..<pos + Int(n)])
                pos += Int(n)
                return .binary(bytes)
            case 9, 10:
                if depth >= ParquetReader.maxDepth { throw ParquetReader.damaged("its metadata is nested too deeply") }
                let header = try next()
                var n = UInt64(header >> 4)
                let element = Int(header & 0x0F)
                if n == 15 { n = try varint() }
                // Every element takes at least one byte, so a longer list cannot fit.
                guard n <= UInt64(data.count - pos) else { throw CompactEnd() }
                var list: [Thrift] = []
                list.reserveCapacity(Int(n))
                for _ in 0..<Int(n) { list.append(try self.element(element, depth + 1)) }
                return .list(list)
            case 11:
                if depth >= ParquetReader.maxDepth { throw ParquetReader.damaged("its metadata is nested too deeply") }
                let n = try varint()
                var list: [Thrift] = []
                if n == 0 { return .list(list) }
                guard n <= UInt64(data.count - pos) else { throw CompactEnd() }
                let types = try next()
                for _ in 0..<Int(n) { list.append(try element(Int(types >> 4), depth + 1)); list.append(try element(Int(types & 0x0F), depth + 1)) }
                return .list(list)
            case 12: return .object(try object(depth + 1))
            default: throw ParquetReader.damaged("its metadata has a value of unknown type")
            }
        }

        // Inside lists and maps a boolean is one byte, 1 for true.
        mutating func element(_ type: Int, _ depth: Int) throws -> Thrift {
            type == 1 || type == 2 ? .bool(try next() == 1) : try value(type, depth)
        }
    }
}

extension SourceValue {
    /// The cell as compact JSON text, as JsonElement.GetRawText gives it for cells read from Parquet.
    public var rawJSON: String {
        switch self {
        case .undefined, .null: return "null"
        case let .bool(b): return b ? "true" : "false"
        case let .string(s): return ParquetReader.str(s)
        case let .number(raw): return raw
        case let .array(_, raw), let .object(_, raw): return String(raw)
        }
    }
}
