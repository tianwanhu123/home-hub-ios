import SwiftUI
import UIKit

// MARK: - 打字同步引擎
//
// 实时模式：文本变化算公共前缀 diff（按 Unicode 标量比对前缀，退格数按
// 字素簇计——电脑端一次退格删整个表情/组合字，标量计数会多删），50ms
// 合并窗口（连续输入最多攒 300ms 必发），ops 带递增 seq 经串行队列发送
// 防乱序，删改同步。整段模式点发送才上屏（>200 字服务端剪贴板粘贴）。
// 拼音组字（markedTextRange != nil）期间暂停同步，组字结束立即 diff，
// 电脑端零拼音残留。SwiftUI TextEditor 拿不到 markedTextRange，所以用
// UIViewRepresentable 包 UITextView（见本文件下方 ComposingTextView）。
// 语音走 iOS 键盘听写承接：听写没有 markedText 标记、结果可能中途修正，
// 靠 diff 删改对齐，最终与手机框逐字一致。
// 本类所有方法都在主线程调用（SwiftUI / UITextViewDelegate / 串行队列的
// @MainActor 闭包），故不标 @MainActor 以便 Delegate 同步回调。

enum TypeMode: String, CaseIterable {
    case realtime = "实时上屏"
    case whole = "整段发送"
}

final class TypeEngine: ObservableObject {
    @Published var text = ""
    @Published var composing = false
    @Published var syncing = false
    @Published var syncFailed = false
    @Published private(set) var lastSynced = ""   // 已确认上屏的文本（diff 基线）
    @Published var sendHistory: [String] = []

    /// 远程页底部输入专用：强制实时上屏，不读也不写模式偏好（原打字页已取消，
    /// 打字统一在远程页；最近发送/快捷短语二级页也用本引擎整段直发）
    private let forceRealtime: Bool

    @Published var mode: TypeMode = .realtime {
        didSet {
            if !forceRealtime {
                UserDefaults.standard.set(mode.rawValue, forKey: "hub_type_mode")
            }
            cancelFlush()
            if mode == .realtime {
                // 切回实时以当前框内容为基线，不把已有文字整段倒到电脑
                lastSynced = text
                syncFailed = false
            }
        }
    }
    @Published var enterSend = true {
        didSet { UserDefaults.standard.set(enterSend, forKey: "hub_type_enter_send") }
    }
    @Published var clearAfter = true {
        didSet { UserDefaults.standard.set(clearAfter, forKey: "hub_type_clear_after") }
    }

    weak var store: HubStore?
    weak var textView: UITextView?

    private var flushTask: Task<Void, Never>? = nil
    private var chain: Task<Void, Never>? = nil    // 串行发送队列，防乱序
    private var firstPendingAt: Date? = nil
    private var clearing = false
    private var consecutiveFailures = 0
    private var retryScheduled = false

    init(forceRealtime: Bool = false) {
        self.forceRealtime = forceRealtime
        let d = UserDefaults.standard
        if forceRealtime {
            mode = .realtime
        } else if let raw = d.string(forKey: "hub_type_mode"),
                  let m = TypeMode(rawValue: raw) { mode = m }
        enterSend = d.object(forKey: "hub_type_enter_send") as? Bool ?? true
        clearAfter = d.object(forKey: "hub_type_clear_after") as? Bool ?? true
        if let data = d.data(forKey: "hub_send_history"),
           let hist = try? JSONDecoder().decode([String].self, from: data) {
            sendHistory = hist
        }
    }

    var hasUnsynced: Bool { mode == .realtime && text != lastSynced }

    // MARK: diff（公共前缀，标量比对）

    static func diffOps(old: String, new: String) -> (backspaces: Int, insert: String) {
        let a = Array(old.unicodeScalars)
        let b = Array(new.unicodeScalars)
        var i = 0
        while i < a.count && i < b.count && a[i] == b[i] { i += 1 }
        // 退格数按字素簇：😀/👨‍👩‍👧/🇨🇳 在电脑上都是一次退格删掉
        let removed = String(String.UnicodeScalarView(a[i...]))
        let insert = String(String.UnicodeScalarView(b[i...]))
        return (removed.count, insert)
    }

    // MARK: 文本变化入口（UITextViewDelegate）

    func handleTextChange(from tv: UITextView) {
        guard !clearing else { return }
        text = tv.text ?? ""
        let wasComposing = composing
        composing = tv.markedTextRange != nil
        guard mode == .realtime else { return }
        if composing {
            cancelFlush()               // 组字中暂停同步，拼音不上电脑
        } else if wasComposing {
            flushNow()                  // 组字结束立即 diff 同步
        } else {
            consecutiveFailures = 0
            scheduleFlush()
        }
    }

