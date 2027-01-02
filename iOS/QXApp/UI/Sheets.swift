import UIKit
import SwiftUI
import WebKit
import Photos
import CoreBluetooth
import CoreImage.CIFilterBuiltins

// MARK: - 安卓风格弹窗容器

enum QXDialogPlacement { case center, bottom }

/// 弹窗当前可用的高度（已扣掉键盘），供内部需要自己定高的列表使用；
/// 0 表示拿不到（不在弹窗里）。
private struct QXDialogMaxHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var qxDialogMaxHeight: CGFloat {
        get { self[QXDialogMaxHeightKey.self] }
        set { self[QXDialogMaxHeightKey.self] = newValue }
    }
}


/// 测量弹窗内容的真实高度：ScrollView 在无高度约束时会撑满整屏，
/// 配合 AndroidDialog 的 ignoresSafeArea 就会顶到状态栏，标题被时间盖住。
private struct QXContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct AndroidDialog<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let widthRatio: CGFloat
    let heightRatio: CGFloat?
    let placement: QXDialogPlacement
    let dim: Double
    let cornerRadius: CGFloat
    let landscapeRatio: CGFloat
    let dismissOnDim: Bool
    /// 横屏时改成居中：Android BleDialog 是 `setGravity(land ? CENTER : BOTTOM)`，
    /// 其它底部弹窗（车辆列表、关于、账单）横竖屏都贴底。
    let centerInLandscape: Bool
    let background: AnyView
    let content: Content
    @StateObject private var keyboard = QXKeyboardObserver()

    init(widthRatio: CGFloat = 0.9, heightRatio: CGFloat? = nil,
         placement: QXDialogPlacement = .center, dim: Double = 0.5,
         cornerRadius: CGFloat = 20, landscapeRatio: CGFloat = 0.72,
         dismissOnDim: Bool = true, centerInLandscape: Bool = false,
         background: AnyView = AnyView(Color.white),
         @ViewBuilder content: () -> Content) {
        self.widthRatio = widthRatio
        self.heightRatio = heightRatio
        self.placement = placement
        self.dim = dim
        self.cornerRadius = cornerRadius
        self.landscapeRatio = landscapeRatio
        self.dismissOnDim = dismissOnDim
        self.centerInLandscape = centerInLandscape
        self.background = background
        self.content = content()
    }

    var body: some View {
        GeometryReader { geo in
            // 键盘弹起时把可用区域变矮，卡片自然上移，不再被输入法盖住；
            // 再让出状态栏高度，否则竖屏时卡片顶边会钻到时间下面。
            // fullScreenCover 里系统有时已按键盘收缩过几何高度，那种情况不能再扣一次，
            // 否则弹窗会被压成只剩一条（用几何高度是否已小于窗口高度来判断）。
            let topInset = QXScreenInsets.top
            let shrunkBySystem = geo.size.height < QXScreenInsets.windowHeight - 1
            // 与安卓一致：弹窗可用区域就是整块窗口（安卓窗口铺满整屏，贴底弹窗只留 10dp）。
            // 不扣底部安全区，否则所有二级界面都会整体被顶高 34pt。
            let available = max(240, geo.size.height - (shrunkBySystem ? 0 : keyboard.height) - topInset)
            let landscape = geo.size.width > geo.size.height
            // 与 Android 一致：默认贴底的应用横屏也贴底，蓝牙面板横屏（Android setGravity CENTER）改居中
            let anchor: QXDialogPlacement =
                (centerInLandscape && landscape) ? .center : placement
            let width = landscape
                ? min(geo.size.width * landscapeRatio, 560)
                : geo.size.width * widthRatio
            ZStack(alignment: .top) {
                // 遮罩单独一层，铺满整屏（含状态栏），不受下面卡片让位影响
                Color.black.opacity(dim).ignoresSafeArea().onTapGesture {
                    if dismissOnDim { dismiss() }
                }
                ZStack(alignment: anchor == .bottom ? .bottom : .center) {
                    Group {
                        if let heightRatio {
                            content.frame(width: width, height: available * heightRatio)
                        } else {
                            // 不能在这里加 frame(maxHeight:)：带 maxHeight 的 frame 会把自己的
                            // 提案高度传给内容，ScrollView / 撑满型内容就会把整张白卡拉满屏。
                            content.frame(width: width)
                        }
                    }
                    .environment(\.qxDialogMaxHeight, available)
                    .background(background)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                    // 与 Android Fx.edge 一致：所有弹窗卡片统一 1dp 浅灰描边
                    .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(QXColor.edge, lineWidth: 1))
                    .padding(.bottom, anchor == .bottom ? 10 : 0)
                }
                .frame(width: geo.size.width, height: available)
                .padding(.top, topInset)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        // 只忽略容器安全区，键盘高度由 QXKeyboardObserver 自己量
        .ignoresSafeArea(.container)
        .background(QXClearBackground())
    }
}

/// 当前窗口的安全区尺寸
enum QXScreenInsets {
    static var window: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    static var top: CGFloat { window?.safeAreaInsets.top ?? 0 }

    static var windowHeight: CGFloat { window?.bounds.height ?? 0 }
}

/// 键盘遮挡高度：把通知里的键盘 frame 换算到 key window 后再算，横竖屏都准。
final class QXKeyboardObserver: ObservableObject {
    @Published var height: CGFloat = 0
    private var tokens: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        let update: (Notification) -> Void = { [weak self] note in
            guard let self else { return }
            guard let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            else { return }
            guard let window = QXScreenInsets.window else { return }
            let inWindow = window.convert(frame, from: nil)
            let overlap = max(0, window.bounds.maxY - inWindow.minY)
            if abs(overlap - self.height) > 0.5 { self.height = overlap }
        }
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillShowNotification,
                                         object: nil, queue: .main, using: update))
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification,
                                         object: nil, queue: .main, using: update))
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification,
                                         object: nil, queue: .main) { [weak self] _ in
            self?.height = 0
        })
    }

    deinit { tokens.forEach { NotificationCenter.default.removeObserver($0) } }
}

struct DialogHeader: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    var subtitle: String = ""
    var titleSize: CGFloat = 18
    /// 作为覆盖层展示时用自定义关闭动作，避免 dismiss 关掉父级页面。
    var onClose: (() -> Void)? = nil
    /// 关闭按钮尺寸与 ✕ 颜色：Android 登录弹窗是 32×32 / `#8A8F99`，
    /// 设置、账单、二维码等弹窗是 30×30 / `#5B5F69`。
    var closeSize: CGFloat = 30
    var closeColor: Color = Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255)

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: subtitle.isEmpty ? 0 : 3) {
                Text(title).font(.system(size: titleSize, weight: .bold)).foregroundColor(QXColor.text)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11)).foregroundColor(QXColor.sub)
                }
            }
            Spacer(minLength: 8)
            Button {
                if let onClose { onClose() } else { dismiss() }
            } label: {
                Text("✕").font(.system(size: 15)).foregroundColor(closeColor)
                    .frame(width: closeSize, height: closeSize)
                    .background(Color(red: 0xF5 / 255, green: 0xF6 / 255, blue: 0xF8 / 255), in: Circle())
                    // 与 Android Fx.edge 一致：浅灰 1dp 描边
                    .overlay(Circle().stroke(QXColor.edge, lineWidth: 1))
            }
            .accessibilityLabel("关闭")
        }
    }
}

struct QXClearBackground: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ uiViewController: Controller, context: Context) {}

    final class Controller: UIViewController {
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            var current: UIView? = view
            for _ in 0..<4 {
                current?.backgroundColor = .clear
                current = current?.superview
            }
        }
    }
}

// MARK: - 骑行侠账号

struct AccountLoginSheet: View {
    /// 与 Android AccountLoginDialog 的 passive 一致：被动打开时先提示账号已失效
    var passive: Bool = false
    @EnvironmentObject private var account: AccountSession
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""
    @State private var message = "登录后使用全部功能；注册后需等待管理员开通"
    @State private var normalMessage = true
    @State private var busy = false
    @State private var registered = false
    @State private var showUpdate = false
    /// 可用高度自己算：AndroidDialog 注入的 @Environment(\.qxDialogMaxHeight)
    /// 只对它内联的 content 生效，本弹窗是在别处挂上去的，读到的永远是 0。
    @StateObject private var keyboard = QXKeyboardObserver()
    private var dialogMaxHeight: CGFloat {
        max(240, QXScreenInsets.windowHeight - QXScreenInsets.top - keyboard.height)
    }
    /// 与 Android AccountLoginDialog 一致：内容装在 ScrollView 里，横屏放不下时可滚动
    @State private var contentHeight: CGFloat = 0
    private enum Field { case user, password }
    @FocusState private var focus: Field?

    var body: some View {
        AndroidDialog(widthRatio: 0.9, dim: 0.45) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                HStack {
                    Text("骑行侠账号").font(.system(size: 19, weight: .bold)).foregroundColor(QXColor.text)
                    Spacer()
                    // 与 Android AccountLoginDialog:105-113 一致：左 8 / 上下 4 的点击内边距
                    Button("关闭") { dismiss() }.font(.system(size: 13)).foregroundColor(QXColor.sub)
                        .padding(.leading, 8).padding(.vertical, 4)
                }
                // 与 Android AuthActivity 副标题一致（13 号 `#8A8F99`）
                Text("账号开通后使用，全部功能需要联网验证")
                    .font(.system(size: 13)).foregroundColor(Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 6)
                accountInput("用户名（3-32 位英文字母）", text: $username, secure: false, maxLength: 32, field: .user)
                    .padding(.top, 16)
                accountInput("密码（8-12 位）", text: $password, secure: true, maxLength: 12, field: .password)
                    .padding(.top, 10)
                Button { submit(register: false) } label: {
                    // 与 Android AccountLoginDialog 一致：按钮文字固定，进度只写在状态行
                    Text("登录")
                        .font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(maxWidth: .infinity).frame(height: 46)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 23)).qxEdge(23)
                }
                .disabled(busy).padding(.top, 16)
                Button { submit(register: true) } label: {
                    Text("注册")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 23)).qxEdge(23)
                }
                .disabled(busy).padding(.top, 9)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(normalMessage ? Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255) : QXColor.red)
                    // 与 Android AccountLoginDialog:141-148 一致：12 号、行距 3、上距 14
                    .lineSpacing(3)
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 14)
                if registered {
                    Button {
                        UIPasteboard.general.string = registrationReceipt
                        message = "注册信息已复制，发给管理员即可开通"
                        normalMessage = true
                    } label: {
                        Text("复制注册信息给管理员")
                            .font(.system(size: 12, weight: .medium)).foregroundColor(QXColor.blue)
                            .frame(maxWidth: .infinity).padding(.top, 8)
                    }
                }
                // 与 Android AuthActivity:125-133 脚注一致（11 号 `#979AA3`、行距 3、上距 18）
                Text("注册成功后不会自动登录，请等待管理员开通。断网、账号到期或停用时无法使用。")
                    .font(.system(size: 11)).foregroundColor(Color(red: 0x97 / 255, green: 0x9A / 255, blue: 0xA3 / 255))
                    .lineSpacing(3)
                    .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 18)
                }
                .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 16)
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: QXContentHeightKey.self, value: proxy.size.height)
                })
            }
            // 竖屏贴合内容（Android WRAP_CONTENT），横屏超出可用高度时内部滚动
            .frame(maxHeight: contentHeight > 0
                   ? min(contentHeight,
                         dialogMaxHeight > 0 ? max(200, dialogMaxHeight - 20)
                                             : UIScreen.main.bounds.height * 0.78)
                   : nil)
            .onPreferenceChange(QXContentHeightKey.self) { contentHeight = $0 }
        }
        // 与 Android AccountLoginDialog:253-267 一致：服务端停止旧版请求时的更新提示
        .overlay {
            if showUpdate {
                MeituanConfirmDialog(
                    title: "需要更新骑行侠",
                    // 服务端下发的是安卓安装包，iOS 不能拿它安装，只提示回原渠道取包
                    message: "请安装 v6.60（versionCode \(account.latestVersion)）或更高版本。服务端已停止接受旧版请求，更新后才能登录。\n\n请回到你安装时使用的分发渠道获取新版本安装包，覆盖安装即可，不需要退出账号。",
                    primary: "知道了",
                    secondary: nil,
                    onPrimary: { showUpdate = false }, onSecondary: {})
            }
        }
        .onAppear {
            username = account.username
            if passive {
                message = "账号未通过在线校验，请重新登录"
                normalMessage = false
            } else {
                // 与 Android AccountLoginDialog:70 一致：没有错误码时统一提示这句
                message = "登录后使用全部功能；注册后需等待管理员开通"
                normalMessage = true
            }
        }
    }

    private func accountInput(_ hint: String, text: Binding<String>, secure: Bool, maxLength: Int, field: Field) -> some View {
        Group {
            if secure { SecureField(hint, text: text).focused($focus, equals: field) }
            else { TextField(hint, text: text).textInputAutocapitalization(.never).focused($focus, equals: field) }
        }
        .autocorrectionDisabled().font(.system(size: 15)).foregroundColor(QXColor.text)
        .submitLabel(.done)
        .onSubmit { focus = nil }
        // 与 Android AccountLoginDialog.input（154-174）一致：`#F7F8FA` 底、圆角 12、
        // 单层 1pt `#E3E5E9` 描边、左右 14、高 46。
        // （AuthActivity 的整屏登录页是白底 r13/左右 15/高 50，那是另一套页面）
        .padding(.horizontal, 14).frame(height: 46)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 12)).qxEdge(12)
        .onChange(of: text.wrappedValue) { value in
            if value.count > maxLength { text.wrappedValue = String(value.prefix(maxLength)) }
        }
    }

    private var registrationReceipt: String {
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return """
        骑行侠注册回执
        账号：\(username)
        设备号：\(DeviceInfo.deviceId)
        版本：\(DeviceInfo.clientVersion)
        时间：\(fmt.string(from: Date()))
        状态：待管理员开通
        """
    }

    private func submit(register: Bool) {
        focus = nil
        // 与 Android AccountLoginDialog.submit 一致的界面层校验（服务端校验另有一套）
        guard username.range(of: "^[A-Za-z]{3,32}$", options: .regularExpression) != nil else {
            message = "用户名须为 3-32 位英文字母"
            normalMessage = false
            return
        }
        guard password.count >= 8, password.count <= 12 else {
            message = "密码长度须为 8-12 位"
            normalMessage = false
            return
        }
        busy = true
        message = register ? "正在注册…" : "正在登录…"; normalMessage = true
        Task {
            let result = register
                ? await account.register(user: username, password: password)
                : await account.login(user: username, password: password)
            busy = false
            if result.ok {
                if register {
                    password = ""
                    registered = true
                    message = "注册成功，请等待管理员开通后再登录"
                } else {
                    dismiss()
                }
            } else if result.updateRequired {
                // 与 Android AccountLoginDialog 一致：服务端要求更新时给出提示
                message = "当前版本已停止服务，必须更新后使用"
                normalMessage = false
                showUpdate = true
            } else {
                message = AccountSession.message(for: result.error)
                normalMessage = false
            }
        }
    }
}

