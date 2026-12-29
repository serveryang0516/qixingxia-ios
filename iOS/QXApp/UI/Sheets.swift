import UIKit
import SwiftUI
import WebKit
import Photos
import CoreImage.CIFilterBuiltins

// MARK: - 安卓风格弹窗容器

enum QXDialogPlacement { case center, bottom }

struct AndroidDialog<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let widthRatio: CGFloat
    let heightRatio: CGFloat?
    let placement: QXDialogPlacement
    let dim: Double
    let cornerRadius: CGFloat
    let landscapeRatio: CGFloat
    let dismissOnDim: Bool
    let background: AnyView
    let content: Content

    init(widthRatio: CGFloat = 0.9, heightRatio: CGFloat? = nil,
         placement: QXDialogPlacement = .center, dim: Double = 0.5,
         cornerRadius: CGFloat = 20, landscapeRatio: CGFloat = 0.72,
         dismissOnDim: Bool = true,
         background: AnyView = AnyView(Color.white),
         @ViewBuilder content: () -> Content) {
        self.widthRatio = widthRatio
        self.heightRatio = heightRatio
        self.placement = placement
        self.dim = dim
        self.cornerRadius = cornerRadius
        self.landscapeRatio = landscapeRatio
        self.dismissOnDim = dismissOnDim
        self.background = background
        self.content = content()
    }

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            let width = landscape
                ? min(geo.size.width * landscapeRatio, 560)
                : geo.size.width * widthRatio
            ZStack(alignment: placement == .bottom ? .bottom : .center) {
                Color.black.opacity(dim).ignoresSafeArea().onTapGesture {
                    if dismissOnDim { dismiss() }
                }
                Group {
                    if let heightRatio {
                        content.frame(width: width, height: geo.size.height * heightRatio)
                    } else {
                        content.frame(width: width)
                    }
                }
                .background(background)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .padding(.bottom, placement == .bottom ? 10 : 0)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        // 只忽略容器安全区，不忽略键盘：键盘弹出时 geo 高度会缩小，
        // 居中对话框随之上移，底部提示不再被输入法遮住。
        .ignoresSafeArea(.container)
        .background(QXClearBackground())
    }
}

struct DialogHeader: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    var subtitle: String = ""
    var titleSize: CGFloat = 18
    /// 作为覆盖层展示时用自定义关闭动作，避免 dismiss 关掉父级页面。
    var onClose: (() -> Void)? = nil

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
                Text("✕").font(.system(size: 15)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                    .frame(width: 30, height: 30)
                    .background(Color(red: 0xF5 / 255, green: 0xF6 / 255, blue: 0xF8 / 255), in: Circle())
                    // 与 Android Fx.edge 一致：浅灰 1dp 描边
                    .overlay(Circle().stroke(Color(red: 0xE3 / 255, green: 0xE5 / 255, blue: 0xE9 / 255), lineWidth: 1))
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
    @EnvironmentObject private var account: AccountSession
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""
    @State private var message = "登录后使用全部功能；注册后需等待管理员开通"
    @State private var normalMessage = true
    @State private var busy = false
    @State private var registered = false
    private enum Field { case user, password }
    @FocusState private var focus: Field?

    var body: some View {
        AndroidDialog(widthRatio: 0.9, dim: 0.45) {
            VStack(spacing: 0) {
                HStack {
                    Text("骑行侠账号").font(.system(size: 19, weight: .bold)).foregroundColor(QXColor.text)
                    Spacer()
                    Button("关闭") { dismiss() }.font(.system(size: 13)).foregroundColor(QXColor.sub)
                }
                accountInput("用户名（3-32 位字母、数字或下划线）", text: $username, secure: false, maxLength: 32, field: .user)
                    .padding(.top, 16)
                accountInput("密码（8-128 位）", text: $password, secure: true, maxLength: 128, field: .password)
                    .padding(.top, 10)
                Button { submit(register: false) } label: {
                    Text(busy ? "登录中…" : "登录")
                        .font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(maxWidth: .infinity).frame(height: 46)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 23))
                }
                .disabled(busy).padding(.top, 16)
                Button { submit(register: true) } label: {
                    Text(busy ? "请稍候…" : "注册")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 23))
                }
                .disabled(busy).padding(.top, 9)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(normalMessage ? Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255) : QXColor.red)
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
            }
            .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 16)
        }
        .onAppear { username = account.username }
        // 键盘右上角常驻「收起键盘」，避免提示文字被输入法挡住后只能盲点
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("收起键盘") { focus = nil }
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
        .padding(.horizontal, 14).frame(height: 46)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(red: 0xE3 / 255, green: 0xE5 / 255, blue: 0xE9 / 255), lineWidth: 1))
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
        guard AccountLogic.inputError(user: username, password: password) == nil else {
            message = "用户名须为 3-32 位字母、数字或下划线，密码须为 8-128 位"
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
            } else {
                // 带上服务端原始错误码，方便定位是网络、设备证明还是账号状态问题
                message = "\(AccountSession.message(for: result.error))（\(result.error)）"
                normalMessage = false
            }
        }
    }
}

