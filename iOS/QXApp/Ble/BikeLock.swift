import Foundation
import CoreBluetooth

/// 车锁 BLE 通道（对应 Android BikeBle）。
///
/// iOS 与 Android 的硬性差异：
/// 1. 拿不到外设 MAC，只能用 CBPeripheral.identifier 标识设备，按广播里的车号匹配；
/// 2. 没有 requestMtu，ATT MTU 由系统协商，写分片用 maximumWriteValueLength(for:) 反推；
/// 3. 订阅通知用 setNotifyValue，不需要（也不允许）手动写 CCCD。
@MainActor
final class BikeLock: NSObject, ObservableObject {

    struct LockDevice: Identifiable, Equatable {
        var id: UUID
        var bikeNo: String
        var brand: String
        var name: String
        var rssi: Int
        var battery: Int = -1
        var lastSeen: Date
        /// 广播厂商数据里内嵌的车锁 MAC（iOS 拿不到设备本机 MAC，用这个代替）
        var mac: String = ""
    }

    @Published private(set) var devices: [LockDevice] = []
    @Published private(set) var bluetoothReady = false
    @Published private(set) var connectedBikeNo: String = ""
    @Published private(set) var frames: [String] = []
    @Published private(set) var scanStatus = "准备扫描…"

    /// 每次可靠解出车号时回调；iOS 无 MAC，由调用方以空地址记录观察证据。
    /// 扫到一台车：bikeNo + 广播内嵌 MAC（与 Android BleMap.putObserved 的编号/地址一致）
    var onObserved: ((String, String) -> Void)?
    /// 从 AppModel.bikes 查询电量，未知返回 -1；BikeLock 本身不发起网络请求。
    var batteryProvider: ((String) -> Int)?
    /// 运行日志回调（对应 Android 的 log 输出，便于在「设置 → 运行日志」里核对蓝牙链路）
    var onLog: ((String) -> Void)?

    private var central: CBCentralManager!
    private var scanTimer: Timer?
    private var refreshTimer: Timer?
    private var stopTimer: Timer?
    private var deviceOrder: [String] = []
    private var target: CBPeripheral?
    private var targetBikeNo = ""
    private var writeCharacteristic: CBCharacteristic?
    private var notifyingCharacteristics: Set<String> = []
    private var connectContinuation: CheckedContinuation<Bool, Never>?
    private var connectAttempt: UUID?
    /// didDiscover 缓存的外设对象；iOS 的 retrievePeripherals 可能拿不到刚扫到的外设
    private var peripheralCache: [UUID: CBPeripheral] = [:]
    /// 与 Android BikeBle.missBike 一致：60 秒内不再为同一车号重复扫描
    private var missBikeNo = ""
    private var missBikeAt = Date.distantPast
    private var connectionGeneration = 0
    private var writeContinuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var writeRunning = false
    private var lateWriteCallbacksToDiscard = 0
    /// 与 Android 一致：只有蓝牙面板或连接车锁时才扫描，App 空闲不常驻扫描。
    private var scanRequested = false
    /// 与 Android macOwnerMismatch 一致：该 MAC 在本地映射里已归属别的车号时返回 true，
    /// 这条广播直接丢弃，避免把帧写进别人的锁。
    var macOwnerConflict: ((String, String) -> Bool)?
    /// iOS 拿不到设备自身 MAC，用「外设 identifier ↔ 广播内嵌 MAC」的绑定做等价校验：
    /// 同一台外设换了内嵌 MAC，或同一个 MAC 出现在另一台外设上，都视为不可信广播。
    private var deviceMacBindings: [UUID: String] = [:]
    private var macIdentifiers: [String: UUID] = [:]
    /// 与 Android BleDialog.serverNoByMac 一致：服务端车辆列表下发的「车锁 MAC → 车号」，
    /// 广播里解不出编号的新锁（如 A310）靠它补全车号。
    private var serverBikeNoByMac: [String: String] = [:]

