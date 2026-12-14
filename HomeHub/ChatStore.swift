import Foundation
import SwiftUI

// MARK: - 家庭聊天（微信式 · 数据全在家里中枢）
//
// 契约按《家庭聊天设计-2026-12-14》第 4 节长轮询 API，全部走现有
// session 鉴权（X-Session 头，地址/线路复用 HubStore：家里局域网、
// 出门 Tailscale 本机代理）。服务端聊天接口落地前（404），聊天页
// 显示「中枢还没升级」而不是崩或假装连通。
//
// 接口（字段名做容错解码，服务端用哪套命名都能吃）：
//   GET  /api/chat/bootstrap   成员/会话/未读/我的 member_id/当前 seq
//   GET  /api/chat/history?conv=&before_seq=&limit=50
//   POST /api/chat/send        {conv_id,text,client_msg_id} 防重发
//   POST /api/chat/upload?conv=&name=&kind=image|file&client_msg_id=
//                              原始字节直传（同 /api/upload 风格），
//                              服务端落共享盘「聊天文件」并生成消息
//   GET  /api/chat/poll?since= 长轮询（服务端挂起≤25s）：新消息/
//                              来电信令/已读回执，收到立刻再挂
//   POST /api/chat/read        {conv_id,seq}
//   POST /api/chat/conversation {action:create|rename|add|pin,...}
//   POST /api/chat/member      {member_id} 选我是XX / {name,color} 新建
//                              （设计第 1 节成员绑定，API 表未单列，补此口）
//   POST /api/call/invite|answer|hangup {conv_id,video,call_id}
// 附件下载复用现有 GET /api/download?path=（消息 path 是共享盘相对路径）。
// 通话画面复用 CallView（中枢 /call 页，带 conv/video 参数分房间）。

// MARK: 容错解码小件（id 可能是字符串也可能是数字，时间可能是秒也可能是毫秒）

struct FlexibleID: Decodable, Hashable {
    let value: String
    init(_ value: String) { self.value = value }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let i = try? c.decode(Int64.self) { value = String(i) }
        else { value = "" }
    }
}

extension KeyedDecodingContainer {
    /// 按候选键名依次找，第一个能解出来的为准
    func flexString(_ keys: [Key]) -> String? {
        for key in keys {
            if let v = try? decodeIfPresent(String.self, forKey: key), let v, !v.isEmpty { return v }
            if let v = try? decodeIfPresent(Int64.self, forKey: key), let v { return String(v) }
        }
        return nil
    }
    func flexInt64(_ keys: [Key]) -> Int64? {
        for key in keys {
            if let v = try? decodeIfPresent(Int64.self, forKey: key), let v { return v }
            if let v = try? decodeIfPresent(String.self, forKey: key), let v, let n = Int64(v) { return n }
            if let v = try? decodeIfPresent(Double.self, forKey: key), let v { return Int64(v) }
        }
        return nil
    }
    func flexBool(_ keys: [Key]) -> Bool? {
        for key in keys {
            if let v = try? decodeIfPresent(Bool.self, forKey: key), let v { return v }
            if let v = try? decodeIfPresent(Int.self, forKey: key), let v { return v != 0 }
        }
        return nil
    }
    /// 数组字段：缺失/类型不对一律空数组，不让整包解码失败
    func flexArray<T: Decodable>(_ type: [T].Type, _ key: Key) -> [T] {
        ((try? decodeIfPresent(type, forKey: key)) ?? nil) ?? []
    }
    /// 时间戳：秒/毫秒都认，统一成 Date
    func flexDate(_ keys: [Key]) -> Date? {
        for key in keys {
            if let v = try? decodeIfPresent(Double.self, forKey: key), let v, v > 0 {
                return Date(timeIntervalSince1970: v > 10_000_000_000 ? v / 1000 : v)
            }
            if let v = try? decodeIfPresent(String.self, forKey: key), let v,
               let d = ISO8601DateFormatter().date(from: v) { return d }
        }
        return nil
    }
}

// MARK: 模型

struct ChatMember: Identifiable, Decodable, Hashable {
    let id: String
    var name: String
    var colorHex: String?
    var online: Bool
    var route: String?          // 局域网 / 外网（服务端按来源 IP 判断）

