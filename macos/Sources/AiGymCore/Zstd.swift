import Foundation

// Zstandard (RFC 8878) frames, for Parquet's ZSTD codec. Foundation has no zstd, so this is AI Gym's own decoder: raw,
// RLE and compressed blocks, Huffman-coded literals, FSE-coded sequences and repeat offsets. Dictionaries are not
// supported (Parquet does not use them); the optional content checksum is checked. Every read is checked against
// the input and every write against `limit`, so damaged data ends in an error, never a crash or a hang.

struct ZstdError: Error { let detail: String }

enum Zstd {
    static func fail(_ detail: String) -> ZstdError { ZstdError(detail: detail) }

    /// The content size the first frame declares, when it declares one.
    static func declaredSize(_ input: [UInt8]) -> UInt64? {
        guard input.count >= 5, le32(input, 0) == 0xFD2FB528 else { return nil }
        let descriptor = input[4]
        let fcsFlag = Int(descriptor >> 6), single = descriptor & 0x20 != 0, dictFlag = Int(descriptor & 3)
        let fcsSize = fcsFlag == 0 ? (single ? 1 : 0) : [0, 2, 4, 8][fcsFlag]
        if fcsSize == 0 { return nil }
        let at = 5 + (single ? 0 : 1) + [0, 1, 2, 4][dictFlag]
        guard input.count - at >= fcsSize else { return nil }
        var value: UInt64 = 0
        for i in 0..<fcsSize { value |= UInt64(input[at + i]) << (8 * UInt64(i)) }
        return fcsSize == 2 ? value + 256 : value
    }

    static func le32(_ d: [UInt8], _ at: Int) -> UInt32 {
        UInt32(d[at]) | UInt32(d[at + 1]) << 8 | UInt32(d[at + 2]) << 16 | UInt32(d[at + 3]) << 24
    }

