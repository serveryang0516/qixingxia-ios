import SwiftUI
import UIKit

enum AppSheet: String, Identifiable {
    case accountLogin, accountInfo, login, ble, bikeList, bills, settings, about, qr, log, scan
    var id: String { rawValue }
}

enum QXColor {
    static let yellow = Color(red: 1, green: 0.82, blue: 0)
    static let text = Color(red: 0x1F / 255, green: 0x21 / 255, blue: 0x29 / 255)
    static let sub = Color(red: 0x97 / 255, green: 0x9A / 255, blue: 0xA3 / 255)
    static let line = Color(red: 0xEF / 255, green: 0xF0 / 255, blue: 0xF2 / 255)
    static let row = Color(red: 0xF7 / 255, green: 0xF8 / 255, blue: 0xFA / 255)
    static let green = Color(red: 0x12 / 255, green: 0xB7 / 255, blue: 0x6A / 255)
    static let red = Color(red: 0xE5 / 255, green: 0x48 / 255, blue: 0x4D / 255)
    static let orange = Color(red: 0xF2 / 255, green: 0x71 / 255, blue: 0x1C / 255)
    static let blue = Color(red: 0x0A / 255, green: 0x84 / 255, blue: 1)
    /// 统一描边色：与 Android Fx.edge 的 0xFFE3E5E9 一致
    static let edge = Color(red: 0xE3 / 255, green: 0xE5 / 255, blue: 0xE9 / 255)
}

extension View {
    /// 与 Android Fx.edge 一致：1dp 浅灰描边，弹窗卡片、按钮、输入框、功能框统一复用
    func qxEdge(_ radius: CGFloat) -> some View {
        overlay(RoundedRectangle(cornerRadius: radius).stroke(QXColor.edge, lineWidth: 1))
    }
}

/// 与 Android 各弹窗一致的窗口宽度：
/// 竖屏 `sw * ratio`（380 只是超大屏兜底），横屏统一 `min(sw * 0.72, 560)`
/// —— 安卓每处都是 `land ? Math.min((int)(sw*0.72f), dp(560)) : (int)(sw*ratio)`。
func qxDialogWidth(portraitRatio: CGFloat, portraitCap: CGFloat = 380) -> CGFloat {
    let screen = UIScreen.main.bounds
    if screen.width > screen.height { return min(screen.width * 0.72, 560) }
    return min(screen.width * portraitRatio, portraitCap)
}

struct MainView: View {

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: AccountSession
    @State private var sheet: AppSheet?
    @State private var confirmReturnOutsideParking = false
    @State private var showBikeInput = false
    @State private var panelCollapsed = false
    @State private var headerHidden = false
    @State private var crosshairVersion = 0
    @State private var toastText = ""
    @State private var notice: QXNotice?
    @State private var pendingAccountLogin = false
    @State private var headerAutoHideTask: DispatchWorkItem?
    @State private var topBarHeight: CGFloat = 64
    /// 横屏（iPhone 旋转后高度紧凑）走一套更省空间的间距
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var compactHeight: Bool { verticalSizeClass == .compact }

    var body: some View {
        ZStack {
            AppMapView(
                userPoint: model.location.gcj,
                bikes: model.bikes,
                fences: model.fences,
                // 用预计算列表，避免每帧对上千辆车逐个加锁查询蓝牙证据。
                bleBikes: model.bleVisibleList,
                bikeRenderVersion: model.bikeRenderVersion,
                selectedDistId: model.selectedBike?.distId,
                dropPoint: model.dropPoint,
                dropLocked: model.dropLocked,
                satellite: model.satellite,
                focusPoint: model.focusPoint,
                focusVersion: model.focusVersion,
                focusFollowGPS: model.focusFollowGPS,
                crosshairVersion: crosshairVersion,
                onSelectBike: { bike, userPicked in
                    // 与 Android OnBikeClick 一致：罗盘开启时点地图车辆走服务端编号直查，
                    // 只认 10 位车号，不再单纯切换选中。
                    if userPicked, model.compassEnabled {
                        let number = bike.bikeNo.count == 10 ? bike.bikeNo : bike.distId
                        guard number.count == 10, number.isASCIIDigits else {
                            model.setStatus("该车没有可用于直查的 10 位编号", .normal)
                            return
                        }
                        model.log("罗盘地图点选 \(number)，查询当前位置")
                        Task { _ = await model.locateBike(number: number) }
                        return
                    }
                    if userPicked {
                        model.selectBike(bike)
                    } else {
                        model.autoSelectBike(bike)
                    }
                },
                onDropMoved: { model.updateDropPoint($0) },
                onMapCenter: { model.mapCenterDidChange($0) },
                onMapMetrics: { zoom, width, height in
                    model.mapZoom = zoom
                    model.mapWidth = width
                    model.mapHeight = height
                },
                onNoBikeAtCrosshair: { model.setStatus("准星附近没有车辆，拖动地图再试", .error) },
                onMapTouched: { model.mapTouchedByUser() },
                // 与 Android enableTapToPlaceDrop 一致：点地图只写日志提示，不移动还车点
                onMapTapped: { model.log("点地图不移动还车点，可直接拖动红点") },
                onLog: { model.log($0) }
            )
            .ignoresSafeArea()

            // 与 Android MainActivity:2153 一致：地图起不来时给一块占位文案，而不是空白。
            // 安卓原文指向 /sdcard/Download/biketool_crash.txt，iOS 没有这个路径，
            // 改成说明 Key 配置问题（iOS 上地图初始化失败的唯一原因就是 Key 缺失）。
            if mapKeyMissing {
                Text("地图初始化失败\n请检查高德 Key 配置后重启应用")
                    .font(.system(size: 13))
                    .foregroundColor(QXColor.sub)
                    .multilineTextAlignment(.center)
                    .padding(24)
            }

            Button { crosshairVersion += 1 } label: {
                CrosshairPin()
                    .frame(width: 20, height: 20)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(QXPressStyle())
            .accessibilityLabel("选择准星附近车辆")

            VStack(spacing: 0) {
                Group {
                    if !headerHidden {
                        topBar
                            .padding(.top, compactHeight ? 2 : 6)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    } else {
                        // 与 Android headerPuller 一致：64×26 的热区里只有一条 40×5 的灰横条，
                        // 点一下或下拉都能把顶栏拉回来。
                        // 这里不用 Button：Button 的点击手势和挂在它身上的 DragGesture 会抢同一个
                        // 手势竞技场，结果是点不动、也拉不动；换成 contentShape 撑满热区的点击 +
                        // simultaneousGesture 下拉，两种操作互不影响。
                        Capsule()
                            .fill(Color(red: 0xB4 / 255, green: 0xBA / 255, blue: 0xC4 / 255))
                            .frame(width: 40, height: 5)
                            .frame(width: 64, height: 26)
                            // 不撑满 contentShape 的话，只有那 5pt 细条能点到
                            .contentShape(Rectangle())
                            .onTapGesture { showHeaderTemporarily() }
                            .simultaneousGesture(headerPullGesture)
                            // 与 Android applyOrientationLayout:5429-5435 一致：
                            // 竖屏居中、顶到状态栏 + 6；横屏靠左 12、顶到状态栏 + 13
                            .frame(maxWidth: .infinity, alignment: compactHeight ? .leading : .center)
                            .padding(.leading, compactHeight ? 1 : 0)
                            .padding(.top, compactHeight ? 13 : 6)
                    }
                }
                // 顶部黄卡高度会随文案换行变化，量出来给右侧菜单栏留位，避免两者重叠
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: TopEdgeHeightKey.self, value: proxy.size.height)
                })
                .onPreferenceChange(TopEdgeHeightKey.self) { topBarHeight = $0 }
                // 与 Android topLp.setMargins(dp(11), 状态栏+6, dp(11), 0) 一致：黄卡左右各留 11
                .padding(.horizontal, 11)
                Spacer()
            }

