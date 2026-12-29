import Foundation

/// 美团电单车车锁 BLE 协议（UUID 来自官方小程序抓包）。
/// 写入帧：ASCII "60" + btCommand，尾部用 'B' 补齐到 120 字节。
/// 回包走 a000fee1 / a000fde1 通知，内容同样是 ASCII。
public enum BleProtocol {

    public static let writeCharacteristic = "a000fee0-0047-005a-0052-6d6f62696b65"
    public static let notifyCharacteristic = "a000fee1-0047-005a-0052-6d6f62696b65"
    public static let writeCharacteristicB = "a000fde0-0047-005a-0052-6d6f62696b65"
    public static let notifyCharacteristicB = "a000fde1-0047-005a-0052-6d6f62696b65"

    public static func notifyCharacteristic(forWrite uuid: String) -> String? {
        switch uuid.lowercased() {
        case writeCharacteristic: return notifyCharacteristic
        case writeCharacteristicB: return notifyCharacteristicB
        default: return nil
        }
    }

    public static let frameLength = 120
    public static let padding = UInt8(ascii: "B")

    /// Android 端在 mtu >= 123 时一次写完 120 字节，否则退到 20 字节分片。
    public static func chunkSize(mtu: Int) -> Int {
        mtu >= 123 ? frameLength : 20
    }

    /// 构造关锁/开锁帧；命令过长（超过 118 字节）时返回 nil，与 Android 端一致。
    public static func buildFrame(command: String) -> [UInt8]? {
        // Android 用 StandardCharsets.US_ASCII 编码，非 ASCII 字符变成 0x3F
        var frame = ("60" + command).unicodeScalars.map { $0.value < 128 ? UInt8($0.value) : 0x3F }
        if frame.count > frameLength { return nil }
        frame.append(contentsOf: [UInt8](repeating: padding, count: frameLength - frame.count))
        return frame
    }

    public static func chunks(frame: [UInt8], mtu: Int) -> [[UInt8]] {
        let size = chunkSize(mtu: mtu)
        var out: [[UInt8]] = []
        var offset = 0
        while offset < frame.count {
            let end = min(offset + size, frame.count)
            out.append(Array(frame[offset..<end]))
            offset = end
        }
        return out
    }

    /// 通知回包转文本：可打印 ASCII 原样保留，其余按两位十六进制。
    public static func notificationText(_ bytes: [UInt8]) -> String {
        var out = ""
        for byte in bytes {
            if byte >= 0x20 && byte < 0x7F {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out += String(format: "%02X", byte)
            }
        }
        return out
    }

    /// btupload 用的回包串，多帧之间用 ':' 连接
    public static func joinedFrames(_ frames: [String]) -> String {
        frames.filter { !$0.isEmpty }.joined(separator: ":")
    }
}
