import UIKit

/// 触觉反馈：与 Android Fx.press / vibrateSuccess 对齐。
///
/// - 普通按钮：KEYBOARD_TAP 轻触
/// - 主操作按钮：LONG_PRESS 稍重
/// - 开锁/还车/响铃成功：两次短震（Android [0,55,70,55]）
/// - 靠近车辆：两次长震（Android [0,180,100,180]）
@MainActor
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy)

    static func tap() {
        light.impactOccurred()
    }

    static func strong() {
        medium.impactOccurred()
    }

    static func success() {
        medium.impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.125) {
            medium.impactOccurred()
        }
    }

    static func nearby() {
        heavy.impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
            heavy.impactOccurred()
        }
    }
}
