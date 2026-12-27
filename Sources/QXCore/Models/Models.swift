import Foundation

/// 地图上的车辆点（对应 Android MapHelper.BikePin）
public struct BikePin: Identifiable, Hashable {
    public var distId: String = ""
    public var bikeNo: String = ""
    public var lat: Double = 0
    public var lng: Double = 0
    /// 电量百分比，-1 表示未知
    public var battery: Int = -1
    /// batteryDisplayFlag，-1 表示未知
    public var batteryFlag: Int = -1
    /// 剩余续航（km），-1 表示未知
    public var remainMileage: Double = -1
    public var count: Int = 1
    public var mac: String = ""
    public var serverDistance: String = ""

    public var id: String { distId }

    public init() {}
}

public struct GeoPoint: Hashable {
    public var lat: Double
    public var lng: Double

    public init(lat: Double, lng: Double) {
        self.lat = lat
        self.lng = lng
    }
}

public enum BikeInventoryLogic {
    /// 完整采样后，只移除采样范围内且本轮未出现的车辆，保留屏外缓存。
    public static func removingStale(_ inventory: [String: BikePin], observedIds: Set<String>,
                                     samplePoints: [GeoPoint]) -> [String: BikePin] {
        guard let first = samplePoints.first else { return inventory }
        var minLat = first.lat, maxLat = first.lat
        var minLng = first.lng, maxLng = first.lng
        for point in samplePoints.dropFirst() {
            minLat = min(minLat, point.lat)
            maxLat = max(maxLat, point.lat)
            minLng = min(minLng, point.lng)
            maxLng = max(maxLng, point.lng)
        }
        return inventory.filter { id, bike in
            if observedIds.contains(id) { return true }
            let inside = bike.lat >= minLat && bike.lat <= maxLat
                && bike.lng >= minLng && bike.lng <= maxLng
            return !inside
        }
    }
}

/// 电子围栏（对应 Android MapHelper.Fence）
public struct Fence: Identifiable, Hashable {
    public var id: String = ""
    /// 1=常规围栏（含禁停区），2=还车停车点
    public var type: Int = 0
    public var points: [GeoPoint] = []
    /// 外接矩形尺寸（米）
    public var sizeH: Int = 0
    public var sizeW: Int = 0

    public init() {}
}

/// 计费规则：起步价、起步分钟、超时单价、超时单位分钟
public struct Pricing {
    public var startPay: Double = 1.5
    public var startMinutes: Double = 10
    public var overPrice: Double = 1.0
    public var overUnitMinutes: Double = 10

    public init() {}
}

/// 骑行订单状态（getridestate / riding status 的常用字段）
public struct RideState: Hashable {
    public var orderId: String = ""
    public var bikeId: String = ""
    public var bikeNo: String = ""
    public var startedAt: Double = 0
    public var endedAt: Double = 0
    public var fee: Double = 0
    public var status: String = ""

    public init() {}

    /// 直接切换到另一订单时不能继承旧车；本地待确认开锁仍保留扫码车号。
    public func resolvedBikeIdentity(previousOrder: String, previousBikeId: String,
                                     previousBikeNo: String) -> (bikeId: String, bikeNo: String) {
        let preservePrevious = previousOrder.isEmpty || previousOrder == orderId
        var resolvedId = preservePrevious ? previousBikeId : ""
        var resolvedNo = preservePrevious ? previousBikeNo : ""
        if !bikeId.isEmpty { resolvedId = bikeId }
        if !bikeNo.isEmpty {
            resolvedNo = bikeNo
        } else if resolvedNo.isEmpty {
            resolvedNo = resolvedId
        }
        return (resolvedId, resolvedNo)
    }
}

/// 账单条目
public struct Bill: Identifiable, Hashable, Codable {
    public var orderId: String = ""
    public var bikeNo: String = ""
    public var startTime: String = ""
    public var endTime: String = ""
    public var durationSeconds: Double = 0
    /// 应付金额（元）
    public var fee: Double = 0
    public var distanceMeters: Double = 0
    /// 实付与抵扣合计（元）
    public var actualPay: Double = 0
    public var desc: String = ""
    public var paid: Bool = false
    public var settling: Bool = false
    public var estimated: Bool = false
    public var payUrl: String = ""
    public var startMs: Double = 0
    public var endMs: Double = 0

    public var id: String { orderId }
    /// 未付金额（元）；半分以内视为已付清。
    public var due: Double {
        if paid { return 0 }
        let value = fee - actualPay
        return value > 0.005 + 1e-12 ? value : 0
    }

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case orderId, bikeNo, startTime, endTime, durationSeconds, fee, distanceMeters
        case actualPay, desc, paid, settling, estimated, payUrl, startMs, endMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        orderId = try container.decodeIfPresent(String.self, forKey: .orderId) ?? ""
        bikeNo = try container.decodeIfPresent(String.self, forKey: .bikeNo) ?? ""
        startTime = try container.decodeIfPresent(String.self, forKey: .startTime) ?? ""
        endTime = try container.decodeIfPresent(String.self, forKey: .endTime) ?? ""
        durationSeconds = try container.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        fee = try container.decodeIfPresent(Double.self, forKey: .fee) ?? 0
        distanceMeters = try container.decodeIfPresent(Double.self, forKey: .distanceMeters) ?? 0
        actualPay = try container.decodeIfPresent(Double.self, forKey: .actualPay) ?? 0
        desc = try container.decodeIfPresent(String.self, forKey: .desc) ?? ""
        paid = try container.decodeIfPresent(Bool.self, forKey: .paid) ?? false
        settling = try container.decodeIfPresent(Bool.self, forKey: .settling) ?? false
        estimated = try container.decodeIfPresent(Bool.self, forKey: .estimated) ?? false
        payUrl = try container.decodeIfPresent(String.self, forKey: .payUrl) ?? ""
        startMs = try container.decodeIfPresent(Double.self, forKey: .startMs) ?? 0
        endMs = try container.decodeIfPresent(Double.self, forKey: .endMs) ?? 0
    }
}
