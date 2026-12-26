import XCTest

/// 仅用于在模拟器里把主要界面拍下来，方便没有安装条件时查看真实 UI。
/// 不做业务断言：每一步失败都继续，尽量多出几张图。
final class ScreenshotUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = true

        // 系统权限弹窗出现时自动点允许，避免挡住截图
        addUIInterruptionMonitor(withDescription: "系统权限弹窗") { alert in
            for title in ["允许", "使用 App 时允许", "仅允许一次", "好", "Allow", "Allow While Using App"] {
                let button = alert.buttons[title]
                if button.exists {
                    button.tap()
                    return true
                }
            }
            return false
        }

        app = XCUIApplication()
        app.launch()

        // 底部操作区的「账单」入口是主界面的稳定标志
        _ = app.buttons["账单"].waitForExistence(timeout: 40)
        Thread.sleep(forTimeInterval: 4)
    }

    func testCaptureMainScreens() throws {
        shoot("01-主界面")

        capture("账单", "02-账单")
        capture("设置", "03-设置")
        captureAbout()
        capture("列表", "05-车辆列表")
        capture("蓝牙", "06-蓝牙")
        capture("扫码", "07-扫码")
    }

    /// 关于页内容较长，滚动到底再拍一张，用于确认赞赏码等资源确实打进包里
    private func captureAbout() {
        let button = app.buttons["关于"]
        guard button.waitForExistence(timeout: 6) else {
            shoot("04-关于-入口未找到")
            return
        }
        button.tap()
        Thread.sleep(forTimeInterval: 2.5)
        shoot("04-关于")
        app.swipeUp()
        Thread.sleep(forTimeInterval: 1)
        app.swipeUp()
        Thread.sleep(forTimeInterval: 2)
        shoot("04b-关于-赞赏码")
        dismissSheet()
        Thread.sleep(forTimeInterval: 1)
    }

    /// 点开某个入口截图后关闭，失败也继续下一个
    private func capture(_ entry: String, _ name: String) {
        let button = app.buttons[entry]
        guard button.waitForExistence(timeout: 6) else {
            shoot("\(name)-入口未找到")
            return
        }
        button.tap()
        Thread.sleep(forTimeInterval: 2.5)
        shoot(name)
        dismissSheet()
        Thread.sleep(forTimeInterval: 1)
    }

    private func dismissSheet() {
        for title in ["关闭", "完成", "取消"] {
            let button = app.buttons[title]
            if button.exists && button.isHittable {
                button.tap()
                return
            }
        }
        app.swipeDown()
    }

    private func shoot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
