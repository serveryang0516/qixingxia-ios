import Foundation
import SwiftUI
import UIKit
import CoreLocation
import Combine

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
        }
    }
    /// 已有本机蓝牙扫描证据的车号：地图每帧都要用，
    /// 之前每辆车都单独加锁查询，上千辆时明显掉帧。
    @Published private(set) var bleVisibleBikeNos: Set<String> = []
    @Published var fences: [Fence] = []
    @Published var statusText = ""
    @Published var mapStateText = "地图：初始化"
    @Published var busy = false
    @Published var ridingSeconds: Int = 0
    @Published var currentOrderId = ""
    @Published var currentBikeNo = ""
    @Published var currentBikeId = ""
    @Published var pricing = Pricing()
    @Published var bills: [Bill] = []
    @Published private(set) var billsRefreshing = false
    @Published var lastSettlement: Bill?
    @Published var meituanInstallPrompt = false
    @Published var accountLoginRequested = false
    @Published var inputBikeNo = ""
    @Published var tempLocked = false
    @Published var unpaidOrderId = ""
    @Published var selectedBike: BikePin?
    @Published var findTarget: BikePin?
    @Published var compassEnabled = false
    @Published var mapCenter: GeoPoint?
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
    @Published var searchHistory: [String] = []
    @Published private(set) var logs: [String] = []
    @Published var bleUploadEnabled = true {
        didSet {
            Settings.set("ble_upload_on", bleUploadEnabled)
            if bleUploadEnabled { Task { await self.uploadBleSeen(manual: false) } }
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
    private var lastActionAt = Date.distantPast
    private var lastBillsAt = Date.distantPast
    private var lastSettleAt = Date.distantPast
    private var billsLoading = false
    private var billsContentVersion = 0
    private var rideStateSyncing = false
    private var bleUploadRunning = false
    private var bleDetailRunning = false
    private var bikeDetailRunning = false
    private var fenceRefreshing = false
    private var meituanLoginGeneration = 0
    private var lastProbeSignature = ""
    private var lastProbeAt = Date.distantPast
    private var bikeInventory: [String: BikePin] = [:]
    private var lastGridCenter: GeoPoint?
    private var gridSampling = false
    /// 采样期间又收到的新中心点：本轮结束后立刻补跑，避免丢弃导致车辆停在旧位置。
    private var pendingNearbyPoint: GeoPoint?
    private var lastNearbyFailedAt = Date.distantPast
    private var loggedFirstFix = false
    /// 靠近车辆只提醒一次，离开 150 米后复位（与 Android nearbyNotified 一致）
    private var nearbyNotified = false
    /// 附近采样被 WAF 403 限流后的静默期，避免持续重试加重封禁
    private var blockedUntil: Date?
    /// 列表续航已经请求过的 distId，避免滚动时重复打详情接口
    private var rangeRequested = Set<String>()
    private var bleBatteries: [String: Int] = [:]
    private var lastRideSnapshot = ""
    private var selectionGuardUntil = Date.distantPast
    private var cancellables: Set<AnyCancellable> = []

    var hasActiveOrder: Bool { !currentOrderId.isEmpty }
    /// 服务端 bikeId 参数与车锁蓝牙扫描都用 10 位车号（与 Android currentBike 一致）；
    /// 只有在车号确实未知时才退回 distId，避免拿 11 位 distId 去扫不到车锁。
    var actionBikeId: String { currentBikeNo.isEmpty ? currentBikeId : currentBikeNo }
    var payBlocked: Bool { !hasActiveOrder && !unpaidOrderId.isEmpty }
    var unpaidBills: [Bill] { bills.filter { !$0.paid && $0.due > 0.005 } }
    var unpaidTotal: Double { unpaidBills.reduce(0) { $0 + $1.due } }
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
        statusText = "已接近车辆 \(number)，约 \(Int(distance.rounded())) 米"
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
        meituanToken = Settings.string("meituan_token", "")
        bikeSession = Settings.string("bike_session")
        if bikeSession.isEmpty {
            bikeSession = MeituanApi.newBikeSession()
            Settings.set("bike_session", bikeSession)
        }
        inputBikeNo = Settings.string("pinned_bike")
        tempLocked = !Settings.string("temp_lock_oid").isEmpty
        dropLocked = Settings.bool("drop_locked", true)
        satellite = Settings.bool("map_satellite")
        bleUploadEnabled = Settings.bool("ble_upload_on", true)
        searchHistory = Settings.string("bike_search_history")
            .split(separator: ",").map(String.init).filter { !$0.isEmpty }
        if let data = Settings.string("ride_bills").data(using: .utf8) {
            bills = (try? JSONDecoder().decode([Bill].self, from: data)) ?? []
        }
        refreshUnpaid()
        let cachedFences = Settings.string("fences_json")
        if !cachedFences.isEmpty { fences = MeituanApi.parseFences(cachedFences) }
        if let lat = Double(Settings.string("drop_lat")),
           let lng = Double(Settings.string("drop_lng")) {
            dropPoint = GeoPoint(lat: lat, lng: lng)
            log("还车点保持原位置，不随定位移动")
        }
        // 一次性迁移：旧版本在没有历史时会把红点吸附到当前城市，
        // 导致默认红点跑到几百公里外。首次升级只纠正一次，之后尊重用户手动拖动的位置。
        if Settings.string("drop_longxing_migrated").isEmpty {
            Settings.set("drop_longxing_migrated", "1")
            let fallback = GeoPoint(lat: 39.5072782, lng: 121.3251621)
            if let point = dropPoint, GeoGeometry.distanceMeters(point, fallback) > 50_000 {
                Settings.set("drop_lat", "")
                Settings.set("drop_lng", "")
                dropPoint = nil
            }
        }
        // 与 Android restoreDrop 一致：没有历史还车点时固定摆到长兴岛的默认点，
        // 不能跟随当前 GPS（用户在外地测试时红点会被拉到几百公里外）。
        // 已缓存的围栏里有长兴岛附近 P 点就直接吸附，否则等围栏加载后再吸附。
        if dropPoint == nil {
            let fallback = GeoPoint(lat: 39.5072782, lng: 121.3251621)
            if let nearest = GeoGeometry.nearestParkingCenter(fallback, fences: fences),
               GeoGeometry.distanceMeters(fallback, nearest) < 5000 {
                dropPoint = nearest
            } else {
                dropPoint = fallback
                dropAutoPlaced = true
            }
        }
        lock.onObserved = { [weak self] bikeNo in
            guard let self else { return }
            self.bleMap.putObserved(bikeNo: bikeNo, mac: "")
            self.refreshBleVisibility()
        }
        lock.batteryProvider = { [weak self] bikeNo in
            guard let self else { return -1 }
            return self.bleBatteries[bikeNo]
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
            }
            self.checkNearbyBike()
        }
            .store(in: &cancellables)
        lock.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - 启动

    func bootstrap() {
        location.start()
        log("应用启动 V\(DeviceInfo.clientVersion)")
        Task {
            await api.warmUp()
            if account.autoLogin, account.hasStoredSession {
                if account.offlineValid {
                    statusText = "离线校验通过，正在在线复核"
                }
                let result = await account.validate()
                log("账号在线复核：\(result.ok ? "通过" : result.error)")
                if !result.ok, result.error != "NETWORK" {
                    statusText = AccountSession.message(for: result.error)
                }
            }
            let token = meituanToken
            if !token.isEmpty {
                let state = await api.verifyToken(token)
                log("美团登录态检查：\(state)")
                if state == "EXPIRED", token == meituanToken {
                    meituanLoginGeneration += 1
                    meituanToken = ""
                    Settings.set("meituan_token", "")
                    statusText = "美团登录已失效，请重新登录"
                }
            }
            startRefreshLoop()
            startAccountRecheck()
            await refreshNearby(force: true)
            await syncRideState()
            await loadBills(showBusy: false)
            await uploadBleSeen(manual: false)
        }
    }

    /// 切到前台时恢复定位、订单与当天蓝牙数据同步。
    func resume() {
        location.start()
        Task {
            if account.hasLocalAccount, account.needsOnlineCheck(interval: 1800) {
                _ = await account.validate()
            }
            await syncRideState()
            await refreshNearby(force: false)
            await loadBills(showBusy: false)
            await uploadBleSeen(manual: false)
        }
    }

    func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs.insert("\(formatter.string(from: Date()))  \(message)", at: 0)
        if logs.count > 300 { logs.removeLast(logs.count - 300) }
    }

    /// 重算哪些车在地图上显示蓝牙标识
    private func refreshBleVisibility() {
        bleVisibleBikeNos = bleMap.supportedBikeNos(bikes.map(\.bikeNo))
    }

    func clearLogs() { logs.removeAll() }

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
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                await self?.refreshNearby(force: false)
            }
        }
        rideSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await self?.syncRideState()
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
                    self.statusText = AccountSession.message(for: result.error)
                    self.accountLoginRequested = true
                }
            }
        }
    }

    /// 开锁、还车和临停操作与 Android 一样，必须先完成一次新的在线校验。
    func validateAccountForAction() async -> Bool {
        guard account.hasLocalAccount else {
            statusText = "请先登录并激活骑行侠账号"
            accountLoginRequested = true
            return false
        }
        guard !accountActionBusy else {
            statusText = "账号校验中，请稍候"
            return false
        }
        accountActionBusy = true
        defer { accountActionBusy = false }
        statusText = "账号校验中…"
        let result = await account.validate()
        guard result.ok else {
            statusText = result.error == "NETWORK" ? "网络不可用，请稍后重试" : AccountSession.message(for: result.error)
            if result.error != "NETWORK", !account.hasLocalAccount { accountLoginRequested = true }
            return false
        }
        guard account.hasValidSession else {
            statusText = AccountSession.message(for: "ACCOUNT_EXPIRED")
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
        rideStateSyncing = true
        defer { rideStateSyncing = false }
        let token = meituanToken
        let raw = await api.rideState(token: token, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        captureBikeSession(raw)
        if handleTokenExpiry(raw, expectedToken: token) {
            statusText = "美团登录已失效，请重新登录"
            return
        }
        guard MeituanApi.isRideStateSuccess(raw) else { return }
        let state = MeituanApi.parseRideState(raw)
        guard !state.orderId.isEmpty else {
            guard !currentOrderId.isEmpty else { return }
            let endedOrder = currentOrderId
            let endedBike = actionBikeId
            await recordSettlement(raw, orderId: endedOrder, bikeNo: endedBike, expectedToken: token)
            guard token == meituanToken else { return }
            currentOrderId = ""
            currentBikeId = ""
            currentBikeNo = ""
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            lastRideSnapshot = ""
            stopRideTimer()
            statusText = "订单已结束，可在账单中查看"
            log("服务端确认订单已结束")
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
        currentOrderId = state.orderId
        currentBikeId = identity.bikeId
        currentBikeNo = identity.bikeNo
        if rideTimer == nil || previousOrder != state.orderId {
            let start = state.startedAt > 0
                ? Date(timeIntervalSince1970: state.startedAt / 1000) : Date()
            startRideTimer(at: start)
        }
        if previousOrder != state.orderId {
            if !tempLocked { Settings.set("temp_lock_oid", "") }
            log("已恢复服务端订单，车辆 \(currentBikeNo)")
            markLocalBillsPaidWhileRiding()
        }
        if previousOrder != state.orderId || previousTemp != tempLocked {
            statusText = tempLocked ? "临时锁车中 · 计时继续" : "骑行中"
        }
    }

    func refreshNearby(force: Bool, at override: GeoPoint? = nil) async {
        // 被 WAF 403 限流期间直接跳过，避免继续轰炸延长封禁。
        if let blockedUntil, Date() < blockedUntil { return }
        let point = override ?? mapCenter ?? location.gcj
        guard let point, (!busy || force) else { return }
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

    private func performNearbySample(at point: GeoPoint, retry: Bool = true) async {
        mapStateText = "地图：网格采样中…"
        let loginGeneration = meituanLoginGeneration
        if let lastGridCenter, GeoGeometry.distanceMeters(lastGridCenter, point) > 2500 {
            bikeInventory.removeAll()
        }
        lastGridCenter = point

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
        // 单点覆盖半径 1000 米，点距保持在 150 米左右即可无遗漏覆盖全屏；
        // 12×12=144 个点足够，比安卓的 18×18 少一半请求，降低被 WAF 限流的概率。
        let n = min(12, max(6, Int(ceil(span / 150)) + 1))
        let half = n / 2
        let lo = -half, hi = n - 1 - half
        let denominator = Double(max(1, n - 1))
        let dLat = (height * metersPerPixel / denominator) / 111320
        let dLng = (width * metersPerPixel / denominator) / (111320 * cosLat)
        var points: [GeoPoint] = []
        for dy in lo...hi {
            for dx in lo...hi {
                points.append(GeoPoint(lat: point.lat + Double(dy) * dLat,
                                       lng: point.lng + Double(dx) * dLng))
            }
        }

        let api = self.api
        // 与 Android GridSampler 的 32 线程池一致：并发滑动窗口。
        let maxConcurrent = 8
        var values = [String](repeating: "", count: points.count)
        var nextIndex = 0
        func samplePath(_ index: Int) -> (String, String) {
            let sample = points[index]
            return (String(format: "%.6f", sample.lat), String(format: "%.6f", sample.lng))
        }
        // 先用中心点做探针：被 WAF 403 时继续把 324 个请求打出去只会加重封禁，
        // 表现就是整轮“324 个采样点无有效响应”，还会让车越采越少。
        let centerIndex = points.count / 2
        var probeRaw = ""
        var blocked = false
        for attempt in 0..<3 {
            let (lat, lng) = samplePath(centerIndex)
            probeRaw = await api.nearbyBikesRaw(token: "", lat: lat, lng: lng)
            values[centerIndex] = probeRaw
            blocked = probeRaw.hasPrefix("HTTP403") || probeRaw.contains("403 Forbidden")
            guard blocked else { break }
            if attempt < 2 {
                // 2 秒、4 秒退避后再探，仍被拦就放弃本轮，等下一轮地图事件再采。
                let wait = UInt64(2_000_000_000) << UInt64(attempt)
                try? await Task.sleep(nanoseconds: wait)
            }
        }
        if blocked {
            blockedUntil = Date().addingTimeInterval(45)
            mapStateText = "地图：采样被限流，稍后自动重试"
            if lastNearbyFailedAt == .distantPast
                || Date().timeIntervalSince(lastNearbyFailedAt) > 30 {
                lastNearbyFailedAt = Date()
                log("附近车辆加载失败：\(points.count) 个采样点被 403 限流，\(45) 秒后自动重试")
            }
            return
        }
        await withTaskGroup(of: (Int, String).self) { group in
            for _ in 0..<min(maxConcurrent, points.count) {
                let index = nextIndex
                nextIndex += 1
                if index == centerIndex { continue }
                let (lat, lng) = samplePath(index)
                group.addTask {
                    let raw = await api.nearbyBikesRaw(token: "", lat: lat, lng: lng)
                    return (index, raw)
                }
            }
            for await (index, raw) in group {
                values[index] = raw
                guard nextIndex < points.count else { continue }
                let next = nextIndex
                nextIndex += 1
                if next == centerIndex { continue }
                let (lat, lng) = samplePath(next)
                group.addTask {
                    let raw = await api.nearbyBikesRaw(token: "", lat: lat, lng: lng)
                    return (next, raw)
                }
            }
        }
        let responses = values
        guard loginGeneration == meituanLoginGeneration else {
            log("登录状态已变化，丢弃旧地图采样结果")
            return
        }
        // 几百份响应在主线程解析会直接卡住界面，放到后台解析，主线程只做字典合并。
        let parsed = await Task.detached(priority: .userInitiated) { () -> [(String, [BikePin])] in
            responses.map { ($0, MeituanApi.parseBikePins($0, grid: 0)) }
        }.value

        var successCount = 0
        var observedIds = Set<String>()
        var firstRaw = ""
        var firstError = ""
        var firstUnexpected = ""
        for (raw, pins) in parsed {
            if raw.hasPrefix("ERR") {
                if firstError.isEmpty { firstError = raw }
                continue
            }
            guard raw.contains("\"bike\"") else {
                // 200 但不含 bike：记录服务端原始响应，便于定位是风控、限流还是参数问题。
                if firstUnexpected.isEmpty, !raw.isEmpty { firstUnexpected = raw }
                continue
            }
            successCount += 1
            if firstRaw.isEmpty { firstRaw = raw }
            for pin in pins {
                guard !pin.distId.isEmpty else { continue }
                observedIds.insert(pin.distId)
                if let old = bikeInventory[pin.distId] {
                    var updated = pin
                    if updated.remainMileage < 0 { updated.remainMileage = old.remainMileage }
                    if updated.serverDistance.isEmpty { updated.serverDistance = old.serverDistance }
                    bikeInventory[pin.distId] = updated
                } else {
                    bikeInventory[pin.distId] = pin
                }
            }
        }
        // 覆盖率够时就清理过期车辆：网格点间隔 90 米、单点半径 1000 米，点位高度重叠，
        // 少量点位失败不会误删。要求 100% 成功会让陈旧车辆一直累积到上限。
        if successCount * 5 >= points.count * 4 {
            bikeInventory = BikeInventoryLogic.removingStale(
                bikeInventory, observedIds: observedIds, samplePoints: points)
        }
        func byDistance(_ bike: BikePin) -> Double {
            GeoGeometry.distanceMeters(point, GeoPoint(lat: bike.lat, lng: bike.lng))
        }
        if bikeInventory.count > 3000 {
            let keep = bikeInventory.values.sorted { byDistance($0) < byDistance($1) }.prefix(2000)
            bikeInventory = Dictionary(uniqueKeysWithValues: keep.map { ($0.distId, $0) })
        }
        // 与 Android 一致：地图最多显示最近 2000 辆（累计超出时再裁剪）。
        let sorted = bikeInventory.values.sorted { byDistance($0) < byDistance($1) }.prefix(2000).map { $0 }
        // 部分点位失败时 sorted 可能为空，这时不能把地图清空，否则会看到车辆忽有忽无。
        if successCount > 0, !sorted.isEmpty || bikes.isEmpty { bikes = sorted }
        // 逐辆写盘会在主线程反复 open/write/close，几千次必然卡顿；改成批量并放到后台。
        let pairs = sorted.filter { !$0.mac.isEmpty && !$0.bikeNo.isEmpty }
            .map { (bikeNo: $0.bikeNo, mac: $0.mac) }
        if !pairs.isEmpty {
            let store = bleMap
            Task.detached(priority: .utility) { store.putMany(pairs) }
        }
        if !firstRaw.isEmpty, MeituanApi.hasPricing(firstRaw) {
            pricing = MeituanApi.parsePricing(firstRaw)
        }
        if successCount == 0, sorted.isEmpty {
            // 整轮失败常见于瞬时风控/网络抖动：先退避 1.2 秒用小并发重试一次，
            // 仍失败才写运行日志（Android 同样不弹提示打断用户）。
            if retry {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard loginGeneration == meituanLoginGeneration else { return }
                await performNearbySample(at: point, retry: false)
                return
            }
            mapStateText = "地图：采样失败"
            if lastNearbyFailedAt == .distantPast
                || Date().timeIntervalSince(lastNearbyFailedAt) > 30 {
                lastNearbyFailedAt = Date()
                var detail = ""
                if !firstError.isEmpty {
                    detail = "，首个错误：" + String(firstError.prefix(80))
                } else if !firstUnexpected.isEmpty {
                    detail = "，首个响应：" + String(firstUnexpected.prefix(120))
                }
                log("附近车辆加载失败：\(points.count) 个采样点无有效响应\(detail)")
            }
        } else {
            mapStateText = "地图：显示 \(bikes.count) / 累计 \(bikeInventory.count) 辆"
            // Android 每轮采样完成都会记一条，便于对照“显示/累计”的增长。
            log("采样完成：显示 \(bikes.count) 辆，累计 \(bikeInventory.count) 辆")
        }
        lock.refreshBatteries()
        Task { [weak self] in await self?.refreshBikeListDetails() }
        await refreshFences(at: point)
    }

    @discardableResult
    func refreshFences(at override: GeoPoint? = nil, force: Bool = false) async -> Bool {
        let point = override ?? mapCenter ?? location.gcj
        if fenceRefreshing {
            guard force else { return false }
            while fenceRefreshing && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        guard !Task.isCancelled, !meituanToken.isEmpty, let point, !fenceRefreshing else { return false }
        fenceRefreshing = true
        defer { fenceRefreshing = false }
        let queryPoint = dropPoint ?? point
        let token = meituanToken
        let loginGeneration = meituanLoginGeneration
        let bike = currentBikeId
        let order = currentOrderId

        func query(_ p: GeoPoint, type: String = "2") async -> String {
            await api.queryFences(token: token,
                                  lat: String(format: "%.7f", p.lat),
                                  lng: String(format: "%.7f", p.lng),
                                  bikeSession: bikeSession, uuid: uuid,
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
        guard !fresh.isEmpty else { return false }
        guard token == meituanToken, loginGeneration == meituanLoginGeneration else { return false }
        fences = GeoGeometry.mergeFences(old: fences, fresh: fresh, center: queryPoint)
        saveFenceCache()
        if dropAutoPlaced, let ref = dropPoint {
            // 只吸附 5 公里内的 P 点：缓存里可能只有外地的围栏，
            // 不能因为“最近的 P 点在别的城市”就把长兴岛默认红点搬走。
            if let nearest = GeoGeometry.nearestParkingCenter(ref, fences: fences),
               GeoGeometry.distanceMeters(ref, nearest) < 5000 {
                dropPoint = nearest
                saveDropPoint(nearest)
            }
            dropAutoPlaced = false
        } else if dropPoint == nil {
            dropPoint = GeoGeometry.nearestParkingCenter(point, fences: fences) ?? point
            if let dropPoint { saveDropPoint(dropPoint) }
        }
        return true
    }

    func mapCenterDidChange(_ point: GeoPoint) {
        mapCenter = point
        mapMoveTask?.cancel()
        mapMoveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshNearby(force: true, at: point)
        }
    }

    func refreshMapAtCenter() async {
        guard let mapCenter else {
            statusText = "等待地图定位"
            return
        }
        await refreshNearby(force: true, at: mapCenter)
        statusText = "已刷新当前地图区域 · \(bikes.count) 辆"
    }

    func selectBike(_ bike: BikePin, moveMap: Bool = false) {
        selectionGuardUntil = Date().addingTimeInterval(10)
        let number = bike.bikeNo.isEmpty ? bike.distId : bike.bikeNo
        let battery = bike.battery >= 0 ? "\(bike.battery)%" : "未知"
        log("点选车辆 \(number)  电量 \(battery)  distId=\(bike.distId)")
        applyBikeSelection(bike, moveMap: moveMap)
    }

    /// 准星自动选车不能覆盖用户刚刚点选或搜索的目标。
    func autoSelectBike(_ bike: BikePin) {
        guard Date() >= selectionGuardUntil else { return }
        log("准星选中车辆 \(bike.bikeNo.isEmpty ? bike.distId : bike.bikeNo)")
        applyBikeSelection(bike, moveMap: false)
    }

    private func applyBikeSelection(_ bike: BikePin, moveMap: Bool) {
        selectedBike = bike
        findTarget = bike
        if !bike.bikeNo.isEmpty {
            inputBikeNo = bike.bikeNo
            Settings.set("pinned_bike", bike.bikeNo)
        }
        if moveMap {
            focusPoint = GeoPoint(lat: bike.lat, lng: bike.lng)
            focusVersion += 1
        }
        statusText = "已选 \(bike.bikeNo.isEmpty ? bike.distId : bike.bikeNo)"
    }

    func toggleCompass() {
        if findTarget == nil {
            // 已经通过输入框或历史选中车号时，用地图上同号车辆补上找车目标，
            // 不再要求用户必须先点一次车（Android 也是按当前车号找车）。
            let number = inputBikeNo.trimmingCharacters(in: .whitespacesAndNewlines)
            if let selectedBike {
                findTarget = selectedBike
            } else if !number.isEmpty, let matched = bikes.first(where: { $0.bikeNo == number }) {
                applyBikeSelection(matched, moveMap: false)
            }
        }
        guard findTarget != nil else {
            statusText = "请先在地图或车辆列表中选择找车目标"
            return
        }
        compassEnabled.toggle()
        location.setCompassActive(compassEnabled)
    }

    func clearFindTarget() {
        findTarget = nil
        compassEnabled = false
        location.setCompassActive(false)
    }

    func focusOnUser() {
        guard let point = location.gcj else {
            statusText = "等待定位"
            return
        }
        focusPoint = GeoPoint(lat: point.lat, lng: point.lng)
        focusVersion += 1
    }

    func setDropLocked(_ locked: Bool) {
        dropLocked = locked
        Settings.set("drop_locked", locked)
        statusText = locked ? "还车点已锁定" : "还车点已解锁，可拖动红点"
    }

    func updateDropPoint(_ point: GeoPoint) {
        dropPoint = point
        dropAutoPlaced = false
        saveDropPoint(point)
        if GeoGeometry.isInNoPark(point, fences: fences) {
            mapStateText = "地图：⛔ 禁停区内，无法还车"
            statusText = "红点位于禁停区，无法还车"
        } else if GeoGeometry.isInParking(point, fences: fences) {
            let distance = GeoGeometry.nearestParkingDistance(point, fences: fences)
            mapStateText = distance >= 0
                ? String(format: "地图：✓ 停车点内 (%.0f米)", distance) : "地图：✓ 还车点合法"
            statusText = "红点已在 P 点内，锁定后可还车"
        } else {
            let distance = GeoGeometry.nearestParkingDistance(point, fences: fences)
            mapStateText = distance >= 0
                ? String(format: "地图：⚠ 距停车点 %.0f 米", distance) : "地图：⚠ 还车点不在P点"
            statusText = distance >= 0
                ? String(format: "红点不在 P 点内，最近约 %.0f 米", distance) : "红点已移动"
        }
    }

    private func saveDropPoint(_ point: GeoPoint) {
        Settings.set("drop_lat", String(point.lat))
        Settings.set("drop_lng", String(point.lng))
    }

    private func saveFenceCache() {
        Settings.set("fences_json", MeituanApi.fencesJSON(fences))
    }

    func addSearchHistory(_ query: String) {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        searchHistory.removeAll { $0 == value }
        searchHistory.insert(value, at: 0)
        if searchHistory.count > 8 { searchHistory.removeLast(searchHistory.count - 8) }
        Settings.set("bike_search_history", searchHistory.joined(separator: ","))
    }

    func removeSearchHistory(_ value: String) {
        searchHistory.removeAll { $0 == value }
        Settings.set("bike_search_history", searchHistory.joined(separator: ","))
    }

    func clearSearchHistory() {
        searchHistory.removeAll()
        Settings.set("bike_search_history", "")
    }

    // MARK: - 开锁

    /// 扫码开锁：只读校验可重试，command 只发一次，最终必须拿到服务端订单号。
    func unlock(bikeNo rawBikeNo: String) async {
        let bikeNo = rawBikeNo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await validateAccountForAction() else { return }
        guard !meituanToken.isEmpty else {
            statusText = "请先登录美团账号"
            return
        }
        let token = meituanToken
        guard !payBlocked else {
            statusText = "上笔订单尚未支付，请先在账单中完成支付"
            return
        }
        guard (6...12).contains(bikeNo.count), bikeNo.isASCIIDigits else {
            statusText = "请输入 6~12 位数字车辆编号"
            return
        }
        guard currentOrderId.isEmpty else {
            statusText = "当前有进行中的订单，请先还车"
            return
        }
        guard let point = location.gcj else {
            statusText = "等待定位"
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

        statusText = "正在校验车辆"
        var check = await api.unlockCheckScan(token: token, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid)
        if check.hasPrefix("ERR") {
            try? await Task.sleep(nanoseconds: 500_000_000)
            check = await api.unlockCheckScan(token: token, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid)
        }
        guard token == meituanToken else { return }
        captureBikeSession(check)
        let checkCode = MeituanApi.responseCode(check)
        // 与 Android 一致：车辆仍在本账号订单里（骑行/临停）时自动恢复，不把用户卡在错误提示。
        if ["505", "500", "102504"].contains(checkCode) {
            statusText = "车辆仍在你名下，正在恢复骑行状态"
            if await recoverRidingOrder(bikeNo: bikeNo, token: token, check: check) { return }
            statusText = actionError(check, fallback: "车辆仍在你的订单中", expectedToken: token)
            return
        }
        guard MeituanApi.isTokenValidResponse(check) else {
            if checkCode == "607" {
                // 607 是美团自己的欠费拦截：立刻复查账单，让入口切成支付。
                lastBillsAt = .distantPast
                Task { await self.loadBills(showBusy: false) }
            }
            statusText = self.actionError(check, fallback: "车辆校验未通过", expectedToken: token)
            return
        }

        if MeituanApi.hasUnlockBikeMismatch(check, requestedBike: bikeNo) {
            statusText = "车辆校验不一致，已停止开锁"
            return
        }
        // 计费规则通常随 check 下发（与 Android 一致），不能靠附近车辆接口的默认值。
        if MeituanApi.hasPricing(check) { pricing = MeituanApi.parsePricing(check) }

        let requestId = UUID().uuidString
        statusText = "正在下发开锁指令"
        let command = await api.unlockCommand(token: token, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid, requestId: requestId)
        guard token == meituanToken else { return }
        captureBikeSession(command)
        guard MeituanApi.isTokenValidResponse(command) else {
            statusText = self.actionError(command, fallback: "开锁指令未受理", expectedToken: token)
            return
        }

        if MeituanApi.hasPricing(command) { pricing = MeituanApi.parsePricing(command) }
        currentOrderId = MeituanApi.orderId(from: command)
        if currentOrderId.isEmpty { currentOrderId = MeituanApi.orderId(from: check) }
        currentBikeNo = bikeNo
        currentBikeId = bikeNo
        statusText = "开锁指令已受理，正在确认订单"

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
            await sendRideCommandFrame(btCommand, bikeNo: bikeNo, mac: mac, expectedToken: token)
            guard token == meituanToken else { return }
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
                startRideTimer()
                lastActionAt = Date()
                markLocalBillsPaidWhileRiding()
                statusText = "开锁成功"
                Haptics.success()
                    log("开锁订单已确认：\(bikeNo)")
                await refreshFences()
                return
            }
            if handleTokenExpiry(query, expectedToken: token) {
                statusText = "美团登录已失效，请重新登录"
                return
            }
            attempt += 1
        }

        // command 已返回订单号时先进入待确认骑行态，避免诱导用户重复下单。
        if !currentOrderId.isEmpty {
            startRideTimer()
            lastActionAt = Date()
        }
        statusText = "开锁结果待确认，请勿重复操作"
    }

    /// 开锁校验提示车辆仍在订单中时，按 Android 流程解除临停并恢复骑行态。
    private func recoverRidingOrder(bikeNo: String, token: String, check: String) async -> Bool {
        var order = MeituanApi.orderId(from: check)
        if order.isEmpty { order = currentOrderId }
        if order.isEmpty {
            let stateRaw = await api.rideState(token: token, bikeSession: bikeSession, uuid: uuid)
            guard token == meituanToken else { return false }
            captureBikeSession(stateRaw)
            guard MeituanApi.isRideStateSuccess(stateRaw) else { return false }
            let state = MeituanApi.parseRideState(stateRaw)
            guard !state.orderId.isEmpty else { return false }
            order = state.orderId
            let identity = state.resolvedBikeIdentity(
                previousOrder: currentOrderId, previousBikeId: currentBikeId, previousBikeNo: currentBikeNo)
            currentBikeId = identity.bikeId
            currentBikeNo = identity.bikeNo
            if state.startedAt > 0 {
                startRideTimer(at: Date(timeIntervalSince1970: state.startedAt / 1000))
            }
        }
        guard let point = location.gcj else { return false }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        let bike = currentBikeNo.isEmpty ? bikeNo : currentBikeNo
        let raw = await api.tempUnlock(token: token, bike: bike, lat: lat, lng: lng,
                                       orderId: order, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return false }
        let code = MeituanApi.responseCode(raw)
        guard code == "0" || code == "102200" || code == "627" else { return false }
        let btCommand = JsonScan.findField(raw, "btCommand")
        var mac = JsonScan.findField(raw, "macAddress")
        if mac.isEmpty || mac == "null" { mac = JsonScan.findField(raw, "btMacAddress") }
        if btCommand.count > 10, btCommand != "null" {
            await sendRideCommandFrame(btCommand, bikeNo: bike, mac: mac,
                                       action: "恢复骑行", expectedToken: token)
            guard token == meituanToken else { return false }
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
        statusText = code == "627" ? "车辆已在骑行中，已恢复骑行状态" : "已恢复骑行 · 计时继续"
        log("开锁校验提示车辆仍在本账号订单中，已自动解除临停")
        markLocalBillsPaidWhileRiding()
        return true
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

    private func sendRideCommandFrame(_ command: String, bikeNo: String, mac: String,
                                      action: String = "开锁", expectedToken: String) async {
        guard expectedToken == meituanToken else { return }
        guard lock.bluetoothReady else {
            statusText = "蓝牙未开启，继续远程确认\(action)"
            return
        }
        statusText = "正在连接车锁蓝牙"
        let connected = await lock.connect(bikeNo: bikeNo, timeout: 4)
        guard expectedToken == meituanToken else { return }
        guard connected else {
            statusText = "未连上车锁，继续远程确认\(action)"
            return
        }
        bleMap.putObserved(bikeNo: bikeNo, mac: mac)
        lock.clearFrames()
        let written = await lock.write(command: command)
        guard expectedToken == meituanToken else { return }
        guard written else {
            statusText = "蓝牙写入失败，继续远程确认\(action)"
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
        statusText = "蓝牙指令已写入，正在确认订单"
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
        Settings.set("meituan_token", "")
        return true
    }

    private func actionError(_ raw: String, fallback: String, expectedToken: String) -> String {
        _ = handleTokenExpiry(raw, expectedToken: expectedToken)
        if raw.hasPrefix("HTTP401") { return "美团登录已失效，请重新登录" }
        let code = MeituanApi.responseCode(raw)
        let known = [
            "103008": "车牌号无效，请核对后重新扫码",
            "663": "该车为故障车，请换一辆",
            "679": "扫码已失效，请重新扫码",
            "250": "美团登录已失效，请重新登录",
            "500": "有未结束的订单，请先处理上一辆",
            "102504": "车辆处于临停状态，请先恢复骑行",
            "505": "车仍在你名下（骑行/临停中）",
            "627": "车辆骑行中，无需开锁"
        ]
        if let message = known[code] { return message }
        let serverMessage = JsonScan.findField(raw, "message").nilIfEmpty
            ?? JsonScan.findField(raw, "msg").nilIfEmpty
        if let message = serverMessage, message != "OK", message != "null" {
            return code.isEmpty ? message : "\(message)（code=\(code)）"
        }
        if raw.hasPrefix("ERR") { return "网络请求失败，请稍后重试" }
        return code.isEmpty ? fallback : "\(fallback)（code=\(code)）"
    }

    // MARK: - 临停、响铃与编号找车

    func tempLock() async {
        guard await validateAccountForAction() else { return }
        guard !meituanToken.isEmpty, !currentOrderId.isEmpty, !actionBikeId.isEmpty else {
            statusText = "当前没有可临时锁车的订单"
            return
        }
        let token = meituanToken
        guard let point = location.gcj else {
            statusText = "等待定位"
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        statusText = "正在临时锁车"
        let raw = await api.tempLock(token: token, bike: actionBikeId, lat: lat, lng: lng,
                                     orderId: currentOrderId, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        let code = MeituanApi.responseCode(raw)
        if code == "0" || code == "607" {
            let btCommand = JsonScan.findField(raw, "btCommand")
            var mac = JsonScan.findField(raw, "macAddress")
            if mac.isEmpty { mac = JsonScan.findField(raw, "btMacAddress") }
            if btCommand.count > 10, btCommand != "null" {
                await sendRideCommandFrame(btCommand, bikeNo: actionBikeId, mac: mac,
                                           action: "临时锁车", expectedToken: token)
                guard token == meituanToken else { return }
            }
            tempLocked = true
            Settings.set("temp_lock_oid", currentOrderId)
            if !mac.isEmpty && mac != "null" { bleMap.put(bikeNo: actionBikeId, mac: mac) }
            lastActionAt = Date()
            statusText = "临时锁车已受理 · 订单与计时保持"
            Haptics.success()
            log("临时锁车指令已受理")
        } else {
            statusText = self.actionError(raw, fallback: "临时锁车失败", expectedToken: token)
        }
    }

    func tempUnlock() async {
        guard await validateAccountForAction() else { return }
        guard !meituanToken.isEmpty, !currentOrderId.isEmpty, !actionBikeId.isEmpty else {
            statusText = "当前没有可继续骑行的订单"
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            return
        }
        let token = meituanToken
        guard let point = location.gcj else {
            statusText = "等待定位"
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        statusText = "正在开锁继续骑行"
        let raw = await api.tempUnlock(token: token, bike: actionBikeId, lat: lat, lng: lng,
                                       orderId: currentOrderId, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        let code = MeituanApi.responseCode(raw)
        if code == "0" || code == "102200" || code == "627" {
            let btCommand = JsonScan.findField(raw, "btCommand")
            var mac = JsonScan.findField(raw, "macAddress")
            if mac.isEmpty { mac = JsonScan.findField(raw, "btMacAddress") }
            if btCommand.count > 10, btCommand != "null" {
                await sendRideCommandFrame(btCommand, bikeNo: actionBikeId, mac: mac,
                                           action: "继续骑行", expectedToken: token)
                guard token == meituanToken else { return }
            }
            if !mac.isEmpty, mac != "null" { bleMap.put(bikeNo: actionBikeId, mac: mac) }
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            lastActionAt = Date()
            statusText = code == "627" ? "车辆已在骑行中" : "继续骑行指令已受理 · 等待车锁响应"
            Haptics.success()
            log(code == "627" ? "车辆已在骑行中，临停状态复位" : "继续骑行指令已受理")
        } else {
            statusText = self.actionError(raw, fallback: "继续骑行失败", expectedToken: token)
        }
    }

    /// 响铃只发送只读车辆选择对应的找车指令，不依赖当前有骑行订单。
    func ring(bike: BikePin? = nil) async {
        guard !meituanToken.isEmpty else {
            statusText = "请先登录美团账号"
            return
        }
        let token = meituanToken
        guard let point = location.gcj else {
            statusText = "等待定位"
            return
        }
        let chosen = bike ?? selectedBike
        var number = inputBikeNo.trimmingCharacters(in: .whitespacesAndNewlines)
        // 指定了车辆就以它为准，避免响铃打到输入框里的另一辆车上。
        if let chosen, !chosen.bikeNo.isEmpty { number = chosen.bikeNo }
        if number.isEmpty { number = currentBikeNo }
        var target = number
        if let chosen, chosen.bikeNo == number,
           chosen.distId.count == 11, chosen.distId.hasPrefix("8") {
            target = chosen.distId
        }
        guard (target.count == 10 || target.count == 11), target.isASCIIDigits else {
            statusText = "请先选择车辆或输入有效车号"
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        statusText = "正在发送响铃指令"
        let raw = await api.findBike(token: token, bike: target,
                                     lat: String(format: "%.7f", point.lat),
                                     lng: String(format: "%.7f", point.lng),
                                     bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        if MeituanApi.responseCode(raw) == "0" {
            statusText = "响铃指令已发送，请留意车辆声音"
            Haptics.success()
            log("响铃指令已受理：\(number)")
        } else {
            statusText = self.actionError(raw, fallback: "响铃失败", expectedToken: token)
        }
    }

    /// 完整十位编号直查服务端位置，只新增目标车，不清空现有地图车辆。
    @discardableResult
    func locateBike(number rawNumber: String) async -> BikePin? {
        let number = rawNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard number.count == 10, number.isASCIIDigits else {
            statusText = "请输入 10 位数字车辆编号"
            return nil
        }
        guard !meituanToken.isEmpty else {
            statusText = "请先登录美团账号"
            return nil
        }
        let token = meituanToken
        guard !busy else { return nil }
        busy = true
        defer { busy = false }
        statusText = "正在查询车辆位置"
        // 与 Android 一致使用已开通区域的参考点，编号直查不受本机距离限制。
        let raw = await api.bikeLocationByNumber(token: token, bikeNo: number,
                                                 lat: "39.50728053412758", lng: "121.32520526647568")
        guard token == meituanToken else { return nil }
        let code = MeituanApi.responseCode(raw)
        guard code == "0" else {
            if raw.hasPrefix("ERR") {
                statusText = "网络连接失败，请稍后重试"
            } else if MeituanApi.isTokenExpiredResponse(raw) {
                _ = handleTokenExpiry(raw, expectedToken: token)
                statusText = "美团登录已失效，请重新登录"
            } else if code == "601" {
                statusText = "当前区域未开通，无法查询该车"
            } else {
                statusText = self.actionError(raw, fallback: "未找到该车辆", expectedToken: token)
            }
            return nil
        }
        let pins = MeituanApi.parseBikePins(raw, grid: 0)
        var target = pins.first(where: { $0.bikeNo == number || DistIdDecoder.decode($0.distId) == number })
        if target == nil, pins.count == 1 { target = pins[0] }
        guard var target else {
            statusText = "服务端未返回编号 \(number) 的位置"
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
        if let point = location.gcj {
            let me = GeoPoint(lat: point.lat, lng: point.lng)
            let bikePoint = GeoPoint(lat: target.lat, lng: target.lng)
            let distance = GeoGeometry.distanceMeters(me, bikePoint)
            statusText = String(format: "已定位车辆 %@ · 距当前位置 %.0f 米", number, distance)
        } else {
            statusText = "已定位车辆 \(number)"
        }
        log("编号直查成功：\(number)")
        return target
    }

    /// 补齐附近列表里缺失的电量和续航；详情接口内部串行节流。
    /// 与 Android loadRange 一致：列表行出现时补一次详情，拿续航/电量。
    /// 每辆车每个 distId 只请求一次，接口内部已有 0.25s 串行节流。
    func loadRange(for bike: BikePin) async {
        guard bike.remainMileage < 0, !bike.distId.isEmpty else { return }
        guard !rangeRequested.contains(bike.distId) else { return }
        rangeRequested.insert(bike.distId)
        let reference = mapCenter ?? location.gcj ?? dropPoint
        let distance: String
        if !bike.serverDistance.isEmpty {
            distance = bike.serverDistance
        } else if let reference {
            distance = String(format: "%.0f", GeoGeometry.distanceMeters(
                reference, GeoPoint(lat: bike.lat, lng: bike.lng)))
        } else {
            distance = "0"
        }
        let detail = await api.bikeDetail(
            distId: bike.distId,
            lat: String(format: "%.6f", bike.lat),
            lng: String(format: "%.6f", bike.lng),
            distance: distance)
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

    func refreshBikeListDetails() async {
        guard !bikeDetailRunning, let point = mapCenter ?? location.gcj else { return }
        let targets = bikes.filter {
            !$0.distId.isEmpty && ($0.battery < 0 || $0.remainMileage < 0)
        }.sorted {
            GeoGeometry.distanceMeters(point, GeoPoint(lat: $0.lat, lng: $0.lng))
                < GeoGeometry.distanceMeters(point, GeoPoint(lat: $1.lat, lng: $1.lng))
        }.prefix(50)
        guard !targets.isEmpty else { return }
        bikeDetailRunning = true
        defer { bikeDetailRunning = false }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        for target in targets {
            let distance = String(format: "%.0f", GeoGeometry.distanceMeters(
                point, GeoPoint(lat: target.lat, lng: target.lng)))
            let detail = await api.bikeDetail(distId: target.distId, lat: lat, lng: lng, distance: distance)
            if !target.bikeNo.isEmpty, detail.battery >= 0 {
                bleBatteries[target.bikeNo] = detail.battery
            }
            if var cached = bikeInventory[target.distId] {
                if detail.battery >= 0 { cached.battery = detail.battery }
                if detail.remainMileage >= 0 { cached.remainMileage = detail.remainMileage }
                bikeInventory[target.distId] = cached
            }
            guard let index = bikes.firstIndex(where: {
                $0.distId == target.distId && $0.bikeNo == target.bikeNo
            }) else { continue }
            if detail.battery >= 0 { bikes[index].battery = detail.battery }
            if detail.remainMileage >= 0 { bikes[index].remainMileage = detail.remainMileage }
        }
        lock.refreshBatteries()
    }

    /// 蓝牙面板独立拉取附近车辆，并按广播车号补齐详情电量。
    func refreshBleDetails() async {
        guard !bleDetailRunning, let point = location.gcj ?? mapCenter else { return }
        bleDetailRunning = true
        defer { bleDetailRunning = false }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        let raw = await api.nearbyBikesRaw(token: meituanToken, lat: lat, lng: lng)
        let pins = MeituanApi.parseBikePins(raw, grid: 0)
        for pin in pins where !pin.bikeNo.isEmpty {
            if pin.battery >= 0 { bleBatteries[pin.bikeNo] = pin.battery }
            if let index = bikes.firstIndex(where: { $0.bikeNo == pin.bikeNo }) {
                if pin.battery >= 0 { bikes[index].battery = pin.battery }
                if pin.remainMileage >= 0 { bikes[index].remainMileage = pin.remainMileage }
                if !pin.mac.isEmpty { bikes[index].mac = pin.mac }
            }
        }

        for device in lock.devices.prefix(12) where bleBatteries[device.bikeNo] == nil {
            var level = -1
            if let pin = pins.first(where: { $0.bikeNo == device.bikeNo }), !pin.distId.isEmpty {
                let distance = String(format: "%.0f", GeoGeometry.distanceMeters(
                    point, GeoPoint(lat: pin.lat, lng: pin.lng)))
                let detail = await api.bikeDetail(distId: pin.distId, lat: lat, lng: lng, distance: distance)
                level = detail.battery
            } else if !meituanToken.isEmpty {
                level = await api.bikeBattery(token: meituanToken, bikeNo: device.bikeNo, lat: lat, lng: lng)
            }
            if level >= 0 { bleBatteries[device.bikeNo] = level }
        }
        lock.refreshBatteries()
    }

    // MARK: - 还车

    func returnBike() async {
        guard await validateAccountForAction() else { return }
        guard !meituanToken.isEmpty, !actionBikeId.isEmpty, !currentOrderId.isEmpty else {
            statusText = "当前没有进行中的订单"
            return
        }
        let token = meituanToken
        guard dropLocked else {
            statusText = "红点未锁定，请拖到 P 点后先在设置中锁定"
            return
        }
        let current = location.gcj
        guard let point = dropPoint ?? current else {
            statusText = "等待定位"
            return
        }
        if GeoGeometry.isInNoPark(point, fences: fences) {
            statusText = "还车点位于禁停区，请先骑出禁停区"
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        var lat = String(format: "%.7f", point.lat)
        var lng = String(format: "%.7f", point.lng)

        statusText = "正在核对服务端订单"
        let pre = await api.rideState(token: token, bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken else { return }
        captureBikeSession(pre)
        if handleTokenExpiry(pre, expectedToken: token) {
            statusText = "美团登录已失效，请重新登录"
            return
        }
        guard MeituanApi.isRideStateSuccess(pre) else {
            statusText = "订单状态查询失败，请稍后重试还车"
            return
        }
        let serverOrder = MeituanApi.orderId(from: pre)
        guard !serverOrder.isEmpty else {
            await recordSettlement(pre, orderId: currentOrderId, bikeNo: actionBikeId, expectedToken: token)
            guard token == meituanToken else { return }
            currentOrderId = ""
            currentBikeId = ""
            currentBikeNo = ""
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            lastRideSnapshot = ""
            stopRideTimer()
            lastActionAt = Date()
            statusText = "服务端确认订单已结束"
            await loadBills(showBusy: false)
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
            statusText = "服务端订单缺少车辆信息，请同步订单后重试"
            log("还车已停止：订单 \(order) 没有可用车辆标识")
            return
        }

        statusText = "正在校验还车点"
        await refreshFences(at: point, force: true)
        guard token == meituanToken else { return }
        if GeoGeometry.isInNoPark(point, fences: fences) {
            statusText = "最新围栏显示该点位于禁停区，还车已停止"
            return
        }
        let previousLat = Double(Settings.string("lock_ok_lat"))
        let previousLng = Double(Settings.string("lock_ok_lng"))
        let previous = previousLat != nil && previousLng != nil
            ? GeoPoint(lat: previousLat!, lng: previousLng!) : nil
        let probes = GeoGeometry.parkingProbePoints(from: point, fences: fences,
                                                    lastSuccessful: previous)
        let api = self.api
        let bikeSessionId = bikeSession
        let uuidHeader = uuid
        var check = ""
        var accepted = false
        for start in stride(from: 0, to: probes.count, by: 4) {
            let end = min(start + 4, probes.count)
            let responses = await withTaskGroup(of: (Int, String).self,
                                                returning: [(Int, String)].self) { group in
                for index in start..<end {
                    group.addTask {
                        let candidate = probes[index]
                        let response = await api.lockCheck(token: token, bike: bike,
                                                           lat: String(format: "%.7f", candidate.lat),
                                                           lng: String(format: "%.7f", candidate.lng),
                                                           orderId: order, bikeSession: bikeSessionId, uuid: uuidHeader)
                        return (index, response)
                    }
                }
                var values: [(Int, String)] = []
                for await value in group { values.append(value) }
                return values
            }
            guard token == meituanToken else { return }
            for (index, response) in responses.sorted(by: { $0.0 < $1.0 }) {
                if index == 0 { check = response }
                if !accepted, MeituanApi.isLockCheckAccepted(response) {
                    accepted = true
                    check = response
                    lat = String(format: "%.7f", probes[index].lat)
                    lng = String(format: "%.7f", probes[index].lng)
                    log("采用服务端认可的还车候选点[\(index)]")
                }
            }
            if accepted { break }
        }
        let mplId = accepted ? JsonScan.findField(check, "mplId") : ""
        let warnCodes = accepted ? JsonScan.findField(check, "warnCodes") : ""
        var btLinkStatus = "0"
        var btMac = ""
        if !accepted {
            log("远程停车点未获认可，尝试车锁蓝牙链路")
            let prepared = await sendPreparedLockFrames(bike: bike, bleBike: bleBike, order: order,
                                                        lat: lat, lng: lng,
                                                        expectedToken: token)
            guard token == meituanToken else { return }
            if prepared.used { btLinkStatus = "1"; btMac = prepared.mac }
        }

        var command = ""
        var commandAccepted = false
        if btLinkStatus != "1" {
            statusText = "正在下发还车指令"
            command = await api.lockCommand(token: token, bike: bike, lat: lat, lng: lng,
                                            orderId: order, warnCodes: warnCodes,
                                            bikeSession: bikeSession, uuid: uuid,
                                            btLinkStatus: btLinkStatus, mac: btMac, mplId: mplId)
            guard token == meituanToken else { return }
            commandAccepted = MeituanApi.isLockCommandAccepted(command)
            if !commandAccepted, accepted {
                let prepared = await sendPreparedLockFrames(bike: bike, bleBike: bleBike, order: order,
                                                            lat: lat, lng: lng,
                                                            expectedToken: token)
                guard token == meituanToken else { return }
                if prepared.used { btLinkStatus = "1"; btMac = prepared.mac }
            }
            if !commandAccepted, btLinkStatus != "1" {
                statusText = self.actionError(command, fallback: "还车被服务端拒绝", expectedToken: token)
                log("还车指令未被受理")
                return
            }
        }

        if commandAccepted {
            let bt = JsonScan.findField(command, "btCommand")
            var mac = JsonScan.findField(command, "macAddress")
            if mac.isEmpty || mac == "null" { mac = JsonScan.findField(command, "btMacAddress") }
            if bt.count > 10 && bt != "null" {
                let written = await sendLockFrame(bt, bike: bike, bleBike: bleBike, order: order,
                                                  mac: mac, expectedToken: token)
                guard token == meituanToken else { return }
                if written {
                    btLinkStatus = "1"
                    btMac = mac == "null" ? "" : mac
                }
            }
        }

        let interval = min(5, max(1, Int(JsonScan.findField(command, "interval")) ?? 2))
        let timeout = min(90, max(15, Int(JsonScan.findField(command, "timeout")) ?? 30))
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        var attempt = 0
        while Date() < deadline {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            }
            let query = await api.lockQuery(token: token, bike: bike, lat: lat, lng: lng,
                                            orderId: order, bikeSession: bikeSession, uuid: uuid,
                                            btLinkStatus: btLinkStatus, mac: btMac)
            guard token == meituanToken else { return }
            if handleTokenExpiry(query, expectedToken: token) {
                statusText = "美团登录已失效，请重新登录"
                return
            }
            if MeituanApi.isPhysicalLockConfirmed(query) {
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
            statusText = "关锁指令已受理，正在等待车锁确认"
            attempt += 1
        }
        statusText = "关锁结果待确认，请勿重复提交；App 会继续同步订单"
        log("还车等待确认超时，保留当前订单")
        lastActionAt = Date()
    }

    /// 官方蓝牙还车：先连接，再以 1002 获取 mplId，并带 mplId 再取关锁帧。
    @discardableResult
    private func sendPreparedLockFrames(bike: String, bleBike: String, order: String,
                                        lat: String, lng: String,
                                        expectedToken: String) async -> (used: Bool, mac: String) {
        guard expectedToken == meituanToken, lock.bluetoothReady else { return (false, "") }
        if lock.connectedBikeNo != bleBike {
            guard await lock.connect(bikeNo: bleBike, timeout: 4) else { return (false, "") }
            guard expectedToken == meituanToken else { return (false, "") }
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        let storedMac = bleMap.macOfBike(bleBike)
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
                return (written, written ? mac : "")
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return (false, "")
    }

    @discardableResult
    private func sendLockFrame(_ command: String, bike: String, bleBike: String, order: String,
                               mac: String, expectedToken: String) async -> Bool {
        guard expectedToken == meituanToken, lock.bluetoothReady else { return false }
        if lock.connectedBikeNo != bleBike {
            guard await lock.connect(bikeNo: bleBike, timeout: 4) else {
                log("未连上车锁，继续使用远程还车")
                return false
            }
            guard expectedToken == meituanToken else { return false }
        }
        if !mac.isEmpty && mac != "null" { bleMap.put(bikeNo: bleBike, mac: mac) }
        lock.clearFrames()
        let written = await lock.write(command: command)
        guard expectedToken == meituanToken else { return false }
        guard written else {
            _ = await api.btUpload(token: expectedToken, bikeId: bike, orderId: order,
                                   type: "2", success: false, responseInfo: "write_failed",
                                   btData: command, bikeSession: bikeSession, uuid: uuid)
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
        }
        return expectedToken == meituanToken
    }

    private func completeReturn(order: String, bike: String, lat: String, lng: String,
                                expectedToken: String) async {
        await recordSettlement(lastRideSnapshot, orderId: order, bikeNo: bike, expectedToken: expectedToken)
        guard expectedToken == meituanToken else { return }
        Settings.set("lock_ok_lat", lat)
        Settings.set("lock_ok_lng", lng)
        currentOrderId = ""
        currentBikeId = ""
        currentBikeNo = ""
        tempLocked = false
        Settings.set("temp_lock_oid", "")
        lastRideSnapshot = ""
        stopRideTimer()
        lastActionAt = Date()
        statusText = "还车成功"
        Haptics.success()
        log("物理关锁或服务端订单结束已确认")
        await refreshNearby(force: true)
        await loadBills(showBusy: false)
    }

    // MARK: - 骑行计时

    /// 计时按服务端订单开始时间对齐，外部开锁时也能显示真实骑行时长。
    func startRideTimer(at start: Date = Date()) {
        rideTimer?.invalidate()
        rideStartedAt = start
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
    }

    var estimatedFee: Double {
        MeituanApi.estimateFee(pricing, seconds: Double(ridingSeconds))
    }

    // MARK: - 账单与支付

    func loadBills(showBusy: Bool = true) async {
        guard !meituanToken.isEmpty, !billsLoading else { return }
        if !showBusy && Date().timeIntervalSince(lastBillsAt) < 5 { return }
        billsLoading = true
        billsRefreshing = true
        lastBillsAt = Date()
        defer {
            billsLoading = false
            billsRefreshing = false
        }
        let token = meituanToken
        let contentVersion = billsContentVersion
        let raw = await api.ridingHistory(token: token, pageNo: 1, pageSize: 50)
        guard token == meituanToken else { return }
        if handleTokenExpiry(raw, expectedToken: token) {
            if showBusy { statusText = "美团登录已失效，请重新登录" }
            return
        }
        guard MeituanApi.isBillListSuccess(raw) else {
            if showBusy { statusText = "账单同步失败，请检查网络或登录态" }
            return
        }
        guard var parsed = MeituanApi.parseBillsIfAvailable(raw) else {
            if showBusy { statusText = "账单响应结构无法识别，已保留原账单" }
            log("账单响应无可识别订单列表，保留现有账单")
            return
        }
        guard contentVersion == billsContentVersion else {
            log("账单请求期间产生了新结算，丢弃旧列表快照")
            return
        }
        for index in parsed.indices {
            if let old = bills.first(where: { $0.orderId == parsed[index].orderId }),
               parsed[index].payUrl.isEmpty {
                parsed[index].payUrl = old.payUrl
            }
        }
        bills = parsed
        saveBills()
        refreshUnpaid()
        log("查账单：解析 \(parsed.count) 笔，未支付 \(parsed.filter { !$0.paid }.count) 笔")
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
        unpaidOrderId = bills.first(where: { !$0.paid && $0.settling && $0.due > 0.005 })?.orderId ?? ""
    }

    /// 服务端没直接给结算字段时，用官方结束页补拉；仍无金额就不编造本地账单。
    private func recordSettlement(_ raw: String?, orderId: String, bikeNo: String,
                                  expectedToken: String? = nil) async {
        guard !orderId.isEmpty else { return }
        if let expectedToken, expectedToken != meituanToken { return }
        let token = expectedToken ?? meituanToken
        let startMs = (rideStartedAt?.timeIntervalSince1970 ?? 0) * 1000
        let endMs = Date().timeIntervalSince1970 * 1000
        var bill = MeituanApi.parseSettlement(raw, orderId: orderId, bikeNo: bikeNo,
                                              startMs: startMs, endMs: endMs)
        if bill == nil {
            let endRaw = await api.endPage(token: token, orderId: orderId, bike: bikeNo,
                                           bikeSession: bikeSession, uuid: uuid)
            bill = MeituanApi.parseSettlement(endRaw, orderId: orderId, bikeNo: bikeNo,
                                              startMs: startMs, endMs: endMs)
        }
        guard var bill else {
            log("结算响应无应付金额，不写入估算账单")
            return
        }
        if let expectedToken, expectedToken != meituanToken { return }
        if bill.payUrl.isEmpty {
            bill.payUrl = bills.first(where: { $0.orderId == orderId })?.payUrl ?? ""
        }
        lastSettlement = bill
        upsertBill(bill)
        log("已记录服务端结算：\(bill.orderId)")
    }

    private func refreshSettlePage() async {
        guard !unpaidOrderId.isEmpty, Date().timeIntervalSince(lastSettleAt) >= 8 else { return }
        let point = dropPoint ?? location.gcj
        guard let point else { return }
        lastSettleAt = Date()
        let orderId = unpaidOrderId
        let token = meituanToken
        let contentVersion = billsContentVersion
        let raw = await api.settlePage(token: token, orderId: orderId,
                                       lat: String(format: "%.7f", point.lat),
                                       lng: String(format: "%.7f", point.lng),
                                       bikeSession: bikeSession, uuid: uuid)
        guard token == meituanToken, orderId == unpaidOrderId,
              contentVersion == billsContentVersion else { return }
        if handleTokenExpiry(raw, expectedToken: token) { return }
        guard !raw.hasPrefix("ERR") else { return }
        bills = MeituanApi.applySettlePage(raw, orderId: orderId, to: bills)
        saveBills()
        refreshUnpaid()
    }

    func openPayment(for bill: Bill? = nil) {
        let orderId = bill?.orderId ?? unpaidOrderId
        let saved = bill ?? bills.first(where: { $0.orderId == orderId })
        var candidates: [URL] = []
        if let text = saved?.payUrl, let url = URL(string: text),
           ["https", "http", "imeituan", "meituan", "alipays", "weixin"].contains(url.scheme?.lowercased() ?? "") {
            candidates.append(url)
        }
        let encoded = orderId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let route = encoded.isEmpty ? "imeituan://www.meituan.com/bike/order_page"
            : "imeituan://www.meituan.com/bike/order_page?orderId=\(encoded)"
        if let url = URL(string: route) { candidates.append(url) }
        openPaymentCandidates(candidates, index: 0)
    }

    private func openPaymentCandidates(_ candidates: [URL], index: Int) {
        guard index < candidates.count else {
            meituanInstallPrompt = true
            statusText = "未能打开美团，请确认已安装美团 App"
            return
        }
        UIApplication.shared.open(candidates[index], options: [:]) { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                if success {
                    self.statusText = "已打开美团支付入口"
                } else {
                    self.openPaymentCandidates(candidates, index: index + 1)
                }
            }
        }
    }

    func openMeituanInstall() {
        guard let url = URL(string: "https://i.meituan.com/") else { return }
        UIApplication.shared.open(url)
    }

    // MARK: - 蓝牙车辆数据与日志

    func refreshBleVehicles() async {
        guard account.hasLocalAccount else {
            statusText = "请先登录骑行侠账号"
            return
        }
        statusText = "正在从云端更新蓝牙车辆数据"
        if !account.hasValidSession {
            let result = await account.validate()
            guard result.ok else {
                statusText = AccountSession.message(for: result.error)
                return
            }
        }
        guard let lines = await account.fetchBleVehicles() else {
            statusText = "蓝牙车辆数据更新失败，请检查网络后重试"
            return
        }
        let added = bleMap.mergeCloud(lines)
        statusText = lines.isEmpty ? "云端暂无蓝牙车辆数据" : "云端共 \(lines.count) 条，本次新增 \(added) 条"
        log("蓝牙车辆数据更新：云端 \(lines.count) 条，新增 \(added) 条")
    }

    func uploadBleSeen(manual: Bool = true) async {
        guard manual || bleUploadEnabled else { return }
        guard account.hasLocalAccount else {
            if manual { statusText = "请先登录后再上传" }
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        let today = formatter.string(from: Date())
        if !manual && Settings.string("ble_seen_day") == today { return }
        guard !bleUploadRunning else {
            if manual { statusText = "正在上传，请稍候" }
            return
        }
        let pairs = bleMap.seenPairs()
        if pairs.isEmpty {
            if manual { statusText = "本机暂无蓝牙扫描记录" }
            return
        }
        bleUploadRunning = true
        defer { bleUploadRunning = false }
        if !account.hasValidSession {
            let result = await account.validate()
            guard result.ok else {
                if manual { statusText = AccountSession.message(for: result.error) }
                return
            }
        }
        for start in stride(from: 0, to: pairs.count, by: 100) {
            let part = Array(pairs[start..<min(start + 100, pairs.count)])
            guard await account.uploadBleSeen(part) else {
                if manual { statusText = "上传失败，请稍后重试" }
                return
            }
        }
        Settings.set("ble_seen_day", today)
        statusText = "蓝牙记录已上传 \(pairs.count) 条"
        log("蓝牙车辆数据上传完成：\(pairs.count) 条")
    }

    // MARK: - 美团登录

    func applyMeituanCookie(_ cookie: String) {
        let plausible = MeituanApi.probeCandidates(cookie: cookie)
        guard !plausible.isEmpty else {
            statusText = "未从登录页获取到有效 Cookie"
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
        statusText = "正在验证美团登录态"
        log("已获取 \(plausible.count) 个候选 Token，开始验证")
        Task {
            for (index, token) in plausible.enumerated() {
                let response = await api.probeToken(token: token, bikeSession: bikeSession)
                guard generation == meituanLoginGeneration else { return }
                if MeituanApi.isTokenAccepted(response) {
                    // 网页内直接换账号时，不能让旧账号订单和账单进入新账号的恢复流程。
                    if meituanToken != token { clearMeituanLogin() }
                    meituanToken = token
                    Settings.set("meituan_token", token)
                    statusText = "美团账号已登录"
                    log("美团登录成功（候选 \(index + 1) 通过校验）")
                    await refreshNearby(force: true)
                    await syncRideState()
                    await loadBills(showBusy: false)
                    return
                }
                log("候选 \(index + 1) 校验未通过：\(String(response.prefix(80)))")
            }
            guard generation == meituanLoginGeneration else { return }
            statusText = "登录态验证失败，请在美团登录页完成登录后重试"
        }
    }

    func clearMeituanLogin() {
        meituanLoginGeneration += 1
        meituanToken = ""
        Settings.set("meituan_token", "")
        bikes = []
        bikeInventory.removeAll()
        bleBatteries.removeAll()
        bills = []
        saveBills()
        unpaidOrderId = ""
        currentOrderId = ""
        currentBikeId = ""
        currentBikeNo = ""
        tempLocked = false
        selectedBike = nil
        findTarget = nil
        compassEnabled = false
        location.setCompassActive(false)
        lastSettlement = nil
        lastRideSnapshot = ""
        lastActionAt = .distantPast
        lastBillsAt = .distantPast
        lastSettleAt = .distantPast
        lastNearbyAt = .distantPast
        meituanInstallPrompt = false
        Settings.set("temp_lock_oid", "")
        stopRideTimer()
        statusText = "美团登录已清除"
    }
}
