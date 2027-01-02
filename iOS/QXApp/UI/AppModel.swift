import Foundation
import SwiftUI
import UIKit
import CoreLocation
import Combine

/// 运行日志：从 AppModel 拆出来独立发布，只有打开日志页的 Sheet 会跟着刷新。
/// 原来日志是 AppModel 的 @Published，采样一轮十几条日志等于把整个主界面 body 重算十几遍。
@MainActor
final class LogStore: ObservableObject {
    @Published private(set) var lines: [String] = []
    /// 时间戳格式器只建一次：原来每条日志都 new 一个 DateFormatter
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
    /// 与 Android 一致：按字符数裁剪到 20000，超出保留最后 12000。
    /// 这里增量维护总长度，不再每写一条就把整个数组 reduce 一遍。
    private var chars = 0

    func append(_ message: String) {
        let line = "\(Self.formatter.string(from: Date()))  \(message)"
        lines.append(line)
        chars += line.count + 1
        guard chars > 20_000 else { return }
        var drop = 0
        while chars > 12_000, drop < lines.count {
            chars -= lines[drop].count + 1
            drop += 1
        }
        if drop > 0 { lines.removeFirst(drop) }
    }

    func clear() {
        lines.removeAll()
        chars = 0
    }

    var text: String { lines.joined(separator: "\n") }
}

/// 应用总状态：把 QXCore 的接口、定位、蓝牙和账号串起来。
@MainActor
final class AppModel: ObservableObject {

    let api = MeituanApi()
    let account = AccountSession.shared
    let location = LocationProvider()
    let lock = BikeLock()
    let bleMap: BleMapStore

    @Published var meituanToken = ""
    @Published var bikeSession = ""
    /// 与 Android 一致：Api 各接口的 uuid 头/参数始终为空串，只有 prepareLock 的
    /// extraHeaders 才带官方抓包里的 SESSION_UUID。
    @Published var uuid = ""
    @Published var bikes: [BikePin] = [] {
        didSet {
            if let selected = selectedBike,
               let fresh = bikes.first(where: { $0.distId == selected.distId }) {
                selectedBike = fresh
            }
            if let target = findTarget,
               let fresh = bikes.first(where: { $0.distId == target.distId }) {
                findTarget = fresh
            }
            refreshBleVisibility()
            // 车辆数据版本号：地图层用它 O(1) 判断是否需要重算上千个图标
            bikeRenderVersion &+= 1
        }
    }
    /// 地图层变更判断用的版本号（只在车辆数据真的变化时递增）
    private(set) var bikeRenderVersion = 0
    /// 主界面传给地图的蓝牙可见编号，预计算避免每帧对上千辆车过滤
    private(set) var bleVisibleList: [String] = []
    /// 已有本机蓝牙扫描证据的车号：地图每帧都要用，
    /// 之前每辆车都单独加锁查询，上千辆时明显掉帧。
    @Published private(set) var bleVisibleBikeNos: Set<String> = []
    @Published var fences: [Fence] = []
    /// 顶部状态灯（Android tvState）：只放短状态。初始值同样对齐安卓的「● 检测中」
    @Published var statusText = "检测中"
    /// 状态灯语气（对应 Android setState 的 ok 参数）：决定「●」那一行的颜色
    enum StatusTone: Equatable { case normal, ok, error, neutral }
    @Published private(set) var statusTone: StatusTone = .normal
    /// 与 Android setState 一致：写状态灯的同时决定颜色（成功绿 / 失败红 / 超时灰 / 默认深黄）。
    /// 文案和语气都没变时直接返回：采样循环、订单轮询每秒都会重复写同一句，
    /// 每次都发布会让整个主界面 body 白重算一遍（地图、卡片、弹窗全在里面）。
    func setStatus(_ text: String, _ tone: StatusTone = .normal) {
        if statusText == text, statusTone == tone { return }
        statusText = text
        statusTone = tone
    }
    /// 底部气泡（Android Fx.toast）：放状态灯装不下的长文案
    @Published var toast: QXToast?
    /// 上一个定位/选中的车辆编号：列表、列表搜索、扫码、蓝牙、准星自动贴车都会记录，
    /// 供地图右侧「定位上一个车辆」按钮一键重新定位。
    @Published private(set) var lastBikeNo = ""
    @Published private(set) var mapStateText = "地图：初始化"
    /// 与 setStatus 同样的去重写入：地图状态每轮采样都会写一次，值没变就不发布
    func setMapState(_ text: String) {
        if mapStateText == text { return }
        mapStateText = text
    }
    @Published var busy = false
    @Published var ridingSeconds: Int = 0
    /// 有进行中订单时把定位切换成高精度（还车点、跟随都需要实时位置），
    /// 空闲时降到十米精度、10 米距离过滤，省掉大量 GPS 唤醒与无用的界面刷新。
    @Published var currentOrderId = "" {
        didSet {
            guard oldValue.isEmpty != currentOrderId.isEmpty else { return }
            location.setRiding(!currentOrderId.isEmpty)
        }
    }
    @Published var currentBikeNo = ""
    @Published var currentBikeId = ""
    @Published var pricing = Pricing()
    @Published var bills: [Bill] = []
    @Published private(set) var billsRefreshing = false
    @Published var lastSettlement: Bill?
    /// 与 Android showFee 一致：结算后副标题显示费用文案，8 秒后切「还车完成」
    @Published private(set) var settlementSubtitle = ""
    /// 与 Android showFee 一致：结算后整行（副标题）还要再显示 2.5 秒才隐藏
    @Published private(set) var settlementRowVisible = false
    @Published var meituanInstallPrompt = false
    /// 与 Android showUpdateDialog 一致的更新弹窗
    @Published var updatePrompt: UpdatePrompt?
    /// 与 Android 还车失败弹窗一致：标题「还车未完成」，主按钮「重试还车」
    @Published var returnFailure: ReturnFailure?
    struct ReturnFailure: Identifiable {
        let id = UUID()
        let message: String
    }
    @Published var accountLoginRequested = false
    /// 与 Android showNeedLogin 一致：没有美团 token 时点开锁弹「请先登录」
    @Published var needLoginPrompt = false
    /// 与 Android AccountLoginDialog 的 passive 一致：账号被在线校验判失效时被动打开
    @Published var accountLoginPassive = false
    @Published var inputBikeNo = ""
    @Published var tempLocked = false
    @Published var unpaidOrderId = ""
    @Published var selectedBike: BikePin?
    @Published var findTarget: BikePin?
    @Published var compassEnabled = false
    /// 地图中心只给采样和列表取值用，刻意不做 @Published：
    /// 拖动时每一帧都会回调，发布出去会让整个主界面 body 每帧重算一遍（含上千辆车、
    /// 围栏、红点的重新比对），表现就是拖动卡顿。安卓端同样只在 Canvas 回调里存字段。
    var mapCenter: GeoPoint?
    var mapZoom: Double = 16
    var mapWidth: Double = 390
    var mapHeight: Double = 844
    @Published var dropPoint: GeoPoint?
    @Published var dropLocked = true
    /// 红点只是启动占位，等 P 点围栏加载后自动搬到最近 P 点
    private var dropAutoPlaced = false
    @Published var satellite = false
    @Published var focusPoint: GeoPoint?
    @Published var focusVersion = 0
    /// focus 之后是否恢复 GPS 跟随：回到我的位置为 true，定位到指定车辆为 false
    @Published var focusFollowGPS = true
    @Published var searchHistory: [String] = []
    /// 运行日志不再挂在 AppModel 的 @Published 上：原来每写一条日志都会让主界面
    /// body 重算（地图、卡片、弹窗全在内），采样一轮十几条日志就成了明显的掉帧来源。
    /// 现在单独一个 LogStore，只有打开日志页的 Sheet 会跟着刷新。
    let logs = LogStore()
    @Published var bleUploadEnabled = true {
        didSet {
            Settings.set("ble_upload_on", bleUploadEnabled)
            // 与 Android SettingsDialog 一致：切换后立即提示，开启时补传当天数据。
            // 设置页是全屏覆盖，提示走底部气泡（Fx.toast），状态灯在那里看不到。
            showToast(bleUploadEnabled ? "已开启自动上传" : "已关闭自动上传")
            // 与 Android setBleUploadEnabled 一致：开关本身也写运行日志
            log(bleUploadEnabled ? "蓝牙数据自动上传已开启" : "蓝牙数据自动上传已关闭")
            if bleUploadEnabled {
                Task { await self.uploadBleSeen(manual: false) }
                scheduleBleMidnightUpload()
            } else {
                bleMidnightTimer?.invalidate()
                bleMidnightTimer = nil
            }
        }
    }

    private var refreshTask: Task<Void, Never>?
    private var rideSyncTask: Task<Void, Never>?
    private var accountRecheckTask: Task<Void, Never>?
    private var mapMoveTask: Task<Void, Never>?
    private var accountActionBusy = false
    private var rideTimer: Timer?
    private var rideStartedAt: Date?
    private var lastNearbyAt = Date.distantPast
    /// 与 Android lastFollowRefreshAt / lastFollowLat,Lng 一致：跟随定位的采样节流
    private var lastFollowAt = Date.distantPast
    private var lastFollowCenter: GeoPoint?
    private var lastActionAt = Date.distantPast
    /// 与 Android lastStateSyncAt 一致：上一次订单同步的时间，轮询据此保持 15 秒间隔
    private var lastRideSyncAt = Date.distantPast
    private var lastBillsAt = Date.distantPast
    private var lastSettleAt = Date.distantPast
    private var billsLoading = false
    private var billsContentVersion = 0
    private var rideStateSyncing = false
    private var bleUploadRunning = false
    /// 与 Android bleMidnightUpload 一致：运行期间每天 00:00:05 上传一次本机扫描记录
    private var bleMidnightTimer: Timer?
    private var bleDetailRunning = false
    private var fenceRefreshing = false
    private var meituanLoginGeneration = 0
    private var lastProbeSignature = ""
    private var lastProbeAt = Date.distantPast
    /// 罗盘提示去重：同一条原因只消费一次，避免重复刷状态行
    private var lastCompassNotice = ""
    /// 与 Android bleTip 去重一致：上次蓝牙提示文案与时间
    private var lastBleTip = ""
    private var lastBleTipAt = Date.distantPast
    /// 与 Android LoginDialog.rejected 一致：明确业务失败过的候选不再反复探测
    private var rejectedProbeTokens = Set<String>()
    private var bikeInventory: [String: BikePin] = [:]
    private var lastGridCenter: GeoPoint?
    private var gridSampling = false
    /// 采样期间又收到的新中心点：本轮结束后立刻补跑，避免丢弃导致车辆停在旧位置。
    private var pendingNearbyPoint: GeoPoint?
    private var loggedFirstFix = false
    /// 靠近车辆只提醒一次，离开 150 米后复位（与 Android nearbyNotified 一致）
    private var nearbyNotified = false
    /// 与 Android GridSampler.coordSeen 一致：同一坐标只保留第一台车
    private var coordSeen = Set<String>()
    /// 已经请求过的网格点（按约 60 米取整）。拖动后只补新进入视野的点，
    /// 不再把整屏重打一遍——之前每次滑动都要等十几秒，等的就是这些重复请求。
    private var sampledKeys = Set<Int>()
    /// 上一次采样时的缩放级别：缩放变化超过 0.4 级就整体重铺网格。
    /// 之前只按「中心移动距离」判断要不要采样，放大/缩小后中心没动就永远不重采，
    /// 屏幕上一直是按旧视野铺的那层数据，看起来就是「放大了车还是稀的」。
    private var lastSampledZoom: Double = 0
    /// 列表续航已经请求过的 distId，避免滚动时重复打详情接口
    private var rangeRequested = Set<String>()
    private var bleBatteries: [String: Int] = [:]
    /// 蓝牙面板附近接口最近一次拉取时间（Android 10 秒节流）
    private var lastBleNearbyAt = Date.distantPast
    /// 蓝牙面板最近一次附近响应，用于按 distId 查详情（Android serverPinByNo）
    private var bleServerPins: [String: BikePin] = [:]
    /// 详情查询失败次数与下次可重试时间（Android batteryTries / batteryRetryAt）
    private var bleBatteryTries: [String: Int] = [:]
    private var bleBatteryRetryAt: [String: Date] = [:]
    private var lastRideSnapshot = ""
    /// 与 Android cachedFeeJson 一致：还车 command 回包里带 marketDescModel 时留作费用快照，
    /// 结算时 rideState 与 endPage 都拿不到金额就用它兜底。
    private var cachedFeeJson = ""
    /// 已记录过「订单状态不带开始时间」的订单号，避免每 15 秒刷一条日志
    private var noStartLoggedOrder = ""
    private var selectionGuardUntil = Date.distantPast
    private var cancellables: Set<AnyCancellable> = []

    var hasActiveOrder: Bool { !currentOrderId.isEmpty }

    /// 更新弹窗数据（Android AccountSession.Result + showUpdateDialog 组合）
    struct UpdatePrompt: Identifiable {
        let id = UUID()
        let latest: Int
        let name: String
        let notes: String
        let url: String
        let manual: Bool
    }
    private var updatePrompted = false
    /// 服务端 bikeId 参数与车锁蓝牙扫描都用 10 位车号（与 Android currentBike 一致）；
    /// 只有在车号确实未知时才退回 distId，避免拿 11 位 distId 去扫不到车锁。
    var actionBikeId: String { currentBikeNo.isEmpty ? currentBikeId : currentBikeNo }
    var payBlocked: Bool { !hasActiveOrder && !unpaidOrderId.isEmpty }
    var unpaidBills: [Bill] { bills.filter { !$0.paid && $0.due > 0.005 } }
    /// 与 Android Bills.unpaidTotal 一致：合计所有未支付账单的未付金额
    var unpaidTotal: Double { bills.filter { !$0.paid }.reduce(0) { $0 + $1.due } }
    var findTargetDistance: Double? {
        guard let findTarget, let coordinate = location.gcj else { return nil }
        return GeoGeometry.distanceMeters(
            GeoPoint(lat: coordinate.lat, lng: coordinate.lng),
            GeoPoint(lat: findTarget.lat, lng: findTarget.lng))
    }

    /// 与 Android updateFindTargetProgress 一致：离找车目标 100 米内震动提醒一次。
    private func checkNearbyBike() {
        guard !busy, !hasActiveOrder else { return }
        guard let distance = findTargetDistance else { return }
        if distance > 150 {
            nearbyNotified = false
            return
        }
        if distance > 100 || nearbyNotified { return }
        if location.accuracy > 0, location.accuracy > 80 { return }
        nearbyNotified = true
        Haptics.nearby()
        let number = findTarget?.bikeNo ?? ""
        // 与 Android 一致：这句只弹 toast（Fx.toastLong），不写顶部状态灯
        showToast("已接近车辆 \(number)，约 \(Int(distance.rounded())) 米", long: true)
        log("靠近车辆 \(number)，本机距离约 \(Int(distance.rounded())) 米")
    }

    /// 相对手机朝向的目标角度；没有罗盘数据时返回正北绝对方位角。
    var findTargetAngle: Double? {
        guard let findTarget, let coordinate = location.gcj else { return nil }
        let lat1 = coordinate.lat * Double.pi / 180
        let lat2 = findTarget.lat * Double.pi / 180
        let deltaLng = (findTarget.lng - coordinate.lng) * Double.pi / 180
        let y = sin(deltaLng) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(deltaLng)
        let bearing = atan2(y, x) * 180 / Double.pi
        return bearing - (location.heading ?? 0)
    }

