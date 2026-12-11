//
//  ClotheslineShelfPlugin.swift
//  Sleeves
//
//  プラグイン「ブリーズ・クローズライン」(構造系、shelfStyle=.clothesline)。
//  壁バックドロップを抑止した完全透過のデスクトップ空間に、カテナリー曲線で
//  たわむ物干しロープを張り、各レコードを2個の洗濯バサミで吊り下げる。
//  空きスロットには小さな空の洗濯バサミが2個ロープにぶら下がったまま残り、
//  風が吹く(=breeze > 0)と空きピンもレコードジャケットもやさしく揺れる。
//  再生中のレコードは少し活発に揺れる。
//
//  座標はすべて「padding適用済みグリッドの左上原点」
//  (=ShelfStructureContextの定義するフレーム)で計算する。
//  ClotheslineGeometryをslotContentOffset / shelfBackdrop / shelfOverlayの
//  3箇所で共有し、ロープ・洗濯バサミ・ジャケット上端をサブピクセル精度で一致させる。
//

import AppKit
import Combine
import SwiftUI
import os

struct ClotheslineShelfPlugin: ShelfPlugin {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "Plugins")

    /// パラメータID。PluginState.valuesの永続化キーになるので
    /// 一度決めたら変更しない(変えると保存済みの値が効かなくなる)
    private enum Param {
        static let pins = "clothesline-pins"
        static let rope = "clothesline-rope"
        static let breeze = "clothesline-breeze"
        static let wave = "clothesline-wave"
        static let sag = "clothesline-sag"
    }

    /// 洗濯バサミの素材スタイル。rawValueは永続化値なので変更しない
    enum PinStyle: String, CaseIterable, PluginOption {
        case wood = "wood"
        case pastel = "pastel"
        case brass = "brass"

        var label: String {
            switch self {
            case .wood:   return "Natural Wood"
            case .pastel: return "Retro Plastic"
            case .brass:  return "Brushed Brass"
            }
        }

        var icon: PluginParameterSpec.Options.Choice.Icon? {
            switch self {
            case .wood:
                return .color(red: 0.82, green: 0.65, blue: 0.43)
            case .pastel:
                return .color(red: 0.94, green: 0.52, blue: 0.51)
            case .brass:
                return .color(red: 0.78, green: 0.63, blue: 0.30)
            }
        }
    }

    /// ロープの素材スタイル。rawValueは永続化値なので変更しない
    enum RopeStyle: String, CaseIterable, PluginOption {
        case hemp = "hemp"
        case white = "white"
        case wire = "wire"

        var label: String {
            switch self {
            case .hemp:  return "Hemp Twine"
            case .white: return "White Cord"
            case .wire:  return "Steel Wire"
            }
        }

        var icon: PluginParameterSpec.Options.Choice.Icon? {
            switch self {
            case .hemp:
                return .color(red: 0.72, green: 0.58, blue: 0.40)
            case .white:
                return .color(red: 0.94, green: 0.93, blue: 0.90)
            case .wire:
                return .color(red: 0.62, green: 0.66, blue: 0.70)
            }
        }
    }

    /// ロープ・洗濯バサミ・スロットオフセットの共通幾何モデル。
    /// slotContentOffset / shelfBackdrop / shelfOverlayのすべてが
    /// この純粋計算を共有し、ジャケット上端とロープ/ピンの一致を保証する
    struct ClotheslineGeometry {
        static let anchorInset: CGFloat = 8
        static let maxSagAtFull: CGFloat = 14
        static let ropeBaselineOffset: CGFloat = -2
        static let leftPinRatio: CGFloat = 0.22
        static let rightPinRatio: CGFloat = 0.78

        let cols: Int
        let rows: Int
        let cellSize: CGFloat
        let columnSpacing: CGFloat
        let rowSpacing: CGFloat
        let edgePadding: CGFloat
        let topPadding: CGFloat
        let bottomPadding: CGFloat
        let canvasWidth: CGFloat
        let leftX: CGFloat
        let rightX: CGFloat
        let maxSag: CGFloat

        init(context: ShelfStructureContext, sag: Double) {
            let clampedCols = max(1, context.gridColumns)
            let clampedRows = max(1, context.gridRows)
            let clampedSag = min(1.0, max(0.0, sag))
            let width = CGFloat(clampedCols) * context.cellSize
                + CGFloat(clampedCols - 1) * context.columnSpacing
                + context.edgePadding * 2

            self.cols = clampedCols
            self.rows = clampedRows
            self.cellSize = context.cellSize
            self.columnSpacing = context.columnSpacing
            self.rowSpacing = context.rowSpacing
            self.edgePadding = context.edgePadding
            self.topPadding = context.topPadding
            self.bottomPadding = context.bottomPadding
            self.canvasWidth = width
            self.leftX = Self.anchorInset
            self.rightX = max(Self.anchorInset + 1, width - Self.anchorInset)
            self.maxSag = CGFloat(clampedSag) * Self.maxSagAtFull
        }

        /// 任意のX座標におけるカテナリー近似たわみ量(pt)。
        /// 両端アンカーで0、水平中央でmaxSag。常に >= 0
        func sagY(atX x: CGFloat) -> CGFloat {
            let span = max(1, rightX - leftX)
            let u = min(1, max(0, (x - leftX) / span))
            return 4 * u * (1 - u) * maxSag
        }

        /// 任意のX座標におけるロープ接線角度(ラジアン)
        func ropeTangentAngle(atX x: CGFloat) -> CGFloat {
            let span = max(1, rightX - leftX)
            let u = min(1, max(0, (x - leftX) / span))
            let dydx = 4 * (1 - 2 * u) * maxSag / span
            return atan(dydx)
        }

        /// 列colのセル左端X座標
        func slotLeft(col: Int) -> CGFloat {
            edgePadding + CGFloat(col) * (cellSize + columnSpacing)
        }

        /// 列colのセル水平中心X座標
        func slotCenterX(col: Int) -> CGFloat {
            slotLeft(col: col) + cellSize / 2
        }

        /// 行rowのアンカー基準Y座標
        func rowBaseY(row: Int) -> CGFloat {
            topPadding + CGFloat(row) * (cellSize + rowSpacing) + Self.ropeBaselineOffset
        }

        /// 行row・任意X座標におけるロープ中心Y座標
        func ropeY(row: Int, x: CGFloat) -> CGFloat {
            rowBaseY(row: row) + sagY(atX: x)
        }

        /// 行rowのロープカテナリー曲線Path(2次ベジェは放物線sagYと厳密一致する)
        func ropePath(row: Int) -> Path {
            let baseY = rowBaseY(row: row)
            let midX = (leftX + rightX) / 2
            var path = Path()
            path.move(to: CGPoint(x: leftX, y: baseY))
            path.addQuadCurve(
                to: CGPoint(x: rightX, y: baseY),
                control: CGPoint(x: midX, y: baseY + 2 * maxSag)
            )
            return path
        }

        /// 列colの左右2個の洗濯バサミX座標
        func pinPositionsX(col: Int) -> (left: CGFloat, right: CGFloat) {
            let left = slotLeft(col: col)
            return (
                left: left + cellSize * Self.leftPinRatio,
                right: left + cellSize * Self.rightPinRatio
            )
        }

        /// スロットの垂直たわみオフセット(常にdy >= 0)
        func slotContentOffset(slot: Int) -> CGSize {
            guard slot >= 0 else { return .zero }
            let col = slot % cols
            return CGSize(width: 0, height: sagY(atX: slotCenterX(col: col)))
        }
    }

    /// 決定論的・非周期 2D 空間風場と個別クロス波形計算(純粋関数)
    struct ClotheslineBreezeWave {
        /// Metal シェーダの Float 時刻精度を保つためのプロセス起動基準時刻
        static let referenceEpoch: TimeInterval = Date.timeIntervalSinceReferenceDate

        struct SwayAngles {
            /// X軸まわりの前後フラッター角(度、anchor: .top)
            let pitch: Double
            /// Z軸まわりの左右振り子ロール角(度、正=下端が右 +X へ振れる)
            let roll: Double
        }

        /// 2D 空間風場の局所サンプル結果
        struct LocalWindSample {
            /// 凪(0.04〜0.14)〜うねり(0.4〜0.85)〜突風(1.0〜1.5)の間欠的な局所風強度
            let localWind: Double
            /// 緩やかに漂う水平風向き (-0.95...+0.95、正=左→右、負=右→左)
            let windDirX: Double
            /// 突風時の布の張り・鮮鋭さ係数
            let gustIntensity: Double
            /// 強風ピーク時のみ立ち上がる裾の高周波フラッター量 (0...1)
            let flutterAmt: Double
        }

        /// スロット固有の布特性（全セル同期を防ぐための決定論的個体差）
        struct SlotProfile {
            let speedScale: Double    // [0.72, 1.32]
            let freqScale: Double     // [0.80, 1.24]
            let suppleness: Double    // [0.78, 1.22]
            let phase1: Double        // [0, 2π]
            let phase2: Double        // [0, 2π] (phase1 と独立)
            let phaseRoll: Double     // [0, 2π] (phase1/phase2 と独立)
            let responseLag: Double   // [-0.22, +0.22] 秒
            let warpFreq: Double      // [0.28, 0.42]
            let warpOffset: Double
            let warpSeed: UInt64
        }

        // MARK: 非周期 1D / 2D クインティック Value Noise & fBm

        private enum NoiseSeed {
            static let windDir: UInt64    = 0x1029384756ABCDEF
            static let macroSwell: UInt64 = 0x3141592653589793
            static let frontLR: UInt64    = 0x2718281828459045
            static let frontRL: UInt64    = 0x1618033988749895
            static let frontB: UInt64     = 0x0577215664901532
            static let localEddy: UInt64  = 0x4669201609102990
            static let warpBase: UInt64   = 0x7F4A7C159E3779B9
        }

        @inline(__always)
        private static func splitMix64(_ x: UInt64) -> UInt64 {
            var z = x &+ 0x9E3779B97F4A7C15
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        @inline(__always)
        private static func latticeHash1D(_ ix: Int64, seed: UInt64) -> Double {
            let h = splitMix64(UInt64(bitPattern: ix) ^ seed)
            return Double(h >> 11) * (1.0 / Double(UInt64(1) << 53))
        }

        @inline(__always)
        private static func latticeHash2D(_ ix: Int64, _ iy: Int64, seed: UInt64) -> Double {
            let hx = splitMix64(UInt64(bitPattern: ix) ^ seed)
            let hy = splitMix64(UInt64(bitPattern: iy) ^ (seed &* 0x9E3779B97F4A7C15))
            let h = splitMix64(hx ^ (hy &+ 0xD6E8FEB86659FD93))
            return Double(h >> 11) * (1.0 / Double(UInt64(1) << 53))
        }

        @inline(__always)
        private static func quinticFade(_ u: Double) -> Double {
            u * u * u * (u * (u * 6.0 - 15.0) + 10.0)
        }

        @inline(__always)
        private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
            let t = min(1.0, max(0.0, (x - edge0) / max(1e-9, edge1 - edge0)))
            return t * t * (3.0 - 2.0 * t)
        }

        /// 1D クインティック Value Noise ([0, 1])。最大微係数 |dv/dx| <= 1.875 を厳密保証する。
        static func vnoise1D(_ x: Double, seed: UInt64) -> Double {
            let fl = floor(x)
            let i = Int64(fl)
            let u = quinticFade(x - fl)
            let a = latticeHash1D(i, seed: seed)
            let b = latticeHash1D(i &+ 1, seed: seed)
            return a + (b - a) * u
        }

        /// 2D クインティック Value Noise ([0, 1])。
        static func vnoise2D(_ x: Double, _ y: Double, seed: UInt64) -> Double {
            let flX = floor(x)
            let flY = floor(y)
            let ix = Int64(flX)
            let iy = Int64(flY)
            let ux = quinticFade(x - flX)
            let uy = quinticFade(y - flY)
            let a = latticeHash2D(ix, iy, seed: seed)
            let b = latticeHash2D(ix &+ 1, iy, seed: seed)
            let c = latticeHash2D(ix, iy &+ 1, seed: seed)
            let d = latticeHash2D(ix &+ 1, iy &+ 1, seed: seed)
            let ab = a + (b - a) * ux
            let cd = c + (d - c) * ux
            return ab + (cd - ab) * uy
        }

        /// 2オクターブ 1D fBm ([0, 1])。非整数ラクナリティで格子同期を避ける。
        static func fbm1D(_ x: Double, seed: UInt64) -> Double {
            let n0 = vnoise1D(x, seed: seed)
            let n1 = vnoise1D(x * 2.07 + 13.7, seed: seed ^ 0xA5A5A5A5A5A5A5A5)
            return (n0 + 0.45 * n1) / 1.45
        }

        /// 2オクターブ 2D fBm ([0, 1])。
        static func fbm2D(_ x: Double, _ y: Double, seed: UInt64) -> Double {
            let n0 = vnoise2D(x, y, seed: seed)
            let n1 = vnoise2D(x * 2.03 + 11.3, y * 2.03 + 29.1, seed: seed ^ 0x5A5A5A5A5A5A5A5A)
            return (n0 + 0.45 * n1) / 1.45
        }

        // MARK: 2D 空間風場 & スロット個体差

        /// 約10〜18秒スケールで緩やかに漂うグローバル水平風向き (-0.95...+0.95)。
        static func windDirX(at t: Double) -> Double {
            let n = fbm1D(t * 0.085 + 7.31, seed: NoiseSeed.windDir)
            return 0.95 * tanh((n - 0.5) * 3.8)
        }

        @inline(__always)
        private static func slotResponseLag(cellIndex: Int) -> Double {
            (ClotheslineShelfPlugin.hash01(Double(max(0, cellIndex)), salt: 89.3) - 0.5) * 0.44
        }

        /// セルインデックスから決定論的な布個体差プロファイルを導出する。
        static func slotProfile(cellIndex: Int) -> SlotProfile {
            let safeIdx = max(0, cellIndex)
            let idx = Double(safeIdx)
            let twoPi = 2.0 * Double.pi
            return SlotProfile(
                speedScale: 0.72 + 0.60 * ClotheslineShelfPlugin.hash01(idx, salt: 11.7),
                freqScale: 0.80 + 0.44 * ClotheslineShelfPlugin.hash01(idx, salt: 23.3),
                suppleness: 0.78 + 0.44 * ClotheslineShelfPlugin.hash01(idx, salt: 37.9),
                phase1: ClotheslineShelfPlugin.hash01(idx, salt: 19.3) * twoPi,
                phase2: ClotheslineShelfPlugin.hash01(idx, salt: 61.7) * twoPi,
                phaseRoll: ClotheslineShelfPlugin.hash01(idx, salt: 79.1) * twoPi,
                responseLag: slotResponseLag(cellIndex: safeIdx),
                warpFreq: 0.28 + 0.14 * ClotheslineShelfPlugin.hash01(idx, salt: 97.1),
                warpOffset: ClotheslineShelfPlugin.hash01(idx, salt: 103.7) * 29.0,
                warpSeed: splitMix64(UInt64(safeIdx) ^ NoiseSeed.warpBase)
            )
        }

        /// 厳密単調増加が数学的に保証されたワープ済み波時刻。
        /// |dvnoise1D/ds| <= 1.875 のため、warpAmp * warpFreq * 1.875 = 0.48 * baseRate < 0.55 * baseRate
        /// となり、微分値 d(warpedTime)/dt >= 0.52 * baseRate > 0 で逆行・停止が絶対に起こらない。
        static func warpedTime(
            time t: Double,
            profile: SlotProfile,
            isPlaying: Bool
        ) -> Double {
            let baseRate = profile.speedScale * (isPlaying ? 1.18 : 1.0)
            let warpAmp = (baseRate * 0.48) / (profile.warpFreq * 1.875)
            let warpNoise = vnoise1D(t * profile.warpFreq + profile.warpOffset, seed: profile.warpSeed) - 0.5
            return t * baseRate + warpAmp * warpNoise
        }

        /// (col, row) 上の 2D 進行突風前線 + 交差そよ風 + スロット局所渦から
        /// 凪・うねり・突風の間欠的な局所風をサンプルする。
        static func sampleLocalWind(
            time t: Double,
            col: Int,
            row: Int,
            cellIndex: Int,
            profile: SlotProfile? = nil,
            breeze: Double,
            isPlaying: Bool
        ) -> LocalWindSample {
            let b = min(1.0, max(0.0, breeze))
            let globalDirX = windDirX(at: t)
            guard b > 0.001 else {
                return LocalWindSample(
                    localWind: 0.0,
                    windDirX: globalDirX,
                    gustIntensity: 1.0,
                    flutterAmt: 0.0
                )
            }

            let safeIdx = max(0, cellIndex)
            let idx = Double(safeIdx)
            let responseLag = profile?.responseLag ?? slotResponseLag(cellIndex: safeIdx)
            let ts = t + responseLag
            let sx = Double(col)
            let sy = Double(row)

            // 風向き切替で dirX * t の速度暴走を起こさないよう、左右進行前線を滑らかに重み合成する
            let wLR = 0.5 + 0.5 * globalDirX
            let blendNorm = pow(wLR * wLR + (1.0 - wLR) * (1.0 - wLR), 0.35)

            // 棚全体のゆったりした凪/うねりリズム
            let macroC = fbm2D(
                sx * 0.18 - ts * 0.14 + 3.1,
                sy * 0.22 - ts * 0.10 + 9.7,
                seed: NoiseSeed.macroSwell
            ) - 0.5

            // 主突風前線 (frontA): 隣接列で ~0.85s、隣接行で ~1.05s の自然な到達遅延
            let frontLR = fbm2D(
                sx * 0.46 - ts * 0.52,
                sy * 0.38 - ts * 0.34,
                seed: NoiseSeed.frontLR
            ) - 0.5
            let frontRL = fbm2D(
                sx * 0.46 + ts * 0.52 + 31.7,
                sy * 0.38 - ts * 0.31 + 17.3,
                seed: NoiseSeed.frontRL
            ) - 0.5
            let frontAC = (wLR * frontLR + (1.0 - wLR) * frontRL) / blendNorm

            // 副交差ブリーズ (frontB): 別方向・細かいスケールで隅や段ごとに散発的なそよ風を運ぶ
            let frontBC = fbm2D(
                sx * 0.78 + ts * 0.36 + 41.2,
                sy * 0.72 + ts * 0.43 + 19.8,
                seed: NoiseSeed.frontB
            ) - 0.5

            // スロット固有の局所渦 (localEddy): 同じ突風内でも隣同士の完全同期を防ぐ
            let eddyC = fbm1D(
                ts * 0.58 + idx * 23.17 + 5.1,
                seed: NoiseSeed.localEddy
            ) - 0.5

            // 重み合成 + tanh でハードクリップなしに (0, 1) へ滑らか写像
            let combined = 0.20 * macroC + 0.36 * frontAC + 0.22 * frontBC + 0.22 * eddyC
            let u = 0.5 + 0.5 * tanh(combined * 7.8)

            // Weibull 風の間欠シェイピング:
            // breeze=0.45 では 0.06〜0.14 の静かな凪 → 0.4〜0.85 のうねり → 1.0〜1.36 の突風
            // breeze=0.8〜1.0 では凪が浅く短くなり (0.18〜0.35)、突風が 1.1〜1.54 へ伸びる
            let lullThreshold = 0.20 * (1.0 - 0.65 * b)
            let activeU = smoothstep(lullThreshold, 0.96, u)
            let gamma = 1.85 - 0.50 * b
            let gustCurve = pow(activeU, gamma)

            let lullBase = 0.035 + 0.215 * pow(b, 1.45)
            let calmBreath = lullBase * (0.52 + 0.28 * b + 0.20 * u)
            let gustPeak = 1.22 + 0.32 * b
            var localWind = calmBreath + (gustPeak - calmBreath) * gustCurve

            if isPlaying {
                localWind = localWind * 1.35 + 0.11 * pow(b, 0.65)
            }

            // 局所渦によるわずかな風向きゆらぎを加えつつ [-0.95, +0.95] に収める
            let localDirX = min(0.95, max(-0.95, globalDirX + eddyC * 0.28))
            let gustIntensity = 0.82 + 0.36 * min(1.0, max(0.0, localWind / 1.25))
            let flutterAmt = smoothstep(0.45, 1.15, localWind)

            return LocalWindSample(
                localWind: localWind,
                windDirX: localDirX,
                gustIntensity: gustIntensity,
                flutterAmt: flutterAmt
            )
        }

        /// スナップショット用の決定論的な静止波時刻(セルごとに異なる自然な膨らみ位相)
        static func snapshotTime(cellIndex: Int) -> Double {
            1.7 + ClotheslineShelfPlugin.hash01(Double(cellIndex), salt: 53.9) * 4.8
        }

        /// 3D クロス波打ちシェーダ用のフレームパラメータを算出する。
        /// `time` には referenceEpoch 基準の経過秒数または snapshotTime を渡す。
        static func clothWaveParams(
            time t: Double,
            cellIndex: Int,
            gridColumns: Int,
            gridRows: Int,
            breeze: Double,
            wave: Double,
            isPlaying: Bool,
            isSnapshot: Bool = false
        ) -> ClotheslineClothMetalRenderer.ClothFrameParams {
            let b = min(1.0, max(0.0, breeze))
            let w = min(1.0, max(0.0, wave))
            let safeCols = max(1, gridColumns)
            let safeIdx = max(0, cellIndex)
            let col = safeIdx % safeCols
            let row = safeIdx / safeCols

            let profile = slotProfile(cellIndex: safeIdx)
            var wind = sampleLocalWind(
                time: t,
                col: col,
                row: row,
                cellIndex: safeIdx,
                profile: profile,
                breeze: b,
                isPlaying: isPlaying
            )

            // スナップショット出力時は凪で全セルが平坦にならないよう心地よい最低風速を保証する
            if isSnapshot && b > 0.001 {
                let snapshotFloor = 0.48 + 0.42 * ClotheslineShelfPlugin.hash01(Double(safeIdx), salt: 71.3)
                if wind.localWind < snapshotFloor {
                    let lifted = snapshotFloor
                    wind = LocalWindSample(
                        localWind: lifted,
                        windDirX: wind.windDirX,
                        gustIntensity: 0.82 + 0.36 * min(1.0, lifted / 1.25),
                        flutterAmt: smoothstep(0.45, 1.15, lifted)
                    )
                }
            }

            let wt = warpedTime(time: t, profile: profile, isPlaying: isPlaying)
            let baseStrength = pow(b, 0.78) * pow(w, 0.85) * profile.suppleness
            let amplitude = baseStrength * wind.localWind
            let flutterAmt = wind.flutterAmt * (0.45 + 0.55 * w)

            let sway = computeSleeveSway(
                warpedTime: wt,
                profile: profile,
                wind: wind,
                breeze: b
            )
            let degToRad = Double.pi / 180.0

            // 40π = 2π / 0.05: exact common period of all MSL time multipliers (2.10, 3.05, 4.85, 3.25, 2.45, 3.95)
            let commonPeriod = 40.0 * Double.pi
            let wrapped = wt.truncatingRemainder(dividingBy: commonPeriod)
            let shaderTime = wrapped >= 0 ? wrapped : (wrapped + commonPeriod)

            return ClotheslineClothMetalRenderer.ClothFrameParams(
                time: Float(shaderTime),
                amplitude: Float(amplitude),
                phase: Float(profile.phase1),
                gust: Float(wind.gustIntensity),
                tiltPitchRad: Float(sway.pitch * degToRad * 0.65),
                tiltRollRad: Float(sway.roll * degToRad * 0.65),
                windDirX: Float(wind.windDirX),
                freqScale: Float(profile.freqScale),
                phase2: Float(profile.phase2),
                flutterAmt: Float(flutterAmt)
            )
        }

        /// スナップショット・未出現フレーム用の静的な微傾き(タイマー不要)
        static func staticRestingSway(cellIndex: Int, breeze: Double) -> SwayAngles {
            let b = min(1.0, max(0.0, breeze))
            guard b > 0.001 else { return SwayAngles(pitch: 0, roll: 0) }
            let hPitch = ClotheslineShelfPlugin.hash01(Double(cellIndex), salt: 17.3)
            let hRoll = ClotheslineShelfPlugin.hash01(Double(cellIndex), salt: 29.1)
            let pitch = (0.4 + hPitch * 1.4) * b
            let roll = (hRoll - 0.5) * 1.3 * b
            return SwayAngles(pitch: pitch, roll: roll)
        }

        /// 時刻tにおける剛体ジャケットの揺れ角 (Wave=0 および Metal クロス全体の傾斜)。
        /// クロス波打ちと同一の 2D 空間風場・スロット個体差・単調ワープ時刻を共有する。
        static func sleeveSway(
            time t: Double,
            cellIndex: Int,
            gridColumns: Int,
            gridRows: Int,
            breeze: Double,
            isPlaying: Bool
        ) -> SwayAngles {
            let b = min(1.0, max(0.0, breeze))
            guard b > 0.001 else { return SwayAngles(pitch: 0, roll: 0) }

            let safeCols = max(1, gridColumns)
            let safeIdx = max(0, cellIndex)
            let col = safeIdx % safeCols
            let row = safeIdx / safeCols

            let profile = slotProfile(cellIndex: safeIdx)
            let wind = sampleLocalWind(
                time: t,
                col: col,
                row: row,
                cellIndex: safeIdx,
                profile: profile,
                breeze: b,
                isPlaying: isPlaying
            )
            let wt = warpedTime(time: t, profile: profile, isPlaying: isPlaying)
            return computeSleeveSway(
                warpedTime: wt,
                profile: profile,
                wind: wind,
                breeze: b
            )
        }

        private static func computeSleeveSway(
            warpedTime wt: Double,
            profile: SlotProfile,
            wind: LocalWindSample,
            breeze b: Double
        ) -> SwayAngles {
            let bScale = pow(b, 0.80) * profile.suppleness
            let pitchWave = sin(wt * 1.45 + profile.phase1) * 0.65
                + sin(wt * 2.55 + profile.phase2) * 0.35
            let rollWave = sin(wt * 1.18 + profile.phaseRoll) * 0.68
                + sin(wt * 2.12 + profile.phase1) * 0.32

            let pitchBias = 1.35 * bScale * wind.localWind
            let pitchAmp = 6.2 * bScale * wind.localWind
            let rawPitch = pitchBias + pitchWave * pitchAmp

            let rollBias = wind.windDirX * 1.25 * bScale * wind.localWind
            let rollAmp = 1.45 * bScale * wind.localWind
            let rawRoll = rollBias + rollWave * rollAmp

            return SwayAngles(
                pitch: min(11.5, max(-11.5, rawPitch)),
                roll: min(4.2, max(-4.2, rawRoll))
            )
        }

        /// 空きスロットのぶら下がり洗濯バサミの振り子角(度)。
        /// 吊るされたレコードと同一の 2D 空間風場を参照し、突風前線が空きピンとレコードを連続して渡る。
        static func emptyPinSwingDegrees(
            time t: Double?,
            col: Int,
            row: Int,
            cols: Int,
            rows: Int,
            pinIndex: Int,
            breeze: Double
        ) -> Double {
            let safeCols = max(1, cols)
            let slot = row * safeCols + col
            let seed = Double(slot * 2 + pinIndex)
            let restingTilt = (ClotheslineShelfPlugin.hash01(seed, salt: 23.7) - 0.5) * 12.0
            let b = min(1.0, max(0.0, breeze))
            guard let t, b > 0.001 else { return restingTilt }

            let pinLag = pinIndex == 0 ? -0.07 : 0.07
            let wind = sampleLocalWind(
                time: t + pinLag,
                col: col,
                row: row,
                cellIndex: slot,
                breeze: b,
                isPlaying: false
            )

            let pinSpeed = 0.85 + 0.50 * ClotheslineShelfPlugin.hash01(seed, salt: 5.9)
            let pinWarpFreq = 0.34 + 0.16 * ClotheslineShelfPlugin.hash01(seed, salt: 11.3)
            let pinWarpAmp = (pinSpeed * 0.45) / (pinWarpFreq * 1.875)
            let pinSeed = splitMix64(UInt64(bitPattern: Int64(slot * 2 + pinIndex)) ^ 0xA24BAED4963EE407)
            let pinWarpOffset = ClotheslineShelfPlugin.hash01(seed, salt: 31.1) * 19.0
            let pinTime = t * pinSpeed
                + pinWarpAmp * (vnoise1D(t * pinWarpFreq + pinWarpOffset, seed: pinSeed) - 0.5)

            let ph1 = ClotheslineShelfPlugin.hash01(seed, salt: 14.7) * 2.0 * .pi
            let ph2 = ClotheslineShelfPlugin.hash01(seed, salt: 43.9) * 2.0 * .pi
            let wave = sin(pinTime * 2.55 + ph1) * 0.68 + sin(pinTime * 4.65 + ph2) * 0.32

            let bScale = pow(b, 0.82)
            // Canvas の Y下向き座標系では負角度が下端を右(+X)へ振るため windDirX を反転させる
            let directionalLean = -wind.windDirX * (6.5 * bScale * wind.localWind)
            let swingAmp = (5.5 + 6.5 * b) * bScale * wind.localWind
            return restingTilt + directionalLean + wave * swingAmp
        }
    }

    // MARK: - 定数・プラグイン定義

    private static let defaultPinStyle = PinStyle.wood
    private static let defaultRopeStyle = RopeStyle.hemp
    static let defaultBreeze: Double = 0.45
    static let defaultWave: Double = 0.70
    static let defaultSag: Double = 0.45

    private static let paddingInsetsValue: (edge: CGFloat, top: CGFloat, bottom: CGFloat) = (
        edge: 28, top: 34, bottom: 26
    )
    private static let spacingInsetValue: (column: CGFloat, row: CGFloat) = (
        column: 12, row: 32
    )

    let id = "clothesline-shelf"
    let displayName = "Clothesline"
    let category: ShelfPluginCategory = .shelf
    let defaultEnabled = true
    let shelfStyle: ShelfSettings.ShelfStyle? = .clothesline

    init() {
        Self.logger.info("plugin registered: clothesline-shelf ('Clothesline')")
    }

    var parameterSpecs: [PluginParameterSpec] {
        [
            .options(.init(
                id: Param.pins,
                label: "Clothespins",
                choices: PinStyle.allCases.map { .init($0) },
                defaultValue: Self.defaultPinStyle.rawValue
            )),
            .options(.init(
                id: Param.rope,
                label: "Rope Style",
                choices: RopeStyle.allCases.map { .init($0) },
                defaultValue: Self.defaultRopeStyle.rawValue
            )),
            .slider(.init(
                id: Param.breeze,
                label: "Breeze",
                range: 0...1,
                step: 0.05,
                defaultValue: Self.defaultBreeze
            )),
            .slider(.init(
                id: Param.wave,
                label: "Cloth Wave",
                range: 0...1,
                step: 0.05,
                defaultValue: Self.defaultWave
            )),
            .slider(.init(
                id: Param.sag,
                label: "Rope Sag",
                range: 0...1,
                step: 0.05,
                defaultValue: Self.defaultSag
            )),
        ]
    }

    // MARK: - 壁バックドロップ抑止 & 透かし色

    func suppressesWallBackdrop(context: ShelfStructureContext) -> Bool {
        true
    }

    func prefersDarkWatermark(context: ShelfStructureContext) -> Bool {
        false
    }

    // MARK: - (g)(h)(i) 余白・間隔・スロットたわみオフセット

    func shelfPaddingInsets(
        values: [String: PluginParameterValue]
    ) -> (edge: CGFloat, top: CGFloat, bottom: CGFloat) {
        Self.paddingInsetsValue
    }

    func shelfSpacingInset(
        values: [String: PluginParameterValue]
    ) -> (column: CGFloat, row: CGFloat) {
        Self.spacingInsetValue
    }

    func slotContentOffset(
        slot: Int,
        context: ShelfStructureContext
    ) -> CGSize {
        let sag = resolvedSag(values: context.values)
        let geo = ClotheslineGeometry(context: context, sag: sag)
        return geo.slotContentOffset(slot: slot)
    }

    // MARK: - (c) ジャケット面の風揺れ・クロス波打ち変形

    func transformJacketSurface(_ surface: AnyView, context: ShelfPluginContext) -> AnyView {
        let breeze = resolvedBreeze(values: context.values)
        // breeze == 0 はタイマーも Metal 処理も積まず入力をそのまま返す
        guard breeze > 0.001 else { return surface }

        let wave = resolvedWave(values: context.values)

        // wave == 0 は従来の剛体ボード風揺れへフォールバック
        if wave <= 0.001 {
            if context.isSnapshot {
                return Self.staticRigidSwayView(surface, cellIndex: context.cellIndex, breeze: breeze)
            }
            return AnyView(
                surface.modifier(
                    ClotheslineBreezeModifier(
                        cellIndex: context.cellIndex,
                        gridColumns: context.gridColumns,
                        gridRows: context.gridRows,
                        entry: context.entry,
                        breeze: breeze
                    )
                )
            )
        }

        // 共有スナップショット経路: PlaybackMonitor / TimelineView / VisibilityTracker を一切使わない純静的描画
        if context.isSnapshot {
            return AnyView(
                ClotheslineClothSnapshotView(
                    surface: surface,
                    cellSize: context.cellSize,
                    cellIndex: context.cellIndex,
                    gridColumns: context.gridColumns,
                    gridRows: context.gridRows,
                    hasArtwork: context.artwork != nil,
                    breeze: breeze,
                    wave: wave
                )
            )
        }

        // ロード中プレースホルダはベイクせずそのまま表示
        guard let artwork = context.artwork else {
            return surface
        }

        // Metal 利用不可時は剛体スウェイへフォールバック
        guard ClotheslineClothMetalRenderer.shared.isAvailable else {
            return AnyView(
                surface.modifier(
                    ClotheslineBreezeModifier(
                        cellIndex: context.cellIndex,
                        gridColumns: context.gridColumns,
                        gridRows: context.gridRows,
                        entry: context.entry,
                        breeze: breeze
                    )
                )
            )
        }

        let sourceKey = Self.clothSourceKey(
            entry: context.entry,
            artwork: artwork,
            cellSize: context.cellSize,
            cellIndex: context.cellIndex,
            gridColumns: context.gridColumns,
            gridRows: context.gridRows,
            settings: context.settings
        )
        return AnyView(
            ClotheslineClothWaveView(
                surface: surface,
                cellSize: context.cellSize,
                cellIndex: context.cellIndex,
                gridColumns: context.gridColumns,
                gridRows: context.gridRows,
                entry: context.entry,
                breeze: breeze,
                wave: wave,
                sourceKey: sourceKey
            )
        )
    }

    fileprivate static func staticRigidSwayView(
        _ surface: AnyView,
        cellIndex: Int,
        breeze: Double
    ) -> AnyView {
        let resting = ClotheslineBreezeWave.staticRestingSway(
            cellIndex: cellIndex,
            breeze: breeze
        )
        return AnyView(
            surface
                .rotation3DEffect(
                    .degrees(resting.pitch),
                    axis: (x: 1, y: 0, z: 0),
                    anchor: .top,
                    perspective: 0.45
                )
                .rotationEffect(
                    .degrees(-resting.roll),
                    anchor: .top
                )
        )
    }

    private static func clothSourceKey(
        entry: MediaEntry?,
        artwork: NSImage,
        cellSize: CGFloat,
        cellIndex: Int,
        gridColumns: Int,
        gridRows: Int,
        settings: ShelfSettings?
    ) -> String {
        let entryID = entry?.id ?? "none"
        let artID = ObjectIdentifier(artwork).hashValue
        let sizeQ = Int((cellSize * 2).rounded())
        let effects = jacketEffectFingerprint(settings: settings)
        return "\(entryID)#a\(artID)#w\(sizeQ)#i\(cellIndex)#g\(gridColumns)x\(gridRows)#e\(effects)"
    }

    /// ジャケット表面(SunFade/Yellowing/EdgeWear/RingWear/Scuffs/SleeveGloss等)に
    /// 影響するプラグイン設定だけの決定論的フィンガープリント。
    /// クローズライン自身のスライダーや壁・背景設定の変更ではベイクし直さない。
    private static func jacketEffectFingerprint(settings: ShelfSettings?) -> String {
        guard let settings else { return "default" }
        let ignored: Set<String> = [
            "clothesline-shelf",
            "wall",
            "ambient-light",
            "lean-depth",
            "store-shelf",
            "ledge-shelf",
            "rack-shelf",
            "pegboard-shelf",
            "modular-rack",
            "slat-wall",
        ]
        let relevant = settings.plugins
            .filter { !ignored.contains($0.key) }
            .sorted { $0.key < $1.key }
        if relevant.isEmpty { return "none" }
        return relevant.map { key, state in
            let vals = state.values
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value.displayString)" }
                .joined(separator: ",")
            return "\(key):\(state.enabled ? 1 : 0){\(vals)}"
        }.joined(separator: ";")
    }

    // MARK: - (d) 吊り下げジャケットの浮遊影

    func transformCell(_ cell: AnyView, context: ShelfPluginContext) -> AnyView {
        AnyView(
            cell.shadow(color: .black.opacity(0.26), radius: 9, x: 0, y: 5)
        )
    }

    // MARK: - (e) グリッド背面(カテナリーロープ + アイフック + 占有ピンの後顎)

    func shelfBackdrop(context: ShelfStructureContext) -> AnyView? {
        let pinStyle = resolvedPinStyle(values: context.values)
        let ropeStyle = resolvedRopeStyle(values: context.values)
        let breeze = resolvedBreeze(values: context.values)
        let wave = resolvedWave(values: context.values)
        let sag = resolvedSag(values: context.values)
        logAppliedOnce(
            pinStyle: pinStyle,
            ropeStyle: ropeStyle,
            breeze: breeze,
            wave: wave,
            sag: sag,
            columns: context.gridColumns,
            rows: context.gridRows
        )

        return AnyView(
            Canvas { gc, size in
                guard size.width > 0, size.height > 0, context.cellSize > 0 else { return }
                let geo = ClotheslineGeometry(context: context, sag: sag)

                // 占有スロットの洗濯バサミ後顎(ジャケット背面に覗く厚み)
                for row in 0..<geo.rows {
                    for col in 0..<geo.cols {
                        let slot = row * geo.cols + col
                        guard context.isSlotOccupied(slot) else { continue }
                        let xs = geo.pinPositionsX(col: col)
                        let anchors = [xs.left, xs.right]
                        for (pinIndex, pinX) in anchors.enumerated() {
                            let pinY = geo.ropeY(row: row, x: pinX)
                            let tilt = Self.occupiedPinAngleDegrees(
                                geo: geo,
                                slot: slot,
                                pinIndex: pinIndex,
                                x: pinX
                            )
                            Self.paintBackPinJaw(
                                gc,
                                at: CGPoint(x: pinX, y: pinY),
                                angleDegrees: tilt,
                                style: pinStyle,
                                col: col,
                                row: row
                            )
                        }
                    }
                }

                // 各段のロープ本体と左右アイフック留め具
                for row in 0..<geo.rows {
                    Self.paintRope(gc, geo: geo, row: row, style: ropeStyle)
                    let baseY = geo.rowBaseY(row: row)
                    Self.paintEyeHook(
                        gc,
                        anchorPoint: CGPoint(x: geo.leftX, y: baseY),
                        isLeft: true,
                        ropeStyle: ropeStyle
                    )
                    Self.paintEyeHook(
                        gc,
                        anchorPoint: CGPoint(x: geo.rightX, y: baseY),
                        isLeft: false,
                        ropeStyle: ropeStyle
                    )
                }
            }
            .allowsHitTesting(false)
        )
    }

    // MARK: - (f) グリッド前面(洗濯バサミ + 空きスロットの揺れるピン)

    func shelfOverlay(context: ShelfStructureContext) -> AnyView? {
        let pinStyle = resolvedPinStyle(values: context.values)
        let breeze = resolvedBreeze(values: context.values)
        let sag = resolvedSag(values: context.values)
        let totalSlots = max(1, context.gridColumns) * max(1, context.gridRows)
        let hasEmptySlots = (0..<totalSlots).contains { !context.isSlotOccupied($0) }
        if context.isSnapshot || breeze <= 0.001 || !hasEmptySlots {
            return AnyView(
                ClotheslinePinsCanvas(
                    context: context,
                    pinStyle: pinStyle,
                    sag: sag,
                    breeze: breeze,
                    time: nil
                )
            )
        }
        return AnyView(
            ClotheslineOverlayView(
                context: context,
                pinStyle: pinStyle,
                breeze: breeze,
                sag: sag
            )
            .allowsHitTesting(false)
        )
    }

    // MARK: - ロープ & 金具描画

    private static func paintRope(
        _ gc: GraphicsContext,
        geo: ClotheslineGeometry,
        row: Int,
        style: RopeStyle
    ) {
        let ropePath = geo.ropePath(row: row)

        switch style {
        case .hemp:
            // 柔らかな落ち影
            var shadowCtx = gc
            shadowCtx.translateBy(x: 0, y: 2.2)
            shadowCtx.stroke(
                ropePath,
                with: .color(.black.opacity(0.24)),
                style: StrokeStyle(lineWidth: 4.2, lineCap: .round)
            )
            // 麻縄ベース
            gc.stroke(
                ropePath,
                with: .color(Color(red: 0.67, green: 0.53, blue: 0.35)),
                style: StrokeStyle(lineWidth: 3.1, lineCap: .round)
            )
            // 下縁の陰影
            var underCtx = gc
            underCtx.translateBy(x: 0, y: 0.75)
            underCtx.stroke(
                ropePath,
                with: .color(Color(red: 0.37, green: 0.27, blue: 0.15).opacity(0.55)),
                style: StrokeStyle(lineWidth: 1.2, lineCap: .round)
            )
            // 上縁の日差しハイライト
            var topCtx = gc
            topCtx.translateBy(x: 0, y: -0.65)
            topCtx.stroke(
                ropePath,
                with: .color(Color(red: 0.89, green: 0.79, blue: 0.62).opacity(0.62)),
                style: StrokeStyle(lineWidth: 0.9, lineCap: .round)
            )
            // 斜めの撚り(ツイスト)繊維テクスチャ
            paintHempTwists(gc, geo: geo, row: row)

        case .white:
            // 落ち影
            var shadowCtx = gc
            shadowCtx.translateBy(x: 0, y: 2.0)
            shadowCtx.stroke(
                ropePath,
                with: .color(.black.opacity(0.20)),
                style: StrokeStyle(lineWidth: 3.6, lineCap: .round)
            )
            // 明るい壁紙でも視認できる繊細な外枠
            gc.stroke(
                ropePath,
                with: .color(Color(red: 0.54, green: 0.56, blue: 0.59).opacity(0.45)),
                style: StrokeStyle(lineWidth: 3.2, lineCap: .round)
            )
            // 清潔な白コード本体
            gc.stroke(
                ropePath,
                with: .color(Color(red: 0.96, green: 0.96, blue: 0.94)),
                style: StrokeStyle(lineWidth: 2.4, lineCap: .round)
            )
            // 下側の微影
            var underCtx = gc
            underCtx.translateBy(x: 0, y: 0.55)
            underCtx.stroke(
                ropePath,
                with: .color(Color(red: 0.77, green: 0.78, blue: 0.81).opacity(0.65)),
                style: StrokeStyle(lineWidth: 0.85, lineCap: .round)
            )
            // 上縁の艶スペキュラ
            var topCtx = gc
            topCtx.translateBy(x: 0, y: -0.55)
            topCtx.stroke(
                ropePath,
                with: .color(.white.opacity(0.95)),
                style: StrokeStyle(lineWidth: 0.75, lineCap: .round)
            )

        case .wire:
            // 繊細な落ち影
            var shadowCtx = gc
            shadowCtx.translateBy(x: 0, y: 1.8)
            shadowCtx.stroke(
                ropePath,
                with: .color(.black.opacity(0.22)),
                style: StrokeStyle(lineWidth: 2.6, lineCap: .round)
            )
            // ダークスチール素線
            gc.stroke(
                ropePath,
                with: .color(Color(red: 0.28, green: 0.31, blue: 0.35)),
                style: StrokeStyle(lineWidth: 1.85, lineCap: .round)
            )
            // 金属コアの光沢
            gc.stroke(
                ropePath,
                with: .color(Color(red: 0.64, green: 0.68, blue: 0.73)),
                style: StrokeStyle(lineWidth: 1.05, lineCap: .round)
            )
            // 上縁スペキュラ
            var topCtx = gc
            topCtx.translateBy(x: 0, y: -0.35)
            topCtx.stroke(
                ropePath,
                with: .color(Color(red: 0.91, green: 0.94, blue: 0.97).opacity(0.85)),
                style: StrokeStyle(lineWidth: 0.55, lineCap: .round)
            )
            // ワイヤーの撚り反射点
            paintWireGlints(gc, geo: geo, row: row)
        }
    }

    private static func paintHempTwists(
        _ gc: GraphicsContext,
        geo: ClotheslineGeometry,
        row: Int
    ) {
        let startX = geo.leftX + 5
        let endX = geo.rightX - 5
        guard endX > startX else { return }

        var groovePath = Path()
        var highlightPath = Path()
        var x = startX
        while x <= endX {
            let y = geo.ropeY(row: row, x: x)
            let theta = geo.ropeTangentAngle(atX: x)
            let tx = cos(theta)
            let ty = sin(theta)
            let nx = -ty
            let ny = tx

            // 縄の斜め溝
            let p0 = CGPoint(x: x - tx * 0.9 - nx * 1.25, y: y - ty * 0.9 - ny * 1.25)
            let p1 = CGPoint(x: x + tx * 0.9 + nx * 1.25, y: y + ty * 0.9 + ny * 1.25)
            groovePath.move(to: p0)
            groovePath.addLine(to: p1)

            // 隣接する明るい撚り山
            let hx = x + tx * 1.7
            let hy = y + ty * 1.7
            let h0 = CGPoint(x: hx - tx * 0.7 - nx * 1.0, y: hy - ty * 0.7 - ny * 1.0)
            let h1 = CGPoint(x: hx + tx * 0.7 + nx * 1.0, y: hy + ty * 0.7 + ny * 1.0)
            highlightPath.move(to: h0)
            highlightPath.addLine(to: h1)

            x += 4.5
        }
        gc.stroke(
            groovePath,
            with: .color(Color(red: 0.34, green: 0.24, blue: 0.13).opacity(0.46)),
            style: StrokeStyle(lineWidth: 0.9, lineCap: .round)
        )
        gc.stroke(
            highlightPath,
            with: .color(Color(red: 0.93, green: 0.84, blue: 0.67).opacity(0.42)),
            style: StrokeStyle(lineWidth: 0.65, lineCap: .round)
        )
    }

    private static func paintWireGlints(
        _ gc: GraphicsContext,
        geo: ClotheslineGeometry,
        row: Int
    ) {
        let startX = geo.leftX + 6
        let endX = geo.rightX - 6
        guard endX > startX else { return }

        var glintPath = Path()
        var x = startX
        while x <= endX {
            let y = geo.ropeY(row: row, x: x)
            let theta = geo.ropeTangentAngle(atX: x)
            let tx = cos(theta)
            let ty = sin(theta)
            let nx = -ty
            let ny = tx

            let p0 = CGPoint(x: x - tx * 0.6 - nx * 0.65, y: y - ty * 0.6 - ny * 0.65)
            let p1 = CGPoint(x: x + tx * 0.6 + nx * 0.65, y: y + ty * 0.6 + ny * 0.65)
            glintPath.move(to: p0)
            glintPath.addLine(to: p1)
            x += 6.5
        }
        gc.stroke(
            glintPath,
            with: .color(Color(red: 0.22, green: 0.25, blue: 0.30).opacity(0.42)),
            style: StrokeStyle(lineWidth: 0.65, lineCap: .round)
        )
    }

    /// 左右端のアイフック壁金具とロープ結び目/カシメ
    private static func paintEyeHook(
        _ gc: GraphicsContext,
        anchorPoint: CGPoint,
        isLeft: Bool,
        ropeStyle: RopeStyle
    ) {
        let dir: CGFloat = isLeft ? 1 : -1
        let plateCenter = CGPoint(x: anchorPoint.x - dir * 2.5, y: anchorPoint.y)
        let plateRadius: CGFloat = 4.0

        // 壁座金の落ち影
        let shadowRect = CGRect(
            x: plateCenter.x - plateRadius + 0.7,
            y: plateCenter.y - plateRadius + 1.3,
            width: plateRadius * 2,
            height: plateRadius * 2
        )
        gc.fill(Path(ellipseIn: shadowRect), with: .color(.black.opacity(0.32)))

        // 内側へ伸びるアイリング
        let ringRect = CGRect(
            x: isLeft ? plateCenter.x + 1.2 : plateCenter.x - 6.8,
            y: plateCenter.y - 2.6,
            width: 5.6,
            height: 5.2
        )
        gc.stroke(
            Path(ellipseIn: ringRect.offsetBy(dx: 0.5, dy: 1.0)),
            with: .color(.black.opacity(0.24)),
            style: StrokeStyle(lineWidth: 1.8)
        )
        gc.stroke(
            Path(ellipseIn: ringRect),
            with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.62, green: 0.65, blue: 0.70),
                    Color(red: 0.22, green: 0.24, blue: 0.28),
                ]),
                startPoint: CGPoint(x: ringRect.midX, y: ringRect.minY),
                endPoint: CGPoint(x: ringRect.midX, y: ringRect.maxY)
            ),
            style: StrokeStyle(lineWidth: 1.65)
        )

        // 円形マウント座金(鍛鉄/ダークスチール)
        let plateRect = CGRect(
            x: plateCenter.x - plateRadius,
            y: plateCenter.y - plateRadius,
            width: plateRadius * 2,
            height: plateRadius * 2
        )
        gc.fill(
            Path(ellipseIn: plateRect),
            with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.44, green: 0.47, blue: 0.52),
                    Color(red: 0.19, green: 0.21, blue: 0.25),
                ]),
                startPoint: CGPoint(x: plateRect.minX, y: plateRect.minY),
                endPoint: CGPoint(x: plateRect.maxX, y: plateRect.maxY)
            )
        )
        gc.stroke(
            Path(ellipseIn: plateRect),
            with: .color(.black.opacity(0.45)),
            lineWidth: 0.6
        )

        // 座金の中央リベット + 上部ハイライト
        let rivetRect = CGRect(
            x: plateCenter.x - 1.35,
            y: plateCenter.y - 1.35,
            width: 2.7,
            height: 2.7
        )
        gc.fill(
            Path(ellipseIn: rivetRect),
            with: .color(Color(red: 0.72, green: 0.75, blue: 0.80).opacity(0.65))
        )

        // ロープ端の結び目/圧着スリーブ
        let knotX = anchorPoint.x + dir * 4.2
        switch ropeStyle {
        case .hemp:
            let knotRect = CGRect(x: knotX - 2.3, y: anchorPoint.y - 2.4, width: 4.6, height: 4.8)
            gc.fill(
                Path(roundedRect: knotRect, cornerRadius: 1.6),
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.80, green: 0.66, blue: 0.46),
                        Color(red: 0.49, green: 0.36, blue: 0.21),
                    ]),
                    startPoint: CGPoint(x: knotRect.midX, y: knotRect.minY),
                    endPoint: CGPoint(x: knotRect.midX, y: knotRect.maxY)
                )
            )
            gc.stroke(
                Path(roundedRect: knotRect, cornerRadius: 1.6),
                with: .color(Color(red: 0.31, green: 0.22, blue: 0.12).opacity(0.55)),
                lineWidth: 0.5
            )
        case .white:
            let knotRect = CGRect(x: knotX - 2.0, y: anchorPoint.y - 2.1, width: 4.0, height: 4.2)
            gc.fill(
                Path(roundedRect: knotRect, cornerRadius: 1.5),
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.99, green: 0.99, blue: 0.98),
                        Color(red: 0.80, green: 0.81, blue: 0.84),
                    ]),
                    startPoint: CGPoint(x: knotRect.midX, y: knotRect.minY),
                    endPoint: CGPoint(x: knotRect.midX, y: knotRect.maxY)
                )
            )
            gc.stroke(
                Path(roundedRect: knotRect, cornerRadius: 1.5),
                with: .color(Color(red: 0.50, green: 0.52, blue: 0.56).opacity(0.50)),
                lineWidth: 0.5
            )
        case .wire:
            // アルミ圧着スリーブ(フェルール)
            let crimpRect = CGRect(x: knotX - 2.8, y: anchorPoint.y - 1.6, width: 5.6, height: 3.2)
            gc.fill(
                Path(roundedRect: crimpRect, cornerRadius: 0.9),
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.86, green: 0.89, blue: 0.93),
                        Color(red: 0.44, green: 0.48, blue: 0.53),
                    ]),
                    startPoint: CGPoint(x: crimpRect.midX, y: crimpRect.minY),
                    endPoint: CGPoint(x: crimpRect.midX, y: crimpRect.maxY)
                )
            )
            gc.stroke(
                Path(roundedRect: crimpRect, cornerRadius: 0.9),
                with: .color(.black.opacity(0.35)),
                lineWidth: 0.45
            )
        }
    }

    // MARK: - 洗濯バサミ描画(背面顎 & 前面本体)

    /// 占有スロット用ピンの決定論的傾き(ロープ勾配の50% + 手付けの自然な±2°ばらつき)
    fileprivate static func occupiedPinAngleDegrees(
        geo: ClotheslineGeometry,
        slot: Int,
        pinIndex: Int,
        x: CGFloat
    ) -> Double {
        let slopeDeg = Double(geo.ropeTangentAngle(atX: x)) * 180.0 / .pi * 0.5
        let seed = Double(slot * 2 + pinIndex)
        let jitter = (hash01(seed, salt: 7.4) - 0.5) * 4.0
        return slopeDeg + jitter
    }

    /// 占有スロットでロープ背面に覗く洗濯バサミの後顎シルエット
    private static func paintBackPinJaw(
        _ gc: GraphicsContext,
        at origin: CGPoint,
        angleDegrees: Double,
        style: PinStyle,
        col: Int,
        row: Int
    ) {
        var g = gc
        g.translateBy(x: origin.x + 0.8, y: origin.y - 0.4)
        g.rotate(by: .degrees(angleDegrees))

        switch style {
        case .wood:
            let backRect = CGRect(x: -2.6, y: -13.2, width: 5.2, height: 14.5)
            g.fill(
                Path(roundedRect: backRect, cornerRadius: 1.4),
                with: .color(Color(red: 0.56, green: 0.41, blue: 0.24).opacity(0.88))
            )
        case .pastel:
            let tone = pastelTone(col: col, row: row)
            let backRect = CGRect(x: -2.8, y: -13.2, width: 5.6, height: 14.5)
            g.fill(
                Path(roundedRect: backRect, cornerRadius: 1.6),
                with: .color(tone.shadow.opacity(0.85))
            )
        case .brass:
            var backLoop = Path()
            backLoop.move(to: CGPoint(x: -2.2, y: -2.0))
            backLoop.addCurve(
                to: CGPoint(x: 2.2, y: -2.0),
                control1: CGPoint(x: -4.2, y: -15.0),
                control2: CGPoint(x: 4.2, y: -15.0)
            )
            g.stroke(
                backLoop,
                with: .color(Color(red: 0.48, green: 0.36, blue: 0.14).opacity(0.80)),
                style: StrokeStyle(lineWidth: 1.35, lineCap: .round)
            )
        }
    }

    /// 洗濯バサミ本体を(0,0)=ロープ接点として描画する
    fileprivate static func paintClothespin(
        _ gc: GraphicsContext,
        at origin: CGPoint,
        angleDegrees: Double,
        style: PinStyle,
        occupied: Bool,
        col: Int,
        row: Int,
        seed: Double
    ) {
        var g = gc
        g.translateBy(x: origin.x, y: origin.y)
        g.rotate(by: .degrees(angleDegrees))

        switch style {
        case .wood:
            paintWoodPin(g, occupied: occupied, seed: seed)
        case .pastel:
            paintPastelPin(g, occupied: occupied, col: col, row: row)
        case .brass:
            paintBrassPin(g, occupied: occupied)
        }
    }

    /// クラシック木製スプリング洗濯バサミ
    private static func paintWoodPin(
        _ gc: GraphicsContext,
        occupied: Bool,
        seed: Double
    ) {
        let body = woodPinBodyPath()

        // 1. 影(占有時はジャケット面への落ち影を強めに、空き時は軽やかな空中影)
        let shadowOffset = occupied ? CGPoint(x: 1.5, y: 1.9) : CGPoint(x: 0.9, y: 1.4)
        var shadowCtx = gc
        shadowCtx.translateBy(x: shadowOffset.x, y: shadowOffset.y)
        shadowCtx.fill(body, with: .color(.black.opacity(occupied ? 0.36 : 0.22)))

        if occupied {
            // ジャケット上端に落ちる接触影
            let contactShadow = CGRect(x: -3.2, y: 1.5, width: 7.8, height: 10.6)
            gc.fill(
                Path(roundedRect: contactShadow, cornerRadius: 2.0),
                with: .linearGradient(
                    Gradient(colors: [
                        .black.opacity(0.28),
                        .black.opacity(0.06),
                    ]),
                    startPoint: CGPoint(x: contactShadow.minX, y: contactShadow.midY),
                    endPoint: CGPoint(x: contactShadow.maxX, y: contactShadow.midY)
                )
            )
        }

        // 2. 木製ボディ(左から光を受ける立体ベベルグラデーション)
        gc.fill(
            body,
            with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.91, green: 0.80, blue: 0.62),
                    Color(red: 0.83, green: 0.68, blue: 0.47),
                    Color(red: 0.69, green: 0.52, blue: 0.31),
                ]),
                startPoint: CGPoint(x: -3.4, y: 0),
                endPoint: CGPoint(x: 3.4, y: 0)
            )
        )

        // 3. 繊細な木目ライン(ピンごとに位置をわずかに決定論ずらし)
        let grainShift = CGFloat((hash01(seed, salt: 41.2) - 0.5) * 1.4)
        var grain = Path()
        grain.move(to: CGPoint(x: -1.1 + grainShift, y: -12.0))
        grain.addLine(to: CGPoint(x: -0.9 + grainShift, y: 10.2))
        grain.move(to: CGPoint(x: 1.2 + grainShift * 0.6, y: -11.4))
        grain.addLine(to: CGPoint(x: 1.0 + grainShift * 0.6, y: 10.0))
        gc.stroke(
            grain,
            with: .color(Color(red: 0.47, green: 0.33, blue: 0.16).opacity(0.24)),
            lineWidth: 0.55
        )

        // 4. 左縁の明るい木地ハイライト & 輪郭
        var highlight = Path()
        highlight.move(to: CGPoint(x: -2.0, y: -12.4))
        highlight.addLine(to: CGPoint(x: -2.2, y: 10.2))
        gc.stroke(
            highlight,
            with: .color(Color(red: 0.99, green: 0.94, blue: 0.84).opacity(0.42)),
            lineWidth: 0.7
        )
        gc.stroke(
            body,
            with: .color(Color(red: 0.36, green: 0.24, blue: 0.12).opacity(0.45)),
            lineWidth: 0.6
        )

        // 空きピンは下端の合わせ目スリットを描いて「空で閉じている」表情を添える
        if !occupied {
            var seam = Path()
            seam.move(to: CGPoint(x: 0, y: 5.0))
            seam.addLine(to: CGPoint(x: 0, y: 11.2))
            gc.stroke(
                seam,
                with: .color(Color(red: 0.30, green: 0.20, blue: 0.10).opacity(0.42)),
                lineWidth: 0.6
            )
        }

        // 5. スチールコイルバネ(ロープ位置 y=0 を跨ぐ金属リング)
        paintCoilSpring(gc, width: 7.4)
    }

    private static func woodPinBodyPath() -> Path {
        // y = -13.5(つまみ上端) ... y = +11.5(挟み下端)、中央 y = -6.5 に指くびれ
        var path = Path()
        path.move(to: CGPoint(x: -2.3, y: -13.4))
        path.addQuadCurve(
            to: CGPoint(x: 2.3, y: -13.4),
            control: CGPoint(x: 0, y: -14.2)
        )
        // 右辺: 指ノッチのくびれ → バネ肩の膨らみ → 挟み顎の先端
        path.addCurve(
            to: CGPoint(x: 3.3, y: -1.8),
            control1: CGPoint(x: 2.1, y: -8.6),
            control2: CGPoint(x: 2.7, y: -5.2)
        )
        path.addLine(to: CGPoint(x: 3.1, y: 2.4))
        path.addLine(to: CGPoint(x: 2.75, y: 10.6))
        // 下端の丸み
        path.addQuadCurve(
            to: CGPoint(x: -2.75, y: 10.6),
            control: CGPoint(x: 0, y: 12.0)
        )
        // 左辺(対称)
        path.addLine(to: CGPoint(x: -3.1, y: 2.4))
        path.addLine(to: CGPoint(x: -3.3, y: -1.8))
        path.addCurve(
            to: CGPoint(x: -2.3, y: -13.4),
            control1: CGPoint(x: -2.7, y: -5.2),
            control2: CGPoint(x: -2.1, y: -8.6)
        )
        path.closeSubpath()
        return path
    }

    /// レトロパステル樹脂洗濯バサミ
    private struct PastelTone {
        let highlight: Color
        let base: Color
        let shadow: Color
        let stroke: Color
    }

    private static let pastelPalette: [PastelTone] = [
        // コーラル
        PastelTone(
            highlight: Color(red: 0.99, green: 0.72, blue: 0.70),
            base: Color(red: 0.95, green: 0.49, blue: 0.48),
            shadow: Color(red: 0.76, green: 0.30, blue: 0.31),
            stroke: Color(red: 0.56, green: 0.19, blue: 0.21)
        ),
        // スカイブルー
        PastelTone(
            highlight: Color(red: 0.72, green: 0.89, blue: 1.00),
            base: Color(red: 0.44, green: 0.74, blue: 0.96),
            shadow: Color(red: 0.26, green: 0.51, blue: 0.75),
            stroke: Color(red: 0.18, green: 0.37, blue: 0.58)
        ),
        // レモンイエロー
        PastelTone(
            highlight: Color(red: 1.00, green: 0.95, blue: 0.68),
            base: Color(red: 0.96, green: 0.83, blue: 0.37),
            shadow: Color(red: 0.77, green: 0.62, blue: 0.18),
            stroke: Color(red: 0.58, green: 0.45, blue: 0.10)
        ),
        // ミントグリーン
        PastelTone(
            highlight: Color(red: 0.72, green: 0.95, blue: 0.85),
            base: Color(red: 0.44, green: 0.83, blue: 0.69),
            shadow: Color(red: 0.25, green: 0.62, blue: 0.49),
            stroke: Color(red: 0.16, green: 0.44, blue: 0.35)
        ),
        // ソフトラベンダー
        PastelTone(
            highlight: Color(red: 0.88, green: 0.81, blue: 0.99),
            base: Color(red: 0.72, green: 0.60, blue: 0.94),
            shadow: Color(red: 0.51, green: 0.39, blue: 0.74),
            stroke: Color(red: 0.36, green: 0.26, blue: 0.56)
        ),
    ]

    /// 隣り合うスロットで色が被らない決定論的パステル色選択
    private static func pastelTone(col: Int, row: Int) -> PastelTone {
        let index = ((col * 2 + row * 3) % pastelPalette.count + pastelPalette.count) % pastelPalette.count
        return pastelPalette[index]
    }

    private static func paintPastelPin(
        _ gc: GraphicsContext,
        occupied: Bool,
        col: Int,
        row: Int
    ) {
        let tone = pastelTone(col: col, row: row)
        let bodyRect = CGRect(x: -3.4, y: -13.2, width: 6.8, height: 24.4)
        let body = Path(roundedRect: bodyRect, cornerRadius: 2.3)

        // 1. ドロップシャドウ
        let shadowOffset = occupied ? CGPoint(x: 1.5, y: 1.9) : CGPoint(x: 0.9, y: 1.4)
        var shadowCtx = gc
        shadowCtx.translateBy(x: shadowOffset.x, y: shadowOffset.y)
        shadowCtx.fill(body, with: .color(.black.opacity(occupied ? 0.34 : 0.20)))

        // 2. 光沢プラスチック本体グラデーション
        gc.fill(
            body,
            with: .linearGradient(
                Gradient(colors: [tone.highlight, tone.base, tone.shadow]),
                startPoint: CGPoint(x: bodyRect.minX, y: 0),
                endPoint: CGPoint(x: bodyRect.maxX, y: 0)
            )
        )

        // 3. プラスチック特有の縦艶スペキュラ帯
        let glossRect = CGRect(x: -2.1, y: -11.8, width: 1.15, height: 21.6)
        gc.fill(
            Path(roundedRect: glossRect, cornerRadius: 0.6),
            with: .color(.white.opacity(0.46))
        )

        // 4. つまみ部分の成形グリップリブ(3本)
        for y in [-10.4, -8.3, -6.2] as [CGFloat] {
            let ridge = CGRect(x: -2.2, y: y, width: 4.4, height: 0.85)
            gc.fill(Path(roundedRect: ridge, cornerRadius: 0.4), with: .color(tone.shadow.opacity(0.45)))
            let ridgeHi = CGRect(x: -2.2, y: y - 0.55, width: 4.4, height: 0.55)
            gc.fill(Path(roundedRect: ridgeHi, cornerRadius: 0.3), with: .color(.white.opacity(0.40)))
        }

        // 5. 輪郭線
        gc.stroke(body, with: .color(tone.stroke.opacity(0.48)), lineWidth: 0.6)

        if !occupied {
            var seam = Path()
            seam.move(to: CGPoint(x: 0, y: 5.5))
            seam.addLine(to: CGPoint(x: 0, y: 10.9))
            gc.stroke(seam, with: .color(tone.stroke.opacity(0.38)), lineWidth: 0.6)
        }

        // 6. 亜鉛メッキワイヤーバネ
        paintCoilSpring(gc, width: 7.8)
    }

    /// 建築的なヘアライン真鍮クリップ
    private static func paintBrassPin(
        _ gc: GraphicsContext,
        occupied: Bool
    ) {
        // 1. 上部のツインワイヤーハンドル(y = -14.8 ... -2.0)
        var handle = Path()
        handle.move(to: CGPoint(x: -2.4, y: -2.2))
        handle.addCurve(
            to: CGPoint(x: 2.4, y: -2.2),
            control1: CGPoint(x: -4.8, y: -15.6),
            control2: CGPoint(x: 4.8, y: -15.6)
        )

        var handleShadow = gc
        handleShadow.translateBy(x: 1.0, y: 1.4)
        handleShadow.stroke(
            handle,
            with: .color(.black.opacity(0.24)),
            style: StrokeStyle(lineWidth: 1.65, lineCap: .round)
        )
        gc.stroke(
            handle,
            with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.96, green: 0.86, blue: 0.56),
                    Color(red: 0.72, green: 0.56, blue: 0.23),
                ]),
                startPoint: CGPoint(x: -4, y: -14),
                endPoint: CGPoint(x: 4, y: -2)
            ),
            style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
        )

        // 2. 真鍮クランプ本体(やや下広がりの台形シルエット)
        var body = Path()
        body.move(to: CGPoint(x: -3.5, y: -3.0))
        body.addLine(to: CGPoint(x: 3.5, y: -3.0))
        body.addLine(to: CGPoint(x: 4.3, y: 10.2))
        body.addQuadCurve(
            to: CGPoint(x: 3.3, y: 11.2),
            control: CGPoint(x: 4.3, y: 11.2)
        )
        body.addLine(to: CGPoint(x: -3.3, y: 11.2))
        body.addQuadCurve(
            to: CGPoint(x: -4.3, y: 10.2),
            control: CGPoint(x: -4.3, y: 11.2)
        )
        body.closeSubpath()

        // 落ち影
        let shadowOffset = occupied ? CGPoint(x: 1.5, y: 1.9) : CGPoint(x: 0.9, y: 1.4)
        var bodyShadow = gc
        bodyShadow.translateBy(x: shadowOffset.x, y: shadowOffset.y)
        bodyShadow.fill(body, with: .color(.black.opacity(occupied ? 0.38 : 0.22)))

        // ヘアライン真鍮の異方性メタリックグラデーション
        gc.fill(
            body,
            with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.55, green: 0.42, blue: 0.16),
                    Color(red: 0.86, green: 0.72, blue: 0.39),
                    Color(red: 0.98, green: 0.90, blue: 0.64),
                    Color(red: 0.78, green: 0.62, blue: 0.28),
                    Color(red: 0.48, green: 0.35, blue: 0.12),
                ]),
                startPoint: CGPoint(x: -4.3, y: 0),
                endPoint: CGPoint(x: 4.3, y: 0)
            )
        )

        // 上端ロール折り返しハイライト
        let rollBand = CGRect(x: -3.5, y: -3.0, width: 7.0, height: 2.3)
        gc.fill(
            Path(roundedRect: rollBand, cornerRadius: 0.9),
            with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.99, green: 0.93, blue: 0.72).opacity(0.85),
                    Color(red: 0.56, green: 0.42, blue: 0.16).opacity(0.65),
                ]),
                startPoint: CGPoint(x: 0, y: rollBand.minY),
                endPoint: CGPoint(x: 0, y: rollBand.maxY)
            )
        )

        // 中央の装飾プレス線 & 下縁フランジ
        let rib = CGRect(x: -1.6, y: 1.6, width: 3.2, height: 5.8)
        gc.stroke(
            Path(roundedRect: rib, cornerRadius: 0.8),
            with: .color(Color(red: 0.42, green: 0.30, blue: 0.10).opacity(0.35)),
            lineWidth: 0.6
        )
        let flange = CGRect(x: -3.8, y: 9.4, width: 7.6, height: 0.9)
        gc.fill(Path(flange), with: .color(.white.opacity(0.45)))

        // 金属エッジの締まり線
        gc.stroke(
            body,
            with: .color(Color(red: 0.34, green: 0.24, blue: 0.08).opacity(0.55)),
            lineWidth: 0.6
        )
    }

    /// 洗濯バサミ中央(ロープ位置 y=0)のスチールコイルスプリング
    private static func paintCoilSpring(_ gc: GraphicsContext, width: CGFloat) {
        let bandRect = CGRect(x: -width / 2, y: -1.35, width: width, height: 2.7)
        // バネ下の微影
        gc.fill(
            Path(roundedRect: bandRect.offsetBy(dx: 0, dy: 0.8), cornerRadius: 0.8),
            with: .color(.black.opacity(0.26))
        )
        // 巻きバンド本体
        gc.fill(
            Path(roundedRect: bandRect, cornerRadius: 0.85),
            with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.35, green: 0.38, blue: 0.43),
                    Color(red: 0.88, green: 0.91, blue: 0.95),
                    Color(red: 0.46, green: 0.50, blue: 0.56),
                ]),
                startPoint: CGPoint(x: 0, y: bandRect.minY),
                endPoint: CGPoint(x: 0, y: bandRect.maxY)
            )
        )
        // 側面に覗く丸コイルリング
        let coilRect = CGRect(x: width / 2 - 1.2, y: -1.75, width: 2.6, height: 3.5)
        gc.stroke(
            Path(ellipseIn: coilRect),
            with: .color(Color(red: 0.78, green: 0.82, blue: 0.87)),
            lineWidth: 0.95
        )
        gc.stroke(
            Path(roundedRect: bandRect, cornerRadius: 0.85),
            with: .color(.black.opacity(0.38)),
            lineWidth: 0.45
        )
    }

    // MARK: - パラメータ解決 & ユーティリティ

    private func resolvedPinStyle(values: [String: PluginParameterValue]) -> PinStyle {
        let raw = values[Param.pins]?.string ?? Self.defaultPinStyle.rawValue
        return PinStyle(rawValue: raw) ?? Self.defaultPinStyle
    }

    private func resolvedRopeStyle(values: [String: PluginParameterValue]) -> RopeStyle {
        let raw = values[Param.rope]?.string ?? Self.defaultRopeStyle.rawValue
        return RopeStyle(rawValue: raw) ?? Self.defaultRopeStyle
    }

    private func resolvedBreeze(values: [String: PluginParameterValue]) -> Double {
        min(1.0, max(0.0, values[Param.breeze]?.number ?? Self.defaultBreeze))
    }

    private func resolvedWave(values: [String: PluginParameterValue]) -> Double {
        min(1.0, max(0.0, values[Param.wave]?.number ?? Self.defaultWave))
    }

    private func resolvedSag(values: [String: PluginParameterValue]) -> Double {
        min(1.0, max(0.0, values[Param.sag]?.number ?? Self.defaultSag))
    }

    /// 決定論的疑似乱数(0...1)。再描画・再起動で同じ見た目を保つ
    fileprivate static func hash01(_ seed: Double, salt: Double) -> Double {
        let v = sin(seed * 127.1 + salt * 311.7) * 43758.5453123
        return v - v.rounded(.down)
    }

    /// プロセス内で最初の1回だけ解決値を記録する(描画ごとのログスパム防止)
    private static var didLogApplied = false
    private func logAppliedOnce(
        pinStyle: PinStyle,
        ropeStyle: RopeStyle,
        breeze: Double,
        wave: Double,
        sag: Double,
        columns: Int,
        rows: Int
    ) {
        guard !Self.didLogApplied else { return }
        Self.didLogApplied = true
        Self.logger.notice("clothesline-shelf applied: pins=\(pinStyle.rawValue, privacy: .public) rope=\(ropeStyle.rawValue, privacy: .public) breeze=\(breeze, privacy: .public) wave=\(wave, privacy: .public) sag=\(sag, privacy: .public) grid=\(columns, privacy: .public)x\(rows, privacy: .public)")
    }
}

