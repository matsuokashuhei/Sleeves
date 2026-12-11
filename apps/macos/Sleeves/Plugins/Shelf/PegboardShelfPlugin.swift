//
//  PegboardShelfPlugin.swift
//  Sleeves
//
//  プラグイン「ペグボード」(構造系、shelfStyle=.pegboard)。
//  マット黒粉体塗装スチール製の有孔ボード＋背面LEDネオンライトによるディスプレイ棚を描く。
//  ボード背面の光と有孔グリッド・光学ブルーム・AgXトーンマップは
//  PegboardMetalRenderer (Apple Metal 4パスリニアHDRパイプライン) で描画し、
//  壁そのもの(WallPlugin)の上へ .multiply (壁減光+浮き影) / .screen (ネオン散乱) /
//  通常合成 (黒スチール板+穿孔穴発光) の3レイヤーで直合成する。
//
//  座標はすべて「padding適用済みグリッドの左上原点」
//  (=ShelfStructureContextの定義するフレーム)で計算する。
//   - 外周余白の固定要求: shelfPaddingInsetsで(edge: 44, top: 44, bottom: 44)を
//     要求する(スライダー操作でウィンドウサイズが変わらないように固定値)。
//   - ボード矩形(boardRect): ウィンドウ四辺から
//     wallMargin = max(0, min(34, min(edge, top, bottom) - 10)) だけ内側へ
//     インセットする。columnSpacing=0, rowSpacing=0 でもレコードは常にボード内に
//     収まり、通常時は四辺すべてに34ptの壁余白が出て端からのネオン漏れ光が見える。
//   - 有孔グリッド: 20ptピッチの正方グリッドをboardRect内へ左右・上下対称に
//     センタリング配置(外周余白holeEdgeInset=15pt >= 12pt)。
//   - フック(shelfOverlay): hook-lip > 0 のとき全スロット(空きスロット含む)下端に
//     マット黒スチール製Jフックを2本描く。セル幅24%/76%を基準とし、近傍(±10pt)に
//     ボードの有孔列があればその穴X座標へスナップして「穴に挿さっている」見た目を出す。
//
//  バックドロップ・オーバーレイ・ジャケットオーバーレイともに .allowsHitTesting(false) を
//  付与するため、タップ再生・D&D・右クリックメニュー・ドロップゾーンは従来通り動く。
//  shelfStyle=.pegboardが選択されていないときはレジストリのresolveShelfで除外される。
//

import SwiftUI
import os

