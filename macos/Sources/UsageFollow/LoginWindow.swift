import AppKit
import WebKit

/// Embedded claude.ai login. Once the `sessionKey` cookie appears, it is handed to the service and the window closes.
@MainActor
final class LoginWindowController: NSObject, WKNavigationDelegate {
    private var window: NSWindow?
    private let webView: WKWebView
    private let onKey: (String) -> Void
    private var timer: Timer?

    init(onKey: @escaping (String) -> Void) {
        self.onKey = onKey
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()   // fresh login each time, nothing left on disk
        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        super.init()
        webView.navigationDelegate = self
    }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 680),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = "Đăng nhập Claude"
            w.contentView = webView
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        webView.load(URLRequest(url: URL(string: "https://claude.ai/login")!))
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkCookie() }
        }
    }

    private func checkCookie() {
        guard window?.isVisible == true else { timer?.invalidate(); return }
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let c = cookies.first(where: { $0.name == "sessionKey" && $0.domain.hasSuffix("claude.ai") && !$0.value.isEmpty })
            else { return }
            Task { @MainActor in
                guard let self else { return }
                self.timer?.invalidate()
                self.onKey(c.value)
                self.window?.close()
                self.webView.load(URLRequest(url: URL(string: "about:blank")!))
            }
        }
    }
}