// MARK: - App Visibility Tracker

/// アプリの非表示/再表示通知を1箇所で購読し、非表示中は風アニメーションのCPU消費を0にする
@MainActor
private final class ClotheslineVisibilityTracker: ObservableObject {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "Plugins")

    static let shared = ClotheslineVisibilityTracker()

    @Published private(set) var isAppHidden: Bool = false

    private var observers: [NSObjectProtocol] = []

    private init() {
        isAppHidden = NSApp?.isHidden ?? false
        observers = [
            NotificationCenter.default.addObserver(
                forName: NSApplication.didHideNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isAppHidden else { return }
                    self.isAppHidden = true
                    Self.logger.notice("clothesline breeze paused: app hidden")
                }
            },
            NotificationCenter.default.addObserver(
                forName: NSApplication.didUnhideNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isAppHidden else { return }
                    self.isAppHidden = false
                    Self.logger.notice("clothesline breeze resumed: app unhidden")
                }
            },
        ]
    }
}

// MARK: - Cell Surface Breeze Leaf Modifier

/// ジャケット面(画像+全オーバーレイ合成済み)をトップ辺支点で揺らすリーフViewModifier。
/// TimelineViewとPlaybackMonitor購読をセル単位のリーフへ閉じ込め、
/// ShelfView全体の再評価やドラッグ中状態変化を起こさない
private struct ClotheslineBreezeModifier: ViewModifier {
    let cellIndex: Int
    let gridColumns: Int
    let gridRows: Int
    let entry: MediaEntry?
    let breeze: Double