struct AccountInfoSheet: View {
    @EnvironmentObject private var account: AccountSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // 与 Android showAccountInfoDialog 一致：直接走统一 showMeituanDialog 白卡，
        // 19 号标题、正文 14 号 `#5B5F69`、主按钮「关闭」在左（黄）「退出账号」在右（灰）、宽 0.86。
        MeituanConfirmDialog(
            title: "骑行侠账号",
            message: "账号：\(account.username.isEmpty ? "-" : account.username)\n有效期至：\(expiryText)",
            primary: "关闭", secondary: "退出账号",
            onDim: { dismiss() },
            onPrimary: { dismiss() },
            onSecondary: { account.logout(); dismiss() })
    }

    private var expiryText: String {
        guard account.expiresAt > 0 else { return "未知" }
        let raw = TimeInterval(account.expiresAt)
        let date = Date(timeIntervalSince1970: raw > 1_000_000_000_000 ? raw / 1000 : raw)
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

// MARK: - 美团登录

/// 登录页 JS 注入：与 Android LoginDialog 的 HELPERS 完全一致。
enum LoginScript {

    static let helpers = """
    function _set(el,val){try{el.focus();var d=Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype,'value');\
    if(d&&d.set){d.set.call(el,val)}else{el.value=val}\
    el.dispatchEvent(new Event('input',{bubbles:true}));\
    el.dispatchEvent(new Event('change',{bubbles:true}));\
    el.dispatchEvent(new Event('keyup',{bubbles:true}));\
    el.blur();return true}catch(e){return false}}
    function _tick(id){var el=document.getElementById(id);if(!el)return 'no_box';\
    if(el.checked)return 'already';try{el.click();return el.checked?'ticked':'clicked_but_unchecked'}catch(e){return 'click_failed'}}
    function _btn(txt){txt=(txt||'').replace(/\\s+/g,'');var all=document.querySelectorAll('*');var hit=null;\
    for(var i=0;i<all.length;i++){var t=(all[i].innerText||'').replace(/\\s+/g,'');\
    if(t===txt){if(!hit||hit.contains(all[i])){hit=all[i]}}}return hit}

    """

    /// 与 Android jsStr 相同的转义，避免引号或换行截断脚本。
    static func escape(_ text: String) -> String {
        var out = ""
        for ch in text {
            switch ch {
            case "\\": out += "\\\\"
            case "'": out += "\\'"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "<": out += "\\x3c"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default: out.append(ch)
            }
        }
        return out
    }
}

/// 持有登录页 WKWebView 的引用，供面板按钮执行 DOM 脚本。
@MainActor
final class LoginWebController: ObservableObject {
    weak var webView: WKWebView?

    func run(_ js: String) async -> String {
        guard let webView else { return "" }
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(js) { result, _ in
                if let text = result as? String {
                    continuation.resume(returning: text)
                } else if let number = result as? NSNumber {
                    continuation.resume(returning: number.stringValue)
                } else {
                    continuation.resume(returning: "")
                }
            }
        }
    }
}

struct LoginSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var web = LoginWebController()
    @State private var mode = 0                 // 0=验证码登录 1=密码登录
    @State private var phone = ""
    @State private var code = ""
    @State private var password = ""
    @State private var tip = "正在加载登录页…"
    @State private var countdown = 0
    @State private var busy = false
    /// 与 Android LoginDialog:375（webVisible=true 后立刻 toggleWebVisible）一致：
    /// 登录页默认收起成 60pt 透明条，只在风控需要人工操作时才展开。
    @State private var webVisible = false
    @State private var showReset = false
    /// 与 Android LoginDialog.loginSubmitted 一致：点过登录按钮后 Cookie 监测才自动验证
    @State private var loginSubmitted = false
    @State private var countdownTask: Task<Void, Never>?
    /// 内容真实高度：竖屏贴合内容（与安卓 sizeDialog 竖屏 WRAP_CONTENT 一致）
    @State private var contentHeight: CGFloat = 0
    /// 卡片最多能占多高（扣掉状态栏与键盘），展开网页后键盘弹起也不会冒到屏幕外
    @StateObject private var keyboard = QXKeyboardObserver()

    var body: some View {
        // 与 Android sizeDialog 一致：竖屏 WRAP_CONTENT，只有横屏才占屏幕 88%。
        // 之前固定 heightRatio 0.88，竖屏卡片被拉满整屏，中间留下大片空白。
        AndroidDialog(widthRatio: 0.92, dim: 0.45, cornerRadius: 22) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    DialogHeader(title: "登录美团账户", subtitle: "登录后可查询订单、开锁与还车", titleSize: 19,
                                 // 与 Android LoginDialog:179-189 一致：关闭按钮 32×32，✕ 为 #8A8F99
                                 closeSize: 32,
                                 closeColor: Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
                        .padding(.bottom, 16)
                    HStack(spacing: 0) {
                        modeTab("验证码登录", 0)
                        modeTab("密码登录", 1)
                    }
                    .padding(4)
                    .background(Color(red: 0xF5 / 255, green: 0xF6 / 255, blue: 0xF8 / 255),
                                in: RoundedRectangle(cornerRadius: 14)).qxEdge(14)
                    .padding(.bottom, 10)

                    // 与 Android LoginDialog:239-247 一致：忘记密码单独一行右对齐，位于提示与输入框之上
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Button("忘记密码？") { showReset = true }
                            .font(.system(size: 12))
                            .foregroundColor(Color(red: 0x8A / 255, green: 0x6D / 255, blue: 0))
                            .padding(.horizontal, 4).padding(.top, 8).padding(.bottom, 2)
                    }

                    // 与 Android LoginDialog 的 tvTip 一致：提示条在手机号输入框上方
                    Text(tip).font(.system(size: 11)).foregroundColor(QXColor.sub)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).padding(.top, 8).padding(.bottom, 4)

                    inputField(placeholder: "请输入美团账号手机号", text: $phone, keyboard: .numberPad)
                        .padding(.top, 4)
                    if mode == 0 {
                        HStack(spacing: 8) {
                            inputField(placeholder: "短信验证码", text: $code, keyboard: .numberPad)
                            Button {
                                Task { await sendCode() }
                            } label: {
                                Text(countdown > 0 ? "\(countdown)s" : "发送验证码")
                                    .font(.system(size: 12, weight: .bold)).foregroundColor(QXColor.text)
                                    .frame(width: 104, height: 46)
                                    // 与 Android LoginDialog:267 一致：发送按钮是 dp(12) 圆角，不是胶囊
                                    .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 12)).qxEdge(12)
                                    .opacity(busy || countdown > 0 ? 0.5 : 1)
                            }
                            .disabled(busy || countdown > 0)
                        }
                        .padding(.top, 10)
                    } else {
                        inputField(placeholder: "登录密码", text: $password, keyboard: .default, secure: true)
                            .padding(.top, 10)
                    }

                    Button {
                        Task { await submit() }
                    } label: {
                        Text("登录").font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                            .frame(maxWidth: .infinity).frame(height: 50)
                            .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 25)).qxEdge(25)
                    }
                    .disabled(busy)
                    .padding(.top, 14)

                    // 与 Android LoginDialog:315-329 一致：退出登录是登录按钮下方的独立整行，未登录时同样显示
                    Button {
                        model.clearMeituanLogin()
                        // 与 Android LoginDialog 一致：退出提示走气泡（登录页盖住状态灯）
                        model.showToast("已退出登录，Token 已清除")
                        MeituanLoginView.clearMeituanCookies { dismiss() }
                    } label: {
                        Text("退出登录").font(.system(size: 13)).foregroundColor(QXColor.sub)
                            .frame(maxWidth: .infinity).padding(.top, 12).padding(.bottom, 4)
                    }

                    // 与 Android toggleWebVisible 一致：收起时只把高度压到 60pt 并透明，
                    // 不把视图从层级里摘掉。摘掉会重建 WKWebView，登录态和页面里的脚本
                    // 全部丢失，再展开就是一片白（也就是“防风控页面不显示”）。
                    MeituanLoginView(controller: web, submitted: loginSubmitted,
                                     onCookie: { cookie in model.applyMeituanCookie(cookie) },
                                     onLog: { model.log($0) },
                                     // 与 Android dumpState 一致：页面出现风控提示时自动展开网页
                                     onRisk: {
                                         if !webVisible { webVisible = true }
                                         tip = "美团要求本人验证，请在下方网页手动完成；验证成功后会自动获取 Token"
                                     })
                        .frame(height: webVisible ? webHeight : 60)
                        .opacity(webVisible ? 1 : 0)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    // 与 Android btnShowWeb 一致：收起/展示入口是网页下方居中的小字
                    Button(webVisible ? "收起美团登录页" : "显示美团登录页（风控时手动操作）") {
                        webVisible.toggle()
                        // 与 Android LoginDialog:678 一致：展开网页后提示手动完成验证
                        if webVisible { tip = "请在网页里手动完成验证" }
                    }
                    .font(.system(size: 11))
                    .foregroundColor(Color(red: 0x8A / 255, green: 0x6D / 255, blue: 0))
                    .frame(maxWidth: .infinity).padding(.top, 10).padding(.bottom, 2)
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: QXContentHeightKey.self, value: geo.size.height)
                })
            }
            .frame(maxHeight: contentHeight > 0 ? min(contentHeight, contentCap) : nil)
            .onPreferenceChange(QXContentHeightKey.self) { contentHeight = $0 }
        }
        .overlay {
            if showReset {
                // 与 Android LoginDialog.openForget 一致：这套弹窗是 18 号标题 / 13 号正文 /
                // 15 号按钮 / r23，不是 showMeituanDialog 的 19/14/16/r24，所以单独实现。
                ForgetPasswordDialog(
                    onCancel: { showReset = false },
                    onGo: {
                        showReset = false
                        openResetPage()
                    })
            }
        }
        .onChange(of: model.meituanToken) { value in
            if !value.isEmpty {
                // 与 Android LoginDialog:785 一致：候选 Token 通过校验后收尾
                tip = "Token 已验证，正在完成登录…"
                dismiss()
            }
        }
        .onDisappear { countdownTask?.cancel() }
    }

    /// 卡片最高能到多少：窗口高 - 状态栏 - 键盘 - 一点余量。
    /// Android 是窗口 ADJUST_RESIZE 后 ScrollView 自己滚，这里用同样的思路给上限。
    private var contentCap: CGFloat {
        let window = QXScreenInsets.windowHeight > 0 ? QXScreenInsets.windowHeight : UIScreen.main.bounds.height
        return max(240, window - QXScreenInsets.top - keyboard.height - 20)
    }

    /// 与 Android LoginDialog.webHeight() 完全一致：
    /// 竖屏固定 340；横屏取 max(140, min(240, 屏高 - 190))，避免横屏撑破弹窗。
    private var webHeight: CGFloat {
        guard let window = QXScreenInsets.window else { return 340 }
        let size = window.bounds.size
        guard size.width > size.height else { return 340 }
        return max(140, min(240, size.height - 190))
    }

    private func modeTab(_ title: String, _ value: Int) -> some View {
        Button {
            mode = value
            // 与 Android LoginDialog.switchMode 一致：切换分段时同步点一下网页里的对应 tab，
            // 否则网页停在上一个分段的 DOM，自动填手机号/密码就找不到输入框。
            let tabId = value == 1 ? "toAccountLogin" : "toMobileLogin"
            Task { _ = await web.run("(function(){var e=document.getElementById('\(tabId)');if(e){e.click();return 'ok';}return 'no';})()") }
        } label: {
            Text(title).font(.system(size: 14, weight: value == mode ? .bold : .regular))
                .foregroundColor(value == mode ? QXColor.text
                                              : Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
                // 与 Android LoginDialog:198-219 一致：分段容器高 42、内边距 4，所以单个 tab 高 34
                .frame(maxWidth: .infinity).frame(height: 34)
                .background(value == mode ? Color.white : Color.clear,
                            in: RoundedRectangle(cornerRadius: 11))
                // 与 Android styleTab 一致：只有选中的 tab 画描边
                .overlay(RoundedRectangle(cornerRadius: 11)
                    .stroke(value == mode ? QXColor.edge : Color.clear, lineWidth: 1))
        }
        .buttonStyle(QXPressStyle())
    }

    private func inputField(placeholder: String, text: Binding<String>,
                            keyboard: UIKeyboardType, secure: Bool = false) -> some View {
        Group {
            if secure {
                SecureField(placeholder, text: text)
            } else {
                TextField(placeholder, text: text)
                    .keyboardType(keyboard)
            }
        }
        .font(.system(size: 15))
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(height: 46)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
        // 与 Android LoginDialog.mkInput 一致：白底 r12，描边单独用 0xFFE8E9EB（比 Fx.edge 略浅）
        .overlay(RoundedRectangle(cornerRadius: 12)
            .stroke(Color(red: 0xE8 / 255, green: 0xE9 / 255, blue: 0xEB / 255), lineWidth: 1))
    }

    /// 与 Android 一致：等待手机号输入框出现，1 秒一次，最多 30 次。
    private func waitForPhoneInput() async -> Bool {
        var attempt = 0
        while true {
            let probe = await web.run("document.getElementById('phoneNumInput')?'R':'N'")
            if probe.contains("R") { return true }
            attempt += 1
            if attempt > 30 {
                tip = "页面加载超时，请关闭重开"
                model.log("等待 DOM 超时(30s)")
                return false
            }
            if attempt % 5 == 1 {
                // 与 Android sendCodeWait 一致：只在 1/6/11… 秒刷新等待文案，不每秒跳数字
                model.log("等待页面元素… \(attempt)s")
                tip = "等待页面就绪… \(attempt)s"
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func sendCode() async {
        let number = phone.trimmingCharacters(in: .whitespaces)
        guard number.count >= 11 else { tip = "手机号不完整"; return }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        tip = "等待页面就绪…"
        guard await waitForPhoneInput() else { return }
        tip = "发送中…"
        let script = LoginScript.helpers + """
        var p=document.getElementById('phoneNumInput');
        var r=_set(p,'\(LoginScript.escape(number))');
        var t=_tick('inputChecked');
        var b=_btn('获取验证码');
        if(b){b.click()}
        'phone='+r+',tick='+t+',btn='+(b?'Y':'N')
        """
        let result = await web.run(script)
        model.log("发送验证码 → \(String(result.prefix(80)))")
        if result.contains("phone=true") {
            tip = "验证码已发送，请查收短信"
            startCountdown()
        } else {
            tip = "发送失败，可点“显示美团登录页”手动操作"
        }
    }

    private func submit() async {
        guard !busy else { return }
        let number = phone.trimmingCharacters(in: .whitespaces)
        guard number.count >= 11 else { tip = "手机号不完整"; return }
        if mode == 0 {
            guard code.count >= 4 else { tip = "验证码不完整"; return }
        } else {
            guard password.count >= 4 else { tip = "密码太短"; return }
        }
        busy = true
        defer { busy = false }
        if !webVisible { webVisible = true }
        tip = "登录中…若出现本人验证，请在下方网页手动完成"

        var script = LoginScript.helpers
        if mode == 0 {
            script += """
            var p=document.getElementById('phoneNumInput');var c=document.getElementById('codeInput');
            _set(p,'\(LoginScript.escape(number))');
            _set(c,'\(LoginScript.escape(code))');
            _tick('inputChecked');
            var b=document.getElementById('accountLogin')||_btn('登录');
            var hit=false;if(b){b.click();hit=true}
            'btn='+(hit?'SUBMIT':'N')
            """
        } else {
            script += """
            var u=document.getElementById('accountInput');var pw=document.getElementById('accountPwInput');
            _set(u,'\(LoginScript.escape(number))');
            _set(pw,'\(LoginScript.escape(password))');
            _tick('pwInputChecked');
            var b=document.getElementById('accountLogin')||_btn('登录');
            var hit=false;if(b){b.click();hit=true}
            'btn='+(hit?'SUBMIT':'N')
            """
        }
        let result = await web.run(script)
        model.log("提交登录 → \(String(result.prefix(50)))")
        if result.contains("SUBMIT") { loginSubmitted = true }
        // 与 Android 一致：命中风控关键词时展开网页，等待人工完成本人验证
        let risk = ["环境异常", "确认这是不是您本人", "本人验证"].contains { result.contains($0) }
        if risk {
            webVisible = true
            tip = "美团要求本人验证，请在下方网页手动完成；验证成功后会自动获取 Token"
            model.log("美团登录需要本人验证，已展开网页，请手动完成")
            return
        }
        tip = "登录成功后会自动获取 Token"
    }

    private func startCountdown() {
        countdownTask?.cancel()
        countdown = 60
        countdownTask = Task {
            while countdown > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                countdown -= 1
            }
        }
    }

    private func openResetPage() {
        guard let url = URL(string: "https://passport.meituan.com/useraccount/retrievepassword?from=1&risk_partner=0") else { return }
        // 与 Android LoginDialog:498/501 一致：按打开结果回写提示
        UIApplication.shared.open(url, options: [:]) { ok in
            DispatchQueue.main.async {
                if ok {
                    tip = "已用浏览器打开重置页"
                    model.log("忘记密码：已跳转系统浏览器")
                } else {
                    tip = "打开浏览器失败: 无法打开该链接"
                    model.log("忘记密码跳转失败")
                }
            }
        }
    }
}

/// 与 Android LoginDialog.openForget 逐值一致的重置密码弹窗：
/// 标题 18 粗、正文 13/`#5B5F69`/行距 3（上 10 下 18）、按钮 46 高 r23（取消 `#F5F6F8`/15、去重置黄底 15 粗）、
/// 内边距 22/20/22/16、宽 0.86、遮罩 0.45 且点外部只关窗。
struct ForgetPasswordDialog: View {
    let onCancel: () -> Void
    let onGo: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea().onTapGesture { onCancel() }
            VStack(spacing: 0) {
                Text("重置登录密码").font(.system(size: 18, weight: .bold)).foregroundColor(QXColor.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("将用手机号验证后重置密码。\n\n点「去重置」会打开美团重置页，在页面里操作完成后返回这里继续登录。")
                    .font(.system(size: 13))
                    .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 10).padding(.bottom, 18)
                HStack(spacing: 10) {
                    Button(action: onCancel) {
                        Text("取消").font(.system(size: 15))
                            .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(Color(red: 0xF5 / 255, green: 0xF6 / 255, blue: 0xF8 / 255),
                                        in: RoundedRectangle(cornerRadius: 23)).qxEdge(23)
                    }
                    Button(action: onGo) {
                        Text("去重置").font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 23)).qxEdge(23)
                    }
                }
            }
            .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 16)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 20)).qxEdge(20)
            .frame(width: qxDialogWidth(portraitRatio: 0.86))
        }
    }
}

