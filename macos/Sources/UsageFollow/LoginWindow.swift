import AppKit
import WebKit

/// Embedded claude.ai login. Once the `sessionKey` cookie appears, it is handed to the service and the window closes.
@MainActor
final class LoginWindowController: NSObject, WKNavigationDelegate, WKUIDelegate {
    private var window: NSWindow?
    private let webView: WKWebView
    private let onKey: (String) -> Void
    private var timer: Timer?
    /// Popups opened by claude.ai (e.g. the Google sign-in window). They share the main view's data store.
    private var popups: [(view: WKWebView, window: NSWindow)] = []
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    init(onKey: @escaping (String) -> Void) {
        self.onKey = onKey
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()   // fresh login each time, nothing left on disk
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true   // "Continue with Google" uses window.open
        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.customUserAgent = Self.userAgent
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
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
        // Clear any leftover sessionKey from an earlier login so adding another account starts fresh.
        let store = webView.configuration.websiteDataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.webView.load(URLRequest(url: URL(string: "https://claude.ai/login")!))
                NSApp.activate(ignoringOtherApps: true)
                self.window?.makeKeyAndOrderFront(nil)
                self.timer?.invalidate()
                self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.checkCookie() }
                }
            }
        }
    }

    // MARK: - WKUIDelegate (popups)

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let popup = WKWebView(frame: .zero, configuration: configuration)
        popup.customUserAgent = Self.userAgent
        popup.navigationDelegate = self
        popup.uiDelegate = self

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "Đăng nhập"
        w.contentView = popup
        w.isReleasedWhenClosed = false
        if let main = window {
            let f = main.frame
            w.setFrameOrigin(NSPoint(x: f.midX - 240, y: f.midY - 320))
        } else {
            w.center()
        }
        popups.append((popup, w))
        w.makeKeyAndOrderFront(nil)
        return popup
    }

    /// The popup closes itself (`window.close()`) once sign-in completes.
    func webViewDidClose(_ webView: WKWebView) {
        if let idx = popups.firstIndex(where: { $0.view === webView }) {
            popups[idx].window.close()
            popups.remove(at: idx)
        }
    }

    private func closePopups() {
        for p in popups { p.window.close() }
        popups.removeAll()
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
                self.closePopups()
                self.window?.close()
                self.webView.load(URLRequest(url: URL(string: "about:blank")!))
            }
        }
    }
}