    init() {
        if let url = Bundle.main.url(forResource: "appfp", withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            api.appFingerprint = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("骑行侠", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        bleMap = BleMapStore(directory: support)
        bleMap.warm()
        meituanToken = TokenVault.decrypt(Settings.string("tok", ""))
        if meituanToken.isEmpty {
            // 旧版本用明文键 meituan_token 存过 token，迁移到与 Android 同名的加密键
            let legacy = Settings.string("meituan_token", "")
            if !legacy.isEmpty {
                Settings.set("tok", TokenVault.encrypt(legacy))
                Settings.remove("meituan_token")
                meituanToken = legacy
            }
        }
        bikeSession = Settings.string("bike_session")
        if bikeSession.isEmpty {
            bikeSession = MeituanApi.newBikeSession()
            Settings.set("bike_session", bikeSession)
        }
        inputBikeNo = Settings.string("pinned_bike")
        tempLocked = !Settings.string("temp_lock_oid").isEmpty
        dropLocked = Settings.string("droplock", "1") != "0"
        satellite = Settings.bool("map_satellite")
        bleUploadEnabled = Settings.bool("ble_upload_on", true)
        searchHistory = Settings.string("bike_hist")
            .split(separator: ",").map(String.init).filter { !$0.isEmpty }
        if let data = Settings.string("ride_bills").data(using: .utf8) {
            bills = (try? JSONDecoder().decode([Bill].self, from: data)) ?? []
        }
        refreshUnpaid()
        let cachedFences = Settings.string("fences_json")
        var restored = cachedFences.isEmpty ? [] : MeituanApi.parseFences(cachedFences)
        // 与 Android restoreFences 一致：禁停区只在骑行中（带 bikeId/orderId 查询）才会返回，
        // 这里补上单独落地的那份，否则关锁/重启后地图上的红色禁停区会整片消失。
        let noPark = loadNoParkFences()
        if !noPark.isEmpty {
            restored = GeoGeometry.mergeFences(old: restored, fresh: noPark,
                                               center: location.gcj ?? GeoPoint(lat: 0, lng: 0))
        }
        if !restored.isEmpty {
            fences = restored
            let parkingCount = restored.filter { $0.type == 102 }.count
            if parkingCount > 0 { setMapState("地图：已恢复 \(parkingCount) 个停车点") }
        }
        if let lat = Double(Settings.string("drop_lat")),
           let lng = Double(Settings.string("drop_lng")) {
            dropPoint = GeoPoint(lat: lat, lng: lng)
            log("还车点保持原位置，不随定位移动")
        }
        // 与 Android restoreDrop 一致：没有历史还车点时，以默认坐标（大连 39.5072782,121.3251621）
        // 为参考找最近的 P 点中心，没有围栏就落在默认坐标本身；等定位到达后不再挪动。
        if dropPoint == nil {
            restoreDropIfNeeded(at: GeoPoint(lat: 39.5072782, lng: 121.3251621))
        }
        // 与 Android macOwnerMismatch 一致：广播内嵌 MAC 已归属别的车号时丢弃这条广播
        lock.onLog = { [weak self] text in self?.log(text) }
        lock.macOwnerConflict = { [weak self] bikeNo, mac in
            guard let self else { return false }
            let owner = self.bleMap.bikeOfMac(mac)
            return !owner.isEmpty && owner != bikeNo
        }
        lock.onObserved = { [weak self] bikeNo, mac in
            guard let self else { return }
            self.bleMap.putObserved(bikeNo: bikeNo, mac: mac)
            self.refreshBleVisibility()
            // 与 Android 一致：新扫到的车辆没有电量时，2.5 秒节流补拉附近接口。
            if self.bleBatteries[bikeNo] == nil,
               (self.bikes.first(where: { $0.bikeNo == bikeNo })?.battery ?? -1) < 0 {
                Task { await self.refreshBleNearby(minInterval: 2.5) }
            }
        }
        lock.batteryProvider = { [weak self] bikeNo in
            guard let self else { return -1 }
            return self.knownBatteryLevel(bikeNo)
                ?? self.bikes.first(where: { $0.bikeNo == bikeNo })?.battery
                ?? -1
        }
        location.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            self.objectWillChange.send()
            if !self.loggedFirstFix, self.location.gcj != nil {
                self.loggedFirstFix = true
                let accuracy = self.location.accuracy > 0 ? " (±\(Int(self.location.accuracy))m)" : ""
                self.log("首次定位 \(self.location.latText),\(self.location.lngText)\(accuracy) [系统]")
                // 与 Android applyLocation 一致：启动时红点已经初始化过，定位到达后保持原位。
                if self.dropPoint != nil {
                    self.log("还车点保持原位置，不随定位移动")
                }
            }
            self.checkNearbyBike()
        }
            .store(in: &cancellables)
        // 罗盘不可用/启动失败的通知可能异步到达（heading 失败回调），单独订阅
        location.$compassNotice.sink { [weak self] notice in
            self?.consumeCompassNotice(notice)
        }
            .store(in: &cancellables)
        lock.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // 与 Android onRequestPermissionsResult 一致：定位权限被拒/恢复时各留一条日志
        location.$denied
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] denied in
                self?.log(denied ? "定位权限被拒绝，使用默认坐标" : "定位权限已授予，重新启动定位")
            }
            .store(in: &cancellables)
    }

    // MARK: - 启动

    func bootstrap() {
        location.start()
        log("应用启动 V\(DeviceInfo.clientVersion)")
        // 与 Android 一致：启动 1.5 秒后检查版本，与账号状态无关
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await checkForUpdate(manual: false)
        }
        Task {
            await api.warmUp()
            if account.autoLogin, account.hasStoredSession {
                if account.offlineValid {
                    setStatus("离线校验通过，正在在线复核", .normal)
                }
                let result = await account.validate()
                log("账号在线复核：\(result.ok ? "通过" : result.error)")
                if !result.ok, result.error != "NETWORK" {
                    // 与 Android validateStoredAccount 一致
                    statusText = "登录失败：" + AccountSession.message(for: result.error); statusTone = .error
                }
            } else if account.hasStoredSession {
                // 与 Android resumeAccountState 一致：有历史会话但已关闭自动登录
                setStatus("未登录（已关闭自动登录）", .normal)
            }
            let token = meituanToken
            if token.isEmpty {
                // 与 Android setTokenState("EMPTY") 一致
                setStatus("未取到 Token", .error)
            } else {
                let state = await api.verifyToken(token)
                log("美团登录态检查：\(state)")
                if token == meituanToken {
                    switch state {
                    case "OK":
                        // 与 Android setTokenState("OK") 一致
                        setStatus("Token 有效", .ok)
                    case "EXPIRED":
                        meituanLoginGeneration += 1
                        meituanToken = ""
                        Settings.set("tok", "")
                        setStatus("Token 已失效，请重新登录", .error)
                    case "EMPTY":
                        setStatus("未取到 Token", .error)
                    default:
                        // 与 Android 一致：网络抖动导致的检测失败不算 Token 失效，
                        // 保持中性提示，点状态灯可重试
                        setStatus("Token 检测超时，点此重试", .neutral)
                    }
                }
            }
            startRefreshLoop()
            startAccountRecheck()
            await refreshNearby(force: true)
            await syncRideState()
            // 与 Android verifyStoredToken 一致：登录态确认后把节流清零，立刻拉一次账单
            await loadBills(showBusy: false, force: true)
            await uploadBleSeen(manual: false)
            scheduleBleMidnightUpload()
        }
    }

    /// 切到前台时恢复定位、订单与当天蓝牙数据同步。
    func resume() {
        location.start()
        Task {
            // 与 Android resumeBusinessTimers 一致：回前台把轮询重新挂上
            startRefreshLoop()
            startAccountRecheck()
            if account.hasLocalAccount, account.needsOnlineCheck(interval: 1800) {
                _ = await account.validate()
            }
            await syncRideState()
            await refreshNearby(force: false)
            await loadBills(showBusy: false)
            await uploadBleSeen(manual: false)
            scheduleBleMidnightUpload()
        }
    }

    /// 与 Android onPause 一致：退到后台停掉订单轮询、账号复查与地图采样，
    /// 避免后台常驻定位时继续发请求、继续重绘。
    func suspend() {
        refreshTask?.cancel(); refreshTask = nil
        rideSyncTask?.cancel(); rideSyncTask = nil
        accountRecheckTask?.cancel(); accountRecheckTask = nil
        mapMoveTask?.cancel(); mapMoveTask = nil
        pendingNearbyPoint = nil
        log("退到后台：已暂停订单轮询与地图采样")
    }

    /// 与 Android checkForUpdate 一致：启动自动检查会被“忽略此版本”拦截，
    /// 关于页手动检查始终给结果提示。
    func checkForUpdate(manual: Bool) async {
        if !manual, updatePrompted { return }
        // 与 Android checkUpdatesManually 一致：手动检查的进度与结果都用底部气泡（Fx.toast）
        if manual { showToast("正在检查更新…") }
        guard let info = await account.checkLatestVersion() else {
            if manual { showToast("检查更新失败，请检查网络后重试") }
            return
        }
        if info.latestVersion <= DeviceInfo.clientVersion {
            if manual {
                showToast("已是最新版本 \(DeviceInfo.versionName)（\(DeviceInfo.clientVersion)）")
            }
            return
        }
        if !manual, let ignored = Int(Settings.string("update_ignored_version")),
           info.latestVersion <= ignored {
            log("已忽略版本 \(info.latestVersion)，跳过启动提示")
            return
        }
        updatePrompted = true
        updatePrompt = UpdatePrompt(
            latest: info.latestVersion,
            name: info.versionName.isEmpty ? "6.60" : info.versionName,
            notes: info.notes,
            url: info.updateURL,
            manual: manual)
    }

    func dismissUpdatePrompt(ignore: Bool) {
        if let prompt = updatePrompt {
            if ignore {
                Settings.set("update_ignored_version", prompt.latest)
                log("已忽略版本 \(prompt.latest)")
            }
        }
        updatePrompt = nil
    }

    /// 与 Android Fx.toast 一致：只弹气泡，不动顶部状态灯。
    /// Android 对重要提示用 toastLong（约 3.5 秒），这里用 long 区分。
    func showToast(_ text: String, long: Bool = false) {
        toast = QXToast(text: text, seconds: long ? 3.5 : 2.0)
    }

    /// 与 Android MainActivity:5638-5656 的 brief 一致：日志里只留响应头 11 个字符、
    /// code 和截断到 24 字的 message，避免整包 JSON 把日志刷满。
    static func brief(_ s: String?) -> String {
        guard let s else { return "null" }
        var code = ""
        if let range = s.range(of: "\"code\":") {
            let rest = s[range.upperBound...]
            code = String(rest.prefix(while: { "0123456789-".contains($0) }))
        }
        var message = ""
        if let range = s.range(of: "\"message\":\"") {
            let rest = s[range.upperBound...]
            if let end = rest.firstIndex(of: "\"") { message = String(rest[..<end]) }
        }
        if message.count > 24 { message = String(message.prefix(24)) }
        let head = s.count > 11 ? String(s.prefix(11)) : s
        return head + "  code=" + code + (message.isEmpty ? "" : "  " + message)
    }

    func log(_ message: String) {
        // 与 Android log() 一致：账号未激活时不收日志，避免未登录时的噪声占满日志区
        guard account.hasLocalAccount else { return }
        logs.append(message)
    }

    /// 重算哪些车在地图上显示蓝牙标识。
    /// 仍走一次加锁的批量查询（逐车 supports 会 N 次加锁），但去掉多余的数组拷贝，
    /// 且集合没变化就不发布（`bleVisibleBikeNos` 也是 @Published，重复赋值会多触发一轮 body）。
    private func refreshBleVisibility() {
        var nos: [String] = []
        nos.reserveCapacity(bikes.count)
        for bike in bikes { nos.append(bike.bikeNo) }
        let visibleSet = bleMap.supportedBikeNos(nos)
        if visibleSet != bleVisibleBikeNos { bleVisibleBikeNos = visibleSet }
        var visibleList: [String] = []
        visibleList.reserveCapacity(min(visibleSet.count, bikes.count))
        for bike in bikes where visibleSet.contains(bike.bikeNo) {
            visibleList.append(bike.bikeNo)
        }
        bleVisibleList = visibleList
    }

    func clearLogs() { logs.clear() }

    /// 与 Android captureSession 一致：服务端在开锁/订单响应里可能下发 bikeSessionId，
    /// 后续 prepareLock、lock/query 必须带同一个会话号，否则服务器认不出当前订单、不下发车锁帧。
    private func captureBikeSession(_ raw: String) {
        guard !raw.isEmpty, !raw.hasPrefix("ERR") else { return }
        let value = MeituanApi.bikeSessionId(from: raw)
        guard !value.isEmpty, bikeSession != value else { return }
        bikeSession = value
        Settings.set("bike_session", value)
    }

    // MARK: - 附近车辆

    func startRefreshLoop() {
        refreshTask?.cancel()
        rideSyncTask?.cancel()
        // 与 Android 一致：附近车辆不靠定时轮询，由定位回调按「15 秒或移动 25 米」触发
        // （见 handleLocationFollow），地图移动另有 700ms 防抖触发。
        refreshTask = nil
        rideSyncTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                // 与 Android MainActivity.syncer 一致：5 秒一跳，只有骑行/临停时才查订单，
                // 且两次订单同步至少间隔 15 秒，避免空闲高频请求触发风控。
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                if (self.hasActiveOrder || self.tempLocked)
                    && Date().timeIntervalSince(self.lastRideSyncAt) >= 15 {
                    await self.syncRideState()
                }
                // 与 Android 一致：每 15 秒只刷新本机未支付缓存，服务端账单在启动、
                // 回前台和支付后再同步。
                tick += 1
                if tick % 3 == 0 { self.refreshUnpaid() }
            }
        }
    }

    private func startAccountRecheck() {
        accountRecheckTask?.cancel()
        accountRecheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_800_000_000_000)
                guard let self, self.account.hasLocalAccount,
                      self.account.needsOnlineCheck(interval: 1800) else { continue }
                let result = await self.account.validate()
                if !result.ok, result.error != "NETWORK", !self.account.hasLocalAccount {
                    self.statusText = "登录失败：" + AccountSession.message(for: result.error); statusTone = .error
                    self.accountLoginPassive = true
                    self.accountLoginRequested = true
                }
            }
        }
    }

    /// 与 Android setAccountStatus 的「重试」动作一致：重新在线校验一次账号，
    /// 失败时把原因留在卡片上（成功则由 AccountSession 清掉 lastError）。
    func retryAccountCheck() {
        guard !accountActionBusy else { return }
        accountActionBusy = true
        Task {
            defer { accountActionBusy = false }
            setStatus("正在登录…", .normal)
            let result = await account.validate()
            log("账号在线复核：\(result.ok ? "通过" : result.error)")
            if !result.ok, result.error != "NETWORK" {
                statusText = "登录失败：" + AccountSession.message(for: result.error); statusTone = .error
            }
        }
    }

    /// 开锁、还车和临停操作与 Android 一样，必须先完成一次新的在线校验。
    func validateAccountForAction() async -> Bool {
        guard account.hasLocalAccount else {
            setStatus("请先登录并激活骑行侠账号", .error)
            accountLoginRequested = true
            return false
        }
        guard !accountActionBusy else {
            setStatus("账号校验中，请稍候", .normal)
            return false
        }
        accountActionBusy = true
        defer { accountActionBusy = false }
        setStatus("账号校验中…", .ok)
        let result = await account.validate()
        guard result.ok else {
            statusText = result.error == "NETWORK" ? "网络不可用，请稍后重试" : AccountSession.message(for: result.error); statusTone = .error
            if result.error != "NETWORK", !account.hasLocalAccount {
                accountLoginPassive = true
                accountLoginRequested = true
            }
            return false
        }
        guard account.hasValidSession else {
            statusText = AccountSession.message(for: "ACCOUNT_EXPIRED"); statusTone = .error
            accountLoginPassive = true
            accountLoginRequested = true
            return false
        }
        return true
    }

    /// 与服务端订单对齐：App 重启、进程被回收、或在美团 App 里开锁/还车后，靠这一步恢复状态。
    /// 只有业务成功的响应才会改动本地状态，网络抖动不能把进行中的骑行清掉。
    func syncRideState() async {
        guard !meituanToken.isEmpty, !busy, !rideStateSyncing else { return }
        if Date().timeIntervalSince(lastActionAt) < 5 { return }
        lastRideSyncAt = Date()
        rideStateSyncing = true
        defer { rideStateSyncing = false }
        let token = meituanToken
        let raw = await api.rideState(token: token, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        captureBikeSession(raw)
        if handleTokenExpiry(raw, expectedToken: token) {
            setStatus("美团登录已失效，请重新登录", .error)
            return
        }
        guard MeituanApi.isRideStateSuccess(raw) else { return }
        let state = MeituanApi.parseRideState(raw)
        guard !state.orderId.isEmpty else {
            guard !currentOrderId.isEmpty else { return }
            let endedOrder = currentOrderId
            let endedBike = actionBikeId
            await recordSettlement(raw, orderId: endedOrder, bikeNo: endedBike,
                                   expectedToken: token, localReturn: false)
            guard token == meituanToken else { return }
            currentOrderId = ""
            currentBikeId = ""
            currentBikeNo = ""
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            lastRideSnapshot = ""
            stopRideTimer()
            setStatus("订单已结束，可在账单中查看", .normal)
            log("同步：订单已结束")
            await refreshNearby(force: true)
            await loadBills(showBusy: false)
            return
        }

        let previousOrder = currentOrderId
        let previousTemp = tempLocked
        lastRideSnapshot = raw
        tempLocked = Settings.string("temp_lock_oid") == state.orderId
        let identity = state.resolvedBikeIdentity(
            previousOrder: previousOrder, previousBikeId: currentBikeId, previousBikeNo: currentBikeNo)
        // 与 Android syncState:4756-4772 一致：新学到的车牌、首次拿到订单各记一条日志
        let learnedBikeNo = !identity.bikeNo.isEmpty && identity.bikeNo != currentBikeNo
        currentOrderId = state.orderId
        currentBikeId = identity.bikeId
        currentBikeNo = identity.bikeNo
        if learnedBikeNo { log("同步：当前车牌 \(identity.bikeNo)") }
        if previousOrder.isEmpty { log("同步：已开锁，开始计时") }
        let hasServerStart = state.startedAt > 0
        if rideTimer == nil || previousOrder != state.orderId {
            let start = hasServerStart
                ? Date(timeIntervalSince1970: state.startedAt / 1000)
                : storedRideStart() ?? Date()
            startRideTimer(at: start)
            if hasServerStart {
                log("计时起点取服务端订单开始时间：\(Int(Date().timeIntervalSince(start)))s")
            }
        } else if hasServerStart {
            // 与 Android startRideTimerAt 一致：拿到服务端订单开始时间后重新对齐。
            // 开锁瞬间用的是本地时间，订单号不变时上面的分支不会触发，
            // 这里保证计时与服务端真正对齐（偏差超过 1.5 秒才重设）。
            let serverStart = Date(timeIntervalSince1970: state.startedAt / 1000)
            // 只接受已经过去的开始时间：服务端时钟略快时不要把自己推到未来，
            // 否则会卡在 00:00 不走（Android 的 startRideTimerAt 也这么判）。
            if let current = rideStartedAt,
               serverStart < Date().addingTimeInterval(-1.5),
               abs(current.timeIntervalSince(serverStart)) > 1.5 {
                startRideTimer(at: serverStart)
                log("计时对齐订单开始时间：\(Int(Date().timeIntervalSince(serverStart)))s")
            }
        }
        if !hasServerStart, noStartLoggedOrder != state.orderId {
            // 订单响应里一个开始时间都没解析出来，计时只能按本地起算；
            // 这条日志用来确认是服务端换字段了还是解析漏了。
            noStartLoggedOrder = state.orderId
            log("订单状态未带可解析的开始时间（订单 \(state.orderId.suffix(6))），计时按本地时间")
            log("订单状态原文：\(String(raw.prefix(200)))")
        }
        if previousOrder != state.orderId {
            if !tempLocked { Settings.set("temp_lock_oid", "") }
            log("已恢复服务端订单，车辆 \(currentBikeNo)")
            markLocalBillsPaidWhileRiding()
        }
        if previousOrder != state.orderId || previousTemp != tempLocked {
            statusText = tempLocked ? "骑行中（临停）" : "骑行中"; statusTone = .ok
        }
    }

    func refreshNearby(force: Bool, at override: GeoPoint? = nil) async {
        let point = override ?? mapCenter ?? location.gcj
        // 与 Android gridSampler.setPaused(busy) 一致：开锁/还车期间暂停采样
        guard let point, !busy else { return }
        // 采样一轮要发几百个请求，必须限频：地图拖动会高频触发，
        // 不限频就会一轮未完又来一轮，把网络和主线程都压死。
        // 与 Android GridSampler 的 THROTTLE_MS=700 保持一致。
        let minInterval: TimeInterval = 0.7
        if Date().timeIntervalSince(lastNearbyAt) < minInterval {
            pendingNearbyPoint = point
            return
        }
        // 正在采样时只记住最新目标，本轮结束后立刻补跑，
        // 直接丢弃会让拖动地图后的车辆长时间停在旧位置。
        if gridSampling {
            pendingNearbyPoint = point
            return
        }
        lastNearbyAt = Date()
        gridSampling = true
        // 关键：采样放进独立任务。地图防抖任务（mapMoveTask）一 cancel，
        // 正在等待的 URLSession 请求会全部变成 -999「已取消」，整轮采样报废。
        let worker = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performNearbySample(at: point)
            self.gridSampling = false
            if let next = self.pendingNearbyPoint {
                self.pendingNearbyPoint = nil
                await self.refreshNearby(force: true, at: next)
            }
        }
        await worker.value
    }

    /// 与 Android GridSampler 的 coordKey 一致：坐标按 1e-5 取整（约 1 米），同格只留第一台车
    private static func coordKey(_ lat: Double, _ lng: Double) -> String {
        "\(Int((lat * 100_000).rounded()))_\(Int((lng * 100_000).rounded()))"
    }

    private func performNearbySample(at point: GeoPoint) async {
        // Android fetchOne 入队后还会复查 paused，这里同样再判一次
        guard !busy else { return }
        let startedAt = Date()
        setMapState("地图：网格采样中…")
        let loginGeneration = meituanLoginGeneration
        if let lastGridCenter, GeoGeometry.distanceMeters(lastGridCenter, point) > 2500 {
            // 清空是「视野整体搬家」，正常跟随时不会触发；一旦看到这条日志频繁出现，
            // 说明采样中心在多个来源之间来回跳。
            log("视野移动超过 2500 米，清空已有 \(bikeInventory.count) 辆车重新采样")
            bikeInventory.removeAll()
            coordSeen.removeAll()
            sampledKeys.removeAll()
        }
        lastGridCenter = point
        // 缩放变化超过 0.4 级：视野尺度变了，清空「已采点」按新视野整片重铺，
        // 否则去重会把新视野里的点全部当成采过的跳过，屏幕上就一直是稀的。
        let zoomChanged = abs(mapZoom - lastSampledZoom) > 0.4
        if zoomChanged {
            sampledKeys.removeAll()
            lastSampledZoom = mapZoom
        }

        let scale = Double(UIScreen.main.scale)
        // 地图首次布局前上报的尺寸可能是 0：若直接乘 scale 会得到 1×1 像素，
        // 网格退化成 6×6 个点、只覆盖几十米，表现就是“附近上万台车只显示几十辆”。
        let screen = UIScreen.main.bounds.size
        let logicalWidth = mapWidth > 2 ? mapWidth : Double(max(1, screen.width))
        let logicalHeight = mapHeight > 2 ? mapHeight : Double(max(1, screen.height))
        let width = max(1, logicalWidth * scale)
        let height = max(1, logicalHeight * scale)
        let cosLat = max(0.01, cos(point.lat * .pi / 180))
        let metersPerPixel = 156543.03392 * cosLat / pow(2, mapZoom)
        let span = max(width, height) * metersPerPixel
        // 两段式采样：先用 16×16 的粗网格，一两秒内把整屏铺上一层车（滑动后马上能看到），
        // 再按 130 米点距补细网格。点数配合低并发控制在十几秒内跑完。
        // 下限 16：放大后视野变小、点数不能跟着缩到 10 以内，否则点距还是原来那么稀。
        let maxN = min(36, max(16, Int(ceil(span / 130)) + 1))
        let coarse = await samplePass(count: min(16, maxN), point: point,
                                      width: width, height: height,
                                      metersPerPixel: metersPerPixel, cosLat: cosLat,
                                      loginGeneration: loginGeneration)
        var result = coarse
        if maxN > 16, !Task.isCancelled {
            let fine = await samplePass(count: maxN, point: point,
                                        width: width, height: height,
                                        metersPerPixel: metersPerPixel, cosLat: cosLat,
                                        loginGeneration: loginGeneration)
            result = (coarse.points + fine.points, coarse.raw + fine.raw,
                      coarse.failed + fine.failed)
        }
        // 带上耗时和请求数：用户反馈「挪一下要等很久」时，可直接从日志判断
        // 时间花在网络上还是排在队列里，不必再猜。
        let cost = String(format: "%.1f", Date().timeIntervalSince(startedAt))
        // 「回包条数」与「累计」分开打：前者是服务端到底给了多少，
        // 后者是去重后留下多少，能直接看出是接口给得少还是网格太稀重复太多。
        log("采样完成：显示 \(bikes.count) 辆，累计 \(bikeInventory.count) 辆，"
            + "回包 \(result.raw) 条 / \(result.points) 个点（失败 \(result.failed) 个），耗时 \(cost) 秒")
        lock.refreshBatteries()
    }

    /// 判断一次回包是不是正常的业务响应：
    /// 空串、ERR、以及不含任何业务 JSON 的（被 WAF/限流挡掉）都算失败，需要补采；
    /// 正常返回但车辆列表为空的（那片确实没车）不算失败，不重复请求。
    private static func looksLikeBikeResponse(_ raw: String) -> Bool {
        if raw.isEmpty || raw.hasPrefix("ERR") { return false }
        return raw.contains("distId") || raw.contains("bikeList") || raw.contains("\"code\"")
    }

    /// 采样点去重用的 key：经纬度按约 60 米取整再哈希，同一格只请求一次。
    private static func gridKey(_ point: GeoPoint) -> Int {
        let perDegree = 111_320.0
        let y = Int((point.lat * perDegree / 60).rounded())
        let x = Int((point.lng * perDegree * max(0.01, cos(point.lat * .pi / 180)) / 60).rounded())
        return x &* 73_856_093 ^ y
    }

    /// 一轮网格采样：把 count×count 个点铺满当前可视范围，并发请求后合并进 bikeInventory 并上屏。
    /// 返回（点数, 回包条数），供外层日志统计。
    private func samplePass(count: Int, point: GeoPoint, width: Double, height: Double,
                            metersPerPixel: Double, cosLat: Double,
                            loginGeneration: Int) async -> (points: Int, raw: Int, failed: Int) {
        let half = count / 2
        let lo = -half, hi = count - 1 - half
        let denominator = Double(max(1, count - 1))
        let dLat = (height * metersPerPixel / denominator) / 111320
        let dLng = (width * metersPerPixel / denominator) / (111320 * cosLat)
        var points: [GeoPoint] = []
        points.reserveCapacity(count * count)
        for dy in lo...hi {
            for dx in lo...hi {
                points.append(GeoPoint(lat: point.lat + Double(dy) * dLat,
                                       lng: point.lng + Double(dx) * dLng))
            }
        }
        // 只请求还没采过的点：拖动后新增的往往只有边缘一条，几十个请求就能补上，
        // 而不是每次都把整屏 1600 个点重打一遍。
        points = points.filter { !sampledKeys.contains(Self.gridKey($0)) }
        guard !points.isEmpty else { return (0, 0, 0) }
        for p in points { sampledKeys.insert(Self.gridKey(p)) }

        let api = self.api
        // 16 路并发滑动窗口（HttpTransport 8 个 session × 2 条连接）。
        // 日志里的规律：4.8 秒打完 1744 个请求（约 360 个/秒）时只回包 1159 条，
        // 10.4 秒打完同样点数（约 170 个/秒）时回包 3684 条——
        // 请求打得太密会被中间层挡掉一部分，降速反而拿到的车更多。
        let maxConcurrent = 16
        var values = [String](repeating: "", count: points.count)
        // 3 轮补采：服务端对同一批并发请求会间歇性返回空/错误（同一区域连续两轮
        // 会出现 1159 条和 3684 条两种回包），失败的点隔 300 毫秒再补一次就能捡回来。
        // 只补「响应不像正常业务回包」的点，确实没车的点不会重复请求。
        var pending = Array(points.indices)
        for attempt in 0..<3 {
            guard !pending.isEmpty else { break }
            if attempt > 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
            let queue = pending
            await withTaskGroup(of: (Int, String).self) { group in
                var cursor = 0
                for _ in 0..<min(maxConcurrent, queue.count) {
                    let index = queue[cursor]
                    cursor += 1
                    let sample = points[index]
                    group.addTask {
                        let raw = await api.nearbyBikesRaw(token: "",
                                                           lat: String(format: "%.6f", sample.lat),
                                                           lng: String(format: "%.6f", sample.lng))
                        return (index, raw)
                    }
                }
                var added = cursor
                for await (index, raw) in group {
                    values[index] = raw
                    guard added < queue.count else { continue }
                    let next = queue[added]
                    added += 1
                    let sample = points[next]
                    group.addTask {
                        let raw = await api.nearbyBikesRaw(token: "",
                                                           lat: String(format: "%.6f", sample.lat),
                                                           lng: String(format: "%.6f", sample.lng))
                        return (next, raw)
                    }
                }
            }
            pending = pending.filter { !Self.looksLikeBikeResponse(values[$0]) }
        }
        let responses = values
        guard loginGeneration == meituanLoginGeneration else {
            log("登录状态已变化，丢弃旧地图采样结果")
            return (points.count, 0, points.count)
        }
        // 失败请求数：回包太少时要能一眼看出是「服务端没车」还是「请求被拒」。
        let failed = responses.reduce(0) { $0 + (Self.looksLikeBikeResponse($1) ? 0 : 1) }
        if failed > 0, let sample = responses.first(where: { !Self.looksLikeBikeResponse($0) }) {
            log("请求失败 \(failed)/\(points.count) 个，样本：\(sample.prefix(80))")
        }
        // 采不到车时打印一次状态分布：区分网络错误、WAF 限流（403/429）还是服务端确实返回空。
        if !responses.contains(where: { $0.contains("\"bike\"") }) {
            var counts: [String: Int] = [:]
            for item in responses {
                let status = item.split(separator: " ", maxSplits: 1).first.map(String.init) ?? "空"
                counts[status, default: 0] += 1
            }
            let summary = counts.sorted { $0.value > $1.value }.prefix(3)
                .map { "\($0.key)×\($0.value)" }.joined(separator: " ")
            let first = responses.first(where: { !$0.isEmpty })?.prefix(120) ?? ""
            log("采样为空：\(responses.count) 个请求 [\(summary)] 首个响应 \(first)")
        }
        // 几百份响应在主线程解析会直接卡住界面，放到后台解析，主线程只做字典合并。
        let parsed = await Task.detached(priority: .userInitiated) { () -> [(String, [BikePin])] in
            responses.map { ($0, MeituanApi.parseBikePins($0, grid: 0)) }
        }.value

        var newPins: [BikePin] = []
        for (raw, pins) in parsed {
            if raw.hasPrefix("ERR") { continue }
            guard raw.contains("\"bike\"") else { continue }
            for pin in pins {
                guard !pin.distId.isEmpty else { continue }
                // distId 已存在就直接覆盖并登记坐标；新 distId 若坐标已出现过就跳过。
                // 坐标按 1e-5 取整（约 1 米），同一个车位只留第一台车。
                let coordinateKey = Self.coordKey(pin.lat, pin.lng)
                if let old = bikeInventory[pin.distId] {
                    var updated = pin
                    if updated.remainMileage < 0 { updated.remainMileage = old.remainMileage }
                    if updated.serverDistance.isEmpty { updated.serverDistance = old.serverDistance }
                    bikeInventory[pin.distId] = updated
                    coordSeen.insert(coordinateKey)
                    continue
                }
                if coordSeen.contains(coordinateKey) { continue }
                coordSeen.insert(coordinateKey)
                bikeInventory[pin.distId] = pin
                newPins.append(pin)
            }
        }
        func byDistance(_ bike: BikePin) -> Double {
            GeoGeometry.distanceMeters(point, GeoPoint(lat: bike.lat, lng: bike.lng))
        }
        // 不再按数量裁剪：屏幕里的车一辆都不能少，也不设上限。
        let sorted = bikeInventory.values.sorted { byDistance($0) < byDistance($1) }
        // 内容没变就不要重新赋值：@Published 每次写入都会让主界面整体重算
        if sorted != bikes { bikes = sorted }
        // 只把本轮新出现、且还没记录过的车辆写进蓝牙映射表
        let fresh = newPins.filter { !$0.mac.isEmpty && !$0.bikeNo.isEmpty }
        applyServerMacMap(newPins)
        if !fresh.isEmpty {
            let pairs = fresh.map { (bikeNo: $0.bikeNo, mac: $0.mac) }
            let store = bleMap
            Task.detached(priority: .utility) { store.putMany(pairs) }
        }
        setMapState("地图：显示 \(bikes.count) / 累计 \(bikeInventory.count) 辆")
        return (points.count, parsed.reduce(0) { $0 + $1.1.count }, failed)
    }

    @discardableResult
    func refreshFences(at override: GeoPoint? = nil, force: Bool = false) async -> Bool {
        let point = override ?? mapCenter ?? location.gcj
        if fenceRefreshing { return false }
        guard !Task.isCancelled, !meituanToken.isEmpty, let point else { return false }
        fenceRefreshing = true
        defer { fenceRefreshing = false }
        let queryPoint = dropPoint ?? point
        let token = meituanToken
        let loginGeneration = meituanLoginGeneration
        let bike = currentBikeId
        let order = currentOrderId

        func query(_ p: GeoPoint, type: String = "2") async -> String {
            // 与 Android MainActivity 一致：queryFences 的 uuid 参数固定传空串
            await api.queryFences(token: token,
                                  lat: String(format: "%.7f", p.lat),
                                  lng: String(format: "%.7f", p.lng),
                                  bikeSession: bikeSession, uuid: "",
                                  bike: bike, orderId: order, queryType: type)
        }

        let raw = await query(queryPoint)
        guard token == meituanToken, loginGeneration == meituanLoginGeneration else { return false }
        guard raw.contains("fenceData"), !raw.hasPrefix("ERR") else {
            log("围栏查询无数据，保留现有围栏")
            return false
        }
        var fresh = MeituanApi.parseFences(raw)
        fresh.append(contentsOf: MeituanApi.parseFences(await query(queryPoint, type: "1")))

        let cosLat = max(0.2, cos(queryPoint.lat * .pi / 180))
        var offsets: [(Double, Double)] = []
        for iy in -1...1 {
            for ix in -1...1 where ix != 0 || iy != 0 {
                offsets.append((Double(iy) * 0.0022, Double(ix) * 0.0029 / cosLat))
            }
        }
        let outerLat = 0.004, outerLng = 0.0052 / cosLat
        offsets.append(contentsOf: [(outerLat, 0), (-outerLat, 0), (0, outerLng), (0, -outerLng),
                                    (outerLat, outerLng), (outerLat, -outerLng),
                                    (-outerLat, outerLng), (-outerLat, -outerLng)])
        let farLat = 0.0068, farLng = 0.0088 / cosLat
        offsets.append(contentsOf: [(farLat, farLng), (farLat, -farLng),
                                    (-farLat, farLng), (-farLat, -farLng)])
        for (dy, dx) in offsets {
            let p = GeoPoint(lat: queryPoint.lat + dy, lng: queryPoint.lng + dx)
            let response = await query(p)
            if response.contains("fenceData") {
                fresh.append(contentsOf: MeituanApi.parseFences(response))
            }
        }
        guard !fresh.isEmpty else {
            // 与 Android loadFences 一致：解析为空时保留现有围栏
            log("围栏解析为空，保留现有 \(fences.count) 个")
            return false
        }
        guard token == meituanToken, loginGeneration == meituanLoginGeneration else { return false }
        fences = GeoGeometry.mergeFences(old: fences, fresh: fresh, center: queryPoint)
        saveFenceCache()
        saveNoParkFences(fences)
        // 与 Android loadFences 一致：围栏刷新后按新 P 点重刷红点颜色并留一条日志
        if let drop = dropPoint {
            log(GeoGeometry.isInParking(drop, fences: fences)
                ? "还车点在 P 点内，已切换绿色 ✓" : "还车点不在 P 点内")
        }
        let parkingCount = fences.filter { $0.type == 102 }.count
        let noParkCount = fences.filter { $0.type == 103 }.count
        setMapState("地图：已找到 \(parkingCount) 个停车点")
        var typeCounts: [Int: Int] = [:]
        for fence in fences { typeCounts[fence.type, default: 0] += 1 }
        let typeText = typeCounts.keys.sorted()
            .map { "\($0):\(typeCounts[$0] ?? 0)" }
            .joined(separator: " ")
        log("停车点已加载: \(parkingCount) 个（判定外扩 \(Int(GeoGeometry.parkingPadMeters)) 米）"
            + (noParkCount > 0 ? "，禁停区 \(noParkCount) 个（红色）" : "")
            + "，围栏类型 \(typeText)")
        if dropAutoPlaced, let ref = dropPoint {
            // 初始化时还没有围栏缓存、红点先落在当前坐标的情况；围栏到达后按安卓
            // restoreDrop 的规则吸附到最近的 P 点中心（安卓不设距离上限）。
            if let nearest = GeoGeometry.nearestParkingCenter(ref, fences: fences) {
                dropPoint = nearest
                saveDropPoint(nearest)
                let distance = GeoGeometry.distanceMeters(ref, nearest)
                log(String(format: "还车点已摆到最近 P 点中心 %.6f,%.6f（距 %.0f 米）",
                           nearest.lat, nearest.lng, distance))
            }
            dropAutoPlaced = false
        } else if dropPoint == nil {
            dropPoint = GeoGeometry.nearestParkingCenter(point, fences: fences) ?? point
            if let dropPoint { saveDropPoint(dropPoint) }
        }
        return true
    }

    /// 与 Android restoreDrop 完全一致：没有历史还车点时，取距离当前坐标最近的 P 点中心；
    /// 没有围栏才退回当前坐标。安卓 for 循环里不设距离上限，这里同样不设。
    private func restoreDropIfNeeded(at point: GeoPoint) {
        guard dropPoint == nil else { return }
        if let nearest = GeoGeometry.nearestParkingCenter(point, fences: fences) {
            dropPoint = nearest
            saveDropPoint(nearest)
            let distance = GeoGeometry.distanceMeters(point, nearest)
            log(String(format: "还车点已摆到最近 P 点中心 %.6f,%.6f（距 %.0f 米）",
                       nearest.lat, nearest.lng, distance))
        } else {
            dropPoint = point
            saveDropPoint(point)
            dropAutoPlaced = true
            log(String(format: "还车点已摆到默认坐标 %.6f,%.6f", point.lat, point.lng))
        }
    }

    func mapCenterDidChange(_ point: GeoPoint) {
        mapCenter = point
        // 缩放变化必须重新采样：视野尺度变了，旧网格的点距已经不匹配，
        // 不重铺就会一直是放大前那层稀疏数据。
        let zoomChanged = abs(mapZoom - lastSampledZoom) > 0.4
        // 与 Android applyLocation 的跟随分支一致：程序化跟随定位引起的中心变化按
        // 「15 秒或移动 25 米」节流，否则原地 GPS 抖动会让采样每 0.7 秒重跑一轮。
        // 用户拖动地图（中心不在本机位置上）仍走下面的 250ms 防抖。
        if !zoomChanged, let fix = location.gcj, GeoGeometry.distanceMeters(point, fix) <= 3 {
            let now = Date()
            let moved = lastFollowCenter.map { GeoGeometry.distanceMeters($0, point) }
                ?? .greatestFiniteMagnitude
            if now.timeIntervalSince(lastFollowAt) < 15, moved <= 25 { return }
            lastFollowAt = now
            lastFollowCenter = point
        }
        mapMoveTask?.cancel()
        mapMoveTask = Task { [weak self] in
            // 与 Android 的相机变化回调一致：手势结束后 postDelayed 250ms 就采样，
            // 这里原来是 700ms，等于每次挪地图都多等半秒才发请求。
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshNearby(force: true, at: point)
        }
    }

    func refreshMapAtCenter() async {
        guard let mapCenter else {
            setStatus("等待地图定位", .normal)
            return
        }
        await refreshNearby(force: true, at: mapCenter)
        statusText = "已刷新当前地图区域 · \(bikes.count) 辆"; statusTone = .ok
    }

    /// 与 Android bikeNoOf 一致：优先服务端车号，其次从 distId 本地解码，
    /// 再退回蓝牙广播记录（服务端只给了 MAC 的车），最后才用 distId 兜底。
    /// 列表展示、响铃、编号直查都用这个结果，避免只拿到 distId 的车显示成 11 位。
    func bikeNumber(_ bike: BikePin) -> String {
        var number = bike.bikeNo
        if number.isEmpty { number = DistIdDecoder.decode(bike.distId) }
        if number.isEmpty, !bike.mac.isEmpty { number = bleMap.bikeOfMac(bike.mac) }
        if number.isEmpty { number = bike.distId }
        return number
    }

    func selectBike(_ bike: BikePin, moveMap: Bool = false) {
        selectionGuardUntil = Date().addingTimeInterval(10)
        let number = bike.bikeNo.isEmpty ? bike.distId : bike.bikeNo
        let battery = bike.battery >= 0 ? "\(bike.battery)%" : "未知"
        log("点选车辆 \(number)  电量 \(battery)  distId=\(bike.distId)")
        applyBikeSelection(bike, moveMap: moveMap)
    }

    /// 与 Android MainActivity:355-362 的 setOnMapTouch 一致：用户重新操作地图就解除
    /// 「刚选过车」的准星保护，否则把地图拖到别的车上压准星也选不中它。
    func mapTouchedByUser() {
        selectionGuardUntil = .distantPast
    }

    /// 准星自动选车不能覆盖用户刚刚点选或搜索的目标。
    func autoSelectBike(_ bike: BikePin) {
        guard Date() >= selectionGuardUntil else { return }
        // 与 Android pickCrosshair 一致：准星压到的还是当前选中的那辆车时直接返回，
        // 不再重复写「准星选中车辆」日志和状态灯
        if bike.distId == selectedBike?.distId { return }
        log("准星选中车辆 \(bike.bikeNo.isEmpty ? bike.distId : bike.bikeNo)")
        applyBikeSelection(bike, moveMap: false)
    }

    private func applyBikeSelection(_ bike: BikePin, moveMap: Bool) {
        selectedBike = bike
        // 与 Android selectBike 一致：优先用车号，其次 distId 本地解码，都没有才退回 distId
        var show = bike.bikeNo
        if show.isEmpty { show = DistIdDecoder.decode(bike.distId) }
        if show.isEmpty { show = bike.distId }
        inputBikeNo = show
        // 只有 10 位车号才写盘：pinned_bike 下次启动会填回输入框，写入 11 位 distId 会污染开锁参数
        if show.count == 10, show.isASCIIDigits { Settings.set("pinned_bike", show) }
        // 与 Android selectBike 里 setFindTarget 的条件一致：只有 10 位数字编号才当找车目标
        // （罗盘、接近提醒用），其它情况保留原目标不动；更换目标才重新武装接近提醒。
        if show.count == 10, show.isASCIIDigits {
            if findTarget?.bikeNo != show { nearbyNotified = false }
            var target = bike
            target.bikeNo = show
            findTarget = target
            // 记下这一辆，供「定位上一个车辆」按钮再次定位
            lastBikeNo = show
        }
        if moveMap {
            focusFollowGPS = false
            focusPoint = GeoPoint(lat: bike.lat, lng: bike.lng)
            focusVersion += 1
        }
        statusText = "已选 \(show)"; statusTone = .ok
    }

    func toggleCompass() {
        // 与 Android toggleCompass 一致：没有找车目标时只提示，不自己补选车辆。
        guard findTarget != nil else {
            setStatus("请先扫码或输入 10 位编号找车", .error)
            return
        }
        compassEnabled.toggle()
        location.setCompassActive(compassEnabled)
        consumeCompassNotice()
    }

    /// 与 Android 罗盘提示一致：设备不支持或启动失败时关掉罗盘并把原因写进状态行。
    private func consumeCompassNotice(_ notice: String? = nil) {
        let value = notice ?? location.compassNotice
        guard !value.isEmpty, value != lastCompassNotice else { return }
        lastCompassNotice = value
        if value == "当前设备不支持罗盘" { compassEnabled = false }
        statusText = value
        log(value)
    }

    func clearFindTarget() {
        findTarget = nil
        compassEnabled = false
        location.setCompassActive(false)
    }

    func focusOnUser() {
        guard let point = location.gcj else {
            setStatus("等待定位", .normal)
            return
        }
        focusFollowGPS = true
        focusPoint = GeoPoint(lat: point.lat, lng: point.lng)
        focusVersion += 1
        // 主动回中必须立刻看到最新车辆，清掉跟随节流
        lastFollowAt = .distantPast
        lastFollowCenter = nil
        // 与 Android backToMyLocation 一致
        log(String(format: "回到 GPS 位置 %.6f,%.6f", point.lat, point.lng))
        setMapState("地图：已定位")
    }

    func setDropLocked(_ locked: Bool) {
        dropLocked = locked
        Settings.set("droplock", locked ? "1" : "0")
        // 与 Android SettingsDialog 一致：按「切换后的状态」给提示，走底部气泡
        // （设置页全屏覆盖，状态灯看不到）
        showToast(locked ? "红点已锁定，可还车" : "红点已解锁，可拖动")
        log(locked ? "红点已锁定，拖动无效" : "红点已解锁，可拖动到 P 点")
    }

    func updateDropPoint(_ point: GeoPoint) {
        dropPoint = point
        dropAutoPlaced = false
        saveDropPoint(point)
        // 与 Android MapHelper.onMoved 一致：只写两条日志 + 一行地图状态，不动顶部状态灯
        let inParking = GeoGeometry.isInParking(point, fences: fences)
        log(inParking ? "关锁位置在停车点内 ✓" : "关锁位置不在停车点 ⚠")
        setMapState(inParking ? "地图：✓ 还车点合法" : "地图：⚠ 还车点不在P点")
        log("提示：在「设置」里解锁红点后可直接拖动红点，拖好再锁定即可还车")
    }

    private func saveDropPoint(_ point: GeoPoint) {
        Settings.set("drop_lat", String(point.lat))
        Settings.set("drop_lng", String(point.lng))
    }

    private func saveFenceCache() {
        Settings.set("fences_json", MeituanApi.fencesJSON(fences))
    }

    /// 与 Android saveNoParkFences 一致：禁停区（103 及其它非 P 点围栏）单独落地，
    /// 这类围栏只在骑行中才查得到，关锁后要靠这份缓存继续画出来。
    private func saveNoParkFences(_ list: [Fence]) {
        var lines: [String] = []
        for fence in list where fence.type != 102 && fence.points.count >= 3 {
            guard lines.count < 60 else { break }
            let points = fence.points
                .map { String(format: "%.6f,%.6f", $0.lng, $0.lat) }
                .joined(separator: ";")
            lines.append("\(fence.type)|\(fence.id)|\(points)")
        }
        if !lines.isEmpty { Settings.set("nopark_json", lines.joined(separator: "\n")) }
    }

    /// 与 Android loadNoParkFences 一致：读回单独落地的禁停区
    private func loadNoParkFences() -> [Fence] {
        let text = Settings.string("nopark_json")
        guard !text.isEmpty else { return [] }
        var out: [Fence] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count >= 3, !parts[2].isEmpty, let type = Int(parts[0]) else { continue }
            var fence = Fence()
            fence.type = type
            fence.id = String(parts[1])
            for pair in parts[2].split(separator: ";") {
                let xy = pair.split(separator: ",")
                guard xy.count == 2,
                      let lng = Double(xy[0].trimmingCharacters(in: .whitespaces)),
                      let lat = Double(xy[1].trimmingCharacters(in: .whitespaces)) else { continue }
                fence.points.append(GeoPoint(lat: lat, lng: lng))
            }
            if fence.points.count >= 3 { out.append(fence) }
        }
        return out
    }

    func addSearchHistory(_ query: String) {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        searchHistory.removeAll { $0 == value }
        searchHistory.insert(value, at: 0)
        if searchHistory.count > 8 { searchHistory.removeLast(searchHistory.count - 8) }
        Settings.set("bike_hist", searchHistory.joined(separator: ","))
    }

    func removeSearchHistory(_ value: String) {
        searchHistory.removeAll { $0 == value }
        Settings.set("bike_hist", searchHistory.joined(separator: ","))
        // 与 Android drawHist 一致：删除后写一条日志
        log("已删除搜索历史 \(value)")
    }

    func clearSearchHistory() {
        searchHistory.removeAll()
        Settings.set("bike_hist", "")
        log("搜索历史已清空")
    }

    // MARK: - 开锁

    /// 扫码开锁：只读校验可重试，command 只发一次，最终必须拿到服务端订单号。
    func unlock(bikeNo rawBikeNo: String) async {
        let bikeNo = rawBikeNo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await validateAccountForAction() else { return }
        guard !meituanToken.isEmpty else {
            setStatus("未登录", .error)
            log("未取到 token，已弹窗提示先登录")
            needLoginPrompt = true
            return
        }
        let token = meituanToken
        guard !payBlocked else {
            // 与 Android doUnlockAfterAccount:5906-5923 一致：有未支付订单就直接去美团支付，
            // 没装美团由 openPayment 弹「未安装美团」引导安装，不在这里另写提示。
            log("开锁被拦：存在未支付订单 \(unpaidOrderId)")
            openPayment()
            return
        }
        guard (6...12).contains(bikeNo.count), bikeNo.isASCIIDigits else {
            setStatus("请先输入或扫描车牌号", .error)
            log("车牌号无效：\(bikeNo)")
            return
        }
        // 与 Android MainActivity:5938-5942 一致：账号校验期间编码栏被改过时，
        // 仍按扫码车辆执行，并把编码栏回填成这次实际开锁的车。
        if inputBikeNo.trimmingCharacters(in: .whitespacesAndNewlines) != bikeNo {
            log("账号校验期间编号发生变化，仍按扫码车辆 \(bikeNo) 执行")
            inputBikeNo = bikeNo
        }
        // 与 Android doUnlockAfterAccount 一致：不在这里拦截已有订单，
        // 交给 unlock check 返回 505/500/102504 走「恢复骑行状态」分支。
        guard let point = location.gcj else {
            setStatus("等待定位", .normal)
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }

        // 与 Android 一致：每次开锁生成新会话，后续还车继续使用。
        bikeSession = MeituanApi.newBikeSession()
        Settings.set("bike_session", bikeSession)
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)

        log("开锁 \(bikeNo)")
        setStatus("正在校验车辆", .normal)
        let check = await unlockCheckWithRetry(token: token, bike: bikeNo, lat: lat, lng: lng)
        guard token == meituanToken else { return }
        captureBikeSession(check)
        // 与 Android MainActivity:5962 一致：check 不论成败都写一条回包日志
        log("check  " + Self.brief(check))
        let checkCode = MeituanApi.responseCode(check)
        // 与 Android 一致：车辆仍在本账号订单里（骑行/临停）时自动恢复，不把用户卡在错误提示。
        if ["505", "500", "102504"].contains(checkCode) {
            setStatus("订单仍在你名下，尝试解除临停", .normal)
            let recovery = await recoverRidingOrder(bikeNo: bikeNo, token: token, check: check)
            if recovery.ok { return }
            if !recovery.failure.isEmpty {
                // 与 Android MainActivity:6017-6018 一致：失败原因取临时解锁回包，不是 check 回包
                log("临时解锁失败 → " + Self.brief(recovery.failure))
                statusText = actionError(recovery.failure, fallback: "临时解锁失败",
                                         expectedToken: token)
                statusTone = .error
                return
            }
            statusText = actionError(check, fallback: "车辆仍在你的订单中", expectedToken: token); statusTone = .error
            return
        }
        guard MeituanApi.isTokenValidResponse(check) else {
            let msg = self.actionError(check, fallback: "车辆校验未通过", expectedToken: token)
            setStatus(msg, .error)
            // 与 Android doUnlockAfterAccount:6027 一致：失败原因写进运行日志
            log("开锁中止：" + msg)
            if checkCode == "607" {
                // 607 是美团自己的欠费拦截：立刻复查账单，让入口切成支付。
                log("复查未支付账单")
                lastBillsAt = .distantPast
                Task { await self.loadBills(showBusy: false) }
            }
            return
        }

        if MeituanApi.hasUnlockBikeMismatch(check, requestedBike: bikeNo) {
            var returned = JsonScan.findField(check, "bikeNo")
            if returned.count != 10 || !returned.isASCIIDigits { returned = JsonScan.findField(check, "bikeId") }
            setStatus("车辆校验不一致，已停止开锁", .error)
            // 与 Android doUnlockAfterAccount:6049 一致：把服务端返回的车号记下来
            log("开锁中止：扫码车辆 \(bikeNo)，服务端返回 \(returned)")
            return
        }
        let requestId = UUID().uuidString
        setStatus("正在下发开锁指令", .normal)
        let command = await api.unlockCommand(token: token, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid, requestId: requestId)
        guard token == meituanToken else { return }
        captureBikeSession(command)
        // 与 Android MainActivity:6059 一致：command 不论成败都写一条回包日志
        log("command " + Self.brief(command))
        guard MeituanApi.isTokenValidResponse(command) else {
            statusText = self.actionError(command, fallback: "开锁指令未受理", expectedToken: token); statusTone = .error
            return
        }

        // 与 Android MainActivity:6070-6076 一致：计费规则只取 command 回包并无条件覆盖，
        // 回包没带字段时 parsePricing 会落回默认档（1.5 元 / 10 分钟 / 1 元每 10 分钟）。
        pricing = MeituanApi.parsePricing(command)
        currentOrderId = MeituanApi.orderId(from: command)
        if currentOrderId.isEmpty { currentOrderId = MeituanApi.orderId(from: check) }
        currentBikeNo = bikeNo
        currentBikeId = bikeNo
        // 与 Android :6072-6074 一致：命令一受理就先给反馈，后面还要轮询确认订单
        setStatus("车锁已响应，正在确认订单…", .ok)

        var btCommand = JsonScan.findField(check, "btCommand")
        if btCommand.count <= 10 || btCommand == "null" {
            btCommand = JsonScan.findField(command, "btCommand")
        }
        var mac = JsonScan.findField(check, "macAddress")
        if mac.isEmpty || mac == "null" { mac = JsonScan.findField(check, "btMacAddress") }
        if mac.isEmpty || mac == "null" { mac = JsonScan.findField(command, "macAddress") }
        if mac == "null" { mac = "" }
        if !mac.isEmpty { bleMap.put(bikeNo: bikeNo, mac: mac) }
        if btCommand.count > 10, btCommand != "null" {
            if mac.count < 17 {
                // 与 Android 一致：有帧但没有车锁 MAC，只走远程
                bleTip("未下发车锁蓝牙地址，走远程开锁")
            } else if !lock.bluetoothReady {
                // 与 Android MainActivity:6105-6106 一致：有帧、有 MAC 但蓝牙没开
                bleTip("蓝牙未开启，直接远程开锁")
            } else {
                // 与 Android 一致：蓝牙补发在独立线程执行，查询轮询立即开始，不等蓝牙
                log("蓝牙已开启，正在主动尝试蓝牙开锁")
                Task { await self.sendRideCommandFrame(btCommand, bikeNo: bikeNo, mac: mac, expectedToken: token) }
            }
        } else {
            bleTip(lock.bluetoothReady
                ? "本次未下发蓝牙开锁帧，走远程开锁" : "蓝牙未开启，直接远程开锁")
        }

        let interval = min(5, max(1, Int(JsonScan.findField(command, "interval")) ?? 2))
        let timeout = min(90, max(15, Int(JsonScan.findField(command, "timeout")) ?? 30))
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        var attempt = 0
        while Date() < deadline {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            }
            let query = await api.unlockQuery(token: token, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid,
                                              requestId: requestId, orderId: currentOrderId)
            guard token == meituanToken else { return }
            captureBikeSession(query)
            let confirmedOrder = MeituanApi.orderId(from: query)
            if !confirmedOrder.isEmpty {
                currentOrderId = confirmedOrder
                tempLocked = false
                Settings.set("temp_lock_oid", "")
                inputBikeNo = bikeNo
                Settings.set("pinned_bike", bikeNo)
                // 与 Android 一致：开锁确认时就尝试用订单里的开始时间对齐计时，
                // 解析不到才退回本地时间。
                let orderStart = MeituanApi.rideStartMillis(query)
                startRideTimer(at: orderStart > 0
                               ? Date(timeIntervalSince1970: Double(orderStart) / 1000)
                               : Date())
                lastActionAt = Date()
                markLocalBillsPaidWhileRiding()
                statusText = "开锁订单已确认 · \(String(confirmedOrder.suffix(6)))"; statusTone = .ok
                Haptics.success()
                log("query   订单已建立，等待车锁执行")
                // 与 Android 一致：围栏在后台 loadFences，不阻塞开锁收尾。
                // 这里原来 await 了一整轮栅格扫描（中心 2 个 + 周边 16 个串行请求），
                // 开锁确认后按钮还要空等好几秒才恢复。
                Task { await self.refreshFences() }
                return
            }
            if handleTokenExpiry(query, expectedToken: token) {
                setStatus("美团登录已失效，请重新登录", .error)
                return
            }
            // 与 Android MainActivity:6159 一致：每轮未确认都记一轮，便于判断卡在第几次
            log("query   \(attempt) 等待车辆响应 loopFlag=\(JsonScan.findField(query, "loopFlag"))")
            attempt += 1
        }

        // command 已返回订单号时先进入待确认骑行态，避免诱导用户重复下单。
        if !currentOrderId.isEmpty {
            let orderStart = MeituanApi.rideStartMillis(command)
            startRideTimer(at: orderStart > 0
                           ? Date(timeIntervalSince1970: Double(orderStart) / 1000)
                           : Date())
            lastActionAt = Date()
        }
        log("服务端尚未确认开锁订单，App 会继续同步状态")
        setStatus("开锁结果待确认，请勿重复操作", .error)
    }

    /// 与 Android MainActivity:5830-5873 的 unlockCheckWithRetry 一致：
    /// 第一条 check 失败、或超过 2.5 秒没有返回时并发补发一次只读检查，
    /// 任意一条拿到 HTTP 回包就继续，整体最多等 12 秒。
    /// command 永远只发一次，不会因为重试而重复下单。
    private func unlockCheckWithRetry(token: String, bike: String,
                                      lat: String, lng: String) async -> String {
        let api = self.api
        let session = bikeSession
        let uuidHeader = uuid
        // 哨兵值：与真实回包（JSON 文本）不可能相同
        let slow = "\u{0}check-slow"
        let deadline = "\u{0}check-deadline"
        func request() async -> String {
            let value = await api.unlockCheckScan(token: token, bike: bike, lat: lat, lng: lng,
                                                  bikeSession: session, uuid: uuidHeader)
            return value.isEmpty ? "ERR 开锁 check 无响应" : value
        }
        return await withTaskGroup(of: String.self) { group in
            group.addTask { await request() }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                return slow
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                return deadline
            }
            var last = ""
            var sent = 1
            while let value = await group.next() {
                if value == deadline {
                    group.cancelAll()
                    return last.isEmpty ? "ERR 开锁 check 请求超时" : last
                }
                if value == slow {
                    if sent < 2 {
                        sent += 1
                        group.addTask { await request() }
                    }
                    continue
                }
                if !value.hasPrefix("ERR") {
                    group.cancelAll()
                    return value
                }
                last = value
                if sent < 2 {
                    sent += 1
                    group.addTask { await request() }
                }
            }
            return last
        }
    }

    /// 开锁校验提示车辆仍在订单中时，按 Android 流程解除临停并恢复骑行态。
    /// 失败时带回临时解锁接口的原文，供调用方按 Android:6017-6018 展示失败原因。
    private func recoverRidingOrder(bikeNo: String, token: String,
                                    check: String) async -> (ok: Bool, failure: String) {
        var order = MeituanApi.orderId(from: check)
        if order.isEmpty { order = currentOrderId }
        if order.isEmpty {
            let stateRaw = await api.rideState(token: token, bikeSession: bikeSession, uuid: uuid)
            guard token == meituanToken else { return (false, "") }
            captureBikeSession(stateRaw)
            guard MeituanApi.isRideStateSuccess(stateRaw) else { return (false, "") }
            let state = MeituanApi.parseRideState(stateRaw)
            guard !state.orderId.isEmpty else { return (false, "") }
            order = state.orderId
            let identity = state.resolvedBikeIdentity(
                previousOrder: currentOrderId, previousBikeId: currentBikeId, previousBikeNo: currentBikeNo)
            currentBikeId = identity.bikeId
            currentBikeNo = identity.bikeNo
            if state.startedAt > 0 {
                startRideTimer(at: Date(timeIntervalSince1970: state.startedAt / 1000))
            } else if rideTimer == nil, let stored = storedRideStart() {
                startRideTimer(at: stored)
            }
        }
        guard let point = location.gcj else { return (false, "") }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        // 与 Android MainActivity:5970 一致：解除临停打的是这次要开的车，不是订单里记的车
        let bike = bikeNo
        let raw = await api.tempUnlock(token: token, bike: bike, lat: lat, lng: lng,
                                       orderId: order, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return (false, "") }
        let code = MeituanApi.responseCode(raw)
        guard code == "0" || code == "102200" || code == "627" else { return (false, raw) }
        let btCommand = JsonScan.findField(raw, "btCommand")
        var mac = JsonScan.findField(raw, "macAddress")
        if mac.isEmpty || mac == "null" { mac = JsonScan.findField(raw, "btMacAddress") }
        let frameReady = btCommand.count > 10 && btCommand != "null"
        let macReady = mac.count >= 17 && mac != "null"
        if frameReady, macReady {
            await sendRideCommandFrame(btCommand, bikeNo: bike, mac: mac,
                                       action: "恢复骑行", expectedToken: token)
            guard token == meituanToken else { return (false, "") }
        } else {
            // 与 Android 临时解锁分支一致：帧或车锁 MAC 缺失都只走远程
            bleTip(lock.bluetoothReady
                ? "未下发可用的蓝牙开锁帧，走远程开锁" : "蓝牙未开启，直接远程开锁")
        }
        if !mac.isEmpty, mac != "null" { bleMap.put(bikeNo: bike, mac: mac) }
        currentOrderId = order
        currentBikeId = bike
        if currentBikeNo.isEmpty { currentBikeNo = bikeNo }
        tempLocked = false
        Settings.set("temp_lock_oid", "")
        inputBikeNo = bikeNo
        Settings.set("pinned_bike", bikeNo)
        if rideTimer == nil { startRideTimer() }
        lastActionAt = Date()
        statusText = code == "627" ? "骑行中（无需开锁）" : "骑行中 · 等待车锁响应"; statusTone = .ok
        log("开锁校验提示车辆仍在本账号订单中，已自动解除临停")
        markLocalBillsPaidWhileRiding()
        return (true, "")
    }

    /// 与 Android Bills.markAllPaid 一致：能骑上车说明美团侧没有欠费拦截，清掉本机残留标记。
    private func markLocalBillsPaidWhileRiding() {
        guard bills.contains(where: { !$0.paid }) else { return }
        for index in bills.indices where !bills[index].paid {
            bills[index].paid = true
            bills[index].settling = false
            bills[index].estimated = false
        }
        billsContentVersion += 1
        saveBills()
        refreshUnpaid()
    }

    /// 与 Android bleTip 一致：蓝牙通道的提示只写日志，不覆盖主状态文案。
    /// 去重规则同样对齐安卓：同一句 5 秒内不重复；同一轮操作里连续回退「远程」只记第一条。
    private func bleTip(_ message: String) {
        let now = Date()
        if message == lastBleTip, now.timeIntervalSince(lastBleTipAt) < 5 { return }
        if message.contains("远程"), lastBleTip.contains("远程"),
           now.timeIntervalSince(lastBleTipAt) < 8 { return }
        lastBleTip = message
        lastBleTipAt = now
        log("蓝牙：" + message)
    }

    private func sendRideCommandFrame(_ command: String, bikeNo: String, mac: String,
                                      action: String = "开锁", expectedToken: String) async {
        guard expectedToken == meituanToken else { return }
        // 与 Android 一致：指令长度不足 20 的帧直接放弃，不连接车锁
        guard command.count >= 20, command != "null" else { return }
        guard lock.bluetoothReady else {
            // 与 Android bleAssist 一致：蓝牙开关、连接、写入的结果都走 bleTip（只记日志），
            // 不覆盖主状态行，主流程继续远程开锁/还车。
            bleTip("蓝牙未开启，直接远程\(action)")
            return
        }
        // 与 Android macOwnerMismatch 一致：这个 MAC 已归属别的车号时不写，宁可不用蓝牙
        let owner = bleMap.bikeOfMac(mac)
        if !mac.isEmpty, !owner.isEmpty, owner != bikeNo { return }
        log("正在连接车锁蓝牙…")
        // 与 Android bleAssist 一致：先做 1200ms 定向探测扫描，连上给 2500ms
        // （开锁时车锁多半还没唤醒，扫描给太长会白等，连接给太短会在唤醒前就判失败）
        let connected = await lock.connect(bikeNo: bikeNo, hintMac: mac, timeout: 2.5, scanTimeout: 1.2)
        guard expectedToken == meituanToken else { return }
        guard connected else {
            // 与 Android 一致：本机没有该车 MAC 记录且扫不到，按「未发现广播」提示
            bleTip(bleMap.macOfBike(bikeNo).isEmpty
                ? "未发现车锁蓝牙广播，改远程\(action)"
                : "未连上车锁蓝牙，继续远程\(action)")
            return
        }
        bleMap.putObserved(bikeNo: bikeNo, mac: mac)
        lock.clearFrames()
        let written = await lock.write(command: command)
        guard expectedToken == meituanToken else { return }
        guard written else {
            bleTip("车锁蓝牙写入失败，改远程\(action)")
            return
        }
        _ = await api.btUpload(token: expectedToken, bikeId: bikeNo, orderId: currentOrderId,
                               type: "2", success: true, responseInfo: "0", btData: command,
                               bikeSession: bikeSession, uuid: uuid)
        guard expectedToken == meituanToken else { return }

        let frames = await awaitLockFrames()
        if !frames.isEmpty {
            guard expectedToken == meituanToken else { return }
            _ = await api.btUpload(token: expectedToken, bikeId: bikeNo, orderId: currentOrderId,
                                   type: "1", success: true, responseInfo: "0", btData: frames,
                                   bikeSession: bikeSession, uuid: uuid)
        }
        guard expectedToken == meituanToken else { return }
        // 与 Android bleTip 一致：有回包和没回包用不同提示（只记日志）
        bleTip(frames.isEmpty
            ? "\(action)指令已写入车锁，暂未收到回包"
            : "\(action)成功，车锁已回包")
    }

    /// 与 Android awaitBleFrames 一致：等到回包在连续 700ms 内不再增长再上报，
    /// 避免只上传第一条通知或漏掉后续分片。
    private func awaitLockFrames(timeout: TimeInterval = 4.5) async -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var last = ""
        var lastChange = Date()
        while Date() < deadline {
            let current = lock.joinedFrames
            if current != last {
                last = current
                lastChange = Date()
            }
            if !current.isEmpty, Date().timeIntervalSince(lastChange) >= 0.7 { return current }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return last
    }

    @discardableResult
    private func handleTokenExpiry(_ raw: String, expectedToken: String) -> Bool {
        guard MeituanApi.isTokenExpiredResponse(raw), expectedToken == meituanToken else { return false }
        meituanLoginGeneration += 1
        meituanToken = ""
        Settings.set("tok", "")
        return true
    }

    private func actionError(_ raw: String, fallback: String, expectedToken: String) -> String {
        _ = handleTokenExpiry(raw, expectedToken: expectedToken)
        if raw.hasPrefix("HTTP401") { return "美团登录已失效，请重新登录" }
        let code = MeituanApi.responseCode(raw)
        let known = [
            "103008": "车牌号无效，请核对后重新输入",
            "663": "该车为故障车，请换一辆",
            "679": "扫码已失效，请重新扫码",
            "500100": "停车点内，可还车",
            "510530": "已进入还车流程",
            "250": "登录已失效，请重新获取 Token",
            "500": "有未结束的订单，请先处理上一辆",
            "102504": "车辆处于临停状态，请用「开锁继续」",
            "505": "车仍在你名下（骑行/临停中）",
            "627": "车辆骑行中，无需开锁",
            "200": "请求异常：当前无有效订单",
            "0": "成功"
        ]
        if let message = known[code] { return message }
        let serverMessage = JsonScan.findField(raw, "message").nilIfEmpty
            ?? JsonScan.findField(raw, "msg").nilIfEmpty
        if let message = serverMessage, message != "OK", message != "null" {
            return code.isEmpty ? message : "\(message)（code=\(code)）"
        }
        if raw.hasPrefix("ERR") { return "网络请求失败，请稍后重试" }
        // 与 Android explainCode 一致：响应里完全没有错误码时的回退文案
        guard !code.isEmpty else { return "未知错误" }
        // 动作类失败用「动作 + code」，其余按安卓「服务端返回 code=」
        let actionPrefixes = ["开锁失败", "响铃失败", "临时锁车失败", "还车被拒"]
        if actionPrefixes.contains(where: { fallback.hasPrefix($0) }) {
            return "\(fallback) code=\(code)"
        }
        return "服务端返回 code=\(code)"
    }

    // MARK: - 临停、响铃与编号找车

    /// 与 Android requireBike / fetchBikeFromState 一致：车牌无效时有订单就先现场拉一次
    /// 订单状态补车牌（多为在美团 App 里开的锁），没有订单才直接提示车牌无效。
    /// 返回 false 时调用方一律中止动作，由这里负责写状态灯与日志。
    func requireBike() async -> Bool {
        // 与 Android validBike 一致：只有 6~12 位纯数字才算可用车牌
        let bike = actionBikeId
        guard bike.count < 6 || bike.count > 12 || !bike.isASCIIDigits else { return true }
        guard !currentOrderId.isEmpty else {
            log("车牌号无效：「\(bike)」，请输入 6~12 位数字")
            setStatus("车牌号无效，请核对", .error)
            return false
        }
        log("车牌未知，正在从订单状态同步…")
        setStatus("正在获取车牌，请 1 秒后重试", .error)
        let raw = await api.rideState(token: meituanToken, bikeSession: bikeSession, uuid: uuid)
        captureBikeSession(raw)
        if MeituanApi.isRideStateSuccess(raw) {
            let state = MeituanApi.parseRideState(raw)
            let identity = state.resolvedBikeIdentity(
                previousOrder: currentOrderId, previousBikeId: currentBikeId,
                previousBikeNo: currentBikeNo)
            currentBikeId = identity.bikeId
            currentBikeNo = identity.bikeNo
            if !identity.bikeNo.isEmpty {
                log("已获取当前车牌 \(identity.bikeNo)，请再点一次")
                setStatus("已获取车牌 \(identity.bikeNo)", .ok)
                return false
            }
        }
        log("仍未取到车牌，请在编码栏手动输入后重试")
        setStatus("请手动输入车牌", .error)
        return false
    }

    func tempLock() async {
        guard await validateAccountForAction() else { return }
        guard !meituanToken.isEmpty else {
            setStatus("未取到 Token", .error)
            return
        }
        // 与 Android doTempLock 一致：先确保车牌可用（未知车牌会现场补一次）
        guard await requireBike() else { return }
        // 与 Android doTempLock 一致：本地没有订单号时先现场拉一次订单状态
        if currentOrderId.isEmpty {
            let state = await api.rideState(token: meituanToken, bikeSession: bikeSession, uuid: uuid)
            captureBikeSession(state)
            let oid = MeituanApi.orderId(from: state)
            if !oid.isEmpty { currentOrderId = oid }
        }
        guard !currentOrderId.isEmpty else {
            setStatus("当前没有进行中的订单", .error)
            log("临时锁车取消：当前没有进行中的订单")
            return
        }
        let token = meituanToken
        guard let point = location.gcj else {
            setStatus("等待定位", .normal)
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        setStatus("正在临时锁车", .normal)
        // 与 Android MainActivity:5285 一致：请求前先记目标车号
        log("临时锁车 \(actionBikeId)")
        let raw = await api.tempLock(token: token, bike: actionBikeId, lat: lat, lng: lng,
                                     orderId: currentOrderId, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        let code = MeituanApi.responseCode(raw)
        if code == "0" || code == "607" {
            let btCommand = JsonScan.findField(raw, "btCommand")
            // 与 Android doTempLock 一致：只读 btMacAddress，且只记录在日志里，
            // 不把这次临停下发的 MAC 写进车号映射表（安卓同样只存内存 sBtMac）。
            let mac = JsonScan.findField(raw, "btMacAddress")
            // 与 Android doTempLock 一致：只记录服务端下发的帧与 MAC，不额外写蓝牙帧
            tempLocked = true
            Settings.set("temp_lock_oid", currentOrderId)
            lastActionAt = Date()
            setStatus("临时锁车已受理 · 订单保持", .ok)
            Haptics.success()
            log("临时锁车指令已受理 · 帧长 \(btCommand.count) mac=\(mac)")
        } else {
            statusText = self.actionError(raw, fallback: "临时锁车失败", expectedToken: token); statusTone = .error
            log("临时锁车 → " + Self.brief(raw))
        }
    }

    func tempUnlock() async {
        guard await validateAccountForAction() else { return }
        guard !meituanToken.isEmpty else {
            setStatus("未取到 Token", .error)
            return
        }
        // 与 Android doTempUnlockAfterAccount 一致：先确保车牌可用
        guard await requireBike() else { return }
        guard !currentOrderId.isEmpty else {
            setStatus("当前没有进行中的订单", .error)
            log("开锁继续取消：当前没有进行中的订单")
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            return
        }
        let token = meituanToken
        guard let point = location.gcj else {
            setStatus("等待定位", .normal)
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        statusText = "开锁继续骑行 \(actionBikeId)"
        let raw = await api.tempUnlock(token: token, bike: actionBikeId, lat: lat, lng: lng,
                                       orderId: currentOrderId, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        let code = MeituanApi.responseCode(raw)
        if code == "0" || code == "102200" || code == "627" {
            let btCommand = JsonScan.findField(raw, "btCommand")
            // 与 Android doTempUnlockAfterAccount 一致：只取帧长做日志，
            // 不读 MAC、也不写车号映射表。
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            // Android 在 627 分支会确保骑行计时已启动（重启后临停恢复的场景）
            if rideTimer == nil { startRideTimer() }
            lastActionAt = Date()
            statusText = code == "627" ? "骑行中（无需开锁）" : "骑行中 · 等待车锁响应"; statusTone = .ok
            Haptics.success()
            log(code == "627" ? "车辆已在骑行中，临停状态已复位" : "继续骑行指令已受理 · 帧长 \(btCommand.count)")
        } else {
            statusText = self.actionError(raw, fallback: "开锁失败", expectedToken: token); statusTone = .error
            log("开锁失败 → " + Self.brief(raw))
        }
    }

    /// 响铃只发送只读车辆选择对应的找车指令，不依赖当前有骑行订单。
    func ring(bike: BikePin? = nil) async {
        guard !meituanToken.isEmpty else {
            setStatus("未取到 Token", .error)
            return
        }
        let token = meituanToken
        guard let point = location.gcj else {
            setStatus("等待定位", .normal)
            return
        }
        let chosen = bike ?? selectedBike
        var number = inputBikeNo.trimmingCharacters(in: .whitespacesAndNewlines)
        // 指定了车辆就以它为准，避免响铃打到输入框里的另一辆车上（编号规则同 Android bikeNoOf）。
        if let chosen { number = bikeNumber(chosen) }
        if number.isEmpty { number = currentBikeNo }
        // 先按 Android validBike 校验编码框里的编号（6~12 位数字），再决定是否换成 distId。
        // 之前是先替换成 distId 再校验「必须全数字」，而 distId 是 36 进制字母表编码出来的
        // （含 A-Z/a-z），于是绝大多数车都会被判成无效，点响铃只会提示「请先选择车辆」。
        guard (6...12).contains(number.count), number.isASCIIDigits else {
            // 与 Android requireBike 一致：车牌无效时提示「车牌号无效，请核对」
            log("车牌号无效：「\(number)」，请输入 6~12 位数字")
            setStatus("车牌号无效，请核对", .error)
            return
        }
        var target = number
        // 响铃接口要的是 distId（11 位、以 8 开头）；只有选中车与编码框是同一台时才用 distId
        if let chosen,
           chosen.bikeNo == number || DistIdDecoder.decode(chosen.distId) == number,
           chosen.distId.count == 11, chosen.distId.hasPrefix("8") {
            target = chosen.distId
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // 与 Android doRing 一致：响铃不需要订单，但把当前状态写进日志
        if currentOrderId.isEmpty { log("（无进行中订单，仅发送响铃指令）") }
        log("响铃 \(number) (distId=\(target))")
        let raw = await api.findBike(token: token, bike: target,
                                     lat: String(format: "%.7f", point.lat),
                                     lng: String(format: "%.7f", point.lng),
                                     bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        if MeituanApi.responseCode(raw) == "0" {
            // 与 Android doRing 一致：状态灯只放短文案，长提示走底部气泡
            setStatus("响铃指令已发送", .ok)
            showToast("响铃指令已发送，请留意车辆声音")
            Haptics.success()
            log("响铃指令已受理，请留意车辆声音")
        } else if raw.hasPrefix("ERR") {
            setStatus("响铃失败：网络异常，请重试", .error)
            log("响铃失败：网络异常 \(raw)")
        } else {
            statusText = self.actionError(raw, fallback: "响铃失败", expectedToken: token); statusTone = .error
            log("响铃失败 → " + Self.brief(raw))
        }
    }

    /// 完整十位编号直查服务端位置，只新增目标车，不清空现有地图车辆。
    /// 地图右侧「定位上一个车辆」：把上一辆定位/选中过的车再走一次编号直查并跳过去
    func locateLastBike() async {
        guard lastBikeNo.count == 10 else {
            showToast("还没定位过车辆，先在地图、列表、扫码或蓝牙里选一辆")
            return
        }
        _ = await locateBike(number: lastBikeNo)
    }

    @discardableResult
    func locateBike(number rawNumber: String) async -> BikePin? {
        let number = rawNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard number.count == 10, number.isASCIIDigits else {
            setStatus("请输入 10 位数字车辆编号", .error)
            return nil
        }
        guard !meituanToken.isEmpty else {
            // 与 Android searchBikeByNumber 一致：这类提示走底部气泡（Fx.toast），不占用状态灯
            showToast("未获取美团登录态，请先登录")
            log("编号直查失败：未获取 Token")
            return nil
        }
        let token = meituanToken
        // 采样每轮要持续几秒，busy 期间直接返回会让「扫码后定位」静默失效，
        // 表现为点了确认但地图不动、也没有任何提示。这里最多等 3 秒让本轮采样收尾。
        var waited = 0
        while busy && waited < 30 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
        guard !busy else {
            setStatus("正在同步附近车辆，请稍后再试", .normal)
            return nil
        }
        busy = true
        defer { busy = false }
        setStatus("正在查询车辆位置", .normal)
        // 与 Android 一致使用已开通区域的参考点，编号直查不受本机距离限制。
        let raw = await api.bikeLocationByNumber(token: token, bikeNo: number,
                                                 lat: "39.50728053412758", lng: "121.32520526647568")
        guard token == meituanToken else { return nil }
        let code = MeituanApi.responseCode(raw)
        // 与 Android 一致：服务端 message/msg 既用于失败提示，也写进日志
        let serverMessage = JsonScan.findField(raw, "message").nilIfEmpty
            ?? JsonScan.findField(raw, "msg").nilIfEmpty
        guard code == "0" else {
            if raw.hasPrefix("ERR") {
                showToast("网络连接失败，请稍后重试")
                log("编号直查 \(number)：网络失败")
            } else if MeituanApi.isTokenExpiredResponse(raw) {
                _ = handleTokenExpiry(raw, expectedToken: token)
                showToast("美团登录已失效，请重新登录")
                log("编号直查失败：登录态失效")
            } else if raw.hasPrefix("HTTP"), !raw.hasPrefix("HTTP200") {
                let http = raw.count >= 7 ? String(raw.prefix(7)) : "响应异常"
                showToast("找车请求失败（\(http)）")
                log("编号直查失败：\(http)")
            } else if code == "601" {
                showToast("当前区域未开通，无法查询该车")
                log("编号直查 \(number) 失败：code=\(code)"
                    + (serverMessage.map { " " + $0 } ?? ""))
            } else {
                showToast(serverMessage ?? "找车失败，请稍后重试")
                log("编号直查 \(number) 失败：code=\(code)"
                    + (serverMessage.map { " " + $0 } ?? ""))
            }
            return nil
        }
        let pins = MeituanApi.parseBikePins(raw, grid: 0)
        var target = pins.first(where: { $0.bikeNo == number || DistIdDecoder.decode($0.distId) == number })
        if target == nil, pins.count == 1 { target = pins[0] }
        guard var target else {
            showToast("未找到编号「\(number)」的车辆")
            log("编号直查 \(number)：服务端返回空列表")
            return nil
        }
        target.bikeNo = number
        // 只有查到车辆才写入搜索历史，避免错误编号污染历史。
        addSearchHistory(number)
        bikeInventory = bikeInventory.filter { $0.value.distId != target.distId && $0.value.bikeNo != number }
        bikeInventory[target.distId] = target
        bikes.removeAll { $0.distId == target.distId || $0.bikeNo == number }
        bikes.append(target)
        selectBike(target, moveMap: true)
        lock.refreshBatteries()
        var distanceHint = "等待本机定位"
        if let point = location.gcj {
            let me = GeoPoint(lat: point.lat, lng: point.lng)
            let bikePoint = GeoPoint(lat: target.lat, lng: target.lng)
            let distance = GeoGeometry.distanceMeters(me, bikePoint)
            let distanceText = distance < 1000
                ? String(format: "%.0f m", distance)
                : String(format: "%.1f km", distance / 1000)
            distanceHint = "距当前位置 \(distanceText)"
        }
        var foundTip = "已定位到车辆 \(number)\n\(distanceHint)"
        if !compassEnabled { foundTip += "\n点右侧「罗盘」开始找车" }
        // 与 Android Fx.toastLong 一致：多行长提示走底部气泡，状态灯保留 selectBike 的「已选 xxx」
        showToast(foundTip, long: true)
        log("编号直查 \(number)：已标出服务端位置，\(distanceHint)，"
            + "电量 " + (target.battery >= 0 ? "\(target.battery)%" : "未知"))
        return target
    }

    /// 补齐附近列表里缺失的电量和续航；详情接口内部串行节流。
    /// 与 Android loadRange 一致：列表行出现时补一次详情，拿续航/电量。
    /// 每辆车每个 distId 只请求一次，接口内部已有 0.25s 串行节流。
    func loadRange(for bike: BikePin) async {
        guard bike.remainMileage < 0, !bike.distId.isEmpty else { return }
        guard !rangeRequested.contains(bike.distId) else { return }
        rangeRequested.insert(bike.distId)
        // 与 Android loadRange 一致：坐标用车辆自身位置，distance 必须用附近接口原值
        let detail = await api.bikeDetail(
            distId: bike.distId,
            lat: String(format: "%.6f", bike.lat),
            lng: String(format: "%.6f", bike.lng),
            distance: bike.serverDistance)
        guard detail.remainMileage >= 0 || detail.battery >= 0 else { return }
        if let index = bikes.firstIndex(where: { $0.distId == bike.distId }) {
            if detail.remainMileage >= 0 { bikes[index].remainMileage = detail.remainMileage }
            if detail.battery >= 0 { bikes[index].battery = detail.battery }
        }
        if var stored = bikeInventory[bike.distId] {
            if detail.remainMileage >= 0 { stored.remainMileage = detail.remainMileage }
            if detail.battery >= 0 { stored.battery = detail.battery }
            bikeInventory[bike.distId] = stored
        }
    }

    /// 与 Android 列表适配器一致：每次打开列表重置续航请求记录
    func resetRangeRequests() {
        rangeRequested.removeAll()
    }

    /// 与 Android BleDialog.detailBattery/detailBatteryAt 一致：详情电量 60 秒内优先，
    /// 过期后才回退到附近接口的粗粒度电量（安卓 nearby 值不覆盖 detail 值）。
    private var bleDetailBatteries: [String: Int] = [:]
    private var bleDetailBatteryAt: [String: Date] = [:]

    private func knownBatteryLevel(_ bikeNo: String, now: Date = Date()) -> Int? {
        if let at = bleDetailBatteryAt[bikeNo], let level = bleDetailBatteries[bikeNo] {
            if now.timeIntervalSince(at) < 60 { return level }
            bleDetailBatteries.removeValue(forKey: bikeNo)
            bleDetailBatteryAt.removeValue(forKey: bikeNo)
        }
        return bleBatteries[bikeNo]
    }

    /// 与 Android BleDialog.setServerPins 一致：服务端车辆列表的「车锁 MAC → 车号」，
    /// 供广播里解不出编号的新锁（A310 等）补全；安卓侧是累积的静态表，这里同样不清空。
    private var serverMacMap: [String: String] = [:]

    private func applyServerMacMap(_ pins: [BikePin]) {
        var changed = false
        for pin in pins where !pin.bikeNo.isEmpty && !pin.mac.isEmpty {
            let key = pin.mac.uppercased()
            if serverMacMap[key] != pin.bikeNo {
                serverMacMap[key] = pin.bikeNo
                changed = true
            }
        }
        if changed { lock.setServerMacMap(serverMacMap) }
    }

    /// 蓝牙面板附近接口；扫描到新设备但还没有电量时用 2.5 秒节流补拉（Android needNearbyBattery）。
    func refreshBleNearby(minInterval: TimeInterval = 10) async {
        guard let point = location.gcj ?? mapCenter else { return }
        guard Date().timeIntervalSince(lastBleNearbyAt) >= minInterval else { return }
        lastBleNearbyAt = Date()
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        let raw = await api.nearbyBikesRaw(token: meituanToken, lat: lat, lng: lng)
        let pins = MeituanApi.parseBikePins(raw, grid: 0)
        var byNo: [String: BikePin] = [:]
        for pin in pins where !pin.bikeNo.isEmpty {
            byNo[pin.bikeNo] = pin
            // 与 Android 一致：最新响应明确没有电量时，不继续把旧百分比当实时值
            if pin.battery >= 0 {
                bleBatteries[pin.bikeNo] = pin.battery
                // 与 Android fetchNearbyBattery 一致：附近接口已给电量，详情失败计数清零
                bleBatteryTries.removeValue(forKey: pin.bikeNo)
            } else { bleBatteries.removeValue(forKey: pin.bikeNo) }
            if let index = bikes.firstIndex(where: { $0.bikeNo == pin.bikeNo }) {
                if pin.battery >= 0 { bikes[index].battery = pin.battery }
                if pin.remainMileage >= 0 { bikes[index].remainMileage = pin.remainMileage }
                if !pin.mac.isEmpty { bikes[index].mac = pin.mac }
            }
        }
        bleServerPins = byNo
        applyServerMacMap(pins)
        lock.refreshBatteries()
    }

    /// 蓝牙面板电量 worker（对应 Android BleDialog.startBatteryWorker）：
    /// 附近列表 10 秒刷新一次；详情电量串行单台查询，失败按 5 秒递增退避，成功 60 秒有效。
    func refreshBleDetails() async {
        await refreshBleNearby(minInterval: 10)
        guard !bleDetailRunning, !meituanToken.isEmpty,
              let point = location.gcj ?? mapCenter else { return }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        let now = Date()
        // 串行只查一台，避免一次给所有车辆并发请求（Android 同一轮只挑一个 target）。
        guard let device = lock.devices.first(where: { item in
            if bleServerPins[item.bikeNo] == nil, knownBatteryLevel(item.bikeNo, now: now) != nil {
                return false
            }
            if let retryAt = bleBatteryRetryAt[item.bikeNo], retryAt > now { return false }
            return true
        }) else { return }
        let attempt = (bleBatteryTries[device.bikeNo] ?? 0) + 1
        bleBatteryTries[device.bikeNo] = attempt
        bleDetailRunning = true
        defer { bleDetailRunning = false }

        var level = -1
        if let pin = bleServerPins[device.bikeNo], !pin.distId.isEmpty {
            // 与 Android startBatteryWorker 一致：详情用车辆自身坐标，distance 是到当前定位的距离
            let distance = String(format: "%.0f", GeoGeometry.distanceMeters(
                point, GeoPoint(lat: pin.lat, lng: pin.lng)))
            level = await api.bikeDetail(distId: pin.distId,
                                         lat: String(format: "%.7f", pin.lat),
                                         lng: String(format: "%.7f", pin.lng),
                                         distance: distance).battery
        } else {
            level = await api.bikeBattery(token: meituanToken, bikeNo: device.bikeNo, lat: lat, lng: lng)
        }
        if level >= 0 {
            bleBatteries[device.bikeNo] = level
            // 与 Android 一致：详情电量单独记账，60 秒内优先于附近接口的粗粒度值
            bleDetailBatteries[device.bikeNo] = level
            bleDetailBatteryAt[device.bikeNo] = Date()
            bleBatteryTries.removeValue(forKey: device.bikeNo)
            bleBatteryRetryAt[device.bikeNo] = Date().addingTimeInterval(60)
            lock.refreshBatteries()
        } else {
            // 与 Android 一致：失败按 5 秒递增退避，最多 60 秒后再试
            bleBatteryRetryAt[device.bikeNo] = Date().addingTimeInterval(min(60, Double(attempt) * 5))
        }
    }

    // MARK: - 还车

    func returnBike() async {
        guard await validateAccountForAction() else { return }
        guard !meituanToken.isEmpty else {
            setStatus("未取到 token", .error)
            log("请先用美团 App 扫一次码，token 会自动写入文件")
            return
        }
        // 与 Android requireBike 一致：有订单但车牌未知时，现场拉一次订单状态补齐车牌
        guard await requireBike() else { return }
        let token = meituanToken
        guard dropLocked else {
            setStatus("红点未锁定，请拖到 P 点后先在设置中锁定", .error)
            return
        }
        let current = location.gcj
        guard let point = dropPoint ?? current else {
            setStatus("等待定位", .normal)
            return
        }
        if let drop = dropPoint {
            log(String(format: "还车坐标取红点 %.6f,%.6f", drop.lat, drop.lng))
        } else {
            log(String(format: "无红点位置，退回当前坐标 %.7f,%.7f", point.lat, point.lng))
        }
        if GeoGeometry.isInNoPark(point, fences: fences) {
            setStatus("禁停区无法还车，请先骑出禁停区", .error)
            setMapState("地图：⛔ 禁停区2 内，无法还车")
            log("还车中止：还车坐标位于禁停区2(103)内")
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        var lat = String(format: "%.7f", point.lat)
        var lng = String(format: "%.7f", point.lng)

        setStatus("正在核对服务端订单", .normal)
        let pre = await api.rideState(token: token, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        captureBikeSession(pre)
        if handleTokenExpiry(pre, expectedToken: token) {
            setStatus("美团登录已失效，请重新登录", .error)
            return
        }
        guard MeituanApi.isRideStateSuccess(pre) else {
            setStatus("网络异常，订单状态查询失败，请重试还车", .error)
            log("还车取消：订单接口未返回有效状态")
            return
        }
        let serverOrder = MeituanApi.orderId(from: pre)
        guard !serverOrder.isEmpty else {
            // 与 Android 一致：服务端已无活跃订单时只做本地复位，不再走结算
            currentOrderId = ""
            currentBikeId = ""
            currentBikeNo = ""
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            lastRideSnapshot = ""
            stopRideTimer()
            lastActionAt = Date()
            setStatus("当前没有进行中的订单，无需还车", .error)
            log("还车取消：服务端无活跃订单")
            return
        }
        let state = MeituanApi.parseRideState(pre)
        let identity = state.resolvedBikeIdentity(
            previousOrder: currentOrderId, previousBikeId: currentBikeId, previousBikeNo: currentBikeNo)
        currentOrderId = serverOrder
        currentBikeId = identity.bikeId
        currentBikeNo = identity.bikeNo
        lastRideSnapshot = pre
        // 接口沿用服务端返回的 bikeId（Android bkUse），蓝牙必须用 10 位车号才能扫到车锁。
        let bike = currentBikeId.isEmpty ? currentBikeNo : currentBikeId
        let bleBike = actionBikeId
        let order = currentOrderId
        guard !bike.isEmpty else {
            setStatus("服务端订单缺少车辆信息，请同步订单后重试", .error)
            log("还车已停止：订单 \(order) 没有可用车辆标识")
            return
        }

        setStatus("正在校验还车点", .normal)
        // 与 Android 还车前的围栏刷新一致：只发一次 fenceQuery（带 bikeId/orderId）再合并缓存。
        // 这里原来跑的是 refreshFences 的全量栅格扫描（中心 2 个 + 周边 16 个串行请求），
        // 日志里能看到 19:29:55 点还车、19:30:01 才拿到停车点，整整 6 秒空等；
        // 全量扫描仍然保留给开锁后的后台刷新。
        let fencePoint = dropPoint ?? point
        let fenceRaw = await api.queryFences(token: token,
                                             lat: String(format: "%.7f", fencePoint.lat),
                                             lng: String(format: "%.7f", fencePoint.lng),
                                             bikeSession: bikeSession, uuid: "",
                                             bike: bike, orderId: order)
        guard token == meituanToken else { return }
        if !fenceRaw.hasPrefix("ERR"), fenceRaw.contains("fenceData") {
            let freshFences = MeituanApi.parseFences(fenceRaw)
            if !freshFences.isEmpty {
                fences = GeoGeometry.mergeFences(old: fences, fresh: freshFences, center: fencePoint)
                saveFenceCache()
                saveNoParkFences(fences)
            }
        } else {
            // 与 Android doLockReal:6921 一致：拉不到就沿用缓存 P 点继续判定
            log("还车前刷新围栏失败，使用缓存 P 点")
        }
        if GeoGeometry.isInNoPark(point, fences: fences) {
            log("还车中止：最新围栏显示还车坐标位于禁停区2(103)内")
            setStatus("禁停区无法还车，请先骑出禁停区", .error)
            setMapState("地图：⛔ 禁停区2 内，无法还车")
            return
        }
        // 与 Android MainActivity:6907-6918 一致：距离用服务端 fenceQuery 返回的 mplDistance
        // （到停车点边界），不能用本地算的多边形中心距离，否则大 P 点会被误报成「距停车点很远」。
        let parkDistance = MeituanApi.nearestParkingDistance(fenceRaw)
        if parkDistance >= 0 {
            if parkDistance > 30 {
                log("⚠ 距最近停车点 \(Int(parkDistance.rounded())) 米，还车可能收调度费")
                setMapState("地图：⚠ 距停车点 \(Int(parkDistance.rounded())) 米")
            } else {
                log("✓ 在停车点内（距 \(Int(parkDistance.rounded())) 米），不会收调度费")
                setMapState("地图：✓ 停车点内 (\(Int(parkDistance.rounded()))米)")
            }
        }
        let previousLat = Double(Settings.string("lock_ok_lat"))
        let previousLng = Double(Settings.string("lock_ok_lng"))
        // 与 Android MainActivity:6977-6981 一致：只要本机存过上次成功还车坐标，就无条件排到探测队列最前面
        let previous = previousLat != nil && previousLng != nil
            ? GeoPoint(lat: previousLat!, lng: previousLng!) : nil
        let probes = GeoGeometry.parkingProbePoints(from: point, fences: fences,
                                                    lastSuccessful: previous)
        let probeLabels: [String] = probes.enumerated().map { index, candidate in
            if let previous, GeoGeometry.distanceMeters(previous, candidate) < 0.5 {
                return "上次成功点"
            }
            if GeoGeometry.distanceMeters(candidate, point) < 0.5 { return "红点原坐标" }
            return String(format: "P内%d(%.1f米)", index + 1, GeoGeometry.distanceMeters(candidate, point))
        }
        var check = ""
        var accepted = false
        // 与 Android doLockReal:6954-6957 一致：还车候选点数量与禁停区数量记一条，便于排障
        let parkCount = fences.filter { $0.type == 102 }.count
        let noParkCount = fences.filter { $0.type == 103 }.count
        log("P 点 \(parkCount) 个，禁停区 \(noParkCount) 个，P 内合规候选点 \(probes.count) 个")
        if probes.isEmpty { log("⚠ 该 P 点可能整体与禁停区重叠，纯坐标还车无法通过") }
        // 与 Android doLockReal:6994-6996 一致：探测基准固定取第一个候选点
        // （上次成功点或最近的 P 内合规点），没有候选才退回红点原坐标。
        var pickedLabel = "红点原坐标"
        if let first = probes.first {
            lat = String(format: "%.7f", first.lat)
            lng = String(format: "%.7f", first.lng)
            pickedLabel = probeLabels[0]
        }
        for start in stride(from: 0, to: probes.count, by: 4) {
            if accepted { break }
            let end = min(start + 4, probes.count)
            let batch = await lockCheckBatch(token: token, bike: bike, order: order,
                                             points: Array(probes[start..<end]))
            guard token == meituanToken else { return }
            for offset in batch.indices {
                guard let response = batch[offset] else { continue }
                let index = start + offset
                let mpl = JsonScan.findField(response, "mplId")
                log("探针[\(probeLabels[index])] \(String(format: "%.7f", probes[index].lat)),\(String(format: "%.7f", probes[index].lng)) → code=\(JsonScan.findCode(response))" + (mpl.isEmpty || mpl == "null" ? "" : " mplId=\(mpl)"))
                if !accepted, MeituanApi.isLockCheckAccepted(response) {
                    accepted = true
                    check = response
                    pickedLabel = probeLabels[index]
                    lat = String(format: "%.7f", probes[index].lat)
                    lng = String(format: "%.7f", probes[index].lng)
                    log("采用服务端认可的还车候选点[\(probeLabels[index])]")
                }
            }
        }
        // 安卓的「阶段 B 8 方向寻优」实际进不去：它的循环条件是 curDist > 0.5，
        // 而 curDist 取自此时仍为空串的 pickCk（parseNearestDist("") == -1），
        // 所以线上只会走「候选点 → 一圈 0.4 米细扫 → 蓝牙兜底」，这里保持一致不再多发寻优请求。

        // 阶段 C：小半径细扫，兜住「恰好差半米」的普通场景（与 Android 一致）
        if !accepted {
            let baseLat = Double(lat) ?? point.lat
            let baseLng = Double(lng) ?? point.lng
            let cosLat = cos(baseLat * .pi / 180)
            var ring: [GeoPoint] = []
            for slot in 0..<8 {
                let angle = Double.pi * 2 * Double(slot) / 8
                ring.append(GeoPoint(lat: baseLat + (0.4 * cos(angle)) / 111320.0,
                                     lng: baseLng + (0.4 * sin(angle)) / (111320.0 * cosLat)))
            }
            let batch = await lockCheckBatch(token: token, bike: bike, order: order, points: ring)
            guard token == meituanToken else { return }
            for slot in 0..<batch.count {
                guard let response = batch[slot] else { continue }
                if MeituanApi.isLockCheckAccepted(response) {
                    accepted = true
                    check = response
                    lat = String(format: "%.7f", ring[slot].lat)
                    lng = String(format: "%.7f", ring[slot].lng)
                    pickedLabel = "细扫0.4米/\(slot * 45)°"
                    log("细扫命中可还车坐标 code=\(JsonScan.findCode(response))")
                    break
                }
            }
        }
        let submit = GeoPoint(lat: Double(lat) ?? point.lat, lng: Double(lng) ?? point.lng)
        log("实际提交还车坐标 [\(pickedLabel)] \(lat),\(lng)（挪动 \(String(format: "%.1f", GeoGeometry.distanceMeters(point, submit))) 米\(accepted ? "，服务器认可" : "，无认可候选")）")
        // 与 Android doLockReal:7145-7171 一致：warnCodes / mplId 只从「服务器认可的 check 响应」取，
        // 没有认可候选时两个参数都是空串。
        log("check  code=\(JsonScan.findCode(check))  \(Self.brief(check))")
        let mplRaw = JsonScan.findField(check, "mplId")
        let mplId = (mplRaw == "0" || mplRaw == "null") ? "" : mplRaw
        let warnCodes = JsonScan.findField(check, "warnCodes")
        // 与 Android MainActivity:7159-7166 一致：禁停区里 std/lock/check 是硬否决，
        // 服务器不认可坐标时直接走车锁蓝牙；蓝牙帧写入并确认订单结束后本次还车到此为止。
        if !accepted {
            log("当前位置服务器不认可，改走车锁蓝牙还车")
            let prepared = await sendPreparedLockFrames(bike: bike, bleBike: bleBike, order: order,
                                                        lat: lat, lng: lng,
                                                        expectedToken: token)
            guard token == meituanToken else { return }
            if prepared.used { return }
        }

        var commandCode = ""
        var frameSource = ""
        var commandAccepted = false
        setStatus("正在下发还车指令", .normal)
        var command = await api.lockCommand(token: token, bike: bike, lat: lat, lng: lng,
                                           orderId: order, warnCodes: warnCodes,
                                           bikeSession: bikeSession, uuid: uuid,
                                           btLinkStatus: "0", mac: "", mplId: mplId)
        guard token == meituanToken else { return }
        commandCode = JsonScan.findCode(command)
        commandAccepted = MeituanApi.isLockCommandAccepted(command)
        frameSource = command
        log("command " + Self.brief(command))
        // 与 Android MainActivity:7177-7209 一致：被拒时先连车锁，再带 btLinkStatus=1 + 本机记录的
        // 车锁地址重发一次命令，让服务端按「已连车锁」的路径判，而不是纯拿上报位置撞禁停区。
        let savedLockMac = bleMap.macOfBike(bleBike)
        if !commandAccepted, savedLockMac.count >= 17 {
            if lock.connectedBikeNo != bleBike {
                _ = await lock.connect(bikeNo: bleBike, hintMac: savedLockMac, timeout: 4)
                guard token == meituanToken else { return }
            }
            log("禁停区拦截，改用蓝牙链路重试（mac=\(savedLockMac)）")
            let btCommand = await api.lockCommand(token: token, bike: bike, lat: lat, lng: lng,
                                                  orderId: order, warnCodes: warnCodes,
                                                  bikeSession: bikeSession, uuid: uuid,
                                                  btLinkStatus: "1", mac: savedLockMac, mplId: mplId)
            guard token == meituanToken else { return }
            log("command(蓝牙) " + Self.brief(btCommand))
            if MeituanApi.isLockCommandAccepted(btCommand) {
                commandAccepted = true
                commandCode = "0"
                command = btCommand
                frameSource = btCommand
            } else {
                // 还是被拒：换 lock/query 试一次，部分场景它照样会把帧带回来
                let query = await api.lockQuery(token: token, bike: bike, lat: lat, lng: lng,
                                                orderId: order, bikeSession: bikeSession,
                                                uuid: uuid, btLinkStatus: "1", mac: savedLockMac)
                guard token == meituanToken else { return }
                let frame = JsonScan.findField(query, "btCommand")
                if frame.count > 20, frame != "null" {
                    commandAccepted = true
                    commandCode = "0"
                    command = query
                    frameSource = query
                    log("query 拿到关锁帧，改为蓝牙写入")
                }
            }
        }
        // 与 Android MainActivity:6933-6938 一致：command 回包里带 marketDescModel 时留作费用快照
        if frameSource.contains("marketDescModel") {
            cachedFeeJson = frameSource
            log("订单 \(order.isEmpty ? "未取到" : "已确认")，已记录费用快照")
        }
        if !commandAccepted, accepted {
            // 与 Android doLockReal:7210-7215 一致：远程被拒（多为禁停区）时再补一次蓝牙链路，
            // 蓝牙链路成功就直接结束，不再进复检、也不再弹「还车未完成」。
            let prepared = await sendPreparedLockFrames(bike: bike, bleBike: bleBike, order: order,
                                                        lat: lat, lng: lng,
                                                        expectedToken: token)
            guard token == meituanToken else { return }
            if prepared.used { return }
        }
        if !commandAccepted, commandCode == "692" || commandCode == "500400" {
            // 服务端「是否在禁停区」会随车锁上报位置刷新，12 秒后再只读复检两次（与 Android 一致）
            for round in 1...2 {
                statusText = "禁停区拦截，复检位置 \(round)/2…"; statusTone = .error
                log("位置校验被拒，12 秒后进行第 \(round) 次复检")
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard token == meituanToken else { return }
                let re = await api.lockCheck(token: token, bike: bike, lat: lat, lng: lng,
                                             orderId: order, bikeSession: bikeSession, uuid: uuid)
                guard token == meituanToken else { return }
                guard MeituanApi.isLockCheckAccepted(re) else { continue }
                var reMpl = JsonScan.findField(re, "mplId")
                if reMpl == "0" || reMpl == "null" { reMpl = "" }
                let reCommand = await api.lockCommand(token: token, bike: bike, lat: lat, lng: lng,
                                                      orderId: order, warnCodes: warnCodes,
                                                      bikeSession: bikeSession, uuid: uuid,
                                                      btLinkStatus: "0", mac: "", mplId: reMpl)
                guard token == meituanToken else { return }
                if MeituanApi.isLockCommandAccepted(reCommand) {
                    commandAccepted = true
                    commandCode = "0"
                    command = reCommand
                    frameSource = reCommand
                    log("复检通过（check=\(JsonScan.findCode(re))），已提交还车命令")
                    break
                }
            }
        }
        if !commandAccepted {
            // 与 Android 一致：失败弹「还车未完成」，可直接重试整个还车流程
            let why = actionError(frameSource, fallback: "还车被服务端拒绝", expectedToken: token)
            let failCode = JsonScan.findCode(frameSource)
            statusText = "还车被拒 code=\(failCode)"; statusTone = .error
            let zone = failCode == "692" || failCode == "500400"
            var message = why + "\n\n"
            message += zone
                ? "禁停区内无法还车，请把车骑出禁停区后再还车；若已经在停车点仍被拒，可点「重试还车」重新校验位置。"
                : "请按提示处理后点「重试还车」。"
            if zone { message += "\n（已自动复检位置两次，服务端仍未放行）" }
            log("还车被服务端拒绝 code=\(failCode)：\(why)")
            returnFailure = ReturnFailure(message: message)
            return
        }

        let bt = JsonScan.findField(frameSource, "btCommand")
        var mac = JsonScan.findField(frameSource, "macAddress")
        if mac.isEmpty || mac == "null" { mac = JsonScan.findField(frameSource, "btMacAddress") }
        // 与 Android doLockReal:7273-7291 一致：回包同时带关锁帧和车锁地址才走蓝牙落锁，
        // 帧不足 20 字符或地址缺失都只提示，主流程继续走远程。
        if bt.count > 20, bt != "null", mac.count >= 17, mac != "null" {
            // 与 Android 一致：蓝牙补发在独立线程执行，轮询立即开始
            log("已取到关锁帧，同步蓝牙落锁（关锁更快）")
            Task { await self.sendLockFrame(bt, bike: bike, bleBike: bleBike, order: order,
                                            mac: mac, expectedToken: token) }
        } else {
            bleTip(lock.bluetoothReady
                ? "本次未下发蓝牙关锁帧，走远程关锁" : "蓝牙未开启，直接远程关锁")
        }

        log("远程关锁指令已受理，等待车锁与订单确认")
        let interval = min(5, max(1, Int(JsonScan.findField(frameSource, "interval")) ?? 2))
        let timeout = min(90, max(15, Int(JsonScan.findField(frameSource, "timeout")) ?? 30))
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        var attempt = 0
        while Date() < deadline {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            }
            // 与 Android MainActivity:7303 一致：轮询不带 btLinkStatus/mac
            let query = await api.lockQuery(token: token, bike: bike, lat: lat, lng: lng,
                                            orderId: order, bikeSession: bikeSession, uuid: uuid)
            guard token == meituanToken else { return }
            if handleTokenExpiry(query, expectedToken: token) {
                setStatus("美团登录已失效，请重新登录", .error)
                return
            }
            let confirmed = MeituanApi.isPhysicalLockConfirmed(query)
            // 与 Android MainActivity:7316 一致：每轮都记一条，出问题能看出卡在第几轮
            log("query   \(confirmed ? "已确认关锁" : "等待中")")
            if confirmed {
                await completeReturn(order: order, bike: bleBike, lat: lat, lng: lng, expectedToken: token)
                return
            }
            if attempt % 2 == 1 {
                let stateRaw = await api.rideState(token: token, bikeSession: bikeSession, uuid: uuid)
                guard token == meituanToken else { return }
                captureBikeSession(stateRaw)
                if MeituanApi.isRideStateSuccess(stateRaw), MeituanApi.orderId(from: stateRaw).isEmpty {
                    await completeReturn(order: order, bike: bleBike, lat: lat, lng: lng, expectedToken: token)
                    return
                }
            }
            setStatus("关锁指令已受理，正在等待车锁确认", .ok)
            attempt += 1
        }
        setStatus("关锁指令已受理，订单待确认", .error)
        log("车锁可能尚未唤醒，请勿重复提交，App 会继续同步订单状态")
        lastActionAt = Date()
    }

    /// 并发 4 路只读 lock/check 探测（与 Android lockCheckAll 一致），结果与入参同序。
    private func lockCheckBatch(token: String, bike: String, order: String,
                                points: [GeoPoint]) async -> [String?] {
        var output = [String?](repeating: nil, count: points.count)
        let api = self.api
        let bikeSessionId = bikeSession
        let uuidHeader = uuid
        for start in stride(from: 0, to: points.count, by: 4) {
            let end = min(start + 4, points.count)
            // 与 Android lockCheckAll 一致：一批探针并发发出，一旦本批出现「服务端认可的点」
            // 且它前面的槽位都有结果，就不再等剩下的请求；整批最多等 5 秒。
            // 之前是死等全部返回，一个探针卡满 8 秒读超时就把整次还车拖住。
            await withTaskGroup(of: (Int, String).self) { group in
                for index in start..<end {
                    group.addTask {
                        let candidate = points[index]
                        let response = await api.lockCheck(
                            token: token, bike: bike,
                            lat: String(format: "%.7f", candidate.lat),
                            lng: String(format: "%.7f", candidate.lng),
                            orderId: order, bikeSession: bikeSessionId, uuid: uuidHeader)
                        return (index, response)
                    }
                }
                // 超时哨兵：槽位 <0 表示本批到点了，不再等
                group.addTask {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    return (-1, "")
                }
                while let (index, response) = await group.next() {
                    if index < 0 { break }
                    output[index] = response
                    if MeituanApi.isLockCheckAccepted(response),
                       (start..<index).allSatisfy({ output[$0] != nil }) {
                        break
                    }
                }
                group.cancelAll()
            }
        }
        return output
    }

    /// 官方蓝牙还车：先连接，再以 1002 获取 mplId，并带 mplId 再取关锁帧。
    @discardableResult
    private func sendPreparedLockFrames(bike: String, bleBike: String, order: String,
                                        lat: String, lng: String,
                                        expectedToken: String) async -> (used: Bool, mac: String) {
        guard expectedToken == meituanToken, lock.bluetoothReady else { return (false, "") }
        let storedMac = bleMap.macOfBike(bleBike)
        // 与 Android bleLockFlow 一致：本机没记录过该车 MAC 时蓝牙还车不可用
        guard storedMac.count >= 17 else {
            bleTip("未记录车锁蓝牙地址，走远程关锁")
            return (false, "")
        }
        if lock.connectedBikeNo != bleBike {
            // 与 Android 一致：蓝牙未开启时直接走远程关锁
            if !lock.bluetoothReady {
                log("蓝牙未开启，直接远程关锁")
                return (false, "")
            }
            log("正在连接车锁蓝牙…")
            guard await lock.connect(bikeNo: bleBike, hintMac: bleMap.macOfBike(bleBike), timeout: 4)
            else {
                // 与 Android bleLockFlow 一致：连不上就提示并回退远程关锁
                bleTip("未连上车锁蓝牙，改远程关锁")
                return (false, "")
            }
            guard expectedToken == meituanToken else { return (false, "") }
            log("已连上车锁蓝牙，正在申请关锁命令")
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        let headers = [
            "bikeUuid": MeituanApi.deviceId,
            "uuid": MeituanApi.sessionUUID,
            "Referer": "https://msc.meituan.com/bike_mmp/68318/service",
            "wxVersion": "12.70.217",
            "wxLibVersion": "5.28.6",
            "btLinkStatus": "1",
            "btService": "1",
            "bikeMac": storedMac
        ]
        var mplId = ""
        for attempt in 0..<2 {
            if attempt == 1 && mplId.isEmpty { break }
            var body = APIForm()
            var requestHeaders = headers
            if !mplId.isEmpty {
                body.put("mplId", mplId)
                requestHeaders["mplId"] = mplId
            }
            let prepared = await api.prepareLock(token: expectedToken, lat: lat, lng: lng,
                                                 bikeSession: bikeSession, uuid: uuid,
                                                 triggerCode: "1002", extraHeaders: requestHeaders,
                                                 bodyExtra: body)
            guard expectedToken == meituanToken else { return (false, "") }
            let nextMpl = JsonScan.findField(prepared, "mplId")
            if !nextMpl.isEmpty, nextMpl != "null" { mplId = nextMpl }
            let command = JsonScan.findField(prepared, "btCommand")
            if command.count > 10, command != "null" {
                var mac = JsonScan.findField(prepared, "macAddress")
                if mac.isEmpty || mac == "null" { mac = JsonScan.findField(prepared, "btMacAddress") }
                if mac.isEmpty || mac == "null" { mac = storedMac }
                let responseOrder = JsonScan.findField(prepared, "orderId")
                let orderUse = responseOrder.isEmpty || responseOrder == "null" ? order : responseOrder
                let written = await sendLockFrame(command, bike: bike, bleBike: bleBike, order: orderUse,
                                                  mac: mac, expectedToken: expectedToken)
                guard written else { return (false, "") }
                // 与 Android bleLockFlow:7651-7668 一致：帧写入后按服务端给的 interval/timeout
                // 轮询订单状态，确认订单结束才算蓝牙还车成功；超时只提示待确认，不再下发远程命令。
                let bleInterval = min(5, max(1, Int(JsonScan.findField(prepared, "interval")) ?? 2))
                let bleTimeout = min(90, max(15, Int(JsonScan.findField(prepared, "timeout")) ?? 30))
                let bleDeadline = Date().addingTimeInterval(TimeInterval(bleTimeout))
                while Date() < bleDeadline {
                    try? await Task.sleep(nanoseconds: UInt64(bleInterval) * 1_000_000_000)
                    guard expectedToken == meituanToken else { return (true, mac) }
                    let stateRaw = await api.rideState(token: expectedToken,
                                                       bikeSession: bikeSession, uuid: uuid)
                    guard expectedToken == meituanToken else { return (true, mac) }
                    captureBikeSession(stateRaw)
                    if MeituanApi.isRideStateSuccess(stateRaw),
                       MeituanApi.orderId(from: stateRaw).isEmpty {
                        // 与 Android markRideEnded 一致：蓝牙链路不写 lock_ok 坐标
                        await completeReturn(order: orderUse, bike: bleBike, lat: lat, lng: lng,
                                             expectedToken: expectedToken,
                                             saveLockPoint: false, raw: stateRaw)
                        return (true, mac)
                    }
                }
                setStatus("蓝牙帧已写入，订单待确认", .error)
                return (true, mac)
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        bleTip("未取到关锁帧，改远程关锁")
        return (false, "")
    }

    @discardableResult
    private func sendLockFrame(_ command: String, bike: String, bleBike: String, order: String,
                               mac: String, expectedToken: String) async -> Bool {
        guard expectedToken == meituanToken, lock.bluetoothReady else { return false }
        // 与 Android 一致：不足 20 字符的帧直接放弃
        guard command.count >= 20, command != "null" else { return false }
        // 与 Android macOwnerMismatch 一致：MAC 已归属其他车号时不写
        let owner = bleMap.bikeOfMac(mac)
        if !mac.isEmpty, mac != "null", !owner.isEmpty, owner != bleBike { return false }
        if lock.connectedBikeNo != bleBike {
            guard await lock.connect(bikeNo: bleBike, hintMac: bleMap.macOfBike(bleBike), timeout: 4) else {
                bleTip(bleMap.macOfBike(bleBike).isEmpty
                    ? "未发现车锁蓝牙广播，改远程关锁" : "未连上车锁蓝牙，改远程关锁")
                return false
            }
            guard expectedToken == meituanToken else { return false }
        }
        if !mac.isEmpty && mac != "null" { bleMap.put(bikeNo: bleBike, mac: mac) }
        lock.clearFrames()
        log("已取到关锁帧，正在写入车锁")
        let written = await lock.write(command: command)
        guard expectedToken == meituanToken else { return false }
        guard written else {
            // 与 Android 一致：写失败只提示并回退远程，不上报失败 btupload
            bleTip("车锁蓝牙写入失败，改远程关锁")
            return false
        }
        _ = await api.btUpload(token: expectedToken, bikeId: bike, orderId: order,
                               type: "2", success: true, responseInfo: "0", btData: command,
                               bikeSession: bikeSession, uuid: uuid)
        guard expectedToken == meituanToken else { return false }
        let frames = await awaitLockFrames()
        if !frames.isEmpty {
            guard expectedToken == meituanToken else { return false }
            _ = await api.btUpload(token: expectedToken, bikeId: bike, orderId: order,
                                   type: "1", success: true, responseInfo: "0", btData: frames,
                                   bikeSession: bikeSession, uuid: uuid)
            log("关锁成功，车锁已回包")
        } else {
            // 与 Android 一致：没回包只提示，不改订单状态
            log("关锁指令已写入车锁，暂未收到回包")
        }
        // 与 Android bleLockFlow 一致：帧写完、回包收完就断开连接，订单结束靠轮询接口确认
        lock.disconnect()
        return expectedToken == meituanToken
    }

    private func completeReturn(order: String, bike: String, lat: String, lng: String,
                                expectedToken: String, saveLockPoint: Bool = true,
                                raw: String? = nil) async {
        await recordSettlement(raw ?? lastRideSnapshot, orderId: order, bikeNo: bike, expectedToken: expectedToken)
        guard expectedToken == meituanToken else { return }
        // 与 Android 一致：只有远程关锁确认成功才把坐标记成「上次成功还车点」，
        // 蓝牙链路的收尾（Android markRideEnded）不写这两个键。
        if saveLockPoint {
            Settings.set("lock_ok_lat", lat)
            Settings.set("lock_ok_lng", lng)
        }
        currentOrderId = ""
        currentBikeId = ""
        currentBikeNo = ""
        tempLocked = false
        Settings.set("temp_lock_oid", "")
        lastRideSnapshot = ""
        stopRideTimer()
        lastActionAt = Date()
        setStatus("还车成功", .ok)
        Haptics.success()
        log("物理关锁或服务端订单结束已确认")
        await refreshNearby(force: true)
        await loadBills(showBusy: false)
    }

    /// 上次记下的骑行开始时间（服务端没给开始时间时用它续上计时）
    private func storedRideStart() -> Date? {
        guard let ms = Double(Settings.string("ride_start_ms")), ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    // MARK: - 骑行计时

    /// 计时按服务端订单开始时间对齐，外部开锁时也能显示真实骑行时长。
    func startRideTimer(at start: Date = Date()) {
        rideTimer?.invalidate()
        settlementSubtitle = ""
        // 与 Android startRideTimer 一致：新一轮骑行不再保留上一单的结算展示
        settlementRowVisible = false
        rideStartedAt = start
        // 持久化开始时间：服务端订单状态不带开始时间时，重进 App 也要接着原时长计时，
        // 否则每次启动都会从 00:00 重新数。
        Settings.set("ride_start_ms", String(Int64(start.timeIntervalSince1970 * 1000)))
        ridingSeconds = max(0, Int(Date().timeIntervalSince(start)))
        // 用 common mode，拖动地图或滚动列表时计时不能停。
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let started = self.rideStartedAt else { return }
                self.ridingSeconds = max(0, Int(Date().timeIntervalSince(started)))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        rideTimer = timer
    }

    func stopRideTimer() {
        rideTimer?.invalidate()
        rideTimer = nil
        rideStartedAt = nil
        ridingSeconds = 0
        Settings.set("ride_start_ms", "")
    }

    var estimatedFee: Double {
        MeituanApi.estimateFee(pricing, seconds: Double(ridingSeconds))
    }

    // MARK: - 账单与支付

    func loadBills(showBusy: Bool = true, pageSize: Int = 20, force: Bool = false,
                   manual: Bool = false) async {
        guard !meituanToken.isEmpty else {
            // 与 Android syncBillsOnce 一致：没 token 也留一条日志，便于区分「没拉」和「拉空」
            log("查账单跳过：token 还没取到")
            return
        }
        guard !billsLoading else { return }
        // 与 Android syncBillsOnce 一致：后台同步 8 秒内只拉一次；账单弹窗自己刷新不过节流
        if !force, Date().timeIntervalSince(lastBillsAt) < 8 { return }
        billsLoading = true
        billsRefreshing = true
        lastBillsAt = Date()
        defer {
            billsLoading = false
            billsRefreshing = false
        }
        let token = meituanToken
        let contentVersion = billsContentVersion
        let raw = await api.ridingHistory(token: token, pageNo: 1, pageSize: pageSize)
        guard token == meituanToken else { return }
        if handleTokenExpiry(raw, expectedToken: token) {
            if showBusy { statusText = "美团登录已失效，请重新登录"; statusTone = .error }
            return
        }
        guard MeituanApi.isBillListSuccess(raw) else {
            if showBusy { statusText = "账单同步失败，请检查网络或登录态"; statusTone = .error }
            return
        }
        guard var parsed = MeituanApi.parseBillsIfAvailable(raw) else {
            if showBusy { statusText = "账单响应结构无法识别，已保留原账单"; statusTone = .error }
            log("账单响应无可识别订单列表，保留现有账单")
            return
        }
        guard contentVersion == billsContentVersion else {
            log("账单请求期间产生了新结算，丢弃旧列表快照")
            return
        }
        // 与 Android Bills.saveServer 一致：服务端拉回什么就存什么，
        // 不再保留本地旧的 payUrl（支付地址由拦截页重新写回）。
        bills = parsed
        saveBills()
        refreshUnpaid()
        log("查账单：解析 \(parsed.count) 笔，未支付 \(parsed.filter { !$0.paid && $0.settling && $0.due > 0.005 }.count) 笔")
        // 与 Android BillsDialog.syncServerBills 一致：未结算单的估算逐笔写进日志
        for bill in parsed where bill.settling {
            let origin = String(format: "%.2f", bill.fee)
            let due = String(format: "%.2f", bill.due)
            log("未结算单估算 \(bill.bikeNo)：原价 \(origin) → 待付 \(due)"
                + (bill.estimated ? "（估算）" : "（无抵扣证据）"))
        }
        if manual, !parsed.isEmpty {
            statusText = "已同步服务端账单 \(parsed.count) 笔"; statusTone = .ok
        }
        // 与 Android syncBillsOnce 一致：发现待支付单时留一条拦截日志
        if !unpaidOrderId.isEmpty {
            log("发现未支付订单 \(unpaidOrderId)，已拦截开锁")
        }
        await refreshSettlePage()
    }

    private func saveBills() {
        guard let data = try? JSONEncoder().encode(bills),
              let text = String(data: data, encoding: .utf8) else { return }
        Settings.set("ride_bills", text)
    }

    private func upsertBill(_ bill: Bill) {
        billsContentVersion += 1
        bills.removeAll { !$0.orderId.isEmpty && $0.orderId == bill.orderId }
        bills.insert(bill, at: 0)
        bills.sort { $0.endMs > $1.endMs }
        if bills.count > 100 { bills.removeLast(bills.count - 100) }
        saveBills()
        refreshUnpaid()
    }

    private func refreshUnpaid() {
        // 与 Android 一致：只有「已结算待支付」的账单才拦截开锁；
        // 仍在结算中的单子金额未定，先等确认，避免把用户锁在无法支付的入口。
        let wasBlocked = !unpaidOrderId.isEmpty
        unpaidOrderId = bills.first(where: { !$0.paid && $0.settling && $0.due > 0.005 })?.orderId ?? ""
        if unpaidOrderId.isEmpty {
            // 与 Android refreshUnpaid 一致：拦截解除时留一条日志
            if wasBlocked { log("上一笔已付清，开锁已恢复") }
            return
        }
        // 与 Android refreshUnpaid 一致：只在刚出现待支付时提示一次，骑行中不打扰
        guard !wasBlocked, !hasActiveOrder else { return }
        let due = bills.first(where: { $0.orderId == unpaidOrderId })?.due ?? 0
        guard due > 0.005 else { return }
        let amount = String(format: "%.2f", due)
        log("未支付拦截生效：订单 \(unpaidOrderId)，待付 \(amount) 元")
        // 与 Android checkUnpaid 一致：欠费提醒同时记一条信用分提示
        log("⚠ 欠费可能导致信用分下降、下次无法扫码")
        showToast("上笔订单待付 \(amount) 元，付清后才能继续骑", long: true)
    }

    /// 服务端没直接给结算字段时，用官方结束页补拉；仍无金额就不编造本地账单。
    /// `localReturn` 区分两条路径：本地还车（Android showFee，没账单时副标题显示估算）
    /// 与外部还车（Android fetchExternalBill，拉不到只记日志，不显示估算）。
    private func recordSettlement(_ raw: String?, orderId: String, bikeNo: String,
                                  expectedToken: String? = nil,
                                  localReturn: Bool = true) async {
        guard !orderId.isEmpty else { return }
        if let expectedToken, expectedToken != meituanToken { return }
        let token = expectedToken ?? meituanToken
        let startMs = (rideStartedAt?.timeIntervalSince1970 ?? 0) * 1000
        let endMs = Date().timeIntervalSince1970 * 1000
        var sourceRaw = raw
        var bill = MeituanApi.parseSettlement(raw, orderId: orderId, bikeNo: bikeNo,
                                              startMs: startMs, endMs: endMs,
                                              external: !localReturn)
        // 与 Android showFee 一致：rideState 里没有结算字段时，先用还车 command 的费用快照兜底
        if bill == nil, !cachedFeeJson.isEmpty, cachedFeeJson != raw {
            sourceRaw = cachedFeeJson
            bill = MeituanApi.parseSettlement(cachedFeeJson, orderId: orderId, bikeNo: bikeNo,
                                              startMs: startMs, endMs: endMs,
                                              external: !localReturn)
            if bill != nil { cachedFeeJson = "" }
        }
        if bill == nil {
            let endRaw = await api.endPage(token: token, orderId: orderId, bike: bikeNo,
                                           bikeSession: bikeSession, uuid: uuid)
            sourceRaw = endRaw
            bill = MeituanApi.parseSettlement(endRaw, orderId: orderId, bikeNo: bikeNo,
                                              startMs: startMs, endMs: endMs,
                                              external: !localReturn)
        }
        guard var bill else {
            // 与 Android showFee 一致：本地还车没拿到账单时副标题显示本地估算金额，
            // 但估算值不写入历史账单；外部还车（Android fetchExternalBill）只记日志。
            if localReturn {
                log("费用：本地估算（服务端未返回账单）")
                presentSettlementFee(String(format: "估算 %.1f 元", estimatedFee))
            } else {
                log("补拉结算：响应无应付金额，不记账单")
            }
            return
        }
        if let expectedToken, expectedToken != meituanToken { return }
        if bill.payUrl.isEmpty {
            bill.payUrl = bills.first(where: { $0.orderId == orderId })?.payUrl ?? ""
        }
        // 与 Android showFee 一致：只有待付大于 0.001 才弹「骑行结算」卡片，
        // 月卡全额抵扣时只在副标题显示金额，不再催支付。
        if bill.due > 0.001 { lastSettlement = bill }
        // 与 Android showFee 一致：结算原文与金额核算写日志，便于和美团侧对账
        log("结算原文: " + String((sourceRaw ?? "").prefix(1200)))
        // Android showFee:5075 的核算行带优惠金额
        let discount = MeituanApi.settlementDiscountOf(sourceRaw)
        log("结算核算: 应付 \(String(format: "%.2f", bill.fee))"
            + " 实付 \(String(format: "%.2f", bill.actualPay))"
            + " 优惠 \(String(format: "%.2f", discount))"
            + " 待付 \(String(format: "%.2f", bill.due))"
            + (bill.payUrl.isEmpty ? "" : " 支付页已取到"))
        if !bill.desc.isEmpty { log("优惠：" + bill.desc) }
        // 与 Android showFee:5045 一致：marketTagDesc 单独记一条标签日志
        let marketTag = JsonScan.findField(sourceRaw, "marketTagDesc")
        if !marketTag.isEmpty { log("标签：" + marketTag) }
        // 与 Android showFee 的行情文案一致：应付 X / 实付 Y
        var feeText = String(format: "应付 %.2f", bill.fee)
        if bill.actualPay > 0 { feeText += String(format: " / 实付 %.2f", bill.actualPay) }
        log("费用：" + feeText)
        presentSettlementFee(feeText)
        upsertBill(bill)
        // 与 Android showFee:5095 / fetchExternalBill:4865 一致：本地还车与外部补拉分开记
        log((localReturn ? "已记入历史账单：" : "已补记外部还车账单：")
            + "\(bill.bikeNo) ¥\(String(format: "%.2f", bill.fee))"
            + (bill.paid ? "（已付清）" : "（待支付）"))
    }

    /// 与 Android showFee 一致：还车后副标题显示费用文案，8 秒后切「还车完成」，
    /// 再过 2.5 秒整行隐藏（有进行中订单时不隐藏）。
    private func presentSettlementFee(_ text: String) {
        settlementSubtitle = text
        settlementRowVisible = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self else { return }
            self.settlementSubtitle = "还车完成"
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !self.hasActiveOrder else { return }
            self.settlementRowVisible = false
        }
    }

    private func refreshSettlePage() async {
        guard !unpaidOrderId.isEmpty, Date().timeIntervalSince(lastSettleAt) >= 8 else { return }
        // 与 Android syncSettlePage 一致：用 GPS 坐标，uuid 固定传空串
        let point = location.gcj
        guard let point else { return }
        lastSettleAt = Date()
        let orderId = unpaidOrderId
        let token = meituanToken
        let contentVersion = billsContentVersion
        let raw = await api.settlePage(token: token, orderId: orderId,
                                       lat: String(format: "%.7f", point.lat),
                                       lng: String(format: "%.7f", point.lng),
                                       bikeSession: bikeSession, uuid: "")
        guard token == meituanToken, orderId == unpaidOrderId,
              contentVersion == billsContentVersion else { return }
        if handleTokenExpiry(raw, expectedToken: token) { return }
        guard !raw.hasPrefix("ERR") else {
            log("未支付拦截页失败: \(String(raw.prefix(200)))")
            return
        }
        // 与 Android syncSettlePage 一致：拦截页原文、权威金额和支付地址都写日志
        log("未支付拦截页 querySettePage: \(String(raw.prefix(200)))")
        log("拦截页链接字段：\(MeituanApi.linkFieldNames(raw))")
        if let info = MeituanApi.settlePageInfo(raw) {
            log("拦截页金额：待付 \(String(format: "%.2f", info.unpaid)) 元"
                + "（原价 \(String(format: "%.2f", info.unpaid + info.deduction))"
                + "，抵扣 \(String(format: "%.2f", info.deduction))）"
                + (info.unpaid <= 0.005 ? "，已全额抵扣，不拦截开锁" : ""))
        }
        let pay = MeituanApi.pickPayURL(raw)
        if MeituanApi.isCashierURL(pay) {
            log("未支付订单支付地址：\(pay)")
        } else if !pay.isEmpty {
            log("拦截页链接（未采用）：\(pay)")
        } else {
            log("拦截页里没有支付地址，点击按钮仍打开美团 App")
        }
        bills = MeituanApi.applySettlePage(raw, orderId: orderId, to: bills)
        saveBills()
        refreshUnpaid()
    }

    func openPayment(for bill: Bill? = nil) {
        // 与 Android Bills.openPay 一致：没装美团就别把用户丢进没有支付入口的页面
        guard let probe = URL(string: "imeituan://www.meituan.com/"),
              UIApplication.shared.canOpenURL(probe) else {
            meituanInstallPrompt = true
            return
        }
        setStatus("正在打开美团支付…", .normal)
        let orderId = bill?.orderId ?? unpaidOrderId
        let saved = bill ?? bills.first(where: { $0.orderId == orderId })
        var candidates: [URL] = []
        if let text = saved?.payUrl, let url = URL(string: text),
           ["https", "http", "imeituan", "meituan", "alipays", "weixin"].contains(url.scheme?.lowercased() ?? "") {
            candidates.append(url)
            log("支付页已取到")
        }
        let encoded = orderId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        // 与 Android Bills.openPay 一致：订单页路由优先带订单号，失败再退普通入口，
        // 再退 tab 路由，最后退美团首页。
        for base in ["imeituan://www.meituan.com/bike/order_page",
                     "imeituan://www.meituan.com/bike/tab"] {
            if !encoded.isEmpty, let url = URL(string: "\(base)?orderId=\(encoded)") {
                candidates.append(url)
            }
            if let url = URL(string: base) { candidates.append(url) }
        }
        if let url = URL(string: "imeituan://www.meituan.com/") { candidates.append(url) }
        openPaymentCandidates(candidates, index: 0)
    }

    private func openPaymentCandidates(_ candidates: [URL], index: Int) {
        guard index < candidates.count else {
            meituanInstallPrompt = true
            // 与 Android BillsDialog 去支付失败分支的 Fx.toastLong 一致
            showToast("未能打开美团，请手动打开美团支付", long: true)
            return
        }
        UIApplication.shared.open(candidates[index], options: [:]) { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                if success {
                    // 与 Android BillsDialog 去支付成功分支的 Fx.toastLong 一致
                    self.showToast("已打开美团骑行订单，未支付的就是这笔", long: true)
                } else {
                    self.openPaymentCandidates(candidates, index: index + 1)
                }
            }
        }
    }

    /// 与 Android openInstallPage 一致：先走应用商店，没有商店再退美团官网
    func openMeituanInstall() {
        guard let store = URL(string: "itms-apps://itunes.apple.com/cn/app/id423084029") else { return }
        UIApplication.shared.open(store, options: [:]) { [weak self] success in
            guard !success else { return }
            Task { @MainActor in
                guard let web = URL(string: "https://i.meituan.com/") else { return }
                UIApplication.shared.open(web)
                self?.log("未打开应用商店，已退回美团官网")
            }
        }
    }

    // MARK: - 蓝牙车辆数据与日志

    func refreshBleVehicles() async {
        guard account.hasLocalAccount else {
            // 与 Android refreshBleVehicles 一致：设置页动作全部用底部气泡（Fx.toast），
            // 设置页是全屏覆盖，写状态灯用户看不到。
            showToast("请先登录后再更新")
            return
        }
        showToast("正在从云端更新蓝牙车辆数据…")
        log("开始从云端更新蓝牙车辆数据")
        if !account.hasValidSession {
            let result = await account.validate()
            guard result.ok else {
                // 与 Android refreshBleVehicles 一致：网络问题提示稍后重试，其余用错误码文案
                let message = result.error == "NETWORK" ? "网络不可用，请稍后重试"
                    : AccountSession.message(for: result.error)
                showToast(message)
                log("蓝牙车辆数据更新失败：\(message)")
                return
            }
        }
        switch await account.fetchBleVehicles() {
        case .network:
            // 与 Android 一致：请求异常按网络异常提示
            showToast("更新失败：网络异常")
            log("蓝牙车辆数据更新失败：网络异常")
            return
        case .failure(let error):
            let message = error.isEmpty ? "更新失败，请稍后重试" : AccountSession.message(for: error)
            showToast(message)
            log("蓝牙车辆数据更新失败：\(message)")
            return
        case .ok(let lines):
            let added = bleMap.mergeCloud(lines)
            showToast(lines.isEmpty ? "云端暂无蓝牙车辆数据"
                : "云端共 \(lines.count) 条，本次新增 \(added) 条")
            log("蓝牙车辆数据更新完成：云端 \(lines.count) 条，新增 \(added) 条")
        }
    }

    /// 与 Android scheduleBleMidnightUpload 一致：每天 00:00:05 上传一次；
    /// App 不在运行时由「当天是否已上传」的日期判断在下次回前台补传。
    private func scheduleBleMidnightUpload() {
        bleMidnightTimer?.invalidate()
        bleMidnightTimer = nil
        guard bleUploadEnabled, account.hasLocalAccount else { return }
        let calendar = Calendar.current
        var next = calendar.date(bySettingHour: 0, minute: 0, second: 5, of: Date()) ?? Date()
        if next <= Date() {
            next = calendar.date(byAdding: .day, value: 1, to: next) ?? Date()
        }
        bleMidnightTimer = Timer.scheduledTimer(withTimeInterval: max(1, next.timeIntervalSinceNow),
                                                repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.uploadBleSeen(manual: false)
                self.scheduleBleMidnightUpload()
            }
        }
    }

    func uploadBleSeen(manual: Bool = true) async {
        guard manual || bleUploadEnabled else { return }
        // 与 Android uploadBleSeenNow 一致：设置页触发的手动上传全部走底部气泡（Fx.toast）
        guard account.hasLocalAccount else {
            if manual { showToast("请先登录后再上传") }
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        let today = formatter.string(from: Date())
        if !manual && Settings.string("ble_seen_day") == today { return }
        guard !bleUploadRunning else {
            if manual { showToast("正在上传，请稍候") }
            return
        }
        let pairs = bleMap.seenPairs()
        if pairs.isEmpty {
            if manual {
                showToast("本机暂无蓝牙扫描记录")
                log("手动上传：本机暂无蓝牙记录")
            } else {
                // 与 Android maybeUploadBleSeen 一致：当天没有记录也记下日期，避免每次回前台重试。
                Settings.set("ble_seen_day", today)
            }
            return
        }
        bleUploadRunning = true
        defer { bleUploadRunning = false }
        if manual {
            showToast("开始上传 \(pairs.count) 条蓝牙记录…")
            log("手动上传蓝牙记录 \(pairs.count) 条")
        }
        if !account.hasValidSession {
            let result = await account.validate()
            guard result.ok else {
                // 与 Android 手动上传一致：失败时带上具体原因
                let reason = result.error == "NETWORK" ? "网络不可用" : AccountSession.message(for: result.error)
                if manual { showToast("上传失败：" + reason) }
                log((manual ? "手动上传失败：" : "蓝牙记录上传失败：") + reason)
                return
            }
        }
        for start in stride(from: 0, to: pairs.count, by: 400) {
            let part = Array(pairs[start..<min(start + 400, pairs.count)])
            guard await account.uploadBleSeen(part) else {
                // 登录态还在却上传失败算异常，否则只是服务端没确认
                let reason = account.hasValidSession ? "" : "上传异常"
                if manual {
                    showToast(reason.isEmpty ? "上传失败，请稍后重试" : "上传失败：" + reason)
                }
                log((manual ? "手动上传失败：" : "蓝牙记录上传失败：")
                    + (reason.isEmpty ? "服务端未确认" : reason))
                return
            }
        }
        Settings.set("ble_seen_day", today)
        if manual {
            // 与 Android uploadBleSeenNow 一致：手动上传成功才提示
            showToast("蓝牙记录已上传")
            log("手动上传完成：\(pairs.count) 条")
        } else {
            log("蓝牙车辆数据已上传 \(pairs.count) 条")
        }
    }

    // MARK: - 美团登录

    func applyMeituanCookie(_ cookie: String) {
        let plausible = MeituanApi.probeCandidates(cookie: cookie)
        guard !plausible.isEmpty else {
            setStatus("未从登录页获取到有效 Cookie", .error)
            log("美团登录页未取到可用 Token（Cookie 长度 \(cookie.count)）")
            return
        }
        // 登录页 Cookie 里带动态字段，同一组候选会被反复探测；
        // 同一组候选 8 秒内只验一次，避免日志被 401 刷屏、也避免反复打扰服务端。
        let signature = plausible.joined(separator: "|")
        if signature == lastProbeSignature,
           Date().timeIntervalSince(lastProbeAt) < 8 {
            return
        }
        lastProbeSignature = signature
        lastProbeAt = Date()
        meituanLoginGeneration += 1
        let generation = meituanLoginGeneration
        setStatus("正在验证美团登录态", .normal)
        log("已获取 \(plausible.count) 个候选 Token，开始验证")
        Task {
            for (index, token) in plausible.enumerated() {
                guard generation == meituanLoginGeneration else { return }
                // 与 Android 一致：网页登录监测用空 bikeSession 探测
                if rejectedProbeTokens.contains(token) { continue }
                let response = await api.probeToken(token: token, bikeSession: "")
                guard generation == meituanLoginGeneration else { return }
                if MeituanApi.isTokenAccepted(response) {
                    // 网页内直接换账号时，不能让旧账号订单和账单进入新账号的恢复流程。
                    if meituanToken != token { clearMeituanLogin() }
                    meituanToken = token
                    Settings.set("tok", TokenVault.encrypt(token))
                    rejectedProbeTokens.removeAll()
                    setStatus("美团账号已登录", .ok)
                    log("美团登录成功（候选 \(index + 1) 通过校验）")
                    await refreshNearby(force: true)
                    await syncRideState()
                    // 与 Android 一致：新登录的账号立刻拉一次账单，不等 8 秒节流
                    await loadBills(showBusy: false, force: true)
                    return
                }
                // 明确的业务失败不再重试；网络错误（ERR）保留候选，下次再试
                if !response.hasPrefix("ERR") { rejectedProbeTokens.insert(token) }
                log("候选 \(index + 1) 校验未通过：\(String(response.prefix(80)))")
            }
            guard generation == meituanLoginGeneration else { return }
            setStatus("登录态验证失败，请在美团登录页完成登录后重试", .error)
        }
    }

    /// 与 Android logout 一致：只清 Token 与登录探测缓存，
    /// 车辆、账单、订单等本地状态保留（安卓退出登录同样不清 Bills 与车辆缓存）。
    func clearMeituanLogin() {
        meituanLoginGeneration += 1
        rejectedProbeTokens.removeAll()
        meituanToken = ""
        Settings.set("tok", "")
        log("已退出登录，Token 已清除")
        setStatus("美团登录已清除", .normal)
    }
}

