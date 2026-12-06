import UIKit
import WebKit
import AVFoundation
import ObjectiveC

/// Folia 的 iOS 宿主。
///
/// 负责三件事：
/// 1. 起本地 HTTP 服务器（见 LocalHTTPServer），给 WKWebView 一个真正的 http 源；
/// 2. 配置 WKWebView：允许内联媒体播放、屏幕常亮、无滚动回弹；
/// 3. 把前端需要的原生能力以 JS 脚本注入 —— 本实现主要靠前端 `ios-folia-shim.js`
///    用 Web Audio API 自己算频谱，Swift 侧只补充 Web 拿不到的部分（保证屏幕常亮）。
final class ViewController: UIViewController {

    private var webView: WKWebView!
    private let server = LocalHTTPServer.shared
    private var retryCount = 0
    /// 文件选择回调：WKWebView 的 runOpenPanelWith 是异步回调，需保存到 picker 结束
    fileprivate var pendingOpenPanelCompletion: (([URL]?) -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0x09 / 255.0, green: 0x09 / 255.0, blue: 0x0b / 255.0, alpha: 1)

        configureAudioSession()
        server.start()
        buildWebView()
        loadApp()
    }

    // MARK: - 音频会话

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            // .playback 让 App 静音键按下时仍出声；.mixWithOthers 允许与别的 App 共存，
            // 这正是「播放器伴侣」该有的行为。
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            NSLog("[Folia] audio session error: \(error)")
        }
    }

    // MARK: - WebView

    private func buildWebView() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true

        // 允许从本地 http 源加载 blob worker / module worker
        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences = preferences

        // 背景色与 splash 一致，避免启动白闪
        config.backgroundColor = UIColor(red: 0x09 / 255.0, green: 0x09 / 255.0, blue: 0x0b / 255.0, alpha: 1)

        webView = WKWebView(frame: .zero, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.allowsBackForwardNavigationGestures = false

        // 桌面级 UA 会让部分 WebGL 分支走错路径，这里保持移动 Safari 身份
        webView.customUserAgent = nil

        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        // 屏幕常亮：跟随前端 setKeepScreenOn（前端 shim 已用 wakeLock，这里做兜底）
        NotificationCenter.default.addObserver(
            self, selector: #selector(onKeepScreenOn(_:)),
            name: Notification.Name("FoliaKeepScreenOn"), object: nil
        )
    }

    private func loadApp() {
        var request = URLRequest(url: server.baseURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        webView.load(request)
    }

    @objc private func onKeepScreenOn(_ note: Notification) {
        let on = (note.object as? Bool) ?? false
        UIApplication.shared.isIdleTimerDisabled = on
    }

    override var prefersStatusBarHidden: Bool { false }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 让 WebView 延伸进安全区，由 CSS 的 env(safe-area-inset-*) 自己处理
        webView.scrollView.contentInset = .zero
    }
}

// MARK: - 导航

extension ViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        retry()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        retry()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        retryCount = 0
        NSLog("[Folia] page loaded: \(webView.url?.absoluteString ?? "-")")
        // 注入原生常量，供前端识别运行环境
        webView.evaluateJavaScript("""
        (function(){
          window.__FOLIA_IOS_HOST__ = true;
          window.__FOLIA_HOST_VERSION__ = '1.0.0-ios';
        })();
        """)
    }

    private func retry() {
        // 本地服务器可能比 WebView 晚就绪，退避重试三次
        guard retryCount < 3 else { return }
        retryCount += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(retryCount) * 0.6) { [weak self] in
            self?.loadApp()
        }
    }
}

// MARK: - UI 交互

extension ViewController: WKUIDelegate {
    // 前端用 <input type="file"> 选音频；WKWebView 需要这个 delegate 才能弹出选择器
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let picker = UIDocumentPickerViewController(
            documentTypes: ["public.audio", "public.mp3", "public.mpeg-4-audio", "com.microsoft.waveform-audio"],
            in: .import
        )
        picker.allowsMultipleSelection = parameters.allowsMultipleSelection
        picker.delegate = self
        self.pendingOpenPanelCompletion = completionHandler
        present(picker, animated: true)
    }
}

extension ViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        pendingOpenPanelCompletion?(urls)
        pendingOpenPanelCompletion = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pendingOpenPanelCompletion?(nil)
        pendingOpenPanelCompletion = nil
    }
}
