import SwiftUI

// MARK: - 设置（主列表紧凑，配置进二级页）
//
// 主页只留：连接状态、中枢连接（二级：局域网/外网地址）、
// 剪贴板同步（二级：开关/状态）、重新配对、解除配对、关于。

struct SettingsView: View {
    @EnvironmentObject var store: HubStore
    @State private var code = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        Circle().fill(store.connected ? .green : .orange)
                            .frame(width: 9, height: 9)
                        Text(store.statusText).font(.subheadline)
                        Spacer()
                        Button("重新检测") { Task { await store.checkStatus() } }
                            .font(.subheadline)
                    }
                    NavigationLink {
                        HubConnectionSettingsView()
                    } label: {
                        settingsRow(icon: "house.fill", color: .blue,
                                    title: "中枢连接",
                                    subtitle: store.activeAddressDescription)
                    }
                    NavigationLink {
                        ClipboardSyncSettingsView()
                    } label: {
                        settingsRow(icon: "doc.on.clipboard.fill", color: .purple,
                                    title: "剪贴板同步",
                                    subtitle: store.clipAutoSync ? "自动同步已开" : "已关")
                    }
                }

                Section("重新配对") {
                    HStack(spacing: 10) {
                        TextField("6 位配对码", text: $code)
                            .keyboardType(.numberPad)
                        Button {
                            busy = true
                            Task {
                                do {
                                    try await store.pair(
                                        code: code.trimmingCharacters(in: .whitespaces))
                                    store.showToast("配对成功")
                                    code = ""
                                } catch { store.showToast(error.localizedDescription) }
                                busy = false
                            }
                        } label: {
                            if busy { ProgressView() } else { Text("配对") }
                        }
                        .disabled(busy || code.isEmpty)
                    }
                }

                Section {
                    Button(role: .destructive) { store.unpair() } label: {
                        Text("解除配对")
                    }
                }

                Section("关于") {
                    LabeledContent("应用", value: "家庭中枢 iOS 版")
                    LabeledContent("说明", value: "回家连共享 · 打字上电脑 · 家庭设备")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .dismissKeyboardToolbar()
        }
    }

    private func settingsRow(icon: String, color: Color,
                             title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(color, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

// MARK: - 二级页：中枢连接（局域网 / 外网地址）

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

            Section("地址（两个都保存，自动切换）") {
                addressField(title: "局域网地址（家里）",
                             placeholder: "如 192.168.1.10:8765",
                             text: $store.address)
                addressField(title: "外网地址（出门，Tailscale）",
                             placeholder: "如 100.64.0.1:8765 或 xxx.ts.net:8765",
                             text: $store.remoteAddress)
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

            Section {
                Text("在家自动走局域网，出门连不上局域网会自动切到外网地址（手机要开着 Tailscale），回到家也会自动切回来。电脑局域网 IP 变了不用记：两个都连不上时会自动在局域网里查找，找到后用原来的配对直接重连。")
                    .font(.footnote).foregroundStyle(.secondary)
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

// MARK: - 二级页：剪贴板同步设置

struct ClipboardSyncSettingsView: View {
    @EnvironmentObject var store: HubStore

    var body: some View {
        Form {
            Section {
                Toggle("自动同步", isOn: $store.clipAutoSync)
                HStack(spacing: 8) {
                    Circle()
                        .fill(store.clipAutoSync && store.connected ? .green : .secondary)
                        .frame(width: 9, height: 9)
                    Text(store.clipSyncStatus)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                LabeledContent("历史记录", value: "共 \(store.clipHistoryTotal) 条")
                Button {
                    store.clipboardForeground()
                    store.showToast("已立即同步一次")
                } label: {
                    Label("立即同步一次", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!store.clipAutoSync || !store.isPaired)
            } footer: {
                Text("打开 App 或切回前台时自动双向同步：手机复制的到电脑，电脑复制的到手机。iOS 不允许后台读写剪贴板，所以不在后台偷偷同步。历史记录在「剪贴板」页查看，点一条恢复到电脑。")
            }
        }
        .navigationTitle("剪贴板同步")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if store.clipHistoryTotal == 0 {
                await store.reloadClipHistory()
            }
        }
    }
}
