import XCTest
@testable import QXCore

private final class MockTransport: HttpTransport {
    private(set) var requests: [HttpRequest] = []
    private let response: HttpResponse

    init(response: HttpResponse) {
        self.response = response
    }

    func send(_ request: HttpRequest) async throws -> HttpResponse {
        requests.append(request)
        return response
    }
}

final class CoreTests: XCTestCase {

    func testMD5KnownVector() {
        XCTAssertEqual(MD5.hex("abc"), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(MD5.hex(""), "d41d8cd98f00b204e9800998ecf8427e")
    }

    func testAccountInputMatchesSessionAndLoginSheet() {
        XCTAssertNil(AccountLogic.inputError(user: "rider_2026", password: "12345678"))
        XCTAssertNil(AccountLogic.inputError(user: "abc", password: String(repeating: "p", count: 128)))
        XCTAssertEqual(AccountLogic.inputError(user: "含中文", password: "12345678"), "INVALID_INPUT")
        XCTAssertEqual(AccountLogic.inputError(user: "ab", password: "12345678"), "INVALID_INPUT")
        XCTAssertEqual(AccountLogic.inputError(user: "abc", password: "1234567"), "INVALID_INPUT")
        XCTAssertEqual(AccountLogic.inputError(user: "abc", password: String(repeating: "p", count: 129)), "INVALID_INPUT")
    }

    func testAccountSessionRemainingSecondsKeepTheirUnit() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(
            AccountLogic.sessionValidUntil(remainingSeconds: 86_400, now: now),
            now.addingTimeInterval(86_400)
        )
        XCTAssertEqual(
            AccountLogic.sessionValidUntil(remainingSeconds: 1, now: now),
            now.addingTimeInterval(1)
        )
        XCTAssertNil(AccountLogic.sessionValidUntil(remainingSeconds: 0, now: now))
        XCTAssertNil(AccountLogic.sessionValidUntil(remainingSeconds: -1, now: now))
    }

    func testDeviceIdIsStableAcrossFirstAndLaterLaunches() {
        let hash = String(repeating: "ab", count: 32)
        let first = AccountLogic.canonicalDeviceId(stored: nil, generatedHash: hash)
        XCTAssertEqual(first, "a1" + String(hash.prefix(46)))
        XCTAssertEqual(AccountLogic.canonicalDeviceId(stored: first, generatedHash: hash), first)

        // 旧版 Keychain 只保存摘要，后续启动一直使用 b1 + 完整摘要。
        let migrated = AccountLogic.canonicalDeviceId(stored: hash, generatedHash: hash)
        XCTAssertEqual(migrated, "b1" + hash)
        XCTAssertEqual(AccountLogic.canonicalDeviceId(stored: migrated, generatedHash: hash), migrated)
        XCTAssertEqual(AccountLogic.canonicalDeviceId(stored: "broken", generatedHash: "bad"), "")
    }

    func testFormEncodingMatchesJavaURLEncoder() {
        var form = APIForm()
        form.put("bikeCode", "http://www.mobike.com/download/app.html?b=1234_1")
        XCTAssertEqual(
            form.encoded,
            "bikeCode=http%3A%2F%2Fwww.mobike.com%2Fdownload%2Fapp.html%3Fb%3D1234_1"
        )
        var space = APIForm()
        space.put("k", "a b")
        XCTAssertEqual(space.encoded, "k=a+b")
    }

    func testBleFrameLayout() {
        let frame = BleProtocol.buildFrame(command: "AB")
        XCTAssertEqual(frame?.count, 120)
        XCTAssertEqual(String(bytes: Array(frame!.prefix(4)), encoding: .utf8), "60AB")
        XCTAssertTrue(frame!.dropFirst(4).allSatisfy { $0 == BleProtocol.padding })
        XCTAssertEqual(BleProtocol.chunkSize(mtu: 23), 20)
        XCTAssertEqual(BleProtocol.chunkSize(mtu: 250), 120)
        XCTAssertEqual(BleProtocol.chunks(frame: frame!, mtu: 23).count, 6)
        XCTAssertEqual(
            BleProtocol.notifyCharacteristic(forWrite: BleProtocol.writeCharacteristic),
            BleProtocol.notifyCharacteristic
        )
        XCTAssertEqual(
            BleProtocol.notifyCharacteristic(forWrite: BleProtocol.writeCharacteristicB.uppercased()),
            BleProtocol.notifyCharacteristicB
        )
        XCTAssertNil(BleProtocol.notifyCharacteristic(forWrite: "unknown"))
        XCTAssertEqual(BleProtocol.chunks(frame: [], mtu: 23), [])
    }

    func testDistIdTail() {
        XCTAssertEqual(DistIdDecoder.tail4("8123456789"), "6789")
        XCTAssertEqual(DistIdDecoder.tail4("12"), "")
        XCTAssertEqual(DistIdDecoder.decode("123"), "")
    }

    func testDistIdDecoderMatchesAndroidSuffixHandling() {
        // X/Z 在 Android 映射表里明确对应 '?'，不能拼出带问号的车号。
        XCTAssertEqual(DistIdDecoder.decode("8X123456789"), "")
        XCTAssertEqual(DistIdDecoder.decode("8Z123456789"), "")
        // 与 Android 一致：末两位原样搬运，不做数字校验。
        XCTAssertEqual(DistIdDecoder.decode("8123456789A"), "837390529A")
        XCTAssertEqual(DistIdDecoder.decode("812345678９0"), "83739052９0")
        XCTAssertEqual(DistIdDecoder.decode("81234567890"), "8373905290")
    }

    func testBikePayloadParserMobikeAndNestedURL() {
        let expected = "0200142909"
        XCTAssertEqual(
            BikePayloadParser.bikeNo(from: "  http://www.mobike.com/download/app.html?b=0200142909_1  "),
            expected
        )
        let nested = "imeituan://www.meituan.com/bike?url="
            + "http%3A%2F%2Fwww.mobike.com%2Fdownload%2Fapp.html%3Fb%3D0200142909_1"
        XCTAssertEqual(BikePayloadParser.bikeNo(from: nested), expected)
        XCTAssertEqual(
            BikePayloadParser.bikeNo(from: "https://example.test/?a=1&amp;BikeNo:0200142909"),
            expected
        )

        // + 不能变成空白，否则会把前一个键误判为命中。
        XCTAssertEqual(BikePayloadParser.bikeNo(from: "prefix+b=123456 9876543210"), "9876543210")
    }

