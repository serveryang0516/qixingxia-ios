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
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 1.0, green: 0.82, blue: 0.0),
                                    Color(red: 1.0, green: 0.72, blue: 0.0)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "bicycle")
                    .font(.system(size: 64, weight: .bold))
                    .foregroundColor(Color(red: 0.12, green: 0.13, blue: 0.16))
                Text("骑行侠")
                    .font(.system(size: 30, weight: .heavy))
                    .foregroundColor(Color(red: 0.12, green: 0.13, blue: 0.16))
                Text("6.60 (271)")
                    .font(.footnote.weight(.medium))
                    .foregroundColor(Color(red: 0.12, green: 0.13, blue: 0.16).opacity(0.6))
            }
        }
    }
}