    /// 换行拦截：实时模式不让换行进 ops（聊天软件会误发），单独回车键发；
    /// 整段模式开了「回车发送」时，键盘回车直接发送；粘贴带换行则剥掉换行插入。
    func shouldChange(replacement: String, in tv: UITextView) -> Bool {
        guard replacement.contains("\n") || replacement.contains("\r") else { return true }
        if mode == .whole && !enterSend { return true }   // 整段多行文本正常输入
        let cleaned = replacement
            .replacingOccurrences(of: "\r\n", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        if cleaned.isEmpty {
            if mode == .realtime {
                toast("实时模式已拦截换行，点「回车」键发回车")
            } else {
                sendPrimary()
            }
        } else {
            tv.insertText(cleaned)
            if mode == .realtime { toast("已去掉粘贴内容里的换行") }
        }
        return false
    }

    // MARK: 实时同步（50ms 合并 + 串行队列）

    private func scheduleFlush() {
        if firstPendingAt == nil { firstPendingAt = Date() }
        let waited = Date().timeIntervalSince(firstPendingAt ?? Date())
        // 停顿 50ms 即发；连续快打最多攒 300ms，避免一直不发
        let delay = min(0.05, max(0, 0.3 - waited))
        flushTask?.cancel()
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.flushNow()
        }
    }

    private func cancelFlush() {
        flushTask?.cancel()
        flushTask = nil
        firstPendingAt = nil
    }

    func flushNow() {
        cancelFlush()
        guard mode == .realtime, !composing, text != lastSynced else { return }
        enqueue { [weak self] in await self?.performFlush() }
    }

    @MainActor
    private func performFlush() async {
        guard mode == .realtime, let store else { return }
        let snapshot = text
        guard snapshot != lastSynced else { return }
        let ops = Self.diffOps(old: lastSynced, new: snapshot)
        guard ops.backspaces > 0 || !ops.insert.isEmpty else {
            lastSynced = snapshot
            return
        }
        syncing = true
        do {
            try await store.sendTextOps(seq: store.nextTextSeq(),
                                        backspaces: ops.backspaces,
                                        insert: ops.insert)
            lastSynced = snapshot       // 只确认这一份快照，期间新打的下轮 diff
            syncFailed = false
            consecutiveFailures = 0
        } catch {
            // 基线不动，下次 flush 以全量文本重新 diff 对齐，不丢字不重复
            syncFailed = true
            consecutiveFailures += 1
            scheduleRetry()
        }
        syncing = false
        if hasUnsynced && !composing { scheduleFlush() }
    }

