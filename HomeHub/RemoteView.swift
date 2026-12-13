import SwiftUI
import UIKit

// MARK: - 远程桌面（MJPEG 看屏 + 点按/双击/长按右键/拖拽/滚轮/键盘）
//
// 服务端 GET /api/screen/stream 是 multipart/x-mixed-replace 帧流
// （boundary=hubframe，每帧带 Content-Length，帧为 JPEG，截不到 RGBA 时
// 降级 PNG），单次连接最长 600 秒。操作走画面比例坐标 0-1：
// click / drag / scroll，键盘走 /api/text/send 与 /api/text/key。

enum RemotePreset: String, CaseIterable {
    case smooth = "流畅"
    case balanced = "均衡"
    case sharp = "清晰"

    // 服务端范围：fps 1-15、scale 0.25-1、quality 30-90
    var fps: Int {
        switch self { case .smooth: return 5; case .balanced: return 8; case .sharp: return 10 }
    }
    var scale: Double {
        switch self { case .smooth: return 0.5; case .balanced: return 0.75; case .sharp: return 1.0 }
    }
    var quality: Int {
        switch self { case .smooth: return 50; case .balanced: return 60; case .sharp: return 80 }
    }
}

// MARK: - 单帧轮询（替代 MJPEG：URLSession 对 multipart 不逐帧交付，会黑屏）
//
// 逐帧拉 /api/screen/frame，带 ETag：画面没变服务端回 204 省流量。
// 自适应帧率：按单帧耗时调整间隔，慢就降帧不堆积（参考 scrcpy/RustDesk 思路）。

@MainActor
final class RemoteStream: ObservableObject {
    @Published var image: UIImage? = nil
    @Published var isRunning = false
    @Published var statusText = "未开始"
    @Published var errorText: String? = nil
    @Published var frameCount = 0

    private var task: Task<Void, Never>? = nil

