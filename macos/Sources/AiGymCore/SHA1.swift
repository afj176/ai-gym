import Foundation

/// SHA-1 without CryptoKit, for Git blob hashes of small Hugging Face repository files ("blob <size>\0" + bytes).
/// Never used for anything a person relies on beyond that: LFS files are checked with SHA-256.
public enum SHA1 {
    public struct Hasher {
        var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        var buffer: [UInt8] = []
        var length: UInt64 = 0
        public init() {}

        public mutating func update<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
            for byte in bytes {
                buffer.append(byte)
                length += 1
                if buffer.count == 64 { block(buffer); buffer.removeAll(keepingCapacity: true) }
            }
        }

        public mutating func update(_ data: Data) {
            data.withUnsafeBytes { raw in
                var index = 0
                let bytes = raw.bindMemory(to: UInt8.self)
                // Fill a partial block first, then hash whole blocks straight from the data.
                while index < bytes.count && !buffer.isEmpty {
                    buffer.append(bytes[index]); index += 1; length += 1
                    if buffer.count == 64 { block(buffer); buffer.removeAll(keepingCapacity: true) }
                }
                while bytes.count - index >= 64 {
                    block(Array(bytes[index..<(index + 64)])); index += 64; length += 64
                }
                while index < bytes.count { buffer.append(bytes[index]); index += 1; length += 1 }
            }
        }

        mutating func block(_ chunk: [UInt8]) {
            var w = [UInt32](repeating: 0, count: 80)
            for i in 0..<16 { w[i] = UInt32(chunk[i * 4]) << 24 | UInt32(chunk[i * 4 + 1]) << 16 | UInt32(chunk[i * 4 + 2]) << 8 | UInt32(chunk[i * 4 + 3]) }
            for i in 16..<80 { let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]; w[i] = (x << 1) | (x >> 31) }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]
            for i in 0..<80 {
                let f: UInt32, k: UInt32
                switch i {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5A827999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default: f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let t = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = (b << 30) | (b >> 2); b = a; a = t
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e
        }

        public mutating func finish() -> [UInt8] {
            let bits = length &* 8
            var tail = buffer + [0x80]
            while tail.count % 64 != 56 { tail.append(0) }
            for i in (0..<8).reversed() { tail.append(UInt8((bits >> (UInt64(i) * 8)) & 0xFF)) }
            for start in stride(from: 0, to: tail.count, by: 64) { block(Array(tail[start..<(start + 64)])) }
            return h.flatMap { [UInt8($0 >> 24), UInt8(($0 >> 16) & 0xFF), UInt8(($0 >> 8) & 0xFF), UInt8($0 & 0xFF)] }
        }
    }

    public static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var hasher = Hasher()
        hasher.update(bytes)
        return hasher.finish().map { String(format: "%02X", $0) }.joined()
    }
}
