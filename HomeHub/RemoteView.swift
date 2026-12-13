import SwiftUI
import UIKit

// MARK: - 远程桌面（单帧轮询看屏 + 真拖拽/点按/双击/长按右键/双指滚轮/键盘）
// 操作模式 UU 式二选一：触摸模式点哪跳哪；鼠标模式单指滑动相对移
// 虚拟箭头光标（点按左键/长按松手右键/长按后滑动拖拽），@AppStorage 持久化。
//
// 操控电脑的东西全收在这一页（触控 Tab 已删）：画面可单独全屏；
// 电脑键盘（按键网格）/本机键盘（手机输入法打字发送）可切换；
// 媒体控制、电源、电脑截屏、缩小成一行的电脑状态都在画面下方；
// 连接诊断面板保留。手机端提取文字入口不做。
// 操作走画面比例坐标 0-1：按下 /api/screen/down、移动 /api/screen/move、
// 松开 /api/screen/up（字段 x,y,button 同 click）；旧服务端没有这三个
// 接口时自动降级 click/drag。键盘走 /api/text/send 与 /api/text/key，
// 电源走 /api/power，截屏走 /api/screenshot，状态走 /api/system。
//
// 触控为什么不用 SwiftUI DragGesture（旧版「只能看、点不动」根源）：
// 1. isRunning 门控静默吞触摸：流一停（切 Tab/进后台/连续失败）画面还
//    留着最后一帧，看着像能操作，点下去却毫无反应、没任何提示。
// 2. 快速点按竞态：DragGesture(minimumDistance:0) 的 onChanged 可能没
//    来得及触发 onEnded 就来了，pressStartPoint 为 nil 被 guard 吞掉。
// 3. 零反馈：点按只有震动、没有涟漪/光标点/成功提示，低帧率下鼠标
//    动没动根本看不出来，成功了也像没点上；失败 toast 在屏幕顶部一闪。
// 现在改 UIKit touchesBegan/Moved/Ended 桥接：按下即达、多点计数可靠；
// 点画面自动开始连接；涟漪+光标点+操作状态芯片即时反馈；所有操作走
// 串行队列保证 down/move/up 顺序，move 最新值合并防堆积。

enum RemotePreset: String, CaseIterable {
    case wan = "外网"
    case balanced = "均衡"
    case hd = "高清"
    case original = "原画"

    /// 目标帧率（客户端发帧节奏；服务端 frame 接口只收 scale/quality）
    var fps: Int {
        switch self {
        case .wan: return 15
        case .balanced: return 20
        case .hd: return 30
        case .original: return 30
        }
    }
    var scale: Double {
        switch self {
        case .wan: return 0.5
        case .balanced: return 0.75
        case .hd: return 1.0
        case .original: return 1.0
        }
    }
    var quality: Int {
        switch self {
        case .wan: return 55
        case .balanced: return 65
        case .hd: return 80
        case .original: return 92
        }
    }
    /// 延迟太高时建议降到哪一档
    var lower: RemotePreset? {
        switch self {
        case .wan: return nil
        case .balanced: return .wan
        case .hd: return .balanced
        case .original: return .hd
        }
    }
}

// MARK: - 单帧轮询（并行取帧 + ETag）
//
// 节奏按「请求发出时刻」排期而不是等上一帧回来再睡满间隔：RTT 大于帧
// 间隔时允许 2 帧在途（外网档 1 帧，省流量），不堆积、不追帧；序号
// 防旧帧覆盖新帧。画面没变服务端回 204 省流量；204 若耗时已超过帧
// 间隔（服务端长轮询或网络慢），回来立刻再拉，画面变化零等待。

@MainActor
final class RemoteStream: ObservableObject {
    @Published var image: UIImage? = nil
    @Published var isRunning = false
    @Published var statusText = "未开始"
    @Published var errorText: String? = nil
    @Published var frameCount = 0
    @Published var actualFPS: Double = 0     // 最近 1 秒实际更新的画面帧数
    @Published var latencyMs: Int = 0        // 单帧请求 RTT（EMA 平滑）
    @Published var hintText: String? = nil   // 延迟过高时的降档建议
    // 连接诊断（界面常驻显示，黑屏时一眼能看出卡在哪）
    @Published var diagAddress = "未开始"     // 当前走的入口+地址，如「局域网 http://192.168.1.5:8765」
    @Published var diagLastRequest = "还没发过帧请求"  // 最近一次：HTTP 状态码/错误 + 字节
    @Published var diagAttempts = 0          // 已发出的帧请求数
    @Published var diagFails = 0             // 当前连续失败数
    @Published var diagLastRTTMs: Int? = nil // 最近一次请求耗时（原始值，非平滑）
    @Published var diagWaitingSec = 0        // 还没拿到第一帧时已等秒数

    private var task: Task<Void, Never>? = nil
    private var fetchTasks: [UUID: Task<Void, Never>] = [:]
    private var generation = 0
    private var preset: RemotePreset = .hd
    private var startedAt = Date()
    private var etag: String? = nil
    private var seqCounter = 0
    private var appliedSeq = 0
    private var inFlightIDs: Set<UUID> = []
    private var inFlight: Int { inFlightIDs.count }
    private weak var storeRef: HubStore? = nil
    private var endpointOverride: HubEndpoint? = nil  // 连败时轮换局域网/外网
    private var lastRecoveryAt = Date.distantPast     // 上次触发重新发现中枢
    private var lastCompletionAt = Date()             // 看门狗：在途请求全卡死时重置
    private var fails = 0
    private var successCount = 0
    private var nextSlot = Date()
    private var rttEMA: Double? = nil
    private var frameTimes: [Date] = []
    private var attempts = 0
    private var diagHostPort: String? = nil   // 开始时地址的 host:port，切线路后才改诊断地址
    private var diagSessionSuffix = ""
    private var lastDiagSyncAt = Date.distantPast

    func start(store: HubStore, preset: RemotePreset) {
        stop()
        generation += 1
        let gen = generation
        self.preset = preset
        startedAt = Date()
        etag = nil
        seqCounter = 0
        appliedSeq = 0
        inFlightIDs = []
        storeRef = store
        endpointOverride = nil
        lastRecoveryAt = Date.distantPast
        lastCompletionAt = Date()
        fails = 0
        successCount = 0
        rttEMA = nil
        frameTimes = []
        attempts = 0
        frameCount = 0
        actualFPS = 0
        latencyMs = 0
        hintText = nil
        errorText = nil
        // 诊断从第一秒就可见：连哪个地址、会话带没带、等了多久
        let base = store.baseURL?.absoluteString ?? "（地址没填或格式不对）"
        diagSessionSuffix = store.session.isEmpty ? " · 未配对" : " · 已带会话"
        diagAddress = "\(store.currentEndpoint.label) \(base)" + diagSessionSuffix
        diagHostPort = store.baseURL.flatMap { url in
            url.host.map { host in host + (url.port.map { ":\($0)" } ?? "") }
        }
        diagLastRequest = "正在发第一帧请求…"
        diagAttempts = 0
        diagFails = 0
        diagLastRTTMs = nil
        diagWaitingSec = 0
        statusText = "连接中…"
        isRunning = true
        task = Task { [weak self] in
            guard let self else { return }
            await self.runLoop(store: store, preset: preset, gen: gen)
        }
    }

    func stop() {
        generation += 1
        task?.cancel()
        task = nil
        for t in fetchTasks.values { t.cancel() }
        fetchTasks = [:]
        if isRunning { statusText = "已停止" }
        isRunning = false
        hintText = nil
    }

    private func runLoop(store: HubStore, preset: RemotePreset, gen: Int) async {
        let interval = 1.0 / Double(preset.fps)
        let maxInFlight = preset == .wan ? 1 : 2
        nextSlot = Date()
        while !Task.isCancelled, gen == generation {
            let now = Date()
            if inFlight < maxInFlight, now >= nextSlot {
                launchFetch(store: store, preset: preset, gen: gen)
                nextSlot = now.addingTimeInterval(interval)
                continue
            }
            // 看门狗：在途请求超过 15 秒一个都没回来（连接卡死），
            // 取消并清零在途计数，别让 inFlight 占满后永远不再发帧
            if inFlight > 0, Date().timeIntervalSince(lastCompletionAt) > 15 {
                for t in fetchTasks.values { t.cancel() }
                fetchTasks = [:]
                inFlightIDs = []
                lastCompletionAt = Date()
                nextSlot = Date()
                diagLastRequest = "在途请求卡死已重置，重新拉帧"
            }
            // 睡到下一个发帧时刻（最多 10ms 醒一次，204 提前回来能立刻补拉）
            let wait = nextSlot.timeIntervalSince(now)
            let sleepSec = wait > 0 ? min(wait, 0.01) : 0.003
            try? await Task.sleep(nanoseconds: UInt64(sleepSec * 1_000_000_000))
            updateStats()
        }
    }