struct PegboardShelfPlugin: ShelfPlugin {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "Plugins")

    /// パラメータID。PluginState.valuesの永続化キーになるので
    /// 一度決めたら変更しない(変えると保存済みの値が効かなくなる)
    private enum Param {
        /// ボード本体カラー(ブラック / ホワイト)。選択肢idの文字列で永続化
        static let boardColor = "board-color"
        /// ボード周囲の背景モード(壁 / 透明)。選択肢idの文字列で永続化
        static let background = "background"
        /// ネオンカラー。選択肢idの文字列で永続化
        static let neonColor = "neon-color"
        /// ネオンモーション(静止/ゆらぎ/呼吸/フロー)。選択肢idの文字列で永続化
        static let neonMotion = "neon-motion"
        /// ネオン輝度(0-1)。0で消灯状態
        static let neonBrightness = "neon-brightness"
        /// 漏れ光・ハローの広がり(0-1)
        static let glowSpread = "glow-spread"
        /// 壁面の減光量(0-1)。0で元の壁をそのまま維持
        static let roomDim = "room-dim"
        /// 穿孔穴の直径(pt。4-10)
        static let holeSize = "hole-size"
        /// フック前唇のジャケット下端への重なり量(pt。0-8、0で非表示)
        static let hookLip = "hook-lip"
    }

    /// ボード周囲の背景モード。rawValueはsettings.jsonの永続化値なので
    /// 一度決めたら変更しない
    enum BackgroundMode: String, CaseIterable, PluginOption {
        case wall = "wall"
        case transparent = "transparent"

        /// 表示ラベル(Localizable.xcstringsのキー)
        var label: String {
            switch self {
            case .wall: return "Wall"
            case .transparent: return "Transparent"
            }
        }
    }

    /// ボード本体の塗装カラー。rawValueはsettings.jsonの永続化値なので
    /// 一度決めたら変更しない
    enum BoardColor: String, CaseIterable, PluginOption {
        case black = "black"
        case white = "white"

        /// 表示ラベル(Localizable.xcstringsのキー)
        var label: String {
            switch self {
            case .black: return "Black"
            case .white: return "White"
            }
        }

        /// 設定メニューの丸色見本
        var icon: PluginParameterSpec.Options.Choice.Icon? {
            switch self {
            case .black:
                return .color(red: 0.10, green: 0.11, blue: 0.14)
            case .white:
                return .color(red: 0.94, green: 0.94, blue: 0.96)
            }
        }
    }

    /// 背面ネオンのカラーパレット。rawValueはsettings.jsonの永続化値なので
    /// 一度決めたら変更しない
    enum NeonColor: String, CaseIterable, PluginOption {
        case electricBlue = "electric-blue"
        case neonViolet = "neon-violet"
        case hotPink = "hot-pink"
        case cyberCyan = "cyber-cyan"
        case acidGreen = "acid-green"
        case warmAmber = "warm-amber"
        case coolWhite = "cool-white"
        case cyberGradient = "cyber-gradient"
        case sunsetGradient = "sunset-gradient"
        case auroraGradient = "aurora-gradient"
        case nowPlaying = "now-playing"

        /// 表示ラベル(Localizable.xcstringsのキー)
        var label: String {
            switch self {
            case .electricBlue:   return "Electric Blue"
            case .neonViolet:     return "Neon Violet"
            case .hotPink:        return "Hot Pink"
            case .cyberCyan:      return "Cyber Cyan"
            case .acidGreen:      return "Acid Green"
            case .warmAmber:      return "Warm Amber"
            case .coolWhite:      return "Cool White"
            case .cyberGradient:  return "Cyber Gradient"
            case .sunsetGradient: return "Sunset Gradient"
            case .auroraGradient: return "Aurora Gradient"
            case .nowPlaying:     return "Now Playing"
            }
        }

        /// 設定メニューの丸色見本(単色またはマルチゾーングラデーション)
        var icon: PluginParameterSpec.Options.Choice.Icon? {
            switch self {
            case .nowPlaying:
                return .gradient([
                    .init(red: 0.06, green: 0.90, blue: 1.00),
                    .init(red: 0.28, green: 0.26, blue: 1.00),
                    .init(red: 1.00, green: 0.16, blue: 0.58),
                    .init(red: 1.00, green: 0.62, blue: 0.12),
                ])
            case .cyberGradient, .sunsetGradient, .auroraGradient:
                let (c1, c2, c3) = vividZoneRGBs
                return .gradient([
                    .init(red: c1.r, green: c1.g, blue: c1.b),
                    .init(red: c2.r, green: c2.g, blue: c2.b),
                    .init(red: c3.r, green: c3.g, blue: c3.b),
                ])
            default:
                let c = vividZoneRGBs.0
                return .color(red: c.r, green: c.g, blue: c.b)
            }
        }

        /// AgX Filmic トーンマップ向けに校正されたリニアHDR発光色(3ゾーン)
        var linearZoneRGBs: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
            switch self {
            case .electricBlue:
                let c = SIMD3<Float>(0.10, 0.012, 1.00)
                return (c, c, c)
            case .neonViolet:
                let c = SIMD3<Float>(0.42, 0.018, 1.00)
                return (c, c, c)
            case .hotPink:
                let c = SIMD3<Float>(1.00, 0.020, 0.36)
                return (c, c, c)
            case .cyberCyan:
                let c = SIMD3<Float>(0.015, 0.72, 1.00)
                return (c, c, c)
            case .acidGreen:
                let c = SIMD3<Float>(0.05, 1.00, 0.14)
                return (c, c, c)
            case .warmAmber:
                let c = SIMD3<Float>(1.00, 0.24, 0.015)
                return (c, c, c)
            case .coolWhite:
                let c = SIMD3<Float>(0.78, 0.88, 1.00)
                return (c, c, c)
            case .cyberGradient:
                return (
                    SIMD3<Float>(0.01, 0.82, 1.00),
                    SIMD3<Float>(0.12, 0.03, 1.00),
                    SIMD3<Float>(1.00, 0.02, 0.42)
                )
            case .sunsetGradient:
                return (
                    SIMD3<Float>(1.00, 0.26, 0.01),
                    SIMD3<Float>(1.00, 0.02, 0.36),
                    SIMD3<Float>(0.30, 0.02, 1.00)
                )
            case .auroraGradient:
                return (
                    SIMD3<Float>(0.04, 1.00, 0.28),
                    SIMD3<Float>(0.01, 0.72, 1.00),
                    SIMD3<Float>(0.42, 0.02, 1.00)
                )
            case .nowPlaying:
                return ArtworkNeonPaletteExtractor.fallbackZones
            }
        }

        /// UIスウォッチ・Jフック反射・ジャケットリム用のsRGBビビッド色(3ゾーン)
        private var vividZoneRGBs: (
            (r: Double, g: Double, b: Double),
            (r: Double, g: Double, b: Double),
            (r: Double, g: Double, b: Double)
        ) {
            switch self {
            case .electricBlue:
                let c = (0x46 / 255.0, 0x38 / 255.0, 1.0)
                return (c, c, c)
            case .neonViolet:
                let c = (0.64, 0.22, 1.0)
                return (c, c, c)
            case .hotPink:
                let c = (1.0, 0.16, 0.58)
                return (c, c, c)
            case .cyberCyan:
                let c = (0.06, 0.88, 1.0)
                return (c, c, c)
            case .acidGreen:
                let c = (0.28, 1.0, 0.32)
                return (c, c, c)
            case .warmAmber:
                let c = (1.0, 0.58, 0.10)
                return (c, c, c)
            case .coolWhite:
                let c = (0.86, 0.92, 1.0)
                return (c, c, c)
            case .cyberGradient:
                return (
                    (0.06, 0.90, 1.00),
                    (0.28, 0.22, 1.00),
                    (1.00, 0.16, 0.58)
                )
            case .sunsetGradient:
                return (
                    (1.00, 0.58, 0.10),
                    (1.00, 0.16, 0.58),
                    (0.58, 0.20, 1.00)
                )
            case .auroraGradient:
                return (
                    (0.24, 1.00, 0.45),
                    (0.06, 0.88, 1.00),
                    (0.64, 0.22, 1.00)
                )
            case .nowPlaying:
                let fallback = ArtworkNeonPaletteExtractor.fallbackZones
                return (
                    ArtworkNeonPaletteExtractor.linearToSRGB(fallback.0),
                    ArtworkNeonPaletteExtractor.linearToSRGB(fallback.1),
                    ArtworkNeonPaletteExtractor.linearToSRGB(fallback.2)
                )
            }
        }

        /// Metalシェーダの sampleNeonColor と同じ座標式
        /// `t = clamp(u * 0.78 + v * 0.22 + 0.04 * sin(v * 4.0), 0, 1)` で
        /// 局所ゾーンのビビッド色をサンプリングする(Jフック・ジャケットリム整合用)
        func sampledVividColor(
            normalizedX: CGFloat,
            normalizedY: CGFloat,
            adaptiveZones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)? = nil
        ) -> Color {
            let u = Double(min(1.15, max(-0.15, normalizedX)))
            let v = Double(min(1.15, max(-0.15, normalizedY)))
            let t = min(1.0, max(0.0, u * 0.78 + v * 0.22 + 0.04 * sin(v * 4.0)))
            let (c1, c2, c3): (
                (r: Double, g: Double, b: Double),
                (r: Double, g: Double, b: Double),
                (r: Double, g: Double, b: Double)
            )
            if self == .nowPlaying, let adaptiveZones {
                c1 = ArtworkNeonPaletteExtractor.linearToSRGB(adaptiveZones.0)
                c2 = ArtworkNeonPaletteExtractor.linearToSRGB(adaptiveZones.1)
                c3 = ArtworkNeonPaletteExtractor.linearToSRGB(adaptiveZones.2)
            } else {
                (c1, c2, c3) = vividZoneRGBs
            }
            let rgb: (r: Double, g: Double, b: Double)
            if t < 0.5 {
                let s = Self.smoothstep(0.0, 0.5, t)
                rgb = (
                    c1.r + (c2.r - c1.r) * s,
                    c1.g + (c2.g - c1.g) * s,
                    c1.b + (c2.b - c1.b) * s
                )
            } else {
                let s = Self.smoothstep(0.5, 1.0, t)
                rgb = (
                    c2.r + (c3.r - c2.r) * s,
                    c2.g + (c3.g - c2.g) * s,
                    c2.b + (c3.b - c2.b) * s
                )
            }
            return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
        }

        private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
            let t = min(1.0, max(0.0, (x - edge0) / (edge1 - edge0)))
            return t * t * (3.0 - 2.0 * t)
        }
    }

    /// 背面ネオンのアニメーション挙動。rawValueはsettings.jsonの永続化値なので
    /// 一度決めたら変更しない
    enum NeonMotion: String, CaseIterable, PluginOption {
        case staticLight = "static"
        case flicker = "flicker"
        case breathe = "breathe"
        case flow = "flow"

        /// 表示ラベル(Localizable.xcstringsのキー)
        var label: String {
            switch self {
            case .staticLight: return "Static"
            case .flicker:     return "Flicker"
            case .breathe:     return "Breathe"
            case .flow:        return "Flow"
            }
        }
    }

    /// ボード・有孔グリッドの共通幾何(shelfBackdropとshelfOverlayの両方で共有する)
    fileprivate struct PegboardGeometry {
        static let holePitch: CGFloat = 20
        /// ボード外縁から穴中心までの最小余白(>= 12pt)。
        /// 15ptにしておくことで最大穴径10pt(半径5pt)でも外縁から10ptの余裕があり、
        /// ボード端の取付スロットとも干渉しない
        static let holeEdgeInset: CGFloat = 15

        let wallMargin: CGFloat
        let boardRect: CGRect
        let holeCols: Int
        let holeRows: Int
        let firstHoleX: CGFloat
        let firstHoleY: CGFloat

        /// ShelfStructureContextから決定論的にキャンバス寸法を算出する
        /// (ShelfView / ShelfShareViewのグリッド自然サイズと完全一致)
        static func canvasSize(context: ShelfStructureContext) -> CGSize {
            let cols = max(1, context.gridColumns)
            let rows = max(1, context.gridRows)
            let width = CGFloat(cols) * context.cellSize
                + CGFloat(cols - 1) * context.columnSpacing
                + context.edgePadding * 2
            let height = CGFloat(rows) * context.cellSize
                + CGFloat(rows - 1) * context.rowSpacing
                + context.topPadding + context.bottomPadding
            return CGSize(width: max(0, width), height: max(0, height))
        }

        init(context: ShelfStructureContext, canvasSize: CGSize) {
            let minPad = min(
                context.edgePadding,
                min(context.topPadding, context.bottomPadding))
            let margin = max(0, min(34, minPad - 10))
            self.wallMargin = margin
            let rect = CGRect(
                x: margin,
                y: margin,
                width: max(0, canvasSize.width - margin * 2),
                height: max(0, canvasSize.height - margin * 2))
            self.boardRect = rect

            let usableW = rect.width - Self.holeEdgeInset * 2
            let usableH = rect.height - Self.holeEdgeInset * 2
            if usableW >= 0, usableH >= 0 {
                let cols = Int(floor(usableW / Self.holePitch)) + 1
                let rows = Int(floor(usableH / Self.holePitch)) + 1
                self.holeCols = cols
                self.holeRows = rows
                let spanW = CGFloat(cols - 1) * Self.holePitch
                let spanH = CGFloat(rows - 1) * Self.holePitch
                self.firstHoleX = rect.minX + (rect.width - spanW) / 2
                self.firstHoleY = rect.minY + (rect.height - spanH) / 2
            } else {
                self.holeCols = 0
                self.holeRows = 0
                self.firstHoleX = rect.midX
                self.firstHoleY = rect.midY
            }
        }

        /// targetXの近傍(±maxDistance)に有孔列があればその穴のX座標へスナップする
        func snappedHoleX(near targetX: CGFloat, maxDistance: CGFloat = 10) -> CGFloat {
            guard holeCols > 0 else { return targetX }
            let rawIndex = Int(((targetX - firstHoleX) / Self.holePitch).rounded())
            let idx = min(holeCols - 1, max(0, rawIndex))
            let candidate = firstHoleX + CGFloat(idx) * Self.holePitch
            return abs(candidate - targetX) <= maxDistance ? candidate : targetX
        }
    }

    /// デフォルト値
    private static let defaultBoardColor = BoardColor.black
    private static let defaultBackground = BackgroundMode.wall
    private static let defaultNeonColor = NeonColor.electricBlue
    private static let defaultNeonMotion = NeonMotion.flicker
    static let defaultNeonBrightness: Double = 0.88
    static let defaultGlowSpread: Double = 0.70
    static let defaultRoomDim: Double = 0.0
    static let defaultHoleSize: Double = 6.5
    static let defaultHookLip: Double = 5

    /// 共有スナップショット(ShelfShareView)の透かし文字色切替用。
    /// 透かしはボード外側の壁余白(wallMargin)右下隅に載るため、
    /// Transparent背景時はネオン点灯中または黒ボードなら暗背景扱い、
    /// Wall背景時は壁面減光(roomDim >= 0.45)のときのみ暗背景扱いとする
    /// (ShelfShareView側で WallPlugin.wall(in: settings).isDark と論理和を取る)
    static func isDarkBackground(in settings: ShelfSettings) -> Bool {
        let values = settings.plugins["pegboard-shelf"]?.values ?? [:]
        if resolvedBackground(values: values) == .transparent {
            return resolvedNeonBrightness(values: values) > 0.05
                || resolvedBoardColor(values: values) == .black
        }
        return resolvedRoomDim(values: values) >= 0.45
    }

    /// 外周余白の固定加算量(pt)。スライダー変更でウィンドウサイズを動かさないため固定
    private static let fixedPaddingInset: CGFloat = 44
    /// 黒スチール板の角丸半径(pt)
    fileprivate static let boardCornerRadius: CGFloat = 2.5

    let id = "pegboard-shelf"
    let displayName = "Pegboard"
    let category: ShelfPluginCategory = .shelf
    /// 構造系プラグインは既定で有効(スタイルを選んだ時点で
    /// 棚らしい見た目にする)
    let defaultEnabled = true
    /// 黒スチール有孔ボード+背面ネオンはpegboardスタイルの支え構造
    let shelfStyle: ShelfSettings.ShelfStyle? = .pegboard

    init() {
        Self.logger.info("plugin registered: pegboard-shelf ('Pegboard')")
    }

    var parameterSpecs: [PluginParameterSpec] {
        [
            .options(.init(
                id: Param.boardColor,
                label: "Board Color",
                choices: BoardColor.allCases.map { .init($0) },
                defaultValue: Self.defaultBoardColor.rawValue
            )),
            .options(.init(
                id: Param.background,
                label: "Background",
                choices: BackgroundMode.allCases.map { .init($0) },
                defaultValue: Self.defaultBackground.rawValue
            )),
            .options(.init(
                id: Param.neonColor,
                label: "Neon Color",
                choices: NeonColor.allCases.map { .init($0) },
                defaultValue: Self.defaultNeonColor.rawValue
            )),
            .options(.init(
                id: Param.neonMotion,
                label: "Neon Motion",
                choices: NeonMotion.allCases.map { .init($0) },
                defaultValue: Self.defaultNeonMotion.rawValue
            )),
            .slider(.init(
                id: Param.neonBrightness,
                label: "Neon Brightness",
                range: 0...1,
                step: 0.01,
                defaultValue: Self.defaultNeonBrightness
            )),
            .slider(.init(
                id: Param.glowSpread,
                label: "Glow Spread",
                range: 0...1,
                step: 0.01,
                defaultValue: Self.defaultGlowSpread
            )),
            .slider(.init(
                id: Param.roomDim,
                label: "Room Dim",
                range: 0...1,
                step: 0.01,
                defaultValue: Self.defaultRoomDim
            )),
            .slider(.init(
                id: Param.holeSize,
                label: "Hole Size",
                range: 4...10,
                step: 0.5,
                defaultValue: Self.defaultHoleSize
            )),
            .slider(.init(
                id: Param.hookLip,
                label: "Hook Lip",
                range: 0...8,
                step: 1,
                defaultValue: Self.defaultHookLip
            )),
        ]
    }

    // MARK: - (b) ジャケット面上への微細なネオンリム反射

    func jacketOverlay(context: ShelfPluginContext) -> AnyView? {
        let brightness = resolvedNeonBrightness(values: context.values)
        guard brightness > 0 else { return nil }
        let neon = resolvedNeonColor(values: context.values)
        if neon == .nowPlaying {
            return AnyView(
                PegboardAdaptiveJacketRimView(
                    cellIndex: context.cellIndex,
                    normalizedX: context.cellCenter.x,
                    normalizedY: context.cellCenter.y,
                    brightness: brightness
                )
            )
        }
        let localNeon = neon.sampledVividColor(
            normalizedX: context.cellCenter.x,
            normalizedY: context.cellCenter.y)
        return AnyView(
            ShelfPluginLayout.jacketShape(cellIndex: context.cellIndex)
                .strokeBorder(localNeon.opacity(0.14 * brightness), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
    }

    // MARK: - (d) セル接地影＋背面ネオンの微かな回り込み

    func transformCell(_ cell: AnyView, context: ShelfPluginContext) -> AnyView {
        let brightness = resolvedNeonBrightness(values: context.values)
        let grounded = cell
            .shadow(color: .black.opacity(0.65), radius: 9, x: 0, y: 5)
        guard brightness > 0 else { return AnyView(grounded) }
        let neon = resolvedNeonColor(values: context.values)
        if neon == .nowPlaying {
            return AnyView(
                grounded.modifier(
                    PegboardAdaptiveCellGlowModifier(
                        normalizedX: context.cellCenter.x,
                        normalizedY: context.cellCenter.y,
                        brightness: brightness
                    )
                )
            )
        }
        let localNeon = neon.sampledVividColor(
            normalizedX: context.cellCenter.x,
            normalizedY: context.cellCenter.y)
        return AnyView(
            grounded
                .shadow(color: localNeon.opacity(0.12 * brightness), radius: 5, x: 0, y: 0)
        )
    }

    // MARK: - (g) 外周余白への固定追加要求

    func shelfPaddingInsets(
        values: [String: PluginParameterValue]
    ) -> (edge: CGFloat, top: CGFloat, bottom: CGFloat) {
        (edge: Self.fixedPaddingInset,
         top: Self.fixedPaddingInset,
         bottom: Self.fixedPaddingInset)
    }

    // MARK: - 壁バックドロップ抑止(Transparent背景)

    func suppressesWallBackdrop(context: ShelfStructureContext) -> Bool {
        resolvedBackground(context: context) == .transparent
    }

    // MARK: - (e) グリッド背面(Metal 4パスHDR壁減光＋ネオン散乱＋黒スチール有孔ボード)

    func shelfBackdrop(context: ShelfStructureContext) -> AnyView? {
        let boardColor = resolvedBoardColor(values: context.values)
        let background = resolvedBackground(context: context)
        let neon = resolvedNeonColor(values: context.values)
        let motion = resolvedNeonMotion(values: context.values)
        let brightness = resolvedNeonBrightness(values: context.values)
        let spread = resolvedGlowSpread(values: context.values)
        let roomDim = resolvedRoomDim(context: context)
        let holeSize = resolvedHoleSize(values: context.values)
        let hookLip = resolvedHookLip(values: context.values)
        logAppliedOnce(
            boardColor: boardColor,
            background: background,
            neon: neon,
            motion: motion,
            brightness: brightness,
            spread: spread,
            roomDim: roomDim,
            holeSize: holeSize,
            hookLip: hookLip,
            columns: context.gridColumns,
            rows: context.gridRows)

        return AnyView(
            PegboardBackdropView(
                context: context,
                boardColor: boardColor,
                background: background,
                neon: neon,
                motion: motion,
                brightness: brightness,
                spread: spread,
                roomDim: roomDim,
                holeSize: holeSize,
                wallIsDark: WallPlugin.wall(in: context.settings).isDark
            )
            // 背面描画が空き領域のヒット判定を食わないよう保険を掛ける(必須)
            .allowsHitTesting(false)
        )
    }

    // MARK: - (f) グリッド前面(粉体塗装スチール製Jフック)

    func shelfOverlay(context: ShelfStructureContext) -> AnyView? {
        let lip = resolvedHookLip(values: context.values)
        guard lip > 0 else { return nil }

        let boardColor = resolvedBoardColor(values: context.values)
        let neon = resolvedNeonColor(values: context.values)
        let brightness = resolvedNeonBrightness(values: context.values)
        let roomDim = resolvedRoomDim(context: context)
        // セル下端から下へ伸びる短いスチール軸のクランプ規則
        let stemLength = min(
            7,
            max(0, context.rowSpacing - 2),
            max(0, context.bottomPadding - 2))

        if neon == .nowPlaying {
            return AnyView(
                PegboardAdaptiveHooksOverlayView(
                    context: context,
                    boardColor: boardColor,
                    lip: lip,
                    stemLength: stemLength,
                    brightness: brightness,
                    roomDim: roomDim
                )
                .allowsHitTesting(false)
            )
        }

        return AnyView(
            Self.makeHooksCanvas(
                context: context,
                boardColor: boardColor,
                neon: neon,
                adaptiveZones: nil,
                lip: lip,
                stemLength: stemLength,
                brightness: brightness,
                roomDim: roomDim
            )
            // フックがジャケットのタップ再生・D&D・右クリック・
            // ドロップゾーンのヒット判定を食わないようにする(必須)
            .allowsHitTesting(false)
        )
    }

    fileprivate static func makeHooksCanvas(
        context: ShelfStructureContext,
        boardColor: BoardColor,
        neon: NeonColor,
        adaptiveZones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)?,
        lip: CGFloat,
        stemLength: CGFloat,
        brightness: Double,
        roomDim: Double
    ) -> some View {
        let cell = context.cellSize
        return Canvas { gc, size in
            guard size.width > 0, size.height > 0, cell > 0 else { return }
            let geo = PegboardGeometry(context: context, canvasSize: size)
            let boardW = max(1, geo.boardRect.width)
            let boardH = max(1, geo.boardRect.height)

            for r in 0..<context.gridRows {
                let bottomY = context.topPadding
                    + CGFloat(r + 1) * cell
                    + CGFloat(r) * context.rowSpacing
                let normY = (bottomY - geo.boardRect.minY) / boardH
                for c in 0..<context.gridColumns {
                    let slotMinX = context.edgePadding
                        + CGFloat(c) * (cell + context.columnSpacing)
                    let leftX = geo.snappedHoleX(near: slotMinX + cell * 0.24)
                    let rightX = geo.snappedHoleX(near: slotMinX + cell * 0.76)

                    let leftNeon = neon.sampledVividColor(
                        normalizedX: (leftX - geo.boardRect.minX) / boardW,
                        normalizedY: normY,
                        adaptiveZones: adaptiveZones)
                    let rightNeon = neon.sampledVividColor(
                        normalizedX: (rightX - geo.boardRect.minX) / boardW,
                        normalizedY: normY,
                        adaptiveZones: adaptiveZones)

                    Self.paintJHook(
                        gc,
                        centerX: leftX,
                        bottomY: bottomY,
                        lip: lip,
                        stemLength: stemLength,
                        boardColor: boardColor,
                        localNeon: leftNeon,
                        brightness: brightness,
                        roomDim: roomDim)
                    Self.paintJHook(
                        gc,
                        centerX: rightX,
                        bottomY: bottomY,
                        lip: lip,
                        stemLength: stemLength,
                        boardColor: boardColor,
                        localNeon: rightNeon,
                        brightness: brightness,
                        roomDim: roomDim)
                }
            }
        }
    }

    // MARK: - オーバーレイ描画ヘルパー(Jフック)

    /// 粉体塗装スチール製Jフック1本を描く(ブラック / ホワイト)。
    /// 影 → 細身スチール軸 → 前唇 → 上端ハイライト →
    /// 点灯時の局所ゾーンネオン下縁反射の順で重ねる
    private static func paintJHook(
        _ gc: GraphicsContext,
        centerX: CGFloat,
        bottomY: CGFloat,
        lip: CGFloat,
        stemLength: CGFloat,
        boardColor: BoardColor,
        localNeon: Color,
        brightness: Double,
        roomDim: Double
    ) {
        let lipWidth: CGFloat = 7
        let stemWidth: CGFloat = 3.6
        let cradleBelow: CGFloat = min(2, stemLength)
        let lipRect = CGRect(
            x: centerX - lipWidth / 2,
            y: bottomY - lip,
            width: lipWidth,
            height: lip + cradleBelow)

        switch boardColor {
        case .black:
            // 1. 控えめな接地影
            if stemLength > 0 {
                let stemRect = CGRect(
                    x: centerX - stemWidth / 2,
                    y: bottomY,
                    width: stemWidth,
                    height: stemLength)
                gc.fill(
                    Path(roundedRect: stemRect.offsetBy(dx: 0.8, dy: 1.2), cornerRadius: 1.2),
                    with: .color(.black.opacity(0.60)))
            }
            gc.fill(
                Path(roundedRect: lipRect.offsetBy(dx: 0.8, dy: 1.2), cornerRadius: 1.5),
                with: .color(.black.opacity(0.55)))

            // 2. セル下端から下へ伸びる細いマット黒スチール軸
            if stemLength > 0 {
                let stemRect = CGRect(
                    x: centerX - stemWidth / 2,
                    y: bottomY,
                    width: stemWidth,
                    height: stemLength)
                gc.fill(
                    Path(roundedRect: stemRect, cornerRadius: 1.2),
                    with: .color(Color(red: 0.06, green: 0.065, blue: 0.085)))
            }

            // 3. ジャケット下端へlip分重なるマット黒スチール前唇
            let lipPath = Path(roundedRect: lipRect, cornerRadius: 1.4)
            gc.fill(
                lipPath,
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.14, green: 0.15, blue: 0.19),
                        Color(red: 0.05, green: 0.055, blue: 0.075),
                    ]),
                    startPoint: CGPoint(x: lipRect.midX, y: lipRect.minY),
                    endPoint: CGPoint(x: lipRect.midX, y: lipRect.maxY)))

            // 4. 上端折り返しのシャープな金属ハイライト
            gc.fill(
                Path(CGRect(
                    x: lipRect.minX + 0.8,
                    y: lipRect.minY + 0.3,
                    width: lipRect.width - 1.6,
                    height: 0.9)),
                with: .color(.white.opacity(0.22)))

            // 5. 点灯時の局所ゾーンネオン下縁反射
            if brightness > 0 {
                gc.fill(
                    Path(CGRect(
                        x: lipRect.minX + 0.8,
                        y: lipRect.maxY - 1.0,
                        width: lipRect.width - 1.6,
                        height: 0.9)),
                    with: .color(localNeon.opacity(0.40 * brightness)))
            }

        case .white:
            let dimShift = 0.08 * roomDim
            let coolShift = 0.015 * roomDim
            let outlineColor = Color(red: 0.45, green: 0.48, blue: 0.55).opacity(0.45)
            let stemColor = Color(
                red: max(0, 0xDC / 255.0 - dimShift - coolShift),
                green: max(0, 0xDF / 255.0 - dimShift - coolShift * 0.5),
                blue: max(0, 0xE6 / 255.0 - dimShift * 0.85))
            let lipTopColor = Color(
                red: max(0, 0xEC / 255.0 - dimShift - coolShift),
                green: max(0, 0xEE / 255.0 - dimShift - coolShift * 0.5),
                blue: max(0, 0xF2 / 255.0 - dimShift * 0.85))
            let lipBottomColor = Color(
                red: max(0, 0xCF / 255.0 - dimShift - coolShift),
                green: max(0, 0xD4 / 255.0 - dimShift - coolShift * 0.5),
                blue: max(0, 0xDE / 255.0 - dimShift * 0.85))

            // 1. 柔らかなダークドロップシャドウ
            if stemLength > 0 {
                let stemRect = CGRect(
                    x: centerX - stemWidth / 2,
                    y: bottomY,
                    width: stemWidth,
                    height: stemLength)
                gc.fill(
                    Path(roundedRect: stemRect.offsetBy(dx: 0.8, dy: 1.2), cornerRadius: 1.2),
                    with: .color(.black.opacity(0.35)))
            }
            gc.fill(
                Path(roundedRect: lipRect.offsetBy(dx: 0.8, dy: 1.2), cornerRadius: 1.5),
                with: .color(.black.opacity(0.32)))

            // 2. セル下端から下へ伸びるマット白粉体塗装スチール軸
            if stemLength > 0 {
                let stemRect = CGRect(
                    x: centerX - stemWidth / 2,
                    y: bottomY,
                    width: stemWidth,
                    height: stemLength)
                let stemPath = Path(roundedRect: stemRect, cornerRadius: 1.2)
                gc.fill(stemPath, with: .color(stemColor))
                gc.stroke(stemPath, with: .color(outlineColor), lineWidth: 0.5)
            }

            // 3. ジャケット下端へlip分重なるマット白前唇 (#ECEEF2 -> #CFD4DE、壁面減光時は微かに柔らかくクール寄り) + クールグレー縁取り
            let lipPath = Path(roundedRect: lipRect, cornerRadius: 1.4)
            gc.fill(
                lipPath,
                with: .linearGradient(
                    Gradient(colors: [lipTopColor, lipBottomColor]),
                    startPoint: CGPoint(x: lipRect.midX, y: lipRect.minY),
                    endPoint: CGPoint(x: lipRect.midX, y: lipRect.maxY)))
            gc.stroke(lipPath, with: .color(outlineColor), lineWidth: 0.6)

            // 4. 上端折り返しのシャープな白スペキュラライン
            gc.fill(
                Path(CGRect(
                    x: lipRect.minX + 0.8,
                    y: lipRect.minY + 0.35,
                    width: lipRect.width - 1.6,
                    height: 0.9)),
                with: .color(.white.opacity(0.85 - 0.15 * roomDim)))

            // 5. 点灯時の局所ゾーンネオン下縁反射
            if brightness > 0 {
                gc.fill(
                    Path(CGRect(
                        x: lipRect.minX + 0.8,
                        y: lipRect.maxY - 1.0,
                        width: lipRect.width - 1.6,
                        height: 0.9)),
                    with: .color(localNeon.opacity(0.45 * brightness)))
            }
        }
    }

    // MARK: - パラメータ解決

    private func resolvedBoardColor(values: [String: PluginParameterValue]) -> BoardColor {
        Self.resolvedBoardColor(values: values)
    }

    private static func resolvedBoardColor(values: [String: PluginParameterValue]) -> BoardColor {
        let raw = values[Param.boardColor]?.string ?? Self.defaultBoardColor.rawValue
        return BoardColor(rawValue: raw) ?? Self.defaultBoardColor
    }

    private func resolvedBackground(context: ShelfStructureContext) -> BackgroundMode {
        Self.resolvedBackground(values: context.values)
    }

    private static func resolvedBackground(values: [String: PluginParameterValue]) -> BackgroundMode {
        let raw = values[Param.background]?.string ?? Self.defaultBackground.rawValue
        return BackgroundMode(rawValue: raw) ?? Self.defaultBackground
    }

    private func resolvedNeonColor(values: [String: PluginParameterValue]) -> NeonColor {
        let raw = values[Param.neonColor]?.string ?? Self.defaultNeonColor.rawValue
        return NeonColor(rawValue: raw) ?? Self.defaultNeonColor
    }

    private func resolvedNeonMotion(values: [String: PluginParameterValue]) -> NeonMotion {
        let raw = values[Param.neonMotion]?.string ?? Self.defaultNeonMotion.rawValue
        return NeonMotion(rawValue: raw) ?? Self.defaultNeonMotion
    }

    private func resolvedNeonBrightness(values: [String: PluginParameterValue]) -> Double {
        Self.resolvedNeonBrightness(values: values)
    }

    private static func resolvedNeonBrightness(values: [String: PluginParameterValue]) -> Double {
        min(1, max(0, values[Param.neonBrightness]?.number ?? Self.defaultNeonBrightness))
    }

    private func resolvedGlowSpread(values: [String: PluginParameterValue]) -> Double {
        min(1, max(0, values[Param.glowSpread]?.number ?? Self.defaultGlowSpread))
    }

    private func resolvedRoomDim(context: ShelfStructureContext) -> Double {
        Self.resolvedRoomDim(values: context.values)
    }

    private static func resolvedRoomDim(values: [String: PluginParameterValue]) -> Double {
        min(1, max(0, values[Param.roomDim]?.number ?? Self.defaultRoomDim))
    }

    private func resolvedHoleSize(values: [String: PluginParameterValue]) -> CGFloat {
        min(10, max(4, CGFloat(values[Param.holeSize]?.number ?? Self.defaultHoleSize)))
    }

    private func resolvedHookLip(values: [String: PluginParameterValue]) -> CGFloat {
        min(8, max(0, CGFloat(values[Param.hookLip]?.number ?? Self.defaultHookLip)))
    }

    /// プロセス内で最初の1回だけ解決値を記録する
    /// (描画のたびに呼ばれるので毎回ログは出さない。
    ///  有効/無効とパラメータ確定のログはSettingsView側が出す)
    private static var didLogApplied = false
    private func logAppliedOnce(
        boardColor: BoardColor,
        background: BackgroundMode,
        neon: NeonColor,
        motion: NeonMotion,
        brightness: Double,
        spread: Double,
        roomDim: Double,
        holeSize: CGFloat,
        hookLip: CGFloat,
        columns: Int,
        rows: Int
    ) {
        guard !Self.didLogApplied else { return }
        Self.didLogApplied = true
        Self.logger.notice("pegboard-shelf applied: board=\(boardColor.rawValue, privacy: .public) bg=\(background.rawValue, privacy: .public) neon=\(neon.rawValue, privacy: .public) motion=\(motion.rawValue, privacy: .public) brightness=\(brightness, privacy: .public) spread=\(spread, privacy: .public) roomDim=\(roomDim, privacy: .public) holeSize=\(holeSize, privacy: .public) hookLip=\(hookLip, privacy: .public) grid=\(columns, privacy: .public)x\(rows, privacy: .public)")
    }
}