            VStack(spacing: 0) {
                if compactHeight {
                    // 与 Android 横屏一致：菜单栏改成顶部居中的横排（顶部 = 状态栏 + 6），
                    // 罗盘卡片缩到 148 并下移到状态栏 + 56（applyOrientationLayout:5439）
                    ZStack(alignment: .top) {
                        HStack {
                            if model.compassEnabled, model.findTarget != nil {
                                compassCard.padding(.top, 50)
                            }
                            Spacer()
                        }
                        mapRail(landscape: true)
                    }
                    .padding(.top, QXScreenInsets.top + 6)
                    Spacer()
                } else {
                    HStack {
                        if model.compassEnabled, model.findTarget != nil { compassCard }
                        Spacer()
                        mapRail
                    }
                    .padding(.top, max(70, topBarHeight + 10))
                    Spacer()
                }
            }
            // 与 Android 一致：横竖屏左右留白都是 12（罗盘 compassLp leftMargin = dp(12)）
            .padding(.horizontal, 12)

            // 与 Android 一致：卡片底边距屏幕底边 10dp（cardLp.bottomMargin = dp(10)）。
            // 安卓窗口铺满整屏，卡片就是贴着屏幕底边 10dp；iOS 同样越过底部安全区，
            // 否则卡片会被 home indicator 顶高 34pt，看起来比安卓高一截。
            bottomOverlay
                .ignoresSafeArea(edges: .bottom)

