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

/// 共享根（GET /api/shares）：main = 共享空间，s0/s1… = 电脑上额外共享的文件夹
struct ShareRoot: Identifiable, Decodable, Equatable {
    var id: String
    var name: String
    var path: String?
    static let main = ShareRoot(id: "main", name: "共享空间", path: nil)
}

struct SharesResponse: Decodable {
    var ok: Bool?
    var shares: [ShareRoot]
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

/// 桌面便签（GET /api/notes，服务端 notes.json，同步到电脑桌面）
struct NoteItem: Identifiable, Decodable {
    var id: Int
    var text: String
    var from: String?
    var updated_at_str: String?
}

struct NotesResponse: Decodable {
    var ok: Bool?
    var items: [NoteItem]
}

struct OpenURLResponse: Decodable {
    var ok: Bool?
    var executed: Bool?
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
    var address: String?
    var power: Bool?
    var volume: Int?
    var playing: String?
    var media: String?
    var updated: String?

    var isTV: Bool { type == "tv" || control == "dlna" || control == "simulated" }
}

/// 局域网设备（GET /api/lan/devices，中枢 ping+ARP+SSDP 扫描）
struct LanDevice: Identifiable, Decodable {
    var ip: String
    var mac: String
    var hostname: String
    var vendor: String
    var kind: String
    var online: Bool
    var first_seen: Int64
    var last_seen: Int64
    var is_new: Bool
    var id: String { mac.isEmpty ? ip : mac }
    var displayName: String { hostname.isEmpty ? ip : hostname }
}

struct PairedDevice: Identifiable, Decodable {
    var name: String
    var ip: String
    var id: String { name + "@" + ip }
}

struct LanDevicesResponse: Decodable {
    var ok: Bool
    var count: Int?
    var devices: [LanDevice]
    var paired: [PairedDevice]?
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

/// 电脑状态（GET /api/system；拿不到的项服务端回 null）
struct SystemStatusResponse: Decodable {
    var ok: Bool?
    var cpu_percent: Double?
    var mem_used_gb: Double?
    var mem_total_gb: Double?
    var disk_free_gb: Double?
    var disk_total_gb: Double?
    var temp_c: Double?
}

/// 电源动作（POST /api/power，action = lock/sleep/shutdown/restart）
struct PowerResponse: Decodable {
    var ok: Bool?
    var executed: Bool?
    var note: String?
}

/// 电脑截屏保存（POST /api/screenshot {save:true}，存共享空间「照片」）
struct ScreenshotResponse: Decodable {
    var ok: Bool?
    var path: String?
    var size: Int?
}

enum HubError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

/// 单帧请求成功（200 有图 / 204 画面没变）的诊断信息，界面直接显示
struct ScreenFrameResult {
    var data: Data?            // 204 时为 nil
    var etag: String?
    var statusCode: Int        // 200 / 204
    var requestURL: String     // 实际命中的地址（自动切线路后以响应 URL 为准）
    var byteCount: Int
    var contentType: String?
}

/// 单帧请求失败：状态码、实际地址、给人看的原因分开带出，
/// 远程页据此显示「401 会话失效 / 501 无桌面 / 超时 / 连不上」，
/// 不再黑屏干等。isFatal = 重试也没用（401/501/403/404/没填地址），立即停。
struct ScreenFrameFailure: LocalizedError {
    var statusCode: Int?       // nil = 没拿到 HTTP 响应（连不上/超时等）
    var requestURL: String?
    var shortReason: String    // 状态行短语，如「会话失效」「连接超时」
    var message: String        // 完整说明 + 怎么办
    var isFatal: Bool
    var errorDescription: String? { message }
}

// MARK: - 中枢客户端

/// 中枢的两个入口：家里走局域网，出门走外网（内置 Tailscale，
/// 本机 127.0.0.1:18765 代理到家里电脑，不用填地址）。
/// 状态检测先试局域网、不通自动切外网，回家后检测时又会先探
/// 局域网自动切回来（见 checkStatus / dataWithFailover）。
enum HubEndpoint: String {
    case lan, remote
    var label: String { self == .lan ? "局域网" : "外网" }
    var other: HubEndpoint { self == .lan ? .remote : .lan }
}

@MainActor
final class HubStore: ObservableObject {
    /// 局域网地址（自动发现找到的中枢也写这里，保持旧 key 兼容已保存的地址）
    @AppStorage("hub_address") var address: String = ""
    /// 外网地址写死：内置 Tailscale 本机代理（见 TailscaleBridge），
    /// 不用填、不用存。旧版存的中继地址在 init 里清掉。
    var remoteAddress: String { TailscaleBridge.proxyAddress }
    /// 上次连通的入口，日常请求直接走它；checkStatus 检测时局域网优先
    @AppStorage("hub_active_endpoint") var activeEndpointRaw: String = HubEndpoint.lan.rawValue
    var activeEndpoint: HubEndpoint {
        get { HubEndpoint(rawValue: activeEndpointRaw) ?? .lan }
        set { activeEndpointRaw = newValue.rawValue }
    }
    /// 配对会话（配对码换的，局域网/外网通用）；所有请求带 X-Session 头
    @AppStorage("hub_session") var session: String = ""
    @AppStorage("hub_device_name") var deviceName: String = "iPhone"
    @Published var connected = false
    @Published var statusText = "未连接"
    /// checkStatus 代次：并发检测时旧一轮晚返回不得覆盖新结果
    /// （核心设备误报未连接的根源之一）
    private var statusCheckGeneration = 0
    /// 最近一次接口成功时间；成功即证明连通
    private var lastSuccessAt: Date? = nil