    /// 由 AppModel 在拿到附近车辆响应后注入（键统一大写）
    func setServerMacMap(_ map: [String: String]) {
        serverBikeNoByMac = map
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - 扫描

    /// 与 Android bluetoothReady() 一致：按系统蓝牙状态区分提示，不再笼统提示“未开启或未授权”。
    var bluetoothStateMessage: String {
        switch central.state {
        case .unsupported: return "本机不支持蓝牙"
        case .unauthorized: return "请先授予蓝牙权限"
        case .poweredOff: return "请打开蓝牙后再进入蓝牙列表"
        default: return "蓝牙状态异常，请打开蓝牙后重试"
        }
    }

    func startScan() {
        scanRequested = true
        guard bluetoothReady else {
            scanStatus = bluetoothStateMessage
            return
        }
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        // iOS 长时间扫描会被系统降频，与 Android 一样每 20 秒滚动重启一次
        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.restartScan() }
        }
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshDevices() }
        }
        refreshDevices()
    }

    func stopScan() {
        scanRequested = false
        haltScan()
    }

    /// 只停定时器与系统扫描，不清除「面板仍打开」的请求标记。
    private func haltScan() {
        scanTimer?.invalidate()
        scanTimer = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        stopTimer?.invalidate()
        stopTimer = nil
        central.stopScan()
        scanStatus = "扫描已停止"
    }

    private func restartScan() {
        guard bluetoothReady else { return }
        central.stopScan()
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    /// 按车号找锁并连接；超时返回 false。
    /// hintMac 对应 Android resolveMacByBike 的 hintMac：广播内嵌 MAC 与它一致时也算命中。
    /// - Parameters:
    ///   - timeout: 连接超时（Android 开锁 2500ms、还车 4000ms）
    ///   - scanTimeout: 定向扫描超时；不传则与 timeout 相同（Android 开锁探测只给 1200ms）
    func connect(bikeNo: String, hintMac: String = "", timeout: TimeInterval = 12,
                 scanTimeout: TimeInterval? = nil) async -> Bool {
        // 与 Android 一致：同一把锁已连接时直接复用，重复连接会让车锁返回 status=22
        if connectedBikeNo == bikeNo, target?.state == .connected, writeCharacteristic != nil {
            return true
        }
        // 与 Android BikeBle.missBike 一致：扫不到的车号 60 秒内不再重复占射频
        if missBikeNo == bikeNo, Date().timeIntervalSince(missBikeAt) < 60 { return false }
        // 与 Android openBle 一致：先直连上次成功用的车锁地址，连不上再扫描找当前地址。
        // iOS 拿不到 MAC，这个键里存的是「外设 UUID|车号」，车号不符就不直连，
        // 等价于 Android 的 macOwnerMismatch 归属校验，避免把帧写进别人的锁。
        if let remembered = rememberedPeripheral(for: bikeNo),
           await connect(peripheral: remembered, bikeNo: bikeNo, timeout: timeout) {
            return true
        }
        if let device = devices.first(where: { matches($0, bikeNo: bikeNo, hintMac: hintMac) }),
           let peripheral = cachedPeripheral(device.id) {
            if device.bikeNo != bikeNo {
                onLog?("蓝牙：按服务端地址 \(hintMac) 命中 \(bikeNo) 的车锁")
            }
            return await connect(peripheral: peripheral, bikeNo: bikeNo, timeout: timeout)
        }
        // 与 Android resolveMacByBike 一致：车号不是 10 位就不扫广播（扫也匹配不到），
        // 也不写「扫不到」缓存。
        guard bikeNo.count == 10 else { return false }
        // 与 Android BikeBle.resolveMacByBike 一致：先做一次限时定向扫描，扫不到就放弃。
        // 扫描和连接是两段独立超时（Android 扫描 1200/2500ms，连接至少 2500ms）。
        guard let scanned = await scanForBike(bikeNo: bikeNo, hintMac: hintMac,
                                             timeout: scanTimeout ?? timeout) else {
            missBikeNo = bikeNo
            missBikeAt = Date()
            return false
        }
        // 与 Android 一致：扫到了就清掉「扫不到」记录
        missBikeNo = ""
        missBikeAt = .distantPast
        return await connect(peripheral: scanned, bikeNo: bikeNo, timeout: max(2.5, timeout))
    }

    /// 与 Android resolveMacByBike 的命中条件一致：车号相同，或广播内嵌 MAC 等于服务端下发的地址
    private func matches(_ device: LockDevice, bikeNo: String, hintMac: String) -> Bool {
        if device.bikeNo == bikeNo { return true }
        guard hintMac.count >= 17, !device.mac.isEmpty else { return false }
        return device.mac.caseInsensitiveCompare(hintMac) == .orderedSame
    }

    /// 定向扫描：只为这一台车的广播等 timeout 秒，扫到立刻停、超时也停。
    /// 不再借用蓝牙面板的滚动扫描（20 秒重启 + 1 秒刷新），否则连接结束后射频一直被占着。
    private func scanForBike(bikeNo: String, hintMac: String, timeout: TimeInterval) async -> CBPeripheral? {
        guard bluetoothReady else {
            scanStatus = bluetoothStateMessage
            return nil
        }
        // 面板正开着扫描时直接复用它的结果，避免两边互相 stopScan 打断对方
        let reusePanelScan = scanRequested
        if !reusePanelScan {
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        }
        defer { if !reusePanelScan { central.stopScan() } }
        let deadline = Date().addingTimeInterval(max(0.2, timeout))
        while Date() < deadline {
            if let device = devices.first(where: {
                matches($0, bikeNo: bikeNo, hintMac: hintMac) && Date().timeIntervalSince($0.lastSeen) <= 10
            }), let peripheral = cachedPeripheral(device.id) {
                return peripheral
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return nil
    }

    private func cachedPeripheral(_ id: UUID) -> CBPeripheral? {
        if let cached = peripheralCache[id] { return cached }
        return central.retrievePeripherals(withIdentifiers: [id]).first
    }

    /// 与 Android Prefs 的 bt_mac 同键：值是「外设 UUID|车号」，
    /// 只有车号对得上才拿来直连（iOS 没有 MAC，用 UUID 代替）。
    private func rememberedPeripheral(for bikeNo: String) -> CBPeripheral? {
        let parts = Settings.string("bt_mac").split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[1] == bikeNo, let id = UUID(uuidString: parts[0]) else { return nil }
        return cachedPeripheral(id)
    }

    /// 连接成功后记下这次用的外设，供下次直连（对应 Android 写 bt_mac）
    private func rememberPeripheral(_ peripheral: CBPeripheral, bikeNo: String) {
        Settings.set("bt_mac", "\(peripheral.identifier.uuidString)|\(bikeNo)")
    }

    /// Android 的 macEquals 校验的是「广播内嵌 MAC == 广播来源设备的 MAC」，
    /// iOS 读不到设备 MAC，这里用绑定关系达到同样目的：
    /// - 同一台外设（identifier 不变）广播内嵌 MAC 却变了 → 不是同一把锁，丢弃；
    /// - 同一个内嵌 MAC 出现在另一台外设上 → 有人复制广播，丢弃。
    /// 没有内嵌 MAC 的布局（Service Data / 设备名兜底）不参与这条校验。
    private func advertisementTrusted(_ advertisement: BikeAdvertisement.Result,
                                      peripheral: CBPeripheral) -> Bool {
        let mac = advertisement.mac
        guard !mac.isEmpty else { return true }
        if let bound = deviceMacBindings[peripheral.identifier], bound != mac { return false }
        if let owner = macIdentifiers[mac], owner != peripheral.identifier { return false }
        deviceMacBindings[peripheral.identifier] = mac
        macIdentifiers[mac] = peripheral.identifier
        return true
    }

    private func connect(peripheral: CBPeripheral, bikeNo: String, timeout: TimeInterval) async -> Bool {
        disconnect()
        let generation = connectionGeneration
        let attempt = UUID()
        connectAttempt = attempt
        target = peripheral
        // 扫描列表会清理过期设备，连接期间必须独立保留目标车号。
        targetBikeNo = bikeNo
        peripheral.delegate = self
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            connectContinuation = continuation
            central.connect(peripheral, options: nil)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard self.connectAttempt == attempt else { return }
                self.connectAttempt = nil
                if let pending = self.connectContinuation {
                    self.connectContinuation = nil
                    pending.resume(returning: false)
                }
            }
        }
        // 旧连接被新连接取代后，不能在返回时清掉新连接，也不能让旧调用方继续写帧。
        guard generation == connectionGeneration else { return false }
        if !result { disconnect() }
        return result
    }

    func disconnect() {
        connectionGeneration += 1
        if let peripheral = target {
            central.cancelPeripheralConnection(peripheral)
        }
        target = nil
        targetBikeNo = ""
        writeCharacteristic = nil
        notifyingCharacteristics.removeAll()
        connectedBikeNo = ""
        connectAttempt = nil
        connectContinuation?.resume(returning: false)
        connectContinuation = nil
        let pendingWrites = writeContinuations
        lateWriteCallbacksToDiscard += pendingWrites.count
        writeContinuations.removeAll()
        for (_, pending) in pendingWrites { pending.resume(returning: false) }
    }

    /// 写入关锁/开锁帧：`"60" + cmd` 补 'B' 到 120 字节，按可写长度分片
    func write(command: String) async -> Bool {
        // 与 Android synchronized(writeLock) 一致：写入串行排队，不直接丢弃并发写
        var waited = 0
        while writeRunning && waited < 200 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
        guard !writeRunning, let peripheral = target, let characteristic = writeCharacteristic,
              let frame = BleProtocol.buildFrame(command: command) else {
            return false
        }
        writeRunning = true
        defer { writeRunning = false }
        let generation = connectionGeneration
        // 与 Android 一致：连接刚建立时 MTU 协商可能还没落地，最多等 600ms；
        // 等不到就按 20 字节分片继续，不再空等。
        var maxWrite = peripheral.maximumWriteValueLength(for: .withResponse)
        var mtuWaited = 0
        while maxWrite <= 20, mtuWaited < 12 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard generation == connectionGeneration else { return false }
            maxWrite = peripheral.maximumWriteValueLength(for: .withResponse)
            mtuWaited += 1
        }
        // Android 的 MTU 是「ATT 头部 + 有效载荷」，这里反推出等效 MTU 供分片函数复用
        let mtu = max(23, maxWrite + 3)
        var allWritten = true
        for chunk in BleProtocol.chunks(frame: frame, mtu: mtu) {
            guard generation == connectionGeneration, target?.identifier == peripheral.identifier,
                  writeCharacteristic == characteristic else { return false }
            var written = false
            for _ in 0..<5 where !written {
                written = await writeChunk(Data(chunk), to: characteristic, on: peripheral)
                guard generation == connectionGeneration else { return false }
                if !written {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }
            }
            // 与 Android 一致：某一片重试仍失败只记下来，剩余分片照旧写完再返回失败，
            // 不中途放弃（中途断掉车锁收到的帧更残）。
            if !written { allWritten = false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return allWritten
    }

    private func writeChunk(_ data: Data, to characteristic: CBCharacteristic,
                            on peripheral: CBPeripheral) async -> Bool {
        guard target?.identifier == peripheral.identifier, writeCharacteristic == characteristic else {
            return false
        }
        let token = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            writeContinuations[token] = continuation
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                if let pending = self.writeContinuations.removeValue(forKey: token) {
                    // 与 Android 一致：单片写超时只返回 false 交给外层重试，不断开连接
                    pending.resume(returning: false)
                }
            }
        }
    }

    /// 车锁回包串，btupload 时使用
    var joinedFrames: String {
        BleProtocol.joinedFrames(frames)
    }

    func clearFrames() {
        frames.removeAll()
    }

    private func finishConnectionIfPossible(_ peripheral: CBPeripheral) {
        guard target?.identifier == peripheral.identifier,
              writeCharacteristic != nil,
              // 与 Android 一致：任意一路通知特征开启成功即可视为连接完成
              !notifyingCharacteristics.isEmpty,
              let pending = connectContinuation else { return }
        connectContinuation = nil
        connectAttempt = nil
        connectedBikeNo = targetBikeNo
        rememberPeripheral(peripheral, bikeNo: targetBikeNo)
        // 上一连接的回调在断连、重连和服务发现期间已经有机会排空；不能把旧配额带进本次首次写入。
        lateWriteCallbacksToDiscard = 0
        stopScan()
        // 与 Android 一致：订阅已由回调确认，再等 60ms 让协议栈落定后放行写帧
        let generation = connectionGeneration
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 60_000_000)
            pending.resume(returning: generation == self.connectionGeneration)
        }
    }

    func refreshBatteries() {
        var refreshed = devices
        for index in refreshed.indices {
            refreshed[index].battery = batteryProvider?(refreshed[index].bikeNo) ?? -1
        }
        if refreshed != devices { devices = refreshed }
    }

    private func upsert(from advertisement: BikeAdvertisement.Result, name: String,
                        peripheral: CBPeripheral, rssi: Int) {
        let now = Date()
        let battery = batteryProvider?(advertisement.bikeNo) ?? -1
        if let index = devices.firstIndex(where: { $0.bikeNo == advertisement.bikeNo }) {
            let samePeripheral = devices[index].id == peripheral.identifier
            devices[index].id = peripheral.identifier
            devices[index].rssi = samePeripheral ? (devices[index].rssi + rssi * 3) / 4 : rssi
            devices[index].lastSeen = now
            devices[index].name = name.isEmpty ? devices[index].name : name
            devices[index].battery = battery
            if !advertisement.mac.isEmpty { devices[index].mac = advertisement.mac }
        } else {
            devices.append(LockDevice(
                id: peripheral.identifier,
                bikeNo: advertisement.bikeNo,
                brand: advertisement.brand,
                name: name,
                rssi: rssi,
                battery: battery,
                lastSeen: now,
                mac: advertisement.mac
            ))
        }
        onObserved?(advertisement.bikeNo, advertisement.mac)
        refreshDevices(now: now)
    }

    /// 沿用上次的展示顺序，只有相邻两台 RSSI 相差至少 4 dBm 才换位。
    private func refreshDevices(now: Date = Date()) {
        let fresh = devices.filter { now.timeIntervalSince($0.lastSeen) <= 10 }
        var byBikeNo: [String: LockDevice] = [:]
        for device in fresh { byBikeNo[device.bikeNo] = device }

        deviceOrder.removeAll { byBikeNo[$0] == nil }
        for device in fresh where !deviceOrder.contains(device.bikeNo) {
            let position = deviceOrder.firstIndex { bikeNo in
                guard let other = byBikeNo[bikeNo] else { return false }
                return device.rssi > other.rssi
            } ?? deviceOrder.count
            deviceOrder.insert(device.bikeNo, at: position)
        }

        var index = 1
        while index < deviceOrder.count {
            guard let current = byBikeNo[deviceOrder[index]],
                  let previous = byBikeNo[deviceOrder[index - 1]] else {
                index += 1
                continue
            }
            if current.rssi - previous.rssi >= 4 {
                deviceOrder.swapAt(index, index - 1)
                index = max(1, index - 1)
            } else {
                index += 1
            }
        }

        let sorted = deviceOrder.compactMap { byBikeNo[$0] }
        if sorted != devices { devices = sorted }
        let status = devices.isEmpty ? "正在扫描附近车锁…" : "扫描中 · 已发现 \(devices.count) 台车锁"
        if scanStatus != status { scanStatus = status }
    }
}

