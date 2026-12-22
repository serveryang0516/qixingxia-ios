import SwiftUI
import WebKit
import CoreImage.CIFilterBuiltins
import QXCore

// MARK: - 登录

struct LoginSheet: View {

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: AccountSession
    @Environment(\.dismiss) private var dismiss

    @State private var mode = 0
    @State private var username = ""
    @State private var password = ""
    @State private var message = ""
    @State private var busy = false

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("", selection: $mode) {
                    Text("骑行侠账号").tag(0)
                    Text("美团账号").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(12)

                if mode == 0 {
                    accountForm
                } else {
                    MeituanLoginView { cookie in
                        model.applyMeituanCookie(cookie)
                        dismiss()
                    }
                    .overlay(alignment: .bottom) {
                        Text("在下方页面完成美团登录后返回即可")
                            .font(.caption2)
                            .padding(8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 12)
                    }
                }
            }
            .navigationTitle("登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private var accountForm: some View {
        Form {
            Section {
                TextField("用户名（3-32 位字母数字下划线）", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码（至少 8 位）", text: $password)
            }
            if !message.isEmpty {
                Section {
                    Text(message).font(.caption).foregroundColor(.red)
                }
            }
            Section {
                Button {
                    Task {
                        busy = true
                        let result = await account.login(user: username, password: password)
                        busy = false
                        if result.ok {
                            message = "登录成功"
                            _ = await account.validate()
                            dismiss()
                        } else {
                            message = AccountSession.message(for: result.error)
                        }
                    }
                } label: {
                    Text(busy ? "登录中…" : "登录")
                }
                .disabled(busy)

                Button {
                    Task {
                        busy = true
                        let result = await account.register(user: username, password: password)
                        busy = false
                        message = result.ok
                            ? "注册成功，等待管理员开通"
                            : AccountSession.message(for: result.error)
                    }
                } label: {
                    Text("注册")
                }
                .disabled(busy)
            }
            Section {
                Text("账号用于激活客户端；美团账号用于查询车辆与开锁，两者独立。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }
}

/// 美团 H5 登录，登录完成后读取 WKWebsiteDataStore 里的 Cookie
struct MeituanLoginView: UIViewRepresentable {

    var onCookie: (String) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        if let url = URL(string: "https://i.meituan.com/mttouch/page/login") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onCookie: onCookie)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {

        private let onCookie: (String) -> Void

        init(onCookie: @escaping (String) -> Void) {
            self.onCookie = onCookie
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 每次页面加载完成都读一次 Cookie，登录成功后 token 会出现在其中
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                let header = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                guard !header.isEmpty, MeituanApi.pickToken(cookie: header) != "" else { return }
                DispatchQueue.main.async { self.onCookie(header) }
            }
        }
    }
}

// MARK: - 蓝牙

struct BleSheet: View {

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                if !model.lock.bluetoothReady {
                    Text("蓝牙未开启或未授权").foregroundColor(.secondary)
                }
                ForEach(model.lock.devices) { device in
                    Button {
                        dismiss()
                        Task { await model.unlock(bikeNo: device.bikeNo) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.bikeNo).font(.body.weight(.semibold))
                                Text("\(device.brand) · 信号 \(device.rssi) dBm")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "lock.open")
                        }
                    }
                }
            }
            .navigationTitle("附近车锁")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { model.lock.startScan() }
                }
            }
            .onAppear { model.lock.startScan() }
            .onDisappear { model.lock.stopScan() }
        }
    }
}

// MARK: - 账单

struct BillsSheet: View {

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List(model.bills) { bill in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(bill.bikeNo.isEmpty ? "骑行" : bill.bikeNo)
                            .font(.body.weight(.medium))
                        Spacer()
                        Text(String(format: "%.2f 元", bill.fee))
                            .font(.body.weight(.semibold))
                    }
                    Text("\(bill.startTime) → \(bill.endTime)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    if bill.durationSeconds > 0 {
                        Text("时长 \(Int(bill.durationSeconds / 60)) 分钟")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .overlay {
                if model.bills.isEmpty {
                    Text(model.busy ? "加载中…" : "暂无账单")
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("骑行账单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { Task { await model.loadBills() } }
                }
            }
            .task { await model.loadBills() }
        }
    }
}

// MARK: - 设置

struct SettingsSheet: View {

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: AccountSession
    @Environment(\.dismiss) private var dismiss

    @State private var autoLogin = true
    @State private var updateInfo = ""
    @State private var certText = ""
    @State private var showQR = false