    private func launchFetch(store: HubStore, preset: RemotePreset, gen: Int) {
        seqCounter += 1
        attempts += 1
        if image == nil { diagAttempts = attempts }   // 连接阶段实时显示，连上后 1 秒同步一次
        let seq = seqCounter
        let sentEtag = etag
        let endpoint = endpointOverride
        let t0 = Date()
        let id = UUID()
        inFlightIDs.insert(id)
        let t = Task { [weak self] in
            do {
                let result = try await store.screenFrame(
                    scale: preset.scale, quality: preset.quality,
                    etag: sentEtag, endpoint: endpoint)
                self?.handleSuccess(id: id, gen: gen, seq: seq, t0: t0,
                                    preset: preset, result: result)
            } catch {
                self?.handleFailure(id: id, gen: gen, t0: t0, error: error)
            }
        }
        fetchTasks[id] = t
    }

    private func handleSuccess(id: UUID, gen: Int, seq: Int, t0: Date,
                               preset: RemotePreset, result: ScreenFrameResult) {
        fetchTasks[id] = nil
        guard gen == generation else { return }
        inFlightIDs.remove(id)
        lastCompletionAt = Date()
        let rtt = Date().timeIntervalSince(t0)
        diagLastRTTMs = Int(rtt * 1000)
        updateDiagAddress(from: result.requestURL)

        guard let data = result.data else {
            // 204 画面没变
            diagLastRequest = "HTTP 204 画面没变 · \(diagLastRTTMs ?? 0) ms"
            if image == nil {
                // 本地还没有画面却收到 204（ETag 对上了但图没存下）：
                // 清掉 ETag 下一帧拿全图，别对着黑屏无限 204
                etag = nil
                diagLastRequest = "HTTP 204 但本地还没有画面，已清缓存重拉全图"
                nextSlot = min(nextSlot, Date())
                return
            }
            fails = 0
            diagFails = 0
            successCount += 1
            rttEMA = rttEMA.map { $0 * 0.7 + rtt * 0.3 } ?? rtt
            let ms = Int((rttEMA ?? rtt) * 1000)
            if ms != latencyMs { latencyMs = ms }
            if statusText != "已连接" { statusText = "已连接" }
            errorText = nil
            // 耗时已超帧间隔就立刻再拉，不等排期
            if rtt >= 1.0 / Double(preset.fps) {
                nextSlot = min(nextSlot, Date())
            }
            return
        }

        guard seq > appliedSeq else { return }   // 旧帧晚到，丢弃防回退
        guard let img = UIImage(data: data) else {
            // 200 却不是图片（代理/网关回了 HTML、数据截断等）：
            // 以前这里静默吞掉、ETag 还照存，之后全是 204，黑屏无报错。
            // 现在按失败处理且不存 ETag，原因直接显示。
            let ctype = result.contentType ?? "无 Content-Type"
            let head = String(data: data.prefix(60), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            handleFailure(id: id, gen: gen, t0: t0, error: ScreenFrameFailure(
                statusCode: 200, requestURL: result.requestURL,
                shortReason: "画面解码失败",
                message: "服务端回了 200 但不是图片（\(result.byteCount) 字节，\(ctype)）"
                    + (head.isEmpty ? "" : "，开头是「\(head)」")
                    + "。多半是地址指向了别的服务/代理页面，检查设置里的中枢地址。",
                isFatal: false), inFlightAlreadyReleased: true)
            return
        }
        appliedSeq = seq
        etag = result.etag
        image = img
        frameCount += 1
        frameTimes.append(Date())
        fails = 0
        diagFails = 0
        successCount += 1
        errorText = nil
        diagLastRequest = "HTTP 200 · \(result.byteCount / 1024) KB · \(diagLastRTTMs ?? 0) ms"
        rttEMA = rttEMA.map { $0 * 0.7 + rtt * 0.3 } ?? rtt
        let ms = Int((rttEMA ?? rtt) * 1000)
        if ms != latencyMs { latencyMs = ms }
        if statusText != "已连接" { statusText = "已连接" }
        updateStats()
    }

    /// 诊断地址以实际命中的请求为准（自动切线路后和开始时显示的可能不同）
    private func updateDiagAddress(from url: String) {
        guard !url.isEmpty, let parsed = URL(string: url),
              let host = parsed.host else { return }
        let port = parsed.port.map { ":\($0)" } ?? ""
        guard "\(host)\(port)" != diagHostPort else { return }
        diagHostPort = "\(host)\(port)"
        let scheme = parsed.scheme ?? "http"
        diagAddress = "已切到 \(scheme)://\(host)\(port)" + diagSessionSuffix
    }

    private func handleFailure(id: UUID, gen: Int, t0: Date, error: Error,
                               inFlightAlreadyReleased: Bool = false) {
        fetchTasks[id] = nil
        guard gen == generation else { return }
        // 先释放在途计数再判取消：旧版取消时直接 return，inFlight 泄漏
        // 占满名额后 runLoop 永远不再发帧（黑屏且无报错）
        if !inFlightAlreadyReleased { inFlightIDs.remove(id) }
        lastCompletionAt = Date()
        // 自己取消的（切 Tab/手动停止/换档位）不算失败、不报错
        if error is CancellationError { return }
        if let urlError = error as? URLError, urlError.code == .cancelled { return }
        fails += 1
        diagFails = fails
        diagLastRTTMs = Int(Date().timeIntervalSince(t0) * 1000)

        let failure = error as? ScreenFrameFailure
        let short = failure?.shortReason ?? "连接失败"
        let message = failure?.message ?? error.localizedDescription
        let codeText = failure?.statusCode.map { "HTTP \($0)" } ?? "无响应"
        // 第一次失败就显示原因，不再等攒满 5 次（以前 errorText 还没人显示）
        diagLastRequest = "\(codeText) \(short) · \(diagLastRTTMs ?? 0) ms"
        errorText = message
        if let url = failure?.requestURL {
            updateDiagAddress(from: url)
        }

        // 永不放弃（旧版连败 5 次/401/501 就停死，是「苹果端不能远程」
        // 的主因：电脑 IP 变了、锁屏、会话过期都会一次判死刑，之后
        // 用户解锁/重配对/回家了画面也不会自己回来）。现在退避重试：
        // 401/501 等慢重试（3 秒），其余 0.5→1→2→3 秒；连败每 3 次
        // 轮换局域网/外网地址；连败满 3 次且距上次 15 秒，触发
        // checkStatus 重新探两个地址+局域网发现（电脑 IP 变了能找回）。
        let delay: Double = failure?.isFatal == true ? 3
            : min(0.5 * pow(2.0, Double(min(fails - 1, 3))), 3)
        statusText = "连不上（\(short)），\(Int(delay)) 秒后第 \(fails + 1) 次重试"
        nextSlot = Date().addingTimeInterval(delay)
        if let store = storeRef {
            if fails % 3 == 0, store.endpointCandidates.count > 1 {
                let current = endpointOverride ?? store.currentEndpoint
                endpointOverride = current.other
                store.activeEndpoint = current.other
                etag = nil   // 换了主机，旧 ETag 作废
                diagAddress = "已切到\(current.other.label) \(store.savedAddress(for: current.other))" + diagSessionSuffix
            }
            if fails >= 3, Date().timeIntervalSince(lastRecoveryAt) > 15 {
                lastRecoveryAt = Date()
                Task { await store.checkStatus() }
            }
        }
    }

    private func updateStats() {
        // 诊断数字 0.5 秒同步一次（请求数/已等秒数），不跟着每帧刷界面
        if Date().timeIntervalSince(lastDiagSyncAt) >= 0.5 {
            lastDiagSyncAt = Date()
            if diagAttempts != attempts { diagAttempts = attempts }
            let waiting = image == nil
                ? Int(Date().timeIntervalSince(startedAt)) : 0
            if diagWaitingSec != waiting { diagWaitingSec = waiting }
        }
        let cutoff = Date().addingTimeInterval(-1)
        frameTimes.removeAll { $0 < cutoff }
        let fps = Double(frameTimes.count)
        if fps != actualFPS { actualFPS = fps }
        // RTT 持续超过 2 倍帧间隔说明这一档跑不动，建议降档（带迟滞防抖）
        guard successCount >= 5,
              Date().timeIntervalSince(startedAt) > 3,
              let ema = rttEMA else { return }
        let interval = 1.0 / Double(preset.fps)
        if ema > interval * 2, preset.lower != nil {
            if hintText == nil { hintText = "延迟较高，这一档可能跑不动" }
        } else if ema < interval * 1.3 {
            if hintText != nil { hintText = nil }
        }
    }
}

// MARK: - 操作串行队列（down/move/up 顺序 + move 合并 + 状态反馈）

@MainActor
final class RemoteOpQueue: ObservableObject {
    @Published var lastAction: String? = nil
    @Published var lastError: String? = nil
    var onError: ((String) -> Void)? = nil

    private var chain: Task<Void, Never>? = nil
    private var pendingMove: (@MainActor () async throws -> Void)? = nil
    private var moveQueued = false

    /// label 非 nil 时成功后显示在画面芯片上；失败报芯片 + toast，不吞错
    func enqueue(_ label: String?,
                 _ work: @escaping @MainActor () async throws -> Void) {
        let prev = chain
        chain = Task { [weak self] in
            await prev?.value
            do {
                try await work()
                if let label {
                    self?.lastAction = label
                    self?.lastError = nil
                }
            } catch {
                let message = error.localizedDescription
                self?.lastError = message
                self?.onError?(message)
            }
        }
    }

