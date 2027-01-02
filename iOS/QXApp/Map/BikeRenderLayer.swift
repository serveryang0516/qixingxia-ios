import UIKit
import CoreLocation

#if canImport(MAMapKit)
import MAMapKit

/// 车辆渲染层：屏幕上的所有车辆由这一个视图统一绘制。
///
/// 为什么不用 annotation：高德里每辆车就是一个 MAAnnotationView（一个 UIView），
/// 上千辆时上屏、布局、拖动都要主线程逐个处理，必然卡；上万辆更是内存和布局直接爆掉，
/// 所以原来的做法只能裁到 2000 辆，永远显示不全。
///
/// 这里的做法：
/// 1. 车辆数据变化、缩放变化、或平移超过缓存余量时才「栅格化」一次：
///    先用两次 convert 校准「每度经纬度折合多少 pt」，再把每辆车按基准中心算成屏幕坐标，
///    只保留屏幕附近的、按外观取缓存好的图标（不再逐车建 UIView）；
/// 2. 拖动过程中每帧只根据地图中心位移给整层做一次平移（GPU 合成，零绘制开销），
///    所以哪怕屏幕里有一万辆车也不掉帧；
/// 3. 点选车辆、准星压车直接用栅格化时记下的位置做命中测试，不再逐车投影。
final class BikeRenderLayer: UIView {

    private struct Item {
        let rect: CGRect
        let image: UIImage
        let bike: BikePin
        let isCluster: Bool
    }

    weak var mapView: MAMapView?

    private var bikes: [BikePin] = []
    private var bleNos: Set<String> = []
    private var selectedDistId: String?

    /// 栅格化基准：中心点、缩放、每度经纬度的点数
    private var baseCenter = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    private var baseValid = false
    private var baseZoom: CGFloat = 0
    private var pxPerLat: Double = 0
    private var pxPerLng: Double = 0
    private var items: [Item] = []
    /// 图层比地图大出来的那一圈：拖动在这个范围内只做平移，不重新绘制
    private var margin = CGPoint.zero
    private var link: CADisplayLink?
    /// 缩放是否还在进行：缩放过程中只做整体变换跟随，停下 0.2 秒才精确重绘
    private var lastTickZoom: CGFloat = -999
    private var lastZoomChangeAt = Date.distantPast

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 输入

    /// 车辆数据变化（每轮采样一次）：整层重新栅格化
    func update(bikes: [BikePin], bleBikes: [String], selectedDistId: String?) {
        self.bikes = bikes
        // 蓝牙证据只是用来换图标配色，集合构造一次，后面每辆车只查表
        self.bleNos = bleBikes.isEmpty ? [] : Set(bleBikes)
        self.selectedDistId = selectedDistId
        render()
    }

    /// 与地图同步大小，并保证整层比地图大一圈（给拖动留余量）
    func layout(in mapView: MAMapView) {
        self.mapView = mapView
        var bounds = mapView.bounds
        // 首帧地图还没完成布局时 bounds 是 0，直接用会让整层变成 0×0、一辆车都画不出来
        // （日志里就是「车辆层 0x0，图标 0 个」）。这里先用屏幕尺寸兜底，真实尺寸到了再重排。
        if bounds.width < 8 || bounds.height < 8 {
            bounds = CGRect(origin: .zero, size: UIScreen.main.bounds.size)
        }
        let mx = bounds.width * 0.28
        let my = bounds.height * 0.28
        let target = CGRect(x: bounds.midX - bounds.width / 2 - mx,
                            y: bounds.midY - bounds.height / 2 - my,
                            width: bounds.width + mx * 2,
                            height: bounds.height + my * 2)
        margin = CGPoint(x: mx, y: my)
        if frame != target {
            frame = target
            render()
        }
    }

    // MARK: - 栅格化

