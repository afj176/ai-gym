import Foundation

// DEFLATE (RFC 1951) inside gzip members (RFC 1952), for Parquet's GZIP codec. Foundation has no portable gzip, so this
// is AI Gym's own small decoder. Every read is checked against the input and every write against `limit`, so damaged
// data ends in an error, never a crash, a hang or a large allocation.

struct InflateError: Error { let detail: String }

enum Inflate {
    /// The concatenated gzip members in `input`, unpacked. Throws when the data is broken or would unpack past `limit` bytes.
    static func gunzip(_ input: [UInt8], limit: Int) throws -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(min(limit, 1 << 20))
        var p = 0
        repeat {
            guard input.count - p >= 18, input[p] == 0x1F, input[p + 1] == 0x8B, input[p + 2] == 8 else { throw InflateError(detail: "not a gzip member") }
            let flags = input[p + 3]
            if flags & 0xE0 != 0 { throw InflateError(detail: "reserved gzip flags") }
            p += 10
            if flags & 4 != 0 {
                guard input.count - p >= 2 else { throw InflateError(detail: "cut short") }
                let extra = Int(input[p]) | Int(input[p + 1]) << 8
                p += 2
                guard input.count - p >= extra else { throw InflateError(detail: "cut short") }
                p += extra
            }
            for flag: UInt8 in [8, 16] where flags & flag != 0 {
                while true {
                    guard p < input.count else { throw InflateError(detail: "cut short") }
                    p += 1
                    if input[p - 1] == 0 { break }
                }
            }
            if flags & 2 != 0 { p += 2 }
            guard p <= input.count else { throw InflateError(detail: "cut short") }
            let start = output.count
            var bits = BitReader(data: input, at: p)
            try inflate(&bits, into: &output, limit: limit)
            p = bits.byteAligned()
            guard input.count - p >= 8 else { throw InflateError(detail: "cut short") }
            let crc = UInt32(input[p]) | UInt32(input[p + 1]) << 8 | UInt32(input[p + 2]) << 16 | UInt32(input[p + 3]) << 24
            let size = UInt32(input[p + 4]) | UInt32(input[p + 5]) << 8 | UInt32(input[p + 6]) << 16 | UInt32(input[p + 7]) << 24
            p += 8
            if CRC32.of(output, from: start) != crc || UInt32(truncatingIfNeeded: output.count - start) != size { throw InflateError(detail: "checksum") }
        } while p < input.count
        return output
    }

    struct BitReader {
        let data: [UInt8]
        var at: Int
        var bitBuffer: UInt32 = 0
        var bitCount = 0

        init(data: [UInt8], at: Int) { self.data = data; self.at = at }

        mutating func bits(_ n: Int) throws -> Int {
            while bitCount < n {
                guard at < data.count else { throw InflateError(detail: "cut short") }
                bitBuffer |= UInt32(data[at]) << UInt32(bitCount)
                at += 1
                bitCount += 8
            }
            let value = Int(bitBuffer & ((1 << UInt32(n)) - 1))
            bitBuffer = n == 32 ? 0 : bitBuffer >> UInt32(n)
            bitCount -= n
            return value
        }

        /// Drops the bits left in the current byte and returns the position of the next whole byte.
        mutating func byteAligned() -> Int {
            // Whole bytes still buffered were read ahead; give them back.
            at -= bitCount / 8
            bitBuffer = 0
            bitCount = 0
            return at
        }
    }

    /// A canonical Huffman code as counts per length and symbols in code order (as zlib's puff.c keeps it).
    struct Huffman {
        var count = [Int](repeating: 0, count: 16)
        var symbol: [Int]

        init(lengths: [Int]) throws {
            symbol = [Int](repeating: 0, count: lengths.count)
            for l in lengths { count[l] += 1 }
            if count[0] == lengths.count { return }
            var left = 1
            for len in 1...15 {
                left <<= 1
                left -= count[len]
                if left < 0 { throw InflateError(detail: "over-subscribed code") }
            }
            var offsets = [Int](repeating: 0, count: 16)
            for len in 1..<15 { offsets[len + 1] = offsets[len] + count[len] }
            for (s, l) in lengths.enumerated() where l != 0 { symbol[offsets[l]] = s; offsets[l] += 1 }
        }

        func decode(_ bits: inout BitReader) throws -> Int {
            var code = 0, first = 0, index = 0
            for len in 1...15 {
                code |= try bits.bits(1)
                let n = count[len]
                if code - n < first { return symbol[index + (code - first)] }
                index += n
                first += n
                first <<= 1
                code <<= 1
            }
            throw InflateError(detail: "bad code")
        }
    }

    static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    static let distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    static let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    static let fixed: (Huffman, Huffman) = {
        var lengths = [Int](repeating: 8, count: 288)
        for i in 144..<256 { lengths[i] = 9 }
        for i in 256..<280 { lengths[i] = 7 }
        return (try! Huffman(lengths: lengths), try! Huffman(lengths: [Int](repeating: 5, count: 30)))
    }()

    static func inflate(_ bits: inout BitReader, into output: inout [UInt8], limit: Int) throws {
        var last = 0
        repeat {
            last = try bits.bits(1)
            switch try bits.bits(2) {
            case 0:
                var p = bits.byteAligned()
                guard bits.data.count - p >= 4 else { throw InflateError(detail: "cut short") }
                let length = Int(bits.data[p]) | Int(bits.data[p + 1]) << 8, check = Int(bits.data[p + 2]) | Int(bits.data[p + 3]) << 8
                p += 4
                if length != ~check & 0xFFFF { throw InflateError(detail: "stored block length") }
                guard bits.data.count - p >= length else { throw InflateError(detail: "cut short") }
                if length > limit - output.count { throw InflateError(detail: "too long") }
                output.append(contentsOf: bits.data[p..<p + length])
                bits.at = p + length
            case 1:
                try codes(&bits, &output, limit, fixed.0, fixed.1)
            case 2:
                let literals = try bits.bits(5) + 257, distances = try bits.bits(5) + 1, codeLengths = try bits.bits(4) + 4
                if literals > 286 || distances > 30 { throw InflateError(detail: "bad counts") }
                let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
                var lengths = [Int](repeating: 0, count: 19)
                for i in 0..<codeLengths { lengths[order[i]] = try bits.bits(3) }
                let lengthCode = try Huffman(lengths: lengths)
                var all = [Int](repeating: 0, count: literals + distances)
                var i = 0
                while i < all.count {
                    let symbol = try lengthCode.decode(&bits)
                    if symbol < 16 { all[i] = symbol; i += 1; continue }
                    var value = 0, repeatCount: Int
                    switch symbol {
                    case 16:
                        if i == 0 { throw InflateError(detail: "repeat with no length") }
                        value = all[i - 1]; repeatCount = 3 + (try bits.bits(2))
                    case 17: repeatCount = 3 + (try bits.bits(3))
                    default: repeatCount = 11 + (try bits.bits(7))
                    }
                    if i + repeatCount > all.count { throw InflateError(detail: "too many lengths") }
                    for _ in 0..<repeatCount { all[i] = value; i += 1 }
                }
                if all[256] == 0 { throw InflateError(detail: "no end of block") }
                let literalCode = try Huffman(lengths: Array(all[0..<literals]))
                let distanceCode = try Huffman(lengths: Array(all[literals...]))
                try codes(&bits, &output, limit, literalCode, distanceCode)
            default:
                throw InflateError(detail: "reserved block type")
            }
        } while last == 0
    }

    static func codes(_ bits: inout BitReader, _ output: inout [UInt8], _ limit: Int, _ literal: Huffman, _ distance: Huffman) throws {
        while true {
            let symbol = try literal.decode(&bits)
            if symbol < 256 {
                if output.count >= limit { throw InflateError(detail: "too long") }
                output.append(UInt8(symbol))
                continue
            }
            if symbol == 256 { return }
            let l = symbol - 257
            if l >= 29 { throw InflateError(detail: "bad length") }
            let length = lengthBase[l] + (try bits.bits(lengthExtra[l]))
            let d = try distance.decode(&bits)
            if d >= 30 { throw InflateError(detail: "bad distance") }
            let back = distanceBase[d] + (try bits.bits(distanceExtra[d]))
            if back > output.count { throw InflateError(detail: "distance too far back") }
            if length > limit - output.count { throw InflateError(detail: "too long") }
            let from = output.count - back
            for k in 0..<length { output.append(output[from + k]) }
        }
    }
}

/// CRC-32 (IEEE), as gzip checks it.
enum CRC32 {
    static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func of(_ data: [UInt8], from start: Int = 0) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        for i in start..<data.count { c = table[Int((c ^ UInt32(data[i])) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFFFFFF
    }
}