    enum CodingKeys: String, CodingKey {
        case id, member_id, name, color, online, route, via
    }
    init(id: String, name: String, colorHex: String? = nil,
         online: Bool = false, route: String? = nil) {
        self.id = id; self.name = name; self.colorHex = colorHex
        self.online = online; self.route = route
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString([.id, .member_id]) ?? ""
        name = c.flexString([.name]) ?? "家人"
        colorHex = c.flexString([.color])
        online = c.flexBool([.online]) ?? false
        route = c.flexString([.route, .via])
    }
    /// 头像底色：服务端给了颜色用服务端的，没给按 id 稳定取色
    var avatarColor: Color {
        if let hex = colorHex, let color = Color(hex: hex) { return color }
        let palette: [Color] = [.blue, .green, .orange, .pink, .purple,
                                .teal, .indigo, .brown]
        let sum = id.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return palette[abs(sum) % palette.count]
    }
    var initial: String { String(name.prefix(1)) }
}

extension Color {
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt64(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }
}

enum ChatMessageKind: String {
    case text, image, file, call, system
    init(raw: String?) {
        switch (raw ?? "text").lowercased() {
        case "image", "photo", "picture": self = .image
        case "file", "video", "audio", "voice": self = .file
        case "call", "voip": self = .call
        case "system", "notice": self = .system
        default: self = .text
        }
    }
}

enum ChatSendState { case sent, sending, failed }

struct ChatMessage: Identifiable, Decodable, Hashable {
    var seq: Int64                 // 全局递增；本地待发为 0
    var convId: String
    var senderId: String
    var senderName: String?
    var kind: ChatMessageKind
    var text: String
    var path: String?              // 附件在共享盘的相对路径
    var fileName: String?
    var size: Int64
    var date: Date
    var clientMsgId: String?
    var sendState: ChatSendState = .sent

    var id: String {
        if seq > 0 { return "seq-\(seq)" }
        return "local-\(clientMsgId ?? UUID().uuidString)"
    }

    enum CodingKeys: String, CodingKey {
        case seq, conv_id, conversation_id, conv
        case sender_id, from, member_id, sender_name, from_name
        case type, kind, text, body, content
        case path, file_path, file_name, name, size
        case ts, created_at, time, client_msg_id
    }
    init(seq: Int64, convId: String, senderId: String, senderName: String? = nil,
         kind: ChatMessageKind, text: String, path: String? = nil,
         fileName: String? = nil, size: Int64 = 0, date: Date = Date(),
         clientMsgId: String? = nil, sendState: ChatSendState = .sent) {
        self.seq = seq; self.convId = convId; self.senderId = senderId
        self.senderName = senderName; self.kind = kind; self.text = text
        self.path = path; self.fileName = fileName; self.size = size
        self.date = date; self.clientMsgId = clientMsgId; self.sendState = sendState
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = c.flexInt64([.seq]) ?? 0
        convId = c.flexString([.conv_id, .conversation_id, .conv]) ?? ""
        senderId = c.flexString([.sender_id, .from, .member_id]) ?? ""
        senderName = c.flexString([.sender_name, .from_name])
        kind = ChatMessageKind(raw: c.flexString([.type, .kind]))
        text = c.flexString([.text, .body, .content]) ?? ""
        path = c.flexString([.path, .file_path])
        fileName = c.flexString([.file_name, .name])
        size = c.flexInt64([.size]) ?? 0
        date = c.flexDate([.ts, .created_at, .time]) ?? Date()
        clientMsgId = c.flexString([.client_msg_id])
        // 图片/文件消息服务端可能只给 path 不给 type，按扩展名兜底
        if kind == .text, let p = path {
            let ext = (p as NSString).pathExtension.lowercased()
            kind = ["jpg", "jpeg", "png", "gif", "heic", "webp"].contains(ext) ? .image : .file
        }
        if fileName == nil, let p = path { fileName = (p as NSString).lastPathComponent }
    }

    /// 会话列表里的一行预览（微信式：[图片] / [文件] 名字）
    var preview: String {
        switch kind {
        case .text, .call, .system: return text
        case .image: return "[图片]"
        case .file: return "[文件] \(fileName ?? text)"
        }
    }
}

