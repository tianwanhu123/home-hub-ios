import SwiftUI
import UIKit

// MARK: - 家庭设备（原「电视」Tab 改名扩容）
//
// 一页列全家里设备，点进二级页调/设置：
// - 电脑（中枢）：状态、媒体键、电源、截屏、连接设置
// - 本机手机：设备名称、连接、剪贴板同步
// - 电视：DLNA/模拟电视，播放控制+音量+选片（原电视控制保留）
// - 可控设备：开关/灯/通用（manual/http/dlna），开关、音量、添加/删除
// - 已配对设备：中枢记录的配对终端
// - 局域网设备：中枢扫描（ping+ARP+SSDP），在线/类型/厂商/IP/MAC，
//   可改本机备注名、复制 IP、Wake-on-LAN 唤醒
// 数据走中枢现有接口：/api/control/devices、/api/lan/devices、
// /api/system、/api/media，不新增服务端依赖。

struct HomeDevicesView: View {
    @EnvironmentObject var store: HubStore
    @State private var controlDevices: [ControlDevice] = []
    @State private var media: [MediaItem] = []
    @State private var lanDevices: [LanDevice] = []
    @State private var pairedDevices: [PairedDevice] = []
    @State private var system: SystemStatusResponse? = nil
    @State private var loading = false
    @State private var scanning = false
    @State private var showAddDevice = false
    @State private var searchText = ""
    @State private var error: String? = nil