// MARK: - CBCentralManagerDelegate

extension BikeLock: CBCentralManagerDelegate {

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.bluetoothReady = central.state == .poweredOn
            if self.bluetoothReady {
                // 只在面板或连接流程明确要求扫描时恢复，避免启动后就常驻扫描。
                if self.scanRequested { self.startScan() }
            } else {
                self.haltScan()
                self.disconnect()
                self.scanStatus = self.bluetoothStateMessage
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let manufacturer = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let serviceData = (advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data])?
            .map { $0.value } ?? []
        let parsed = BikeAdvertisement.parse(
            name: name,
            manufacturerData: manufacturer.map { [$0] } ?? [],
            serviceData: serviceData
        )
        guard let advertisement = parsed else { return }
        Task { @MainActor in
            var advertisement = advertisement
            // 与 Android BleDialog:438-448 一致：广播里解不出编号（A310 等新锁）时，
            // 用服务端车辆列表下发的 MAC→车号补全；仍补不出就不展示。
            if advertisement.bikeNo.isEmpty, !advertisement.mac.isEmpty,
               let resolved = self.serverBikeNoByMac[advertisement.mac.uppercased()],
               !resolved.isEmpty {
                advertisement.bikeNo = resolved
            }
            guard !advertisement.bikeNo.isEmpty else { return }
            // 与 Android macOwnerMismatch 一致：广播内嵌 MAC 已归属别的车号，这条广播不认
            if !advertisement.mac.isEmpty,
               self.macOwnerConflict?(advertisement.bikeNo, advertisement.mac) == true {
                self.onLog?("蓝牙：广播 \(advertisement.bikeNo) 的内嵌 MAC \(advertisement.mac) 已归属其他车号，已丢弃")
                return
            }
            // 与 Android macEquals(内嵌 MAC, 设备自身 MAC) 等价的绑定校验
            guard self.advertisementTrusted(advertisement, peripheral: peripheral) else {
                self.onLog?("蓝牙：\(advertisement.bikeNo) 的广播与外设绑定不一致，已丢弃")
                return
            }
            self.peripheralCache[peripheral.identifier] = peripheral
            if self.missBikeNo == advertisement.bikeNo { self.missBikeNo = "" }
            self.upsert(from: advertisement, name: name, peripheral: peripheral, rssi: RSSI.intValue)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // FEE0/FDE0 是特征而不是服务；先发现全部服务，再逐项匹配特征 UUID。
        peripheral.discoverServices(nil)
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            guard self.target?.identifier == peripheral.identifier else { return }
            self.connectAttempt = nil
            self.connectContinuation?.resume(returning: false)
            self.connectContinuation = nil
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            // 异常断连也要使本代连接失效并清空 target；迟到的服务发现回调不能重新写回特征。
            guard self.target?.identifier == peripheral.identifier else { return }
            self.disconnect()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BikeLock: CBPeripheralDelegate {

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for service in peripheral.services ?? [] {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        for characteristic in service.characteristics ?? [] {
            let uuid = characteristic.uuid.uuidString.lowercased()
            switch uuid {
            case BleProtocol.writeCharacteristic, BleProtocol.writeCharacteristicB:
                let hasWrite = characteristic.properties.contains(.write)
                if hasWrite {
                    Task { @MainActor in
                        guard self.target?.identifier == peripheral.identifier else { return }
                        // 与 Android 一致：优先 FEE0，找不到才使用 FDE0。
                        if uuid == BleProtocol.writeCharacteristic || self.writeCharacteristic == nil {
                            self.writeCharacteristic = characteristic
                        }
                    }
                }
            case BleProtocol.notifyCharacteristic, BleProtocol.notifyCharacteristicB:
                peripheral.setNotifyValue(true, for: characteristic)
            default:
                break
            }
        }
        Task { @MainActor in self.finishConnectionIfPossible(peripheral) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        Task { @MainActor in
            guard self.target?.identifier == peripheral.identifier else { return }
            let uuid = characteristic.uuid.uuidString.lowercased()
            if error == nil, characteristic.isNotifying {
                self.notifyingCharacteristics.insert(uuid)
            } else {
                self.notifyingCharacteristics.remove(uuid)
            }
            self.finishConnectionIfPossible(peripheral)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        let uuid = characteristic.uuid.uuidString.lowercased()
        guard uuid == BleProtocol.notifyCharacteristic || uuid == BleProtocol.notifyCharacteristicB,
              let data = characteristic.value, !data.isEmpty else { return }
        let text = BleProtocol.notificationText([UInt8](data))
        Task { @MainActor in
            guard self.target?.identifier == peripheral.identifier else { return }
            // 与 Android 一致：两路通知特征的回包都收，且不做条数截断
            self.frames.append(text)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        Task { @MainActor in
            guard self.target?.identifier == peripheral.identifier,
                  self.writeCharacteristic == characteristic else { return }
            if self.lateWriteCallbacksToDiscard > 0 {
                self.lateWriteCallbacksToDiscard -= 1
                return
            }
            guard let key = self.writeContinuations.keys.first else { return }
            if let pending = self.writeContinuations.removeValue(forKey: key) {
                pending.resume(returning: error == nil)
            }
        }
    }
}