    @ObservedObject private var monitor = PlaybackMonitor.shared
    @ObservedObject private var visibility = ClotheslineVisibilityTracker.shared
    @State private var hasAppeared = false

    func body(content: Content) -> some View {
        let isPlaying = entry.map { monitor.isCurrent($0) } ?? false
        let isPaused = !hasAppeared || visibility.isAppHidden

        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused)) { timeline in
            let sway: ClotheslineShelfPlugin.ClotheslineBreezeWave.SwayAngles = if hasAppeared {
                ClotheslineShelfPlugin.ClotheslineBreezeWave.sleeveSway(
                    time: max(0.0, timeline.date.timeIntervalSinceReferenceDate - ClotheslineShelfPlugin.ClotheslineBreezeWave.referenceEpoch),
                    cellIndex: cellIndex,
                    gridColumns: gridColumns,
                    gridRows: gridRows,
                    breeze: breeze,
                    isPlaying: isPlaying
                )
            } else {
                ClotheslineShelfPlugin.ClotheslineBreezeWave.staticRestingSway(
                    cellIndex: cellIndex,
                    breeze: breeze
                )
            }
            content
                .rotation3DEffect(
                    .degrees(sway.pitch),
                    axis: (x: 1, y: 0, z: 0),
                    anchor: .top,
                    perspective: 0.45
                )
                .rotationEffect(
                    .degrees(-sway.roll),
                    anchor: .top
                )
        }
        .onAppear {
            hasAppeared = true
        }
    }
}