struct MeituanLoginView: UIViewRepresentable {
    var controller: LoginWebController?
    /// 与 Android LoginDialog.loginSubmitted 一致：用户点过登录按钮才允许自动验证候选 Token
    var submitted: Bool = false
    var onCookie: (String) -> Void
    var onLog: (String) -> Void = { _ in }
    /// 与 Android dumpState 一致：页面被风控拦住时通知面板展开网页
    var onRisk: () -> Void = {}

    /// 与 Android 端 LoginDialog 完全一致的 UA。
    /// 用 iOS 默认 Safari UA 时，美团登录页会判定为非客户端环境，直接跳下载页/风控，登录必然失败。
    static let loginUserAgent = "Mozilla/5.0 (Linux; Android 16; V2301A) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Version/4.0 Chrome/138.0.7204.180 Mobile Safari/537.36"

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        // 登录完成后可能用 window.open 回跳，缺这个开关会停在空白页
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = MeituanLoginView.loginUserAgent
        webView.navigationDelegate = context.coordinator
        // window.open / target=_blank 需要 UIDelegate 接住，否则新窗口被丢弃、页面空白
        webView.uiDelegate = context.coordinator
        // 交给面板执行业务脚本（发送验证码 / 提交登录）
        controller?.webView = webView
        if let url = URL(string: "https://i.meituan.com/mttouch/page/login") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.setSubmitted(submitted)
    }
    func makeCoordinator() -> Coordinator {
        Coordinator(onCookie: onCookie, onLog: onLog, onRisk: onRisk)
    }
    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
        webView.navigationDelegate = nil
    }

    static func clearMeituanCookies(completion: @escaping () -> Void) {
        let store = WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { cookies in
            let targets = cookies.filter {
                let domain = $0.domain.lowercased()
                return domain.contains("meituan") || domain.contains("mobike")
            }
            let group = DispatchGroup()
            for cookie in targets {
                group.enter()
                store.delete(cookie) { group.leave() }
            }
            group.notify(queue: .main) { completion() }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let onCookie: (String) -> Void
        private let onLog: (String) -> Void
        private let onRisk: () -> Void
        private var monitor: Timer?
        /// 与 Android LoginDialog:405-410 一致：15 秒还没拿到 onPageFinished 就提示一句，
        /// 避免网页卡住时界面毫无反馈。
        private var slowTimer: Timer?
        private var pageReady = false
        private var lastSignature = ""
        private var lastAttempt = Date.distantPast
        private var active = true
        /// 与 Android LoginDialog 一致：打开旧页面不直接验证，只有用户提交过登录
        /// 或候选 Cookie 新增/替换后才自动验证，避免一打开登录页就被判“登录态验证失败”。
        private var armed = false
        private var previousSignature: String?
        private var round = 0
        /// 与 Android round%4 一致：每 4 轮（约 6 秒）抓一次页面状态做风控判断
        private var dumpRound = 0
        private var riskPrompted = false

        func setSubmitted(_ value: Bool) {
            if value { armed = true }
        }

        init(onCookie: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             onRisk: @escaping () -> Void) {
            self.onCookie = onCookie
            self.onLog = onLog
            self.onRisk = onRisk
        }
        deinit {
            monitor?.invalidate()
            slowTimer?.invalidate()
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            // 与 Android onPageStarted 一致：把地址打进日志，白屏时能看出卡在哪一跳
            onLog("美团登录页开始加载：\(shortURL(webView.url))")
            pageReady = false
            slowTimer?.invalidate()
            slowTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
                guard let self, !self.pageReady else { return }
                self.onLog("页面加载较慢，仍在等待…")
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageReady = true
            slowTimer?.invalidate()
            slowTimer = nil
            onLog("美团登录页已加载完成：\(shortURL(webView.url))")
            // 页面加载完成但正文为空，说明是被风控/跳转成了空白文档，不是加载失败
            webView.evaluateJavaScript("document.body?document.body.innerText.trim().length:-1") { [weak self] value, _ in
                guard let self else { return }
                let length = (value as? NSNumber)?.intValue ?? -1
                self.onLog("美团登录页正文长度：\(length)")
            }
            readCookies()
            guard monitor == nil else { return }
            monitor = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self, weak webView] _ in
                guard let webView else { self?.stopMonitoring(); return }
                guard let self else { return }
                // 与 Android startWatch 的 round%4 一致：定期抓页面状态判断是否触发风控
                self.dumpRound += 1
                if self.dumpRound % 4 == 0 { self.dumpPageState(webView) }
                self.readCookies()
            }
        }

        /// 与 Android dumpState 一致：把页面关键信息打进日志，出现风控关键词时展开网页。
        private func dumpPageState(_ webView: WKWebView) {
            let js = """
            (function(){var o={};o.url=location.href.substring(0,120);o.title=document.title;\
            var codes=document.querySelectorAll('#codeInput,#phoneNumInput,#accountInput,#accountPwInput');\
            o.inputs=codes.length;var v=[];for(var i=0;i<codes.length;i++){v.push(codes[i].id+'='+(codes[i].value||'').length)};\
            o.vals=v.join(',');var b=document.getElementById('accountLogin');\
            o.loginBtn=b?(b.tagName+'/'+(b.className||'').substring(0,20)):'null';\
            var err=document.querySelectorAll('[class*=error],[class*=tip],[class*=warn]');var et=[];\
            for(var j=0;j<err.length&&j<3;j++){if(err[j].innerText){et.push(err[j].innerText.substring(0,30))}};\
            o.errs=et.join('|');o.bodyLen=(document.body&&document.body.innerText)?document.body.innerText.length:0;\
            return JSON.stringify(o)})()
            """
            webView.evaluateJavaScript(js) { [weak self] value, _ in
                guard let self else { return }
                let text = (value as? String) ?? ""
                if ["环境异常", "确认这是不是您本人", "本人验证"].contains(where: { text.contains($0) }) {
                    if !self.riskPrompted {
                        self.riskPrompted = true
                        self.onLog("美团登录需要本人验证，已展开网页，请手动完成")
                    }
                    self.onRisk()
                    return
                }
                self.onLog("[登录监测] \(text)")
            }
        }

        private func shortURL(_ url: URL?) -> String {
            guard let text = url?.absoluteString else { return "?" }
            return String(text.prefix(80))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            pageReady = true
            slowTimer?.invalidate()
            slowTimer = nil
            onLog("美团登录页加载失败：\(error.localizedDescription)")
        }

        /// 美团风控页的「前往发送短信」是 sms: 链接，WKWebView 不会自己交给系统，
        /// 点了没有任何反应，页面就一直停在「验证中」。与安卓 WebView 的默认行为一致，
        /// 这类系统 scheme 交给系统 App 打开。
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            if ["sms", "smsto", "tel", "mailto"].contains(scheme),
               let url = navigationAction.request.url {
                UIApplication.shared.open(url)
                onLog("已交给系统打开 \(scheme) 链接")
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            pageReady = true
            slowTimer?.invalidate()
            slowTimer = nil
            onLog("美团登录页无法连接：\(error.localizedDescription)")
        }

        /// 美团风控页/登录回跳会用 window.open 开新窗口。没有实现 UIDelegate 的
        /// createWebViewWith 时，WebKit 会直接把新窗口请求丢掉，页面就停在空白一片。
        /// 这里把新窗口请求改成在当前 webview 里打开。
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == false {
                onLog("美团登录页申请新窗口，改为当前页打开")
                webView.load(navigationAction.request)
            }
            return nil
        }

        /// 车上千辆时内存紧张，WebKit 的网页进程会被系统回收，页面只剩一片白，
        /// 而且不会走任何加载失败回调，这里重新加载一次。
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            onLog("美团登录页进程被系统回收，正在重新加载")
            webView.reload()
        }

        func stopMonitoring() {
            active = false
            monitor?.invalidate()
            monitor = nil
        }

        private func readCookies() {
            guard active else { return }
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self else { return }
                // 只取美团/摩拜域名的 Cookie，避免把其它站点值当成登录态探测。
                let picked = cookies.filter {
                    let domain = $0.domain.lowercased()
                    return domain.contains("meituan") || domain.contains("mobike")
                }
                let header = picked.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                let candidates = MeituanApi.candidates(cookie: header)
                let signature = candidates.joined(separator: "|")
                guard !signature.isEmpty else { return }
                DispatchQueue.main.async {
                    guard self.active else { return }
                    self.round += 1
                    // 与 Android 一致：首轮只记录基线，候选新增或替换才算“用户完成了登录”
                    if signature != self.previousSignature {
                        if self.previousSignature != nil { self.armed = true }
                        self.previousSignature = signature
                    }
                    if self.round % 8 == 0 {
                        let plausible = MeituanApi.probeCandidates(cookie: header).count
                        self.onLog("登录监测：Cookie 候选 \(candidates.count) 个，待验证 \(plausible) 个")
                    }
                    guard self.armed else { return }
                    let now = Date()
                    guard signature != self.lastSignature || now.timeIntervalSince(self.lastAttempt) >= 10 else { return }
                    self.lastSignature = signature
                    self.lastAttempt = now
                    self.onCookie(header)
                }
            }
        }
    }
}

// MARK: - 蓝牙

