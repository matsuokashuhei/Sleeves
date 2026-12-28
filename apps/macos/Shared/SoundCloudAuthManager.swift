import AppKit
import Foundation
import WebKit
import os

/// SoundCloud のログイン状態管理およびログイン用 WKWebView ウィンドウを提供するマネージャー。
/// `WKWebsiteDataStore.default()` を `SoundCloudPlayer` / `SoundCloudWebMetadataFetcher` と共有し、
/// Cookie (`oauth_token`) を通じてログイン状態を判定・連携する。
@MainActor
final class SoundCloudAuthManager: NSObject, ObservableObject {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "SoundCloudAuth")

    static let shared = SoundCloudAuthManager()

    static let safariUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private static let signInURL = URL(string: "https://soundcloud.com/signin")!

    @Published private(set) var isSignedIn: Bool = false

    private var signInWindow: NSWindow?
    private var signInWebView: WKWebView?
    private var popupWindows: [NSWindow] = []
    private var authPollTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    // MARK: - Auth Status & Sign Out

    /// `WKWebsiteDataStore.default()` の Cookie を検査し、`soundcloud.com` の有効な `oauth_token` が
    /// 存在すれば `isSignedIn = true` とする。
    @discardableResult
    func refreshAuthStatus() async -> Bool {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        let now = Date()
        let hasValidToken = cookies.contains { cookie in
            let domainMatches = cookie.domain.lowercased().contains("soundcloud.com")
            let nameMatches = cookie.name == "oauth_token"
            let valuePresent = !cookie.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let notExpired = cookie.expiresDate.map { $0 > now } ?? true
            return domainMatches && nameMatches && valuePresent && notExpired
        }

        if isSignedIn != hasValidToken {
            Self.logger.notice("auth status changed: \(self.isSignedIn, privacy: .public) -> \(hasValidToken, privacy: .public)")
            isSignedIn = hasValidToken
        } else {
            Self.logger.debug("auth status checked: isSignedIn=\(hasValidToken, privacy: .public)")
        }
        return hasValidToken
    }

    /// SoundCloud 関連の Cookie と Web サイトデータを削除してサインアウトし、
    /// 再生中の SoundCloud プレイヤーをリセットする。
    func signOut() async {
        Self.logger.notice("signOut() start")
        let store = WKWebsiteDataStore.default()
        let cookieStore = store.httpCookieStore

        let cookies = await cookieStore.allCookies()
        let scCookies = cookies.filter { $0.domain.lowercased().contains("soundcloud.com") }
        for cookie in scCookies {
            await cookieStore.deleteCookie(cookie)
        }

        let allTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: allTypes)
        let scRecords = records.filter { $0.displayName.lowercased().contains("soundcloud") }
        if !scRecords.isEmpty {
            await store.removeData(ofTypes: allTypes, for: scRecords)
        }

        if isSignedIn {
            isSignedIn = false
        }
        SoundCloudPlayer.shared.resetForAuthChange()
        Self.logger.notice("signOut() completed: removed cookies=\(scCookies.count, privacy: .public) records=\(scRecords.count, privacy: .public)")
    }

    // MARK: - Sign In Window

    /// SoundCloud ログイン用の独立した NSWindow + WKWebView を開く。
    /// すでに開いている場合は前面化する。
    func openSignInWindow() {
        if let existing = signInWindow {
            Self.logger.notice("openSignInWindow(): focusing existing sign-in window")
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        Self.logger.notice("openSignInWindow(): creating new sign-in window")

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 720), configuration: config)
        wv.customUserAgent = Self.safariUserAgent
        wv.navigationDelegate = self
        wv.uiDelegate = self

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Sign in to SoundCloud")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = wv
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        signInWindow = window
        signInWebView = wv

        wv.load(URLRequest(url: Self.signInURL))
        startAuthPolling()
    }

    private func startAuthPolling() {
        authPollTask?.cancel()
        Self.logger.notice("startAuthPolling(): starting 1s cookie poll while sign-in window is open")
        authPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.signInWindow != nil else { return }
                let signedIn = await self.refreshAuthStatus()
                if signedIn {
                    self.completeSignIn()
                    return
                }
            }
        }
    }

    private func completeSignIn() {
        guard signInWindow != nil else {
            Self.logger.debug("completeSignIn() ignored (sign-in window already closed)")
            return
        }
        Self.logger.notice("completeSignIn(): SoundCloud sign-in detected; closing sign-in window and resetting player")
        let windowToClose = signInWindow
        cleanupSignInResources()
        windowToClose?.close()
        SoundCloudPlayer.shared.resetForAuthChange()
    }

    private func cleanupSignInResources() {
        if authPollTask != nil {
            Self.logger.notice("cleanupSignInResources(): cancelling auth poll task")
            authPollTask?.cancel()
            authPollTask = nil
        }

        let popups = popupWindows
        popupWindows.removeAll()
        for popup in popups {
            if let popupWV = popup.contentView as? WKWebView {
                popupWV.navigationDelegate = nil
                popupWV.uiDelegate = nil
                popupWV.stopLoading()
            }
            popup.delegate = nil
            popup.contentView = nil
            popup.close()
        }

        if let wv = signInWebView {
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            wv.stopLoading()
        }
        signInWebView = nil

        if let window = signInWindow {
            window.delegate = nil
            window.contentView = nil
        }
        signInWindow = nil
    }
}