            if !toastText.isEmpty {
                Text(toastText)
                    // Android 走系统 Toast（正文 14sp / 左右 16dp / 上下 10dp）
                    .font(.system(size: 14))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal, 28)
                    .padding(.bottom, panelCollapsed ? 74 : 40)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
            }

            if showBikeInput {
                BikeInputDialog(isPresented: $showBikeInput, initialValue: model.inputBikeNo) { value in
                    model.inputBikeNo = value
                    Settings.set("pinned_bike", value)
                    // 与 Android 手动输入弹窗的确定按钮一致：写一条运行日志
                    model.log("手动输入编号 \(value)")
                }
            }

            if let notice {
                MeituanConfirmDialog(title: notice.title, message: notice.message,
                                     primary: "知道了", secondary: nil,
                                     onPrimary: { self.notice = nil }, onSecondary: {})
            }

            if confirmReturnOutsideParking {
                MeituanConfirmDialog(title: "还车点不在 P 点内", message: returnOutsideMessage,
                                     primary: "仍然还车", secondary: "取消",
                                     onPrimary: {
                    confirmReturnOutsideParking = false
                    model.log("用户确认：红点不在 P 点内仍继续还车")
                    requestReturn(confirmedOutsideParking: true)
                }, onSecondary: { confirmReturnOutsideParking = false })
            }

            if let bill = model.lastSettlement {
                MeituanConfirmDialog(title: "骑行结算", message: settlementText(bill),
                                     primary: bill.due > 0.005 ? "打开美团支付" : "知道了",
                                     secondary: bill.due > 0.005 ? "稍后支付" : nil,
                                     onPrimary: {
                    if bill.due > 0.005 { model.openPayment(for: bill) }
                    model.lastSettlement = nil
                }, onSecondary: { model.lastSettlement = nil })
            }

            if let failure = model.returnFailure {
                MeituanConfirmDialog(title: "还车未完成", message: failure.message,
                                     primary: "重试还车", secondary: "知道了",
                                     onPrimary: {
                    model.returnFailure = nil
                    Task { await model.returnBike() }
                }, onSecondary: { model.returnFailure = nil })
            }

            if model.meituanInstallPrompt {
                MeituanConfirmDialog(title: "未安装美团",
                                     message: "支付必须在美团 App 内完成。当前手机没有安装美团，浏览器里的订单页没有支付入口。\n\n装好美团后回到骑行侠，点「支付上笔订单后，继续骑行」即可。",
                                     primary: "去应用商店", secondary: "知道了",
                                     secondaryFirst: true,
                                     onPrimary: {
                    model.meituanInstallPrompt = false
                    model.openMeituanInstall()
                }, onSecondary: { model.meituanInstallPrompt = false })
            }

            if let prompt = model.updatePrompt {
                UpdatePromptDialog(
                    title: "发现新版本 \(prompt.name)（\(prompt.latest)）",
                    message: (prompt.notes.isEmpty ? "" : prompt.notes + "\n\n")
                        + (prompt.manual
                           // 服务端下发的更新地址是安卓安装包，iOS 不能拿它安装，只提示去原渠道取包
                           ? "请回到你安装时使用的分发渠道获取新版本安装包，覆盖安装即可，不需要退出账号。"
                           : "点「稍后」下次启动再提醒；点「忽略此版本」不再自动提示。"),
                    onLater: { model.dismissUpdatePrompt(ignore: false) },
                    onIgnore: { model.dismissUpdatePrompt(ignore: true) })
            }
        }
        // 与 Android Fx.press 一致：安卓给几乎所有可点控件都挂了「按下 0.94/0.72 + 震感」，
        // 这里在根节点统一挂一次 ButtonStyle，靠环境传播到子视图与各弹窗，
        // 局部再写 QXPressStyle 时以局部为准，重复挂不会叠加。
        .buttonStyle(QXPressStyle())
        .task { model.bootstrap() }
        .onAppear {
            // 与 Android 一致：已登录时顶栏首次布局后立即收起，不再停留 2.5 秒。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if account.hasLocalAccount, !headerHidden {
                    withAnimation(.easeOut(duration: 0.2)) { headerHidden = true }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            model.resume()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            // 与 Android onPause 一致：后台停掉轮询与采样
            model.suspend()
        }
        .onChange(of: account.hasLocalAccount) { active in
            // 与 Android setAccountActive 一致：账号失效时把顶栏拉回来（账号入口要可见），
            // 账号变成在线时如果顶栏还开着，2.5 秒后自动收起。
            if !active, headerHidden {
                showHeaderTemporarily()
            } else if active, !headerHidden {
                headerAutoHideTask?.cancel()
                let task = DispatchWorkItem {
                    withAnimation(.easeOut(duration: 0.2)) { headerHidden = true }
                }
                headerAutoHideTask = task
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: task)
            }
        }
        .onChange(of: model.statusText) { value in
            presentStatusToast(value)
        }
        .onChange(of: model.toast) { item in
            guard let item else { return }
            model.toast = nil
            showToastBubble(item.text, seconds: item.seconds)
        }
        .onChange(of: model.accountLoginRequested) { requested in
            guard requested else { return }
            model.accountLoginRequested = false
            if sheet == nil {
                sheet = .accountLogin
            } else if sheet == .accountLogin {
                // 登录页已经在展示，重复弹会把用户输入清掉。
            } else {
                // 已有面板在展示时直接换 item 会被吞掉：先关掉当前面板，关闭后再补弹登录页。
                pendingAccountLogin = true
                sheet = nil
            }
        }
        .fullScreenCover(item: $sheet, onDismiss: {
            guard pendingAccountLogin else { return }
            pendingAccountLogin = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                if sheet == nil { sheet = .accountLogin }
            }
        }) { item in sheetContent(item) }
        // 与 Android showNeedLogin 一致：没有美团 token 时点开锁先弹自绘的「请先登录」白卡
        if model.needLoginPrompt {
            NeedLoginDialog(onGo: {
                model.needLoginPrompt = false
                sheet = .login
            }, onCancel: { model.needLoginPrompt = false })
        }
    }

    /// 高德 Key 是否缺失：用来复刻 Android 地图初始化失败时的占位文案
    private var mapKeyMissing: Bool {
        let key = Bundle.main.object(forInfoDictionaryKey: "AMapApiKey") as? String
        return (key ?? "").isEmpty
    }

    private var topBar: some View {
        // 安卓 topBar 是一行四个控件，宽度不够时 titleCol（weight=1）会被压成 0 宽，
        // 标题就只剩一两个字竖着露出来。这里拆成两行：第一行标题 + 账号入口，
        // 第二行状态灯独占整行宽度，两边都完整显示。
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("骑行侠")
                        .font(.system(size: 17, weight: .bold))
                        .lineLimit(1)
                    Text("美团电单车 · 扫码用车")
                        .font(.system(size: 10))
                        .foregroundColor(QXColor.text.opacity(0.7))
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(3)

                Spacer(minLength: 8)

                // Android tvAccount：11sp bold，单行，最大宽度 78dp
                Button {
                    model.accountLoginPassive = false
                    sheet = account.hasLocalAccount ? .accountInfo : .accountLogin
                } label: {
                    Text(account.hasLocalAccount
                         ? (account.username.isEmpty ? "账号在线" : account.username)
                         : "账号登录")
                        .font(.system(size: 11, weight: .bold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 78)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14)
                }
                .padding(.trailing, 6)
                .layoutPriority(2)

                Button { sheet = .login } label: {
                    Text(model.meituanToken.isEmpty ? "登录账户" : "已登录")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(model.meituanToken.isEmpty ? QXColor.text : QXColor.green)
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14)).qxEdge(14)
                }
                .disabled(!account.hasLocalAccount)
                .layoutPriority(2)
            }

            // Android tvState：11sp，整行宽度
            Button { model.resume() } label: {
                Text("● \(model.statusText)")
                    .font(.system(size: 11))
                    .foregroundColor(statusColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(!account.hasLocalAccount)
        }
        .foregroundColor(QXColor.text)
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(QXColor.edge, lineWidth: 1))
        .padding(.horizontal, 11)
        .gesture(headerGesture)
    }

    /// 顶部状态灯是单行、约 110pt 宽（与 Android tvState 同位置）。
    /// 安卓遇到长文案是另外用 Fx.toast 完整弹出的，这里同样：
    /// 灯里放不下的文案用底部气泡完整显示，不再只剩半句。
    private func presentStatusToast(_ value: String) {
        guard !value.isEmpty else { return }
        let width = (value as NSString)
            .size(withAttributes: [.font: UIFont.systemFont(ofSize: 11)]).width
        // 110pt 减去灯里 "● " 前缀约 14pt
        guard width > 96 else { return }
        showToastBubble(value)
    }

    private func showToastBubble(_ text: String, seconds: Double = 2.4) {
        toastText = text
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            if toastText == text { toastText = "" }
        }
    }

    private var headerGesture: some Gesture {
        DragGesture(minimumDistance: 12).onEnded { value in
            if value.translation.height < -12 {
                headerAutoHideTask?.cancel()
                withAnimation(.easeOut(duration: 0.2)) { headerHidden = true }
            }
        }
    }

    private var headerPullGesture: some Gesture {
        DragGesture(minimumDistance: 6).onEnded { value in
            if value.translation.height > 6 { showHeaderTemporarily() }
        }
    }

    /// 与 Android 一致：手动拉回顶栏后 4 秒自动收回
    private func showHeaderTemporarily() {
        withAnimation(.easeOut(duration: 0.2)) { headerHidden = false }
        headerAutoHideTask?.cancel()
        let task = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.2)) { headerHidden = true }
        }
        headerAutoHideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: task)
    }

    private var mapRail: some View { mapRail(landscape: false) }

    /// 与 Android applyOrientationLayout 一致：竖屏是右侧 58 宽竖排，
    /// 横屏改成顶部居中横排（高 40、每格 44 宽、11 号字、1×20 竖分隔线）。
    private func mapRail(landscape: Bool) -> some View {
        Group {
            if landscape {
                HStack(spacing: 0) { railItems(landscape: true) }
            } else {
                VStack(spacing: 0) { railItems(landscape: false) }
            }
        }
        // 与 Android applyAccountGate 一致：未登录时只把各项压到 0.45，
        // 白色胶囊底不变淡（安卓逐项 setAlpha，没动 rail 背景）
        .opacity(account.hasLocalAccount ? 1 : 0.45)
        .disabled(!account.hasLocalAccount)
        // 与 Android 一致：rail 内边距横竖屏都是 左右 3 / 上下 5（applyOrientationLayout 不改 padding）
        .padding(.horizontal, 3)
        .padding(.vertical, 5)
        .frame(width: landscape ? nil : 58)
        .frame(height: landscape ? 40 : nil)
        .background(Color.white.opacity(0.97), in: RoundedRectangle(cornerRadius: 22))
        .qxEdge(22)
    }

    @ViewBuilder
    private func railItems(landscape: Bool) -> some View {
            railButton("P点", landscape: landscape) {
                // 与 Android loadFencesManual 一致：无 Token / 无进行中订单都不发请求
                // Android 这两句走 setMapState（底部「地图：xxx」），不进顶部 tvState
                guard !model.meituanToken.isEmpty else {
                    model.setMapState("地图：无 Token，无法查停车点")
                    model.log("请先获取 Token 再刷新 P 点")
                    return
                }
                guard !model.currentOrderId.isEmpty else {
                    model.setMapState("地图：需有进行中订单才能查停车点")
                    model.log("P 点查询需要活跃订单，请先开锁")
                    return
                }
                model.log("手动刷新 P 点…")
                model.setMapState("地图：正在刷新 P 点…")
                Task {
                    let refreshed = await model.refreshFences(at: nil, force: true)
                    model.setMapState(refreshed ? "地图：P 点已刷新" : "地图：未获取到最新 P 点，已保留现有围栏")
                }
            }
            railDivider(landscape: landscape)
            railButton("图层", landscape: landscape) {
                model.satellite.toggle()
                Settings.set("map_satellite", model.satellite)
                // 与 Android toggleLayer 一致：切换后写一条运行日志
                model.log(model.satellite ? "切换到卫星图" : "切换到标准图")
            }
            railDivider(landscape: landscape)
            railButton("罗盘", active: model.compassEnabled, landscape: landscape) { model.toggleCompass() }
            railDivider(landscape: landscape)
            railButton("列表", landscape: landscape) { sheet = .bikeList }
            railDivider(landscape: landscape)
            railButton("蓝牙", landscape: landscape) {
                // 与 Android btnBle 一致：蓝牙没开/没授权就直接拦在入口，不打开蓝牙列表
                guard model.lock.bluetoothReady else {
                    model.statusText = model.lock.bluetoothStateMessage
                    model.log("蓝牙未开启，已拦截蓝牙列表入口")
                    return
                }
                sheet = .ble
            }
            .disabled(model.payBlocked)
            // 与 Android applyPayBlockUi 一致：未支付时蓝牙入口同样置灰到 0.45
            .opacity(model.payBlocked ? 0.45 : 1)
            railDivider(landscape: landscape)
            railButton("设置", landscape: landscape) { sheet = .settings }
            railDivider(landscape: landscape)
            railButton("账单", landscape: landscape) { sheet = .bills }
    }

    private func railDivider(landscape: Bool) -> some View {
        Rectangle()
            .fill(Color.black.opacity(0.07))
            .frame(width: landscape ? 1 : nil, height: landscape ? 20 : 1)
            .padding(.horizontal, landscape ? 1 : 12)
            .padding(.vertical, landscape ? 0 : 2)
    }

    private func railButton(_ title: String, active: Bool = false, landscape: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Text(title)
                .font(.system(size: landscape ? 11 : 12, weight: .bold))
                .foregroundColor(QXColor.text)
                .frame(width: landscape ? 44 : nil)
                .frame(maxWidth: landscape ? nil : .infinity)
                .frame(height: landscape ? nil : 34)
                .frame(maxHeight: landscape ? .infinity : nil)
                // 与 Android 一致：开启态只用美团黄底 + 浅灰描边反馈，文案不变。
                .background(active ? QXColor.yellow : Color.clear,
                            in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14)
                    .stroke(active ? QXColor.edge : Color.clear,
                            lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(QXPressStyle())
    }

    private var compassCard: some View {
        VStack(spacing: 0) {
            HStack {
                Text("罗盘找车").font(.system(size: 14, weight: .bold))
                Spacer()
                Button { model.clearFindTarget() } label: {
                    Text("✕").font(.system(size: 13)).foregroundColor(QXColor.sub)
                        .frame(width: 26, height: 26)
                }
                .accessibilityLabel("关闭罗盘")
            }
            // 与 Android applyOrientationLayout:5438-5447 一致：横屏缩小卡片（148 宽、表盘 92、
            // 距离 18、说明 10、内边距 8/6/8/8），竖屏 158 / 120 / 22 / 11 / 10·8·10·10
            CompassDial(angle: model.findTargetAngle,
                        heading: model.location.heading ?? 0)
                .frame(width: compactHeight ? 92 : 120, height: compactHeight ? 92 : 120)
                .padding(.top, 2)
            Text(model.findTargetDistance.map { formatDistance($0) } ?? "等待定位")
                .font(.system(size: compactHeight ? 18 : 22, weight: .bold))
            Text("距当前位置").font(.system(size: 10)).foregroundColor(QXColor.sub)
            Text(compassInfo)
                .font(.system(size: compactHeight ? 10 : 11))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.top, 4)
        }
        .foregroundColor(QXColor.text)
        .padding(.horizontal, compactHeight ? 8 : 10)
        .padding(.top, compactHeight ? 6 : 8)
        .padding(.bottom, compactHeight ? 8 : 10)
        .frame(width: compactHeight ? 148 : 158)
        .background(Color.white.opacity(0.98), in: RoundedRectangle(cornerRadius: 18))
        .qxEdge(18)
    }

    private var bottomOverlay: some View {
        VStack(spacing: 0) {
            Spacer()
            if panelCollapsed {
                HStack {
                    Spacer()
                    gpsButtons
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                foldHandle
                    .padding(.bottom, 10)
            } else {
                HStack {
                    Spacer()
                    gpsButtons
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                ZStack(alignment: .top) {
                    bottomCard
                    // 与 Android 一致：手柄热区 96×28，bottomMargin = 卡片高 + 12 - 28，
                    // 也就是热区顶边比卡片顶边高 2dp、其余 26dp 压在卡片里，
                    // 40×5 的灰横条正好落在卡片顶边下方约 12dp（骑在顶边内侧）。
                    foldHandle
                        .offset(y: -2)
                }
                // 横屏时屏幕高度只有 300 多：与 Android 一样卡片限宽靠右（屏宽 50%，上限 480）
                .frame(maxWidth: compactHeight
                       ? min(UIScreen.main.bounds.width * 0.5, 480)
                       : .infinity,
                       alignment: .trailing)
                .padding(.horizontal, compactHeight ? 12 : 12)
                // 与 Android applyOrientationLayout:5371 一致：卡片底边距横竖屏都是 10
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom))
            }
        }
    }

    /// 与 Android collapsePanel / expandPanel 一致：收起与展开都写一条运行日志
    private func setPanelCollapsed(_ collapsed: Bool) {
        guard panelCollapsed != collapsed else { return }
        withAnimation(.easeOut(duration: 0.26)) { panelCollapsed = collapsed }
        model.log(collapsed ? "面板已收起，地图全屏" : "面板已展开")
    }

    private var foldHandle: some View {
        Button {
            setPanelCollapsed(!panelCollapsed)
        } label: {
            Capsule()
                .fill(Color(red: 0xB4 / 255, green: 0xBA / 255, blue: 0xC4 / 255))
                .frame(width: 40, height: 5)
                .frame(width: 96, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(QXPressStyle())
        .gesture(DragGesture(minimumDistance: 15).onEnded { value in
            setPanelCollapsed(value.translation.height > 0)
        })
        .accessibilityLabel(panelCollapsed ? "展开车辆卡片" : "收起车辆卡片")
    }

    /// 两个定位按钮共用一块底板：圆角与右侧主菜单栏一致（radius 22 + 1pt 描边），
    /// 中间用和菜单栏同款细分隔线，不用胶囊形。
    private var gpsButtons: some View {
        VStack(spacing: 0) {
            gpsButton
            railDivider(landscape: false)
            lastBikeButton
        }
        // 与 Android btnLocate 一致：48×48 目标、白 97%、r16 + 1pt 描边
        .frame(width: 48)
        .background(Color.white.opacity(0.97), in: RoundedRectangle(cornerRadius: 16))
        .qxEdge(16)
    }

    /// 定位上一个车辆：列表 / 列表搜索 / 扫码 / 蓝牙 / 准星自动贴车 定位过的最后一辆车，
    /// 再走一次服务端编号直查并跳到它。
    private var lastBikeButton: some View {
        Button {
            Task { await model.locateLastBike() }
        } label: {
            SimpleBikeGlyph()
                .scaleEffect(0.82)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(QXPressStyle())
        .disabled(!account.hasLocalAccount || model.lastBikeNo.isEmpty)
        .opacity(account.hasLocalAccount && !model.lastBikeNo.isEmpty ? 1 : 0.45)
        .accessibilityLabel("定位上一个车辆")
    }

    private var gpsButton: some View {
        Button {
            model.focusOnUser()
        } label: {
            GPSTargetIcon()
                .scaleEffect(0.62)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(QXPressStyle())
        .disabled(!account.hasLocalAccount)
        .opacity(account.hasLocalAccount ? 1 : 0.45)
        .accessibilityLabel("回到当前位置")
    }

    private var bottomCard: some View {
        VStack(spacing: 0) {
            if !account.hasLocalAccount { accountBar }

            // 与 Android bigRow 一致：默认 GONE（2560「默认不显示计时，开锁后才出现」），
            // 开锁后 VISIBLE（5007），还车结算后再保留一段时间显示费用（5050），
            // 然后 8 秒切「还车完成」、2.5 秒后整行 GONE（5114-5124）。
            if model.hasActiveOrder || model.payBlocked || model.settlementRowVisible {
                HStack {
                    VStack(alignment: .leading, spacing: 0) {
                        if model.payBlocked {
                            Text(unpaidBlockedText)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(QXColor.red)
                                .lineLimit(2)
                                .minimumScaleFactor(0.8)
                        } else if model.hasActiveOrder {
                            // 与 Android showFee 一致：还车成功后 tvRide 隐藏，只留副标题费用文案
                            Text(formattedRidingTime)
                                .font(.system(size: 36, weight: .bold))
                        }
                        Text(rideSubtitle)
                            .font(.system(size: 12))
                            .foregroundColor(QXColor.sub)
                    }
                    Spacer()
                }
                .padding(.top, 12)
            }

            HStack(spacing: 0) {
                BatteryBadge(level: displayedBattery)
                    .frame(width: 38, height: 38)
                Text(displayedBikeNo.isEmpty ? "未选车" : displayedBikeNo)
                    .font(.system(size: 15, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.66)
                    .padding(.leading, 10)
                    .padding(.trailing, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    Task { await model.ring() }
                } label: {
                    Text("响铃")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 66, height: 34)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 17))
                        .qxEdge(17)
                }
                .disabled(model.busy || !account.hasLocalAccount)
                // 与 Android 一致：未登录置灰 0.45；开关锁进行中的忙碌态压到 0.5（setBusy 会改 btnRing）
                .opacity(model.busy ? 0.5 : (account.hasLocalAccount ? 1 : 0.45))
                .padding(.trailing, 8)
                Button {
                    sheet = .scan
                } label: {
                    Text("扫码")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 66, height: 34)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 17))
                        .qxEdge(17)
                }
                .disabled(model.payBlocked || !account.hasLocalAccount)
                // 与 Android setPayEntryEnabled 一致：未支付时入口置灰到 0.45
                .opacity(model.payBlocked || !account.hasLocalAccount ? 0.45 : 1)
            }
            .foregroundColor(QXColor.text)
            .padding(10)
            .background(Color(red: 1, green: 0xF9 / 255, blue: 0xE6 / 255), in: RoundedRectangle(cornerRadius: 16))
            .padding(.top, 12)

            Button { showBikeInput = true } label: {
                Text(model.inputBikeNo.isEmpty ? "输入车牌号 / 扫码自动填" : model.inputBikeNo)
                    .font(.system(size: 15))
                    .foregroundColor(model.inputBikeNo.isEmpty ? Color(red: 0xB0 / 255, green: 0xB4 / 255, blue: 0xBB / 255) : QXColor.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    // 与 Android 竖屏 12 / 横屏 8 一致
                    .padding(.vertical, compactHeight ? 8 : 12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
                    // Android etBike 的描边单独写成 0xFFE8E9EB，比其他功能框的 E3E5E9 略浅
                    .overlay(RoundedRectangle(cornerRadius: 14)
                        .stroke(Color(red: 0xE8 / 255, green: 0xE9 / 255, blue: 0xEB / 255),
                                lineWidth: 1))
            }
            .buttonStyle(QXPressStyle())
            .disabled(model.payBlocked || !account.hasLocalAccount)
            // 与 Android setPayEntryEnabled 一致：未支付时编号输入框置灰到 0.45
            .opacity(model.payBlocked || !account.hasLocalAccount ? 0.45 : 1)
            // 与 Android applyOrientationLayout:5394 一致：输入框上距横屏 8 / 竖屏 10
            .padding(.top, compactHeight ? 8 : 10)

            Group {
                if model.payBlocked {
                    mainButton("支付上笔订单后，继续骑行", primary: true, size: 17) { model.openPayment() }
                } else if model.hasActiveOrder {
                    if model.tempLocked {
                        actionPair(leftTitle: "开锁继续骑行", leftPrimary: true, leftSize: 16, leftWeight: 1.96,
                                   leftAction: { Task { await model.tempUnlock() } },
                                   rightTitle: "关锁", rightPrimary: false, rightSize: 15, rightWeight: 1,
                                   rightAction: { requestReturn() })
                    } else {
                        actionPair(leftTitle: "临时锁车", leftPrimary: false, leftSize: 15, leftWeight: 1,
                                   leftAction: { Task { await model.tempLock() } },
                                   rightTitle: "还车", rightPrimary: true, rightSize: 15, rightWeight: 1.96,
                                   rightAction: { requestReturn() })
                    }
                } else {
                    mainButton("开锁", primary: true, size: 17) {
                        Task { await model.unlock(bikeNo: model.inputBikeNo) }
                    }
                }
            }
            // 与 Android applyOrientationLayout:5399-5418 一致：主按钮行横屏 48 高、上距 12，
            // 竖屏 52 高、上距 16
            .frame(height: compactHeight ? 48 : 52)
            // 与 Android applyAccountGate 一致：开锁/还车/临停按钮同样受账号门禁控制
            .disabled(!account.hasLocalAccount)
            .opacity(account.hasLocalAccount ? 1 : 0.45)
            .padding(.top, compactHeight ? 12 : 16)

            // 与 Android applyOrientationLayout:5420 一致：地图诊断行横屏隐藏
            if !compactHeight {
                Text(model.mapStateText)
                    .font(.system(size: 10))
                    .foregroundColor(Color(red: 0xB0 / 255, green: 0xB4 / 255, blue: 0xBB / 255))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 6)
            }
        }
        // 与 Android 一致：竖屏 16/24，横屏压到 12/18（applyOrientationLayout）
        .padding(.horizontal, compactHeight ? 12 : 16)
        .padding(.top, compactHeight ? 18 : 24)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 20))
        .qxEdge(20)
        // 与 Android card 的点击一致：轻点卡片空白处直接收起（按钮会先吃掉自己的点击）
        .contentShape(Rectangle())
        .onTapGesture { setPanelCollapsed(true) }
    }

    /// 与 Android setAccountStatus 的三态文案一致
    private var accountBarStatus: String {
        if account.hasStoredSession && !account.autoLogin { return "未登录（已关闭自动登录）" }
        if !account.lastError.isEmpty { return "登录失败：" + AccountSession.message(for: account.lastError) }
        return "未登录"
    }

    /// 与 Android setState 一致：成功绿、失败红、检测超时灰，其余沿用默认深黄
    private var statusColor: Color {
        switch model.statusTone {
        case .ok: return QXColor.green
        case .error: return QXColor.red
        case .neutral: return Color(red: 0x97 / 255, green: 0x9A / 255, blue: 0xA3 / 255)
        case .normal: return Color(red: 0x6B / 255, green: 0x53 / 255, blue: 0)
        }
    }

    private var accountBar: some View {
        VStack(spacing: 0) {
            HStack {
                Text(accountBarStatus)
                    .font(.system(size: 12))
                    .foregroundColor(Color(red: 0x6B / 255, green: 0x53 / 255, blue: 0))
                    .lineLimit(1)
                Spacer()
                Button {
                    // 与 Android setAccountStatus 的动作一致：登录失败时按钮是「重试」，重跑一次在线校验
                    if account.lastError.isEmpty {
                        model.accountLoginPassive = false
                        sheet = .accountLogin
                    } else {
                        model.retryAccountCheck()
                    }
                } label: {
                    Text(account.lastError.isEmpty ? "立即登录" : "重试")
                        .font(.system(size: 12, weight: .bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 13))
                        .qxEdge(13)
                }
            }
            Toggle("自动登录（下次启动自动登录）", isOn: Binding(
                get: { account.autoLogin }, set: { account.autoLogin = $0 }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .foregroundColor(Color(red: 0x6B / 255, green: 0x53 / 255, blue: 0))
            .padding(.top, 2)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .background(Color(red: 1, green: 0xF4 / 255, blue: 0xCC / 255), in: RoundedRectangle(cornerRadius: 14))
        .padding(.bottom, 10)
    }

    private func mainButton(_ title: String, primary: Bool, size: CGFloat,
                            action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Text(title)
                .font(.system(size: size, weight: .bold))
                .foregroundColor(QXColor.text)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(primary ? QXColor.yellow : Color.white,
                            in: RoundedRectangle(cornerRadius: 26))
                .overlay(RoundedRectangle(cornerRadius: 26)
                    .stroke(QXColor.edge, lineWidth: 1))
        }
        // 主操作按钮与 Android Fx.pressStrong 一致，用更重的触觉反馈
        .buttonStyle(QXPressStyle(strong: true))
        .disabled(model.busy || !account.hasLocalAccount)
        .opacity(model.busy ? 0.5 : 1)
        .frame(maxWidth: .infinity)
    }

    private func actionPair(leftTitle: String, leftPrimary: Bool, leftSize: CGFloat, leftWeight: CGFloat,
                            leftAction: @escaping () -> Void, rightTitle: String, rightPrimary: Bool,
                            rightSize: CGFloat, rightWeight: CGFloat,
                            rightAction: @escaping () -> Void) -> some View {
        GeometryReader { geo in
            let available = max(0, geo.size.width - 9)
            let total = leftWeight + rightWeight
            HStack(spacing: 9) {
                mainButton(leftTitle, primary: leftPrimary, size: leftSize, action: leftAction)
                    .frame(width: available * leftWeight / total)
                mainButton(rightTitle, primary: rightPrimary, size: rightSize, action: rightAction)
                    .frame(width: available * rightWeight / total)
            }
        }
    }

    private var displayedBikeNo: String {
        model.hasActiveOrder && !model.currentBikeNo.isEmpty ? model.currentBikeNo : model.inputBikeNo
    }

    private var displayedBattery: Int {
        guard !displayedBikeNo.isEmpty else { return -1 }
        if let selected = model.selectedBike,
           (!selected.bikeNo.isEmpty && selected.bikeNo == displayedBikeNo)
            || (!selected.distId.isEmpty && selected.distId == displayedBikeNo) {
            return selected.battery
        }
        return model.bikes.first(where: { $0.bikeNo == displayedBikeNo })?.battery ?? -1
    }

    /// 与 Android doLockAfterAccount + doLockReal 的检查顺序一致：
    /// 红点锁定 → P 点（不在 P 点先确认，可「仍然还车」）→ 禁停区2（确认后硬拦）。
    private func requestReturn(confirmedOutsideParking: Bool = false) {
        // 与 Android doLockAfterAccount 一致：先确认车牌可用（有订单但车牌未知时现场补拉一次），
        // 再判红点锁定与 P 点，顺序不能颠倒。
        let bike = model.actionBikeId
        if bike.count < 6 || bike.count > 12 || !bike.isASCIIDigits {
            Task { _ = await model.requireBike() }
            return
        }
        guard model.dropLocked else {
            notice = QXNotice(title: "无法还车", message: "红点当前未锁定。\n\n请先把红点拖到 P 点停车位内，再到「设置 → 红点锁定」锁定红点，然后还车。")
            model.log("还车已禁止：红点未锁定")
            return
        }
        if let point = model.dropPoint {
            // 与 Android doLockAfterAccount 一致：把红点是否在 P 点内写进日志，方便核对
            let inPark = GeoGeometry.isInParking(point, fences: model.fences)
            model.log(String(format: "红点 %.6f,%.6f  在P点内=%@  %@", point.lat, point.lng,
                             inPark ? "是" : "否", nearestParkingDesc(point)))
            if !confirmedOutsideParking, !inPark {
                confirmReturnOutsideParking = true
                model.log("还车已暂停：红点不在 P 点内，等待用户确认")
                return
            }
        }
        if let point = model.dropPoint, GeoGeometry.isInNoPark(point, fences: model.fences) {
            // 与 Android showNoParkZoneDialog 一致：状态灯与地图状态行同时写明原因
            model.setStatus("禁停区无法还车，请先骑出禁停区", .error)
            model.setMapState("地图：⛔ 禁停区2 内，无法还车")
            notice = QXNotice(title: "禁停区无法还车", message: "当前还车位置位于禁停区2，请将车辆骑出禁停区后再还车。")
            model.log("还车中止：还车坐标位于禁停区2(103)内")
            return
        }
        Task { await model.returnBike() }
    }

    /// 与 Android nearestParkingDesc 一致：最近 P 点的距离描述，用于日志和「还车点不在 P 点内」弹窗
    private func nearestParkingDesc(_ point: GeoPoint) -> String {
        if model.fences.isEmpty { return "（暂无 P 点数据）" }
        let distance = GeoGeometry.nearestParkingDistance(point, fences: model.fences)
        if distance < 0 { return "（附近无 P 点）" }
        return String(format: "最近的 P 点在 %.0f 米 外", distance)
    }

    private var returnOutsideMessage: String {
        guard let point = model.dropPoint else { return "不在停车点内还车，可能被收调度费或被服务器拒绝。" }
        return String(format: "当前红点：%.6f,%.6f\n%@\n\n不在停车点内还车，可能被收调度费或被服务器拒绝。\n建议先解锁红点，把红点拖进 P 点再锁定。",
                      point.lat, point.lng, nearestParkingDesc(point))
    }

    private var formattedRidingTime: String {
        let seconds = max(0, model.ridingSeconds)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    /// Android 4815：未支付拦截时用欠费提示替代骑行大数字
    private var unpaidBlockedText: String {
        String(format: "有 %.1f 元待支付，请打开美团 App 结清", model.unpaidTotal)
    }

    /// Android tvSubtitle 多状态文案：
    /// 已开锁（221）→ 预估（300）→ 临停（5311）→ 骑行结束（5022）→ 还车完成（5119）→ 兜底（2579）
    private var rideSubtitle: String {
        if model.hasActiveOrder {
            if model.tempLocked { return "临时锁车指令已受理 · 计时继续" }
            if model.ridingSeconds > 0 { return String(format: "预估 %.1f 元", model.estimatedFee) }
            return "已开锁 \(displayedBikeNo)"
        }
        // 与 Android tvSubtitle 一致：还车结算后先显示「骑行结束」，8 秒后切「还车完成」
        if !model.settlementSubtitle.isEmpty { return model.settlementSubtitle }
        // 终态优先沿用 AppModel 状态文案，状态被后续刷新覆盖时才回落到结算标记
        let state = model.statusText
        if state.contains("还车成功") || state.contains("还车完成") { return "还车完成" }
        if state.contains("订单已结束") || model.lastSettlement != nil { return "骑行结束" }
        return "扫码开锁，开始骑行"
    }

    private var compassInfo: String {
        guard let target = model.findTarget else { return "" }
        // 面板宽 158，编号加电量放一行会被截断成「电量…」，拆成两行显示完整电量。
        guard target.battery >= 0 else { return "编号 \(target.bikeNo)" }
        return "编号 \(target.bikeNo)\n电量 \(target.battery)%"
    }

    private func formatDistance(_ value: Double) -> String {
        // 与 Android formatDist 一致：1000 米以内取整米，超过按一位小数显示 km
        value >= 1000 ? String(format: "%.1f km", value / 1000) : String(format: "%.0f m", value)
    }

    private func settlementText(_ bill: Bill) -> String {
        var lines = [String(format: "本次骑行应付 ¥%.2f", bill.due > 0 ? bill.due : bill.fee)]
        if bill.actualPay > 0 { lines.append(String(format: "实付 ¥%.2f", bill.actualPay)) }
        if !bill.desc.isEmpty { lines.append(bill.desc) }
        if !bill.orderId.isEmpty { lines.append("订单号 \(bill.orderId)") }
        // 与 Android 拼接一致：支付提示前空一行（"\n\n请在美团 App 内完成支付…"）
        if bill.due > 0 { lines.append("\n请在美团 App 内完成支付，未支付可能影响下次用车。\n付完可在「设置 → 历史账单」里查看。") }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private func sheetContent(_ item: AppSheet) -> some View {
        switch item {
        case .accountLogin: AccountLoginSheet(passive: model.accountLoginPassive)
        case .accountInfo: AccountInfoSheet()
        case .login: LoginSheet()
        case .ble: BleSheet()
        case .bikeList: BikeListSheet()
        case .bills: BillsSheet()
        case .settings: SettingsSheet(onOpen: { next in sheet = next })
        case .about: AboutSheet()
        case .qr: QrCodeSheet()
        case .log: LogSheet(store: model.logs)
        case .scan: ScanSheet()
        }
    }
}

struct QXNotice {
    let title: String
    let message: String
}

/// 与 Android Fx.press 一致：按下缩小到 0.94、透明度 0.72（70ms），
/// 松开回弹到原大小（110ms），按下同时给一次触觉反馈。
/// 安卓所有按钮都挂了这个反馈，这里做成统一样式。
struct QXPressStyle: ButtonStyle {

    /// 主操作按钮对应 Android Fx.pressStrong：更重的触觉反馈
    var strong = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .animation(.easeOut(duration: configuration.isPressed ? 0.07 : 0.11),
                       value: configuration.isPressed)
            // 与 Android Fx.press 的 performHapticFeedback 一致：按下就震一下，
            // 普通按钮轻触、主操作按钮稍重；松开不震。
            .onChange(of: configuration.isPressed) { pressed in
                guard pressed else { return }
                if strong { Haptics.strong() } else { Haptics.tap() }
            }
    }
}

/// 与 Android Fx.toast 一致：只弹一条底部气泡，不改顶部状态灯。
/// 靠 id 区分，同一句连按也会重新冒一次。
struct QXToast: Equatable {
    let id = UUID()
    let text: String
    /// 与 Android Fx.toast(LENGTH_SHORT≈2s) / toastLong(LENGTH_LONG≈3.5s) 对齐
    var seconds: Double = 2.0
}

struct MeituanConfirmDialog: View {
    let title: String
    let message: String
    let primary: String
    let secondary: String?
    /// true 时把次要按钮排在左侧（仅「未安装美团」弹窗与安卓一致需要）
    var secondaryFirst: Bool = false
    /// 点遮罩的行为；nil 时沿用「无次按钮等同主按钮、有次按钮等同次按钮」。
    /// Android 的 Dialog 点外部只是关闭、不触发任何按钮动作，需要时传 dismiss。
    var onDim: (() -> Void)? = nil
    let onPrimary: () -> Void
    let onSecondary: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea().onTapGesture {
                if let onDim { onDim() } else { secondary == nil ? onPrimary() : onSecondary() }
            }
            VStack(spacing: 0) {
                Text(title).font(.system(size: 19, weight: .bold)).foregroundColor(QXColor.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(message).font(.system(size: 14))
                    .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                    .lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 12)
                HStack(spacing: 10) {
                    // Android 的「未安装美团」弹窗把次要按钮放左边（知道了 | 去应用商店），
                    // 其它弹窗仍是主按钮在左，所以按需调换顺序。
                    if secondaryFirst, let secondary {
                        Button(secondary, action: {
                            onSecondary()
                        })
                            .font(.system(size: 16)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(Color(red: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255), in: RoundedRectangle(cornerRadius: 24)).qxEdge(24)
                            .buttonStyle(QXPressStyle())
                    }
                    Button(primary, action: {
                        onPrimary()
                    })
                        .font(.system(size: 16, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(maxWidth: .infinity).frame(height: 46)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 24)).qxEdge(24)
                        .buttonStyle(QXPressStyle())
                    if !secondaryFirst, let secondary {
                        Button(secondary, action: {
                            onSecondary()
                        })
                            .font(.system(size: 16)).foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(Color(red: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255), in: RoundedRectangle(cornerRadius: 24)).qxEdge(24)
                            .buttonStyle(QXPressStyle())
                    }
                }.padding(.top, 18)
            }
            .padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 18)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 20)).qxEdge(20)
            .frame(width: qxDialogWidth(portraitRatio: 0.86))
        }
    }
}

