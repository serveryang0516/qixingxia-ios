import Foundation

/// 账号相关纯逻辑，供 iOS 会话与界面共用并可直接回归测试。
public enum AccountLogic {

    public static func inputError(user: String, password: String) -> String? {
        if user.range(of: "^[A-Za-z0-9_]{3,32}$", options: .regularExpression) == nil {
            return "INVALID_INPUT"
        }
        if password.count < 8 || password.count > 128 { return "INVALID_INPUT" }
        return nil
    }

    /// remainingSeconds 的单位是秒，直接转换为 Foundation 的 TimeInterval。
    public static func sessionValidUntil(remainingSeconds: Int64, now: Date = Date()) -> Date? {
        guard remainingSeconds > 0 else { return nil }
        return now.addingTimeInterval(TimeInterval(remainingSeconds))
    }

    /// 持久化完整设备标识，避免首次和后续启动采用不同格式。
    /// 旧版只存了 64 位摘要，其后启动一直使用 b1 + 完整摘要，迁移时保持该标识不变。
    public static func canonicalDeviceId(stored: String?, generatedHash: String) -> String {
        let value = stored?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if value.range(of: "^(?:a1[0-9a-f]{46}|b1[0-9a-f]{64})$", options: .regularExpression) != nil {
            return value
        }
        if value.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil {
            return "b1" + value
        }
        let hash = generatedHash.lowercased()
        guard hash.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return "" }
        return "a1" + hash.prefix(46)
    }
}
