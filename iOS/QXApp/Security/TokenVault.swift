import Foundation
import CryptoKit

/// TokenStore 的 iOS 版本：明文一律不落盘，落盘内容是 `enc1:` + base64(iv + 密文)。
///
/// Android 用 Android Keystore 里的不可导出 AES 密钥；iOS 的等价物是
/// Keychain 中保存的 256 位对称密钥（kSecAttrAccessibleAfterFirstUnlock），
/// 再用 CryptoKit AES-GCM 加解密。格式前缀保持一致，便于将来互导。
enum TokenVault {

    private static let prefix = "enc1:"
    private static let keyAccount = "qx_token_aes_key"
    /// 首次使用时只生成一把密钥；并发加密/解密必须拿到同一把，否则先写入的密文会解不开。
    private static let keyLock = NSLock()
    private static var cachedKey: SymmetricKey?

    static func encrypt(_ plain: String) -> String {
        guard !plain.isEmpty, let key = symmetricKey() else { return "" }
        do {
            let sealed = try AES.GCM.seal(Data(plain.utf8), using: key)
            guard let combined = sealed.combined else { return "" }
            return prefix + combined.base64EncodedString()
        } catch {
            return ""
        }
    }

    static func decrypt(_ stored: String?) -> String {
        guard let raw = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ""
        }
        // 旧版明文没有前缀，原样返回，下次保存时会被重新加密覆盖
        guard raw.hasPrefix(prefix) else { return raw }
        guard let data = Data(base64Encoded: String(raw.dropFirst(prefix.count))),
              let key = symmetricKey() else { return "" }
        do {
            let box = try AES.GCM.SealedBox(combined: data)
            let plain = try AES.GCM.open(box, using: key)
            return String(data: plain, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    private static func symmetricKey() -> SymmetricKey? {
        keyLock.lock()
        defer { keyLock.unlock() }
        if let cachedKey { return cachedKey }
        if let stored = Keychain.string(for: keyAccount),
           let data = Data(base64Encoded: stored), data.count == 32 {
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        }
        let fresh = SymmetricKey(size: .bits256)
        let data = fresh.withUnsafeBytes { Data($0) }
        guard Keychain.set(data.base64EncodedString(), for: keyAccount) else { return nil }
        cachedKey = fresh
        return fresh
    }
}
