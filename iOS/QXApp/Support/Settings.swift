import Foundation

/// Prefs 的 iOS 版本：Android 用 SharedPreferences("biketool")，
/// 这里用同一个 UserDefaults suite，键名保持一致，方便日志与排查对齐。
enum Settings {

    private static let prefix = "biketool."

    static func string(_ key: String, _ fallback: String = "") -> String {
        UserDefaults.standard.string(forKey: prefix + key) ?? fallback
    }

    static func set(_ key: String, _ value: String) {
        UserDefaults.standard.set(value, forKey: prefix + key)
    }

    static func int(_ key: String, _ fallback: Int = 0) -> Int {
        let stored = UserDefaults.standard.object(forKey: prefix + key) as? Int
        return stored ?? fallback
    }

    static func set(_ key: String, _ value: Int) {
        UserDefaults.standard.set(value, forKey: prefix + key)
    }

    static func bool(_ key: String, _ fallback: Bool = false) -> Bool {
        let stored = UserDefaults.standard.object(forKey: prefix + key) as? Bool
        return stored ?? fallback
    }

    static func set(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: prefix + key)
    }

    static func remove(_ key: String) {
        UserDefaults.standard.removeObject(forKey: prefix + key)
    }
}