struct ChatConversation: Identifiable, Decodable, Hashable {
    let id: String
    var isGroup: Bool
    var title: String
    var memberIds: [String]
    var pinned: Bool
    var unread: Int
    var lastMessage: ChatMessage?
    var lastSeq: Int64
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, conv_id, type, kind, title, name
        case member_ids, members, pinned, unread, unread_count
        case last_message, last_seq, updated_at, ts
    }
    init(id: String, isGroup: Bool, title: String, memberIds: [String],
         pinned: Bool = false, unread: Int = 0, lastMessage: ChatMessage? = nil,
         lastSeq: Int64 = 0, updatedAt: Date = Date()) {
        self.id = id; self.isGroup = isGroup; self.title = title
        self.memberIds = memberIds; self.pinned = pinned; self.unread = unread
        self.lastMessage = lastMessage; self.lastSeq = lastSeq; self.updatedAt = updatedAt
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString([.id, .conv_id]) ?? ""
        let type = (c.flexString([.type, .kind]) ?? "").lowercased()
        memberIds = c.flexArray([FlexibleID].self, .member_ids).map(\.value)
        // members 可能是 id 数组，也可能是成员对象数组
        if memberIds.isEmpty {
            memberIds = c.flexArray([ChatMember].self, .members).map(\.id)
        }
        if memberIds.isEmpty {
            memberIds = c.flexArray([FlexibleID].self, .members).map(\.value)
        }
        isGroup = type == "group" || memberIds.count > 2
        title = c.flexString([.title, .name]) ?? ""
        pinned = c.flexBool([.pinned]) ?? false
        unread = Int(c.flexInt64([.unread, .unread_count]) ?? 0)
        lastMessage = try? c.decodeIfPresent(ChatMessage.self, forKey: .last_message) ?? nil
        lastSeq = c.flexInt64([.last_seq]) ?? lastMessage?.seq ?? 0
        updatedAt = c.flexDate([.updated_at, .ts]) ?? lastMessage?.date ?? Date()
    }
}

/// 来电信令（poll events 里下发）
struct ChatCallEvent: Decodable, Hashable, Identifiable {
    var type: String               // call_invite / call_cancel / call_answered / call_hangup
    var callId: String
    var convId: String
    var fromId: String
    var fromName: String?
    var video: Bool
    var id: String { convId + "-" + callId + "-" + fromId }

    enum CodingKeys: String, CodingKey {
        case type, kind, call_id, conv_id, conversation_id
        case from, from_id, sender_id, from_name, sender_name, video
    }
    init(type: String, callId: String, convId: String, fromId: String,
         fromName: String? = nil, video: Bool) {
        self.type = type; self.callId = callId; self.convId = convId
        self.fromId = fromId; self.fromName = fromName; self.video = video
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (c.flexString([.type, .kind]) ?? "").lowercased()
        callId = c.flexString([.call_id]) ?? ""
        convId = c.flexString([.conv_id, .conversation_id]) ?? ""
        fromId = c.flexString([.from, .from_id, .sender_id]) ?? ""
        fromName = c.flexString([.from_name, .sender_name])
        video = c.flexBool([.video]) ?? true
    }
}

// MARK: 接口响应壳

private struct ChatBootstrap: Decodable {
    var myMemberId: String?
    var members: [ChatMember]
    var conversations: [ChatConversation]
    var seq: Int64
    enum CodingKeys: String, CodingKey {
        case my_member_id, member_id, me, members, conversations, seq, last_seq
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        myMemberId = c.flexString([.my_member_id, .member_id])
            ?? (try? c.decodeIfPresent(ChatMember.self, forKey: .me))??.id
        members = c.flexArray([ChatMember].self, .members)
        conversations = c.flexArray([ChatConversation].self, .conversations)
        seq = c.flexInt64([.seq, .last_seq]) ?? 0
    }
}

private struct ChatHistory: Decodable {
    var messages: [ChatMessage]
    var hasMore: Bool
    enum CodingKeys: String, CodingKey { case messages, has_more }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        messages = c.flexArray([ChatMessage].self, .messages)
        hasMore = c.flexBool([.has_more]) ?? (messages.count >= 50)
    }
}

private struct ChatPoll: Decodable {
    var seq: Int64
    var messages: [ChatMessage]
    var events: [ChatCallEvent]
    var conversations: [ChatConversation]?
    enum CodingKeys: String, CodingKey {
        case seq, next_since, messages, events, calls, conversations
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = c.flexInt64([.seq, .next_since]) ?? 0
        messages = c.flexArray([ChatMessage].self, .messages)
        events = c.flexArray([ChatCallEvent].self, .events)
        if events.isEmpty { events = c.flexArray([ChatCallEvent].self, .calls) }
        conversations = try? c.decodeIfPresent([ChatConversation].self,
                                               forKey: .conversations) ?? nil
    }
}

private struct ChatSendResult: Decodable {
    var message: ChatMessage?
    var seq: Int64
    enum CodingKeys: String, CodingKey { case message, seq }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        message = try? c.decodeIfPresent(ChatMessage.self, forKey: .message) ?? nil
        seq = c.flexInt64([.seq]) ?? message?.seq ?? 0
        // 服务端也可能直接把消息本体当响应
        if message == nil, seq > 0,
           let bare = try? ChatMessage(from: decoder), !bare.convId.isEmpty {
            message = bare
        }
    }
}