struct AccountInfoSheet: View {
    @EnvironmentObject private var account: AccountSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AndroidDialog(widthRatio: 0.9, dim: 0.45) {
            VStack(spacing: 16) {
                DialogHeader(title: "骑行侠账号")
                VStack(alignment: .leading, spacing: 8) {
                    Text("账号：\(account.username.isEmpty ? "-" : account.username)")
                    Text("有效期至：\(expiryText)")
                }
                .font(.system(size: 14)).foregroundColor(QXColor.text).frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 10) {
                    Button("退出账号") { account.logout(); dismiss() }
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 22))
                    Button("关闭") { dismiss() }
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 22))
                }
                .font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
            }
            .padding(18)
        }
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

struct LoginSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showWeb = false

    var body: some View {
        AndroidDialog(widthRatio: 0.92, heightRatio: 0.88, dim: 0.45, cornerRadius: 22) {
            VStack(spacing: 0) {
                DialogHeader(title: "登录美团账户", subtitle: "登录后可查询订单、开锁与还车", titleSize: 19)
                    .padding(.bottom, 12)
                if showWeb || model.meituanToken.isEmpty {
                    MeituanLoginView(onCookie: { cookie in model.applyMeituanCookie(cookie) },
                                      onLog: { model.log($0) })
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    Text(model.statusText.isEmpty ? "登录成功后会自动获取并验证 Token" : model.statusText)
                        .font(.system(size: 11)).foregroundColor(QXColor.sub)
                        .frame(maxWidth: .infinity).padding(.top, 8)
                } else {
                    VStack(spacing: 10) {
                        Text("已登录美团").font(.system(size: 17, weight: .bold)).foregroundColor(QXColor.green)
                        Text("可以查询附近车辆、订单和账单，或展开网页切换账号。")
                            .font(.system(size: 12)).foregroundColor(QXColor.sub).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack(spacing: 18) {
                    if !model.meituanToken.isEmpty {
                        Button(showWeb ? "收起美团登录页" : "展开美团登录页") { showWeb.toggle() }
                            .font(.system(size: 11)).foregroundColor(Color(red: 0x8A / 255, green: 0x6D / 255, blue: 0))
                        Button("退出登录") {
                            model.clearMeituanLogin()
                            MeituanLoginView.clearMeituanCookies { dismiss() }
                        }
                        .font(.system(size: 13)).foregroundColor(QXColor.sub)
                    }
                }
                .frame(maxWidth: .infinity).padding(.top, 10)
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
        }
        .onAppear { showWeb = model.meituanToken.isEmpty }
        .onChange(of: model.meituanToken) { value in if !value.isEmpty { dismiss() } }
    }
}

struct MeituanLoginView: UIViewRepresentable {
    var onCookie: (String) -> Void
    var onLog: (String) -> Void = { _ in }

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
        if let url = URL(string: "https://i.meituan.com/mttouch/page/login") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onCookie: onCookie, onLog: onLog) }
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

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onCookie: (String) -> Void
        private let onLog: (String) -> Void
        private var monitor: Timer?
        private var lastSignature = ""
        private var lastAttempt = Date.distantPast
        private var active = true

        init(onCookie: @escaping (String) -> Void, onLog: @escaping (String) -> Void) {
            self.onCookie = onCookie
            self.onLog = onLog
        }
        deinit { monitor?.invalidate() }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLog("美团登录页已加载完成")
            readCookies()
            guard monitor == nil else { return }
            monitor = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self, weak webView] _ in
                guard webView != nil else { self?.stopMonitoring(); return }
                self?.readCookies()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onLog("美团登录页加载失败：\(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onLog("美团登录页无法连接：\(error.localizedDescription)")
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
        AndroidDialog(widthRatio: 0.94, placement: .bottom, dim: 0.25) {
            VStack(spacing: 0) {
                DialogHeader(title: "蓝牙", subtitle: "车锁编码 · 信号 · 电量（点击填入卡片）", titleSize: 17)
                Text(model.lock.bluetoothReady ? (model.lock.devices.isEmpty ? "正在扫描附近车锁…" : "扫描中 · 已发现 \(model.lock.devices.count) 台车锁") : "蓝牙未开启，请先打开蓝牙")
                    .font(.system(size: 12)).foregroundColor(QXColor.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6).padding(.bottom, 8)
                ZStack {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(model.lock.devices) { device in
                                Button {
                                    model.inputBikeNo = device.bikeNo
                                    Settings.set("pinned_bike", device.bikeNo)
                                    dismiss()
                                    if device.bikeNo.count == 10 {
                                        Task { await model.locateBike(number: device.bikeNo) }
                                    } else {
                                        model.statusText = "编号已填入，可核对后手动操作"
                                    }
                                } label: { bleRow(device) }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(2)
                    }
                    if model.lock.devices.isEmpty {
                        Text("附近暂无车锁广播\n正在扫描…")
                            .font(.system(size: 12)).foregroundColor(QXColor.sub)
                            .multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.white)
                    }
                }
                .frame(height: UIScreen.main.bounds.height * 0.36)
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
        }
        .onAppear { model.lock.refreshBatteries(); model.lock.startScan() }
        .task {
            while !Task.isCancelled {
                await model.refreshBleDetails()
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
        .onDisappear { model.lock.stopScan() }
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
                        .background(device.brand == "哈啰" ? Color(red: 0xE6 / 255, green: 0xF3 / 255, blue: 1) : Color(red: 1, green: 0xF3 / 255, blue: 0xD6 / 255), in: RoundedRectangle(cornerRadius: 4))
                }
                Text(device.id.uuidString).font(.system(size: 10.5)).foregroundColor(QXColor.sub).lineLimit(1)
            }
            Spacer(minLength: 4)
            LockBatteryView(level: device.battery).frame(width: 46, height: 22).padding(.trailing, 8)
            SignalBars(rssi: device.rssi).frame(width: 24, height: 18).padding(.trailing, 6)
            Text("\(device.rssi)").font(.system(size: 12, weight: .bold)).foregroundColor(QXColor.text)
            Text(" dBm").font(.system(size: 9)).foregroundColor(QXColor.sub)
        }
        .padding(.horizontal, 13).padding(.vertical, 11)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(red: 0xED / 255, green: 0xEF / 255, blue: 0xF3 / 255), lineWidth: 0.5))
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
    private var filteredBikes: [BikePin] {
        query.isEmpty ? sortedBikes : sortedBikes.filter {
            $0.bikeNo.hasSuffix(query) || $0.distId.hasSuffix(query)
        }
    }

    var body: some View {
        ZStack {
            AndroidDialog(widthRatio: 0.94, placement: .bottom, dim: 0.25, landscapeRatio: 0.94) {
                VStack(spacing: 0) {
                    DialogHeader(title: "附近车辆 · \(sortedBikes.count) 辆", subtitle: "以橘色准星为中心，从近到远排列", titleSize: 17)
                    HStack(spacing: 8) {
                        TextField("10位编号直查，或后四位筛选", text: $query)
                            .keyboardType(.numberPad).font(.system(size: 14)).foregroundColor(QXColor.text)
                            .padding(.horizontal, 12).frame(height: 42)
                            .background(QXColor.row, in: RoundedRectangle(cornerRadius: 12))
                            .onChange(of: query) { value in
                                let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(10))
                                if digits != value { query = digits }
                            }
                        Button(locating ? "查找中" : "定位") { locate() }
                            .font(.system(size: 13, weight: .bold)).foregroundColor(QXColor.text)
                            .frame(width: 58, height: 42).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 12))
                            .disabled(locating || model.busy)
                    }
                    .padding(.top, 12)
                    historyRow.frame(height: 26).padding(.top, 8)
                    ZStack {
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(filteredBikes) { bike in bikeRow(bike) }
                            }
                        }
                        if filteredBikes.isEmpty {
                            Text(query.isEmpty ? "准星附近暂无车辆，拖动地图再试" : "没有匹配「\(query)」的车辆")
                                .font(.system(size: 12)).foregroundColor(QXColor.sub)
                                .multilineTextAlignment(.center).padding(.vertical, 30)
                                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.white)
                        }
                    }
                    .frame(height: UIScreen.main.bounds.height * 0.30).padding(.top, 10)
                }
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
            }
            // 用覆盖层而不是嵌套 fullScreenCover：嵌套 cover 在列表页里会被吞掉，
            // 表现就是点二维码按钮没有任何反应。
            if showQR {
                QrCodeSheet(initialCode: qrBikeNo, onClose: { showQR = false })
            }
        }
        .task { await model.refreshBikeListDetails() }
    }

    private var historyRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array((historyExpanded ? model.searchHistory : Array(model.searchHistory.prefix(3))).enumerated()), id: \.element) { _, item in
                    Text(item).font(.system(size: 11))
                        .foregroundColor(deletingHistory == item ? QXColor.red : Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                        .padding(.horizontal, 12).frame(height: 26)
                        .background(Color(red: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255), in: Capsule())
                        .onTapGesture {
                            if deletingHistory == item {
                                model.removeSearchHistory(item); deletingHistory = ""
                            } else { query = item; locate() }
                        }
                        .onLongPressGesture { deletingHistory = item }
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
        HStack(spacing: 7) {
            Button {
                // 与 Android 一致：列表点击走服务端编号直查，返回真实停放位置。
                guard bike.bikeNo.count == 10 else {
                    model.statusText = "该车没有可用于直查的 10 位编号"
                    return
                }
                model.addSearchHistory(bike.bikeNo)
                dismiss()
                Task { await model.locateBike(number: bike.bikeNo) }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("编号 " + (bike.bikeNo.isEmpty ? bike.distId : bike.bikeNo))
                        .font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                    Text("续航 " + rangeText(bike.remainMileage))
                        .font(.system(size: 11)).foregroundColor(QXColor.sub)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            if let reference {
                Text(distanceText(GeoGeometry.distanceMeters(reference, GeoPoint(lat: bike.lat, lng: bike.lng))))
                    .font(.system(size: 13, weight: .bold)).foregroundColor(QXColor.text)
                    .padding(.trailing, 10)
            }
            // Android 顺序：距离 → 蓝牙图标 → 二维码 → 响铃
            if model.bleMap.supports(bikeNo: bike.bikeNo, mac: bike.mac) {
                BluetoothGlyph().frame(width: 14, height: 14).frame(width: 18, height: 18)
                    .padding(.trailing, 4)
            }
            Button {
                qrBikeNo = bike.bikeNo.isEmpty ? bike.distId : bike.bikeNo
                showQR = true
            } label: {
                QrGlyph().frame(width: 17, height: 17)
                    .frame(width: 30, height: 28)
                    .background(Color(red: 0xE9 / 255, green: 0xEB / 255, blue: 0xEF / 255),
                                in: RoundedRectangle(cornerRadius: 14))
            }
            Button { model.selectBike(bike); Task { await model.ring(bike: bike) } } label: {
                Text("响铃").font(.system(size: 12, weight: .bold)).foregroundColor(QXColor.text)
                    .frame(width: 52, height: 28).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 14))
            }
            .disabled(bike.bikeNo.isEmpty || model.busy)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 12))
        .onAppear { Task { await model.loadRange(for: bike) } }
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
        if value.count == 10 {
            locating = true
            Task {
                let result = await model.locateBike(number: value)
                locating = false
                if result != nil { dismiss() }
            }
        } else if let target = sortedBikes.first(where: {
            $0.bikeNo.hasSuffix(value) || $0.distId.hasSuffix(value)
        }) {
            model.addSearchHistory(value)
            model.selectBike(target, moveMap: true); dismiss()
        } else {
            model.statusText = "附近没有匹配「\(value)」的车辆"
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
                            .background(model.unpaidBills.isEmpty ? Color(red: 0xF2 / 255, green: 0xFB / 255, blue: 0xF5 / 255) : Color(red: 1, green: 0xF3 / 255, blue: 0xF3 / 255), in: RoundedRectangle(cornerRadius: 12))
                            .padding(.bottom, 2)
                        if model.bills.isEmpty {
                            Text(model.meituanToken.isEmpty ? "还没登录美团\n登录后才能拉取账号里的实时订单" : "暂无账单\n下拉等待同步，或点「刷新账单」")
                                .font(.system(size: 13)).foregroundColor(QXColor.sub)
                                .multilineTextAlignment(.center).padding(.vertical, 50)
                        }
                        ForEach(model.bills) { bill in billRow(bill) }
                    }
                }
                .frame(height: min(360, max(150, UIScreen.main.bounds.height - 190))).padding(.top, 10)
                Button { Task { await model.loadBills() } } label: {
                    Text(model.billsRefreshing ? "刷新中…" : "刷新账单")
                        .font(.system(size: 14, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(maxWidth: .infinity).frame(height: 42)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 22))
                }
                .padding(.top, 10)
            }
            .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 14)
        }
        .task {
            await model.loadBills()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { break }
                await model.loadBills(showBusy: false)
            }
        }
    }

    private func billRow(_ bill: Bill) -> some View {
        let owed = !bill.paid && bill.due > 0.005
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(displayTime(bill.startTime, milliseconds: bill.startMs))  ·  \(durationText(bill))")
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
                    .frame(width: 52, height: 24).background(Color(red: 1, green: 0xF3 / 255, blue: 0xDB / 255), in: RoundedRectangle(cornerRadius: 10)).padding(.leading, 6)
            }
            if owed {
                Button { dismiss(); model.openPayment(for: bill) } label: {
                    Text("去支付").font(.system(size: 13, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(width: 58, height: 30).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 14))
                }.padding(.leading, 8)
            } else if !bill.paid {
                Text("金额待确认").font(.system(size: 11)).foregroundColor(QXColor.orange)
                    .frame(width: 64, height: 26).background(Color(red: 1, green: 0xF3 / 255, blue: 0xDB / 255), in: RoundedRectangle(cornerRadius: 13)).padding(.leading, 8)
            } else {
                Text("已支付").font(.system(size: 11)).foregroundColor(QXColor.green)
                    .frame(width: 56, height: 26).background(Color(red: 0xEA / 255, green: 0xF9 / 255, blue: 0xF0 / 255), in: RoundedRectangle(cornerRadius: 13)).padding(.leading, 8)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14))
    }

    private func durationText(_ bill: Bill) -> String {
        let value = bill.durationSeconds
        let seconds: Int
        if !value.isFinite || value <= 0 {
            seconds = 0
        } else if value >= Double(Int.max) {
            seconds = Int.max
        } else {
            seconds = Int(value)
        }
        return seconds >= 3600 ? "\(seconds / 3600)小时\((seconds / 60) % 60)分" : "\(seconds / 60)分\(seconds % 60)秒"
    }

    private func displayTime(_ value: String, milliseconds: Double) -> String {
        if !value.isEmpty, Double(value) == nil { return value }
        guard milliseconds > 0 else { return value.isEmpty ? "时间未知" : value }
        let formatter = DateFormatter(); formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: milliseconds / 1000))
    }
}

