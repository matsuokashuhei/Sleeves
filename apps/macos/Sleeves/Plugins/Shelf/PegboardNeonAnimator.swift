//
//  PegboardNeonAnimator.swift
//  Sleeves
//
//  ペグボード背面ネオンの「Living Neon」アニメーション・Ambilightパレット追跡を担うモジュール。
//  - PegboardNeonWave: Flicker / Breathe / 点灯イグニッション / Flow の決定論的波形関数
//  - ArtworkNeonPaletteExtractor (NSImage 橋渡し): Shared/PegboardNeonLogic.swift の純ロジックを利用
//  - NowPlayingNeonTracker: PlaybackMonitor / アプリ非表示を監視し、再生中アートワーク色と再生状態を追跡
//

import AppKit
import Combine
import CoreGraphics
import Foundation
import MusicKit
import SwiftUI
import os
import simd

// MARK: - Deterministic Neon Wave Math

/// ペグボード背面ネオンの各種アニメーション波形（純粋・決定論的）。
enum PegboardNeonWave {

    /// ネオン管の微細なハム振動と稀な電圧マイクロ瞬きを合成した輝度係数 (0.45...1.0)。
    /// 非周期的な3重サイン波＋8〜14秒間隔バケットごとの決定論的マイクロ瞬きで構成する。
    static func flickerIntensity(time: Double, isPlaying: Bool) -> Double {
        let hum = sin(time * 7.3) * 0.015
            + sin(time * 17.9) * 0.010
            + sin(time * 31.1) * 0.006

        // 11秒バケット内に [1.5, 4.5] 秒の範囲で瞬きを配置することで、
        // 隣接バケット間の瞬き間隔を確実に 8〜14 秒へ収める。
        let bucketDuration = 11.0
        let bucketIndex = floor(time / bucketDuration)
        let wrappedBucket = bucketIndex.truncatingRemainder(dividingBy: 10_000.0)
        let h1 = unitHash(wrappedBucket * 1.0 + 3.17)
        let h2 = unitHash(wrappedBucket * 1.73 + 19.31)
        let h3 = unitHash(wrappedBucket * 2.41 + 47.13)

        let blinkOffset = 1.5 + h1 * 3.0
        let dipDuration = 0.05 + h2 * 0.06
        let dipDepth = 0.22 + h3 * 0.12

        let localT = time - (bucketIndex * bucketDuration + blinkOffset)
        var blinkDip = 0.0
        if localT >= 0.0 && localT < dipDuration {
            let u = localT / dipDuration
            // 鋭く落ち込み(0..0.22)、滑らかに復帰する(0.30..1.0)
            let env: Double
            if u < 0.22 {
                env = smoothstep(0.0, 0.22, u)
            } else {
                env = 1.0 - smoothstep(0.30, 1.0, u)
            }
            blinkDip = dipDepth * env
        }

        let base = isPlaying ? 1.0 : 0.88
        return min(1.0, max(0.45, base + hum - blinkDip))
    }

    /// 有機的な非対称呼吸カーブによる輝度係数。
    static func breatheIntensity(time: Double, isPlaying: Bool) -> Double {
        let period = isPlaying ? 5.2 : 7.0
        let w = 2.0 * .pi * time / period
        let shaped = 0.5 + 0.5 * sin(w - 0.3 * sin(w))
        let value = isPlaying ? (0.74 + 0.26 * shaped) : (0.68 + 0.20 * shaped)
        return min(1.0, max(0.0, value))
    }

    /// 0.65秒のネオン管点灯ストライク（イグニッション）シーケンス係数 (0...1)。
    static func ignitionFactor(elapsed: Double) -> Double {
        if elapsed < 0.05 { return 0.0 }
        if elapsed < 0.10 { return 0.48 }
        if elapsed < 0.16 { return 0.06 }
        if elapsed < 0.22 { return 0.80 }
        if elapsed < 0.27 { return 0.26 }
        if elapsed < 0.65 {
            let s = smoothstep(0.27, 0.65, elapsed)
            return 0.55 + 0.45 * s
        }
        return 1.0
    }

    /// LIFX風の3ゾーン巡回位相 (0..<1)。
    static func flowPhase(time: Double, isPlaying: Bool) -> Double {
        let period = isPlaying ? 22.0 : 34.0
        let rem = (time / period).truncatingRemainder(dividingBy: 1.0)
        return rem < 0.0 ? rem + 1.0 : rem
    }

