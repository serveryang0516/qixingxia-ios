import SwiftUI
import UIKit

enum AppSheet: String, Identifiable {
    case login, ble, bikeList, bills, settings, about, qr, scan
    var id: String { rawValue }
}

struct MainView: View {

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: AccountSession
    @State private var sheet: AppSheet?
    @State private var pickedBike: BikePin?
    @State private var confirmReturnOutsideParking = false

    private let yellow = Color(red: 1.0, green: 0.78, blue: 0.0)

    var body: some View {
        ZStack(alignment: .bottom) {
            BikeMapView(
                userPoint: model.location.gcj,
                bikes: model.bikes,
                fences: model.fences,
                bleBikes: model.bikes.filter {
                    model.bleMap.supports(bikeNo: $0.bikeNo, mac: $0.mac)
                }.map(\.bikeNo),
                selectedDistId: model.selectedBike?.distId,
                dropPoint: model.dropPoint,
                dropLocked: model.dropLocked,
                satellite: model.satellite,
                focusPoint: model.focusPoint,
                focusVersion: model.focusVersion,
                onSelectBike: { bike in
                    model.selectBike(bike)
                    pickedBike = bike
                },
                onDropMoved: { model.updateDropPoint($0) },
                onMapCenter: { model.mapCenter = $0 }
            )
            .ignoresSafeArea()

            mapControls
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .padding(.trailing, 10)
                .padding(.top, 128)
                .padding(.bottom, 250)

            VStack {
                topBar
                if model.compassEnabled, model.findTarget != nil { compassCard }
                Spacer()
            }
            bottomBar
        }
        .task { model.bootstrap() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            model.resume()
        }
        .sheet(item: $sheet) { item in sheetContent(item) }
        .sheet(item: $pickedBike) { bike in BikeActionSheet(bike: bike) }
        .alert("还车点不在 P 点内", isPresented: $confirmReturnOutsideParking) {
            Button("取消", role: .cancel) {}
            Button("仍然还车", role: .destructive) {
                Task { await model.returnBike() }
            }
        } message: {
            Text("不在停车点内还车可能被收调度费或被服务端拒绝。建议先解锁红点，拖进 P 点后再锁定。")
        }
        .alert("骑行结算", isPresented: Binding(
            get: { model.lastSettlement != nil },
            set: { if !$0 { model.lastSettlement = nil } }
        )) {
            if let bill = model.lastSettlement, bill.due > 0.005 {
                Button("去支付") {
                    model.openPayment(for: bill)
                    model.lastSettlement = nil
                }
            }
            Button("知道了", role: .cancel) { model.lastSettlement = nil }
        } message: {
            if let bill = model.lastSettlement {
                Text(settlementText(bill))
            }
        }
    }

    // MARK: - 顶栏与找车罗盘

