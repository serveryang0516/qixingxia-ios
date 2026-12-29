import Foundation

/// 车号 ↔ 车锁 MAC 的本地映射（对应 Android BleMap）。
/// 两个文件：ble_map.txt 是映射，ble_seen.txt 是「本机真实广播里见过」的证据，
/// 只有见过证据的车才显示蓝牙图标。
public final class BleMapStore {

    public static let mapFileName = "ble_map.txt"
    public static let seenFileName = "ble_seen.txt"

    private let directory: URL
    private let lock = NSLock()

    private var byBike: [String: String] = [:]
    private var byMac: [String: String] = [:]
    private var written: Set<String> = []
    private var seenBikes: Set<String> = []
    private var seenMacs: Set<String> = []
    private var seenWritten: Set<String> = []
    private var loaded = false

    public init(directory: URL) {
        self.directory = directory
    }

    // MARK: - 查询

    public func macOfBike(_ bikeNo: String?) -> String {
        lock.lock(); defer { lock.unlock() }
        load()
        let bike = BleMapStore.normBike(bikeNo)
        guard !bike.isEmpty else { return "" }
        return byBike[bike] ?? ""
    }

    public func bikeOfMac(_ mac: String?) -> String {
        lock.lock(); defer { lock.unlock() }
        load()
        let value = BleMapStore.normMac(mac)
        guard !value.isEmpty else { return "" }
        return byMac[value] ?? ""
    }

    /// 只有真实扫描见过本车编号或 MAC 才返回 true
    public func supports(bikeNo: String?, mac: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        load()
        let bike = BleMapStore.normBike(bikeNo)
        let value = BleMapStore.normMac(mac)
        return (!bike.isEmpty && seenBikes.contains(bike))
            || (!value.isEmpty && seenMacs.contains(value))
    }