// MARK: - 设置与日志

struct SettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let onOpen: (AppSheet) -> Void

    init(onOpen: @escaping (AppSheet) -> Void = { _ in }) { self.onOpen = onOpen }

    var body: some View {
        AndroidDialog(widthRatio: 0.86) {
            VStack(spacing: 0) {
                DialogHeader(title: "设置")
                settingsRow("生成二维码", "10 位数字，生成美团样式二维码") { open(.qr) }
                lockRow
                settingsRow("运行日志", "查看 / 复制运行时日志") { open(.log) }
                settingsRow("更新蓝牙车辆数据", "从云端下发并合并蓝牙车辆记录，立即生效") {
                    dismiss(); Task { await model.refreshBleVehicles() }
                }
                bleUploadRow
                settingsRow("关于", "骑行侠 6.60 · 功能与说明") { open(.about) }
            }
            .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 14)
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
            .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain).padding(.top, 10)
    }

    private var lockRow: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("红点锁定").font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                Text(model.dropLocked ? "已锁定 · 未锁定无法还车" : "未锁定 · 可拖动红点到 P 点")
                    .font(.system(size: 11)).foregroundColor(Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
            }
            Spacer(minLength: 4)
            pill("解锁", active: !model.dropLocked, color: QXColor.red, width: 52) { model.setDropLocked(false) }
            pill("锁定", active: model.dropLocked, color: Color(red: 0x2F / 255, green: 0x6B / 255, blue: 1), width: 52) { model.setDropLocked(true) }
                .padding(.leading, 6)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14)).padding(.top, 10)
    }

    private var bleUploadRow: some View {
        HStack(spacing: 0) {
            Text("蓝牙数据上传").font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                .lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 3)
            pill("立即上传", active: true, color: Color(red: 0x2E / 255, green: 0x6B / 255, blue: 0xE6 / 255), width: 64) {
                Task { await model.uploadBleSeen() }
            }
            pill("开", active: model.bleUploadEnabled, color: QXColor.green, width: 52) { model.bleUploadEnabled = true }.padding(.leading, 6)
            pill("关", active: !model.bleUploadEnabled, color: Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255), width: 52) { model.bleUploadEnabled = false }.padding(.leading, 6)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(QXColor.row, in: RoundedRectangle(cornerRadius: 14)).padding(.top, 10)
    }

    private func pill(_ title: String, active: Bool, color: Color, width: CGFloat, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Text(title).font(.system(size: 12, weight: .bold))
                .foregroundColor(active ? Color.white : Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
                .frame(width: width, height: 30)
                .background(active ? color : Color(red: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255), in: Capsule())
        }.buttonStyle(.plain)
    }
}

