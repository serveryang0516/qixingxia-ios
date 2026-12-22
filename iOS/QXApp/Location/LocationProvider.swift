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

    private let manager = CLLocationManager()
    private var compassActive = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 3
        manager.headingFilter = 2
        manager.allowsBackgroundLocationUpdates = false
    }

    func start() {
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            denied = true
        default:
            manager.startUpdatingLocation()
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
        }
    }

    /// 上报接口用的字符串坐标（保留 6 位）
    var latText: String { text(gcj?.lat) }
    var lngText: String { text(gcj?.lng) }

    private func text(_ value: Double?) -> String {
        guard let value else { return "" }
        return String(format: "%.6f", value)
    }
}

extension LocationProvider: CLLocationManagerDelegate {

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.denied = status == .denied || status == .restricted
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                manager.startUpdatingLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        let coordinate = latest.coordinate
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
        // 定位失败时保持上一次坐标，界面上给出提示即可
    }
}
