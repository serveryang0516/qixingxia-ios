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
}

/// 账单条目
public struct Bill: Identifiable, Hashable {
    public var orderId: String = ""
    public var bikeNo: String = ""
    public var startTime: String = ""
    public var endTime: String = ""
    public var durationSeconds: Double = 0
    public var fee: Double = 0
    public var distanceMeters: Double = 0

    public var id: String { orderId }

    public init() {}
}
