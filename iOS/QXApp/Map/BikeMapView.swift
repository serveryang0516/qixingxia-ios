import UIKit
import SwiftUI
import WebKit

/// 地图：复用本地 Leaflet + 高德瓦片页面，全部坐标统一为 GCJ-02。
/// 通过 AndroidBike shim 推送车辆/围栏，并用 qx 回传点击、还车点和地图中心。
struct BikeMapView: UIViewRepresentable {

    var userPoint: GeoPoint?
    var bikes: [BikePin]
    var fences: [Fence]
    var bleBikes: [String]
    var selectedDistId: String?
    var dropPoint: GeoPoint?
    var dropLocked: Bool
    var satellite: Bool
    var focusPoint: GeoPoint?
    var focusVersion: Int
    var onSelectBike: (BikePin) -> Void
    var onDropMoved: (GeoPoint) -> Void
    var onMapCenter: (GeoPoint) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        controller.add(context.coordinator, name: "qx")
        controller.addUserScript(WKUserScript(
            source: Self.bridgeScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.navigationDelegate = context.coordinator

        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "map") {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        context.coordinator.webView = webView
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.updateCallbacks(onSelectBike: onSelectBike, onDropMoved: onDropMoved,
                                            onMapCenter: onMapCenter)
        context.coordinator.apply(userPoint: userPoint, bikes: bikes, fences: fences,
                                  bleBikes: bleBikes, selectedDistId: selectedDistId,
                                  dropPoint: dropPoint, dropLocked: dropLocked,
                                  satellite: satellite, focusPoint: focusPoint,
                                  focusVersion: focusVersion)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelectBike: onSelectBike, onDropMoved: onDropMoved, onMapCenter: onMapCenter)
    }