// MARK: - Metal 3D Cloth Wave Leaf Views

@MainActor
private func bakeClotheslineJacketSurface(
    _ surface: AnyView,
    cellSize: CGFloat,
    scale: CGFloat
) -> CGImage? {
    guard cellSize > 0 else { return nil }
    let renderer = ImageRenderer(
        content: surface.frame(width: cellSize, height: cellSize)
    )
    renderer.proposedSize = ProposedViewSize(width: cellSize, height: cellSize)
    renderer.scale = max(1.0, scale)
    renderer.isOpaque = false
    return renderer.cgImage
}

/// 共有スナップショット専用の純静的 3D クロス波打ちビュー。
/// PlaybackMonitor / TimelineView / ClotheslineVisibilityTracker を一切参照せず、
/// 決定論的な静止波 1 フレームだけを Metal で描画する。
private struct ClotheslineClothSnapshotView: View {
    let surface: AnyView
    let cellSize: CGFloat
    let cellIndex: Int
    let gridColumns: Int
    let gridRows: Int
    let hasArtwork: Bool
    let breeze: Double
    let wave: Double

    var body: some View {
        let overscan = ClotheslineClothMetalRenderer.overscanRatio
        let renderSize = cellSize * (1.0 + 2.0 * overscan)
        let snapshotScale: CGFloat = 2.0

        if hasArtwork,
           ClotheslineClothMetalRenderer.shared.isAvailable,
           let baked = bakeClotheslineJacketSurface(surface, cellSize: cellSize, scale: snapshotScale),
           let warped = ClotheslineClothMetalRenderer.shared.renderSnapshot(
               sourceImage: baked,
               outputPointSize: renderSize,
               displayScale: snapshotScale,
               params: ClotheslineShelfPlugin.ClotheslineBreezeWave.clothWaveParams(
                   time: ClotheslineShelfPlugin.ClotheslineBreezeWave.snapshotTime(cellIndex: cellIndex),
                   cellIndex: cellIndex,
                   gridColumns: gridColumns,
                   gridRows: gridRows,
                   breeze: breeze,
                   wave: wave,
                   isPlaying: false,
                   isSnapshot: true
               )
           ) {
            Color.clear
                .frame(width: cellSize, height: cellSize)
                .overlay {
                    Image(decorative: warped, scale: snapshotScale)
                        .resizable()
                        .frame(width: renderSize, height: renderSize)
                        .allowsHitTesting(false)
                }
        } else {
            ClotheslineShelfPlugin.staticRigidSwayView(
                surface,
                cellIndex: cellIndex,
                breeze: breeze
            )
        }
    }
}