/// 与 Android showUpdateDialog 一致：下载并安装 / 稍后 / 忽略此版本 三按钮白卡弹窗
struct UpdatePromptDialog: View {
    let title: String
    let message: String
    let onLater: () -> Void
    let onIgnore: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea().onTapGesture { onLater() }
            VStack(spacing: 0) {
                Text(title).font(.system(size: 19, weight: .bold)).foregroundColor(QXColor.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(message).font(.system(size: 14))
                    .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                    .lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 12)
                // 与 Android showMeituanDialog 的「次按钮 + 第三按钮」两段式一致：
                // 次按钮是 46 高 r24 灰底胶囊，第三按钮是下方 13 号灰字链（padding 12/2）。
                // iOS 不能安装安卓包，所以没有对应的「下载并安装」主按钮。
                VStack(spacing: 0) {
                    Button {
                        onLater()
                    } label: {
                        Text("稍后").font(.system(size: 16))
                            .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(Color(red: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255), in: RoundedRectangle(cornerRadius: 24)).qxEdge(24)
                    }
                    .buttonStyle(QXPressStyle())
                    Button {
                        onIgnore()
                    } label: {
                        Text("忽略此版本").font(.system(size: 13))
                            .foregroundColor(Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
                            .frame(maxWidth: .infinity)
                            .padding(.top, 12).padding(.bottom, 2)
                    }
                    .buttonStyle(QXPressStyle())
                }
                .padding(.top, 18)
            }
            .padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 18)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 20)).qxEdge(20)
            .frame(width: qxDialogWidth(portraitRatio: 0.86))
        }
    }
}