struct BleSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AndroidDialog(widthRatio: 0.94, placement: .bottom, dim: 0.25, centerInLandscape: true) {
            VStack(spacing: 0) {
                DialogHeader(title: "蓝牙", subtitle: "车锁编码 · 信号 · 电量（点击填入卡片）", titleSize: 17)
                Text(scanStatusText)
                    .font(.system(size: 12)).foregroundColor(QXColor.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6).padding(.bottom, 8)
                ZStack {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(model.lock.devices) { device in
                                Button {
                                    dismiss()
                                    // 与 Android MainActivity:2381-2391 一致：只有 10 位编号才直查车辆位置，
                                    // 其余只提示，不写入编号框、不当成有效选择。
                                    guard device.bikeNo.count == 10 else {
                                        // 与 Android BleDialog.onPick 一致：提示走气泡
                                        model.showToast("该车没有可用于直查的 10 位编号")
                                        return
                                    }
                                    model.log("蓝牙列表选择 \(device.bikeNo)，查询当前位置")
                                    Task { _ = await model.locateBike(number: device.bikeNo) }
                                } label: { bleRow(device) }
                                .buttonStyle(QXPressStyle())
                            }
                        }
                        .padding(2)
                    }
                    if model.lock.devices.isEmpty {
                        Text("附近暂无车锁广播\n正在扫描…")
                            .font(.system(size: 12)).foregroundColor(QXColor.sub)
                            .lineSpacing(2)
                            .multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.white)
                    }
                }
                // 与 Android BleDialog:245 一致：列表高 = 屏高 *（横屏 0.42 / 竖屏 0.36）
                .frame(height: listHeight)
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
        }
        .onAppear { model.lock.refreshBatteries(); model.lock.startScan() }
        .task {
            // 与 Android BleDialog.startBatteryWorker 一致：1.5 秒一轮，串行查一台详情电量
            while !Task.isCancelled {
                await model.refreshBleDetails()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        .onDisappear { model.lock.stopScan() }
    }

    /// 列表高 = 账单列表高 + 40：账单窗口在列表下面还有一个「刷新账单」按钮（42+10）
    /// 和更大的上下内边距，蓝牙面板没有这些部件。把差额补进列表，两个弹窗整体高度一致
    /// （需求是与账单窗口一样大，而不是只有列表一样高）。
    private var listHeight: CGFloat {
        let screen = UIScreen.main.bounds
        let base = screen.width > screen.height
            ? screen.height * 0.42
            : min(360, max(150, screen.height - 190))
        return base + 40
    }

    /// 与 Android BleDialog:311 一致：权限未授予时提示关闭并重开面板
    private var scanStatusText: String {
        switch CBManager.authorization {
        case .denied, .restricted:
            return "请授予蓝牙/定位权限后，关闭并重开本面板"
        default:
            return model.lock.bluetoothReady
                ? (model.lock.devices.isEmpty ? "正在扫描附近车锁…" : "扫描中 · 已发现 \(model.lock.devices.count) 台车锁")
                : "蓝牙未开启，请先打开蓝牙"
        }
    }

    private func bleRow(_ device: BikeLock.LockDevice) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(device.bikeNo).font(.system(size: 15.5, weight: .bold)).foregroundColor(QXColor.text)
                    Text(device.brand)
                        .font(.system(size: 9.5))
                        .foregroundColor(device.brand == "哈啰" ? Color(red: 0x1B / 255, green: 0x6F / 255, blue: 0xC4 / 255) : Color(red: 0x9A / 255, green: 0x6B / 255, blue: 0))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(device.brand == "哈啰" ? Color(red: 0xE6 / 255, green: 0xF3 / 255, blue: 1) : Color(red: 1, green: 0xF3 / 255, blue: 0xD6 / 255), in: RoundedRectangle(cornerRadius: 4)).qxEdge(4)
                }
                // 与 Android 一致：副标题显示车锁 MAC；系统读不到真实 MAC 时用 ble_map 映射值
                Text(model.bleMap.macOfBike(device.bikeNo).isEmpty
                     ? device.id.uuidString : model.bleMap.macOfBike(device.bikeNo))
                    .font(.system(size: 10.5)).foregroundColor(QXColor.sub).lineLimit(1)
            }
            Spacer(minLength: 4)
            LockBatteryView(level: device.battery).frame(width: 46, height: 22).padding(.trailing, 8)
            SignalBars(rssi: device.rssi).frame(width: 24, height: 18).padding(.trailing, 6)
            Text("\(device.rssi)").font(.system(size: 12, weight: .bold)).foregroundColor(QXColor.text)
                // 与 Android h.rssi.setMinWidth(dp(40)) 一致：位数变化时行宽不抖
                .frame(minWidth: 40, alignment: .trailing)
            Text(" dBm").font(.system(size: 9)).foregroundColor(QXColor.sub)
        }
        .padding(.horizontal, 13).padding(.vertical, 11)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14)
    }
}

struct SignalBars: View {
    let rssi: Int
    private var level: Int { rssi >= -55 ? 4 : rssi >= -65 ? 3 : rssi >= -75 ? 2 : rssi >= -85 ? 1 : 0 }
    private var color: Color { level >= 3 ? QXColor.green : level == 2 ? QXColor.orange : QXColor.red }
    var body: some View {
        GeometryReader { geo in
            HStack(alignment: .bottom, spacing: 2.5) {
                ForEach(0..<4, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1.2)
                        .fill(index < level ? color : Color(red: 0xD7 / 255, green: 0xDA / 255, blue: 0xE0 / 255))
                        .frame(height: geo.size.height * (0.34 + 0.66 * CGFloat(index) / 3))
                }
            }
        }
    }
}

struct LockBatteryView: View {
    let level: Int
    private var color: Color {
        level < 0 ? Color(red: 0xB0 / 255, green: 0xB3 / 255, blue: 0xBB / 255)
            : level < 30 ? QXColor.red : level < 60 ? QXColor.orange : QXColor.green
    }
    var body: some View {
        // 与 Android BleDialog.BatteryView 一致：外框 + 半透明内填充 + 百分比
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let stroke: CGFloat = 1.5
            let capW = max(4, h * 0.20)
            let bodyW = w - capW - stroke * 2.1
            let bodyH = h - stroke * 2
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: h * 0.26)
                    .stroke(color, lineWidth: stroke)
                    .frame(width: bodyW, height: bodyH)
                    .offset(x: stroke, y: stroke)
                RoundedRectangle(cornerRadius: h * 0.13)
                    .stroke(color, lineWidth: stroke)
                    .frame(width: capW, height: h * 0.4)
                    .offset(x: stroke + bodyW + stroke * 0.35, y: h * 0.3)
                if level >= 0 {
                    let innerW = (bodyW - stroke * 2) * CGFloat(min(100, max(0, level))) / 100
                    RoundedRectangle(cornerRadius: h * 0.156)
                        .fill(color.opacity(70.0 / 255))
                        .frame(width: max(0, innerW), height: bodyH - stroke * 2)
                        .offset(x: stroke * 2, y: stroke * 2)
                }
                Text(level >= 0 ? "\(level)" : "?")
                    .font(.system(size: 10, weight: .bold)).foregroundColor(color)
                    .frame(width: bodyW, height: bodyH)
                    .offset(x: stroke, y: stroke)
            }
        }
    }
}

// MARK: - 与 Android 一致的自绘小图标

/// 蓝牙小图标：竖线 + 两个折角（对应 Android MainActivity.bleGlyph）
struct BluetoothGlyph: View {
    var color: Color = Color(red: 0x2F / 255, green: 0x6B / 255, blue: 1)

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let cx = s * 0.5
            var path = Path()
            path.move(to: CGPoint(x: cx, y: s * 0.12))
            path.addLine(to: CGPoint(x: cx, y: s * 0.88))
            path.move(to: CGPoint(x: cx, y: s * 0.12))
            path.addLine(to: CGPoint(x: s * 0.78, y: s * 0.33))
            path.addLine(to: CGPoint(x: s * 0.22, y: s * 0.67))
            path.move(to: CGPoint(x: cx, y: s * 0.88))
            path.addLine(to: CGPoint(x: s * 0.78, y: s * 0.67))
            path.addLine(to: CGPoint(x: s * 0.22, y: s * 0.33))
            context.stroke(path, with: .color(color),
                           style: StrokeStyle(lineWidth: max(1.5, s * 0.11),
                                              lineCap: .round, lineJoin: .round))
        }
    }
}

/// 二维码小图标：13×13 网格（三个定位角 + 散点），对应 Android MainActivity.qrGlyph
struct QrGlyph: View {
    var color: Color = Color(red: 0x3D / 255, green: 0x41 / 255, blue: 0x48 / 255)

    private static let grid = 13
    private static let dots: [(Int, Int)] = [
        (8, 1), (10, 1), (8, 3), (11, 4), (9, 5), (12, 6),
        (1, 8), (3, 9), (5, 8), (7, 9), (8, 8), (10, 9), (11, 8), (9, 11), (12, 11), (11, 12)
    ]

    var body: some View {
        Canvas { context, size in
            let n = CGFloat(Self.grid)
            let m = min(size.width, size.height) / n
            var path = Path()
            func cell(_ x: Int, _ y: Int, _ w: Int = 1, _ h: Int = 1) {
                path.addRect(CGRect(x: CGFloat(x) * m, y: CGFloat(y) * m,
                                    width: CGFloat(w) * m, height: CGFloat(h) * m))
            }
            for corner in [(0, 0), (Self.grid - 7, 0), (0, Self.grid - 7)] {
                cell(corner.0, corner.1, 7, 1)
                cell(corner.0, corner.1 + 6, 7, 1)
                cell(corner.0, corner.1 + 1, 1, 5)
                cell(corner.0 + 6, corner.1 + 1, 1, 5)
                cell(corner.0 + 2, corner.1 + 2, 3, 3)
            }
            for dot in Self.dots {
                if dot.0 < Self.grid && dot.1 < Self.grid { cell(dot.0, dot.1) }
            }
            context.fill(path, with: .color(color))
        }
    }
}

// MARK: - 附近车辆列表

struct BikeListSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    /// 可用高度自己算：AndroidDialog 注入的 @Environment(\.qxDialogMaxHeight)
    /// 只对它内联的 content 生效，本弹窗是在别处挂上去的，读到的永远是 0。
    @StateObject private var keyboard = QXKeyboardObserver()
    private var dialogMaxHeight: CGFloat {
        max(240, QXScreenInsets.windowHeight - QXScreenInsets.top - keyboard.height)
    }
    @State private var query = ""
    @State private var locating = false
    @State private var showQR = false
    @State private var qrBikeNo = ""
    @State private var historyExpanded = false
    @State private var deletingHistory = ""

    private var reference: GeoPoint? { model.mapCenter ?? model.location.gcj }
    private var sortedBikes: [BikePin] {
        model.bikes.filter { $0.count <= 1 }.sorted { a, b in
            guard let reference else { return a.bikeNo < b.bikeNo }
            return GeoGeometry.distanceMeters(reference, GeoPoint(lat: a.lat, lng: a.lng))
                < GeoGeometry.distanceMeters(reference, GeoPoint(lat: b.lat, lng: b.lng))
        }
    }


    var body: some View {
        // 一次算好：原来 sortedBikes/filteredBikes 是计算属性，body 里被引用 4 次，
        // 上千辆车时每敲一个字符要排序 4 遍，列表输入会明显卡。
        let all = sortedBikes
        let list = query.isEmpty ? all : all.filter { model.bikeNumber($0).hasSuffix(query) }
        ZStack {
            AndroidDialog(widthRatio: 0.94, placement: .bottom, dim: 0.25, landscapeRatio: 0.94) {
                VStack(spacing: 0) {
                    DialogHeader(title: "附近车辆 · \(all.count) 辆", subtitle: "以橘色准星为中心，从近到远排列", titleSize: 17)
                    HStack(spacing: 8) {
                        TextField("10位编号直查，或后四位筛选", text: $query)
                            .keyboardType(.numberPad).font(.system(size: 14)).foregroundColor(QXColor.text)
                            .padding(.horizontal, 12).frame(height: 42)
                            .background(QXColor.row, in: RoundedRectangle(cornerRadius: 12)).qxEdge(12)
                            .onChange(of: query) { value in
                                let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(10))
                                if digits != value { query = digits }
                            }
                        Button(locating ? "查找中" : "定位") { locate() }
                            .font(.system(size: 13, weight: .bold)).foregroundColor(QXColor.text)
                            .frame(width: 58, height: 42).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 12)).qxEdge(12)
                            .disabled(locating || model.busy)
                    }
                    .padding(.top, 12)
                    historyRow.frame(height: 26).padding(.top, 8)
                    ZStack {
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(list) { bike in bikeRow(bike) }
                            }
                        }
                        if list.isEmpty {
                            Text(query.isEmpty ? "准星附近暂无车辆，拖动地图再试" : "没有匹配「\(query)」的车辆")
                                .font(.system(size: 13)).foregroundColor(QXColor.sub)
                                .multilineTextAlignment(.center).padding(.vertical, 30)
                                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.white)
                        }
                    }
                    .frame(height: listHeight)
                    .padding(.top, 10)
                }
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
            }
            // 用覆盖层而不是嵌套 fullScreenCover：嵌套 cover 在列表页里会被吞掉，
            // 表现就是点二维码按钮没有任何反应。
            if showQR {
                QrCodeSheet(initialCode: qrBikeNo, onClose: { showQR = false })
            }
        }
        .task { model.resetRangeRequests() }
    }

    /// 与 Android BillsDialog:79 一致：min(360, max(150, 屏高-190))。
    /// 附近车辆 / 蓝牙 / 账单三个列表类弹窗统一用同一个列表高，窗口大小才一致。
    private var listHeight: CGFloat {
        let screen = UIScreen.main.bounds
        if screen.width > screen.height {
            return max(80, (dialogMaxHeight > 0 ? dialogMaxHeight : screen.height) - 210)
        }
        return min(360, max(150, screen.height - 190))
    }

    private var historyRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array((historyExpanded ? model.searchHistory : Array(model.searchHistory.prefix(3))).enumerated()), id: \.element) { _, item in
                    Text(item).font(.system(size: 11))
                        .foregroundColor(deletingHistory == item ? QXColor.red : Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                        .padding(.horizontal, 12).frame(height: 26)
                        .background(Color(red: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255), in: Capsule())
                        .overlay(Capsule().stroke(QXColor.edge, lineWidth: 1))
                        .onTapGesture {
                            if deletingHistory == item {
                                model.removeSearchHistory(item)
                                deletingHistory = ""
                                // 与 Android 一致：删完收起「更多」展开状态
                                historyExpanded = false
                            } else { query = item; locate() }
                        }
                        .onLongPressGesture {
                            deletingHistory = item
                            model.log("长按历史编码 \(item)，再点一次即可删除")
                        }
                }
                if model.searchHistory.count > 3 {
                    Button(historyExpanded ? "收起" : "更多") { historyExpanded.toggle() }
                        .font(.system(size: 11)).foregroundColor(Color(red: 0x8A / 255, green: 0x6D / 255, blue: 0))
                }
                if !model.searchHistory.isEmpty {
                    Button("清空") { model.clearSearchHistory(); deletingHistory = "" }
                        .font(.system(size: 11)).foregroundColor(Color(red: 0xB5 / 255, green: 0x47 / 255, blue: 0x08 / 255))
                }
            }
        }
    }

    private func bikeRow(_ bike: BikePin) -> some View {
        // 与 Android BikeListAdapter 一致：控件之间没有统一 spacing，
        // 距离右 10、蓝牙右 4、二维码右 6、响铃无右距，逐项用 padding 还原。
        HStack(spacing: 0) {
            // 与 Android BikeListAdapter 一致：续航行上距 3
            VStack(alignment: .leading, spacing: 3) {
                Text("编号 " + model.bikeNumber(bike))
                    .font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text("续航 " + rangeText(bike.remainMileage))
                    .font(.system(size: 11)).foregroundColor(QXColor.sub)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let reference {
                Text(distanceText(GeoGeometry.distanceMeters(reference, GeoPoint(lat: bike.lat, lng: bike.lng))))
                    .font(.system(size: 13, weight: .bold)).foregroundColor(QXColor.text)
                    .padding(.trailing, 10)
            }
            // Android 顺序：距离 → 蓝牙图标 → 二维码 → 响铃
            if model.bleMap.supports(bikeNo: model.bikeNumber(bike), mac: bike.mac) {
                // 与 Android 列表行一致：18×18 的占位里画 14pt 的图标
                BluetoothGlyph().frame(width: 14, height: 14)
                    .frame(width: 18, height: 18)
                    .padding(.trailing, 4)
            }
            Button {
                // 与 Android bikeNoOf 一致：只拿到 distId 的车也能用解码出的 10 位编号
                let number = model.bikeNumber(bike)
                // 与 Android 一致：非 10 位编号不打开二维码弹窗（提示走气泡，列表页盖住状态灯）
                guard number.count == 10, number.isASCIIDigits else {
                    model.showToast("该车辆编号无效，无法生成二维码")
                    return
                }
                qrBikeNo = number
                showQR = true
            } label: {
                QrGlyph().frame(width: 17, height: 17)
                    .frame(width: 30, height: 28)
                    .background(Color(red: 0xE9 / 255, green: 0xEB / 255, blue: 0xEF / 255),
                                in: RoundedRectangle(cornerRadius: 14)).qxEdge(14)
                    .padding(.trailing, 6)
            }
            Button {
                model.selectBike(bike)
                // 与 Android 一致：未登录不发送响铃指令
                guard !model.meituanToken.isEmpty else {
                    model.showToast("未登录，无法响铃")
                    model.log("响铃失败：未获取 Token")
                    return
                }
                Task { await model.ring(bike: bike) }
            } label: {
                Text("响铃").font(.system(size: 12, weight: .bold)).foregroundColor(QXColor.text)
                    .frame(width: 52, height: 28).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14)
            }
            .disabled(bike.bikeNo.isEmpty || model.busy)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 12)).qxEdge(12)
        // 与 Android 列表行一致：整行（编号、续航、距离、左右留白）都可点，
        // 右侧图标按钮各自独立；点击后走服务端编号直查，跳到该车真实停放位置。
        .contentShape(Rectangle())
        .onTapGesture { locateBike(bike) }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { locateBike(bike) }
        .onAppear { Task { await model.loadRange(for: bike) } }
    }

    private func locateBike(_ bike: BikePin) {
        // 与 Android 列表行一致：编号取 bikeNoOf（含 distId 本地解码），不是只看服务端车号
        let number = model.bikeNumber(bike)
        guard number.count == 10 else {
            model.showToast("该车没有可用于直查的 10 位编号")
            return
        }
        model.addSearchHistory(number)
        dismiss()
        model.log("附近列表选择 \(number)，查询当前位置")
        Task { await model.locateBike(number: number) }
    }

    private func rangeText(_ value: Double) -> String {
        guard value >= 0 else { return "未知" }
        return value == value.rounded() ? String(format: "%.0f km", value) : String(format: "%.1f km", value)
    }

    private func distanceText(_ meters: Double) -> String {
        meters < 1000 ? String(format: "%.0f m", meters) : String(format: "%.1f km", meters / 1000)
    }

    private func locate() {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { query = ""; return }
        // 与 Android 定位按钮一致：点一次就记进搜索历史，没找到也记
        model.addSearchHistory(value)
        if value.count == 10 {
            locating = true
            Task {
                let result = await model.locateBike(number: value)
                locating = false
                if result != nil { dismiss() }
            }
            return
        }
        if let target = sortedBikes.first(where: { model.bikeNumber($0).hasSuffix(value) }) {
            let number = model.bikeNumber(target)
            model.log("搜索 \(value) → 定位到 \(number)")
            model.selectBike(target, moveMap: true)
            // 与 Android 列表「定位」按钮一致：命中附近车辆后弹一句已定位提示
            model.showToast("已定位到车辆 \(number)")
            dismiss()
        } else {
            // 与 Android 一致：没有匹配时把筛选设成输入值，列表显示「没有匹配」
            query = value
            model.showToast("附近没有匹配「\(value)」的车辆")
            model.log("搜索 \(value)：附近未找到")
        }
    }
}