    /// 任意接口成功都回写已连接，避免 checkStatus 一次探活失败后
    /// 明明数据都拉到了、核心设备还显示未连接
    func markConnected() {
        lastSuccessAt = Date()
        if isPaired && !connected {
            connected = true
            statusText = "已连接（\(activeEndpoint.label)）"
        }
    }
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

    init() {
        // 清掉旧版外网中继账号的残留（中继地址/鉴权/用户名），
        // 外网改走内置 Tailscale 后这些都不再用
        for key in ["hub_remote_address", "hub_auth", "hub_username"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        syncShareExtensionConfig()
    }

    /// App Group：把局域网地址+会话同步给系统分享扩展（扩展进程跑不了
    /// 主 App 的 Tailscale 代理，只能直连局域网地址）。地址/session
    /// 变化处都要调：init、配对成功、checkStatus 连通、自动发现改地址、解除配对。
    static let appGroupId = "group.cc.homehub.app"
    func syncShareExtensionConfig() {
        guard let group = UserDefaults(suiteName: Self.appGroupId) else { return }
        group.set(address, forKey: "hub_address")
        group.set(session, forKey: "hub_session")
    }

    static func normalizedBase(_ raw: String) -> URL? {
        // 去掉所有空白（粘贴地址常带空格/换行，URL(string:) 遇到会直接 nil）
        var a = raw.filter { !$0.isWhitespace }
        if a.isEmpty { return nil }
        // scheme 大小写不敏感：填「HTTP://192.168.1.5:8765」不能拼成 http://HTTP://…
        let lower = a.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") { a = "http://" + a }
        while a.hasSuffix("/") { a.removeLast() }
        guard let url = URL(string: a), url.host != nil else { return nil }
        return url
    }

    func savedAddress(for endpoint: HubEndpoint) -> String {
        (endpoint == .lan ? address : remoteAddress)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 当前实际用的入口：优先上次连通的那个，它没填就用另一个
    var currentEndpoint: HubEndpoint {
        savedAddress(for: activeEndpoint).isEmpty ? activeEndpoint.other : activeEndpoint
    }

    var currentAddress: String { savedAddress(for: currentEndpoint) }

    /// 设置页显示用，如「局域网 192.168.1.10:8765」「外网（Tailscale）」
    var activeAddressDescription: String {
        if currentEndpoint == .remote { return "外网（Tailscale）" }
        return currentAddress.isEmpty ? "未填写" : "局域网 \(currentAddress)"
    }

    /// 两个入口按尝试顺序（局域网优先，家里走局域网更快），去掉没填的和重复的
    var endpointCandidates: [HubEndpoint] {
        var seen = Set<String>()
        return [HubEndpoint.lan, .remote].filter { endpoint in
            guard let base = Self.normalizedBase(savedAddress(for: endpoint)) else { return false }
            return seen.insert(base.absoluteString).inserted
        }
    }

    var baseURL: URL? { Self.normalizedBase(currentAddress) }

    /// 能否进主界面：已配对（有 session）。外网地址恒为本机
    /// Tailscale 代理，baseURL 不会为空；配对码局域网/外网都能配。
    var isPaired: Bool { !session.isEmpty }

    /// 401 时给人看的话
    var authFailureMessage: String { "会话失效，请重新配对" }

    /// 设置页手动切线路：切过去立刻检测，连不上会自动切到另一个
    func useEndpoint(_ endpoint: HubEndpoint) {
        activeEndpoint = endpoint
        Task { await checkStatus(preferring: endpoint) }
    }

    func showToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toast == text { toast = nil }
        }
    }

