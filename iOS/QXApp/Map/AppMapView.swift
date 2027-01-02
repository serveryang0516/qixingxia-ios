import SwiftUI
import UIKit

/// 地图入口：安装高德 iOS SDK（CocoaPods `AMap3DMap`）时使用高德原生地图，
/// 未安装 SDK 时回退到系统 MapKit（中国大陆底图同样由高德提供）。
struct AppMapView: View {

    var userPoint: GeoPoint?
    var bikes: [BikePin]
    var fences: [Fence]
    var bleBikes: [String]
    /// 车辆数据版本号：每轮采样有变化才 +1，地图层用它做 O(1) 变更判断，
    /// 避免拖动地图时每帧对上千辆车做哈希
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
    /// 与 Android MainActivity:355-362 的 setOnMapTouch 一致：用户一旦重新操作地图，
    /// 就解除「刚选过车」的准星保护，否则拖到别的车上压准星也选不中。
    var onMapTouched: () -> Void
    /// 与 Android enableTapToPlaceDrop 一致：点地图只提示，不移动还车点。
    var onMapTapped: () -> Void
    /// 地图层排查用日志（写进 AppModel 的运行日志）
    var onLog: (String) -> Void = { _ in }

    var body: some View {
        #if canImport(MAMapKit)
        AMapBikeMapView(
            userPoint: userPoint,
            bikes: bikes,
            fences: fences,
            bleBikes: bleBikes,
            bikeRenderVersion: bikeRenderVersion,
            selectedDistId: selectedDistId,
            dropPoint: dropPoint,
            dropLocked: dropLocked,
            satellite: satellite,
            focusPoint: focusPoint,
            focusVersion: focusVersion,
            focusFollowGPS: focusFollowGPS,
            crosshairVersion: crosshairVersion,
            onSelectBike: onSelectBike,
            onDropMoved: onDropMoved,
            onMapCenter: onMapCenter,
            onMapMetrics: onMapMetrics,
            onNoBikeAtCrosshair: onNoBikeAtCrosshair,
            onMapTouched: onMapTouched,
            onMapTapped: onMapTapped,
            onLog: onLog
        )
        #else
        BikeMapView(
            userPoint: userPoint,
            bikes: bikes,
            fences: fences,
            bleBikes: bleBikes,
            bikeRenderVersion: bikeRenderVersion,
            selectedDistId: selectedDistId,
            dropPoint: dropPoint,
            dropLocked: dropLocked,
            satellite: satellite,
            focusPoint: focusPoint,
            focusVersion: focusVersion,
            focusFollowGPS: focusFollowGPS,
            crosshairVersion: crosshairVersion,
            onSelectBike: onSelectBike,
            onDropMoved: onDropMoved,
            onMapCenter: onMapCenter,
            onMapMetrics: onMapMetrics,
            onNoBikeAtCrosshair: onNoBikeAtCrosshair,
            onMapTouched: onMapTouched,
            onMapTapped: onMapTapped
        )
        #endif
    }
}

#if canImport(MAMapKit)
import MAMapKit
import AMapFoundationKit

/// 高德 SDK 的 Key 配置；从 Info.plist 读取，避免把 Key 写死在代码里。
enum AMapBridge {
    private static var configured = false

    static func configureIfNeeded() {
        guard !configured else { return }
        configured = true
        if let key = Bundle.main.object(forInfoDictionaryKey: "AMapApiKey") as? String,
           !key.isEmpty {
            AMapServices.shared().apiKey = key
            AMapServices.shared().enableHTTPS = true
        }
        // 高德 8.x 起要求在任何 MAMapView 实例化之前声明「已展示含高德隐私协议的弹窗」且用户已同意，
        // 否则地图只会显示合规提示、不加载任何瓦片。
        MAMapView.updatePrivacyShow(.didShow, privacyInfo: .didContain)
        MAMapView.updatePrivacyAgree(.didAgree)
    }
}

/// 与 Android MapHelper 一致的高德原生地图实现。
struct AMapBikeMapView: UIViewRepresentable {

    var userPoint: GeoPoint?
    var bikes: [BikePin]
    var fences: [Fence]
    var bleBikes: [String]
    /// 车辆数据版本号：采样结果有变化才 +1，用于 O(1) 判断是否需要重算上千个图标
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
    var onLog: (String) -> Void = { _ in }