    /// Every frame in `input`, unpacked one after the other. Throws when broken or when the output would pass `limit` bytes.
    static func decompress(_ input: [UInt8], limit: Int) throws -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(min(limit, 1 << 20))
        var p = 0
        while p < input.count {
            guard input.count - p >= 4 else { throw fail("cut short") }
            let magic = le32(input, p)
            if magic & 0xFFFFFFF0 == 0x184D2A50 {
                guard input.count - p >= 8 else { throw fail("cut short") }
                let size = Int(le32(input, p + 4))
                guard input.count - p - 8 >= size else { throw fail("cut short") }
                p += 8 + size
                continue
            }
            if magic != 0xFD2FB528 { throw fail("not a zstd frame") }
            p += 4
            var frame = Frame()
            p = try frame.decode(input, p, &output, limit)
        }
        return output
    }

    // MARK: tables

    static let llBase: [UInt32] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536]
    static let llBits: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
    static let mlBase: [UInt32] = (0..<32).map { UInt32($0 + 3) } + [35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539]
    static let mlBits: [Int] = [Int](repeating: 0, count: 32) + [1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
    static let llDefault: [Int] = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1]
    static let mlDefault: [Int] = [1, 4, 3, 2, 2, 2, 2, 2, 2] + [Int](repeating: 1, count: 37) + [Int](repeating: -1, count: 7)
    static let ofDefault: [Int] = [1, 1, 1, 1, 1, 1, 2, 2, 2] + [Int](repeating: 1, count: 15) + [Int](repeating: -1, count: 5)

    static func highBit(_ v: Int) -> Int { v <= 0 ? -1 : (Int.bitWidth - 1 - v.leadingZeroBitCount) }

    /// A bit stream read backward from its end, as zstd writes Huffman and FSE streams. Bits before its start read as zero.
    struct Backward {
        let data: [UInt8]
        let start: Int
        var offset: Int // bits left, counted from `start`

        init(_ data: [UInt8], _ start: Int, _ end: Int) throws {
            guard end > start else { throw fail("an empty bit stream") }
            let last = Int(data[end - 1])
            if last == 0 { throw fail("a bit stream without its end mark") }
            self.data = data
            self.start = start
            offset = (end - start) * 8 - (8 - highBit(last))
        }

        mutating func read(_ n: Int) -> UInt64 {
            if n == 0 { return 0 }
            offset -= n
            var at = offset, count = n
            if at < 0 { count += at; at = 0 }
            var value: UInt64 = 0
            if count > 0 {
                let first = start + (at >> 3), lastByte = start + ((at + count - 1) >> 3)
                let shift = at & 7
                var filled = 0
                for i in first...lastByte {
                    let byte = UInt64(data[i])
                    if filled == 0 { value = byte >> UInt64(shift); filled = 8 - shift } else { value |= byte << UInt64(filled); filled += 8 }
                }
                if count < 64 { value &= (1 << UInt64(count)) - 1 }
            }
            if offset < 0 { value <<= UInt64(-offset) }
            return value
        }
    }

    /// A finite-state-entropy decoding table.
    struct FSE {
        var log = 0
        var symbol: [UInt8] = []
        var bits: [UInt8] = []
        var base: [Int] = []

        init() {}

        init(rle s: UInt8) { log = 0; symbol = [s]; bits = [0]; base = [0] }

        init(counts: [Int], log: Int) throws {
            let size = 1 << log
            self.log = log
            symbol = [UInt8](repeating: 0, count: size)
            bits = [UInt8](repeating: 0, count: size)
            base = [Int](repeating: 0, count: size)
            if counts.reduce(0, { $0 + abs($1) }) != size { throw fail("a table does not add up") }
            var next = [Int](repeating: 0, count: counts.count)
            var high = size
            for (s, c) in counts.enumerated() where c == -1 {
                high -= 1
                if high < 0 { throw fail("a table is over-full") }
                symbol[high] = UInt8(s); next[s] = 1
            }
            var pos = 0
            let step = (size >> 1) + (size >> 3) + 3, mask = size - 1
            for (s, c) in counts.enumerated() where c > 0 {
                next[s] = c
                for _ in 0..<c {
                    symbol[pos] = UInt8(s)
                    repeat { pos = (pos + step) & mask } while pos >= high
                }
            }
            if pos != 0 { throw fail("a table is not filled") }
            for i in 0..<size {
                let s = Int(symbol[i])
                let state = next[s]
                next[s] += 1
                let n = log - highBit(state)
                if n < 0 || n > log { throw fail("a table is broken") }
                bits[i] = UInt8(n)
                base[i] = (state << n) - size
            }
        }

        /// Reads a table description from `data` at `p`, which moves past it.
        static func read(_ data: [UInt8], _ p: inout Int, _ end: Int, maxLog: Int, maxSymbol: Int) throws -> FSE {
            var bit = 0 // bits read from p
            func get(_ n: Int) throws -> Int {
                let lastBit = bit + n
                guard (lastBit + 7) / 8 <= end - p else { throw fail("a table description is cut short") }
                var value = 0
                for k in 0..<n {
                    let b = bit + k
                    value |= Int((data[p + (b >> 3)] >> UInt8(b & 7)) & 1) << k
                }
                bit += n
                return value
            }
            let log = try get(4) + 5
            if log > maxLog { throw fail("a table is too precise") }
            var remaining = (1 << log) + 1
            var counts: [Int] = []
            while remaining > 1 {
                if counts.count > maxSymbol { throw fail("a table has too many symbols") }
                let n = highBit(remaining) + 1
                var value = try get(n)
                let lowMask = (1 << (n - 1)) - 1, threshold = (1 << n) - 1 - remaining
                if value & lowMask < threshold { bit -= 1; value &= lowMask } else if value > lowMask { value -= threshold }
                let count = value - 1
                remaining -= abs(count)
                if remaining < 1 { throw fail("a table is over-full") }
                counts.append(count)
                if count == 0 {
                    var repeats = try get(2)
                    while true {
                        for _ in 0..<repeats {
                            if counts.count > maxSymbol { throw fail("a table has too many symbols") }
                            counts.append(0)
                        }
                        if repeats == 3 { repeats = try get(2) } else { break }
                    }
                }
            }
            if remaining != 1 || counts.count > maxSymbol + 1 { throw fail("a table is broken") }
            p += (bit + 7) / 8
            return try FSE(counts: counts, log: log)
        }

        func peek(_ state: Int) -> Int { Int(symbol[state]) }

        func update(_ state: inout Int, _ stream: inout Backward) {
            state = base[state] + Int(stream.read(Int(bits[state])))
        }
    }

    struct HuffmanTable {
        var maxBits = 0
        var symbol: [UInt8] = []
        var bits: [UInt8] = []

        init() {}

        init(weights: [Int]) throws {
            var total = 0
            for w in weights where w > 0 {
                if w > 11 { throw fail("a Huffman weight is too large") }
                total += 1 << (w - 1)
            }
            if total == 0 { throw fail("a Huffman table is empty") }
            let maxBits = highBit(total) + 1
            if maxBits > 11 { throw fail("a Huffman table is too deep") }
            let left = (1 << maxBits) - total
            if left & (left - 1) != 0 { throw fail("a Huffman table is broken") }
            var all = weights
            all.append(highBit(left) + 1)
            if all.count > 256 { throw fail("a Huffman table has too many symbols") }
            self.maxBits = maxBits
            let size = 1 << maxBits
            symbol = [UInt8](repeating: 0, count: size)
            bits = [UInt8](repeating: 0, count: size)
            let lengths = all.map { $0 > 0 ? maxBits + 1 - $0 : 0 }
            var rankCount = [Int](repeating: 0, count: maxBits + 1)
            for l in lengths where l > 0 { rankCount[l] += 1 }
            var rankIndex = [Int](repeating: 0, count: maxBits + 1)
            var index = 0
            for l in stride(from: maxBits, through: 1, by: -1) {
                rankIndex[l] = index
                index += rankCount[l] << (maxBits - l)
                if index > size { throw fail("a Huffman table is broken") }
                for i in rankIndex[l]..<index { bits[i] = UInt8(l) }
            }
            if index != size { throw fail("a Huffman table is broken") }
            for (s, l) in lengths.enumerated() where l > 0 {
                let span = 1 << (maxBits - l)
                for i in rankIndex[l]..<rankIndex[l] + span { symbol[i] = UInt8(s) }
                rankIndex[l] += span
            }
        }

        /// One stream of Huffman-coded literals, appended to `output` up to `limit` bytes.
        func decode(_ data: [UInt8], _ start: Int, _ end: Int, _ output: inout [UInt8], _ limit: Int) throws {
            var stream = try Backward(data, start, end)
            let mask = (1 << maxBits) - 1
            var state = Int(stream.read(maxBits))
            while stream.offset > -maxBits {
                if output.count >= limit { throw fail("literals are longer than their header says") }
                output.append(symbol[state])
                let n = Int(bits[state])
                state = ((state << n) + Int(stream.read(n))) & mask
            }
            if stream.offset != -maxBits { throw fail("a literal stream is not fully used") }
        }
    }

    // MARK: frames

    struct Frame {
        var huffman: HuffmanTable?
        var ll: FSE?, of: FSE?, ml: FSE?
        var reps: [Int] = [1, 4, 8]

        mutating func decode(_ d: [UInt8], _ start: Int, _ output: inout [UInt8], _ limit: Int) throws -> Int {
            var p = start
            guard p < d.count else { throw fail("cut short") }
            let descriptor = d[p]; p += 1
            if descriptor & 0x08 != 0 { throw fail("a reserved bit is set") }
            let fcsFlag = Int(descriptor >> 6), single = descriptor & 0x20 != 0, checksum = descriptor & 0x04 != 0, dictFlag = Int(descriptor & 3)
            if !single { p += 1 }
            let dictSize = [0, 1, 2, 4][dictFlag]
            guard d.count - p >= dictSize else { throw fail("cut short") }
            var dictionary = 0
            for i in 0..<dictSize { dictionary |= Int(d[p + i]) << (8 * i) }
            if dictionary != 0 { throw fail("a dictionary is needed") }
            p += dictSize
            let fcsSize = fcsFlag == 0 ? (single ? 1 : 0) : [0, 2, 4, 8][fcsFlag]
            guard d.count - p >= fcsSize else { throw fail("cut short") }
            p += fcsSize
            let frameStart = output.count
            while true {
                guard d.count - p >= 3 else { throw fail("cut short") }
                let header = Int(d[p]) | Int(d[p + 1]) << 8 | Int(d[p + 2]) << 16
                p += 3
                let last = header & 1 != 0, type = (header >> 1) & 3, size = header >> 3
                switch type {
                case 0:
                    guard d.count - p >= size else { throw fail("cut short") }
                    if size > limit - output.count { throw fail("too long") }
                    output.append(contentsOf: d[p..<p + size])
                    p += size
                case 1:
                    guard p < d.count else { throw fail("cut short") }
                    if size > limit - output.count { throw fail("too long") }
                    output.append(contentsOf: repeatElement(d[p], count: size))
                    p += 1
                case 2:
                    guard d.count - p >= size else { throw fail("cut short") }
                    if size > 1 << 17 { throw fail("a block is too large") }
                    try block(d, p, p + size, &output, limit, frameStart)
                    p += size
                default:
                    throw fail("a reserved block type")
                }
                if last { break }
            }
            if checksum {
                // The low 32 bits of XXH64 (seed 0) of the frame's content, as ZstdSharp checks it.
                guard d.count - p >= 4 else { throw fail("cut short") }
                if UInt32(truncatingIfNeeded: XXH64.hash(output, from: frameStart)) != Zstd.le32(d, p) { throw fail("the content checksum does not match") }
                p += 4
            }
            return p
        }

        mutating func block(_ d: [UInt8], _ start: Int, _ end: Int, _ output: inout [UInt8], _ limit: Int, _ frameStart: Int) throws {
            var p = start
            // Literals.
            guard p < end else { throw fail("cut short") }
            let b0 = Int(d[p]), litType = b0 & 3, sizeFormat = (b0 >> 2) & 3
            var literals: [UInt8] = []
            if litType < 2 {
                var regen: Int
                switch sizeFormat {
                case 0, 2: regen = b0 >> 3; p += 1
                case 1:
                    guard end - p >= 2 else { throw fail("cut short") }
                    regen = (b0 >> 4) | Int(d[p + 1]) << 4; p += 2
                default:
                    guard end - p >= 3 else { throw fail("cut short") }
                    regen = (b0 >> 4) | Int(d[p + 1]) << 4 | Int(d[p + 2]) << 12; p += 3
                }
                if litType == 0 {
                    guard end - p >= regen else { throw fail("cut short") }
                    literals = Array(d[p..<p + regen]); p += regen
                } else {
                    guard p < end else { throw fail("cut short") }
                    literals = [UInt8](repeating: d[p], count: regen); p += 1
                }
            } else {
                let headerSize = sizeFormat < 2 ? 3 : sizeFormat == 2 ? 4 : 5
                guard end - p >= headerSize else { throw fail("cut short") }
                var h: UInt64 = 0
                for i in 0..<headerSize { h |= UInt64(d[p + i]) << (8 * UInt64(i)) }
                p += headerSize
                let width: UInt64 = sizeFormat < 2 ? 10 : sizeFormat == 2 ? 14 : 18
                let regen = Int((h >> 4) & ((1 << width) - 1)), compressed = Int((h >> (4 + width)) & ((1 << width) - 1))
                let streams = sizeFormat == 0 ? 1 : 4
                if regen > 1 << 17 { throw fail("literals are too long") }
                guard end - p >= compressed else { throw fail("cut short") }
                var q = p
                let literalsEnd = p + compressed
                if litType == 2 {
                    huffman = try Frame.tree(d, &q, literalsEnd)
                } else if huffman == nil { throw fail("literals reuse a Huffman table that is not there") }
                literals.reserveCapacity(regen)
                if streams == 1 {
                    try huffman!.decode(d, q, literalsEnd, &literals, regen)
                } else {
                    guard literalsEnd - q >= 6 else { throw fail("cut short") }
                    let s1 = Int(d[q]) | Int(d[q + 1]) << 8, s2 = Int(d[q + 2]) | Int(d[q + 3]) << 8, s3 = Int(d[q + 4]) | Int(d[q + 5]) << 8
                    q += 6
                    guard s1 + s2 + s3 <= literalsEnd - q else { throw fail("cut short") }
                    let bounds = [q, q + s1, q + s1 + s2, q + s1 + s2 + s3, literalsEnd]
                    for k in 0..<4 { try huffman!.decode(d, bounds[k], bounds[k + 1], &literals, regen) }
                }
                if literals.count != regen { throw fail("literals are not the size their header says") }
                p = literalsEnd
            }

            // Sequences.
            guard p < end else { throw fail("cut short") }
            var count = Int(d[p]); p += 1
            if count >= 128 {
                if count < 255 {
                    guard p < end else { throw fail("cut short") }
                    count = ((count - 128) << 8) + Int(d[p]); p += 1
                } else {
                    guard end - p >= 2 else { throw fail("cut short") }
                    count = Int(d[p]) + (Int(d[p + 1]) << 8) + 0x7F00; p += 2
                }
            }
            if count == 0 {
                if p != end { throw fail("a block has bytes after its literals") }
                if literals.count > limit - output.count { throw fail("too long") }
                output.append(contentsOf: literals)
                return
            }
            guard p < end else { throw fail("cut short") }
            let modes = Int(d[p]); p += 1
            if modes & 3 != 0 { throw fail("reserved bits are set") }
            func table(_ mode: Int, _ previous: FSE?, _ defaults: [Int], _ defaultLog: Int, _ maxLog: Int, _ maxSymbol: Int) throws -> FSE {
                switch mode {
                case 0: return try FSE(counts: defaults, log: defaultLog)
                case 1:
                    guard p < end else { throw fail("cut short") }
                    let s = d[p]; p += 1
                    if Int(s) > maxSymbol { throw fail("a symbol is out of range") }
                    return FSE(rle: s)
                case 2: return try FSE.read(d, &p, end, maxLog: maxLog, maxSymbol: maxSymbol)
                default:
                    guard let previous else { throw fail("a block repeats a table that is not there") }
                    return previous
                }
            }
            ll = try table(modes >> 6, ll, Zstd.llDefault, 6, 9, 35)
            of = try table((modes >> 4) & 3, of, Zstd.ofDefault, 5, 8, 31)
            ml = try table((modes >> 2) & 3, ml, Zstd.mlDefault, 6, 9, 52)
            var stream = try Backward(d, p, end)
            var llState = Int(stream.read(ll!.log)), ofState = Int(stream.read(of!.log)), mlState = Int(stream.read(ml!.log))
            var used = 0
            for n in 0..<count {
                let ofCode = of!.peek(ofState), llCode = ll!.peek(llState), mlCode = ml!.peek(mlState)
                if llCode > 35 || mlCode > 52 || ofCode > 31 { throw fail("a code is out of range") }
                let offsetValue = (UInt64(1) << UInt64(ofCode)) + stream.read(ofCode)
                let matchLength = Int(Zstd.mlBase[mlCode]) + Int(stream.read(Zstd.mlBits[mlCode]))
                let literalLength = Int(Zstd.llBase[llCode]) + Int(stream.read(Zstd.llBits[llCode]))
                if n < count - 1 {
                    ll!.update(&llState, &stream)
                    ml!.update(&mlState, &stream)
                    of!.update(&ofState, &stream)
                }
                // Repeat offsets.
                var offset: Int
                if offsetValue <= 3 {
                    var index = Int(offsetValue) - 1
                    if literalLength == 0 { index += 1 }
                    if index == 0 { offset = reps[0] } else {
                        offset = index < 3 ? reps[index] : reps[0] - 1
                        if index > 1 { reps[2] = reps[1] }
                        reps[1] = reps[0]; reps[0] = offset
                    }
                } else {
                    offset = Int(offsetValue - 3)
                    reps[2] = reps[1]; reps[1] = reps[0]; reps[0] = offset
                }
                if literalLength > literals.count - used { throw fail("a sequence uses more literals than there are") }
                if literalLength > limit - output.count { throw fail("too long") }
                output.append(contentsOf: literals[used..<used + literalLength])
                used += literalLength
                if offset <= 0 || offset > output.count - frameStart { throw fail("a match reaches before the start") }
                if matchLength > limit - output.count { throw fail("too long") }
                let from = output.count - offset
                for k in 0..<matchLength { output.append(output[from + k]) }
            }
            if stream.offset != 0 { throw fail("a sequence stream is not fully used") }
            let rest = literals.count - used
            if rest > limit - output.count { throw fail("too long") }
            output.append(contentsOf: literals[used...])
        }

        /// A Huffman tree description: weights, direct or FSE-coded, then the table.
        static func tree(_ d: [UInt8], _ p: inout Int, _ end: Int) throws -> HuffmanTable {
            guard p < end else { throw fail("cut short") }
            let header = Int(d[p]); p += 1
            var weights: [Int] = []
            if header >= 128 {
                let n = header - 127, bytes = (n + 1) / 2
                guard end - p >= bytes else { throw fail("cut short") }
                for i in 0..<n {
                    let byte = Int(d[p + i / 2])
                    weights.append(i % 2 == 0 ? byte >> 4 : byte & 15)
                }
                p += bytes
            } else {
                guard end - p >= header, header > 0 else { throw fail("cut short") }
                let streamEnd = p + header
                var q = p
                let fse = try FSE.read(d, &q, streamEnd, maxLog: 6, maxSymbol: 255)
                var stream = try Backward(d, q, streamEnd)
                var s1 = Int(stream.read(fse.log)), s2 = Int(stream.read(fse.log))
                while true {
                    if weights.count > 255 { throw fail("a Huffman table has too many symbols") }
                    weights.append(fse.peek(s1)); fse.update(&s1, &stream)
                    if stream.offset < 0 { weights.append(fse.peek(s2)); break }
                    weights.append(fse.peek(s2)); fse.update(&s2, &stream)
                    if stream.offset < 0 { weights.append(fse.peek(s1)); break }
                }
                p = streamEnd
            }
            return try HuffmanTable(weights: weights)
        }
    }
}

