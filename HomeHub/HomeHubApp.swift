import SwiftUI

@main
struct HomeHubApp: App {
    @StateObject private var store = HubStore()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .tint(Color(red: 0.20, green: 0.55, blue: 0.95))
        }
    }
}