    func start(store: HubStore, preset: RemotePreset) {
        stop()
        frameCount = 0
        errorText = nil
        statusText = "连接中…"
        isRunning = true
        task = Task { [weak self] in
            var etag: String? = nil
            var fails = 0
            while !Task.isCancelled {
                let t0 = Date()
                do {
                    if let (data, newEtag) = try await store.screenFrame(
                        scale: preset.scale, quality: preset.quality, etag: etag) {
                        etag = newEtag
                        if let img = UIImage(data: data) {
                            self?.image = img
                            self?.frameCount += 1
                            self?.statusText = "已连接"
                        }
                    } else if self?.statusText == "连接中…" {
                        self?.statusText = "已连接"
                    }
                    fails = 0
                } catch {
                    if Task.isCancelled { return }
                    fails += 1
                    if fails >= 5 {
                        self?.isRunning = false
                        self?.statusText = "已断开"
                        self?.errorText = error.localizedDescription
                        return
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                // 自适应：目标帧间隔内扣掉本帧耗时，慢了不追帧
                let target = 1.0 / Double(preset.fps)
                let used = Date().timeIntervalSince(t0)
                if used < target {
                    try? await Task.sleep(
                        nanoseconds: UInt64((target - used) * 1_000_000_000))
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if isRunning { statusText = "已停止" }
        isRunning = false
    }
}

// MARK: - 远程桌面页

struct RemoteView: View {
    @EnvironmentObject var store: HubStore
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var stream = RemoteStream()
    @State private var preset: RemotePreset = .balanced
    @State private var input = ""
    @FocusState private var inputFocused: Bool

    // 手势状态（一个 DragGesture 统一判点按/双击/长按/拖拽，与网页版一致）
    @State private var pressStartPoint: CGPoint? = nil
    @State private var pressCurrentPoint: CGPoint? = nil
    @State private var pressMoved = false
    @State private var longPressFired = false
    @State private var pressID = 0
    @State private var longPressTask: Task<Void, Never>? = nil
    @State private var lastTapAt: Date? = nil
    @State private var lastTapPoint: CGPoint? = nil
    @State private var lastRatio = CGPoint(x: 0.5, y: 0.5)   // 滚轮位置，默认画面中心

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                controlRow
                screenArea
                statusRow
                Text("点按左键 · 连点双击 · 长按右键 · 滑动拖拽")
                    .font(.footnote).foregroundStyle(.secondary)
                keyboardRow
                keyRow
            }
            .padding(16)
            .navigationTitle("远程桌面")
            .dismissKeyboardToolbar()
            .onChange(of: preset) { _ in
                if stream.isRunning { startStream() }   // 换档位重启流生效
            }
            .onChange(of: scenePhase) { phase in
                if phase == .background { stream.stop() }
            }
            .onDisappear {
                // 切走 Tab 就停流省流量，回来点开始重连
                stream.stop()
                longPressTask?.cancel()
            }
        }
    }

    // MARK: 控制行：画质档位 + 开始/停止

    private var controlRow: some View {
        HStack(spacing: 12) {
            Picker("画质", selection: $preset) {
                ForEach(RemotePreset.allCases, id: \.self) { p in
                    Text(p.rawValue).tag(p)
                }
            }
            .pickerStyle(.segmented)

            Button {
                if stream.isRunning { stream.stop() } else { startStream() }
            } label: {
                Label(stream.isRunning ? "停止" : "开始",
                      systemImage: stream.isRunning ? "stop.fill" : "play.fill")
                    .frame(width: 76)
            }
            .buttonStyle(.borderedProminent)
            .tint(stream.isRunning ? .red : .accentColor)
        }
    }

    private func startStream() {
        stream.start(store: store, preset: preset)
    }

    // MARK: 画面区

    private var screenArea: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color.black)
                if let img = stream.image {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "display")
                            .font(.system(size: 40)).foregroundStyle(.gray)
                        Text(stream.isRunning ? "正在连接电脑画面…" : "点开始，看电脑屏幕")
                            .font(.subheadline).foregroundStyle(.gray)
                    }
                }
                dragOverlay(size: geo.size)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
            .highPriorityGesture(screenGesture(size: geo.size))
        }
        .frame(maxHeight: .infinity)
        .frame(minHeight: 200)
    }

    @ViewBuilder
    private func dragOverlay(size: CGSize) -> some View {
        if pressMoved, let start = pressStartPoint, let current = pressCurrentPoint {
            Path { path in
                path.move(to: start)
                path.addLine(to: current)
            }
            .stroke(Color.accentColor, lineWidth: 2)
            Circle()
                .fill(Color.accentColor)
                .frame(width: 14, height: 14)
                .position(current)
        }
    }

    /// 容器坐标 → 画面比例坐标（扣掉 scaledToFit 的黑边），夹到 0-1
    private func ratio(for point: CGPoint, in size: CGSize) -> CGPoint {
        let imgSize = stream.image?.size ?? CGSize(width: 16, height: 9)
        guard imgSize.width > 0, imgSize.height > 0,
              size.width > 0, size.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let scale = min(size.width / imgSize.width, size.height / imgSize.height)
        let dispW = imgSize.width * scale
        let dispH = imgSize.height * scale
        let ox = (size.width - dispW) / 2
        let oy = (size.height - dispH) / 2
        return CGPoint(x: min(1, max(0, (point.x - ox) / dispW)),
                       y: min(1, max(0, (point.y - oy) / dispH)))
    }

    private func screenGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard stream.isRunning else { return }
                if pressStartPoint == nil {
                    pressStartPoint = value.startLocation
                    pressCurrentPoint = value.location
                    pressMoved = false
                    longPressFired = false
                    pressID += 1
                    scheduleLongPress(id: pressID, point: value.startLocation, size: size)
                }
                pressCurrentPoint = value.location
                if !pressMoved,
                   hypot(value.translation.width, value.translation.height) > 12 {
                    pressMoved = true
                    longPressTask?.cancel()   // 动了就是拖拽，不再判长按
                }
            }
            .onEnded { value in
                longPressTask?.cancel()
                defer {
                    pressStartPoint = nil
                    pressCurrentPoint = nil
                    pressMoved = false
                }
                guard stream.isRunning, pressStartPoint != nil else { return }
                let startRatio = ratio(for: value.startLocation, in: size)
                let endRatio = ratio(for: value.location, in: size)
                lastRatio = endRatio
                if pressMoved {
                    perform {
                        try await store.screenDrag(x1: Double(startRatio.x),
                                                   y1: Double(startRatio.y),
                                                   x2: Double(endRatio.x),
                                                   y2: Double(endRatio.y))
                    }
                } else if longPressFired {
                    // 右键已在长按到时发出，松手不再补点
                } else {
                    let now = Date()
                    let isDouble = lastTapAt.map { now.timeIntervalSince($0) < 0.35 } ?? false
                        && lastTapPoint.map {
                            hypot($0.x - value.location.x, $0.y - value.location.y) < 40
                        } ?? false
                    lastTapAt = now
                    lastTapPoint = value.location
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    perform {
                        try await store.screenClick(x: Double(endRatio.x),
                                                    y: Double(endRatio.y),
                                                    button: "left",
                                                    isDouble: isDouble)
                    }
                }
            }
    }

    /// 按住 0.55 秒没动就发右键（不用等松手），震一下提示
    private func scheduleLongPress(id: Int, point: CGPoint, size: CGSize) {
        longPressTask?.cancel()
        longPressTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled, id == pressID,
                  pressStartPoint != nil, !pressMoved, stream.isRunning else { return }
            longPressFired = true
            let r = ratio(for: point, in: size)
            lastRatio = r
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            perform {
                try await store.screenClick(x: Double(r.x), y: Double(r.y),
                                            button: "right", isDouble: false)
            }
        }
    }

    // MARK: 状态行

    private var statusRow: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(stream.isRunning ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
            Text(stream.statusText)
                .font(.subheadline).foregroundStyle(.secondary)
            if stream.frameCount > 0 {
                Text("· \(stream.frameCount) 帧")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if let error = stream.errorText {
                Text(error).font(.footnote).foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    // MARK: 键盘输入

    private var keyboardRow: some View {
        HStack(spacing: 10) {
            TextField("输入文字发送到电脑", text: $input)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($inputFocused)
                .onSubmit { sendInput() }
            Button("发送") { sendInput() }
                .buttonStyle(.borderedProminent)
                .disabled(input.isEmpty)
            Button("回车") { sendKey("enter") }
                .buttonStyle(.bordered)
        }
    }

    private func sendInput() {
        let text = input
        guard !text.isEmpty else { return }
        input = ""
        perform {
            try await store.sendWholeText(seq: store.nextTextSeq(),
                                          text: text, enter: false)
        }
    }

    private var keyRow: some View {
        HStack(spacing: 8) {
            keyButton("上滚") { scroll(dy: 3) }
            keyButton("下滚") { scroll(dy: -3) }
            keyButton("Esc") { sendKey("esc") }
            keyButton("Tab") { sendKey("tab") }
            keyButton("退格") { sendKey("backspace") }
            keyButton("Ctrl+C") { sendKey("ctrl+c") }
            keyButton("Ctrl+V") { sendKey("ctrl+v") }
        }
    }

    private func keyButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.primary)
        }
    }

    private func scroll(dy: Int) {
        let r = lastRatio
        perform {
            try await store.screenScroll(x: Double(r.x), y: Double(r.y), dy: dy)
        }
    }

    private func sendKey(_ key: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        perform { try await store.sendTextKey(key) }
    }

    /// 操作失败用 toast 报（画面流本身的错误在状态行显示）
    private func perform(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() }
            catch { store.showToast(error.localizedDescription) }
        }
    }
}