struct LogSheet: View {
    @EnvironmentObject private var model: AppModel
    @State private var copied = false

    var body: some View {
        AndroidDialog(widthRatio: 0.9) {
            VStack(spacing: 0) {
                DialogHeader(title: "运行日志", titleSize: 17)
                ScrollView {
                    Text(model.logs.isEmpty
                         ? "暂无日志。启动、定位、附近车辆采样、开锁与还车等操作会自动记录。"
                         : model.logs.joined(separator: "\n"))
                        .font(.system(size: 10, design: .monospaced)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .frame(height: 320).background(QXColor.row, in: RoundedRectangle(cornerRadius: 12)).padding(.top, 10)
                Button {
                    UIPasteboard.general.string = model.logs.joined(separator: "\n"); copied = true
                } label: {
                    Text(copied ? "日志已复制" : "复制全部日志")
                        .font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(maxWidth: .infinity).frame(height: 46)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 24))
                }.padding(.top, 12)
            }
            .padding(.horizontal, 18).padding(.vertical, 16)
        }
    }
}

// MARK: - 关于

struct AboutSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var account: AccountSession
    @State private var updateInfo = ""
    @State private var saveMessage = ""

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
            Text("🚲").font(.system(size: 126)).frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, -8)
            Button { dismiss() } label: {
                Text("✕").font(.system(size: 15)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                    .frame(width: 32, height: 32).background(Color.white.opacity(0.9), in: Circle())
            }
            .accessibilityLabel("关闭").frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(14)
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("关于骑行侠").font(.system(size: 11, weight: .bold)).foregroundColor(Color(red: 0x5A / 255, green: 0x44 / 255, blue: 0))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Color(red: 1, green: 0xE0 / 255, blue: 0x4D / 255), in: RoundedRectangle(cornerRadius: 12))
            HStack(spacing: 10) {
                // 与 Android AboutDialog 一致的 ic_app_badge 图标
                Image("app_badge").resizable().scaledToFit()
                    .frame(width: 42, height: 42)
                Text("骑行侠").font(.system(size: 26, weight: .bold)).foregroundColor(QXColor.text)
            }.padding(.top, 14)
            Text("v6.60 稳定版").font(.system(size: 20, weight: .bold)).foregroundColor(QXColor.text).padding(.top, 16)
            Text("美团电单车工具：扫码找车、开锁骑行、账单查询，一屏看清。")
                .font(.system(size: 13)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255)).padding(.top, 8)
            VStack(spacing: 0) {
                metaRow("应用包名", DeviceInfo.bundleId, false)
                metaRow("版本", "6.60（versionCode 271）", true)
                metaRow("架构", "arm64", true)
                metaRow("系统", "iOS 15.0+", true)
                metaRow("版本类型", "稳定版", true)
                metaRow("制作者", "Mr.zhang", true)
            }.padding(.top, 16)
            Button {
                Task {
                    if let info = await account.checkLatestVersion() {
                        updateInfo = "最新版本 \(info.latestVersion) \(info.versionName)\n\(info.notes)"
                    } else { updateInfo = "检查更新失败，请检查网络后重试" }
                }
            } label: {
                Text("检查更新").font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                    .frame(maxWidth: .infinity).frame(height: 44).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 22))
            }.padding(.top, 14)
            if !updateInfo.isEmpty { Text(updateInfo).font(.system(size: 12)).foregroundColor(QXColor.sub).padding(.top, 8) }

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
                .font(.system(size: 13)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255)).padding(.top, 4)
            if let image = UIImage(named: "reward_qr") {
                Image(uiImage: image).resizable().scaledToFit().frame(width: 220).padding(6)
                    .background(Color(red: 1, green: 0xFD / 255, blue: 0xF6 / 255), in: RoundedRectangle(cornerRadius: 16))
                    .frame(maxWidth: .infinity).padding(.top, 12)
                    .onLongPressGesture { PhotoSaver.save(image) { saveMessage = $0 } }
                Text("长按赞赏码保存到相册").font(.system(size: 11)).foregroundColor(QXColor.sub)
                    .frame(maxWidth: .infinity).padding(.top, 8)
            }
            if !saveMessage.isEmpty { Text(saveMessage).font(.system(size: 11)).foregroundColor(QXColor.sub).padding(.top, 6) }
            Text("骑行侠 · 美团电单车工具").font(.system(size: 11)).foregroundColor(QXColor.sub)
                .frame(maxWidth: .infinity).padding(.top, 18)
        }
        .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 22)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 24))
    }

    private func metaRow(_ name: String, _ value: String, _ divider: Bool) -> some View {
        VStack(spacing: 0) {
            if divider { Rectangle().fill(Color(red: 0xF0 / 255, green: 0xF1 / 255, blue: 0xF3 / 255)).frame(height: 1) }
            HStack(spacing: 0) {
                Text(name).frame(width: 76, alignment: .leading).foregroundColor(QXColor.sub)
                Text(value).foregroundColor(QXColor.text).frame(maxWidth: .infinity, alignment: .leading)
            }.font(.system(size: 13)).padding(.vertical, 11)
        }
    }

    private func section(_ title: String) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 4).fill(QXColor.yellow).frame(width: 8, height: 8)
            Text(title).font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
        }.padding(.top, 22).padding(.bottom, 6)
    }

    private func bullet(_ text: String) -> some View {
        Text("· \(text)").font(.system(size: 13)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
    }
}