private struct ChatConversationResult: Decodable {
    var conversation: ChatConversation?
    enum CodingKeys: String, CodingKey { case conversation }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversation = try? c.decodeIfPresent(ChatConversation.self,
                                              forKey: .conversation) ?? nil
        if conversation == nil,
           let bare = try? ChatConversation(from: decoder), !bare.id.isEmpty {
            conversation = bare
        }
    }
}

private struct ChatMemberResult: Decodable {
    var member: ChatMember?
    var myMemberId: String?
    enum CodingKeys: String, CodingKey { case member, my_member_id, member_id }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        member = try? c.decodeIfPresent(ChatMember.self, forKey: .member) ?? nil
        myMemberId = c.flexString([.my_member_id, .member_id]) ?? member?.id
    }
}

enum ChatError: LocalizedError {
    case notSupported          // 中枢还没聊天接口（404）
    case message(String)
    var errorDescription: String? {
        switch self {
        case .notSupported: return "电脑上的中枢还没升级聊天服务"
        case .message(let m): return m
        }
    }
}

// MARK: - ChatStore（状态 + 长轮询）

@MainActor
final class ChatStore: ObservableObject {
    /// HubStore 由 ContentView 注入（地址/session/线路都归它管）
    weak var hub: HubStore?

    @Published var members: [ChatMember] = []
    @Published var conversations: [ChatConversation] = []
    @Published var myMemberId: String? = nil
    @Published var messagesByConv: [String: [ChatMessage]] = [:]
    @Published var hasMoreByConv: [String: Bool] = [:]
    /// 正在看的会话：它的新消息不计未读、直接报已读
    @Published var openConvId: String? = nil
    /// 来电（全屏接听页）；接听后转 activeCall 打开通话页
    @Published var incomingCall: ChatCallEvent? = nil
    @Published var activeCall: ActiveCall? = nil
    @Published var loading = false
    /// 中枢还没聊天接口（旧版桌面端）：聊天页显示升级提示，不反复报错
    @Published var notSupported = false
    @Published var lastError: String? = nil

    struct ActiveCall: Identifiable, Hashable {
        let convId: String
        let title: String
        let video: Bool
        var id: String { convId + (video ? "-v" : "-a") }
    }

    private var lastSeq: Int64 = 0
    private var bootstrapped = false
    private var pollTask: Task<Void, Never>? = nil
    private var foreground = false
    /// 本机置顶（服务端 pinned 之外再叠一层，本机立刻生效）
    @AppStorage("chat_pinned_convs") private var pinnedRaw: String = ""
    private var localPinned: Set<String> {
        get { Set(pinnedRaw.split(separator: ",").map(String.init)) }
        set { pinnedRaw = newValue.sorted().joined(separator: ",") }
    }

    var totalUnread: Int { conversations.reduce(0) { $0 + $1.unread } }
    var needsMemberPick: Bool { bootstrapped && (myMemberId ?? "").isEmpty }
    var me: ChatMember? { members.first { $0.id == myMemberId } }

    func member(_ id: String) -> ChatMember? { members.first { $0.id == id } }
    func memberName(_ id: String) -> String {
        if id == myMemberId { return me?.name ?? "我" }
        return member(id)?.name ?? "家人"
    }

    /// 会话显示名：群用群名；单聊用对方成员名（服务端 title 兜底）
    func displayTitle(_ conv: ChatConversation) -> String {
        if conv.isGroup {
            return conv.title.isEmpty ? "群聊" : conv.title
        }
        if let other = conv.memberIds.first(where: { $0 != myMemberId }),
           let m = member(other) { return m.name }
        return conv.title.isEmpty ? "聊天" : conv.title
    }
    /// 单聊对方 / 群聊代表成员（头像用）
    func avatarMember(_ conv: ChatConversation) -> ChatMember? {
        if conv.isGroup { return nil }
        guard let other = conv.memberIds.first(where: { $0 != myMemberId }) else { return nil }
        return member(other)
    }
    func onlineCount(_ conv: ChatConversation) -> Int {
        conv.memberIds.filter { member($0)?.online == true }.count
    }

    var sortedConversations: [ChatConversation] {
        conversations.sorted {
            let pa = $0.pinned || localPinned.contains($0.id)
            let pb = $1.pinned || localPinned.contains($1.id)
            if pa != pb { return pa }
            return $0.updatedAt > $1.updatedAt
        }
    }
    func isPinned(_ conv: ChatConversation) -> Bool {
        conv.pinned || localPinned.contains(conv.id)
    }