    private static func unitHash(_ seed: Double) -> Double {
        let s = sin(seed * 127.1 + 311.7) * 43758.5453123
        return s - floor(s)
    }

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        guard edge1 > edge0 else { return x >= edge1 ? 1.0 : 0.0 }
        let t = min(1.0, max(0.0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }
}

// MARK: - NSImage Convenience Bridge

extension ArtworkNeonPaletteExtractor {
    static func extractZones(from image: NSImage) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        return extractZones(from: cgImage)
    }
}

// MARK: - Now Playing Ambilight & App Visibility Tracker

/// 再生状態・再生中アートワーク色・アプリ非表示状態を追跡し、
/// PegboardBackdropView 等のリーフビューだけに変化を通知するシングルトン。
@MainActor
final class NowPlayingNeonTracker: ObservableObject {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "PegboardNeon")

    static let shared = NowPlayingNeonTracker()

    static let defaultAdaptiveZones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) =
        ArtworkNeonPaletteExtractor.fallbackZones

    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isAppHidden: Bool = false
    @Published private(set) var adaptiveZones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) =
        NowPlayingNeonTracker.defaultAdaptiveZones

    private static let maxPaletteCacheEntries = 24
    private static let pendingSeedTTL: TimeInterval = 3.5

    private var paletteCache: [String: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [:]
    private var paletteCacheOrder: [String] = []
    private var pendingSeedGuard = PegboardPendingSeedGuard()
    private var pendingSeedExpiryTask: Task<Void, Never>?
    private var pendingSeedGeneration: UInt64 = 0
    private var fetchTask: Task<Void, Never>?
    private var inFlightFetchKey: String?
    private var cancellables: Set<AnyCancellable> = []
    private var visibilityObservers: [NSObjectProtocol] = []

    private init() {
        isAppHidden = NSApp?.isHidden ?? false
        isPlaying = PlaybackMonitor.shared.nowPlayingState.isPlaying

        visibilityObservers = [
            NotificationCenter.default.addObserver(
                forName: NSApplication.didHideNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !self.isAppHidden {
                        self.isAppHidden = true
                        Self.logger.notice("pegboard neon paused: app hidden")
                    }
                }
            },
            NotificationCenter.default.addObserver(
                forName: NSApplication.didUnhideNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.isAppHidden {
                        self.isAppHidden = false
                        Self.logger.notice("pegboard neon resumed: app unhidden")
                    }
                }
            },
        ]

        Publishers.CombineLatest(
            PlaybackMonitor.shared.$nowPlayingState,
            PlaybackMonitor.shared.$currentInAppArtwork
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] state, inAppArtwork in
            self?.handlePlaybackUpdate(state: state, inAppArtwork: inAppArtwork)
        }
        .store(in: &cancellables)
    }

    /// 既知のジャケット画像から即座に 3 ゾーンパレットを抽出して adaptiveZones へ即時反映する。
    /// - アルバムは全曲同一ジャケットのため `entry:<id>` へキャッシュする。
    /// - プレイリストはタップ直後の即時フィードバックとして反映するのみで、`entry:<id>` を永続キャッシュせず
    ///   後続の再生中トラック固有アートワーク取得を阻害しない。
    /// - 切替完了前の旧曲通知によるチラつきを抑止するため短時間ガードを張る。
    func seedArtwork(
        _ image: NSImage?,
        forEntryID entryID: String,
        kind: MediaEntry.Kind = .album
    ) {
        guard let image, !entryID.isEmpty else { return }
        guard let zones = ArtworkNeonPaletteExtractor.extractZones(from: image) else {
            Self.logger.debug("pegboard neon seedArtwork skipped (extraction returned nil): entryID=\(entryID, privacy: .public) kind=\(kind.rawValue, privacy: .public)")
            return
        }
        if kind == .album {
            storeInCache(zones, forKey: "entry:\(entryID)")
        }
        armPendingSeed(entryID: entryID)
        cancelFetch()
        applyZones(zones, source: "seed:\(kind.rawValue):\(entryID)")
    }

    /// 再生要求が失敗した場合などに、指定エントリ向けのペンディングシードを即時解除し
    /// 現在の `PlaybackMonitor` 状態へ再同期する。
    func clearPendingSeed(forEntryID entryID: String) {
        guard pendingSeedGuard.clearIfMatching(entryID: entryID) else { return }
        cancelPendingSeedExpiry()
        Self.logger.notice("pegboard neon pending seed cleared; resyncing with current playback: entryID=\(entryID, privacy: .public)")
        handlePlaybackUpdate(
            state: PlaybackMonitor.shared.nowPlayingState,
            inAppArtwork: PlaybackMonitor.shared.currentInAppArtwork
        )
    }

    private func armPendingSeed(entryID: String) {
        pendingSeedGuard.arm(entryID: entryID, now: Date(), ttl: Self.pendingSeedTTL)
        pendingSeedGeneration &+= 1
        let generation = pendingSeedGeneration
        pendingSeedExpiryTask?.cancel()
        pendingSeedExpiryTask = Task { [weak self] in
            let nanos = UInt64(Self.pendingSeedTTL * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.pendingSeedGeneration == generation else { return }
            guard let expiredEntryID = self.pendingSeedGuard.entryID else { return }
            self.pendingSeedGuard.clear()
            self.pendingSeedExpiryTask = nil
            Self.logger.notice("pegboard neon pending seed expired; resyncing with current playback: entryID=\(expiredEntryID, privacy: .public)")
            self.handlePlaybackUpdate(
                state: PlaybackMonitor.shared.nowPlayingState,
                inAppArtwork: PlaybackMonitor.shared.currentInAppArtwork
            )
        }
    }

    private func cancelPendingSeedExpiry() {
        pendingSeedExpiryTask?.cancel()
        pendingSeedExpiryTask = nil
    }

    private func handlePlaybackUpdate(state: NowPlayingState, inAppArtwork: MusicKit.Artwork?) {
        let nowPlaying = state.isPlaying
        if isPlaying != nowPlaying {
            isPlaying = nowPlaying
            Self.logger.debug("pegboard neon playback state changed: isPlaying=\(nowPlaying, privacy: .public)")
        }

        guard let track = state.track else {
            if pendingSeedGuard.entryID != nil {
                pendingSeedGuard.clear()
                cancelPendingSeedExpiry()
                Self.logger.debug("pegboard neon pending seed cleared on playback stop")
            }
            cancelFetch()
            return
        }

        let openEntries = ShelfManager.shared.openShelfIDs.flatMap {
            ShelfManager.shared.store(for: $0).entries
        }
        let matchedEntry = track.matchingEntry(in: openEntries)
        let observedEntryID = matchedEntry?.id ?? track.entryID

        let hadPendingSeed = pendingSeedGuard.entryID != nil
        if case .suppressStale(let pendingID) = pendingSeedGuard.evaluate(
            observedEntryID: observedEntryID,
            hasTrack: true,
            now: Date()
        ) {
            Self.logger.debug("pegboard neon suppressed stale track during pending seed: observed=\(observedEntryID ?? "nil", privacy: .public) pending=\(pendingID, privacy: .public) title=\(track.title, privacy: .public)")
            return
        }
        if hadPendingSeed && pendingSeedGuard.entryID == nil {
            cancelPendingSeedExpiry()
        }

        let trackURL = PegboardArtworkResolver.resolveTrackArtworkURL(
            source: track.source,
            trackArtworkURL: track.artworkURL,
            inAppArtworkURL: inAppArtwork?.url(width: 120, height: 120)
        )
        let entryURL = matchedEntry.flatMap {
            $0.artworkURL.isEmpty ? nil : URL(string: $0.artworkURL)
        }
        let plan = PegboardArtworkResolver.resolve(
            matchedEntryKind: matchedEntry?.kind,
            entryID: observedEntryID,
            trackArtworkURL: trackURL,
            entryArtworkURL: entryURL,
            hasMatchedEntry: matchedEntry != nil
        )

        switch plan {
        case .none:
            cancelFetch()

        case .albumFirst(let entryKey, let trackURL, let fallbackURL):
            handleAlbumFirst(
                entryKey: entryKey,
                trackURL: trackURL,
                fallbackURL: fallbackURL,
                matchedEntry: matchedEntry,
                trackTitle: track.title
            )

        case .trackURLFirst(let trackURL, let fallbackEntryKey, let fallbackURL):
            handleTrackURLFirst(
                trackURL: trackURL,
                fallbackEntryKey: fallbackEntryKey,
                fallbackURL: fallbackURL,
                matchedEntry: matchedEntry,
                trackTitle: track.title
            )

        case .entryFallback(let entryKey, let fallbackURL):
            handleEntryFallback(
                entryKey: entryKey,
                fallbackURL: fallbackURL,
                matchedEntry: matchedEntry,
                trackTitle: track.title
            )
        }
    }

    private func handleAlbumFirst(
        entryKey: String?,
        trackURL: URL?,
        fallbackURL: URL?,
        matchedEntry: MediaEntry?,
        trackTitle: String
    ) {
        if let entryKey, let cached = cachedZones(forKey: entryKey) {
            cancelFetch()
            applyZones(cached, source: "album-cache:\(entryKey)")
            return
        }

        let remoteURL = trackURL ?? fallbackURL
        let urlKey = remoteURL.map { "url:\($0.absoluteString)" }
        if let urlKey, let cached = cachedZones(forKey: urlKey) {
            cancelFetch()
            if let entryKey { storeInCache(cached, forKey: entryKey) }
            applyZones(cached, source: "album-url-cache:\(urlKey)")
            return
        }

        let targetKey = entryKey ?? urlKey ?? "album:\(trackTitle)"
        guard inFlightFetchKey != targetKey || fetchTask == nil else { return }

        startFetch(key: targetKey) { [weak self] in
            guard let self else { return }

            if let matchedEntry {
                Self.logger.debug("pegboard neon album local artwork lookup started: entryID=\(matchedEntry.id, privacy: .public)")
                if let localImage = await ShelfStore.artworkImage(for: matchedEntry) {
                    guard !Task.isCancelled else { return }
                    if let zones = ArtworkNeonPaletteExtractor.extractZones(from: localImage) {
                        if let entryKey { self.storeInCache(zones, forKey: entryKey) }
                        if let urlKey { self.storeInCache(zones, forKey: urlKey) }
                        self.applyZones(zones, source: "album-local:\(matchedEntry.id)")
                        return
                    }
                    Self.logger.error("pegboard neon album local artwork extract failed: entryID=\(matchedEntry.id, privacy: .public)")
                } else {
                    Self.logger.debug("pegboard neon album local artwork miss: entryID=\(matchedEntry.id, privacy: .public)")
                }
            }

            guard let url = remoteURL else { return }
            if let zones = await self.fetchRemoteZones(url: url, context: "album-remote:\(trackTitle)") {
                guard !Task.isCancelled else { return }
                if let entryKey { self.storeInCache(zones, forKey: entryKey) }
                if let urlKey { self.storeInCache(zones, forKey: urlKey) }
                self.applyZones(zones, source: "album-remote:\(trackTitle)")
            }
        }
    }

    private func handleTrackURLFirst(
        trackURL: URL,
        fallbackEntryKey: String?,
        fallbackURL: URL?,
        matchedEntry: MediaEntry?,
        trackTitle: String
    ) {
        let urlKey = "url:\(trackURL.absoluteString)"
        if let cached = cachedZones(forKey: urlKey) {
            cancelFetch()
            applyZones(cached, source: "track-url-cache:\(trackTitle)")
            return
        }

        guard inFlightFetchKey != urlKey || fetchTask == nil else { return }

        startFetch(key: urlKey) { [weak self] in
            guard let self else { return }

            if let zones = await self.fetchRemoteZones(url: trackURL, context: "track-url:\(trackTitle)") {
                guard !Task.isCancelled else { return }
                // プレイリスト再生時は曲単位の url:<url> のみにキャッシュし、entry:<id> へロックしない
                self.storeInCache(zones, forKey: urlKey)
                self.applyZones(zones, source: "track-url:\(trackTitle)")
                return
            }

            guard !Task.isCancelled else { return }
            await self.runEntryFallback(
                entryKey: fallbackEntryKey,
                fallbackURL: fallbackURL == trackURL ? nil : fallbackURL,
                matchedEntry: matchedEntry,
                trackTitle: trackTitle
            )
        }
    }

    private func handleEntryFallback(
        entryKey: String?,
        fallbackURL: URL?,
        matchedEntry: MediaEntry?,
        trackTitle: String
    ) {
        if let entryKey, let cached = cachedZones(forKey: entryKey) {
            cancelFetch()
            applyZones(cached, source: "fallback-entry-cache:\(entryKey)")
            return
        }
        let urlKey = fallbackURL.map { "url:\($0.absoluteString)" }
        if let urlKey, let cached = cachedZones(forKey: urlKey) {
            cancelFetch()
            applyZones(cached, source: "fallback-url-cache:\(urlKey)")
            return
        }

        let targetKey = "fallback:\(entryKey ?? urlKey ?? trackTitle)"
        guard inFlightFetchKey != targetKey || fetchTask == nil else { return }

        startFetch(key: targetKey) { [weak self] in
            guard let self else { return }
            await self.runEntryFallback(
                entryKey: entryKey,
                fallbackURL: fallbackURL,
                matchedEntry: matchedEntry,
                trackTitle: trackTitle
            )
        }
    }

    private func runEntryFallback(
        entryKey: String?,
        fallbackURL: URL?,
        matchedEntry: MediaEntry?,
        trackTitle: String
    ) async {
        if let matchedEntry {
            Self.logger.debug("pegboard neon fallback local artwork lookup started: entryID=\(matchedEntry.id, privacy: .public)")
            if let localImage = await ShelfStore.artworkImage(for: matchedEntry) {
                guard !Task.isCancelled else { return }
                if let zones = ArtworkNeonPaletteExtractor.extractZones(from: localImage) {
                    self.applyZones(zones, source: "fallback-local:\(matchedEntry.id)")
                    return
                }
                Self.logger.error("pegboard neon fallback local artwork extract failed: entryID=\(matchedEntry.id, privacy: .public)")
            } else {
                Self.logger.debug("pegboard neon fallback local artwork miss: entryID=\(matchedEntry.id, privacy: .public)")
            }
        }

        guard let fallbackURL else { return }
        if let zones = await fetchRemoteZones(url: fallbackURL, context: "fallback-remote:\(entryKey ?? trackTitle)") {
            guard !Task.isCancelled else { return }
            storeInCache(zones, forKey: "url:\(fallbackURL.absoluteString)")
            applyZones(zones, source: "fallback-remote:\(entryKey ?? trackTitle)")
        }
    }

    private func fetchRemoteZones(
        url: URL,
        context: String
    ) async -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? {
        Self.logger.debug("pegboard neon remote artwork fetch started: context=\(context, privacy: .public) url=\(url.absoluteString, privacy: .public)")
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard !Task.isCancelled else { return nil }
            guard let image = NSImage(data: data),
                  let zones = ArtworkNeonPaletteExtractor.extractZones(from: image)
            else {
                Self.logger.error("pegboard neon remote artwork decode/extract failed: context=\(context, privacy: .public) url=\(url.absoluteString, privacy: .public)")
                return nil
            }
            Self.logger.debug("pegboard neon remote artwork fetch succeeded: context=\(context, privacy: .public) bytes=\(data.count, privacy: .public)")
            return zones
        } catch is CancellationError {
            return nil
        } catch {
            Self.logger.error("pegboard neon remote artwork fetch failed: context=\(context, privacy: .public) url=\(url.absoluteString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func startFetch(key: String, operation: @escaping @MainActor () async -> Void) {
        fetchTask?.cancel()
        inFlightFetchKey = key
        fetchTask = Task { [weak self] in
            defer {
                if let self, self.inFlightFetchKey == key {
                    self.inFlightFetchKey = nil
                    self.fetchTask = nil
                }
            }
            await operation()
        }
    }

    private func cancelFetch() {
        fetchTask?.cancel()
        fetchTask = nil
        inFlightFetchKey = nil
    }

    private func cachedZones(forKey key: String) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? {
        guard let zones = paletteCache[key] else { return nil }
        if let idx = paletteCacheOrder.firstIndex(of: key) {
            paletteCacheOrder.remove(at: idx)
            paletteCacheOrder.append(key)
        }
        return zones
    }

    private func storeInCache(
        _ zones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>),
        forKey key: String
    ) {
        paletteCache[key] = zones
        if let idx = paletteCacheOrder.firstIndex(of: key) {
            paletteCacheOrder.remove(at: idx)
        }
        paletteCacheOrder.append(key)
        while paletteCacheOrder.count > Self.maxPaletteCacheEntries {
            let oldest = paletteCacheOrder.removeFirst()
            paletteCache.removeValue(forKey: oldest)
        }
    }

    private func applyZones(
        _ zones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>),
        source: String
    ) {
        guard Self.zonesDiffer(adaptiveZones, zones) else { return }
        adaptiveZones = zones
        Self.logger.notice("pegboard neon adaptive palette updated: source=\(source, privacy: .public) z1=(\(String(format: "%.2f,%.2f,%.2f", zones.0.x, zones.0.y, zones.0.z), privacy: .public)) z2=(\(String(format: "%.2f,%.2f,%.2f", zones.1.x, zones.1.y, zones.1.z), privacy: .public)) z3=(\(String(format: "%.2f,%.2f,%.2f", zones.2.x, zones.2.y, zones.2.z), privacy: .public))")
    }

    private static func zonesDiffer(
        _ lhs: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>),
        _ rhs: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)
    ) -> Bool {
        let eps: Float = 0.002
        return simd_length(lhs.0 - rhs.0) > eps
            || simd_length(lhs.1 - rhs.1) > eps
            || simd_length(lhs.2 - rhs.2) > eps
    }
}