    /// 移动只保留最新位置：上一帧 move 还在飞时新位置直接覆盖，不排队堆积；
    /// 排在 down 之后、up 之前，顺序不乱
    func enqueueMove(_ work: @escaping @MainActor () async throws -> Void) {
        pendingMove = work
        guard !moveQueued else { return }
        moveQueued = true
        enqueue(nil) { [weak self] in
            defer { self?.moveQueued = false }
            while let move = self?.pendingMove {
                self?.pendingMove = nil
                try await move()
            }
        }
    }
}

/// down 是否失败（旧服务端无 down 接口时降级 click/drag 用，引用类型跨闭包共享）
final class DownFlag: ObservableObject {
    var failed = false
}

// MARK: - UIKit 触摸桥接（按下即达、多点计数，比 DragGesture 可靠）

struct RemoteTouchEvent {
    enum Phase { case began, moved, ended, cancelled }
    var phase: Phase
    var point: CGPoint       // 所有活动触点的中心
    var activeCount: Int     // 当前还按着的手指数
    var pinchDistance: CGFloat? = nil  // 双指间距（缩放手势用）
}

struct RemoteTouchSurface: UIViewRepresentable {
    var onEvent: (RemoteTouchEvent) -> Void

    func makeUIView(context: Context) -> RemoteTouchUIView {
        let view = RemoteTouchUIView()
        view.onEvent = onEvent
        return view
    }

    func updateUIView(_ uiView: RemoteTouchUIView, context: Context) {
        uiView.onEvent = onEvent
    }
}

final class RemoteTouchUIView: UIView {
    var onEvent: ((RemoteTouchEvent) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        isOpaque = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func centroid(of touches: Set<UITouch>) -> CGPoint {
        guard !touches.isEmpty else { return .zero }
        var sum = CGPoint.zero
        for touch in touches {
            let p = touch.location(in: self)
            sum.x += p.x
            sum.y += p.y
        }
        return CGPoint(x: sum.x / CGFloat(touches.count),
                       y: sum.y / CGFloat(touches.count))
    }

    private func pinchDistance(of touches: Set<UITouch>) -> CGFloat? {
        let pts = touches.map { $0.location(in: self) }
        guard pts.count >= 2 else { return nil }
        return hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y)
    }

    private func activeTouches(_ event: UIEvent?) -> Set<UITouch> {
        Set((event?.allTouches ?? Set<UITouch>()).filter {
            $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
        })
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let active = activeTouches(event)
        onEvent?(RemoteTouchEvent(
            phase: .began,
            point: centroid(of: active.isEmpty ? touches : active),
            activeCount: max(active.count, touches.count),
            pinchDistance: pinchDistance(of: active)))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let active = activeTouches(event)
        guard !active.isEmpty else { return }
        onEvent?(RemoteTouchEvent(phase: .moved,
                                  point: centroid(of: active),
                                  activeCount: active.count,
                                  pinchDistance: pinchDistance(of: active)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let remaining = activeTouches(event)
        onEvent?(RemoteTouchEvent(
            phase: .ended,
            point: remaining.isEmpty ? centroid(of: touches) : centroid(of: remaining),
            activeCount: remaining.count))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        let remaining = activeTouches(event)
        onEvent?(RemoteTouchEvent(
            phase: .cancelled,
            point: remaining.isEmpty ? centroid(of: touches) : centroid(of: remaining),
            activeCount: remaining.count))
    }
}

/// 点击涟漪（按下即扩散淡出，给「点上了」的即时反馈）
private struct Ripple: Identifiable {
    let id = UUID()
    let point: CGPoint
}

private struct RippleView: View {
    let point: CGPoint
    @State private var scale: CGFloat = 0.3
    @State private var opacity: Double = 0.9

    var body: some View {
        Circle()
            .stroke(Color.white, lineWidth: 2)
            .frame(width: 44, height: 44)
            .scaleEffect(scale)
            .opacity(opacity)
            .position(point)
            .allowsHitTesting(false)
            .onAppear {
                withAnimation(.easeOut(duration: 0.45)) {
                    scale = 1.4
                    opacity = 0
                }
            }
    }
}

enum RemoteKeyboardMode: String, CaseIterable {
    case local = "本机键盘"
    case pc = "电脑按键"
}

/// UU 式操作模式：触摸=点哪跳哪（直接触控）；鼠标=触控板相对移动虚拟光标
enum RemotePointerMode: String, CaseIterable {
    case touch = "触摸模式"
    case mouse = "鼠标模式"
}

/// 鼠标模式虚拟箭头光标（尖端在左上角；frame 18x24 时
/// position 后 offset 半宽半高，尖端正对光标比例坐标）
private struct MouseArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let pts: [(CGFloat, CGFloat)] = [
            (0, 0), (0, 0.82), (0.28, 0.62), (0.44, 0.96),
            (0.60, 0.88), (0.45, 0.57), (0.80, 0.57),
        ]
        var path = Path()
        for (i, p) in pts.enumerated() {
            let pt = CGPoint(x: rect.minX + p.0 * rect.width,
                             y: rect.minY + p.1 * rect.height)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }
}

private struct PendingPowerAction {
    let action: String
    let title: String
}

// MARK: - 远程页（UU 远程式布局）
//
// 全屏画面为主：无顶部控制行、无教程文字、Tab 栏隐藏；
// 右边缘小圆点呼出侧边栏（画质/键盘切换/截屏/媒体/电源/诊断/退出）；
// 底部中间放大按钮 1x/1.5x/2x，双指捏合缩放、放大后拖动平移；
// 竖屏底部打字直接展开，横屏点悬浮键盘键调出键盘面板；
// 进页自动连接，点画面也能连，连续失败退避重试+切地址+重新发现，永不停死。

struct RemoteView: View {
    /// 侧边栏「退出远程」回共享页/首页（远程页隐藏 Tab 栏，靠它离开）
    var onExit: () -> Void = {}
    @EnvironmentObject var store: HubStore
    @ObservedObject private var tailscale = TailscaleBridge.shared
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var stream = RemoteStream()
    @StateObject private var ops = RemoteOpQueue()
    @StateObject private var typeEngine = TypeEngine(forceRealtime: true)
    @StateObject private var downFlag = DownFlag()

    @State private var preset: RemotePreset = .hd
    @State private var keyboardMode: RemoteKeyboardMode = .local
    @State private var landscapeKeyboardExpanded = false
    @State private var manualLandscape = false
    @State private var userStopped = false
    @State private var sidebarOpen = false
    @State private var showDiag = false
    // 缩放/平移（UU 式）：按钮 1x/1.5x/2x 切换，双指捏合任意缩放，
    // 放大后单指拖动平移画面（点按仍是点击，长按仍是右键）
    @State private var zoom: CGFloat = 1
    @State private var pan: CGPoint = .zero
    @State private var pinchStartDist: CGFloat? = nil
    @State private var pinchStartZoom: CGFloat = 1
    @State private var pinchActive = false
    @State private var panStart: CGPoint = .zero
    @State private var isPanning = false
    @State private var deferredDown = false  // 放大时按下先不发 down，区分平移/点击
    // 操作模式（UU 式）持久化；鼠标模式虚拟光标比例坐标初始画面中心
    @AppStorage("remote_pointer_mode") private var pointerModeRaw =
        RemotePointerMode.touch.rawValue
    @State private var mouseRatio = CGPoint(x: 0.5, y: 0.5)
    @State private var mouseLastTouchPoint: CGPoint? = nil  // 上一帧手指位置，算相对位移
    @State private var mouseDragStarted = false  // 长按后滑动已在光标处发 down
    @State private var mouseDragStartRatio = CGPoint(x: 0.5, y: 0.5)
    private var mouseMode: Bool {
        pointerModeRaw == RemotePointerMode.mouse.rawValue
    }
    @State private var pendingPower: PendingPowerAction? = nil
    @State private var systemStatus: SystemStatusResponse? = nil
    @State private var systemStatusFailed = false

    // 触摸状态机
    @State private var touchActive = false
    @State private var maxTouchCount = 0
    @State private var pressStartPoint: CGPoint? = nil
    @State private var pressCurrentPoint: CGPoint? = nil
    @State private var cursorPoint: CGPoint? = nil
    @State private var pressMoved = false
    @State private var longPressFired = false
    @State private var downSent = false
    @State private var pressID = 0
    @State private var longPressTask: Task<Void, Never>? = nil
    @State private var lastRatio = CGPoint(x: 0.5, y: 0.5)
    @State private var lastMoveEnqueueAt: Date? = nil
    @State private var lastTapAt: Date? = nil
    @State private var lastTapPoint: CGPoint? = nil
    @State private var twoFingerStart: Date? = nil
    @State private var twoFingerCentroid: CGPoint? = nil
    @State private var twoFingerTravel: CGFloat = 0
    @State private var scrollAccum: CGFloat = 0
    @State private var ripples: [Ripple] = []

