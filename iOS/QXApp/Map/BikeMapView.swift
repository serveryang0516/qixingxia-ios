import SwiftUI
import MapKit
import UIKit

/// 原生地图：与 Android MapHelper 一样走系统原生地图控件。
/// 中国大陆的 Apple 地图底图由高德提供，业务坐标仍统一为 GCJ-02，直接交给 MapKit。
/// 不再使用 WKWebView + Leaflet。
struct BikeMapView: UIViewRepresentable {

    var userPoint: GeoPoint?
    var bikes: [BikePin]
    var fences: [Fence]
    var bleBikes: [String]
    /// 车辆数据版本号（高德版用它做 O(1) 变更判断，MapKit 版不参与计算）
    var bikeRenderVersion: Int
    var selectedDistId: String?
    var dropPoint: GeoPoint?
    var dropLocked: Bool
    var satellite: Bool
    var focusPoint: GeoPoint?
    var focusVersion: Int
    /// focus 之后是否恢复 GPS 跟随：回到我的位置为 true，定位到指定车辆为 false
    var focusFollowGPS: Bool
    var crosshairVersion: Int
    var onSelectBike: (BikePin, Bool) -> Void
    var onDropMoved: (GeoPoint) -> Void
    var onMapCenter: (GeoPoint) -> Void
    var onMapMetrics: (Double, Double, Double) -> Void
    var onNoBikeAtCrosshair: () -> Void
    var onMapTouched: () -> Void
    /// 与 Android enableTapToPlaceDrop 一致：点地图只提示，不移动还车点。
    var onMapTapped: () -> Void

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.delegate = context.coordinator
        map.overrideUserInterfaceStyle = .light
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.showsCompass = false
        map.showsScale = false
        map.showsUserLocation = false
        map.pointOfInterestFilter = .excludingAll
        // 与原来的网页版一致：默认落在大连参考点，等首次定位再居中。
        map.setRegion(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 39.5072782, longitude: 121.3251621),
            span: MKCoordinateSpan(latitudeDelta: 0.012, longitudeDelta: 0.012)
        ), animated: false)
        context.coordinator.mapView = map
        context.coordinator.attachGestures(to: map)
        return map
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.updateCallbacks(
            onSelectBike: onSelectBike, onDropMoved: onDropMoved, onMapCenter: onMapCenter,
            onMapMetrics: onMapMetrics, onNoBikeAtCrosshair: onNoBikeAtCrosshair,
            onMapTouched: onMapTouched, onMapTapped: onMapTapped)
        context.coordinator.apply(userPoint: userPoint, bikes: bikes, fences: fences,
                                  bleBikes: bleBikes, selectedDistId: selectedDistId,
                                  dropPoint: dropPoint, dropLocked: dropLocked,
                                  satellite: satellite, focusPoint: focusPoint,
                                  focusVersion: focusVersion, focusFollowGPS: focusFollowGPS,
                                  crosshairVersion: crosshairVersion)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelectBike: onSelectBike, onDropMoved: onDropMoved, onMapCenter: onMapCenter,
                    onMapMetrics: onMapMetrics, onNoBikeAtCrosshair: onNoBikeAtCrosshair,
                    onMapTouched: onMapTouched, onMapTapped: onMapTapped)
    }

    // MARK: - 标注

    final class BikeAnnotation: NSObject, MKAnnotation {
        @objc dynamic var coordinate: CLLocationCoordinate2D
        var pin: BikePin
        var displayCount: Int
        var selectedFlag: Bool
        var bleFlag: Bool

        init(pin: BikePin) {
            self.pin = pin
            self.displayCount = max(1, pin.count)
            self.selectedFlag = false
            self.bleFlag = false
            self.coordinate = CLLocationCoordinate2D(latitude: pin.lat, longitude: pin.lng)
        }
    }

    final class DropAnnotation: NSObject, MKAnnotation {
        @objc dynamic var coordinate: CLLocationCoordinate2D
        var locked = true
        var inParking = false

        init(coordinate: CLLocationCoordinate2D) {
            self.coordinate = coordinate
        }
    }

    final class MeAnnotation: NSObject, MKAnnotation {
        @objc dynamic var coordinate: CLLocationCoordinate2D

        init(coordinate: CLLocationCoordinate2D) {
            self.coordinate = coordinate
        }
    }

    /// P 停车点标记，与 Android 每块 102 围栏中心绘制一个 P 一致
    final class ParkingAnnotation: NSObject, MKAnnotation {
        @objc dynamic var coordinate: CLLocationCoordinate2D

        init(coordinate: CLLocationCoordinate2D) {
            self.coordinate = coordinate
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {

        weak var mapView: MKMapView?

        private var onSelectBike: (BikePin, Bool) -> Void
        private var onDropMoved: (GeoPoint) -> Void
        private var onMapCenter: (GeoPoint) -> Void
        private var onMapMetrics: (Double, Double, Double) -> Void
        private var onNoBikeAtCrosshair: () -> Void
        private var onMapTouched: () -> Void
        private var onMapTapped: () -> Void

        private var bikeAnnotations: [String: BikeAnnotation] = [:]
        private var dropAnnotation: DropAnnotation?
        private var meAnnotation: MeAnnotation?
        private var parkingAnnotations: [ParkingAnnotation] = []
        private var overlayTypes: [ObjectIdentifier: Int] = [:]

        private var lastBikesSignature: Int?
        private var lastFencesSignature: Int?
        private var lastDropKey: String?
        private var lastSatellite: Bool?
        private var lastFocusVersion: Int?
        private var lastCrosshairVersion: Int?

        private var didAutoCenter = false
        private var regionReady = false
        private var userMovedMap = false
        private var lastAutoId = ""
        /// 红点拖动：自己实现手势，红点锁定时完全不接管
        private var dropPanGesture: UIPanGestureRecognizer?
        private var dropDragging = false
        private var dropLockedState = true

        init(onSelectBike: @escaping (BikePin, Bool) -> Void,
             onDropMoved: @escaping (GeoPoint) -> Void,
             onMapCenter: @escaping (GeoPoint) -> Void,
             onMapMetrics: @escaping (Double, Double, Double) -> Void,
             onNoBikeAtCrosshair: @escaping () -> Void,
             onMapTouched: @escaping () -> Void,
             onMapTapped: @escaping () -> Void) {
            self.onSelectBike = onSelectBike
            self.onDropMoved = onDropMoved
            self.onMapCenter = onMapCenter
            self.onMapMetrics = onMapMetrics
            self.onNoBikeAtCrosshair = onNoBikeAtCrosshair
            self.onMapTouched = onMapTouched
            self.onMapTapped = onMapTapped
        }

        func updateCallbacks(onSelectBike: @escaping (BikePin, Bool) -> Void,
                             onDropMoved: @escaping (GeoPoint) -> Void,
                             onMapCenter: @escaping (GeoPoint) -> Void,
                             onMapMetrics: @escaping (Double, Double, Double) -> Void,
                             onNoBikeAtCrosshair: @escaping () -> Void,
                             onMapTouched: @escaping () -> Void,
                             onMapTapped: @escaping () -> Void) {
            self.onSelectBike = onSelectBike
            self.onDropMoved = onDropMoved
            self.onMapCenter = onMapCenter
            self.onMapMetrics = onMapMetrics
            self.onNoBikeAtCrosshair = onNoBikeAtCrosshair
            self.onMapTouched = onMapTouched
            self.onMapTapped = onMapTapped
        }

        func apply(userPoint: GeoPoint?, bikes: [BikePin], fences: [Fence],
                   bleBikes: [String], selectedDistId: String?, dropPoint: GeoPoint?,
                   dropLocked: Bool, satellite: Bool, focusPoint: GeoPoint?, focusVersion: Int,
                   focusFollowGPS: Bool, crosshairVersion: Int) {
            guard let mapView else { return }

            updateUser(userPoint)

            if satellite != lastSatellite {
                lastSatellite = satellite
                mapView.mapType = satellite ? .satellite : .standard
            }

            updateFences(fences)
            updateBikes(bikes, selectedDistId: selectedDistId, ble: Set(bleBikes))
            updateDrop(dropPoint, locked: dropLocked, fences: fences)

            if focusVersion != lastFocusVersion {
                lastFocusVersion = focusVersion
                if let focusPoint {
                    // 回到我的位置才恢复 GPS 跟随；定位到指定车辆时必须停止跟随，
                    // 否则紧随其后的 updateUser 会把中心又拉回定位点。
                    userMovedMap = !focusFollowGPS
                    didAutoCenter = true
                    mapView.setCenter(CLLocationCoordinate2D(latitude: focusPoint.lat, longitude: focusPoint.lng),
                                      animated: true)
                }
            }

            if crosshairVersion != lastCrosshairVersion {
                lastCrosshairVersion = crosshairVersion
                if crosshairVersion > 0 {
                    pickCrosshair(mapView, userPicked: true, notifyEmpty: true, pad: 18)
                }
            }
        }

        // MARK: 用户位置

        private func updateUser(_ point: GeoPoint?) {
            guard let mapView else { return }
            guard let point else {
                if let meAnnotation {
                    mapView.removeAnnotation(meAnnotation)
                    self.meAnnotation = nil
                }
                return
            }
            let coordinate = CLLocationCoordinate2D(latitude: point.lat, longitude: point.lng)
            if let meAnnotation {
                if meAnnotation.coordinate.latitude != coordinate.latitude
                    || meAnnotation.coordinate.longitude != coordinate.longitude {
                    meAnnotation.coordinate = coordinate
                }
            } else {
                let annotation = MeAnnotation(coordinate: coordinate)
                meAnnotation = annotation
                mapView.addAnnotation(annotation)
            }
            guard !userMovedMap else { return }
            if !didAutoCenter {
                didAutoCenter = true
                regionReady = true
                // 首次定位才设置一次缩放，之后只平移，保持用户当前缩放
                mapView.setRegion(MKCoordinateRegion(
                    center: coordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.012, longitudeDelta: 0.012)
                ), animated: false)
            } else {
                mapView.setCenter(coordinate, animated: false)
            }
        }

        // MARK: 车辆

        private func updateBikes(_ bikes: [BikePin], selectedDistId: String?, ble: Set<String>) {
            guard let mapView else { return }
            var hasher = Hasher()
            for bike in bikes {
                hasher.combine(bike.distId)
                hasher.combine(bike.bikeNo)
                hasher.combine(bike.lat)
                hasher.combine(bike.lng)
                hasher.combine(bike.battery)
                hasher.combine(bike.count)
            }
            hasher.combine(selectedDistId ?? "")
            for bikeNo in ble { hasher.combine(bikeNo) }
            let signature = hasher.finalize()
            guard signature != lastBikesSignature else { return }
            lastBikesSignature = signature

            // 同一坐标上的聚合车只画一个气泡，避免图标互相叠住。
            var wanted: [String: BikePin] = [:]
            var clusterKeys = Set<String>()
            for bike in bikes {
                guard !bike.distId.isEmpty || !bike.bikeNo.isEmpty else { continue }
                if max(1, bike.count) > 1 {
                    let key = Self.coordinateKey(lat: bike.lat, lng: bike.lng)
                    guard clusterKeys.insert(key).inserted else { continue }
                    wanted["c:" + key] = bike
                } else {
                    wanted["b:" + (bike.distId.isEmpty ? Self.coordinateKey(lat: bike.lat, lng: bike.lng) : bike.distId)] = bike
                }
            }

            var selectedKeys = Set<String>()
            if let selectedDistId, let selected = bikes.first(where: { $0.distId == selectedDistId }) {
                selectedKeys.insert(Self.coordinateKey(lat: selected.lat, lng: selected.lng))
            }

            for (key, annotation) in bikeAnnotations where wanted[key] == nil {
                mapView.removeAnnotation(annotation)
                bikeAnnotations.removeValue(forKey: key)
            }

            for (key, bike) in wanted {
                let coordinate = CLLocationCoordinate2D(latitude: bike.lat, longitude: bike.lng)
                let isCluster = max(1, bike.count) > 1
                let selected = isCluster
                    ? selectedKeys.contains(Self.coordinateKey(lat: bike.lat, lng: bike.lng))
                    : bike.distId == (selectedDistId ?? "")
                let flagged = !bike.bikeNo.isEmpty && ble.contains(bike.bikeNo)

                if let annotation = bikeAnnotations[key] {
                    if annotation.coordinate.latitude != coordinate.latitude
                        || annotation.coordinate.longitude != coordinate.longitude {
                        annotation.coordinate = coordinate
                    }
                    let changed = annotation.pin.battery != bike.battery
                        || annotation.displayCount != max(1, bike.count)
                        || annotation.selectedFlag != selected
                        || annotation.bleFlag != flagged
                        || annotation.pin.bikeNo != bike.bikeNo
                    annotation.pin = bike
                    annotation.displayCount = max(1, bike.count)
                    annotation.selectedFlag = selected
                    annotation.bleFlag = flagged
                    if changed, let view = mapView.view(for: annotation) {
                        view.image = MapArt.bikeWithLabel(pin: bike, selected: selected,
                                                          count: annotation.displayCount, ble: flagged)
                    }
                } else {
                    let annotation = BikeAnnotation(pin: bike)
                    annotation.displayCount = max(1, bike.count)
                    annotation.selectedFlag = selected
                    annotation.bleFlag = flagged
                    bikeAnnotations[key] = annotation
                    mapView.addAnnotation(annotation)
                }
            }

            // 与 Android 相机变化后 900/1800/3000ms 的三次补判一致：车是采样回来才上屏的，
            // 手势结束时准星下面可能还没有图标，车辆数据到位后再判一次才是真正的「压到即选中」。
            pickCrosshair(mapView, userPicked: false, notifyEmpty: false, pad: 12)
        }

        // MARK: 围栏

        private func updateFences(_ fences: [Fence]) {
            guard let mapView else { return }
            var hasher = Hasher()
            for fence in fences {
                hasher.combine(fence.id)
                hasher.combine(fence.type)
                hasher.combine(fence.points.count)
                for point in fence.points {
                    hasher.combine(point.lat)
                    hasher.combine(point.lng)
                }
            }
            let signature = hasher.finalize()
            guard signature != lastFencesSignature else { return }
            lastFencesSignature = signature

            let old = mapView.overlays
            mapView.removeOverlays(old)
            overlayTypes.removeAll()

            if !parkingAnnotations.isEmpty {
                mapView.removeAnnotations(parkingAnnotations)
                parkingAnnotations.removeAll()
            }

            for fence in fences where fence.points.count >= 3 {
                var coordinates = fence.points.map {
                    CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lng)
                }
                if fence.type == 102 {
                    // 与 Android 一致：P 点向外扩 15 米后绘制。
                    coordinates = Self.expanded(fence.points, padding: GeoGeometry.parkingPadMeters)
                }
                let polygon = MKPolygon(coordinates: coordinates, count: coordinates.count)
                overlayTypes[ObjectIdentifier(polygon)] = fence.type
                mapView.addOverlay(polygon)
                if fence.type == 102 {
                    let count = Double(fence.points.count)
                    let annotation = ParkingAnnotation(coordinate: CLLocationCoordinate2D(
                        latitude: fence.points.reduce(0) { $0 + $1.lat } / count,
                        longitude: fence.points.reduce(0) { $0 + $1.lng } / count))
                    parkingAnnotations.append(annotation)
                    mapView.addAnnotation(annotation)
                }
            }
        }

        // MARK: 还车红点

        private func updateDrop(_ point: GeoPoint?, locked: Bool, fences: [Fence]) {
            guard let mapView else { return }
            dropLockedState = locked
            guard let point else {
                if let dropAnnotation {
                    mapView.removeAnnotation(dropAnnotation)
                    self.dropAnnotation = nil
                }
                return
            }
            let coordinate = CLLocationCoordinate2D(latitude: point.lat, longitude: point.lng)
            let inParking = GeoGeometry.isInParking(point, fences: fences)
            let key = "\(point.lat),\(point.lng):\(locked):\(inParking)"
            if let dropAnnotation {
                // 拖动过程中模型也会回写坐标，这里不要覆盖手指正在拖的位置
                if !dropDragging { dropAnnotation.coordinate = coordinate }
                dropAnnotation.locked = locked
                dropAnnotation.inParking = inParking
                if key != lastDropKey, let view = mapView.view(for: dropAnnotation) {
                    view.image = MapArt.drop(locked: locked, inParking: inParking)
                    view.isDraggable = false
                    view.zPriority = .max
                }
            } else {
                let annotation = DropAnnotation(coordinate: coordinate)
                annotation.locked = locked
                annotation.inParking = inParking
                dropAnnotation = annotation
                mapView.addAnnotation(annotation)
            }
            lastDropKey = key
        }

        // MARK: 准星选车

        private func pickCrosshair(_ mapView: MKMapView, userPicked: Bool, notifyEmpty: Bool,
                                   pad: CGFloat = 12) {
            guard mapView.bounds.width > 0, mapView.bounds.height > 0 else { return }
            let center = CGPoint(x: mapView.bounds.midX, y: mapView.bounds.midY)
            var best: BikeAnnotation?
            var bestDistance = CGFloat.greatestFiniteMagnitude
            for (_, annotation) in bikeAnnotations where annotation.displayCount <= 1 {
                let point = mapView.convert(annotation.coordinate, toPointTo: mapView)
                let halfWidth: CGFloat = 16
                let height: CGFloat = 43
                if center.x < point.x - halfWidth - pad || center.x > point.x + halfWidth + pad { continue }
                if center.y < point.y - height - pad || center.y > point.y + pad { continue }
                let visualCenter = CGPoint(x: point.x, y: point.y - height / 2)
                let distance = hypot(visualCenter.x - center.x, visualCenter.y - center.y)
                if distance < bestDistance {
                    bestDistance = distance
                    best = annotation
                }
            }
            if let best {
                if !userPicked, lastAutoId == best.pin.distId { return }
                lastAutoId = best.pin.distId
                onSelectBike(best.pin, userPicked)
            } else {
                lastAutoId = ""
                if notifyEmpty { onNoBikeAtCrosshair() }
            }
        }

        // MARK: MKMapViewDelegate

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let bike = annotation as? BikeAnnotation {
                let identifier = "qx-bike"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKAnnotationView)
                    ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                view.annotation = annotation
                view.canShowCallout = false
                view.displayPriority = bike.selectedFlag ? .required : .defaultHigh
                let image = MapArt.bikeWithLabel(pin: bike.pin, selected: bike.selectedFlag,
                                                 count: bike.displayCount, ble: bike.bleFlag)
                view.image = image
                view.centerOffset = CGPoint(x: 0, y: -image.size.height / 2)
                return view
            }
            if let drop = annotation as? DropAnnotation {
                let identifier = "qx-drop"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKAnnotationView)
                    ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                view.annotation = annotation
                view.canShowCallout = false
                view.displayPriority = .required
                // 红点必须压在车辆图标上面（Android 用 zIndex=100 达到同样效果）
                view.zPriority = .max
                let image = MapArt.drop(locked: drop.locked, inParking: drop.inParking)
                view.image = image
                // Android 红点 anchor 为 (0.5, 0.78)
                view.centerOffset = CGPoint(x: 0, y: -image.size.height * 0.28)
                // 拖动由 Coordinator 自己的手势处理，不用 SDK 的 isDraggable：
                // 那个开着时缩放/平移地图擦到红点就会把红点拖跑。
                view.isDraggable = false
                return view
            }
            if annotation is MeAnnotation {
                let identifier = "qx-me"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKAnnotationView)
                    ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                view.annotation = annotation
                view.canShowCallout = false
                view.displayPriority = .required
                view.image = MapArt.me()
                view.isUserInteractionEnabled = false
                return view
            }
            if annotation is ParkingAnnotation {
                let identifier = "qx-parking"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKAnnotationView)
                    ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                view.annotation = annotation
                view.canShowCallout = false
                view.displayPriority = .defaultHigh
                view.image = MapArt.parking()
                view.isUserInteractionEnabled = false
                return view
            }
            return nil
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polygon = overlay as? MKPolygon else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolygonRenderer(polygon: polygon)
            switch overlayTypes[ObjectIdentifier(polygon)] ?? 0 {
            case 102:
                renderer.strokeColor = UIColor(red: 0x0A / 255, green: 0x84 / 255, blue: 1, alpha: 1)
                renderer.fillColor = UIColor(red: 0x0A / 255, green: 0x84 / 255, blue: 1, alpha: 0.14)
                renderer.lineWidth = 3
            case 103:
                // 与 Android MapHelper:693 一致：禁停区2 描边 0xCCE5484D（透明度 0.8）
                renderer.strokeColor = UIColor(red: 0xE5 / 255, green: 0x48 / 255, blue: 0x4D / 255, alpha: 0.8)
                renderer.fillColor = UIColor(red: 0xE5 / 255, green: 0x48 / 255, blue: 0x4D / 255, alpha: 0.33)
                renderer.lineWidth = 3
            default:
                renderer.strokeColor = UIColor(red: 0x0A / 255, green: 0x84 / 255, blue: 1, alpha: 0.8)
                renderer.fillColor = UIColor(red: 0x0A / 255, green: 0x84 / 255, blue: 1, alpha: 0.1)
                renderer.lineWidth = 2
            }
            return renderer
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let bike = view.annotation as? BikeAnnotation else { return }
            mapView.deselectAnnotation(view.annotation, animated: false)
            lastAutoId = bike.pin.distId
            onSelectBike(bike.pin, true)
        }

        func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView,
                     didChange newState: MKAnnotationView.DragState,
                     fromOldState oldState: MKAnnotationView.DragState) {
            guard newState == .ending, let drop = view.annotation as? DropAnnotation else { return }
            onDropMoved(GeoPoint(lat: drop.coordinate.latitude, lng: drop.coordinate.longitude))
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            // 首次定位前不回报 Apple 地图的默认中心；但用户自己拖过地图就要立刻回报。
            guard regionReady || userMovedMap else { return }
            let center = mapView.centerCoordinate
            onMapCenter(GeoPoint(lat: center.latitude, lng: center.longitude))

            let size = mapView.bounds.size
            let span = mapView.region.span
            // 与 AppModel 的像素换算保持一致：bounds 是 point，先换算成每像素米数。
            let scale = max(1.0, Double(UIScreen.main.scale))
            let metersPerPixel = span.latitudeDelta * 111_320.0
                / Double(max(1, size.height)) / scale
            let cosLat = max(0.01, cos(center.latitude * Double.pi / 180))
            let zoom = metersPerPixel > 0
                ? log2(156_543.03392 * cosLat / metersPerPixel)
                : 16
            onMapMetrics(zoom, Double(size.width), Double(size.height))

            pickCrosshair(mapView, userPicked: false, notifyEmpty: false, pad: 12)
        }

        // MARK: 手势与工具

        func attachGestures(to map: MKMapView) {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleMapGesture))
            pan.cancelsTouchesInView = false
            pan.delegate = self
            map.addGestureRecognizer(pan)
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handleMapGesture))
            pinch.cancelsTouchesInView = false
            pinch.delegate = self
            map.addGestureRecognizer(pinch)
            // 与 Android installDropDrag 一致：红点拖动自己做手势判定，
            // 手指必须落在红点图标范围内才开始拖。以前用 MKAnnotationView.isDraggable，
            // 只要缩放/平移地图时手指擦到红点，地图手势就被红点抢走，红点会跑。
            let dropPan = UIPanGestureRecognizer(target: self, action: #selector(handleDropPan))
            dropPan.cancelsTouchesInView = false
            dropPan.delegate = self
            dropPanGesture = dropPan
            map.addGestureRecognizer(dropPan)
            // 与 Android enableTapToPlaceDrop 一致：点空白地图只提示，不移动还车点
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleMapTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            map.addGestureRecognizer(tap)
        }

        /// 与 Android OnMapClickListener 一致：点空白地图只提示；
        /// 点在车标/红点/蓝点上不算「点地图」，避免和选中车辆互相干扰。
        @objc private func handleMapTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView else { return }
            let point = gesture.location(in: mapView)
            if let hit = mapView.hitTest(point, with: nil), hit is MKAnnotationView { return }
            onMapTapped()
        }

        @objc private func handleMapGesture() {
            userMovedMap = true
            // 与 Android setOnMapTouch 一致：用户重新操作地图就解除刚选过车的准星保护
            onMapTouched()
        }

        /// 红点拖动判定：与 Android installDropDrag 一致，判定中心在坐标点上方 20pt、
        /// 半径 62pt，手指落在红点附近就接管。
        private func dropHitTest(_ point: CGPoint) -> Bool {
            guard let mapView, let drop = dropAnnotation else { return false }
            let screen = mapView.convert(drop.coordinate, toPointTo: mapView)
            // 图标尖角对准坐标点，判定中心上移一段（同 Android cy = sp.y - 20dp）
            let center = CGPoint(x: screen.x, y: screen.y - 20)
            return hypot(point.x - center.x, point.y - center.y) < 62
        }

        @objc private func handleDropPan(_ gesture: UIPanGestureRecognizer) {
            guard let mapView, let drop = dropAnnotation else { return }
            switch gesture.state {
            case .began:
                dropDragging = true
                userMovedMap = true
                // 与 Android 一致：拖红点时先关掉地图平移/缩放，避免手指同时带着地图跑
                mapView.isScrollEnabled = false
                mapView.isZoomEnabled = false
            case .changed:
                guard dropDragging else { return }
                let point = gesture.location(in: mapView)
                drop.coordinate = mapView.convert(point, toCoordinateFrom: mapView)
            case .ended, .cancelled, .failed:
                guard dropDragging else { return }
                dropDragging = false
                mapView.isScrollEnabled = true
                mapView.isZoomEnabled = true
                onDropMoved(GeoPoint(lat: drop.coordinate.latitude, lng: drop.coordinate.longitude))
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === dropPanGesture else { return true }
            // 红点锁定时不接管；只有按在红点图标范围内才开始拖动
            guard !dropLockedState, !dropDragging else { return false }
            // 双指操作一定是缩放/双指平移，不能拿来拖红点
            guard gestureRecognizer.numberOfTouches <= 1 else { return false }
            guard let mapView else { return false }
            return dropHitTest(gestureRecognizer.location(in: mapView))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        /// 与 Android MapHelper.keyOf 一致：坐标按 5 位小数（约 1 米）取整做 key。
        private static func coordinateKey(lat: Double, lng: Double) -> String {
            "\(Int((lat * 100_000).rounded()))_\(Int((lng * 100_000).rounded()))"
        }

        /// 与网页版 expandFence 相同：按多边形中心向外推 15 米。
        private static func expanded(_ points: [GeoPoint], padding: Double) -> [CLLocationCoordinate2D] {
            guard !points.isEmpty else { return [] }
            let centerLat = points.map(\.lat).reduce(0, +) / Double(points.count)
            let centerLng = points.map(\.lng).reduce(0, +) / Double(points.count)
            let metersPerLat = 111_320.0
            let metersPerLng = 111_320.0 * max(0.01, cos(centerLat * Double.pi / 180))
            return points.map { point in
                let dy = (point.lat - centerLat) * metersPerLat
                let dx = (point.lng - centerLng) * metersPerLng
                let radius = hypot(dx, dy)
                guard radius >= 0.5 else {
                    return CLLocationCoordinate2D(latitude: point.lat, longitude: point.lng)
                }
                let scale = min(1.8, (radius + padding) / radius)
                return CLLocationCoordinate2D(latitude: centerLat + dy * scale / metersPerLat,
                                              longitude: centerLng + dx * scale / metersPerLng)
            }
        }
    }
}

