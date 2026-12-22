import Foundation

/// WGS-84 → GCJ-02（高德地图用 GCJ-02，手机 GPS 给 WGS-84）
public enum CoordConvert {

    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    private static func outOfChina(lat: Double, lng: Double) -> Bool {
        lng < 72.004 || lng > 137.8347 || lat < 0.8293 || lat > 55.8271
    }

    private static func transformLat(_ x: Double, _ y: Double) -> Double {
        var r = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y
            + 0.2 * sqrt(abs(x))
        r += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        r += (20.0 * sin(y * Double.pi) + 40.0 * sin(y / 3.0 * Double.pi)) * 2.0 / 3.0
        r += (160.0 * sin(y / 12.0 * Double.pi) + 320 * sin(y * Double.pi / 30.0)) * 2.0 / 3.0
        return r
    }

    private static func transformLng(_ x: Double, _ y: Double) -> Double {
        var r = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y
            + 0.1 * sqrt(abs(x))
        r += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        r += (20.0 * sin(x * Double.pi) + 40.0 * sin(x / 3.0 * Double.pi)) * 2.0 / 3.0
        r += (150.0 * sin(x / 12.0 * Double.pi) + 300.0 * sin(x / 30.0 * Double.pi)) * 2.0 / 3.0
        return r
    }

    public static func wgs2gcj(lat: Double, lng: Double) -> GeoPoint {
        if outOfChina(lat: lat, lng: lng) {
            return GeoPoint(lat: lat, lng: lng)
        }
        var dLat = transformLat(lng - 105.0, lat - 35.0)
        var dLng = transformLng(lng - 105.0, lat - 35.0)
        let radLat = lat / 180.0 * Double.pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * Double.pi)
        dLng = (dLng * 180.0) / (a / sqrtMagic * cos(radLat) * Double.pi)
        return GeoPoint(lat: lat + dLat, lng: lng + dLng)
    }

    /// GCJ-02 → WGS-84，通过迭代消除正向偏移。
    public static func gcj2wgs(lat: Double, lng: Double) -> GeoPoint {
        if outOfChina(lat: lat, lng: lng) {
            return GeoPoint(lat: lat, lng: lng)
        }
        var point = GeoPoint(lat: lat, lng: lng)
        for _ in 0..<12 {
            let converted = wgs2gcj(lat: point.lat, lng: point.lng)
            let latError = converted.lat - lat
            let lngError = converted.lng - lng
            if max(abs(latError), abs(lngError)) < 1e-10 { break }
            point.lat -= latError
            point.lng -= lngError
        }
        return point
    }
}

/// 纯地理计算；围栏类型 102 为 P 点，103 为禁停区。
public enum GeoGeometry {

    public static func distanceMeters(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        let radius = 6_371_000.0
        let lat1 = a.lat * Double.pi / 180
        let lat2 = b.lat * Double.pi / 180
        let deltaLat = (b.lat - a.lat) * Double.pi / 180
        let deltaLng = (b.lng - a.lng) * Double.pi / 180
        let h = sin(deltaLat / 2) * sin(deltaLat / 2)
            + cos(lat1) * cos(lat2) * sin(deltaLng / 2) * sin(deltaLng / 2)
        return 2 * radius * asin(min(1, sqrt(max(0, h))))
    }

    /// 射线法判断点是否在多边形内，边界也算在内，不做任何外扩。
    public static func contains(_ point: GeoPoint, in fence: Fence) -> Bool {
        let points = fence.points
        guard points.count >= 3 else { return false }
        var inside = false
        var previous = points.count - 1
        for current in points.indices {
            let a = points[current]
            let b = points[previous]
            if isPoint(point, onSegmentFrom: a, to: b) { return true }
            if (a.lat > point.lat) != (b.lat > point.lat) {
                let intersectionLng = (b.lng - a.lng) * (point.lat - a.lat)
                    / (b.lat - a.lat) + a.lng
                if point.lng < intersectionLng { inside.toggle() }
            }
            previous = current
        }
        return inside
    }

    public static func isInParking(_ point: GeoPoint, fences: [Fence]) -> Bool {
        fences.contains { $0.type == 102 && contains(point, in: $0) }
    }

    /// 只检查 103，且严格使用原始多边形，不把其它类型当禁停区。
    public static func isInNoPark(_ point: GeoPoint, fences: [Fence]) -> Bool {
        fences.contains { $0.type == 103 && contains(point, in: $0) }
    }

    public static func nearestParkingDistance(_ point: GeoPoint, fences: [Fence]) -> Double {
        var nearest = Double.greatestFiniteMagnitude
        for fence in fences where fence.type == 102 && fence.points.count >= 3 {
            let center = centerOf(fence)
            nearest = min(nearest, distanceMeters(point, center))
        }
        return nearest == Double.greatestFiniteMagnitude ? -1 : nearest
    }

    public static func nearestParkingCenter(_ point: GeoPoint, fences: [Fence]) -> GeoPoint? {
        var nearest = Double.greatestFiniteMagnitude
        var result: GeoPoint?
        for fence in fences where fence.type == 102 && fence.points.count >= 3 {
            let center = centerOf(fence)
            let distance = distanceMeters(point, center)
            if distance < nearest {
                nearest = distance
                result = center
            }
        }
        return result
    }

    private static func centerOf(_ fence: Fence) -> GeoPoint {
        let sum = fence.points.reduce((lat: 0.0, lng: 0.0)) { partial, point in
            (partial.lat + point.lat, partial.lng + point.lng)
        }
        let count = Double(fence.points.count)
        return GeoPoint(lat: sum.lat / count, lng: sum.lng / count)
    }

    private static func isPoint(_ point: GeoPoint, onSegmentFrom a: GeoPoint,
                                to b: GeoPoint) -> Bool {
        let epsilon = 1e-12
        let cross = (point.lng - a.lng) * (b.lat - a.lat)
            - (point.lat - a.lat) * (b.lng - a.lng)
        guard abs(cross) <= epsilon else { return false }
        return point.lng >= min(a.lng, b.lng) - epsilon
            && point.lng <= max(a.lng, b.lng) + epsilon
            && point.lat >= min(a.lat, b.lat) - epsilon
            && point.lat <= max(a.lat, b.lat) + epsilon
    }
}