    private var tvDevices: [ControlDevice] { controlDevices.filter(\.isTV) }
    private var otherDevices: [ControlDevice] { controlDevices.filter { !$0.isTV } }
    private var onlineCount: Int { lanDevices.filter(\.online).count }
    private var filteredLan: [LanDevice] {
        guard !searchText.isEmpty else { return lanDevices }
        let q = searchText.lowercased()
        return lanDevices.filter {
            $0.displayName.lowercased().contains(q) || $0.ip.contains(q)
                || $0.vendor.lowercased().contains(q) || $0.kind.contains(q)
                || LanAliasStore.alias(for: $0).lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("核心设备") {
                    NavigationLink {
                        ComputerDeviceView(system: system)
                    } label: {
                        deviceRow(icon: "desktopcomputer", color: .blue,
                                  title: "电脑（中枢）",
                                  subtitle: computerSubtitle,
                                  online: store.connected)
                    }
                    NavigationLink {
                        PhoneDeviceView()
                    } label: {
                        deviceRow(icon: "iphone", color: .indigo,
                                  title: "本机手机 · \(store.deviceName)",
                                  subtitle: store.connected
                                      ? "已连中枢 · \(store.activeAddressDescription)"
                                      : "未连接",
                                  online: store.connected)
                    }
                }

                Section("电视") {
                    if tvDevices.isEmpty {
                        Text(loading ? "正在查找…" : "还没发现电视，点右上角搜索")
                            .foregroundStyle(.secondary).font(.subheadline)
                    }
                    ForEach(tvDevices) { dev in
                        NavigationLink {
                            TVDeviceView(device: dev, media: media) {
                                await load()
                            }
                        } label: {
                            deviceRow(icon: "tv.fill", color: .purple,
                                      title: dev.name,
                                      subtitle: tvSubtitle(dev),
                                      online: dev.power == true)
                        }
                    }
                }

                Section {
                    if otherDevices.isEmpty {
                        Text("暂无开关/灯等可控设备，可点右上角 + 添加")
                            .foregroundStyle(.secondary).font(.subheadline)
                    }
                    ForEach(otherDevices) { dev in
                        HStack(spacing: 10) {
                            NavigationLink {
                                ControlDeviceView(device: dev) { await load() }
                            } label: {
                                deviceRow(icon: icon(forType: dev.type), color: .orange,
                                          title: dev.name,
                                          subtitle: "\(typeLabel(dev.type)) · \(controlLabel(dev.control))",
                                          online: dev.power == true)
                            }
                            Toggle("", isOn: Binding(
                                get: { dev.power == true },
                                set: { on in
                                    Task {
                                        do {
                                            try await store.deviceAction(
                                                deviceId: dev.id,
                                                action: on ? "on" : "off")
                                            await load()
                                        } catch { self.error = error.localizedDescription }
                                    }
                                }))
                                .labelsHidden()
                        }
                    }
                } header: {
                    Text("可控设备")
                }

                if !pairedDevices.isEmpty {
                    Section("已配对设备") {
                        ForEach(pairedDevices) { dev in
                            deviceRow(icon: "checkmark.seal.fill", color: .green,
                                      title: dev.name, subtitle: dev.ip,
                                      online: true)
                        }
                    }
                }

                Section {
                    if lanDevices.isEmpty {
                        Text(loading ? "正在扫描局域网…" : "还没扫到设备，点右上角搜索")
                            .foregroundStyle(.secondary).font(.subheadline)
                    }
                    ForEach(filteredLan) { dev in
                        NavigationLink {
                            LanDeviceView(device: dev)
                        } label: {
                            deviceRow(icon: icon(forKind: dev.kind), color: .teal,
                                      title: LanAliasStore.title(for: dev),
                                      subtitle: lanSubtitle(dev),
                                      online: dev.online,
                                      badge: dev.is_new ? "新" : nil)
                        }
                    }
                } header: {
                    HStack {
                        Text("局域网设备")
                        Spacer()
                        if !lanDevices.isEmpty {
                            Text("在线 \(onlineCount)/\(lanDevices.count)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("中枢在家里网络扫描到的设备。点进去可改备注名、复制 IP、唤醒电脑。")
                }
            }
            .navigationTitle("家庭设备")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索局域网设备")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { showAddDevice = true } label: {
                        Image(systemName: "plus.circle")
                    }
                    .accessibilityLabel("添加可控设备")
                    Button {
                        Task { await scanAll() }
                    } label: {
                        if scanning {
                            ProgressView()
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                        }
                    }
                    .disabled(scanning)
                    .accessibilityLabel("搜索家庭设备")
                }
            }
            .sheet(isPresented: $showAddDevice) {
                AddControlDeviceView { await load() }
            }
            .refreshable { await load() }
            .task { await load() }
            .alert("出错了", isPresented: Binding(get: { error != nil },
                                                  set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    // MARK: 行与文案

    private func deviceRow(icon: String, color: Color, title: String,
                           subtitle: String, online: Bool,
                           badge: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(color, in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(title).lineLimit(1)
                    if let badge {
                        Text(badge)
                            .font(.caption2.weight(.bold)).foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.red, in: Capsule())
                    }
                }
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Circle().fill(online ? .green : .secondary.opacity(0.4))
                .frame(width: 8, height: 8)
        }
        .padding(.vertical, 2)
    }

    private var computerSubtitle: String {
        guard store.connected else { return "未连接 · \(store.activeAddressDescription)" }
        guard let system else { return "已连接 · \(store.activeAddressDescription)" }
        var parts: [String] = []
        if let cpu = system.cpu_percent { parts.append("CPU \(Int(cpu.rounded()))%") }
        if let used = system.mem_used_gb, let total = system.mem_total_gb {
            parts.append(String(format: "内存 %.1f/%.0f GB", used, total))
        }
        if let free = system.disk_free_gb {
            parts.append(String(format: "磁盘剩 %.0f GB", free))
        }
        return parts.isEmpty ? "已连接" : parts.joined(separator: " · ")
    }

    private func tvSubtitle(_ dev: ControlDevice) -> String {
        if dev.playing == "playing" || dev.playing == "PLAYING" {
            return "播放中：\(dev.media ?? "")"
        }
        return dev.power == true ? "待机 · 音量 \(dev.volume ?? 30)" : "已关"
    }

    private func lanSubtitle(_ dev: LanDevice) -> String {
        [dev.kind, dev.vendor, dev.ip]
            .filter { !$0.isEmpty }.joined(separator: " · ")
            + (dev.online ? "" : " · 离线")
    }

    // MARK: 数据

    func load() async {
        loading = true
        // 各接口独立容错：一处失败不把整页清空
        if let devices = try? await store.devices() { controlDevices = devices }
        if let items = try? await store.mediaList() { media = items }
        system = try? await store.fetchSystemStatus()
        if let lan = try? await store.lanDevices() {
            lanDevices = lan.devices.sorted {
                ($0.online ? 0 : 1, $0.ip) < ($1.online ? 0 : 1, $1.ip)
            }
            pairedDevices = lan.paired ?? []
        }
        loading = false
    }

    func scanAll() async {
        scanning = true
        do {
            try await store.discoverDevices()          // SSDP 找电视/盒子
            let lan = try await store.lanDevices(refresh: true)
            lanDevices = lan.devices.sorted {
                ($0.online ? 0 : 1, $0.ip) < ($1.online ? 0 : 1, $1.ip)
            }
            pairedDevices = lan.paired ?? pairedDevices
            store.showToast("搜索完成：局域网 \(lanDevices.count) 台")
        } catch {
            self.error = error.localizedDescription
        }
        scanning = false
        await load()
    }
}

// MARK: - 图标/标签

func icon(forType type: String) -> String {
    switch type {
    case "tv": return "tv.fill"
    case "light": return "lightbulb.fill"
    case "switch": return "powerplug.fill"
    default: return "cpu.fill"
    }
}

func icon(forKind kind: String) -> String {
    switch kind {
    case "电视", "电视/盒子": return "tv.fill"
    case "手机": return "iphone"
    case "电脑": return "desktopcomputer"
    case "路由器": return "wifi.router.fill"
    case "打印机": return "printer.fill"
    case "盒子": return "appletv.fill"
    default: return "network"
    }
}

func typeLabel(_ type: String) -> String {
    switch type {
    case "tv": return "电视"
    case "light": return "灯"
    case "switch": return "开关/插座"
    default: return "通用设备"
    }
}

func controlLabel(_ control: String) -> String {
    switch control {
    case "dlna": return "DLNA"
    case "http": return "HTTP Webhook"
    case "simulated": return "模拟"
    default: return "手动记录"
    }
}

/// 局域网设备本机备注名（按 MAC/IP 存本机，不改中枢数据）
enum LanAliasStore {
    private static let key = "hub_lan_aliases"
    static func alias(for dev: LanDevice) -> String {
        all()[dev.id] ?? ""
    }
    static func title(for dev: LanDevice) -> String {
        let alias = alias(for: dev)
        return alias.isEmpty ? dev.displayName : alias
    }
    static func setAlias(_ alias: String, for dev: LanDevice) {
        var dict = all()
        let trimmed = alias.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { dict[dev.id] = nil } else { dict[dev.id] = trimmed }
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    private static func all() -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let dict = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return dict
    }
}

// MARK: - 二级页：电脑（中枢）

struct ComputerDeviceView: View {
    @EnvironmentObject var store: HubStore
    @State var system: SystemStatusResponse?
    @State private var pendingPower: (action: String, title: String)? = nil
    @State private var error: String? = nil

