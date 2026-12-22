import Foundation
import SwiftUI
import CoreLocation
import QXCore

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
    private var lastNearbyAt = Date.distantPast

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("骑行侠", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        bleMap = BleMapStore(directory: support)
        bleMap.warm()
        meituanToken = Settings.string("meituan_token", "")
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
            }
        }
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

    /// 扫码开锁：先连车锁，再取服务端下发的 btCommand 写入
    func unlock(bikeNo: String) async {
        guard !meituanToken.isEmpty else {
            statusText = "请先登录美团账号"
            return
        }
        guard let point = location.coordinate else {
            statusText = "等待定位"
            return
        }
        busy = true
        defer { busy = false }
        statusText = "正在连接车锁"

        let connected = await lock.connect(bikeNo: bikeNo)
        if !connected {
            statusText = "未找到车锁，请靠近车辆重试"
            return
        }
        lock.clearFrames()

        let lat = String(format: "%.6f", point.latitude)
        let lng = String(format: "%.6f", point.longitude)
        let requestId = UUID().uuidString
        let check = await api.unlockCheckScan(token: meituanToken, bike: bikeNo, lat: lat, lng: lng,
                                              bikeSession: bikeSession, uuid: uuid)
        if let orderId = MeituanApi.isTokenAccepted(check) ? JsonScan.findField(check, "orderId").nilIfEmpty : nil {
            currentOrderId = orderId
        }
        if let command = JsonScan.findField(check, "btCommand").nilIfEmpty
            ?? JsonScan.findField(check, "btData").nilIfEmpty {
            statusText = "正在开锁"
            if await lock.write(command: command) {
                statusText = "开锁指令已发送"
            } else {
                statusText = "开锁指令发送失败"
            }
        }

        let query = await api.unlockQuery(token: meituanToken, bike: bikeNo, lat: lat, lng: lng,
                                          bikeSession: bikeSession, uuid: uuid,
                                          requestId: requestId, orderId: currentOrderId)
        if MeituanApi.isTokenAccepted(query) {
            currentBikeNo = bikeNo
            currentBikeId = bikeNo
            startRideTimer()
            statusText = "开锁成功"
        } else {
            statusText = "开锁未确认：" + (JsonScan.findField(query, "msg").nilIfEmpty ?? "请重试")
        }
        bleMap.putObserved(bikeNo: bikeNo, mac: "")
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
            await refreshNearby(force: true)
        } else {
            statusText = "还车未确认：" + (JsonScan.findField(lockRaw, "msg").nilIfEmpty ?? "请重试")
        }
    }

    // MARK: - 骑行计时

    func startRideTimer() {
        rideTimer?.invalidate()
        ridingSeconds = 0
        rideTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.ridingSeconds += 1 }
        }
    }

    func stopRideTimer() {
        rideTimer?.invalidate()
        rideTimer = nil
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
