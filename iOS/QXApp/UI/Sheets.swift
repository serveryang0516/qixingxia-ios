import UIKit
import SwiftUI
import WebKit
import Photos
import CoreImage.CIFilterBuiltins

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
                Section {
                    Text(model.lock.bluetoothReady ? model.lock.scanStatus : "蓝牙未开启或未授权")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                ForEach(model.lock.devices) { device in
                    Button {
                        model.inputBikeNo = device.bikeNo
                        Settings.set("pinned_bike", device.bikeNo)
                        if let pin = model.bikes.first(where: { $0.bikeNo == device.bikeNo }) {
                            model.selectBike(pin)
                        }
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.bikeNo).font(.body.weight(.semibold))
                                Text("\(device.brand) · 信号 \(device.rssi) dBm")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if device.battery >= 0 {
                                Label("\(device.battery)%", systemImage: "battery.75")
                                    .font(.caption)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .overlay {
                if model.lock.devices.isEmpty {
                    Text("附近暂无车锁广播\n正在扫描…")
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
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
            .onAppear {
                model.lock.refreshBatteries()
                model.lock.startScan()
            }
            .onDisappear { model.lock.stopScan() }
        }
    }
}

// MARK: - 附近车辆列表与编号直查

struct BikeListSheet: View {

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var locating = false
    @State private var showQR = false
    @State private var qrBikeNo = ""

    private var reference: GeoPoint? {
        if let center = model.mapCenter { return center }
        return model.location.gcj
    }

    private var sortedBikes: [BikePin] {
        model.bikes.sorted { a, b in
            guard let reference else { return a.bikeNo < b.bikeNo }
            return GeoGeometry.distanceMeters(reference, GeoPoint(lat: a.lat, lng: a.lng))
                < GeoGeometry.distanceMeters(reference, GeoPoint(lat: b.lat, lng: b.lng))
        }
    }

    private var filteredBikes: [BikePin] {
        if query.isEmpty { return sortedBikes }
        return sortedBikes.filter { $0.bikeNo.contains(query) || $0.distId.contains(query) }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 8) {
                HStack {
                    TextField("10 位编号直查，或后四位筛选", text: $query)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: query) { value in
                            let digits = String(value.filter { $0.isNumber }.prefix(10))
                            if digits != value { query = digits }
                        }
                    Button(locating ? "查找中" : "定位") { locate() }
                        .disabled(locating || model.busy)
                }
                .padding(.horizontal)

                if !model.searchHistory.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(model.searchHistory, id: \.self) { item in
                                Button(item) {
                                    query = item
                                    locate()
                                }
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color(.systemGray6), in: Capsule())
                                .contextMenu {
                                    Button("删除这条", role: .destructive) {
                                        model.removeSearchHistory(item)
                                    }
                                }
                            }
                            Button("清空") { model.clearSearchHistory() }
                                .font(.caption)
                                .foregroundColor(.red)
                        }
                        .padding(.horizontal)
                    }
                }

                List(filteredBikes) { bike in
                    HStack(spacing: 8) {
                        Button {
                            model.addSearchHistory(bike.bikeNo)
                            model.selectBike(bike, moveMap: true)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(bike.bikeNo.isEmpty ? bike.distId : bike.bikeNo)
                                        .font(.body.weight(.semibold))
                                    if model.bleMap.supports(bikeNo: bike.bikeNo, mac: bike.mac) {
                                        Text("蓝牙")
                                            .font(.caption2)
                                            .foregroundColor(.blue)
                                    }
                                }
                                HStack(spacing: 8) {
                                    if let reference {
                                        Text(String(format: "%.0f 米", GeoGeometry.distanceMeters(
                                            reference, GeoPoint(lat: bike.lat, lng: bike.lng))))
                                    }
                                    if bike.battery >= 0 { Text("电量 \(bike.battery)%") }
                                    if bike.remainMileage >= 0 {
                                        Text(String(format: "续航 %.1f km", bike.remainMileage))
                                    }
                                }
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Button {
                            model.selectBike(bike)
                            Task { await model.ring(bike: bike) }
                        } label: {
                            Image(systemName: "speaker.wave.2")
                        }
                        .disabled(bike.bikeNo.isEmpty || model.busy)
                        Button {
                            qrBikeNo = bike.bikeNo
                            showQR = true
                        } label: {
                            Image(systemName: "qrcode")
                        }
                        .disabled(bike.bikeNo.count != 10)
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if filteredBikes.isEmpty {
                        Text(query.isEmpty ? "暂无附近车辆，请在地图上刷新" : "附近没有匹配车辆")
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.top, 8)
            .navigationTitle("附近车辆 · \(model.bikes.count) 辆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { Task { await model.refreshMapAtCenter() } }
                }
            }
            .sheet(isPresented: $showQR) { QrCodeSheet(initialCode: qrBikeNo) }
        }
    }

    private func locate() {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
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
        if let target = sortedBikes.first(where: { $0.bikeNo.hasSuffix(value) }) {
            model.selectBike(target, moveMap: true)
            dismiss()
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
        NavigationView {
            List {
                Section {
                    HStack {
                        Text(model.unpaidBills.isEmpty
                             ? "暂无待支付账单"
                             : "待支付 \(model.unpaidBills.count) 笔")
                        Spacer()
                        if !model.unpaidBills.isEmpty {
                            Text(String(format: "合计 %.2f 元", model.unpaidTotal))
                                .foregroundColor(.red)
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                }
                ForEach(model.bills) { bill in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(bill.bikeNo.isEmpty ? "车号未知" : bill.bikeNo)
                                .font(.body.weight(.medium))
                            Spacer()
                            Text(String(format: "%@%.2f 元",
                                        !bill.paid && bill.estimated ? "≈" : "",
                                        bill.paid ? bill.fee : bill.due))
                                .font(.body.weight(.semibold))
                                .foregroundColor(bill.paid ? .primary : .red)
                            if bill.paid {
                                statusTag("已支付", color: .green)
                            } else if bill.settling {
                                statusTag("结算中", color: .orange)
                            }
                        }
                        Text("\(displayTime(bill.startTime, milliseconds: bill.startMs)) → \(displayTime(bill.endTime, milliseconds: bill.endMs))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        HStack {
                            if bill.durationSeconds > 0 {
                                Text("时长 \(Int(bill.durationSeconds) / 60) 分 \(Int(bill.durationSeconds) % 60) 秒")
                            }
                            if bill.distanceMeters > 0 {
                                Text(String(format: "%.1f km", bill.distanceMeters / 1000))
                            }
                        }
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        if !bill.desc.isEmpty {
                            Text(bill.desc).font(.caption2).foregroundColor(.secondary)
                        }
                        if !bill.paid && bill.due > 0.005 {
                            Button("去支付") { model.openPayment(for: bill) }
                                .buttonStyle(.borderedProminent)
                                .tint(Color(red: 1.0, green: 0.78, blue: 0.0))
                                .foregroundColor(.black)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            .overlay {
                if model.bills.isEmpty {
                    Text(model.billsRefreshing ? "加载中…" :
                            (model.meituanToken.isEmpty ? "登录美团后同步实时账单" : "暂无账单"))
                        .foregroundColor(.secondary)
                }
            }
            .refreshable { await model.loadBills() }
            .navigationTitle("历史账单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if model.billsRefreshing {
                        ProgressView()
                    } else {
                        Button("刷新") { Task { await model.loadBills() } }
                    }
                }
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
    }

    private func statusTag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundColor(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func displayTime(_ value: String, milliseconds: Double) -> String {
        if !value.isEmpty, Double(value) == nil { return value }
        guard milliseconds > 0 else { return value.isEmpty ? "时间未知" : value }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: milliseconds / 1000))
    }
}

// MARK: - 运行日志

struct LogSheet: View {

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationView {
            VStack {
                ScrollView {
                    Text(model.logs.isEmpty ? "暂无日志" : model.logs.joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding()
                }
                .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 12))
                .padding()
                HStack {
                    Button("清空") {
                        model.clearLogs()
                        copied = false
                    }
                    .foregroundColor(.red)
                    Spacer()
                    Button(copied ? "已复制" : "复制全部日志") {
                        UIPasteboard.general.string = model.logs.joined(separator: "\n")
                        copied = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 1.0, green: 0.78, blue: 0.0))
                    .foregroundColor(.black)
                    .disabled(model.logs.isEmpty)
                }
                .padding(.horizontal)
                .padding(.bottom)
            }
            .navigationTitle("运行日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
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
    @State private var showLog = false
    @State private var showAbout = false
    @State private var showBills = false

    var body: some View {
        NavigationView {
            Form {
                Section("账号") {
                    Toggle("启动时自动校验", isOn: $autoLogin)
                        .onChange(of: autoLogin) { account.autoLogin = $0 }
                    if account.expiresAt > 0 {
                        HStack {
                            Text("账号有效期")
                            Spacer()
                            Text(Date(timeIntervalSince1970: TimeInterval(account.expiresAt) / 1000), style: .date)
                                .foregroundColor(.secondary)
                        }
                    }
                    Button("退出骑行侠账号", role: .destructive) {
                        account.logout()
                        dismiss()
                    }
                    Button("清除美团登录", role: .destructive) { model.clearMeituanLogin() }
                }
                Section("还车点") {
                    Toggle("红点锁定", isOn: Binding(
                        get: { model.dropLocked },
                        set: { model.setDropLocked($0) }
                    ))
                    Text(model.dropLocked ? "已锁定，可以还车" : "已解锁，可在地图上拖动红点到 P 点")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Button("把红点放到最近 P 点中心") {
                        guard let coordinate = model.location.gcj else {
                            model.statusText = "等待定位"
                            return
                        }
                        let point = GeoPoint(lat: coordinate.lat, lng: coordinate.lng)
                        if let center = GeoGeometry.nearestParkingCenter(point, fences: model.fences) {
                            model.updateDropPoint(center)
                            model.focusPoint = center
                            model.focusVersion += 1
                        } else {
                            model.statusText = "附近暂无 P 点数据"
                        }
                    }
                }
                Section("蓝牙车辆数据") {
                    Toggle("每天自动上传真实扫描记录", isOn: $model.bleUploadEnabled)
                    Button("立即上传 \(model.bleMap.seenPairs().count) 条记录") {
                        Task { await model.uploadBleSeen() }
                    }
                    Button("从云端更新并合并车辆数据") {
                        Task { await model.refreshBleVehicles() }
                    }
                }
                Section("工具") {
                    Button("生成车辆二维码") { showQR = true }
                    Button("历史账单") { showBills = true }
                    Button("运行日志（查看 / 复制）") { showLog = true }
                    Button("关于骑行侠") { showAbout = true }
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
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .onAppear {
                autoLogin = account.autoLogin
                certText = DeviceInfo.certSha256
            }
            .sheet(isPresented: $showQR) { QrCodeSheet() }
            .sheet(isPresented: $showLog) { LogSheet() }
            .sheet(isPresented: $showAbout) { AboutSheet() }
            .sheet(isPresented: $showBills) { BillsSheet() }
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
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("关于骑行侠")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.yellow.opacity(0.35), in: Capsule())
                    Text("骑行侠").font(.largeTitle.weight(.bold))
                    Text("v6.60 稳定版（271）").font(.title3.weight(.semibold))
                    Text("美团电单车工具：扫码找车、开锁骑行、账单查询，一屏看清。")
                        .font(.subheadline)
                    Group {
                        metaRow("应用包名", DeviceInfo.bundleId)
                        metaRow("系统", "iOS 15.0+")
                        metaRow("版本类型", "稳定版")
                        metaRow("制作者", "Mr.zhang")
                    }
                    Button("检查更新") {
                        Task {
                            if let info = await account.checkLatestVersion() {
                                updateInfo = "最新版本 \(info.latestVersion) \(info.versionName)\n\(info.notes)"
                            } else {
                                updateInfo = "检查失败，请稍后再试"
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 1.0, green: 0.78, blue: 0.0))
                    .foregroundColor(.black)
                    if !updateInfo.isEmpty { Text(updateInfo).font(.caption) }

                    featureSection("扫码用车", [
                        "扫美团电单车二维码自动识别车牌号",
                        "支持手动输入编号、相册二维码与手电筒",
                        "可把 10 位编号生成美团样式二维码并保存"
                    ])
                    featureSection("开锁与骑行", [
                        "远程与蓝牙辅助开锁，实时对齐服务端计时",
                        "临时锁车 / 开锁继续骑行，重启后恢复临停状态",
                        "官方还车链路，物理关锁确认后自动结算并写入账单"
                    ])
                    featureSection("地图找车", [
                        "附近车辆编号、电量、距离、续航与 P 点围栏",
                        "标准 / 卫星图层、GPS 定位、车辆列表检索与编号直查",
                        "可锁定还车红点、禁停区提醒和找车罗盘"
                    ])
                    featureSection("蓝牙找车", [
                        "扫描车辆广播，显示电量与信号强度",
                        "保存真实扫描记录，支持云端合并和手动 / 每日上传"
                    ])
                    featureSection("账单", [
                        "服务端历史账单，打开后自动 / 手动刷新",
                        "待支付笔数与合计金额，结算中金额标注估算",
                        "去支付直达美团对应订单或骑行订单页"
                    ])

                    if let image = UIImage(named: "reward_qr") {
                        Text("赞赏支持").font(.headline)
                        Text("如果这个工具帮到你，可以长按下面的赞赏码保存到相册，扫码请作者喝杯水。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 240)
                            .onLongPressGesture { saveReward(image) }
                        Text("长按赞赏码保存到相册")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    if !saveMessage.isEmpty {
                        Text(saveMessage).font(.caption).foregroundColor(.secondary)
                    }
                    Divider()
                    Text("平台说明：iOS 无法读取外设真实 MAC，改为按广播车号匹配；扫码使用 Vision 而非 OpenCV Caffe；不提供 APK 自更新。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .padding(20)
            }
            .background(Color(red: 1.0, green: 0.98, blue: 0.9).opacity(0.5))
            .navigationTitle("关于")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
    }

    private func metaRow(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).foregroundColor(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.caption)
    }

    private func featureSection(_ title: String, _ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ForEach(items, id: \.self) { item in
                Text("· \(item)").font(.footnote).foregroundColor(.secondary)
            }
        }
    }

    private func saveReward(_ image: UIImage) {
        PhotoSaver.save(image) { message in saveMessage = message }
    }
}

// MARK: - 二维码生成

struct QrCodeSheet: View {

    @Environment(\.dismiss) private var dismiss
    @State private var bikeNo: String
    @State private var saveMessage = ""
    private let direct: Bool

    init(initialCode: String = "") {
        let digits = initialCode.filter { $0.isNumber }
        _bikeNo = State(initialValue: digits)
        direct = digits.count == 10
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 18) {
                if !direct {
                    TextField("10 位车牌号", text: $bikeNo)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .padding(.horizontal)
                        .onChange(of: bikeNo) { value in
                            let digits = String(value.filter { $0.isNumber }.prefix(10))
                            if digits != value { bikeNo = digits }
                            saveMessage = ""
                        }
                }
                if let image = qrImage {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 240, height: 240)
                    Text("美团 \(bikeNo)").font(.headline)
                    Button("保存到相册") {
                        if let export = exportImage {
                            PhotoSaver.save(export) { saveMessage = $0 }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 1.0, green: 0.78, blue: 0.0))
                    .foregroundColor(.black)
                } else {
                    Text("请输入 10 位数字编号，生成内容与车身二维码一致")
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                        .frame(height: 240)
                        .padding(.horizontal)
                }
                if !saveMessage.isEmpty {
                    Text(saveMessage).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(.top, 20)
            .navigationTitle(direct ? "车辆二维码" : "生成二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
    }

    /// mobike 直链，与 Android QrGenDialog 一致。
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

    /// 导出图包含白底、二维码与底部「美团 编号」，与 Android 保存结果一致。
    private var exportImage: UIImage? {
        guard let qrImage else { return nil }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 680, height: 790))
        return renderer.image { context in
            UIColor.white.setFill()
            context.cgContext.fill(CGRect(x: 0, y: 0, width: 680, height: 790))
            qrImage.draw(in: CGRect(x: 20, y: 10, width: 640, height: 640))
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 52),
                .foregroundColor: UIColor.darkGray,
                .paragraphStyle: paragraph
            ]
            "美团  \(bikeNo)".draw(in: CGRect(x: 20, y: 675, width: 640, height: 80),
                                   withAttributes: attributes)
        }
    }
}

enum PhotoSaver {
    static func save(_ image: UIImage, completion: @escaping (String) -> Void) {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in save(image, completion: completion) }
            return
        }
        guard status == .authorized || status == .limited else {
            DispatchQueue.main.async { completion("请先在系统设置中允许添加照片") }
            return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }) { success, _ in
            DispatchQueue.main.async {
                completion(success ? "已保存到系统相册" : "保存失败，请检查相册权限后重试")
            }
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

    var body: some View {
        ZStack {
            CameraPreview(session: scanner.session).ignoresSafeArea()
            Color.black.opacity(0.12).ignoresSafeArea()
            RoundedRectangle(cornerRadius: 18)
                .stroke(Color.yellow, lineWidth: 2)
                .frame(width: 250, height: 250)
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
                    Text("扫一扫").font(.headline).foregroundColor(.white)
                    Spacer()
                    Color.clear.frame(width: 30, height: 30)
                }
                .padding()
                Spacer()
                VStack(spacing: 14) {
                    Text(albumBusy ? "正在识别相册图片…" : scanner.hint)
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.5), in: Capsule())
                    HStack(spacing: 34) {
                        scanTool(scanner.torchOn ? "关闭手电" : "手电筒",
                                 scanner.torchOn ? "flashlight.on.fill" : "flashlight.off.fill") {
                            scanner.toggleTorch()
                        }
                        scanTool("相册", "photo.on.rectangle") { showAlbum = true }
                        scanTool("输编号", "keyboard") {
                            dismiss()
                        }
                    }
                    .padding(.bottom, 20)
                }
                .padding(.bottom, 24)
            }
        }
        .onAppear {
            scanner.onCode = { handlePayload($0) }
            scanner.start()
        }
        .onDisappear { scanner.stop() }
        .sheet(isPresented: $showAlbum) {
            ImagePicker { image in
                showAlbum = false
                guard let image else { return }
                albumBusy = true
                Task {
                    let payload = await scanner.recognize(image)
                    albumBusy = false
                    if let payload {
                        handlePayload(payload)
                    } else {
                        scanner.setHint("未识别到二维码，请换一张更清晰的截图")
                    }
                }
            }
        }
    }

    private func scanTool(_ title: String, _ icon: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 23))
                Text(title).font(.caption)
            }
            .foregroundColor(.white)
        }
    }

    private func handlePayload(_ payload: String) {
        guard let bikeNo = ScanSheet.parseBikeNo(payload) else {
            scanner.setHint("不是支持的车锁二维码")
            return
        }
        scanner.stop()
        dismiss()
        Task { await model.unlock(bikeNo: bikeNo) }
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

/// iOS 15 兼容的系统图片选择器，用于识别相册里的二维码截图。
struct ImagePicker: UIViewControllerRepresentable {

    var onImage: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onImage: onImage) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onImage: (UIImage?) -> Void

        init(onImage: @escaping (UIImage?) -> Void) { self.onImage = onImage }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = info[.editedImage] as? UIImage ?? info[.originalImage] as? UIImage
            picker.dismiss(animated: true) { self.onImage(image) }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true) { self.onImage(nil) }
        }
    }
}
