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
        if written.contains(line) { return false }
        merge(bike: bike, mac: value)
        written.insert(line)
        append([line], fileName: BleMapStore.mapFileName)
        return true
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
        var changed = false
        if !written.contains(line) {
            merge(bike: bike, mac: value)
            written.insert(line)
            append([line], fileName: BleMapStore.mapFileName)
            changed = true
        }
        if !bike.isEmpty { seenBikes.insert(bike) }
        if !value.isEmpty { seenMacs.insert(value) }
        if seenWritten.insert(line).inserted {
            append([line], fileName: BleMapStore.seenFileName)
        }
        return changed
    }

    /// 合并云端下发的记录，返回新增的完整记录条数
    @discardableResult
    public func mergeCloud(_ lines: [String]) -> Int {
        lock.lock(); defer { lock.unlock() }
        load()
        if lines.isEmpty { return 0 }
        var forMap: [String] = []
        var forSeen: [String] = []
        var added = 0
        for raw in lines {
            guard let index = raw.firstIndex(of: "|") else { continue }
            let bike = BleMapStore.normBike(String(raw[raw.startIndex..<index]))
            let mac = BleMapStore.normMac(String(raw[raw.index(after: index)...]))
            guard !bike.isEmpty, !mac.isEmpty else { continue }
            // 本机已有地址时保留本机记录，云端只补齐没见过或没解出 MAC 的车辆
            let localMac = byBike[bike] ?? ""
            let mapChanged = localMac.isEmpty
            if mapChanged { merge(bike: bike, mac: mac) }
            seenBikes.insert(bike)
            seenMacs.insert(mac)
            let line = "\(bike)|\(mac)"
            if seenWritten.insert(line).inserted {
                forSeen.append(line)
                added += 1
            }
            if mapChanged && written.insert(line).inserted {
                forMap.append(line)
            }
        }
        append(forMap, fileName: BleMapStore.mapFileName)
        append(forSeen, fileName: BleMapStore.seenFileName)
        return added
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

    /// 空值不覆盖已有值，非空值覆盖旧值
    private func merge(bike: String, mac: String) {
        if bike.isEmpty && mac.isEmpty { return }
        if !bike.isEmpty {
            let old = byBike[bike] ?? ""
            if old.isEmpty || !mac.isEmpty { byBike[bike] = mac }
        }
        if !mac.isEmpty {
            let old = byMac[mac] ?? ""
            if old.isEmpty || !bike.isEmpty { byMac[mac] = bike }
        }
    }

    private func append(_ lines: [String], fileName: String) {
        guard !lines.isEmpty else { return }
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
        } catch {
            // 落盘失败不影响内存映射，下次启动会重新累积
        }
    }

    static func normBike(_ value: String?) -> String {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return "" }
        if raw.isEmpty || raw.lowercased() == "null" { return "" }
        guard raw.count >= 6, raw.count <= 14, raw.allSatisfy({ $0.isNumber }) else { return "" }
        return raw
    }

    static func normMac(_ value: String?) -> String {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return "" }
        let hex = String(raw.uppercased().filter { $0.isHexDigit })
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