    /// 把当前车辆按屏幕位置算成「图标 + 矩形」，交给 draw 一次性画出来
    private func render() {
        guard let mapView, bounds.width > 8, bounds.height > 8 else { return }
        let center = mapView.centerCoordinate
        let p0 = mapView.convert(center, toPointTo: mapView)
        // 用两个 0.002 度的探针实测屏幕比例，不依赖 SDK 的 zoom 口径
        let pLat = mapView.convert(
            CLLocationCoordinate2D(latitude: center.latitude + 0.002, longitude: center.longitude),
            toPointTo: mapView)
        let pLng = mapView.convert(
            CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude + 0.002),
            toPointTo: mapView)
        let latScale = Double(abs(pLat.y - p0.y)) / 0.002
        let lngScale = Double(abs(pLng.x - p0.x)) / 0.002
        guard latScale > 0.0001, lngScale > 0.0001 else { return }

        baseCenter = center
        baseZoom = mapView.zoomLevel
        pxPerLat = latScale
        pxPerLng = lngScale
        baseValid = true

        // 图层坐标 = 地图坐标 + 这一圈偏移（图层比地图大 margin）
        let offsetX = bounds.midX - mapView.bounds.midX
        let offsetY = bounds.midY - mapView.bounds.midY
        let clip = bounds.insetBy(dx: 2, dy: 2)
        // 车少的时候才画「车号后四位」编码牌：牌是按车号缓存的，
        // 上千辆车时每辆车一张小图，缓存和绘制都会明显变慢，字也挤在一起看不清。
        let showLabel = bikes.count <= 200

        var list: [Item] = []
        list.reserveCapacity(min(bikes.count, 6000))
        var selectedItem: Item?
        for bike in bikes {
            let sx = p0.x + CGFloat((bike.lng - center.longitude) * lngScale)
            let sy = p0.y - CGFloat((bike.lat - center.latitude) * latScale)
            let count = max(1, bike.count)
            let isCluster = count > 1
            let selected = bike.distId == (selectedDistId ?? "")
            let flagged = !bike.bikeNo.isEmpty && bleNos.contains(bike.bikeNo)
            let image = showLabel
                ? MapArt.bikeWithLabel(pin: bike, selected: selected, count: count, ble: flagged)
                : MapArt.bike(pin: bike, selected: selected, count: count, ble: flagged)
            let size = image.size
            // 与 annotation 方案的锚点保持一致：坐标点落在 96×128 画布底部，即图标底边
            let rect = CGRect(x: sx + offsetX - size.width / 2,
                              y: sy + offsetY - 42.67,
                              width: size.width, height: size.height)
            guard clip.intersects(rect) else { continue }
            let item = Item(rect: rect, image: image, bike: bike, isCluster: isCluster)
            list.append(item)
            if selected { selectedItem = item }
        }
        // 选中的车最后画，保证压在周围车标之上
        if let selectedItem, let index = list.firstIndex(where: { $0.bike.distId == selectedItem.bike.distId }) {
            list.remove(at: index)
            list.append(selectedItem)
        }

