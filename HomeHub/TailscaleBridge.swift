import Foundation
import SwiftUI
import UIKit
import Tsbridge

// MARK: - 内置 Tailscale（tsnet userspace，不装 VPN 配置、不走中继）
//
// Go 桥在仓库 tsnet/tsbridge/bridge.go，CI 用 gomobile bind -target=ios
// 出 Tsbridge.xcframework 链进工程。Swift 侧调用：
//   TsbridgeStart(stateDir, hostname) -> 状态 JSON 字符串
//   TsbridgeStatusJSON()              -> 状态 JSON 字符串
//   TsbridgeStartProxy(peerPrefix, localPort) -> "ok" / 错误信息
//   TsbridgeStop()
// 状态 JSON：{state, login_url, self_ip, hostname, peers:[{name,ip,online}]}
// state == "Running" 已登录；"NeedsLogin" 时 login_url 是登录链接，
// 用 Safari 打开登录和电脑端同一个 Tailscale 账号即可。
//
// App 启动即 start + startProxy("home-hub", 18765)：本机
// 127.0.0.1:18765 转发到 tailnet 里名为 home-hub* 的电脑中枢 :8765，
// 外网地址自动就是 127.0.0.1:18765，用户不用填、不用记。
// 登录状态存 Application Support/tsnet，登一次长期有效。

struct TailscalePeer: Decodable, Identifiable {
    var name: String
    var ip: String
    var online: Bool
    var id: String { name + "@" + ip }
    /// 电脑端中枢的 hostname 前缀（home-hub / home-hub-2 …）
    var isHomeHub: Bool {
        let host = name.split(separator: ".").first.map(String.init) ?? name
        return host == "home-hub" || host.hasPrefix("home-hub-")
    }
}

struct TailscaleStatus: Decodable {
    var state: String = "stopped"
    var login_url: String = ""
    var self_ip: String = ""
    var hostname: String = ""
    var peers: [TailscalePeer] = []
    var error: String? = nil

    // 桥的 error 状态 JSON 里 peers 是 null、部分字段可能缺失，
    // 全部 decodeIfPresent 兜底，别让一次解码失败吞掉错误状态
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "stopped"
        login_url = try c.decodeIfPresent(String.self, forKey: .login_url) ?? ""
        self_ip = try c.decodeIfPresent(String.self, forKey: .self_ip) ?? ""
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        peers = try c.decodeIfPresent([TailscalePeer].self, forKey: .peers) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
    private enum CodingKeys: String, CodingKey {
        case state, login_url, self_ip, hostname, peers, error
    }

    var isRunning: Bool { state == "Running" }
    var needsLogin: Bool { state == "NeedsLogin" }
    var loginURL: URL? {
        login_url.isEmpty ? nil : URL(string: login_url)
    }
    /// tailnet 里的家里中枢（在线优先）
    var homeHubPeer: TailscalePeer? {
        peers.first { $0.isHomeHub && $0.online } ?? peers.first { $0.isHomeHub }
    }
}

@MainActor
final class TailscaleBridge: ObservableObject {
    static let shared = TailscaleBridge()

    /// 外网入口：本机代理端口，HubStore 的 remote 地址写死这个
    static let proxyAddress = "127.0.0.1:18765"
    static let proxyPort = 18765
    static let peerPrefix = "home-hub"
    static let hostname = "home-hub-ios"

