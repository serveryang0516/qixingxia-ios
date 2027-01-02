import Foundation

/// 从 BLE 广播里解出美团 / 哈啰车号（对应 Android BleDialog 的广播解析）。
///
/// 与 Android 的一处必要差异：CoreBluetooth 不向 App 暴露外设 MAC 地址，
/// 所以原来靠「厂商数据里内嵌 MAC 与扫描地址比对」的那一步无法执行，
/// 这里改为「结构完整 + 编号合法」双重校验，其余解析顺序保持一致。
enum BikeAdvertisement {

    struct Result {
        var bikeNo: String
        /// 美团 / 哈啰
        var brand: String
        /// 广播厂商数据里内嵌的车锁 MAC（AA:BB:CC:DD:EE:FF），拿不到为空。
        /// iOS 读不到「设备本机 MAC」，但这一段内嵌 MAC 可以完整读出来，
        /// 用来做 Android byMac 命中与归属于别的车号时的拒绝。
        var mac: String
    }

    /// manufacturerData：CBAdvertisementDataManufacturerDataKey 的值，前 2 字节为小端公司 ID
    static func parse(name: String?, manufacturerData: [Data], serviceData: [Data]) -> Result? {
        // 哈啰：名字 "HB" + 10 位数字
        if let deviceName = name, deviceName.count == 12, deviceName.hasPrefix("HB") {
            let digits = deviceName.dropFirst(2)
            if String(digits).isASCIIDigits {
                return Result(bikeNo: String(digits), brand: "哈啰", mac: "")
            }
        }

        for raw in manufacturerData {
            guard raw.count >= 2 else { continue }
            let cid = Int(raw[raw.startIndex]) | (Int(raw[raw.index(after: raw.startIndex)]) << 8)
            let payload = [UInt8](raw.dropFirst(2))
            // 完整结构：02 ?? MAC[6] ID[5] 03 00 00
            if let id = decodeMeituanMSD(cid: cid, payload: payload) {
                return Result(bikeNo: id, brand: "美团", mac: embeddedMac(payload))
            }
            if isMeituanCompanyId(cid), let id = findLoose81(payload) {
                return Result(bikeNo: id, brand: "美团", mac: embeddedMac(payload))
            }
        }

        // 与 Android BleDialog:421-422 一致：Service Data、设备名这两步兜底只对
        // 「像美团 / 哈啰的广播」生效，避免把别的蓝牙设备的字节误解析成车号。
        let helloName = (name ?? "").hasPrefix("HB")
        if !helloName, isMeituanOrHello(name: name, manufacturerData: manufacturerData) {
            for data in serviceData {
                if let id = findLoose81([UInt8](data)) {
                    return Result(bikeNo: id, brand: "美团", mac: "")
                }
            }
            if let deviceName = name, !deviceName.isEmpty,
               let id = findLoose81([UInt8](deviceName.utf8)) {
                return Result(bikeNo: id, brand: "美团", mac: "")
            }
        }
        // 与 Android BleDialog:438-448 一致：广播里解不出编号（A310 等新锁）时先交出内嵌 MAC，
        // 由 BikeLock 用服务端「MAC → 车号」补全；仍补不出就不展示。
        for raw in manufacturerData {
            guard raw.count >= 2 else { continue }
            let cid = Int(raw[raw.startIndex]) | (Int(raw[raw.index(after: raw.startIndex)]) << 8)
            guard isMeituanCompanyId(cid) else { continue }
            let mac = embeddedMac([UInt8](raw.dropFirst(2)))
            if !mac.isEmpty { return Result(bikeNo: "", brand: "美团", mac: mac) }
        }
        return nil
    }

    /// 与 Android BleDialog.isMeituanOrHello 一致：
    /// 名字里带 mobike/meituan/mtbike、是 HB+10 位数字，或厂商数据里出现美团公司 ID。
    private static func isMeituanOrHello(name: String?, manufacturerData: [Data]) -> Bool {
        if let name {
            let lower = name.lowercased()
            if lower.contains("mobike") || lower.contains("meituan") || lower.contains("mtbike") {
                return true
            }
            if name.count == 12, name.hasPrefix("HB"), String(name.dropFirst(2)).isASCIIDigits {
                return true
            }
        }
        for raw in manufacturerData {
            guard raw.count >= 2 else { continue }
            let cid = Int(raw[raw.startIndex]) | (Int(raw[raw.index(after: raw.startIndex)]) << 8)
            if isMeituanCompanyId(cid) { return true }
        }
        return false
    }