    var body: some View {
        NavigationView {
            Form {
                Section("账号") {
                    Toggle("启动时自动校验", isOn: $autoLogin)
                        .onChange(of: autoLogin) { account.autoLogin = $0 }
                    Button("退出骑行侠账号") {
                        account.logout()
                        dismiss()
                    }
                    Button("清除美团登录") {
                        model.meituanToken = ""
                        Settings.set("meituan_token", "")
                    }
                }
                Section("设备") {
                    HStack {
                        Text("设备 ID")
                        Spacer()
                        Text(DeviceInfo.deviceId)
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    HStack {
                        Text("客户端版本")
                        Spacer()
                        Text("\(DeviceInfo.clientVersion)")
                            .foregroundColor(.secondary)
                    }
                    TextField("应用证书摘要", text: $certText)
                        .font(.caption.monospaced())
                        .onSubmit { Settings.set("app_cert", certText) }
                }
                Section("工具") {
                    Button("生成车辆二维码") { showQR = true }
                }
                Section("更新") {
                    Button("检查最新版本") {
                        Task {
                            if let info = await account.checkLatestVersion() {
                                updateInfo = "最新版本 \(info.latestVersion) \(info.versionName)\n\(info.notes)"
                            } else {
                                updateInfo = "检查失败，请稍后再试"
                            }
                        }
                    }
                    if !updateInfo.isEmpty {
                        Text(updateInfo).font(.caption2)
                    }
                    Text("iOS 无法像 Android 那样下载安装包自更新，新版本需要通过 TestFlight 或重新签名安装。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                autoLogin = account.autoLogin
                certText = DeviceInfo.certSha256
            }
            .sheet(isPresented: $showQR) {
                QrCodeSheet()
            }
        }
    }
}

// MARK: - 关于

struct AboutSheet: View {

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("骑行侠 6.60 (271)").font(.title2.weight(.bold))
                    Text("iOS 版由 6.60 Android 源码移植，核心协议、签名与解析逻辑与 Android 端一致。")
                        .font(.subheadline)
                    Divider()
                    Group {
                        Text("功能").font(.headline)
                        Text("• 附近车辆与电量、剩余续航\n• 扫码 / 蓝牙面板开锁\n• 蓝牙还车与停车点校验\n• 骑行计时与费用估算\n• 骑行账单\n• 账号激活与离线凭证")
                    }
                    Divider()
                    Group {
                        Text("说明").font(.headline)
                        Text("""
                        iOS 与 Android 的平台差异已在代码中标注：
                        • 无法获取车锁 MAC，改为按广播车号匹配
                        • 不再内置 OpenCV Caffe 扫码模型，改用 Vision
                        • 无自更新能力，需重新分发
                        """)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    }
                }
                .padding(18)
            }
            .navigationTitle("关于")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 二维码生成

struct QrCodeSheet: View {

    @Environment(\.dismiss) private var dismiss
    @State private var bikeNo = ""

    var body: some View {
        NavigationView {
            VStack(spacing: 18) {
                TextField("10 位车牌号", text: $bikeNo)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal)

                if let image = qrImage {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 240, height: 240)
                    Text("美团 \(bikeNo)")
                        .font(.headline)
                } else {
                    Text("输入车牌号后生成")
                        .foregroundColor(.secondary)
                        .frame(height: 240)
                }
                Spacer()
            }
            .padding(.top, 20)
            .navigationTitle("生成二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    /// mobike 直链，与 Android QrGenDialog 一致
    private var qrImage: UIImage? {
        let digits = bikeNo.filter { $0.isNumber }
        guard digits.count == 10 else { return nil }
        let text = "http://www.mobike.com/download/app.html?b=\(digits)_1"
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - 扫码

struct ScanSheet: View {

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = ScanController()

    var body: some View {
        ZStack {
            CameraPreview(session: scanner.session).ignoresSafeArea()
            VStack {
                HStack {
                    Button {
                        scanner.stop()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 30))
                            .foregroundColor(.white)
                    }
                    Spacer()
                }
                .padding()
                Spacer()
                VStack(spacing: 10) {
                    Text(scanner.hint)
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.5), in: Capsule())
                }
                .padding(.bottom, 40)
            }
        }
        .onAppear {
            scanner.onCode = { payload in
                guard let bikeNo = ScanSheet.parseBikeNo(payload) else {
                    scanner.setHint("不是支持的车锁二维码")
                    return
                }
                scanner.stop()
                dismiss()
                Task { await model.unlock(bikeNo: bikeNo) }
            }
            scanner.start()
        }
        .onDisappear { scanner.stop() }
    }

    /// 兼容三种码：mobike 直链 `b=<车号>_1`、裸 10 位车号、11 位 distId
    static func parseBikeNo(_ payload: String) -> String? {
        if let range = payload.range(of: "b=") {
            let rest = payload[range.upperBound...]
            let digits = rest.prefix { $0.isNumber }
            if digits.count == 10 { return String(digits) }
            if let underscore = rest.firstIndex(of: "_") {
                let value = String(rest[rest.startIndex..<underscore]).filter { $0.isNumber }
                if value.count == 10 { return value }
            }
        }
        let digits = payload.filter { $0.isNumber }
        if digits.count == 10 { return digits }
        if digits.count == 11 {
            let decoded = DistIdDecoder.decode(digits)
            return decoded.isEmpty ? nil : decoded
        }
        return nil
    }
}
