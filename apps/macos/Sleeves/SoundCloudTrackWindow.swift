//
//  SoundCloudTrackWindow.swift
//  Sleeves
//
//  In-app SoundCloud track viewer window with strict media playback blocking.
//  Shares `WKWebsiteDataStore.default()` with `SoundCloudAuthManager` and
//  `SoundCloudPlayer` so the user can like or add tracks to playlists while
//  preventing automatic or duplicate audio playback.
//

import AppKit
import Foundation
import WebKit
import os

@MainActor
final class SoundCloudTrackWindow: NSObject {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "SoundCloudTrackWindow")

    static let shared = SoundCloudTrackWindow()

    private static let defaultSize = NSSize(width: 1024, height: 740)
    private static let minWindowSize = NSSize(width: 680, height: 480)
    private static let toolbarIdentifier = NSToolbar.Identifier("SoundCloudTrackWindowToolbar")
    private static let openInBrowserItemIdentifier = NSToolbarItem.Identifier("SoundCloudTrackWindowOpenInBrowser")

    /// `WKUserScript` injected at `.atDocumentStart` across all frames to suppress
    /// autoplay and prevent double playback while Sleeves plays audio in the background.
    private static let playbackBlockScriptSource = """
    (function() {
        if (window.__sleevesBlockMediaPlaybackInstalled) return;
        window.__sleevesBlockMediaPlaybackInstalled = true;

        try {
            Object.defineProperty(HTMLMediaElement.prototype, 'autoplay', {
                configurable: true,
                get: function() { return false; },
                set: function() {
                    try { this.removeAttribute('autoplay'); } catch (_) {}
                }
            });
        } catch (_) {}

        try {
            var nativePause = HTMLMediaElement.prototype.pause;
            HTMLMediaElement.prototype.play = function() {
                try {
                    this.muted = true;
                    if (typeof nativePause === 'function') {
                        nativePause.call(this);
                    } else if (typeof this.pause === 'function') {
                        this.pause();
                    }
                } catch (_) {}
                return Promise.reject(
                    new DOMException('Playback is disabled in Sleeves preview.', 'NotAllowedError')
                );
            };
        } catch (_) {}

        var stopMediaOnPlay = function(event) {
            var target = event && event.target;
            if (target && typeof target.pause === 'function') {
                try {
                    target.muted = true;
                    target.pause();
                } catch (_) {}
            }
        };

        try {
            window.addEventListener('play', stopMediaOnPlay, true);
        } catch (_) {}
        try {
            if (typeof document !== 'undefined' && document) {
                document.addEventListener('play', stopMediaOnPlay, true);
            }
        } catch (_) {}
    })();
    """

    private var window: NSWindow?
    private var webView: WKWebView?
    private var popupWindows: [NSWindow] = []
    private var currentRequestedURL: URL?

    private override init() {
        super.init()
    }

    // MARK: - Public API

    /// Opens the given SoundCloud track URL in the dedicated in-app viewer window.
    /// Reuses the existing window if already open.
    func open(url: URL, title: String?) {
        let resolvedTitle = SoundCloudTrackWindowPolicy.windowTitle(for: title)
        currentRequestedURL = url

        if let existingWindow = window, let existingWebView = webView {
            Self.logger.notice(
                "open(): reusing existing window title='\(resolvedTitle, privacy: .public)' url=\(url.absoluteString, privacy: .public)"
            )
            existingWindow.title = resolvedTitle
            if existingWindow.isMiniaturized {
                existingWindow.deminiaturize(nil)
            }
            existingWebView.stopLoading()
            existingWebView.load(URLRequest(url: url))
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        Self.logger.notice(
            "open(): creating new window title='\(resolvedTitle, privacy: .public)' url=\(url.absoluteString, privacy: .public)"
        )

        let config = makeWebViewConfiguration()
        let wv = WKWebView(frame: NSRect(origin: .zero, size: Self.defaultSize), configuration: config)
        wv.customUserAgent = SoundCloudAuthManager.safariUserAgent
        wv.navigationDelegate = self
        wv.uiDelegate = self

        let newWindow = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        newWindow.minSize = Self.minWindowSize
        newWindow.title = resolvedTitle
        newWindow.isReleasedWhenClosed = false
        newWindow.toolbarStyle = .unified

        let toolbar = NSToolbar(identifier: Self.toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        newWindow.toolbar = toolbar

        newWindow.delegate = self
        newWindow.contentView = wv
        newWindow.center()
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        window = newWindow
        webView = wv

        wv.load(URLRequest(url: url))
    }

    // MARK: - Configuration & Cleanup

    private func makeWebViewConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        attachPlaybackBlockScript(to: config.userContentController)
        return config
    }

    private func attachPlaybackBlockScript(to userContentController: WKUserContentController) {
        let script = WKUserScript(
            source: Self.playbackBlockScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        userContentController.addUserScript(script)
    }

    private func teardownWebView(_ wv: WKWebView, removeUserScripts: Bool) {
        wv.stopLoading()
        wv.navigationDelegate = nil
        wv.uiDelegate = nil
        if removeUserScripts {
            wv.configuration.userContentController.removeAllUserScripts()
        }
    }

    private func cleanupMainResources() {
        let mainController = webView?.configuration.userContentController
        let popups = popupWindows
        popupWindows.removeAll()
        for popup in popups {
            if let popupWV = popup.contentView as? WKWebView {
                let hasDedicatedController = popupWV.configuration.userContentController !== mainController
                teardownWebView(popupWV, removeUserScripts: hasDedicatedController)
            }
            popup.delegate = nil
            popup.contentView = nil
            popup.close()
        }

        if let wv = webView {
            teardownWebView(wv, removeUserScripts: true)
        }
        webView = nil

        if let mainWindow = window {
            mainWindow.toolbar?.delegate = nil
            mainWindow.toolbar = nil
            mainWindow.delegate = nil
            mainWindow.contentView = nil
        }
        window = nil
        currentRequestedURL = nil
    }

    // MARK: - Toolbar Action

    @objc private func openCurrentPageInBrowser(_ sender: Any?) {
        guard let url = SoundCloudTrackWindowPolicy.externalBrowserURL(
            webViewURL: webView?.url,
            fallbackURL: currentRequestedURL
        ) else {
            Self.logger.error("openCurrentPageInBrowser failed: no valid HTTP(S) URL available")
            return
        }
        Self.logger.notice("openCurrentPageInBrowser clicked url=\(url.absoluteString, privacy: .public)")
        if NSWorkspace.shared.open(url) {
            Self.logger.notice("openCurrentPageInBrowser opened url=\(url.absoluteString, privacy: .public)")
        } else {
            Self.logger.error("openCurrentPageInBrowser failed to open url=\(url.absoluteString, privacy: .public)")
        }
    }
}

// MARK: - NSToolbarDelegate

extension SoundCloudTrackWindow: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.openInBrowserItemIdentifier]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.openInBrowserItemIdentifier]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard itemIdentifier == Self.openInBrowserItemIdentifier else { return nil }
        let label = String(localized: "Open in Browser")
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = label
        item.paletteLabel = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: "safari", accessibilityDescription: label)
        item.isBordered = true
        item.target = self
        item.action = #selector(openCurrentPageInBrowser(_:))
        return item
    }
}