    func testBikePayloadParserKeysAndJSON() {
        for key in ["b", "bikecode", "bikeid", "bikeno", "distid", "code", "no", "n", "sn", "id"] {
            XCTAssertEqual(BikePayloadParser.bikeNo(from: "?\(key)=123456"), "123456", key)
            XCTAssertEqual(
                BikePayloadParser.bikeNo(from: "(\(key.uppercased()):987654321)"),
                "987654321",
                key
            )
        }
        XCTAssertEqual(BikePayloadParser.bikeNo(from: #"{"bikeNo":"0200142909"}"#), "0200142909")
        XCTAssertEqual(BikePayloadParser.bikeNo(from: "?n=3110457021"), "3110457021")
    }

    func testBikePayloadParserDistIdAndPlainNumbers() {
        XCTAssertEqual(BikePayloadParser.bikeNo(from: "81234567890"), "8373905290")
        XCTAssertEqual(BikePayloadParser.bikeNo(from: "?distId=81234567890"), "8373905290")
        XCTAssertEqual(BikePayloadParser.bikeNo(from: " 0200142909\n"), "0200142909")
        XCTAssertEqual(BikePayloadParser.bikeNo(from: "12345678901"), "12345678901")
    }

    func testBikePayloadParserFallbackChoosesLongestSegment() {
        XCTAssertEqual(
            BikePayloadParser.bikeNo(from: "普通文本：编号 123456，另一编号 9876543210"),
            "9876543210"
        )
        XCTAssertEqual(
            BikePayloadParser.bikeNo(from: "https://example.test/123/456789/0200142909?x=987654"),
            "0200142909"
        )
    }

    func testBikePayloadParserRejectsInvalidAndEmptyPayloads() {
        let invalid: [String?] = [
            nil, "", " \n", "abc", "b=12345", "1234567890123",
            #"{"bikeNo":"1234567890123"}"#
        ]
        for payload in invalid {
            XCTAssertEqual(BikePayloadParser.bikeNo(from: payload), "", String(describing: payload))
        }
    }

    func testGCJOffsetInChina() {
        let point = CoordConvert.wgs2gcj(lat: 38.9140, lng: 121.6147)
        XCTAssertNotEqual(point.lat, 38.9140)
        XCTAssertNotEqual(point.lng, 121.6147)
        let outside = CoordConvert.wgs2gcj(lat: 48.8566, lng: 2.3522)
        XCTAssertEqual(outside.lat, 48.8566)
    }

    func testBleMapNormalisation() {
        XCTAssertEqual(BleMapStore.normMac("a0:b1:c2:d3:e4:f5"), "A0:B1:C2:D3:E4:F5")
        XCTAssertEqual(BleMapStore.normMac("A0-B1-C2-D3-E4-F5"), "A0:B1:C2:D3:E4:F5")
        XCTAssertEqual(BleMapStore.normMac("xyz"), "")
        XCTAssertEqual(BleMapStore.normBike(" 8123456789 "), "8123456789")
        XCTAssertEqual(BleMapStore.normBike("null"), "")
    }

    func testBleMapRoundTrip() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blemap-test-\(UUID().uuidString)")
        let store = BleMapStore(directory: dir)
        XCTAssertTrue(store.putObserved(bikeNo: "8123456789", mac: "a0:b1:c2:d3:e4:f5"))
        XCTAssertTrue(store.supports(bikeNo: "8123456789", mac: ""))
        XCTAssertEqual(store.macOfBike("8123456789"), "A0:B1:C2:D3:E4:F5")

        let reloaded = BleMapStore(directory: dir)
        XCTAssertEqual(reloaded.macOfBike("8123456789"), "A0:B1:C2:D3:E4:F5")
        XCTAssertEqual(reloaded.seenPairs().count, 1)
        try? FileManager.default.removeItem(at: dir)
    }

    func testBleMapCloudMergeWritesSeenEvidenceLikeAndroid() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blemap-cloud-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BleMapStore(directory: dir)
        let line = "8123456789|a0:b1:c2:d3:e4:f5"
        XCTAssertEqual(store.mergeCloud([line]), 1)
        XCTAssertEqual(store.macOfBike("8123456789"), "A0:B1:C2:D3:E4:F5")
        // 与 Android 一致：云端合并也写 seen，本次进程立即显示蓝牙证据。
        XCTAssertTrue(store.supports(bikeNo: "8123456789", mac: ""))
        XCTAssertTrue(store.supports(bikeNo: "", mac: "A0:B1:C2:D3:E4:F5"))
        XCTAssertEqual(store.seenPairs(), ["8123456789|A0:B1:C2:D3:E4:F5"])

        let reloaded = BleMapStore(directory: dir)
        XCTAssertEqual(reloaded.macOfBike("8123456789"), "A0:B1:C2:D3:E4:F5")
        XCTAssertTrue(reloaded.supports(bikeNo: "8123456789", mac: ""))
        XCTAssertEqual(reloaded.seenPairs(), ["8123456789|A0:B1:C2:D3:E4:F5"])
        // 同一条记录再合并不重复计数。
        XCTAssertEqual(reloaded.mergeCloud([line]), 0)
    }

    func testBleMapChangedMacRemovesStaleReverseMapping() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blemap-reverse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BleMapStore(directory: dir)
        let oldMac = "A0:B1:C2:D3:E4:F5"
        let newMac = "A0:B1:C2:D3:E4:F6"
        store.put(bikeNo: "8123456789", mac: oldMac)
        store.put(bikeNo: "8123456789", mac: newMac)
        XCTAssertEqual(store.macOfBike("8123456789"), newMac)
        XCTAssertEqual(store.bikeOfMac(oldMac), "")
        XCTAssertEqual(store.bikeOfMac(newMac), "8123456789")

        // 旧地址若再次成为最新观测，要追加到文件尾部，重启后不能回滚。
        store.putObserved(bikeNo: "8123456789", mac: oldMac)
        XCTAssertEqual(store.macOfBike("8123456789"), oldMac)
        XCTAssertEqual(store.bikeOfMac(newMac), "")

