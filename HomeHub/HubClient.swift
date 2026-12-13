import Foundation
import SwiftUI
import UIKit

// MARK: - 数据模型（与中枢服务端接口对齐）

struct FileItem: Identifiable, Decodable {
    var name: String
    var is_dir: Bool
    var size: Int64
    var id: String { name }
}

struct FilesResponse: Decodable {
    var path: String
    var items: [FileItem]
}

struct PairResponse: Decodable {
    var ok: Bool
    var session: String?
}

struct ClipboardResponse: Decodable {
    var ok: Bool?
    var changed: Bool?
    var text: String?
    var from: String?
    var seq: Int?
    var updated_at: Int?
    var updated_at_str: String?
}

struct ClipboardPostResponse: Decodable {
    var ok: Bool?
    var seq: Int?
    var system_clipboard: Bool?
}

/// 服务端持久化剪贴板历史的一条（v1.3 接口契约，updated_at 为 unix 秒数字）
struct ClipboardEntry: Identifiable, Decodable {
    var seq: Int
    var text: String
    var from: String?
    var updated_at: Double?
    var updated_at_str: String?
    var id: Int { seq }

    var timeText: String {
        if let s = updated_at_str, !s.isEmpty { return s }
        guard let ts = updated_at, ts > 0 else { return "" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }

    var fromLabel: String { clipboardFromLabel(from) }
}

struct ClipboardHistoryResponse: Decodable {
    var ok: Bool?
    var seq: Int?
    var count: Int          // 筛选后总数
    var total: Int          // 全部历史总数
    var offset: Int
    var limit: Int
    var has_more: Bool
    var items: [ClipboardEntry]  // 最新在前
}

struct ClipboardSource: Identifiable, Decodable {
    var from: String
    var count: Int
    var id: String { from }
    var label: String { clipboardFromLabel(from) }
}

struct ClipboardSourcesResponse: Decodable {
    var ok: Bool?
    var sources: [ClipboardSource]
}

struct ClipboardRestoreResponse: Decodable {
    var ok: Bool?
    var seq: Int?
    var text: String?
    var from: String?
    var updated_at: Double?
    var updated_at_str: String?
    var system_clipboard: Bool?
}

struct ClipboardCountResponse: Decodable {
    var ok: Bool?
    var count: Int
}

/// 来源标识转中文显示（原始值仍用于筛选参数）
func clipboardFromLabel(_ from: String?) -> String {
    guard let from, !from.isEmpty else { return "未知来源" }
    let lower = from.lowercased()
    if lower.hasPrefix("ios") { return "iPhone" }
    if lower.hasPrefix("android") { return "安卓" }
    if lower == "pc" || lower.hasPrefix("pc:") || lower.hasPrefix("pc-")
        || lower.contains("windows") || lower.contains("computer")
        || lower.contains("desktop") || lower.hasPrefix("host") { return "电脑" }
    if lower.contains("web") { return "网页" }
    return from.count > 18 ? String(from.prefix(18)) + "…" : from
}

/// 快捷短语（GET /api/phrases，服务端 phrases.json）
struct PhraseItem: Identifiable, Decodable {
    var id: Int
    var text: String
}

struct PhrasesResponse: Decodable {
    var ok: Bool?
    var items: [PhraseItem]
}

/// 打字通道状态（GET /api/text/state，延迟徽标测 RTT 用）
struct TextStateResponse: Decodable {
    var ok: Bool?
    var connected: Bool?
    var server_time: Double?
}

struct MediaItem: Identifiable, Decodable {
    var name: String
    var path: String
    var kind: String
    var size: Int64
    var id: String { path }
}

struct MediaResponse: Decodable {
    var ok: Bool
    var count: Int
    var items: [MediaItem]
}

struct ControlDevice: Identifiable, Decodable {
    var id: String
    var name: String
    var type: String
    var control: String
    var power: Bool?
    var volume: Int?
    var playing: String?
    var media: String?
}

struct DevicesResponse: Decodable {
    var ok: Bool
    var devices: [ControlDevice]
}

struct StatusResponse: Decodable {
    var ok: Bool
    var version: String?
    var platform: String?
    var disk_free_gb: Double?
    var disk_total_gb: Double?
}

enum HubError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

// MARK: - 中枢客户端

@MainActor
final class HubStore: ObservableObject {
    @AppStorage("hub_address") var address: String = ""
    @AppStorage("hub_session") var session: String = ""
    @AppStorage("hub_device_name") var deviceName: String = "iPhone"
    @Published var connected = false
    @Published var statusText = "未连接"
    @Published var toast: String? = nil
    // 局域网自动发现（电脑 IP 变了自动找回，见 HubDiscovery.swift）
    @Published var discovering = false
    @Published var discoveryMessage: String? = nil
    var lastAutoDiscoveryAt: Date? = nil

