import SwiftUI

@main
struct QXApp: App {

    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(AccountSession.shared)
                .preferredColorScheme(.light)
        }
    }
}

/// 启动页：停留 0.9 秒后进入主界面（与 Android 6.60 一致）
struct RootView: View {

    @State private var showMain = false

    var body: some View {
        ZStack {
            if showMain {
                MainView()
            } else {
                SplashView()
                    .transition(.opacity)
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            withAnimation(.easeOut(duration: 0.25)) { showMain = true }
        }
    }
}

struct SplashView: View {

    @State private var visible = false

    var body: some View {
        ZStack {
            Color.white.ignoresSafeArea()
            Text("扫码骑行，就用骑行侠")
                .font(.system(size: 26, weight: .black))
                .kerning(3.6)
                .foregroundColor(Color(red: 0xC2 / 255, green: 0xC7 / 255, blue: 0xCF / 255))
                .offset(y: -20)
                .opacity(visible ? 1 : 0)
            VStack {
                Spacer()
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12).fill(QXColor.yellow)
                        Image(systemName: "bicycle")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundColor(QXColor.text)
                    }
                    .frame(width: 54, height: 54)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("骑行侠")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundColor(QXColor.text)
                        Text("美团电单车工具")
                            .font(.system(size: 12))
                            .foregroundColor(Color(red: 0x9A / 255, green: 0xA0 / 255, blue: 0xA8 / 255))
                    }
                }
                .padding(.bottom, 56)
                .opacity(visible ? 1 : 0)
            }
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.5)) { visible = true }
        }
    }
}