        items = list
        transform = .identity
        setNeedsDisplay()
        // 立刻同步绘制一次：只 setNeedsDisplay 的话本帧显示的还是上一次的内容，
        // 而 transform 已经清零，拖动时就会看到车标「跳一下再归位」。
        layer.displayIfNeeded()
        // 绘制期间地图可能又移动了，这里按最新投影把整层对齐，保证这一帧就是准的。
        alignTransform()
    }

    /// 按地图最新投影把整层对到正确位置：用基准中心点现在落在屏幕哪里，直接平移过去。
    private func alignTransform() {
        guard let mapView, baseValid, bounds.width > 8 else { return }
        let anchor = mapView.convert(baseCenter, toPointTo: mapView)
        let probe = mapView.convert(
            CLLocationCoordinate2D(latitude: baseCenter.latitude, longitude: baseCenter.longitude + 0.002),
            toPointTo: mapView)
        let perLng = abs(Double(probe.x - anchor.x)) / 0.002
        guard perLng > 0.0001 else { return }
        let scale = CGFloat(perLng / pxPerLng)
        let dx = anchor.x - mapView.bounds.midX
        let dy = anchor.y - mapView.bounds.midY
        let next = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
        if transform != next { transform = next }
    }

    override func draw(_ rect: CGRect) {
        guard !items.isEmpty else { return }
        for item in items {
            item.image.draw(in: item.rect)
        }
    }

    // MARK: - 跟随地图

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            link?.invalidate()
            link = nil
        } else if link == nil {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    deinit { link?.invalidate() }

    /// 每帧用地图自己的投影量「基准中心点现在在屏幕哪里」，再整层平移过去。
    /// 不能拿 centerCoordinate 的经纬度差自己算：地图瓦片是异步渲染的，
    /// 与 centerCoordinate 差一两帧，表现就是拖动时车辆整体错位、松手又跳回。
    @objc private func tick() {
        guard let mapView, baseValid, bounds.width > 8 else { return }
        let anchor = mapView.convert(baseCenter, toPointTo: mapView)
        let probe = mapView.convert(
            CLLocationCoordinate2D(latitude: baseCenter.latitude, longitude: baseCenter.longitude + 0.002),
            toPointTo: mapView)
        let perLng = abs(Double(probe.x - anchor.x)) / 0.002
        guard perLng > 0.0001 else { return }
        let scale = CGFloat(perLng / pxPerLng)
        let dx = anchor.x - mapView.bounds.midX
        let dy = anchor.y - mapView.bounds.midY

        if abs(scale - 1) > 0.02 {
            if abs(mapView.zoomLevel - lastTickZoom) > 0.0005 {
                lastTickZoom = mapView.zoomLevel
                lastZoomChangeAt = Date()
            }
            // 缩放过程中用整层等比跟随（图标会被短暂放大），停手 0.2 秒后再精确重绘：
            // 上万辆车每帧重绘会明显掉帧。
            if Date().timeIntervalSince(lastZoomChangeAt) > 0.2 {
                render()
                return
            }
        } else if abs(dx) > margin.x * 0.9 || abs(dy) > margin.y * 0.9 {
            // 平移超出缓存余量才重新栅格化（render 内部会重新对齐）
            render()
            return
        }

        alignTransform()
    }

    // MARK: - 命中测试

    /// 屏幕坐标上命中的车辆（点选车辆、准星压车共用）
    func bike(near screenPoint: CGPoint, pad: CGFloat, allowCluster: Bool) -> BikePin? {
        guard baseValid, let mapView, !items.isEmpty else { return nil }
        let local = layerPoint(from: screenPoint, mapView: mapView)
        var best: BikePin?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for item in items {
            if item.isCluster && !allowCluster { continue }
            guard item.rect.insetBy(dx: -pad, dy: -pad).contains(local) else { continue }
            let distance = hypot(local.x - item.rect.midX, local.y - item.rect.midY)
            if distance < bestDistance {
                bestDistance = distance
                best = item.bike
            }
        }
        return best
    }

    /// 屏幕坐标 → 图层坐标（用当前变换的逆变换算，缩放/平移都能对上）
    private func layerPoint(from screen: CGPoint, mapView: MAMapView) -> CGPoint {
        let offsetX = bounds.midX - mapView.bounds.midX
        let offsetY = bounds.midY - mapView.bounds.midY
        return CGPoint(x: screen.x + offsetX, y: screen.y + offsetY)
            .applying(transform.inverted())
    }

    /// 运行日志用：排查「车没画出来」时看这一行就够
    var debugSummary: String {
        let size = frame.size
        return "车辆层 \(Int(size.width))x\(Int(size.height))，图标 \(items.count) 个，"
            + "车 \(bikes.count) 辆，基准 \(baseValid ? "已校准" : "未校准")"
    }
}

#endif
