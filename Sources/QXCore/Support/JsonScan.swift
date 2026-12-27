import Foundation

/// 美团接口返回的是深度嵌套的 JSON，Android 端全部用字符串游标扫描取值（Api.findField 等）。
/// 这里逐行照搬，保证同一份响应在两端解析出同样的结果。
public enum JsonScan {

    public static func pick(_ json: String?, _ key: String) -> String {
        findField(json, key)
    }

    public static func findField(_ json: String?, _ key: String) -> String {
        scan(json, key, stringOnly: false)
    }

    public static func findCode(_ json: String?) -> String {
        findField(json, "code")
    }

    public static func pickStr(_ src: String?, _ key: String) -> String {
        scan(src, key, stringOnly: true)
    }

    public static func pickNum(_ src: String?, _ key: String) -> Double {
        Double(scan(src, key, stringOnly: false)) ?? 0
    }

    /// 从 "code":123 / "code":"123" 两种写法里取第一个出现的 code
    public static func codeValue(_ raw: String?) -> String {
        findField(raw, "code")
    }

    /// 保留 Android 字符串游标的返回形式，但允许 JSON 空白、转义引号和科学计数法。
    private static func scan(_ source: String?, _ key: String, stringOnly: Bool) -> String {
        guard let text = source, !key.isEmpty else { return "" }
        let marker = "\"\(key)\""
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let keyRange = text.range(of: marker, range: searchStart..<text.endIndex) {
            var cursor = keyRange.upperBound
            while cursor < text.endIndex, text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            guard cursor < text.endIndex, text[cursor] == ":" else {
                searchStart = keyRange.upperBound
                continue
            }
            cursor = text.index(after: cursor)
            while cursor < text.endIndex, text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            guard cursor < text.endIndex else { return "" }

            if text[cursor] == "\"" {
                cursor = text.index(after: cursor)
                var value = ""
                var escaped = false
                while cursor < text.endIndex {
                    let ch = text[cursor]
                    if escaped {
                        value.append(ch)
                        escaped = false
                    } else if ch == "\\" {
                        value.append(ch)
                        escaped = true
                    } else if ch == "\"" {
                        return value
                    } else {
                        value.append(ch)
                    }
                    cursor = text.index(after: cursor)
                }
                return ""
            }

            if !stringOnly {
                var value = ""
                while cursor < text.endIndex {
                    let ch = text[cursor]
                    guard ch.isNumber || ch == "." || ch == "-" || ch == "+"
                            || ch == "e" || ch == "E" else { break }
                    value.append(ch)
                    cursor = text.index(after: cursor)
                }
                if value.contains(where: { $0.isNumber }) { return value }
            }
            // 同名键可能先以对象/数组/null 出现，后面才是字符串或数字；
            // 与 Android `"key":"` 优先查找的语义一致，继续扫描后续同名键。
            searchStart = keyRange.upperBound
        }
        return ""
    }
}
