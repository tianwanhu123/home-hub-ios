import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: HubStore
    @State private var code = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("连接状态") {
                    HStack {
                        Circle().fill(store.connected ? .green : .orange).frame(width: 10, height: 10)
                        Text(store.statusText)
                        Spacer()
                        Button("重新检测") { Task { await store.checkStatus() } }
                    }
                }
                Section("剪贴板自动同步") {
                    Toggle("打开 App 自动同步剪贴板", isOn: $store.clipAutoSync)
                    Text(store.clipSyncStatus)
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("立即同步一次") { store.clipboardForeground() }
                        .disabled(!store.clipAutoSync)
                    Text("iOS 不允许后台读写剪贴板：手机复制后打开本 App 自动发到电脑，电脑复制后打开本 App 自动写入手机，前台期间实时同步。想要真后台同步请用安卓机。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("中枢地址") {
                    Button {
                        Task { await store.discoverAndReconnect(manual: true) }
                    } label: {
                        if store.discovering {
                            HStack {
                                ProgressView()
                                Text("正在查找中枢…")
                            }
                        } else {
                            Label("自动查找中枢", systemImage: "antenna.radiowaves.left.and.right")
                        }
                    }
                    .disabled(store.discovering)
                    if let message = store.discoveryMessage {
                        Text(message)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    TextField("如 192.168.1.10:8765 或 Tailscale 地址", text: $store.address)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("设备名称", text: $store.deviceName)
                    Text("电脑 IP 变了不用记：连不上时会自动在局域网里查找，找到后用原来的配对直接重连；也可以点上面按钮手动查找。找不到就手动填 IP。家里填局域网 IP，出门在外填 Tailscale 地址，功能一样。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("重新配对") {
                    TextField("6 位配对码", text: $code)
                        .keyboardType(.numberPad)
                    Button {
                        busy = true
                        Task {
                            do {
                                try await store.pair(code: code.trimmingCharacters(in: .whitespaces))
                                store.showToast("配对成功")
                                code = ""
                            } catch { store.showToast(error.localizedDescription) }
                            busy = false
                        }
                    } label: {
                        if busy { ProgressView() } else { Text("配对连接") }
                    }
                    .disabled(busy || code.isEmpty)
                }
                Section {
                    Button(role: .destructive) { store.unpair() } label: {
                        Text("解除配对")
                    }
                }
                Section("关于") {
                    LabeledContent("应用", value: "家庭中枢 iOS 版")
                    LabeledContent("说明", value: "回到家连上共享；手机打字上电脑；电视播放控制")
                }
            }
            .navigationTitle("设置")
            .dismissKeyboardToolbar()
        }
    }
}