/// XXH64, as zstd uses it for a frame's content checksum.
public enum XXH64 {
    static let p1: UInt64 = 11400714785074694791, p2: UInt64 = 14029467366897019727, p3: UInt64 = 1609587929392839161
    static let p4: UInt64 = 9650029242287828579, p5: UInt64 = 2870177450012600261

    static func rotl(_ x: UInt64, _ r: UInt64) -> UInt64 { (x << r) | (x >> (64 - r)) }
    static func round(_ acc: UInt64, _ input: UInt64) -> UInt64 { rotl(acc &+ input &* p2, 31) &* p1 }
    static func merge(_ acc: UInt64, _ value: UInt64) -> UInt64 { (acc ^ round(0, value)) &* p1 &+ p4 }
    static func read64(_ d: [UInt8], _ at: Int) -> UInt64 { var v: UInt64 = 0; for i in 0..<8 { v |= UInt64(d[at + i]) << (8 * UInt64(i)) }; return v }

    /// The hash of `data[from...]` with the given seed.
    public static func hash(_ data: [UInt8], from start: Int = 0, seed: UInt64 = 0) -> UInt64 {
        var p = start
        let end = data.count, length = UInt64(end - start)
        var h: UInt64
        if end - p >= 32 {
            var v1 = seed &+ p1 &+ p2, v2 = seed &+ p2, v3 = seed, v4 = seed &- p1
            while end - p >= 32 {
                v1 = round(v1, read64(data, p)); v2 = round(v2, read64(data, p + 8))
                v3 = round(v3, read64(data, p + 16)); v4 = round(v4, read64(data, p + 24))
                p += 32
            }
            h = rotl(v1, 1) &+ rotl(v2, 7) &+ rotl(v3, 12) &+ rotl(v4, 18)
            h = merge(merge(merge(merge(h, v1), v2), v3), v4)
        } else { h = seed &+ p5 }
        h = h &+ length
        while end - p >= 8 { h ^= round(0, read64(data, p)); h = rotl(h, 27) &* p1 &+ p4; p += 8 }
        if end - p >= 4 {
            let k = UInt64(data[p]) | UInt64(data[p + 1]) << 8 | UInt64(data[p + 2]) << 16 | UInt64(data[p + 3]) << 24
            h ^= k &* p1; h = rotl(h, 23) &* p2 &+ p3; p += 4
        }
        while p < end { h ^= UInt64(data[p]) &* p5; h = rotl(h, 11) &* p1; p += 1 }
        h ^= h >> 33; h = h &* p2; h ^= h >> 29; h = h &* p3; h ^= h >> 32
        return h
    }
}
