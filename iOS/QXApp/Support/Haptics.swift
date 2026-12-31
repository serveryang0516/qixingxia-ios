import UIKit
import CoreHaptics

/// 触觉反馈：与 Android Fx.press / vibrateSuccess 对齐。
///
/// - 普通按钮：KEYBOARD_TAP 轻触
/// - 主操作按钮：LONG_PRESS 稍重
/// - 开锁/还车/响铃成功：两次短震（Android [0,55,70,55]），强度由设置项无极调节
/// - 靠近车辆：两次长震（Android [0,180,100,180]）
@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy)
    private static var engine: CHHapticEngine?

    /// 设置项键名：成功震动强度 0~100（0 为关闭），默认最强
    static let intensityKey = "haptic_intensity"

    static var successIntensity: Int {
        let value = Settings.int(intensityKey, 100)
        return min(100, max(0, value))
    }

    static func setSuccessIntensity(_ value: Int) {
        Settings.set(intensityKey, min(100, max(0, value)))
    }

    static func tap() {
        light.impactOccurred()
    }

    static func strong() {
        medium.impactOccurred()
    }

    /// 开锁/还车/响铃成功：两次短震。Android 是 waveform [0,55,70,55]，
    /// iOS 的 UIImpactFeedbackGenerator 无法连续两下不同强度，这里用 CoreHaptics
    /// 按设置项强度播放两次 transient；设备不支持时回退 heavy 触感。
    static func success() {
        let level = Double(successIntensity) / 100.0
        guard level > 0.01 else { return }
        if playSuccess(level: level) { return }
        heavy.impactOccurred(intensity: CGFloat(level))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.125) {
            heavy.impactOccurred(intensity: CGFloat(level))
        }
    }

    static func nearby() {
        heavy.impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
            heavy.impactOccurred()
        }
    }

    /// 播放两次可调强度的短震：成功返回 true，不支持则返回 false 交给回退逻辑
    private static func playSuccess(level: Double) -> Bool {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return false }
        do {
            if engine == nil {
                let created = try CHHapticEngine()
                created.isAutoShutdownEnabled = true
                engine = created
            }
            guard let engine = engine else { return false }
            try engine.start()
            let intensity = Float(level)
            let events = [0.0, 0.125].map { time in
                CHHapticEvent(eventType: .hapticTransient, parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.7)
                ], relativeTime: time)
            }
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticEngine.currentTime())
            return true
        } catch {
            return false
        }
    }
}
