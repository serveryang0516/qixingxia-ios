import Foundation
import CoreFoundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 美团单车接口封装（对应 Android Api.java）。
/// 返回格式刻意保持 `HTTP200 {json}` / `ERR ...` 两种字符串，让解析逻辑与 Android 端完全一致。
public final class MeituanApi {

    public static let host = "https://bike.meituan.com"
    public static let userAgent =
        "Mozilla/5.0 (Linux; Android 16; V2301A) AppleWebKit/537.36 (KHTML, like Gecko) "
        + "Version/4.0 Chrome/138.0.7204.180 Mobile Safari/537.36 MSC/1.106.4"
    /// 官方抓包里的设备指纹（portal-portm id），部分蓝牙接口作为 bikeUuid 头发送
    public static let deviceId = "000000000000015EC6BB005564C2E9640A15540F661EAA172019737384925080"
    /// 官方抓包里的会话 uuid 头
    public static let sessionUUID = "1a23169a2e4c8-28636f7075116-0-0-1a23169a2e4c8"

    /// 官方抓包里客户端定位精度固定是这一档
    private static let accuracyOfficial = "2.0813036"

    public var appFingerprint: String = ""

    private let transport: HttpTransport
    private let throttleLock = NSLock()
    private var detailLastAt: Double = 0

    public init(transport: HttpTransport = URLSessionTransport()) {
        self.transport = transport
    }

    // MARK: - 基础请求

    private func eption(_ timestamp: Int64) -> String {
        let digest = MD5.hex("#\(timestamp)")
        let start = digest.index(digest.startIndex, offsetBy: 2)
        let end = digest.index(digest.startIndex, offsetBy: 7)
        return String(digest[start..<end])
    }

    private func baseHeaders(timestamp: Int64) -> [String: String] {
        [
            "content-type": "application/x-www-form-urlencoded",
            "platform": "236",
            "time": String(timestamp),
            "eption": eption(timestamp),
            "citycode": "210200",
            "mainSource": "100",
            "subSource": "",
            "version": "12.22.3",
            "wxapp": "1",
            "wxappversion": "12.22.3",
            "launchscene": "100",
            "lang": "zh",
            "device": "vivo V2301A",
            "os": "Android 16",
            "regionid": "10137006",
            "launchsource": "1013",
            "popLang": "zh",
            "mtVersion": "12.70.217",
            "isMsc": "1",
            "User-Agent": MeituanApi.userAgent,
            "Connection": "keep-alive"
        ]
    }

    @discardableResult
    private func post(_ path: String, form: APIForm, token: String, bikeSessionId: String,
                      uuid: String, extraHeaders: [String: String] = [:],
                      readTimeout: TimeInterval = 8) async -> String {
        var headers = baseHeaders(timestamp: Int64(Date().timeIntervalSince1970 * 1000))
        if !token.isEmpty {
            headers["accesstoken"] = token
            headers["userSource"] = "100"
            headers["userSourceExtends"] = "100"
        }
        if !bikeSessionId.isEmpty { headers["bikeSessionId"] = bikeSessionId }
        if !uuid.isEmpty { headers["uuid"] = uuid }
        for (key, value) in extraHeaders { headers[key] = value }

        guard let url = URL(string: MeituanApi.host + path) else { return "ERR invalid url \(path)" }
        let request = HttpRequest(
            method: "POST",
            url: url,
            headers: headers,
            body: Data(form.encoded.utf8),
            timeout: readTimeout
        )
        do {
            let response = try await transport.send(request)
            return response.raw
        } catch {
            return "ERR \(error)"
        }
    }

    /// 极简 POST：附近车辆接口只认极少数参数，带多了会被 WAF 403
    private func postMinimal(_ path: String, rawBody: String, bikeDetail: Bool = false) async -> String {
        guard let url = URL(string: MeituanApi.host + path) else { return "ERR invalid url \(path)" }
        var headers: [String: String] = [
            "Content-Type": "application/x-www-form-urlencoded",
            "platform": "236",
            "version": "12.20.1",
            "User-Agent": "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) "
                + "Chrome/120.0.0.0 Mobile Safari/537.36"
        ]
        if bikeDetail {
            headers["Referer"] = "https://msc.meituan.com/bike_mmp/67245/service"
        }
        let request = HttpRequest(
            method: "POST",
            url: url,
            headers: headers,
            body: Data(rawBody.utf8),
            timeout: bikeDetail ? 10 : 8
        )
        do {
            let response = try await transport.send(request)
            return response.raw
        } catch {
            return "ERR \(error)"
        }
    }

    /// 车辆详情接口只接受 GET，同样的参数走 POST 会被 WAF 403
    private func getMinimal(_ path: String, query: String) async -> String {
        guard let url = URL(string: MeituanApi.host + path + "?" + query) else {
            return "ERR invalid url \(path)"
        }
        let headers: [String: String] = [
            "platform": "236",
            "version": "12.20.1",
            "User-Agent": "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) "
                + "Chrome/120.0.0.0 Mobile Safari/537.36"
        ]
        let request = HttpRequest(method: "GET", url: url, headers: headers, body: Data(), timeout: 10)
        do {
            let response = try await transport.send(request)
            return response.raw
        } catch {
            return "ERR \(error)"
        }
    }

    /// 启动预热：先把 DNS 与 TLS 握手做掉，用户点开锁时不再多等一次冷启动握手
    public func warmUp() async {
        guard let url = URL(string: MeituanApi.host + "/api/user/login/adapter/info.do") else { return }
        let request = HttpRequest(method: "GET", url: url, headers: ["User-Agent": MeituanApi.userAgent],
                                  body: Data(), timeout: 5)
        _ = try? await transport.send(request)
    }

    // MARK: - 账号信息

    public func userInfo(token: String, bikeSession: String, uuid: String) async -> String {
        var form = APIForm()
        form.put("mtUid", "1458881143")
        form.put("citycode", "210200")
        form.put("client_id", "android")
        return await post("/api/user/login/adapter/info.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    // MARK: - 开锁

    public func unlockCheckScan(token: String, bike: String, lat: String, lng: String,
                                bikeSession: String, uuid: String) async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("btEnabled", "1")
        form.put("btLinkStatus", "0")
        form.put("userid", "1458881143")
        form.put("bikeCode", "http://www.mobike.com/download/app.html?b=\(bike)_1")
        form.put("channel", "2")
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("citycode", "210200")
        form.put("byCode", "0")
        form.put("mode", "0")
        form.put("uuid", bikeSession)
        form.put("scanSource", "1")
        form.put("marketExt", "{\"missionVersion\":\"v3\",\"adsExt\":\"39,95\"}")
        form.put("btAuth", "1")
        form.put("btService", "1")
        form.put("abTest", "Exp_unlockPanelMerge,Exp_bigMap,Exp_unKnownSceneLock,Exp_helmetStandard,Exp_mapOptTwo")
        form.put("liveActivityEnable", "0")
        form.put("feStartTime", String(now))
        form.put("speed", "0.0")
        form.put("locationTime", String(now - 9000))
        form.put("accuracy", "2.0845465660095215")
        form.put("client_id", "android")
        return await post("/api/ride/core/std/unlock/check", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid, readTimeout: 6)
    }

    public func unlockCheck(token: String, bikeSession: String, city: String) async -> String {
        var form = APIForm()
        form.put("mtUid", "1458881143")
        form.put("citycode", city)
        form.put("client_id", "android")
        return await post("/api/ride/core/std/unlock/check", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: "")
    }

    /// 与 Android probeToken 一致，通过 unlock/check 验证 Cookie 候选登录态。
    public func probeToken(token: String, bikeSession: String = "", uuid: String = "") async -> String {
        await unlockCheck(token: token, bikeSession: bikeSession, city: "210200")
    }

    public func unlockCommand(token: String, bike: String, lat: String, lng: String,
                              bikeSession: String, uuid: String, requestId: String) async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "2.0")
        form.put("speed", "0")
        form.put("locationTime", String(now))
        form.put("citycode", "210200")
        form.put("bikeId", bike)
        form.put("channel", "2")
        form.put("btEnabled", "1")
        form.put("requestId", requestId)
        form.put("scanRecursive", "")
        form.put("btService", "1")
        form.put("btLinkStatus", "0")
        form.put("protocolId", "")
        form.put("appletsFingerprint", appFingerprint)
        form.put("btAuth", "1")
        return await post("/api/ride/core/std/unlock/command", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    public func unlockQuery(token: String, bike: String, lat: String, lng: String,
                            bikeSession: String, uuid: String, requestId: String,
                            orderId: String) async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "2.0")
        form.put("speed", "0")
        form.put("locationTime", String(now))
        form.put("citycode", "210200")
        form.put("bikeId", bike)
        form.put("requestId", requestId)
        form.put("btEnabled", "1")
        form.put("orderId", orderId)
        form.put("btAuth", "1")
        form.put("btService", "1")
        form.put("btGrant", "1")
        return await post("/api/ride/core/std/unlock/query", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    // MARK: - 还车

    public func lockCheck(token: String, bike: String, lat: String, lng: String,
                          orderId: String, bikeSession: String, uuid: String) async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let ts = String(now)
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", MeituanApi.accuracyOfficial)
        form.put("speed", "0")
        form.put("locationTime", ts)
        form.put("citycode", "210200")
        form.put("orderId", orderId)
        form.put("bikeId", bike)
        form.put("btEnabled", "1")
        form.put("btAuth", "1")
        form.put("btService", "1")
        form.put("btGrant", "1")
        form.put("userLocationList", MeituanApi.locationJson(lat: lat, lng: lng))
        return await post("/api/ride/core/std/lock/check", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid,
                          extraHeaders: MeituanApi.locationHeaders(lat: lat, lng: lng, ts: ts),
                          readTimeout: 4.5)
    }

