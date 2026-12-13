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

    @Published var mode: TypeMode = .realtime {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "hub_type_mode")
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

    init() {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: "hub_type_mode"),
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

    func focus() {
        DispatchQueue.main.async { [weak self] in
            self?.textView?.becomeFirstResponder()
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

// MARK: - 打字页

struct TypeView: View {
    @EnvironmentObject var store: HubStore
    @StateObject private var engine = TypeEngine()
    @State private var computerClipboard = ""
    @State private var phrases: [PhraseItem] = []
    @State private var latencyMs: Int? = nil
    @State private var latencyFailed = false

    private let symbols = ["，", "。", "！", "？", "、", "；", "：", "「", "」",
                           "《", "》", "（", "）", "@", "#", "￥", "%", "……",
                           "—", "·", "“", "”", "‘", "’", "/", "\\", "-", "_",
                           "+", "=", "*", "&", "😀", "😂", "👍", "❤️", "🙏", "🎉"]

    private let shortcuts: [(name: String, combo: String, key: String)] = [
        ("复制", "Ctrl+C", "ctrl+c"), ("粘贴", "Ctrl+V", "ctrl+v"),
        ("全选", "Ctrl+A", "ctrl+a"), ("撤销", "Ctrl+Z", "ctrl+z"),
        ("切窗口", "Alt+Tab", "alt+tab"), ("Win", "Win", "win"),
        ("Esc", "Esc", "esc"), ("Tab", "Tab", "tab"),
        ("回车", "Enter", "enter"), ("退格", "⌫", "backspace"),
        ("删除", "Del", "delete"), ("空格", "Space", "space"),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerRow
                    inputCard
                    voiceHint
                    symbolBar
                    phraseSection
                    sendRow
                    toggleRow
                    shortcutSection
                    directionRow
                    historySection
                    Divider()
                    clipboardSection
                    computerClipboardSection
                }
                .padding(20)
            }
            .navigationTitle("打字上电脑")
            .dismissKeyboardToolbar()
            .onAppear {
                engine.store = store
                engine.focus()
            }
            .task {
                await loadPhrases()
                while !Task.isCancelled {
                    await pingLatency()
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    // MARK: 头部：延迟徽标 + 实时/整段切换

    private var headerRow: some View {
        HStack(spacing: 12) {
            latencyBadge
            Spacer()
            Picker("", selection: $engine.mode) {
                ForEach(TypeMode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 190)
        }
    }

    private var latencyBadge: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(latencyFailed ? Color.red
                      : latencyMs != nil ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
            Text(latencyFailed ? "连接断开"
                 : latencyMs.map { "已连接 \($0)ms" } ?? "连接中…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), in: Capsule())
    }

    // MARK: 大输入区

    private var inputCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                ComposingTextView(engine: engine)
                    .frame(minHeight: 150)
                if engine.text.isEmpty {
                    Text(engine.mode == .realtime
                         ? "在这里打字，电脑光标处实时出字…"
                         : "在这里打字，点发送整段上屏…")
                        .font(.system(size: 19))
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            HStack {
                syncStatusLabel
                Spacer()
                Text("\(engine.text.count) 字")
                    .font(.caption).foregroundStyle(.secondary)
                // 输入框下方常驻收起钮（键盘工具栏里还有一个，双保险）
                Button {
                    engine.dismissKeyboard()
                } label: {
                    Label("收起键盘",
                          systemImage: "keyboard.chevron.compact.down")
                        .font(.caption)
                }
                .accessibilityLabel("收起键盘")
            }
            .padding(.horizontal, 4)
        }
        .padding(8)
        .background(Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(engine.composing ? Color.orange : Color.clear, lineWidth: 1.5)
        )
    }

    private var syncStatusLabel: some View {
        let (label, color): (String, Color) =
            engine.composing ? ("组字中，未同步", .orange)
            : engine.syncFailed ? ("同步失败，检查连接", .red)
            : engine.mode == .whole ? ("整段模式：点发送才上屏", .secondary)
            : (engine.syncing || engine.hasUnsynced) ? ("同步中…", .secondary)
            : ("✓ 已同步到电脑", .green)
        return Text(label).font(.caption).foregroundStyle(color)
    }

    private var voiceHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "mic.fill").foregroundStyle(.secondary)
            Text("语音：点键盘上的麦克风听写，说完自动上屏。微信输入法语音也行。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    // MARK: 符号横滑栏

    private var symbolBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(symbols, id: \.self) { sym in
                    Button(sym) { engine.insertAtCursor(sym) }
                        .font(.body)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    // MARK: 快捷短语

    private var phraseSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("快捷短语").font(.headline)
                Spacer()
                Button {
                    Task { await loadPhrases() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .font(.subheadline)
            }
            if phrases.isEmpty {
                Text("还没有短语，在电脑网页版添加后点右上角刷新。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(phrases) { phrase in
                            Button {
                                if engine.mode == .realtime {
                                    engine.insertAtCursor(phrase.text)
                                } else {
                                    engine.sendDirect(phrase.text, toast: "已上屏")
                                }
                            } label: {
                                Text(phrase.text)
                                    .lineLimit(1)
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(Color.accentColor.opacity(0.15),
                                                in: Capsule())
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: 发送行 + 开关

    private var sendRow: some View {
        HStack(spacing: 12) {
            Button {
                engine.sendPrimary()
            } label: {
                Label(engine.mode == .realtime
                      ? (engine.enterSend ? "回车发送" : "确认上屏")
                      : "发送到电脑",
                      systemImage: "paperplane.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(engine.mode == .whole && engine.text.isEmpty)

            Button {
                let toSend = engine.text
                Task {
                    do {
                        try await store.sendClipboard(toSend)
                        store.showToast("已发到电脑剪贴板")
                    } catch { store.showToast(error.localizedDescription) }
                }
            } label: {
                Label("发剪贴板", systemImage: "doc.on.clipboard")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(engine.text.isEmpty)
        }
    }

    private var toggleRow: some View {
        HStack(spacing: 20) {
            HStack(spacing: 8) {
                Text("回车发送").font(.subheadline)
                Toggle("", isOn: $engine.enterSend).labelsHidden()
            }
            HStack(spacing: 8) {
                Text("发送后清空").font(.subheadline)
                Toggle("", isOn: $engine.clearAfter).labelsHidden()
            }
            Spacer()
        }
        .padding(.horizontal, 4)
    }

    // MARK: 快捷键网格 + 方向键

    private var shortcutSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("快捷键").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8),
                                     count: 4),
                      spacing: 8) {
                ForEach(shortcuts, id: \.key) { item in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        engine.sendKey(item.key)
                    } label: {
                        VStack(spacing: 2) {
                            Text(item.name).font(.subheadline.weight(.medium))
                            Text(item.combo)
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Color(.secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.primary)
                    }
                }
            }
        }
    }

    private var directionRow: some View {
        HStack(spacing: 8) {
            directionButton("arrow.left", "left")
            directionButton("arrow.up", "up")
            directionButton("arrow.down", "down")
            directionButton("arrow.right", "right")
        }
    }

    private func directionButton(_ icon: String, _ key: String) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            engine.sendKey(key)
        } label: {
            Image(systemName: icon)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.primary)
        }
    }

    // MARK: 发送历史

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("发送历史").font(.headline)
                Spacer()
                if !engine.sendHistory.isEmpty {
                    Button("清空") { engine.clearHistory() }
                        .font(.subheadline)
                }
            }
            if engine.sendHistory.isEmpty {
                Text("发送过的内容会出现在这里，点一条重发到电脑。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(engine.sendHistory, id: \.self) { item in
                    Button {
                        engine.sendDirect(item, toast: "已重发到电脑")
                    } label: {
                        HStack(spacing: 8) {
                            Text(item)
                                .font(.subheadline)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.circle")
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(Color(.secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
        }
    }

    // MARK: 剪贴板自动同步（v1.1/v1.2，原样保留）

    private var clipboardSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("剪贴板自动同步").font(.headline)
                Spacer()
                Toggle("", isOn: $store.clipAutoSync).labelsHidden()
            }
            Text(store.clipSyncStatus)
                .font(.subheadline).foregroundStyle(.secondary)
            Text("打开 App 即自动同步，不用点按钮。下面的手动拉取只是兜底。")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                Text("最近剪贴板").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                NavigationLink {
                    ClipboardHistoryView()
                } label: {
                    Text(store.clipHistoryTotal > 0
                         ? "全部历史（\(store.clipHistoryTotal) 条）"
                         : "全部历史")
                        .font(.subheadline)
                }
            }
            ForEach(store.clipHistory.prefix(5)) { entry in
                Button {
                    Task { await store.restoreClipHistoryWithToast(entry) }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(entry.text)
                                .font(.subheadline)
                                .lineLimit(1)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "doc.on.doc")
                                .foregroundStyle(.secondary)
                        }
                        Text("\(entry.timeText) · \(entry.fromLabel)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 12))
                }
            }
            Text("点一条：复制到手机，并恢复成电脑当前剪贴板。历史存在中枢上，电脑关机也不丢。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var computerClipboardSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("电脑剪贴板").font(.headline)
                Spacer()
                Button {
                    Task {
                        do {
                            computerClipboard = try await store.fetchClipboard()
                        } catch { store.showToast(error.localizedDescription) }
                    }
                } label: { Label("拉取", systemImage: "arrow.down.doc") }
            }
            Text(computerClipboard.isEmpty ? "点拉取，把电脑复制的内容拿过来" : computerClipboard)
                .font(.subheadline)
                .foregroundStyle(computerClipboard.isEmpty ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 14))
            if !computerClipboard.isEmpty {
                Button {
                    UIPasteboard.general.string = computerClipboard
                    store.showToast("已复制到手机")
                } label: { Label("复制到手机", systemImage: "doc.on.doc") }
            }
        }
    }

    // MARK: 数据加载

    private func loadPhrases() async {
        phrases = (try? await store.fetchPhrases()) ?? phrases
    }

    private func pingLatency() async {
        do {
            latencyMs = try await store.measureTextLatency()
            latencyFailed = false
        } catch {
            latencyFailed = true
        }
    }
}

// MARK: - 剪贴板历史（服务端持久化，分页 50 条/页）

struct ClipboardHistoryView: View {
    @EnvironmentObject var store: HubStore
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>? = nil
    @State private var showClearConfirm = false

    private var isFiltering: Bool {
        !store.clipHistoryQuery.isEmpty || store.clipHistoryFrom != nil
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Menu {
                        Button {
                            selectSource(nil)
                        } label: {
                            if store.clipHistoryFrom == nil {
                                Label("全部来源", systemImage: "checkmark")
                            } else {
                                Text("全部来源")
                            }
                        }
                        ForEach(store.clipSources) { source in
                            Button {
                                selectSource(source.from)
                            } label: {
                                if store.clipHistoryFrom == source.from {
                                    Label("\(source.label)（\(source.count)）",
                                          systemImage: "checkmark")
                                } else {
                                    Text("\(source.label)（\(source.count)）")
                                }
                            }
                        }
                    } label: {
                        Label(store.clipHistoryFrom.map { clipboardFromLabel($0) } ?? "全部来源",
                              systemImage: "line.3.horizontal.decrease.circle")
                    }
                    Spacer()
                    Text(isFiltering
                         ? "筛选出 \(store.clipHistoryCount) 条 / 共 \(store.clipHistoryTotal) 条"
                         : "共 \(store.clipHistoryTotal) 条")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                if store.clipHistory.isEmpty && !store.clipHistoryLoading {
                    VStack(spacing: 6) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.title2).foregroundStyle(.secondary)
                        Text(isFiltering ? "没找到匹配的记录" : "暂无剪贴板历史")
                            .foregroundStyle(.secondary)
                        if !isFiltering {
                            Text("在电脑或手机复制内容后会自动存到这里")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }

                ForEach(store.clipHistory) { entry in
                    Button {
                        Task { await store.restoreClipHistoryWithToast(entry) }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.text)
                                .font(.subheadline)
                                .lineLimit(3)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            HStack(spacing: 8) {
                                Text(entry.timeText)
                                Text(entry.fromLabel)
                                Spacer()
                                Image(systemName: "doc.on.doc")
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if entry.seq == store.clipHistory.last?.seq {
                            Task { await store.loadMoreClipHistory() }
                        }
                    }
                }
                .onDelete { offsets in
                    let entries = offsets.map { store.clipHistory[$0] }
                    Task {
                        for entry in entries {
                            do { try await store.deleteClipHistory(entry) }
                            catch { store.showToast("删除失败：\(error.localizedDescription)") }
                        }
                    }
                }

                if store.clipHistoryLoading {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                } else if let error = store.clipHistoryError {
                    Button {
                        Task { await store.reloadClipHistory() }
                    } label: {
                        Label("加载失败，点这里重试（\(error)）",
                              systemImage: "arrow.clockwise")
                            .font(.footnote)
                    }
                } else if !store.clipHistoryHasMore && !store.clipHistory.isEmpty {
                    Text("已显示全部 \(store.clipHistoryCount) 条")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            } footer: {
                Text("点一条复制到手机并恢复成电脑当前剪贴板；左滑删除单条。")
            }
        }
        .navigationTitle("剪贴板历史")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索剪贴板内容")
        .onChange(of: searchText) { newValue in
            searchTask?.cancel()
            searchTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
                store.clipHistoryQuery = newValue
                await store.reloadClipHistory()
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                DismissKeyboardButton()
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清空全部历史", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(store.clipHistoryTotal == 0)
            }
        }
        .confirmationDialog("清空全部剪贴板历史？",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清空全部", role: .destructive) {
                Task {
                    do {
                        try await store.clearClipHistory()
                        store.showToast("剪贴板历史已清空")
                    } catch {
                        store.showToast("清空失败：\(error.localizedDescription)")
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("中枢上保存的 \(store.clipHistoryTotal) 条记录会全部删除，删了找不回来。")
        }
        .refreshable {
            await store.loadClipSources()
            await store.reloadClipHistory()
        }
        .onAppear {
            store.clipHistoryBrowsing = true
            Task {
                await store.loadClipSources()
                await store.reloadClipHistory()
            }
        }
        .onDisappear {
            store.clipHistoryBrowsing = false
            searchTask?.cancel()
            // 离开历史页后打字页预览恢复为最新记录，不带筛选
            if isFiltering {
                store.clipHistoryQuery = ""
                store.clipHistoryFrom = nil
                Task { await store.reloadClipHistory() }
            }
        }
    }

    private func selectSource(_ from: String?) {
        guard store.clipHistoryFrom != from else { return }
        store.clipHistoryFrom = from
        Task { await store.reloadClipHistory() }
    }
}
