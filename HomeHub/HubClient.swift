import Foundation
import SwiftUI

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
    var text: String
    var from: String?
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
        _ = try await send(try request("/api/clipboard", method: "POST",
                                       body: jsonBody(["text": text])), as: PairResponse.self)
    }

    func fetchClipboard() async throws -> String {
        let r: ClipboardResponse = try await send(try request("/api/clipboard"), as: ClipboardResponse.self)
        return r.text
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

func formatSize(_ bytes: Int64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    let kb = Double(bytes) / 1024
    if kb < 1024 { return String(format: "%.0f KB", kb) }
    let mb = kb / 1024
    if mb < 1024 { return String(format: "%.1f MB", mb) }
    return String(format: "%.2f GB", mb / 1024)
}
