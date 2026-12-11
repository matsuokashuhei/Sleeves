//
//  PegboardNeonAnimator.swift
//  Sleeves
//
//  ペグボード背面ネオンの「Living Neon」アニメーション・Ambilightパレット抽出・
//  タップ波紋インタラクションを担うモジュール。
//  - PegboardNeonWave: Flicker / Breathe / 点灯イグニッション / Flow の決定論的波形関数
//  - ArtworkNeonPaletteExtractor: ジャケット画像(24×24 RGBA8)から AgX 向け3ゾーンリニアHDR色抽出
//  - NowPlayingNeonTracker: PlaybackMonitor / アプリ非表示を監視し、再生中アートワーク色と再生状態を追跡
//  - PegboardInteractionBus: アルバムタップ時の波紋イベントと即時アートワークシードを仲介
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

// MARK: - Artwork Ambilight Palette Extractor

/// アルバムジャケット画像から AgX 向け 3 ゾーンリニア HDR ネオン色を抽出する。
enum ArtworkNeonPaletteExtractor {

    /// グレースケール・無彩色ジャケット時のフォールバックパレット
    /// (Electric Blue -> Neon Violet -> Cyber Cyan)
    static let fallbackZones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) = (
        SIMD3<Float>(0.10, 0.012, 1.00),
        SIMD3<Float>(0.42, 0.018, 1.00),
        SIMD3<Float>(0.015, 0.72, 1.00)
    )

    /// 24×24 RGBA8 へ縮小描画して 12 色相バケットを集計し、
    /// 十分離れた 3 ゾーンを AgX 向け高彩度リニア HDR 発光色として返す。
    static func extractZones(from image: NSImage) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else {
            return nil
        }

        let side = 24
        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * side)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        let bucketCount = 12
        var bucketWeight = [Double](repeating: 0, count: bucketCount)
        var bucketR = [Double](repeating: 0, count: bucketCount)
        var bucketG = [Double](repeating: 0, count: bucketCount)
        var bucketB = [Double](repeating: 0, count: bucketCount)

        let totalPixels = side * side
        for i in 0..<totalPixels {
            let offset = i * 4
            let aByte = pixels[offset + 3]
            guard aByte >= 16 else { continue }
            let alpha = Double(aByte) / 255.0
            let r = min(1.0, (Double(pixels[offset]) / 255.0) / alpha)
            let g = min(1.0, (Double(pixels[offset + 1]) / 255.0) / alpha)
            let b = min(1.0, (Double(pixels[offset + 2]) / 255.0) / alpha)

            let (h, s, v) = rgbToHSB(r: r, g: g, b: b)
            guard v >= 0.14, s >= 0.18 else { continue }

            let idx = min(bucketCount - 1, max(0, Int(floor(h * Double(bucketCount))) % bucketCount))
            let weight = s * s * (0.35 + 0.65 * v)
            bucketWeight[idx] += weight
            bucketR[idx] += r * weight
            bucketG[idx] += g * weight
            bucketB[idx] += b * weight
        }

        // 彩度重み順にソートし、60°(2バケット)以上離れたバケットを最大3つ採用
        let ranked = (0..<bucketCount)
            .filter { bucketWeight[$0] > 0.001 }
            .sorted { bucketWeight[$0] > bucketWeight[$1] }

        guard !ranked.isEmpty else {
            return fallbackZones
        }

        var chosenBuckets: [Int] = []
        for idx in ranked {
            let wellSeparated = chosenBuckets.allSatisfy { existing in
                circularBucketDistance(idx, existing, total: bucketCount) >= 2
            }
            if wellSeparated {
                chosenBuckets.append(idx)
                if chosenBuckets.count == 3 { break }
            }
        }

        var chosenHues: [(h: Double, s: Double)] = chosenBuckets.map { idx in
            let w = max(bucketWeight[idx], 1e-6)
            let avgR = bucketR[idx] / w
            let avgG = bucketG[idx] / w
            let avgB = bucketB[idx] / w
            let (h, s, _) = rgbToHSB(r: avgR, g: avgG, b: avgB)
            return (h: h, s: s)
        }

        // 3色未満の場合は主色から±45°/±90°の調和ネオン補完色を生成
        if chosenHues.count == 1 {
            let primary = chosenHues[0]
            chosenHues.append((h: wrapHue(primary.h + 45.0 / 360.0), s: primary.s))
            chosenHues.append((h: wrapHue(primary.h + 90.0 / 360.0), s: primary.s))
        } else if chosenHues.count == 2 {
            let first = chosenHues[0]
            let second = chosenHues[1]
            let candidateA = wrapHue(first.h + 45.0 / 360.0)
            let candidateB = wrapHue(first.h - 45.0 / 360.0)
            let chosenCompanion = circularHueDistance(candidateA, second.h) >= circularHueDistance(candidateB, second.h)
                ? candidateA
                : candidateB
            chosenHues.append((h: chosenCompanion, s: max(first.s, second.s)))
        }

        guard chosenHues.count >= 3 else {
            return fallbackZones
        }

        return (
            boostToLinearNeon(hue: chosenHues[0].h, saturation: chosenHues[0].s),
            boostToLinearNeon(hue: chosenHues[1].h, saturation: chosenHues[1].s),
            boostToLinearNeon(hue: chosenHues[2].h, saturation: chosenHues[2].s)
        )
    }

    /// リニア HDR ネオン原色を sRGB 表現へ変換する（Jフック反射・ジャケットリム・波紋用）。
    static func linearToSRGB(_ linear: SIMD3<Float>) -> (r: Double, g: Double, b: Double) {
        let invGamma = 1.0 / 2.2
        let r = pow(max(0.0, min(1.0, Double(linear.x))), invGamma)
        let g = pow(max(0.0, min(1.0, Double(linear.y))), invGamma)
        let b = pow(max(0.0, min(1.0, Double(linear.z))), invGamma)
        return (r: r, g: g, b: b)
    }

    /// HSB 色相を AgX Filmic 向けの狭帯域リニア HDR ネオン原色へブーストする。
    private static func boostToLinearNeon(hue: Double, saturation: Double) -> SIMD3<Float> {
        let boostedSat = min(1.0, max(0.86, saturation * 1.15 + 0.14))
        let (sr, sg, sb) = hsbToRGB(h: wrapHue(hue), s: boostedSat, b: 1.0)
        let peak = max(sr, max(sg, sb))
        let normR = sr / max(peak, 1e-4)
        let normG = sg / max(peak, 1e-4)
        let normB = sb / max(peak, 1e-4)

        let linR = max(0.012, min(1.0, pow(max(0.0, normR), 2.2)))
        let linG = max(0.012, min(1.0, pow(max(0.0, normG), 2.2)))
        let linB = max(0.012, min(1.0, pow(max(0.0, normB), 2.2)))
        let linPeak = max(linR, max(linG, linB))
        return SIMD3<Float>(
            Float(linR / max(linPeak, 1e-4)),
            Float(linG / max(linPeak, 1e-4)),
            Float(linB / max(linPeak, 1e-4))
        )
    }

    private static func circularBucketDistance(_ a: Int, _ b: Int, total: Int) -> Int {
        let diff = abs(a - b)
        return min(diff, total - diff)
    }

    private static func circularHueDistance(_ a: Double, _ b: Double) -> Double {
        let diff = abs(a - b)
        return min(diff, 1.0 - diff)
    }

    private static func wrapHue(_ h: Double) -> Double {
        let rem = h.truncatingRemainder(dividingBy: 1.0)
        return rem < 0.0 ? rem + 1.0 : rem
    }

    private static func rgbToHSB(r: Double, g: Double, b: Double) -> (h: Double, s: Double, b: Double) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC

        let v = maxC
        let s = maxC > 1e-6 ? (delta / maxC) : 0.0
        var h = 0.0
        if delta > 1e-6 {
            if maxC == r {
                h = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
            } else if maxC == g {
                h = ((b - r) / delta) + 2.0
            } else {
                h = ((r - g) / delta) + 4.0
            }
            h /= 6.0
            if h < 0.0 { h += 1.0 }
        }
        return (h: h, s: s, b: v)
    }

    private static func hsbToRGB(h: Double, s: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        let h6 = h * 6.0
        let sector = Int(floor(h6)) % 6
        let f = h6 - floor(h6)
        let p = b * (1.0 - s)
        let q = b * (1.0 - f * s)
        let t = b * (1.0 - (1.0 - f) * s)
        switch sector {
        case 0:  return (b, t, p)
        case 1:  return (q, b, p)
        case 2:  return (p, b, t)
        case 3:  return (p, q, b)
        case 4:  return (t, p, b)
        default: return (b, p, q)
        }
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
    private var paletteCache: [String: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [:]
    private var paletteCacheOrder: [String] = []
    private var fetchTask: Task<Void, Never>?
    private var pendingSeedEntryID: String?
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

    /// 既知のジャケット画像から即座に 3 ゾーンパレットを抽出してキャッシュし、
    /// 対象エントリが現在再生中または再生待機中であれば adaptiveZones へ即時反映する。
    func seedArtwork(_ image: NSImage?, forEntryID entryID: String) {
        guard let image, !entryID.isEmpty else { return }
        guard let zones = ArtworkNeonPaletteExtractor.extractZones(from: image) else {
            Self.logger.debug("pegboard neon seedArtwork skipped (extraction returned nil): entryID=\(entryID, privacy: .public)")
            return
        }
        let key = "entry:\(entryID)"
        storeInCache(zones, forKey: key)

        let monitor = PlaybackMonitor.shared
        let matchesOrPending = monitor.activeEntryID == entryID
            || monitor.pendingEntryID == entryID
            || monitor.nowPlayingState.track?.entryID == entryID
            || pendingSeedEntryID == entryID
        if matchesOrPending {
            fetchTask?.cancel()
            fetchTask = nil
            applyZones(zones, source: "seed:\(entryID)")
        }
    }

    /// タップ直後の再生待機エントリをマークしてから seedArtwork を呼ぶ内部ヘルパー。
    fileprivate func seedTappedArtwork(_ image: NSImage?, forEntryID entryID: String) {
        pendingSeedEntryID = entryID
        seedArtwork(image, forEntryID: entryID)
    }

    private func handlePlaybackUpdate(state: NowPlayingState, inAppArtwork: MusicKit.Artwork?) {
        let nowPlaying = state.isPlaying
        if isPlaying != nowPlaying {
            isPlaying = nowPlaying
            Self.logger.debug("pegboard neon playback state changed: isPlaying=\(nowPlaying, privacy: .public)")
        }

        guard let track = state.track else {
            fetchTask?.cancel()
            fetchTask = nil
            return
        }

        if let activeID = track.entryID, activeID == pendingSeedEntryID {
            pendingSeedEntryID = nil
        }

        let openEntries = ShelfManager.shared.openShelfIDs.flatMap {
            ShelfManager.shared.store(for: $0).entries
        }
        let matchedEntry = track.matchingEntry(in: openEntries)
        let entryKey = (matchedEntry?.id ?? track.entryID).map { "entry:\($0)" }

        let resolvedURL = Self.resolveFetchableArtworkURL(
            trackURL: track.artworkURL,
            inAppArtwork: inAppArtwork,
            matchedEntry: matchedEntry
        )
        let urlKey = resolvedURL.map { "url:\($0.absoluteString)" }

        if let entryKey, let cached = cachedZones(forKey: entryKey) {
            fetchTask?.cancel()
            fetchTask = nil
            applyZones(cached, source: "cache:\(entryKey)")
            return
        }
        if let urlKey, let cached = cachedZones(forKey: urlKey) {
            fetchTask?.cancel()
            fetchTask = nil
            if let entryKey { storeInCache(cached, forKey: entryKey) }
            applyZones(cached, source: "cache:\(urlKey)")
            return
        }

        guard matchedEntry != nil || resolvedURL != nil else {
            fetchTask?.cancel()
            fetchTask = nil
            return
        }

        fetchTask?.cancel()
        fetchTask = Task { [weak self] in
            guard let self else { return }

            // 1. ローカルキャッシュ済みジャケット画像があればネットワーク無しで即時抽出
            if let matchedEntry, let localImage = await ShelfStore.artworkImage(for: matchedEntry) {
                guard !Task.isCancelled else { return }
                if let zones = ArtworkNeonPaletteExtractor.extractZones(from: localImage) {
                    if let entryKey { self.storeInCache(zones, forKey: entryKey) }
                    if let urlKey { self.storeInCache(zones, forKey: urlKey) }
                    self.applyZones(zones, source: "local:\(matchedEntry.id)")
                    return
                }
            }

            // 2. ネットワーク経由でアートワークを取得して抽出
            guard let url = resolvedURL else { return }
            Self.logger.debug("pegboard neon artwork fetch started: url=\(url.absoluteString, privacy: .public)")
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled else { return }
                guard let image = NSImage(data: data),
                      let zones = ArtworkNeonPaletteExtractor.extractZones(from: image)
                else {
                    Self.logger.error("pegboard neon artwork decode/extract failed: url=\(url.absoluteString, privacy: .public)")
                    return
                }
                if let entryKey { self.storeInCache(zones, forKey: entryKey) }
                if let urlKey { self.storeInCache(zones, forKey: urlKey) }
                self.applyZones(zones, source: "remote:\(track.title)")
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("pegboard neon artwork fetch failed: url=\(url.absoluteString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func resolveFetchableArtworkURL(
        trackURL: URL?,
        inAppArtwork: MusicKit.Artwork?,
        matchedEntry: MediaEntry?
    ) -> URL? {
        let candidates: [URL?] = [
            trackURL,
            inAppArtwork?.url(width: 120, height: 120),
            matchedEntry.flatMap { $0.artworkURL.isEmpty ? nil : URL(string: $0.artworkURL) },
        ]
        for candidate in candidates {
            guard let url = candidate,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http"
            else { continue }
            return url
        }
        return nil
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

// MARK: - Click-to-Play Interaction Bus

/// アルバムタップ時のネオン衝撃波リップルを PegboardBackdropView へ伝えるバス。
/// ShelfView / AlbumSlotView の再評価を起こさず、リーフビュー側だけで購読する。
@MainActor
final class PegboardInteractionBus: ObservableObject {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "PegboardNeon")

    static let shared = PegboardInteractionBus()

    struct TapPulse: Equatable {
        let id: UUID
        let slotIndex: Int
        let columns: Int
        let rows: Int
        let timestamp: Date
    }

    @Published private(set) var latestPulse: TapPulse?

    private init() {}

    func emitTapPulse(
        slotIndex: Int,
        columns: Int,
        rows: Int,
        entryID: String,
        artwork: NSImage?
    ) {
        latestPulse = TapPulse(
            id: UUID(),
            slotIndex: slotIndex,
            columns: columns,
            rows: rows,
            timestamp: Date()
        )
        Self.logger.debug("pegboard tap pulse emitted: slot=\(slotIndex, privacy: .public) grid=\(columns, privacy: .public)x\(rows, privacy: .public) entryID=\(entryID, privacy: .public)")
        NowPlayingNeonTracker.shared.seedTappedArtwork(artwork, forEntryID: entryID)
    }
}
