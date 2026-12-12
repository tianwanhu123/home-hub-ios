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
                Section("中枢地址") {
                    TextField("如 192.168.1.10:8765 或 Tailscale 地址", text: $store.address)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("设备名称", text: $store.deviceName)
                    Text("家里填局域网 IP；出门在外填 Tailscale 地址，功能一样。")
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
        }
    }
}
