import Foundation
import CryptoKit

/// 服务端签发的离线登录凭证：ECDSA P-256 验签，只用于启动时快速判断登录状态。
/// 凭证不能替代开锁、还车、扫码前的在线校验。
enum OfflineToken {

    /// 服务端离线凭证签名公钥（P-256 SPKI，Base64）
    private static let publicKeyBase64 =
        "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAERP2ftKC+srzQkPg9Jbp+UNyHfzzmh1MH3O9QMSZ6BxCFND"
        + "/pqJg6F+RQXiL7PCRoe6pRQaRf3avkXbqBrTrtdA=="

    struct Claims {
        let username: String
        let issuedAt: Int64
        let expiresAt: Int64
        let accountExpiresAt: Int64
        let deviceKeyHash: String
    }

    private static var cachedKey: P256.Signing.PublicKey?

    /// 验签并校验有效期；任何异常或格式不符都返回 nil
    static func verify(_ token: String?, now: Int64 = Int64(Date().timeIntervalSince1970)) -> Claims? {
        guard let raw = token, !raw.isEmpty, raw.count <= 4096 else { return nil }
        guard let dot = raw.firstIndex(of: ".") else { return nil }
        let body = String(raw[raw.startIndex..<dot])
        let signature = String(raw[raw.index(after: dot)...])
        guard !body.isEmpty, !signature.isEmpty else { return nil }

        // 服务端与 Android 端一致：签名对象是 Base64URL 编码后的 body 字符串本身，
        // 不是解码后的 JSON，否则每次离线校验都会验签失败。
        guard let publicKey = key(),
              let signatureData = decodeURL(signature),
              let signatureValue = try? P256.Signing.ECDSASignature(derRepresentation: signatureData),
              (try? publicKey.isValidSignature(signatureValue, for: Data(body.utf8))) == true,
              let bodyData = decodeURL(body) else {
            return nil
        }
        guard let payload = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] else {
            return nil
        }
        guard (payload["v"] as? Int) == 1 else { return nil }
        let username = payload["sub"] as? String ?? ""
        let issuedAt = (payload["iat"] as? NSNumber)?.int64Value ?? 0
        let expiresAt = (payload["exp"] as? NSNumber)?.int64Value ?? 0
        let accountExpiresAt = (payload["acc"] as? NSNumber)?.int64Value ?? 0
        guard username.range(of: "^[A-Za-z0-9_]{3,32}$", options: .regularExpression) != nil else {
            return nil
        }
        guard expiresAt > now else { return nil }
        guard issuedAt <= now + 300 else { return nil }
        if accountExpiresAt > 0 && accountExpiresAt <= now { return nil }
        return Claims(
            username: username,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            accountExpiresAt: accountExpiresAt,
            deviceKeyHash: payload["dev"] as? String ?? ""
        )
    }

    private static func key() -> P256.Signing.PublicKey? {
        if let cached = cachedKey { return cached }
        guard let spki = Data(base64Encoded: publicKeyBase64) else { return nil }
        // 去掉 26 字节 SPKI 头，取 04||X||Y
        guard spki.count == 91 else { return nil }
        let raw = spki.suffix(65)
        guard let key = try? P256.Signing.PublicKey(x963Representation: raw) else { return nil }
        cachedKey = key
        return key
    }

    private static func decodeURL(_ value: String) -> Data? {
        var text = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = text.count % 4
        if remainder == 2 { text += "==" } else if remainder == 3 { text += "=" }
        return Data(base64Encoded: text)
    }
}