// MARK: - 图标绘制

enum MapArt {

    private static let textColor = UIColor(red: 0x1F / 255, green: 0x21 / 255, blue: 0x29 / 255, alpha: 1)
    private static let yellow = UIColor(red: 1, green: 0xD1 / 255, blue: 0, alpha: 1)
    private static let blue = UIColor(red: 0x4A / 255, green: 0x9E / 255, blue: 1, alpha: 1)

    static func bike(pin: BikePin, selected: Bool, count: Int, ble: Bool) -> UIImage {
        if count > 1 { return cluster(count: count) }
        // 外观由电量、电量等级标记、选中、蓝牙决定（车号后四位已拆成独立的编码牌图层）；
        // Android PinFactory 里 flag==1 会强制红色，缓存键必须带上它，否则同电量的另一辆车会串色。
        let key = "\(pin.battery)|\(pin.batteryFlag)|\(selected)|\(ble)" as NSString
        if let cached = bikeCache.object(forKey: key) { return cached }
        let image = renderBike(pin: pin, selected: selected, ble: ble)
        bikeCache.setObject(image, forKey: key)
        return image
    }

    /// MapKit 版只有单个 image，把圆标和编码牌合成为一张（版式与安卓 96×128 相同）。
    static func bikeWithLabel(pin: BikePin, selected: Bool, count: Int, ble: Bool) -> UIImage {
        let base = bike(pin: pin, selected: selected, count: count, ble: ble)
        let suffix = pin.bikeNo.count >= 4 ? String(pin.bikeNo.suffix(4)) : ""
        guard count <= 1, !suffix.isEmpty else { return base }
        let key = "w\(pin.battery)|\(pin.batteryFlag)|\(selected)|\(ble)|\(suffix)" as NSString
        if let cached = bikeCache.object(forKey: key) { return cached }
        let size = CGSize(width: 32, height: 42.67)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            base.draw(at: .zero)
            bikeLabel(suffix: suffix, selected: selected).draw(at: CGPoint(x: 4, y: 31.67))
        }
        bikeCache.setObject(image, forKey: key)
        return image
    }

    /// 车号后四位编码牌（独立图层，始终画在其它车标之上，避免被相邻黄圆盖住）。
    /// 几何与 Android 96×128 画布里的牌完全一致：x 12~84、y 95~117 → 24×7.33 pt。
    static func bikeLabel(suffix: String, selected: Bool) -> UIImage {
        let key = "l\(selected ? 1 : 0)|\(suffix)" as NSString
        if let cached = bikeCache.object(forKey: key) { return cached }
        let size = CGSize(width: 24, height: 7.33)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor(red: 0x3A / 255, green: 0x3D / 255, blue: 0x45 / 255, alpha: 0.7).setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: size.width, height: size.height),
                         cornerRadius: 2.33).fill()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 5.67, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            let text = suffix as NSString
            let textSize = text.size(withAttributes: attributes)
            // 与 Android 一致：编码牌 y 95~117、文字基线在牌内 17px 处（pt 5.67）。
            // 按实测行高上下居中正好落在这个基线（原来固定写 y:1，字会比牌心低约 2px）。
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2,
                                  y: (size.height - textSize.height) / 2),
                      withAttributes: attributes)
        }
        bikeCache.setObject(image, forKey: key)
        return image
    }

    private static let bikeCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 600
        return cache
    }()

    private static func renderBike(pin: BikePin, selected: Bool, ble: Bool) -> UIImage {
        // 与 Android PinFactory.bike 同一套几何参数：96×128 画布按 1/3 缩放到 pt。
        // 编码牌已拆成独立图层，这里只画圆标（对应安卓 y 0~86 的部分，含压出圆底的电量条）。
        let size = CGSize(width: 32, height: 28.67)
        return UIGraphicsImageRenderer(size: size).image { context in
            let cg = context.cgContext
            let cx: CGFloat = 16
            let cy: CGFloat = 14.67
            let r: CGFloat = 12.67
            cg.setFillColor(UIColor.black.withAlphaComponent(0.2).cgColor)
            cg.fillEllipse(in: CGRect(x: cx - r + 0.67, y: cy - r + 1, width: r * 2, height: r * 2))
            if selected {
                cg.setFillColor(blue.withAlphaComponent(0.2).cgColor)
                cg.fillEllipse(in: CGRect(x: cx - r - 2, y: cy - r - 2,
                                          width: (r + 2) * 2, height: (r + 2) * 2))
                cg.setFillColor(blue.withAlphaComponent(0.4).cgColor)
                cg.fillEllipse(in: CGRect(x: cx - r - 1, y: cy - r - 1,
                                          width: (r + 1) * 2, height: (r + 1) * 2))
            }
            cg.setFillColor(yellow.cgColor)
            cg.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            cg.setStrokeColor((selected ? blue : UIColor.white).cgColor)
            cg.setLineWidth(selected ? 2.67 : 1.67)
            cg.strokeEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            // 与 Android drawText("🚲", cx, cy + 14, textSize 40) 同一位置：字符视觉中心落在圆心。
            // 用实测包围盒居中，避免 emoji 的 bearing 让它相对编号牌左右偏移。
            let emoji = "🚲" as NSString
            let emojiAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 13.33)
            ]
            let emojiSize = emoji.size(withAttributes: emojiAttributes)
            emoji.draw(at: CGPoint(x: cx - emojiSize.width / 2, y: cy - emojiSize.height / 2),
                       withAttributes: emojiAttributes)
            if pin.battery >= 0 {
                let barW: CGFloat = 19.33
                let barH: CGFloat = 4
                let barX = cx - barW / 2
                let barY = cy + r - 2.67
                UIColor.white.setFill()
                UIBezierPath(roundedRect: CGRect(x: barX - 0.67, y: barY - 0.67,
                                                 width: barW + 1.33, height: barH + 1.33),
                             cornerRadius: 2.33).fill()
                UIColor(red: 0xD9 / 255, green: 0xDC / 255, blue: 0xE1 / 255, alpha: 1).setFill()
                UIBezierPath(roundedRect: CGRect(x: barX, y: barY, width: barW, height: barH),
                             cornerRadius: 2).fill()
                let level = CGFloat(max(0, min(100, pin.battery))) / 100
                let color = pin.batteryFlag == 1
                    ? UIColor(red: 0xE5 / 255, green: 0x48 / 255, blue: 0x4D / 255, alpha: 1)
                    : pin.battery < 30
                    ? UIColor(red: 0xE5 / 255, green: 0x48 / 255, blue: 0x4D / 255, alpha: 1)
                    : pin.battery < 60
                        ? UIColor(red: 0xF2 / 255, green: 0x71 / 255, blue: 0x1C / 255, alpha: 1)
                        : UIColor(red: 0x12 / 255, green: 0xB7 / 255, blue: 0x6A / 255, alpha: 1)
                color.setFill()
                // 与 Android PinFactory:209 一致：填充宽度不超过 2px（约 0.67pt）时不画，避免 0% 还留一条细线
                let filled = barW * level
                if filled > 0.67 {
                    UIBezierPath(roundedRect: CGRect(x: barX, y: barY,
                                                     width: filled, height: barH),
                                 cornerRadius: 2).fill()
                }
                let pct = "\(pin.battery)%" as NSString
                let pctAttributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 3.67, weight: .bold),
                    .foregroundColor: textColor
                ]
                let pctWidth = pct.size(withAttributes: pctAttributes).width
                pct.draw(at: CGPoint(x: cx - pctWidth / 2, y: barY - 5),
                         withAttributes: pctAttributes)
            }
        }
    }

    static func cluster(count: Int) -> UIImage {
        let key = "c\(count)" as NSString
        if let cached = bikeCache.object(forKey: key) { return cached }
        // Android cluster：110×110 画布，半径 46，白边 7，数字 42/48
        let size = CGSize(width: 36.67, height: 36.67)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            let cg = context.cgContext
            let center = CGPoint(x: 18.33, y: 18.33)
            let r: CGFloat = 15.33
            cg.setFillColor(UIColor.black.withAlphaComponent(0.2).cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - r + 1, y: center.y - r + 1.33,
                                      width: r * 2, height: r * 2))
            cg.setFillColor(yellow.cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            cg.setStrokeColor(UIColor.white.cgColor)
            cg.setLineWidth(2.33)
            cg.strokeEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: count >= 10 ? 14 : 16, weight: .bold),
                .foregroundColor: textColor
            ]
            let text = "\(count)" as NSString
            let textSize = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: center.x - textSize.width / 2, y: center.y - textSize.height / 2),
                      withAttributes: attributes)
        }
        bikeCache.setObject(image, forKey: key)
        return image
    }

    static func me() -> UIImage {
        // Android STYLE_ME：60×60 画布，蓝色光晕 + 蓝圆 + 白点 + 蓝心
        let size = CGSize(width: 20, height: 20)
        return UIGraphicsImageRenderer(size: size).image { context in
            let cg = context.cgContext
            let center = CGPoint(x: 10, y: 10)
            cg.setFillColor(UIColor.black.withAlphaComponent(0.2).cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - 6.33 + 0.5, y: center.y - 6.33 + 0.83,
                                      width: 12.67, height: 12.67))
            cg.setFillColor(blue.withAlphaComponent(0.24).cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - 9, y: center.y - 9, width: 18, height: 18))
            cg.setFillColor(UIColor(red: 0x2E / 255, green: 0x7C / 255, blue: 0xF6 / 255, alpha: 1).cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - 6.33, y: center.y - 6.33,
                                      width: 12.67, height: 12.67))
            cg.setFillColor(UIColor.white.cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - 2.33, y: center.y - 2.33,
                                      width: 4.67, height: 4.67))
            cg.setFillColor(UIColor(red: 0x2E / 255, green: 0x7C / 255, blue: 0xF6 / 255, alpha: 1).cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - 1.33, y: center.y - 1.33,
                                      width: 2.67, height: 2.67))
        }
    }

    static func drop(locked: Bool, inParking: Bool) -> UIImage {
        // 与 Android unifiedPin 的 DROP 样式一致：正圆、无尖角、无白描边。
        let size = CGSize(width: 20, height: 20)
        let color = inParking
            ? UIColor(red: 0x12 / 255, green: 0xB7 / 255, blue: 0x6A / 255, alpha: 1)
            : UIColor(red: 0xF2 / 255, green: 0x71 / 255, blue: 0x1C / 255, alpha: 1)
        return UIGraphicsImageRenderer(size: size).image { context in
            let cg = context.cgContext
            let center = CGPoint(x: 10, y: 10)
            cg.setFillColor(UIColor.black.withAlphaComponent(0.2).cgColor)
            cg.fillEllipse(in: CGRect(x: center.x - 6.33 + 0.5, y: center.y - 6.33 + 0.83,
                                      width: 12.67, height: 12.67))
            color.setFill()
            cg.fillEllipse(in: CGRect(x: center.x - 6.33, y: center.y - 6.33,
                                      width: 12.67, height: 12.67))
            if inParking {
                cg.setStrokeColor(UIColor.white.cgColor)
                cg.setLineWidth(1.33)
                cg.setLineCap(.round)
                cg.move(to: CGPoint(x: center.x - 2.67, y: center.y))
                cg.addLine(to: CGPoint(x: center.x - 0.67, y: center.y + 2))
                cg.addLine(to: CGPoint(x: center.x + 3, y: center.y - 2))
                cg.strokePath()
            } else {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 8.67, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
                let text = "!" as NSString
                let textSize = text.size(withAttributes: attributes)
                text.draw(at: CGPoint(x: center.x - textSize.width / 2, y: center.y - textSize.height / 2 + 1),
                          withAttributes: attributes)
            }
        }
    }

    /// P 停车点标记：蓝色圆角方块 + 白色 P（对应 Android PinFactory.parking）
    static func parking() -> UIImage {
        let key = "parking" as NSString
        if let cached = bikeCache.object(forKey: key) { return cached }
        let size = CGSize(width: 20, height: 20)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.black.withAlphaComponent(0.2).setFill()
            UIBezierPath(roundedRect: CGRect(x: 3.67, y: 4, width: 12.67, height: 12.67),
                         cornerRadius: 4.67).fill()
            UIColor(red: 0x0A / 255, green: 0x84 / 255, blue: 1, alpha: 1).setFill()
            UIBezierPath(roundedRect: CGRect(x: 3.33, y: 3.33, width: 13.33, height: 13.33),
                         cornerRadius: 4.67).fill()
            UIColor.white.setStroke()
            let border = UIBezierPath(roundedRect: CGRect(x: 3.33, y: 3.33, width: 13.33, height: 13.33),
                                      cornerRadius: 4.67)
            border.lineWidth = 1.33
            border.stroke()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 9.33, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            let text = "P" as NSString
            let textSize = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: 10 - textSize.width / 2, y: 10 - textSize.height / 2 + 0.5),
                      withAttributes: attributes)
        }
        bikeCache.setObject(image, forKey: key)
        return image
    }
}