    private var topBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.username.isEmpty ? "未登录骑行侠账号" : account.username)
                        .font(.subheadline.weight(.semibold))
                    Text(meituanStatus)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button { sheet = .login } label: {
                    Label("登录", systemImage: "person.crop.circle")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(yellow)
                .foregroundColor(.black)
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12)

            if !model.statusText.isEmpty || model.busy {
                HStack(spacing: 7) {
                    if model.busy { ProgressView().scaleEffect(0.75) }
                    Text(model.statusText)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.horizontal, 12)
            }
        }
    }

    private var meituanStatus: String {
        if model.meituanToken.isEmpty { return "美团账号未登录 · 无法开锁" }
        return "美团已登录 · 附近 \(model.bikes.count) 辆"
    }

    private var compassCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "location.north.fill")
                .font(.system(size: 30, weight: .bold))
                .foregroundColor(.blue)
                .rotationEffect(.degrees(model.findTargetAngle ?? 0))
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text("找车 \(model.findTarget?.bikeNo ?? "")")
                    .font(.subheadline.weight(.semibold))
                Text(model.findTargetDistance.map { String(format: "距离 %.0f 米", $0) } ?? "等待本机定位")
                    .font(.caption)
                if model.location.heading == nil {
                    Text("正在等待罗盘数据，请转动手机校准")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Button("关闭") { model.clearFindTarget() }
                .font(.caption)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 12)
    }

    // MARK: - 地图工具

    private var mapControls: some View {
        VStack(spacing: 9) {
            mapButton("list.bullet", "车辆") { sheet = .bikeList }
            mapButton("location.fill", "定位") { model.focusOnUser() }
            mapButton(model.satellite ? "map.fill" : "map", "图层") {
                model.satellite.toggle()
                Settings.set("map_satellite", model.satellite)
            }
            mapButton("safari", "罗盘", active: model.compassEnabled) { model.toggleCompass() }
            mapButton("arrow.clockwise", "刷新") {
                Task { await model.refreshMapAtCenter() }
            }
        }
    }

    private func mapButton(_ icon: String, _ title: String,
                           active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 17, weight: .semibold))
                Text(title).font(.system(size: 9))
            }
            .foregroundColor(active ? .black : .primary)
            .frame(width: 46, height: 46)
            .background(active ? yellow : Color.clear)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 底部三态操作卡片

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if model.hasActiveOrder {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(formattedRidingTime)
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                        Text(model.tempLocked ? "临时锁车中 · 计时继续" : "骑行中")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(String(format: "预计 %.2f 元", model.estimatedFee))
                            .font(.subheadline.weight(.semibold))
                        Text(model.currentBikeNo.isEmpty ? "" : "车牌 \(model.currentBikeNo)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 6)
            }

            HStack(spacing: 7) {
                TextField("输入 10 位车牌号", text: $model.inputBikeNo)
                    .keyboardType(.numberPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: model.inputBikeNo) { value in
                        let digits = String(value.filter { $0.isNumber }.prefix(10))
                        if digits != value { model.inputBikeNo = digits }
                        if digits.count == 10 { Settings.set("pinned_bike", digits) }
                    }
                    .disabled(model.payBlocked)
                Button("查找") {
                    Task { await model.locateBike(number: model.inputBikeNo) }
                }
                .disabled(model.busy)
                Button("响铃") {
                    Task { await model.ring() }
                }
                .disabled(model.busy)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6)

            HStack(spacing: 4) {
                actionButton("扫码", "qrcode.viewfinder") { sheet = .scan }
                    .disabled(model.payBlocked)
                actionButton("蓝牙", "antenna.radiowaves.left.and.right") { sheet = .ble }
                    .disabled(model.payBlocked)
                actionButton("列表", "list.bullet") { sheet = .bikeList }
                actionButton("账单", "list.bullet.rectangle") { sheet = .bills }
                actionButton("设置", "gearshape") { sheet = .settings }
                actionButton("关于", "info.circle") { sheet = .about }
            }

            if model.payBlocked {
                mainButton("支付上笔订单后，继续骑行", primary: true) {
                    model.openPayment()
                }
            } else if model.hasActiveOrder {
                if model.tempLocked {
                    HStack(spacing: 9) {
                        mainButton("开锁继续骑行", primary: true) {
                            Task { await model.tempUnlock() }
                        }
                        mainButton("还车", primary: false) { requestReturn() }
                    }
                } else {
                    HStack(spacing: 9) {
                        mainButton("临时锁车", primary: false) {
                            Task { await model.tempLock() }
                        }
                        mainButton("还车", primary: true) { requestReturn() }
                    }
                }
            } else {
                mainButton("开锁", primary: true) {
                    Task { await model.unlock(bikeNo: model.inputBikeNo) }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 16)
        .padding(.top, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func actionButton(_ title: String, _ icon: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 17, weight: .semibold))
                Text(title).font(.system(size: 10))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }

    private func mainButton(_ title: String, primary: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
        }
        .buttonStyle(.borderedProminent)
        .tint(primary ? yellow : Color(.systemGray5))
        .foregroundColor(.black)
        .disabled(model.busy)
    }

    private func requestReturn() {
        guard model.dropLocked else {
            model.statusText = "红点未锁定，请拖到 P 点后先在设置中锁定"
            return
        }
        if let point = model.dropPoint, GeoGeometry.isInNoPark(point, fences: model.fences) {
            model.statusText = "红点位于禁停区，请先骑出禁停区"
            return
        }
        if let point = model.dropPoint,
           model.fences.contains(where: { $0.type == 102 }),
           !GeoGeometry.isInParking(point, fences: model.fences) {
            confirmReturnOutsideParking = true
        } else {
            Task { await model.returnBike() }
        }
    }

    private var formattedRidingTime: String {
        let seconds = max(0, model.ridingSeconds)
        if seconds >= 3600 {
            return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
        }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func settlementText(_ bill: Bill) -> String {
        var lines = [String(format: "本次骑行应付 %.2f 元", bill.due > 0 ? bill.due : bill.fee)]
        if bill.actualPay > 0 { lines.append(String(format: "实付及抵扣 %.2f 元", bill.actualPay)) }
        if !bill.desc.isEmpty { lines.append(bill.desc) }
        if !bill.orderId.isEmpty { lines.append("订单号 \(bill.orderId)") }
        if bill.due > 0 { lines.append("请在美团 App 内完成支付，未支付可能影响下次用车。") }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private func sheetContent(_ item: AppSheet) -> some View {
        switch item {
        case .login: LoginSheet()
        case .ble: BleSheet()
        case .bikeList: BikeListSheet()
        case .bills: BillsSheet()
        case .settings: SettingsSheet()
        case .about: AboutSheet()
        case .qr: QrCodeSheet()
        case .scan: ScanSheet()
        }
    }
}

/// 地图上点开车之后的快捷操作。
struct BikeActionSheet: View {

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showQR = false
    let bike: BikePin

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(bike.bikeNo.isEmpty ? bike.distId : "车牌 \(bike.bikeNo)")
                    .font(.headline)
                Spacer()
                if bike.battery >= 0 {
                    Label("\(bike.battery)%", systemImage: "battery.75")
                        .font(.caption)
                }
            }
            if bike.remainMileage >= 0 {
                Text(String(format: "剩余续航 %.1f km", bike.remainMileage))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if let point = model.location.gcj {
                let distance = GeoGeometry.distanceMeters(
                    GeoPoint(lat: point.lat, lng: point.lng),
                    GeoPoint(lat: bike.lat, lng: bike.lng))
                Text(String(format: "距当前位置 %.0f 米", distance))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if bike.count > 1 {
                Text("该位置共 \(bike.count) 辆").font(.caption).foregroundColor(.secondary)
            }
            HStack(spacing: 9) {
                Button("定位并填入") {
                    model.selectBike(bike, moveMap: true)
                    dismiss()
                }
                .buttonStyle(.bordered)
                Button("响铃找车") {
                    model.selectBike(bike)
                    dismiss()
                    Task { await model.ring(bike: bike) }
                }
                .buttonStyle(.bordered)
                .disabled(bike.bikeNo.isEmpty)
            }
            Button {
                dismiss()
                if model.payBlocked {
                    model.openPayment()
                } else {
                    Task { await model.unlock(bikeNo: bike.bikeNo) }
                }
            } label: {
                Text(model.payBlocked ? "先支付上笔订单" : "蓝牙/远程开锁")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 1.0, green: 0.78, blue: 0.0))
            .foregroundColor(.black)
            .disabled(bike.bikeNo.isEmpty || model.hasActiveOrder)
            Button("生成车辆二维码") { showQR = true }
                .disabled(bike.bikeNo.count != 10)
            Spacer()
        }
        .padding(18)
        .sheet(isPresented: $showQR) { QrCodeSheet(initialCode: bike.bikeNo) }
    }
}