// MARK: - 账单

struct BillsSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AndroidDialog(widthRatio: 0.9) {
            VStack(spacing: 0) {
                DialogHeader(title: "历史账单")
                ScrollView {
                    LazyVStack(spacing: 8) {
                        Text(model.unpaidBills.isEmpty ? "暂无待支付账单" : String(format: "待支付 %d 笔 · 合计 ¥%.2f", model.unpaidBills.count, model.unpaidTotal))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(model.unpaidBills.isEmpty ? QXColor.green : QXColor.red)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(model.unpaidBills.isEmpty ? Color(red: 0xF2 / 255, green: 0xFB / 255, blue: 0xF5 / 255) : Color(red: 1, green: 0xF3 / 255, blue: 0xF3 / 255), in: RoundedRectangle(cornerRadius: 12)).qxEdge(12)
                            .padding(.bottom, 2)
                        if model.bills.isEmpty {
                            Text(model.meituanToken.isEmpty ? "还没登录美团\n登录后才能拉取账号里的实时订单" : "暂无账单\n下拉等待同步，或点「刷新账单」")
                                .font(.system(size: 13)).foregroundColor(QXColor.sub)
                                .multilineTextAlignment(.center).padding(.vertical, 50)
                        }
                        ForEach(model.bills) { bill in billRow(bill) }
                    }
                }
                // 与 Android BillsDialog:79 一致：min(360, max(150, 屏高-190))，横竖屏同一套算法
                .frame(height: min(360, max(150, UIScreen.main.bounds.height - 190)))
                .padding(.top, 10)
                Button { Task { await model.loadBills(showBusy: false, pageSize: 50, force: true, manual: true) } } label: {
                    Text(model.billsRefreshing ? "刷新中…" : "刷新账单")
                        .font(.system(size: 14, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(maxWidth: .infinity).frame(height: 42)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 22)).qxEdge(22)
                }
                .padding(.top, 10)
            }
            .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 14)
        }
        .task {
            // 与 Android BillsDialog 一致：打开时按 50 条同步一次，之后每 5 秒自动同步
            await model.loadBills(showBusy: false, pageSize: 50, force: true)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { break }
                await model.loadBills(showBusy: false, pageSize: 50, force: true)
            }
        }
    }

    private func billRow(_ bill: Bill) -> some View {
        let owed = !bill.paid && bill.due > 0.005
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(displayTime(bill.endTime, milliseconds: bill.endMs > 0 ? bill.endMs : bill.startMs))  ·  \(durationText(bill))")
                    .font(.system(size: 14, weight: .bold)).foregroundColor(QXColor.text).lineLimit(1).minimumScaleFactor(0.8)
                Text((bill.bikeNo.isEmpty ? "车号未知" : bill.bikeNo) + (bill.desc.isEmpty ? "" : "  ·  \(bill.desc)"))
                    .font(.system(size: 11)).foregroundColor(Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255)).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(String(format: "%@¥%.2f", owed && bill.estimated ? "≈" : "", owed ? bill.due : bill.fee))
                .font(.system(size: 15, weight: .bold)).foregroundColor(owed ? QXColor.red : QXColor.text)
                .frame(width: 64, alignment: .trailing)
            if bill.settling && owed {
                Text("结算中").font(.system(size: 11)).foregroundColor(Color(red: 0xB2 / 255, green: 0x5E / 255, blue: 0))
                    .frame(width: 52, height: 24).background(Color(red: 1, green: 0xF3 / 255, blue: 0xDB / 255), in: RoundedRectangle(cornerRadius: 10)).padding(.leading, 6).qxEdge(10)
            }
            if owed {
                Button { dismiss(); model.openPayment(for: bill) } label: {
                    Text("去支付").font(.system(size: 13, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(width: 58, height: 30).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14)
                }.padding(.leading, 8)
            } else {
                Text("已支付").font(.system(size: 11)).foregroundColor(QXColor.green)
                    .frame(width: 56, height: 26).background(Color(red: 0xEA / 255, green: 0xF9 / 255, blue: 0xF0 / 255), in: RoundedRectangle(cornerRadius: 13)).padding(.leading, 8).qxEdge(13)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14)
    }

    private func durationText(_ bill: Bill) -> String {
        // 与 Android Bills.Item.durationText 一致：用结束/开始时间算，未知显示「时长未知」
        let sec: Int
        if bill.endMs > bill.startMs {
            let value = (bill.endMs - bill.startMs) / 1000
            if !value.isFinite || value >= Double(Int.max) { return "时长未知" }
            sec = Int(value)
        } else {
            sec = 0
        }
        if sec <= 0 { return "时长未知" }
        if sec < 60 { return "\(sec) 秒" }
        return "\(sec / 60) 分 \(sec % 60) 秒"
    }

    private func displayTime(_ value: String, milliseconds: Double) -> String {
        guard milliseconds > 0 else { return value.isEmpty ? "时间未知" : value }
        let formatter = DateFormatter(); formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: milliseconds / 1000))
    }
}

// MARK: - 设置与日志

struct SettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    /// 可用高度自己算：AndroidDialog 注入的 @Environment(\.qxDialogMaxHeight)
    /// 只对它内联的 content 生效，本弹窗是在别处挂上去的，读到的永远是 0。
    @StateObject private var keyboard = QXKeyboardObserver()
    private var dialogMaxHeight: CGFloat {
        max(240, QXScreenInsets.windowHeight - QXScreenInsets.top - keyboard.height)
    }
    let onOpen: (AppSheet) -> Void
    /// 内容真实高度：竖屏贴合内容（与安卓 WRAP_CONTENT 一致），横屏超出时内部滚动
    @State private var contentHeight: CGFloat = 0
    /// 震动强度 0~100（与 Haptics.intensityKey 同一个键）
    @State private var hapticIntensity: Int = Settings.int("haptic_intensity", 100)

    init(onOpen: @escaping (AppSheet) -> Void = { _ in }) { self.onOpen = onOpen }

    var body: some View {
        AndroidDialog(widthRatio: 0.86) {
            // 与 Android SettingsDialog 一致：内容包在 ScrollView 里，横屏也不会被窗口裁掉
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    DialogHeader(title: "设置")
                    settingsRow("生成二维码", "10 位数字，生成美团样式二维码") { open(.qr) }
                    lockRow
                    settingsRow("运行日志", "查看 / 复制运行时日志") { open(.log) }
                    settingsRow("更新蓝牙车辆数据", "从云端下发并合并蓝牙车辆记录，立即生效") {
                        dismiss(); Task { await model.refreshBleVehicles() }
                    }
                    bleUploadRow
                    hapticRow
                    settingsRow("关于", "骑行侠 6.60 · 功能与说明") { open(.about) }
                }
                .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 14)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: QXContentHeightKey.self, value: geo.size.height)
                })
            }
            .frame(maxHeight: contentHeight > 0
                   ? min(contentHeight,
                         dialogMaxHeight > 0 ? max(200, dialogMaxHeight - 20)
                                             : UIScreen.main.bounds.height * 0.78)
                   : nil)
            .onPreferenceChange(QXContentHeightKey.self) { contentHeight = $0 }
        }
    }

    private func open(_ item: AppSheet) {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { onOpen(item) }
    }

    private func settingsRow(_ title: String, _ subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                Text(subtitle).font(.system(size: 11)).foregroundColor(QXColor.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14)
        }
        .buttonStyle(QXPressStyle()).padding(.top, 10)
    }

    private var hapticRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("震动强度").font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                Spacer(minLength: 4)
                Text("\(hapticIntensity)%")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
            }
            Slider(value: Binding(
                get: { Double(hapticIntensity) },
                set: { value in
                    // 无极调节：按 1% 粒度保存，开锁/还车/响铃的成功震动实时生效
                    let level = Int(value.rounded())
                    hapticIntensity = level
                    Settings.set("haptic_intensity", level)
                }
            ), in: 0...100, step: 1)
            Text("开锁 / 还车 / 响铃成功的两次震动，0 为关闭")
                .font(.system(size: 11)).foregroundColor(QXColor.sub)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14).padding(.top, 10)
    }

    private var lockRow: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("红点锁定").font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                Text(model.dropLocked ? "已锁定 · 未锁定无法还车" : "未锁定 · 可拖动红点到 P 点")
                    .font(.system(size: 11)).foregroundColor(Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
            }
            Spacer(minLength: 4)
            pill("解锁", active: !model.dropLocked, color: QXColor.red, width: 52) {
                if !model.dropLocked {
                    // 与 Android SettingsDialog 一致：已是该状态时用气泡提示，不写状态灯
                    model.showToast("红点已是解锁状态")
                } else {
                    model.setDropLocked(false)
                }
            }
            pill("锁定", active: model.dropLocked, color: Color(red: 0x2F / 255, green: 0x6B / 255, blue: 1), width: 52) {
                if model.dropLocked {
                    model.showToast("红点已锁定")
                } else {
                    model.setDropLocked(true)
                }
            }
                .padding(.leading, 6)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14).padding(.top, 10)
    }

    private var bleUploadRow: some View {
        HStack(spacing: 0) {
            Text("蓝牙数据上传").font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                .lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 3)
            pill("立即上传", active: true, color: Color(red: 0x2E / 255, green: 0x6B / 255, blue: 0xE6 / 255), width: 64) {
                // 与 Android uploadBleSeenNow 一致：手动上传，不受「今天是否已上传」限制
                Task { await model.uploadBleSeen(manual: true) }
            }
            // 与 Android SettingsDialog 一致：已处于该状态时点同一个按钮不重复提示
            pill("开", active: model.bleUploadEnabled, color: QXColor.green, width: 52) {
                if !model.bleUploadEnabled { model.bleUploadEnabled = true }
            }.padding(.leading, 6)
            pill("关", active: !model.bleUploadEnabled, color: Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255), width: 52) {
                if model.bleUploadEnabled { model.bleUploadEnabled = false }
            }.padding(.leading, 6)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14).padding(.top, 10)
    }

    private func pill(_ title: String, active: Bool, color: Color, width: CGFloat, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Text(title).font(.system(size: 12, weight: .bold))
                .foregroundColor(active ? Color.white : Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
                .frame(width: width, height: 30)
                .background(active ? color : Color(red: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255), in: Capsule())
                .overlay(Capsule().stroke(QXColor.edge, lineWidth: 1))
        }.buttonStyle(QXPressStyle())
    }
}

struct LogSheet: View {
    @EnvironmentObject private var model: AppModel
    /// 可用高度自己算：AndroidDialog 注入的 @Environment(\.qxDialogMaxHeight)
    /// 只对它内联的 content 生效，本弹窗是在别处挂上去的，读到的永远是 0。
    @StateObject private var keyboard = QXKeyboardObserver()
    private var dialogMaxHeight: CGFloat {
        max(240, QXScreenInsets.windowHeight - QXScreenInsets.top - keyboard.height)
    }
    /// 日志单独一个 LogStore：只有这个页面会随日志变化刷新，主界面不受影响
    @ObservedObject var store: LogStore

    init(store: LogStore) { _store = ObservedObject(wrappedValue: store) }

