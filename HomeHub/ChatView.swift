import SwiftUI
import PhotosUI
import QuickLook
import UniformTypeIdentifiers
import UIKit

// MARK: - 聊天 Tab（第一位，微信式）
//
// 会话列表：头像/名字/最后一条/时间/未读红点/置顶，＋发起单聊或建群，
// 搜索会话与已同步消息。点进会话页：气泡、图片/文件、底部输入栏旁
// 语音+视频两个通话按钮（不藏二级菜单）。数据/长轮询在 ChatStore。

struct ChatAvatar: View {
    var member: ChatMember?
    var title: String = ""
    var isGroup: Bool = false
    var size: CGFloat = 48

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(isGroup ? Color.green : (member?.avatarColor ?? .gray))
            if isGroup {
                Image(systemName: "person.3.fill")
                    .font(.system(size: size * 0.42))
                    .foregroundStyle(.white)
            } else {
                Text(member?.initial ?? String(title.prefix(1)))
                    .font(.system(size: size * 0.44, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }
}

/// 微信式列表时间：今天 HH:mm，昨天，星期X，更早 M月d日，跨年带年份
func chatListTime(_ date: Date) -> String {
    let cal = Calendar.current
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "zh_CN")
    if cal.isDateInToday(date) { fmt.dateFormat = "HH:mm" }
    else if cal.isDateInYesterday(date) { return "昨天" }
    else if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date),
                                          to: cal.startOfDay(for: Date())).day,
            days < 7 { fmt.dateFormat = "EEEE" }
    else if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
        fmt.dateFormat = "M月d日"
    } else { fmt.dateFormat = "yyyy年M月d日" }
    return fmt.string(from: date)
}

struct ChatListView: View {
    @EnvironmentObject var store: HubStore
    @EnvironmentObject var chat: ChatStore
    @State private var searchText = ""
    @State private var showNewChat = false
    @State private var showNewGroup = false
    @State private var path: [String] = []