// MARK: - Now Playing Adaptive Leaf Views

/// `neon == .nowPlaying` のときのみ再生中パレット変化を購読するジャケットリム用リーフビュー。
/// ShelfView / AlbumSlotView 全体を再評価させないための分離。
private struct PegboardAdaptiveJacketRimView: View {
    let cellIndex: Int
    let normalizedX: CGFloat
    let normalizedY: CGFloat
    let brightness: Double

    @ObservedObject private var neonTracker = NowPlayingNeonTracker.shared

    var body: some View {
        let localNeon = PegboardShelfPlugin.NeonColor.nowPlaying.sampledVividColor(
            normalizedX: normalizedX,
            normalizedY: normalizedY,
            adaptiveZones: neonTracker.adaptiveZones)
        ShelfPluginLayout.jacketShape(cellIndex: cellIndex)
            .strokeBorder(localNeon.opacity(0.14 * brightness), lineWidth: 0.75)
            .allowsHitTesting(false)
    }
}

/// `neon == .nowPlaying` のときのみ再生中パレット変化を購読するセル影用モディファイア。
private struct PegboardAdaptiveCellGlowModifier: ViewModifier {
    let normalizedX: CGFloat
    let normalizedY: CGFloat
    let brightness: Double

    @ObservedObject private var neonTracker = NowPlayingNeonTracker.shared