/// 与 Android MainActivity.showNeedLogin 逐参数一致：宽 82%、padding 20/20/20/16、
/// 标题 18 粗、正文 13 号 `#5B5F69`（行距 3、上 10 下 18）、「去登录」46 高 r23 黄底 15 粗、
/// 下方「取消」42 高 14 号 `#8A8F99`，dim 0.5（不是系统 Alert）。
struct NeedLoginDialog: View {
    let onGo: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.5).ignoresSafeArea().onTapGesture { onCancel() }
            VStack(spacing: 0) {
                Text("请先登录").font(.system(size: 18, weight: .bold)).foregroundColor(QXColor.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("还没有获取到美团 token，登录后才能开锁、查账单。")
                    .font(.system(size: 13))
                    .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 10).padding(.bottom, 18)
                Button(action: onGo) {
                    Text("去登录").font(.system(size: 15, weight: .bold)).foregroundColor(QXColor.text)
                        .frame(maxWidth: .infinity).frame(height: 46)
                        .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 23)).qxEdge(23)
                }
                .buttonStyle(QXPressStyle())
                Button(action: onCancel) {
                    Text("取消").font(.system(size: 14))
                        .foregroundColor(Color(red: 0x8A / 255, green: 0x8F / 255, blue: 0x99 / 255))
                        .frame(maxWidth: .infinity).frame(height: 42)
                }
                .buttonStyle(QXPressStyle())
                .padding(.top, 6)
            }
            .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 16)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 20)).qxEdge(20)
            .frame(width: qxDialogWidth(portraitRatio: 0.82))
        }
    }
}

