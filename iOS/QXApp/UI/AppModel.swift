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
    @Published var uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    @Published var bikes: [BikePin] = []
    @Published var fences: [Fence] = []
    @Published var statusText = ""
    @Published var busy = false
    @Published var ridingSeconds: Int = 0
    @Published var currentOrderId = ""
    @Published var currentBikeNo = ""
    @Published var currentBikeId = ""
    @Published var pricing = Pricing()
    @Published var bills: [Bill] = []
    @Published private(set) var billsRefreshing = false
    @Published var lastSettlement: Bill?
    @Published var inputBikeNo = ""
    @Published var tempLocked = false
    @Published var unpaidOrderId = ""
    @Published var selectedBike: BikePin?
    @Published var findTarget: BikePin?
    @Published var compassEnabled = false
    @Published var mapCenter: GeoPoint?
    @Published var dropPoint: GeoPoint?
    @Published var dropLocked = true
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
    private var rideTimer: Timer?
    private var rideStartedAt: Date?
    private var lastNearbyAt = Date.distantPast
    private var lastActionAt = Date.distantPast
    private var lastBillsAt = Date.distantPast
    private var lastSettleAt = Date.distantPast
    private var billsLoading = false
    private var rideStateSyncing = false
    private var bleUploadRunning = false
    private var lastRideSnapshot = ""
    private var cancellables: Set<AnyCancellable> = []

    var hasActiveOrder: Bool { !currentOrderId.isEmpty }
    var payBlocked: Bool { !hasActiveOrder && !unpaidOrderId.isEmpty }
    var unpaidBills: [Bill] { bills.filter { !$0.paid && $0.due > 0.005 } }
    var unpaidTotal: Double { unpaidBills.reduce(0) { $0 + $1.due } }
    var findTargetDistance: Double? {
        guard let findTarget, let coordinate = location.gcj else { return nil }
        return GeoGeometry.distanceMeters(
            GeoPoint(lat: coordinate.lat, lng: coordinate.lng),
            GeoPoint(lat: findTarget.lat, lng: findTarget.lng))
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
        }
        lock.onObserved = { [weak self] bikeNo in
            self?.bleMap.putObserved(bikeNo: bikeNo, mac: "")
        }
        lock.batteryProvider = { [weak self] bikeNo in
            self?.bikes.first(where: { $0.bikeNo == bikeNo })?.battery ?? -1
        }
        location.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        lock.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - 启动

    func bootstrap() {
        location.start()
        Task {
            await api.warmUp()
            if account.autoLogin, account.hasStoredSession {
                if account.offlineValid {
                    statusText = "离线校验通过，正在在线复核"
                }
                let result = await account.validate()
                if !result.ok, result.error != "NETWORK" {
                    statusText = AccountSession.message(for: result.error)
                }
            }
            if !meituanToken.isEmpty {
                let state = await api.verifyToken(meituanToken)
                if state == "EXPIRED" {
                    meituanToken = ""
                    Settings.set("meituan_token", "")
                    statusText = "美团登录已失效，请重新登录"
                }
            }
            await refreshNearby(force: true)
            await syncRideState()
            await loadBills(showBusy: false)
            await uploadBleSeen(manual: false)
            startRefreshLoop()
        }
    }

    /// 切到前台时恢复定位、订单与当天蓝牙数据同步。
    func resume() {
        location.start()
        Task {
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

    func clearLogs() { logs.removeAll() }

    // MARK: - 附近车辆

    func startRefreshLoop() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                await self?.refreshNearby(force: false)
                await self?.syncRideState()
            }
        }
    }

    /// 与服务端订单对齐：App 重启、进程被回收、或在美团 App 里开锁/还车后，靠这一步恢复状态。
    /// 只有业务成功的响应才会改动本地状态，网络抖动不能把进行中的骑行清掉。
    func syncRideState() async {
        guard !meituanToken.isEmpty, !busy, !rideStateSyncing else { return }
        if Date().timeIntervalSince(lastActionAt) < 5 { return }
        rideStateSyncing = true
        defer { rideStateSyncing = false }
        let raw = await api.rideState(token: meituanToken, bikeSession: bikeSession, uuid: uuid)
        guard MeituanApi.isRideStateSuccess(raw) else { return }
        let state = MeituanApi.parseRideState(raw)
        guard !state.orderId.isEmpty else {
            guard !currentOrderId.isEmpty else { return }
            let endedOrder = currentOrderId
            let endedBike = currentBikeId
            await recordSettlement(raw, orderId: endedOrder, bikeNo: endedBike)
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
        currentOrderId = state.orderId
        if !state.bikeId.isEmpty { currentBikeId = state.bikeId }
        if !state.bikeNo.isEmpty {
            currentBikeNo = state.bikeNo
        } else if currentBikeNo.isEmpty {
            currentBikeNo = currentBikeId
        }
        if rideTimer == nil || previousOrder != state.orderId {
            let start = state.startedAt > 0
                ? Date(timeIntervalSince1970: state.startedAt / 1000) : Date()
            startRideTimer(at: start)
        }
        if previousOrder != state.orderId {
            if !tempLocked { Settings.set("temp_lock_oid", "") }
            markAllPaid()
            log("已恢复服务端订单，车辆 \(currentBikeNo)")
        }
        if previousOrder != state.orderId || previousTemp != tempLocked {
            statusText = tempLocked ? "临时锁车中 · 计时继续" : "骑行中"
        }
    }

    func refreshNearby(force: Bool, at override: GeoPoint? = nil) async {
        let point = override ?? location.gcj
        guard !meituanToken.isEmpty, let point else { return }
        if !force, Date().timeIntervalSince(lastNearbyAt) < 10 { return }
        lastNearbyAt = Date()
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        let raw = await api.nearbyBikesJson(token: meituanToken, lat: lat, lng: lng,
                                            bikeSession: bikeSession, uuid: uuid)
        guard !raw.hasPrefix("ERR"), !raw.hasPrefix("HTTP401") else {
            statusText = "附近车辆加载失败，请检查网络或登录态"
            log("附近车辆加载失败")
            return
        }
        let pins = MeituanApi.parseBikePins(raw, grid: 0)
        if !pins.isEmpty || bikes.isEmpty { bikes = pins }
        for pin in pins where !pin.mac.isEmpty && !pin.bikeNo.isEmpty {
            bleMap.put(bikeNo: pin.bikeNo, mac: pin.mac)
        }
        if !pins.isEmpty { pricing = MeituanApi.parsePricing(raw) }
        lock.refreshBatteries()
        await refreshFences(at: point)
    }

    func refreshFences(at override: GeoPoint? = nil) async {
        let point = override ?? location.gcj
        guard !meituanToken.isEmpty, let point else { return }
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)
        let raw = await api.queryFences(token: meituanToken, lat: lat, lng: lng,
                                        bikeSession: bikeSession, uuid: uuid,
                                        bike: currentBikeId, orderId: currentOrderId)
        let parsed = MeituanApi.parseFences(raw)
        if !parsed.isEmpty {
            var merged = parsed
            var ids = Set(parsed.map(\.id))
            for fence in fences where !ids.contains(fence.id) {
                merged.append(fence)
                ids.insert(fence.id)
                if merged.count == 200 { break }
            }
            fences = merged
            Settings.set("fences_json", raw)
        }
        if dropPoint == nil {
            dropPoint = GeoGeometry.nearestParkingCenter(point, fences: fences) ?? point
            if let dropPoint { saveDropPoint(dropPoint) }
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
        saveDropPoint(point)
        if GeoGeometry.isInNoPark(point, fences: fences) {
            statusText = "红点位于禁停区，无法还车"
        } else if GeoGeometry.isInParking(point, fences: fences) {
            statusText = "红点已在 P 点内，锁定后可还车"
        } else {
            let distance = GeoGeometry.nearestParkingDistance(point, fences: fences)
            statusText = distance >= 0
                ? String(format: "红点不在 P 点内，最近约 %.0f 米", distance) : "红点已移动"
        }
    }

    private func saveDropPoint(_ point: GeoPoint) {
        Settings.set("drop_lat", String(point.lat))
        Settings.set("drop_lng", String(point.lng))
    }

    func addSearchHistory(_ query: String) {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        searchHistory.removeAll { $0 == value }
        searchHistory.insert(value, at: 0)
        if searchHistory.count > 20 { searchHistory.removeLast(searchHistory.count - 20) }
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
        guard account.hasLocalAccount else {
            statusText = "请先登录并激活骑行侠账号"
            return
        }
        guard !meituanToken.isEmpty else {
            statusText = "请先登录美团账号"
            return
        }
        guard !payBlocked else {
            statusText = "上笔订单尚未支付，请先在账单中完成支付"
            return
        }
        guard bikeNo.count == 10, bikeNo.allSatisfy({ $0.isNumber }) else {
            statusText = "车牌号无效，请重新扫码"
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
        var check = await api.unlockCheckScan(token: meituanToken, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid)
        if check.hasPrefix("ERR") {
            try? await Task.sleep(nanoseconds: 500_000_000)
            check = await api.unlockCheckScan(token: meituanToken, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid)
        }
        guard MeituanApi.isTokenValidResponse(check) else {
            statusText = Self.actionError(check, fallback: "车辆校验未通过")
            return
        }

        var responseBike = JsonScan.findField(check, "bikeNo")
        if responseBike.count != 10 { responseBike = JsonScan.findField(check, "bikeId") }
        if responseBike.count == 10, responseBike != bikeNo {
            statusText = "车辆校验不一致，已停止开锁"
            return
        }

        let requestId = UUID().uuidString
        statusText = "正在下发开锁指令"
        let command = await api.unlockCommand(token: meituanToken, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid, requestId: requestId)
        guard MeituanApi.isTokenValidResponse(command) else {
            statusText = Self.actionError(command, fallback: "开锁指令未受理")
            return
        }

        pricing = MeituanApi.parsePricing(command)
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
            await sendUnlockFrame(btCommand, bikeNo: bikeNo, mac: mac)
        }

        let interval = min(5, max(1, Int(JsonScan.findField(command, "interval")) ?? 2))
        let timeout = min(90, max(15, Int(JsonScan.findField(command, "timeout")) ?? 30))
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        var attempt = 0
        while Date() < deadline {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            }
            let query = await api.unlockQuery(token: meituanToken, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid,
                                              requestId: requestId, orderId: currentOrderId)
            let confirmedOrder = MeituanApi.orderId(from: query)
            if !confirmedOrder.isEmpty {
                currentOrderId = confirmedOrder
                tempLocked = false
                Settings.set("temp_lock_oid", "")
                inputBikeNo = bikeNo
                Settings.set("pinned_bike", bikeNo)
                startRideTimer()
                lastActionAt = Date()
                statusText = "开锁成功"
                markAllPaid()
                log("开锁订单已确认：\(bikeNo)")
                await refreshFences()
                return
            }
            if JsonScan.findCode(query) == "250" {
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

    private func sendUnlockFrame(_ command: String, bikeNo: String, mac: String) async {
        guard lock.bluetoothReady else {
            statusText = "蓝牙未开启，继续远程确认开锁"
            return
        }
        statusText = "正在连接车锁蓝牙"
        guard await lock.connect(bikeNo: bikeNo, timeout: 4) else {
            statusText = "未连上车锁，继续远程确认开锁"
            return
        }
        bleMap.putObserved(bikeNo: bikeNo, mac: mac)
        lock.clearFrames()
        guard await lock.write(command: command) else {
            statusText = "蓝牙写入失败，继续远程确认开锁"
            return
        }
        _ = await api.btUpload(token: meituanToken, bikeId: bikeNo, orderId: currentOrderId,
                               type: "2", success: true, responseInfo: "0", btData: command,
                               bikeSession: bikeSession, uuid: uuid)

        let frameDeadline = Date().addingTimeInterval(4.5)
        while lock.joinedFrames.isEmpty, Date() < frameDeadline {
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let frames = lock.joinedFrames
        if !frames.isEmpty {
            _ = await api.btUpload(token: meituanToken, bikeId: bikeNo, orderId: currentOrderId,
                                   type: "1", success: true, responseInfo: "0", btData: frames,
                                   bikeSession: bikeSession, uuid: uuid)
        }
        statusText = "蓝牙指令已写入，正在确认订单"
    }

    private static func actionError(_ raw: String, fallback: String) -> String {
        let code = JsonScan.findCode(raw)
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
        guard account.hasLocalAccount else {
            statusText = "请先登录并激活骑行侠账号"
            return
        }
        guard !meituanToken.isEmpty, !currentOrderId.isEmpty, !currentBikeId.isEmpty else {
            statusText = "当前没有可临时锁车的订单"
            return
        }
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
        let raw = await api.tempLock(token: meituanToken, bike: currentBikeId, lat: lat, lng: lng,
                                     orderId: currentOrderId, bikeSession: bikeSession, uuid: uuid)
        let code = JsonScan.findCode(raw)
        if code == "0" || code == "607" {
            tempLocked = true
            Settings.set("temp_lock_oid", currentOrderId)
            let mac = JsonScan.findField(raw, "btMacAddress")
            if !mac.isEmpty && mac != "null" { bleMap.put(bikeNo: currentBikeId, mac: mac) }
            lastActionAt = Date()
            statusText = "临时锁车已受理 · 订单与计时保持"
            log("临时锁车指令已受理")
        } else {
            statusText = Self.actionError(raw, fallback: "临时锁车失败")
        }
    }

    func tempUnlock() async {
        guard account.hasLocalAccount else {
            statusText = "请先登录并激活骑行侠账号"
            return
        }
        guard !meituanToken.isEmpty, !currentOrderId.isEmpty, !currentBikeId.isEmpty else {
            statusText = "当前没有可继续骑行的订单"
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            return
        }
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
        let raw = await api.tempUnlock(token: meituanToken, bike: currentBikeId, lat: lat, lng: lng,
                                       orderId: currentOrderId, bikeSession: bikeSession, uuid: uuid)
        let code = JsonScan.findCode(raw)
        if code == "0" || code == "102200" || code == "627" {
            tempLocked = false
            Settings.set("temp_lock_oid", "")
            lastActionAt = Date()
            statusText = code == "627" ? "车辆已在骑行中" : "继续骑行指令已受理 · 等待车锁响应"
            log(code == "627" ? "车辆已在骑行中，临停状态复位" : "继续骑行指令已受理")
        } else {
            statusText = Self.actionError(raw, fallback: "继续骑行失败")
        }
    }

    /// 响铃只发送只读车辆选择对应的找车指令，不依赖当前有骑行订单。
    func ring(bike: BikePin? = nil) async {
        guard !meituanToken.isEmpty else {
            statusText = "请先登录美团账号"
            return
        }
        guard let point = location.gcj else {
            statusText = "等待定位"
            return
        }
        let chosen = bike ?? selectedBike
        var number = inputBikeNo.trimmingCharacters(in: .whitespacesAndNewlines)
        if let chosen, !chosen.bikeNo.isEmpty, number.isEmpty { number = chosen.bikeNo }
        if number.isEmpty { number = currentBikeNo }
        var target = number
        if let chosen, chosen.bikeNo == number,
           chosen.distId.count == 11, chosen.distId.hasPrefix("8") {
            target = chosen.distId
        }
        guard (target.count == 10 || target.count == 11), target.allSatisfy({ $0.isNumber }) else {
            statusText = "请先选择车辆或输入有效车号"
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        statusText = "正在发送响铃指令"
        let raw = await api.findBike(token: meituanToken, bike: target,
                                     lat: String(format: "%.7f", point.lat),
                                     lng: String(format: "%.7f", point.lng),
                                     bikeSession: bikeSession, uuid: uuid)
        if JsonScan.findCode(raw) == "0" {
            statusText = "响铃指令已发送，请留意车辆声音"
            log("响铃指令已受理：\(number)")
        } else {
            statusText = Self.actionError(raw, fallback: "响铃失败")
        }
    }

    /// 完整十位编号直查服务端位置，只新增目标车，不清空现有地图车辆。
    @discardableResult
    func locateBike(number rawNumber: String) async -> BikePin? {
        let number = rawNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard number.count == 10, number.allSatisfy({ $0.isNumber }) else {
            statusText = "请输入 10 位数字车辆编号"
            return nil
        }
        guard !meituanToken.isEmpty else {
            statusText = "请先登录美团账号"
            return nil
        }
        guard !busy else { return nil }
        busy = true
        defer { busy = false }
        addSearchHistory(number)
        statusText = "正在查询车辆位置"
        // 与 Android 一致使用已开通区域的参考点，编号直查不受本机距离限制。
        let raw = await api.bikeLocationByNumber(token: meituanToken, bikeNo: number,
                                                 lat: "39.50728053412758", lng: "121.32520526647568")
        let code = JsonScan.findCode(raw)
        guard code == "0" else {
            if raw.hasPrefix("ERR") {
                statusText = "网络连接失败，请稍后重试"
            } else if code == "250" || raw.hasPrefix("HTTP401") {
                statusText = "美团登录已失效，请重新登录"
            } else if code == "601" {
                statusText = "当前区域未开通，无法查询该车"
            } else {
                statusText = Self.actionError(raw, fallback: "未找到该车辆")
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

    // MARK: - 还车

    func returnBike() async {
        guard account.hasLocalAccount else {
            statusText = "请先登录并激活骑行侠账号"
            return
        }
        guard !meituanToken.isEmpty, !currentBikeId.isEmpty, !currentOrderId.isEmpty else {
            statusText = "当前没有进行中的订单"
            return
        }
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
        let lat = String(format: "%.7f", point.lat)
        let lng = String(format: "%.7f", point.lng)

        statusText = "正在核对服务端订单"
        let pre = await api.rideState(token: meituanToken, bikeSession: bikeSession, uuid: uuid)
        guard MeituanApi.isRideStateSuccess(pre) else {
            statusText = "订单状态查询失败，请稍后重试还车"
            return
        }
        let serverOrder = MeituanApi.orderId(from: pre)
        guard !serverOrder.isEmpty else {
            await recordSettlement(pre, orderId: currentOrderId, bikeNo: currentBikeId)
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
        currentOrderId = serverOrder
        let state = MeituanApi.parseRideState(pre)
        if !state.bikeId.isEmpty { currentBikeId = state.bikeId }
        lastRideSnapshot = pre
        let bike = currentBikeId
        let order = currentOrderId

        statusText = "正在校验还车点"
        await refreshFences(at: point)
        if GeoGeometry.isInNoPark(point, fences: fences) {
            statusText = "最新围栏显示该点位于禁停区，还车已停止"
            return
        }
        let check = await api.lockCheck(token: meituanToken, bike: bike, lat: lat, lng: lng,
                                        orderId: order, bikeSession: bikeSession, uuid: uuid)
        let accepted = MeituanApi.isLockCheckAccepted(check)
        let mplId = accepted ? JsonScan.findField(check, "mplId") : ""
        let warnCodes = accepted ? JsonScan.findField(check, "warnCodes") : ""
        if !accepted {
            log("远程停车点未获认可，尝试车锁蓝牙链路")
            await sendPreparedLockFrames(bike: bike, order: order, lat: lat, lng: lng)
        }

        statusText = "正在下发还车指令"
        let command = await api.lockCommand(token: meituanToken, bike: bike, lat: lat, lng: lng,
                                            orderId: order, warnCodes: warnCodes,
                                            bikeSession: bikeSession, uuid: uuid,
                                            btLinkStatus: "0", mac: "", mplId: mplId)
        guard MeituanApi.isLockCommandAccepted(command) else {
            if accepted {
                await sendPreparedLockFrames(bike: bike, order: order, lat: lat, lng: lng)
            }
            statusText = Self.actionError(command, fallback: "还车被服务端拒绝")
            log("还车指令未被受理")
            return
        }

        let bt = JsonScan.findField(command, "btCommand")
        var mac = JsonScan.findField(command, "macAddress")
        if mac.isEmpty || mac == "null" { mac = JsonScan.findField(command, "btMacAddress") }
        if bt.count > 10 && bt != "null" {
            await sendLockFrame(bt, bike: bike, order: order, mac: mac)
        }

        let interval = min(5, max(1, Int(JsonScan.findField(command, "interval")) ?? 2))
        let timeout = min(90, max(15, Int(JsonScan.findField(command, "timeout")) ?? 30))
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        var attempt = 0
        while Date() < deadline {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            }
            let query = await api.lockQuery(token: meituanToken, bike: bike, lat: lat, lng: lng,
                                            orderId: order, bikeSession: bikeSession, uuid: uuid)
            if MeituanApi.isPhysicalLockConfirmed(query) {
                await completeReturn(order: order, bike: bike, lat: lat, lng: lng)
                return
            }
            if attempt % 2 == 1 {
                let stateRaw = await api.rideState(token: meituanToken, bikeSession: bikeSession, uuid: uuid)
                if MeituanApi.isRideStateSuccess(stateRaw), MeituanApi.orderId(from: stateRaw).isEmpty {
                    await completeReturn(order: order, bike: bike, lat: lat, lng: lng)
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

    /// prepareLock 的 1002/1001 顺序与 Android 一致；只有真实写入成功才上报成功。
    private func sendPreparedLockFrames(bike: String, order: String, lat: String, lng: String) async {
        for trigger in ["1002", "1001"] {
            let prepared = await api.prepareLock(token: meituanToken, lat: lat, lng: lng,
                                                 bikeSession: bikeSession, uuid: uuid,
                                                 triggerCode: trigger)
            let command = JsonScan.findField(prepared, "btCommand")
            let mac = JsonScan.findField(prepared, "macAddress")
            if command.count > 10 && command != "null" {
                await sendLockFrame(command, bike: bike, order: order, mac: mac)
            }
        }
    }

    private func sendLockFrame(_ command: String, bike: String, order: String, mac: String) async {
        guard lock.bluetoothReady else { return }
        if lock.connectedBikeNo != bike {
            guard await lock.connect(bikeNo: bike, timeout: 4) else {
                log("未连上车锁，继续使用远程还车")
                return
            }
        }
        if !mac.isEmpty && mac != "null" { bleMap.put(bikeNo: bike, mac: mac) }
        lock.clearFrames()
        guard await lock.write(command: command) else {
            _ = await api.btUpload(token: meituanToken, bikeId: bike, orderId: order,
                                   type: "2", success: false, responseInfo: "write_failed",
                                   btData: command, bikeSession: bikeSession, uuid: uuid)
            return
        }
        _ = await api.btUpload(token: meituanToken, bikeId: bike, orderId: order,
                               type: "2", success: true, responseInfo: "0", btData: command,
                               bikeSession: bikeSession, uuid: uuid)
        let deadline = Date().addingTimeInterval(4.5)
        while lock.joinedFrames.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let frames = lock.joinedFrames
        if !frames.isEmpty {
            _ = await api.btUpload(token: meituanToken, bikeId: bike, orderId: order,
                                   type: "1", success: true, responseInfo: "0", btData: frames,
                                   bikeSession: bikeSession, uuid: uuid)
        }
    }

    private func completeReturn(order: String, bike: String, lat: String, lng: String) async {
        await recordSettlement(lastRideSnapshot, orderId: order, bikeNo: bike)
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
        rideTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let started = self.rideStartedAt else { return }
                self.ridingSeconds = max(0, Int(Date().timeIntervalSince(started)))
            }
        }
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
        let raw = await api.ridingHistory(token: meituanToken, pageNo: 1, pageSize: 50)
        guard MeituanApi.isRideStateSuccess(raw) else {
            if showBusy { statusText = "账单同步失败，请检查网络或登录态" }
            return
        }
        var parsed = MeituanApi.parseBills(raw)
        for index in parsed.indices {
            if let old = bills.first(where: { $0.orderId == parsed[index].orderId }),
               parsed[index].payUrl.isEmpty {
                parsed[index].payUrl = old.payUrl
            }
        }
        bills = parsed
        saveBills()
        refreshUnpaid()
        log("账单已同步 \(parsed.count) 笔")
        await refreshSettlePage()
    }

    private func saveBills() {
        guard let data = try? JSONEncoder().encode(bills),
              let text = String(data: data, encoding: .utf8) else { return }
        Settings.set("ride_bills", text)
    }

    private func upsertBill(_ bill: Bill) {
        bills.removeAll { !$0.orderId.isEmpty && $0.orderId == bill.orderId }
        bills.insert(bill, at: 0)
        bills.sort { $0.endMs > $1.endMs }
        if bills.count > 100 { bills.removeLast(bills.count - 100) }
        saveBills()
        refreshUnpaid()
    }

    private func refreshUnpaid() {
        unpaidOrderId = bills.first(where: { !$0.paid && $0.due > 0.005 })?.orderId ?? ""
    }

    private func markAllPaid() {
        var changed = false
        for index in bills.indices where !bills[index].paid {
            bills[index].paid = true
            bills[index].settling = false
            bills[index].estimated = false
            bills[index].actualPay = max(bills[index].actualPay, bills[index].fee)
            changed = true
        }
        if changed { saveBills() }
        unpaidOrderId = ""
    }

    /// 服务端没直接给结算字段时，用官方结束页补拉；仍无金额就不编造本地账单。
    private func recordSettlement(_ raw: String?, orderId: String, bikeNo: String) async {
        guard !orderId.isEmpty else { return }
        let startMs = (rideStartedAt?.timeIntervalSince1970 ?? 0) * 1000
        let endMs = Date().timeIntervalSince1970 * 1000
        var bill = MeituanApi.parseSettlement(raw, orderId: orderId, bikeNo: bikeNo,
                                              startMs: startMs, endMs: endMs)
        if bill == nil {
            let endRaw = await api.endPage(token: meituanToken, orderId: orderId, bike: bikeNo,
                                           bikeSession: bikeSession, uuid: uuid)
            bill = MeituanApi.parseSettlement(endRaw, orderId: orderId, bikeNo: bikeNo,
                                              startMs: startMs, endMs: endMs)
        }
        guard var bill else {
            log("结算响应无应付金额，不写入估算账单")
            return
        }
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
        let raw = await api.settlePage(token: meituanToken, orderId: unpaidOrderId,
                                       lat: String(format: "%.7f", point.lat),
                                       lng: String(format: "%.7f", point.lng),
                                       bikeSession: bikeSession, uuid: uuid)
        guard !raw.hasPrefix("ERR") else { return }
        bills = MeituanApi.applySettlePage(raw, orderId: unpaidOrderId, to: bills)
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
        let token = MeituanApi.pickToken(cookie: cookie)
        guard !token.isEmpty else { return }
        meituanToken = token
        Settings.set("meituan_token", token)
        statusText = "美团账号已登录"
        Task {
            await refreshNearby(force: true)
            await syncRideState()
            await loadBills(showBusy: false)
        }
    }

    func clearMeituanLogin() {
        meituanToken = ""
        Settings.set("meituan_token", "")
        bikes = []
        bills = []
        saveBills()
        unpaidOrderId = ""
        currentOrderId = ""
        currentBikeId = ""
        currentBikeNo = ""
        tempLocked = false
        Settings.set("temp_lock_oid", "")
        stopRideTimer()
        statusText = "美团登录已清除"
    }
}
