import SwiftUI

// 设置主页只留入口，全部进二级页；中枢连接/剪贴板只在这里有入口
struct SettingsView: View {
    @EnvironmentObject var store: HubStore
    @ObservedObject private var tailscale = TailscaleBridge.shared
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        Circle().fill(store.connected ? .green : .orange).frame(width: 9, height: 9)
                        Text(store.statusText).font(.subheadline)
                        Spacer()
                        Button("重新检测") { Task { await store.checkStatus() } }.font(.subheadline)
                    }
                }
                Section {
                    NavigationLink { HubConnectionSettingsView() } label: {
                        settingsRow(icon: "house.fill", color: .blue, title: "中枢连接", subtitle: store.activeAddressDescription)
                    }
                    NavigationLink { ExternalAccountsView() } label: {
                        settingsRow(icon: "globe", color: .green, title: "外网账号", subtitle: tailscale.statusLine)
                    }
                    NavigationLink { ClipboardView() } label: {
                        settingsRow(icon: "doc.on.clipboard.fill", color: .purple, title: "剪贴板同步",
                                    subtitle: (store.clipAutoSync ? "自动同步已开" : "自动同步已关") + " · 共 \(store.clipHistoryTotal) 条")
                    }
                    NavigationLink { PairingView() } label: {
                        settingsRow(icon: "link", color: .orange, title: "配对管理",
                                    subtitle: store.session.isEmpty ? "未配对" : "已配对")
                    }
                }
                Section("关于") {
                    LabeledContent("应用", value: "家庭中枢 iOS 版")
                }
            }
            .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
        }
    }
    private func settingsRow(icon: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.white).frame(width: 30, height: 30)
                .background(color, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

// 二级页：外网账号（多账号，无说明文字）
struct ExternalAccountsView: View {
    @ObservedObject private var tailscale = TailscaleBridge.shared
    var body: some View {
        Form {
            Section {
                ForEach(tailscale.accounts) { acc in
                    HStack {
                        Text(acc.name)
                        Spacer()
                        if acc.id == tailscale.activeAccountID {
                            Text(tailscale.statusLine).font(.caption).foregroundStyle(.secondary)
                            Image(systemName: "checkmark").foregroundStyle(.blue)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { if acc.id != tailscale.activeAccountID { tailscale.switchAccount(acc.id) } }
                    .swipeActions {
                        if acc.id != tailscale.activeAccountID {
                            Button("删除", role: .destructive) { tailscale.deleteAccount(acc.id) }
                        }
                    }
                }
                Button { tailscale.addAccount() } label: { Label("添加账号", systemImage: "plus.circle") }
            }
            Section { TailscaleLoginView() }
        }
        .navigationTitle("外网账号").navigationBarTitleDisplayMode(.inline)
        .onAppear { tailscale.refresh() }
    }
}

// 二级页：配对管理
struct PairingView: View {
    @EnvironmentObject var store: HubStore
    @State private var code = ""
    @State private var busy = false
    var body: some View {
        Form {
            Section("重新配对") {
                HStack(spacing: 10) {
                    TextField("6 位配对码", text: $code).keyboardType(.numberPad)
                    Button {
                        busy = true
                        Task {
                            do { try await store.pair(code: code.trimmingCharacters(in: .whitespaces))
                                 store.showToast("配对成功"); code = ""
                            } catch { store.showToast(error.localizedDescription) }
                            busy = false
                        }
                    } label: { if busy { ProgressView() } else { Text("配对") } }
                    .disabled(busy || code.isEmpty)
                }
            }
            if !store.session.isEmpty {
                Section { Button(role: .destructive) { store.unpair() } label: { Text("解除配对") } }
            }
        }
        .navigationTitle("配对管理").navigationBarTitleDisplayMode(.inline)
        .dismissKeyboardToolbar()
    }
}

// MARK: - 二级页：中枢连接（局域网地址 / 线路切换）

struct HubConnectionSettingsView: View {
    @EnvironmentObject var store: HubStore

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    Circle().fill(store.connected ? .green : .orange)
                        .frame(width: 9, height: 9)
                    Text(store.statusText).font(.subheadline)
                    Spacer()
                    Text(store.activeAddressDescription)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Button {
                    Task { await store.discoverAndReconnect(manual: true) }
                } label: {
                    if store.discovering {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在查找中枢…")
                        }
                    } else {
                        Label("自动查找中枢",
                              systemImage: "antenna.radiowaves.left.and.right")
                    }
                }
                .disabled(store.discovering)
                if let message = store.discoveryMessage {
                    Text(message)
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section("地址") {
                addressField(title: "局域网地址（家里）",
                             placeholder: "如 192.168.1.10:8765",
                             text: $store.address)
                LabeledContent("外网地址") {
                    Text("自动（Tailscale）")
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    endpointButton(.lan, title: "用局域网")
                    endpointButton(.remote, title: "用外网")
                }
                Button {
                    Task { await store.checkStatus() }
                } label: {
                    Label("保存并重新检测连接", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }

            Section("本机") {
                LabeledContent("设备名称") {
                    TextField("设备名称", text: $store.deviceName)
                        .multilineTextAlignment(.trailing)
                }
            }

        }
        .navigationTitle("中枢连接")
        .navigationBarTitleDisplayMode(.inline)
        .dismissKeyboardToolbar()
    }

    private func addressField(title: String, placeholder: String,
                              text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit { Task { await store.checkStatus() } }
        }
        .padding(.vertical, 2)
    }

    private func endpointButton(_ endpoint: HubEndpoint, title: String) -> some View {
        Button {
            store.useEndpoint(endpoint)
        } label: {
            if store.currentEndpoint == endpoint {
                Label(title, systemImage: "checkmark.circle.fill")
                    .frame(maxWidth: .infinity)
            } else {
                Text(title).frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.bordered)
        .disabled(store.savedAddress(for: endpoint).isEmpty)
    }
}


// MARK: - 外网登录（内置 Tailscale，设置页外网区 + 首次页共用）
//
// 未登录显示登录按钮：Safari 打开 login_url，登录和电脑端同一个
// Tailscale 账号，登完切回本 App 自动变已登录。已登录显示状态和
// 家里中枢在不在。登录状态存本机，登一次长期有效，不用退出。

struct TailscaleLoginView: View {
    /// 首次页卡片里用大按钮；设置页 Form 里用默认行样式
    var boxed = false
    @EnvironmentObject var store: HubStore
    @ObservedObject private var tailscale = TailscaleBridge.shared

    var body: some View {
        let status = tailscale.status
        HStack(spacing: 8) {
            Circle().fill(status.isRunning ? .green : .orange)
                .frame(width: 9, height: 9)
            Text(tailscale.statusLine).font(.subheadline)
            Spacer()
            if !status.isRunning {
                Button("重新检测") {
                    tailscale.refresh()
                    Task { await store.checkStatus() }
                }
                .font(.subheadline)
            }
        }
        if status.isRunning {
            if let peer = status.homeHubPeer {
                LabeledContent("家里中枢") {
                    Text(peer.online ? "在线" : "离线（电脑没开机或没登录）")
                        .foregroundStyle(peer.online ? .green : .orange)
                }
            } else {
                Text("家里中枢未找到")
                    .font(.footnote).foregroundStyle(.orange)
            }
        } else if status.needsLogin {
            Button {
                tailscale.openLogin()
            } label: {
                if status.loginURL == nil {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在准备登录链接…")
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Label("登录 Tailscale", systemImage: "person.crop.circle.badge.checkmark")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(boxed ? .large : .regular)
            .disabled(status.loginURL == nil)
        } else {
            if let proxyError = tailscale.proxyError {
                Text("外网代理启动失败：\(proxyError)")
                    .font(.footnote).foregroundStyle(.red)
            }
        }
    }
}
