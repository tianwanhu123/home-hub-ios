import SwiftUI
import UIKit
import WebKit

// MARK: - 语音视频通话（二级页，入口在「更多工具」）
//
// 通话页由桌面中枢提供：<中枢地址>/call（LiveKit），页面自己向
// /api/call/token 拿 token，本页只负责用 WKWebView 打开它并授予
// 摄像头/麦克风。地址走 HubStore.baseURL，和其它接口同一套线路
// （家里局域网、出门 Tailscale 本机代理 127.0.0.1:18765）。
//
// 鉴权双保险（同远程看屏的做法）：首次加载带 X-Session 头，URL 上
// 再带 ?session=…&name=设备名。页面里的 fetch 不会自动带自定义头，
// 桌面端要么认 query 里的 session、要么在 /call 响应里下 cookie，
// 否则 /api/call/token 会 401——联调时先查这里。
//
// 已知风险（需真机验证）：WKWebView 的 getUserMedia 要求安全上下文，
// http://局域网IP 不是安全上下文，navigator.mediaDevices 可能直接
// 不存在、下面的授权回调根本不会被调用；http://127.0.0.1（外网走
// Tailscale 代理时）算可信来源，反而可能通。LiveContainer 里运行
// 时摄像头/麦克风权限看的是宿主 App 的 Info.plist 和系统授权，
// 本 App 的 NSCamera/NSMicrophone 说明不生效。

struct CallView: View {
    @EnvironmentObject var store: HubStore
    /// 聊天会话 id：房间按会话分（单聊 dm-<id>、群聊 group-<id>，
    /// 服务端据 conv 参数分房）；nil = 旧入口「家庭通话」单房间
    var convId: String? = nil
    /// true 视频 / false 语音（页面据此决定开不开摄像头）
    var video: Bool = true
    /// 通话页标题（对方/群名）；nil 用默认
    var callTitle: String? = nil
    @State private var isLoading = true
    @State private var errorMessage: String? = nil
    @State private var reloadToken = 0

    /// <中枢>/call?session=…&name=…；没配对或地址有误时为 nil
    private var callURL: URL? {
        guard store.isPaired, let base = store.baseURL else { return nil }
        var components = URLComponents(
            url: base.appendingPathComponent("call"),
            resolvingAgainstBaseURL: false)
        // 严格百分号编码：session 里若有 + / &，不编码会被服务端
        // query 解析成空格/截断，配对就对不上了
        let encode = { (value: String) in
            value.addingPercentEncoding(
                withAllowedCharacters: CharacterSet.alphanumerics
                    .union(CharacterSet(charactersIn: "-._~"))) ?? value
        }
        var items = [
            URLQueryItem(name: "session", value: encode(store.session)),
            URLQueryItem(name: "name", value: encode(store.deviceName)),
            URLQueryItem(name: "video", value: video ? "1" : "0"),
        ]
        if let convId, !convId.isEmpty {
            items.append(URLQueryItem(name: "conv", value: encode(convId)))
        }
        components?.percentEncodedQueryItems = items
        return components?.url
    }

