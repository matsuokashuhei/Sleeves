import AppKit
import Foundation
import WebKit
import os

/// SoundCloud のトラック・セット・Discover プレイリストをアプリ内で再生するハイブリッドプレイヤー。
///
/// - 未ログインの通常公開 URL: 公式 HTML5 Widget API (`https://w.soundcloud.com/player/api.js`) を使用する `.widget` モード
/// - ログイン済み または Discover セット: 共有 `WKWebsiteDataStore.default()` を使って
///   デスクトップ版 SoundCloud Web SPA をオフスクリーン `WKWebView` (1024×768) で駆動する `.web` モード
///
/// macOS の WebKit がウィンドウ未アタッチの WKWebView でメディア再生や JS タイマーを
/// スロットリングするのを防ぐため、画面外・透明・クリック透過の非表示 NSWindow に
/// WKWebView を載せて保持する。
@MainActor
final class SoundCloudPlayer: NSObject, ObservableObject {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "SoundCloudPlayer")
    private static let messageHandlerName = "sleevesSC"

    private enum PlaybackBackend: String {
        case widget
        case web
    }

    static let shared = SoundCloudPlayer()

    @Published private(set) var isPlaying = false
    @Published private(set) var isPaused = false
    @Published private(set) var currentTrackTitle: String?
    @Published private(set) var currentTrackArtist: String?
    @Published private(set) var currentTrackArtworkURL: URL?
    @Published private(set) var currentTrackURL: URL?

    private var hostWindow: NSWindow?
    private var webView: WKWebView?
    private var activeBackend: PlaybackBackend?
    private var isWidgetReady = false
    private var isWebReady = false
    private var pendingLoadURL: String?
    /// `play(_:)` で開始し `stop()` / エラー初期化失敗で非アクティブ化するセッションフラグ。
    /// `stop()` 後の遅延 `PAUSE` / `FINISH` / `PLAY` イベントによる状態復活を防ぐ。
    private var hasActiveSession = false

    private var isPlaybackReady: Bool {
        switch activeBackend {
        case .widget: return isWidgetReady
        case .web: return webView != nil && isWebReady
        case nil: return false
        }
    }

    private override init() {
        super.init()
    }

    // MARK: - Public Controls

    func play(_ entry: MediaEntry) async throws {
        Self.logger.notice("play() start id=\(entry.id, privacy: .public) kind=\(entry.kind.rawValue, privacy: .public) url=\(entry.url, privacy: .public)")

        // 二重再生防止: 他プロバイダの再生を先に停止する
        PlaylistPlayer.stop()
        await PlaybackEngine.stopMusicApp()
        await PlaybackEngine.stopSpotifyApp()

        let resolvedURL = entry.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURL = !resolvedURL.isEmpty
            ? resolvedURL
            : SoundCloudPageParser.canonicalURL(fromID: entry.id)

        guard let targetURL, !targetURL.isEmpty else {
            Self.logger.error("play() failed: could not resolve SoundCloud URL for id=\(entry.id, privacy: .public)")
            throw PlaybackEngine.PlaybackError.failed("Invalid SoundCloud URL.")
        }

        let isSignedIn = await SoundCloudAuthManager.shared.refreshAuthStatus()
        let isDiscover = SoundCloudPageParser.isDiscoverSetURL(targetURL)
        let isAPIURL = URL(string: targetURL)?.host?.lowercased() == "api.soundcloud.com"
        if isDiscover && !isSignedIn {
            Self.logger.error("play() blocked: Discover set requires SoundCloud sign-in url=\(targetURL, privacy: .public)")
            throw PlaybackEngine.PlaybackError.failed(
                String(localized: "Sign in to SoundCloud in Settings to play this playlist.")
            )
        }

        let desiredBackend: PlaybackBackend = (!isAPIURL && (isSignedIn || isDiscover)) ? .web : .widget
        Self.logger.notice(
            "play() selected backend=\(desiredBackend.rawValue, privacy: .public) isSignedIn=\(isSignedIn, privacy: .public) isDiscover=\(isDiscover, privacy: .public) isAPIURL=\(isAPIURL, privacy: .public)"
        )

        // 前トラックの isPlaying / isPaused をリセットし、新トラックの PLAY イベント受信まで
        // 再生開始済みと誤認されないようにする
        if isPlaying { isPlaying = false }
        if isPaused { isPaused = false }
        hasActiveSession = true

        // プレイヤーからの実トラック情報が返るまでの初期メタデータを設定しておく
        currentTrackTitle = entry.title
        currentTrackArtist = entry.artist.isEmpty ? nil : entry.artist
        currentTrackArtworkURL = URL(string: entry.artworkURL)
        currentTrackURL = URL(string: targetURL)

        if activeBackend != desiredBackend {
            Self.logger.notice(
                "play() switching backend \(self.activeBackend?.rawValue ?? "none", privacy: .public) -> \(desiredBackend.rawValue, privacy: .public)"
            )
            teardownWebView()
            activeBackend = desiredBackend
        }

        switch desiredBackend {
        case .widget:
            if webView == nil {
                pendingLoadURL = targetURL
                setupWidgetWebView(initialURL: targetURL)
            } else if isWidgetReady {
                pendingLoadURL = nil
                loadAndPlayInWidget(url: targetURL)
            } else {
                Self.logger.notice("play() widget not ready yet; queuing url=\(targetURL, privacy: .public)")
                pendingLoadURL = targetURL
            }

        case .web:
            guard let url = URL(string: targetURL) else {
                Self.logger.error("play() invalid web URL=\(targetURL, privacy: .public)")
                hasActiveSession = false
                resetPlaybackMetadata()
                throw PlaybackEngine.PlaybackError.failed("Invalid SoundCloud URL.")
            }
            if webView == nil {
                setupAuthenticatedWebView(initialURL: url)
            } else {
                loadInAuthenticatedWebView(url: url)
            }
        }
    }

    func pause() {
        Self.logger.notice("pause() requested backend=\(self.activeBackend?.rawValue ?? "none", privacy: .public)")
        guard isPlaybackReady else {
            Self.logger.notice("pause() ignored (player not ready)")
            return
        }
        evaluateJS("window.sleevesPause && window.sleevesPause();", label: "pause")
        if isPlaying { isPlaying = false }
        if !isPaused { isPaused = true }
    }

    func resume() {
        Self.logger.notice("resume() requested backend=\(self.activeBackend?.rawValue ?? "none", privacy: .public)")
        guard isPlaybackReady else {
            Self.logger.notice("resume() ignored (player not ready)")
            return
        }
        evaluateJS("window.sleevesResume && window.sleevesResume();", label: "resume")
    }

    func stop() {
        Self.logger.notice("stop() requested backend=\(self.activeBackend?.rawValue ?? "none", privacy: .public)")
        hasActiveSession = false
        pendingLoadURL = nil
        resetPlaybackMetadata()
        if isPlaybackReady {
            evaluateJS("window.sleevesStop && window.sleevesStop();", label: "stop")
        }
    }

    func skipToNext() {
        Self.logger.notice("skipToNext() requested backend=\(self.activeBackend?.rawValue ?? "none", privacy: .public)")
        guard isPlaybackReady else {
            Self.logger.notice("skipToNext() ignored (player not ready)")
            return
        }
        evaluateJS("window.sleevesNext && window.sleevesNext();", label: "skipToNext")
    }

    func skipToPrevious() {
        Self.logger.notice("skipToPrevious() requested backend=\(self.activeBackend?.rawValue ?? "none", privacy: .public)")
        guard isPlaybackReady else {
            Self.logger.notice("skipToPrevious() ignored (player not ready)")
            return
        }
        evaluateJS("window.sleevesPrev && window.sleevesPrev();", label: "skipToPrevious")
    }

    /// ログイン / ログアウト時に進行中の再生を停止し、既存 WKWebView を破棄して
    /// 次回再生時に新しい認証セッションで再初期化されるようにする。
    func resetForAuthChange() {
        Self.logger.notice("resetForAuthChange() resetting SoundCloud player")
        hasActiveSession = false
        pendingLoadURL = nil
        resetPlaybackMetadata()
        teardownWebView()
        activeBackend = nil
    }

    // MARK: - WKWebView Setup & Teardown

    private func setupWidgetWebView(initialURL: String) {
        Self.logger.notice("setupWidgetWebView() start initialURL=\(initialURL, privacy: .public)")

        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let controller = WKUserContentController()
        controller.add(WeakScriptMessageHandler(delegate: self), name: Self.messageHandlerName)
        config.userContentController = controller

        let frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        let wv = WKWebView(frame: frame, configuration: config)
        wv.navigationDelegate = self

        let window = makeOffscreenHostWindow(width: 320, height: 180, contentView: wv)

        self.hostWindow = window
        self.webView = wv
        self.activeBackend = .widget
        self.isWidgetReady = false
        self.isWebReady = false

        let html = Self.makeWidgetHTML(initialURL: initialURL)
        wv.loadHTMLString(html, baseURL: URL(string: "https://soundcloud.com"))
        Self.logger.notice("setupWidgetWebView() loadHTMLString issued")
    }

    private func setupAuthenticatedWebView(initialURL: URL) {
        Self.logger.notice("setupAuthenticatedWebView() start initialURL=\(initialURL.absoluteString, privacy: .public)")

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let controller = WKUserContentController()
        controller.add(WeakScriptMessageHandler(delegate: self), name: Self.messageHandlerName)
        let bridgeScript = WKUserScript(
            source: Self.makeWebBridgeScript(),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        controller.addUserScript(bridgeScript)
        config.userContentController = controller

        // デスクトップ版 SPA レイアウト（.playControls 下部バー）が確実に描画されるよう 1024×768
        let frame = NSRect(x: 0, y: 0, width: 1024, height: 768)
        let wv = WKWebView(frame: frame, configuration: config)
        wv.customUserAgent = SoundCloudAuthManager.safariUserAgent
        wv.navigationDelegate = self

        let window = makeOffscreenHostWindow(width: 1024, height: 768, contentView: wv)

        self.hostWindow = window
        self.webView = wv
        self.activeBackend = .web
        self.isWidgetReady = false
        self.isWebReady = false

        wv.load(URLRequest(url: initialURL))
        Self.logger.notice("setupAuthenticatedWebView() load issued")
    }

    private func loadInAuthenticatedWebView(url: URL) {
        guard let webView else {
            setupAuthenticatedWebView(initialURL: url)
            return
        }
        Self.logger.notice("loadInAuthenticatedWebView() url=\(url.absoluteString, privacy: .public)")
        if isWebReady {
            evaluateJS("window.sleevesStop && window.sleevesStop();", label: "webStopBeforeSwitch")
        }
        isWebReady = false
        webView.load(URLRequest(url: url))
    }

    private func makeOffscreenHostWindow(width: CGFloat, height: CGFloat, contentView: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .stationary]
        window.contentView = contentView
        window.orderBack(nil)
        return window
    }

    private func teardownWebView() {
        Self.logger.notice("teardownWebView() backend=\(self.activeBackend?.rawValue ?? "none", privacy: .public)")
        if let wv = webView {
            wv.navigationDelegate = nil
            wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
            wv.configuration.userContentController.removeAllUserScripts()
            wv.stopLoading()
        }
        hostWindow?.contentView = nil
        hostWindow?.orderOut(nil)
        hostWindow = nil
        webView = nil
        isWidgetReady = false
        isWebReady = false
    }

    private func resetPlaybackMetadata() {
        if isPlaying { isPlaying = false }
        if isPaused { isPaused = false }
        if currentTrackTitle != nil { currentTrackTitle = nil }
        if currentTrackArtist != nil { currentTrackArtist = nil }
        if currentTrackArtworkURL != nil { currentTrackArtworkURL = nil }
        if currentTrackURL != nil { currentTrackURL = nil }
    }

    private func loadAndPlayInWidget(url: String) {
        guard let encoded = Self.jsonStringLiteral(url) else {
            Self.logger.error("loadAndPlayInWidget() failed to JSON-encode url=\(url, privacy: .public)")
            return
        }
        Self.logger.notice("loadAndPlayInWidget() url=\(url, privacy: .public)")
        evaluateJS("window.sleevesLoadAndPlay && window.sleevesLoadAndPlay(\(encoded));", label: "loadAndPlay")
    }

    private func evaluateJS(_ script: String, label: String) {
        guard let webView else {
            Self.logger.error("evaluateJS[\(label, privacy: .public)] skipped: webView is nil")
            return
        }
        webView.evaluateJavaScript(script) { _, error in
            if let error {
                Self.logger.error("evaluateJS[\(label, privacy: .public)] failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - HTML / JS Bridge Builders

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONEncoder().encode(value),
              let literal = String(data: data, encoding: .utf8) else {
            return nil
        }
        return literal
    }

    private static func makeWebBridgeScript() -> String {
        return """
        (function() {
          if (window.__sleevesWebBridgeInstalled) return;
          window.__sleevesWebBridgeInstalled = true;

          function post(payload) {
            try {
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(messageHandlerName)) {
                window.webkit.messageHandlers.\(messageHandlerName).postMessage(payload);
              }
            } catch (e) {}
          }

          var autoPlayToken = 0;
          var autoPlayTimer = null;

          function clearAutoPlayTimer() {
            if (autoPlayTimer !== null) {
              clearInterval(autoPlayTimer);
              autoPlayTimer = null;
            }
          }

          function isVisibleElement(el) {
            if (!el) return false;
            var r = el.getBoundingClientRect();
            return r.width > 0 && r.height > 0;
          }

          function isBarPlaying() {
            var playControl = document.querySelector('.playControl');
            return !!(playControl && playControl.classList.contains('playing'));
          }

          function findHeroPlayButtonInDoc(doc) {
            if (!doc) return null;
            // 1. Classic SoundCloud SPA / Discover hero play button (<a role="button"> または <button>)
            //    下部トランスポートバー (.playControls / .playControl) は絶対に拾わない。
            var selectors = [
              '.systemPlaylistHero__titleButton .sc-button-play',
              '.systemPlaylistHero .sc-button-play',
              '.fullHero__titleButton .sc-button-play',
              '.fullHero .sc-button-play',
              '.listenEngagement .sc-button-play',
              '.soundTitle__playButton .sc-button-play'
            ];
            for (var i = 0; i < selectors.length; i++) {
              var list = doc.querySelectorAll(selectors[i]);
              for (var j = 0; j < list.length; j++) {
                var el = list[j];
                if (el.closest && el.closest('.playControls')) continue;
                if (isVisibleElement(el)) return el;
              }
            }
            // 2. フォールバック: 下部バー・トラック行以外の可視 .sc-button-play
            var all = doc.querySelectorAll('.sc-button-play');
            for (var k = 0; k < all.length; k++) {
              var cand = all[k];
              if (cand.closest && (cand.closest('.playControls') || cand.closest('.trackItem__play'))) continue;
              if (isVisibleElement(cand)) return cand;
            }
            // 3. Webi V2 (React) ページ向けの Play ボタン (aria-label / title / data-testid)
            var v2Selectors = [
              'button[aria-label="Play"]',
              'button[title="Play"]',
              'a[aria-label="Play"]',
              'a[title="Play"]',
              '[role="button"][aria-label="Play"]',
              'button[aria-label="Pause"]',
              'button[title="Pause"]'
            ];
            for (var m = 0; m < v2Selectors.length; m++) {
              var v2List = doc.querySelectorAll(v2Selectors[m]);
              for (var n = 0; n < v2List.length; n++) {
                var v2El = v2List[n];
                if (v2El.closest && (v2El.closest('.playControls') || v2El.closest('.trackItem__play'))) continue;
                if (isVisibleElement(v2El)) return v2El;
              }
            }
            return null;
          }

          function findHeroPlayButton() {
            var btn = findHeroPlayButtonInDoc(document);
            if (btn) return btn;

            // SoundCloud のトラック／通常セットページは同一オリジン iframe (webiIframe) 内に描画される場合がある
            var iframes = document.querySelectorAll('iframe.webiIframe, iframe');
            for (var i = 0; i < iframes.length; i++) {
              try {
                var innerDoc = iframes[i].contentDocument;
                if (!innerDoc) continue;
                var innerBtn = findHeroPlayButtonInDoc(innerDoc);
                if (innerBtn) return innerBtn;
              } catch (e) {}
            }
            return null;
          }

          window.sleevesWebAutoPlay = function() {
            autoPlayToken += 1;
            var token = autoPlayToken;
            clearAutoPlayTimer();

            var done = false;
            var attempts = 0;
            var maxAttempts = 50; // 50 * 300ms = 15s
            var clickCount = 0;
            var maxClicks = 5;
            var lastClickAt = 0;

            function tryPlay() {
              if (token !== autoPlayToken) {
                done = true;
                clearAutoPlayTimer();
                return;
              }
              attempts += 1;

              var btn = findHeroPlayButton();
              if (btn) {
                var barPlaying = isBarPlaying();
                var ariaLabel = (btn.getAttribute('aria-label') || '').toLowerCase();
                var btnTitle = (btn.getAttribute('title') || '').toLowerCase();
                var heroIsPause = btn.classList.contains('sc-button-pause')
                  || ariaLabel === 'pause'
                  || btnTitle === 'pause';

                // 対象ヒーロー自身が再生中、またはクリック後に下部バーが再生中になったら完了
                if (heroIsPause || (clickCount > 0 && barPlaying)) {
                  done = true;
                  clearAutoPlayTimer();
                  post({ type: 'debug', message: 'web autoplay confirmed playing (attempts=' + attempts + ', clicks=' + clickCount + ')' });
                  if (barPlaying || heroIsPause) {
                    post({ type: 'play' });
                  }
                  return;
                }

                // 初回クリック、またはハイドレーション遅延等で再生開始しなかった場合のみ一定間隔(1.8s)で再試行
                var now = Date.now();
                if (clickCount < maxClicks && (clickCount === 0 || (now - lastClickAt) >= 1800)) {
                  try {
                    btn.click();
                    clickCount += 1;
                    lastClickAt = now;
                    post({
                      type: 'debug',
                      message: 'web autoplay clicked tag=' + btn.tagName + ' cls=' + String(btn.className || '').slice(0, 80) + ' click=' + clickCount + ' attempt=' + attempts
                    });
                  } catch (e) {
                    done = true;
                    post({ type: 'error', message: 'web autoplay click failed: ' + String(e) });
                    clearAutoPlayTimer();
                    return;
                  }
                }
              }

              if (attempts >= maxAttempts) {
                done = true;
                clearAutoPlayTimer();
                post({
                  type: 'error',
                  message: clickCount > 0
                    ? 'web autoplay did not start playing after ' + clickCount + ' clicks'
                    : 'web autoplay hero button not found within 15s'
                });
              }
            }

            tryPlay();
            if (!done && token === autoPlayToken && autoPlayTimer === null && attempts < maxAttempts) {
              autoPlayTimer = setInterval(tryPlay, 300);
            }
          };

          window.sleevesPause = function() {
            try {
              var ctrl = document.querySelector('.playControl');
              if (ctrl && ctrl.classList.contains('playing')) {
                ctrl.click();
              }
            } catch (e) {}
          };

          window.sleevesResume = function() {
            try {
              var ctrl = document.querySelector('.playControl');
              if (ctrl && !ctrl.classList.contains('playing')) {
                ctrl.click();
              }
            } catch (e) {}
          };

          window.sleevesStop = function() {
            autoPlayToken += 1;
            clearAutoPlayTimer();
            try {
              var ctrl = document.querySelector('.playControl');
              if (ctrl && ctrl.classList.contains('playing')) {
                ctrl.click();
              }
            } catch (e) {}
          };

          window.sleevesNext = function() {
            try {
              var btn = document.querySelector('.playControls__next, .skipControl__next');
              if (btn) btn.click();
            } catch (e) {}
          };

          window.sleevesPrev = function() {
            try {
              var btn = document.querySelector('.playControls__prev, .skipControl__previous');
              if (btn) btn.click();
            } catch (e) {}
          };

          var lastPlaying = null;
          var lastTitle = '';
          var lastArtist = '';
          var lastArtwork = '';
          var lastTrackURL = '';

          function findPlaybackBadgeArtwork() {
            var nodes = document.querySelectorAll('.playbackSoundBadge .image__full, .playbackSoundBadge .sc-artwork');
            for (var i = 0; i < nodes.length; i++) {
              var bg = (window.getComputedStyle(nodes[i]).backgroundImage || '').trim();
              if (bg && bg.indexOf('http') !== -1) {
                return bg;
              }
            }
            return '';
          }

          setInterval(function() {
            try {
              var isPlayingNow = isBarPlaying();

              if (lastPlaying === null) {
                if (isPlayingNow) {
                  lastPlaying = true;
                  post({ type: 'play' });
                }
              } else if (isPlayingNow !== lastPlaying) {
                lastPlaying = isPlayingNow;
                post({ type: isPlayingNow ? 'play' : 'pause' });
              }

              var titleEl = document.querySelector('.playbackSoundBadge__titleLink');
              var artistEl = document.querySelector('.playbackSoundBadge__lightLink');

              var title = titleEl ? (titleEl.getAttribute('title') || titleEl.innerText || '').trim() : '';
              var artist = artistEl ? (artistEl.innerText || '').trim() : '';
              var artwork = findPlaybackBadgeArtwork();
              var trackURL = (titleEl && titleEl.href) ? String(titleEl.href).trim() : '';

              if (title && (title !== lastTitle || artist !== lastArtist || artwork !== lastArtwork || trackURL !== lastTrackURL)) {
                lastTitle = title;
                lastArtist = artist;
                lastArtwork = artwork;
                lastTrackURL = trackURL;
                post({
                  type: 'sound',
                  title: title,
                  artist: artist,
                  artworkURL: artwork,
                  trackURL: trackURL
                });
              }
            } catch (e) {}
          }, 500);
        })();
        """
    }

    private static func makeWidgetHTML(initialURL: String) -> String {
        var components = URLComponents(string: "https://w.soundcloud.com/player/")!
        components.queryItems = [
            URLQueryItem(name: "url", value: initialURL),
            URLQueryItem(name: "auto_play", value: "false"),
            URLQueryItem(name: "show_artwork", value: "true"),
        ]
        let iframeSrc = components.url?.absoluteString ?? "https://w.soundcloud.com/player/"
        let escapedSrc = iframeSrc
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")

        return """
        <!DOCTYPE html>
        <html>
        <head>
          <meta charset="utf-8">
          <script src="https://w.soundcloud.com/player/api.js"></script>
        </head>
        <body>
          <iframe
            id="sc-widget"
            width="300"
            height="166"
            scrolling="no"
            frameborder="no"
            allow="autoplay"
            src="\(escapedSrc)">
          </iframe>
          <script>
            (function() {
              function post(payload) {
                try {
                  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(messageHandlerName)) {
                    window.webkit.messageHandlers.\(messageHandlerName).postMessage(payload);
                  }
                } catch (e) {}
              }

              var iframe = document.getElementById('sc-widget');
              if (typeof SC === 'undefined' || !SC.Widget) {
                post({ type: 'error', message: 'SC.Widget API not loaded' });
                return;
              }

              var widget = SC.Widget(iframe);

              function emitCurrentSound() {
                try {
                  widget.getCurrentSound(function(sound) {
                    if (!sound) return;
                    var title = sound.title || '';
                    var artist = (sound.user && sound.user.username) ? sound.user.username : '';
                    var artwork = sound.artwork_url || (sound.user && sound.user.avatar_url) || '';
                    var trackURL = sound.permalink_url || '';
                    post({
                      type: 'sound',
                      title: title,
                      artist: artist,
                      artworkURL: artwork,
                      trackURL: trackURL
                    });
                  });
                } catch (e) {
                  post({ type: 'error', message: 'getCurrentSound failed: ' + String(e) });
                }
              }

              widget.bind(SC.Widget.Events.READY, function() {
                post({ type: 'ready' });
              });

              widget.bind(SC.Widget.Events.PLAY, function() {
                post({ type: 'play' });
                emitCurrentSound();
              });

              widget.bind(SC.Widget.Events.PAUSE, function() {
                post({ type: 'pause' });
              });

              widget.bind(SC.Widget.Events.FINISH, function() {
                post({ type: 'finish' });
                emitCurrentSound();
              });

              widget.bind(SC.Widget.Events.ERROR, function(err) {
                var detail = err ? String(err) : 'widget error';
                post({ type: 'error', message: detail });
              });

              window.sleevesLoadAndPlay = function(url) {
                try {
                  widget.load(url, {
                    auto_play: true,
                    show_artwork: true,
                    callback: function() {
                      try {
                        widget.play();
                      } catch (e) {
                        post({ type: 'error', message: 'play callback failed: ' + String(e) });
                      }
                    }
                  });
                } catch (e) {
                  post({ type: 'error', message: 'load failed: ' + String(e) });
                }
              };

              window.sleevesPause = function() {
                try { widget.pause(); } catch (e) {}
              };

              window.sleevesResume = function() {
                try { widget.play(); } catch (e) {}
              };

              window.sleevesStop = function() {
                try {
                  widget.pause();
                  widget.seekTo(0);
                } catch (e) {}
              };

              window.sleevesNext = function() {
                try { widget.next(); } catch (e) {}
              };

              window.sleevesPrev = function() {
                try { widget.prev(); } catch (e) {}
              };
            })();
          </script>
        </body>
        </html>
        """
    }
}

// MARK: - WKScriptMessageHandler

extension SoundCloudPlayer: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.messageHandlerName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            Self.logger.error("didReceive unexpected message name=\(message.name, privacy: .public)")
            return
        }

        let backendLabel = activeBackend?.rawValue ?? "none"
        let acceptsPlaybackEvents = hasActiveSession && (activeBackend != .web || isWebReady)

        switch type {
        case "ready":
            Self.logger.notice("player[\(backendLabel, privacy: .public)] event: READY (hasPending=\(self.pendingLoadURL != nil, privacy: .public))")
            if activeBackend == .widget {
                isWidgetReady = true
                if let url = pendingLoadURL {
                    pendingLoadURL = nil
                    loadAndPlayInWidget(url: url)
                }
            }
        case "play":
            guard acceptsPlaybackEvents else {
                Self.logger.notice("player[\(backendLabel, privacy: .public)] event: PLAY ignored (hasActiveSession=\(self.hasActiveSession, privacy: .public), isWebReady=\(self.isWebReady, privacy: .public))")
                return
            }
            Self.logger.notice("player[\(backendLabel, privacy: .public)] event: PLAY")
            if !isPlaying { isPlaying = true }
            if isPaused { isPaused = false }
        case "pause":
            guard acceptsPlaybackEvents else {
                Self.logger.notice("player[\(backendLabel, privacy: .public)] event: PAUSE ignored (hasActiveSession=\(self.hasActiveSession, privacy: .public), isWebReady=\(self.isWebReady, privacy: .public))")
                return
            }
            Self.logger.notice("player[\(backendLabel, privacy: .public)] event: PAUSE")
            if isPlaying { isPlaying = false }
            if !isPaused { isPaused = true }
        case "finish":
            guard acceptsPlaybackEvents else {
                Self.logger.notice("player[\(backendLabel, privacy: .public)] event: FINISH ignored (hasActiveSession=\(self.hasActiveSession, privacy: .public), isWebReady=\(self.isWebReady, privacy: .public))")
                return
            }
            Self.logger.notice("player[\(backendLabel, privacy: .public)] event: FINISH")
            if isPlaying { isPlaying = false }
            if isPaused { isPaused = false }
        case "sound":
            guard acceptsPlaybackEvents else {
                Self.logger.notice("player[\(backendLabel, privacy: .public)] event: SOUND ignored (hasActiveSession=\(self.hasActiveSession, privacy: .public), isWebReady=\(self.isWebReady, privacy: .public))")
                return
            }
            let title = (body["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = (body["artist"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawArtwork = (body["artworkURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedArtwork: String? = rawArtwork.flatMap { value in
                if value.lowercased().contains("url(") {
                    return SoundCloudPageParser.extractCSSBackgroundImageURL(value)
                }
                return value.isEmpty ? nil : value
            }

            let rawTrackURL = (body["trackURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedTrackURL: URL?
            if let rawTrackURL,
               !rawTrackURL.isEmpty,
               let url = URL(string: rawTrackURL),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                parsedTrackURL = url
            } else {
                parsedTrackURL = nil
            }

            Self.logger.notice("player[\(backendLabel, privacy: .public)] event: SOUND title='\(title ?? "", privacy: .public)' artist='\(artist ?? "", privacy: .public)' artwork='\(resolvedArtwork ?? "", privacy: .public)' trackURL='\(parsedTrackURL?.absoluteString ?? "", privacy: .public)'")
            if let title, !title.isEmpty, currentTrackTitle != title {
                currentTrackTitle = title
            }
            if let artist, !artist.isEmpty, currentTrackArtist != artist {
                currentTrackArtist = artist
            }
            if let resolvedArtwork, let parsedURL = URL(string: resolvedArtwork), currentTrackArtworkURL != parsedURL {
                currentTrackArtworkURL = parsedURL
            }
            if let parsedTrackURL, currentTrackURL != parsedTrackURL {
                currentTrackURL = parsedTrackURL
            }
        case "debug":
            let debugMsg = (body["message"] as? String) ?? ""
            Self.logger.notice("player[\(backendLabel, privacy: .public)] debug: \(debugMsg, privacy: .public)")
        case "error":
            let detail = (body["message"] as? String) ?? "unknown"
            Self.logger.error("player[\(backendLabel, privacy: .public)] event: ERROR detail=\(detail, privacy: .public) ready=\(self.isPlaybackReady, privacy: .public)")
            if activeBackend == .widget && !isWidgetReady {
                Self.logger.error("widget initialization failed before READY; tearing down WKWebView for retry on next play()")
                hasActiveSession = false
                pendingLoadURL = nil
                resetPlaybackMetadata()
                teardownWebView()
            }
        default:
            Self.logger.notice("player[\(backendLabel, privacy: .public)] event: unknown type=\(type, privacy: .public)")
        }
    }
}

// MARK: - WKNavigationDelegate

extension SoundCloudPlayer: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let currentURL = webView.url?.absoluteString ?? "(nil)"
        let backendLabel = activeBackend?.rawValue ?? "none"
        Self.logger.notice("WKWebView[\(backendLabel, privacy: .public)] didFinish url=\(currentURL, privacy: .public) hasActiveSession=\(self.hasActiveSession, privacy: .public)")

        if activeBackend == .web {
            isWebReady = true
            if hasActiveSession {
                evaluateJS("window.sleevesWebAutoPlay && window.sleevesWebAutoPlay();", label: "webAutoPlay")
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled {
            Self.logger.debug("WKWebView didFail ignored (NSURLErrorCancelled)")
            return
        }
        Self.logger.error("WKWebView didFail navigation: \(error.localizedDescription, privacy: .public) ready=\(self.isPlaybackReady, privacy: .public)")
        if !isPlaybackReady {
            Self.logger.error("WKWebView load failed before ready; tearing down for re-initialization")
            hasActiveSession = false
            pendingLoadURL = nil
            resetPlaybackMetadata()
            teardownWebView()
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled {
            Self.logger.debug("WKWebView didFailProvisionalNavigation ignored (NSURLErrorCancelled)")
            return
        }
        Self.logger.error("WKWebView didFailProvisionalNavigation: \(error.localizedDescription, privacy: .public) ready=\(self.isPlaybackReady, privacy: .public)")
        if !isPlaybackReady {
            Self.logger.error("WKWebView provisional load failed before ready; tearing down for re-initialization")
            hasActiveSession = false
            pendingLoadURL = nil
            resetPlaybackMetadata()
            teardownWebView()
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Self.logger.error("WKWebView webContentProcessDidTerminate; resetting player for re-initialization")
        hasActiveSession = false
        pendingLoadURL = nil
        resetPlaybackMetadata()
        teardownWebView()
    }
}

// MARK: - Weak WKScriptMessageHandler Wrapper

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