// MARK: - NSWindowDelegate

extension SoundCloudAuthManager: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let closedWindow = notification.object as? NSWindow else { return }
        if closedWindow === signInWindow {
            Self.logger.notice("sign-in window closed by user; cleaning up resources")
            cleanupSignInResources()
            return
        }
        if let idx = popupWindows.firstIndex(where: { $0 === closedWindow }) {
            Self.logger.notice("OAuth popup window closed")
            let popup = popupWindows.remove(at: idx)
            if let popupWV = popup.contentView as? WKWebView {
                popupWV.navigationDelegate = nil
                popupWV.uiDelegate = nil
                popupWV.stopLoading()
            }
            popup.delegate = nil
            popup.contentView = nil
        }
    }
}

// MARK: - WKNavigationDelegate

extension SoundCloudAuthManager: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let urlString = webView.url?.absoluteString ?? "(nil)"
        Self.logger.notice("sign-in WKWebView didFinish url=\(urlString, privacy: .public)")
        Task { [weak self] in
            guard let self, self.signInWindow != nil else { return }
            let signedIn = await self.refreshAuthStatus()
            if signedIn {
                self.completeSignIn()
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        Self.logger.error("sign-in WKWebView didFail: \(error.localizedDescription, privacy: .public)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        Self.logger.error("sign-in WKWebView didFailProvisionalNavigation: \(error.localizedDescription, privacy: .public)")
    }
}

// MARK: - WKUIDelegate

extension SoundCloudAuthManager: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let urlString = navigationAction.request.url?.absoluteString ?? "(nil)"
        Self.logger.notice("sign-in WKWebView createWebViewWith (OAuth popup) url=\(urlString, privacy: .public)")

        let width = windowFeatures.width.map { max(420, CGFloat($0.doubleValue)) } ?? 500
        let height = windowFeatures.height.map { max(520, CGFloat($0.doubleValue)) } ?? 660

        let popupWV = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: configuration)
        popupWV.customUserAgent = Self.safariUserAgent
        popupWV.navigationDelegate = self
        popupWV.uiDelegate = self

        let popupWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        popupWindow.title = String(localized: "Sign in to SoundCloud")
        popupWindow.isReleasedWhenClosed = false
        popupWindow.delegate = self
        popupWindow.contentView = popupWV
        popupWindow.center()
        popupWindow.makeKeyAndOrderFront(nil)

        popupWindows.append(popupWindow)
        return popupWV
    }

    func webViewDidClose(_ webView: WKWebView) {
        Self.logger.notice("sign-in WKWebView webViewDidClose")
        if let popup = popupWindows.first(where: { $0.contentView === webView }) {
            popup.close()
        }
    }
}
