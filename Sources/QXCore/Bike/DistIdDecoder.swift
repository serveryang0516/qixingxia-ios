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
            guard let mapped = table[chars[i]], mapped != "?" else { return "" }
            out.append(mapped)
        }
        guard chars[9].isASCII, chars[9].isNumber,
              chars[10].isASCII, chars[10].isNumber else { return "" }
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

/// 从二维码、URL 或 JSON 文本提取并规范化车牌号。
public enum BikePayloadParser {

    /// 与 Android ScanActivity.isMobikeLink 一致：只认美团单车车身二维码直链
    public static func isMobikeLink(_ raw: String?) -> Bool {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return value.hasPrefix("http://www.mobike.com/download/app.html?b=")
            || value.hasPrefix("https://www.mobike.com/download/app.html?b=")
    }

    private static let keyPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[?&;\s"'\[\(])(b|bikecode|bikeid|bikeno|distid|code|no|n|sn|id)["']?\s*[=:]\s*["']?([0-9]{6,14})"#
    )
    private static let numberPattern = try! NSRegularExpression(pattern: "([0-9]{6,14})")

    public static func bikeNo(from payload: String?) -> String {
        guard let text = payload else { return "" }
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "&amp;", with: "&")
        guard !raw.isEmpty else { return "" }

        let decoded = percentDecode(raw)
        let variants = decoded == raw ? [raw] : [raw, decoded]
        for variant in variants {
            let range = NSRange(variant.startIndex..., in: variant)
            for match in keyPattern.matches(in: variant, range: range) {
                guard let numberRange = Range(match.range(at: 2), in: variant) else { continue }
                let result = normalizeNumber(String(variant[numberRange]))
                if !result.isEmpty { return result }
            }
        }

        if raw.range(of: "^[0-9]{6,14}$", options: .regularExpression) != nil {
            let result = normalizeNumber(raw)
            if !result.isEmpty { return result }
        }

        var best = ""
        let range = NSRange(decoded.startIndex..., in: decoded)
        for match in numberPattern.matches(in: decoded, range: range) {
            guard let numberRange = Range(match.range(at: 1), in: decoded) else { continue }
            let result = normalizeNumber(String(decoded[numberRange]))
            if result.count > best.count { best = result }
        }
        return best
    }

    /// 8 开头的 11 位 distId 优先解码，最终仅接受 6～12 位数字。
    private static func normalizeNumber(_ digits: String) -> String {
        let value = digits.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count == 11, value.first == "8" {
            let decoded = DistIdDecoder.decode(value)
            if isPlainBikeNo(decoded) { return decoded }
        }
        return isPlainBikeNo(value) ? value : ""
    }

    private static func isPlainBikeNo(_ value: String) -> Bool {
        (6...12).contains(value.count) && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// 百分号解码时保留 +，避免被当成空格。
    private static func percentDecode(_ text: String) -> String {
        text.replacingOccurrences(of: "+", with: "%2B").removingPercentEncoding ?? text
    }
}