    private func request(_ path: String, method: String = "GET",
                         body: Data? = nil, contentType: String? = "application/json") throws -> URLRequest {
        try request(path, endpoint: currentEndpoint, method: method, body: body, contentType: contentType)
    }

    private func request(_ path: String, endpoint: HubEndpoint, method: String = "GET",
                         body: Data? = nil, contentType: String? = "application/json") throws -> URLRequest {
        guard let base = Self.normalizedBase(savedAddress(for: endpoint)),
              let url = URL(string: base.absoluteString + path) else {
            throw HubError.message("中枢地址有误，去设置里检查局域网地址，或登录 Tailscale 走外网")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        applyAuthHeaders(to: &req)
        if let body = body {
            req.httpBody = body
            if let ct = contentType { req.setValue(ct, forHTTPHeaderField: "Content-Type") }
        }
        return req
    }

    /// 所有中枢请求统一带配对会话头 X-Session。远程帧/流请求也走
    /// request()，同样带上；切线路重试复制原请求，头不丢。
    private func applyAuthHeaders(to req: inout URLRequest) {
        if !session.isEmpty { req.setValue(session, forHTTPHeaderField: "X-Session") }
    }

    /// 发请求，当前入口连不上时自动换另一个入口重试一次。
    /// 明确没连上的错误（连不上主机/找不到主机/DNS/无网络）任何请求都可安全重试；
    /// 超时/断线时请求可能已到服务端，只重试 GET，POST 则切好线路让下一次请求走新入口，
    /// 避免打字/点击被重复执行。
    private func dataWithFailover(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await URLSession.shared.data(for: req)
        } catch let error as URLError {
            let unreachable: [URLError.Code] = [.cannotConnectToHost, .cannotFindHost,
                                                .dnsLookupFailed, .notConnectedToInternet]
            let ambiguous: [URLError.Code] = [.timedOut, .networkConnectionLost]
            let isGET = (req.httpMethod ?? "GET") == "GET"
            guard unreachable.contains(error.code) || (ambiguous.contains(error.code) && isGET) else {
                if ambiguous.contains(error.code), let other = failoverTarget(for: req) {
                    activeEndpoint = other.endpoint
                }
                throw error
            }
            guard let target = failoverTarget(for: req) else { throw error }
            var retry = req
            retry.url = target.url
            let result = try await URLSession.shared.data(for: retry)
            if activeEndpoint != target.endpoint {
                activeEndpoint = target.endpoint
                showToast("已自动切换到\(target.endpoint.label)地址")
            }
            return result
        }
    }

    /// 算出「另一个入口」的等价 URL：按请求 URL 匹配它走的是哪个入口，
    /// 另一个没填或与当前相同则返回 nil（无可切换）。
    private func failoverTarget(for req: URLRequest) -> (endpoint: HubEndpoint, url: URL)? {
        guard let urlString = req.url?.absoluteString else { return nil }
        for endpoint in [HubEndpoint.lan, .remote] {
            guard let base = Self.normalizedBase(savedAddress(for: endpoint)),
                  urlString.hasPrefix(base.absoluteString) else { continue }
            let other = endpoint.other
            guard let otherBase = Self.normalizedBase(savedAddress(for: other)),
                  otherBase != base,
                  let url = URL(string: otherBase.absoluteString
                                + String(urlString.dropFirst(base.absoluteString.count)))
            else { return nil }
            return (other, url)
        }
        return nil
    }

