import SwiftUI
import QXCore

enum AppSheet: String, Identifiable {
    case login, ble, bills, settings, about, qr, scan
    var id: String { rawValue }
}

struct MainView: View {

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var account: AccountSession
    @State private var sheet: AppSheet?
    @State private var pickedBike: BikePin?

    var body: some View {
        ZStack(alignment: .bottom) {
            BikeMapView(
                userPoint: model.location.gcj,
                bikes: model.bikes,
                fences: model.fences
            ) { bike in
                pickedBike = bike
            }
            .ignoresSafeArea()

            topBar
                .frame(maxHeight: .infinity, alignment: .top)

            bottomBar
        }
        .task { model.bootstrap() }
        .sheet(item: $sheet) { item in
            sheetContent(item)
        }
        .sheet(item: $pickedBike) { bike in
            BikeActionSheet(bike: bike)
                .presentationDetents([.height(260)])
        }
    }

    // MARK: - 顶栏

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
                Button {
                    sheet = .login
                } label: {
                    Label("登录", systemImage: "person.crop.circle")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 1.0, green: 0.78, blue: 0.0))
                .foregroundColor(.black)
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12)

            if !model.statusText.isEmpty {
                Text(model.statusText)
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            Spacer()
        }
    }

    private var meituanStatus: String {
        if model.meituanToken.isEmpty { return "美团账号未登录 · 无法开锁" }
        let count = model.bikes.count
        return "美团已登录 · 附近 \(count) 辆"
    }

    // MARK: - 底栏

    private var bottomBar: some View {
        VStack(spacing: 12) {
            if model.ridingSeconds > 0 {
                HStack {
                    Text(formattedRidingTime)
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                    Spacer()
                    VStack(alignment: .trailing) {
                        Text(String(format: "预计 %.2f 元", model.estimatedFee))
                            .font(.subheadline.weight(.semibold))
                        Text(model.currentBikeNo.isEmpty ? "" : "车牌 \(model.currentBikeNo)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 16)
            }

            HStack(spacing: 8) {
                actionButton("扫码", "qrcode.viewfinder") { sheet = .scan }
                actionButton("蓝牙", "antenna.radiowaves.left.and.right") { sheet = .ble }
                actionButton("账单", "list.bullet.rectangle") { sheet = .bills }
                actionButton("设置", "gearshape") { sheet = .settings }
                actionButton("关于", "info.circle") { sheet = .about }
            }

            if model.ridingSeconds > 0 {
                Button {
                    Task { await model.returnBike() }
                } label: {
                    Text("还车")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 1.0, green: 0.78, blue: 0.0))
                .foregroundColor(.black)
                .disabled(model.busy)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 18)
        .padding(.top, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func actionButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 18, weight: .semibold))
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
    }

    private var formattedRidingTime: String {
        let seconds = max(0, model.ridingSeconds)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    @ViewBuilder
    private func sheetContent(_ item: AppSheet) -> some View {
        switch item {
        case .login: LoginSheet()
        case .ble: BleSheet()
        case .bills: BillsSheet()
        case .settings: SettingsSheet()
        case .about: AboutSheet()
        case .qr: QrCodeSheet()
        case .scan: ScanSheet()
        }
    }
}

/// 地图上点开车之后的快捷操作
struct BikeActionSheet: View {

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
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
            if bike.count > 1 {
                Text("该位置共 \(bike.count) 辆").font(.caption).foregroundColor(.secondary)
            }
            Button {
                dismiss()
                Task { await model.unlock(bikeNo: bike.bikeNo) }
            } label: {
                Text("蓝牙开锁").frame(maxWidth: .infinity).padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 1.0, green: 0.78, blue: 0.0))
            .foregroundColor(.black)
            .disabled(bike.bikeNo.isEmpty)

            Spacer()
        }
        .padding(18)
    }
}