/// 顶部卡片（或收起后的小把手）实际高度，用于给右侧菜单栏让位
private struct TopEdgeHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// 极简单车图标：两个轮子 + 一根横梁 + 两根立管，
/// 比 SF Symbol 的 bicycle（带牙盘、链条、车把）干净，小尺寸下更清楚。
struct SimpleBikeGlyph: View {
    private let ink = QXColor.text

    var body: some View {
        ZStack {
            Circle().stroke(ink, lineWidth: 1.7).frame(width: 10, height: 10).offset(x: -6, y: 2)
            Circle().stroke(ink, lineWidth: 1.7).frame(width: 10, height: 10).offset(x: 6, y: 2)
            Capsule().fill(ink).frame(width: 13, height: 1.7).offset(y: -5)
            Capsule().fill(ink).frame(width: 1.7, height: 8).offset(x: -3, y: -1.5)
            Capsule().fill(ink).frame(width: 1.7, height: 8).offset(x: 3, y: -1.5)
        }
        .frame(width: 22, height: 22)
    }
}

struct CrosshairPin: View {
    var body: some View {
        ZStack {
            // 与 Android PinFactory.unifiedPin(STYLE_ANCHOR) 同一套几何：60 画布缩到 20pt
            Circle().fill(Color.black.opacity(0.2)).frame(width: 12.7, height: 12.7)
                .offset(x: 0.5, y: 0.83)
            Circle().fill(QXColor.orange.opacity(0.235)).frame(width: 18, height: 18)
            Circle().fill(QXColor.orange).frame(width: 12.7, height: 12.7)
            Circle().fill(Color.white).frame(width: 4.7, height: 4.7)
            Circle().fill(QXColor.orange).frame(width: 2.7, height: 2.7)
        }
    }
}