    var body: some View {
        Form {
            Section("状态") {
                HStack(spacing: 8) {
                    Circle().fill(store.connected ? .green : .orange)
                        .frame(width: 9, height: 9)
                    Text(store.statusText)
                    Spacer()
                    Button("刷新") { Task { await refresh() } }
                }
                LabeledContent("连接地址", value: store.activeAddressDescription)
                if let system {
                    if let cpu = system.cpu_percent {
                        LabeledContent("CPU", value: "\(Int(cpu.rounded()))%")
                    }
                    if let used = system.mem_used_gb, let total = system.mem_total_gb {
                        LabeledContent("内存",
                                       value: String(format: "%.1f / %.0f GB", used, total))
                    }
                    if let free = system.disk_free_gb, let total = system.disk_total_gb {
                        LabeledContent("磁盘剩余",
                                       value: String(format: "%.0f / %.0f GB", free, total))
                    }
                    if let temp = system.temp_c {
                        LabeledContent("温度", value: String(format: "%.0f°C", temp))
                    }
                }
            }

            Section("媒体控制") {
                HStack(spacing: 8) {
                    mediaButton("上一首", "backward.fill", key: "media_prev")
                    mediaButton("播放/暂停", "playpause.fill", key: "media_play_pause")
                    mediaButton("下一首", "forward.fill", key: "media_next")
                }
                HStack(spacing: 8) {
                    mediaButton("静音", "speaker.slash.fill", key: "volume_mute")
                    mediaButton("音量-", "speaker.wave.1.fill", key: "volume_down")
                    mediaButton("音量+", "speaker.wave.3.fill", key: "volume_up")
                }
            }

            Section("电源") {
                Button {
                    Task {
                        do { store.showToast(try await store.saveScreenshot()) }
                        catch { self.error = error.localizedDescription }
                    }
                } label: { Label("截屏保存到共享空间", systemImage: "camera.fill") }
                Button { runPower("lock", title: "锁屏") } label: {
                    Label("锁屏", systemImage: "lock.fill")
                }
                Button { pendingPower = ("sleep", "睡眠") } label: {
                    Label("睡眠", systemImage: "moon.fill")
                }
                Button { pendingPower = ("restart", "重启") } label: {
                    Label("重启", systemImage: "arrow.clockwise")
                }
                Button(role: .destructive) { pendingPower = ("shutdown", "关机") } label: {
                    Label("关机", systemImage: "power")
                }
            }

            Section {
                NavigationLink {
                    HubConnectionSettingsView()
                } label: {
                    Label("中枢连接设置（局域网/外网地址）", systemImage: "house.fill")
                }
            }
        }
        .navigationTitle("电脑（中枢）")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .confirmationDialog(
            pendingPower.map { "确定要\($0.title)电脑吗？" } ?? "",
            isPresented: Binding(get: { pendingPower != nil },
                                 set: { if !$0 { pendingPower = nil } }),
            titleVisibility: .visible
        ) {
            if let pending = pendingPower {
                Button(pending.title, role: .destructive) {
                    runPower(pending.action, title: pending.title)
                    pendingPower = nil
                }
            }
            Button("取消", role: .cancel) { pendingPower = nil }
        }
        .alert("出错了", isPresented: Binding(get: { error != nil },
                                              set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private func refresh() async {
        system = try? await store.fetchSystemStatus()
        await store.checkStatus()
    }

    private func mediaButton(_ title: String, _ icon: String, key: String) -> some View {
        Button {
            Task {
                do { try await store.sendTextKey(key) }
                catch { self.error = error.localizedDescription }
            }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                Text(title).font(.caption2).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .buttonStyle(.bordered)
    }

    private func runPower(_ action: String, title: String) {
        Task {
            do { store.showToast(try await store.powerAction(action)) }
            catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - 二级页：本机手机

struct PhoneDeviceView: View {
    @EnvironmentObject var store: HubStore

    var body: some View {
        Form {
            Section("本机") {
                LabeledContent("设备名称") {
                    TextField("设备名称", text: $store.deviceName)
                        .multilineTextAlignment(.trailing)
                }
                HStack(spacing: 8) {
                    Circle().fill(store.connected ? .green : .orange)
                        .frame(width: 9, height: 9)
                    Text(store.statusText)
                    Spacer()
                    Text(store.activeAddressDescription)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Section("同步") {
                Toggle("剪贴板自动同步", isOn: $store.clipAutoSync)
                NavigationLink {
                    ClipboardSyncSettingsView()
                } label: {
                    Label("剪贴板同步设置", systemImage: "doc.on.clipboard.fill")
                }
                NavigationLink {
                    HubConnectionSettingsView()
                } label: {
                    Label("中枢连接设置", systemImage: "house.fill")
                }
            }
        }
        .navigationTitle("本机手机")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 二级页：电视控制（原电视页能力保留）

struct TVDeviceView: View {
    @EnvironmentObject var store: HubStore
    let device: ControlDevice
    let media: [MediaItem]
    var onChanged: () async -> Void
    @State private var volume: Double = 30
    @State private var error: String? = nil

    var body: some View {
        List {
            Section("播放控制") {
                HStack(spacing: 10) {
                    controlButton("暂停", "pause.fill") { await tv("pause") }
                    controlButton("继续", "play.fill") { await tv("resume") }
                    controlButton("停止", "stop.fill") { await tv("stop") }
                }
                HStack(spacing: 10) {
                    Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                    Slider(value: $volume, in: 0...100) { editing in
                        if !editing {
                            Task {
                                try? await store.tvVolume(deviceId: device.id,
                                                          value: Int(volume))
                            }
                        }
                    }
                    Text("\(Int(volume))").font(.subheadline).monospacedDigit()
                }
                Toggle("电源", isOn: Binding(
                    get: { device.power == true },
                    set: { on in
                        Task {
                            do {
                                try await store.deviceAction(
                                    deviceId: device.id, action: on ? "on" : "off")
                                await onChanged()
                            } catch { self.error = error.localizedDescription }
                        }
                    }))
            }

            Section("共享空间里的媒体（点一下在电视播）") {
                if media.isEmpty {
                    Text("共享空间里还没有视频/音乐，先去共享页上传")
                        .foregroundStyle(.secondary).font(.subheadline)
                }
                ForEach(media) { item in
                    Button {
                        Task {
                            do {
                                try await store.tvPlay(deviceId: device.id,
                                                       mediaPath: item.path)
                                store.showToast("已让电视播放：\(item.name)")
                                await onChanged()
                            } catch { self.error = error.localizedDescription }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: item.kind == "video" ? "film.fill"
                                  : item.kind == "audio" ? "music.note" : "photo.fill")
                                .foregroundStyle(.purple)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).foregroundStyle(.primary).lineLimit(1)
                                Text(formatSize(item.size))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "play.circle.fill").foregroundStyle(.green)
                        }
                    }
                }
            }

            Section("设备信息") {
                LabeledContent("名称", value: device.name)
                LabeledContent("类型", value: typeLabel(device.type))
                LabeledContent("控制方式", value: controlLabel(device.control))
                if let address = device.address, !address.isEmpty {
                    LabeledContent("地址", value: address)
                }
            }
        }
        .navigationTitle(device.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { volume = Double(device.volume ?? 30) }
        .alert("出错了", isPresented: Binding(get: { error != nil },
                                              set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private func controlButton(_ title: String, _ icon: String,
                               action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Label(title, systemImage: icon).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    private func tv(_ action: String) async {
        do {
            try await store.tvAction(action, deviceId: device.id)
            await onChanged()
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: - 二级页：可控设备设置

struct ControlDeviceView: View {
    @EnvironmentObject var store: HubStore
    @Environment(\.dismiss) private var dismiss
    let device: ControlDevice
    var onChanged: () async -> Void
    @State private var volume: Double = 30
    @State private var error: String? = nil

    var body: some View {
        Form {
            Section("控制") {
                Toggle("电源", isOn: Binding(
                    get: { device.power == true },
                    set: { on in
                        Task {
                            do {
                                try await store.deviceAction(
                                    deviceId: device.id, action: on ? "on" : "off")
                                await onChanged()
                            } catch { self.error = error.localizedDescription }
                        }
                    }))
                HStack(spacing: 10) {
                    Text("音量/亮度").font(.subheadline)
                    Slider(value: $volume, in: 0...100) { editing in
                        if !editing {
                            Task {
                                try? await store.deviceAction(
                                    deviceId: device.id, action: "set_volume",
                                    value: Int(volume))
                            }
                        }
                    }
                    Text("\(Int(volume))").font(.subheadline).monospacedDigit()
                }
            }
            Section("设备信息") {
                LabeledContent("名称", value: device.name)
                LabeledContent("类型", value: typeLabel(device.type))
                LabeledContent("控制方式", value: controlLabel(device.control))
                if let address = device.address, !address.isEmpty {
                    LabeledContent("地址", value: address)
                }
            }
            Section {
                Button(role: .destructive) {
                    Task {
                        do {
                            try await store.deleteControlDevice(deviceId: device.id)
                            await onChanged()
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                } label: { Label("删除这个设备", systemImage: "trash") }
            }
        }
        .navigationTitle(device.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { volume = Double(device.volume ?? 30) }
        .alert("出错了", isPresented: Binding(get: { error != nil },
                                              set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }
}

// MARK: - 添加可控设备

struct AddControlDeviceView: View {
    @EnvironmentObject var store: HubStore
    @Environment(\.dismiss) private var dismiss
    var onAdded: () async -> Void
    @State private var name = ""
    @State private var type = "generic"
    @State private var control = "manual"
    @State private var address = ""
    @State private var busy = false
    @State private var error: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("设备名称，如 客厅灯", text: $name)
                    Picker("类型", selection: $type) {
                        Text("通用设备").tag("generic")
                        Text("开关/插座").tag("switch")
                        Text("灯").tag("light")
                        Text("电视").tag("tv")
                    }
                    Picker("控制方式", selection: $control) {
                        Text("手动记录（只记开关状态）").tag("manual")
                        Text("HTTP Webhook").tag("http")
                        Text("DLNA 电视").tag("dlna")
                    }
                    if control != "manual" {
                        TextField(control == "dlna"
                                  ? "电视描述地址，如 http://192.168.1.20:49152/description.xml"
                                  : "Webhook 地址，如 http://192.168.1.30/hook",
                                  text: $address)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                } footer: {
                    Text("HTTP 方式：开关/调量时中枢会向该地址 POST JSON（device_id/action/value），可接 Home Assistant 等。")
                }
                if let error {
                    Text(error).foregroundStyle(.red).font(.subheadline)
                }
            }
            .navigationTitle("添加设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        busy = true
                        Task {
                            do {
                                try await store.addControlDevice(
                                    name: name.trimmingCharacters(in: .whitespaces),
                                    type: type, control: control,
                                    address: address.trimmingCharacters(in: .whitespaces))
                                await onAdded()
                                dismiss()
                            } catch { self.error = error.localizedDescription }
                            busy = false
                        }
                    } label: {
                        if busy { ProgressView() } else { Text("添加") }
                    }
                    .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

// MARK: - 二级页：局域网设备详情/设置

struct LanDeviceView: View {
    @EnvironmentObject var store: HubStore
    let device: LanDevice
    @State private var alias = ""

    var body: some View {
        Form {
            Section("备注名（只存本机）") {
                HStack(spacing: 10) {
                    TextField(device.displayName, text: $alias)
                    Button("保存") {
                        LanAliasStore.setAlias(alias, for: device)
                        store.showToast("备注名已保存")
                    }
                }
            }
            Section("设备信息") {
                LabeledContent("状态", value: device.online ? "在线" : "离线")
                LabeledContent("类型", value: device.kind)
                if !device.vendor.isEmpty {
                    LabeledContent("厂商", value: device.vendor)
                }
                LabeledContent("IP", value: device.ip)
                if !device.mac.isEmpty {
                    LabeledContent("MAC", value: device.mac)
                }
                if device.last_seen > 0 {
                    LabeledContent("最后在线", value: Self.timeText(device.last_seen))
                }
            }
            Section("操作") {
                Button {
                    UIPasteboard.general.string = device.ip
                    store.showToast("IP 已复制：\(device.ip)")
                } label: { Label("复制 IP", systemImage: "doc.on.doc") }
                if !device.mac.isEmpty {
                    Button {
                        UIPasteboard.general.string = device.mac
                        store.showToast("MAC 已复制")
                    } label: { Label("复制 MAC", systemImage: "doc.on.doc") }
                    Button {
                        Task {
                            do { store.showToast(try await store.wake(mac: device.mac)) }
                            catch { store.showToast(error.localizedDescription) }
                        }
                    } label: {
                        Label("Wake-on-LAN 唤醒", systemImage: "power.circle")
                    }
                }
            }
        }
        .navigationTitle(LanAliasStore.title(for: device))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { alias = LanAliasStore.alias(for: device) }
    }

    private static func timeText(_ unix: Int64) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
    }
}
