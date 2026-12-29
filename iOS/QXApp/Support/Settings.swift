import Foundation

/// Prefs 的 iOS 版本：Android 用 SharedPreferences("biketool")，
/// 这里用同一个 UserDefaults suite，键名保持一致，方便日志与排查对齐。
enum Settings {

    /// 旧版本曾给所有键加过这个前缀，读取时自动迁移到裸键（与 Android 同名）
    private static let legacyPrefix = "biketool."

    static func string(_ key: String, _ fallback: String = "") -> String {
        let defaults = UserDefaults.standard
        if let value = defaults.string(forKey: key) { return value }
        if let legacy = defaults.string(forKey: legacyPrefix + key) {
            defaults.set(legacy, forKey: key)
            defaults.removeObject(forKey: legacyPrefix + key)
            return legacy
        }
        return fallback
    }

    static func set(_ key: String, _ value: String) {
        UserDefaults.standard.set(value, forKey: key)
    }

    /// 与 Android Prefs.setSync 一致：会话、账号名等关键键立刻落盘，
    /// 避免刚登录就退出进程时丢数据。
    static func setSync(_ key: String, _ value: String) {
        UserDefaults.standard.set(value, forKey: key)
        UserDefaults.standard.synchronize()
    }

    static func int(_ key: String, _ fallback: Int = 0) -> Int {
        let defaults = UserDefaults.standard
        if let stored = defaults.object(forKey: key) as? Int { return stored }
        if let legacy = defaults.object(forKey: legacyPrefix + key) as? Int {
            defaults.set(legacy, forKey: key)
            defaults.removeObject(forKey: legacyPrefix + key)
            return legacy
        }
        return fallback
    }

    static func set(_ key: String, _ value: Int) {
        UserDefaults.standard.set(value, forKey: key)
    }

    static func bool(_ key: String, _ fallback: Bool = false) -> Bool {
        let defaults = UserDefaults.standard
        if let stored = defaults.object(forKey: key) as? Bool { return stored }
        if let legacy = defaults.object(forKey: legacyPrefix + key) as? Bool {
            defaults.set(legacy, forKey: key)
            defaults.removeObject(forKey: legacyPrefix + key)
            return legacy
        }
        return fallback
    }

    static func set(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
    }

    static func remove(_ key: String) {
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: legacyPrefix + key)
    }
}
