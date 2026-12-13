import SwiftUI
import UIKit

/// 手动方向锁：默认竖屏，远程页点小方框才横屏，不跟手机转动。
final class OrientationLock {
    static let shared = OrientationLock()
    private(set) var mask: UIInterfaceOrientationMask = .portrait

    func setLandscape(_ enabled: Bool) {
        mask = enabled ? .landscapeRight : .portrait
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first else { return }
        scene.windows.first(where: { $0.isKeyWindow })?
            .rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?)
        -> UIInterfaceOrientationMask {
        OrientationLock.shared.mask
    }
}

@main
struct HomeHubApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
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
