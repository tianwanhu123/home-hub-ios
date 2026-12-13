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

// MARK: - MJPEG 流解析器
//
// URLSession data delegate 在主队列回调，缓冲只在主线程碰。
// 按 boundary + Content-Length 切帧；没有 Content-Length 时退化为
// 找下一个 boundary 切帧。坏数据（缓冲涨到上限还没切出帧）直接丢弃重同步。

final class RemoteStream: NSObject, ObservableObject, URLSessionDataDelegate {
    @Published var image: UIImage? = nil
    @Published var isRunning = false
    @Published var statusText = "未开始"
    @Published var errorText: String? = nil
    @Published var frameCount = 0

    private var session: URLSession? = nil
    private var task: URLSessionDataTask? = nil
    private var buffer = Data()
    private static let boundary = Data("--hubframe".utf8)
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let nextPart = Data("\r\n--hubframe".utf8)

    func start(_ request: URLRequest) {
        stop()
        buffer.removeAll()
        frameCount = 0
        errorText = nil
        statusText = "连接中…"
        isRunning = true
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20      // 无数据超时，帧流不断就不会触发
        config.timeoutIntervalForResource = 900     // 服务端 600 秒主动断开，这里放宽
        config.waitsForConnectivity = false
        let s = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        session = s
        let t = s.dataTask(with: request)
        task = t
        t.resume()
    }

    func stop() {
        guard isRunning || session != nil else { return }
        isRunning = false
        statusText = "已停止"
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        buffer.removeAll()
    }

    // MARK: URLSessionDataDelegate（主队列回调）

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard dataTask === task else { completionHandler(.cancel); return }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code != 200 {
            isRunning = false
            statusText = "已断开"
            errorText = code == 401 ? "会话失效，请重新配对"
                : code == 501 ? "电脑没有图形桌面，无法看屏"
                : "画面连接失败（HTTP \(code)）"
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        guard dataTask === task, isRunning else { return }
        buffer.append(data)
        if buffer.count > 16 * 1024 * 1024 {
            buffer.removeAll()   // 切不出帧说明数据坏了，丢弃等下一帧 boundary 重同步
            return
        }
        processBuffer()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if session === self.session {
            self.session = nil
            session.finishTasksAndInvalidate()
        }
        guard task === self.task else { return }
        self.task = nil
        guard isRunning else { return }   // 手动停止 / HTTP 错误已处理过
        isRunning = false
        if let error = error {
            if (error as NSError).code == NSURLErrorCancelled { return }
            statusText = "已断开"
            errorText = "画面连接失败：\(error.localizedDescription)"
        } else {
            // 服务端单次连接最长 600 秒，正常结束也走这里
            statusText = "连接已结束，点开始重新连接"
        }
    }

    // MARK: 切帧

    private func processBuffer() {
        while true {
            guard let boundaryRange = buffer.range(of: Self.boundary) else {
                // 还没看到 boundary，只留尾巴防 boundary 被拆在两个包里
                if buffer.count > 64 { buffer = Data(buffer.suffix(16)) }
                return
            }
            if boundaryRange.lowerBound > 0 {
                buffer.removeSubrange(0..<boundaryRange.lowerBound)
                continue
            }
            guard let headerEndRange = buffer.range(of: Self.headerEnd) else {
                if buffer.count > 4096 { buffer.removeAll() }   // 头部异常，丢弃重同步
                return
            }
            let header = String(decoding: buffer[0..<headerEndRange.lowerBound],
                                as: UTF8.self)
            let frameStart = headerEndRange.upperBound
            if let length = contentLength(in: header) {
                guard buffer.count >= frameStart + length else { return }   // 帧还没收全
                let frame = buffer.subdata(in: frameStart..<(frameStart + length))
                var consumed = frameStart + length
                if buffer.count >= consumed + 2,
                   buffer[consumed] == 13, buffer[consumed + 1] == 10 {
                    consumed += 2   // 帧尾 CRLF
                }
                buffer.removeSubrange(0..<consumed)
                emit(frame)
            } else {
                guard let nextRange = buffer.range(of: Self.nextPart,
                                                   in: frameStart..<buffer.count)
                else { return }
                let frame = buffer.subdata(in: frameStart..<nextRange.lowerBound)
                buffer.removeSubrange(0..<nextRange.lowerBound)
                emit(frame)
            }
        }
    }

    private func contentLength(in header: String) -> Int? {
        for line in header.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let value = String(lower.dropFirst("content-length:".count))
                    .trimmingCharacters(in: .whitespaces)
                return Int(value)
            }
        }
        return nil
    }

    private func emit(_ frame: Data) {
        guard let img = UIImage(data: frame) else { return }
        image = img
        frameCount += 1
        if statusText == "连接中…" { statusText = "已连接" }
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
        do {
            let req = try store.screenStreamRequest(fps: preset.fps,
                                                    scale: preset.scale,
                                                    quality: preset.quality)
            stream.start(req)
        } catch {
            store.showToast(error.localizedDescription)
        }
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