struct GPSTargetIcon: View {
    var body: some View {
        // 与 Android ic_gps_target 一致：细圆环 + 中心实心点 + 四方向短刻度
        ZStack {
            Circle().stroke(QXColor.text, lineWidth: 2).frame(width: 17, height: 17)
            Circle().fill(QXColor.text).frame(width: 5, height: 5)
            Rectangle().fill(QXColor.text).frame(width: 2, height: 4).offset(y: -13)
            Rectangle().fill(QXColor.text).frame(width: 2, height: 4).offset(y: 13)
            Rectangle().fill(QXColor.text).frame(width: 4, height: 2).offset(x: -13)
            Rectangle().fill(QXColor.text).frame(width: 4, height: 2).offset(x: 13)
        }
        .padding(12)
    }
}

struct BatteryBadge: View {
    let level: Int

    private var color: Color {
        level >= 60 ? QXColor.green : level >= 25 ? Color(red: 1, green: 0x8A / 255, blue: 0) : QXColor.red
    }

    var body: some View {
        ZStack {
            Circle().fill(QXColor.yellow)
            Circle().stroke(QXColor.text.opacity(0.2), lineWidth: 2).padding(3.2)
            if level >= 0 {
                Circle().trim(from: 0, to: CGFloat(min(100, level)) / 100)
                    .stroke(color, style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                    .rotationEffect(.degrees(-90)).padding(3.2)
            }
            Text(level >= 0 ? "\(level)" : "--")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(QXColor.text)
        }
    }
}

struct CompassDial: View {
    /// 目标相对正北的角度（手机朝向已扣除），nil 表示还没有目标。
    let angle: Double?
    /// 手机朝向，刻度盘与 N/E/S/W 随它旋转。
    let heading: Double

    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = side / 2 - 6
            let actualHeading = heading