    var body: some View {
        AndroidDialog(widthRatio: 0.9) {
            VStack(spacing: 0) {
                DialogHeader(title: "运行日志", titleSize: 17)
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(store.lines.isEmpty ? "暂无日志" : store.text)
                            .font(.system(size: 10, design: .monospaced)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                            .id("log-end")
                    }
                    // 与 Android 一致：新日志追加在末尾，并自动滚到底部
                    .onChange(of: store.lines.count) { _ in
                        proxy.scrollTo("log-end", anchor: .bottom)
                    }
                    .onAppear { proxy.scrollTo("log-end", anchor: .bottom) }
                }
                .frame(height: logHeight).background(QXColor.row, in: RoundedRectangle(cornerRadius: 12)).qxEdge(12).padding(.top, 10)
                Button {
                    // 与 Android SettingsDialog 一致：复制结果用气泡提示（状态灯在日志弹窗后面看不见）
                    UIPasteboard.general.string = store.text
                    model.showToast(UIPasteboard.general.string == nil ? "剪贴板不可用" : "日志已复制")
                } label: {
                    Text("复制全部日志")
                        .font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(maxWidth: .infinity).frame(height: 46)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 24)).qxEdge(24)
                }.padding(.top, 12)
            }
            .padding(.horizontal, 18).padding(.vertical, 16)
        }
    }

    /// 与 Android SettingsDialog.showLog 一致：横屏日志区按窗口高度收窄
    /// （`dialogH = sh*0.88`，`logH = max(80, dialogH - 140)`），竖屏固定 320；
    /// 原来固定 320 在横屏会连标题和按钮一起顶出屏幕。
    private var logHeight: CGFloat {
        let screen = UIScreen.main.bounds
        guard screen.width > screen.height else { return 320 }
        let dialogH = (dialogMaxHeight > 0 ? dialogMaxHeight : screen.height) * 0.88
        return max(80, dialogH - 140)
    }
}

// MARK: - 关于

struct AboutSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var account: AccountSession
    @EnvironmentObject private var model: AppModel
    @State private var saveMessage = ""
    /// 与 Android AboutDialog.INK 一致：#24282F（比主界面 #1F2129 略浅）
    private static let ink = Color(red: 0x24 / 255, green: 0x28 / 255, blue: 0x2F / 255)
    /// 与 Android AboutDialog.GREY 一致：元信息标签、赞赏码提示、页脚统一 0xFF8A8F99
    private static let grey = Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255)

    var body: some View {
        AndroidDialog(widthRatio: 0.96, heightRatio: 0.9, placement: .bottom, cornerRadius: 26,
                      background: AnyView(LinearGradient(colors: [Color(red: 1, green: 0xF7 / 255, blue: 0xDE / 255), .white], startPoint: .top, endPoint: .bottom))) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    hero.frame(height: 208)
                    card.padding(.horizontal, 14).padding(.top, -34).padding(.bottom, 22)
                }
            }
        }
    }

    private var hero: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 1, green: 0xEA / 255, blue: 0x8A / 255), Color(red: 1, green: 0xCB / 255, blue: 0)], startPoint: .top, endPoint: .bottom)
            AboutHeroArt().opacity(0.9)
            // 与 Android AboutDialog.hero 一致：ic_launcher_foreground（白色电单车），
            // 196dp，右对齐垂直居中，右边距 -18
            Image("about_bike").resizable().scaledToFit()
                .frame(width: 196, height: 196)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, -18)
            Button { dismiss() } label: {
                Text("✕").font(.system(size: 15)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                    .frame(width: 32, height: 32).background(Color.white.opacity(0.9), in: Circle()).overlay(Circle().stroke(QXColor.edge, lineWidth: 1))
            }
            .accessibilityLabel("关闭").frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(14)
        }
        // 与 Android AboutDialog.hero 的 setCornerRadii 一致：只有下方两角 28，上方随整页 26 圆角
        .clipShape(BottomRoundedShape(radius: 28))
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("关于骑行侠").font(.system(size: 11, weight: .bold)).foregroundColor(Color(red: 0x5A / 255, green: 0x44 / 255, blue: 0))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Color(red: 1, green: 0xE0 / 255, blue: 0x4D / 255), in: RoundedRectangle(cornerRadius: 12)).qxEdge(12)
            HStack(spacing: 10) {
                // 与 Android AboutDialog 一致的 ic_app_badge 图标
                Image("app_badge").resizable().scaledToFit()
                    .frame(width: 42, height: 42)
                Text("骑行侠").font(.system(size: 26, weight: .bold)).foregroundColor(Self.ink)
            }.padding(.top, 14)
            Text("v6.60 稳定版").font(.system(size: 20, weight: .bold)).foregroundColor(Self.ink).padding(.top, 16)
            Text("美团电单车工具：扫码找车、开锁骑行、账单查询，一屏看清。")
                .font(.system(size: 13)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                .lineSpacing(4).padding(.top, 8)
            VStack(spacing: 0) {
                metaRow("应用包名", DeviceInfo.bundleId, false)
                // 与 Android installedVersion 一致：读真实安装包版本，不写死
                metaRow("版本", Self.installedVersion(), true)
                metaRow("架构", "arm64", true)
                metaRow("系统", "iOS 15.0+", true)
                metaRow("版本类型", "稳定版", true)
                metaRow("制作者", "Mr.zhang", true)
            }.padding(.top, 16)
            Button {
                // 与 Android checkUpdatesManually 一致：关闭关于页，回到主界面提示检查结果
                dismiss()
                Task { await model.checkForUpdate(manual: true) }
            } label: {
                Text("检查更新").font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                    .frame(maxWidth: .infinity).frame(height: 44).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 22)).qxEdge(22)
            }.padding(.top, 14)

            section("扫码用车")
            bullet("扫美团电单车二维码自动识别车牌号")
            bullet("支持手动输入编号，编号框不会误触弹输入法")
            bullet("扫码页复制后回到主界面自动回填")
            bullet("设置里可把 10 位编号生成美团样式二维码")
            section("开锁与骑行")
            bullet("远程开锁，开锁后实时计时")
            bullet("临时锁车 / 开锁继续骑行，重启软件能恢复临停状态")
            bullet("还车走官方链路，结束后自动结算并写入账单")
            section("地图找车")
            bullet("附近车辆编号、电量、距离与 P 点围栏")
            bullet("图层切换、GPS 定位、车辆列表检索")
            section("蓝牙找车")
            bullet("扫描车辆广播，显示电量与信号强度")
            bullet("广播里的「编号|MAC」写入 ble_map.txt，可逐步补全")
            bullet("列表里能对上的车辆显示蓝牙图标")
            section("账单")
            bullet("服务端历史账单，自动 5 秒 / 手动刷新")
            bullet("待支付笔数与合计金额，结算中的单会标注估算")
            bullet("「去支付」直达美团对应订单")
            section("赞赏支持")
            Text("如果这个工具帮到你，可以长按下面的赞赏码保存到相册，扫码请作者喝杯水。")
                .font(.system(size: 13)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                .lineSpacing(3).padding(.top, 4)
            if let image = UIImage(named: "reward_qr") {
                Image(uiImage: image).resizable().scaledToFit().frame(width: 220).padding(6)
                    .background(Color(red: 1, green: 0xFD / 255, blue: 0xF6 / 255), in: RoundedRectangle(cornerRadius: 16)).qxEdge(16)
                    .frame(maxWidth: .infinity).padding(.top, 12)
                    .onLongPressGesture { PhotoSaver.save(image, savedText: "赞赏码已保存到相册", deniedText: "请先允许存储权限，再长按保存") { saveMessage = $0 } }
                Text("长按赞赏码保存到相册").font(.system(size: 11)).foregroundColor(Self.grey)
                    .frame(maxWidth: .infinity).padding(.top, 8)
            } else {
                // 与 Android AboutDialog 一致：赞赏码资源缺失时提示
                Text("赞赏码读取失败").font(.system(size: 11)).foregroundColor(QXColor.red)
                    .frame(maxWidth: .infinity).padding(.top, 12)
            }
            if !saveMessage.isEmpty { Text(saveMessage).font(.system(size: 11)).foregroundColor(Self.grey).padding(.top, 6) }
            Text("骑行侠 · 美团电单车工具").font(.system(size: 11)).foregroundColor(Self.grey)
                .frame(maxWidth: .infinity).padding(.top, 18)
        }
        .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 22)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 24)).qxEdge(24)
    }

    /// 与 Android installedVersion 一致：读真实安装包版本，避免写死版本号
    private static func installedVersion() -> String {
        let info = Bundle.main.infoDictionary
        let name = info?["CFBundleShortVersionString"] as? String ?? "6.60"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? name : "\(name)（versionCode \(build)）"
    }

    private func metaRow(_ name: String, _ value: String, _ divider: Bool) -> some View {
        VStack(spacing: 0) {
            if divider { Rectangle().fill(Color(red: 0xF0 / 255, green: 0xF1 / 255, blue: 0xF3 / 255)).frame(height: 1) }
            HStack(spacing: 0) {
                Text(name).frame(width: 76, alignment: .leading).foregroundColor(Self.grey)
                Text(value).foregroundColor(Self.ink).frame(maxWidth: .infinity, alignment: .leading)
            }.font(.system(size: 13)).padding(.vertical, 11)
        }
    }

    private func section(_ title: String) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 4).fill(QXColor.yellow).frame(width: 8, height: 8)
            Text(title).font(.system(size: 15, weight: .bold)).foregroundColor(Self.ink)
        }.padding(.top, 22).padding(.bottom, 6)
    }

    private func bullet(_ text: String) -> some View {
        Text("· \(text)").font(.system(size: 13)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
            // 与 Android AboutDialog.bullet 一致：行距 3、上距 4
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
    }
}

/// 只有下方两个角圆角（对应 Android GradientDrawable.setCornerRadii 底部 28）
struct BottomRoundedShape: Shape {
    let radius: CGFloat
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(radius, min(rect.width, rect.height) / 2)
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY),
                          control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r),
                          control: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

struct AboutHeroArt: View {    private static let ink = Color(red: 0x3A / 255, green: 0x33 / 255, blue: 0x25 / 255)
    private static let pinFill = Color(red: 1, green: 0xF3 / 255, blue: 0xC4 / 255)

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                // 与 Android AboutDialog.HeroArt 一致：两条淡色路线
                Path { path in
                    path.move(to: CGPoint(x: -10, y: h * 0.62))
                    path.addCurve(to: CGPoint(x: w * 0.66, y: h * 0.5), control1: CGPoint(x: w * 0.22, y: h * 0.3), control2: CGPoint(x: w * 0.42, y: h * 0.94))
                    path.addCurve(to: CGPoint(x: w + 10, y: h * 0.16), control1: CGPoint(x: w * 0.8, y: h * 0.24), control2: CGPoint(x: w * 0.92, y: h * 0.4))
                }.stroke(Color.white.opacity(0.4), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                Path { path in
                    path.move(to: CGPoint(x: -10, y: h * 0.2))
                    path.addCurve(to: CGPoint(x: w * 0.48, y: h * 0.28), control1: CGPoint(x: w * 0.18, y: h * 0.34), control2: CGPoint(x: w * 0.3, y: h * 0.08))
                }.stroke(Color.white.opacity(0.4), style: StrokeStyle(lineWidth: 2, lineCap: .round))

                // 电池：40×19 描边，右侧电极，内部两段电量
                Canvas { context, _ in
                    let bx = w * 0.2, by = h * 0.4
                    let bw: CGFloat = 40, bh: CGFloat = 19
                    context.stroke(Path(roundedRect: CGRect(x: bx, y: by, width: bw, height: bh), cornerRadius: 4),
                                   with: .color(Self.ink), lineWidth: 2)
                    var terminal = Path()
                    terminal.move(to: CGPoint(x: bx + bw + 1, y: by + bh * 0.32))
                    terminal.addLine(to: CGPoint(x: bx + bw + 1, y: by + bh * 0.68))
                    context.stroke(terminal, with: .color(Self.ink), lineWidth: 2)
                    context.fill(Path(roundedRect: CGRect(x: bx + 3, y: by + 3,
                                                          width: bw * 0.46 - 3, height: bh - 6), cornerRadius: 2),
                                 with: .color(Self.ink))
                    context.fill(Path(roundedRect: CGRect(x: bx + bw * 0.52, y: by + 3,
                                                          width: bw * 0.48 - 3, height: bh - 6), cornerRadius: 2),
                                 with: .color(Self.ink))
                }

                // 定位针：外圈 + 内点 + 下方三角
                Circle().fill(Self.pinFill).frame(width: 26, height: 26)
                    .position(x: w * 0.5, y: h * 0.12)
                Circle().fill(Color(red: 0xB0 / 255, green: 0x8A / 255, blue: 0))
                    .frame(width: 12, height: 12)
                    .position(x: w * 0.5, y: h * 0.12)
                Path { path in
                    let px = w * 0.5, py = h * 0.12
                    path.move(to: CGPoint(x: px - 6, y: py + 5))
                    path.addLine(to: CGPoint(x: px + 6, y: py + 5))
                    path.addLine(to: CGPoint(x: px, y: py + 16))
                    path.closeSubpath()
                }.fill(Self.pinFill)
            }
        }
    }
}

// MARK: - 二维码生成

