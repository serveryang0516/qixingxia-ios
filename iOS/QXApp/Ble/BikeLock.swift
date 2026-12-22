import Foundation
import CoreBluetooth
import QXCore

/// 车锁 BLE 通道（对应 Android BikeBle）。
///
/// iOS 与 Android 的硬性差异：
/// 1. 拿不到外设 MAC，只能用 CBPeripheral.identifier 标识设备，按广播里的车号匹配；
/// 2. 没有 requestMtu，ATT MTU 由系统协商，写分片用 maximumWriteValueLength(for:) 反推；
/// 3. 订阅通知用 setNotifyValue，不需要（也不允许）手动写 CCCD。
@MainActor
final class BikeLock: NSObject, ObservableObject {

    struct LockDevice: Identifiable, Equatable {
        let id: UUID
        var bikeNo: String
        var brand: String
        var name: String
        var rssi: Int
        var lastSeen: Date
    }

    @Published private(set) var devices: [LockDevice] = []
    @Published private(set) var bluetoothReady = false
    @Published private(set) var connectedBikeNo: String = ""
    @Published private(set) var frames: [String] = []

    private var central: CBCentralManager!
    private var scanTimer: Timer?
    private var stopTimer: Timer?
    private var target: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristics: [CBCharacteristic] = []
    private var connectContinuation: CheckedContinuation<Bool, Never>?
    private var writeContinuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private let serviceUUIDs = [
        CBUUID(string: BleProtocol.writeCharacteristic),
        CBUUID(string: BleProtocol.writeCharacteristicB)
    ]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - 扫描

    func startScan() {
        guard bluetoothReady else { return }
        devices.removeAll()
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        // iOS 长时间扫描会被系统降频，与 Android 一样每 20 秒滚动重启一次
        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.restartScan() }
        }
    }

    func stopScan() {
        scanTimer?.invalidate()
        scanTimer = nil
        stopTimer?.invalidate()
        stopTimer = nil
        central.stopScan()
    }

    private func restartScan() {
        guard bluetoothReady else { return }
        central.stopScan()
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    /// 按车号找锁并连接；超时返回 false
    func connect(bikeNo: String, timeout: TimeInterval = 12) async -> Bool {
        if let device = devices.first(where: { $0.bikeNo == bikeNo }),
           let peripheral = central.retrievePeripherals(withIdentifiers: [device.id]).first {
            return await connect(peripheral: peripheral, timeout: timeout)
        }
        startScan()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let device = devices.first(where: { $0.bikeNo == bikeNo }),
               let peripheral = central.retrievePeripherals(withIdentifiers: [device.id]).first {
                return await connect(peripheral: peripheral, timeout: 10)
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }

    func connect(peripheral: CBPeripheral, timeout: TimeInterval) async -> Bool {
        disconnect()
        target = peripheral
        peripheral.delegate = self
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            connectContinuation = continuation
            central.connect(peripheral, options: nil)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if let pending = self.connectContinuation {
                    self.connectContinuation = nil
                    pending.resume(returning: false)
                }
            }
        }
        return result
    }

    func disconnect() {
        if let peripheral = target {
            central.cancelPeripheralConnection(peripheral)
        }
        target = nil
        writeCharacteristic = nil
        notifyCharacteristics = []
        connectedBikeNo = ""
    }

    /// 写入关锁/开锁帧：`"60" + cmd` 补 'B' 到 120 字节，按可写长度分片
    func write(command: String) async -> Bool {
        guard let peripheral = target, let characteristic = writeCharacteristic,
              let frame = BleProtocol.buildFrame(command: command) else {
            return false
        }
        let maxWrite = peripheral.maximumWriteValueLength(for: .withResponse)
        // Android 的 MTU 是「ATT 头部 + 有效载荷」，这里反推出等效 MTU 供分片函数复用
        let mtu = max(23, maxWrite + 3)
        for chunk in BleProtocol.chunks(frame: frame, mtu: mtu) {
            var written = false
            for _ in 0..<5 where !written {
                written = await writeChunk(Data(chunk), to: characteristic, on: peripheral)
                if !written {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }
            }
            if !written { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    private func writeChunk(_ data: Data, to characteristic: CBCharacteristic,
                            on peripheral: CBPeripheral) async -> Bool {
        let token = UUID()
        let ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            writeContinuations[token] = continuation
            peripheral.writeValue(data, for: characteristic, type: .withResponse)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 800_000_000)
                if let pending = self.writeContinuations.removeValue(forKey: token) {
                    pending.resume(returning: false)
                }
            }
        }
        return ok
    }

    /// 车锁回包串，btupload 时使用
    var joinedFrames: String {
        BleProtocol.joinedFrames(frames)
    }

    func clearFrames() {
        frames.removeAll()
    }

    private func upsert(from advertisement: BikeAdvertisement.Result, name: String,
                        peripheral: CBPeripheral, rssi: Int) {
        let now = Date()
        if let index = devices.firstIndex(where: { $0.bikeNo == advertisement.bikeNo }) {
            devices[index].rssi = (devices[index].rssi + rssi * 3) / 4
            devices[index].lastSeen = now
            devices[index].name = name.isEmpty ? devices[index].name : name
        } else {
            devices.append(LockDevice(
                id: peripheral.identifier,
                bikeNo: advertisement.bikeNo,
                brand: advertisement.brand,
                name: name,
                rssi: rssi,
                lastSeen: now
            ))
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BikeLock: CBCentralManagerDelegate {

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.bluetoothReady = central.state == .poweredOn
            if self.bluetoothReady { self.startScan() }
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
            self.upsert(from: advertisement, name: name, peripheral: peripheral, rssi: RSSI.intValue)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([
            CBUUID(string: BleProtocol.writeCharacteristic),
            CBUUID(string: BleProtocol.writeCharacteristicB)
        ])
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            self.connectContinuation?.resume(returning: false)
            self.connectContinuation = nil
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            self.connectedBikeNo = ""
            self.writeCharacteristic = nil
            self.notifyCharacteristics = []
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
                    || characteristic.properties.contains(.writeWithoutResponse)
                if hasWrite { Task { @MainActor in self.writeCharacteristic = characteristic } }
            case BleProtocol.notifyCharacteristic, BleProtocol.notifyCharacteristicB:
                peripheral.setNotifyValue(true, for: characteristic)
                Task { @MainActor in self.notifyCharacteristics.append(characteristic) }
            default:
                break
            }
        }
        Task { @MainActor in
            // 写特征与通知订阅都就绪后再放行连接
            if self.writeCharacteristic != nil, !self.notifyCharacteristics.isEmpty {
                self.connectedBikeNo = self.devices.first(where: {
                    $0.id == peripheral.identifier
                })?.bikeNo ?? ""
                self.connectContinuation?.resume(returning: true)
                self.connectContinuation = nil
                self.stopScan()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        let text = BleProtocol.notificationText([UInt8](data))
        Task { @MainActor in self.frames.append(text) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        Task { @MainActor in
            guard let key = self.writeContinuations.keys.first else { return }
            if let pending = self.writeContinuations.removeValue(forKey: key) {
                pending.resume(returning: error == nil)
            }
        }
    }
}