    func makeUIView(context: Context) -> MAMapView {
        AMapBridge.configureIfNeeded()
        let map = MAMapView(frame: .zero)
        map.delegate = context.coordinator
        map.mapType = .standard
        map.showsUserLocation = false
        map.showsCompass = false
        map.showsScale = false
        map.isRotateEnabled = false
        // 与 Android MapHelper 一致：setRotateGesturesEnabled(false) + setTiltGesturesEnabled(false)。
        // 高德的 camera 旋转手势就是双指纵向抬起/压平地图，本项目没关它，
        // 所以缩放时稍微带一点竖向位移就把地图压成斜的视角。
        map.isRotateCameraEnabled = false
        map.cameraDegree = 0
        map.setRegion(Self.initialRegion, animated: false)
        // 与 Android MapHelper.init 一致：aMap.moveCamera(newLatLngZoom(target, 16))，
        // 缩放级别只在建图时定一次。用 setZoomLevel 而不是 span，因为高德的 zoom
        // 是按 point 定义的（metersPerPointForZoomLevel），span 换算会随屏幕长宽比漂，
        // 之前 span 0.0109 在 iPhone 上实际只有 15.6 级，看起来比安卓小一圈。
        map.setZoomLevel(16, animated: false)
        // 车辆层要比地图大一圈（拖动余量），所以地图本身不能裁掉超出部分
        map.clipsToBounds = false
        let bikesLayer = BikeRenderLayer(frame: .zero)
        // 高德把地图瓦片画在自己的第一个子视图里，annotation 视图在其上层。
        // 车辆层必须夹在两者之间：插到索引 0 会被瓦片整片盖住（车全部看不见），
        // 加到最上层又会盖住红点 / P 点 / 我的位置。
        map.insertSubview(bikesLayer, at: min(1, map.subviews.count))
        context.coordinator.renderLayer = bikesLayer
        context.coordinator.mapView = map
        context.coordinator.attachGestures(to: map)
        return map
    }

