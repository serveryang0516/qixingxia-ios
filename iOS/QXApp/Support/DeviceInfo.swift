import Foundation
import UIKit
import CryptoKit

/// 设备身份与证书摘要。
///
/// Android 端 Guard 会校验包名 / 签名证书 / dex 摘要，iOS 没有对应机制，
/// 这里只保留服务端校验需要的两个值：deviceId 与 cert。
/// cert 默认沿用正式签名的证书摘要，保证服务端 APP 校验口径不变。
enum DeviceInfo {

    /// 与 Android 端 Guard.EXPECT_CERT 相同
    static let certSha256Default = "b8cd906c92957240a9b1e287a815e08373353345e9e6f54412a45ad3938ccd0e"

    static var bundleId: String {
        Bundle.main.bundleIdentifier ?? "com.meituan.biketool"
    }

    /// 客户端版本号，与服务端 latestVersion 比较；保持与 Android 6.60(271) 对齐
    static var clientVersion: Int {
        if let text = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
           let value = Int(text) {
            return value
        }
        return 271
    }

    /// 设备指纹：只上报摘要，不上报原始标识。
    /// Android 用 ANDROID_ID；iOS 用 identifierForVendor，并落 Keychain 保证重装后不变。
    static var deviceId: String {
        if let saved = Keychain.string(for: "qx_vendor_id"), saved.count >= 32 {
            return "b1" + saved
        }
        let vendor: String
        if let value = UIDevice.current.identifierForVendor?.uuidString {
            vendor = value
        } else {
            vendor = UUID().uuidString
        }
        let digest = SHA256.hash(data: Data("qx-device:\(vendor):\(bundleId)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        Keychain.set(hex, for: "qx_vendor_id")
        return "a1" + String(hex.prefix(46))
    }

    /// 仅用于管理端展示的设备名称
    static var deviceName: String {
        let name = "\(UIDevice.current.model) \(UIDevice.current.systemName)\(UIDevice.current.systemVersion)"
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return String(name.prefix(60))
    }

    /// 服务端应用的证书摘要，可在设置里覆盖
    static var certSha256: String {
        let saved = Settings.string("app_cert", "")
        return saved.isEmpty ? certSha256Default : saved
    }
}
