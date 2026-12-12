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

struct ClipboardEntry: Identifiable {
    var text: String
    var from: String?
    var seq: Int?
    var updatedAt: String?
    var id: String { "\(seq ?? 0)-\(text.hashValue)" }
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

    // MARK: 剪贴板自动同步状态
    @AppStorage("hub_clip_auto") var clipAutoSync: Bool = true {
        didSet { if clipAutoSync { clipboardForeground() } else { stopClipboardSync() } }
    }
    @AppStorage("hub_clip_seq") var clipSeq: Int = 0
    @AppStorage("hub_clip_device_id") var clipDeviceId: String = ""
    @AppStorage("hub_clip_change_count") var clipSeenChangeCount: Int = -1
    @Published var clipSyncStatus = "剪贴板自动同步待开启"
    @Published var clipHistory: [ClipboardEntry] = []
    var clipPollTask: Task<Void, Never>? = nil
    var clipWatchTask: Task<Void, Never>? = nil
    var clipLastText = ""
    var clipForegroundActive = false

    var baseURL: URL? {
        var a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return nil }
        if !a.hasPrefix("http://") && !a.hasPrefix("https://") { a = "http://" + a }
        while a.hasSuffix("/") { a.removeLast() }
        return URL(string: a)
    }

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

    func checkStatus() async {
        guard isPaired else { connected = false; statusText = "未配对"; return }
        do {
            let st: StatusResponse = try await send(try request("/api/status"), as: StatusResponse.self)
            connected = true
            if let free = st.disk_free_gb {
                statusText = "已连接 · 剩余 \(String(format: "%.0f", free)) GB"
            } else { statusText = "已连接" }
        } catch {
            connected = false
            statusText = "连不上中枢"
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
    func sendText(_ text: String) async throws {
        _ = try await send(try request("/api/text", method: "POST",
                                       body: jsonBody(["text": text])), as: PairResponse.self)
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

    /// 最近 20 条同步记录；服务端返回形状做容错解析，拿不到就静默
    func refreshClipHistory() async {
        guard isPaired, let req = try? request("/api/clipboard/history"),
              let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) else { return }
        let rows: [[String: Any]]
        if let arr = obj as? [[String: Any]] {
            rows = arr
        } else if let dict = obj as? [String: Any] {
            rows = (dict["items"] as? [[String: Any]])
                ?? (dict["history"] as? [[String: Any]])
                ?? (dict["list"] as? [[String: Any]]) ?? []
        } else { return }
        clipHistory = Array(rows.compactMap { row in
            guard let text = row["text"] as? String, !text.isEmpty else { return nil }
            return ClipboardEntry(
                text: text,
                from: row["from"] as? String,
                seq: (row["seq"] as? NSNumber)?.intValue,
                updatedAt: (row["updated_at"] as? String)
                    ?? (row["updated_at"] as? NSNumber).map { "\($0)" })
        }.prefix(20))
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
