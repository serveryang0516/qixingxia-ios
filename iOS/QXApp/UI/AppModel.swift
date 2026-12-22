import Foundation
import SwiftUI
import CoreLocation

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

    private var refreshTask: Task<Void, Never>?
    private var rideTimer: Timer?
    private var rideStartedAt: Date?
    private var lastNearbyAt = Date.distantPast
    private var lastActionAt = Date.distantPast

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
            startRefreshLoop()
        }
    }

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
        guard !meituanToken.isEmpty, !busy else { return }
        if Date().timeIntervalSince(lastActionAt) < 5 { return }
        let raw = await api.rideState(token: meituanToken, bikeSession: bikeSession, uuid: uuid)
        guard MeituanApi.isRideStateSuccess(raw) else { return }
        let state = MeituanApi.parseRideState(raw)
        guard !state.orderId.isEmpty else {
            guard !currentOrderId.isEmpty else { return }
            currentOrderId = ""
            currentBikeId = ""
            currentBikeNo = ""
            stopRideTimer()
            statusText = "订单已结束，可在账单中查看"
            await refreshNearby(force: true)
            return
        }
        guard state.orderId != currentOrderId else { return }
        currentOrderId = state.orderId
        if !state.bikeId.isEmpty { currentBikeId = state.bikeId }
        if !state.bikeNo.isEmpty {
            currentBikeNo = state.bikeNo
        } else if currentBikeNo.isEmpty {
            currentBikeNo = currentBikeId
        }
        let start = state.startedAt > 0
            ? Date(timeIntervalSince1970: state.startedAt / 1000) : Date()
        startRideTimer(at: start)
        statusText = "骑行中"
    }

    func refreshNearby(force: Bool) async {
        guard !meituanToken.isEmpty, let point = location.coordinate else { return }
        if !force, Date().timeIntervalSince(lastNearbyAt) < 10 { return }
        lastNearbyAt = Date()
        let lat = String(format: "%.6f", point.latitude)
        let lng = String(format: "%.6f", point.longitude)
        let raw = await api.nearbyBikesJson(token: meituanToken, lat: lat, lng: lng,
                                            bikeSession: bikeSession, uuid: uuid)
        guard !raw.hasPrefix("ERR") else {
            statusText = "附近车辆加载失败"
            return
        }
        let pins = MeituanApi.parseBikePins(raw, grid: 0)
        bikes = pins
        // 同步服务端车辆 MAC 映射，补齐广播里解不出编号的锁
        for pin in pins where !pin.mac.isEmpty && !pin.bikeNo.isEmpty {
            bleMap.put(bikeNo: pin.bikeNo, mac: pin.mac)
        }
        if !pins.isEmpty {
            pricing = MeituanApi.parsePricing(raw)
        }
        await refreshFences()
    }

    func refreshFences() async {
        guard !meituanToken.isEmpty, let point = location.coordinate else { return }
        let lat = String(format: "%.6f", point.latitude)
        let lng = String(format: "%.6f", point.longitude)
        let raw = await api.queryFences(token: meituanToken, lat: lat, lng: lng,
                                        bikeSession: bikeSession, uuid: uuid,
                                        bike: currentBikeId, orderId: currentOrderId)
        let parsed = MeituanApi.parseFences(raw)
        if !parsed.isEmpty { fences = parsed }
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
        guard bikeNo.count == 10, bikeNo.allSatisfy({ $0.isNumber }) else {
            statusText = "车牌号无效，请重新扫码"
            return
        }
        guard currentOrderId.isEmpty else {
            statusText = "当前有进行中的订单，请先还车"
            return
        }
        guard let point = location.coordinate else {
            statusText = "等待定位"
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }

        // 与 Android 一致：每次开锁生成新会话，后续还车继续使用。
        bikeSession = MeituanApi.newBikeSession()
        Settings.set("bike_session", bikeSession)
        let lat = String(format: "%.7f", point.latitude)
        let lng = String(format: "%.7f", point.longitude)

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
                startRideTimer()
                lastActionAt = Date()
                statusText = "开锁成功"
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

    // MARK: - 还车

    func returnBike() async {
        guard !meituanToken.isEmpty, !currentBikeId.isEmpty else { return }
        guard let point = location.coordinate else {
            statusText = "等待定位"
            return
        }
        busy = true
        defer { busy = false }
        let lat = String(format: "%.6f", point.latitude)
        let lng = String(format: "%.6f", point.longitude)

        statusText = "正在校验停车点"
        let checkRaw = await api.lockCheck(token: meituanToken, bike: currentBikeId, lat: lat, lng: lng,
                                          orderId: currentOrderId, bikeSession: bikeSession, uuid: uuid)
        let mplId = JsonScan.findField(checkRaw, "mplId")

        // 官方顺序：1002（准备/校验）→ 1001（执行）
        for trigger in ["1002", "1001"] {
            let prepared = await api.prepareLock(token: meituanToken, lat: lat, lng: lng,
                                                 bikeSession: bikeSession, uuid: uuid,
                                                 triggerCode: trigger)
            guard let command = JsonScan.findField(prepared, "btCommand").nilIfEmpty else { continue }
            if await lock.write(command: command) {
                _ = await api.btUpload(token: meituanToken, bikeId: currentBikeId, orderId: currentOrderId,
                                       type: "2", success: true, responseInfo: "0",
                                       btData: command, bikeSession: bikeSession, uuid: uuid)
            }
        }

        let lockRaw = await api.lockCommand(token: meituanToken, bike: currentBikeId, lat: lat, lng: lng,
                                            orderId: currentOrderId, warnCodes: "", bikeSession: bikeSession,
                                            uuid: uuid, btLinkStatus: "1", mac: "", mplId: mplId)
        if MeituanApi.isTokenAccepted(lockRaw) {
            statusText = "还车成功"
            stopRideTimer()
            currentBikeId = ""
            currentBikeNo = ""
            currentOrderId = ""
            lastActionAt = Date()
            await refreshNearby(force: true)
        } else {
            statusText = "还车未确认：" + (JsonScan.findField(lockRaw, "msg").nilIfEmpty ?? "请重试")
        }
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

    // MARK: - 账单

    func loadBills() async {
        guard !meituanToken.isEmpty else { return }
        busy = true
        defer { busy = false }
        let raw = await api.ridingHistory(token: meituanToken, pageNo: 1, pageSize: 20)
        bills = AppModel.parseBills(raw)
    }

    /// totalRidingHistory 的返回结构在不同版本里字段名不完全一致，这里按常见键名兜底
    static func parseBills(_ raw: String) -> [Bill] {
        var out: [Bill] = []
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return out }
        func list(from value: Any?) -> [[String: Any]] {
            if let array = value as? [[String: Any]] { return array }
            if let dict = value as? [String: Any] {
                for key in ["list", "records", "data", "orderList", "ridingList"] {
                    if let nested = dict[key] as? [[String: Any]], !nested.isEmpty { return nested }
                    if let nested = dict[key] as? [String: Any] {
                        let deeper = list(from: nested)
                        if !deeper.isEmpty { return deeper }
                    }
                }
            }
            return []
        }
        for item in list(from: object) {
            var bill = Bill()
            bill.orderId = (item["orderId"] as? String) ?? (item["orderid"] as? String) ?? ""
            bill.bikeNo = (item["bikeNo"] as? String) ?? (item["bikeId"] as? String) ?? ""
            bill.startTime = (item["startTime"] as? String) ?? (item["startTimeStr"] as? String) ?? ""
            bill.endTime = (item["endTime"] as? String) ?? (item["endTimeStr"] as? String) ?? ""
            bill.durationSeconds = (item["duration"] as? NSNumber)?.doubleValue
                ?? (item["ridingTime"] as? NSNumber)?.doubleValue ?? 0
            bill.fee = (item["totalAmount"] as? NSNumber)?.doubleValue
                ?? (item["amount"] as? NSNumber)?.doubleValue ?? 0
            bill.distanceMeters = (item["distance"] as? NSNumber)?.doubleValue ?? 0
            if !bill.orderId.isEmpty { out.append(bill) }
        }
        return out
    }

    // MARK: - 美团登录

    func applyMeituanCookie(_ cookie: String) {
        let token = MeituanApi.pickToken(cookie: cookie)
        guard !token.isEmpty else { return }
        meituanToken = token
        Settings.set("meituan_token", token)
        statusText = "美团账号已登录"
        Task { await refreshNearby(force: true) }
    }
}
