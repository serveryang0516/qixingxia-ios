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

    /// 服务端识别的应用包名，与 Android 保持一致。
    /// 不能取 Bundle.main.bundleIdentifier：ipa 重签（Sideloadly / AltStore 等）常会改写
    /// Bundle ID，一旦改写服务端就判 APP_MISMATCH，设备指纹也会跟着变、重装后像换了台设备。
    static let bundleId = "com.meituan.biketool"

    /// 客户端版本号，与服务端 latestVersion 比较；保持与 Android 6.60(271) 对齐
    static var clientVersion: Int {
        if let text = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
           let value = Int(text) {
            return value
        }
        return 271
    }

    /// 展示用版本名，与 Android appVersionName 一致；读不到安装包信息时回落 6.60
    static var versionName: String {
        if let text = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           !text.isEmpty {
            return text
        }
        return "6.60"
    }

    /// 设备指纹：只上报摘要，不上报原始标识。
    /// Android 用 ANDROID_ID；iOS 用 identifierForVendor，并落 Keychain 保证重装后不变。
    static var deviceId: String {
        let vendor: String
        if let value = UIDevice.current.identifierForVendor?.uuidString {
            vendor = value
        } else {
            vendor = UUID().uuidString
        }
        let digest = SHA256.hash(data: Data("qx-device:\(vendor):\(bundleId)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let identifier = AccountLogic.canonicalDeviceId(
            stored: Keychain.string(for: "qx_vendor_id"), generatedHash: hex)
        Keychain.set(identifier, for: "qx_vendor_id")
        return identifier
    }

    /// 仅用于管理端展示的设备名称
    static var deviceName: String {
        let name = "\(UIDevice.current.model) \(UIDevice.current.systemName)\(UIDevice.current.systemVersion)"
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return String(name.prefix(60))
    }

    /// 服务端应用的证书摘要：与 Android Guard.EXPECT_CERT 一致，固定不可覆盖。
    static var certSha256: String { certSha256Default }
}