        let reloaded = BleMapStore(directory: dir)
        XCTAssertEqual(reloaded.macOfBike("8123456789"), oldMac)
        XCTAssertEqual(reloaded.bikeOfMac(newMac), "")
        XCTAssertEqual(reloaded.bikeOfMac(oldMac), "8123456789")
    }

    func testBleMapPutManyAndBatchSupportQuery() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blemap-batch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BleMapStore(directory: dir)
        let pairs = [(bikeNo: "8123456789", mac: "a0:b1:c2:d3:e4:f5"),
                     (bikeNo: "8123456790", mac: "a0:b1:c2:d3:e4:f6")]
        // 一次写入两条，重复调用不再产生新行
        XCTAssertEqual(store.putMany(pairs), 2)
        XCTAssertEqual(store.putMany(pairs), 0)
        XCTAssertEqual(store.macOfBike("8123456789"), "A0:B1:C2:D3:E4:F5")
        XCTAssertEqual(store.macOfBike("8123456790"), "A0:B1:C2:D3:E4:F6")

        // 只有映射没有扫描证据，批量查询不能把车标成可见蓝牙
        XCTAssertTrue(store.supportedBikeNos(["8123456789", "8123456790", "", "abc"]).isEmpty)
        store.putObserved(bikeNo: "8123456789", mac: "a0:b1:c2:d3:e4:f5")
        XCTAssertEqual(store.supportedBikeNos(["8123456789", "8123456790", ""]), ["8123456789"])
    }

    func testBleMapRetriesAfterPersistenceFailure() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("blemap-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: path) }
        XCTAssertNoThrow(try Data("not a directory".utf8).write(to: path))
        let store = BleMapStore(directory: path)
        let line = "8123456789|A0:B1:C2:D3:E4:F5"
        XCTAssertTrue(store.put(bikeNo: "8123456789", mac: "A0:B1:C2:D3:E4:F5"))
        XCTAssertNil(try? String(contentsOf: path.appendingPathComponent(BleMapStore.mapFileName), encoding: .utf8))

        try? FileManager.default.removeItem(at: path)
        try? FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        XCTAssertTrue(store.put(bikeNo: "8123456789", mac: "A0:B1:C2:D3:E4:F5"))
        let saved = try? String(contentsOf: path.appendingPathComponent(BleMapStore.mapFileName), encoding: .utf8)
        XCTAssertEqual(saved, line + "\n")
    }

    func testFenceCacheRoundTripUsesParserCompatibleJSON() {
        var parking = Fence()
        parking.id = "P-1"
        parking.type = 102
        parking.points = [GeoPoint(lat: 31.0, lng: 121.0),
                          GeoPoint(lat: 31.001, lng: 121.0),
                          GeoPoint(lat: 31.001, lng: 121.001)]
        var noPark = Fence()
        noPark.id = "N-1"
        noPark.type = 103
        noPark.points = [GeoPoint(lat: 32.0, lng: 122.0),
                         GeoPoint(lat: 32.001, lng: 122.0),
                         GeoPoint(lat: 32.001, lng: 122.001)]

        let raw = MeituanApi.fencesJSON([parking, noPark])
        let decoded = MeituanApi.parseFences(raw)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded.first?.id, "P-1")
        XCTAssertEqual(decoded.first?.type, 102)
        XCTAssertEqual(decoded.first?.points, parking.points)
        XCTAssertEqual(decoded.last?.id, "N-1")
        XCTAssertEqual(decoded.last?.points, noPark.points)
    }

    func testPricingAndFee() {
        let json = "{\"startPay\":\"1.5元\",\"overRule\":\"15分钟内1.5元，超出后1.0元/10分钟\"}"
        let pricing = MeituanApi.parsePricing(json)
        XCTAssertEqual(pricing.startPay, 1.5)
        XCTAssertEqual(pricing.startMinutes, 15)
        XCTAssertEqual(pricing.overPrice, 1.0)
        XCTAssertEqual(pricing.overUnitMinutes, 10)
        XCTAssertEqual(MeituanApi.estimateFee(pricing, seconds: 600), 1.5)
        XCTAssertEqual(MeituanApi.estimateFee(pricing, seconds: 1500), 2.5)
    }

    func testParseBikePins() {
        let raw = "{\"data\":{\"bikeList\":["
            + "{\"distId\":\"81234567890\",\"distX\":121.6147,\"distY\":38.9140,"
            + "\"batteryInfo\":{\"batteryPowerPercentage\":88},\"remainMileage\":\"38\","
            + "\"remainMileageUnit\":\"公里\"},"
            + "{\"distId\":\"81234567901\",\"distX\":121.6148,\"distY\":38.9141,"
            + "\"batteryPowerPercentage\":42}"
            + "]}}"
        let pins = MeituanApi.parseBikePins(raw, grid: 0)
        XCTAssertEqual(pins.count, 2)
        XCTAssertEqual(pins[0].battery, 88)
        XCTAssertEqual(pins[0].remainMileage, 38)
        XCTAssertEqual(pins[1].battery, 42)
        XCTAssertFalse(pins[0].bikeNo.isEmpty)
    }

    func testBikePinsRejectInvalidCoordinatesAndUnsafeGrid() {
        let raw = #"{"bike":["# + [
            #"{"distId":"bad-infinite","distX":1e999,"distY":38.9}"#,
            #"{"distId":"bad-range","distX":999,"distY":38.9}"#,
            #"{"distId":"81234567890","distX":121.6147,"distY":38.914}"#
        ].joined(separator: ",") + "]}"
        let pins = MeituanApi.parseBikePins(raw, grid: 0)
        // 与 Android parseBikePins 一致：只跳过 distId 为空或坐标为 0 的项，不做经纬度范围校验
        XCTAssertEqual(pins.count, 3)
        XCTAssertEqual(pins.first?.distId, "bad-infinite")

        // 极小网格也不能让坐标除法溢出后在 Int 转换时崩溃。
        let safe = MeituanApi.parseBikePins(raw, grid: Double.leastNonzeroMagnitude)
        XCTAssertEqual(safe.count, 3)
    }

    func testBikePinsAndFencesAllowPrettyPrintedJSON() {
        let bikeRaw = """
        {
          "data": {
            "bikeList": [
              {
                "distId" : "81234567890",
                "distX" : 121.6147,
                "distY" : 38.9140,
                "batteryInfo" : { "batteryPowerPercentage" : "66" }
              }
            ]
          }
        }
        """
        let pins = MeituanApi.parseBikePins(bikeRaw, grid: 0)
        XCTAssertEqual(pins.count, 1)
        XCTAssertEqual(pins.first?.battery, 66)
        XCTAssertEqual(pins.first?.lat, 38.9140)

        let fenceRaw = """
        [ {
          "fenceId" : "pretty",
          "fenceType" : 102,
          "geoJson" : "121.61,38.91;121.62,38.91;121.62,38.92"
        } ]
        """
        let fences = MeituanApi.parseFences(fenceRaw)
        XCTAssertEqual(fences.count, 1)
        XCTAssertEqual(fences.first?.id, "pretty")
        XCTAssertEqual(fences.first?.type, 102)
    }

    func testBikeDetailSingleGetParsesBatteryAndMileage() async throws {
        let transport = MockTransport(response: HttpResponse(
            statusCode: 200,
            body: #"{"code":0,"data":{"batteryInfo":{"batteryPowerPercentage":73},"remainMileage":"12.5","remainMileageUnit":"公里"}}"#
        ))
        let api = MeituanApi(transport: transport)

        let detail = await api.bikeDetail(
            distId: "81234567890", lat: "38.9140000", lng: "121.6147000", distance: "25"
        )

        XCTAssertEqual(detail.battery, 73)
        XCTAssertEqual(detail.remainMileage, 12.5, accuracy: 0.000_001)
        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertTrue(request.url.absoluteString.contains("distId=81234567890"))
    }

    func testParseFences() {
        let raw = "[{\"fenceId\":\"f1\",\"fenceType\":2,"
            + "\"geoJson\":\"121.61,38.91;121.62,38.91;121.62,38.92;121.61,38.92\"}]"
        let fences = MeituanApi.parseFences(raw)
        XCTAssertEqual(fences.count, 1)
        XCTAssertEqual(fences[0].type, 2)
        XCTAssertEqual(fences[0].points.count, 4)
        XCTAssertGreaterThan(fences[0].sizeH, 0)
    }

    func testJsonScanAllowsWhitespaceEscapedQuotesAndNumericForms() {
        let raw = #"HTTP200 { "code" : "0", "message" : "拒绝 \"重试\"", "orderId" : 12345678901234567890 }"#
        XCTAssertEqual(JsonScan.findCode(raw), "0")
        XCTAssertEqual(JsonScan.findField(raw, "message"), #"拒绝 \"重试\""#)
        XCTAssertEqual(JsonScan.findField(raw, "orderId"), "12345678901234567890")
        XCTAssertEqual(JsonScan.pickStr(#"{ "bikeNo" : "0200142909" }"#, "bikeNo"), "0200142909")
        XCTAssertEqual(JsonScan.pickNum(#"{ "distance" : "12.5" }"#, "distance"), 12.5)
        XCTAssertEqual(JsonScan.pickNum(#"{ "distance" : 1.25e1 }"#, "distance"), 12.5)
    }

    func testJsonScanSkipsNonScalarOccurrencesAndFindsLaterScalar() {
        // 同名键可能先以对象/数组/null 出现，真正的值在后面；必须继续扫描，
        // 与 Android 端 `"key":"` 优先查找的行为一致。
        let raw = #"{"orderId":{"inner":1},"orderId":"12345678901234567890","code":null,"code":"0"}"#
        XCTAssertEqual(JsonScan.findField(raw, "orderId"), "12345678901234567890")
        XCTAssertEqual(JsonScan.findCode(raw), "0")
        XCTAssertEqual(JsonScan.pickNum(#"{"distance":[],"distance":"12.5"}"#, "distance"), 12.5)
        XCTAssertEqual(JsonScan.findField(#"{"count":{},"count":42}"#, "count"), "42")
        // 后续再也没有标量值时仍返回空串，而不是把对象本身当成值。
        XCTAssertEqual(JsonScan.findField(#"{"bike":{"orderId":"x"}}"#, "bike"), "")
    }


    func testBatteryParsingAllowsJSONWhitespaceAndQuotedValues() {
        XCTAssertEqual(
            MeituanApi.parseBatteryPct(#"{ "batteryInfo" : { "batteryPowerPercentage" : "88.9" }}"#),
            88
        )
        XCTAssertEqual(MeituanApi.parseBatteryPct(#"{ "batteryPower" : 42 }"#), 42)
        XCTAssertEqual(MeituanApi.parseBatteryPct(#"{ "batteryPower" : null }"#), -1)
        // 非法数值不能触发 Double → Int 转换崩溃，并可继续尝试备用电量字段。
        XCTAssertEqual(
            MeituanApi.parseBatteryPct(#"{"batteryPowerPercentage":1e999,"batteryPower":73}"#), 73
        )
        // 与 Android parseBatteryPct 一致：不做 0…100 钳制，超出范围按 Java (int) 规则饱和截断
        XCTAssertEqual(MeituanApi.parseBatteryPct(#"{"batteryPower":1e20}"#), Int(Int32.max))
        XCTAssertEqual(MeituanApi.parseBatteryPct(#"{"batteryPower":101}"#), 101)
        XCTAssertEqual(MeituanApi.parseBatteryPct(#"{"batteryPower":-1}"#), -1)
    }

    func testInvalidFenceNumbersAreIgnoredWithoutCrashing() {
        let validPoints = "121.61,38.91;121.62,38.91;121.62,38.92"
        let invalidType = MeituanApi.parseFences(
            #"{"fenceId":"bad-type","fenceType":1e999,"geoJson":"\#(validPoints)"}"#
        )
        XCTAssertEqual(invalidType.count, 1)
        XCTAssertEqual(invalidType.first?.type, 0)

        let invalidCoordinate = MeituanApi.parseFences(
            #"{"fenceId":"bad-point","fenceType":102,"geoJson":"nan,38.91;121.62,38.91;121.62,38.92"}"#
        )
        XCTAssertTrue(invalidCoordinate.isEmpty)
        let outOfRange = MeituanApi.parseFences(
            #"{"fenceId":"bad-range","fenceType":102,"geoJson":"121.61,999;121.62,38.91;121.62,38.92"}"#
        )
        XCTAssertTrue(outOfRange.isEmpty)
    }

    func testTokenParsing() {
        XCTAssertEqual(MeituanApi.isTokenAccepted("HTTP200 {\"code\":607}"), true)
        XCTAssertEqual(MeituanApi.isTokenAccepted("HTTP200 {\"code\":250}"), false)
        XCTAssertEqual(MeituanApi.isTokenAccepted("HTTP401 {}"), false)
        XCTAssertFalse(MeituanApi.isTokenValidResponse(
            #"HTTP200 {"data":{"code":0},"code":500}"#))
        XCTAssertTrue(MeituanApi.isTokenValidResponse(
            #"HTTP200 {"data":{"code":250},"code":0}"#))
        XCTAssertFalse(MeituanApi.isTokenAccepted(
            #"HTTP200 {"data":{"code":0},"code":250}"#))
        XCTAssertEqual(MeituanApi.candidates(cookie: "token=abcdefghijklmnopqrstuvwxyz;isid=1234567890123456789012").count, 2)
    }

    func testTokenProbeCandidatesRetainMediumLengthFallback() {
        let medium = String(repeating: "m", count: 80)
        let long = String(repeating: "L", count: 120)
        let short = "1234567890123456789012"
        let cookie = "token=\(medium);other=\(long);isid=\(short)"
        XCTAssertEqual(MeituanApi.probeCandidates(cookie: cookie), [long, medium])
        XCTAssertEqual(MeituanApi.probeCandidates(cookie: "token=\(medium)"), [medium])
        XCTAssertEqual(MeituanApi.probeCandidates(cookie: "isid=\(short)"), [])
    }

    func testBikeSessionFormat() {
        let first = MeituanApi.newBikeSession()
        let second = MeituanApi.newBikeSession()
        XCTAssertEqual(first.count, 26)
        XCTAssertNotEqual(first, second)
        XCTAssertNotNil(first.range(
            of: "^[0-9a-f]{11}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}$",
            options: .regularExpression
        ))
    }

    func testOrderIdRequiresServerConfirmation() {
        XCTAssertEqual(MeituanApi.orderId(from: "HTTP200 {\"code\":0,\"orderId\":\"123456\"}"), "123456")
        XCTAssertEqual(MeituanApi.orderId(from: "HTTP200 {\"code\":0,\"orderId\":987654}"), "987654")
        XCTAssertEqual(MeituanApi.orderId(from: "HTTP200 {\"code\":0,\"orderId\":null}"), "")
        XCTAssertEqual(MeituanApi.orderId(from: "HTTP200 {\"code\":0}"), "")
    }

    func testUnlockBikeMismatchIgnoresInternalDistId() {
        let requested = "8123456789"
        XCTAssertFalse(MeituanApi.hasUnlockBikeMismatch(
            #"{"code":0,"bikeId":"81234567890"}"#, requestedBike: requested))
        XCTAssertFalse(MeituanApi.hasUnlockBikeMismatch(
            #"{"code":0,"bikeNo":"8123456789"}"#, requestedBike: requested))
        XCTAssertTrue(MeituanApi.hasUnlockBikeMismatch(
            #"{"code":0,"bikeNo":"9876543210"}"#, requestedBike: requested))
        XCTAssertTrue(MeituanApi.hasUnlockBikeMismatch(
            #"{"code":0,"bikeNo":"invalid","bikeId":"9876543210"}"#, requestedBike: requested))
    }

    func testRideStateRequiresBusinessSuccess() {
        let now: Int64 = 1_700_000_000_000
        XCTAssertFalse(MeituanApi.isRideStateSuccess("ERR timeout"))
        XCTAssertFalse(MeituanApi.isRideStateSuccess("HTTP200 {\"code\":250}"))
        XCTAssertFalse(MeituanApi.isRideStateSuccess(
            #"HTTP200 {"data":{"code":0,"orderId":"wrong"},"code":500}"#))
        XCTAssertTrue(MeituanApi.isRideStateSuccess(
            #"HTTP200 {"data":{"code":250},"code":0}"#))
        XCTAssertEqual(MeituanApi.responseCode(
            #"HTTP200 {"data":{"code":0},"code":250}"#), "250")

        let active = "HTTP200 {\"code\":0,\"orderId\":\"O1\",\"bikeId\":\"8123456789\","
            + "\"bikeNo\":\"8123456789\",\"startTime\":\"\(now - 600_000)\"}"
        XCTAssertTrue(MeituanApi.isRideStateSuccess(active))
        let state = MeituanApi.parseRideState(active, now: now)
        XCTAssertEqual(state.orderId, "O1")
        XCTAssertEqual(state.bikeNo, "8123456789")
        XCTAssertEqual(Int64(state.startedAt), now - 600_000)

        let ended = MeituanApi.parseRideState("HTTP200 {\"code\":0,\"orderId\":null}", now: now)
        XCTAssertTrue(ended.orderId.isEmpty)
    }

    func testRideStateOrderChangeDoesNotReusePreviousBike() {
        var next = RideState()
        next.orderId = "O2"
        next.bikeId = "2222222222"
        var identity = next.resolvedBikeIdentity(
            previousOrder: "O1", previousBikeId: "1111111111", previousBikeNo: "1111111111")
        XCTAssertEqual(identity.bikeId, "2222222222")
        XCTAssertEqual(identity.bikeNo, "2222222222")

        next.bikeId = ""
        identity = next.resolvedBikeIdentity(
            previousOrder: "O1", previousBikeId: "1111111111", previousBikeNo: "1111111111")
        XCTAssertTrue(identity.bikeId.isEmpty)
        XCTAssertTrue(identity.bikeNo.isEmpty)

        // command 尚未返回订单号时，同步响应缺少车辆字段也不能清掉扫码车号。
        identity = next.resolvedBikeIdentity(
            previousOrder: "", previousBikeId: "3333333333", previousBikeNo: "3333333333")
        XCTAssertEqual(identity.bikeId, "3333333333")
        XCTAssertEqual(identity.bikeNo, "3333333333")

        next.orderId = "O1"
        identity = next.resolvedBikeIdentity(
            previousOrder: "O1", previousBikeId: "3333333333", previousBikeNo: "3333333333")
        XCTAssertEqual(identity.bikeId, "3333333333")
        XCTAssertEqual(identity.bikeNo, "3333333333")
    }

    func testRideStartFallsBackToDuration() {
        let now: Int64 = 1_700_000_000_000
        let raw = "HTTP200 {\"code\":0,\"orderId\":\"O2\",\"rideTime\":\"120\"}"
        XCTAssertEqual(MeituanApi.rideStartMillis(raw, now: now), now - 120_000)
        // 明显不合理的值不能当成开始时间
        XCTAssertEqual(MeituanApi.rideStartMillis("HTTP200 {\"startTime\":\"\(now + 3_600_000)\"}", now: now), 0)
    }

    func testBikeSessionIdCaptureMatchesAndroid() {
        XCTAssertEqual(
            MeituanApi.bikeSessionId(from: "HTTP200 {\"data\":{\"bikeSessionId\":\"1a23169a2e4c8-28636f7075116-0-0\"}}"),
            "1a23169a2e4c8-28636f7075116-0-0"
        )
        XCTAssertEqual(
            MeituanApi.bikeSessionId(from: "HTTP200 {\"sessionId\":\"abcdef123456\"}"),
            "abcdef123456"
        )
        // 太短、null、对象值都不算有效会话号。
        XCTAssertEqual(MeituanApi.bikeSessionId(from: "HTTP200 {\"bikeSessionId\":\"null\"}"), "")
        XCTAssertEqual(MeituanApi.bikeSessionId(from: "HTTP200 {\"bikeSessionId\":\"abc\"}"), "")
        XCTAssertEqual(MeituanApi.bikeSessionId(from: "HTTP200 {\"bikeSession\":{}}"), "")
    }


    func testBikeNoFromDistIdFallback() {
        let decoded = DistIdDecoder.decode("81234567890")
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"distId\":\"81234567890\"}"), decoded)
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"bikeNo\":\"ab12\"}"), "")
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"bikeNo\":\"812345\"}"), "812345")
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"bikeNo\":\"123456789012\"}"), "123456789012")
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"bikeNo\":\"1234567890123\"}"), "")
        // 订单状态里的 bikeId/bikeUuid 也可能直接是 8 开头的 11 位 distId，要解码成车牌号。
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"bikeId\":\"81234567890\"}"), decoded)
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"bikeUuid\":\"81234567890\"}"), decoded)
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"bikeNo\":\"81234567890\"}"), decoded)
        // 不能解码的 11 位数字仍按原样展示（与 Android normalizeBike 一致）。
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"bikeId\":\"12345678901\"}"), "12345678901")
    }

    func testBikeNoRegexFallbacksMatchAndroid() {
        // Android bikeFromState 第二级：key 名里带 bike/dist/plate 的数字。
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"plateCodeX\":\"812345\"}"), "812345")
        // 13 位先被 key 级正则捞到但不合法，继续兜底找 81 开头的 10 位车号。
        XCTAssertEqual(
            MeituanApi.bikeNo(from: "HTTP200 {\"lockBikeSn\":\"1234567890123\",\"msg\":\"车号 8123456789\"}"),
            "8123456789")
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"lockSn\":\"8123456789\"}"), "8123456789")
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"note\":\"无车牌\"}"), "")
    }

    func testBikeInventoryPrunesOnlyCompleteSampleBounds() {
        func pin(_ id: String, _ lat: Double, _ lng: Double) -> BikePin {
            var value = BikePin()
            value.distId = id
            value.lat = lat
            value.lng = lng
            return value
        }
        let inventory = [
            "stale": pin("stale", 31.0, 121.0),
            "seen": pin("seen", 31.001, 121.001),
            "outside": pin("outside", 31.01, 121.01)
        ]
        let points = [GeoPoint(lat: 30.999, lng: 120.999),
                      GeoPoint(lat: 31.002, lng: 121.002)]
        let pruned = BikeInventoryLogic.removingStale(
            inventory, observedIds: ["seen"], samplePoints: points)
        XCTAssertEqual(Set(pruned.keys), ["seen", "outside"])
        XCTAssertEqual(BikeInventoryLogic.removingStale(
            inventory, observedIds: [], samplePoints: []), inventory)
    }

    func testBillDueAndCodableCompatibility() throws {
        var bill = Bill()
        bill.orderId = "O1"
        bill.fee = 1
        bill.actualPay = 0.995
        bill.desc = "骑行卡"
        bill.startMs = 1_700_000_000_000
        bill.endMs = 1_700_000_060_000
        XCTAssertEqual(bill.due, 0, accuracy: 0.000_001)
        bill.actualPay = 0.9949
        XCTAssertEqual(bill.due, 0.0051, accuracy: 0.000_001)
        bill.paid = true
        bill.actualPay = 0
        XCTAssertEqual(bill.due, 0)

        let data = try JSONEncoder().encode(bill)
        XCTAssertEqual(try JSONDecoder().decode(Bill.self, from: data), bill)
        let oldData = Data(#"{"orderId":"old","fee":1.5}"#.utf8)
        let old = try JSONDecoder().decode(Bill.self, from: oldData)
        XCTAssertEqual(old.orderId, "old")
        XCTAssertEqual(old.fee, 1.5)
        XCTAssertEqual(old.actualPay, 0)
        XCTAssertFalse(old.paid)
    }

    func testParseBillsPaymentStatesMissingAmountSortAndDedup() throws {
        let raw = #"""
        HTTP200 {"code":0,"data":{"records":[
          {"orderId":"U1","bikeId":"8123456789","startTime":1700000000000,
           "endTime":1700000400000,"originFee":200,"actualFee":150,
           "ridingPayStatus":1,"discountDesc":"骑行卡抵扣0.5元","distance":321},
          {"orderId":"F0","bikeId":8123456788,"startTime":"1700000000000",
           "endTime":"1700000300000","originFee":150,"actualFee":"0",
           "ridingPayStatus":1,"discountDesc":"骑行卡抵扣1.5元"}
        ]},"extra":{"orders":[
          {"orderId":"P2","bikeId":"8123456787","startTime":1700000000000,
           "endTime":1700000200000,"originFee":150,"actualFee":50,"ridingPayStatus":2},
          {"orderId":"M0","bikeId":"8123456786","startTime":1700000000000,
           "endTime":1700000100000,"originFee":150,"actualFee":null,"ridingPayStatus":1},
          {"orderId":"U1","originFee":999,"actualFee":999,"endTime":1700000400000}
        ]}}
        """#
        let bills = MeituanApi.parseBills(raw)
        XCTAssertEqual(bills.map(\.orderId), ["U1", "F0", "P2", "M0"])

        let unpaid = try XCTUnwrap(bills.first { $0.orderId == "U1" })
        XCTAssertEqual(unpaid.bikeNo, "8123456789")
        XCTAssertEqual(unpaid.startMs, 1_700_000_000_000)
        XCTAssertEqual(unpaid.endMs, 1_700_000_400_000)
        XCTAssertEqual(unpaid.durationSeconds, 400, accuracy: 0.000_001)
        XCTAssertEqual(unpaid.distanceMeters, 321)
        XCTAssertEqual(unpaid.fee, 2, accuracy: 0.000_001)
        XCTAssertEqual(unpaid.actualPay, 0)
        XCTAssertEqual(unpaid.due, 2, accuracy: 0.000_001)
        XCTAssertEqual(unpaid.desc, "骑行卡抵扣0.5元")
        XCTAssertFalse(unpaid.paid)
        XCTAssertTrue(unpaid.settling)
        XCTAssertTrue(unpaid.estimated)

        let free = try XCTUnwrap(bills.first { $0.orderId == "F0" })
        XCTAssertTrue(free.paid)
        XCTAssertEqual(free.actualPay, 1.5, accuracy: 0.000_001)
        XCTAssertEqual(free.due, 0)
        XCTAssertFalse(free.settling)
        XCTAssertFalse(free.estimated)

        let settled = try XCTUnwrap(bills.first { $0.orderId == "P2" })
        XCTAssertTrue(settled.paid)
        XCTAssertEqual(settled.due, 0)

        let missing = try XCTUnwrap(bills.first { $0.orderId == "M0" })
        XCTAssertFalse(missing.paid, "actualFee 缺失不能当成明确 0")
        XCTAssertEqual(missing.fee, 1.5, accuracy: 0.000_001)
        XCTAssertEqual(missing.actualPay, 0)
        XCTAssertEqual(missing.due, 1.5, accuracy: 0.000_001)
        XCTAssertTrue(missing.estimated)
    }

    func testParseBillsResponseDistinguishesEmptyListFromUnknownPayload() {
        XCTAssertEqual(MeituanApi.parseBillsIfAvailable(
            #"HTTP200 {"code":0,"data":[]}"#), [])
        XCTAssertEqual(MeituanApi.parseBillsIfAvailable(
            #"{"code":0,"data":{"records":[]}}"#), [])
        XCTAssertNil(MeituanApi.parseBillsIfAvailable(#"{"code":0,"data":null}"#))
        XCTAssertNil(MeituanApi.parseBillsIfAvailable(#"{"code":0,"data":{"status":"ok"}}"#))
        XCTAssertNil(MeituanApi.parseBillsIfAvailable(
            #"{"code":0,"data":{"records":[{"unexpected":true}]}}"#))
        XCTAssertNil(MeituanApi.parseBillsIfAvailable(
            #"{"code":0,"data":{"records":[{"unexpected":true}]},"extra":{"orders":[]}}"#))
        XCTAssertNil(MeituanApi.parseBillsIfAvailable(#"{"code":500,"data":[]}"#))

        let valid = #"{"code":0,"data":[{"orderId":"O1","originFee":150,"actualFee":150}]}"#
        XCTAssertEqual(MeituanApi.parseBillsIfAvailable(valid)?.map(\.orderId), ["O1"])
    }

    func testParseBillsLegacyFieldsWithoutInventingPaidState() {
        let raw = #"{"data":[{"orderid":"L1","bikeNo":"8123456789","totalAmount":"2.50元","actualPay":"0.5","paid":true},{"orderId":"L2","amount":1.5}]}"#
        let bills = MeituanApi.parseBills(raw)
        XCTAssertEqual(bills.count, 2)
        XCTAssertEqual(bills[0].fee, 2.5, accuracy: 0.000_001)
        XCTAssertEqual(bills[0].actualPay, 0.5, accuracy: 0.000_001)
        XCTAssertTrue(bills[0].paid)
        XCTAssertFalse(bills[1].paid)
        XCTAssertEqual(bills[1].actualPay, 0)
    }

    func testParseSettlementDiscountAndMissingShouldPay() throws {
        let raw = #"HTTP200 {"data":{"marketDescModel":{"shouldPay":"2.0元","actualPay":"0","marketDesc":"骑行卡抵扣1.5元","payLink":"https:\/\/pay.meituan.com\/cashier?id=O1"}}}"#
        let bill = try XCTUnwrap(MeituanApi.parseSettlement(
            raw, orderId: "O1", bikeNo: "8123456789",
            startMs: 1_700_000_000_000, endMs: 1_700_000_090_000
        ))
        XCTAssertEqual(bill.orderId, "O1")
        XCTAssertEqual(bill.fee, 2, accuracy: 0.000_001)
        XCTAssertEqual(bill.actualPay, 1.5, accuracy: 0.000_001)
        XCTAssertEqual(bill.due, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(bill.desc, "骑行卡抵扣1.5元")
        XCTAssertFalse(bill.paid)
        XCTAssertFalse(bill.estimated)
        XCTAssertEqual(bill.durationSeconds, 90)
        XCTAssertEqual(bill.payUrl, "https://pay.meituan.com/cashier?id=O1")

        let full = try XCTUnwrap(MeituanApi.parseSettlement(
            #"{"shouldPay":1.5,"realPay":0,"discountDesc":"骑行卡抵扣1.5元"}"#,
            orderId: "F1", bikeNo: "B1", startMs: 0, endMs: 0
        ))
        XCTAssertTrue(full.paid)
        XCTAssertEqual(full.due, 0)
        XCTAssertEqual(full.actualPay, 1.5, accuracy: 0.000_001)
        XCTAssertNil(MeituanApi.parseSettlement(
            #"{"actualPay":0,"marketDesc":"骑行卡抵扣1.5元"}"#,
            orderId: "missing", bikeNo: "B1", startMs: 0, endMs: 0
        ))
        XCTAssertTrue(MeituanApi.parseSettlement(
            #"{"shouldPay":0}"#, orderId: "zero", bikeNo: "B1", startMs: 0, endMs: 0
        )?.paid == true)
    }

    func testPickPayURLPrioritySchemesAndEscapedSlashes() {
        let raw = #"{"orderUrl":"https:\/\/www.meituan.com\/order","cashier":"https:\/\/pay.meituan.com\/cashier?id=1","app":"imeituan://www.meituan.com/bike/order_page"}"#
        XCTAssertEqual(MeituanApi.pickPayURL(raw), "https://pay.meituan.com/cashier?id=1")
        XCTAssertEqual(
            MeituanApi.pickPayURL(#"{"scheme":"imeituan:\/\/www.meituan.com\/bike\/order_page"}"#),
            "imeituan://www.meituan.com/bike/order_page"
        )
        XCTAssertEqual(MeituanApi.pickPayURL(#"{"url":"weixin://wxpay"}"#), "weixin://wxpay")
        XCTAssertEqual(MeituanApi.pickPayURL(#"{"url":"https://www.meituan.com/order"}"#), "")
        XCTAssertEqual(MeituanApi.pickPayURL(nil), "")
    }

    func testApplySettlePageAuthoritativeAmountAndPayURL() {
        var original = Bill()
        original.orderId = "O1"
        original.fee = 2
        original.actualPay = 0
        original.paid = false
        original.settling = true
        original.estimated = true
        var other = Bill()
        other.orderId = "O2"
        other.fee = 9

        let raw = #"HTTP200 {"orderDetail":{"unpaidFee":50,"deductionFee":150},"payLink":"https:\/\/pay.meituan.com\/settle?id=O1"}"#
        let updated = MeituanApi.applySettlePage(raw, orderId: "O1", to: [original, other])
        XCTAssertEqual(updated[0].fee, 2, accuracy: 0.000_001)
        XCTAssertEqual(updated[0].actualPay, 1.5, accuracy: 0.000_001)
        XCTAssertEqual(updated[0].due, 0.5, accuracy: 0.000_001)
        XCTAssertFalse(updated[0].paid)
        XCTAssertTrue(updated[0].settling)
        XCTAssertFalse(updated[0].estimated)
        XCTAssertEqual(updated[0].payUrl, "https://pay.meituan.com/settle?id=O1")
        XCTAssertEqual(updated[1], other)

        let paid = MeituanApi.applySettlePage(
            #"{"unpaidFee":0,"deductionFee":200}"#, orderId: "O1", to: updated
        )
        XCTAssertTrue(paid[0].paid)
        XCTAssertEqual(paid[0].due, 0)
        XCTAssertEqual(paid[0].actualPay, 2, accuracy: 0.000_001)
        XCTAssertFalse(paid[0].settling)

        // 与 Android 一致：unpaidFee 缺失时整段不改，非 http 收银台也不存为支付地址
        let missing = MeituanApi.applySettlePage(
            #"{"deductionFee":200,"payLink":"alipays://platformapi/startapp"}"#, orderId: "O1", to: [original]
        )
        XCTAssertEqual(missing[0], original)
    }

    func testLockResponseAcceptanceAndPhysicalConfirmation() {
        XCTAssertFalse(MeituanApi.isLockCheckAccepted(nil))
        XCTAssertFalse(MeituanApi.isLockCheckAccepted("ERR timeout"))
        XCTAssertFalse(MeituanApi.isLockCheckAccepted("HTTP200 {}"))
        for code in ["500400", "250", "103008"] {
            XCTAssertFalse(MeituanApi.isLockCheckAccepted("HTTP200 {\"code\":\(code)}"))
        }
        for code in ["0", "102200", "500200", "692"] {
            XCTAssertTrue(MeituanApi.isLockCheckAccepted("HTTP200 {\"code\":\(code)}"))
        }
        XCTAssertTrue(MeituanApi.isLockCommandAccepted("HTTP200 {\"code\":0}"))
        XCTAssertTrue(MeituanApi.isLockCommandAccepted("HTTP200 {\"code\":\"102200\"}"))
        XCTAssertFalse(MeituanApi.isLockCommandAccepted("HTTP200 {\"code\":500200}"))
        XCTAssertFalse(MeituanApi.isLockCommandAccepted("HTTP200 {}"))

        XCTAssertTrue(MeituanApi.isPhysicalLockConfirmed(#"{"physicalLockTime":1700000000000}"#))
        XCTAssertTrue(MeituanApi.isPhysicalLockConfirmed(#"{"data":{"physicalLockTime":"2026-01-01 10:00:00"}}"#))
        for raw in [
            #"{"physicalLockTime":0}"#, #"{"physicalLockTime":"0"}"#,
            #"{"physicalLockTime":-1}"#, #"{"physicalLockTime":"-1"}"#,
            #"{"physicalLockTime":null}"#, #"{"physicalLockTime":""}"#,
            #"{"physicalLockTime":false}"#, #"{"physicalLockTime":true}"#,
            #"{"physicalLockTime":"false"}"#, #"{"physicalLockTime":"true"}"#,
            #"{"physicalLockTime":"nan"}"#, #"{"physicalLockTime":"1e999"}"#,
            #"{"code":0,"orderId":null}"#
        ] {
            XCTAssertFalse(MeituanApi.isPhysicalLockConfirmed(raw))
        }
    }

    func testGeoGeometryParkingNoParkAndNearestCenter() {
        func fence(_ type: Int, lat: Double, lng: Double) -> Fence {
            var fence = Fence()
            fence.type = type
            fence.points = [
                GeoPoint(lat: lat, lng: lng),
                GeoPoint(lat: lat, lng: lng + 0.01),
                GeoPoint(lat: lat + 0.01, lng: lng + 0.01),
                GeoPoint(lat: lat + 0.01, lng: lng)
            ]
            return fence
        }
        let parking = fence(102, lat: 0, lng: 0)
        let noPark = fence(103, lat: 0.02, lng: 0)
        let otherType = fence(101, lat: 0.04, lng: 0)
        let fences = [parking, noPark, otherType]
        let inside = GeoPoint(lat: 0.005, lng: 0.005)
        XCTAssertTrue(GeoGeometry.contains(inside, in: parking))
        XCTAssertTrue(GeoGeometry.contains(GeoPoint(lat: 0, lng: 0.005), in: parking))
        XCTAssertTrue(GeoGeometry.isInParking(inside, fences: fences))
        XCTAssertFalse(GeoGeometry.isInNoPark(inside, fences: fences))
        XCTAssertTrue(GeoGeometry.isInNoPark(GeoPoint(lat: 0.025, lng: 0.005), fences: fences))
        XCTAssertFalse(GeoGeometry.isInNoPark(GeoPoint(lat: 0.045, lng: 0.005), fences: fences))
        XCTAssertFalse(GeoGeometry.isInNoPark(GeoPoint(lat: 0.019999, lng: 0.005), fences: fences))
        // P 点判定带 15 米外扩（与 Android pointInAnyFence / 地图绘制一致）。
        let justOutside = GeoPoint(lat: -0.000001, lng: 0.005)
        XCTAssertTrue(GeoGeometry.isInParking(justOutside, fences: fences))
        XCTAssertFalse(GeoGeometry.isInParking(justOutside, fences: fences, padding: 0))
        // 约 11 米外仍算合规，约 22 米外不算。
        XCTAssertTrue(GeoGeometry.isInParking(GeoPoint(lat: -0.0001, lng: 0.005), fences: fences))
        XCTAssertFalse(GeoGeometry.isInParking(GeoPoint(lat: -0.0002, lng: 0.005), fences: fences))
        // 外扩只作用于 102，101/103 不会被当成 P 点。
        XCTAssertFalse(GeoGeometry.isInParking(GeoPoint(lat: 0.0399, lng: 0.005), fences: fences))
        XCTAssertFalse(GeoGeometry.isInParking(GeoPoint(lat: 0.0301, lng: 0.005), fences: fences))

        let farParking = fence(102, lat: 0.1, lng: 0)
        let center = GeoGeometry.nearestParkingCenter(inside, fences: [farParking, noPark, parking])
        XCTAssertEqual(center?.lat, 0.005)
        XCTAssertEqual(center?.lng, 0.005)
        XCTAssertEqual(
            GeoGeometry.nearestParkingDistance(inside, fences: [farParking, noPark, parking]),
            0, accuracy: 0.000_001
        )
        XCTAssertEqual(GeoGeometry.nearestParkingDistance(inside, fences: [noPark]), -1)
        XCTAssertNil(GeoGeometry.nearestParkingCenter(inside, fences: [noPark]))
        XCTAssertEqual(
            GeoGeometry.distanceMeters(GeoPoint(lat: 0, lng: 0), GeoPoint(lat: 1, lng: 0)),
            111_195, accuracy: 100
        )
    }

    func testMergeFencesFreshPriorityDedupAndNearestLimit() {
        func makeFence(_ id: String, _ type: Int, _ lat: Double, _ lng: Double) -> Fence {
            var fence = Fence()
            fence.id = id
            fence.type = type
            fence.points = [
                GeoPoint(lat: lat - 0.0005, lng: lng - 0.0005),
                GeoPoint(lat: lat - 0.0005, lng: lng + 0.0005),
                GeoPoint(lat: lat + 0.0005, lng: lng + 0.0005),
                GeoPoint(lat: lat + 0.0005, lng: lng - 0.0005)
            ]
            return fence
        }

        let freshShared = makeFence("shared", 102, 0, 0)
        let staleShared = makeFence("shared", 102, 0.1, 0.1)
        let legacy = makeFence("legacy", 102, 0.02, 0.02)
        let freshAnonymous = makeFence("", 102, 0.04, 0.04)
        var staleAnonymous = makeFence("", 102, 0.04, 0.04)
        staleAnonymous.sizeH = 999
        let otherType = makeFence("", 103, 0.04, 0.04)

        let merged = GeoGeometry.mergeFences(
            old: [staleShared, legacy, staleAnonymous],
            fresh: [freshShared, freshAnonymous, otherType],
            center: GeoPoint(lat: 0, lng: 0)
        )
        XCTAssertEqual(merged.count, 4)
        XCTAssertEqual(merged.filter { $0.id == "shared" }, [freshShared])
        XCTAssertTrue(merged.contains(legacy))
        XCTAssertEqual(merged.filter { $0.id.isEmpty && $0.type == 102 }, [freshAnonymous])
        XCTAssertTrue(merged.contains(otherType))

        let limited = GeoGeometry.mergeFences(
            old: [makeFence("near", 102, 0.01, 0), makeFence("next", 102, 0.02, 0)],
            fresh: [makeFence("far", 102, 0.2, 0), makeFence("middle", 102, 0.05, 0)],
            center: GeoPoint(lat: 0, lng: 0), limit: 2
        )
        XCTAssertEqual(limited.count, 2)
        XCTAssertEqual(Set(limited.map(\.id)), Set(["near", "next"]))
    }

    func testParkingProbePointsOriginLastSuccessfulSafetyAndMax() {
        func rectangle(_ type: Int, _ lat: Double, _ lng: Double, _ size: Double) -> Fence {
            var fence = Fence()
            fence.type = type
            fence.points = [
                GeoPoint(lat: lat, lng: lng),
                GeoPoint(lat: lat, lng: lng + size),
                GeoPoint(lat: lat + size, lng: lng + size),
                GeoPoint(lat: lat + size, lng: lng)
            ]
            return fence
        }

        let parking = rectangle(102, 0, 0, 0.01)
        let otherParking = rectangle(102, 0.03, 0.03, 0.01)
        let noPark = rectangle(103, 0.004, 0.004, 0.002)
        let origin = GeoPoint(lat: 0.005, lng: 0.005)
        let lastSuccessful = GeoPoint(lat: 0.02, lng: 0.02)
        let fences = [parking, otherParking, noPark]

        let probes = GeoGeometry.parkingProbePoints(
            from: origin, fences: fences, lastSuccessful: lastSuccessful, max: 3
        )
        // 与 Android 一致：上次成功点在最前，红点原坐标兜底在最后
        XCTAssertEqual(probes.first, lastSuccessful)
        XCTAssertEqual(probes.last, origin)
        XCTAssertEqual(probes.filter { $0 == lastSuccessful }.count, 1)

        let representatives = probes.filter { $0 != lastSuccessful && $0 != origin }
        XCTAssertFalse(representatives.isEmpty)
        XCTAssertLessThanOrEqual(representatives.count, 3)
        for representative in representatives {
            XCTAssertTrue([parking, otherParking].contains {
                GeoGeometry.contains(representative, in: $0)
            })
            XCTAssertFalse(GeoGeometry.contains(representative, in: noPark))
        }

        let deduplicated = GeoGeometry.parkingProbePoints(
            from: origin, fences: fences, lastSuccessful: origin, max: 3
        )
        XCTAssertEqual(deduplicated.filter { $0 == origin }.count, 1)
        XCTAssertLessThanOrEqual(deduplicated.count, 4)
    }

    func testNon200ResponsesNeverConfirmRideLockOrSettlement() {
        var bill = Bill()
        bill.orderId = "O1"
        bill.fee = 2
        bill.actualPay = 0.5

        XCTAssertFalse(MeituanApi.isRideStateSuccess(#"HTTP500 {"code":0,"orderId":null}"#))
        XCTAssertNil(MeituanApi.parseBillsIfAvailable(#"HTTP500 {"code":0,"data":[]}"#))
        XCTAssertFalse(MeituanApi.isLockCheckAccepted(#"HTTP500 {"code":0}"#))
        XCTAssertFalse(MeituanApi.isLockCommandAccepted(#"HTTP500 {"code":0}"#))
        XCTAssertFalse(MeituanApi.isPhysicalLockConfirmed(
            #"HTTP500 {"code":0,"physicalLockTime":1700000000000}"#
        ))
        XCTAssertNil(MeituanApi.parseSettlement(
            #"HTTP500 {"code":0,"shouldPay":2}"#, orderId: "O1", bikeNo: "B1", startMs: 0, endMs: 1
        ))
        // 与 Android applySettleAmount 一致：拦截页金额覆盖不校验 HTTP 状态码与业务码，
        // 只要原文里抓到合法 unpaidFee 就按权威金额覆盖（待付 0 + 抵扣 2 元 → 已付清）。
        let settled = MeituanApi.applySettlePage(
            #"HTTP500 {"code":0,"unpaidFee":0,"deductionFee":200}"#, orderId: "O1", to: [bill]
        )
        XCTAssertEqual(settled.first?.fee, 2)
        XCTAssertEqual(settled.first?.actualPay, 2)
        XCTAssertTrue(settled.first?.paid ?? false)
        // 与 Android 一致：失效判定不看状态码，只要响应体带 code:250 就判 EXPIRED
        XCTAssertTrue(MeituanApi.isTokenExpiredResponse(#"HTTP500 {"code":250}"#))
        XCTAssertTrue(MeituanApi.isTokenExpiredResponse(#"HTTP200 {"code":250}"#))
        XCTAssertTrue(MeituanApi.isTokenExpiredResponse("HTTP401 {}"))
    }

    func testSettlementAndSettlePageRejectMismatchedOrder() {
        var original = Bill()
        original.orderId = "O1"
        original.fee = 2
        original.actualPay = 0.5
        XCTAssertNil(MeituanApi.parseSettlement(
            #"HTTP200 {"code":0,"orderId":"OTHER","shouldPay":2}"#,
            orderId: "O1", bikeNo: "B1", startMs: 0, endMs: 1
        ))
        // 与 Android applySettleAmount 一致：拦截页回包里的 orderId 不参与校验，
        // 金额按当前未支付订单覆盖（这里 O1 应被 OTHER 回包里的金额覆盖）。
        let settled = MeituanApi.applySettlePage(
            #"HTTP200 {"code":0,"orderId":"OTHER","unpaidFee":0,"deductionFee":200}"#,
            orderId: "O1", to: [original]
        )
        XCTAssertEqual(settled.first?.fee, 2)
        XCTAssertEqual(settled.first?.actualPay, 2)
        XCTAssertTrue(settled.first?.paid ?? false)
        XCTAssertNotNil(MeituanApi.parseSettlement(
            #"HTTP200 {"code":0,"orderId":"O1","shouldPay":2}"#,
            orderId: "O1", bikeNo: "B1", startMs: 0, endMs: 1
        ))
    }

    func testEmptyBillListDoesNotMaskUnrecognizedNonEmptyList() {
        XCTAssertNil(MeituanApi.parseBillsIfAvailable(
            #"{"code":0,"data":{"records":[{"unexpected":true}],"orders":[]}}"#
        ))
        XCTAssertNil(MeituanApi.parseBillsIfAvailable(
            #"{"code":0,"records":[{"unexpected":true}],"orders":[]}"#
        ))
        XCTAssertEqual(MeituanApi.parseBillsIfAvailable(
            #"{"code":0,"data":{"records":[],"orders":[]}}"#
        ), [])
    }

    func testSettlePageMissingDeductionFallsBackToUnpaidOnly() {
        var original = Bill()
        original.orderId = "O1"
        original.fee = 2
        original.actualPay = 0.5
        original.settling = true
        original.estimated = true

        // 与 Android Bills.setAmount 一致：deductionFee 缺失按 0，应付只按待付算
        let unpaid = MeituanApi.applySettlePage(
            #"HTTP200 {"code":0,"unpaidFee":50}"#, orderId: "O1", to: [original]
        )[0]
        XCTAssertEqual(unpaid.fee, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(unpaid.actualPay, 0, accuracy: 0.000_001)
        XCTAssertEqual(unpaid.due, 0.5, accuracy: 0.000_001)
        XCTAssertFalse(unpaid.paid)
        XCTAssertTrue(unpaid.settling)
        XCTAssertFalse(unpaid.estimated)

        let paid = MeituanApi.applySettlePage(
            #"HTTP200 {"code":0,"unpaidFee":0}"#, orderId: "O1", to: [original]
        )[0]
        XCTAssertEqual(paid.fee, 0, accuracy: 0.000_001)
        XCTAssertEqual(paid.actualPay, 0, accuracy: 0.000_001)
        XCTAssertTrue(paid.paid)
        XCTAssertEqual(paid.due, 0)
    }

    func testRideDurationUsesStrictSecondsAndExplicitMinutes() {
        let now: Int64 = 1_700_000_000_000
        XCTAssertEqual(MeituanApi.rideStartMillis(
            #"HTTP200 {"code":0,"orderId":"O1","rideMinutes":30}"#, now: now
        ), now - 1_800_000)
        XCTAssertEqual(MeituanApi.rideStartMillis(
            #"HTTP200 {"code":0,"orderId":"O1","rideTime":-1}"#, now: now
        ), 0)
        XCTAssertEqual(MeituanApi.rideStartMillis(
            #"HTTP200 {"code":0,"orderId":"O1","rideTime":12.5}"#, now: now
        ), 0)
    }

    func testStartTimeWindowMatchesAndroid() {
        let now: Int64 = 1_700_000_000_000
        // 与 Android plausibleStart 一致：6 小时内的开始时间保留
        let fiveHoursAgo = now - 5 * 3_600_000
        XCTAssertEqual(MeituanApi.rideStartMillis(
            "HTTP200 {\"code\":0,\"orderId\":\"O1\",\"startTime\":\"\(fiveHoursAgo)\"}", now: now
        ), fiveHoursAgo)
        // 超过 6 小时不再当作本次骑行开始时间
        let eightHoursAgo = now - 8 * 3_600_000
        XCTAssertEqual(MeituanApi.rideStartMillis(
            "HTTP200 {\"code\":0,\"orderId\":\"O1\",\"startTime\":\"\(eightHoursAgo)\"}", now: now
        ), 0)
        // 明显不是本次骑行开始时间（超过 24 小时）仍要丢弃。
        let twoDaysAgo = now - 48 * 3_600_000
        XCTAssertEqual(MeituanApi.rideStartMillis(
            "HTTP200 {\"code\":0,\"orderId\":\"O1\",\"startTime\":\"\(twoDaysAgo)\"}", now: now
        ), 0)
    }


    func testRideStartFallsBackToAndroidRegexKeys() {
        let now: Int64 = 1_700_000_000_000
        // 固定 key 列表没命中时，key 名里带 start/begin/rent/create + time/date 的字段也要能解析
        let millisAgo = now - 7 * 60_000
        XCTAssertEqual(MeituanApi.rideStartMillis(
            "HTTP200 {\"code\":0,\"orderId\":\"O1\",\"rideBeginTimestamp\":\"\(millisAgo)\"}", now: now
        ), millisAgo)
        XCTAssertEqual(MeituanApi.rideStartMillis(
            "HTTP200 {\"code\":0,\"orderId\":\"O1\",\"orderRentBeginTime\":\"\(millisAgo)\"}", now: now
        ), millisAgo)
        XCTAssertEqual(MeituanApi.rideStartMillis(
            "HTTP200 {\"code\":0,\"orderId\":\"O1\",\"rentBeginTime\":\"2023-11-15 03:00:00\"}", now: now
        ), 1_699_988_400_000)
        // 超出 6 小时窗口的候选值要跳过，继续找下一个
        let tooOld = now - 8 * 3_600_000
        XCTAssertEqual(MeituanApi.rideStartMillis(
            "HTTP200 {\"code\":0,\"orderId\":\"O1\",\"createTime\":\"\(tooOld)\",\"rentBeginTime\":\"\(millisAgo)\"}",
            now: now
        ), millisAgo)
    }

    func testBillListAcceptsH5SuccessCode200() {
        let raw = #"HTTP200 {"code":200,"data":[{"orderId":"O1","originFee":300,"actualFee":300,"ridingPayStatus":"1"}]}"#
        XCTAssertTrue(MeituanApi.isBillListSuccess(raw))
        XCTAssertFalse(MeituanApi.isRideStateSuccess(raw))
        XCTAssertEqual(MeituanApi.parseBillsIfAvailable(raw)?.count, 1)

        // 登录失效（250）即使带 data 也不能当成账单，避免把错误响应写进本地。
        let expired = #"HTTP200 {"code":250,"data":[{"orderId":"O1","originFee":300}]}"#
        XCTAssertFalse(MeituanApi.isBillListSuccess(expired))
        XCTAssertNil(MeituanApi.parseBillsIfAvailable(expired))
    }

    func testNumericCompactBillTimestampMatchesStringTimestamp() {
        let numeric = MeituanApi.parseBills(
            #"{"code":0,"data":[{"orderId":"O1","startTime":20261122030405,"endTime":1700000060000}]}"#
        )[0]
        let string = MeituanApi.parseBills(
            #"{"code":0,"data":[{"orderId":"O1","startTime":"20261122030405","endTime":1700000060000}]}"#
        )[0]
        XCTAssertGreaterThan(numeric.startMs, 0)
        XCTAssertEqual(numeric.startMs, string.startMs)
        XCTAssertEqual(numeric.durationSeconds, string.durationSeconds)
    }

    func testUnpaidSettlementIsReadyToPay() {
        let unpaid = MeituanApi.parseSettlement(
            #"HTTP200 {"code":0,"shouldPay":2}"#, orderId: "O1", bikeNo: "B1", startMs: 0, endMs: 1
        )
        XCTAssertNotNil(unpaid)
        XCTAssertFalse(unpaid!.paid)
        XCTAssertTrue(unpaid!.settling)
        XCTAssertFalse(unpaid!.estimated)

        let paid = MeituanApi.parseSettlement(
            #"HTTP200 {"code":0,"shouldPay":2,"actualPay":2}"#, orderId: "O1", bikeNo: "B1", startMs: 0, endMs: 1
        )
        XCTAssertTrue(paid!.paid)
        XCTAssertFalse(paid!.settling)
    }

    func testBikeAndMacNormalizationRejectsUnicodeDigitsAndJunk() {
        XCTAssertTrue("8123456789".isASCIIDigits)
        XCTAssertFalse("８１２３４５６７８９".isASCIIDigits)
        XCTAssertFalse("".isASCIIDigits)
        XCTAssertFalse("8123a".isASCIIDigits)
        XCTAssertEqual(BleMapStore.normBike("8123456789"), "8123456789")
        XCTAssertEqual(BleMapStore.normBike("８１２３４５６７８９"), "")
        XCTAssertEqual(BleMapStore.normMac("aa-bb-cc-dd-ee-ff"), "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(BleMapStore.normMac("AA:BB:CC:DD:EE:FZ"), "")
        XCTAssertEqual(BleMapStore.normMac("ＡA:BB:CC:DD:EE:FF"), "")
    }

    func testGCJToWGSIterativeRoundTrip() {
        let original = GeoPoint(lat: 38.9140, lng: 121.6147)
        let gcj = CoordConvert.wgs2gcj(lat: original.lat, lng: original.lng)
        let restored = CoordConvert.gcj2wgs(lat: gcj.lat, lng: gcj.lng)
        XCTAssertEqual(restored.lat, original.lat, accuracy: 1e-8)
        XCTAssertEqual(restored.lng, original.lng, accuracy: 1e-8)
        let outside = CoordConvert.gcj2wgs(lat: 48.8566, lng: 2.3522)
        XCTAssertEqual(outside, GeoPoint(lat: 48.8566, lng: 2.3522))
    }
}