    // MARK: 生命周期（ContentView 按前后台驱动）

    func attach(hub: HubStore) {
        if self.hub !== hub { self.hub = hub }
    }

    func start() {
        foreground = true
        guard pollTask == nil, hub?.isPaired == true else { return }
        pollTask = Task { [weak self] in await self?.runLoop() }
    }

    func stop() {
        foreground = false
        pollTask?.cancel()
        pollTask = nil
    }

    /// 长轮询主循环：先 bootstrap 拉全量，再 poll 挂着收增量；
    /// 断线退避重连（2→5→10→30s），回前台/切线路后立刻重挂。
    private func runLoop() async {
        var backoff: UInt64 = 2
        while foreground && !Task.isCancelled {
            // 解除配对后停轮询，别拿着空 session 空转重试
            guard hub?.isPaired == true else { break }
            do {
                if !bootstrapped { try await bootstrap() }
                let poll = try await fetchPoll()
                apply(poll)
                backoff = 2
                notSupported = false
                lastError = nil
            } catch is CancellationError {
                break
            } catch ChatError.notSupported {
                notSupported = true
                bootstrapped = false
                // 旧版中枢没有聊天：慢重试（升级重启后自动恢复），不刷屏
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            } catch {
                lastError = error.localizedDescription
                bootstrapped = false   // 重连先 bootstrap 对齐未读/成员
                try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
                backoff = min(backoff * 2, 30)
                // 线路可能变了（回家/出门）：让 HubStore 探一轮切好入口
                await hub?.checkStatus()
            }
        }
        pollTask = nil
    }

