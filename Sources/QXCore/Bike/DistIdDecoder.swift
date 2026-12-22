import Foundation

/// distId → 车牌号 本地解码（美团 base62 映射表），与 Android DistIdDecoder 一致。
public enum DistIdDecoder {

    private static let decA = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    private static let decD = "137390525791234962790129346567689?4?02358680145780124578013468"

    private static let table: [Character: Character] = {
        var map: [Character: Character] = [:]
        let a = Array(decA)
        let d = Array(decD)
        for i in 0..<min(a.count, d.count) {
            map[a[i]] = d[i]
        }
        return map
    }()

    /// 11 位、以 8 开头的 distId → 10 位车牌号；失败返回空串
    public static func decode(_ dist: String?) -> String {
        guard let raw = dist?.trimmingCharacters(in: .whitespacesAndNewlines) else { return "" }
        let chars = Array(raw)
        guard chars.count == 11, chars[0] == "8" else { return "" }
        var out = "8"
        for i in 1..<8 {
            guard let mapped = table[chars[i]] else { return "" }
            out.append(mapped)
        }
        out.append(chars[9])
        out.append(chars[10])
        return out
    }

    /// 美团 UI 的展示方式：编号 *** 2368
    public static func tail4(_ bikeNo: String?) -> String {
        guard let value = bikeNo, value.count >= 4 else { return "" }
        return String(value.suffix(4))
    }
}