    private func send<T: Decodable>(_ req: URLRequest, as type: T.Type) async throws -> T {
        let (data, resp) = try await dataWithFailover(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { connected = false; throw HubError.message(authFailureMessage) }
        if code >= 400 {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw HubError.message(msg ?? "请求失败（HTTP \(code)）")
        }
        markConnected()
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func jsonBody(_ dict: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
    }

    // 配对：6 位配对码换会话，只需一次。先试局域网地址（填了的话），
    // 连不上自动试外网（Tailscale 代理），在外面也能配。服务端明确回错
    // （配对码不对等）不换地址重试，换了还是同一台中枢。
    func pair(code: String) async throws {
        let candidates = [HubEndpoint.lan, .remote].filter {
            Self.normalizedBase(savedAddress(for: $0)) != nil
        }
        guard !candidates.isEmpty else {
            throw HubError.message("中枢地址有误，去设置里检查局域网地址，或登录 Tailscale 走外网")
        }
        var lastError: Error? = nil
        for endpoint in candidates {
            var req = try request("/api/pair", endpoint: endpoint, method: "POST",
                                  body: jsonBody(["code": code, "device_name": deviceName]))
            req.timeoutInterval = 8
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200,
                      let decoded = try? JSONDecoder().decode(PairResponse.self, from: data),
                      let s = decoded.session else {
                    let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                    throw HubError.message(msg ?? "配对失败，检查地址和配对码")
                }
                session = s
                syncShareExtensionConfig()
                activeEndpoint = endpoint
                connected = true
                statusText = "已连接（\(endpoint.label)）"
                return
            } catch let error as HubError {
                throw error
            } catch {
                lastError = error
                continue
            }
        }
        throw HubError.message("配对失败，局域网和外网都连不上（外网需先登录 Tailscale）：\(lastError?.localizedDescription ?? "检查地址")")
    }

    /// 带已存会话（X-Session）探某个地址的 /api/status
    /// （不改保存的地址）。unauthorized=true 表示中枢应答了但鉴权对不上（401）。
    private func probeStatus(address candidate: String, timeout: TimeInterval = 5)
        async -> (ok: Bool, unauthorized: Bool, status: StatusResponse?) {
        guard let base = Self.normalizedBase(candidate),
              let url = URL(string: base.absoluteString + "/api/status") else {
            return (false, false, nil)
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        applyAuthHeaders(to: &req)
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

    private func applyConnected(_ st: StatusResponse?, endpoint: HubEndpoint? = nil) {
        connected = true
        syncShareExtensionConfig()
        let via = endpoint.map { "（\($0.label)）" } ?? ""
        if let free = st?.disk_free_gb {
            statusText = "已连接\(via) · 剩余 \(String(format: "%.0f", free)) GB"
        } else { statusText = "已连接\(via)" }
    }

    /// 启动/回前台/点重新检测时调用：先探局域网（家里走局域网更快），
    /// 连不上自动切外网（Tailscale 代理）再探；两个都不通才在局域网里
    /// 查找中枢（电脑 IP 变了的常见情况），找到且原 session 验证通过
    /// 就更新局域网地址直接重连，不用重新配对。preferring 是设置页手动
    /// 切线路时指定的入口，优先探它。在外面（上次走外网）时局域网
    /// 只快速探 2.5 秒，免得每次回前台都干等超时。
    func checkStatus(preferring: HubEndpoint? = nil) async {
        statusCheckGeneration += 1
        let generation = statusCheckGeneration
        guard isPaired else {
            connected = false
            statusText = "未配对"
            return
        }
        if !connected { statusText = "正在连接中枢…" }
        var sawUnauthorized = false
        let ordered = preferring.map { [$0, $0.other] } ?? endpointCandidates
        let candidates = ordered.filter { endpointCandidates.contains($0) }
        for endpoint in candidates {
            let quickLANProbe = endpoint == .lan && activeEndpoint == .remote && preferring == nil
            let probe = await probeStatus(address: savedAddress(for: endpoint),
                                          timeout: quickLANProbe ? 2.5 : 5)
            if probe.ok {
                if activeEndpoint != endpoint {
                    showToast("已自动切换到\(endpoint.label)地址")
                }
                activeEndpoint = endpoint
                applyConnected(probe.status, endpoint: endpoint)
                return
            }
            if probe.unauthorized { sawUnauthorized = true }
        }
        if await discoverAndReconnect(manual: false) { return }
        // 期间有更新一轮检测或接口已成功，不许旧结果覆盖成未连接
        guard generation == statusCheckGeneration else { return }
        if let last = lastSuccessAt, Date().timeIntervalSince(last) < 30 {
            connected = true
            return
        }
        connected = false
        if sawUnauthorized {
            statusText = authFailureMessage
        } else if candidates.count > 1 {
            statusText = TailscaleBridge.shared.isRunning
                ? "连不上中枢（局域网和外网都试过了）"
                : "连不上中枢（外网需先登录 Tailscale）"
        } else {
            statusText = "连不上中枢"
        }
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
            if !isPaired {
                // 还没配对：只把地址填好，等用户填配对码
                address = hub.address
                syncShareExtensionConfig()
                activeEndpoint = .lan
                discoveryMessage = "已找到中枢 \(hub.host)，填配对码即可连接"
                if manual { showToast("已找到中枢 \(hub.host)") }
                return true
            }
            // 已配对：先用原会话验证是自家中枢，再改保存的地址，
            // 免得在别的 Wi-Fi 上找到别人的中枢把地址改错
            let probe = await probeStatus(address: hub.address)
            if probe.ok {
                address = hub.address
                activeEndpoint = .lan
                applyConnected(probe.status, endpoint: .lan)
                discoveryMessage = "已找到中枢 \(hub.host)，已自动重连"
                showToast("已自动找到中枢 \(hub.host)")
                clipboardForeground()
                return true
            }
            if probe.unauthorized && manual {
                address = hub.address
                syncShareExtensionConfig()
                activeEndpoint = .lan
                connected = false
                statusText = authFailureMessage
                discoveryMessage = "找到中枢 \(hub.host)，但原来的配对已失效，请重新配对"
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
        syncShareExtensionConfig()
        connected = false
        statusText = "未配对"
        stopClipboardSync()
    }

    // MARK: 文件（家庭共用文件夹，服务端共享空间）

    /// 查询参数编码：保留路径分隔 /，其余特殊字符（& = + # 空格 中文）
    /// 全部百分号编码，否则文件名带 &/+ 时服务端解析会截断/串位
    static func queryEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// 共享根列表（GET /api/shares）：main 恒在，额外共享是电脑上
    /// 另加的文件夹。旧版桌面端没有此接口会抛错，调用方保留只有 main。
    func listShares() async throws -> [ShareRoot] {
        let r: SharesResponse = try await send(try request("/api/shares"),
                                               as: SharesResponse.self)
        return r.shares.isEmpty ? [.main] : r.shares
    }

    /// root 缺省 main 时不带参数，兼容旧版桌面端；额外共享才带 root=
    private func rootQuery(_ root: String) -> String {
        root == ShareRoot.main.id ? "" : "&root=\(Self.queryEncode(root))"
    }

    func listFiles(path: String, root: String = "main") async throws -> [FileItem] {
        let r: FilesResponse = try await send(
            try request("/api/files?path=\(Self.queryEncode(path))\(rootQuery(root))"),
            as: FilesResponse.self)
        return r.items
    }

    func upload(data: Data, name: String, folder: String,
                root: String = "main") async throws {
        let p = Self.queryEncode(folder)
        let n = Self.queryEncode(name)
        var req = try request("/api/upload?path=\(p)&name=\(n)\(rootQuery(root))",
                              method: "POST", body: data,
                              contentType: "application/octet-stream")
        req.timeoutInterval = 300
        let (_, resp) = try await dataWithFailover(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { connected = false; throw HubError.message(authFailureMessage) }
        if code >= 400 { throw HubError.message("上传失败（HTTP \(code)）") }
        markConnected()
    }

    /// 直传电脑桌面（服务端 path=__desktop__ 特例，不进共享空间）
    func uploadToDesktop(data: Data, name: String) async throws {
        try await upload(data: data, name: name, folder: "__desktop__")
    }

    func download(path: String, root: String = "main") async throws -> URL {
        var req = try request("/api/download?path=\(Self.queryEncode(path))\(rootQuery(root))")
        req.timeoutInterval = 300
        let (data, resp) = try await dataWithFailover(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code >= 400 { throw HubError.message("下载失败（HTTP \(code)）") }
        // 每次下载放独立目录：同名文件不互相覆盖，预览/分享拿到的必是新文件
        let name = (path as NSString).lastPathComponent
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("homehub-downloads")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(name.isEmpty ? "文件" : name)
        try data.write(to: tmp, options: .atomic)
        return tmp
    }

    func delete(path: String, root: String = "main") async throws {
        var body: [String: Any] = ["path": path]
        if root != ShareRoot.main.id { body["root"] = root }
        _ = try await send(try request("/api/delete", method: "POST",
                                       body: jsonBody(body)), as: PairResponse.self)
    }

    func mkdir(path: String, root: String = "main") async throws {
        var body: [String: Any] = ["path": path]
        if root != ShareRoot.main.id { body["root"] = root }
        _ = try await send(try request("/api/mkdir", method: "POST",
                                       body: jsonBody(body)), as: PairResponse.self)
    }

    // MARK: 打字 / 剪贴板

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

    func addPhrase(_ text: String) async throws {
        _ = try await send(try request("/api/phrases", method: "POST",
                                       body: jsonBody(["text": text])),
                           as: PairResponse.self)
    }

    func deletePhrase(id: Int) async throws {
        _ = try await send(try request("/api/phrases/delete", method: "POST",
                                       body: jsonBody(["id": id])),
                           as: PairResponse.self)
    }

    // MARK: 桌面便签 / 二维码互通（二级页用）

    /// 便签列表，最新在前（GET /api/notes）
    func fetchNotes() async throws -> [NoteItem] {
        let r: NotesResponse = try await send(try request("/api/notes"),
                                              as: NotesResponse.self)
        return r.items
    }

    func addNote(_ text: String) async throws {
        _ = try await send(try request("/api/notes", method: "POST",
                                       body: jsonBody(["text": text])),
                           as: PairResponse.self)
    }

    func deleteNote(id: Int) async throws {
        _ = try await send(try request("/api/notes/delete", method: "POST",
                                       body: jsonBody(["id": id])),
                           as: PairResponse.self)
    }

    /// 文本/链接生成二维码 PNG（GET /api/qrcode?text=，上限约 213 字节）
    func fetchQRCodePNG(text: String) async throws -> Data {
        // urlQueryAllowed 不转义 & = ?，链接带参数会截断，必须用严格集
        let encoded = text.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics
                .union(CharacterSet(charactersIn: "-._~"))) ?? text
        let req = try request("/api/qrcode?text=\(encoded)")
        let (data, resp) = try await dataWithFailover(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { connected = false; throw HubError.message(authFailureMessage) }
        if code >= 400 {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw HubError.message(msg ?? "二维码生成失败（HTTP \(code)）")
        }
        return data
    }

    /// 在电脑上打开链接（POST /api/open，只支持 http/https）
    func openOnPC(url: String) async throws -> Bool {
        let r: OpenURLResponse = try await send(
            try request("/api/open", method: "POST", body: jsonBody(["url": url])),
            as: OpenURLResponse.self)
        return r.executed ?? false
    }

    func sendClipboard(_ text: String) async throws {
        try await uploadClipboard(text)
    }

    func fetchClipboard() async throws -> String {
        let r: ClipboardResponse = try await send(try request("/api/clipboard"), as: ClipboardResponse.self)
        return r.text ?? ""
    }

    // MARK: 远程桌面（MJPEG 看屏 + 画面比例坐标 0-1 操作鼠标）

    /// MJPEG 流请求（multipart boundary=hubframe，每帧带 Content-Length）。
    /// 鉴权走 request() 统一带的 X-Session 头，配对时
    /// 再加 session 查询参数双保险；timeoutInterval 是无数据超时，
    /// 帧流持续到达不会误杀，服务端单次连接最长 600 秒。
    /// scale 固定两位小数（"1.00"/"0.75"/"0.50"）：服务端 parse::<f64> 都认，
    /// 但 "\(1.0)" 这类插值格式随 Swift 版本可能变，写死格式最稳。
    private func frameQuery(scale: Double, quality: Int) -> String {
        let s = min(1.0, max(0.1, scale))
        let q = min(95, max(20, quality))
        return "scale=\(String(format: "%.2f", s))&quality=\(q)"
    }

    func screenStreamRequest(fps: Int, scale: Double, quality: Int) throws -> URLRequest {
        var path = "/api/screen/stream?fps=\(fps)&\(frameQuery(scale: scale, quality: quality))"
        if !session.isEmpty {
            let s = session.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? session
            path += "&session=\(s)"
        }
        var req = try request(path)
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        return req
    }

    /// 单帧拉取（iOS 轮询）：画面没变服务端回 204（result.data 为 nil）。
    /// 鉴权走 request() 统一带的 X-Session 头；
    /// 失败抛 ScreenFrameFailure，状态码/实际地址/原因齐全，界面直接显示。
    func screenFrame(scale: Double, quality: Int, etag: String?,
                     endpoint: HubEndpoint? = nil) async throws -> ScreenFrameResult {
        let req: URLRequest
        do {
            // 鉴权头 X-Session 由 request() 统一带；
            // 配对时再加 session 查询参数双保险（同 MJPEG 流）
            var path = "/api/screen/frame?\(frameQuery(scale: scale, quality: quality))"
            if !session.isEmpty {
                let s = session.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? session
                path += "&session=\(s)"
            }
            req = try request(path, endpoint: endpoint ?? currentEndpoint)
        } catch {
            throw ScreenFrameFailure(
                statusCode: nil, requestURL: nil, shortReason: "没填地址",
                message: "中枢地址有误：\(activeAddressDescription)。去「设置」检查局域网地址，或登录 Tailscale 走外网。",
                isFatal: true)
        }
        var frameReq = req
        // 4 秒无数据算超时：正常一帧局域网 <1 秒、外网也就几秒；
        // 地址失效时快速失败，远程页才能尽快切另一地址/重新发现中枢
        frameReq.timeoutInterval = 4
        frameReq.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag = etag { frameReq.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let sentURL = frameReq.url?.absoluteString

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await dataWithFailover(frameReq)
        } catch let error as URLError {
            throw Self.classifyFrameError(error, fallbackURL: sentURL)
        }
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        // 实际命中的地址以响应 URL 为准（自动切线路后和发出时可能不同）
        let hitURL = resp.url?.absoluteString ?? sentURL
        let contentType = http?.value(forHTTPHeaderField: "Content-Type")

        if code == 204 {
            return ScreenFrameResult(data: nil, etag: etag, statusCode: 204,
                                     requestURL: hitURL ?? "", byteCount: 0,
                                     contentType: contentType)
        }
        if code == 200 {
            if data.isEmpty {
                throw ScreenFrameFailure(
                    statusCode: 200, requestURL: hitURL, shortReason: "空画面",
                    message: "服务端回了 200 但画面是 0 字节，电脑那边截屏可能卡住了。等几秒重试，或重启电脑上的中枢。",
                    isFatal: false)
            }
            return ScreenFrameResult(data: data,
                                     etag: http?.value(forHTTPHeaderField: "ETag"),
                                     statusCode: 200, requestURL: hitURL ?? "",
                                     byteCount: data.count, contentType: contentType)
        }
        // 非 200/204：把服务端 JSON 里的 error 原文带出来，别只报状态码
        let serverMsg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        let suffix = serverMsg.map { "服务端说：\($0)" } ?? ""
        switch code {
        case 401:
            connected = false
            throw ScreenFrameFailure(
                statusCode: 401, requestURL: hitURL, shortReason: "登录失效",
                message: "登录/配对失效（401）：\(authFailureMessage)。\(suffix)",
                isFatal: true)
        case 501:
            throw ScreenFrameFailure(
                statusCode: 501, requestURL: hitURL, shortReason: "电脑无桌面",
                message: "电脑没有图形桌面、截不了屏（501）：中枢要跑在已登录的桌面会话里（锁屏/远程桌面断开/无桌面系统都会这样）。\(suffix)",
                isFatal: true)
        case 403:
            throw ScreenFrameFailure(
                statusCode: 403, requestURL: hitURL, shortReason: "被拒绝",
                message: "被中枢拒绝（403）：多半是远程访问开关关了、只允许局域网。回家连同一 Wi-Fi，或在电脑中枢里打开远程访问。\(suffix)",
                isFatal: true)
        case 404:
            throw ScreenFrameFailure(
                statusCode: 404, requestURL: hitURL, shortReason: "接口不存在",
                message: "中枢没有看屏接口（404）：电脑上的中枢版本太旧，或这个地址不是家庭中枢。升级电脑端中枢。\(suffix)",
                isFatal: true)
        default:
            throw ScreenFrameFailure(
                statusCode: code, requestURL: hitURL, shortReason: "HTTP \(code)",
                message: "画面请求失败（HTTP \(code)）。\(suffix)",
                isFatal: false)
        }
    }

    /// 没拿到 HTTP 响应的失败分类：超时/连不上/地址错/没网分别说清；
    /// 取消（切 Tab/手动停止）转 CancellationError，上层不计失败、不报错。
    private static func classifyFrameError(_ error: URLError,
                                           fallbackURL: String?) -> Error {
        if error.code == .cancelled { return CancellationError() }
        let url = (error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
            ?? fallbackURL
        let host = url.flatMap { URL(string: $0)?.host } ?? "中枢"
        switch error.code {
        case .timedOut:
            return ScreenFrameFailure(
                statusCode: nil, requestURL: url, shortReason: "连接超时",
                message: "连接超时：\(host) 4 秒没回应。电脑关机/休眠、中枢没启动，或不在同一网络（出门走外网需登录 Tailscale）。",
                isFatal: false)
        case .cannotConnectToHost:
            return ScreenFrameFailure(
                statusCode: nil, requestURL: url, shortReason: "连不上主机",
                message: "连不上 \(host)：地址能到但端口没人应答，电脑上的中枢多半没启动，或端口填错了。（URLError \(error.code.rawValue)）",
                isFatal: false)
        case .cannotFindHost, .dnsLookupFailed:
            return ScreenFrameFailure(
                statusCode: nil, requestURL: url, shortReason: "地址解析不了",
                message: "地址解析不了：\(host) 这个名字查不到。检查设置里的地址拼写，或直接填 IP。",
                isFatal: false)
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
            return ScreenFrameFailure(
                statusCode: nil, requestURL: url, shortReason: "手机没网",
                message: "手机当前没网或网络断了（\(error.localizedDescription)，URLError \(error.code.rawValue)）。连上 Wi-Fi/蜂窝数据再试；LiveContainer 里还要确认宿主 App 的本地网络权限开着。",
                isFatal: false)
        case .appTransportSecurityRequiresSecureConnection:
            return ScreenFrameFailure(
                statusCode: nil, requestURL: url, shortReason: "明文被拦",
                message: "明文 HTTP 被系统拦了（URLError \(error.code.rawValue)）：在 LiveContainer 里运行时用的是宿主 App 的网络权限，本 App 的 Info.plist 不生效。给宿主 App 开本地网络权限，或换宿主/自签安装。",
                isFatal: true)
        case .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot:
            return ScreenFrameFailure(
                statusCode: nil, requestURL: url, shortReason: "证书问题",
                message: "HTTPS 证书校验不过：中枢一般走 http，检查地址是不是误填了 https。",
                isFatal: true)
        default:
            return ScreenFrameFailure(
                statusCode: nil, requestURL: url,
                shortReason: "连接失败",
                message: "连接失败：\(error.localizedDescription)（URLError \(error.code.rawValue)）",
                isFatal: false)
        }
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

    // MARK: 远程桌面真拖拽（按下/移动/松开，字段 x,y,button 同 click）

    /// 按下鼠标键（POST /api/screen/down；旧服务端无此接口会抛错，
    /// RemoteView 据此降级 click/drag）
    func screenDown(x: Double, y: Double, button: String = "left") async throws {
        var req = try request("/api/screen/down", method: "POST",
                              body: jsonBody(["x": x, "y": y, "button": button]))
        req.timeoutInterval = 5
        _ = try await send(req, as: PairResponse.self)
    }

    /// 松开鼠标键（POST /api/screen/up）
    func screenUp(x: Double, y: Double, button: String = "left") async throws {
        var req = try request("/api/screen/up", method: "POST",
                              body: jsonBody(["x": x, "y": y, "button": button]))
        req.timeoutInterval = 5
        _ = try await send(req, as: PairResponse.self)
    }

    /// 按住移动（POST /api/screen/move；button 表示当前按住的键）
    func screenMove(x: Double, y: Double, button: String = "left") async throws {
        var req = try request("/api/screen/move", method: "POST",
                              body: jsonBody(["x": x, "y": y, "button": button]))
        req.timeoutInterval = 5
        _ = try await send(req, as: PairResponse.self)
    }

    // MARK: 电源 / 电脑截屏 / 电脑状态（远程桌面页用）

    /// 电源动作 lock/sleep/shutdown/restart，返回服务端说明；没执行抛错
    func powerAction(_ action: String) async throws -> String {
        var req = try request("/api/power", method: "POST",
                              body: jsonBody(["action": action]))
        req.timeoutInterval = 10
        let r: PowerResponse = try await send(req, as: PowerResponse.self)
        if r.executed == false {
            throw HubError.message(r.note ?? "电源操作没执行")
        }
        return r.note ?? "已执行"
    }

    /// 截取电脑屏幕并保存到共享空间「照片」，返回保存路径
    func saveScreenshot() async throws -> String {
        var req = try request("/api/screenshot", method: "POST",
                              body: jsonBody(["save": true]))
        req.timeoutInterval = 15
        let r: ScreenshotResponse = try await send(req, as: ScreenshotResponse.self)
        return r.path ?? "共享空间「照片」"
    }

    /// 电脑状态（CPU/内存/磁盘），远程页缩小成一行显示
    func fetchSystemStatus() async throws -> SystemStatusResponse {
        var req = try request("/api/system")
        req.timeoutInterval = 5
        return try await send(req, as: SystemStatusResponse.self)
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

    func deviceAction(deviceId: String, action: String, value: Int = 0) async throws {
        _ = try await send(try request("/api/control/action", method: "POST",
                                       body: jsonBody(["device_id": deviceId,
                                                       "action": action,
                                                       "value": value])),
                           as: PairResponse.self)
    }

    /// 添加可控设备（manual 只记状态 / http webhook / dlna 电视地址）
    func addControlDevice(name: String, type: String, control: String,
                          address: String) async throws {
        _ = try await send(try request("/api/control/devices", method: "POST",
                                       body: jsonBody(["name": name, "type": type,
                                                       "control": control,
                                                       "address": address])),
                           as: PairResponse.self)
    }

    func deleteControlDevice(deviceId: String) async throws {
        _ = try await send(try request("/api/control/devices/delete", method: "POST",
                                       body: jsonBody(["id": deviceId])),
                           as: PairResponse.self)
    }

    /// 局域网全部设备 + 已配对设备（refresh=true 立即重扫，约数秒）
    func lanDevices(refresh: Bool = false) async throws -> LanDevicesResponse {
        var req = try request("/api/lan/devices" + (refresh ? "?refresh=1" : ""))
        req.timeoutInterval = refresh ? 60 : 30
        return try await send(req, as: LanDevicesResponse.self)
    }

    /// Wake-on-LAN 唤醒（经中枢广播；目标需插网线且开启 WoL）
    func wake(mac: String) async throws -> String {
        let r: PowerResponse = try await send(
            try request("/api/power", method: "POST",
                        body: jsonBody(["action": "wake", "mac": mac])),
            as: PowerResponse.self)
        return r.note ?? "唤醒包已发出"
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
        guard isPaired else { clipSyncStatus = "未登录，剪贴板未同步"; return }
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
