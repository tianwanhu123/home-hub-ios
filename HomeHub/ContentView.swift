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

// 底部 Tab：聊天 / 远程 / 共享 / 家庭设备 / 设置。
// 聊天放第一位、默认打开页（微信习惯，家人打开先看聊天）；
// 远程打字在第二位。剪贴板不占 Tab，收进「设置 → 剪贴板」二级页。
enum HubTab {
    case chat, remote, files, devices, settings
}

struct ContentView: View {
    @EnvironmentObject var store: HubStore
    @StateObject private var chat = ChatStore()
    @ObservedObject private var tailscale = TailscaleBridge.shared
    @Environment(\.scenePhase) private var scenePhase
    // 默认落聊天页；打字统一进远程页底部打字栏，不再有单独打字页
    @State private var selectedTab: HubTab = .chat

    var body: some View {
        Group {
            if store.isPaired {
                TabView(selection: $selectedTab) {
                    // 聊天第一位，未读总数挂 Tab 红点（微信同款）
                    ChatListView()
                        .tabItem { Label("聊天", systemImage: "bubble.left.and.bubble.right.fill") }
                        .badge(chat.totalUnread > 0 ? chat.totalUnread : 0)
                        .tag(HubTab.chat)
                    // 远程桌面第二位；打字也在远程页里（底部打字栏）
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
        .environmentObject(chat)
        // 来电全屏（哪个 Tab 都弹）；接听后转通话页，关掉即挂断信令
        .fullScreenCover(item: $chat.incomingCall) { event in
            IncomingCallView(event: event)
                .environmentObject(chat)
        }
        .fullScreenCover(item: $chat.activeCall, onDismiss: {
            chat.hangupActiveCall()
        }) { call in
            NavigationStack {
                CallView(convId: call.convId, video: call.video,
                         callTitle: call.title)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("挂断") { chat.hangupActiveCall() }
                        }
                    }
            }
            .environmentObject(store)
        }
        .task {
            tailscale.startIfNeeded()
            chat.attach(hub: store)
            await store.checkStatus()
            store.clipboardForeground()
            chat.start()
        }
        .onChange(of: tailscale.isRunning) { running in
            // Tailscale 刚登录成功：立刻检测，外网线路马上可用
            if running { Task { await store.checkStatus() } }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                // 回前台先恢复外网（后台久了 tsnet 被冻结失效，探不通
                // 会自动整套重启）；重启变 Running 时上面的 onChange
                // 会再 checkStatus，这里先探一轮局域网不等外网
                tailscale.recoverOnForeground()
                Task { await store.checkStatus() }
                store.clipboardForeground()
                // 聊天长轮询回前台立刻重挂（离线消息在中枢等着，打开补全；
                // iPhone 无推送证书，后台不弹通知——设计文档已说明）
                chat.attach(hub: store)
                chat.start()
            } else if phase == .background {
                tailscale.noteBackground()
                store.clipboardBackground()
                chat.stop()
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
                    Text("回到家，连上共享。\n登录 Tailscale + 配对一次就能连；\n在家自动走局域网，出门自动走外网。")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 14) {
                        Text("外网登录（Tailscale）").font(.headline)
                        TailscaleLoginView(boxed: true)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 18))

                    Text("配对连接（只需一次）")
                        .font(.subheadline).foregroundStyle(.secondary)

                    VStack(spacing: 14) {
                        TextField("局域网地址（可选，如 192.168.1.10:8765）", text: $store.address)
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
                    .disabled(busy || code.isEmpty)

                    Text("配对码在电脑中枢上看。在家走局域网配对，在外面登录 Tailscale 后走外网也能配对；局域网地址不填也能配（自动查找或走外网）。")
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
