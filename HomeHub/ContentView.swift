import SwiftUI
import UIKit

// MARK: - 收起键盘（微信输入法没有收起按钮，App 自己给）
//
// 键盘上方工具栏常驻「收起键盘」：点按对当前第一响应者发
// resignFirstResponder，远程页的 UITextView 和各页 TextField/搜索框通用。
// 用法：在带输入框的页面根视图上加 .dismissKeyboardToolbar()。

struct DismissKeyboardButton: View {
    var body: some View {
        Button {
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil, from: nil, for: nil)
        } label: {
            Label("收起键盘", systemImage: "keyboard.chevron.compact.down")
        }
        .accessibilityLabel("收起键盘")
    }
}

extension View {
    func dismissKeyboardToolbar() -> some View {
        toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                DismissKeyboardButton()
            }
        }
    }
}

// 底部 Tab：远程 / 共享 / 家庭设备 / 设置。
// 剪贴板不占 Tab，收进「设置 → 剪贴板」二级页（开关+内容列表）。
enum HubTab {
    case remote, files, devices, settings
}

struct ContentView: View {
    @EnvironmentObject var store: HubStore
    @Environment(\.scenePhase) private var scenePhase
    // 默认落共享页（首页）；打字统一进远程页底部打字栏，不再有单独打字页
    @State private var selectedTab: HubTab = .files

    var body: some View {
        Group {
            if store.isPaired {
                TabView(selection: $selectedTab) {
                    // 远程桌面放最前面，最显眼；打字也在远程页里（底部打字栏）
                    RemoteView(onExit: { selectedTab = .files })
                        .tabItem { Label("远程", systemImage: "display") }
                        .tag(HubTab.remote)
                    FilesView()
                        .tabItem { Label("共享", systemImage: "folder.fill") }
                        .tag(HubTab.files)
                    HomeDevicesView()
                        .tabItem { Label("家庭设备", systemImage: "house.fill") }
                        .tag(HubTab.devices)
                    SettingsView()
                        .tabItem { Label("设置", systemImage: "gearshape.fill") }
                        .tag(HubTab.settings)
                }
                // 远程页全屏画面（UU 式）：隐藏 Tab 栏，侧边栏「退出远程」离开
                .toolbar(selectedTab == .remote ? .hidden : .visible, for: .tabBar)
            } else {
                PairView()
            }
        }
        .overlay(alignment: .top) {
            if let toast = store.toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(radius: 8, y: 2)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: store.toast)
        .task {
            await store.checkStatus()
            store.clipboardForeground()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                Task { await store.checkStatus() }
                store.clipboardForeground()
            } else if phase == .background {
                store.clipboardBackground()
            }
        }
    }
}

struct PairView: View {
    @EnvironmentObject var store: HubStore
    @State private var code = ""
    @State private var busy = false
    @State private var error: String? = nil

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: "house.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.tint)
                        .padding(.top, 40)
                    Text("家庭中枢")
                        .font(.largeTitle.bold())
                    Text("回到家，连上共享。\n点自动查找找到中枢，再填配对码，一次配对，以后自动连。")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)

                    VStack(spacing: 14) {
                        TextField("中枢地址，如 192.168.1.10:8765", text: $store.address)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        TextField("设备名称", text: $store.deviceName)
                            .textFieldStyle(.roundedBorder)
                        TextField("6 位配对码（中枢启动时显示）", text: $code)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.numberPad)
                    }
                    .padding(18)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 18))

                    Button {
                        Task { await store.discoverAndReconnect(manual: true) }
                    } label: {
                        if store.discovering {
                            HStack {
                                ProgressView()
                                Text("正在查找中枢…")
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            Label("自动查找中枢", systemImage: "antenna.radiowaves.left.and.right")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(store.discovering)

                    if let message = store.discoveryMessage {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    if let error = error {
                        Text(error).foregroundStyle(.red).font(.subheadline)
                    }

                    Button {
                        busy = true; error = nil
                        Task {
                            do { try await store.pair(code: code.trimmingCharacters(in: .whitespaces)) }
                            catch let e { error = e.localizedDescription }
                            busy = false
                        }
                    } label: {
                        if busy { ProgressView().frame(maxWidth: .infinity) }
                        else { Text("配对连接").frame(maxWidth: .infinity) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(busy || store.address.isEmpty || code.isEmpty)

                    Text("地址可以填家里局域网 IP，也可以填 Tailscale 地址，出门在外也能连。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
            }
            .dismissKeyboardToolbar()
        }
    }
}
