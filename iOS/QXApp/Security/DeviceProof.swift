import Foundation
import CryptoKit
import Security

/// 设备证明（对应 Android DeviceProof）。
///
/// Android 用 Keystore 里的不可导出 EC 私钥签 `QXAUTH1` 报文；
/// iOS 用 Secure Enclave 里的 P-256 私钥签同一条报文，差别只有两点：
/// 1. `SecKeyCreateSignature` 的 `.ecdsaSignatureMessageX962SHA256` 与 Java 的
///    `SHA256withECDSA` 一样输出 DER，可直接沿用服务端验签逻辑；
/// 2. 公钥要自己拼成 X.509 SPKI（Android 的 `PublicKey.getEncoded()` 就是这个格式），
///    否则服务端用 X509EncodedKeySpec 解析会失败。
enum DeviceProof {

    private static let tag = "com.meituan.biketool.device_proof_v1"
    private static var cachedHash: String?

    // MARK: - 请求体

    /// 把 timestamp / nonce / signature（可选 devicePublicKey）写入请求体
    static func addTo(_ body: inout [String: Any], action: String, subject: String,
                      deviceId: String, includePublicKey: Bool) throws {
        let key = try privateKey()
        let timestamp = Int64(Date().timeIntervalSince1970)
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes) == errSecSuccess else {
            throw KeyError.random
        }
        let nonce = base64URL(Data(nonceBytes))

        let message = "QXAUTH1\n\(action)\n\(subject)\n\(deviceId)\n\(timestamp)\n\(nonce)"
        let signature = try sign(message: message, with: key)

        if includePublicKey {
            body["devicePublicKey"] = base64URL(try publicKeySPKI())
        }
        body["timestamp"] = timestamp
        body["nonce"] = nonce
        body["signature"] = base64URL(signature)
    }

    /// 设备证明公钥的 SHA-256（Base64URL），用于离线凭证的设备绑定比对
    static var keyHash: String {
        if let cached = cachedHash { return cached }
        guard let spki = try? publicKeySPKI() else { return "" }
        let digest = SHA256.hash(data: spki)
        let value = base64URL(Data(digest))
        cachedHash = value
        return value
    }

    // MARK: - 密钥

    private static func privateKey() throws -> SecKey {
        if let existing = existingPrivateKey() {
            return existing
        }
        // 清掉可能残留的半成品（有私钥无公钥的情况）
        SecItemDelete(baseQuery as CFDictionary)

        var error: Unmanaged<CFError>?
        // Secure Enclave 私钥必须带 privateKeyUsage 用途标记，否则 SecKeyCreateRandomKey 直接返回 errSecParam，
        // 结果是账号登录/注册全部报「设备密钥不可用」。
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            .privateKeyUsage,
            &error
        ) else {
            throw error?.takeRetainedValue() ?? KeyError.accessControl
        }

        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: Data(tag.utf8),
                kSecAttrAccessControl as String: access
            ]
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw error?.takeRetainedValue() ?? KeyError.generate
        }
        cachedHash = nil
        return key
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom
        ]
    }

    private static func existingPrivateKey() -> SecKey? {
        var query = baseQuery
        query[kSecReturnRef as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else {
            return nil
        }
        return (result as! SecKey)
    }

    private static func sign(message: String, with key: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            key,
            .ecdsaSignatureMessageX962SHA256,
            Data(message.utf8) as CFData,
            &error
        ) else {
            throw error?.takeRetainedValue() ?? KeyError.sign
        }
        return signature as Data
    }

    /// X.509 SubjectPublicKeyInfo（prime256v1）
    private static func publicKeySPKI() throws -> Data {
        let key = try privateKey()
        guard let publicKey = SecKeyCopyPublicKey(key),
              let raw = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              raw.count == 65, raw.first == 0x04 else {
            throw KeyError.publicKey
        }
        // 26 字节固定头 + 04||X||Y（65 字节）
        let header: [UInt8] = [
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
            0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00
        ]
        var spki = Data(header)
        spki.append(raw)
        return spki
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    enum KeyError: Error {
        case random
        case accessControl
        case generate
        case sign
        case publicKey
    }
}
