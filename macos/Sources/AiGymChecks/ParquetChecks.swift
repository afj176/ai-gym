import AiGymCore
import Foundation

/// AI Gym's own Parquet reader, as windows/tests/AiGym.DatasetChecks/ParquetChecks.cs checks it: every input in
/// shared/tools/FixtureGen/parquet must read exactly as pyarrow reads it (the .pyarrow.jsonl sidecars), large files are cut
/// at 200,000 rows, what is not supported is refused with its name, and damaged files are refused without crashing or hanging.
enum ParquetChecks {
    static func run(repo: URL, scratch: URL, check: (Bool, String) -> Void) throws {
        let inputs = repo.appendingPathComponent("shared/tools/FixtureGen/parquet")
        let files = try FileManager.default.contentsOfDirectory(at: inputs, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "parquet" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        check(files.count >= 14, "the pyarrow Parquet inputs are present")
        for file in files {
            let table = try DatasetSources.read(file)
            let sidecarURL = file.deletingPathExtension().appendingPathExtension("pyarrow.jsonl")
            let sidecar = String(decoding: try Data(contentsOf: sidecarURL), as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let header = try JSONParser.parse(sidecar[0])
            let expectedColumns = (header["columns"]?.array ?? []).compactMap(\.string)
            let lines = table.rows.map { "[" + $0.map(\.rawJSON).joined(separator: ",") + "]" }
            let sha = SHA256.hex(lines.joined(separator: "\n"))
            if let differ = lines.indices.first(where: { $0 + 1 < sidecar.count && lines[$0] != sidecar[$0 + 1] }) {
                print("  \(file.lastPathComponent) row \(differ):\n  AI Gym  \(lines[differ])\n  pyarrow \(sidecar[differ + 1])")
            }
            let fileSha = try SHA256.hex(file: file)
            check(table.columns == expectedColumns && lines.count == header["rows"]?.int && sha == header["sha256"]?.string && !table.truncated
                  && table.format == "Parquet" && table.sha256 == fileSha,
                  "\(file.lastPathComponent) reads exactly as pyarrow reads it")
        }

        // More rows than are read: three row groups of 100,000, cut at 200,000, also across the files of a split.
        let big = scratch.appendingPathComponent("big.parquet")
        try Data(ParquetWriter.flat([("n", false), ("text", true)], (0..<300_000).map { i -> [Any?] in [Int64(i), i % 5 == 0 ? nil : "row \(i)"] }, 100_000, codec: 1)).write(to: big)
        DatasetSources.rowLimit = 200_000
        let cut = try DatasetSources.read(big)
        check(cut.rows.count == DatasetSources.maxParquetRows && cut.truncated && cut.rows.last![0].text == "199999" && cut.rows[5][1].rawJSON == "null" && cut.rows[6][1].text == "row 6",
              "a Parquet file of 300,000 rows is read up to 200,000 and marked as cut short")
        let small = scratch.appendingPathComponent("small.parquet")
        try Data(ParquetWriter.flat([("n", false), ("text", true)], (0..<1000).map { i -> [Any?] in [Int64(i), "x"] }, 400)).write(to: small)
        let parts = try DatasetSources.readParts([small, big], label: "split", origin: "test")
        check(parts.rows.count == DatasetSources.maxParquetRows && parts.truncated && parts.rows[1000][0].text == "0", "the files of a split are read together up to 200,000 rows")
        DatasetSources.rowLimit = DatasetSources.maxRows
        let whole = try DatasetSources.read(small)
        check(whole.rows.count == 1000 && !whole.truncated && whole.columns == ["n", "text"], "a Parquet file of several row groups is read whole")

        // What is not supported is named; the rest of the message tells the user what to do.
        func message(_ name: String, _ bytes: [UInt8]) -> String {
            let url = scratch.appendingPathComponent(name)
            try? Data(bytes).write(to: url)
            do { _ = try DatasetSources.read(url); return "" } catch { return "\(error)" }
        }
        let rows: [[Any?]] = [[Int64(1), "a"], [Int64(2), nil]]
        let columns = [("n", false), ("text", true)]
        check(message("lz4.parquet", ParquetWriter.flat(columns, rows, 10, codec: 5)) == "lz4.parquet could not be read as Parquet. It uses LZ4 compression, which AI Gym does not read. Save it again with pyarrow's defaults, or as JSONL or CSV.", "LZ4 compression is refused by name")
        check(message("lz4raw.parquet", ParquetWriter.flat(columns, rows, 10, codec: 7)).contains("It uses LZ4 compression,"), "LZ4_RAW compression is refused by name")
        check(message("brotli.parquet", ParquetWriter.flat(columns, rows, 10, codec: 4)).contains("It uses Brotli compression,"), "Brotli compression is refused by name")
        check(message("lzo.parquet", ParquetWriter.flat(columns, rows, 10, codec: 3)).contains("It uses LZO compression,"), "LZO compression is refused by name")
        check(message("codec.parquet", ParquetWriter.flat(columns, rows, 10, codec: 42)).contains("It uses compression codec 42,"), "an unknown codec is refused by number")
        check(message("encoding.parquet", ParquetWriter.flat(columns, rows, 10, valueEncoding: 12)).contains("It uses an unknown encoding (12),"), "an unknown encoding is refused by number")
        check(message("bitpacked.parquet", ParquetWriter.flat(columns, rows, 10, levelEncoding: 4)).contains("It uses the BIT_PACKED encoding for levels,"), "BIT_PACKED levels are refused by name")
        check(message("rle-text.parquet", ParquetWriter.flat([("text", true)], [["a"]], 10, valueEncoding: 3)).contains("It uses the RLE encoding for BYTE_ARRAY values,"), "an encoding used on the wrong type is refused by name")
        check(message("crypto.parquet", ParquetWriter.flat(columns, rows, 10, encryptedColumn: true)).contains("It uses encryption,"), "an encrypted column is refused")
        var sealedFooter = ParquetWriter.flat(columns, rows, 10)
        sealedFooter.replaceSubrange(sealedFooter.count - 4..<sealedFooter.count, with: Array("PARE".utf8))
        check(message("sealed.parquet", sealedFooter) == "sealed.parquet could not be read as Parquet. It uses encryption, which AI Gym does not read. Save it again with pyarrow's defaults, or as JSONL or CSV.", "a file with an encrypted footer is refused")
        check(message("other.parquet", ParquetWriter.flat(columns, rows, 10, filePath: "part-2.parquet")).contains("It uses columns kept in another file,"), "columns kept in another file are refused")
        check(message("text.parquet", Array("PAR1 not really".utf8)) == "text.parquet is not a Parquet file.", "a file that is not Parquet is named as such")
        check(message("none.parquet", ParquetWriter.flat(columns, [], 10)) == "none.parquet holds no rows.", "a Parquet file without rows is refused")
        check(XXH64.hash([]) == 0xEF46DB3751D8E999 && XXH64.hash(Array("abc".utf8)) == 0x44BC2CF5AD770999, "XXH64 gives the reference values")
        let checked = message("zstd-sum.parquet", ParquetWriter.flat(columns, rows, 10, codec: 6))
        check(checked.isEmpty, "a zstd page with a content checksum reads")
        check(message("zstd-bad-sum.parquet", ParquetWriter.flat(columns, rows, 10, codec: 6, badChecksum: true))
                == "zstd-bad-sum.parquet could not be read as Parquet. It looks damaged: a zstd page is broken or unpacks to more than its header says.",
              "a zstd page whose content checksum does not match is refused as damaged")
        let wide = (0..<501).map { ("c\($0)", true) }
        check(message("wide.parquet", ParquetWriter.flat(wide, [wide.map { _ -> Any? in "x" }], 10)) == "wide.parquet has more than 500 columns.", "a Parquet file with more than 500 columns is refused")
        let good = ParquetWriter.flat(columns, rows, 10)
        check(message("short.parquet", Array(good[..<(good.count - 30)]) + Array(good[(good.count - 8)...])).hasPrefix("short.parquet could not be read as Parquet. It looks damaged: "), "a damaged file is refused as damaged")

        // The same URL read again after the file changed size.
        let changing = scratch.appendingPathComponent("changing.parquet")
        try Data(ParquetWriter.flat(columns, Array(rows.prefix(1)), 10)).write(to: changing)
        let before = try DatasetSources.read(changing).rows.count
        try Data(ParquetWriter.flat(columns, rows + rows + rows, 10)).write(to: changing)
        check(before == 1 && (try? DatasetSources.read(changing).rows.count) == rows.count * 3, "a Parquet file that changed size is read at its new size")

        // Damaged files: bytes flipped, overwritten or cut, in files of every kind. Each must read or be refused, quickly.
        var random = Random(seed: 20261201)
        var tried = 0, refused = 0
        var failure: String?
        let bases = try files.map { Array(try Data(contentsOf: $0)) }
            + [ParquetWriter.flat(columns, (0..<50).map { i -> [Any?] in [Int64(i), i % 3 == 0 ? nil : "v\(i)"] }, 20, codec: 1)]
        let fuzz = scratch.appendingPathComponent("fuzz.parquet")
        for original in bases {
            var round = 0
            while round < 240 && failure == nil {
                var bytes = original
                switch round % 4 {
                case 0: for _ in 0..<random.next(1, 9) { bytes[random.next(0, bytes.count)] ^= UInt8(random.next(1, 256)) }
                case 1:
                    let at = random.next(4, bytes.count - 8)
                    for k in 0..<16 where at + k < bytes.count - 8 { bytes[at + k] = UInt8(random.next(0, 256)) }
                case 2:
                    let footer = Int(Int32(bitPattern: UInt32(bytes[bytes.count - 8]) | UInt32(bytes[bytes.count - 7]) << 8 | UInt32(bytes[bytes.count - 6]) << 16 | UInt32(bytes[bytes.count - 5]) << 24))
                    let at = bytes.count - 8 - random.next(1, max(2, footer))
                    if at > 4 { bytes[at] = UInt8(random.next(0, 256)) }
                default:
                    let keep = random.next(4, bytes.count - 8)
                    bytes = Array(bytes[..<keep]) + Array(bytes[(bytes.count - 8)...])
                }
                try Data(bytes).write(to: fuzz)
                tried += 1
                let started = Date()
                do { _ = try DatasetSources.read(fuzz) } catch is DatasetError { refused += 1 } catch { failure = "a damaged file threw \(error) (round \(round))" }
                if failure == nil && Date().timeIntervalSince(started) > 20 { failure = "a damaged file took over 20 seconds (round \(round))" }
                round += 1
            }
        }
        if let failure { print("  " + failure) }
        check(failure == nil && refused > tried / 4, "\(tried) damaged Parquet files are read or refused, never crash or hang (\(refused) refused)")
    }

    /// A small deterministic generator (SplitMix64), so the damaged files are the same on every run.
    struct Random {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next(_ low: Int, _ high: Int) -> Int {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            z ^= z >> 31
            return high <= low ? low : low + Int(z % UInt64(high - low))
        }
    }
}

/// Writes small flat Parquet files for the checks: optional INT64 or UTF-8 columns, PLAIN values in version 1 pages,
/// one page per column per row group. The codec is only recorded, except snappy, which is written as literals.
enum ParquetWriter {
    enum Value { case i32(Int32), i64(Int64), text(String), nested([UInt8]), list([Value]) }

    static func flat(_ columns: [(String, Bool)], _ rows: [[Any?]], _ groupSize: Int, codec: Int32 = 0, valueEncoding: Int32 = 0, levelEncoding: Int32 = 3,
                     encryptedColumn: Bool = false, filePath: String? = nil, badChecksum: Bool = false) -> [UInt8] {
        var file: [UInt8] = Array("PAR1".utf8)
        var groups: [Value] = []
        var start = 0
        while start < rows.count {
            let count = min(groupSize, rows.count - start), groupStart = file.count
            var chunks: [Value] = []
            for c in columns.indices {
                var values: [UInt8] = [], defs: [Int] = []
                for r in start..<start + count {
                    let value = rows[r][c]
                    defs.append(value == nil ? 0 : 1)
                    if let n = value as? Int64 { values += le(UInt64(bitPattern: n), 8) }
                    else if let s = value as? String { let b = Array(s.utf8); values += le(UInt64(b.count), 4); values += b }
                }
                // Definition levels as RLE runs of bit width 1, after their 4-byte length.
                var runs: [UInt8] = []
                var i = 0
                while i < defs.count {
                    var j = i
                    while j < defs.count && defs[j] == defs[i] { j += 1 }
                    varint(&runs, UInt64(j - i) << 1); runs.append(UInt8(defs[i])); i = j
                }
                let body = le(UInt64(runs.count), 4) + runs + values
                let packed = codec == 1 ? snappy(body) : codec == 6 ? zstd(body, badChecksum: badChecksum) : body
                let header = object([(1, .i32(0)), (2, .i32(Int32(body.count))), (3, .i32(Int32(packed.count))),
                                     (5, .nested(object([(1, .i32(Int32(count))), (2, .i32(valueEncoding)), (3, .i32(levelEncoding)), (4, .i32(3))])))])
                let offset = Int64(file.count)
                file += header; file += packed
                let meta = object([(1, .i32(columns[c].1 ? 6 : 2)), (2, .list([.i32(0), .i32(3)])), (3, .list([.text(columns[c].0)])), (4, .i32(codec)), (5, .i64(Int64(count))),
                                   (6, .i64(Int64(header.count + body.count))), (7, .i64(Int64(header.count + packed.count))), (9, .i64(offset))])
                var chunk: [(Int, Value)] = [(2, .i64(offset)), (3, .nested(meta))]
                if let filePath { chunk.append((1, .text(filePath))) }
                if encryptedColumn { chunk.append((8, .nested(object([(1, .nested(object([])))])))) }
                chunks.append(.nested(object(chunk)))
            }
            groups.append(.nested(object([(1, .list(chunks)), (2, .i64(Int64(file.count - groupStart))), (3, .i64(Int64(count)))])))
            start += groupSize
        }
        var schema: [Value] = [.nested(object([(4, .text("schema")), (5, .i32(Int32(columns.count)))]))]
        for (name, text) in columns {
            schema.append(.nested(text ? object([(1, .i32(6)), (3, .i32(1)), (4, .text(name)), (6, .i32(0)), (10, .nested(object([(1, .nested(object([])))])))])
                                       : object([(1, .i32(2)), (3, .i32(1)), (4, .text(name))])))
        }
        let footer = object([(1, .i32(1)), (2, .list(schema)), (3, .i64(Int64(rows.count))), (4, .list(groups))])
        file += footer; file += le(UInt64(footer.count), 4); file += Array("PAR1".utf8)
        return file
    }

    static func le(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }

    /// One zstd frame holding the data as a raw block, with its content size and content checksum.
    static func zstd(_ data: [UInt8], badChecksum: Bool) -> [UInt8] {
        let sum = UInt32(truncatingIfNeeded: XXH64.hash(data)) ^ (badChecksum ? 1 : 0)
        return [0x28, 0xB5, 0x2F, 0xFD, 0xA4] + le(UInt64(data.count), 4) + le(UInt64(data.count) << 3 | 1, 3) + data + le(UInt64(sum), 4)
    }

    // Snappy as literals only, at most 65,536 bytes each.
    static func snappy(_ data: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        varint(&output, UInt64(data.count))
        var at = 0
        while at < data.count {
            let n = min(65536, data.count - at)
            output.append(61 << 2); output.append(UInt8((n - 1) & 0xFF)); output.append(UInt8((n - 1) >> 8))
            output += data[at..<at + n]
            at += 65536
        }
        return output
    }

    static func varint(_ s: inout [UInt8], _ value: UInt64) {
        var v = value
        while v >= 0x80 { s.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
        s.append(UInt8(v))
    }
    static func zigzag(_ s: inout [UInt8], _ v: Int64) { varint(&s, UInt64(bitPattern: (v << 1) ^ (v >> 63))) }

    // Thrift compact: i32, i64, binary, a nested structure, a list.
    static func object(_ fields: [(Int, Value)]) -> [UInt8] {
        var s: [UInt8] = []
        var last = 0
        for (id, value) in fields.sorted(by: { $0.0 < $1.0 }) {
            let t = type(value)
            if id - last > 0 && id - last <= 15 { s.append(UInt8(((id - last) << 4) | t)) } else { s.append(UInt8(t)); zigzag(&s, Int64(id)) }
            last = id
            write(&s, value)
        }
        s.append(0)
        return s
    }

    static func type(_ value: Value) -> Int {
        switch value { case .i32: return 5; case .i64: return 6; case .text: return 8; case .nested: return 12; case .list: return 9 }
    }

    static func write(_ s: inout [UInt8], _ value: Value) {
        switch value {
        case let .i32(i): zigzag(&s, Int64(i))
        case let .i64(l): zigzag(&s, l)
        case let .text(text): let b = Array(text.utf8); varint(&s, UInt64(b.count)); s += b
        case let .nested(bytes): s += bytes
        case let .list(list):
            let t = list.isEmpty ? 12 : type(list[0])
            if list.count < 15 { s.append(UInt8((list.count << 4) | t)) } else { s.append(UInt8(0xF0 | t)); varint(&s, UInt64(list.count)) }
            for item in list { write(&s, item) }
        }
    }
}