    // MARK: 剪贴板自动同步状态
    @AppStorage("hub_clip_auto") var clipAutoSync: Bool = true {
        didSet { if clipAutoSync { clipboardForeground() } else { stopClipboardSync() } }
    }
    @AppStorage("hub_clip_seq") var clipSeq: Int = 0
    @AppStorage("hub_clip_device_id") var clipDeviceId: String = ""
    @AppStorage("hub_clip_change_count") var clipSeenChangeCount: Int = -1
    @Published var clipSyncStatus = "剪贴板自动同步待开启"
    // 服务端持久历史（分页，每页 50 条，最新在前）
    static let clipHistoryPageSize = 50
    @Published var clipHistory: [ClipboardEntry] = []
    @Published var clipHistoryCount = 0        // 当前筛选下总数
    @Published var clipHistoryTotal = 0        // 全部历史总数
    @Published var clipHistoryHasMore = false
    @Published var clipHistoryLoading = false
    @Published var clipHistoryError: String? = nil
    @Published var clipHistoryQuery = ""
    @Published var clipHistoryFrom: String? = nil   // nil = 全部来源
    @Published var clipSources: [ClipboardSource] = []
    var clipHistoryNextOffset = 0
    var clipHistoryGeneration = 0   // 筛选变化时作废在途分页请求
    var clipHistoryBrowsing = false // 历史页打开期间，自动同步不打断分页浏览
    var clipPollTask: Task<Void, Never>? = nil
    var clipWatchTask: Task<Void, Never>? = nil
    var clipLastText = ""
    var clipForegroundActive = false

    static func normalizedBase(_ raw: String) -> URL? {
        var a = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return nil }
        if !a.hasPrefix("http://") && !a.hasPrefix("https://") { a = "http://" + a }
        while a.hasSuffix("/") { a.removeLast() }
        return URL(string: a)
    }

    var baseURL: URL? { Self.normalizedBase(address) }

    var isPaired: Bool { baseURL != nil && !session.isEmpty }