    func updateUIView(_ mapView: MAMapView, context: Context) {
        context.coordinator.updateCallbacks(
            onSelectBike: onSelectBike, onDropMoved: onDropMoved, onMapCenter: onMapCenter,
            onMapMetrics: onMapMetrics, onNoBikeAtCrosshair: onNoBikeAtCrosshair,
            onMapTouched: onMapTouched, onMapTapped: onMapTapped, onLog: onLog)
        context.coordinator.apply(userPoint: userPoint, bikes: bikes, fences: fences,
                                  bleBikes: bleBikes, bikeRenderVersion: bikeRenderVersion,
                                  selectedDistId: selectedDistId,
                                  dropPoint: dropPoint, dropLocked: dropLocked,
                                  satellite: satellite, focusPoint: focusPoint,
                                  focusVersion: focusVersion, focusFollowGPS: focusFollowGPS,
                                  crosshairVersion: crosshairVersion)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelectBike: onSelectBike, onDropMoved: onDropMoved, onMapCenter: onMapCenter,
                    onMapMetrics: onMapMetrics, onNoBikeAtCrosshair: onNoBikeAtCrosshair,
                    onMapTouched: onMapTouched, onMapTapped: onMapTapped, onLog: onLog)
    }

    static var initialRegion: MACoordinateRegion {
        MACoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 39.5072782, longitude: 121.3251621),
            span: MACoordinateSpan(latitudeDelta: 0.012, longitudeDelta: 0.012))
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, MAMapViewDelegate, UIGestureRecognizerDelegate {

        weak var mapView: MAMapView?

        private var onSelectBike: (BikePin, Bool) -> Void
        private var onDropMoved: (GeoPoint) -> Void
        private var onMapCenter: (GeoPoint) -> Void
        private var onMapMetrics: (Double, Double, Double) -> Void
        private var onNoBikeAtCrosshair: () -> Void
        private var onMapTouched: () -> Void
        private var onMapTapped: () -> Void
        private var onLog: (String) -> Void

        /// 车辆渲染层：屏幕上的车全部由这一层批量绘制（上万辆也不卡）
        var renderLayer: BikeRenderLayer?
        private var loggedLayerDebug = false
        private var dropAnnotation: MAPointAnnotation?
        private var meAnnotation: MAPointAnnotation?
        private var parkingAnnotations: [MAPointAnnotation] = []
        private var parkingIds: Set<ObjectIdentifier> = []
        private var overlayTypes: [ObjectIdentifier: Int] = [:]
        private var dropLocked = true
        private var dropInParking = false
        private var dropDragging = false
        /// 本次按下是否真的移动过（纯点一下红点不算拖动）
        private var dropMoved = false
        private var dropStartPoint: CGPoint = .zero
        /// 按下瞬间红点锚点的屏幕坐标：拖动时按手指位移量平移它，
        /// 红点就不会先「跳」到手指下面（点边缘抓取时原来会瞬移十几米）。
        private var dropGrabAnchor: CGPoint = .zero
        private var dropDragGesture: UILongPressGestureRecognizer?
        private var currentFences: [Fence] = []

        private var lastBikesSignature: Int?
        private var lastFencesSignature: Int?
        private var lastDropKey: String?
        private var lastSatellite: Bool?
        private var lastFocusVersion: Int?
        private var lastCrosshairVersion: Int?

        private var didAutoCenter = false
        private var regionReady = false
        private var userMovedMap = false
        /// 首次自动定位是否已经完成（用来顺手把比例尺拉到 16 级）
        private var lastAutoCenterDone = false
        private var lastAutoId = ""
        /// 上一次回灌给 AppModel 的地图中心，用于掐断「回调→@Published→重算→再回调」的循环
        private var lastReportedCenter: CLLocationCoordinate2D?
        /// 上一次回灌的缩放与尺寸，值没变就不再通知，避免同样的循环
        private var lastReportedMetrics: (zoom: Double, width: Double, height: Double)?

        init(onSelectBike: @escaping (BikePin, Bool) -> Void,
             onDropMoved: @escaping (GeoPoint) -> Void,
             onMapCenter: @escaping (GeoPoint) -> Void,
             onMapMetrics: @escaping (Double, Double, Double) -> Void,
             onNoBikeAtCrosshair: @escaping () -> Void,
             onMapTouched: @escaping () -> Void,
             onMapTapped: @escaping () -> Void,
             onLog: @escaping (String) -> Void) {
            self.onSelectBike = onSelectBike
            self.onDropMoved = onDropMoved
            self.onMapCenter = onMapCenter
            self.onMapMetrics = onMapMetrics
            self.onNoBikeAtCrosshair = onNoBikeAtCrosshair
            self.onMapTouched = onMapTouched
            self.onMapTapped = onMapTapped
            self.onLog = onLog
        }

        func updateCallbacks(onSelectBike: @escaping (BikePin, Bool) -> Void,
                             onDropMoved: @escaping (GeoPoint) -> Void,
                             onMapCenter: @escaping (GeoPoint) -> Void,
                             onMapMetrics: @escaping (Double, Double, Double) -> Void,
                             onNoBikeAtCrosshair: @escaping () -> Void,
                             onMapTouched: @escaping () -> Void,
                             onMapTapped: @escaping () -> Void,
                             onLog: @escaping (String) -> Void) {
            self.onSelectBike = onSelectBike
            self.onDropMoved = onDropMoved
            self.onMapCenter = onMapCenter
            self.onMapMetrics = onMapMetrics
            self.onNoBikeAtCrosshair = onNoBikeAtCrosshair
            self.onMapTouched = onMapTouched
            self.onMapTapped = onMapTapped
            self.onLog = onLog
        }

        func apply(userPoint: GeoPoint?, bikes: [BikePin], fences: [Fence],
                   bleBikes: [String], bikeRenderVersion: Int,
                   selectedDistId: String?, dropPoint: GeoPoint?,
                   dropLocked: Bool, satellite: Bool, focusPoint: GeoPoint?, focusVersion: Int,
                   focusFollowGPS: Bool, crosshairVersion: Int) {
            guard let mapView else { return }
            currentFences = fences

            updateUser(userPoint)

            if satellite != lastSatellite {
                lastSatellite = satellite
                mapView.mapType = satellite ? .satellite : .standard
            }

            updateFences(fences)
            updateBikes(bikes, version: bikeRenderVersion,
                        selectedDistId: selectedDistId, ble: bleBikes)
            updateDrop(dropPoint, locked: dropLocked, fences: fences)

            if focusVersion != lastFocusVersion {
                lastFocusVersion = focusVersion
                if let focusPoint {
                    // 回到我的位置才恢复 GPS 跟随；定位到指定车辆时必须停止跟随，
                    // 否则下一次 updateUIView 里 updateUser 会把中心又拉回定位点，
                    // 表现为「提示已定位到车辆，但地图没有移过去」。
                    userMovedMap = !focusFollowGPS
                    didAutoCenter = true
                    mapView.setCenter(
                        CLLocationCoordinate2D(latitude: focusPoint.lat, longitude: focusPoint.lng),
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
                meAnnotation.coordinate = coordinate
            } else {
                let annotation = MAPointAnnotation()
                annotation.coordinate = coordinate
                meAnnotation = annotation
                mapView.addAnnotation(annotation)
            }
            // 与 Android applyLocation 一致：用户手动移动过视角就不再自动回中，
            // 只有点「回到我的位置」（focusOnUser）才恢复跟随。
            guard !userMovedMap else { return }
            didAutoCenter = true
            regionReady = true
            // 与 Android applyLocation 一致：中心已经一致时绝不能再 setCenter。
            // 否则 setCenter → regionDidChange → mapCenter(@Published) → body 重算
            // → updateUIView → setCenter 形成死循环，真机 10 秒后会被 watchdog 杀掉。
            let current = mapView.centerCoordinate
            if abs(current.latitude - coordinate.latitude) < 1e-6,
               abs(current.longitude - coordinate.longitude) < 1e-6 {
                return
            }
            // 与 Android newLatLngZoom(..., 16) 一致：首次定位顺带把缩放拉到 16 级，
            // 否则会停在建图时的默认视野，看起来是「地图被缩放且没在当前位置」。
            if !lastAutoCenterDone {
                lastAutoCenterDone = true
                mapView.setCenter(coordinate, animated: false)
                mapView.setZoomLevel(16, animated: false)
                return
            }
            mapView.setCenter(coordinate, animated: false)
        }

        /// 车辆上屏：整层批量绘制（BikeRenderLayer），不再「一辆车一个 annotation」。
        /// 上万辆车时 annotation 方案要创建上万个 UIView，上屏、布局、拖动都会卡死，
        /// 这也是以前必须裁到 2000 辆、屏幕里的车显示不全的原因。
        private func updateBikes(_ bikes: [BikePin], version: Int,
                                 selectedDistId: String?, ble bleBikes: [String]) {
            guard let mapView, let layer = renderLayer else { return }
            // 版本号由 AppModel 在数据真正变化时 +1，这里 O(1) 判断即可
            var hasher = Hasher()
            hasher.combine(version)
            hasher.combine(selectedDistId ?? "")
            hasher.combine(bleBikes.count)
            let signature = hasher.finalize()
            layer.layout(in: mapView)
            if signature != lastBikesSignature {
                lastBikesSignature = signature
                layer.update(bikes: bikes, bleBikes: bleBikes, selectedDistId: selectedDistId)
                // 第一轮采样后把渲染层的实际尺寸/图标数写进日志：
                // 万一车辆又看不见，直接看这行就能判断是「没画」还是「被盖住」。
                if !loggedLayerDebug {
                    loggedLayerDebug = true
                    onLog("地图车辆层：" + layer.debugSummary
                          + "，地图子视图 \(mapView.subviews.count) 个")
                }
            }
            // 与 Android 相机变化后的三次补判一致：车是采样回来才上屏的，
            // 手势结束时准星下面可能还没有图标，车辆数据到位后再判一次才是真正的「压到即选中」。
            pickCrosshair(mapView, userPicked: false, notifyEmpty: false, pad: 12)
        }

        private func updateFences(_ fences: [Fence]) {
            guard let mapView else { return }
            // 与 Android MapHelper 一致：空围栏结果不清空已有 P 点
            guard !fences.isEmpty else { return }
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

            if let overlays = mapView.overlays, !overlays.isEmpty {
                mapView.removeOverlays(overlays)
            }
            overlayTypes.removeAll()

            if !parkingAnnotations.isEmpty {
                mapView.removeAnnotations(parkingAnnotations)
                parkingAnnotations.removeAll()
                parkingIds.removeAll()
            }

            for fence in fences where fence.points.count >= 3 {
                var points = fence.type == 102
                    ? Self.expanded(fence.points, padding: GeoGeometry.parkingPadMeters)
                    : fence.points.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lng) }
                guard let polygon = MAPolygon(coordinates: &points, count: UInt(points.count)) else { continue }
                overlayTypes[ObjectIdentifier(polygon)] = fence.type
                mapView.add(polygon)
                if fence.type == 102 {
                    let count = Double(fence.points.count)
                    let annotation = MAPointAnnotation()
                    annotation.coordinate = CLLocationCoordinate2D(
                        latitude: fence.points.reduce(0) { $0 + $1.lat } / count,
                        longitude: fence.points.reduce(0) { $0 + $1.lng } / count)
                    parkingAnnotations.append(annotation)
                    parkingIds.insert(ObjectIdentifier(annotation))
                    mapView.addAnnotation(annotation)
                }
            }
        }

        private func updateDrop(_ point: GeoPoint?, locked: Bool, fences: [Fence]) {
            guard let mapView else { return }
            // 拖动中不能用外部状态覆盖红点坐标：拖动本身会触发地图 move/采样刷新，
            // 任何一次 SwiftUI 重算都会把红点拽回起点，表现就是“拖不动/一拖就弹回”。
            if dropDragging { return }
            guard let point else {
                if let dropAnnotation {
                    mapView.removeAnnotation(dropAnnotation)
                    self.dropAnnotation = nil
                }
                return
            }
            let coordinate = CLLocationCoordinate2D(latitude: point.lat, longitude: point.lng)
            let inParking = GeoGeometry.isInParking(point, fences: fences)
            dropLocked = locked
            dropInParking = inParking
            let key = "\(point.lat),\(point.lng):\(locked):\(inParking)"
            if let dropAnnotation {
                dropAnnotation.coordinate = coordinate
                if key != lastDropKey, let view = mapView.view(for: dropAnnotation) {
                    view.image = MapArt.drop(locked: locked, inParking: inParking)
                    view.isDraggable = false
                }
            } else {
                let annotation = MAPointAnnotation()
                annotation.coordinate = coordinate
                dropAnnotation = annotation
                mapView.addAnnotation(annotation)
            }
            lastDropKey = key
        }

        private func pickCrosshair(_ mapView: MAMapView, userPicked: Bool, notifyEmpty: Bool,
                                   pad: CGFloat = 12) {
            guard mapView.bounds.width > 0, mapView.bounds.height > 0 else { return }
            let center = CGPoint(x: mapView.bounds.midX, y: mapView.bounds.midY)
            // 命中测试直接用渲染层栅格化时记下的屏幕位置，不再逐车 convert，
            // 所以屏幕上有一万辆车也不影响判定速度。
            if let pin = renderLayer?.bike(near: center, pad: pad, allowCluster: false) {
                if !userPicked, lastAutoId == pin.distId { return }
                lastAutoId = pin.distId
                onSelectBike(pin, userPicked)
            } else {
                lastAutoId = ""
                if notifyEmpty { onNoBikeAtCrosshair() }
            }
        }

        // MARK: MAMapViewDelegate

        func mapView(_ mapView: MAMapView!, viewFor annotation: MAAnnotation!) -> MAAnnotationView! {
            // 车辆与编码牌不再走 annotation（改由 BikeRenderLayer 整层批量绘制），
            // 这里只剩红点、我的位置、P 点三类。
            let identifier: String
            if let drop = dropAnnotation, annotation === drop {
                identifier = "qx-drop"
            } else if let me = meAnnotation, annotation === me {
                identifier = "qx-me"
            } else if parkingIds.contains(ObjectIdentifier(annotation)) {
                identifier = "qx-parking"
            } else {
                return nil
            }
            guard let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MAAnnotationView)
                ?? MAAnnotationView(annotation: annotation, reuseIdentifier: identifier) else { return nil }
            view.annotation = annotation
            view.canShowCallout = false

            if identifier == "qx-me" {
                view.image = MapArt.me()
                view.centerOffset = .zero
            } else if identifier == "qx-drop" {
                let image = MapArt.drop(locked: dropLocked, inParking: dropInParking)
                view.image = image
                // Android 红点 anchor 为 (0.5, 0.78)
                view.centerOffset = CGPoint(x: 0, y: -image.size.height * 0.28)
                // 拖动由 handleDropPan 统一处理，关闭 SDK 自带长按拖动
                view.isDraggable = false
                // 与 Android dropMarker zIndex(100) 一致：红点永远压在车辆图标上面
                view.zIndex = 100
            } else if identifier == "qx-parking" {
                view.image = MapArt.parking()
                view.centerOffset = .zero
                view.isUserInteractionEnabled = false
            }
            return view
        }

        func mapView(_ mapView: MAMapView!, rendererFor overlay: MAOverlay!) -> MAOverlayRenderer! {
            guard let polygon = overlay as? MAPolygon else {
                return MAOverlayRenderer(overlay: overlay)
            }
            guard let renderer = MAPolygonRenderer(polygon: polygon) else { return nil }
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

        /// 与 Android enableTapToPlaceDrop 的 OnMapClickListener 一致：点空白地图只提示，
        /// 与 Android enableTapToPlaceDrop 的 OnMapClickListener 一致：点空白地图只提示，
        /// 不移动还车点（避免误触）。点在车上则选中——车辆不再走 annotation，
        /// 命中测试由渲染层按栅格化时记下的屏幕位置完成。
        func mapView(_ mapView: MAMapView!, didSingleTappedAt coordinate: CLLocationCoordinate2D) {
            let point = mapView.convert(coordinate, toPointTo: mapView)
            if let layer = renderLayer,
               let pin = layer.bike(near: point, pad: 8, allowCluster: true) {
                lastAutoId = pin.distId
                onSelectBike(pin, true)
                return
            }
            onMapTapped()
        }

        func mapView(_ mapView: MAMapView!, annotationView view: MAAnnotationView!,
                     didChange newState: MAAnnotationViewDragState,
                     fromOldState oldState: MAAnnotationViewDragState) {
            guard newState == .ending,
                  let drop = dropAnnotation,
                  view.annotation === drop else { return }
            onDropMoved(GeoPoint(lat: drop.coordinate.latitude, lng: drop.coordinate.longitude))
        }

        func mapView(_ mapView: MAMapView!, regionDidChangeAnimated animated: Bool) {
            handleRegionChange(mapView, fromUser: false)
        }

        /// 高德会额外告知这次变化是否来自用户手势。用户一旦拖动/缩放地图，
        /// 就不再自动回中，与 Android MapHelper 的 userMovedMap 语义一致；
        /// 只有点「回到我的位置」才会恢复跟随。
        func mapView(_ mapView: MAMapView!, regionDidChangeAnimated animated: Bool,
                     wasUserAction: Bool) {
            if wasUserAction { userMovedMap = true }
            handleRegionChange(mapView, fromUser: wasUserAction)
        }

        /// 手势结束后补判一次准星压车，等价于 Android 相机变化回调里 250ms 后的
        /// autoPickAtCrosshair。拖动过程中区域每帧都在变，不能在那里对上千辆车逐个投影。
        func mapView(_ mapView: MAMapView!, mapDidMoveByUser wasUserAction: Bool) {
            pickCrosshair(mapView, userPicked: false, notifyEmpty: false, pad: 12)
        }

        /// 缩放结束同理（高德的手势结束回调是分开的）。
        func mapView(_ mapView: MAMapView!, mapDidZoomByUser wasUserAction: Bool) {
            pickCrosshair(mapView, userPicked: false, notifyEmpty: false, pad: 12)
        }

        private func handleRegionChange(_ mapView: MAMapView, fromUser: Bool) {
            guard regionReady || userMovedMap else { return }
            let center = mapView.centerCoordinate
            // 位置没变（布局重排、程序化移动）就不要回灌 mapCenter，
            // 否则会触发 SwiftUI 重算 → updateUIView → 再移动地图的反馈环。
            if let last = lastReportedCenter,
               abs(last.latitude - center.latitude) < 1e-7,
               abs(last.longitude - center.longitude) < 1e-7 {
                return
            }
            lastReportedCenter = center
            onMapCenter(GeoPoint(lat: center.latitude, lng: center.longitude))

            let size = mapView.bounds.size
            // 布局完成前 bounds 为 0，上报 0 会让采样网格退化成 6×6 个点。
            guard size.width > 1, size.height > 1 else { return }
            let span = mapView.region.span
            // 上报给采样器的 zoom 必须和 AppModel 的“像素”换算一致：
            // bounds 是 point，先除以屏幕 scale 得到每像素米数，否则采样网格会比屏幕大 3 倍。
            let scale = max(1.0, Double(UIScreen.main.scale))
            let metersPerPixel = span.latitudeDelta * 111_320.0
                / Double(max(1, size.height)) / scale
            let cosLat = max(0.01, cos(center.latitude * Double.pi / 180))
            let zoom = metersPerPixel > 0
                ? log2(156_543.03392 * cosLat / metersPerPixel)
                : 16
            // 缩放和尺寸都没变就不再通知：mapZoom/mapWidth/mapHeight 都是 @Published，
            // 重复赋值同样会触发 body 重算。
            let metrics = (zoom, Double(size.width), Double(size.height))
            if let last = lastReportedMetrics,
               abs(last.zoom - metrics.0) < 0.01,
               abs(last.width - metrics.1) < 0.5,
               abs(last.height - metrics.2) < 0.5 {
                if !fromUser {
                    pickCrosshair(mapView, userPicked: false, notifyEmpty: false, pad: 12)
                }
                return
            }
            lastReportedMetrics = metrics
            onMapMetrics(zoom, Double(size.width), Double(size.height))

            // 用户手势期间不做逐车投影（上千辆车每帧各投影一次会把拖动拖慢），
            // 手势结束后由 mapDidMoveByUser 补判；程序化移动（定位、聚焦车辆）仍在这里判。
            if !fromUser {
                pickCrosshair(mapView, userPicked: false, notifyEmpty: false, pad: 12)
            }
        }

        // MARK: 手势与工具

        func attachGestures(to map: MAMapView) {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleMapGesture))
            pan.cancelsTouchesInView = false
            pan.delegate = self
            map.addGestureRecognizer(pan)
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handleMapGesture))
            pinch.cancelsTouchesInView = false
            pinch.delegate = self
            map.addGestureRecognizer(pinch)
            // 与 Android installDropDrag 一致：手指按在红点上立刻进入拖动。
            // 这里用 minimumPressDuration = 0 的长按手势代替 pan：
            // pan 要移动约 10pt 才识别，这段时间地图手势会先跑，表现为
            // 「要按住一会才拖得动」「拖动只走一点点就停」。
            let dropDrag = UILongPressGestureRecognizer(target: self, action: #selector(handleDropDrag(_:)))
            dropDrag.minimumPressDuration = 0
            dropDrag.allowableMovement = .greatestFiniteMagnitude
            dropDrag.cancelsTouchesInView = false
            dropDrag.delegate = self
            map.addGestureRecognizer(dropDrag)
            dropDragGesture = dropDrag
        }

        @objc private func handleMapGesture() {
            userMovedMap = true
            // 与 Android setOnMapTouch 一致：用户重新操作地图就解除刚选过车的准星保护
            onMapTouched()
        }

        @MainActor
        @objc private func handleDropDrag(_ gesture: UILongPressGestureRecognizer) {
            guard let mapView, let drop = dropAnnotation else { return }
            let location = gesture.location(in: mapView)
            switch gesture.state {
            case .began:
                // 只允许单指拖红点：双指是缩放，绝不拿它拖红点
                guard !dropLocked, gesture.numberOfTouches == 1,
                      dropHit(mapView: mapView, drop: drop, at: location) else { return }
                dropDragging = true
                dropMoved = false
                dropStartPoint = location
                dropGrabAnchor = mapView.convert(drop.coordinate, toPointTo: mapView)
                // 按下的瞬间就停掉平移和缩放：红点不会被地图带着跑
                mapView.isScrollEnabled = false
                mapView.isZoomEnabled = false
                // 抓住红点的提示
                Haptics.tap()
            case .changed:
                guard dropDragging else { return }
                // 中途多了一根手指（想缩放）就立刻放弃拖动，恢复地图手势
                guard gesture.numberOfTouches == 1 else {
                    finishDropDrag(mapView: mapView, commit: false)
                    return
                }
                // 手指要真的动过才算拖动，纯点一下不算
                if !dropMoved,
                   hypot(location.x - dropStartPoint.x, location.y - dropStartPoint.y) > 2 {
                    dropMoved = true
                }
                // 按手指位移量平移红点，而不是直接把红点贴到手指下面：
                // 抓在红点边缘时（判定圈比圆点大）原来会瞬移十几米。
                let anchor = CGPoint(x: dropGrabAnchor.x + (location.x - dropStartPoint.x),
                                     y: dropGrabAnchor.y + (location.y - dropStartPoint.y))
                let coordinate = mapView.convert(anchor, toCoordinateFrom: mapView)
                drop.coordinate = coordinate
                // 拖动过程中不逐帧重建图标（Android 也只在抬手后改色），
                // 只在 P 点内外状态变化时换图，否则拖动会明显掉帧。
                let inParking = GeoGeometry.isInParking(
                    GeoPoint(lat: coordinate.latitude, lng: coordinate.longitude), fences: currentFences)
                if inParking != dropInParking {
                    dropInParking = inParking
                    mapView.view(for: drop)?.image = MapArt.drop(locked: dropLocked, inParking: dropInParking)
                    // 进/出 P 点给一次轻反馈
                    Haptics.tap()
                }
            case .ended, .cancelled, .failed:
                finishDropDrag(mapView: mapView, commit: gesture.state == .ended)
            default:
                break
            }
        }

        /// 结束拖动：恢复地图手势，真的拖动过才回写坐标
        @MainActor
        private func finishDropDrag(mapView: MAMapView, commit: Bool) {
            let wasDragging = dropDragging
            let moved = dropMoved
            dropDragging = false
            dropMoved = false
            // 无论是否真的拖过都要恢复，否则点一下红点地图就再也不能平移/缩放
            if !mapView.isScrollEnabled { mapView.isScrollEnabled = true }
            if !mapView.isZoomEnabled { mapView.isZoomEnabled = true }
            guard wasDragging, moved, commit, let drop = dropAnnotation else { return }
            let coordinate = drop.coordinate
            onDropMoved(GeoPoint(lat: coordinate.latitude, lng: coordinate.longitude))
            // 落点确认
            Haptics.strong()
        }

        /// 只有按在红点图标本体上且未锁定时才让 dropPan 参与手势：
        /// 其余情况完全不接收触摸，地图平移/缩放不受影响。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            // 其它手势（地图移动/缩放的监视者）照常接收，否则 userMovedMap 永远收不到
            guard gestureRecognizer === dropDragGesture else { return true }
            guard let mapView, let drop = dropAnnotation, !dropLocked else { return false }
            return dropHit(mapView: mapView, drop: drop, at: touch.location(in: mapView))
        }

        /// 红点命中判定：只覆盖红点图标本体再外扩一圈手指余量（约 44pt 直径）。
        /// 安卓那边是「62dp 半径 + 中心上移 20dp」，红点本体只有 20pt，等于点在离红点
        /// 一厘米多的地方也会抓走红点；这里按图标实际大小判定，点空白处就正常平移地图。
        private func dropHit(mapView: MAMapView, drop: MAAnnotation, at point: CGPoint) -> Bool {
            var center: CGPoint
            var radius: CGFloat = 22
            if let view = mapView.view(for: drop), view.bounds.width > 0, let parent = view.superview {
                // 标注视图的 frame 在标注图层坐标系里，换算到地图坐标系再比
                center = mapView.convert(view.center, from: parent)
                radius = max(view.bounds.width, view.bounds.height) / 2 + 12
            } else {
                let anchor = mapView.convert(drop.coordinate, toPointTo: mapView)
                // 与 viewForAnnotation 的 centerOffset 一致：20pt 图标中心在坐标点上方 5.6pt
                center = CGPoint(x: anchor.x, y: anchor.y - 5.6)
            }
            return hypot(point.x - center.x, point.y - center.y) < radius
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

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
#endif
