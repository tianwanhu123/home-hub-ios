import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 系统分享扩展：任意 App 分享菜单点「家庭中枢」直传电脑桌面
//
// 扩展进程跑不了主 App 的内置 Tailscale 代理，只能读 App Group 里
// 主 App 同步的局域网地址+会话直连，所以必须连家里 Wi-Fi（界面和
// 失败提示都如实写明）。文件优先；纯文本/链接发到电脑剪贴板。

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let model = ShareModel()
        model.onClose = { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil,
                                                   completionHandler: nil)
        }
        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        model.load(from: extensionContext)
    }
}

struct ShareFile {
    var name: String
    var data: Data
}

@MainActor
final class ShareModel: ObservableObject {
    enum Phase {
        case loading
        case ready
        case sending(String)
        case done(String)
        case failed(String)
    }

    @Published var phase: Phase = .loading
    @Published var files: [ShareFile] = []
    @Published var text: String? = nil
    var onClose: (() -> Void)? = nil

    private var hubAddress: String {
        UserDefaults(suiteName: "group.cc.homehub.app")?
            .string(forKey: "hub_address") ?? ""
    }
    private var hubSession: String {
        UserDefaults(suiteName: "group.cc.homehub.app")?
            .string(forKey: "hub_session") ?? ""
    }
    var isConfigured: Bool { !hubAddress.isEmpty && !hubSession.isEmpty }

    // MARK: 读取分享内容（文件优先，文本兜底）

    func load(from context: NSExtensionContext?) {
        let providers = (context?.inputItems as? [NSExtensionItem])?
            .flatMap { $0.attachments ?? [] } ?? []
        Task {
            var loadedFiles: [ShareFile] = []
            var loadedText: String? = nil
            for provider in providers {
                if let file = await Self.loadFile(provider) {
                    loadedFiles.append(file)
                } else if loadedText == nil,
                          let t = await Self.loadText(provider) {
                    loadedText = t
                }
            }
            files = loadedFiles
            // 有文件就只传文件，附带文本不抢戏
            text = loadedFiles.isEmpty ? loadedText : nil
            if files.isEmpty && text == nil {
                phase = .failed("没读到可分享的内容，换个文件再试试。")
            } else {
                phase = .ready
            }
        }
    }