    /// 一次性判断一批车号是否已有本机扫描证据。
    /// 地图每帧对上千辆车逐个加锁查询会明显掉帧，这里合并成一次加锁。
    public func supportedBikeNos(_ bikeNos: [String]) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        load()
        var out = Set<String>()
        for bikeNo in bikeNos {
            let bike = BleMapStore.normBike(bikeNo)
            guard !bike.isEmpty else { continue }
            if seenBikes.contains(bike) {
                out.insert(bike)
            } else if let mac = byBike[bike], seenMacs.contains(mac) {
                out.insert(bike)
            }
        }
        return out
    }

    public func seenPairs() -> [String] {
        lock.lock(); defer { lock.unlock() }
        load()
        return seenWritten.filter { line in
            guard let index = line.firstIndex(of: "|") else { return false }
            return index != line.startIndex && line.index(after: index) != line.endIndex
        }
    }

    public func warm() {
        lock.lock(); defer { lock.unlock() }
        load()
    }

    // MARK: - 写入

    @discardableResult
    public func put(bikeNo: String?, mac: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        load()
        let bike = BleMapStore.normBike(bikeNo)
        let value = BleMapStore.normMac(mac)
        if bike.isEmpty && value.isEmpty { return false }
        let line = "\(bike)|\(value)"
        let alreadyWritten = written.contains(line)
        let mappingNeeded = needsMapping(bike: bike, mac: value)
        if alreadyWritten && !mappingNeeded { return false }
        merge(bike: bike, mac: value)
        if mappingNeeded || !alreadyWritten,
           append([line], fileName: BleMapStore.mapFileName) { written.insert(line) }
        return true
    }

    /// 批量写入映射：一次落盘，避免逐条 open/write/close。
    /// 采样一轮可能有上千辆车，逐条写会造成明显卡顿。
    @discardableResult
    public func putMany(_ pairs: [(bikeNo: String, mac: String)]) -> Int {
        lock.lock(); defer { lock.unlock() }
        load()
        var lines: [String] = []
        for pair in pairs {
            let bike = BleMapStore.normBike(pair.bikeNo)
            let value = BleMapStore.normMac(pair.mac)
            if bike.isEmpty || value.isEmpty { continue }
            let line = "\(bike)|\(value)"
            let alreadyWritten = written.contains(line)
            let mappingNeeded = needsMapping(bike: bike, mac: value)
            guard mappingNeeded || !alreadyWritten else { continue }
            merge(bike: bike, mac: value)
            lines.append(line)
        }
        guard !lines.isEmpty, append(lines, fileName: BleMapStore.mapFileName) else { return 0 }
        for line in lines { written.insert(line) }
        return lines.count
    }

    /// 真实扫描命中车锁时调用：除更新映射外，单独记录蓝牙可见证据
    @discardableResult
    public func putObserved(bikeNo: String?, mac: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        load()
        let bike = BleMapStore.normBike(bikeNo)
        let value = BleMapStore.normMac(mac)
        if bike.isEmpty && value.isEmpty { return false }
        let line = "\(bike)|\(value)"
        let alreadyWritten = written.contains(line)
        let mappingNeeded = needsMapping(bike: bike, mac: value)
        let changed = mappingNeeded || !alreadyWritten
        if changed {
            merge(bike: bike, mac: value)
            if mappingNeeded || !alreadyWritten,
               append([line], fileName: BleMapStore.mapFileName) { written.insert(line) }
        }
        if !bike.isEmpty { seenBikes.insert(bike) }
        if !value.isEmpty { seenMacs.insert(value) }
        if !seenWritten.contains(line), append([line], fileName: BleMapStore.seenFileName) {
            seenWritten.insert(line)
        }
        return changed
    }

    /// 合并云端下发的地址映射，返回新增的完整记录条数。
    /// 与 Android BleMap.mergeCloud 一致：云端记录同时写入 ble_map 与 ble_seen，
    /// 本次进程内选车、连接和蓝牙图标立即生效；本机已有地址时保留本机记录。
    @discardableResult
    public func mergeCloud(_ lines: [String]) -> Int {
        lock.lock(); defer { lock.unlock() }
        load()
        if lines.isEmpty { return 0 }
        var forMap: [String] = []
        var forSeen: [String] = []
        for raw in lines {
            guard let index = raw.firstIndex(of: "|") else { continue }
            let bike = BleMapStore.normBike(String(raw[raw.startIndex..<index]))
            let mac = BleMapStore.normMac(String(raw[raw.index(after: index)...]))
            guard !bike.isEmpty, !mac.isEmpty else { continue }
            // 本机已有不同地址时保留本机记录：本机看到的一定不比云端旧，
            // 云端数据主要用于补齐没见过或还没解出 MAC 的车辆。
            let localMac = byBike[bike] ?? ""
            let mapChanged = localMac.isEmpty
            if mapChanged { merge(bike: bike, mac: mac) }
            seenBikes.insert(bike)
            seenMacs.insert(mac)
            let line = "\(bike)|\(mac)"
            if !seenWritten.contains(line) { forSeen.append(line) }
            if mapChanged, !written.contains(line) { forMap.append(line) }
        }
        _ = append(forMap, fileName: BleMapStore.mapFileName)
        written.formUnion(forMap)
        _ = append(forSeen, fileName: BleMapStore.seenFileName)
        seenWritten.formUnion(forSeen)
        return forSeen.count
    }

    // MARK: - 内部

    private func load() {
        if loaded { return }
        loaded = true
        readFile(BleMapStore.mapFileName, isSeen: false)
        readFile(BleMapStore.seenFileName, isSeen: true)
    }

    private func readFile(_ fileName: String, isSeen: Bool) {
        let url = directory.appendingPathComponent(fileName)
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let index = line.firstIndex(of: "|") else { continue }
            let bike = BleMapStore.normBike(String(line[line.startIndex..<index]))
            let mac = BleMapStore.normMac(String(line[line.index(after: index)...]))
            if bike.isEmpty && mac.isEmpty { continue }
            if isSeen {
                if !bike.isEmpty { seenBikes.insert(bike) }
                if !mac.isEmpty { seenMacs.insert(mac) }
                seenWritten.insert("\(bike)|\(mac)")
            } else {
                merge(bike: bike, mac: mac)
                written.insert("\(bike)|\(mac)")
            }
        }
    }

    private func needsMapping(bike: String, mac: String) -> Bool {
        if !bike.isEmpty && !mac.isEmpty {
            return byBike[bike] != mac || byMac[mac] != bike
        }
        if !bike.isEmpty { return byBike[bike] == nil }
        return byMac[mac] == nil
    }

    /// 空值不覆盖已有值；完整新映射会清理失效的反向索引。
    private func merge(bike: String, mac: String) {
        if bike.isEmpty && mac.isEmpty { return }
        if !bike.isEmpty, !mac.isEmpty {
            if let oldMac = byBike[bike], !oldMac.isEmpty, oldMac != mac, byMac[oldMac] == bike {
                byMac.removeValue(forKey: oldMac)
            }
            if let oldBike = byMac[mac], !oldBike.isEmpty, oldBike != bike, byBike[oldBike] == mac {
                byBike.removeValue(forKey: oldBike)
            }
        }
        if !bike.isEmpty {
            let old = byBike[bike] ?? ""
            if old.isEmpty || !mac.isEmpty { byBike[bike] = mac }
        }
        if !mac.isEmpty {
            let old = byMac[mac] ?? ""
            if old.isEmpty || !bike.isEmpty { byMac[mac] = bike }
        }
    }

    private func append(_ lines: [String], fileName: String) -> Bool {
        guard !lines.isEmpty else { return true }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(fileName)
            let text = lines.joined(separator: "\n") + "\n"
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(text.utf8))
            } else {
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            return true
        } catch {
            // 不登记 written，下一次相同记录仍可重试落盘。
            return false
        }
    }

    static func normBike(_ value: String?) -> String {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return "" }
        if raw.isEmpty || raw.lowercased() == "null" { return "" }
        guard raw.count >= 6, raw.count <= 14, raw.isASCIIDigits else { return "" }
        return raw
    }

    static func normMac(_ value: String?) -> String {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return "" }
        if raw.isEmpty || raw.lowercased() == "null" { return "" }
        // 只允许 ASCII 十六进制与常见分隔符，避免夹带其它字符的串被截成 12 位假 MAC。
        let hexSet = Set("0123456789abcdefABCDEF")
        guard raw.allSatisfy({ hexSet.contains($0) || $0 == ":" || $0 == "-" || $0 == " " }) else {
            return ""
        }
        let hex = String(raw.uppercased().filter { hexSet.contains($0) })
        guard hex.count == 12 else { return "" }
        var out: [String] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(String(hex[index..<next]))
            index = next
        }
        return out.joined(separator: ":")
    }
}