    private func scheduleRetry() {
        guard !retryScheduled, consecutiveFailures <= 5 else { return }
        retryScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self else { return }
            self.retryScheduled = false
            if self.hasUnsynced && !self.composing { self.flushNow() }
        }
    }

    /// 所有上屏动作（ops/整段/快捷键/重发）进同一串行队列，顺序即点击顺序
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let prev = chain
        chain = Task { @MainActor in
            await prev?.value
            await work()
        }
    }

    // MARK: 发送动作

    /// 主发送钮：实时=补齐同步（+可选回车键），整段=整段发送（+可选回车）
    func sendPrimary() {
        commitComposing()
        let snapshot = text
        if mode == .realtime {
            flushNow()
            if enterSend { enqueueKey("enter", baseline: snapshot) }
            if !snapshot.isEmpty { recordHistory(snapshot) }
            if clearAfter { enqueueClearIfUnchanged(snapshot) }
        } else {
            guard !snapshot.isEmpty else { return }
            enqueue { [weak self] in
                guard let self, let store = self.store else { return }
                do {
                    try await store.sendWholeText(seq: store.nextTextSeq(),
                                                  text: snapshot,
                                                  enter: self.enterSend)
                    self.syncFailed = false
                    self.recordHistory(snapshot)
                    store.showToast("已发送到电脑")
                    if self.clearAfter && self.text == snapshot { self.clearBox() }
                } catch {
                    self.syncFailed = true
                    store.showToast("发送失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// 远程页底部输入的回车：先补齐实时同步，再发回车键，成功后清空
    /// 输入框（基线归零，下一句从头 diff，不会误删电脑上已发的字）。
    func sendEnterAndClear() {
        commitComposing()
        if mode == .realtime { flushNow() }
        let snapshot = text
        enqueue { [weak self] in
            guard let self, let store = self.store else { return }
            do {
                try await store.sendTextKey("enter")
                self.syncFailed = false
                // 远程打字回车发送即记入「最近发送」（二级页可重发）
                if !snapshot.isEmpty { self.recordHistory(snapshot) }
                self.clearBox()
            } catch {
                self.syncFailed = true
                store.showToast("回车发送失败，检查连接")
            }
        }
    }

    /// 快捷键/方向键：先补齐实时同步再按键；按键后电脑光标/内容已变，
    /// 基线重置为当前框文本，后续 diff 只发新编辑，不再乱退格。
    func sendKey(_ key: String) {
        commitComposing()
        if mode == .realtime { flushNow() }
        enqueueKey(key, baseline: text)
    }

    private func enqueueKey(_ key: String, baseline: String) {
        enqueue { [weak self] in
            guard let self, let store = self.store else { return }
            do {
                try await store.sendTextKey(key)
                self.lastSynced = baseline
                self.syncFailed = false
            } catch {
                self.syncFailed = true
                store.showToast("按键发送失败，检查连接")
            }
        }
    }

    /// 短语/历史整段直发上屏（不经输入框），基线同上重置
    func sendDirect(_ s: String, toast message: String) {
        commitComposing()
        if mode == .realtime { flushNow() }
        let baseline = text
        enqueue { [weak self] in
            guard let self, let store = self.store else { return }
            do {
                try await store.sendWholeText(seq: store.nextTextSeq(),
                                              text: s, enter: false)
                self.lastSynced = baseline
                self.syncFailed = false
                self.recordHistory(s)   // 短语/重发也进「最近发送」并置顶
                store.showToast(message)
            } catch {
                self.syncFailed = true
                store.showToast("发送失败：\(error.localizedDescription)")
            }
        }
    }

    /// 符号/短语插入光标处（实时模式经 Delegate 自动 diff 同步）
    func insertAtCursor(_ s: String) {
        commitComposing()
        if let tv = textView {
            tv.insertText(s)
            if !tv.isFirstResponder { tv.becomeFirstResponder() }
        } else {
            text += s
            if mode == .realtime && !composing { scheduleFlush() }
        }
    }

    func commitComposing() {
        guard composing, let tv = textView else { return }
        tv.unmarkText()
        // unmarkText 不保证回调 Delegate，手动对齐一次（幂等）
        handleTextChange(from: tv)
    }

    private func enqueueClearIfUnchanged(_ snapshot: String) {
        enqueue { [weak self] in
            guard let self, self.text == snapshot else { return }
            self.clearBox()
        }
    }

    /// 清空输入框且不向电脑发退格（发送后清空用），基线同步归零
    func clearBox() {
        clearing = true
        textView?.unmarkText()
        textView?.text = ""
        text = ""
        lastSynced = ""
        composing = false
        cancelFlush()
        clearing = false
    }

    /// 调出键盘：横屏底部栏展开时输入框刚挂载，第一帧可能还没进窗口，
    /// 延迟重试两次，确保点「键盘打字」键盘真弹出来。
    func focus() {
        for delay in [0.0, 0.15, 0.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let tv = self?.textView, !tv.isFirstResponder,
                      tv.window != nil else { return }
                tv.becomeFirstResponder()
            }
        }
    }

    /// 收起键盘（微信输入法没有收起按钮）：先落定组字同步，再 resign
    func dismissKeyboard() {
        commitComposing()
        textView?.resignFirstResponder()
    }

    private func toast(_ message: String) {
        guard let store else { return }
        Task { @MainActor in store.showToast(message) }
    }

    // MARK: 发送历史（本机存 20 条，点按重发）

    private func recordHistory(_ s: String) {
        var hist = sendHistory.filter { $0 != s }
        hist.insert(s, at: 0)
        sendHistory = Array(hist.prefix(20))
        if let data = try? JSONEncoder().encode(sendHistory) {
            UserDefaults.standard.set(data, forKey: "hub_send_history")
        }
    }

    func clearHistory() {
        sendHistory = []
        UserDefaults.standard.removeObject(forKey: "hub_send_history")
    }
}

// MARK: - 组字感知文本框（UIViewRepresentable 包 UITextView）

struct ComposingTextView: UIViewRepresentable {
    @ObservedObject var engine: TypeEngine

    func makeCoordinator() -> Coordinator { Coordinator(engine: engine) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.font = .systemFont(ofSize: 19)
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        tv.textContainer.lineFragmentPadding = 0
        tv.returnKeyType = returnKeyType
        engine.textView = tv
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        // 远程页和全屏各有一个输入框共用引擎：在窗口里的那个接管引用，
        // 保证 focus()/收起作用在当前可见的输入框上
        if tv.window != nil { engine.textView = tv }
        // 组字中不回写，避免打断拼音；程序化清空走这里同步
        if tv.text != engine.text && tv.markedTextRange == nil {
            tv.text = engine.text
        }
        if tv.returnKeyType != returnKeyType {
            tv.returnKeyType = returnKeyType
            tv.reloadInputViews()
        }
    }

    private var returnKeyType: UIReturnKeyType {
        engine.mode == .whole && engine.enterSend ? .send : .default
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        let engine: TypeEngine
        init(engine: TypeEngine) { self.engine = engine }

        func textViewDidChange(_ textView: UITextView) {
            engine.handleTextChange(from: textView)
        }

        func textView(_ textView: UITextView,
                      shouldChangeTextIn range: NSRange,
                      replacementText text: String) -> Bool {
            engine.shouldChange(replacement: text, in: textView)
        }
    }
}