    /// 横屏判断加宽度门槛：竖屏键盘弹起时可用高度变小，
    /// 不能误判成横屏把正在用的输入栏收掉
    static func isLandscape(_ size: CGSize) -> Bool {
        size.width > size.height && size.width > 500
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = Self.isLandscape(geo.size)
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 0) {
                    screenArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if !isLandscape {
                        // 竖屏底部打字直接展开
                        bottomBar(isLandscape: false)
                    }
                }
                .ignoresSafeArea(.container, edges: isLandscape ? .all : [])
                if isLandscape && landscapeKeyboardExpanded {
                    // 横屏键盘面板从底部调出，盖在画面下沿
                    VStack(spacing: 0) {
                        Spacer()
                        bottomBar(isLandscape: true)
                    }
                }
                statusChip
                orientationButton
                zoomButton(isLandscape: isLandscape)
                if isLandscape && !landscapeKeyboardExpanded {
                    landscapeKeyboardButton
                }
                sidebarDot
                if sidebarOpen { sidebar(isLandscape: isLandscape) }
                if showDiag { diagOverlay }
            }
            .dismissKeyboardToolbar()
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
            .onAppear {
                let s = store
                ops.onError = { message in s.showToast(message) }
                typeEngine.store = store
                userStopped = false
                if !stream.isRunning, store.isPaired {
                    startStream()   // 进远程页自动连，不用点开始
                }
                Task { await loadSystemStatus() }
            }
            .onChange(of: preset) { _ in
                if stream.isRunning { startStream() }   // 换档位重启流生效
            }
            .onChange(of: store.session) { _ in
                // 在设置里重新配对后回来/会话变化：立刻用新会话重连
                if store.isPaired { userStopped = false; startStream() }
            }
            .onChange(of: tailscale.isRunning) { running in
                // Tailscale 刚登录成功：外网线路通了，立刻重连
                if running, store.isPaired { userStopped = false; startStream() }
            }
            .onChange(of: isLandscape) { landscape in
                if landscape, !typeEngine.composing, typeEngine.text.isEmpty {
                    landscapeKeyboardExpanded = false
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .background {
                    releasePressIfNeeded()
                    stream.stop()
                } else if phase == .active, !stream.isRunning,
                          !userStopped, store.isPaired {
                    startStream()   // 回前台自动重连
                }
            }
            .onDisappear {
                if manualLandscape { setManualLandscape(false) }
                releasePressIfNeeded()
                stream.stop()
                longPressTask?.cancel()
            }
        }
    }

    // MARK: UU 式悬浮件：状态芯片 / 缩放按钮 / 横屏键盘键 / 侧边栏