    // MARK: - 结构解析

    /// 厂商数据里第 2~7 字节就是车锁 MAC，格式与 Android macEquals 比对的一致（AA:BB:…:FF）
    private static func embeddedMac(_ payload: [UInt8]) -> String {
        guard payload.count >= 8 else { return "" }
        return (2..<8).map { String(format: "%02X", payload[$0]) }.joined(separator: ":")
    }

    private static func decodeMeituanMSD(cid: Int, payload: [UInt8]) -> String? {
        guard payload.count >= 16,
              payload[0] == 0x02,
              payload[13] == 0x03,
              payload[14] == 0x00,
              payload[15] == 0x00 else { return nil }
        // 除 0x04B3 外，其余批次的 BCD 字节整体偏移了 cid 的低字节
        let delta = cid == 0x04B3 ? 0x00 : (cid & 0xFF)
        if let id = bcd5d(payload, offset: 8, delta: delta), isMeituanBikeId(id) {
            return id
        }
        if let id = bcd5d(payload, offset: 8, delta: 0x00), isMeituanBikeId(id) {
            return id
        }
        return nil
    }

    /// 5 字节 BCD → 10 位十进制，逐字节减去偏移
    private static func bcd5d(_ bytes: [UInt8], offset: Int, delta: Int) -> String? {
        guard offset + 5 <= bytes.count else { return nil }
        var out = ""
        for index in 0..<5 {
            let value = (Int(bytes[offset + index]) - delta) & 0xFF
            out.append(Character(UnicodeScalar(UInt8(ascii: "0") + UInt8((value >> 4) & 0x0F))))
            out.append(Character(UnicodeScalar(UInt8(ascii: "0") + UInt8(value & 0x0F))))
        }
        return out
    }

    /// 先按 81 + 4 字节 BCD 找，再在整段数据里找 ASCII / BCD 形式的 81 开头编号
    private static func findLoose81(_ data: [UInt8]) -> String? {
        if let strict = findBcd81(data) { return strict }
        guard data.count >= 10 else { return nil }

        // ASCII 形式
        for offset in 0...(data.count - 10) {
            guard data[offset] == UInt8(ascii: "8"), data[offset + 1] == UInt8(ascii: "1") else { continue }
            var ok = true
            for i in 2..<10 where !(data[offset + i] >= UInt8(ascii: "0") && data[offset + i] <= UInt8(ascii: "9")) {
                ok = false
                break
            }
            if ok, let text = String(bytes: data[offset..<(offset + 10)], encoding: .utf8),
               isMeituanBikeId(text) {
                return text
            }
        }

        // BCD 形式：按半字节展开后再找
        var nibbles = ""
        for byte in data {
            nibbles.append(Character(UnicodeScalar(UInt8(ascii: "0") + (byte >> 4))))
            nibbles.append(Character(UnicodeScalar(UInt8(ascii: "0") + (byte & 0x0F))))
        }
        let chars = Array(nibbles)
        guard chars.count >= 10 else { return nil }
        for offset in 0...(chars.count - 10) {
            guard chars[offset] == "8", chars[offset + 1] == "1" else { continue }
            var ok = true
            for i in 2..<10 where !(chars[offset + i] >= "0" && chars[offset + i] <= "9") {
                ok = false
                break
            }
            if ok {
                let id = String(chars[offset..<(offset + 10)])
                if isMeituanBikeId(id) { return id }
            }
        }
        return nil
    }

    /// 81 开头 + 后 4 字节 BCD
    private static func findBcd81(_ data: [UInt8]) -> String? {
        guard data.count >= 5 else { return nil }
        for offset in 0...(data.count - 5) {
            guard data[offset] == 0x81 else { continue }
            var id = "81"
            var valid = true
            for index in 1..<5 {
                let high = Int(data[offset + index] >> 4)
                let low = Int(data[offset + index] & 0x0F)
                if high > 9 || low > 9 { valid = false; break }
                id.append(String(high))
                id.append(String(low))
            }
            if valid, isMeituanBikeId(id) { return id }
        }
        return nil
    }

    private static func isMeituanBikeId(_ value: String?) -> Bool {
        guard let text = value, text.count == 10, text.hasPrefix("8") else { return false }
        return text.isASCIIDigits
    }

    private static func isMeituanCompanyId(_ cid: Int) -> Bool {
        [0x04B3, 0x0022, 0x002B, 0x0036, 0x0045, 0x0049, 0x0054, 0x0069, 0x0021].contains(cid)
    }
}
