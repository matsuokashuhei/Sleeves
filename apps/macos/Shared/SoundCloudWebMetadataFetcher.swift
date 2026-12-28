import AppKit
import Foundation
import WebKit
import os

/// ログイン済み `WKWebsiteDataStore.default()` を共有するオフスクリーン `WKWebView` で
/// SoundCloud ページ（Discover セットや非公開セット等、oEmbed 非対応ページ）を読み込み、
/// SPA 描画後の DOM からタイトル・アーティスト・アートワーク URL を抽出するフェッチャー。
@MainActor
final class SoundCloudWebMetadataFetcher: NSObject, WKNavigationDelegate {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "SoundCloudWebMeta")

    private static let maxWaitDuration: TimeInterval = 12.0
    private static let pollIntervalNanoseconds: UInt64 = 500_000_000

    private var hostWindow: NSWindow?
    private var webView: WKWebView?
    private var navigationContinuation: CheckedContinuation<Void, Error>?

    /// ログイン済みセッションで対象 URL のメタデータを取得し `MediaEntry` を組み立てる。
    static func fetch(url: String, parsed: MediaURLParser.Parsed) async throws -> MediaEntry {
        let fetcher = SoundCloudWebMetadataFetcher()
        defer { fetcher.teardown() }
        return try await fetcher.performFetch(url: url, parsed: parsed)
    }

    private func performFetch(url: String, parsed: MediaURLParser.Parsed) async throws -> MediaEntry {
        guard let targetURL = URL(string: url) else {
            Self.logger.error("web metadata fetch failed: invalid url=\(url, privacy: .public)")
            throw SoundCloudCatalogClient.CatalogError.invalidID
        }

        Self.logger.notice("web metadata fetch start url=\(url, privacy: .public) id=\(parsed.id, privacy: .public)")
        setupWebView()
        guard let webView else {
            throw SoundCloudCatalogClient.CatalogError.network("Failed to initialize WKWebView")
        }

        let deadline = Date().addingTimeInterval(Self.maxWaitDuration)

        // 初期ナビゲーション完了（またはタイムアウト）を待つ
        try await waitForInitialLoad(webView: webView, url: targetURL, deadline: deadline)

        // SPA 描画完了を 500ms 間隔で最大 deadline までポーリングして抽出する
        var bestTitle: String?
        var bestArtist: String?
        var bestArtwork: String?
        var attempts = 0
        var validTitleAttempts = 0

        while Date() < deadline {
            try Task.checkCancellation()
            attempts += 1

            if let snapshot = await evaluateDOMMetadata(webView: webView) {
                let candidateTitle = SoundCloudPageParser.cleanPageTitle(snapshot.title)
                let isValidTitle = !candidateTitle.isEmpty
                    && candidateTitle.caseInsensitiveCompare("SoundCloud") != .orderedSame

                if isValidTitle {
                    validTitleAttempts += 1
                    bestTitle = candidateTitle
                    if !snapshot.artist.isEmpty {
                        bestArtist = snapshot.artist
                    }
                    if let artwork = resolveArtworkURL(from: snapshot) {
                        bestArtwork = artwork
                    }

                    // タイトルとアートワークの両方が揃ったら即確定する。
                    // アートワークが未取得なら有効タイトル取得後に 1 回追加待機してから確定する。
                    if bestArtwork != nil || validTitleAttempts >= 2 {
                        Self.logger.notice(
                            "web metadata extracted attempt=\(attempts, privacy: .public) validTitleAttempts=\(validTitleAttempts, privacy: .public) title='\(bestTitle ?? "", privacy: .public)' artist='\(bestArtist ?? "SoundCloud", privacy: .public)' artwork='\(bestArtwork ?? "", privacy: .public)'"
                        )
                        break
                    }
                } else {
                    Self.logger.debug("web metadata poll attempt=\(attempts, privacy: .public) waiting for SPA render (rawTitle='\(snapshot.title, privacy: .public)')")
                }
            }

            try await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds)
        }

        guard let finalTitle = bestTitle, !finalTitle.isEmpty else {
            Self.logger.error("web metadata fetch timed out without valid title url=\(url, privacy: .public) attempts=\(attempts, privacy: .public)")
            throw SoundCloudCatalogClient.CatalogError.network("Timed out loading SoundCloud page.")
        }

        let finalArtist = (bestArtist?.isEmpty == false) ? bestArtist! : "SoundCloud"
        let finalArtwork = bestArtwork ?? ""

        let entry = MediaEntry(
            kind: parsed.kind,
            provider: .soundcloud,
            id: parsed.id,
            title: finalTitle,
            artist: finalArtist,
            country: "",
            url: url,
            artworkURL: finalArtwork,
            addedAt: .now
        )
        Self.logger.notice("web metadata fetch ok title='\(entry.title, privacy: .public)' artist='\(entry.artist, privacy: .public)' artwork='\(entry.artworkURL, privacy: .public)'")
        return entry
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let frame = NSRect(x: 0, y: 0, width: 1024, height: 768)
        let wv = WKWebView(frame: frame, configuration: config)
        wv.customUserAgent = SoundCloudAuthManager.safariUserAgent
        wv.navigationDelegate = self

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1024, height: 768),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .stationary]
        window.contentView = wv
        window.orderBack(nil)

        self.hostWindow = window
        self.webView = wv
    }

    private func teardown() {
        Self.logger.debug("web metadata fetcher teardown()")
        if let continuation = navigationContinuation {
            navigationContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
        if let wv = webView {
            wv.navigationDelegate = nil
            wv.stopLoading()
        }
        hostWindow?.contentView = nil
        hostWindow?.orderOut(nil)
        hostWindow = nil
        webView = nil
    }

    private func waitForInitialLoad(webView: WKWebView, url: URL, deadline: Date) async throws {
        let remaining = max(1.0, deadline.timeIntervalSinceNow)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.navigationContinuation = continuation
                webView.load(URLRequest(url: url))

                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    guard let self, let pending = self.navigationContinuation else { return }
                    self.navigationContinuation = nil
                    Self.logger.error("web metadata initial navigation timed out url=\(url.absoluteString, privacy: .public)")
                    pending.resume(throwing: SoundCloudCatalogClient.CatalogError.network("Timed out loading SoundCloud page."))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                Self.logger.notice("web metadata initial navigation cancelled; tearing down")
                self?.teardown()
            }
        }
    }

    private struct DOMSnapshot {
        let title: String
        let artist: String
        let artworkCandidates: [String]
    }

    private func evaluateDOMMetadata(webView: WKWebView) async -> DOMSnapshot? {
        let script = """
        (function() {
          function textOf(selectors) {
            for (var i = 0; i < selectors.length; i++) {
              var el = document.querySelector(selectors[i]);
              if (el) {
                var txt = (el.innerText || el.textContent || '').trim();
                if (txt) return txt;
              }
            }
            return '';
          }

          function metaContent(selector) {
            var el = document.querySelector(selector);
            return el ? (el.getAttribute('content') || '').trim() : '';
          }

          // 1. window.__sc_hydration からシステムプレイリスト／プレイリスト／トラックの一次情報を取得
          var hydrationTitle = '';
          var hydrationArtist = '';
          var hydrationArtworks = [];
          try {
            if (Array.isArray(window.__sc_hydration)) {
              for (var h = 0; h < window.__sc_hydration.length; h++) {
                var item = window.__sc_hydration[h];
                if (!item || !item.data) continue;
                var kind = item.hydratable;
                if (kind === 'systemPlaylist' || kind === 'playlist' || kind === 'sound') {
                  var d = item.data;
                  if (!hydrationTitle && typeof d.title === 'string' && d.title.trim()) {
                    hydrationTitle = d.title.trim();
                  }
                  if (!hydrationArtist && d.user && typeof d.user.username === 'string' && d.user.username.trim()) {
                    hydrationArtist = d.user.username.trim();
                  }
                  if (typeof d.artwork_url === 'string' && d.artwork_url.trim()) {
                    hydrationArtworks.push(d.artwork_url.trim());
                  }
                  if (typeof d.calculated_artwork_url === 'string' && d.calculated_artwork_url.trim()) {
                    hydrationArtworks.push(d.calculated_artwork_url.trim());
                  }
                  break;
                }
              }
            }
          } catch (e) {}

          // 2. タイトル: hydration > ヒーロー内テキスト専用スパン > og:title > バッジ除去済み h1 > document.title
          var h1Clean = '';
          var h1El = document.querySelector('h1');
          if (h1El) {
            var clone = h1El.cloneNode(true);
            clone.querySelectorAll('.sc-label, .sc-label-private, svg').forEach(function(n) { n.remove(); });
            h1Clean = (clone.innerText || clone.textContent || '').trim();
          }

          var title = hydrationTitle
            || textOf([
              '.fullHero__titleTextText',
              '.soundTitle__title > span:first-child',
              '.soundTitle__title span'
            ])
            || metaContent('meta[property="og:title"]')
            || metaContent('meta[name="twitter:title"]')
            || h1Clean
            || (document.title || '').trim();

          // 3. アーティスト: DOM のユーザー名 > hydration の user.username
          var artist = textOf([
            '.soundTitle__username',
            '.fullHero__username'
          ]) || hydrationArtist;

          // 4. アートワーク候補（優先度順）:
          //    ヘッダー (.header / .header__userNav) や下部プレイヤーバー (.playbackSoundBadge) は除外する。
          //    また外側の .sc-artwork コンテナだけでなく内側の .image__full 要素も走査するため querySelectorAll を使う。
          var artworkCandidates = [];
          function pushCandidate(val) {
            if (val && typeof val === 'string') {
              var trimmed = val.trim();
              if (trimmed && artworkCandidates.indexOf(trimmed) === -1) {
                artworkCandidates.push(trimmed);
              }
            }
          }

          var heroArtSelectors = [
            '.systemPlaylistHero__artwork .image__full',
            '.systemPlaylistHero__artwork .sc-artwork',
            '.systemPlaylistHero__artwork img',
            '.fullHero__artwork .image__full',
            '.fullHero__artwork .sc-artwork',
            '.fullHero__artwork img',
            '.listenArtworkWrapper .image__full',
            '.listenArtworkWrapper .sc-artwork',
            '.listenArtworkWrapper img',
            '.systemPlaylistHero .image__full',
            '.fullHero .image__full'
          ];

          for (var j = 0; j < heroArtSelectors.length; j++) {
            var nodes = document.querySelectorAll(heroArtSelectors[j]);
            for (var k = 0; k < nodes.length; k++) {
              var el = nodes[k];
              if (el.closest('header, .header, .header__userNav, .playbackSoundBadge')) continue;
              var bg = window.getComputedStyle(el).backgroundImage || '';
              if (bg && bg !== 'none' && bg.indexOf('http') !== -1) {
                pushCandidate(bg);
              }
              if (el.tagName === 'IMG' && el.src) {
                pushCandidate(el.src);
              }
              var childImg = el.querySelector && el.querySelector('img');
              if (childImg && childImg.src) {
                pushCandidate(childImg.src);
              }
            }
          }

          for (var m = 0; m < hydrationArtworks.length; m++) {
            pushCandidate(hydrationArtworks[m]);
          }
          pushCandidate(metaContent('meta[property="og:image"]'));
          pushCandidate(metaContent('meta[name="twitter:image"]'));

          return {
            title: title,
            artist: artist,
            artworkCandidates: artworkCandidates
          };
        })();
        """

        do {
            let result = try await webView.evaluateJavaScript(script)
            guard let dict = result as? [String: Any] else { return nil }
            let rawCandidates = dict["artworkCandidates"] as? [String] ?? []
            return DOMSnapshot(
                title: (dict["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                artist: (dict["artist"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                artworkCandidates: rawCandidates
            )
        } catch {
            Self.logger.error("web metadata JS evaluation error: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func resolveArtworkURL(from snapshot: DOMSnapshot) -> String? {
        SoundCloudPageParser.selectBestArtworkURL(from: snapshot.artworkCandidates)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let currentURL = webView.url?.absoluteString ?? "(nil)"
        Self.logger.notice("web metadata WKWebView didFinish url=\(currentURL, privacy: .public)")
        if let continuation = navigationContinuation {
            navigationContinuation = nil
            continuation.resume()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        Self.logger.error("web metadata WKWebView didFail: \(error.localizedDescription, privacy: .public)")
        if let continuation = navigationContinuation {
            navigationContinuation = nil
            continuation.resume(throwing: SoundCloudCatalogClient.CatalogError.network(error.localizedDescription))
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        Self.logger.error("web metadata WKWebView didFailProvisionalNavigation: \(error.localizedDescription, privacy: .public)")
        if let continuation = navigationContinuation {
            navigationContinuation = nil
            continuation.resume(throwing: SoundCloudCatalogClient.CatalogError.network(error.localizedDescription))
        }
    }
}