    /// 左上角小芯片：连接状态+帧率+延迟+帧数，点开诊断详情
    private var statusChip: some View {
        VStack {
            HStack {
                Button { showDiag.toggle() } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(stream.image != nil && stream.errorText == nil
                                  ? Color.green
                                  : stream.isRunning ? Color.orange : Color.red)
                            .frame(width: 8, height: 8)
                        Text(statusChipText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.black.opacity(0.55), in: Capsule())
                }
                Spacer()
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    private var statusChipText: String {
        var parts = [stream.statusText]
        if stream.image != nil {
            parts.append("\(Int(stream.actualFPS.rounded())) fps")
            if stream.latencyMs > 0 { parts.append("\(stream.latencyMs) ms") }
            parts.append("\(stream.frameCount) 帧")
        }
        return parts.joined(separator: " · ")
    }

    /// UU 式小方框：点一下手动横屏放大，再点回竖屏；不靠转动手机。
    private var orientationButton: some View {
        VStack {
            HStack(spacing: 8) {
                Spacer()
                modeButton
                Button {
                    setManualLandscape(!manualLandscape)
                } label: {
                    Image(systemName: manualLandscape
                          ? "arrow.down.right.and.arrow.up.left"
                          : "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.black.opacity(0.55),
                                    in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(0.35), lineWidth: 1))
                }
                .accessibilityLabel(manualLandscape ? "切回竖屏" : "横屏放大")
            }
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    /// UU 式模式小按钮（横屏小方框旁）：触摸/鼠标模式切换
    private var modeButton: some View {
        Button {
            setPointerMode(mouseMode ? .touch : .mouse)
        } label: {
            Image(systemName: mouseMode ? "cursorarrow" : "hand.tap")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Color.black.opacity(0.55),
                            in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.white.opacity(0.35), lineWidth: 1))
        }
        .accessibilityLabel(mouseMode ? "当前鼠标模式，点切换触摸模式"
                                      : "当前触摸模式，点切换鼠标模式")
    }

    private func setPointerMode(_ mode: RemotePointerMode) {
        guard pointerModeRaw != mode.rawValue else { return }
        releasePressIfNeeded()   // 切换前松开可能按住的键，防电脑端卡键
        pointerModeRaw = mode.rawValue
        if mode == .mouse { lastRatio = mouseRatio }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        store.showToast(mode == .mouse
                        ? "鼠标模式：滑动移光标，点按左键，长按右键"
                        : "触摸模式：点哪跳哪")
    }

    private func setManualLandscape(_ enabled: Bool) {
        manualLandscape = enabled
        if !enabled { landscapeKeyboardExpanded = false }
        zoom = 1
        pan = .zero
        OrientationLock.shared.setLandscape(enabled)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// 底部中间放大按钮：1x → 1.5x → 2x 循环
    private func zoomButton(isLandscape: Bool) -> some View {
        VStack {
            Spacer()
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if zoom < 1.25 { zoom = 1.5 }
                    else if zoom < 1.75 { zoom = 2 }
                    else { zoom = 1; pan = .zero }
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } label: {
                Label(zoomLabel, systemImage: "magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color.black.opacity(0.55), in: Capsule())
            }
            .accessibilityLabel("放大画面，当前 \(zoomLabel)")
        }
        .padding(.bottom, isLandscape ? 16 : 122)
    }

    private var zoomLabel: String {
        zoom == 1 ? "1x" : String(format: "%.1fx", Double(zoom))
    }

    private var landscapeKeyboardButton: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Button {
                    keyboardMode = .local
                    landscapeKeyboardExpanded = true
                    typeEngine.focus()
                } label: {
                    Image(systemName: "keyboard.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .padding(12)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
                .accessibilityLabel("调出键盘")
            }
        }
        .padding(16)
    }

    /// 右边缘中间小圆点（UU 式）：平时只露这一点，点呼出侧边栏
    private var sidebarDot: some View {
        HStack {
            Spacer()
            Button {
                withAnimation(.easeInOut(duration: 0.22)) { sidebarOpen.toggle() }
                // 打开侧边栏时刷新电脑状态，别看进页时的旧数据
                if sidebarOpen { Task { await loadSystemStatus() } }
            } label: {
                Capsule()
                    .fill(Color.white.opacity(0.75))
                    .frame(width: 6, height: 52)
                    .shadow(radius: 3)
                    .padding(.vertical, 14).padding(.leading, 14)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(sidebarOpen ? "收起侧边栏" : "打开侧边栏")
        }
    }

    private func sidebar(isLandscape: Bool) -> some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.22)) { sidebarOpen = false }
                }
            HStack {
                Spacer()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        sidebarSection("连接") {
                            Text(statusChipText)
                                .font(.caption).foregroundStyle(.white)
                            HStack(spacing: 8) {
                                Button(stream.isRunning ? "停止" : "连接") {
                                    if stream.isRunning {
                                        userStopped = true
                                        releasePressIfNeeded()
                                        stream.stop()
                                    } else {
                                        userStopped = false
                                        startStream()
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(stream.isRunning ? .red : .accentColor)
                                Button("重新连接") {
                                    userStopped = false
                                    startStream()
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        sidebarSection("画质") {
                            LazyVGrid(columns: [GridItem(.flexible()),
                                                GridItem(.flexible())],
                                      spacing: 8) {
                                ForEach(RemotePreset.allCases, id: \.self) { p in
                                    Button(p.rawValue) { preset = p }
                                        .font(.subheadline.weight(
                                            preset == p ? .bold : .regular))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(preset == p
                                            ? Color.accentColor
                                            : Color.white.opacity(0.14),
                                            in: RoundedRectangle(cornerRadius: 10))
                                        .foregroundStyle(.white)
                                }
                            }
                            if let hint = stream.hintText, let lower = preset.lower {
                                Button("\(hint)，切到\(lower.rawValue)") {
                                    preset = lower
                                }
                                .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        sidebarSection("方向") {
                            HStack(spacing: 8) {
                                sidebarToggle("竖屏", on: !manualLandscape) {
                                    setManualLandscape(false)
                                }
                                sidebarToggle("横屏放大", on: manualLandscape) {
                                    setManualLandscape(true)
                                }
                            }
                        }
                        sidebarSection("操作模式") {
                            HStack(spacing: 8) {
                                sidebarToggle("触摸模式", on: !mouseMode) {
                                    setPointerMode(.touch)
                                }
                                sidebarToggle("鼠标模式", on: mouseMode) {
                                    setPointerMode(.mouse)
                                }
                            }
                        }
                        sidebarSection("键盘") {
                            HStack(spacing: 8) {
                                sidebarToggle("本机键盘", on: keyboardMode == .local) {
                                    keyboardMode = .local
                                    if isLandscape {
                                        landscapeKeyboardExpanded = true
                                    }
                                    // 收起侧边栏露出底部打字栏，直接打字
                                    withAnimation(.easeInOut(duration: 0.22)) {
                                        sidebarOpen = false
                                    }
                                    typeEngine.focus()
                                }
                                sidebarToggle("电脑按键", on: keyboardMode == .pc) {
                                    keyboardMode = .pc
                                    if isLandscape {
                                        landscapeKeyboardExpanded = true
                                    }
                                    withAnimation(.easeInOut(duration: 0.22)) {
                                        sidebarOpen = false
                                    }
                                    typeEngine.dismissKeyboard()
                                }
                            }
                        }
                        sidebarSection("媒体") { mediaRow }
                        sidebarSection("电源与截屏") { powerScreenshotRow }
                        sidebarSection("电脑状态") {
                            HStack(spacing: 6) {
                                Text(computerStatusText)
                                    .font(.caption).foregroundStyle(.white)
                                    .lineLimit(2)
                                Spacer()
                                Button {
                                    Task { await loadSystemStatus() }
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.caption).foregroundStyle(.white)
                                }
                                .accessibilityLabel("刷新电脑状态")
                            }
                        }
                        sidebarSection("诊断") { diagPanel }
                        Text(mouseMode
                             ? "鼠标模式：单指滑动移光标 · 点按左键 · 连点双击 · 长按松手右键 · 长按后滑动拖拽 · 双指点按右键 · 双指滑动滚轮 · 双指捏合缩放"
                             : "触摸模式：点按左键 · 连点双击 · 长按/双指点按右键 · 滑动拖拽 · 双指滑动滚轮 · 双指捏合缩放，放大后拖动平移")
                            .font(.caption2).foregroundStyle(.gray)
                        Button(role: .destructive) {
                            sidebarOpen = false
                            setManualLandscape(false)
                            onExit()
                        } label: {
                            Label("退出远程", systemImage: "xmark.circle.fill")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(14)
                }
                .frame(width: 262)
                .background(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
            }
        }
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    private func sidebarSection<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.caption.weight(.semibold)).foregroundStyle(.gray)
            content()
        }
    }

    private func sidebarToggle(_ title: String, on: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.subheadline.weight(on ? .bold : .regular))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(on ? Color.accentColor : Color.white.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(.white)
    }

    private var diagOverlay: some View {
        VStack {
            Spacer()
            diagPanel
                .padding(.horizontal, 12)
                .padding(.bottom, 64)
        }
        .onTapGesture { showDiag = false }
    }

    private func startStream() {
        stream.start(store: store, preset: preset)
    }

    /// 没在看屏时点画面/按键：自动开始连接，绝不静默无反应
    private func ensureRunning() {
        guard !stream.isRunning else { return }
        userStopped = false
        startStream()
        store.showToast("已自动开始连接画面")
    }

    // MARK: 画面区

    private var screenArea: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let img = stream.image {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(zoom)
                        .offset(x: pan.x, y: pan.y)
                } else {
                    // 黑屏必须说清为什么：错误原文 + 连的地址 + 等了多久/第几次请求
                    VStack(spacing: 8) {
                        Image(systemName: stream.errorText == nil
                              ? "display" : "exclamationmark.triangle.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(stream.errorText == nil ? Color.gray : Color.orange)
                        if !store.isPaired {
                            Text("还没登录：去「设置」登录账号，或填中枢地址和配对码")
                                .font(.subheadline).foregroundStyle(.gray)
                                .multilineTextAlignment(.center)
                        } else if let error = stream.errorText {
                            Text(error)
                                .font(.subheadline).foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                            Text(stream.isRunning
                                 ? "正在自动重试（已连败 \(stream.diagFails) 次，会自动切地址/重新找中枢）…"
                                 : "点画面重新连接")
                                .font(.footnote).foregroundStyle(.gray)
                                .multilineTextAlignment(.center)
                        } else {
                            Text(stream.isRunning ? "正在连接电脑画面…"
                                                  : "点这里自动开始，看电脑屏幕")
                                .font(.subheadline).foregroundStyle(.gray)
                            if stream.isRunning {
                                Text("已等 \(stream.diagWaitingSec) 秒 · 第 \(stream.diagAttempts) 次请求")
                                    .font(.footnote).foregroundStyle(.gray)
                            }
                        }
                        Text(stream.diagAddress)
                            .font(.caption).foregroundStyle(.gray)
                            .multilineTextAlignment(.center)
                        Text("最近帧请求：\(stream.diagLastRequest) · 共 \(stream.diagAttempts) 次 · 已收到 \(stream.frameCount) 帧")
                            .font(.caption).foregroundStyle(.gray)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 24)
                }
                dragOverlay()
                feedbackOverlay(size: geo.size)
                RemoteTouchSurface { event in
                    handleTouch(event, size: geo.size)
                }
                .frame(width: geo.size.width, height: geo.size.height)
                actionChip
            }
            .clipped()
        }
    }

    @ViewBuilder
    private func dragOverlay() -> some View {
        if !mouseMode, pressMoved, let start = pressStartPoint,
           let current = pressCurrentPoint {
            Path { path in
                path.move(to: start)
                path.addLine(to: current)
            }
            .stroke(Color.accentColor, lineWidth: 2)
            .allowsHitTesting(false)
        }
    }

    /// 光标 + 点击涟漪（不挡触摸）：鼠标模式箭头常驻画面，
    /// 触摸模式保持原来的光标点
    private func feedbackOverlay(size: CGSize) -> some View {
        ZStack {
            if mouseMode, stream.image != nil {
                MouseArrowShape()
                    .fill(Color.white)
                    .overlay(MouseArrowShape()
                        .stroke(Color.black, lineWidth: 1.2))
                    .frame(width: 18, height: 24)
                    .shadow(radius: 2)
                    .position(point(forRatio: mouseRatio, in: size))
                    .offset(x: 9, y: 12)   // 尖端对准光标比例坐标
            } else if let cursor = cursorPoint {
                Circle()
                    .stroke(Color.white, lineWidth: 1.5)
                    .background(Circle().fill(Color.accentColor.opacity(0.85)))
                    .frame(width: 16, height: 16)
                    .shadow(radius: 3)
                    .position(cursor)
            }
            ForEach(ripples) { ripple in
                RippleView(point: ripple.point)
            }
        }
        .allowsHitTesting(false)
    }

    /// 最近一次操作结果芯片（成功绿字/失败红字，贴在画面左下角）
    private var actionChip: some View {
        VStack {
            Spacer()
            HStack {
                if let error = ops.lastError {
                    chipText(error, color: .red)
                } else if let action = ops.lastAction {
                    chipText(action, color: .green)
                }
                Spacer()
            }
        }
        .padding(10)
        .allowsHitTesting(false)
    }

    private func chipText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .lineLimit(1)
    }

    private func addRipple(at point: CGPoint) {
        let ripple = Ripple(point: point)
        ripples.append(ripple)
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            ripples.removeAll { $0.id == ripple.id }
        }
    }

    private func clampPan(_ p: CGPoint, size: CGSize) -> CGPoint {
        let maxX = size.width * (zoom - 1) / 2 + 40
        let maxY = size.height * (zoom - 1) / 2 + 40
        return CGPoint(x: min(maxX, max(-maxX, p.x)),
                       y: min(maxY, max(-maxY, p.y)))
    }

    /// scaledToFit 后画面在容器里的显示矩形（扣黑边，未含 zoom/pan）
    private func displayedImageRect(in size: CGSize) -> CGRect {
        let imgSize = stream.image?.size ?? CGSize(width: 16, height: 9)
        guard imgSize.width > 0, imgSize.height > 0,
              size.width > 0, size.height > 0 else {
            return CGRect(x: 0, y: 0, width: max(size.width, 1),
                          height: max(size.height, 1))
        }
        let scale = min(size.width / imgSize.width,
                        size.height / imgSize.height)
        let dispW = imgSize.width * scale
        let dispH = imgSize.height * scale
        return CGRect(x: (size.width - dispW) / 2,
                      y: (size.height - dispH) / 2,
                      width: dispW, height: dispH)
    }

    /// 容器坐标 → 画面比例坐标（逆缩放/平移 + 扣掉 scaledToFit 黑边），夹到 0-1
    private func ratio(for point: CGPoint, in size: CGSize) -> CGPoint {
        guard size.width > 0, size.height > 0 else {
            return CGPoint(x: 0.5, y: 0.5)
        }
        // 先逆缩放/平移（画面以容器中心为锚 scaleEffect(zoom)+offset(pan)）
        let cx = size.width / 2, cy = size.height / 2
        let ux = cx + (point.x - cx - pan.x) / zoom
        let uy = cy + (point.y - cy - pan.y) / zoom
        let rect = displayedImageRect(in: size)
        return CGPoint(x: min(1, max(0, (ux - rect.minX) / rect.width)),
                       y: min(1, max(0, (uy - rect.minY) / rect.height)))
    }

    /// 画面比例坐标 → 容器坐标（ratio 的逆函数，含黑边+zoom/pan；
    /// 鼠标模式箭头光标定位用，放大/平移后仍贴在画面内容上）
    private func point(forRatio ratio: CGPoint, in size: CGSize) -> CGPoint {
        let rect = displayedImageRect(in: size)
        let ux = rect.minX + ratio.x * rect.width
        let uy = rect.minY + ratio.y * rect.height
        let cx = size.width / 2, cy = size.height / 2
        return CGPoint(x: cx + (ux - cx) * zoom + pan.x,
                       y: cy + (uy - cy) * zoom + pan.y)
    }

    // MARK: 触摸状态机

    private func handleTouch(_ event: RemoteTouchEvent, size: CGSize) {
        switch event.phase {
        case .began:
            if !touchActive {
                if event.activeCount >= 2 {
                    beginTwoFinger(point: event.point, size: size, hadDown: false, pinch: event.pinchDistance)
                } else {
                    beginSingle(point: event.point, size: size)
                }
            } else if event.activeCount >= 2, maxTouchCount < 2 {
                beginTwoFinger(point: event.point, size: size, hadDown: downSent, pinch: event.pinchDistance)
            }
        case .moved:
            guard touchActive else { return }
            if maxTouchCount >= 2 {
                twoFingerMoved(point: event.point, size: size, pinch: event.pinchDistance)
            } else {
                singleMoved(point: event.point, size: size)
            }
        case .ended, .cancelled:
            guard touchActive else { return }
            if event.activeCount > 0 {
                // 还有手指按着：更新双指基准防跳变，等全部抬起再结算
                twoFingerCentroid = event.point
                pressCurrentPoint = event.point
                cursorPoint = mouseMode
                    ? self.point(forRatio: mouseRatio, in: size)
                    : event.point
                return
            }
            finishTouch(point: event.point, size: size,
                        cancelled: event.phase == .cancelled)
        }
    }

    private func beginSingle(point: CGPoint, size: CGSize) {
        ensureRunning()
        // 还没画面时点按只负责（重）连接，不往电脑发鼠标按下
        guard stream.image != nil else { return }
        touchActive = true
        maxTouchCount = 1
        pressStartPoint = point
        pressCurrentPoint = point
        cursorPoint = mouseMode ? self.point(forRatio: mouseRatio, in: size)
                                : point
        pressMoved = false
        longPressFired = false
        downFlag.failed = false
        pressID += 1
        addRipple(at: cursorPoint ?? point)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        scheduleLongPress(id: pressID, point: point, size: size)

        if mouseMode {
            // 鼠标模式（UU 触控板）：按下不发 down、不跳光标，
            // 滑动相对移光标、松手才结算；放大时 deferredDown
            // 平移逻辑不适用，单指照样移光标（捏合缩放保留）
            deferredDown = false
            downSent = false
            isPanning = false
            mouseLastTouchPoint = point
            lastRatio = mouseRatio
            return
        }
        panStart = pan
        isPanning = false
        // 放大时先不发 down：拖动是平移画面，松手没动才补点击
        deferredDown = zoom > 1.01
        if deferredDown { downSent = false; return }
        // 真按下：立刻发 down，拖窗口/按住不放都跟手
        let r = ratio(for: point, in: size)
        lastRatio = r
        downSent = true
        let s = store
        let flag = downFlag
        let x = Double(r.x), y = Double(r.y)
        ops.enqueue(nil) {
            do {
                try await s.screenDown(x: x, y: y, button: "left")
            } catch {
                flag.failed = true   // 旧服务端无 down 接口：松手时降级 click/drag
            }
        }
    }

    private func singleMoved(point: CGPoint, size: CGSize) {
        pressCurrentPoint = point
        if mouseMode { mouseMoved(point: point, size: size); return }
        cursorPoint = point
        guard !longPressFired else { return }   // 右键已发，不再拖
        if !pressMoved, let start = pressStartPoint,
           hypot(point.x - start.x, point.y - start.y) > 8 {
            pressMoved = true
            longPressTask?.cancel()   // 动了就是拖拽，不再判长按
        }
        guard pressMoved else { return }
        if deferredDown, let start = pressStartPoint {
            // 放大拖动 = 平移画面，不发鼠标移动
            isPanning = true
            pan = clampPan(CGPoint(x: panStart.x + point.x - start.x,
                                   y: panStart.y + point.y - start.y),
                           size: size)
            return
        }
        let r = ratio(for: point, in: size)
        lastRatio = r
        // 节流约 60 次/秒发 move，队列里只保留最新位置
        let now = Date()
        if let last = lastMoveEnqueueAt, now.timeIntervalSince(last) < 0.016 {
            return
        }
        lastMoveEnqueueAt = now
        let s = store
        let flag = downFlag
        let x = Double(r.x), y = Double(r.y)
        ops.enqueueMove {
            guard !flag.failed else { return }
            try? await s.screenMove(x: x, y: y, button: "left")
        }
    }

    /// 鼠标模式单指滑动：相对位移 ×1.6 灵敏度移虚拟光标，节流发 move；
    /// 长按已触发后再滑动 = 按住拖拽（先在光标处 down，再 move，松手 up）
    private func mouseMoved(point: CGPoint, size: CGSize) {
        let last = mouseLastTouchPoint ?? point
        mouseLastTouchPoint = point
        let dx = point.x - last.x
        let dy = point.y - last.y
        if !pressMoved, let start = pressStartPoint,
           hypot(point.x - start.x, point.y - start.y) > 8 {
            pressMoved = true
            // 动了是移光标，不再判长按；已长按则转拖拽，不取消
            if !longPressFired { longPressTask?.cancel() }
        }
        if longPressFired, pressMoved, !mouseDragStarted {
            mouseDragStarted = true
            mouseDragStartRatio = mouseRatio
            downSent = true
            downFlag.failed = false
            let s = store
            let flag = downFlag
            let x = Double(mouseRatio.x), y = Double(mouseRatio.y)
            ops.enqueue(nil) {
                do {
                    try await s.screenDown(x: x, y: y, button: "left")
                } catch {
                    flag.failed = true   // 旧服务端无 down：松手降级 drag
                }
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        guard dx != 0 || dy != 0 else { return }
        // 手指点位移换算比例位移：除以放大后的画面显示尺寸，
        // 放大时视觉速度不变、光标仍贴画面内容
        let rect = displayedImageRect(in: size)
        let dispW = max(rect.width * zoom, 1)
        let dispH = max(rect.height * zoom, 1)
        let sensitivity: CGFloat = 1.6
        mouseRatio = CGPoint(
            x: min(1, max(0, mouseRatio.x + dx * sensitivity / dispW)),
            y: min(1, max(0, mouseRatio.y + dy * sensitivity / dispH)))
        lastRatio = mouseRatio
        cursorPoint = self.point(forRatio: mouseRatio, in: size)
        // 节流约 60 次/秒，队列只保留最新位置；普通移光标与拖拽
        // 都传 button=left（与现有 singleMoved 约定一致，未 down
        // 时服务端只移鼠标不产生按下），不新造接口
        let now = Date()
        if let lastAt = lastMoveEnqueueAt,
           now.timeIntervalSince(lastAt) < 0.016 {
            return
        }
        lastMoveEnqueueAt = now
        enqueueMouseMove()
    }

    private func enqueueMouseMove() {
        let s = store
        let flag = downFlag
        let dragging = mouseDragStarted
        let x = Double(mouseRatio.x), y = Double(mouseRatio.y)
        ops.enqueueMove {
            if dragging, flag.failed { return }  // down 失败等松手 drag 降级
            try? await s.screenMove(x: x, y: y, button: "left")
        }
    }

    private func beginTwoFinger(point: CGPoint, size: CGSize, hadDown: Bool,
                                pinch: CGFloat?) {
        ensureRunning()
        touchActive = true
        maxTouchCount = 2
        pinchStartDist = pinch
        pinchStartZoom = zoom
        pinchActive = false
        longPressTask?.cancel()
        twoFingerStart = Date()
        twoFingerCentroid = point
        twoFingerTravel = 0
        scrollAccum = 0
        pressCurrentPoint = point
        cursorPoint = mouseMode ? self.point(forRatio: mouseRatio, in: size)
                                : point
        addRipple(at: cursorPoint ?? point)
        mouseLastTouchPoint = nil
        if hadDown, mouseMode || !longPressFired {
            // 第二根手指落下：先松开左键，取消单指拖拽，转双指模式
            // （鼠标模式拖拽是长按后滑动，longPressFired 也要松键）
            downSent = false
            mouseDragStarted = false
            let r = mouseMode ? mouseRatio : ratio(for: point, in: size)
            let s = store
            let flag = downFlag
            let x = Double(r.x), y = Double(r.y)
            ops.enqueue(nil) {
                guard !flag.failed else { return }
                try? await s.screenUp(x: x, y: y, button: "left")
            }
        }
    }

    private func twoFingerMoved(point: CGPoint, size: CGSize, pinch: CGFloat?) {
        pressCurrentPoint = point
        cursorPoint = mouseMode ? self.point(forRatio: mouseRatio, in: size)
                                : point
        guard let last = twoFingerCentroid else {
            twoFingerCentroid = point
            return
        }
        let dx = point.x - last.x
        let dy = point.y - last.y
        twoFingerCentroid = point
        // 双指间距明显变化 = 捏合缩放（盖过滚轮/右键判定）
        if let pinch, let startDist = pinchStartDist, startDist > 10 {
            let ratioChange = pinch / startDist
            if pinchActive || ratioChange < 0.92 || ratioChange > 1.08 {
                pinchActive = true
                zoom = min(3, max(1, pinchStartZoom * ratioChange))
                if zoom <= 1.01 { zoom = 1; pan = .zero }
                else {
                    pan = clampPan(CGPoint(x: pan.x + dx, y: pan.y + dy),
                                   size: size)
                }
                return
            }
        }
        if pinchActive { return }
        twoFingerTravel += abs(dx) + abs(dy)
        scrollAccum += dy
        // 鼠标模式滚轮发在虚拟光标处，触摸模式发在手指处
        let r = mouseMode ? mouseRatio : ratio(for: point, in: size)
        lastRatio = r
        // 双指上滑 = 滚轮向下（dy 负），下滑 = 滚轮向上，与按钮约定一致
        while scrollAccum <= -30 {
            scrollAccum += 30
            enqueueScroll(dy: -3, ratio: r, label: "滚轮下")
        }
        while scrollAccum >= 30 {
            scrollAccum -= 30
            enqueueScroll(dy: 3, ratio: r, label: "滚轮上")
        }
    }

    private func finishTouch(point: CGPoint, size: CGSize, cancelled: Bool) {
        longPressTask?.cancel()
        let wasTwoFinger = maxTouchCount >= 2
        let wasMoved = pressMoved
        let wasLongPress = longPressFired
        let startPoint = pressStartPoint ?? point
        defer {
            touchActive = false
            maxTouchCount = 0
            pressStartPoint = nil
            pressCurrentPoint = nil
            pressMoved = false
            longPressFired = false
            downSent = false
            twoFingerStart = nil
            twoFingerCentroid = nil
            mouseDragStarted = false
            mouseLastTouchPoint = nil
        }
        // 鼠标模式结算坐标是虚拟光标（双指点按右键也在光标处），
        // 不是手指位置
        let endRatio = mouseMode ? mouseRatio : ratio(for: point, in: size)
        cursorPoint = mouseMode ? self.point(forRatio: mouseRatio, in: size)
                                : point
        lastRatio = endRatio
        let s = store
        let flag = downFlag
        let ex = Double(endRatio.x), ey = Double(endRatio.y)

        if wasTwoFinger {
            // 捏合缩放结束，不补右键
            if pinchActive { pinchActive = false; return }
            // 双指轻点 = 右键
            if !cancelled, let start = twoFingerStart,
               Date().timeIntervalSince(start) < 0.35, twoFingerTravel < 12 {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                addRipple(at: cursorPoint ?? point)
                ops.enqueue("已右键") {
                    try await s.screenClick(x: ex, y: ey, button: "right",
                                            isDouble: false)
                }
            }
            return
        }

        if mouseMode {
            finishMouseTouch(point: point, size: size, cancelled: cancelled,
                             wasMoved: wasMoved, wasLongPress: wasLongPress)
            return
        }
        if wasLongPress { return }   // 右键已在长按到时发出，松手不再补
        if isPanning { isPanning = false; deferredDown = false; return }

        if cancelled {
            if downSent {
                ops.enqueue(nil) {
                    guard !flag.failed else { return }
                    try? await s.screenUp(x: ex, y: ey, button: "left")
                }
            }
            return
        }

        if wasMoved {
            let startRatio = ratio(for: startPoint, in: size)
            let sx = Double(startRatio.x), sy = Double(startRatio.y)
            ops.enqueue("已拖拽") {
                if flag.failed {
                    try await s.screenDrag(x1: sx, y1: sy, x2: ex, y2: ey)
                } else {
                    try? await s.screenMove(x: ex, y: ey, button: "left")
                    try await s.screenUp(x: ex, y: ey, button: "left")
                }
            }
        } else {
            // 连点两下 = 两组 down/up，电脑端自然识别双击；
            // 降级 click 时带 double 标记
            let now = Date()
            let isDouble = (lastTapAt.map { now.timeIntervalSince($0) < 0.35 } ?? false)
                && (lastTapPoint.map {
                    hypot($0.x - point.x, $0.y - point.y) < 40
                } ?? false)
            lastTapAt = now
            lastTapPoint = point
            let wasDeferred = deferredDown
            deferredDown = false
            ops.enqueue(isDouble ? "已双击" : "已点击") {
                if wasDeferred {
                    // 放大时按下没发 down，点按直接补 click
                    try await s.screenClick(x: ex, y: ey, button: "left",
                                            isDouble: isDouble)
                } else if flag.failed {
                    try await s.screenClick(x: ex, y: ey, button: "left",
                                            isDouble: isDouble)
                } else {
                    try await s.screenUp(x: ex, y: ey, button: "left")
                }
            }
        }
    }

    /// 鼠标模式松手结算（坐标全在虚拟光标处）：长按后滑动拖拽松键 /
    /// 长按没滑右键 / 点按左键（连点双击）/ 移过光标补最后一帧 move
    private func finishMouseTouch(point: CGPoint, size: CGSize,
                                  cancelled: Bool, wasMoved: Bool,
                                  wasLongPress: Bool) {
        let s = store
        let flag = downFlag
        let ex = Double(mouseRatio.x), ey = Double(mouseRatio.y)
        if mouseDragStarted {
            let sx = Double(mouseDragStartRatio.x)
            let sy = Double(mouseDragStartRatio.y)
            ops.enqueue(cancelled ? nil : "已拖拽") {
                if flag.failed {
                    if !cancelled {
                        try await s.screenDrag(x1: sx, y1: sy, x2: ex, y2: ey)
                    }
                } else {
                    try? await s.screenMove(x: ex, y: ey, button: "left")
                    try await s.screenUp(x: ex, y: ey, button: "left")
                }
            }
            return
        }
        if cancelled { return }
        if wasLongPress {
            addRipple(at: self.point(forRatio: mouseRatio, in: size))
            ops.enqueue("已右键") {
                try await s.screenClick(x: ex, y: ey, button: "right",
                                        isDouble: false)
            }
            return
        }
        if wasMoved {
            enqueueMouseMove()   // 节流可能吞了最后一帧，补发停准光标
            return
        }
        // 点按 = 光标处左键；连点两下（0.35 秒内、手指位置接近）= 双击
        let now = Date()
        let isDouble = (lastTapAt.map { now.timeIntervalSince($0) < 0.35 } ?? false)
            && (lastTapPoint.map {
                hypot($0.x - point.x, $0.y - point.y) < 40
            } ?? false)
        lastTapAt = now
        lastTapPoint = point
        addRipple(at: self.point(forRatio: mouseRatio, in: size))
        ops.enqueue(isDouble ? "已双击" : "已点击") {
            try await s.screenClick(x: ex, y: ey, button: "left",
                                    isDouble: isDouble)
        }
    }

    /// 按住 0.55 秒没动就发右键（不用等松手）：先松左键再右键，震一下提示
    private func scheduleLongPress(id: Int, point: CGPoint, size: CGSize) {
        longPressTask?.cancel()
        longPressTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled, id == pressID,
                  touchActive, maxTouchCount == 1, !pressMoved else { return }
            if mouseMode {
                // 鼠标模式长按先不发右键：松手没滑才是光标处右键，
                // 长按后滑动转按住拖拽（mouseMoved 里 down）
                longPressFired = true
                addRipple(at: self.point(forRatio: mouseRatio, in: size))
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                return
            }
            longPressFired = true
            downSent = false
            let r = ratio(for: point, in: size)
            lastRatio = r
            addRipple(at: point)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            let s = store
            let flag = downFlag
            let x = Double(r.x), y = Double(r.y)
            let needUp = !deferredDown
            ops.enqueue("已右键") {
                if needUp, !flag.failed {
                    try? await s.screenUp(x: x, y: y, button: "left")
                }
                try await s.screenClick(x: x, y: y, button: "right",
                                        isDouble: false)
            }
        }
    }

    /// 切 Tab/进后台/手动停止时若还按着鼠标，先松开防电脑端卡键
    private func releasePressIfNeeded() {
        longPressTask?.cancel()
        // 鼠标模式拖拽中 downSent 为真且 lastRatio 已同步 mouseRatio，
        // 切后台/切模式在此松键防卡键（longPressFired 不挡鼠标拖拽）
        guard touchActive, downSent, mouseMode || !longPressFired else {
            touchActive = false
            maxTouchCount = 0
            mouseDragStarted = false
            mouseLastTouchPoint = nil
            return
        }
        let r = lastRatio
        let s = store
        let flag = downFlag
        let x = Double(r.x), y = Double(r.y)
        ops.enqueue(nil) {
            guard !flag.failed else { return }
            try? await s.screenUp(x: x, y: y, button: "left")
        }
        touchActive = false
        maxTouchCount = 0
        downSent = false
        pressStartPoint = nil
        pressCurrentPoint = nil
        pressMoved = false
        mouseDragStarted = false
        mouseLastTouchPoint = nil
    }

    // MARK: 状态行

    /// 连接诊断面板：地址、最近一次帧请求状态、帧数、RTT 常驻可见，
    /// 出问题时截图这一块就能定位（401/501/超时/连不上各有说法）
    private var diagPanel: some View {
        VStack(alignment: .leading, spacing: 2) {
            diagLine("地址", stream.diagAddress)
            diagLine("最近帧请求", stream.diagLastRequest)
            diagLine("帧数", "\(stream.frameCount) 帧 · 共发 \(stream.diagAttempts) 次请求"
                     + (stream.diagFails > 0 ? " · 连败 \(stream.diagFails) 次" : ""))
            diagLine("延迟", stream.diagLastRTTMs.map {
                "最近一次 \($0) ms · 平滑 \(stream.latencyMs) ms"
            } ?? "暂无")
            if let error = stream.errorText {
                Text(error)
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.black.opacity(0.6),
                    in: RoundedRectangle(cornerRadius: 10))
    }

    private func diagLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.caption.weight(.medium)).foregroundStyle(.gray)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(.caption).foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: 底部栏：竖屏直接打字 / 横屏点键盘调出（远程页与全屏共用）

    @ViewBuilder
    private func bottomBar(isLandscape: Bool) -> some View {
        if isLandscape && !landscapeKeyboardExpanded {
            EmptyView()   // 横屏收起时只有悬浮键盘键，画面占满
        } else {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Picker("键盘", selection: $keyboardMode) {
                        ForEach(RemoteKeyboardMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 176)
                    Spacer()
                    if keyboardMode == .local {
                        realtimeStatusLabel
                    }
                    if isLandscape {
                        Button {
                            typeEngine.dismissKeyboard()
                            landscapeKeyboardExpanded = false
                        } label: {
                            Label("收起", systemImage: "chevron.down")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("收起键盘栏")
                    }
                }
                if keyboardMode == .local {
                    realtimeInputRow
                } else {
                    pcKeyRow
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial)
        }
    }

    private var realtimeStatusLabel: some View {
        let (label, color): (String, Color) =
            typeEngine.composing ? ("组字中", .orange)
            : typeEngine.syncFailed ? ("同步失败", .red)
            : (typeEngine.syncing || typeEngine.hasUnsynced) ? ("上屏中…", .secondary)
            : ("✓ 已上屏", .green)
        return Text(label).font(.caption).foregroundStyle(color)
    }

    /// 本机键盘：底部输入框打字实时上屏（拼音组字结束才上屏，
    /// 删改同步；回车键发回车并清空输入框）
    private var realtimeInputRow: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .leading) {
                ComposingTextView(engine: typeEngine)
                    .frame(height: 40)
                if typeEngine.text.isEmpty {
                    Text("打字实时上屏到电脑…")
                        .font(.body).foregroundStyle(.secondary)
                        .padding(.leading, 12)
                        .allowsHitTesting(false)
                }
            }
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 12))
            Button("回车") { typeEngine.sendEnterAndClear() }
                .buttonStyle(.borderedProminent)
            Button {
                typeEngine.dismissKeyboard()
            } label: {
                Image(systemName: "keyboard.chevron.compact.down")
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("收起键盘")
        }
    }

    /// 电脑键盘：按键横滑一排（原触控页的按键 + 常用组合键 + 滚轮）
    private var pcKeyRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                keyButton("Esc") { sendKey("esc", label: "已发 Esc") }
                keyButton("Tab") { sendKey("tab", label: "已发 Tab") }
                keyButton("空格") { sendKey("space", label: "已发空格") }
                keyButton("回车") { sendKey("enter", label: "已回车") }
                keyButton("退格") { sendKey("backspace", label: "已退格") }
                keyButton("删除") { sendKey("delete", label: "已删除") }
                keyButton("←") { sendKey("left", label: "已发 ←") }
                keyButton("↑") { sendKey("up", label: "已发 ↑") }
                keyButton("↓") { sendKey("down", label: "已发 ↓") }
                keyButton("→") { sendKey("right", label: "已发 →") }
                keyButton("Win") { sendKey("win", label: "已发 Win") }
                keyButton("切窗口") { sendKey("alt+tab", label: "已切窗口") }
                keyButton("Ctrl+C") { sendKey("ctrl+c", label: "已发 Ctrl+C") }
                keyButton("Ctrl+V") { sendKey("ctrl+v", label: "已发 Ctrl+V") }
                keyButton("Ctrl+A") { sendKey("ctrl+a", label: "已发 Ctrl+A") }
                keyButton("Ctrl+Z") { sendKey("ctrl+z", label: "已发 Ctrl+Z") }
                keyButton("上滚") { scroll(dy: 3) }
                keyButton("下滚") { scroll(dy: -3) }
            }
        }
    }

    private func keyButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .lineLimit(1)
                .frame(minWidth: 48)
                .padding(.horizontal, 6).padding(.vertical, 8)
                .background(Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.primary)
        }
    }

    // MARK: 媒体控制（原触控页搬过来）

    private var mediaRow: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()),
                            GridItem(.flexible())], spacing: 8) {
            mediaButton("上一首", "backward.fill", key: "media_prev")
            mediaButton("播放/暂停", "playpause.fill", key: "media_play_pause")
            mediaButton("下一首", "forward.fill", key: "media_next")
            mediaButton("静音", "speaker.slash.fill", key: "volume_mute")
            mediaButton("音量-", "speaker.wave.1.fill", key: "volume_down")
            mediaButton("音量+", "speaker.wave.3.fill", key: "volume_up")
        }
    }

    private func mediaButton(_ title: String, _ icon: String, key: String) -> some View {
        Button {
            sendKey(key, label: "已发\(title)")
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                Text(title).font(.caption2).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(.primary)
        }
    }

    // MARK: 电源 + 电脑截屏

    private var powerScreenshotRow: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()),
                            GridItem(.flexible())], spacing: 8) {
            powerButton("截屏保存", "camera.fill", color: .primary) {
                saveScreenshot()
            }
            powerButton("锁屏", "lock.fill", color: .primary) {
                runPower("lock", title: "锁屏")
            }
            powerButton("睡眠", "moon.fill", color: .primary) {
                pendingPower = PendingPowerAction(action: "sleep", title: "睡眠")
            }
            powerButton("重启", "arrow.clockwise", color: .orange) {
                pendingPower = PendingPowerAction(action: "restart", title: "重启")
            }
            powerButton("关机", "power", color: .red) {
                pendingPower = PendingPowerAction(action: "shutdown", title: "关机")
            }
        }
    }

    private func powerButton(_ title: String, _ icon: String, color: Color,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                Text(title).font(.caption2).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(color)
        }
    }

    private func runPower(_ action: String, title: String) {
        let s = store
        ops.enqueue("已\(title)") {
            let note = try await s.powerAction(action)
            s.showToast(note)
        }
    }

    /// 截取电脑屏幕保存到共享空间「照片」（不做手机端提取文字）
    private func saveScreenshot() {
        let s = store
        ops.enqueue("已截屏保存") {
            let path = try await s.saveScreenshot()
            s.showToast("截图已保存到 \(path)")
        }
    }

    // MARK: 电脑状态（保留，缩小成一行）

    private var computerStatusText: String {
        guard let st = systemStatus else {
            return systemStatusFailed ? "电脑状态获取失败，点右边刷新"
                                      : "电脑状态加载中…"
        }
        var parts: [String] = []
        if let cpu = st.cpu_percent {
            parts.append("CPU \(Int(cpu.rounded()))%")
        }
        if let used = st.mem_used_gb, let total = st.mem_total_gb {
            parts.append(String(format: "内存 %.1f/%.0f GB", used, total))
        }
        if let free = st.disk_free_gb {
            parts.append(String(format: "磁盘剩余 %.0f GB", free))
        }
        if let temp = st.temp_c {
            parts.append(String(format: "%.0f°C", temp))
        }
        return parts.isEmpty ? "电脑状态暂无数据" : parts.joined(separator: " · ")
    }

    private func loadSystemStatus() async {
        do {
            systemStatus = try await store.fetchSystemStatus()
            systemStatusFailed = false
        } catch {
            systemStatusFailed = true
        }
    }

    private func scroll(dy: Int) {
        enqueueScroll(dy: dy, ratio: lastRatio,
                      label: dy > 0 ? "滚轮上" : "滚轮下")
    }

    private func enqueueScroll(dy: Int, ratio: CGPoint, label: String) {
        let s = store
        let x = Double(ratio.x), y = Double(ratio.y)
        ops.enqueue(label) {
            try await s.screenScroll(x: x, y: y, dy: dy)
        }
    }

    private func sendKey(_ key: String, label: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let s = store
        ops.enqueue(label) { try await s.sendTextKey(key) }
    }
}