struct QrCodeSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// 可用高度自己算，不读 AndroidDialog 注入的 @Environment(\.qxDialogMaxHeight)：
    /// 那个 environment 只对它内联的 content 生效，本 sheet 是在别处挂上去的，
    /// 读到的永远是 0 —— 之前「二维码被键盘盖住」修不掉就是这个原因。
    @StateObject private var keyboard = QXKeyboardObserver()
    private var availableHeight: CGFloat {
        max(240, QXScreenInsets.windowHeight - QXScreenInsets.top - keyboard.height)
    }
    @State private var bikeNo: String
    @State private var generatedNo = ""
    @State private var saveMessage = ""
    /// 与 Android QrGenDialog 的 tip 文案一致：生成成功后固定为「已生成，可点…」
    @State private var tip = "只支持 10 位数字编号，生成内容与车身二维码一致"
    @State private var rendered: UIImage?
    /// 内容真实高度：竖屏贴合内容，键盘弹起/横屏放不下时改成内部滚动
    @State private var contentHeight: CGFloat = 0
    @FocusState private var inputFocused: Bool
    private let direct: Bool
    private let onClose: (() -> Void)?

    init(initialCode: String = "", onClose: (() -> Void)? = nil) {
        let digits = initialCode.filter { $0.isASCII && $0.isNumber }
        _bikeNo = State(initialValue: digits)
        direct = digits.count == 10
        self.onClose = onClose
    }

    var body: some View {
        AndroidDialog(widthRatio: 0.88, dismissOnDim: onClose == nil) {
            // 与 Android QrGenDialog 一致：内容装在 ScrollView 里（窗口 WRAP_CONTENT +
            // SOFT_INPUT_ADJUST_RESIZE）。键盘弹起后可用高度只剩 300 多，卡片不滚动就会
            // 顶到状态栏、底部的生成/保存按钮被键盘盖住。
            ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                DialogHeader(title: direct ? "车辆二维码" : "生成二维码", titleSize: 17, onClose: onClose)
                if !direct {
                    TextField("输入 10 位车辆编号", text: $bikeNo)
                        .keyboardType(.numberPad).font(.system(size: 15)).padding(.horizontal, 14).frame(height: 48)
                        .focused($inputFocused)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                        // Android ibg.setStroke(dp(1), 0xFFE1E3E8)
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .stroke(Color(red: 0xE1 / 255, green: 0xE3 / 255, blue: 0xE8 / 255),
                                    lineWidth: 1))
                        .padding(.top, 12)
                        .onChange(of: bikeNo) { value in
                            let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(10))
                            if digits != value { bikeNo = digits }
                            saveMessage = ""
                        }
                    // 数字键盘没有回车键：聚焦时给一个收起入口，不再往键盘上叠系统工具条
                    if inputFocused {
                        Button { inputFocused = false } label: {
                            Text("收起键盘")
                                .font(.system(size: 12, weight: .semibold)).foregroundColor(QXColor.sub)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.top, 6)
                        }
                    }
                }
                if let image = rendered {
                    // 与 Android preview 一致：layout 宽 match_parent、adjustViewBounds，
                    // 图片（680×770，含「美团 编号」）按内宽等比铺满。
                    // 这里直接算出宽高固定下来：用 maxHeight 的弹性 frame 时，
                    // 父级把可用高度整个提案下来，图片框会被拉成一大片空白。
                    // 白底卡片跟着图片尺寸走（不铺满整行），预览被键盘压小时不会出现大片留白。
                    Image(uiImage: image).interpolation(.none).resizable()
                        .frame(width: previewSize.width, height: previewSize.height)
                        // Android pbg.setStroke(dp(1), 0xFFEFF0F2)（比通用描边浅）
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(QXColor.line, lineWidth: 1))
                        .frame(maxWidth: .infinity)
                        .padding(.top, 12)
                }
                Text(tip)
                    .font(.system(size: 11)).foregroundColor(QXColor.sub).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).padding(.top, 10)
                HStack(spacing: 10) {
                    if !direct {
                        Button { generate() } label: {
                            Text(generatedNo.isEmpty ? "生成二维码" : "重新生成")
                                .font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                                .frame(maxWidth: .infinity).frame(height: 48).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 24)).qxEdge(24)
                        }
                    }
                    Button {
                        guard let image = rendered else { saveMessage = "请先生成二维码"; return }
                        PhotoSaver.save(image) { saveMessage = $0 }
                    } label: {
                        Text("保存到相册").font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 24))
                            // Android sbg.setStroke(dp(1), 0xFFE1E3E8)（与输入框同色，不是通用 Fx.edge）
                            .overlay(RoundedRectangle(cornerRadius: 24)
                                .stroke(Color(red: 0xE1 / 255, green: 0xE3 / 255, blue: 0xE8 / 255),
                                        lineWidth: 1))
                    }
                }.padding(.top, 14)
                if !saveMessage.isEmpty { Text(saveMessage).font(.system(size: 11)).foregroundColor(QXColor.sub).padding(.top, 8) }
            }
            .padding(.horizontal, 18).padding(.vertical, 16)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: QXContentHeightKey.self, value: proxy.size.height)
            })
            }
            // 竖屏贴合内容（Android WRAP_CONTENT），放不下（横屏/键盘弹起）时内部滚动
            .frame(maxHeight: contentHeight > 0
                   ? min(contentHeight, availableHeight)
                   : nil)
            .onPreferenceChange(QXContentHeightKey.self) { contentHeight = $0 }
        }
        .onAppear {
            if direct {
                generatedNo = bikeNo
                // 与 Android QrGenDialog:205/229 一致：直连模式先写「车辆 X · 可保存到相册」，
                // 随后自动生成成功会把提示覆盖成「已生成，可点「保存到相册」」。
                tip = "车辆 \(bikeNo) · 可保存到相册"
                if let image = makeExportImage(bikeNo) {
                    rendered = image
                    tip = "已生成，可点「保存到相册」"
                } else {
                    saveMessage = "生成失败：图像编码失败"
                }
            }
        }
    }

    /// 二维码预览的固定尺寸：宽度取弹窗内宽，高度按 680:770 等比。
    /// 键盘弹起后可用高度只剩 300 多，按内宽铺满的话「提示 + 生成/保存按钮」会被挤到
    /// 卡片之外（要滚动才点得到，看起来就是被键盘盖住）。所以这里按可用高度反推预览高度，
    /// 保证输入框、二维码、提示、两个按钮全部落在键盘上方。
    private var previewSize: CGSize {
        let screen = UIScreen.main.bounds
        let landscape = screen.width > screen.height
        let dialogWidth = landscape ? min(screen.width * 0.72, 560) : screen.width * 0.88
        let inner = max(120, dialogWidth - 36)
        // 宽度优先：与安卓一样按内宽等比铺满；键盘弹起时按可用高度反推
        var height = inner * 770 / 680
        height = min(height, max(120, availableHeight - fixedChrome))
        return CGSize(width: height * 680 / 770, height: height)
    }

    /// 预览之外那些固定高度的部件：上下内边距、标题、输入框（含收起键盘）、
    /// 预览上方间距、提示两行、按钮行。键盘弹起时用它算预览还能占多高。
    private var fixedChrome: CGFloat {
        var fixed: CGFloat = 32            // 卡片上下内边距
        fixed += 30                        // 标题行
        if !direct {
            fixed += 60                    // 输入框 48 + 上方间距 12
            if inputFocused { fixed += 21 } // 「收起键盘」
        }
        fixed += 12                        // 预览上方间距
        fixed += 38                        // 提示两行 + 间距
        fixed += 62                        // 按钮 48 + 上方间距 14
        return fixed
    }

    private func generate() {
        guard bikeNo.range(of: "^\\d{10}$", options: .regularExpression) != nil else {
            saveMessage = "请输入 10 位数字编号"; return
        }
        generatedNo = bikeNo; saveMessage = ""
        // 与 Android QrGenDialog 一致：渲染异常时用「生成失败：」前缀提示
        guard let image = makeExportImage(bikeNo) else {
            rendered = nil
            saveMessage = "生成失败：图像编码失败"
            return
        }
        // 二维码只在生成时渲染一次，避免每次界面刷新都在主线程重算。
        rendered = image
        tip = "已生成，可点「保存到相册」"
    }

    private func qrImage(_ code: String) -> UIImage? {
        guard code.count == 10 else { return nil }
        let text = "http://www.mobike.com/download/app.html?b=\(code)_1"
        let filter = CIFilter.qrCodeGenerator(); filter.message = Data(text.utf8); filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func makeExportImage(_ code: String) -> UIImage? {
        guard let qrImage = qrImage(code) else { return nil }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 680, height: 770))
        return renderer.image { context in
            UIColor.white.setFill(); context.cgContext.fill(CGRect(x: 0, y: 0, width: 680, height: 770))
            qrImage.draw(in: CGRect(x: 20, y: 10, width: 640, height: 640))
            let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 72), .foregroundColor: UIColor(red: 0x5A / 255, green: 0x5A / 255, blue: 0x5A / 255, alpha: 1),
                .paragraphStyle: paragraph
            ]
            "美团  \(code)".draw(in: CGRect(x: 20, y: 660, width: 640, height: 100), withAttributes: attributes)
        }
    }
}

enum PhotoSaver {
    static func save(_ image: UIImage, savedText: String = "已保存到相册",
                     deniedText: String = "请先在系统设置中允许添加照片",
                     completion: @escaping (String) -> Void) {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in
                save(image, savedText: savedText, deniedText: deniedText, completion: completion)
            }
            return
        }
        guard status == .authorized || status == .limited else {
            DispatchQueue.main.async { completion(deniedText) }; return
        }
        PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAsset(from: image) }) { success, _ in
            DispatchQueue.main.async { completion(success ? savedText : "保存失败：无法写入相册") }
        }
    }
}

// MARK: - 扫码

struct ScanSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = ScanController()
    @State private var showAlbum = false
    @State private var albumBusy = false
    @State private var lineProgress: CGFloat = 0
    @State private var tipSub = "也可以点「相册」，识别相册里的二维码截图"
    @State private var pendingBikeNo = ""
    @State private var resultCollapsed = false

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width * 0.68, geo.size.height * 0.38)
            let top = max(120, geo.size.height * 0.5 - side * 0.62)
            let hole = CGRect(x: (geo.size.width - side) / 2, y: top, width: side, height: side)
            ZStack {
                CameraPreview(session: scanner.session).ignoresSafeArea()
                // 与 Android ScanOverlay 一致：整屏铺 0xA3000000 蒙层，只挖出取景框。
                // GeometryReader 的坐标系不含上下安全区，蒙层必须按 safeAreaInsets 外扩，
                // 否则状态栏和 home 条那两条会露出没变暗的相机画面（截图里的上下亮边）。
                ScanMask(hole: hole, outer: CGRect(
                    x: -geo.safeAreaInsets.leading,
                    y: -geo.safeAreaInsets.top,
                    width: geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing,
                    height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom))
                    .fill(Color.black.opacity(0.64), style: FillStyle(eoFill: true))
                ScanCorners().stroke(Color.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .frame(width: side, height: side).position(x: hole.midX, y: hole.midY)
                ZStack {
                    // 与 Android 一致：光带是「上透明 → 下方 0x88 美团黄」的单向渐变（22 高）
                    LinearGradient(stops: [.init(color: .clear, location: 0),
                                           .init(color: QXColor.yellow.opacity(0x88 / 255), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(width: side - 4, height: 22)
                        .position(x: side / 2, y: 2 + (side - 4) * lineProgress - 11)
                    // 与 Android 扫描线一致：0/0.18/0.5/0.82/1 五个色标
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: QXColor.yellow, location: 0.18),
                        .init(color: Color(red: 1, green: 0xE5 / 255, blue: 0x66 / 255), location: 0.5),
                        .init(color: QXColor.yellow, location: 0.82),
                        .init(color: .clear, location: 1)
                    ], startPoint: .leading, endPoint: .trailing)
                        .frame(width: side - 4, height: 2.4)
                        .position(x: side / 2, y: 2 + (side - 4) * lineProgress)
                }
                .frame(width: side, height: side).clipped().position(x: hole.midX, y: hole.midY)
                .allowsHitTesting(false)

                VStack {
                    HStack {
                        Button { scanner.stop(); dismiss() } label: {
                            ScanCloseIcon()
                        }.accessibilityLabel("关闭").padding(.leading, 10)
                        Spacer()
                    }
                    .overlay { Text("扫一扫").font(.system(size: 17, weight: .bold)).foregroundColor(.white) }
                    .padding(.top, 4)
                    Spacer()
                    HStack(spacing: 20) {
                        scanTool(scanner.torchOn ? "关闭手电" : "手电筒",
                                 icon: { ScanTorchIcon(on: scanner.torchOn) }) { scanner.toggleTorch() }
                        scanTool("相册", icon: { ScanAlbumIcon() }) { openAlbum() }
                    }.padding(.bottom, 48)
                }

                VStack(spacing: 7) {
                    Text(albumBusy ? "正在识别图片…" : scanner.hint)
                        .font(.system(size: 14)).foregroundColor(.white)
                    // 与 Android ScanActivity:1270-1271 一致：识别相册图片时给引擎加载说明
                    Text(albumBusy ? "首次识别会加载引擎，请稍候" : hintSubText)
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                }
                .multilineTextAlignment(.center).padding(.horizontal, 30)
                .position(x: geo.size.width / 2, y: hole.maxY + 47)
                // .position 会让提示文字撑满全屏，不加这句会挡住下方「确定」按钮的点击
                .allowsHitTesting(false)

                if !pendingBikeNo.isEmpty {
                    if resultCollapsed {
                        // 与 Android resultPill 一致：72×30 透明命中区、横条 40×5（圆角 2）、
                        // 距底 14，点一下或上滑 20 都能展开。
                        Button {
                            withAnimation(.easeOut(duration: 0.2)) { resultCollapsed = false }
                            scanner.pauseAnalysis()
                        } label: {
                            Capsule().fill(Color(red: 0xB4 / 255, green: 0xBA / 255, blue: 0xC4 / 255))
                                .frame(width: 40, height: 5).frame(width: 72, height: 30)
                                .contentShape(Rectangle())
                        }
                        .simultaneousGesture(DragGesture(minimumDistance: 8).onEnded { value in
                            guard value.translation.height < -20 else { return }
                            withAnimation(.easeOut(duration: 0.2)) { resultCollapsed = false }
                            scanner.pauseAnalysis()
                        })
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
                        .padding(.bottom, 14)
                    } else {
                        ScanResultPanel(bikeNo: pendingBikeNo,
                                        onConfirm: confirmResult,
                                        onCollapse: {
                            withAnimation(.easeOut(duration: 0.2)) { resultCollapsed = true }
                            // 折叠后继续扫下一辆，否则识别会一直停在上一次结果上。
                            scanner.resumeAnalysis()
                            scanner.setHint("将二维码放入框内，即可自动识别")
                            tipSub = "点上方胶囊可查看上一次识别结果"
                        })
                            .padding(.horizontal, 10).padding(.bottom, 12)
                            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
                            .transition(.move(edge: .bottom))
                    }
                }
            }
        }
        .onAppear {
            scanner.onCode = { handlePayload($0) }
            scanner.setHint("将二维码放入框内，即可自动识别")
            scanner.start()
            validateAccountInBackground()
            withAnimation(.linear(duration: 2.2).repeatForever(autoreverses: false)) { lineProgress = 1 }
        }
        .onDisappear { scanner.stop() }
        // 与 Android ScanActivity.buildAlbumDialog 一致：用自绘的三列缩略图面板选图，
        // 不再调系统 UIImagePickerController（安卓也没有系统相册界面）。
        .overlay {
            if showAlbum {
                AlbumPickerSheet(onClose: {
                    showAlbum = false
                    if pendingBikeNo.isEmpty {
                        scanner.resumeAnalysis()
                        scanner.setHint("将二维码放入框内，即可自动识别")
                        tipSub = "也可以点「相册」，识别相册里的二维码截图"
                    }
                }, onPick: { image in
                    showAlbum = false
                    handleAlbumImage(image)
                })
            }
        }
    }

    private func handleAlbumImage(_ image: UIImage) {
        albumBusy = true
        Task {
            let payload = await scanner.recognize(image); albumBusy = false
            if let payload {
                handlePayload(payload, fromAlbum: true)
            } else if image.cgImage == nil {
                // 与 Android ScanActivity 一致：图片本身读不出来时单独提示
                scanner.setHint("图片读取失败")
                tipSub = "换一张图片或重新截取二维码"
                if pendingBikeNo.isEmpty { scanner.resumeAnalysis() }
            } else {
                scanner.setHint("没识别到二维码")
                tipSub = "把二维码截大一点、不要模糊，再试一次"
                if pendingBikeNo.isEmpty { scanner.resumeAnalysis() }
            }
        }
    }

    /// 与 Android ScanActivity 一致：相册为空时给出明确提示，而不是弹一个空面板
    /// 与 Android ScanActivity:373-437 一致：本地账号/离线凭证有效就先开相机，
    /// 在线复核放后台；版本门禁提示后关闭扫码页，账号失效则关闭并回主界面弹登录。
    private func validateAccountInBackground() {
        let account = model.account
        guard account.hasLocalAccount else {
            scanner.stop()
            dismiss()
            // 与 Android ScanActivity.goAuth 一致：只退回地图，由主界面自己弹登录并锁定功能
            return
        }
        guard account.needsOnlineCheck(interval: 1800) else { return }
        Task {
            let result = await account.validate()
            guard !result.ok else { return }
            // 断网保留离线凭证，不把用户踢出扫码页
            if result.error == "NETWORK" { return }
            scanner.stop()
            dismiss()
            if result.error == "CLIENT_UPDATE_REQUIRED" {
                model.showToast("请先更新到最新版本", long: true)
            } else {
                model.showToast(AccountSession.message(for: result.error), long: true)
                model.accountLoginPassive = true
                model.accountLoginRequested = true
            }
        }
    }

    /// 与 Android ScanActivity:517-518 / 715-716 一致：按提示语给出对应的副标题
    private var hintSubText: String {
        if scanner.hint == "需要相机权限" { return "也可以点「相册」识别已有二维码图片" }
        if scanner.hint == "未识别二维码" { return "只支持美团单车车身上的二维码" }
        // 与 Android ScanActivity:711-718 一致：框外与不支持的码给的副标题是同一句
        if scanner.hint == "请将车辆二维码放入中央扫描框" { return "只支持美团单车车身上的二维码" }
        return tipSub
    }

    private func openAlbum() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        // 与 Android pickImage 一致：没授权先申请，拒绝时给明确提示，不弹空白面板
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
                DispatchQueue.main.async { openAlbum() }
            }
            return
        }
        guard status == .authorized || status == .limited else {
            scanner.setHint("需要相册权限")
            tipSub = "请在系统设置里允许访问照片后重试"
            return
        }
        if PHAsset.fetchAssets(with: .image, options: nil).count == 0 {
            scanner.setHint("相册里没有图片")
            tipSub = "请在系统相册保存二维码截图后重试"
            return
        }
        scanner.pauseAnalysis()
        // 与 Android ScanActivity.stopCamera 的手电复位一致：进相册前先关灯，
        // 按钮文案同时回到「手电筒」，避免挑截图时手电一直照着耗电。
        if scanner.torchOn { scanner.toggleTorch() }
        // 与 Android ScanActivity:1210/1211 一致：相册入口的引导文案
        scanner.setHint("选一张图片")
        tipSub = "只识别美团单车的二维码"
        showAlbum = true
    }

    private func scanTool<Icon: View>(_ title: String, @ViewBuilder icon: () -> Icon,
                                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                icon().frame(width: 38, height: 38)
                Text(title).font(.system(size: 11))
                    .foregroundColor(.white.opacity(0xDD / 255))
            }.frame(width: 96)
        }
    }

    private func handlePayload(_ payload: String, fromAlbum: Bool = false) {
        // 与 Android 一致：只接受美团单车车身二维码直链，其它一律按未识别处理
        guard BikePayloadParser.isMobikeLink(payload) else {
            scanner.setHint("未识别二维码")
            tipSub = "只支持美团单车车身上的二维码"
            scanner.resumeAnalysis()
            return
        }
        let bikeNo = BikePayloadParser.bikeNo(from: payload)
        guard !bikeNo.isEmpty else {
            scanner.setHint("未识别二维码")
            tipSub = "只支持美团单车车身上的二维码"
            // 相册识别失败时相机此前已暂停，这里必须恢复实时识别，否则取景会一直停住。
            scanner.resumeAnalysis()
            return
        }
        pendingBikeNo = bikeNo
        resultCollapsed = false
        scanner.pauseAnalysis()
        scanner.setHint("已识别")
        // 与 Android 一致：只有相册识别会追加「点下方卡片「确定」」，
        // 实时取景识别（ScanActivity:705/757）只改主提示，副标题保持原样。
        if fromAlbum { tipSub = "点下方卡片「确定」" }
    }

    private func confirmResult() {
        guard !pendingBikeNo.isEmpty else { return }
        let bikeNo = pendingBikeNo
        // 与 Android MainActivity.onScanResult 的 validBike 一致：非 6~12 位纯数字不写入编号框
        guard (6...12).contains(bikeNo.count), bikeNo.isASCIIDigits else {
            model.log("扫码结果无效，未查询位置")
            model.showToast("未识别到有效车辆编号，请重新扫码")
            pendingBikeNo = ""
            resultCollapsed = true
            scanner.setHint("未识别二维码")
            tipSub = "只支持美团单车车身上的二维码"
            scanner.resumeAnalysis()
            return
        }
        UIPasteboard.general.string = bikeNo
        model.inputBikeNo = bikeNo
        Settings.set("pinned_bike", bikeNo)
        scanner.stop()
        dismiss()
        model.showToast("扫码成功，正在查询车辆位置")
        model.log("扫码得到车牌 \(bikeNo)，先查询车辆位置")
        if bikeNo.count == 10 {
            Task { await model.locateBike(number: bikeNo) }
        } else {
            model.log("扫码编号 \(bikeNo) 不是 10 位，暂不支持位置直查")
            model.showToast("该编号暂不支持位置直查，可核对后手动操作")
        }
    }

    static func parseBikeNo(_ payload: String) -> String? {
        let result = BikePayloadParser.bikeNo(from: payload)
        return result.isEmpty ? nil : result
    }
}