    /// 页面里的桥接对象：数据由 Swift 侧通过 window.__qxBikes / __qxFences 推送
    private static let bridgeScript = #"""
    window.AndroidBike = {
      getBikesVer: function(){ return window.__qxBikesVer || 0; },
      getBikesJson: function(){ return window.__qxBikes || '{}'; },
      getFencesVer: function(){ return window.__qxFencesVer || 0; },
      getFencesJson: function(){ return window.__qxFences || '{}'; },
      onBikeClick: function(distId, label, distance){
        try { window.webkit.messageHandlers.qx.postMessage({type: 'bike', distId: distId, label: label, distance: distance}); } catch(e){}
      },
      onMapInfo: function(){}
    };
    """#

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {

        weak var webView: WKWebView?
        private var onSelectBike: (BikePin) -> Void
        private var onDropMoved: (GeoPoint) -> Void
        private var onMapCenter: (GeoPoint) -> Void
        private var ready = false
        private var pending: [String] = []
        private var lastBikesKey = ""
        private var lastFencesKey = ""
        private var lastDropKey: String?
        private var lastSatellite: Bool?
        private var lastFocusVersion: Int?
        private var bikesVersion = 0
        private var fencesVersion = 0
        private var latestBikes: [BikePin] = []

        init(onSelectBike: @escaping (BikePin) -> Void,
             onDropMoved: @escaping (GeoPoint) -> Void,
             onMapCenter: @escaping (GeoPoint) -> Void) {
            self.onSelectBike = onSelectBike
            self.onDropMoved = onDropMoved
            self.onMapCenter = onMapCenter
        }

        func updateCallbacks(onSelectBike: @escaping (BikePin) -> Void,
                             onDropMoved: @escaping (GeoPoint) -> Void,
                             onMapCenter: @escaping (GeoPoint) -> Void) {
            self.onSelectBike = onSelectBike
            self.onDropMoved = onDropMoved
            self.onMapCenter = onMapCenter
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            for script in pending { webView.evaluateJavaScript(script) }
            pending.removeAll()
        }

        func apply(userPoint: GeoPoint?, bikes: [BikePin], fences: [Fence],
                   bleBikes: [String], selectedDistId: String?, dropPoint: GeoPoint?,
                   dropLocked: Bool, satellite: Bool, focusPoint: GeoPoint?, focusVersion: Int) {
            if let point = userPoint {
                run("window.setMe && window.setMe(\(point.lat), \(point.lng))")
            }

            if satellite != lastSatellite {
                lastSatellite = satellite
                run("window.setSatellite && window.setSatellite(\(satellite))")
            }

            if focusVersion != lastFocusVersion {
                lastFocusVersion = focusVersion
                if let point = focusPoint {
                    run("window.moveTo && window.moveTo(\(point.lat), \(point.lng))")
                }
            }

            let fenceKey = fences.map { fence in
                let points = fence.points.map { "\($0.lat),\($0.lng)" }.joined(separator: ";")
                return "\(fence.id):\(fence.type):\(points)"
            }.joined(separator: "|")
            if fenceKey != lastFencesKey {
                lastFencesKey = fenceKey
                fencesVersion += 1
                let payload: [String: Any] = [
                    "data": [
                        "uiData": [
                            "fenceData": fences.map { fence in
                                [
                                    "fenceId": fence.id,
                                    "fenceType": String(fence.type),
                                    "geoJson": fence.points.map { "\($0.lng),\($0.lat)" }
                                        .joined(separator: ";")
                                ] as [String: Any]
                            }
                        ]
                    ]
                ]
                push(jsonObject: payload, version: fencesVersion, key: "__qxFences",
                     versionKey: "__qxFencesVer", call: "window.setFences")
            }

            let dropKey = (dropPoint.map { "\($0.lat),\($0.lng)" } ?? "nil") + ":\(dropLocked)"
            if dropKey != lastDropKey {
                lastDropKey = dropKey
                if let point = dropPoint {
                    run("window.setDrop && window.setDrop(\(point.lat), \(point.lng), \(dropLocked))")
                } else {
                    run("window.setDrop && window.setDrop(null, null, \(dropLocked))")
                }
            }

            latestBikes = bikes
            let bleSet = Set(bleBikes)
            let bikeKey = bikes.map { bike in
                let selected = selectedDistId.map { $0 == bike.distId } ?? false
                return "\(bike.distId)|\(bike.bikeNo)|\(bike.lat)|\(bike.lng)|\(bike.battery)|\(bleSet.contains(bike.bikeNo))|\(selected)"
            }.joined(separator: ",")
            guard bikeKey != lastBikesKey else { return }
            lastBikesKey = bikeKey
            bikesVersion += 1
            // 页面 setBikes 读的是美团原始结构：distY=lat、distX=lng、batteryInfo.batteryPowerPercentage
            let payload: [String: Any] = [
                "bike": bikes.map { bike in
                    var item: [String: Any] = [
                        "distId": bike.distId,
                        "bikeNo": bike.bikeNo,
                        "distX": bike.lng,
                        "distY": bike.lat,
                        "distance": bike.serverDistance,
                        "ble": bleSet.contains(bike.bikeNo),
                        "selected": selectedDistId.map { $0 == bike.distId } ?? false
                    ]
                    if bike.battery >= 0 {
                        item["batteryInfo"] = ["batteryPowerPercentage": bike.battery]
                    }
                    return item
                }
            ]
            push(jsonObject: payload, version: bikesVersion, key: "__qxBikes",
                 versionKey: "__qxBikesVer", call: "window.setBikes")
        }

        private func push(jsonObject: [String: Any], version: Int, key: String,
                          versionKey: String, call: String) {
            guard let data = try? JSONSerialization.data(withJSONObject: jsonObject),
                  let json = String(data: data, encoding: .utf8) else { return }
            let escaped = json
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
                .replacingOccurrences(of: "\n", with: "\\n")
            run("window.\(key)='\(escaped)'; window.\(versionKey)=\(version); \(call)(window.\(key));")
        }

        private func run(_ script: String) {
            guard let webView else { return }
            if ready {
                webView.evaluateJavaScript(script)
            } else {
                pending.append(script)
            }
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let type = body["type"] as? String ?? "bike"
            if type == "center" || type == "drop" {
                guard let lat = body["lat"] as? Double,
                      let lng = body["lng"] as? Double else { return }
                let point = GeoPoint(lat: lat, lng: lng)
                if type == "drop" {
                    onDropMoved(point)
                } else {
                    onMapCenter(point)
                }
                return
            }
            guard type == "bike", let distId = body["distId"] as? String, !distId.isEmpty else { return }
            if let pin = latestBikes.first(where: { $0.distId == distId }) {
                onSelectBike(pin)
            } else {
                var pin = BikePin()
                pin.distId = distId
                pin.bikeNo = DistIdDecoder.decode(distId)
                onSelectBike(pin)
            }
        }
    }
}