/// ライブ表示用の 3D クロス波打ちリーフビュー。
/// ジャケット表面(SunFade/EdgeWear/RingWear/Scuffs/SleeveGloss + 角丸クリップ済み)を
/// 入力キー変化時のみ 1 回ベイクして Metal LRU キャッシュへ格納し、
/// 30fps の TimelineView ティック中はテクスチャ再アップロードなしで GPU 描画する。
private struct ClotheslineClothWaveView: View {
    let surface: AnyView
    let cellSize: CGFloat
    let cellIndex: Int
    let gridColumns: Int
    let gridRows: Int
    let entry: MediaEntry?
    let breeze: Double
    let wave: Double
    let sourceKey: String

    @Environment(\.displayScale) private var displayScale
    @ObservedObject private var monitor = PlaybackMonitor.shared
    @ObservedObject private var visibility = ClotheslineVisibilityTracker.shared
    @State private var hasAppeared = false
    @State private var bakedKey: String?

    private var effectiveScale: CGFloat {
        max(1.0, displayScale)
    }

    private var fullSourceKey: String {
        "\(sourceKey)#s\(Int((effectiveScale * 100).rounded()))"
    }

    var body: some View {
        let isPlaying = entry.map { monitor.isCurrent($0) } ?? false
        let isPaused = !hasAppeared || visibility.isAppHidden
        let overscan = ClotheslineClothMetalRenderer.overscanRatio
        let renderSize = cellSize * (1.0 + 2.0 * overscan)
        let currentKey = fullSourceKey
        let textureReady = (bakedKey == currentKey)
            || ClotheslineClothMetalRenderer.shared.hasCachedSourceTexture(forKey: currentKey)

        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused)) { timeline in
            let elapsed: Double = if hasAppeared {
                max(0.0, timeline.date.timeIntervalSinceReferenceDate - ClotheslineShelfPlugin.ClotheslineBreezeWave.referenceEpoch)
            } else {
                ClotheslineShelfPlugin.ClotheslineBreezeWave.snapshotTime(cellIndex: cellIndex)
            }
            let warped: CGImage? = if textureReady {
                ClotheslineClothMetalRenderer.shared.renderFrame(
                    sourceKey: currentKey,
                    outputPointSize: renderSize,
                    displayScale: effectiveScale,
                    params: ClotheslineShelfPlugin.ClotheslineBreezeWave.clothWaveParams(
                        time: elapsed,
                        cellIndex: cellIndex,
                        gridColumns: gridColumns,
                        gridRows: gridRows,
                        breeze: breeze,
                        wave: wave,
                        isPlaying: isPlaying,
                        isSnapshot: !hasAppeared
                    )
                )
            } else {
                nil
            }

            Color.clear
                .frame(width: cellSize, height: cellSize)
                .overlay {
                    if let warped {
                        Image(decorative: warped, scale: effectiveScale)
                            .resizable()
                            .frame(width: renderSize, height: renderSize)
                            .allowsHitTesting(false)
                    } else {
                        surface
                            .allowsHitTesting(false)
                    }
                }
        }
        .onAppear {
            bakeIfNeeded(key: currentKey)
            hasAppeared = true
        }
        .onChange(of: currentKey) { _, newKey in
            bakeIfNeeded(key: newKey)
        }
    }

    private func bakeIfNeeded(key: String) {
        if !ClotheslineClothMetalRenderer.shared.hasCachedSourceTexture(forKey: key) {
            if let cgImage = bakeClotheslineJacketSurface(
                surface,
                cellSize: cellSize,
                scale: effectiveScale
            ) {
                ClotheslineClothMetalRenderer.shared.storeSourceTexture(cgImage, forKey: key)
            }
        }
        bakedKey = key
    }
}