    func body(content: Content) -> some View {
        let localNeon = PegboardShelfPlugin.NeonColor.nowPlaying.sampledVividColor(
            normalizedX: normalizedX,
            normalizedY: normalizedY,
            adaptiveZones: neonTracker.adaptiveZones)
        content
            .shadow(color: localNeon.opacity(0.12 * brightness), radius: 5, x: 0, y: 0)
    }
}

/// `neon == .nowPlaying` のときのみ再生中パレット変化を購読する J フック用リーフビュー。
private struct PegboardAdaptiveHooksOverlayView: View {
    let context: ShelfStructureContext
    let boardColor: PegboardShelfPlugin.BoardColor
    let lip: CGFloat
    let stemLength: CGFloat
    let brightness: Double
    let roomDim: Double

    @ObservedObject private var neonTracker = NowPlayingNeonTracker.shared

    var body: some View {
        PegboardShelfPlugin.makeHooksCanvas(
            context: context,
            boardColor: boardColor,
            neon: .nowPlaying,
            adaptiveZones: neonTracker.adaptiveZones,
            lip: lip,
            stemLength: stemLength,
            brightness: brightness,
            roomDim: roomDim
        )
    }
}

// MARK: - Metal Backdrop View

/// Metalレンダラが生成した3レイヤー(wallDim / wallNeon / boardFinal)を
/// WallPluginの直上(またはTransparent時はデスクトップ直上)へ合成するビュー。
/// .compositingGroup() や .drawingGroup() を付けないことで、
/// Wallモードでは .multiply / .screen が親ZStackのWallPluginに対して直接ブレンドされる
/// (ライブShelfViewとShelfShareViewのImageRendererの両方で同一合成を維持)。
/// TimelineView と再生・タップ購読をこのリーフビュー内へ閉じ込め、
/// ShelfView / AlbumSlotView の再評価を一切起こさない。
private struct PegboardBackdropView: View {