    var body: some View {
        ZStack {
            if let url = callURL {
                CallWebView(url: url,
                            session: store.session,
                            reloadToken: reloadToken,
                            onLoadingChange: { isLoading = $0 },
                            onError: { errorMessage = $0 })
                    .ignoresSafeArea(edges: .bottom)
            } else {
                unavailableView
            }

            if isLoading && errorMessage == nil && callURL != nil {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在打开通话页…")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(20)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }

            if let errorMessage {
                errorView(errorMessage)
            }
        }
        .navigationTitle(callTitle ?? (video ? "视频通话" : "语音通话"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    errorMessage = nil
                    isLoading = true
                    reloadToken += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(callURL == nil)
                .accessibilityLabel("重新加载通话页")
            }
        }
    }

    private var unavailableView: some View {
        VStack(spacing: 12) {
            Image(systemName: "video.slash")
                .font(.largeTitle).foregroundStyle(.secondary)
            Text(store.isPaired ? "中枢地址有误" : "还没配对中枢")
                .font(.headline)
            Text(store.isPaired
                 ? "去「设置 → 中枢连接」检查局域网地址，或登录 Tailscale 走外网。"
                 : "先去「设置 → 配对管理」填配对码，连上家里的中枢再打电话。")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "phone.down.fill")
                .font(.largeTitle).foregroundStyle(.orange)
            Text("通话页没打开")
                .font(.headline)
            Text(message)
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                errorMessage = nil
                isLoading = true
                reloadToken += 1
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}

// MARK: - WKWebView 包装

private struct CallWebView: UIViewRepresentable {
    let url: URL
    let session: String
    let reloadToken: Int
    let onLoadingChange: (Bool) -> Void
    let onError: (String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLoadingChange: onLoadingChange, onError: onError)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // 通话画面内嵌播放，不要点一下才播、不要跳全屏播放器
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // 默认持久化 data store：桌面端若在 /call 下 session cookie，
        // 页面后续 fetch /api/call/token 能带上
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        context.coordinator.webView = webView
        context.coordinator.load(url: url, session: session, reloadToken: reloadToken)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // 只在地址变了或点了重新加载时才重新打开，避免 SwiftUI
        // 状态刷新（加载中/报错）把正在进行的通话页面刷掉
        context.coordinator.load(url: url, session: session, reloadToken: reloadToken)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        // 退出通话页就停掉页面，释放摄像头/麦克风，别在后台占着
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        weak var webView: WKWebView?
        private let onLoadingChange: (Bool) -> Void
        private let onError: (String?) -> Void
        private var loadedURL: URL? = nil
        private var loadedReloadToken: Int? = nil

        init(onLoadingChange: @escaping (Bool) -> Void,
             onError: @escaping (String?) -> Void) {
            self.onLoadingChange = onLoadingChange
            self.onError = onError
        }

        func load(url: URL, session: String, reloadToken: Int) {
            guard url != loadedURL || reloadToken != loadedReloadToken else { return }
            loadedURL = url
            loadedReloadToken = reloadToken
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            if !session.isEmpty {
                request.setValue(session, forHTTPHeaderField: "X-Session")
            }
            // makeUIView/updateUIView 期间同步改 @State 会被 SwiftUI
            // 警告，推到下一轮 runloop 再回写
            let notifyError = onError
            let notifyLoading = onLoadingChange
            DispatchQueue.main.async {
                notifyError(nil)
                notifyLoading(true)
            }
            webView?.load(request)
        }

        // MARK: WKNavigationDelegate

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if let http = navigationResponse.response as? HTTPURLResponse,
               http.statusCode >= 400 {
                decisionHandler(.cancel)
                onLoadingChange(false)
                switch http.statusCode {
                case 401, 403:
                    onError("中枢拒绝了访问（HTTP \(http.statusCode)）：配对可能失效，去「设置 → 配对管理」重新配对再试。")
                case 404:
                    onError("中枢还没有通话页（HTTP 404）：电脑上的中枢版本太旧，或通话功能还没开启。升级/重启电脑端中枢再试。")
                default:
                    onError("中枢返回了错误（HTTP \(http.statusCode)）。确认电脑上的中枢已启动、通话功能已开启，再点重新加载。")
                }
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoadingChange(false)
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!, withError error: Error) {
            reportFailure(error)
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            reportFailure(error)
        }

        private func reportFailure(_ error: Error) {
            // 主动取消（重新加载/退出页面）不是真失败；上面 HTTP
            // 错误时 cancel 导航，WebKit 回的是 WebKitErrorDomain
            // 102（frame load interrupted），也不能把已显示的
            // 具体错误（401/404…）覆盖成笼统的「连不上」
            if (error as? URLError)?.code == .cancelled { return }
            let nsError = error as NSError
            if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
            onLoadingChange(false)
            onError("连不上中枢的通话页：\(error.localizedDescription)。确认手机和中枢连同一 Wi-Fi（出门需登录 Tailscale）、电脑上的中枢已启动，再点重新加载。")
        }

        // MARK: WKUIDelegate

        /// 通话页 getUserMedia 要摄像头/麦克风时直接授予（iOS 15+）。
        /// 系统层面的授权仍由 iOS 弹（LiveContainer 里看宿主 App 的
        /// 权限）；用户在系统设置里关了的话这里授予也没用，页面会
        /// 自己报拿不到设备。
        func webView(_ webView: WKWebView,
                     requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo,
                     type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.grant)
        }

        /// 页面里 target=_blank 的链接就在当前页打开，别丢了没反应
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        /// 通话页用 alert 报错误时能看见，而不是被 WKWebView 静默吞掉
        func webView(_ webView: WKWebView,
                     runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) {
            guard let presenter = webView.window?.rootViewController,
                  presenter.presentedViewController == nil else {
                completionHandler()
                return
            }
            let alert = UIAlertController(title: "语音视频通话",
                                          message: message,
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "知道了", style: .default) { _ in
                completionHandler()
            })
            presenter.present(alert, animated: true)
        }
    }
}