    @Published private(set) var status = TailscaleStatus()
    /// 外网多账号：每个账号独立 tsnet 状态目录，切换即停旧启新
    struct Account: Codable, Identifiable { var id: String; var name: String }
    @Published private(set) var accounts: [Account] = []
    @Published private(set) var activeAccountID: String = ""
    private func loadAccounts() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "ts_accounts"),
           let list = try? JSONDecoder().decode([Account].self, from: data), !list.isEmpty {
            accounts = list
        } else { accounts = [Account(id: "default", name: "账号 1")] }
        activeAccountID = d.string(forKey: "ts_active_account") ?? accounts[0].id
        if !accounts.contains(where: { $0.id == activeAccountID }) { activeAccountID = accounts[0].id }
        saveAccounts()
    }
    private func saveAccounts() {
        let d = UserDefaults.standard
        d.set(try? JSONEncoder().encode(accounts), forKey: "ts_accounts")
        d.set(activeAccountID, forKey: "ts_active_account")
    }
    func addAccount() {
        loadAccounts()
        let acc = Account(id: UUID().uuidString, name: "账号 \(accounts.count + 1)")
        accounts.append(acc); saveAccounts()
        switchAccount(acc.id)
    }
    func switchAccount(_ id: String) {
        loadAccounts()
        guard accounts.contains(where: { $0.id == id }) else { return }
        activeAccountID = id; saveAccounts()
        started = false; status = TailscaleStatus()
        Task.detached(priority: .userInitiated) { TsbridgeStop() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.startIfNeeded() }
    }
    func deleteAccount(_ id: String) {
        loadAccounts()
        guard accounts.count > 1, id != activeAccountID else { return }
        accounts.removeAll { $0.id == id }; saveAccounts()
        try? FileManager.default.removeItem(atPath: Self.stateDir(accountID: id))
    }
    /// 代理监听是否已起来（"ok" 以外是错误信息，设置页显示）
    @Published private(set) var proxyError: String? = nil

    private var started = false
    private var pollTask: Task<Void, Never>? = nil

    var isRunning: Bool { status.isRunning }

    /// 给人看的一行状态
    var statusLine: String {
        switch status.state {
        case "Running":
            let who = status.hostname.isEmpty ? "已登录" : status.hostname
            return status.self_ip.isEmpty ? "已登录（\(who)）"
                : "已登录（\(who) · \(status.self_ip)）"
        case "NeedsLogin":
            return "未登录，点下面按钮登录 Tailscale"
        case "Starting", "stopped":
            return "正在启动…"
        case "error":
            return "启动失败：\(status.error ?? "未知错误")"
        default:
            return "状态：\(status.state)"
        }
    }

    /// App 启动时调用（幂等）：后台线程 start + startProxy，然后轮询状态。
    /// 桥的调用可能阻塞几秒（状态查询带 5 秒超时），绝不在主线程调。
    func startIfNeeded() {
        guard !started else { return }
        started = true
        loadAccounts()
        let dir = Self.stateDir(accountID: activeAccountID)
        Task.detached(priority: .userInitiated) {
            let json = TsbridgeStart(dir, Self.hostname) ?? ""
            let proxy = TsbridgeStartProxy(Self.peerPrefix, Self.proxyPort) ?? ""
            await MainActor.run {
                self.apply(json: json)
                self.proxyError = (proxy == "ok" || proxy.isEmpty) ? nil : proxy
            }
        }
        startPolling()
    }

    /// 回前台 / 点重新检测时刷新一次（登录完切回来立刻看到 Running）
    func refresh() {
        guard started else { startIfNeeded(); return }
        Task.detached(priority: .userInitiated) {
            let json = TsbridgeStatusJSON() ?? ""
            await MainActor.run { self.apply(json: json) }
        }
    }

    /// Safari 打开登录链接（登录和电脑端同一个 Tailscale 账号）
    func openLogin() {
        guard let url = status.loginURL else { return }
        UIApplication.shared.open(url)
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                // 未登录时勤查（等登录链接/等登录完成），已登录放慢
                let running = await MainActor.run { self?.status.isRunning ?? false }
                try? await Task.sleep(
                    nanoseconds: (running ? 15 : 3) * 1_000_000_000)
                guard !Task.isCancelled else { return }
                let json = await Task.detached(priority: .utility) {
                    TsbridgeStatusJSON() ?? ""
                }.value
                await MainActor.run { self?.apply(json: json) }
            }
        }
    }

    private func apply(json: String) {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(TailscaleStatus.self, from: data)
        else { return }
        if decoded.state != status.state
            || decoded.login_url != status.login_url
            || decoded.self_ip != status.self_ip
            || decoded.peers.count != status.peers.count
            || decoded.homeHubPeer?.online != status.homeHubPeer?.online {
            status = decoded
        }
    }

    private static func stateDir(accountID: String = "default") -> String {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent(accountID == "default" ? "tsnet" : "tsnet-\(accountID)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir.path
    }
}
