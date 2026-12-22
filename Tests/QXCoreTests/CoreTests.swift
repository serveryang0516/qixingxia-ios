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
        XCTAssertEqual(unpaid.actualPay, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(unpaid.due, 1.5, accuracy: 0.000_001)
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

        let missing = MeituanApi.applySettlePage(
            #"{"deductionFee":200,"payLink":"alipays://platformapi/startapp"}"#, orderId: "O1", to: [original]
        )
        XCTAssertEqual(missing[0].fee, original.fee)
        XCTAssertEqual(missing[0].actualPay, original.actualPay)
        XCTAssertTrue(missing[0].estimated)
        XCTAssertEqual(missing[0].payUrl, "alipays://platformapi/startapp")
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
            #"{"physicalLockTime":null}"#, #"{"physicalLockTime":""}"#,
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
        XCTAssertFalse(GeoGeometry.isInParking(GeoPoint(lat: -0.000001, lng: 0.005), fences: fences))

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