// MARK: - NSWindowDelegate

extension SoundCloudTrackWindow: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let closedWindow = notification.object as? NSWindow else { return }
        if closedWindow === window {
            Self.logger.notice("windowWillClose: main track window closed; cleaning up resources")
            cleanupMainResources()
            return
        }
        if let idx = popupWindows.firstIndex(where: { $0 === closedWindow }) {
            Self.logger.notice("windowWillClose: popup window closed; cleaning up resources")
            let popup = popupWindows.remove(at: idx)
            if let popupWV = popup.contentView as? WKWebView {
                let sharesMainController = popupWV.configuration.userContentController === webView?.configuration.userContentController
                teardownWebView(popupWV, removeUserScripts: !sharesMainController)
            }
            popup.delegate = nil
            popup.contentView = nil
        }
    }
}

// MARK: - WKNavigationDelegate

extension SoundCloudTrackWindow: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let urlString = webView.url?.absoluteString ?? "(nil)"
        Self.logger.notice("didFinish navigation url=\(urlString, privacy: .public)")

        webView.setAllMediaPlaybackSuspended(true) {
            Self.logger.notice("setAllMediaPlaybackSuspended(true) applied url=\(urlString, privacy: .public)")
        }

        // 未ログインのユーザーが閲覧ウィンドウ内でログインを完了したケースに備え、
        // 認証状態のみ更新する(進行中の再生を止めないため resetForAuthChange() は呼ばない)。
        Task { [weak self] in
            guard let self, self.window != nil else { return }
            let signedIn = await SoundCloudAuthManager.shared.refreshAuthStatus()
            Self.logger.debug("didFinish auth status refreshed isSignedIn=\(signedIn, privacy: .public)")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        Self.logger.error("didFail navigation: \(error.localizedDescription, privacy: .public)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        Self.logger.error("didFailProvisionalNavigation: \(error.localizedDescription, privacy: .public)")
    }
}

// MARK: - WKUIDelegate

extension SoundCloudTrackWindow: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let requestURL = navigationAction.request.url
        let urlString = requestURL?.absoluteString ?? "(nil)"
        let hasExplicitSize = windowFeatures.width != nil || windowFeatures.height != nil
        let isPopup = SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: requestURL,
            hasExplicitWindowSize: hasExplicitSize
        )

        if !isPopup, navigationAction.targetFrame == nil, requestURL != nil {
            Self.logger.notice("createWebViewWith: loading target=_blank in existing webView url=\(urlString, privacy: .public)")
            webView.load(navigationAction.request)
            return nil
        }

        Self.logger.notice("createWebViewWith: opening popup window url=\(urlString, privacy: .public)")
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        if configuration.userContentController !== webView.configuration.userContentController
            || configuration.userContentController.userScripts.isEmpty {
            attachPlaybackBlockScript(to: configuration.userContentController)
        }

        let width = windowFeatures.width.map { max(420, CGFloat($0.doubleValue)) } ?? 500
        let height = windowFeatures.height.map { max(520, CGFloat($0.doubleValue)) } ?? 660

        let popupWV = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: configuration)
        popupWV.customUserAgent = SoundCloudAuthManager.safariUserAgent
        popupWV.navigationDelegate = self
        popupWV.uiDelegate = self

        let popupWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        popupWindow.title = String(localized: "SoundCloud")
        popupWindow.isReleasedWhenClosed = false
        popupWindow.delegate = self
        popupWindow.contentView = popupWV
        popupWindow.center()
        popupWindow.makeKeyAndOrderFront(nil)

        popupWindows.append(popupWindow)
        return popupWV
    }

    func webViewDidClose(_ webView: WKWebView) {
        Self.logger.notice("webViewDidClose called")
        if let popup = popupWindows.first(where: { $0.contentView === webView }) {
            popup.close()
        } else if webView === self.webView {
            window?.close()
        }
    }
}