struct AboutHeroArt: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width, h = geo.size.height
                path.move(to: CGPoint(x: -10, y: h * 0.62))
                path.addCurve(to: CGPoint(x: w * 0.66, y: h * 0.5), control1: CGPoint(x: w * 0.22, y: h * 0.3), control2: CGPoint(x: w * 0.42, y: h * 0.94))
                path.addCurve(to: CGPoint(x: w + 10, y: h * 0.16), control1: CGPoint(x: w * 0.8, y: h * 0.24), control2: CGPoint(x: w * 0.92, y: h * 0.4))
            }.stroke(Color.white.opacity(0.4), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            Circle().fill(Color(red: 1, green: 0xF3 / 255, blue: 0xC4 / 255)).frame(width: 26, height: 26)
                .position(x: geo.size.width * 0.5, y: geo.size.height * 0.12)
            Circle().fill(Color(red: 0xB0 / 255, green: 0x8A / 255, blue: 0)).frame(width: 12, height: 12)
                .position(x: geo.size.width * 0.5, y: geo.size.height * 0.12)
        }
    }
}

// MARK: - 二维码生成

struct QrCodeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var bikeNo: String
    @State private var generatedNo = ""
    @State private var saveMessage = ""
    @State private var rendered: UIImage?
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
            VStack(spacing: 0) {
                DialogHeader(title: direct ? "车辆二维码" : "生成二维码", titleSize: 17, onClose: onClose)
                if !direct {
                    TextField("输入 10 位车辆编号", text: $bikeNo)
                        .keyboardType(.numberPad).font(.system(size: 15)).padding(.horizontal, 14).frame(height: 48)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(red: 0xE1 / 255, green: 0xE3 / 255, blue: 0xE8 / 255), lineWidth: 1))
                        .padding(.top, 12)
                        .onChange(of: bikeNo) { value in
                            let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(10))
                            if digits != value { bikeNo = digits }
                            saveMessage = ""
                        }
                }
                if let image = rendered {
                    Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                        .frame(maxWidth: 300).padding(.top, 12)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
                } else {
                    Rectangle().fill(Color.white).frame(height: 120).padding(.top, 12)
                }
                Text(generatedNo.isEmpty ? "只支持 10 位数字编号，生成内容与车身二维码一致" : direct ? "车辆 \(generatedNo) · 可保存到相册" : "已生成，可点「保存到相册」")
                    .font(.system(size: 11)).foregroundColor(QXColor.sub).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).padding(.top, 10)
                HStack(spacing: 10) {
                    if !direct {
                        Button { generate() } label: {
                            Text(generatedNo.isEmpty ? "生成二维码" : "重新生成")
                                .font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                                .frame(maxWidth: .infinity).frame(height: 48).background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 24))
                        }
                    }
                    Button {
                        guard let image = rendered else { saveMessage = "请先生成二维码"; return }
                        PhotoSaver.save(image) { saveMessage = $0 }
                    } label: {
                        Text("保存到相册").font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 24))
                            .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color(red: 0xE1 / 255, green: 0xE3 / 255, blue: 0xE8 / 255), lineWidth: 1))
                    }
                }.padding(.top, 14)
                if !saveMessage.isEmpty { Text(saveMessage).font(.system(size: 11)).foregroundColor(QXColor.sub).padding(.top, 8) }
            }
            .padding(.horizontal, 18).padding(.vertical, 16)
        }
        .onAppear {
            if direct {
                generatedNo = bikeNo
                rendered = makeExportImage(bikeNo)
            }
        }
    }

    private func generate() {
        guard bikeNo.range(of: "^\\d{10}$", options: .regularExpression) != nil else {
            saveMessage = "请输入 10 位数字编号"; return
        }
        generatedNo = bikeNo; saveMessage = ""
        // 二维码只在生成时渲染一次，避免每次界面刷新都在主线程重算。
        rendered = makeExportImage(bikeNo)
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
    static func save(_ image: UIImage, completion: @escaping (String) -> Void) {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in save(image, completion: completion) }; return
        }
        guard status == .authorized || status == .limited else {
            DispatchQueue.main.async { completion("请先在系统设置中允许添加照片") }; return
        }
        PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAsset(from: image) }) { success, _ in
            DispatchQueue.main.async { completion(success ? "已保存到系统相册" : "保存失败，请检查相册权限后重试") }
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
                ScanMask(hole: hole).fill(Color.black.opacity(0.64), style: FillStyle(eoFill: true))
                ScanCorners().stroke(Color.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .frame(width: side, height: side).position(x: hole.midX, y: hole.midY)
                ZStack {
                    LinearGradient(colors: [.clear, QXColor.yellow.opacity(0.53), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(width: side - 4, height: 22)
                        .position(x: side / 2, y: 2 + (side - 4) * lineProgress - 11)
                    LinearGradient(colors: [.clear, QXColor.yellow, Color(red: 1, green: 0xE5 / 255, blue: 0x66 / 255), QXColor.yellow, .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: side - 4, height: 2.4)
                        .position(x: side / 2, y: 2 + (side - 4) * lineProgress)
                }
                .frame(width: side, height: side).clipped().position(x: hole.midX, y: hole.midY)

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
                        scanTool("相册", icon: { ScanAlbumIcon() }) { scanner.pauseAnalysis(); showAlbum = true }
                    }.padding(.bottom, 48)
                }

                VStack(spacing: 7) {
                    Text(albumBusy ? "正在识别图片…" : scanner.hint)
                        .font(.system(size: 14)).foregroundColor(.white)
                    Text(tipSub).font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                }
                .multilineTextAlignment(.center).padding(.horizontal, 30)
                .position(x: geo.size.width / 2, y: hole.maxY + 47)

                if !pendingBikeNo.isEmpty {
                    if resultCollapsed {
                        Button {
                            withAnimation(.easeOut(duration: 0.2)) { resultCollapsed = false }
                            scanner.pauseAnalysis()
                        } label: {
                            Capsule().fill(Color(red: 0xB4 / 255, green: 0xBA / 255, blue: 0xC4 / 255))
                                .frame(width: 40, height: 5).frame(width: 96, height: 28)
                        }
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
                        .padding(.bottom, 12)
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
            withAnimation(.linear(duration: 2.2).repeatForever(autoreverses: false)) { lineProgress = 1 }
        }
        .onDisappear { scanner.stop() }
        .sheet(isPresented: $showAlbum) {
            ImagePicker { image in
                showAlbum = false
                guard let image else {
                    // 取消选图后恢复实时识别，避免相机停在暂停状态。
                    if pendingBikeNo.isEmpty { scanner.resumeAnalysis() }
                    return
                }
                albumBusy = true
                Task {
                    let payload = await scanner.recognize(image); albumBusy = false
                    if let payload {
                        handlePayload(payload)
                    } else {
                        scanner.setHint("没识别到二维码")
                        tipSub = "把二维码截大一点、不要模糊，再试一次"
                        if pendingBikeNo.isEmpty { scanner.resumeAnalysis() }
                    }
                }
            }
        }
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

    private func handlePayload(_ payload: String) {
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
        tipSub = "点下方卡片「确定」"
    }

    private func confirmResult() {
        guard !pendingBikeNo.isEmpty else { return }
        let bikeNo = pendingBikeNo
        UIPasteboard.general.string = bikeNo
        model.inputBikeNo = bikeNo
        Settings.set("pinned_bike", bikeNo)
        scanner.stop()
        dismiss()
        if bikeNo.count == 10 {
            Task { await model.locateBike(number: bikeNo) }
        } else {
            model.statusText = "该编号暂不支持位置直查，可核对后手动操作"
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
            Capsule().fill(Color(red: 0xB4 / 255, green: 0xBA / 255, blue: 0xC4 / 255))
                .frame(width: 40, height: 5).frame(width: 96, height: 28)
                .contentShape(Rectangle()).onTapGesture(perform: onCollapse)
                .gesture(DragGesture(minimumDistance: 12).onEnded { value in
                    if value.translation.height > 12 { onCollapse() }
                })
            Text("识别结果").font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("车牌号：\(bikeNo)").font(.system(size: 13))
                .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            Button("确定", action: onConfirm)
                .font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                .frame(maxWidth: .infinity).frame(height: 50)
                .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 26)).padding(.top, 16)
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 18)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 20))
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
    func path(in rect: CGRect) -> Path {
        Path { path in path.addRect(rect); path.addRect(hole) }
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

struct ImagePicker: UIViewControllerRepresentable {
    var onImage: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController(); picker.sourceType = .photoLibrary; picker.delegate = context.coordinator; return picker
    }
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onImage: onImage) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onImage: (UIImage?) -> Void
        init(onImage: @escaping (UIImage?) -> Void) { self.onImage = onImage }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = info[.editedImage] as? UIImage ?? info[.originalImage] as? UIImage
            picker.dismiss(animated: true) { self.onImage(image) }
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true) { self.onImage(nil) }
        }
    }
}