    func showToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toast == text { toast = nil }
        }
    }

    private func request(_ path: String, method: String = "GET",
                         body: Data? = nil, contentType: String? = "application/json") throws -> URLRequest {
        guard let base = baseURL, let url = URL(string: base.absoluteString + path) else {
            throw HubError.message("请先在设置里填写中枢地址")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        if !session.isEmpty { req.setValue(session, forHTTPHeaderField: "X-Session") }
        if let body = body {
            req.httpBody = body
            if let ct = contentType { req.setValue(ct, forHTTPHeaderField: "Content-Type") }
        }
        return req
    }

    private func send<T: Decodable>(_ req: URLRequest, as type: T.Type) async throws -> T {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { connected = false; throw HubError.message("会话失效，请重新配对") }
        if code >= 400 {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw HubError.message(msg ?? "请求失败（HTTP \(code)）")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func jsonBody(_ dict: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
    }

    // 配对：地址 + 6 位配对码换会话
    func pair(code: String) async throws {
        let req = try request("/api/pair", method: "POST",
                              body: jsonBody(["code": code, "device_name": deviceName]))
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let decoded = try? JSONDecoder().decode(PairResponse.self, from: data),
              let s = decoded.session else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw HubError.message(msg ?? "配对失败，检查地址和配对码")
        }
        session = s
        connected = true
        statusText = "已连接"
    }

    /// 用已存 session 探某个地址的 /api/status（不改保存的地址）。
    /// unauthorized=true 表示那台中枢应答了但 session 对不上（401）。
    private func probeStatus(address candidate: String)
        async -> (ok: Bool, unauthorized: Bool, status: StatusResponse?) {
        guard let base = Self.normalizedBase(candidate),
              let url = URL(string: base.absoluteString + "/api/status") else {
            return (false, false, nil)
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        if !session.isEmpty { req.setValue(session, forHTTPHeaderField: "X-Session") }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { return (false, true, nil) }
            guard code == 200,
                  let st = try? JSONDecoder().decode(StatusResponse.self, from: data),
                  st.ok else { return (false, false, nil) }
            return (true, false, st)
        } catch {
            return (false, false, nil)
        }
    }

    private func applyConnected(_ st: StatusResponse?) {
        connected = true
        if let free = st?.disk_free_gb {
            statusText = "已连接 · 剩余 \(String(format: "%.0f", free)) GB"
        } else { statusText = "已连接" }
    }

    /// 启动/回前台/点重新检测时调用：先探保存的地址，连不上就自动
    /// 在局域网里查找中枢（电脑 IP 变了的常见情况），找到且原
    /// session 验证通过就更新地址直接重连，不用重新配对。
    func checkStatus() async {
        guard isPaired else { connected = false; statusText = "未配对"; return }
        if !connected { statusText = "正在连接中枢…" }
        let probe = await probeStatus(address: address)
        if probe.ok { applyConnected(probe.status); return }
        if await discoverAndReconnect(manual: false) { return }
        connected = false
        statusText = "连不上中枢"
    }

    /// 自动查找中枢。manual=true 是用户点了「自动查找中枢」按钮；
    /// 自动触发时 60 秒内只查一次，避免反复扫网段。
    /// 返回 true 表示已找到并应用（配对页只填地址也算）。
    @discardableResult
    func discoverAndReconnect(manual: Bool) async -> Bool {
        guard !discovering else { return false }
        if !manual {
            if let last = lastAutoDiscoveryAt,
               Date().timeIntervalSince(last) < 60 { return false }
            lastAutoDiscoveryAt = Date()
        }
        discovering = true
        discoveryMessage = nil
        if !connected && isPaired { statusText = "正在自动查找中枢…" }
        let result = await Task.detached(priority: .userInitiated) {
            HubDiscovery.discover()
        }.value
        discovering = false

        switch result {
        case .found(let hub):
            if session.isEmpty {
                // 还没配对：只把地址填好，等用户填配对码
                address = hub.address
                discoveryMessage = "已找到中枢 \(hub.host)，填配对码即可连接"
                if manual { showToast("已找到中枢 \(hub.host)") }
                return true
            }
            // 已配对：先用原 session 验证是自家中枢，再改保存的地址，
            // 免得在别的 Wi-Fi 上找到别人的中枢把地址改错
            let probe = await probeStatus(address: hub.address)
            if probe.ok {
                address = hub.address
                applyConnected(probe.status)
                discoveryMessage = "已找到中枢 \(hub.host)，已自动重连"
                showToast("已自动找到中枢 \(hub.host)")
                clipboardForeground()
                return true
            }
            if probe.unauthorized && manual {
                address = hub.address
                connected = false
                statusText = "会话失效，请重新配对"
                discoveryMessage = "找到中枢 \(hub.host)，但原来的配对已失效，请在下面重新配对"
            } else if probe.unauthorized {
                discoveryMessage = "找到一台中枢（\(hub.host)）但配对对不上，没改动原地址"
            } else {
                discoveryMessage = "找到中枢 \(hub.host) 但连不上它的服务，没改动原地址"
            }
            if manual { showToast("找到中枢但没连上，看设置里的说明") }
            return false
        case .notFound(let broadcastDenied):
            discoveryMessage = broadcastDenied
                ? "没找到中枢：iOS 限制了广播查找，逐个询问本网段也没回应。确认手机和中枢连同一 Wi-Fi、中枢已启动，或在下面手动填 IP。"
                : "没找到中枢。确认手机和中枢连同一 Wi-Fi、中枢已启动，或在下面手动填 IP。"
            if manual { showToast("没找到中枢，请手动填 IP") }
            return false
        }
    }

    func unpair() {
        session = ""
        connected = false
        statusText = "未配对"
    }

    // MARK: 文件
    func listFiles(path: String) async throws -> [FileItem] {
        let q = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let r: FilesResponse = try await send(try request("/api/files?path=\(q)"), as: FilesResponse.self)
        return r.items
    }

    func upload(data: Data, name: String, folder: String) async throws {
        let p = folder.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let n = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        var req = try request("/api/upload?path=\(p)&name=\(n)", method: "POST",
                              body: data, contentType: "application/octet-stream")
        req.timeoutInterval = 300
        let (_, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code >= 400 { throw HubError.message("上传失败（HTTP \(code)）") }
    }

    func download(path: String) async throws -> URL {
        let q = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        var req = try request("/api/download?path=\(q)")
        req.timeoutInterval = 300
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code >= 400 { throw HubError.message("下载失败（HTTP \(code)）") }
        let name = (path as NSString).lastPathComponent
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try data.write(to: tmp, options: .atomic)
        return tmp
    }

    func delete(path: String) async throws {
        _ = try await send(try request("/api/delete", method: "POST",
                                       body: jsonBody(["path": path])), as: PairResponse.self)
    }

    func mkdir(path: String) async throws {
        _ = try await send(try request("/api/mkdir", method: "POST",
                                       body: jsonBody(["path": path])), as: PairResponse.self)
    }

    // MARK: 打字 / 剪贴板 / 触控

    // 打字 seq：服务端按设备名记最大 seq 并丢弃旧 seq（ops 与 send 共用
    // 同一计数空间），所以必须跨 App 重启单调递增。用当前 epoch 毫秒打底
    // （重装/清数据也不会倒退），同毫秒内靠计数递增，持久化兜底时钟回拨。
    @AppStorage("hub_text_seq") var textSeqStored: Int = 0
    private var textSeqCounter = 0

    func nextTextSeq() -> Int {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let next = max(textSeqCounter, textSeqStored, nowMs) + 1
        textSeqCounter = next
        textSeqStored = next
        return next
    }

    /// 实时增量：先退格 backspaces 次，再注入 insert（POST /api/text/ops）
    func sendTextOps(seq: Int, backspaces: Int, insert: String) async throws {
        var req = try request("/api/text/ops", method: "POST",
                              body: jsonBody(["seq": seq, "backspaces": backspaces,
                                              "insert": insert]))
        req.timeoutInterval = 5
        _ = try await send(req, as: PairResponse.self)
    }

    /// 整段发送（POST /api/text/send；>200 字服务端走剪贴板粘贴并恢复原剪贴板）
    func sendWholeText(seq: Int, text: String, enter: Bool) async throws {
        var req = try request("/api/text/send", method: "POST",
                              body: jsonBody(["seq": seq, "text": text, "enter": enter]))
        req.timeoutInterval = 10
        _ = try await send(req, as: PairResponse.self)
    }

    /// 快捷键/方向键（POST /api/text/key，key 如 "ctrl+c"、"alt+tab"、"left"）
    func sendTextKey(_ key: String) async throws {
        var req = try request("/api/text/key", method: "POST",
                              body: jsonBody(["key": key]))
        req.timeoutInterval = 5
        _ = try await send(req, as: PairResponse.self)
    }

    /// 测打字通道 RTT（毫秒），失败抛错
    func measureTextLatency() async throws -> Int {
        var req = try request("/api/text/state")
        req.timeoutInterval = 5
        let start = Date()
        _ = try await send(req, as: TextStateResponse.self)
        return Int(Date().timeIntervalSince(start) * 1000)
    }

    /// 快捷短语列表（GET /api/phrases）
    func fetchPhrases() async throws -> [PhraseItem] {
        let r: PhrasesResponse = try await send(try request("/api/phrases"),
                                                as: PhrasesResponse.self)
        return r.items
    }

    func sendClipboard(_ text: String) async throws {
        try await uploadClipboard(text)
    }

    func fetchClipboard() async throws -> String {
        let r: ClipboardResponse = try await send(try request("/api/clipboard"), as: ClipboardResponse.self)
        return r.text ?? ""
    }

    func touch(type: String, dx: Int = 0, dy: Int = 0, button: String = "left", key: String = "") {
        Task {
            let body = jsonBody(["type": type, "dx": dx, "dy": dy, "button": button, "key": key])
            if let req = try? request("/api/touch", method: "POST", body: body) {
                _ = try? await URLSession.shared.data(for: req)
            }
        }
    }

    // MARK: 远程桌面（MJPEG 看屏 + 画面比例坐标 0-1 操作鼠标）

    /// MJPEG 流请求（multipart boundary=hubframe，每帧带 Content-Length）。
    /// 鉴权头 + session 查询参数双保险；timeoutInterval 是无数据超时，
    /// 帧流持续到达不会误杀，服务端单次连接最长 600 秒。
    func screenStreamRequest(fps: Int, scale: Double, quality: Int) throws -> URLRequest {
        let s = session.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? session
        var req = try request("/api/screen/stream?fps=\(fps)&scale=\(scale)&quality=\(quality)&session=\(s)")
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        return req
    }

    /// 单帧拉取（iOS 轮询）：画面没变服务端回 204，返回 nil。
    func screenFrame(scale: Double, quality: Int, etag: String?) async throws -> (Data, String?)? {
        var req = try request("/api/screen/frame?scale=\(scale)&quality=\(quality)")
        req.timeoutInterval = 10
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag = etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if code == 204 { return nil }
        if code == 401 { connected = false; throw HubError.message("会话失效，请重新配对") }
        if code == 501 { throw HubError.message("电脑没有图形桌面，无法看屏") }
        if code >= 400 { throw HubError.message("画面连接失败（HTTP \(code)）") }
        return (data, http?.value(forHTTPHeaderField: "ETag"))
    }

    func screenClick(x: Double, y: Double, button: String, isDouble: Bool) async throws {
        var req = try request("/api/screen/click", method: "POST",
                              body: jsonBody(["x": x, "y": y, "button": button,
                                              "double": isDouble]))
        req.timeoutInterval = 5
        _ = try await send(req, as: PairResponse.self)
    }

    func screenDrag(x1: Double, y1: Double, x2: Double, y2: Double) async throws {
        var req = try request("/api/screen/drag", method: "POST",
                              body: jsonBody(["x1": x1, "y1": y1, "x2": x2, "y2": y2]))
        req.timeoutInterval = 5
        _ = try await send(req, as: PairResponse.self)
    }

    func screenScroll(x: Double, y: Double, dy: Int) async throws {
        var req = try request("/api/screen/scroll", method: "POST",
                              body: jsonBody(["x": x, "y": y, "dy": dy]))
        req.timeoutInterval = 5
        _ = try await send(req, as: PairResponse.self)
    }

    // MARK: 电视 / 设备
    func mediaList() async throws -> [MediaItem] {
        let r: MediaResponse = try await send(try request("/api/media"), as: MediaResponse.self)
        return r.items
    }

    func devices() async throws -> [ControlDevice] {
        let r: DevicesResponse = try await send(try request("/api/control/devices"), as: DevicesResponse.self)
        return r.devices
    }

    func discoverDevices() async throws {
        _ = try await send(try request("/api/control/discover", method: "POST",
                                       body: jsonBody([:])), as: PairResponse.self)
    }

    func tvPlay(deviceId: String, mediaPath: String) async throws {
        _ = try await send(try request("/api/tv/play", method: "POST",
                                       body: jsonBody(["device_id": deviceId, "media_path": mediaPath])),
                           as: PairResponse.self)
    }

    func tvAction(_ action: String, deviceId: String) async throws {
        _ = try await send(try request("/api/tv/\(action)", method: "POST",
                                       body: jsonBody(["device_id": deviceId])), as: PairResponse.self)
    }

    func tvVolume(deviceId: String, value: Int) async throws {
        _ = try await send(try request("/api/tv/volume", method: "POST",
                                       body: jsonBody(["device_id": deviceId, "value": value])),
                           as: PairResponse.self)
    }

    func deviceAction(deviceId: String, action: String) async throws {
        _ = try await send(try request("/api/control/action", method: "POST",
                                       body: jsonBody(["device_id": deviceId, "action": action])),
                           as: PairResponse.self)
    }
}

// MARK: - 剪贴板自动同步引擎
//
// iOS 不允许后台读写剪贴板，所以是「打开/回前台即自动同步」：
// 回前台先比对本机 changeCount（关闭期间复制过则上报本机新内容，
// 没复制过则拉服务端最新写入手机），前台期间长轮询接收电脑剪贴板、
// 每秒检查本机 changeCount 自动上报。from 带本机 UUID 防回环。

extension HubStore {
    var clipFromId: String {
        if clipDeviceId.isEmpty { clipDeviceId = UUID().uuidString }
        return "ios:" + clipDeviceId
    }

    private func clipTime() -> String {
        let f = DateFormatter()
        f.timeStyle = .medium
        f.dateStyle = .none
        return f.string(from: Date())
    }

    /// App 打开/回前台时调用：自动同步一次并启动前台监听
    func clipboardForeground() {
        guard clipAutoSync else { clipSyncStatus = "剪贴板自动同步已关"; return }
        guard isPaired else { clipSyncStatus = "未配对，剪贴板未同步"; return }
        clipForegroundActive = true
        Task {
            await syncClipboardOnForeground()
            startClipboardLoops()
        }
    }

    /// App 进后台时调用：停监听，并记下当前 changeCount，
    /// 这样下次回前台能判断关闭期间有没有复制新内容
    func clipboardBackground() {
        clipSeenChangeCount = UIPasteboard.general.changeCount
        stopClipboardSync()
    }

    func stopClipboardSync() {
        clipForegroundActive = false
        clipPollTask?.cancel(); clipPollTask = nil
        clipWatchTask?.cancel(); clipWatchTask = nil
    }

    private func syncClipboardOnForeground() async {
        let pb = UIPasteboard.general
        let localChanged = clipSeenChangeCount >= 0 && pb.changeCount != clipSeenChangeCount
        if localChanged, pb.hasStrings, let text = pb.string,
           !text.isEmpty, text != clipLastText {
            // 关闭期间在手机复制了新内容：上报到电脑，电脑直接粘
            try? await uploadClipboard(text)
            await refreshClipHistory()
            return
        }
        // 本机没新内容：拉电脑最新写入手机剪贴板
        if let remote = await pollClipboard(timeout: 0) {
            applyRemoteClipboard(remote, announce: false)
        } else if let text = try? await fetchClipboard(),
                  !text.isEmpty, text != clipLastText {
            // 旧服务端没有 poll 通道时的降级
            writeToPasteboard(text)
            clipSyncStatus = "电脑剪贴板已同步到手机 · \(clipTime())"
        }
        clipSeenChangeCount = pb.changeCount
        if clipSyncStatus == "剪贴板自动同步待开启" {
            clipSyncStatus = "剪贴板自动同步已开启 · \(clipTime())"
        }
        await refreshClipHistory()
    }

    private func startClipboardLoops() {
        guard clipForegroundActive, clipAutoSync, isPaired else { return }
        if clipPollTask == nil {
            clipPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, self.clipForegroundActive, self.clipAutoSync else { break }
                    let prevSeq = self.clipSeq
                    if let remote = await self.pollClipboard(timeout: 25) {
                        self.applyRemoteClipboard(remote, announce: true)
                        if (remote.seq ?? prevSeq) <= prevSeq {
                            // 服务端立刻返回且无新内容，稍等再轮询防忙等
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                        }
                    } else {
                        // 旧服务端降级：定时读电脑剪贴板
                        if let text = try? await self.fetchClipboard(),
                           !text.isEmpty, text != self.clipLastText {
                            self.writeToPasteboard(text)
                            self.clipSyncStatus = "电脑剪贴板已同步到手机 · \(self.clipTime())"
                        }
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                    }
                }
            }
        }
        if clipWatchTask == nil {
            clipWatchTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self, self.clipForegroundActive, self.clipAutoSync else { break }
                    let pb = UIPasteboard.general
                    guard pb.changeCount != self.clipSeenChangeCount, pb.hasStrings,
                          let text = pb.string, !text.isEmpty,
                          text != self.clipLastText else { continue }
                    try? await self.uploadClipboard(text)
                }
            }
        }
    }

    private func pollClipboard(timeout: Int) async -> ClipboardResponse? {
        do {
            var req = try request("/api/clipboard/poll?since=\(clipSeq)&timeout=\(timeout)")
            req.timeoutInterval = Double(timeout) + 10
            return try await send(req, as: ClipboardResponse.self)
        } catch {
            return nil
        }
    }

    private func applyRemoteClipboard(_ remote: ClipboardResponse, announce: Bool) {
        if let seq = remote.seq, seq > clipSeq { clipSeq = seq }
        if remote.changed == false { return } // 长轮询超时无新内容
        guard let text = remote.text, !text.isEmpty,
              remote.from != clipFromId, text != clipLastText else { return }
        writeToPasteboard(text)
        clipSyncStatus = "电脑剪贴板已同步到手机 · \(clipTime())"
        if announce { showToast("电脑剪贴板已同步到手机") }
        Task { await refreshClipHistory() }
    }

    private func writeToPasteboard(_ text: String) {
        let pb = UIPasteboard.general
        pb.string = text
        clipLastText = text
        clipSeenChangeCount = pb.changeCount // 自己写入的不再上报，防回环
    }

    /// 用户点历史记录复制到手机时用：写入并标记已同步，避免绕回电脑
    func adoptClipboardText(_ text: String) {
        writeToPasteboard(text)
        clipSyncStatus = "已复制到手机剪贴板 · \(clipTime())"
    }

    func uploadClipboard(_ text: String) async throws {
        let r: ClipboardPostResponse = try await send(
            try request("/api/clipboard", method: "POST",
                        body: jsonBody(["text": text, "from": clipFromId])),
            as: ClipboardPostResponse.self)
        if let seq = r.seq, seq > clipSeq { clipSeq = seq }
        clipLastText = text
        clipSeenChangeCount = UIPasteboard.general.changeCount
        clipSyncStatus = "手机剪贴板已同步到电脑 · \(clipTime())"
        Task { await refreshClipHistory() }
    }

    // MARK: 剪贴板历史（服务端持久化，默认存 10000 条，关机不丢）

    private func queryEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private func fetchClipHistoryPage(offset: Int) async throws -> ClipboardHistoryResponse {
        var path = "/api/clipboard/history?offset=\(offset)&limit=\(Self.clipHistoryPageSize)"
        let q = clipHistoryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty { path += "&q=\(queryEncode(q))" }
        if let from = clipHistoryFrom, !from.isEmpty { path += "&from=\(queryEncode(from))" }
        return try await send(try request(path), as: ClipboardHistoryResponse.self)
    }

    /// 自动同步后刷新预览；正在翻历史页时不打断（下拉刷新手动更新）
    func refreshClipHistory() async {
        guard !clipHistoryBrowsing else { return }
        await reloadClipHistory()
    }

    /// 按当前搜索/来源筛选从第一页重新拉
    func reloadClipHistory() async {
        guard isPaired else { return }
        clipHistoryGeneration += 1
        let gen = clipHistoryGeneration
        clipHistoryLoading = true
        clipHistoryError = nil
        do {
            let r = try await fetchClipHistoryPage(offset: 0)
            guard gen == clipHistoryGeneration else { return }
            clipHistory = r.items
            clipHistoryCount = r.count
            clipHistoryTotal = r.total
            clipHistoryHasMore = r.has_more
            clipHistoryNextOffset = r.items.count
        } catch {
            if gen == clipHistoryGeneration { clipHistoryError = error.localizedDescription }
        }
        if gen == clipHistoryGeneration { clipHistoryLoading = false }
    }

    /// 滑到底加载下一页
    func loadMoreClipHistory() async {
        guard isPaired, clipHistoryHasMore, !clipHistoryLoading else { return }
        let gen = clipHistoryGeneration
        clipHistoryLoading = true
        do {
            let r = try await fetchClipHistoryPage(offset: clipHistoryNextOffset)
            guard gen == clipHistoryGeneration else { return }
            let known = Set(clipHistory.map(\.seq))
            clipHistory.append(contentsOf: r.items.filter { !known.contains($0.seq) })
            clipHistoryCount = r.count
            clipHistoryTotal = r.total
            clipHistoryHasMore = r.has_more
            clipHistoryNextOffset += r.items.count
            clipHistoryError = nil
        } catch {
            if gen == clipHistoryGeneration { clipHistoryError = error.localizedDescription }
        }
        if gen == clipHistoryGeneration { clipHistoryLoading = false }
    }

    /// 来源筛选列表（失败静默，筛选菜单只剩「全部」）
    func loadClipSources() async {
        guard isPaired else { return }
        do {
            let r: ClipboardSourcesResponse = try await send(
                try request("/api/clipboard/history/sources"),
                as: ClipboardSourcesResponse.self)
            clipSources = r.sources
        } catch { /* 静默 */ }
    }

    /// 点历史一条：复制到手机（防回环）+ restore 同步电脑当前剪贴板
    func restoreClipHistory(_ entry: ClipboardEntry) async throws {
        adoptClipboardText(entry.text)
        let r: ClipboardRestoreResponse = try await send(
            try request("/api/clipboard/restore", method: "POST",
                        body: jsonBody(["seq": entry.seq])),
            as: ClipboardRestoreResponse.self)
        if let text = r.text, !text.isEmpty, text != entry.text {
            adoptClipboardText(text)
        }
        if let seq = r.seq, seq > clipSeq { clipSeq = seq }
        clipSyncStatus = "历史已恢复到电脑剪贴板 · \(clipTime())"
    }

    func restoreClipHistoryWithToast(_ entry: ClipboardEntry) async {
        do {
            try await restoreClipHistory(entry)
            showToast("已复制到手机，并同步到电脑")
        } catch {
            showToast("已复制到手机，同步电脑失败：\(error.localizedDescription)")
        }
    }

    /// 滑动删除单条（先本地移除，失败重新拉取对齐）
    func deleteClipHistory(_ entry: ClipboardEntry) async throws {
        clipHistory.removeAll { $0.seq == entry.seq }
        clipHistoryCount = max(0, clipHistoryCount - 1)
        clipHistoryTotal = max(0, clipHistoryTotal - 1)
        if clipHistoryNextOffset > 0 { clipHistoryNextOffset -= 1 }
        do {
            let r: ClipboardCountResponse = try await send(
                try request("/api/clipboard/history/delete", method: "POST",
                            body: jsonBody(["seq": entry.seq])),
                as: ClipboardCountResponse.self)
            clipHistoryTotal = r.count
            if clipHistoryQuery.isEmpty && clipHistoryFrom == nil {
                clipHistoryCount = r.count
            }
        } catch {
            await reloadClipHistory()
            throw error
        }
        await loadClipSources()
    }

    /// 清空全部历史
    func clearClipHistory() async throws {
        let r: ClipboardCountResponse = try await send(
            try request("/api/clipboard/history/clear", method: "POST",
                        body: jsonBody([String: Any]())),
            as: ClipboardCountResponse.self)
        clipHistory = []
        clipHistoryCount = 0
        clipHistoryTotal = r.count
        clipHistoryHasMore = false
        clipHistoryNextOffset = 0
        clipHistoryError = nil
        await loadClipSources()
    }
}

func formatSize(_ bytes: Int64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    let kb = Double(bytes) / 1024
    if kb < 1024 { return String(format: "%.0f KB", kb) }
    let mb = kb / 1024
    if mb < 1024 { return String(format: "%.1f MB", mb) }
    return String(format: "%.2f GB", mb / 1024)
}