    public func lockCommand(token: String, bike: String, lat: String, lng: String,
                            orderId: String, warnCodes: String, bikeSession: String, uuid: String,
                            btLinkStatus: String = "0", mac: String = "", mplId: String = "") async -> String {
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        var form = APIForm()
        if !mplId.isEmpty && mplId != "null" { form.put("mplId", mplId) }
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", MeituanApi.accuracyOfficial)
        form.put("speed", "0")
        form.put("locationTime", ts)
        form.put("citycode", "210200")
        form.put("orderId", orderId)
        form.put("bikeId", bike)
        form.put("btLinkStatus", btLinkStatus)
        if !mac.isEmpty { form.put("macAddress", mac) }
        form.put("warnCodes", warnCodes)
        form.put("abTest", "Exp_lockSuccessOpt")
        form.put("btEnabled", "1")
        form.put("userLocationList", MeituanApi.locationJson(lat: lat, lng: lng))
        return await post("/api/ride/core/std/lock/command", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid,
                          extraHeaders: MeituanApi.locationHeaders(lat: lat, lng: lng, ts: ts))
    }

    public func lockQuery(token: String, bike: String, lat: String, lng: String,
                          orderId: String, bikeSession: String, uuid: String,
                          btLinkStatus: String = "", mac: String = "") async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("btLinkStatus", btLinkStatus.isEmpty ? "0" : btLinkStatus)
        if !mac.isEmpty { form.put("macAddress", mac) }
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "2.0")
        form.put("speed", "0")
        form.put("locationTime", String(now))
        form.put("citycode", "210200")
        form.put("orderId", orderId)
        form.put("bikeId", bike)
        form.put("loopParams", "")
        form.put("warnCodes", "")
        form.put("abTest", "Exp_lockSuccessOpt")
        form.put("btEnabled", "1")
        form.put("userLocationList", MeituanApi.locationJson(lat: lat, lng: lng))
        return await post("/api/ride/core/std/lock/query", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    /// 与官方抓包逐项对齐的 prepareLock；返回体里的 btCommand 就是车锁要写的帧
    public func prepareLock(token: String, lat: String, lng: String, bikeSession: String,
                            uuid: String, triggerCode: String,
                            extraHeaders: [String: String] = [:],
                            bodyExtra: APIForm = APIForm()) async -> String {
        let now = String(Int64(Date().timeIntervalSince1970 * 1000))
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "2.0813036")
        form.put("speed", "0")
        form.put("locationTime", now)
        form.put("citycode", "0411")
        form.put("btEnabled", "1")
        form.put("triggerCode", triggerCode)
        form.putAll(bodyExtra)

        var headers: [String: String] = [
            "citycode": "0411",
            "latitude": lat,
            "longitude": lng,
            "locationTime": now,
            "locationGotTime": now,
            "accuracy": "2.0813036",
            "speed": "0",
            "positionmode": "gps",
            "locationprovider": "mmp",
            "locationModel": "MultiPosition",
            "direction": "",
            "version": "12.22.4",
            "wxappversion": "12.22.4",
            "launchsource": "",
            "pageSource": "",
            "utmCampaign": "",
            "utmTerm": "",
            "utmMedium": ""
        ]
        for (key, value) in extraHeaders { headers[key] = value }
        return await post("/api/windmill/rentmgr/prepareLock.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid, extraHeaders: headers)
    }

    /// 蓝牙关锁结果上报：btData 是 prepareLock 返回的 btCommand 原样回传
    public func btUpload(token: String, bikeId: String, orderId: String, type: String,
                         success: Bool, responseInfo: String, btData: String,
                         bikeSession: String, uuid: String) async -> String {
        var form = APIForm()
        form.put("type", type)
        form.put("isSuccess", success ? "true" : "false")
        form.put("responseInfo", responseInfo)
        form.put("bikeId", bikeId)
        form.put("orderId", orderId)
        form.put("btData", btData)
        return await post("/api/windmill/device/btupload.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    // MARK: - 行程与账单

    public func rideState(token: String, bikeSession: String, uuid: String) async -> String {
        var form = APIForm()
        form.put("bikeSessionId", bikeSession)
        form.put("bikeUuid", "")
        form.put("uuid", uuid)
        return await post("/api/windmill/rentmgr/getridestate.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    public func endPage(token: String, orderId: String, bike: String,
                        bikeSession: String, uuid: String) async -> String {
        var form = APIForm()
        form.put("orderId", orderId)
        form.put("bikeId", bike)
        form.put("citycode", "210200")
        form.put("client_id", "android")
        return await post("/api/v3/riding/order/endPage", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    public func ridingHistory(token: String, pageNo: Int, pageSize: Int) async -> String {
        var form = APIForm()
        form.put("mtUid", "1458881143")
        form.put("citycode", "210200")
        form.put("client_id", "android")
        form.put("pageNo", String(pageNo))
        form.put("pageSize", String(pageSize))
        form.put("startTime", "")
        form.put("endTime", "")
        return await post("/api/trip/rentmgr/totalRidingHistory.do", form: form, token: token,
                          bikeSessionId: "", uuid: "")
    }

    /// 未支付订单拦截页
    public func settlePage(token: String, orderId: String, lat: String, lng: String,
                           bikeSession: String, uuid: String) async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "320")
        form.put("speed", "0")
        form.put("locationTime", String(now))
        form.put("citycode", "210200")
        form.put("orderId", orderId)
        form.put("scanRequestId", "")
        form.put("installedApps", "ALIPAY")
        form.put("utmSource", "unlock_interception_pre")
        form.put("abTest", "order_v3")
        return await post("/api/ride/core/std/querySettePage.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    /// 服务器时间（毫秒）；失败返回 0
    public func serverTime(token: String, bikeSession: String, uuid: String) async -> Double {
        guard let url = URL(string: MeituanApi.host + "/api/v3/riding/status") else { return 0 }
        // 与 Android Api.serverTime 一致：只发这几个头，不带 version/wxapp 等基础头。
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var headers: [String: String] = [
            "content-type": "application/x-www-form-urlencoded",
            "platform": "236",
            "time": String(now),
            "eption": eption(now),
            "citycode": "210200",
            "accesstoken": token,
            "userSource": "100",
            "userSourceExtends": "100",
            "User-Agent": MeituanApi.userAgent
        ]
        if !bikeSession.isEmpty { headers["bikeSessionId"] = bikeSession }
        if !uuid.isEmpty { headers["uuid"] = uuid }
        let request = HttpRequest(method: "POST", url: url, headers: headers,
                                  body: Data(), timeout: 8)
        guard let response = try? await transport.send(request) else { return 0 }
        // Android 的 getHeaderField("Date") 大小写不敏感；HTTP/2 下键名是小写 date
        guard let dateText = response.headers.first(where: { $0.key.lowercased() == "date" })?.value
        else { return 0 }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: dateText) else { return 0 }
        return date.timeIntervalSince1970 * 1000
    }

    // MARK: - 临时锁车 / 响铃 / 找车

    public func tempLock(token: String, bike: String, lat: String, lng: String,
                         orderId: String, bikeSession: String, uuid: String) async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "2.3")
        form.put("speed", "0")
        form.put("locationTime", String(now))
        form.put("citycode", "210200")
        form.put("bikeId", bike)
        form.put("orderId", orderId)
        form.put("isTemp", "true")
        form.put("abTest", "Exp_ridingRevisionOne")
        form.put("btEnabled", "1")
        return await post("/api/windmill/temporary/lock.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    public func tempUnlock(token: String, bike: String, lat: String, lng: String,
                           orderId: String, bikeSession: String, uuid: String) async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "2.4")
        form.put("speed", "0")
        form.put("locationTime", String(now))
        form.put("citycode", "210200")
        form.put("orderId", orderId)
        form.put("bikecode", bike)
        form.put("warnCodes", "")
        form.put("abTest", "Exp_ridingRevisionOne")
        form.put("btEnabled", "1")
        return await post("/api/windmill/temporary/unlock.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    public func findBike(token: String, bike: String, lat: String, lng: String,
                         bikeSession: String, uuid: String) async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "2.4")
        form.put("speed", "0")
        form.put("locationTime", String(now))
        form.put("citycode", "210200")
        form.put("distId", bike)
        return await post("/api/windmill/facade/nearby/findBike.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    /// 按编号直查单车位置（只读）
    public func bikeLocationByNumber(token: String, bikeNo: String, lat: String, lng: String) async -> String {
        let now = String(Int64(Date().timeIntervalSince1970 * 1000))
        var form = APIForm()
        form.put("confusedBikeId", bikeNo)
        form.put("biketype", "3")
        form.put("longitude", lng)
        form.put("latitude", lat)
        form.put("bikenum", "100")
        form.put("scope", "500")
        form.put("showmode", "1")
        form.put("showMode", "1")
        form.put("bizCode", "2")
        form.put("abTest", "Exp_mapOptOne,Exp_mapOptTwo,Exp_bikePromotion")

        var headers: [String: String] = [
            "citycode": "0411",
            "latitude": lat,
            "longitude": lng,
            "locationTime": now,
            "locationGotTime": now,
            "accuracy": "320",
            "speed": "0",
            "positionmode": "wifi",
            "locationprovider": "mmp",
            "locationModel": "SinglePosition",
            "version": "12.23.0",
            "wxappversion": "12.23.0",
            "wxVersion": "12.71.402",
            "wxLibVersion": "5.28.6",
            "mtVersion": "12.71.402",
            "Referer": "https://msc.meituan.com/bike_mmp/68581/service",
            "User-Agent": "Mozilla/5.0 (Linux; Android 16) AppleWebKit/537.36 "
                + "(KHTML, like Gecko) Chrome/138.0.7204.180 Mobile Safari/537.36 "
                + "MicroMessenger/6.5.7 miniprogram MMP/1.0.1.107.5 MSC/1.107.5 group/12.71.402"
        ]
        headers["content-type"] = "application/x-www-form-urlencoded"
        return await post("/api/windmill/nearby/nearbyBikeInfo.do", form: form, token: token,
                          bikeSessionId: "", uuid: "", extraHeaders: headers, readTimeout: 12)
    }

    // MARK: - 附近车辆

    public func nearbyBikesJson(token: String, lat: String, lng: String,
                                bikeSession: String, uuid: String) async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "2.0")
        form.put("speed", "0")
        form.put("locationTime", String(now))
        form.put("citycode", "210200")
        form.put("bizCode", "2")
        form.put("biketype", "3")
        form.put("bikenum", "100")
        form.put("scope", "1000")
        form.put("showmode", "1")
        form.put("abTest", "Exp_mapOptOne,Exp_mapOptTwo,Exp_bikePromotion")
        form.put("showBike", "")
        form.put("pageSource", "11100")
        form.put("selectFilterBikeType", "")
        form.put("source", "0")
        return await post("/api/windmill/nearby/nearbyBikeInfo.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    /// 只传 4 个参数，带 accesstoken/abTest 会被 WAF 403
    public func nearbyBikesRaw(token: String, lat: String, lng: String) async -> String {
        await postMinimal("/api/windmill/nearby/nearbyBikeInfo.do",
                          rawBody: "latitude=\(lat)&longitude=\(lng)&biketype=3&radius=1000")
    }

    // MARK: - 围栏

    public func queryFences(token: String, lat: String, lng: String, bikeSession: String,
                            uuid: String, bike: String = "", orderId: String = "",
                            queryType: String = "2") async -> String {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "2.4")
        form.put("speed", "0")
        form.put("locationTime", String(now))
        form.put("citycode", "0411")
        form.put("queryType", queryType)
        form.put("bizCode", "2")
        form.put("pageSource", "11100")
        form.put("locations", "")
        form.put("showMode", "1")
        form.put("abTest", "Exp_mapOptOne,Exp_mapOptTwo,Exp_bikePromotion")
        form.put("showMpl", "")
        form.put("bikeId", bike)
        form.put("orderId", orderId)
        return await post("/api/ride/assist/std/fence/fenceQuery.do", form: form, token: token,
                          bikeSessionId: bikeSession, uuid: uuid)
    }

    public static func nearestParkingDistance(_ json: String?) -> Double {
        guard let text = json, let range = text.range(of: "\"mplDistance\":") else { return -1 }
        let rest = text[range.upperBound...]
        var value = ""
        for ch in rest {
            if ch.isNumber || ch == "." || ch == "-" {
                value.append(ch)
            } else {
                break
            }
        }
        return Double(value) ?? -1
    }

    public static func nearestParkingName(_ json: String?) -> String {
        JsonScan.findField(json, "fenceName")
    }

    // MARK: - 解析

    /// 从 Cookie 里按优先级取 token 候选值（bike / i / passport 可能各有一份）
    public static func candidates(cookie: String?) -> [String] {
        guard let text = cookie, !text.isEmpty else { return [] }
        var keys: [String] = []
        var values: [String] = []
        for part in text.split(separator: ";") {
            let item = part.trimmingCharacters(in: .whitespaces)
            guard let eq = item.firstIndex(of: "=") else { continue }
            let key = String(item[item.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(item[item.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 20 {
                keys.append(key)
                values.append(value)
            }
        }
        var out: [String] = []
        for priority in ["token", "mt_c_token", "isid", "userTicket"] {
            for i in 0..<keys.count where keys[i] == priority {
                if !out.contains(values[i]) { out.append(values[i]) }
            }
        }
        for value in values where !out.contains(value) {
            out.append(value)
        }
        return out
    }

    /// 长候选优先；长候选失败时仍须尝试支持的 60–99 字符登录态。
    public static func probeCandidates(cookie: String?) -> [String] {
        let all = candidates(cookie: cookie)
        let long = all.filter { $0.count >= 100 }
        let medium = all.filter { $0.count >= 60 && $0.count < 100 }
        return long + medium
    }

    /// Cookie 里最像 accesstoken 的那个值
    public static func pickToken(cookie: String?) -> String {
        guard let text = cookie, !text.isEmpty else { return "" }
        var best = ""
        for part in text.split(separator: ";") {
            let item = part.trimmingCharacters(in: .whitespaces)
            guard let eq = item.firstIndex(of: "=") else { continue }
            let key = String(item[item.startIndex..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(item[item.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if value.count < 20 { continue }
            if key == "accesstoken" || key == "access_token" { return value }
            if key.contains("token") && best.isEmpty { best = value }
        }
        return best
    }

    /// 每次开锁使用新的短会话 ID，还车时沿用同一 ID。
    public static func newBikeSession() -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        // 与 Android genSessionId 一致：11hex-4hex-4hex-4hex。
        return "\(hex.prefix(11))-\(hex.dropFirst(11).prefix(4))-"
            + "\(hex.dropFirst(15).prefix(4))-\(hex.dropFirst(19).prefix(4))"
    }

    public static func orderId(from raw: String?) -> String {
        let value = JsonScan.findField(raw, "orderId").trimmingCharacters(in: .whitespacesAndNewlines)
        return value == "null" ? "" : value
    }

    /// 根响应的 code 优先；只有非 JSON 文本才退回旧游标解析。
    public static func responseCode(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        return businessCode(raw)
    }

    private static func hasSuccessfulTransportStatus(_ raw: String) -> Bool {
        guard !raw.hasPrefix("ERR") else { return false }
        // 纯 JSON 仍可供离线解析和测试使用；带传输状态时只接受明确的 HTTP 200。
        return !raw.hasPrefix("HTTP") || raw.hasPrefix("HTTP200 ")
    }

    /// 只有 HTTP 200 且业务 code=0 的订单快照才能改变本地状态。
    public static func isRideStateSuccess(_ raw: String?) -> Bool {
        guard let text = raw, hasSuccessfulTransportStatus(text) else { return false }
        return responseCode(text) == "0"
    }

    /// 骑行历史接口在 H5 白名单里成功码是 200，而 App 内接口多用 0/102200；
    /// 两边都要接受，否则账单永远同步不下来（Android 端本身不校验业务码）。
    public static func isBillListSuccess(_ raw: String?) -> Bool {
        guard let text = raw, hasSuccessfulTransportStatus(text) else { return false }
        let code = responseCode(text)
        return code.isEmpty || code == "0" || code == "102200" || code == "200"
    }

    public static func isTokenExpiredResponse(_ raw: String?) -> Bool {
        guard let text = raw else { return false }
        if text.hasPrefix("HTTP401 ") { return true }
        // 与 Android 一致：不限制状态码，只要响应体里出现失效标记就判 EXPIRED
        return text.contains("\"code\":250") || text.contains("Need to login")
            || text.contains("token is invalid")
    }

    /// 订单状态 → 骑行快照；无活跃订单时 orderId 为空。
    public static func parseRideState(_ raw: String?, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> RideState {
        var state = RideState()
        guard isRideStateSuccess(raw) else { return state }
        state.orderId = orderId(from: raw)
        if state.orderId.isEmpty { return state }
        state.bikeId = JsonScan.findField(raw, "bikeId")
        if state.bikeId == "null" { state.bikeId = "" }
        state.bikeNo = bikeNo(from: raw)
        state.startedAt = Double(rideStartMillis(raw, now: now))
        return state
    }

    /// 从订单状态里挖车牌：外部开锁时本地没有记录，只能从响应里取。
    public static func bikeNo(from raw: String?) -> String {
        // 与 Android bikeFromState 的字段顺序完全一致：distId/bikeId 必须排在 bikeSn/sn 之前，
        // 否则同一响应里两者都在时会取到车锁 SN 而不是车牌。
        let keys = ["bikeNo", "bikeNumber", "bikeNoStr", "bikePlate", "plateNo",
                    "plateNumber", "bikeCode", "distId", "bikeId", "bikeSn", "sn", "bikeUuid"]
        for key in keys {
            if let value = normalizedBikeNo(JsonScan.findField(raw, key)) { return value }
        }
        guard let text = raw, !text.isEmpty else { return "" }
        // 与 Android bikeFromState 一致的两级兜底：
        // 1) key 名里带 bike/dist/plate 的 6～14 位数字；
        if let regex = try? NSRegularExpression(
            pattern: "\"[a-zA-Z_]*(?:bike|dist|plate)[a-zA-Z_]*\"\\s*:\\s*\"?([0-9]{6,14})") {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                if let value = normalizedBikeNo(String(text[range])) { return value }
            }
        }
        // 2) 任意位置 81 开头的 10 位车号。
        if let regex = try? NSRegularExpression(pattern: "\\b(81[0-9]{8})\\b"),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range(at: 1), in: text) {
            return String(text[range])
        }
        return ""
    }

    /// 服务端可能在任意订单响应里回传会话号，返回第一个有效值（Android captureSession 语义）。
    public static func bikeSessionId(from raw: String?) -> String {
        for key in ["bikeSessionId", "sessionId", "bikeSession"] {
            let value = JsonScan.findField(raw, key)
            if value.count > 5, value != "null" { return value }
        }
        return ""
    }

    /// 与 Android MainActivity.normalizeBike 一致：8 开头且长度 ≥11 的 distId 先本地解码，
    /// 其余只接受 6～12 位纯数字，避免把内部 ID 或带字符的串当成车号。
    private static func normalizedBikeNo(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != "null", value != "0", value.isASCIIDigits else { return nil }
        if value.count >= 11, value.hasPrefix("8") {
            let decoded = DistIdDecoder.decode(value)
            if decoded.count == 10, decoded.isASCIIDigits { return decoded }
            return nil
        }
        return (6...12).contains(value.count) ? value : nil
    }

    /// 订单开始时间（毫秒）；解析不到返回 0，调用方退回本地计时。
    public static func rideStartMillis(_ raw: String?,
                                       now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Int64 {
        guard let text = raw, !text.isEmpty else { return 0 }
        let keys = ["startTime", "orderStartTime", "beginTime", "rideStartTime",
                    "rentStartTime", "startRentTime", "orderBeginTime", "bikeRentTime", "rentTime",
                    "startDate", "orderStartDate", "beginDate", "rideBeginTime", "createTime",
                    "gmtCreate", "orderTime", "startTimestamp", "startTimeStamp",
                    "unlockTime", "openTime", "orderCreateTime"]
        for key in keys {
            let value = JsonScan.findField(text, key)
            let millis = parseTimeMillis(value, now: now)
            if plausibleStart(millis, now: now) { return millis }
        }
        // 与 Android rideStartFromState 的通用兜底一致：固定 key 没命中时，
        // 扫所有 key 名里带 start/begin/rent/create + time/date 的字段再解析。
        // 少了这一层，服务端换了字段名就会解析成 0，计时只能退回本地时间，
        // 显示出来就比美团少一截。这里比安卓多允许大小写混写（安卓只认全小写），
        // 否则 rideBeginTimestamp 这类驼峰字段会被漏掉；取值范围仍受 plausibleStart 约束。
        if let regex = try? NSRegularExpression(
            pattern: "(?i)\"([a-zA-Z_]*(?:start|begin|rent|create)[a-zA-Z_]*(?:time|date)[a-zA-Z_]*)\"\\s*:\\s*\"?([^,\"}]+)") {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 2), in: text) else { continue }
                let millis = parseTimeMillis(String(text[range]), now: now)
                if plausibleStart(millis, now: now) { return millis }
            }
        }
        // 秒字段只接受整数字符串，不能把 -1 或 12.5 过滤字符后误读成正值。
        for key in ["rideTime", "duration", "orderDuration", "rideDuration", "useTime", "ridingTime"] {
            let value = JsonScan.findField(text, key).trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let seconds = Int64(value), seconds > 0, seconds < 86_400 * 2 else { continue }
            return now - seconds * 1000
        }
        let value = JsonScan.findField(text, "rideMinutes").trimmingCharacters(in: .whitespaces)
        if !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
           let minutes = Int64(value), minutes > 0, minutes < 2 * 24 * 60 {
            return now - minutes * 60_000
        }
        return 0
    }

    /// 只接受不晚于当前时间、且 24 小时以内的值，避免把服务器时间当成开始时间；
    /// 过夜/忘记关锁的长订单也要能恢复正确的计时起点。
    private static func plausibleStart(_ millis: Int64, now: Int64) -> Bool {
        // 与 Android 一致：只接受最近 6 小时内的开始时间
        millis > 0 && millis <= now + 60_000 && millis >= now - 6 * 3_600 * 1_000
    }

    static func parseTimeMillis(_ value: String, now: Int64) -> Int64 {
        let text = value.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text != "null" else { return 0 }
        if text.count == 13, text.isASCIIDigits { return Int64(text) ?? 0 }
        if text.count == 14, text.isASCIIDigits {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
            formatter.dateFormat = "yyyyMMddHHmmss"
            if let date = formatter.date(from: text) { return Int64(date.timeIntervalSince1970 * 1000) }
            return 0
        }
        if text.count == 10, text.isASCIIDigits {
            return (Int64(text) ?? 0) * 1000
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        for pattern in ["yyyy-MM-dd HH:mm:ss", "yyyy/MM/dd HH:mm:ss",
                        "yyyy-MM-dd HH:mm", "yyyy/MM/dd HH:mm",
                        "yyyy-MM-dd'T'HH:mm:ss"] {
            formatter.dateFormat = pattern
            if let date = formatter.date(from: text) {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
        }
        return 0
    }

    public static func isTokenValidResponse(_ raw: String?) -> Bool {
        guard let text = raw, text.hasPrefix("HTTP200 ") else { return false }
        let code = responseCode(text)
        return code == "0" || code == "102200"
    }

    /// 只有服务端明确返回另一辆车的 10 位编号才中止开锁；内部 bikeId 可能是 11 位 distId。
    public static func hasUnlockBikeMismatch(_ raw: String?, requestedBike: String) -> Bool {
        func isBikeNumber(_ value: String) -> Bool {
            value.count == 10 && value.utf8.allSatisfy { (48...57).contains($0) }
        }
        var responseBike = JsonScan.findField(raw, "bikeNo")
        if !isBikeNumber(responseBike) {
            responseBike = JsonScan.findField(raw, "bikeId")
        }
        return isBikeNumber(responseBike) && responseBike != requestedBike
    }

    /// token 是否可用：只有 250 才代表登录态失效
    public static func isTokenAccepted(_ raw: String?) -> Bool {
        guard let text = raw else { return false }
        if isTokenValidResponse(text) { return true }
        guard text.hasPrefix("HTTP200 ") else { return false }
        let code = responseCode(text)
        return !code.isEmpty && code != "250"
    }

    public static func probeToken(_ raw: String?) -> Bool {
        isTokenValidResponse(raw)
    }

    /// 计费规则解析
    public static func parsePricing(_ json: String?) -> Pricing {
        var pricing = Pricing()
        if let startPay = JsonScan.findField(json, "startPay").nilIfEmpty,
           let value = startPay.firstMatch(of: "[0-9]+(?:\\.[0-9]+)?").flatMap({ Double($0) }) {
            pricing.startPay = value
        }
        var rule = JsonScan.findField(json, "overRule")
        if rule.isEmpty { rule = JsonScan.findField(json, "startPriceRuleDesc") }
        if !rule.isEmpty {
            if let minutes = rule.firstMatch(of: "([0-9]+)分钟内").flatMap({ Double($0) }) {
                pricing.startMinutes = minutes
            }
            if let match = rule.firstMatchGroups(of: "超出后([0-9]+(?:\\.[0-9]+)?)元/([0-9]+)分钟"),
               match.count == 2, let price = Double(match[0]), let unit = Double(match[1]) {
                pricing.overPrice = price
                pricing.overUnitMinutes = unit
            }
        }
        return pricing
    }

    public static func estimateFee(_ pricing: Pricing, seconds: Double) -> Double {
        let unit = pricing.overUnitMinutes > 0 ? pricing.overUnitMinutes : 10
        let minutes = seconds / 60.0
        if minutes <= pricing.startMinutes { return pricing.startPay }
        let over = minutes - pricing.startMinutes
        let fee = pricing.startPay + ceil(over / unit) * pricing.overPrice
        return fee.isFinite ? fee : pricing.startPay
    }

    /// 附近车辆原始响应 → 地图车辆点；grid <= 0 表示逐车保留
    public static func parseBikePins(_ raw: String?, grid: Double) -> [BikePin] {
        guard let text = raw else { return [] }
        var grouped: [String: BikePin] = [:]
        var order: [String] = []
        let marker = "\"distId\""

        var searchStart = text.startIndex
        while let range = text.range(of: marker, range: searchStart..<text.endIndex) {
            let nextRange = text.range(of: marker, range: range.upperBound..<text.endIndex)
            let segment = String(text[range.lowerBound..<(nextRange?.lowerBound ?? text.endIndex)])
            searchStart = nextRange?.lowerBound ?? text.endIndex

            let id = JsonScan.pickStr(segment, "distId")
            let x = JsonScan.pickNum(segment, "distX")
            let y = JsonScan.pickNum(segment, "distY")
            guard !id.isEmpty, x != 0, y != 0 else { continue }

            let battery = parseBatteryValue(segment)
            let flag = Int(JsonScan.findField(segment, "batteryDisplayFlag")) ?? -1
            let mac = pickMac(segment)
            let remain = parseRemainMileage(segment)
            let detailDistance = JsonScan.findField(segment, "distance")

            let key: String
            if grid.isFinite && grid > 0,
               let cellX = Int(exactly: (x / grid).rounded()),
               let cellY = Int(exactly: (y / grid).rounded()) {
                key = "\(cellY)_\(cellX)"
            } else {
                key = id
            }

            if var pin = grouped[key] {
                pin.count += 1
                if pin.battery < 0 && battery >= 0 { pin.battery = battery }
                if pin.remainMileage < 0 && remain >= 0 { pin.remainMileage = remain }
                if pin.mac.isEmpty && !mac.isEmpty { pin.mac = mac }
                if pin.serverDistance.isEmpty { pin.serverDistance = detailDistance }
                grouped[key] = pin
            } else {
                var pin = BikePin()
                pin.distId = id
                pin.lat = y
                pin.lng = x
                pin.battery = battery
                pin.batteryFlag = flag
                pin.remainMileage = remain
                pin.bikeNo = DistIdDecoder.decode(id)
                pin.mac = mac
                pin.serverDistance = detailDistance
                pin.count = 1
                grouped[key] = pin
                order.append(key)
            }
        }
        return order.compactMap { grouped[$0] }
    }

    /// 附近车辆里如果有车锁 MAC 字段就取出来
    private static func pickMac(_ segment: String) -> String {
        guard let match = segment.firstMatchGroups(
            of: "\"[A-Za-z0-9_]*[Mm]ac[A-Za-z0-9_]*\"\\s*:\\s*\"([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5})\""
        ), let value = match.first else { return "" }
        return value.uppercased()
    }

    /// remainMileage 统一转成 km，缺失返回 -1
    public static func parseRemainMileage(_ raw: String?) -> Double {
        guard let text = raw,
              let match = text.firstMatchGroups(of: "\"remainMileage\"\\s*:\\s*(?:\"(-?\\d+(?:\\.\\d+)?)\"|(-?\\d+(?:\\.\\d+)?))")
        else { return -1 }
        let valueText = match.first(where: { !$0.isEmpty }) ?? ""
        guard var value = Double(valueText), value >= 0 else { return -1 }
        let kmUnit = text.contains("\"remainMileageUnit\":\"公里\"")
            || text.contains("\"remainMileageUnit\": \"公里\"")
        if !kmUnit && value >= 1000 && value <= 200000 { value /= 1000.0 }
        return value <= 500 ? value : -1
    }

    /// batteryPowerPercentage / batteryPower，找不到返回 -1
    public static func parseBatteryPct(_ raw: String?) -> Int {
        guard let text = raw else { return -1 }
        return parseBatteryValue(text)
    }

    private static func parseBatteryValue(_ text: String) -> Int {
        // 与 Android parseBatteryPct 一致：取到数字后按 Java (int) 规则饱和截断，不做 0…100 钳制
        for key in ["batteryPowerPercentage", "batteryPower"] {
            guard let number = Double(JsonScan.findField(text, key)),
                  number.isFinite else { continue }
            if number >= Double(Int32.max) { return Int(Int32.max) }
            if number <= Double(Int32.min) { return Int(Int32.min) }
            return Int(number)
        }
        return -1
    }

    /// 按 distId 查车辆详情（GET，需节流），原始响应
    private func bikeDetailRaw(distId: String?, lat: String, lng: String, distance: String) async -> String? {
        guard let id = distId, !id.isEmpty else { return nil }
        var form = APIForm()
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("accuracy", "300")
        form.put("speed", "0")
        form.put("citycode", "0")
        form.put("distId", id)
        form.put("distance", distance)
        form.put("scene", "1")
        form.put("showMode", "1")
        await throttleDetail()
        return await getMinimal("/api/windmill/facade/nearby/bikeInfo.do", query: form.encoded)
    }

    /// 详情请求串行化，避免列表滚动时瞬时并发被风控；返回需要等待的秒数
    private func reserveDetailSlot() -> Double {
        throttleLock.lock()
        defer { throttleLock.unlock() }
        let now = Date().timeIntervalSince1970
        let wait = max(0, detailLastAt + 0.25 - now)
        detailLastAt = max(now, detailLastAt + 0.25)
        return wait
    }

    private func throttleDetail() async {
        let wait = reserveDetailSlot()
        if wait > 0 {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }

    /// 一次详情请求同时取电量和续航，避免列表为同一车辆重复访问接口。
    public func bikeDetail(distId: String, lat: String, lng: String,
                           distance: String) async -> (battery: Int, remainMileage: Double) {
        guard let raw = await bikeDetailRaw(distId: distId, lat: lat, lng: lng, distance: distance) else {
            return (-1, -1)
        }
        return (MeituanApi.parseBatteryPct(raw), MeituanApi.parseRemainMileage(raw))
    }

    public func bikeBatteryByDistId(token: String, distId: String, lat: String, lng: String,
                                    distance: String) async -> Int {
        await bikeDetail(distId: distId, lat: lat, lng: lng, distance: distance).battery
    }

    public func bikeRemainMileage(token: String, distId: String, bikeNo: String,
                                  lat: String, lng: String, distance: String) async -> Double {
        await bikeDetail(distId: distId, lat: lat, lng: lng, distance: distance).remainMileage
    }

    /// 按车牌号查电量（地图还没加载附近车辆时用）
    public func bikeBattery(token: String, bikeNo: String, lat: String, lng: String) async -> Int {
        if bikeNo.isEmpty { return -1 }
        var form = APIForm()
        form.put("bikeNo", bikeNo)
        form.put("latitude", lat)
        form.put("longitude", lng)
        form.put("citycode", "210200")
        let raw = await post("/api/windmill/facade/nearby/bikeInfo.do", form: form, token: token,
                             bikeSessionId: "", uuid: "")
        if raw.hasPrefix("ERR") { return -1 }
        return MeituanApi.parseBatteryPct(raw)
    }

    /// 地图围栏缓存使用与接口响应相同的字段，保证重启后仍走同一个解析器。
    public static func fencesJSON(_ fences: [Fence]) -> String {
        let items = fences.filter { $0.points.count >= 3 }.map { fence -> [String: Any] in
            [
                "fenceId": fence.id,
                "fenceType": fence.type,
                "geoJson": fence.points.map { "\($0.lng),\($0.lat)" }.joined(separator: ";")
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["fenceData": items],
                                                     options: [.sortedKeys]) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// 围栏列表（按 fenceId 分段，字段顺序无关）
    public static func parseFences(_ raw: String?) -> [Fence] {
        guard let text = raw else { return [] }
        var out: [Fence] = []
        let marker = "\"fenceId\""
        var searchStart = text.startIndex
        while let range = text.range(of: marker, range: searchStart..<text.endIndex) {
            let nextRange = text.range(of: marker, range: range.upperBound..<text.endIndex)
            let segment = String(text[range.lowerBound..<(nextRange?.lowerBound ?? text.endIndex)])
            searchStart = nextRange?.lowerBound ?? text.endIndex

            let geoJson = JsonScan.pickStr(segment, "geoJson")
            if geoJson.isEmpty { continue }
            var type = Int(exactly: JsonScan.pickNum(segment, "fenceType")) ?? 0
            if type == 0 {
                type = Int(JsonScan.pickStr(segment, "fenceType")) ?? 0
            }

            var fence = Fence()
            fence.id = JsonScan.pickStr(segment, "fenceId")
            fence.type = type
            var minLat = 1e9, maxLat = -1e9, minLng = 1e9, maxLng = -1e9
            for pair in geoJson.split(separator: ";") {
                let xy = pair.split(separator: ",")
                guard xy.count == 2,
                      let lng = Double(xy[0].trimmingCharacters(in: .whitespaces)),
                      let lat = Double(xy[1].trimmingCharacters(in: .whitespaces)),
                      (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lng) else { continue }
                fence.points.append(GeoPoint(lat: lat, lng: lng))
                minLat = min(minLat, lat)
                maxLat = max(maxLat, lat)
                minLng = min(minLng, lng)
                maxLng = max(maxLng, lng)
            }
            if fence.points.count >= 3 {
                fence.sizeH = Int(((maxLat - minLat) * 111000).rounded())
                fence.sizeW = Int(((maxLng - minLng) * 111000
                    * cos((minLat + maxLat) / 2 * Double.pi / 180)).rounded())
                out.append(fence)
            }
        }
        return out
    }

    /// token 校验：EMPTY / OK / EXPIRED / ERR
    public func verifyToken(_ token: String) async -> String {
        if token.count < 30 { return "EMPTY" }
        var raw = await unlockCheck(token: token, bikeSession: "", city: "210200")
        if raw.hasPrefix("ERR") {
            try? await Task.sleep(nanoseconds: 500_000_000)
            raw = await unlockCheck(token: token, bikeSession: "", city: "210200")
        }
        if raw.hasPrefix("HTTP401 ") { return "EXPIRED" }
        if MeituanApi.isTokenExpiredResponse(raw) { return "EXPIRED" }
        return MeituanApi.isTokenAccepted(raw) ? "OK" : "ERR"
    }

    // MARK: - 账单、结算与还车结果

    /// 只有解析出订单，或成功响应中确实存在权威空订单数组时才返回结果。
    /// data:null、未知对象结构或非空但无法识别的数组都不能清空本地账单。
    public static func parseBillsIfAvailable(_ raw: String) -> [Bill]? {
        guard isBillListSuccess(raw), let root = jsonObject(from: raw) else { return nil }
        let bills = parseBills(raw)
        if !bills.isEmpty || hasAuthoritativeEmptyBillList(root) { return bills }
        return nil
    }

    /// totalRidingHistory 原始响应 → 账单；金额字段 originFee/actualFee 的单位都是分。
    public static func parseBills(_ raw: String) -> [Bill] {
        guard let root = jsonObject(from: raw) else { return [] }
        var items: [[String: Any]] = []
        collectOrderItems(from: root, into: &items)
        var seen = Set<String>()
        var bills: [Bill] = []
        for item in items {
            let orderId = directText(item, keys: ["orderId", "orderid", "orderID", "order_id"])
            guard !orderId.isEmpty, !seen.contains(orderId) else { continue }
            seen.insert(orderId)

            var bill = Bill()
            bill.orderId = orderId
            bill.bikeNo = directText(item, keys: ["bikeId", "bikeNo", "bikeNumber", "bikeno"])
            bill.startMs = directTimestamp(item, keys: [
                "startTime", "startTimeStr", "beginTime", "rideStartTime", "orderStartTime"
            ])
            bill.endMs = directTimestamp(item, keys: [
                "endTime", "endTimeStr", "finishTime", "rideEndTime", "orderEndTime"
            ])
            bill.startTime = directText(item, keys: ["startTime", "startTimeStr", "beginTime"])
            bill.endTime = directText(item, keys: ["endTime", "endTimeStr", "finishTime"])
            if bill.startTime.isEmpty { bill.startTime = formatBillTime(bill.startMs) }
            if bill.endTime.isEmpty { bill.endTime = formatBillTime(bill.endMs) }
            if bill.startMs > 0 && bill.endMs > bill.startMs {
                bill.durationSeconds = (bill.endMs - bill.startMs) / 1000
            } else {
                bill.durationSeconds = directNumber(item, keys: [
                    "durationSeconds", "duration", "ridingTime", "rideTime"
                ]) ?? 0
            }
            bill.distanceMeters = directNumber(item, keys: ["distance", "distanceMeters"]) ?? 0
            bill.desc = directText(item, keys: [
                "discountDesc", "marketDesc", "cardDesc", "marketTagDesc"
            ])

            let originCents = directNumber(item, keys: ["originFee", "originAmount"])
            let actualCents = directNumber(item, keys: ["actualFee"])
            let due = actualCents.map { $0 / 100 }
            var origin = originCents.map { $0 / 100 }
            if (origin ?? 0) <= 0, let due, due > 0 { origin = due }
            let legacyFee = directMoney(item, keys: [
                "totalAmount", "amount", "shouldPay", "fee"
            ])
            bill.fee = origin ?? due ?? legacyFee ?? 0

            let status = directText(item, keys: ["ridingPayStatus", "payStatus"])
            let explicitZero = actualCents.map { $0 <= 0.5 } ?? false
            let settled = status == "2" || status.lowercased() == "paid" || status == "已支付"
            let legacyPaid = directBool(item, keys: ["paid", "isPaid"])
            bill.paid = settled || explicitZero || (status.isEmpty && legacyPaid == true)

            let legacyActual = directMoney(item, keys: [
                "actualPay", "realPay", "paidAmount", "payAmount"
            ])
            if let due {
                bill.actualPay = max(bill.fee - due, 0)
            } else if let legacyActual {
                bill.actualPay = legacyActual
            } else if bill.paid {
                // 已付状态足以确认无待付，但不能反作用于未付且缺金额的记录。
                bill.actualPay = max(bill.fee, 0)
            } else {
                bill.actualPay = 0
            }
            bill.settling = !bill.paid
            bill.estimated = bill.settling
            bill.payUrl = directText(item, keys: ["payUrl", "payURL"])
            bills.append(bill)
        }
        // 与 Android Bills.parseServer 一致：未结算单（ridingPayStatus=1）拿不到最终金额，
        // actualFee 还是原价，骑行卡能否抵扣取决于城市与车型，不能用别的单反推，
        // 所以待付一律按服务端应付原价算、只标成估算，宁可偏高也不能偏低。
        for index in bills.indices where bills[index].settling {
            bills[index].actualPay = 0
            bills[index].estimated = true
        }
        return bills.enumerated().sorted { lhs, rhs in
            if lhs.element.endMs == rhs.element.endMs { return lhs.offset < rhs.offset }
            return lhs.element.endMs > rhs.element.endMs
        }.map { $0.element }
    }

    /// 从还车、endPage 或 riding/status 响应中生成真实结算账单；缺应付字段时不编造账单。
    /// `external` 为 true 时按 Android fetchExternalBill 的记账口径（实付 = realPay + 抵扣），
    /// false 时按 Android showFee 的口径。
    public static func parseSettlement(_ raw: String?, orderId: String, bikeNo: String,
                                       startMs: Double, endMs: Double,
                                       external: Bool = false) -> Bill? {
        guard let raw, hasSuccessfulTransportStatus(raw) else { return nil }
        let code = responseCode(raw)
        guard code.isEmpty || code == "0" || code == "102200" else { return nil }
        guard let root = jsonObject(from: raw),
              let should = moneyValue(firstJSONValue(root, keys: [
                "shouldPay", "totalAmount", "amount", "orderAmount"
              ])), should >= 0 else { return nil }
        let actual = moneyValue(firstJSONValue(root, keys: [
            "actualPay", "realPay", "paidAmount", "payAmount"
        ])) ?? 0
        let discount = settlementDiscount(root)
        let due: Double
        if external {
            // 与 MainActivity.fetchExternalBill:4860 一致：实付 = realPay + 抵扣，
            // 待付 = 应付 - 实付 = 应付 - realPay - 抵扣。
            due = max(0, should - actual - discount)
        } else {
            // 与 MainActivity.showFee:5069 一致：有骑行卡/券抵扣时，actualPay 是折后金额，
            // 只按「应付 - 优惠」计算。
            due = max(0, discount > 0 ? should - discount : should - actual)
        }

        var bill = Bill()
        let responseOrderId = textValue(firstJSONValue(root, keys: ["orderId", "orderid"]))
        guard responseOrderId.isEmpty || responseOrderId == "null" || responseOrderId == orderId else {
            return nil
        }
        bill.orderId = responseOrderId.isEmpty || responseOrderId == "null" ? orderId : responseOrderId
        bill.bikeNo = bikeNo
        bill.startMs = startMs
        bill.endMs = endMs
        bill.startTime = formatBillTime(startMs)
        bill.endTime = formatBillTime(endMs)
        bill.durationSeconds = endMs > startMs ? (endMs - startMs) / 1000 : 0
        bill.fee = should
        bill.actualPay = max(should - due, 0)
        bill.desc = textValue(firstJSONValue(root, keys: [
            "marketDesc", "discountDesc", "cardDesc", "marketTagDesc"
        ]))
        bill.paid = due <= 0.005 + 1e-12
        // 结束页金额是权威值：未付时属于「已结算待支付」，必须能进入支付入口。
        bill.settling = !bill.paid
        bill.estimated = false
        bill.payUrl = pickPayURL(raw)
        return bill
    }

    /// 从未支付拦截页挑选收银台或支付深链。
    public static func pickPayURL(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        let text = raw.replacingOccurrences(of: "\\/", with: "/")
        let pattern = "(?:https?|imeituan|meituan|alipays|weixin)://[^\"'\\\\\\s]{4,900}"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return "" }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let urls = regex.matches(in: text, range: range).compactMap { match -> String? in
            guard let range = Range(match.range, in: text) else { return nil }
            return String(text[range])
        }
        // 先全局找收银台，避免前面的普通订单链接抢走后面的支付链接。
        for url in urls {
            let lower = url.lowercased()
            if lower.contains("pay") || lower.contains("cashier") || lower.contains("settle") {
                return url
            }
        }
        // 普通 H5 订单页通常没有支付能力；美团/支付宝/微信深链可作为兜底。
        for url in urls {
            let lower = url.lowercased()
            if lower.hasPrefix("imeituan://") || lower.hasPrefix("meituan://")
                || lower.hasPrefix("alipays://") || lower.hasPrefix("weixin://") {
                return url
            }
        }
        return ""
    }

    /// 用拦截页权威金额（分）覆盖对应订单，并保存支付地址。
    public static func applySettlePage(_ raw: String?, orderId: String,
                                       to bills: [Bill]) -> [Bill] {
        guard !orderId.isEmpty else { return bills }
        // 与 Android applySettleAmount 一致：HTTP 状态、业务码、返回的 orderId 一律不校验，
        // 只要原文里能抓到合法的 unpaidFee，就按权威金额覆盖本机账单。
        guard let info = settlePageInfo(raw) else { return bills }
        let unpaid = info.unpaid
        let deduction = info.deduction
        let payUrl = info.payURL
        // 与 Android syncSettlePage 一致：只有 http 收银台才存成支付地址，
        // 其他链接记日志不采用，避免把用户带错页面。
        let strongPayUrl = isCashierURL(payUrl)
        var result = bills

        for index in result.indices where result[index].orderId == orderId {
            // 与 Android Bills.setAmount 一致：应付 = 待付 + 抵扣，实付 = 抵扣
            result[index].fee = unpaid + deduction
            result[index].actualPay = deduction
            result[index].paid = deduction + 0.005 + 1e-12 >= unpaid + deduction
            result[index].settling = !result[index].paid
            result[index].estimated = false
            if strongPayUrl { result[index].payUrl = payUrl }
        }
        return result
    }

    /// 拦截页里的权威金额（元）与支付地址；unpaidFee 缺失或非法时返回 nil。
    /// 与 Android applySettleAmount 一致：直接从原文按字段名抓，不要求整包是合法 JSON；
    /// deductionFee 缺失/非法按 0（Android centsOf 同样吞掉异常）。
    public static func settlePageInfo(_ raw: String?) -> (unpaid: Double, deduction: Double, payURL: String)? {
        let unpaidRaw = rawField(raw, "unpaidFee").trimmingCharacters(in: .whitespaces)
        guard !unpaidRaw.isEmpty,
              unpaidRaw.range(of: #"^\d+(?:\.\d+)?$"#, options: .regularExpression) != nil else {
            return nil
        }
        let unpaidCents = Double(unpaidRaw) ?? 0
        let deductionCents = Double(rawField(raw, "deductionFee")
            .trimmingCharacters(in: .whitespaces)) ?? 0
        return (unpaidCents / 100, deductionCents / 100, pickPayURL(raw))
    }

    /// 与 Android Api.findField 一致：先从原文抓 `"key":"字符串"`，
    /// 再退回 `"key":裸数字`（只吃数字、小数点与负号），不要求整包是合法 JSON。
    public static func rawField(_ raw: String?, _ key: String) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        let quoted = "\"\(key)\":\""
        if let range = raw.range(of: quoted), let end = raw[range.upperBound...].firstIndex(of: "\"") {
            return String(raw[range.upperBound..<end])
        }
        let bare = "\"\(key)\":"
        if let range = raw.range(of: bare) {
            var value = ""
            for character in raw[range.upperBound...] {
                guard "0123456789.-".contains(character) else { break }
                value.append(character)
            }
            return value
        }
        return ""
    }

    /// 与 Android syncSettlePage 的 strong 判定一致：http 收银台才算可用的支付地址
    public static func isCashierURL(_ url: String) -> Bool {
        let lower = url.lowercased()
        guard lower.hasPrefix("http") else { return false }
        return ["pay", "cashier", "settle"].contains { lower.contains($0) }
    }

    /// 与 Android MainActivity.urlKeysOf 一致：列出响应里所有像链接的字段名，
    /// 方便判断支付地址藏在哪个字段；没有就返回「无」。
    public static func linkFieldNames(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "无" }
        guard let regex = try? NSRegularExpression(pattern: "\"([A-Za-z0-9_]{2,40})\"\\s*:") else {
            return "无"
        }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        var seen = Set<String>()
        var names: [String] = []
        for match in regex.matches(in: raw, range: range) {
            guard match.numberOfRanges > 1, let keyRange = Range(match.range(at: 1), in: raw) else {
                continue
            }
            let key = String(raw[keyRange])
            let lower = key.lowercased()
            guard lower.contains("url") || lower.contains("scheme") || lower.contains("pay")
                || lower.contains("cashier") || lower.contains("link") else { continue }
            if seen.insert(key).inserted { names.append(key) }
        }
        return names.isEmpty ? "无" : names.joined(separator: ",")
    }

    /// 与 Android 一致：check 只排除鉴权、无订单和明确位置拒绝，其余业务码允许继续探测。
    public static func isLockCheckAccepted(_ raw: String?) -> Bool {
        guard let raw, hasSuccessfulTransportStatus(raw), raw.contains("\"code\"") else { return false }
        let code = businessCode(raw)
        return !code.isEmpty && code != "500400" && code != "250" && code != "103008"
    }

    /// 从 lock/check 响应解析服务器自己算的「前往最近停车点 N 米」（唯一可信的距离来源）。
    /// 返回 -1 表示响应里没有该按钮；返回 9999 表示按钮存在但没有具体距离。
    public static func nearestParkingTextDistance(_ raw: String?) -> Double {
        guard let raw else { return -1 }
        guard let range = raw.range(of: "前往最近停车点") else { return -1 }
        var digits = ""
        for character in raw[range.upperBound...] {
            if character.isNumber || character == "." {
                digits.append(character)
            } else {
                break
            }
        }
        guard !digits.isEmpty, let value = Double(digits) else { return 9999 }
        return value
    }

    /// command 只表示指令受理，不能代替物理关锁确认。
    public static func isLockCommandAccepted(_ raw: String?) -> Bool {
        guard let raw, hasSuccessfulTransportStatus(raw) else { return false }
        let code = businessCode(raw)
        return code == "0" || code == "102200"
    }

    /// 仅 physicalLockTime 能在此确认物理关锁；无活跃订单由调用方结合 rideState 另行判断。
    public static func isPhysicalLockConfirmed(_ raw: String?) -> Bool {
        guard let raw, hasSuccessfulTransportStatus(raw) else { return false }
        let code = responseCode(raw)
        guard code.isEmpty || code == "0" || code == "102200" else { return false }
        guard let root = jsonObject(from: raw),
              let value = firstJSONValue(root, keys: ["physicalLockTime"]) else { return false }
        if value is NSNull || isBoolean(value) { return false }
        if let number = strictNumber(value) { return number > 0 }
        let text = textValue(value).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let number = Double(text), !number.isFinite { return false }
        return !["", "0", "null", "false", "true"].contains(text)
    }

    private static func jsonObject(from raw: String?) -> Any? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        if text.hasPrefix("HTTP") {
            guard let start = text.firstIndex(where: { $0 == "{" || $0 == "[" }) else { return nil }
            text = String(text[start...])
        }
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func embeddedJSONObject(_ text: String) -> Any? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return nil }
        return jsonObject(from: trimmed)
    }

    private static func hasAuthoritativeEmptyBillList(_ value: Any) -> Bool {
        let collectionKeys = ["records", "list", "orderList", "orders", "ridingList", "items"]
        func emptyCollection(in dictionary: [String: Any]) -> Bool {
            var foundEmpty = false
            for key in collectionKeys {
                guard let array = dictionary[key] as? [Any] else { continue }
                // 任何已识别但非空的列表都不能被另一个空列表掩盖。
                if !array.isEmpty { return false }
                foundEmpty = true
            }
            return foundEmpty
        }
        guard let dictionary = value as? [String: Any] else { return false }
        if let data = dictionary["data"] {
            if let array = data as? [Any] { return array.isEmpty }
            guard let container = data as? [String: Any] else { return false }
            return emptyCollection(in: container)
        }
        return emptyCollection(in: dictionary)
    }

    /// 只收集数组里的订单对象，同时递归穿透 data/list/orderList 等任意层级。
    private static func collectOrderItems(from value: Any, into out: inout [[String: Any]]) {
        if let dictionary = value as? [String: Any] {
            for key in dictionary.keys.sorted() {
                if let nested = dictionary[key] { collectOrderItems(from: nested, into: &out) }
            }
        } else if let array = value as? [Any] {
            for element in array {
                if let dictionary = element as? [String: Any],
                   !directText(dictionary, keys: ["orderId", "orderid", "orderID", "order_id"]).isEmpty {
                    out.append(dictionary)
                }
                collectOrderItems(from: element, into: &out)
            }
        }
    }

    private static func firstJSONValue(_ value: Any, keys: [String]) -> Any? {
        if let dictionary = value as? [String: Any] {
            for key in keys {
                if let result = dictionary[key], !(result is NSNull) { return result }
            }
            for key in dictionary.keys.sorted() {
                guard let nested = dictionary[key] else { continue }
                if let result = firstJSONValue(nested, keys: keys) { return result }
            }
        } else if let array = value as? [Any] {
            for nested in array {
                if let result = firstJSONValue(nested, keys: keys) { return result }
            }
        } else if let text = value as? String, let nested = embeddedJSONObject(text) {
            return firstJSONValue(nested, keys: keys)
        }
        return nil
    }

    private static func allJSONValues(_ value: Any, keys: Set<String>) -> [Any] {
        var result: [Any] = []
        if let dictionary = value as? [String: Any] {
            for key in dictionary.keys.sorted() {
                guard let nested = dictionary[key] else { continue }
                if keys.contains(key), !(nested is NSNull) { result.append(nested) }
                result.append(contentsOf: allJSONValues(nested, keys: keys))
            }
        } else if let array = value as? [Any] {
            for nested in array { result.append(contentsOf: allJSONValues(nested, keys: keys)) }
        } else if let text = value as? String, let nested = embeddedJSONObject(text) {
            result.append(contentsOf: allJSONValues(nested, keys: keys))
        }
        return result
    }

    private static func directText(_ dictionary: [String: Any], keys: [String]) -> String {
        for key in keys {
            guard let value = dictionary[key] else { continue }
            let text = textValue(value)
            if !text.isEmpty && text.lowercased() != "null" { return text }
        }
        return ""
    }

    private static func textValue(_ value: Any?) -> String {
        guard let value, !(value is NSNull), !isBoolean(value) else { return "" }
        if let text = value as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    private static func isBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return value is Bool }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// 严格数值转换：缺失、空串、null、布尔值和带单位文案都不是数值 0。
    private static func strictNumber(_ value: Any?) -> Double? {
        guard let value, !(value is NSNull), !isBoolean(value) else { return nil }
        let number: Double?
        if let value = value as? NSNumber {
            number = value.doubleValue
        } else if let text = value as? String {
            number = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            number = nil
        }
        guard let number, number.isFinite else { return nil }
        return number
    }

    private static func moneyValue(_ value: Any?) -> Double? {
        if let number = strictNumber(value) { return number }
        guard let text = textValue(value).nilIfEmpty,
              let match = text.firstMatch(of: "([0-9]+(?:\\.[0-9]+)?)"),
              let number = Double(match), number.isFinite else { return nil }
        return number
    }

    private static func directNumber(_ dictionary: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            if let number = strictNumber(dictionary[key]), number >= 0 { return number }
        }
        return nil
    }

    private static func directMoney(_ dictionary: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            if let number = moneyValue(dictionary[key]), number >= 0 { return number }
        }
        return nil
    }

    private static func directBool(_ dictionary: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            guard let value = dictionary[key] else { continue }
            if let bool = value as? Bool { return bool }
            if let text = value as? String {
                switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "true", "1", "yes": return true
                case "false", "0", "no": return false
                default: break
                }
            }
        }
        return nil
    }

    private static func directTimestamp(_ dictionary: [String: Any], keys: [String]) -> Double {
        for key in keys {
            guard let value = dictionary[key] else { continue }
            if let number = strictNumber(value), number > 0 {
                let text = textValue(value)
                if text.count == 14, text.utf8.allSatisfy({ (48...57).contains($0) }) {
                    let millis = parseTimeMillis(text, now: Int64(Date().timeIntervalSince1970 * 1000))
                    if millis > 0 { return Double(millis) }
                }
                // 兼容少数旧接口的秒时间戳，新接口的 13 位毫秒原样保留。
                return number < 100_000_000_000 ? number * 1000 : number
            }
            if let text = value as? String {
                let millis = parseTimeMillis(text, now: Int64(Date().timeIntervalSince1970 * 1000))
                if millis > 0 { return Double(millis) }
            }
        }
        return 0
    }

    /// 供结算日志复用的抵扣金额（元）：与 parseSettlement 算待付时同一套规则（Android discountOf）。
    public static func settlementDiscountOf(_ raw: String?) -> Double {
        guard let raw, let root = jsonObject(from: raw) else { return 0 }
        return settlementDiscount(root)
    }

    private static func settlementDiscount(_ root: Any) -> Double {
        let structuredKeys: Set<String> = [
            "discountAmount", "couponAmount", "cardDiscount", "deductAmount",
            "reduceAmount", "preferentialAmount", "marketAmount", "payDiscount"
        ]
        var discount = 0.0
        for value in allJSONValues(root, keys: structuredKeys) {
            if let amount = moneyValue(value), amount > discount { discount = amount }
        }
        let descriptionKeys: Set<String> = [
            "marketDesc", "marketTagDesc", "discountDesc", "cardDesc"
        ]
        for value in allJSONValues(root, keys: descriptionKeys) {
            let text = textValue(value)
            guard text.contains("抵扣") || text.contains("优惠") || text.contains("减免")
                    || text.contains("已减") || text.contains("卡") else { continue }
            if let amount = moneyValue(text), amount > discount { discount = amount }
        }
        return discount
    }

    private static func businessCode(_ raw: String) -> String {
        if let root = jsonObject(from: raw) {
            let rootCode = textValue(firstJSONValue(root, keys: ["code"]))
            if !rootCode.isEmpty { return rootCode }
        }
        // Android findCode 是全文扫描第一个 code（含嵌套字段），根级取不到时保持同样行为
        return JsonScan.findCode(raw)
    }

    private static func formatBillTime(_ milliseconds: Double) -> String {
        guard milliseconds > 0, milliseconds.isFinite else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: Date(timeIntervalSince1970: milliseconds / 1000))
    }

    // MARK: - 内部

    private static func locationJson(lat: String, lng: String) -> String {
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        return "[{\"longitude\":\(lng),\"latitude\":\(lat),\"accuracy\":2.0,\"speed\":0,"
            + "\"positionMode\":\"gps\",\"locationProvider\":\"mmp\",\"locationTime\":\(ts),"
            + "\"locationGotTime\":\(ts),\"direction\":\"\",\"locationModel\":\"SinglePosition\","
            + "\"provider\":\"gps\",\"newSource\":\"mmp\",\"mtTimestamp\":\(ts),"
            + "\"_mtGotTimestamp\":\(ts)}]"
    }

    private static func locationHeaders(lat: String, lng: String, ts: String) -> [String: String] {
        [
            "latitude": lat,
            "longitude": lng,
            "locationTime": ts,
            "locationGotTime": ts,
            "accuracy": accuracyOfficial,
            "speed": "0",
            "positionmode": "gps",
            "locationprovider": "mmp",
            "locationModel": "MultiPosition"
        ]
    }
}

// MARK: - 小工具

extension String {
    public var nilIfEmpty: String? { isEmpty ? nil : self }

    /// 只接受 ASCII 0-9。全角、阿拉伯-印度数字等 Unicode 数字不是合法车号。
    public var isASCIIDigits: Bool {
        !isEmpty && allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// 取第一个正则匹配的捕获组（无捕获组时返回整个匹配）
    func firstMatch(of pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(startIndex..<endIndex, in: self)
        guard let match = regex.firstMatch(in: self, range: range) else { return nil }
        let groupRange = match.numberOfRanges > 1 ? match.range(at: 1) : match.range
        guard let swiftRange = Range(groupRange, in: self) else { return nil }
        return String(self[swiftRange])
    }

    func firstMatchGroups(of pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(startIndex..<endIndex, in: self)
        guard let match = regex.firstMatch(in: self, range: range) else { return nil }
        var out: [String] = []
        for index in 1..<match.numberOfRanges {
            if let swiftRange = Range(match.range(at: index), in: self) {
                out.append(String(self[swiftRange]))
            } else {
                out.append("")
            }
        }
        return out
    }
}
