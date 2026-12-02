import Foundation

/// SHA-256 without CryptoKit so the core builds on Linux too. AI Gym hashes are upper-case hex.
public enum SHA256 {
    static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    public struct Hasher {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var buffer: [UInt8] = []
        var length: UInt64 = 0

        public init() {}

        public mutating func update<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
            if bytes.withContiguousStorageIfAvailable({ update(buffer: $0) }) == nil { Array(bytes).withUnsafeBufferPointer { update(buffer: $0) } }
        }

        mutating func update(buffer data: UnsafeBufferPointer<UInt8>) {
            length += UInt64(data.count)
            var offset = 0
            if !buffer.isEmpty {
                let take = min(64 - buffer.count, data.count)
                buffer.append(contentsOf: data[0..<take])
                offset = take
                if buffer.count < 64 { return }
                let full = buffer
                full.withUnsafeBufferPointer { blocks($0) }
                buffer.removeAll(keepingCapacity: true)
            }
            let whole = (data.count - offset) / 64 * 64
            if whole > 0 { blocks(UnsafeBufferPointer(rebasing: data[offset..<offset + whole])) }
            buffer.append(contentsOf: data[(offset + whole)...])
        }

        /// Hashes whole blocks without allocating for each one.
        mutating func blocks(_ data: UnsafeBufferPointer<UInt8>) {
            h.withUnsafeMutableBufferPointer { h in
                SHA256.k.withUnsafeBufferPointer { k in
                    withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { w in
                        var o = 0
                        while o < data.count {
                            for i in 0..<16 {
                                let j = o + i * 4
                                w[i] = UInt32(data[j]) << 24 | UInt32(data[j + 1]) << 16 | UInt32(data[j + 2]) << 8 | UInt32(data[j + 3])
                            }
                            for i in 16..<64 {
                                let s0 = w[i - 15].rotr(7) ^ w[i - 15].rotr(18) ^ (w[i - 15] >> 3)
                                let s1 = w[i - 2].rotr(17) ^ w[i - 2].rotr(19) ^ (w[i - 2] >> 10)
                                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
                            }
                            var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
                            for i in 0..<64 {
                                let s1 = e.rotr(6) ^ e.rotr(11) ^ e.rotr(25)
                                let ch = (e & f) ^ (~e & g)
                                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                                let s0 = a.rotr(2) ^ a.rotr(13) ^ a.rotr(22)
                                let maj = (a & b) ^ (a & c) ^ (b & c)
                                let t2 = s0 &+ maj
                                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
                            }
                            h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d; h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
                            o += 64
                        }
                    }
                }
            }
        }

        public mutating func finish() -> [UInt8] {
            let bits = length * 8
            var tail = buffer
            tail.append(0x80)
            while tail.count % 64 != 56 { tail.append(0) }
            for shift in stride(from: 56, through: 0, by: -8) { tail.append(UInt8(truncatingIfNeeded: bits >> UInt64(shift))) }
            tail.withUnsafeBufferPointer { blocks($0) }
            return h.flatMap { [UInt8($0 >> 24), UInt8(($0 >> 16) & 0xff), UInt8(($0 >> 8) & 0xff), UInt8($0 & 0xff)] }
        }
    }

    public static func digest<S: Sequence>(_ bytes: S) -> [UInt8] where S.Element == UInt8 {
        var hasher = Hasher()
        hasher.update(bytes)
        return hasher.finish()
    }

    /// GymFiles.Hash: upper-case hex SHA-256 of the UTF-8 text.
    public static func hex(_ text: String) -> String { hex(digest: digest(text.utf8)) }

    public static func hex(bytes: [UInt8]) -> String { hex(digest: digest(bytes)) }

    static let digits = Array("0123456789ABCDEF".utf8)
    static func appendHex(_ byte: UInt8, to out: inout [UInt8]) { out.append(digits[Int(byte >> 4)]); out.append(digits[Int(byte & 15)]) }

    static func hex(digest: [UInt8]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(digest.count * 2)
        for byte in digest { appendHex(byte, to: &out) }
        return String(decoding: out, as: UTF8.self)
    }

    public static func hex(file url: URL) throws -> String {
        let file = try ByteFile(url.path)
        var hasher = Hasher()
        while true {
            let count = try file.read()
            if count == 0 { break }
            hasher.update(file.buffer[..<count])
        }
        return hex(digest: hasher.finish())
    }
}

extension UInt32 {
    @inline(__always) func rotr(_ n: UInt32) -> UInt32 { (self >> n) | (self << (32 - n)) }
}