// MARK: - Clothespins Overlay Leaf View

/// 全スロットの洗濯バサミを描くオーバーレイ用リーフビュー。
/// 空きスロットが存在し、かつbreeze > 0でスナップショットでないときだけ
/// 30fpsのTimelineViewで空きピンを風に合わせて揺らす
private struct ClotheslineOverlayView: View {
    let context: ShelfStructureContext
    let pinStyle: ClotheslineShelfPlugin.PinStyle
    let breeze: Double
    let sag: Double

    @ObservedObject private var visibility = ClotheslineVisibilityTracker.shared
    @State private var hasAppeared = false

    var body: some View {
        let isPaused = !hasAppeared || visibility.isAppHidden
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused)) { timeline in
            let elapsed: Double? = hasAppeared
                ? max(0.0, timeline.date.timeIntervalSinceReferenceDate - ClotheslineShelfPlugin.ClotheslineBreezeWave.referenceEpoch)
                : nil
            ClotheslinePinsCanvas(
                context: context,
                pinStyle: pinStyle,
                sag: sag,
                breeze: breeze,
                time: elapsed
            )
        }
        .onAppear {
            hasAppeared = true
        }
    }
}

private struct ClotheslinePinsCanvas: View {
    let context: ShelfStructureContext
    let pinStyle: ClotheslineShelfPlugin.PinStyle
    let sag: Double
    let breeze: Double
    let time: Double?