    /// 读一个附件为文件：先试 file-url（文件 App/微信文件），
    /// 再按注册类型读数据（相册照片/视频、PDF 等）
    private static func loadFile(_ provider: NSItemProvider) async -> ShareFile? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           let url = await loadItem(provider, UTType.fileURL.identifier) as? URL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                return ShareFile(name: url.lastPathComponent, data: data)
            }
        }
        // 挑一个真正的数据类型（排除文本/链接/图片的附带表示之外的杂项）
        let dataTypes = provider.registeredTypeIdentifiers.filter { id in
            guard let type = UTType(id) else { return false }
            if type.conforms(to: .plainText) || type.conforms(to: .url) { return false }
            return type.conforms(to: .data) || type.conforms(to: .item)
        }
        for typeId in dataTypes {
            if let file = await loadFileRepresentation(provider, typeId: typeId) {
                return file
            }
        }
        return nil
    }

    private static func loadFileRepresentation(_ provider: NSItemProvider,
                                               typeId: String) async -> ShareFile? {
        await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                // 临时文件在回调返回后就被系统删掉，必须在回调里读完
                guard let url, let data = try? Data(contentsOf: url) else {
                    continuation.resume(returning: nil)
                    return
                }
                var name = url.lastPathComponent
                if (name as NSString).pathExtension.isEmpty,
                   let ext = UTType(typeId)?.preferredFilenameExtension {
                    name += ".\(ext)"
                }
                if name.isEmpty { name = "分享文件" }
                continuation.resume(returning: ShareFile(name: name, data: data))
            }
        }
    }

    private static func loadItem(_ provider: NSItemProvider,
                                 _ typeId: String) async -> Any? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }

    private static func loadText(_ provider: NSItemProvider) async -> String? {
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let item = await loadItem(provider, UTType.plainText.identifier) {
            if let s = item as? String, !s.isEmpty { return s }
            if let d = item as? Data, let s = String(data: d, encoding: .utf8),
               !s.isEmpty { return s }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let url = await loadItem(provider, UTType.url.identifier) as? URL {
            return url.absoluteString
        }
        return nil
    }

    // MARK: 发送

    /// destination: "__desktop__" 直达桌面，"" 进共享空间根目录临时中转
    func sendFiles(to destination: String) {
        guard isConfigured else {
            phase = .failed("还没配对：先打开「家庭中枢」App 连上家里电脑，再回来分享。")
            return
        }
        let toSend = files
        Task {
            var ok = 0
            for (index, file) in toSend.enumerated() {
                phase = .sending("正在传 \(index + 1)/\(toSend.count)：\(file.name)")
                do {
                    try await upload(file, folder: destination)
                    ok += 1
                } catch {
                    phase = .failed(failureMessage(error))
                    return
                }
            }
            phase = .done(destination == "__desktop__"
                          ? (ok == 1 ? "已传到电脑桌面" : "已传到电脑桌面（\(ok) 个）")
                          : "已传到共享空间，去电脑上取")
        }
    }

    func sendTextToClipboard() {
        guard let text else { return }
        guard isConfigured else {
            phase = .failed("还没配对：先打开「家庭中枢」App 连上家里电脑，再回来分享。")
            return
        }
        Task {
            phase = .sending("正在发到电脑剪贴板…")
            do {
                var req = try makeRequest("/api/clipboard", method: "POST")
                req.httpBody = try JSONSerialization.data(
                    withJSONObject: ["text": text, "from": "ios-share"])
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                try await perform(req)
                phase = .done("已发到电脑剪贴板，直接粘贴就行")
            } catch {
                phase = .failed(failureMessage(error))
            }
        }
    }

    func backToReady() { phase = .ready }

    private func failureMessage(_ error: Error) -> String {
        if let hub = error as? ShareHubError { return hub.message }
        return "传失败了：\(error.localizedDescription)。分享直传需连家里 Wi-Fi（外网暂不支持），确认手机和电脑同一网络、电脑上中枢开着。"
    }

    private func upload(_ file: ShareFile, folder: String) async throws {
        let path = "/api/upload?path=\(Self.queryEncode(folder))"
            + "&name=\(Self.queryEncode(file.name))"
        var req = try makeRequest(path, method: "POST")
        req.httpBody = file.data
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 300
        try await perform(req)
    }

    private func makeRequest(_ path: String, method: String) throws -> URLRequest {
        var address = hubAddress.filter { !$0.isWhitespace }
        let lower = address.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            address = "http://" + address
        }
        while address.hasSuffix("/") { address.removeLast() }
        guard let url = URL(string: address + path), url.host != nil else {
            throw ShareHubError(message: "中枢地址有误：打开「家庭中枢」App 检查局域网地址。")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        req.setValue(hubSession, forHTTPHeaderField: "X-Session")
        return req
    }

    private func perform(_ req: URLRequest) async throws {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 {
            throw ShareHubError(message: "配对失效：打开「家庭中枢」App 重新配对后再分享。")
        }
        if code >= 400 {
            let msg = (try? JSONSerialization.jsonObject(with: data)
                       as? [String: Any])?["error"] as? String
            throw ShareHubError(message: msg ?? "传失败了（HTTP \(code)）。")
        }
    }

    static func queryEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

struct ShareHubError: Error {
    var message: String
}

// MARK: - 扩展界面

struct ShareView: View {
    @ObservedObject var model: ShareModel

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                content
                Spacer()
                Text("分享直传需连家里 Wi-Fi，外网暂不支持")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            .navigationTitle("家庭中枢")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { model.onClose?() }
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView("正在读取分享内容…")
                .padding(.top, 40)
        case .ready:
            readyContent
        case .sending(let text):
            VStack(spacing: 14) {
                ProgressView()
                Text(text).font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 40)
        case .done(let text):
            VStack(spacing: 16) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 52)).foregroundStyle(.green)
                Text(text).font(.headline).multilineTextAlignment(.center)
                Button("完成") { model.onClose?() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            .padding(.top, 32)
        case .failed(let text):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 44)).foregroundStyle(.orange)
                Text(text).font(.subheadline).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("返回") { model.backToReady() }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    Button("关闭") { model.onClose?() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
            }
            .padding(.top, 32)
        }
    }

    @ViewBuilder
    private var readyContent: some View {
        if !model.files.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: model.files.count == 1
                      ? "doc.fill" : "doc.on.doc.fill")
                    .font(.system(size: 44)).foregroundStyle(.blue)
                Text(model.files.count == 1
                     ? model.files[0].name
                     : "\(model.files.count) 个文件")
                    .font(.headline).lineLimit(2)
                    .multilineTextAlignment(.center)
                if model.files.count > 1 {
                    Text(model.files.map(\.name).joined(separator: "、"))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(3).multilineTextAlignment(.center)
                }
            }
            .padding(.top, 12)
            VStack(spacing: 12) {
                Button {
                    model.sendFiles(to: "__desktop__")
                } label: {
                    Label("传到电脑桌面", systemImage: "desktopcomputer")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Button {
                    model.sendFiles(to: "")
                } label: {
                    Label("传到共享空间临时中转", systemImage: "house.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        } else if let text = model.text {
            VStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard.fill")
                    .font(.system(size: 44)).foregroundStyle(.purple)
                Text(text).font(.subheadline).lineLimit(4)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 12)
            Button {
                model.sendTextToClipboard()
            } label: {
                Label("发到电脑剪贴板", systemImage: "doc.on.clipboard")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        if !model.isConfigured {
            Text("还没配对：先打开「家庭中枢」App 连上家里电脑，再回来分享。")
                .font(.footnote).foregroundStyle(.orange)
                .multilineTextAlignment(.center)
        }
    }
}