    private var visibleConversations: [ChatConversation] {
        let all = chat.sortedConversations
        guard !searchText.isEmpty else { return all }
        let q = searchText.lowercased()
        return all.filter { conv in
            if chat.displayTitle(conv).lowercased().contains(q) { return true }
            if conv.lastMessage?.text.lowercased().contains(q) == true { return true }
            // 搜本机已同步的消息（设计：消息搜索搜已同步的）
            return (chat.messagesByConv[conv.id] ?? [])
                .contains { $0.text.lowercased().contains(q) }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if chat.notSupported {
                    notSupportedView
                } else if chat.sortedConversations.isEmpty && !chat.loading {
                    emptyView
                } else {
                    conversationList
                }
            }
            .navigationTitle("聊天")
            .searchable(text: $searchText, prompt: "搜索")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { showNewChat = true } label: {
                            Label("发起单聊", systemImage: "person.crop.circle.badge.plus")
                        }
                        Button { showNewGroup = true } label: {
                            Label("建群聊", systemImage: "person.3.fill")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill").font(.title3)
                    }
                    .accessibilityLabel("发起聊天")
                }
            }
            .navigationDestination(for: String.self) { convId in
                ChatDetailView(convId: convId)
            }
            .sheet(isPresented: $showNewChat) {
                NewChatSheet(isGroup: false) { conv in
                    path = [conv.id]
                }
            }
            .sheet(isPresented: $showNewGroup) {
                NewChatSheet(isGroup: true) { conv in
                    path = [conv.id]
                }
            }
            .sheet(isPresented: Binding(
                get: { chat.needsMemberPick },
                set: { _ in })) {
                MemberPickSheet()
                    .interactiveDismissDisabled()
            }
            .refreshable { await chat.refresh() }
            .task {
                chat.attach(hub: store)
                chat.start()
                if chat.conversations.isEmpty { await chat.refresh() }
            }
        }
    }

    private var conversationList: some View {
        List {
            if let error = chat.lastError, !chat.conversations.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
                    Text("和中枢的连接断了，正在重连…")
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Text(error).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            ForEach(visibleConversations) { conv in
                Button { path = [conv.id] } label: {
                    conversationRow(conv)
                }
                .listRowBackground(chat.isPinned(conv)
                                   ? Color(.secondarySystemBackground)
                                   : Color(.systemBackground))
                .swipeActions(edge: .trailing) {
                    Button {
                        chat.togglePin(conv)
                    } label: {
                        Label(chat.isPinned(conv) ? "取消置顶" : "置顶",
                              systemImage: "pin.fill")
                    }
                    .tint(.orange)
                    if conv.unread > 0 {
                        Button {
                            Task { await chat.markRead(convId: conv.id) }
                        } label: {
                            Label("标为已读", systemImage: "envelope.open.fill")
                        }
                        .tint(.blue)
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    private func conversationRow(_ conv: ChatConversation) -> some View {
        HStack(spacing: 12) {
            ZStack(alignment: .topTrailing) {
                ChatAvatar(member: chat.avatarMember(conv),
                           title: chat.displayTitle(conv),
                           isGroup: conv.isGroup)
                if conv.unread > 0 {
                    Text(conv.unread > 99 ? "99+" : "\(conv.unread)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.red, in: Capsule())
                        .offset(x: 7, y: -5)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(chat.displayTitle(conv))
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary).lineLimit(1)
                    Spacer()
                    Text(chatListTime(conv.updatedAt))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(previewText(conv))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func previewText(_ conv: ChatConversation) -> String {
        guard let last = conv.lastMessage else {
            return conv.isGroup ? "群聊建好了，说句话吧" : "打个招呼吧"
        }
        // 群聊预览带发送人（微信同款：媳妇：饭好了）
        if conv.isGroup && last.senderId != chat.myMemberId
            && last.kind != .system {
            let name = last.senderName ?? chat.memberName(last.senderId)
            return "\(name)：\(last.preview)"
        }
        return last.preview
    }

    private var emptyView: some View {
        VStack(spacing: 14) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: 52)).foregroundStyle(.green)
            Text("还没有聊天").font(.headline)
            Text("点右上角 ＋，跟家人发起单聊或建个群。\n消息都存在家里电脑上，不经云服务器。")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("发起聊天") { showNewChat = true }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var notSupportedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 52)).foregroundStyle(.orange)
            Text("中枢还没升级聊天服务").font(.headline)
            Text("电脑上的家庭中枢版本太旧，还没有聊天接口。\n升级/重启电脑端中枢后，这里会自动恢复。")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("再试一次") { Task { await chat.refresh() } }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 发起单聊 / 建群聊

struct NewChatSheet: View {
    @EnvironmentObject var chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    let isGroup: Bool
    let onCreated: (ChatConversation) -> Void

    @State private var selected: Set<String> = []
    @State private var groupTitle = ""
    @State private var busy = false
    @State private var error: String? = nil

    private var candidates: [ChatMember] {
        chat.members.filter { $0.id != chat.myMemberId }
    }

    var body: some View {
        NavigationStack {
            List {
                if isGroup {
                    Section {
                        TextField("群名（如：一家人）", text: $groupTitle)
                    }
                }
                Section(isGroup ? "选家人进群" : "选一位家人") {
                    if candidates.isEmpty {
                        Text("还没有其他家庭成员。家人配对中枢、打开聊天选好「我是XX」后会出现在这里。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(candidates) { member in
                        Button { tap(member) } label: {
                            HStack(spacing: 12) {
                                ChatAvatar(member: member, size: 40)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(member.name).foregroundStyle(.primary)
                                    Text(member.online
                                         ? "在线\(member.route.map { "（\($0)）" } ?? "")"
                                         : "离线，消息会等他打开 App")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if isGroup {
                                    Image(systemName: selected.contains(member.id)
                                          ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected.contains(member.id)
                                                         ? Color.green : Color.secondary)
                                        .font(.title3)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.caption).foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .disabled(busy)
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.red).font(.subheadline)
                }
            }
            .navigationTitle(isGroup ? "建群聊" : "发起单聊")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if isGroup {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(busy ? "创建中…" : "创建") { createGroup() }
                            .disabled(busy || selected.isEmpty)
                    }
                }
            }
        }
    }

    private func tap(_ member: ChatMember) {
        if isGroup {
            if selected.contains(member.id) { selected.remove(member.id) }
            else { selected.insert(member.id) }
            return
        }
        // 单聊：已有会话直接进，没有才建（不重复建一堆）
        if let existing = chat.conversations.first(where: {
            !$0.isGroup && $0.memberIds.contains(member.id)
        }) {
            dismiss()
            onCreated(existing)
            return
        }
        busy = true; error = nil
        Task {
            do {
                var ids = [member.id]
                if let me = chat.myMemberId { ids.append(me) }
                let conv = try await chat.createConversation(
                    memberIds: ids, title: "", isGroup: false)
                dismiss()
                onCreated(conv)
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }

    private func createGroup() {
        busy = true; error = nil
        Task {
            do {
                var ids = Array(selected)
                if let me = chat.myMemberId, !ids.contains(me) { ids.append(me) }
                let title = groupTitle.trimmingCharacters(in: .whitespaces)
                let conv = try await chat.createConversation(
                    memberIds: ids,
                    title: title.isEmpty ? "一家人" : title,
                    isGroup: true)
                dismiss()
                onCreated(conv)
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

// MARK: - 首次进聊天：选「我是XX」/ 新建成员

struct MemberPickSheet: View {
    @EnvironmentObject var chat: ChatStore
    @State private var newName = ""
    @State private var busy = false
    @State private var error: String? = nil

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("这台手机是谁在用？选好之后，发消息显示你的名字，家里人一看就知道。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if !chat.members.isEmpty {
                    Section("我是") {
                        ForEach(chat.members) { member in
                            Button { bind(existing: member.id) } label: {
                                HStack(spacing: 12) {
                                    ChatAvatar(member: member, size: 40)
                                    Text(member.name).foregroundStyle(.primary)
                                    Spacer()
                                    if busy { ProgressView() }
                                }
                            }
                            .disabled(busy)
                        }
                    }
                }
                Section("家里还没有我，新建") {
                    HStack {
                        TextField("你的名字（如：我 / 媳妇 / 爸爸）", text: $newName)
                        Button("就用这个") {
                            bind(existing: nil)
                        }
                        .disabled(busy || newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.red).font(.subheadline)
                }
            }
            .navigationTitle("你是谁")
            .navigationBarTitleDisplayMode(.inline)
            .dismissKeyboardToolbar()
        }
    }

    private func bind(existing: String?) {
        busy = true; error = nil
        Task {
            do {
                try await chat.bindMember(
                    existingId: existing,
                    newName: existing == nil
                        ? newName.trimmingCharacters(in: .whitespaces) : nil)
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

// MARK: - 会话页（气泡 + 输入栏 + 语音/视频按钮）

struct ChatDetailView: View {
    @EnvironmentObject var store: HubStore
    @EnvironmentObject var chat: ChatStore
    let convId: String

    @State private var draft = ""
    @State private var showAttachPanel = false
    @State private var showPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showImporter = false
    @State private var showCamera = false
    @State private var showGroupSettings = false
    @State private var previewURL: URL? = nil
    @State private var fullImage: ChatMessage? = nil
    @State private var loadingEarlier = false
    @FocusState private var inputFocused: Bool

    private var conv: ChatConversation? {
        chat.conversations.first { $0.id == convId }
    }
    private var messages: [ChatMessage] { chat.messagesByConv[convId] ?? [] }
    private var title: String { conv.map { chat.displayTitle($0) } ?? "聊天" }
    private var subtitle: String? {
        guard let conv else { return nil }
        if conv.isGroup {
            return "\(conv.memberIds.count) 人 · \(chat.onlineCount(conv)) 人在线"
        }
        if let other = chat.avatarMember(conv) {
            return other.online ? "在线\(other.route.map { "（\($0)）" } ?? "")" : "离线"
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            messageList
            if showAttachPanel { attachPanel }
            inputBar
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    if conv?.isGroup == true { showGroupSettings = true }
                } label: {
                    VStack(spacing: 0) {
                        Text(title).font(.headline).foregroundStyle(.primary)
                        if let subtitle {
                            Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(conv?.isGroup != true)
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { startCall(video: false) } label: {
                    Image(systemName: "phone.fill")
                }
                .accessibilityLabel("语音通话")
                Button { startCall(video: true) } label: {
                    Image(systemName: "video.fill")
                }
                .accessibilityLabel("视频通话")
            }
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { items in
            guard !items.isEmpty else { return }
            Task { await sendPhotos(items); photoItems = [] }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                Task { await sendFiles(urls) }
            }
        }
        .sheet(isPresented: $showCamera) {
            CameraPicker { image in
                if let data = image.jpegData(compressionQuality: 0.85) {
                    let name = "IMG_\(Int(Date().timeIntervalSince1970)).jpg"
                    Task {
                        await chat.sendAttachment(convId: convId, data: data,
                                                  name: name, isImage: true)
                    }
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showGroupSettings) {
            if let conv { GroupSettingsSheet(conv: conv) }
        }
        .fullScreenCover(item: $fullImage) { message in
            ChatImageViewer(message: message)
        }
        .quickLookPreview($previewURL)
        .onAppear { chat.openConversation(convId) }
        .onDisappear { chat.closeConversation(convId) }
    }

    // MARK: 消息流

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    if chat.hasMoreByConv[convId] == true {
                        Button {
                            Task { await loadEarlier() }
                        } label: {
                            if loadingEarlier { ProgressView() }
                            else { Text("查看更早的消息").font(.footnote) }
                        }
                        .padding(.top, 8)
                    }
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                        if shouldShowTime(at: index) {
                            Text(chatBubbleTime(message.date))
                                .font(.caption2).foregroundStyle(.white)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.black.opacity(0.18), in: Capsule())
                        }
                        ChatBubble(message: message,
                                   isMine: message.senderId == chat.myMemberId,
                                   showName: conv?.isGroup == true,
                                   onTapImage: { fullImage = message },
                                   onTapFile: { openFile(message) },
                                   onRetry: { chat.retry(message) })
                            .id(message.id)
                    }
                    Color.clear.frame(height: 1).id("chat-bottom")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear { scrollToBottom(proxy, animated: false) }
            .onChange(of: messages.last?.id) { _ in scrollToBottom(proxy, animated: true) }
            .onChange(of: inputFocused) { focused in
                if focused { scrollToBottom(proxy, animated: true) }
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo("chat-bottom", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
        }
    }

    private func shouldShowTime(at index: Int) -> Bool {
        guard index > 0 else { return true }
        return messages[index].date.timeIntervalSince(messages[index - 1].date) > 300
    }

    private func loadEarlier() async {
        guard !loadingEarlier,
              let oldest = messages.first(where: { $0.seq > 0 })?.seq else { return }
        loadingEarlier = true
        await chat.loadHistory(convId: convId, beforeSeq: oldest)
        loadingEarlier = false
    }

    // MARK: 输入栏（＋ / 输入框 / 语音 / 视频 / 发送）

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showAttachPanel.toggle() }
                if showAttachPanel { inputFocused = false }
            } label: {
                Image(systemName: showAttachPanel ? "xmark.circle.fill" : "plus.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("发图片或文件")

            TextField("发消息", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .focused($inputFocused)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color(.systemBackground),
                            in: RoundedRectangle(cornerRadius: 18))
                .onSubmit { sendDraft() }

            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // 没打字时两个通话按钮摆在输入框旁，家里人一眼找得到
                Button { startCall(video: false) } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 20))
                        .frame(width: 38, height: 38)
                        .foregroundStyle(.white)
                        .background(Color.green, in: Circle())
                }
                .accessibilityLabel("语音通话")
                Button { startCall(video: true) } label: {
                    Image(systemName: "video.fill")
                        .font(.system(size: 20))
                        .frame(width: 38, height: 38)
                        .foregroundStyle(.white)
                        .background(Color.blue, in: Circle())
                }
                .accessibilityLabel("视频通话")
            } else {
                Button { sendDraft() } label: {
                    Text("发送")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Color.green, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.bar)
    }

    private var attachPanel: some View {
        HStack(spacing: 28) {
            attachButton(icon: "photo.on.rectangle.fill", label: "相册") {
                showAttachPanel = false; showPhotos = true
            }
            attachButton(icon: "camera.fill", label: "拍照") {
                showAttachPanel = false; showCamera = true
            }
            attachButton(icon: "folder.fill", label: "文件") {
                showAttachPanel = false; showImporter = true
            }
            attachButton(icon: "phone.fill", label: "语音通话") {
                showAttachPanel = false; startCall(video: false)
            }
            attachButton(icon: "video.fill", label: "视频通话") {
                showAttachPanel = false; startCall(video: true)
            }
            Spacer()
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Color(.systemGroupedBackground))
    }

    private func attachButton(icon: String, label: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 24))
                    .frame(width: 56, height: 56)
                    .foregroundStyle(.primary)
                    .background(Color(.systemBackground),
                                in: RoundedRectangle(cornerRadius: 14))
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 动作

    private func sendDraft() {
        let text = draft
        draft = ""
        chat.sendText(convId: convId, text: text)
    }

    private func startCall(video: Bool) {
        guard let conv else { return }
        chat.startCall(conv: conv, video: video)
    }

    private func sendPhotos(_ items: [PhotosPickerItem]) async {
        for (i, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let type = item.supportedContentTypes.first
            let ext = type?.preferredFilenameExtension ?? "jpg"
            let isImage = type?.conforms(to: .image) ?? true
            let name = "\(isImage ? "IMG" : "VID")_\(Int(Date().timeIntervalSince1970))_\(i).\(ext)"
            await chat.sendAttachment(convId: convId, data: data,
                                      name: name, isImage: isImage)
        }
    }

    private func sendFiles(_ urls: [URL]) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            if let data = try? Data(contentsOf: url) {
                let ext = url.pathExtension.lowercased()
                let isImage = ["jpg", "jpeg", "png", "gif", "heic", "webp"].contains(ext)
                await chat.sendAttachment(convId: convId, data: data,
                                          name: url.lastPathComponent,
                                          isImage: isImage)
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    private func openFile(_ message: ChatMessage) {
        Task {
            do { previewURL = try await chat.downloadAttachment(message) }
            catch { store.showToast("打开失败：\(error.localizedDescription)") }
        }
    }
}

/// 气泡上方时间：今天 HH:mm，昨天 HH:mm，更早 M月d日 HH:mm
func chatBubbleTime(_ date: Date) -> String {
    let cal = Calendar.current
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "zh_CN")
    if cal.isDateInToday(date) { fmt.dateFormat = "HH:mm" }
    else if cal.isDateInYesterday(date) { fmt.dateFormat = "昨天 HH:mm" }
    else { fmt.dateFormat = "M月d日 HH:mm" }
    return fmt.string(from: date)
}

// MARK: - 气泡

struct ChatBubble: View {
    @EnvironmentObject var chat: ChatStore
    let message: ChatMessage
    let isMine: Bool
    let showName: Bool
    let onTapImage: () -> Void
    let onTapFile: () -> Void
    let onRetry: () -> Void

    var body: some View {
        if message.kind == .system || message.kind == .call {
            // 通话痕迹/系统提示：居中灰字（微信同款）
            HStack(spacing: 5) {
                if message.kind == .call {
                    Image(systemName: message.text.contains("视频")
                          ? "video.fill" : "phone.fill")
                        .font(.caption2)
                }
                Text(message.text).font(.caption)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Color.black.opacity(0.06), in: Capsule())
            .frame(maxWidth: .infinity)
        } else {
            HStack(alignment: .top, spacing: 8) {
                if isMine { Spacer(minLength: 48) }
                if !isMine {
                    ChatAvatar(member: chat.member(message.senderId),
                               title: message.senderName ?? "", size: 38)
                }
                VStack(alignment: isMine ? .trailing : .leading, spacing: 3) {
                    if showName && !isMine {
                        Text(message.senderName ?? chat.memberName(message.senderId))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(alignment: .center, spacing: 6) {
                        if isMine { sendStateMark }
                        bubbleContent
                    }
                }
                if isMine {
                    ChatAvatar(member: chat.me, title: "我", size: 38)
                }
                if !isMine { Spacer(minLength: 48) }
            }
        }
    }

    @ViewBuilder
    private var sendStateMark: some View {
        switch message.sendState {
        case .sending:
            ProgressView().controlSize(.small)
        case .failed:
            Button(action: onRetry) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.red).font(.title3)
            }
            .accessibilityLabel("发送失败，点按重发")
        case .sent:
            EmptyView()
        }
    }

    @ViewBuilder
    private var bubbleContent: some View {
        switch message.kind {
        case .image:
            ChatImageBubble(message: message)
                .onTapGesture { onTapImage() }
        case .file:
            Button(action: onTapFile) {
                HStack(spacing: 10) {
                    Image(systemName: fileIcon)
                        .font(.title2)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.fileName ?? "文件")
                            .font(.subheadline).foregroundStyle(.primary)
                            .lineLimit(2).multilineTextAlignment(.leading)
                        Text(message.size > 0 ? formatSize(message.size) : "点开查看")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .background(bubbleColor, in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
        default:
            Text(message.text)
                .font(.body)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(bubbleColor, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    /// 自己绿、对方白（深色模式自动适配）
    private var bubbleColor: Color {
        isMine ? Color(red: 0.58, green: 0.93, blue: 0.41).opacity(0.9)
               : Color(.systemBackground)
    }

    private var fileIcon: String {
        let ext = ((message.fileName ?? "") as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mov", "mkv", "avi": return "film.fill"
        case "mp3", "m4a", "wav", "flac": return "music.note"
        case "pdf": return "doc.richtext.fill"
        case "zip", "rar", "7z": return "archivebox.fill"
        default: return "doc.fill"
        }
    }
}

// MARK: - 图片气泡 / 大图（附件经中枢下载，本机缓存）

final class ChatImageCache {
    static let shared = ChatImageCache()
    private let cache = NSCache<NSString, UIImage>()
    func image(for path: String) -> UIImage? { cache.object(forKey: path as NSString) }
    func store(_ image: UIImage, for path: String) {
        cache.setObject(image, forKey: path as NSString)
    }
}

struct ChatImageBubble: View {
    @EnvironmentObject var chat: ChatStore
    let message: ChatMessage
    @State private var image: UIImage? = nil
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable().scaledToFit()
                    .frame(maxWidth: 220, maxHeight: 280)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(.secondarySystemFill))
                        .frame(width: 160, height: 120)
                    if failed {
                        VStack(spacing: 4) {
                            Image(systemName: "photo").foregroundStyle(.secondary)
                            Text("图片没加载出来").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView()
                    }
                }
            }
        }
        .task(id: message.path) { await load() }
    }

    private func load() async {
        guard let path = message.path else { failed = true; return }
        if let cached = ChatImageCache.shared.image(for: path) {
            image = cached; return
        }
        do {
            let data = try await chat.attachmentData(path: path)
            if let img = UIImage(data: data) {
                ChatImageCache.shared.store(img, for: path)
                image = img
            } else { failed = true }
        } catch { failed = true }
    }
}

struct ChatImageViewer: View {
    @EnvironmentObject var chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    let message: ChatMessage
    @State private var image: UIImage? = nil

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView().tint(.white)
            }
            VStack {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title).foregroundStyle(.white.opacity(0.85))
                    }
                    .padding()
                    .accessibilityLabel("关闭")
                }
                Spacer()
            }
        }
        .onTapGesture { dismiss() }
        .task {
            if let path = message.path {
                if let cached = ChatImageCache.shared.image(for: path) {
                    image = cached
                } else if let data = try? await chat.attachmentData(path: path) {
                    image = UIImage(data: data)
                }
            }
        }
    }
}

// MARK: - 群设置（成员/改名/加人/群通话）

struct GroupSettingsSheet: View {
    @EnvironmentObject var chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    let conv: ChatConversation
    @State private var title: String = ""
    @State private var showAdd = false

    private var current: ChatConversation {
        chat.conversations.first { $0.id == conv.id } ?? conv
    }
    private var notInGroup: [ChatMember] {
        chat.members.filter { !current.memberIds.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("群成员（\(current.memberIds.count) 人）") {
                    ForEach(current.memberIds, id: \.self) { memberId in
                        HStack(spacing: 12) {
                            ChatAvatar(member: chat.member(memberId),
                                       title: chat.memberName(memberId), size: 40)
                            Text(chat.memberName(memberId))
                            if memberId == chat.myMemberId {
                                Text("（我）").foregroundStyle(.secondary)
                            }
                            Spacer()
                            Circle()
                                .fill(chat.member(memberId)?.online == true ? .green : .gray)
                                .frame(width: 9, height: 9)
                            Text(chat.member(memberId)?.online == true ? "在线" : "离线")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !notInGroup.isEmpty {
                        Button { showAdd = true } label: {
                            Label("加家人进群", systemImage: "person.crop.circle.badge.plus")
                        }
                    }
                }
                Section("群名") {
                    HStack {
                        TextField("群名", text: $title)
                        Button("保存") {
                            let name = title.trimmingCharacters(in: .whitespaces)
                            if !name.isEmpty {
                                Task { await chat.renameConversation(conv.id, title: name) }
                            }
                        }
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty
                                  || title == current.title)
                    }
                }
                Section {
                    Button {
                        dismiss()
                        chat.startCall(conv: current, video: false)
                    } label: {
                        Label("群语音通话", systemImage: "phone.fill")
                    }
                    Button {
                        dismiss()
                        chat.startCall(conv: current, video: true)
                    } label: {
                        Label("群视频通话", systemImage: "video.fill")
                    }
                }
            }
            .navigationTitle("群设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { title = current.title }
            .sheet(isPresented: $showAdd) {
                AddMembersSheet(convId: conv.id, candidates: notInGroup)
            }
        }
    }
}

struct AddMembersSheet: View {
    @EnvironmentObject var chat: ChatStore
    @Environment(\.dismiss) private var dismiss
    let convId: String
    let candidates: [ChatMember]
    @State private var selected: Set<String> = []
    @State private var busy = false

    var body: some View {
        NavigationStack {
            List(candidates) { member in
                Button {
                    if selected.contains(member.id) { selected.remove(member.id) }
                    else { selected.insert(member.id) }
                } label: {
                    HStack(spacing: 12) {
                        ChatAvatar(member: member, size: 40)
                        Text(member.name).foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: selected.contains(member.id)
                              ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected.contains(member.id)
                                             ? Color.green : Color.secondary)
                            .font(.title3)
                    }
                }
            }
            .navigationTitle("加家人进群")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "添加中…" : "添加") {
                        busy = true
                        Task {
                            await chat.addMembers(convId, memberIds: Array(selected))
                            busy = false
                            dismiss()
                        }
                    }
                    .disabled(busy || selected.isEmpty)
                }
            }
        }
    }
}

// MARK: - 来电页（全屏，微信式大头像 + 接听/拒绝）

struct IncomingCallView: View {
    @EnvironmentObject var chat: ChatStore
    let event: ChatCallEvent

    private var callerName: String {
        event.fromName ?? chat.memberName(event.fromId)
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.10, green: 0.16, blue: 0.24),
                                    Color(red: 0.05, green: 0.08, blue: 0.12)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 18) {
                Spacer()
                ChatAvatar(member: chat.member(event.fromId),
                           title: callerName, size: 104)
                Text(callerName)
                    .font(.largeTitle.bold()).foregroundStyle(.white)
                Text(event.video ? "邀请你视频通话" : "邀请你语音通话")
                    .font(.title3).foregroundStyle(.white.opacity(0.75))
                Spacer()
                HStack(spacing: 72) {
                    VStack(spacing: 10) {
                        Button { chat.rejectCall(event) } label: {
                            Image(systemName: "phone.down.fill")
                                .font(.system(size: 30)).foregroundStyle(.white)
                                .frame(width: 72, height: 72)
                                .background(Color.red, in: Circle())
                        }
                        Text("拒绝").foregroundStyle(.white)
                    }
                    VStack(spacing: 10) {
                        Button { chat.answerCall(event) } label: {
                            Image(systemName: event.video ? "video.fill" : "phone.fill")
                                .font(.system(size: 30)).foregroundStyle(.white)
                                .frame(width: 72, height: 72)
                                .background(Color.green, in: Circle())
                        }
                        Text("接听").foregroundStyle(.white)
                    }
                }
                .padding(.bottom, 56)
            }
        }
    }
}

// MARK: - 拍照（UIImagePickerController 包装）

struct CameraPicker: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let onImage: (UIImage) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera)
            ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate,
                             UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                parent.onImage(image)
            }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}
