import XCTest
@testable import QXCore

final class CoreTests: XCTestCase {

    func testMD5KnownVector() {
        XCTAssertEqual(MD5.hex("abc"), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(MD5.hex(""), "d41d8cd98f00b204e9800998ecf8427e")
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
    }

    func testDistIdTail() {
        XCTAssertEqual(DistIdDecoder.tail4("8123456789"), "6789")
        XCTAssertEqual(DistIdDecoder.tail4("12"), "")
        XCTAssertEqual(DistIdDecoder.decode("123"), "")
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

    func testParseFences() {
        let raw = "[{\"fenceId\":\"f1\",\"fenceType\":2,"
            + "\"geoJson\":\"121.61,38.91;121.62,38.91;121.62,38.92;121.61,38.92\"}]"
        let fences = MeituanApi.parseFences(raw)
        XCTAssertEqual(fences.count, 1)
        XCTAssertEqual(fences[0].type, 2)
        XCTAssertEqual(fences[0].points.count, 4)
        XCTAssertGreaterThan(fences[0].sizeH, 0)
    }

    func testTokenParsing() {
        XCTAssertEqual(MeituanApi.isTokenAccepted("HTTP200 {\"code\":607}"), true)
        XCTAssertEqual(MeituanApi.isTokenAccepted("HTTP200 {\"code\":250}"), false)
        XCTAssertEqual(MeituanApi.isTokenAccepted("HTTP401 {}"), false)
        XCTAssertEqual(MeituanApi.candidates(cookie: "token=abcdefghijklmnopqrstuvwxyz;isid=1234567890123456789012").count, 2)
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

    func testRideStateRequiresBusinessSuccess() {
        let now: Int64 = 1_700_000_000_000
        XCTAssertFalse(MeituanApi.isRideStateSuccess("ERR timeout"))
        XCTAssertFalse(MeituanApi.isRideStateSuccess("HTTP200 {\"code\":250}"))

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

    func testRideStartFallsBackToDuration() {
        let now: Int64 = 1_700_000_000_000
        let raw = "HTTP200 {\"code\":0,\"orderId\":\"O2\",\"rideTime\":\"120\"}"
        XCTAssertEqual(MeituanApi.rideStartMillis(raw, now: now), now - 120_000)
        // 明显不合理的值不能当成开始时间
        XCTAssertEqual(MeituanApi.rideStartMillis("HTTP200 {\"startTime\":\"\(now + 3_600_000)\"}", now: now), 0)
    }

    func testBikeNoFromDistIdFallback() {
        let decoded = DistIdDecoder.decode("81234567890")
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"distId\":\"81234567890\"}"), decoded)
        XCTAssertEqual(MeituanApi.bikeNo(from: "HTTP200 {\"bikeNo\":\"ab12\"}"), "")
    }
}