    func refresh() async {
        do {
            try await bootstrap()
            notSupported = false
            lastError = nil
            if pollTask == nil { start() }
        } catch ChatError.notSupported {
            notSupported = true
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: 网络小件（地址/session 每次现取，线路切换自动跟随）

    private func makeRequest(_ path: String, method: String = "GET",
                             body: Data? = nil,
                             contentType: String? = "application/json",
                             timeout: TimeInterval = 20) throws -> URLRequest {
        guard let hub, hub.isPaired, let base = hub.baseURL,
              let url = URL(string: base.absoluteString + path) else {
            throw ChatError.message("还没配对中枢，先去设置里配对")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue(hub.session, forHTTPHeaderField: "X-Session")
        if let body {
            req.httpBody = body
            if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        }
        return req
    }

    private func perform<T: Decodable>(_ req: URLRequest, as type: T.Type) async throws -> T {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { throw ChatError.notSupported }
        if code == 401 { throw ChatError.message("会话失效，请重新配对") }
        if code >= 400 {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw ChatError.message(msg ?? "请求失败（HTTP \(code)）")
        }
        hub?.markConnected()
        if data.isEmpty, let empty = "{}".data(using: .utf8) {
            return try JSONDecoder().decode(T.self, from: empty)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func jsonBody(_ dict: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
    }

    static func encode(_ value: String) -> String { HubStore.queryEncode(value) }

    // MARK: bootstrap / poll / history

    private func bootstrap() async throws {
        let result: ChatBootstrap = try await perform(
            try makeRequest("/api/chat/bootstrap"), as: ChatBootstrap.self)
        members = result.members
        conversations = result.conversations
        if let mine = result.myMemberId, !mine.isEmpty { myMemberId = mine }
        // seq 以服务端为准，但不能倒退到已收消息之前
        lastSeq = max(lastSeq, result.seq,
                      conversations.map(\.lastSeq).max() ?? 0)
        bootstrapped = true
        // 正在看的会话未读清零（bootstrap 可能带回旧未读）
        if let open = openConvId { clearUnread(open) }
    }

    private func fetchPoll() async throws -> ChatPoll {
        // 服务端挂起≤25s，客户端超时给 35s；取消（切后台）立刻断开
        try await perform(
            try makeRequest("/api/chat/poll?since=\(lastSeq)", timeout: 35),
            as: ChatPoll.self)
    }

    private func apply(_ poll: ChatPoll) {
        if let convs = poll.conversations, !convs.isEmpty {
            conversations = convs
            if let open = openConvId { clearUnread(open) }
        }
        for message in poll.messages { applyIncoming(message) }
        for event in poll.events { applyCallEvent(event) }
        if poll.seq > lastSeq { lastSeq = poll.seq }
    }

    private func applyIncoming(_ message: ChatMessage) {
        if message.seq > lastSeq { lastSeq = message.seq }
        // 进消息缓存（去重：同 seq 或同 client_msg_id 的本地待发被正式消息替换）
        var list = messagesByConv[message.convId] ?? []
        if let idx = list.firstIndex(where: {
            ($0.seq > 0 && $0.seq == message.seq)
                || ($0.clientMsgId != nil && $0.clientMsgId == message.clientMsgId)
        }) {
            list[idx] = message
        } else {
            list.append(message)
        }
        list.sort { ($0.seq == 0 ? Int64.max : $0.seq) < ($1.seq == 0 ? Int64.max : $1.seq) }
        messagesByConv[message.convId] = list

        // 更新会话列表：最后一条/时间/未读
        let mine = message.senderId == myMemberId
        if let idx = conversations.firstIndex(where: { $0.id == message.convId }) {
            conversations[idx].lastMessage = message
            conversations[idx].lastSeq = max(conversations[idx].lastSeq, message.seq)
            conversations[idx].updatedAt = message.date
            if !mine && openConvId != message.convId {
                conversations[idx].unread += 1
            }
        } else {
            // 新会话（别人刚建的群）：先占位，下轮 bootstrap/poll 对齐全量
            conversations.append(ChatConversation(
                id: message.convId, isGroup: false, title: "",
                memberIds: [message.senderId],
                unread: (!mine && openConvId != message.convId) ? 1 : 0,
                lastMessage: message, lastSeq: message.seq,
                updatedAt: message.date))
            Task { await refresh() }
        }
        if openConvId == message.convId && !mine {
            Task { await markRead(convId: message.convId, seq: message.seq) }
        }
    }

    private func applyCallEvent(_ event: ChatCallEvent) {
        switch event.type {
        case "call_invite", "invite", "incoming_call":
            // 自己发的邀请不弹自己；已在通话中不重复弹
            guard event.fromId != myMemberId, activeCall == nil else { return }
            incomingCall = event
        case "call_cancel", "call_answered", "call_hangup", "cancel", "hangup":
            // 别的设备接了/对方挂了：来电页自动收起（微信同款）
            if incomingCall?.callId == event.callId
                || incomingCall?.convId == event.convId {
                incomingCall = nil
            }
        default:
            break
        }
    }

    func loadHistory(convId: String, beforeSeq: Int64? = nil) async {
        var path = "/api/chat/history?conv=\(Self.encode(convId))&limit=50"
        if let beforeSeq, beforeSeq > 0 { path += "&before_seq=\(beforeSeq)" }
        do {
            let result: ChatHistory = try await perform(
                try makeRequest(path), as: ChatHistory.self)
            var list = messagesByConv[convId] ?? []
            let known = Set(list.filter { $0.seq > 0 }.map(\.seq))
            list.append(contentsOf: result.messages.filter { !known.contains($0.seq) })
            list.sort { ($0.seq == 0 ? Int64.max : $0.seq) < ($1.seq == 0 ? Int64.max : $1.seq) }
            messagesByConv[convId] = list
            hasMoreByConv[convId] = result.hasMore
            if let maxSeq = result.messages.map(\.seq).max(), maxSeq > lastSeq {
                lastSeq = maxSeq
            }
        } catch ChatError.notSupported {
            notSupported = true
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: 已读

    private func clearUnread(_ convId: String) {
        if let idx = conversations.firstIndex(where: { $0.id == convId }) {
            conversations[idx].unread = 0
        }
    }

    func markRead(convId: String, seq: Int64? = nil) async {
        clearUnread(convId)
        let target = seq
            ?? conversations.first(where: { $0.id == convId })?.lastSeq
            ?? messagesByConv[convId]?.map(\.seq).max() ?? 0
        guard target > 0 else { return }
        _ = try? await perform(
            try makeRequest("/api/chat/read", method: "POST",
                            body: jsonBody(["conv_id": convId, "seq": target])),
            as: ChatSendResult.self)
    }

    func openConversation(_ convId: String) {
        openConvId = convId
        Task {
            if (messagesByConv[convId] ?? []).isEmpty {
                await loadHistory(convId: convId)
            }
            await markRead(convId: convId)
        }
    }

    func closeConversation(_ convId: String) {
        if openConvId == convId { openConvId = nil }
    }

    // MARK: 发消息（乐观上屏，失败可点重试，client_msg_id 防重发）

    func sendText(convId: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let clientId = UUID().uuidString
        let local = ChatMessage(seq: 0, convId: convId,
                                senderId: myMemberId ?? "",
                                senderName: me?.name, kind: .text,
                                text: trimmed, clientMsgId: clientId,
                                sendState: .sending)
        appendLocal(local)
        Task { await deliverText(local) }
    }

    private func appendLocal(_ message: ChatMessage) {
        var list = messagesByConv[message.convId] ?? []
        list.append(message)
        messagesByConv[message.convId] = list
        if let idx = conversations.firstIndex(where: { $0.id == message.convId }) {
            conversations[idx].lastMessage = message
            conversations[idx].updatedAt = message.date
        }
    }

    private func deliverText(_ local: ChatMessage) async {
        do {
            let result: ChatSendResult = try await perform(
                try makeRequest("/api/chat/send", method: "POST", body: jsonBody([
                    "conv_id": local.convId, "text": local.text,
                    "client_msg_id": local.clientMsgId ?? "",
                ])), as: ChatSendResult.self)
            if let formal = result.message {
                applyIncoming(formal)
            } else if result.seq > 0 {
                var sent = local
                sent.seq = result.seq
                sent.sendState = .sent
                applyIncoming(sent)
            } else {
                updateLocalState(local, .sent)
            }
        } catch {
            updateLocalState(local, .failed)
            if case ChatError.notSupported = error { notSupported = true }
        }
    }

    private func updateLocalState(_ local: ChatMessage, _ state: ChatSendState) {
        guard var list = messagesByConv[local.convId],
              let idx = list.firstIndex(where: { $0.clientMsgId == local.clientMsgId })
        else { return }
        list[idx].sendState = state
        messagesByConv[local.convId] = list
    }

    /// 点失败的红色感叹号重发（文字直接重发；附件需重新选文件）
    func retry(_ message: ChatMessage) {
        guard message.kind == .text else {
            hub?.showToast("附件没发出去，请重新选择发送")
            return
        }
        updateLocalState(message, .sending)
        Task { await deliverText(message) }
    }

    /// 发图片/文件：原始字节直传，中枢落共享盘并生成消息
    func sendAttachment(convId: String, data: Data, name: String,
                        isImage: Bool) async {
        let clientId = UUID().uuidString
        let local = ChatMessage(seq: 0, convId: convId,
                                senderId: myMemberId ?? "",
                                senderName: me?.name,
                                kind: isImage ? .image : .file,
                                text: "", fileName: name,
                                size: Int64(data.count),
                                clientMsgId: clientId, sendState: .sending)
        appendLocal(local)
        let path = "/api/chat/upload?conv=\(Self.encode(convId))"
            + "&name=\(Self.encode(name))"
            + "&kind=\(isImage ? "image" : "file")"
            + "&client_msg_id=\(Self.encode(clientId))"
        do {
            let result: ChatSendResult = try await perform(
                try makeRequest(path, method: "POST", body: data,
                                contentType: "application/octet-stream",
                                timeout: 300),
                as: ChatSendResult.self)
            if let formal = result.message {
                applyIncoming(formal)
            } else if result.seq > 0 {
                var sent = local
                sent.seq = result.seq
                sent.sendState = .sent
                applyIncoming(sent)
            } else {
                updateLocalState(local, .sent)
            }
        } catch {
            updateLocalState(local, .failed)
            hub?.showToast("发送失败：\(error.localizedDescription)")
        }
    }

    /// 附件字节（图片气泡/文件预览）：复用共享下载口
    func attachmentData(path: String) async throws -> Data {
        let req = try makeRequest("/api/download?path=\(Self.encode(path))",
                                  timeout: 120)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code >= 400 { throw ChatError.message("下载失败（HTTP \(code)）") }
        hub?.markConnected()
        return data
    }

    /// 下载附件到临时文件给 QuickLook/分享（同 FilesView 做法）
    func downloadAttachment(_ message: ChatMessage) async throws -> URL {
        guard let path = message.path else {
            throw ChatError.message("这条消息没有附件路径")
        }
        let data = try await attachmentData(path: path)
        let name = message.fileName ?? (path as NSString).lastPathComponent
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("homehub-chat")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name.isEmpty ? "文件" : name)
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: 建会话 / 群管理 / 成员绑定

    func createConversation(memberIds: [String], title: String,
                            isGroup: Bool) async throws -> ChatConversation {
        let result: ChatConversationResult = try await perform(
            try makeRequest("/api/chat/conversation", method: "POST", body: jsonBody([
                "action": "create",
                "type": isGroup ? "group" : "dm",
                "title": title,
                "member_ids": memberIds,
            ])), as: ChatConversationResult.self)
        if let conv = result.conversation {
            if let idx = conversations.firstIndex(where: { $0.id == conv.id }) {
                conversations[idx] = conv
            } else {
                conversations.append(conv)
            }
            return conv
        }
        // 服务端只回 ok：刷新全量后按成员找
        await refresh()
        if let found = conversations.first(where: {
            Set($0.memberIds) == Set(memberIds) && $0.isGroup == isGroup
        }) { return found }
        throw ChatError.message("会话建好了但没拿到，请下拉刷新看看")
    }

    func renameConversation(_ convId: String, title: String) async {
        if let idx = conversations.firstIndex(where: { $0.id == convId }) {
            conversations[idx].title = title
        }
        _ = try? await perform(
            try makeRequest("/api/chat/conversation", method: "POST", body: jsonBody([
                "action": "rename", "conv_id": convId, "title": title,
            ])), as: ChatConversationResult.self)
    }

    func addMembers(_ convId: String, memberIds: [String]) async {
        _ = try? await perform(
            try makeRequest("/api/chat/conversation", method: "POST", body: jsonBody([
                "action": "add", "conv_id": convId, "member_ids": memberIds,
            ])), as: ChatConversationResult.self)
        await refresh()
    }

    func togglePin(_ conv: ChatConversation) {
        var pinned = localPinned
        if isPinned(conv) { pinned.remove(conv.id) } else { pinned.insert(conv.id) }
        localPinned = pinned
        objectWillChange.send()
        Task {
            _ = try? await perform(
                try makeRequest("/api/chat/conversation", method: "POST", body: jsonBody([
                    "action": "pin", "conv_id": conv.id,
                    "pinned": pinned.contains(conv.id),
                ])), as: ChatConversationResult.self)
        }
    }

    /// 首次进聊天选「我是XX」，或新建成员（设计第 1 节）
    func bindMember(existingId: String? = nil, newName: String? = nil) async throws {
        var body: [String: Any] = [:]
        if let existingId { body["member_id"] = existingId }
        if let newName { body["name"] = newName }
        let result: ChatMemberResult = try await perform(
            try makeRequest("/api/chat/member", method: "POST", body: jsonBody(body)),
            as: ChatMemberResult.self)
        if let id = result.myMemberId ?? existingId { myMemberId = id }
        await refresh()
    }

    // MARK: 通话信令（画面走 CallView 的 /call 页，房间按会话分）

    /// 发起语音/视频：先发 invite 信令（对方 poll 收到弹来电页），
    /// 再打开通话页进房间等对方。信令失败（旧中枢）也打开通话页，
    /// 至少局域网里家人手动进通话页能接上——但如实提示。
    func startCall(conv: ChatConversation, video: Bool) {
        let title = displayTitle(conv)
        Task {
            do {
                _ = try await perform(
                    try makeRequest("/api/call/invite", method: "POST", body: jsonBody([
                        "conv_id": conv.id, "video": video,
                    ])), as: ChatSendResult.self)
            } catch {
                hub?.showToast("来电信令没发出去，对方可能不会弹提醒：\(error.localizedDescription)")
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            activeCall = ActiveCall(convId: conv.id, title: title, video: video)
        }
    }

    func answerCall(_ event: ChatCallEvent) {
        incomingCall = nil
        let title = event.fromName
            ?? conversations.first(where: { $0.id == event.convId })
                .map { displayTitle($0) } ?? "家人"
        Task {
            _ = try? await perform(
                try makeRequest("/api/call/answer", method: "POST", body: jsonBody([
                    "conv_id": event.convId, "call_id": event.callId,
                ])), as: ChatSendResult.self)
            try? await Task.sleep(nanoseconds: 400_000_000)
            activeCall = ActiveCall(convId: event.convId, title: title,
                                    video: event.video)
        }
    }

    func rejectCall(_ event: ChatCallEvent) {
        incomingCall = nil
        Task {
            _ = try? await perform(
                try makeRequest("/api/call/hangup", method: "POST", body: jsonBody([
                    "conv_id": event.convId, "call_id": event.callId,
                ])), as: ChatSendResult.self)
        }
    }

    /// 通话页关掉时通知中枢挂断（记时长/未接消息由服务端做）
    func hangupActiveCall() {
        guard let call = activeCall else { return }
        activeCall = nil
        Task {
            _ = try? await perform(
                try makeRequest("/api/call/hangup", method: "POST", body: jsonBody([
                    "conv_id": call.convId,
                ])), as: ChatSendResult.self)
        }
    }
}