            // 与 Android FindCompassView 一致：浅灰底盘 + 浅灰描边
            let base = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                              width: radius * 2, height: radius * 2))
            context.fill(base, with: .color(Color(red: 0xF7 / 255, green: 0xF8 / 255, blue: 0xFA / 255)))
            // 与 Android FindCompassView 一致：底盘描边是 #E6E8EC，不是通用 edge
            context.stroke(base, with: .color(Color(red: 0xE6 / 255, green: 0xE8 / 255, blue: 0xEC / 255)),
                           lineWidth: 1)

            // 每 10° 一根刻度，45° 的整数倍为主刻度
            for degree in stride(from: 0, to: 360, by: 10) {
                let radians = (Double(degree) - actualHeading - 90) * .pi / 180
                let major = degree % 45 == 0
                let inner = radius - (major ? 10 : 5)
                let dx = CGFloat(cos(radians)), dy = CGFloat(sin(radians))
                var tick = Path()
                tick.move(to: CGPoint(x: center.x + dx * inner,
                                      y: center.y + dy * inner))
                tick.addLine(to: CGPoint(x: center.x + dx * (radius - 2),
                                         y: center.y + dy * (radius - 2)))
                context.stroke(tick,
                               with: .color(major ? QXColor.text
                                                  : Color(red: 0xCB / 255, green: 0xD0 / 255, blue: 0xD6 / 255)),
                               style: StrokeStyle(lineWidth: major ? 2 : 1, lineCap: .round))
            }

            let names = ["N", "E", "S", "W"]
            for (index, name) in names.enumerated() {
                let radians = (Double(index) * 90 - actualHeading - 90) * .pi / 180
                // 与 Android 一致：文字半径 = 半径 - 21，字号 11
                let textRadius = radius - 21
                let point = CGPoint(x: center.x + CGFloat(cos(radians)) * textRadius,
                                    y: center.y + CGFloat(sin(radians)) * textRadius)
                context.draw(Text(name)
                    .font(.system(size: 11, weight: index == 0 ? .bold : .regular))
                    .foregroundColor(index == 0
                                     ? Color(red: 0xE6 / 255, green: 0x4A / 255, blue: 0x19 / 255)
                                     : QXColor.sub),
                             at: point)
            }

            if let angle {
                // 目标箭头：美团黄三角 + 圆盘边缘的黄色圆点
                let radians = (angle - 90) * .pi / 180
                let ux = CGFloat(cos(radians))
                let uy = CGFloat(sin(radians))
                let px = -uy, py = ux
                let tip = CGPoint(x: center.x + ux * radius * 0.62,
                                  y: center.y + uy * radius * 0.62)
                let basePoint = CGPoint(x: center.x - ux * radius * 0.18,
                                        y: center.y - uy * radius * 0.18)
                let half = radius * 0.16
                var arrow = Path()
                arrow.move(to: tip)
                arrow.addLine(to: CGPoint(x: basePoint.x + px * half, y: basePoint.y + py * half))
                arrow.addLine(to: CGPoint(x: basePoint.x - px * half, y: basePoint.y - py * half))
                arrow.closeSubpath()
                context.fill(arrow, with: .color(QXColor.yellow))

                let rim = CGRect(x: center.x + ux * (radius - 3) - 4,
                                 y: center.y + uy * (radius - 3) - 4,
                                 width: 8, height: 8)
                context.fill(Path(ellipseIn: rim), with: .color(QXColor.yellow))
            }

            // 中心：深色圆点（r7）+ 白色小点（r2），与 Android 同尺寸
            context.fill(Path(ellipseIn: CGRect(x: center.x - 7, y: center.y - 7,
                                                 width: 14, height: 14)), with: .color(QXColor.text))
            context.fill(Path(ellipseIn: CGRect(x: center.x - 2, y: center.y - 2,
                                                 width: 4, height: 4)), with: .color(.white))
        }
    }
}

struct BikeInputDialog: View {
    @Binding var isPresented: Bool
    let initialValue: String
    let onConfirm: (String) -> Void
    @State private var value = ""
    @State private var error = ""
    @FocusState private var focused: Bool
    @StateObject private var keyboard = QXKeyboardObserver()

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea().onTapGesture { isPresented = false }
            VStack(spacing: 0) {
                Text("输入车辆编号")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(QXColor.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                TextField("8 开头的 10 位编号", text: $value)
                    .keyboardType(.numberPad)
                    .focused($focused)
                    .font(.system(size: 16))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(QXColor.row, in: RoundedRectangle(cornerRadius: 12)).qxEdge(12)
                    .padding(.top, 14)
                    .onChange(of: value) { text in
                        let digits = String(text.filter { $0.isASCII && $0.isNumber }.prefix(12))
                        if digits != text { value = digits }
                        error = ""
                    }
                if !error.isEmpty {
                    Text(error).font(.system(size: 11)).foregroundColor(QXColor.red).padding(.top, 6)
                }
                // 数字键盘没有回车键：在卡片里给一个收起入口
                if focused {
                    Button { focused = false } label: {
                        Text("收起键盘")
                            .font(.system(size: 12, weight: .semibold)).foregroundColor(QXColor.sub)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(.top, 8)
                    }
                    .buttonStyle(QXPressStyle())
                }
                HStack(spacing: 10) {
                    Button("取消") { isPresented = false }
                        .font(.system(size: 16))
                        .foregroundColor(Color(red: 0x5B / 255, green: 0x5F / 255, blue: 0x69 / 255))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(red: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255), in: RoundedRectangle(cornerRadius: 24)).qxEdge(24)
                    Button("确定") {
                        guard (6...12).contains(value.count), value.isASCIIDigits else {
                            error = "请输入 6~12 位数字编号"
                            return
                        }
                        onConfirm(value)
                        isPresented = false
                    }
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(QXColor.text)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(QXColor.yellow, in: RoundedRectangle(cornerRadius: 24)).qxEdge(24)
                }
                .frame(height: 46)
                .padding(.top, 16)
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 16)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 20)).qxEdge(20)
            .frame(width: qxDialogWidth(portraitRatio: 0.86))
            // 键盘弹起时整体上移，避免「收起键盘」和按钮被盖住
            .offset(y: -keyboard.height / 2)
            .animation(.easeOut(duration: 0.2), value: keyboard.height)
        }
        .onAppear {
            value = initialValue
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { focused = true }
        }
    }
}

struct CheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(configuration.isOn ? QXColor.yellow : QXColor.sub, lineWidth: 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(configuration.isOn ? QXColor.yellow : Color.clear))
                        .frame(width: 15, height: 15)
                    if configuration.isOn {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundColor(QXColor.text)
                    }
                }
                configuration.label
            }
        }
        .buttonStyle(QXPressStyle())
    }
}

extension ToggleStyle where Self == CheckboxToggleStyle {
    static var checkbox: CheckboxToggleStyle { CheckboxToggleStyle() }
}