struct ScanResultPanel: View {
    let bikeNo: String
    let onConfirm: () -> Void
    let onCollapse: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // 与 Android ScanActivity:263-275 一致：整宽 36 高的顶部条都能点/拖收起，
            // 不只是那根 40×5 的小横条（横条容器底边还留 2）。
            Capsule().fill(Color(red: 0xB4 / 255, green: 0xBA / 255, blue: 0xC4 / 255))
                .frame(width: 40, height: 5)
                .frame(maxWidth: .infinity).frame(height: 36)
                .contentShape(Rectangle()).onTapGesture(perform: onCollapse)
                .gesture(DragGesture(minimumDistance: 6).onEnded { value in
                    // Android：下滑超过 min(60dp, 高度 30%) 才收起，轻滑回弹
                    if value.translation.height > 60 { onCollapse() }
                })
                .padding(.bottom, 2)
            Text("识别结果").font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("车牌号：\(bikeNo)").font(.system(size: 13))
                .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            Button(action: onConfirm) {
                Text("确定")
                    .font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                    .frame(maxWidth: .infinity).frame(height: 50)
                    .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 26)).qxEdge(26)
            }
            .buttonStyle(QXPressStyle())
            .padding(.top, 16)
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 18)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 20)).qxEdge(20)
    }
}

/// 关闭：半透明圆形底 + 白色 ✕（对应 Android ScanActivity.IconView TYPE_CLOSE）
struct ScanCloseIcon: View {
    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let ox = (size.width - s) / 2, oy = (size.height - s) / 2
            let disc = CGRect(x: ox + s / 2 - s * 0.34, y: oy + s / 2 - s * 0.34,
                              width: s * 0.68, height: s * 0.68)
            context.fill(Path(ellipseIn: disc), with: .color(.black.opacity(0x40 / 255)))
            var cross = Path()
            cross.move(to: CGPoint(x: ox + s * 0.35, y: oy + s * 0.35))
            cross.addLine(to: CGPoint(x: ox + s * 0.65, y: oy + s * 0.65))
            cross.move(to: CGPoint(x: ox + s * 0.65, y: oy + s * 0.35))
            cross.addLine(to: CGPoint(x: ox + s * 0.35, y: oy + s * 0.65))
            context.stroke(cross, with: .color(.white),
                           style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 44, height: 44)
    }
}

/// 手电筒：筒身折线；开启时美团黄填充并多两道光线（对应 Android TYPE_TORCH）
struct ScanTorchIcon: View {
    let on: Bool

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let ox = (size.width - s) / 2, oy = (size.height - s) / 2
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + s * x, y: oy + s * y)
            }
            var torch = Path()
            torch.move(to: point(0.36, 0.24))
            torch.addLine(to: point(0.64, 0.24))
            torch.addLine(to: point(0.58, 0.46))
            torch.addLine(to: point(0.58, 0.78))
            torch.addLine(to: point(0.42, 0.78))
            torch.addLine(to: point(0.42, 0.46))
            torch.closeSubpath()
            let color: Color = on ? QXColor.yellow : .white
            if on { context.fill(torch, with: .color(color)) }
            context.stroke(torch, with: .color(color),
                           style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))

            var rays = Path()
            rays.move(to: point(0.26, 0.34)); rays.addLine(to: point(0.14, 0.26))
            rays.move(to: point(0.74, 0.34)); rays.addLine(to: point(0.86, 0.26))
            if on {
                rays.move(to: point(0.30, 0.52)); rays.addLine(to: point(0.16, 0.52))
                rays.move(to: point(0.70, 0.52)); rays.addLine(to: point(0.84, 0.52))
            }
            context.stroke(rays, with: .color(color),
                           style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
        }
        .frame(width: 38, height: 38)
    }
}

/// 相册：圆角相框 + 太阳 + 山形（对应 Android TYPE_ALBUM）
struct ScanAlbumIcon: View {
    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let ox = (size.width - s) / 2, oy = (size.height - s) / 2
            let l = ox + s * 0.14, t = oy + s * 0.20
            let r = ox + s * 0.86, b = oy + s * 0.80
            let frame = Path(roundedRect: CGRect(x: l, y: t, width: r - l, height: b - t),
                             cornerRadius: s * 0.14)
            context.stroke(frame, with: .color(.white),
                           style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
            let sun = CGRect(x: l + s * 0.24 - s * 0.055, y: t + s * 0.20 - s * 0.055,
                             width: s * 0.11, height: s * 0.11)
            context.stroke(Path(ellipseIn: sun), with: .color(.white), lineWidth: 1.9)
            var hill = Path()
            hill.move(to: CGPoint(x: l + s * 0.05, y: b - s * 0.06))
            hill.addLine(to: CGPoint(x: l + s * 0.34, y: b - s * 0.34))
            hill.addLine(to: CGPoint(x: l + s * 0.52, y: b - s * 0.16))
            hill.addLine(to: CGPoint(x: l + s * 0.64, y: b - s * 0.28))
            hill.addLine(to: CGPoint(x: r - s * 0.05, y: b - s * 0.06))
            context.stroke(hill, with: .color(.white),
                           style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 38, height: 38)
    }
}

struct ScanMask: Shape {
    let hole: CGRect
    /// 蒙层实际要覆盖的整屏矩形（含安全区）；不给就用图形自身的 frame
    var outer: CGRect?
    func path(in rect: CGRect) -> Path {
        Path { path in path.addRect(outer ?? rect); path.addRect(hole) }
    }
}

struct ScanCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let length = rect.width * 0.16
        return Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.minY + length))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY)); path.addLine(to: CGPoint(x: rect.minX + length, y: rect.minY))
            path.move(to: CGPoint(x: rect.maxX - length, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY)); path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + length))
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY - length))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY)); path.addLine(to: CGPoint(x: rect.minX + length, y: rect.maxY))
            path.move(to: CGPoint(x: rect.maxX - length, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY)); path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - length))
        }
    }
}

/// 与 Android ScanActivity.buildAlbumDialog 逐参数一致的相册选图面板：
/// 宽 92%、r20、padding 16/14/16/10、标题 16 粗「选择二维码图片」+ ✕ 30、
/// 副标题 11 号 `#979AA3`（上 6 下 10）、三列固定格子（间距 8、圆角 10、底色 `#F2F3F5`）、
/// 列表高 330、dim 0.5，最多取最近 60 张。
struct AlbumPickerSheet: View {
    var onClose: () -> Void
    var onPick: (UIImage) -> Void

    @State private var assets: [PHAsset] = []
    @State private var thumbs: [String: UIImage] = [:]

    private var cell: CGFloat {
        max(72, (UIScreen.main.bounds.width * 0.92 - 32 - 16) / 3)
    }

    var body: some View {
        AndroidDialog(widthRatio: 0.92, dim: 0.5) {
            VStack(spacing: 0) {
                HStack {
                    Text("选择二维码图片").font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                    Spacer()
                    Button(action: onClose) {
                        Text("✕").font(.system(size: 15))
                            .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                            .frame(width: 30, height: 30)
                            .background(Color(red: 0xF5 / 255, green: 0xF6 / 255, blue: 0xF8 / 255), in: Circle())
                            .overlay(Circle().stroke(QXColor.edge, lineWidth: 1))
                    }
                }
                Text("最近拍摄在前 · 点一张图片自动识别美团单车二维码")
                    .font(.system(size: 11)).foregroundColor(QXColor.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6).padding(.bottom, 10)
                ScrollView(showsIndicators: false) {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(cell), spacing: 8), count: 3),
                              spacing: 8) {
                        ForEach(assets, id: \.localIdentifier) { asset in
                            Button {
                                pick(asset)
                            } label: {
                                Group {
                                    if let image = thumbs[asset.localIdentifier] {
                                        Image(uiImage: image).resizable().scaledToFill()
                                    } else {
                                        Color(red: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255)
                                    }
                                }
                                .frame(width: cell, height: cell)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(QXColor.edge, lineWidth: 1))
                            }
                            .buttonStyle(QXPressStyle())
                            .onAppear { loadThumb(asset) }
                        }
                    }
                }
                .frame(height: 330)
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
        }
        .onAppear(perform: loadAssets)
    }

    private func loadAssets() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 60
        let result = PHAsset.fetchAssets(with: .image, options: options)
        var list: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in list.append(asset) }
        assets = list
    }

    private func loadThumb(_ asset: PHAsset) {
        guard thumbs[asset.localIdentifier] == nil else { return }
        // PHImageManager 的 targetSize 是**像素**不是点：格子约 104pt，3 倍屏就是 312px。
        // 原来固定要 240px 再铺到 104pt 的格子上，等于把缩略图放大 1.3 倍显示，
        // 就是截图里那种糊成一团的效果。这里按格子像素数（再留 20% 余量）取图。
        let target = (cell * UIScreen.main.scale * 1.2).rounded(.up)
        let options = PHImageRequestOptions()
        // fastFormat + fast 会先给一张低清占位图，之后不再补高清，所以必须用 highQualityFormat
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = false
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: target, height: target),
                                             contentMode: .aspectFill, options: options) { image, _ in
            guard let image else { return }
            DispatchQueue.main.async { thumbs[asset.localIdentifier] = image }
        }
    }

    private func pick(_ asset: PHAsset) {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
            let image = data.flatMap { UIImage(data: $0) }
            DispatchQueue.main.async {
                guard let image else { onClose(); return }
                onPick(image)
            }
        }
    }
}

// MARK: - 键盘收起

/// iOS 26 的键盘是带圆角的浮层，系统键盘工具条却是整宽矩形，
/// 两者拼在一起会露出「横条比键盘宽、圆角没盖住」的缝，
/// 所以不再往键盘上叠工具条，需要收起的弹窗自己在卡片里放一个「收起键盘」。
func dismissKeyboard() {
    UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}
