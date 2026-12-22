import Foundation

/// 纯 Swift MD5。Android 端用 MessageDigest("MD5") 生成 eption 请求头，
/// iOS 的 CryptoKit 不提供 MD5，这里自带一份保证跨平台结果一致。
public enum MD5 {

    private static let shifts: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
    ]

    /// K[i] = floor(abs(sin(i + 1)) * 2^32)
    private static let kTable: [UInt32] = (0..<64).map { index in
        UInt32(abs(sin(Double(index + 1))) * 4294967296.0)
    }

    public static func hash(_ message: [UInt8]) -> [UInt8] {
        var a0: UInt32 = 0x67452301
        var b0: UInt32 = 0xefcdab89
        var c0: UInt32 = 0x98badcfe
        var d0: UInt32 = 0x10325476

        var data = message
        let bitLength = UInt64(message.count) * 8
        data.append(0x80)
        while data.count % 64 != 56 {
            data.append(0)
        }
        for i in 0..<8 {
            data.append(UInt8((bitLength >> (8 * UInt64(i))) & 0xff))
        }

        var offset = 0
        while offset < data.count {
            var words = [UInt32](repeating: 0, count: 16)
            for i in 0..<16 {
                let base = offset + i * 4
                words[i] = UInt32(data[base])
                    | (UInt32(data[base + 1]) << 8)
                    | (UInt32(data[base + 2]) << 16)
                    | (UInt32(data[base + 3]) << 24)
            }

            var a = a0
            var b = b0
            var c = c0
            var d = d0

            for i in 0..<64 {
                var f: UInt32
                var g: Int
                switch i {
                case 0..<16:
                    f = (b & c) | (~b & d)
                    g = i
                case 16..<32:
                    f = (d & b) | (~d & c)
                    g = (5 * i + 1) % 16
                case 32..<48:
                    f = b ^ c ^ d
                    g = (3 * i + 5) % 16
                default:
                    f = c ^ (b | ~d)
                    g = (7 * i) % 16
                }
                f = f &+ a &+ kTable[i] &+ words[g]
                a = d
                d = c
                c = b
                b = b &+ rotateLeft(f, by: shifts[i])
            }

            a0 = a0 &+ a
            b0 = b0 &+ b
            c0 = c0 &+ c
            d0 = d0 &+ d
            offset += 64
        }

        var digest = [UInt8]()
        digest.reserveCapacity(16)
        for value in [a0, b0, c0, d0] {
            for i in 0..<4 {
                digest.append(UInt8((value >> (8 * UInt32(i))) & 0xff))
            }
        }
        return digest
    }

    public static func hex(_ message: [UInt8]) -> String {
        hash(message).map { String(format: "%02x", $0) }.joined()
    }

    public static func hex(_ text: String) -> String {
        hex(Array(text.utf8))
    }

    private static func rotateLeft(_ value: UInt32, by amount: UInt32) -> UInt32 {
        (value << amount) | (value >> (32 - amount))
    }
}