    let context: ShelfStructureContext
    let boardColor: PegboardShelfPlugin.BoardColor
    let background: PegboardShelfPlugin.BackgroundMode
    let neon: PegboardShelfPlugin.NeonColor
    let motion: PegboardShelfPlugin.NeonMotion
    let brightness: Double
    let spread: Double
    let roomDim: Double
    let holeSize: CGFloat
    let wallIsDark: Bool

    @Environment(\.displayScale) private var displayScale
    @ObservedObject private var neonTracker = NowPlayingNeonTracker.shared
    @ObservedObject private var interactionBus = PegboardInteractionBus.shared

    /// ImageRenderer (ShelfShareView) は .onAppear を発火しないため、
    /// 未出現状態では常に intensity=1.0 / colorPhase=0.0 の鮮明な静的フレームを描く。
    @State private var hasAppeared = false
    @State private var ignitionStart: Date? = nil
    @State private var wasLit: Bool = false
    /// タップ波紋終了後に TimelineView を自動停止させるための再評価トリガ
    @State private var pulseCleanupTick: Int = 0

    var body: some View {
        let canvasSize = PegboardShelfPlugin.PegboardGeometry.canvasSize(context: context)
        let geo = PegboardShelfPlugin.PegboardGeometry(context: context, canvasSize: canvasSize)
        let now = Date()
        let _ = pulseCleanupTick
        let hasActivePulse: Bool = if let pulse = interactionBus.latestPulse {
            now.timeIntervalSince(pulse.timestamp) < 0.75
        } else {
            false
        }
        let hasActiveIgnition: Bool = if let start = ignitionStart {
            now.timeIntervalSince(start) < 0.70
        } else {
            false
        }
        let isTimelinePaused = !hasAppeared
            || neonTracker.isAppHidden
            || brightness <= 0.001
            || (motion == .staticLight && !hasActivePulse && !hasActiveIgnition)
        let tickInterval: TimeInterval = (motion == .flow && !hasActivePulse && !hasActiveIgnition)
            ? (1.0 / 8.0)
            : (1.0 / 30.0)

        TimelineView(.animation(minimumInterval: tickInterval, paused: isTimelinePaused)) { timeline in
            backdropFrame(
                at: timeline.date,
                canvasSize: canvasSize,
                geo: geo
            )
        }
        .onAppear {
            hasAppeared = true
            let isLit = brightness > 0.001
            wasLit = isLit
            if motion == .flicker && isLit {
                ignitionStart = Date()
            }
        }
        .onChange(of: brightness > 0.001) { _, isLit in
            if !wasLit && isLit && motion == .flicker {
                ignitionStart = Date()
            } else if !isLit {
                ignitionStart = nil
            }
            wasLit = isLit
        }
        .task(id: ignitionStart) {
            guard ignitionStart != nil else { return }
            try? await Task.sleep(for: .milliseconds(720))
            guard !Task.isCancelled else { return }
            ignitionStart = nil
        }
        .task(id: interactionBus.latestPulse?.id) {
            guard interactionBus.latestPulse != nil else { return }
            try? await Task.sleep(for: .milliseconds(780))
            guard !Task.isCancelled else { return }
            pulseCleanupTick &+= 1
        }
    }

