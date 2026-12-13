import SwiftUI

@main
struct HomeHubApp: App {
    @StateObject private var store = HubStore()

    init() {
        // 内置 Tailscale 随 App 启动：start + 本机代理 127.0.0.1:18765，
        // 外网地址自动可用，不用填（见 TailscaleBridge）
        TailscaleBridge.shared.startIfNeeded()
    }
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .tint(Color(red: 0.20, green: 0.55, blue: 0.95))
        }
    }
}
