//
//  PegboardNeonLogic.swift
//  Sleeves
//
//  ペグボード背面ネオンの色抽出・アートワーク解決優先度・シード抑止ガードの純ロジック。
//  AppKit に依存せず Foundation / CoreGraphics / simd のみで構成し、
//  アプリ本体(Sleeves)と単体テスト(SleevesTests)の双方から直接利用する。
//

import CoreGraphics
import Foundation
import simd

// MARK: - Artwork Ambilight Palette Extractor

/// アルバムジャケット画像から AgX 向け 3 ゾーンリニア HDR ネオン色を抽出する。
enum ArtworkNeonPaletteExtractor {

    /// 再生前デフォルトのフォールバックパレット
    /// (Electric Blue -> Neon Violet -> Cyber Cyan)
    static let fallbackZones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) = (
        SIMD3<Float>(0.10, 0.012, 1.00),
        SIMD3<Float>(0.42, 0.018, 1.00),
        SIMD3<Float>(0.015, 0.72, 1.00)
    )

    /// モノクロ・白黒・極低彩度ジャケット用のニュートラルネオンパレット
    /// (Cool White -> Soft White -> Soft Silver)
    static let neutralZones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) = (
        SIMD3<Float>(0.86, 0.90, 0.96),
        SIMD3<Float>(0.92, 0.94, 0.98),
        SIMD3<Float>(0.80, 0.86, 0.95)
    )

    /// 24×24 RGBA8 へ縮小描画して 12 色相バケットを集計し、
    /// ジャケット本来の色使いに忠実な 3 ゾーンを AgX 向けリニア HDR 発光色として返す。
    static func extractZones(from cgImage: CGImage) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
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

        var opaquePixelCount = 0
        var chromaticPixelCount = 0

        let totalPixels = side * side
        for i in 0..<totalPixels {
            let offset = i * 4
            let aByte = pixels[offset + 3]
            guard aByte >= 16 else { continue }
            opaquePixelCount += 1

            let alpha = Double(aByte) / 255.0
            let r = min(1.0, (Double(pixels[offset]) / 255.0) / alpha)
            let g = min(1.0, (Double(pixels[offset + 1]) / 255.0) / alpha)
            let b = min(1.0, (Double(pixels[offset + 2]) / 255.0) / alpha)

            let (h, s, v) = rgbToHSB(r: r, g: g, b: b)
            guard v >= 0.14, s >= 0.18 else { continue }
            chromaticPixelCount += 1

            let idx = min(bucketCount - 1, max(0, Int(floor(h * Double(bucketCount))) % bucketCount))
            let weight = s * s * (0.35 + 0.65 * v)
            bucketWeight[idx] += weight
            bucketR[idx] += r * weight
            bucketG[idx] += g * weight
            bucketB[idx] += b * weight
        }

        guard opaquePixelCount > 0 else {
            return nil
        }

        let totalChromaticWeight = bucketWeight.reduce(0, +)
        let chromaticRatio = Double(chromaticPixelCount) / Double(opaquePixelCount)
        let avgChromaticWeight = totalChromaticWeight / Double(opaquePixelCount)

        // 有彩色ピクセルが極端に少ない無彩色・モノクロ・グレースケールジャケットは
        // 無関係な原色ではなくクールホワイト〜ソフトシルバー系のニュートラルパレットを返す
        guard chromaticRatio >= 0.06, avgChromaticWeight >= 0.015 else {
            return neutralZones
        }

        let ranked = (0..<bucketCount)
            .filter { bucketWeight[$0] > 0.001 }
            .sorted { bucketWeight[$0] > bucketWeight[$1] }

        guard let primaryBucket = ranked.first else {
            return neutralZones
        }

        let primaryWeight = bucketWeight[primaryBucket]
        let minRelativeToPrimary = primaryWeight * 0.22
        let minShareOfTotal = totalChromaticWeight * 0.12

        // 主色は常に採用し、2色目以降は微小ノイズ色相を除外したうえで 60°(2バケット)以上離れたものを採用
        var chosenBuckets: [Int] = [primaryBucket]
        for idx in ranked.dropFirst() {
            let weight = bucketWeight[idx]
            guard weight >= minRelativeToPrimary, weight >= minShareOfTotal else {
                continue
            }
            let wellSeparated = chosenBuckets.allSatisfy { existing in
                circularBucketDistance(idx, existing, total: bucketCount) >= 2
            }
            if wellSeparated {
                chosenBuckets.append(idx)
                if chosenBuckets.count == 3 { break }
            }
        }

        let extractedHues: [(h: Double, s: Double)] = chosenBuckets.map { idx in
            let w = max(bucketWeight[idx], 1e-6)
            let avgR = bucketR[idx] / w
            let avgG = bucketG[idx] / w
            let avgB = bucketB[idx] / w
            let (h, s, _) = rgbToHSB(r: avgR, g: avgG, b: avgB)
            return (h: h, s: s)
        }

        let finalHues: [(h: Double, s: Double)]
        switch extractedHues.count {
        case 1:
            // 単色寄りジャケット: +45°/+90° で別色を捏造せず、主色中心の同系3ゾーンにする
            let primary = extractedHues[0]
            let shift = 12.0 / 360.0
            finalHues = [
                (h: wrapHue(primary.h - shift), s: primary.s * 0.94),
                primary,
                (h: wrapHue(primary.h + shift), s: min(1.0, primary.s * 1.04)),
            ]
        case 2:
            // 2色ジャケット: 補色寄り(>=135°)で中点が無関係な色になる場合は主色の微調整バリエーション、
            // それ以外は円環上の短い弧の中点で自然に繋ぐ
            let first = extractedHues[0]
            let second = extractedHues[1]
            let dist = circularHueDistance(first.h, second.h)
            if dist < 135.0 / 360.0 {
                let midHue = circularHueMidpoint(first.h, second.h)
                let midSat = (first.s + second.s) * 0.5
                finalHues = [first, (h: midHue, s: midSat), second]
            } else {
                let subtle = (h: wrapHue(first.h + 10.0 / 360.0), s: first.s * 0.90)
                finalHues = [first, subtle, second]
            }
        default:
            finalHues = Array(extractedHues.prefix(3))
        }

        guard finalHues.count >= 3 else {
            return neutralZones
        }

        return (
            boostToLinearNeon(hue: finalHues[0].h, saturation: finalHues[0].s),
            boostToLinearNeon(hue: finalHues[1].h, saturation: finalHues[1].s),
            boostToLinearNeon(hue: finalHues[2].h, saturation: finalHues[2].s)
        )
    }

    /// リニア HDR ネオン原色を sRGB 表現へ変換する（Jフック反射・ジャケットリム用）。
    static func linearToSRGB(_ linear: SIMD3<Float>) -> (r: Double, g: Double, b: Double) {
        let invGamma = 1.0 / 2.2
        let r = pow(max(0.0, min(1.0, Double(linear.x))), invGamma)
        let g = pow(max(0.0, min(1.0, Double(linear.y))), invGamma)
        let b = pow(max(0.0, min(1.0, Double(linear.z))), invGamma)
        return (r: r, g: g, b: b)
    }

    /// HSB 色相を AgX Filmic 向けリニア HDR ネオン色へ変換する。
    /// 低〜中彩度色を一律に極端な原色へ押し上げず、パステルや茶・ウォーム系の印象を保ちつつ光らせる。
    private static func boostToLinearNeon(hue: Double, saturation: Double) -> SIMD3<Float> {
        let clampedSat = min(1.0, max(0.0, saturation))
        let boostedSat = min(0.98, max(0.32, 0.26 + clampedSat * 0.78))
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
        let diff = abs(wrapHue(a) - wrapHue(b))
        return min(diff, 1.0 - diff)
    }

    private static func circularHueMidpoint(_ a: Double, _ b: Double) -> Double {
        let aW = wrapHue(a)
        let bW = wrapHue(b)
        var delta = bW - aW
        if delta > 0.5 {
            delta -= 1.0
        } else if delta < -0.5 {
            delta += 1.0
        }
        return wrapHue(aW + delta * 0.5)
    }

    private static func wrapHue(_ h: Double) -> Double {
        let rem = h.truncatingRemainder(dividingBy: 1.0)
        return rem < 0.0 ? rem + 1.0 : rem
    }

    static func rgbToHSB(r: Double, g: Double, b: Double) -> (h: Double, s: Double, b: Double) {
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

// MARK: - Artwork Resolution Priority

/// Now Playing ネオンのアートワーク取得計画。
enum PegboardArtworkPlan: Equatable {
    /// アルバム再生時: 全曲同一ジャケットのため entry キャッシュ・ローカル画像を最優先する
    case albumFirst(entryKey: String?, trackURL: URL?, fallbackURL: URL?)
    /// プレイリスト再生時・未一致トラック時: 曲固有 URL を最優先し、失敗時のみエントリへフォールバックする
    case trackURLFirst(trackURL: URL, fallbackEntryKey: String?, fallbackURL: URL?)
    /// 曲固有 URL が無い場合のエントリフォールバック（ローカル画像 / entry.artworkURL）
    case entryFallback(entryKey: String?, fallbackURL: URL?)
    /// 取得可能なソースなし
    case none
}

/// 再生中トラックと一致エントリの種別からアートワーク取得優先度を決定する純ロジック。
enum PegboardArtworkResolver {

    /// 候補 URL 群から最初の取得可能な http/https URL を返す。
    static func firstFetchableHTTPURL(from candidates: [URL?]) -> URL? {
        for candidate in candidates {
            guard let url = candidate,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http"
            else { continue }
            return url
        }
        return nil
    }

    /// 再生ソースを考慮して、曲固有の取得可能 http/https URL を返す。
    /// `inAppArtworkURL` はアプリ内 Apple Music 再生時(`.appleMusicInApp`)のみ参照し、
    /// 一時停止中の Apple Music アートワークが外部 Music.app / Spotify 等へ混入するのを防ぐ。
    static func resolveTrackArtworkURL(
        source: NowPlayingSource,
        trackArtworkURL: URL?,
        inAppArtworkURL: URL?
    ) -> URL? {
        let scopedInAppURL = (source == .appleMusicInApp) ? inAppArtworkURL : nil
        return firstFetchableHTTPURL(from: [trackArtworkURL, scopedInAppURL])
    }

    /// 曲固有 URL と一致エントリ種別から取得計画を決定する。
    /// - `matchedEntryKind == .album` はアルバム内全曲が同一ジャケットなのでローカル/entryキャッシュ優先。
    /// - `matchedEntryKind == .playlist` や `nil` では曲固有 URL がある限り必ず曲 URL を最優先にする。
    static func resolve(
        matchedEntryKind: MediaEntry.Kind?,
        entryID: String?,
        trackArtworkURL: URL?,
        entryArtworkURL: URL?,
        hasMatchedEntry: Bool
    ) -> PegboardArtworkPlan {
        let validTrackURL = firstFetchableHTTPURL(from: [trackArtworkURL])
        let validEntryURL = firstFetchableHTTPURL(from: [entryArtworkURL])
        let entryKey = entryID.flatMap { $0.isEmpty ? nil : "entry:\($0)" }

        if matchedEntryKind == .album {
            guard hasMatchedEntry || validTrackURL != nil || validEntryURL != nil else {
                return .none
            }
            return .albumFirst(
                entryKey: entryKey,
                trackURL: validTrackURL,
                fallbackURL: validEntryURL
            )
        }

        if let trackURL = validTrackURL {
            return .trackURLFirst(
                trackURL: trackURL,
                fallbackEntryKey: entryKey,
                fallbackURL: validEntryURL
            )
        }

        if hasMatchedEntry || validEntryURL != nil {
            return .entryFallback(
                entryKey: entryKey,
                fallbackURL: validEntryURL
            )
        }

        return .none
    }
}

// MARK: - Pending Seed Flicker Guard

/// タップ直後のシード反映後に届く旧曲通知によるチラつきを抑止する純ステートマシン。
struct PegboardPendingSeedGuard: Equatable {
    enum Decision: Equatable {
        case allow
        case suppressStale(pendingEntryID: String)
    }

    private(set) var entryID: String?
    private(set) var expiresAt: Date?

    mutating func arm(entryID: String, now: Date, ttl: TimeInterval = 3.5) {
        guard !entryID.isEmpty else { return }
        self.entryID = entryID
        self.expiresAt = now.addingTimeInterval(ttl)
    }

    mutating func clear() {
        entryID = nil
        expiresAt = nil
    }

    /// 指定した entryID が現在ペンディング中のシードと一致する場合のみ解除して true を返す。
    @discardableResult
    mutating func clearIfMatching(entryID: String) -> Bool {
        guard self.entryID == entryID else { return false }
        clear()
        return true
    }

    /// 観測された再生通知を反映すべきか判定する。
    /// - 停止(`hasTrack == false`)、期限切れ、またはシード先と一致したらガードを解除して許可。
    /// - 期限内に別エントリ（または未一致旧曲）の通知が来たら抑止する。
    mutating func evaluate(
        observedEntryID: String?,
        hasTrack: Bool,
        now: Date
    ) -> Decision {
        if !hasTrack {
            clear()
            return .allow
        }
        guard let pendingID = entryID, let expiresAt else {
            return .allow
        }
        if now >= expiresAt {
            clear()
            return .allow
        }
        if observedEntryID == pendingID {
            clear()
            return .allow
        }
        return .suppressStale(pendingEntryID: pendingID)
    }
}