    @ViewBuilder
    private func backdropFrame(
        at date: Date,
        canvasSize: CGSize,
        geo: PegboardShelfPlugin.PegboardGeometry
    ) -> some View {
        let activeZones = (neon == .nowPlaying) ? neonTracker.adaptiveZones : neon.linearZoneRGBs
        let t = date.timeIntervalSinceReferenceDate
        let colorPhase: Double = (hasAppeared && motion == .flow && brightness > 0.001)
            ? max(0.001, PegboardNeonWave.flowPhase(time: t, isPlaying: neonTracker.isPlaying))
            : 0.0

        let neonIntensity: Double = computeNeonIntensity(at: date, time: t)

        let request = makeRenderRequest(
            canvasSize: canvasSize,
            geo: geo,
            zones: activeZones,
            brightness: brightness,
            colorPhase: colorPhase
        )

        let needsCrossFade = brightness > 0.001 && neonIntensity < 0.999
        let offLayers: PegboardMetalRenderer.RenderedLayers? = needsCrossFade
            ? PegboardMetalRenderer.shared.render(
                makeRenderRequest(
                    canvasSize: canvasSize,
                    geo: geo,
                    zones: activeZones,
                    brightness: 0.0,
                    colorPhase: 0.0
                )
            )
            : nil

        ZStack {
            if let layers = PegboardMetalRenderer.shared.render(request) {
                if layers.isTransparentWall {
                    Image(decorative: layers.wallDim, scale: layers.scale)
                        .resizable()
                    if brightness > 0.001 && neonIntensity > 0.001 {
                        Image(decorative: layers.wallNeon, scale: layers.scale)
                            .resizable()
                            .opacity(neonIntensity)
                    }
                    boardLayers(layers: layers, offLayers: offLayers, neonIntensity: neonIntensity)
                } else {
                    Image(decorative: layers.wallDim, scale: layers.scale)
                        .resizable()
                        .blendMode(.multiply)
                    if brightness > 0.001 && neonIntensity > 0.001 {
                        Image(decorative: layers.wallNeon, scale: layers.scale)
                            .resizable()
                            .blendMode(.screen)
                            .opacity(neonIntensity)
                    }
                    boardLayers(layers: layers, offLayers: offLayers, neonIntensity: neonIntensity)
                }
            } else {
                fallbackBackdrop(geo: geo, activeZones: activeZones, neonIntensity: neonIntensity)
            }

            if hasAppeared,
               brightness > 0.001,
               let pulse = interactionBus.latestPulse,
               pulse.columns == context.gridColumns,
               pulse.rows == context.gridRows {
                let age = date.timeIntervalSince(pulse.timestamp)
                if age >= 0.0 && age < 0.70 {
                    tapRippleOverlay(
                        pulse: pulse,
                        age: age,
                        geo: geo,
                        activeZones: activeZones,
                        neonIntensity: neonIntensity
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func boardLayers(
        layers: PegboardMetalRenderer.RenderedLayers,
        offLayers: PegboardMetalRenderer.RenderedLayers?,
        neonIntensity: Double
    ) -> some View {
        if let offLayers, brightness > 0.001, neonIntensity < 0.999 {
            Image(decorative: offLayers.boardFinal, scale: offLayers.scale)
                .resizable()
            if neonIntensity > 0.001 {
                Image(decorative: layers.boardFinal, scale: layers.scale)
                    .resizable()
                    .opacity(neonIntensity)
            }
        } else {
            Image(decorative: layers.boardFinal, scale: layers.scale)
                .resizable()
        }
    }

    private func computeNeonIntensity(at date: Date, time t: Double) -> Double {
        guard hasAppeared, brightness > 0.001 else { return 1.0 }
        let base: Double
        switch motion {
        case .staticLight, .flow:
            base = 1.0
        case .flicker:
            base = PegboardNeonWave.flickerIntensity(time: t, isPlaying: neonTracker.isPlaying)
        case .breathe:
            base = PegboardNeonWave.breatheIntensity(time: t, isPlaying: neonTracker.isPlaying)
        }
        let ignition: Double = if let start = ignitionStart {
            PegboardNeonWave.ignitionFactor(elapsed: date.timeIntervalSince(start))
        } else {
            1.0
        }
        return min(1.0, max(0.0, base * ignition))
    }

    private func makeRenderRequest(
        canvasSize: CGSize,
        geo: PegboardShelfPlugin.PegboardGeometry,
        zones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>),
        brightness: Double,
        colorPhase: Double
    ) -> PegboardMetalRenderer.RenderRequest {
        PegboardMetalRenderer.RenderRequest(
            canvasSize: canvasSize,
            displayScale: displayScale,
            boardRect: geo.boardRect,
            cornerRadius: PegboardShelfPlugin.boardCornerRadius,
            firstHole: CGPoint(x: geo.firstHoleX, y: geo.firstHoleY),
            holePitch: PegboardShelfPlugin.PegboardGeometry.holePitch,
            holeRadius: holeSize * 0.5,
            holeCols: geo.holeCols,
            holeRows: geo.holeRows,
            neonRGB1: zones.0,
            neonRGB2: zones.1,
            neonRGB3: zones.2,
            brightness: brightness,
            spread: spread,
            roomDim: roomDim,
            wallIsDark: wallIsDark,
            boardIsWhite: boardColor == .white,
            transparentWall: background == .transparent,
            colorPhase: colorPhase
        )
    }

    /// アルバムタップ時にスロット背面からボード全体へ拡がるネオン衝撃波リング。
    @ViewBuilder
    private func tapRippleOverlay(
        pulse: PegboardInteractionBus.TapPulse,
        age: Double,
        geo: PegboardShelfPlugin.PegboardGeometry,
        activeZones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>),
        neonIntensity: Double
    ) -> some View {
        let cols = max(1, context.gridColumns)
        let col = pulse.slotIndex % cols
        let row = pulse.slotIndex / cols
        if col >= 0, col < context.gridColumns, row >= 0, row < context.gridRows {
            let cell = context.cellSize
            let cx = context.edgePadding + CGFloat(col) * (cell + context.columnSpacing) + cell * 0.5
            let cy = context.topPadding + CGFloat(row) * (cell + context.rowSpacing) + cell * 0.5
            let normX = (cx - geo.boardRect.minX) / max(1, geo.boardRect.width)
            let normY = (cy - geo.boardRect.minY) / max(1, geo.boardRect.height)
            let rippleColor = neon.sampledVividColor(
                normalizedX: normX,
                normalizedY: normY,
                adaptiveZones: neon == .nowPlaying ? activeZones : nil)

            let progress = min(1.0, max(0.0, age / 0.70))
            let eased = 1.0 - pow(1.0 - progress, 2.4)
            let ringRadius = cell * (0.35 + 1.10 * CGFloat(eased))
            let attack = min(1.0, age / 0.04)
            let fade = attack * pow(max(0.0, 1.0 - progress), 1.8) * brightness * max(0.35, neonIntensity)

            Canvas { gc, _ in
                let boardPath = Path(
                    roundedRect: geo.boardRect,
                    cornerRadius: PegboardShelfPlugin.boardCornerRadius)
                gc.clip(to: boardPath)
                let gradient = Gradient(stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: 0.46),
                    .init(color: rippleColor.opacity(0.45 * fade), location: 0.70),
                    .init(color: rippleColor.opacity(0.82 * fade), location: 0.82),
                    .init(color: rippleColor.opacity(0.28 * fade), location: 0.92),
                    .init(color: .clear, location: 1.0),
                ])
                gc.fill(
                    boardPath,
                    with: .radialGradient(
                        gradient,
                        center: CGPoint(x: cx, y: cy),
                        startRadius: 0,
                        endRadius: max(1, ringRadius)
                    )
                )
            }
            .blendMode(background == .transparent ? .normal : .screen)
            .allowsHitTesting(false)
        }
    }

    /// Metalが利用できない環境向けの最小SwiftUIフォールバック
    @ViewBuilder
    private func fallbackBackdrop(
        geo: PegboardShelfPlugin.PegboardGeometry,
        activeZones: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>),
        neonIntensity: Double
    ) -> some View {
        let localNeon = neon.sampledVividColor(
            normalizedX: 0.5,
            normalizedY: 0.5,
            adaptiveZones: neon == .nowPlaying ? activeZones : nil)
        let effectiveBrightness = brightness * neonIntensity
        let boardFill: Color = if boardColor == .white {
            roomDim > 0.001
                ? Color(
                    red: 0.92 - 0.09 * roomDim,
                    green: 0.92 - 0.08 * roomDim,
                    blue: 0.91 - 0.04 * roomDim)
                : Color(red: 0.92, green: 0.92, blue: 0.91)
        } else {
            Color(red: 0.05, green: 0.055, blue: 0.07)
        }
        ZStack {
            if background != .transparent && roomDim > 0.001 {
                Color.black
                    .opacity(0.75 * roomDim)
            }
            RoundedRectangle(cornerRadius: PegboardShelfPlugin.boardCornerRadius)
                .fill(boardFill)
                .overlay {
                    if effectiveBrightness > 0.001 {
                        RoundedRectangle(cornerRadius: PegboardShelfPlugin.boardCornerRadius)
                            .strokeBorder(localNeon.opacity(0.45 * effectiveBrightness), lineWidth: 1.5)
                    }
                }
                .shadow(color: .black.opacity(0.65), radius: 8, x: 0, y: 4)
                .shadow(
                    color: effectiveBrightness > 0.001 ? localNeon.opacity(0.55 * effectiveBrightness) : .clear,
                    radius: 12 + 12 * spread,
                    x: 0,
                    y: 0
                )
                .padding(geo.wallMargin)
        }
    }
}