    var body: some View {
        Canvas { gc, size in
            guard size.width > 0, size.height > 0, context.cellSize > 0 else { return }
            let geo = ClotheslineShelfPlugin.ClotheslineGeometry(context: context, sag: sag)

            for row in 0..<geo.rows {
                for col in 0..<geo.cols {
                    let slot = row * geo.cols + col
                    let occupied = context.isSlotOccupied(slot)
                    let xs = geo.pinPositionsX(col: col)
                    let positions = [xs.left, xs.right]

                    for (pinIndex, pinX) in positions.enumerated() {
                        let pinY = geo.ropeY(row: row, x: pinX)
                        let angle: Double = if occupied {
                            ClotheslineShelfPlugin.occupiedPinAngleDegrees(
                                geo: geo,
                                slot: slot,
                                pinIndex: pinIndex,
                                x: pinX
                            )
                        } else {
                            ClotheslineShelfPlugin.ClotheslineBreezeWave.emptyPinSwingDegrees(
                                time: time,
                                col: col,
                                row: row,
                                cols: geo.cols,
                                rows: geo.rows,
                                pinIndex: pinIndex,
                                breeze: breeze
                            )
                        }
                        ClotheslineShelfPlugin.paintClothespin(
                            gc,
                            at: CGPoint(x: pinX, y: pinY),
                            angleDegrees: angle,
                            style: pinStyle,
                            occupied: occupied,
                            col: col,
                            row: row,
                            seed: Double(slot * 2 + pinIndex)
                        )
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}
