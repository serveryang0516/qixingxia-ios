import Foundation

/// 美团接口返回的是深度嵌套的 JSON，Android 端全部用字符串游标扫描取值（Api.findField 等）。
/// 这里逐行照搬，保证同一份响应在两端解析出同样的结果。
public enum JsonScan {

    public static func pick(_ json: String?, _ key: String) -> String {
        findField(json, key)
    }

    public static func findField(_ json: String?, _ key: String) -> String {
        guard let s = json else { return "" }
        let pattern = "\"" + key + "\":\""
        if let range = s.range(of: pattern) {
            let rest = s[range.upperBound...]
            if let end = rest.firstIndex(of: "\"") {
                return String(rest[rest.startIndex..<end])
            }
        }
        let pattern2 = "\"" + key + "\":"
        if let range = s.range(of: pattern2) {
            let rest = s[range.upperBound...]
            var value = ""
            for ch in rest {
                if ch.isNumber || ch == "." || ch == "-" {
                    value.append(ch)
                } else {
                    break
                }
            }
            return value
        }
        return ""
    }

    public static func findCode(_ json: String?) -> String {
        findField(json, "code")
    }

    public static func pickStr(_ src: String?, _ key: String) -> String {
        guard let s = src else { return "" }
        let marker = "\"" + key + "\":\""
        guard let range = s.range(of: marker) else { return "" }
        let rest = s[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return "" }
        return String(rest[rest.startIndex..<end])
    }

    public static func pickNum(_ src: String?, _ key: String) -> Double {
        guard let s = src else { return 0 }
        let marker = "\"" + key + "\":"
        guard let range = s.range(of: marker) else { return 0 }
        let rest = s[range.upperBound...]
        var value = ""
        for ch in rest {
            if ch.isNumber || ch == "." || ch == "-" {
                value.append(ch)
            } else {
                break
            }
        }
        return Double(value) ?? 0
    }

    /// 从 "code":123 / "code":"123" 两种写法里取第一个出现的 code
    public static func codeValue(_ raw: String?) -> String {
        guard let s = raw else { return "" }
        let patterns = ["\"code\":\"", "\"code\":"]
        for pattern in patterns {
            if let range = s.range(of: pattern) {
                let rest = s[range.upperBound...]
                var value = ""
                for ch in rest {
                    if ch.isNumber || ch == "-" {
                        value.append(ch)
                    } else {
                        break
                    }
                }
                if !value.isEmpty { return value }
            }
        }
        return ""
    }
}
