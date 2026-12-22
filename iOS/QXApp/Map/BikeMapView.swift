import SwiftUI
import WebKit
import QXCore

/// 地图：直接复用 Android 端 assets/map 里的 Leaflet + 高德瓦片页面。
///
/// 页面原本靠 `window.AndroidBike` 这个 JSBridge 取数据，这里在文档开始阶段注入
/// 同名 shim，把取车、取围栏、点击车辆这三个回调转给 Swift，页面本身不用改。
struct BikeMapView: UIViewRepresentable {

    var userPoint: GeoPoint?
    var bikes: [BikePin]
    var fences: [Fence]
    var onSelectBike: (BikePin) -> Void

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
        context.coordinator.apply(userPoint: userPoint, bikes: bikes, fences: fences)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelectBike: onSelectBike)
    }

    /// 页面里的桥接对象：数据由 Swift 侧通过 window.__qxBikes / __qxFences 推送
    private static let bridgeScript = #"""
    window.AndroidBike = {
      getBikesVer: function(){ return window.__qxBikesVer || 0; },
      getBikesJson: function(){ return window.__qxBikes || '{}'; },
      getFencesVer: function(){ return window.__qxFencesVer || 0; },
      getFencesJson: function(){ return window.__qxFences || '{}'; },
      onBikeClick: function(distId, label, distance){
        try { window.webkit.messageHandlers.qx.postMessage({distId: distId, label: label, distance: distance}); } catch(e){}
      },
      onMapInfo: function(){}
    };
    """#

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {

        weak var webView: WKWebView?
        private let onSelectBike: (BikePin) -> Void
        private var ready = false
        private var pending: [String] = []
        private var lastBikesKey = ""
        private var lastFencesKey = ""
        private var bikesVersion = 0
        private var fencesVersion = 0
        private var latestBikes: [BikePin] = []

        init(onSelectBike: @escaping (BikePin) -> Void) {
            self.onSelectBike = onSelectBike
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            for script in pending { webView.evaluateJavaScript(script) }
            pending.removeAll()
        }

        func apply(userPoint: GeoPoint?, bikes: [BikePin], fences: [Fence]) {
            if let point = userPoint {
                run("window.setMe && window.setMe(\(point.lat), \(point.lng))")
            }

            let fenceKey = fences.map { "\($0.id)\($0.points.count)" }.joined(separator: ",")
            if fenceKey != lastFencesKey, !fences.isEmpty {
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

            latestBikes = bikes
            let bikeKey = bikes.map { "\($0.distId):\(Int($0.lat * 1e5)):\(Int($0.lng * 1e5)):\($0.battery)" }
                .joined(separator: ",")
            guard bikeKey != lastBikesKey else { return }
            lastBikesKey = bikeKey
            bikesVersion += 1
            // 页面 setBikes 读的是美团原始结构：distY=lat、distX=lng、batteryInfo.batteryPowerPercentage
            let payload: [String: Any] = [
                "bike": bikes.map { bike in
                    var item: [String: Any] = [
                        "distId": bike.distId,
                        "distX": bike.lng,
                        "distY": bike.lat,
                        "distance": bike.serverDistance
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
            guard let body = message.body as? [String: Any],
                  let distId = body["distId"] as? String, !distId.isEmpty else { return }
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
