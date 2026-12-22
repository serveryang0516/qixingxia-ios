import Foundation
import CryptoKit
import Security

/// TLS 公钥指纹校验（对应 Android Guard.verifyPin）。
///
/// 只信任这两枚 SPKI SHA-256：叶证书与中间 CA 任一命中即放行，
/// 这样美团轮换叶证书时不必发版。握手阶段校验失败直接断开，不发任何账号数据。
final class PinnedSession: NSObject, URLSessionDelegate {

    static let shared = PinnedSession()

    /// 与 Android Guard.PINS 完全一致
    private let pins: Set<String> = [
        "aX6O/OTbp9ZNBxLE7cJTRL/gh1XaOQ4Ry4ljnd82iz4=",
        "SDG5orEv8iX6MNenIAxa8nQFNpROB/6+llsZdXHZNqs="
    ]

    private(set) lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard evaluate(trust: trust) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    /// 校验整条证书链里是否有任一公钥命中固定指纹
    func evaluate(trust: SecTrust) -> Bool {
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else { return false }
        let count = SecTrustGetCertificateCount(trust)
        guard count > 0 else { return false }
        for index in 0..<count {
            guard let certificate = SecTrustGetCertificateAtIndex(trust, index),
                  let publicKey = SecCertificateCopyKey(certificate),
                  let raw = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
                continue
            }
            if pins.contains(PinnedSession.spkiHash(rawKey: raw, key: publicKey)) {
                return true
            }
        }
        return false
    }

    /// SecKeyCopyExternalRepresentation 返回的是 04||X||Y，需要补上 X.509 头再算指纹
    private static func spkiHash(rawKey: Data, key: SecKey) -> String {
        var spki: Data
        if let attributes = SecKeyCopyAttributes(key) as? [String: Any],
           let size = attributes[kSecAttrKeySizeInBits as String] as? Int, size == 256 {
            let header: [UInt8] = [
                0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
                0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00
            ]
            spki = Data(header)
            spki.append(rawKey)
        } else {
            spki = rawKey
        }
        let digest = SHA256.hash(data: spki)
        return Data(digest).base64EncodedString()
    }

    // MARK: - 便捷请求

    func postJSON(url: URL, body: [String: Any], timeout: TimeInterval = 15) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AccountError.network
        }
        guard data.count <= 2 * 1024 * 1024 else { throw AccountError.network }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AccountError.network
        }
        if http.statusCode >= 500 { throw AccountError.network }
        return object
    }

    func getJSON(url: URL, timeout: TimeInterval = 10) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await session.data(for: request)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AccountError.network
        }
        return object
    }
}

enum AccountError: Error {
    case network
    case sessionInvalid
    case local
    case server(String)
}
