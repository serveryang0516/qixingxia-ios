import Foundation

/// 有序表单，对应 Android 端的 LinkedHashMap<String, String>。
/// 美团接口对参数顺序敏感（部分接口顺序错了会返回 data=null），必须保持 put 的先后。
public struct APIForm {

    public private(set) var items: [(key: String, value: String)] = []

    public init() {}

    public init(_ pairs: [(String, String)]) {
        items = pairs.map { (key: $0.0, value: $0.1) }
    }

    @discardableResult
    public mutating func put(_ key: String, _ value: String?) -> APIForm {
        items.append((key: key, value: value ?? ""))
        return self
    }

    public mutating func putAll(_ other: APIForm) {
        items.append(contentsOf: other.items)
    }

    public mutating func putAll(_ pairs: [String: String]) {
        for key in pairs.keys.sorted() {
            items.append((key: key, value: pairs[key] ?? ""))
        }
    }

    public var encoded: String {
        items.map { "\(APIForm.encode($0.key))=\(APIForm.encode($0.value))" }.joined(separator: "&")
    }

    /// 与 java.net.URLEncoder.encode(s, "UTF-8") 完全一致：
    /// 保留 0-9 A-Z a-z - . * _，空格转 '+'，其余按 UTF-8 字节转 %XX。
    public static func encode(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for byte in Array(text.utf8) {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x2A, 0x5F:
                out.append(Character(UnicodeScalar(byte)))
            case 0x20:
                out.append("+")
            default:
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }
}
