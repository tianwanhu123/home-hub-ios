import SwiftUI
import UIKit

// MARK: - 更多工具（二级页，不占主界面 Tab）
//
// 语音视频通话 / 最近发送 / 桌面便签 / 快捷短语 / 二维码互通都收在这里。
// 共享页以文件列表为主，只在根目录文件列表下方留一行「更多工具」
// 入口，点进去才是二级页，不在共享页铺四行工具。
// 打字本身在远程页底部打字栏；短语/最近发送点按整段直发到电脑光标处
// （复用 TypeEngine.sendDirect），便签走 /api/notes 同步电脑桌面，
// 二维码走 /api/qrcode 生成、链接可 /api/open 在电脑打开。

/// 共享根目录文件列表下方的一行入口（不铺区块，文件列表为主）
struct MoreToolsSection: View {
    var body: some View {
        Section {
            NavigationLink {
                MoreToolsView()
            } label: {
                Label("更多工具", systemImage: "wrench.and.screwdriver")
            }
        }
    }
}

/// 更多工具二级页
struct MoreToolsView: View {
    var body: some View {
        List {
            NavigationLink {
                CallView()
            } label: {
                Label("语音视频通话", systemImage: "video.fill")
            }
            NavigationLink {
                RecentSentView()
            } label: {
                Label("最近发送", systemImage: "clock.arrow.circlepath")
            }
            NavigationLink {
                DesktopNotesView()
            } label: {
                Label("桌面便签", systemImage: "note.text")
            }
            NavigationLink {
                PhrasesView()
            } label: {
                Label("快捷短语", systemImage: "text.bubble")
            }
            NavigationLink {
                QRCodeToolsView()
            } label: {
                Label("二维码互通", systemImage: "qrcode")
            }
        }
        .navigationTitle("更多工具")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 最近发送（本机历史，远程打字回车发送/短语直发都会记进来）

struct RecentSentView: View {
    @EnvironmentObject var store: HubStore
    @StateObject private var engine = TypeEngine(forceRealtime: true)

    var body: some View {
        List {
            if engine.sendHistory.isEmpty {
                Text("还没有发送记录。在远程页打字点「回车」发送后，会出现在这里，点一条重发到电脑。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(engine.sendHistory, id: \.self) { item in
                    Button {
                        engine.store = store
                        engine.sendDirect(item, toast: "已重发到电脑")
                    } label: {
                        HStack(spacing: 8) {
                            Text(item)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.circle")
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("最近发送")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !engine.sendHistory.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空") { engine.clearHistory() }
                }
            }
        }
        .onAppear { engine.store = store }
    }
}

// MARK: - 桌面便签（手机记、电脑桌面同步）

struct DesktopNotesView: View {
    @EnvironmentObject var store: HubStore
    @State private var notes: [NoteItem] = []
    @State private var draft = ""
    @State private var loading = false
    @State private var busy = false

    var body: some View {
        List {
            Section {
                TextField("记一句话，同步到电脑桌面…", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                Button {
                    add()
                } label: {
                    Label("记到电脑桌面", systemImage: "square.and.pencil")
                }
                .disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Section {
                if loading && notes.isEmpty {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if notes.isEmpty {
                    Text("还没有便签").foregroundStyle(.secondary)
                }
                ForEach(notes) { note in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(note.text)
                        Text([note.updated_at_str, note.from]
                            .compactMap { $0 }.filter { !$0.isEmpty }
                            .joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .contextMenu {
                        Button {
                            UIPasteboard.general.string = note.text
                            store.showToast("已复制到手机剪贴板")
                        } label: {
                            Label("复制", systemImage: "doc.on.doc")
                        }
                    }
                }
                .onDelete { offsets in
                    for index in offsets { delete(notes[index]) }
                }
            }
        }
        .navigationTitle("桌面便签")
        .navigationBarTitleDisplayMode(.inline)
        .dismissKeyboardToolbar()
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        do { notes = try await store.fetchNotes() }
        catch { store.showToast(error.localizedDescription) }
        loading = false
    }

    private func add() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        busy = true
        Task {
            do {
                try await store.addNote(text)
                draft = ""
                store.showToast("已记到电脑桌面")
                await load()
            } catch { store.showToast(error.localizedDescription) }
            busy = false
        }
    }

    private func delete(_ note: NoteItem) {
        Task {
            do {
                try await store.deleteNote(id: note.id)
                await load()
            } catch { store.showToast(error.localizedDescription) }
        }
    }
}

// MARK: - 快捷短语（点按发送到电脑光标处）

struct PhrasesView: View {
    @EnvironmentObject var store: HubStore
    @StateObject private var engine = TypeEngine(forceRealtime: true)
    @State private var phrases: [PhraseItem] = []
    @State private var draft = ""
    @State private var loading = false
    @State private var busy = false

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    TextField("新短语（地址、电话、常用话术）", text: $draft)
                    Button("添加") { add() }
                        .disabled(busy || draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            Section {
                if loading && phrases.isEmpty {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if phrases.isEmpty {
                    Text("还没有短语，上面添加一条，点按就发送到电脑光标处。")
                        .foregroundStyle(.secondary)
                }
                ForEach(phrases) { phrase in
                    Button {
                        engine.store = store
                        engine.sendDirect(phrase.text, toast: "已发送到电脑")
                    } label: {
                        HStack(spacing: 8) {
                            Text(phrase.text)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "paperplane")
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    for index in offsets { delete(phrases[index]) }
                }
            }
        }
        .navigationTitle("快捷短语")
        .navigationBarTitleDisplayMode(.inline)
        .dismissKeyboardToolbar()
        .refreshable { await load() }
        .task {
            engine.store = store
            await load()
        }
    }

    private func load() async {
        loading = true
        do { phrases = try await store.fetchPhrases() }
        catch { store.showToast(error.localizedDescription) }
        loading = false
    }

    private func add() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        busy = true
        Task {
            do {
                try await store.addPhrase(text)
                draft = ""
                await load()
            } catch { store.showToast(error.localizedDescription) }
            busy = false
        }
    }

    private func delete(_ phrase: PhraseItem) {
        Task {
            do {
                try await store.deletePhrase(id: phrase.id)
                await load()
            } catch { store.showToast(error.localizedDescription) }
        }
    }
}

// MARK: - 二维码互通（文本/链接生成二维码；链接在电脑打开）

struct QRCodeToolsView: View {
    @EnvironmentObject var store: HubStore
    @State private var text = ""
    @State private var qrImage: UIImage? = nil
    @State private var busy = false
    @State private var showShare = false

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var isLink: Bool {
        trimmed.lowercased().hasPrefix("http://")
            || trimmed.lowercased().hasPrefix("https://")
    }

    var body: some View {
        List {
            Section {
                TextField("文本或链接", text: $text, axis: .vertical)
                    .lineLimit(1...4)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button {
                    if let clip = UIPasteboard.general.string, !clip.isEmpty {
                        text = clip
                    } else {
                        store.showToast("手机剪贴板是空的")
                    }
                } label: {
                    Label("从手机剪贴板填入", systemImage: "doc.on.clipboard")
                }
            }
            Section {
                Button {
                    makeQR()
                } label: {
                    if busy {
                        HStack { ProgressView(); Text("生成中…") }
                    } else {
                        Label("生成二维码", systemImage: "qrcode")
                    }
                }
                .disabled(busy || trimmed.isEmpty)
                Button {
                    openOnPC()
                } label: {
                    Label("在电脑上打开这个链接", systemImage: "display")
                }
                .disabled(busy || !isLink)
            } footer: {
                Text("二维码由中枢生成（内容上限约 213 字节），生成后可分享/保存，别人扫码打开。链接也可以直接发到电脑浏览器打开。")
            }
            if let qrImage {
                Section {
                    Image(uiImage: qrImage)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                        .frame(maxWidth: 260)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    Button {
                        showShare = true
                    } label: {
                        Label("分享 / 保存二维码", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .navigationTitle("二维码互通")
        .navigationBarTitleDisplayMode(.inline)
        .dismissKeyboardToolbar()
        .sheet(isPresented: $showShare) {
            if let qrImage { ShareSheet(items: [qrImage]) }
        }
    }

    private func makeQR() {
        busy = true
        Task {
            do {
                let data = try await store.fetchQRCodePNG(text: trimmed)
                if let image = UIImage(data: data) {
                    qrImage = image
                } else {
                    store.showToast("二维码图片解码失败")
                }
            } catch { store.showToast(error.localizedDescription) }
            busy = false
        }
    }

    private func openOnPC() {
        busy = true
        Task {
            do {
                let executed = try await store.openOnPC(url: trimmed)
                store.showToast(executed ? "已在电脑打开" : "打开失败，检查电脑端")
            } catch { store.showToast(error.localizedDescription) }
            busy = false
        }
    }
}
