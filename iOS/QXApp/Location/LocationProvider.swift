import Foundation
import CoreLocation

/// 定位：手机给 WGS-84，地图要 GCJ-02。
@MainActor
final class LocationProvider: NSObject, ObservableObject {

    @Published private(set) var coordinate: CLLocationCoordinate2D?
    @Published private(set) var gcj: GeoPoint?
    @Published private(set) var accuracy: Double = -1
    @Published private(set) var heading: Double?
    @Published private(set) var denied = false
    /// 与 Android 罗盘提示一致：不可用/启动失败时由 AppModel 消费后写进状态行
    @Published var compassNotice: String = ""

    private let manager = CLLocationManager()
    private var compassActive = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 10
        manager.headingFilter = 2
        // 与 Android 前台服务常驻定位一致：声明了 location 后台模式后允许后台继续定位
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
    }

    func start() {
        switch manager.authorizationStatus {
        case .notDetermined:
            // 与 Android 一致：需要在后台继续定位，先要 Always 授权（系统会先弹一次「使用期间」）
            manager.requestAlwaysAuthorization()
        case .denied, .restricted:
            markDenied()
        default:
            // 用户在系统设置里重新授权后，回到 App 时不能继续保留旧的 denied 状态。
            denied = false
            manager.startUpdatingLocation()
            if compassActive, CLLocationManager.headingAvailable() {
                manager.startUpdatingHeading()
            }
        }
    }

    func stop() {
        manager.stopUpdatingLocation()
        manager.stopUpdatingHeading()
    }

    func setCompassActive(_ active: Bool) {
        compassActive = active
        guard active else {
            manager.stopUpdatingHeading()
            return
        }
        if CLLocationManager.headingAvailable() {
            manager.startUpdatingHeading()
        } else {
            compassNotice = "当前设备不支持罗盘"
        }
    }

    /// 省电：有进行中订单时用最高精度、3 米距离过滤（跟随地图、还车判定都要实时位置）；
    /// 空闲时降到十米精度、10 米过滤，避免站着不动也持续唤醒 GPS、每秒把主界面刷一遍。
    func setRiding(_ riding: Bool) {
        manager.desiredAccuracy = riding ? kCLLocationAccuracyBest : kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = riding ? 3 : 10
    }

    /// 上报接口用的字符串坐标（保留 6 位）
    var latText: String { text(gcj?.lat) }
    var lngText: String { text(gcj?.lng) }

    private func text(_ value: Double?) -> String {
        guard let value else { return "" }
        return String(format: "%.6f", value)
    }

    private func markDenied() {
        denied = true
        manager.stopUpdatingLocation()
        manager.stopUpdatingHeading()
        coordinate = nil
        gcj = nil
        accuracy = -1
        heading = nil
    }
}

extension LocationProvider: CLLocationManagerDelegate {

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            if status == .denied || status == .restricted {
                self.markDenied()
            } else {
                self.denied = false
            }
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                manager.startUpdatingLocation()
                if self.compassActive, CLLocationManager.headingAvailable() {
                    manager.startUpdatingHeading()
                }
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        let coordinate = latest.coordinate
        // 与 Android 一致：忽略无效坐标、300 米以上粗定位和超过 2 分钟的缓存点。
        guard CLLocationCoordinate2DIsValid(coordinate),
              latest.horizontalAccuracy >= 0,
              latest.horizontalAccuracy <= 300,
              abs(latest.timestamp.timeIntervalSinceNow) <= 120 else { return }
        let converted = CoordConvert.wgs2gcj(lat: coordinate.latitude, lng: coordinate.longitude)
        Task { @MainActor in
            self.coordinate = coordinate
            self.gcj = converted
            self.accuracy = latest.horizontalAccuracy
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let value = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in self.heading = value }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 权限被关掉时系统不再回调授权变化，只能从这里拿到 denied，否则界面会一直显示“等待定位”。
        let code = (error as? CLError)?.code
        let isDenied = code == .denied
        let headingFailed = code == .headingFailure
        Task { @MainActor in
            if isDenied {
                self.markDenied()
            } else if headingFailed, self.compassActive {
                self.compassNotice = "罗盘启动失败"
            }
        }
    }
}
