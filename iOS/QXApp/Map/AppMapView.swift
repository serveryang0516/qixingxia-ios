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
            onMapTapped: onMapTapped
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
        context.coordinator.mapView = map
        context.coordinator.attachGestures(to: map)
        return map
    }

    func updateUIView(_ mapView: MAMapView, context: Context) {
        context.coordinator.updateCallbacks(
            onSelectBike: onSelectBike, onDropMoved: onDropMoved, onMapCenter: onMapCenter,
            onMapMetrics: onMapMetrics, onNoBikeAtCrosshair: onNoBikeAtCrosshair,
            onMapTouched: onMapTouched, onMapTapped: onMapTapped)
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
                    onMapTouched: onMapTouched, onMapTapped: onMapTapped)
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

        private var bikeAnnotations: [String: MAPointAnnotation] = [:]
        private var bikeModels: [ObjectIdentifier: (pin: BikePin, count: Int, selected: Bool, ble: Bool)] = [:]
        /// 编码牌独立的 annotation（key 为车位 key），始终画在所有车标之上
        private var bikeLabels: [String: MAPointAnnotation] = [:]
        private var labelModels: [ObjectIdentifier: (suffix: String, selected: Bool)] = [:]
        private var labelIDs: Set<ObjectIdentifier> = []
        /// 每辆车当前图标外观的指纹，外观没变就不重设 image（上千辆车时是主要卡顿来源）
        private var bikeAppearance: [ObjectIdentifier: String] = [:]

        static func appearanceKey(bike: BikePin, selected: Bool, flagged: Bool, count: Int) -> String {
            let suffix = bike.bikeNo.count >= 4 ? String(bike.bikeNo.suffix(4)) : ""
            // batteryFlag==1 会让电量条强制变红（Android PinFactory.bike），外观指纹必须带上
            return "\(bike.battery)|\(bike.batteryFlag)|\(selected ? 1 : 0)|\(flagged ? 1 : 0)|\(count)|\(suffix)"
        }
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
        /// 最近一次收到的车辆数据：视野变了要按新视野重新挑选要显示的车，
        /// 不能再等下一轮采样才更新（否则拖到新区域后地图上还是旧视野那批车）。
        private var cachedBikes: [BikePin] = []
        private var cachedBle: [String] = []
        private var cachedSelectedDistId: String?
        private var cachedVersion = 0
        /// 待添加的车标队列：采样一次回来上千辆，如果在一帧里全 addAnnotation 出去，
        /// 这一帧就会卡住（用户看到的就是「加载中地图卡顿」）。这里分帧添加。
        private var pendingAddQueue: [MAPointAnnotation] = []
        private var addScheduled = false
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

        private func updateBikes(_ bikes: [BikePin], version: Int,
                                 selectedDistId: String?, ble bleBikes: [String],
                                 pickAfter: Bool = true) {
            guard let mapView else { return }
            cachedBikes = bikes
            cachedBle = bleBikes
            cachedSelectedDistId = selectedDistId
            cachedVersion = version
            // 只显示当前视野内的车：屏幕外的车如果也建 annotation，
            // 采样累计到一两千辆后，SDK 每帧都要为这些看不见的图标做布局，
            // 拖动就会明显发卡 —— 这是「车多就卡」的主因。
            // 这里按 ±1 屏取（视野外的邻居区域也留着），拖动不超过半屏都不必重建。
            let region = mapView.region
            let halfLat = max(region.span.latitudeDelta, 1e-6)
            let halfLng = max(region.span.longitudeDelta, 1e-6)
            // 版本号由 AppModel 在数据真正变化时 +1，这里 O(1) 判断即可。
            // 原来每帧对上千辆车做哈希，车辆一多拖动就发卡。
            var hasher = Hasher()
            hasher.combine(version)
            hasher.combine(selectedDistId ?? "")
            hasher.combine(bleBikes.count)
            // 视野也进签名（约 40 米粒度）：拖到新区域后要按新视野重新挑选车标
            hasher.combine(Int((region.center.latitude * 2500).rounded()))
            hasher.combine(Int((region.center.longitude * 2500).rounded()))
            hasher.combine(Int((region.span.latitudeDelta * 20000).rounded()))
            let signature = hasher.finalize()
            guard signature != lastBikesSignature else { return }
            lastBikesSignature = signature
            // 集合按需构造：放在上面的短路之后，避免每次 body 更新都白建一个 Set
            let ble = Set(bleBikes)
            // 车多时不再逐辆挂编码牌：一台车要两个 annotation，密集时牌本身
            // 也叠在一起看不清，砍掉能把绘制量直接减半。按「视野内」数量判断，
            // 因为屏幕上真正要画的只有视野内这些车。
            var visibleCount = 0
            for bike in bikes
            where abs(bike.lat - region.center.latitude) <= halfLat
                && abs(bike.lng - region.center.longitude) <= halfLng {
                visibleCount += 1
            }
            let showLabels = visibleCount <= 400

            var wanted: [String: BikePin] = [:]
            var clusterKeys = Set<String>()
            // 本帧要新加的车标先攒着，循环结束后分帧加进地图
            var pendingAdds: [MAPointAnnotation] = []
            for bike in bikes {
                guard abs(bike.lat - region.center.latitude) <= halfLat,
                      abs(bike.lng - region.center.longitude) <= halfLng else { continue }
                guard !bike.distId.isEmpty || !bike.bikeNo.isEmpty else { continue }
                if max(1, bike.count) > 1 {
                    let key = Self.coordinateKey(lat: bike.lat, lng: bike.lng)
                    guard clusterKeys.insert(key).inserted else { continue }
                    wanted["c:" + key] = bike
                } else {
                    // 与 Android 一致：distId 每轮会变，Marker key 必须用坐标，避免整批删建
                    wanted["b:" + Self.coordinateKey(lat: bike.lat, lng: bike.lng)] = bike
                }
            }

            var selectedKeys = Set<String>()
            if let selectedDistId, let selected = bikes.first(where: { $0.distId == selectedDistId }) {
                selectedKeys.insert(Self.coordinateKey(lat: selected.lat, lng: selected.lng))
            }

            for (key, annotation) in bikeAnnotations where wanted[key] == nil {
                fadeOutAndRemove(annotation)
                bikeAnnotations.removeValue(forKey: key)
                bikeModels.removeValue(forKey: ObjectIdentifier(annotation))
                bikeAppearance.removeValue(forKey: ObjectIdentifier(annotation))
                if let label = bikeLabels.removeValue(forKey: key) {
                    fadeOutAndRemove(label)
                    labelIDs.remove(ObjectIdentifier(label))
                    labelModels.removeValue(forKey: ObjectIdentifier(label))
                }
            }

            for (key, bike) in wanted {
                let coordinate = CLLocationCoordinate2D(latitude: bike.lat, longitude: bike.lng)
                let isCluster = max(1, bike.count) > 1
                let selected = isCluster
                    ? selectedKeys.contains(Self.coordinateKey(lat: bike.lat, lng: bike.lng))
                    : bike.distId == (selectedDistId ?? "")
                let flagged = !bike.bikeNo.isEmpty && ble.contains(bike.bikeNo)
                let appearance = Self.appearanceKey(bike: bike, selected: selected,
                                                    flagged: flagged, count: max(1, bike.count))
                if let annotation = bikeAnnotations[key] {
                    let oldSelected = bikeModels[ObjectIdentifier(annotation)]?.selected ?? false
                    let oldAppearance = bikeAppearance[ObjectIdentifier(annotation)]
                    // 坐标没变就不重复赋值：高德每次改 coordinate 都会重排 marker，
                    // 上千辆车每轮都赋值会明显卡顿。
                    if abs(annotation.coordinate.latitude - bike.lat) > 1e-7
                        || abs(annotation.coordinate.longitude - bike.lng) > 1e-7 {
                        annotation.coordinate = coordinate
                    }
                    bikeModels[ObjectIdentifier(annotation)] = (bike, max(1, bike.count), selected, flagged)
                    if oldSelected != selected {
                        // 高德的 zIndex 只在 viewForAnnotation / didAddAnnotationViews 里生效，
                        // 运行时改无效。选中状态变化时换一个新的 annotation 重新添加，
                        // 视图会按新层级重建，选中的车才能浮到其它车标上面。
                        mapView.removeAnnotation(annotation)
                        bikeModels.removeValue(forKey: ObjectIdentifier(annotation))
                        bikeAppearance.removeValue(forKey: ObjectIdentifier(annotation))
                        let fresh = MAPointAnnotation()
                        fresh.coordinate = coordinate
                        bikeAnnotations[key] = fresh
                        bikeModels[ObjectIdentifier(fresh)] = (bike, max(1, bike.count), selected, flagged)
                        pendingAdds.append(fresh)
                    } else if oldAppearance != appearance, let view = mapView.view(for: annotation) {
                        // 外观没变就跳过：几千辆车每轮重设 image 是主要的卡顿来源。
                        view.image = MapArt.bike(pin: bike, selected: selected,
                                                 count: max(1, bike.count), ble: flagged)
                        bikeAppearance[ObjectIdentifier(annotation)] = appearance
                    }
                } else {
                    let annotation = MAPointAnnotation()
                    annotation.coordinate = coordinate
                    bikeAnnotations[key] = annotation
                    bikeModels[ObjectIdentifier(annotation)] = (bike, max(1, bike.count), selected, flagged)
                    bikeAppearance[ObjectIdentifier(annotation)] = appearance
                    pendingAdds.append(annotation)
                }

                // 编码牌单独一层：安卓把牌画在 96×128 图内，密集时会被相邻车的黄圆盖住；
                // 这里拆成独立 annotation 并置顶，牌永远完整、且仍居中于圆心正下方。
                let suffix = bike.bikeNo.count >= 4 ? String(bike.bikeNo.suffix(4)) : ""
                let needLabel = showLabels && !suffix.isEmpty && max(1, bike.count) == 1
                if !needLabel {
                    if let label = bikeLabels.removeValue(forKey: key) {
                        fadeOutAndRemove(label)
                        labelIDs.remove(ObjectIdentifier(label))
                        labelModels.removeValue(forKey: ObjectIdentifier(label))
                    }
                } else if let label = bikeLabels[key] {
                    let old = labelModels[ObjectIdentifier(label)]
                    if old?.suffix != suffix || old?.selected != selected,
                       let view = mapView.view(for: label) {
                        view.image = MapArt.bikeLabel(suffix: suffix, selected: selected)
                        labelModels[ObjectIdentifier(label)] = (suffix, selected)
                    }
                    if abs(label.coordinate.latitude - bike.lat) > 1e-7
                        || abs(label.coordinate.longitude - bike.lng) > 1e-7 {
                        label.coordinate = coordinate
                    }
                } else {
                    let label = MAPointAnnotation()
                    label.coordinate = coordinate
                    bikeLabels[key] = label
                    labelIDs.insert(ObjectIdentifier(label))
                    labelModels[ObjectIdentifier(label)] = (suffix, selected)
                    pendingAdds.append(label)
                }
            }
            if !pendingAdds.isEmpty { enqueueAdds(pendingAdds) }

            // 与 Android 相机变化后 900/1800/3000ms 的三次补判一致：车是采样回来才上屏的，
            // 手势结束时准星下面可能还没有图标，车辆数据到位后再判一次才是真正的「压到即选中」。
            if pickAfter {
                pickCrosshair(mapView, userPicked: false, notifyEmpty: false, pad: 12)
            }
        }

        /// 分帧把车标加进地图：每帧最多 120 个。采样一次回来几百上千辆，
        /// 如果在一帧里全 addAnnotation，这一帧就会卡死（就是「加载中地图卡顿」）。
        private func enqueueAdds(_ annotations: [MAPointAnnotation]) {
            pendingAddQueue.append(contentsOf: annotations)
            scheduleAdd()
        }

        private func scheduleAdd() {
            guard !addScheduled, !pendingAddQueue.isEmpty else { return }
            addScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.addScheduled = false
                guard let mapView = self.mapView else {
                    self.pendingAddQueue.removeAll()
                    return
                }
                let count = min(120, self.pendingAddQueue.count)
                let batch = Array(self.pendingAddQueue.prefix(count))
                self.pendingAddQueue.removeFirst(count)
                mapView.addAnnotations(batch)
                if !self.pendingAddQueue.isEmpty { self.scheduleAdd() }
            }
        }

        /// 车辆标识不做「瞬间出现/消失」：移除时先淡出再删 annotation。
        private func fadeOutAndRemove(_ annotation: MAPointAnnotation) {
            // 还没加进地图的直接从待加队列里撤掉，否则会被补加回来
            if let index = pendingAddQueue.firstIndex(where: { $0 === annotation }) {
                pendingAddQueue.remove(at: index)
                return
            }
            guard let mapView else { return }
            guard let view = mapView.view(for: annotation) else {
                mapView.removeAnnotation(annotation)
                return
            }
            UIView.animate(withDuration: 0.18, delay: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction],
                           animations: { view.alpha = 0 },
                           completion: { _ in mapView.removeAnnotation(annotation) })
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
            var best: (key: String, pin: BikePin)?
            var bestDistance = CGFloat.greatestFiniteMagnitude
            for (key, annotation) in bikeAnnotations {
                guard let model = bikeModels[ObjectIdentifier(annotation)], model.count <= 1 else { continue }
                let point = mapView.convert(annotation.coordinate, toPointTo: mapView)
                let halfWidth: CGFloat = 16
                let height: CGFloat = 43
                if center.x < point.x - halfWidth - pad || center.x > point.x + halfWidth + pad { continue }
                if center.y < point.y - height - pad || center.y > point.y + pad { continue }
                let visualCenter = CGPoint(x: point.x, y: point.y - height / 2)
                let distance = hypot(visualCenter.x - center.x, visualCenter.y - center.y)
                if distance < bestDistance {
                    bestDistance = distance
                    best = (key, model.pin)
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

        // MARK: MAMapViewDelegate

        func mapView(_ mapView: MAMapView!, viewFor annotation: MAAnnotation!) -> MAAnnotationView! {
            let identifier: String
            if let drop = dropAnnotation, annotation === drop {
                identifier = "qx-drop"
            } else if let me = meAnnotation, annotation === me {
                identifier = "qx-me"
            } else if parkingIds.contains(ObjectIdentifier(annotation)) {
                identifier = "qx-parking"
            } else if labelIDs.contains(ObjectIdentifier(annotation)) {
                identifier = "qx-bikelabel"
            } else {
                identifier = "qx-bike"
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
                // 与 Android dropMarker zIndex(100) 一致：红点永远压在车辆图标和编码牌上面
                view.zIndex = 100
            } else if identifier == "qx-parking" {
                view.image = MapArt.parking()
                view.centerOffset = .zero
                view.isUserInteractionEnabled = false
            } else if identifier == "qx-bikelabel" {
                // 编码牌：24×7.33，中心落在坐标上方 7.33pt
                // （安卓 96×128 画布中牌 y 95~117，图片底 128 对齐坐标）。
                if let model = labelModels[ObjectIdentifier(annotation)] {
                    view.image = MapArt.bikeLabel(suffix: model.suffix, selected: model.selected)
                }
                view.centerOffset = CGPoint(x: 0, y: -7.33)
                view.isUserInteractionEnabled = false
                // 高于所有车标（选中车圆标是 20），编码牌永远完整可见。
                view.zIndex = 60
                fadeIn(view)
            } else if let model = bikeModels[ObjectIdentifier(annotation)] {
                let image = MapArt.bike(pin: model.pin, selected: model.selected,
                                        count: model.count, ble: model.ble)
                view.image = image
                // 圆标只画到圆底（含电量条，28.67 高），安卓里整张 96×128 图底对齐坐标，
                // 所以这里用 H/2 - 42.67 把圆标放回原来的位置，编码牌再单独叠在下方。
                view.centerOffset = CGPoint(x: 0, y: image.size.height / 2 - 42.67)
                // 选中的车压在其它车上面，否则被周围的黄标盖住，看不出选中的是哪一辆。
                // zIndex 只在 viewForAnnotation / didAddAnnotationViews 里设置有效。
                view.zIndex = model.selected ? 20 : 0
                fadeIn(view)
            }
            return view
        }

        /// 车辆标识淡入：新建 marker 时 alpha 0 → 1，避免成片「刷」地一下出现。
        /// 放在 viewForAnnotation 里而不是 didAddAnnotationViews，是因为后者在这个
        /// SDK 里不一定回调（之前写在那里完全没有效果）。
        private func fadeIn(_ view: MAAnnotationView) {
            view.alpha = 0
            DispatchQueue.main.async {
                UIView.animate(withDuration: 0.22, delay: 0, options: [.allowUserInteraction],
                               animations: { view.alpha = 1 })
            }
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

        func mapView(_ mapView: MAMapView!, didSelect view: MAAnnotationView!) {
            guard let annotation = view.annotation,
                  let model = bikeModels[ObjectIdentifier(annotation)] else { return }
            lastAutoId = model.pin.distId
            onSelectBike(model.pin, true)
        }

        /// 与 Android enableTapToPlaceDrop 的 OnMapClickListener 一致：点空白地图只提示，
        /// 不移动还车点（避免误触）；点在车标上不会走到这里。
        func mapView(_ mapView: MAMapView!, didSingleTappedAt coordinate: CLLocationCoordinate2D) {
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
            // 视野变了就按新视野重新挑选要显示的车标：拖动到新区域后立刻能看到那里的车，
            // 不必等下一轮采样回来。必须放到下一个 runloop：在 regionDidChange 回调里
            // 同步增删标注 / 改选中状态，高德和 SwiftUI 都在更新中，真机上会直接闪退。
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mapView != nil else { return }
                self.updateBikes(self.cachedBikes, version: self.cachedVersion,
                                 selectedDistId: self.cachedSelectedDistId,
                                 ble: self.cachedBle, pickAfter: false)
            }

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

        /// 与 Android MapHelper.keyOf 一致：坐标按 5 位小数（约 1 米）取整做 Marker key。
        /// distId 每轮会变不能用；5 位小数的容差能把同一个车位在相邻两轮里稳定匹配上。
        private static func coordinateKey(lat: Double, lng: Double) -> String {
            "\(Int((lat * 100_000).rounded()))_\(Int((lng * 100_000).rounded()))"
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
