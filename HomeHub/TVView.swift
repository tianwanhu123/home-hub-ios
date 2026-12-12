import SwiftUI

struct TVView: View {
    @EnvironmentObject var store: HubStore
    @State private var devices: [ControlDevice] = []
    @State private var media: [MediaItem] = []
    @State private var selectedDevice: String = "sim-tv"
    @State private var volume: Double = 30
    @State private var loading = false
    @State private var error: String? = nil

    var tvDevices: [ControlDevice] {
        devices.filter { $0.type == "tv" || $0.control == "dlna" || $0.control == "simulated" }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("电视") {
                    if tvDevices.isEmpty {
                        Text("还没发现电视，点右上角搜索").foregroundStyle(.secondary)
                    }
                    ForEach(tvDevices) { dev in
                        Button {
                            selectedDevice = dev.id
                            volume = Double(dev.volume ?? 30)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "tv.fill").foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.name).foregroundStyle(.primary)
                                    Text(dev.playing == "playing" ? "播放中：\(dev.media ?? "")" : "待机")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if selectedDevice == dev.id {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                }
                            }
                        }
                    }
                    HStack(spacing: 12) {
                        controlButton("暂停", "pause.fill") { await tv("pause") }
                        controlButton("继续", "play.fill") { await tv("resume") }
                        controlButton("停止", "stop.fill") { await tv("stop") }
                    }
                    HStack {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(value: $volume, in: 0...100) { editing in
                            if !editing {
                                Task { try? await store.tvVolume(deviceId: selectedDevice, value: Int(volume)) }
                            }
                        }
                        Text("\(Int(volume))").font(.subheadline).monospacedDigit()
                    }
                }

                Section("共享空间里的媒体（点一下在电视播）") {
                    if loading {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    } else if media.isEmpty {
                        Text("共享空间里还没有视频/音乐，先去共享页上传").foregroundStyle(.secondary)
                    }
                    ForEach(media) { item in
                        Button {
                            Task {
                                do {
                                    try await store.tvPlay(deviceId: selectedDevice, mediaPath: item.path)
                                    store.showToast("已让电视播放：\(item.name)")
                                    await load()
                                } catch { self.error = error.localizedDescription }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: item.kind == "video" ? "film.fill" :
                                        item.kind == "audio" ? "music.note" : "photo.fill")
                                    .foregroundStyle(.purple)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name).foregroundStyle(.primary).lineLimit(1)
                                    Text(formatSize(item.size)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "play.circle.fill").foregroundStyle(.green)
                            }
                        }
                    }
                }

                if !devices.isEmpty {
                    Section("全部设备") {
                        ForEach(devices) { dev in
                            HStack(spacing: 12) {
                                Image(systemName: dev.type == "tv" ? "tv" : "powerplug.fill")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.name)
                                    Text("\(dev.type) · \(dev.control)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(dev.power == true ? "关" : "开") {
                                    Task {
                                        do {
                                            try await store.deviceAction(
                                                deviceId: dev.id,
                                                action: dev.power == true ? "off" : "on")
                                            await load()
                                        } catch { self.error = error.localizedDescription }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .navigationTitle("电视与设备")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            do {
                                try await store.discoverDevices()
                                store.showToast("搜索完成")
                                await load()
                            } catch { self.error = error.localizedDescription }
                        }
                    } label: { Label("搜索电视", systemImage: "antenna.radiowaves.left.and.right") }
                }
            }
            .refreshable { await load() }
            .task { await load() }
            .alert("出错了", isPresented: Binding(get: { error != nil },
                                                  set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    func controlButton(_ title: String, _ icon: String,
                       action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Label(title, systemImage: icon).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    func tv(_ action: String) async {
        do {
            try await store.tvAction(action, deviceId: selectedDevice)
            await load()
        } catch { self.error = error.localizedDescription }
    }

    func load() async {
        loading = true
        do {
            devices = try await store.devices()
            media = try await store.mediaList()
            if !devices.contains(where: { $0.id == selectedDevice }),
               let first = tvDevices.first {
                selectedDevice = first.id
            }
        } catch { self.error = error.localizedDescription }
        loading = false
    }
}
