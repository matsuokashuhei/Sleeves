//
//  SlatWallPlugin.swift
//  Sleeves
//
//  プラグイン「スラットウォール」(構造系、shelfStyle=.slatWall)。
//  北欧モダンなオーディオルーム向けの木製縦スラット壁パネルを描く。
//  WallPlugin が描く壁(または Wall=None 時の完全透過デスクトップ)の上に
//  等間隔の縦木目スラットを左右対称に並べ、各スロット上部にスリムな金属製
//  間接LEDライトバー、下部に極薄L字リップ金属レッジを配する。
//  上部LEDバーからの間接グレージング光は木製スラット(shelfBackdrop)と
//  レコードジャケット表面(jacketOverlay)の双方へ同一の色温度・減衰で照射する。
//
//  座標はすべて「padding適用済みグリッドの左上原点」
//  (=ShelfStructureContextの定義するフレーム)で計算する。
//   - 外周余白の固定要求: shelfPaddingInsetsで(edge: 26, top: 34, bottom: 26)を要求
//     (スライダー操作でウィンドウサイズを変えない)。
//   - 間隔の固定要求: shelfSpacingInsetで(column: 14, row: 34)を要求し、
//     隣接レッジ・ライトバーの干渉を防ぎつつ行間のLEDバー＋グレージング光の帯を確保する。
//   - スロット垂直オフセット: slotContentOffsetで(0, +3)を返し、上部ライトバー直下に
//     木製リブを照らす間接光の抜けを確保する(dy >= 0のため上辺ドラッグ帯と安全に両立)。
//   - WallPlugin 連動: suppressesWallBackdrop / prefersDarkWatermark は既定(false)を継承。
//     Wall=None 時はスラット間の隙間を完全透過(alpha=0)とし、影・光もスラット面へクリップする。
//   - スナップショット安全: context.isSnapshot == true または消灯時は
//     PlaybackMonitor.shared を生成せず完全静的ビューで描く。
//

import SwiftUI
import os

struct SlatWallPlugin: ShelfPlugin {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "Plugins")

    /// パラメータID。PluginState.valuesの永続化キーになるので一度決めたら変更しない
    private enum Param {
        static let wood = "slat-wood"
        static let lipFinish = "slat-lip"
        static let lightTone = "slat-light-tone"
        static let density = "slat-density"
        static let lightIntensity = "slat-light"
    }

    /// 金属レッジ・ライトバーの仕上げ。rawValueはsettings.jsonの永続化値
    enum LedgeFinish: String, CaseIterable, PluginOption {
        case black = "black"
        case brass = "brass"
        case aluminum = "aluminum"

        var label: String {
            switch self {
            case .black: return "Matte Black"
            case .brass: return "Brushed Brass"
            case .aluminum: return "Silver Aluminum"
            }
        }

        var icon: PluginParameterSpec.Options.Choice.Icon? {
            switch self {
            case .black:
                return .color(red: 0.12, green: 0.12, blue: 0.13)
            case .brass:
                return .color(red: 0.78, green: 0.63, blue: 0.34)
            case .aluminum:
                return .color(red: 0.78, green: 0.80, blue: 0.83)
            }
        }

        /// 仕上げ別の金属パレット(描画ループ内の分岐を排除するため構造化)
        fileprivate struct Palette {
            let barTop: Color
            let barMid: Color
            let barBottom: Color
            let ledgeTop: Color
            let ledgeMid: Color
            let ledgeBottom: Color
            let flangeTop: Color
            let flangeBottom: Color
            let topSpecular: Color
            let endCapShade: Color
            let screwHead: Color
            let screwHighlight: Color
            let bottomRimOpacity: Double
        }

        fileprivate var palette: Palette {
            switch self {
            case .black:
                return Palette(
                    barTop: Color(red: 0.22, green: 0.22, blue: 0.23),
                    barMid: Color(red: 0.11, green: 0.11, blue: 0.12),
                    barBottom: Color(red: 0.06, green: 0.06, blue: 0.07),
                    ledgeTop: Color(red: 0.21, green: 0.21, blue: 0.22),
                    ledgeMid: Color(red: 0.11, green: 0.11, blue: 0.12),
                    ledgeBottom: Color(red: 0.06, green: 0.06, blue: 0.07),
                    flangeTop: Color(red: 0.14, green: 0.14, blue: 0.15),
                    flangeBottom: Color(red: 0.08, green: 0.08, blue: 0.09),
                    topSpecular: Color.white.opacity(0.24),
                    endCapShade: Color.black.opacity(0.45),
                    screwHead: Color(red: 0.26, green: 0.26, blue: 0.28),
                    screwHighlight: Color.white.opacity(0.35),
                    bottomRimOpacity: 0.55
                )
            case .brass:
                return Palette(
                    barTop: Color(red: 0.86, green: 0.72, blue: 0.42),
                    barMid: Color(red: 0.68, green: 0.53, blue: 0.25),
                    barBottom: Color(red: 0.44, green: 0.33, blue: 0.14),
                    ledgeTop: Color(red: 0.84, green: 0.70, blue: 0.40),
                    ledgeMid: Color(red: 0.66, green: 0.51, blue: 0.24),
                    ledgeBottom: Color(red: 0.42, green: 0.31, blue: 0.13),
                    flangeTop: Color(red: 0.58, green: 0.45, blue: 0.22),
                    flangeBottom: Color(red: 0.38, green: 0.29, blue: 0.13),
                    topSpecular: Color(red: 1.0, green: 0.96, blue: 0.80).opacity(0.55),
                    endCapShade: Color(red: 0.24, green: 0.16, blue: 0.05).opacity(0.42),
                    screwHead: Color(red: 0.78, green: 0.64, blue: 0.34),
                    screwHighlight: Color(red: 1.0, green: 0.97, blue: 0.84).opacity(0.55),
                    bottomRimOpacity: 0.42
                )
            case .aluminum:
                return Palette(
                    barTop: Color(red: 0.86, green: 0.88, blue: 0.90),
                    barMid: Color(red: 0.70, green: 0.73, blue: 0.76),
                    barBottom: Color(red: 0.48, green: 0.50, blue: 0.54),
                    ledgeTop: Color(red: 0.84, green: 0.86, blue: 0.89),
                    ledgeMid: Color(red: 0.68, green: 0.70, blue: 0.74),
                    ledgeBottom: Color(red: 0.46, green: 0.48, blue: 0.52),
                    flangeTop: Color(red: 0.62, green: 0.64, blue: 0.68),
                    flangeBottom: Color(red: 0.45, green: 0.47, blue: 0.50),
                    topSpecular: Color.white.opacity(0.62),
                    endCapShade: Color(red: 0.18, green: 0.20, blue: 0.24).opacity(0.36),
                    screwHead: Color(red: 0.76, green: 0.78, blue: 0.82),
                    screwHighlight: Color.white.opacity(0.60),
                    bottomRimOpacity: 0.38
                )
            }
        }
    }

    /// 間接LEDの色温度トーン。rawValueはsettings.jsonの永続化値
    enum LightTone: String, CaseIterable, PluginOption {
        case warm = "warm"
        case neutral = "neutral"
        case amber = "amber"

        var label: String {
            switch self {
            case .warm: return "Warm 2700K"
            case .neutral: return "Soft 4000K"
            case .amber: return "Listening Bar"
            }
        }

        var icon: PluginParameterSpec.Options.Choice.Icon? {
            switch self {
            case .warm:
                return .color(red: 1.00, green: 0.80, blue: 0.45)
            case .neutral:
                return .color(red: 1.00, green: 0.94, blue: 0.84)
            case .amber:
                return .color(red: 0.98, green: 0.58, blue: 0.20)
            }
        }

        fileprivate struct Palette {
            let coreColor: Color
            let grazingBright: Color
            let grazingMid: Color
            let grazingTail: Color
            let feltScatter: Color
            let rimGlow: Color
            let playingAccent: Color
        }

        fileprivate var palette: Palette {
            switch self {
            case .warm:
                return Palette(
                    coreColor: Color(red: 1.00, green: 0.95, blue: 0.82),
                    grazingBright: Color(red: 1.00, green: 0.84, blue: 0.52),
                    grazingMid: Color(red: 0.96, green: 0.68, blue: 0.30),
                    grazingTail: Color(red: 0.78, green: 0.46, blue: 0.16),
                    feltScatter: Color(red: 0.86, green: 0.58, blue: 0.24),
                    rimGlow: Color(red: 1.00, green: 0.91, blue: 0.70),
                    playingAccent: Color(red: 1.00, green: 0.76, blue: 0.36)
                )
            case .neutral:
                return Palette(
                    coreColor: Color(red: 1.00, green: 0.99, blue: 0.96),
                    grazingBright: Color(red: 1.00, green: 0.95, blue: 0.86),
                    grazingMid: Color(red: 0.95, green: 0.87, blue: 0.74),
                    grazingTail: Color(red: 0.76, green: 0.67, blue: 0.55),
                    feltScatter: Color(red: 0.82, green: 0.76, blue: 0.66),
                    rimGlow: Color(red: 1.00, green: 0.97, blue: 0.90),
                    playingAccent: Color(red: 1.00, green: 0.91, blue: 0.76)
                )
            case .amber:
                return Palette(
                    coreColor: Color(red: 1.00, green: 0.85, blue: 0.56),
                    grazingBright: Color(red: 1.00, green: 0.66, blue: 0.24),
                    grazingMid: Color(red: 0.92, green: 0.46, blue: 0.12),
                    grazingTail: Color(red: 0.68, green: 0.28, blue: 0.06),
                    feltScatter: Color(red: 0.80, green: 0.38, blue: 0.10),
                    rimGlow: Color(red: 1.00, green: 0.76, blue: 0.40),
                    playingAccent: Color(red: 1.00, green: 0.58, blue: 0.18)
                )
            }
        }
    }

    /// バックドロップとオーバーレイで共有するレイアウト幾何
    struct SlatWallGeometry {
        static let paddingInsets: (edge: CGFloat, top: CGFloat, bottom: CGFloat) = (26, 34, 26)
        static let spacingInset: (column: CGFloat, row: CGFloat) = (14, 34)
        static let slotOffset = CGSize(width: 0, height: 3)

        static let barGapAboveSlot: CGFloat = 13.0
        static let barHeight: CGFloat = 5.5
        static let ledgeLipHeight: CGFloat = 3.5
        static let ledgeFaceThickness: CGFloat = 6.5
        static let emptyFlangeHeight: CGFloat = 10.0

        let context: ShelfStructureContext
        let canvasSize: CGSize
        let slatCount: Int
        let slatWidth: CGFloat
        let grooveWidth: CGFloat

        init(context: ShelfStructureContext, canvasSize: CGSize, density: Double) {
            self.context = context
            self.canvasSize = canvasSize

            let clampedDensity = min(1.0, max(0.0, density))
            let targetSlatW: CGFloat = 11.0 + CGFloat(clampedDensity) * 10.0
            let targetGrooveW: CGFloat = 4.5 + CGFloat(clampedDensity) * 3.0
            let targetPitch = targetSlatW + targetGrooveW

            if canvasSize.width > 0, targetPitch > 0 {
                // 左右両端が完全な木製スラットで対称に収まるよう本数を丸め、
                // スラット幅と溝幅を均等スケールで合わせる
                let count = max(2, Int(((canvasSize.width + targetGrooveW) / targetPitch).rounded()))
                let rawTotal = CGFloat(count) * targetSlatW + CGFloat(count - 1) * targetGrooveW
                let scale = rawTotal > 0 ? canvasSize.width / rawTotal : 1.0
                self.slatCount = count
                self.slatWidth = targetSlatW * scale
                self.grooveWidth = targetGrooveW * scale
            } else {
                self.slatCount = 0
                self.slatWidth = targetSlatW
                self.grooveWidth = targetGrooveW
            }
        }

        var slatPitch: CGFloat { slatWidth + grooveWidth }

        /// i番目の垂直スラット矩形(0始まり)
        func slatRect(index: Int) -> CGRect {
            CGRect(
                x: CGFloat(index) * slatPitch,
                y: 0,
                width: slatWidth,
                height: canvasSize.height
            )
        }

        /// i番目とi+1番目のスラット間の吸音フェルト溝矩形
        func grooveRect(index: Int) -> CGRect {
            CGRect(
                x: CGFloat(index) * slatPitch + slatWidth,
                y: 0,
                width: grooveWidth,
                height: canvasSize.height
            )
        }

        /// オフセット反映済みのスロット見た目矩形(ShelfView.slotVisualRectと完全一致)
        func slotRect(col: Int, row: Int) -> CGRect {
            let cell = context.cellSize
            let x = context.edgePadding + CGFloat(col) * (cell + context.columnSpacing)
            let y = context.topPadding + CGFloat(row) * (cell + context.rowSpacing) + Self.slotOffset.height
            return CGRect(x: x, y: y, width: cell, height: cell)
        }

        /// スロット上部の間接LEDライトバー矩形
        func lightBarRect(col: Int, row: Int) -> CGRect {
            let slot = slotRect(col: col, row: row)
            let overhang = min(8.0, max(0.0, context.columnSpacing - 6.0))
            let width = context.cellSize + overhang
            let barBottomY = slot.minY - Self.barGapAboveSlot
            return CGRect(
                x: slot.midX - width / 2,
                y: barBottomY - Self.barHeight,
                width: width,
                height: Self.barHeight
            )
        }

        /// スロット下部の極薄L字リップ金属レッジ矩形
        func ledgeBodyRect(col: Int, row: Int) -> CGRect {
            let slot = slotRect(col: col, row: row)
            let overhang = min(10.0, max(2.0, context.columnSpacing - 4.0))
            let width = context.cellSize + overhang
            let isLastRow = (row == context.gridRows - 1)
            let availableBelow: CGFloat = isLastRow
                ? max(2.0, context.bottomPadding - Self.slotOffset.height - 2.0)
                : max(2.0, context.rowSpacing - Self.barGapAboveSlot - Self.barHeight - 2.0)
            let face = min(Self.ledgeFaceThickness, availableBelow)
            return CGRect(
                x: slot.midX - width / 2,
                y: slot.maxY - Self.ledgeLipHeight,
                width: width,
                height: Self.ledgeLipHeight + face
            )
        }

        /// 空きスロット時に見えるL字レッジ背面の取付フランジ矩形
        func emptyFlangeRect(col: Int, row: Int) -> CGRect {
            let slot = slotRect(col: col, row: row)
            let ledge = ledgeBodyRect(col: col, row: row)
            let inset: CGFloat = 0.5
            let width = max(0, ledge.width - inset * 2)
            return CGRect(
                x: ledge.minX + inset,
                y: slot.maxY - Self.emptyFlangeHeight,
                width: width,
                height: Self.emptyFlangeHeight
            )
        }

        /// レッジ下端に落ち影を描ける安全な縦幅
        func ledgeShadowSpace(row: Int) -> CGFloat {
            let ledge = ledgeBodyRect(col: 0, row: row)
            if row == context.gridRows - 1 {
                return max(0, canvasSize.height - ledge.maxY - 2.0)
            }
            let nextBar = lightBarRect(col: 0, row: row + 1)
            return max(0, nextBar.minY - ledge.maxY - 2.0)
        }
    }

    // MARK: - Defaults

    static let defaultWood = WoodMaterial.oak
    static let defaultLipFinish = LedgeFinish.black
    static let defaultLightTone = LightTone.warm
    static let defaultDensity: Double = 0.50
    static let defaultLightIntensity: Double = 0.75

    fileprivate static let woodTextureScale: CGFloat = 0.55
    fileprivate static let lightThreshold: Double = 0.01

    // MARK: - ShelfPlugin Identity

    let id = "slat-wall"
    let displayName = "Slat Wall"
    let category: ShelfPluginCategory = .shelf
    let defaultEnabled = true
    let shelfStyle: ShelfSettings.ShelfStyle? = .slatWall

    init() {
        Self.logger.info("plugin registered: slat-wall ('Slat Wall')")
    }

    var parameterSpecs: [PluginParameterSpec] {
        [
            .options(.init(
                id: Param.wood,
                label: "Wood Material",
                choices: WoodMaterial.allCases.map { .init($0) },
                defaultValue: Self.defaultWood.rawValue
            )),
            .options(.init(
                id: Param.lipFinish,
                label: "Ledge Finish",
                choices: LedgeFinish.allCases.map { .init($0) },
                defaultValue: Self.defaultLipFinish.rawValue
            )),
            .options(.init(
                id: Param.lightTone,
                label: "Light Tone",
                choices: LightTone.allCases.map { .init($0) },
                defaultValue: Self.defaultLightTone.rawValue
            )),
            .slider(.init(
                id: Param.density,
                label: "Slat Width",
                range: 0...1,
                step: 0.05,
                defaultValue: Self.defaultDensity
            )),
            .slider(.init(
                id: Param.lightIntensity,
                label: "Indirect Light",
                range: 0...1,
                step: 0.05,
                defaultValue: Self.defaultLightIntensity
            )),
        ]
    }

    func isParameterEnabled(
        _ paramID: String,
        values: [String: PluginParameterValue]
    ) -> Bool {
        if paramID == Param.lightTone {
            return resolvedLightIntensity(values: values) > Self.lightThreshold
        }
        return true
    }

    // MARK: - Geometry Hooks

    func shelfPaddingInsets(
        values: [String: PluginParameterValue]
    ) -> (edge: CGFloat, top: CGFloat, bottom: CGFloat) {
        SlatWallGeometry.paddingInsets
    }

    func shelfSpacingInset(
        values: [String: PluginParameterValue]
    ) -> (column: CGFloat, row: CGFloat) {
        SlatWallGeometry.spacingInset
    }

    func slotContentOffset(
        slot: Int, context: ShelfStructureContext
    ) -> CGSize {
        SlatWallGeometry.slotOffset
    }

    // MARK: - (b) ジャケット面上への間接LEDグレージング反射光

    func jacketOverlay(context: ShelfPluginContext) -> AnyView? {
        let lightIntensity = resolvedLightIntensity(values: context.values)
        guard lightIntensity > Self.lightThreshold else { return nil }
        let tone = resolvedLightTone(values: context.values)

        if context.isSnapshot || context.entry == nil {
            return AnyView(
                SlatWallSleeveLightOverlay(
                    tone: tone,
                    lightIntensity: lightIntensity,
                    isPlaying: false
                )
                .allowsHitTesting(false)
            )
        }

        guard let entry = context.entry else { return nil }
        return AnyView(
            SlatWallLiveSleeveLightOverlay(
                entry: entry,
                tone: tone,
                lightIntensity: lightIntensity
            )
            .allowsHitTesting(false)
        )
    }

    // MARK: - (e) グリッド背面(壁溝影 + 縦木目スラット + 間接グレージング光 + 落ち影)

    func shelfBackdrop(context: ShelfStructureContext) -> AnyView? {
        let wood = resolvedWood(values: context.values)
        let finish = resolvedLipFinish(values: context.values)
        let tone = resolvedLightTone(values: context.values)
        let density = resolvedDensity(values: context.values)
        let lightIntensity = resolvedLightIntensity(values: context.values)
        logAppliedOnce(
            wood: wood,
            finish: finish,
            tone: tone,
            density: density,
            lightIntensity: lightIntensity,
            wall: WallPlugin.wall(in: context.settings),
            columns: context.gridColumns,
            rows: context.gridRows
        )

        // スナップショット時または消灯時はPlaybackMonitor.sharedに触れない完全静的Canvasを返す
        if context.isSnapshot || lightIntensity <= Self.lightThreshold {
            return AnyView(
                SlatWallBackdropCanvas(
                    context: context,
                    wood: wood,
                    tone: tone,
                    density: density,
                    lightIntensity: lightIntensity,
                    playingSlots: []
                )
                .allowsHitTesting(false)
            )
        }

        return AnyView(
            SlatWallLiveBackdropView(
                context: context,
                wood: wood,
                tone: tone,
                density: density,
                lightIntensity: lightIntensity
            )
            .allowsHitTesting(false)
        )
    }

    // MARK: - (f) グリッド前面(上部間接LEDライトバー + 下部L字金属レッジ)

    func shelfOverlay(context: ShelfStructureContext) -> AnyView? {
        let finish = resolvedLipFinish(values: context.values)
        let tone = resolvedLightTone(values: context.values)
        let density = resolvedDensity(values: context.values)
        let lightIntensity = resolvedLightIntensity(values: context.values)

        if context.isSnapshot || lightIntensity <= Self.lightThreshold {
            return AnyView(
                SlatWallOverlayCanvas(
                    context: context,
                    finish: finish,
                    tone: tone,
                    density: density,
                    lightIntensity: lightIntensity,
                    playingSlots: []
                )
                .allowsHitTesting(false)
            )
        }

        return AnyView(
            SlatWallLiveOverlayView(
                context: context,
                finish: finish,
                tone: tone,
                density: density,
                lightIntensity: lightIntensity
            )
            .allowsHitTesting(false)
        )
    }

    // MARK: - Parameter Resolution

    private func resolvedWood(values: [String: PluginParameterValue]) -> WoodMaterial {
        let raw = values[Param.wood]?.string ?? Self.defaultWood.rawValue
        return WoodMaterial(rawValue: raw) ?? Self.defaultWood
    }

    private func resolvedLipFinish(values: [String: PluginParameterValue]) -> LedgeFinish {
        let raw = values[Param.lipFinish]?.string ?? Self.defaultLipFinish.rawValue
        return LedgeFinish(rawValue: raw) ?? Self.defaultLipFinish
    }

    private func resolvedLightTone(values: [String: PluginParameterValue]) -> LightTone {
        let raw = values[Param.lightTone]?.string ?? Self.defaultLightTone.rawValue
        return LightTone(rawValue: raw) ?? Self.defaultLightTone
    }

    private func resolvedDensity(values: [String: PluginParameterValue]) -> Double {
        let raw = values[Param.density]?.number ?? Self.defaultDensity
        return min(1.0, max(0.0, raw))
    }

    private func resolvedLightIntensity(values: [String: PluginParameterValue]) -> Double {
        let raw = values[Param.lightIntensity]?.number ?? Self.defaultLightIntensity
        return min(1.0, max(0.0, raw))
    }

    // MARK: - Logging & Deterministic Hash

    fileprivate static func hash01(_ seed: Double, salt: Double) -> Double {
        let v = sin(seed * 127.1 + salt * 311.7) * 43758.5453123
        return v - v.rounded(.down)
    }

    private static var didLogMissingTexture = false
    fileprivate static func logMissingTextureOnce(material: WoodMaterial) {
        guard !didLogMissingTexture else { return }
        didLogMissingTexture = true
        logger.error(
            "slat-wall: wood texture missing asset=\(material.assetName, privacy: .public) (fallback: gradient)"
        )
    }

    private static var didLogApplied = false
    private func logAppliedOnce(
        wood: WoodMaterial,
        finish: LedgeFinish,
        tone: LightTone,
        density: Double,
        lightIntensity: Double,
        wall: WallPlugin.Wall,
        columns: Int,
        rows: Int
    ) {
        guard !Self.didLogApplied else { return }
        Self.didLogApplied = true
        Self.logger.notice(
            "slat-wall applied: wood=\(wood.rawValue, privacy: .public) finish=\(finish.rawValue, privacy: .public) tone=\(tone.rawValue, privacy: .public) density=\(density, privacy: .public) light=\(lightIntensity, privacy: .public) wall=\(wall.rawValue, privacy: .public) grid=\(columns, privacy: .public)x\(rows, privacy: .public)"
        )
    }
}

// MARK: - Live PlaybackMonitor Leaf Views

/// 再生中スロットのみを追跡する軽量リーフ(スナップショット・消灯時はインスタンス化されない)
private struct SlatWallLiveBackdropView: View {
    let context: ShelfStructureContext
    let wood: WoodMaterial
    let tone: SlatWallPlugin.LightTone
    let density: Double
    let lightIntensity: Double

    @ObservedObject private var monitor = PlaybackMonitor.shared

    private var playingSlots: Set<Int> {
        var active = Set<Int>()
        for (slot, entry) in context.slotEntries.enumerated() {
            if let entry, monitor.isCurrent(entry) {
                active.insert(slot)
            }
        }
        return active
    }

    var body: some View {
        SlatWallBackdropCanvas(
            context: context,
            wood: wood,
            tone: tone,
            density: density,
            lightIntensity: lightIntensity,
            playingSlots: playingSlots
        )
    }
}

private struct SlatWallLiveOverlayView: View {
    let context: ShelfStructureContext
    let finish: SlatWallPlugin.LedgeFinish
    let tone: SlatWallPlugin.LightTone
    let density: Double
    let lightIntensity: Double

    @ObservedObject private var monitor = PlaybackMonitor.shared

    private var playingSlots: Set<Int> {
        var active = Set<Int>()
        for (slot, entry) in context.slotEntries.enumerated() {
            if let entry, monitor.isCurrent(entry) {
                active.insert(slot)
            }
        }
        return active
    }

    var body: some View {
        SlatWallOverlayCanvas(
            context: context,
            finish: finish,
            tone: tone,
            density: density,
            lightIntensity: lightIntensity,
            playingSlots: playingSlots
        )
    }
}

/// 再生中ジャケットのみを追跡する軽量リーフ(スナップショット時はインスタンス化されない)
private struct SlatWallLiveSleeveLightOverlay: View {
    let entry: MediaEntry
    let tone: SlatWallPlugin.LightTone
    let lightIntensity: Double

    @ObservedObject private var monitor = PlaybackMonitor.shared

    var body: some View {
        SlatWallSleeveLightOverlay(
            tone: tone,
            lightIntensity: lightIntensity,
            isPlaying: monitor.isCurrent(entry)
        )
    }
}

// MARK: - Unified Sleeve Indirect Light Overlay (Hook b)

/// 上部間接LEDライトバーからレコードジャケット面へ落ちるグレージング反射光。
/// 隣接する木製スラットと同一の色温度・逆二乗減衰・横方向ロールオフ・再生中ブーストを共有する。
/// View修飾子のblendModeを使うことで背面のジャケット画像へ正しく光学合成する。
private struct SlatWallSleeveLightOverlay: View {
    let tone: SlatWallPlugin.LightTone
    let lightIntensity: Double
    let isPlaying: Bool

    var body: some View {
        let boost: Double = isPlaying ? 1.25 : 1.0
        let intensity = min(1.30, lightIntensity * boost)
        let palette = tone.palette

        ZStack {
            // 1. ジャケット上部の色温度・明度グレージング照射(0〜48%高, softLightで暗色も潰さず温める)
            Canvas { gc, size in
                guard size.width > 0, size.height > 0 else { return }
                let washH = size.height * (isPlaying ? 0.54 : 0.48)
                let rect = CGRect(x: 0, y: 0, width: size.width, height: washH)
                let midColor = isPlaying ? palette.playingAccent : palette.grazingMid

                gc.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(
                                color: palette.grazingBright.opacity(min(0.84, 0.64 * intensity)),
                                location: 0.0),
                            .init(
                                color: palette.grazingBright.opacity(min(0.64, 0.46 * intensity)),
                                location: 0.12),
                            .init(
                                color: midColor.opacity(min(0.38, 0.24 * intensity)),
                                location: 0.30),
                            .init(
                                color: palette.grazingTail.opacity(min(0.15, 0.085 * intensity)),
                                location: 0.58),
                            .init(color: .clear, location: 1.0),
                        ]),
                        startPoint: CGPoint(x: rect.midX, y: rect.minY),
                        endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                    )
                )

                // 上部バーはジャケットより左右4pt張り出すため、中央が最も明るく両端へ穏やかにロールオフ
                var mask = gc
                mask.blendMode = .destinationIn
                mask.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(color: Color.white.opacity(0.56), location: 0.0),
                            .init(color: Color.white.opacity(0.86), location: 0.14),
                            .init(color: Color.white.opacity(0.98), location: 0.32),
                            .init(color: .white, location: 0.50),
                            .init(color: Color.white.opacity(0.98), location: 0.68),
                            .init(color: Color.white.opacity(0.86), location: 0.86),
                            .init(color: Color.white.opacity(0.56), location: 1.0),
                        ]),
                        startPoint: CGPoint(x: rect.minX, y: rect.midY),
                        endPoint: CGPoint(x: rect.maxX, y: rect.midY)
                    )
                )
            }
            .blendMode(.softLight)

            // 2. 紙・セミグロス印刷面の浅角グレージング光沢(0〜28%高, 暖色screenで黒ジャケットも光を拾う)
            Canvas { gc, size in
                guard size.width > 0, size.height > 0 else { return }
                let sheenH = size.height * (isPlaying ? 0.32 : 0.28)
                let rect = CGRect(x: 0, y: 0, width: size.width, height: sheenH)

                gc.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(
                                color: palette.grazingBright.opacity(min(0.34, 0.25 * intensity)),
                                location: 0.0),
                            .init(
                                color: palette.grazingBright.opacity(min(0.24, 0.17 * intensity)),
                                location: 0.14),
                            .init(
                                color: palette.grazingMid.opacity(min(0.11, 0.075 * intensity)),
                                location: 0.38),
                            .init(
                                color: palette.grazingTail.opacity(min(0.04, 0.025 * intensity)),
                                location: 0.70),
                            .init(color: .clear, location: 1.0),
                        ]),
                        startPoint: CGPoint(x: rect.midX, y: rect.minY),
                        endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                    )
                )

                var mask = gc
                mask.blendMode = .destinationIn
                mask.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(color: Color.white.opacity(0.32), location: 0.0),
                            .init(color: Color.white.opacity(0.74), location: 0.16),
                            .init(color: Color.white.opacity(0.96), location: 0.36),
                            .init(color: .white, location: 0.50),
                            .init(color: Color.white.opacity(0.96), location: 0.64),
                            .init(color: Color.white.opacity(0.74), location: 0.84),
                            .init(color: Color.white.opacity(0.32), location: 1.0),
                        ]),
                        startPoint: CGPoint(x: rect.minX, y: rect.midY),
                        endPoint: CGPoint(x: rect.maxX, y: rect.midY)
                    )
                )
            }
            .blendMode(.screen)

            // 3. ジャケット上端の厚紙エッジが拾う繊細なキャッチライト(0〜2.5pt)
            Canvas { gc, size in
                guard size.width > 0, size.height > 0 else { return }
                let rimH = min(2.5, size.height)
                let rect = CGRect(x: 0, y: 0, width: size.width, height: rimH)

                gc.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(
                                color: palette.rimGlow.opacity(min(0.58, 0.46 * intensity)),
                                location: 0.0),
                            .init(
                                color: palette.rimGlow.opacity(min(0.30, 0.22 * intensity)),
                                location: 0.45),
                            .init(color: .clear, location: 1.0),
                        ]),
                        startPoint: CGPoint(x: rect.midX, y: rect.minY),
                        endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                    )
                )

                var mask = gc
                mask.blendMode = .destinationIn
                mask.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: Color.white.opacity(0.84), location: 0.12),
                            .init(color: .white, location: 0.50),
                            .init(color: Color.white.opacity(0.84), location: 0.88),
                            .init(color: .clear, location: 1.0),
                        ]),
                        startPoint: CGPoint(x: rect.minX, y: rect.midY),
                        endPoint: CGPoint(x: rect.maxX, y: rect.midY)
                    )
                )
            }
            .blendMode(.screen)

            // 4. 光源から遠いジャケット下端のごく微かな環境減衰(62%〜100%高)
            LinearGradient(
                gradient: Gradient(stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: 0.62),
                    .init(
                        color: Color(red: 0.12, green: 0.10, blue: 0.08)
                            .opacity(min(0.08, 0.06 * intensity)),
                        location: 1.0),
                ]),
                startPoint: .top,
                endPoint: .bottom
            )
            .blendMode(.multiply)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Backdrop Canvas

private struct SlatWallBackdropCanvas: View {
    let context: ShelfStructureContext
    let wood: WoodMaterial
    let tone: SlatWallPlugin.LightTone
    let density: Double
    let lightIntensity: Double
    let playingSlots: Set<Int>

    var body: some View {
        let isTransparentWall = (WallPlugin.wall(in: context.settings) == .none)

        Canvas { gc, size in
            guard size.width > 0, size.height > 0, context.cellSize > 0 else { return }
            let geo = SlatWallPlugin.SlatWallGeometry(
                context: context, canvasSize: size, density: density)
            let tonePalette = tone.palette

            // 1. 壁選択時のみ: WallPlugin の壁面上へスラット間の溝影・落ち影を描く
            //    (Wall=None 時は完全透過を保ち、隙間へ一切描画しない)
            if !isTransparentWall {
                let allGroovesPath = paintWallGrooveShadows(gc, size: size, geo: geo)
                if lightIntensity > SlatWallPlugin.lightThreshold {
                    paintGrooveScatter(
                        gc,
                        geo: geo,
                        allGroovesPath: allGroovesPath,
                        palette: tonePalette
                    )
                }
            }

            // 2. 縦木目スラット本体(3D面取り・木口処理はすべてスラット矩形内のみへ完結)
            let texture = WoodTexture(
                material: wood,
                baseScale: SlatWallPlugin.woodTextureScale,
                repeats: true,
                in: gc)
            if !texture.isAvailable {
                SlatWallPlugin.logMissingTextureOnce(material: wood)
            }
            let allSlatsPath = paintVerticalSlats(
                gc, size: size, geo: geo, texture: texture)

            // 3. スラット前面のみへクリップした物理的な間接グレージング光
            if lightIntensity > SlatWallPlugin.lightThreshold {
                paintSlatGrazingLight(
                    gc,
                    geo: geo,
                    allSlatsPath: allSlatsPath,
                    palette: tonePalette)
            }

            // 4. 壁選択時のみ: パネル外周のごく控えめな面取り縁
            if !isTransparentWall {
                paintPanelPerimeterBevel(gc, size: size)
            }

            // 5. 占有レコードの落ち影(Wall=None 時はスラット上のみへクリップし透過隙間を汚さない)
            paintOccupiedRecordShadows(
                gc,
                geo: geo,
                allSlatsPath: allSlatsPath,
                isTransparentWall: isTransparentWall
            )
        }
    }

    // MARK: Wall Groove Shadows & Scatter (Non-Transparent Wall Only)

    /// WallPlugin の壁面が覗くスラット間の溝へ、木製リブの立体的な奥行きと落ち影を落とす
    private func paintWallGrooveShadows(
        _ gc: GraphicsContext,
        size: CGSize,
        geo: SlatWallPlugin.SlatWallGeometry
    ) -> Path {
        var allGroovesPath = Path()
        guard geo.slatCount > 1, geo.grooveWidth > 0 else { return allGroovesPath }

        let rightShadowW = min(3.5, max(2.2, geo.grooveWidth * 0.62))
        let leftAOW = min(1.4, max(0.7, geo.grooveWidth * 0.25))

        for grooveIdx in 0..<(geo.slatCount - 1) {
            let gRect = geo.grooveRect(index: grooveIdx)
            allGroovesPath.addRect(gRect)

            // 奥まった溝全体の控えめなアンビエント減光(背後の壁色・質感はそのまま透ける)
            gc.fill(
                Path(gRect),
                with: .color(Color.black.opacity(0.24))
            )

            // 左側スラットが溝内の壁面へ落とす鋭い右向き落ち影
            let rightShadow = CGRect(
                x: gRect.minX,
                y: 0,
                width: min(gRect.width, rightShadowW),
                height: size.height
            )
            gc.fill(
                Path(rightShadow),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: Color.black.opacity(0.60), location: 0.0),
                        .init(color: Color.black.opacity(0.24), location: 0.50),
                        .init(color: .clear, location: 1.0),
                    ]),
                    startPoint: CGPoint(x: rightShadow.minX, y: 0),
                    endPoint: CGPoint(x: rightShadow.maxX, y: 0)
                )
            )

            // 右側スラット根元の柔らかなAO
            let leftAO = CGRect(
                x: gRect.maxX - min(gRect.width, leftAOW),
                y: 0,
                width: min(gRect.width, leftAOW),
                height: size.height
            )
            gc.fill(
                Path(leftAO),
                with: .linearGradient(
                    Gradient(colors: [
                        .clear,
                        Color.black.opacity(0.32),
                    ]),
                    startPoint: CGPoint(x: leftAO.minX, y: 0),
                    endPoint: CGPoint(x: leftAO.maxX, y: 0)
                )
            )
        }

        return allGroovesPath
    }

    private func paintGrooveScatter(
        _ gc: GraphicsContext,
        geo: SlatWallPlugin.SlatWallGeometry,
        allGroovesPath: Path,
        palette: SlatWallPlugin.LightTone.Palette
    ) {
        guard !allGroovesPath.isEmpty else { return }
        var grooveGC = gc
        grooveGC.clip(to: allGroovesPath)
        grooveGC.drawLayer { layer in
            layer.addFilter(.blur(radius: 4.0))
            for row in 0..<context.gridRows {
                for col in 0..<context.gridColumns {
                    let slot = row * context.gridColumns + col
                    let isPlaying = playingSlots.contains(slot)
                    let bar = geo.lightBarRect(col: col, row: row)
                    let boost = isPlaying ? 1.28 : 1.0
                    let intensity = min(1.30, lightIntensity * boost)
                    let reach: CGFloat = 58.0 * (isPlaying ? 1.12 : 1.0)
                    let spread: CGFloat = 6.0
                    let rect = CGRect(
                        x: bar.minX - spread,
                        y: bar.maxY,
                        width: bar.width + spread * 2,
                        height: reach
                    )

                    layer.drawLayer { beam in
                        beam.fill(
                            Path(rect),
                            with: .linearGradient(
                                Gradient(stops: [
                                    .init(
                                        color: palette.feltScatter.opacity(min(0.24, 0.15 * intensity)),
                                        location: 0.0),
                                    .init(
                                        color: palette.feltScatter.opacity(min(0.11, 0.065 * intensity)),
                                        location: 0.30),
                                    .init(color: .clear, location: 1.0),
                                ]),
                                startPoint: CGPoint(x: rect.midX, y: rect.minY),
                                endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                            )
                        )
                        applyHorizontalCosineMask(beam, rect: rect)
                    }
                }
            }
        }
    }

    // MARK: Vertical Wooden Slats

    private func paintVerticalSlats(
        _ gc: GraphicsContext,
        size: CGSize,
        geo: SlatWallPlugin.SlatWallGeometry,
        texture: WoodTexture
    ) -> Path {
        var allSlatsPath = Path()

        for i in 0..<geo.slatCount {
            let rect = geo.slatRect(index: i)
            allSlatsPath.addRect(rect)

            // 横目テクスチャを90°回転して縦木目として貼る(コンテキストコピーに閉じる)
            paintVerticalWoodGrain(texture, in: gc, rect: rect, seed: Double(i) * 1.73 + 11.0)

            // 隣り合うスラットが別板から挽かれた自然さになるよう決定論的に±5%明度差を付与
            let toneHash = SlatWallPlugin.hash01(Double(i), salt: 19.3)
            let toneDelta = (toneHash - 0.5) * 0.10
            if toneDelta > 0 {
                gc.fill(
                    Path(rect),
                    with: .color(Color(red: 1.0, green: 0.94, blue: 0.84).opacity(toneDelta))
                )
            } else if toneDelta < 0 {
                gc.fill(
                    Path(rect),
                    with: .color(Color.black.opacity(-toneDelta * 1.18))
                )
            }

            // 穏やかな上下アンビエント減衰(上側がわずかにルーム光を拾う)
            gc.fill(
                Path(rect),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: Color(red: 1.0, green: 0.95, blue: 0.86).opacity(0.05), location: 0.0),
                        .init(color: .clear, location: 0.25),
                        .init(color: Color.black.opacity(0.14), location: 1.0),
                    ]),
                    startPoint: CGPoint(x: rect.midX, y: 0),
                    endPoint: CGPoint(x: rect.midX, y: size.height)
                )
            )

            // 3Dリブ面取り: 左端1ptの暖色ハイライト + 右端1.5ptの暗い面取り
            let leftHighlightW = min(1.0, rect.width * 0.18)
            gc.fill(
                Path(CGRect(x: rect.minX, y: 0, width: leftHighlightW, height: size.height)),
                with: .color(Color(red: 1.0, green: 0.94, blue: 0.84).opacity(0.20))
            )
            let leftSheenW = min(2.4, rect.width * 0.25)
            gc.fill(
                Path(CGRect(
                    x: rect.minX + leftHighlightW,
                    y: 0,
                    width: leftSheenW,
                    height: size.height)),
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 1.0, green: 0.95, blue: 0.86).opacity(0.07),
                        .clear,
                    ]),
                    startPoint: CGPoint(x: rect.minX + leftHighlightW, y: 0),
                    endPoint: CGPoint(x: rect.minX + leftHighlightW + leftSheenW, y: 0)
                )
            )

            let rightChamferW = min(1.5, rect.width * 0.22)
            gc.fill(
                Path(CGRect(
                    x: rect.maxX - rightChamferW,
                    y: 0,
                    width: rightChamferW,
                    height: size.height)),
                with: .linearGradient(
                    Gradient(colors: [
                        .clear,
                        Color.black.opacity(0.32),
                    ]),
                    startPoint: CGPoint(x: rect.maxX - rightChamferW, y: 0),
                    endPoint: CGPoint(x: rect.maxX, y: 0)
                )
            )
            gc.fill(
                Path(CGRect(x: rect.maxX - 0.6, y: 0, width: 0.6, height: size.height)),
                with: .color(Color.black.opacity(0.40))
            )

            // パネル上下端の木口キャップ(切削エッジの陰影)
            gc.fill(
                Path(CGRect(x: rect.minX, y: 0, width: rect.width, height: 1.5)),
                with: .color(Color(red: 1.0, green: 0.94, blue: 0.84).opacity(0.16))
            )
            gc.fill(
                Path(CGRect(x: rect.minX, y: 1.5, width: rect.width, height: 1.2)),
                with: .color(Color.black.opacity(0.18))
            )
            gc.fill(
                Path(CGRect(
                    x: rect.minX,
                    y: max(0, size.height - 2.6),
                    width: rect.width,
                    height: 2.6)),
                with: .linearGradient(
                    Gradient(colors: [
                        .clear,
                        Color.black.opacity(0.38),
                    ]),
                    startPoint: CGPoint(x: rect.midX, y: max(0, size.height - 2.6)),
                    endPoint: CGPoint(x: rect.midX, y: size.height)
                )
            )
        }

        return allSlatsPath
    }

    private func paintVerticalWoodGrain(
        _ texture: WoodTexture,
        in gc: GraphicsContext,
        rect: CGRect,
        seed: Double
    ) {
        var g = gc
        g.translateBy(x: rect.midX, y: rect.midY)
        g.rotate(by: .degrees(90))
        g.translateBy(x: -rect.midX, y: -rect.midY)
        let rotated = CGRect(
            x: rect.midX - rect.height / 2,
            y: rect.midY - rect.width / 2,
            width: rect.height,
            height: rect.width
        )
        texture.paint(context: g, path: Path(rotated), rect: rotated, seed: seed)
    }

    // MARK: Architectural Grazing Indirect LED Wash

    private var woodOverlayGain: Double {
        switch wood {
        case .pine: return 0.68
        case .oak: return 0.96
        case .walnut: return 1.15
        case .mahogany: return 1.10
        case .black: return 1.00
        }
    }

    private var woodScreenGain: Double {
        switch wood {
        case .pine: return 0.52
        case .oak: return 0.84
        case .walnut: return 1.05
        case .mahogany: return 0.98
        case .black: return 1.24
        }
    }

    /// 縦方向グラデーションへ滑らかな横方向コサイン減衰を乗算する(矩形の硬い縦境界を完全排除)
    private func applyHorizontalCosineMask(_ gc: GraphicsContext, rect: CGRect) {
        var mask = gc
        mask.blendMode = .destinationIn
        mask.fill(
            Path(rect),
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: Color.white.opacity(0.14), location: 0.06),
                    .init(color: Color.white.opacity(0.55), location: 0.14),
                    .init(color: Color.white.opacity(0.90), location: 0.22),
                    .init(color: .white, location: 0.30),
                    .init(color: .white, location: 0.70),
                    .init(color: Color.white.opacity(0.90), location: 0.78),
                    .init(color: Color.white.opacity(0.55), location: 0.86),
                    .init(color: Color.white.opacity(0.14), location: 0.94),
                    .init(color: .clear, location: 1.0),
                ]),
                startPoint: CGPoint(x: rect.minX, y: rect.midY),
                endPoint: CGPoint(x: rect.maxX, y: rect.midY)
            )
        )
    }

    private func paintSlatGrazingLight(
        _ gc: GraphicsContext,
        geo: SlatWallPlugin.SlatWallGeometry,
        allSlatsPath: Path,
        palette: SlatWallPlugin.LightTone.Palette
    ) {
        let overlayGain = woodOverlayGain
        let screenGain = woodScreenGain
        let maxSafeReach = max(
            48.0,
            context.cellSize + SlatWallPlugin.SlatWallGeometry.barGapAboveSlot - 4.0
        )
        let baseReach = min(max(92.0, context.cellSize * 0.58), maxSafeReach)

        // Pass 1: アルベド保持型の間接グレージング光(.overlay)
        // 木目の暗い導管を白濁させずに、ウォールナット等を豊かな蜂蜜・琥珀色へ照らす。
        // 占有/空きスロットで同一の物理リーチを使い、横方向はコサインマスクで境界ゼロにする。
        // ぼかしによる bar.maxY 直下のピーク減衰を避けるため、純粋な連続グラデーション合成で描く。
        var overlaySlats = gc
        overlaySlats.clip(to: allSlatsPath)
        overlaySlats.blendMode = .overlay
        overlaySlats.drawLayer { layer in
            for row in 0..<context.gridRows {
                for col in 0..<context.gridColumns {
                    let slot = row * context.gridColumns + col
                    let isPlaying = playingSlots.contains(slot)
                    let bar = geo.lightBarRect(col: col, row: row)
                    let boost = isPlaying ? 1.28 : 1.0
                    let intensity = min(1.32, lightIntensity * boost)
                    let reach = isPlaying
                        ? min(baseReach * 1.15, maxSafeReach + 4.0)
                        : baseReach
                    let spread: CGFloat = 11.0
                    let rect = CGRect(
                        x: bar.minX - spread,
                        y: bar.maxY,
                        width: bar.width + spread * 2,
                        height: reach
                    )
                    let peak = min(1.0, 0.96 * overlayGain * intensity)
                    let midColor = isPlaying ? palette.playingAccent : palette.grazingMid

                    layer.drawLayer { beam in
                        beam.fill(
                            Path(rect),
                            with: .linearGradient(
                                Gradient(stops: [
                                    .init(color: palette.grazingBright.opacity(peak), location: 0.0),
                                    .init(color: palette.grazingBright.opacity(peak * 0.80), location: 0.09),
                                    .init(color: midColor.opacity(peak * 0.44), location: 0.24),
                                    .init(color: midColor.opacity(peak * 0.18), location: 0.46),
                                    .init(color: palette.grazingTail.opacity(peak * 0.055), location: 0.72),
                                    .init(color: .clear, location: 1.0),
                                ]),
                                startPoint: CGPoint(x: rect.midX, y: rect.minY),
                                endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                            )
                        )
                        applyHorizontalCosineMask(beam, rect: rect)
                    }
                }
            }
        }

        // Pass 2: LEDバー直下の暖色近接グレージングハイライト(単一.screen, 0〜34pt)
        // 彩度のある暖色トーン(grazingBright→grazingMid→grazingTail)を使うことで
        // 白濁・パステル化させずにディフューザー直下の現実的な輝度と暗色木目の反射を両立する。
        var screenSlats = gc
        screenSlats.clip(to: allSlatsPath)
        screenSlats.blendMode = .screen
        screenSlats.drawLayer { layer in
            for row in 0..<context.gridRows {
                for col in 0..<context.gridColumns {
                    let slot = row * context.gridColumns + col
                    let isPlaying = playingSlots.contains(slot)
                    let bar = geo.lightBarRect(col: col, row: row)
                    let boost = isPlaying ? 1.28 : 1.0
                    let intensity = min(1.32, lightIntensity * boost)
                    let nearReach: CGFloat = isPlaying ? 40.0 : 34.0
                    let spread: CGFloat = 8.0
                    let rect = CGRect(
                        x: bar.minX - spread,
                        y: bar.maxY,
                        width: bar.width + spread * 2,
                        height: nearReach
                    )
                    let peak = min(0.42, 0.36 * screenGain * intensity)
                    let midColor = isPlaying ? palette.playingAccent : palette.grazingMid

                    layer.drawLayer { beam in
                        beam.fill(
                            Path(rect),
                            with: .linearGradient(
                                Gradient(stops: [
                                    .init(color: palette.coreColor.opacity(peak), location: 0.0),
                                    .init(color: palette.grazingBright.opacity(peak * 0.74), location: 0.14),
                                    .init(color: midColor.opacity(peak * 0.34), location: 0.38),
                                    .init(color: palette.grazingTail.opacity(peak * 0.09), location: 0.70),
                                    .init(color: .clear, location: 1.0),
                                ]),
                                startPoint: CGPoint(x: rect.midX, y: rect.minY),
                                endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                            )
                        )
                        applyHorizontalCosineMask(beam, rect: rect)
                    }
                }
            }
        }
    }

    // MARK: Perimeter Bevel & Record Cast Shadows

    private func paintPanelPerimeterBevel(_ gc: GraphicsContext, size: CGSize) {
        let insetRect = CGRect(x: 0.5, y: 0.5, width: max(0, size.width - 1), height: max(0, size.height - 1))
        gc.stroke(
            Path(insetRect),
            with: .color(Color.black.opacity(0.38)),
            lineWidth: 1.0
        )
    }

    private func paintOccupiedRecordShadows(
        _ gc: GraphicsContext,
        geo: SlatWallPlugin.SlatWallGeometry,
        allSlatsPath: Path,
        isTransparentWall: Bool
    ) {
        var target = gc
        if isTransparentWall {
            target.clip(to: allSlatsPath)
        }

        // 柔らかい広域ドロップシャドウ
        target.drawLayer { layer in
            layer.addFilter(.blur(radius: 5.0))
            for row in 0..<context.gridRows {
                for col in 0..<context.gridColumns {
                    let slot = row * context.gridColumns + col
                    guard context.isSlotOccupied(slot) else { continue }
                    let rect = geo.slotRect(col: col, row: row)
                    let shadowRect = rect
                        .insetBy(dx: -1.0, dy: -0.5)
                        .offsetBy(dx: 3.5, dy: 5.0)
                    layer.fill(
                        Path(roundedRect: shadowRect, cornerRadius: 2.0),
                        with: .color(Color.black.opacity(0.46))
                    )
                }
            }
        }

        // 近接コンタクトシャドウ(ジャケットが木製リブから浮いて立つ輪郭を締める)
        for row in 0..<context.gridRows {
            for col in 0..<context.gridColumns {
                let slot = row * context.gridColumns + col
                guard context.isSlotOccupied(slot) else { continue }
                let rect = geo.slotRect(col: col, row: row)
                let contact = rect.offsetBy(dx: 1.8, dy: 2.2)
                target.fill(
                    Path(roundedRect: contact, cornerRadius: 1.5),
                    with: .color(Color.black.opacity(0.30))
                )
            }
        }
    }
}

// MARK: - Overlay Canvas

private struct SlatWallOverlayCanvas: View {
    let context: ShelfStructureContext
    let finish: SlatWallPlugin.LedgeFinish
    let tone: SlatWallPlugin.LightTone
    let density: Double
    let lightIntensity: Double
    let playingSlots: Set<Int>

    var body: some View {
        let isTransparentWall = (WallPlugin.wall(in: context.settings) == .none)

        Canvas { gc, size in
            guard size.width > 0, size.height > 0, context.cellSize > 0 else { return }
            let geo = SlatWallPlugin.SlatWallGeometry(
                context: context, canvasSize: size, density: density)
            let finishPalette = finish.palette
            let tonePalette = tone.palette

            let slatsClipPath: Path?
            if isTransparentWall {
                var path = Path()
                for i in 0..<geo.slatCount {
                    path.addRect(geo.slatRect(index: i))
                }
                slatsClipPath = path
            } else {
                slatsClipPath = nil
            }

            for row in 0..<context.gridRows {
                let shadowSpace = geo.ledgeShadowSpace(row: row)
                for col in 0..<context.gridColumns {
                    let slot = row * context.gridColumns + col
                    let isOccupied = context.isSlotOccupied(slot)
                    let isPlaying = playingSlots.contains(slot)
                    let slotRect = geo.slotRect(col: col, row: row)
                    let barRect = geo.lightBarRect(col: col, row: row)
                    let ledgeRect = geo.ledgeBodyRect(col: col, row: row)

                    // 1. スロット上部のスリム金属LEDライトバー
                    paintTopLightBar(
                        gc,
                        rect: barRect,
                        finishPalette: finishPalette,
                        tonePalette: tonePalette,
                        isPlaying: isPlaying,
                        slatsClipPath: slatsClipPath
                    )

                    // 2. スロット下部の極薄L字リップ金属レッジ(空きスロットは取付フランジ+極小ビス表示)
                    paintBottomMetalLedge(
                        gc,
                        slotRect: slotRect,
                        ledgeRect: ledgeRect,
                        flangeRect: geo.emptyFlangeRect(col: col, row: row),
                        shadowSpace: shadowSpace,
                        isOccupied: isOccupied,
                        finishPalette: finishPalette,
                        tonePalette: tonePalette,
                        isPlaying: isPlaying,
                        slatsClipPath: slatsClipPath
                    )
                }
            }
        }
    }

    // MARK: Top Indirect LED Light Bar

    private func paintTopLightBar(
        _ gc: GraphicsContext,
        rect: CGRect,
        finishPalette: SlatWallPlugin.LedgeFinish.Palette,
        tonePalette: SlatWallPlugin.LightTone.Palette,
        isPlaying: Bool,
        slatsClipPath: Path?
    ) {
        var surfaceGC = gc
        if let slatsClipPath {
            surfaceGC.clip(to: slatsClipPath)
        }

        // バー背後の落ち影(Wall=None 時はスラット上のみへ落とす)
        let shadowRect = CGRect(
            x: rect.minX + 0.8,
            y: rect.maxY - 0.5,
            width: rect.width - 0.4,
            height: 3.4
        )
        surfaceGC.fill(
            Path(roundedRect: shadowRect, cornerRadius: 1.0),
            with: .linearGradient(
                Gradient(colors: [
                    Color.black.opacity(0.46),
                    .clear,
                ]),
                startPoint: CGPoint(x: shadowRect.midX, y: shadowRect.minY),
                endPoint: CGPoint(x: shadowRect.midX, y: shadowRect.maxY)
            )
        )

        // 下面に埋め込まれた間接LEDディフューザー発光ストリップ
        if lightIntensity > SlatWallPlugin.lightThreshold {
            let intensity = min(1.30, lightIntensity * (isPlaying ? 1.25 : 1.0))
            let bloomRect = CGRect(
                x: rect.minX + 2.0,
                y: rect.maxY - 1.0,
                width: max(0, rect.width - 4.0),
                height: 3.2
            )
            surfaceGC.fill(
                Path(roundedRect: bloomRect, cornerRadius: 1.2),
                with: .linearGradient(
                    Gradient(colors: [
                        tonePalette.grazingBright.opacity(min(0.85, 0.58 * intensity)),
                        .clear,
                    ]),
                    startPoint: CGPoint(x: bloomRect.midX, y: bloomRect.minY),
                    endPoint: CGPoint(x: bloomRect.midX, y: bloomRect.maxY)
                )
            )

            let diffuserRect = CGRect(
                x: rect.minX + 3.0,
                y: rect.maxY - 0.9,
                width: max(0, rect.width - 6.0),
                height: 1.5
            )
            gc.fill(
                Path(roundedRect: diffuserRect, cornerRadius: 0.75),
                with: .color(tonePalette.coreColor.opacity(min(1.0, 0.92 * intensity)))
            )
        }

        // 切削金属バー本体
        let bodyPath = Path(roundedRect: rect, cornerRadius: 1.2)
        gc.fill(
            bodyPath,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: finishPalette.barTop, location: 0.0),
                    .init(color: finishPalette.barMid, location: 0.48),
                    .init(color: finishPalette.barBottom, location: 1.0),
                ]),
                startPoint: CGPoint(x: rect.midX, y: rect.minY),
                endPoint: CGPoint(x: rect.midX, y: rect.maxY)
            )
        )

        // 左右エンドキャップの微妙な立体陰影
        paintHorizontalEndCapShading(gc, rect: rect, shade: finishPalette.endCapShade)

        // 上辺のシャープな金属面取りハイライト
        gc.fill(
            Path(CGRect(
                x: rect.minX + 1.0,
                y: rect.minY + 0.3,
                width: max(0, rect.width - 2.0),
                height: 0.75)),
            with: .color(finishPalette.topSpecular)
        )

        // 下縁の締め(点灯時はLEDからの微かな暖色反射を帯びる)
        let bottomEdgeColor: Color = if lightIntensity > SlatWallPlugin.lightThreshold {
            tonePalette.grazingBright.opacity(min(0.45, 0.24 * lightIntensity))
        } else {
            Color.black.opacity(finishPalette.bottomRimOpacity)
        }
        gc.fill(
            Path(CGRect(
                x: rect.minX + 1.0,
                y: rect.maxY - 0.75,
                width: max(0, rect.width - 2.0),
                height: 0.75)),
            with: .color(bottomEdgeColor)
        )
    }

    // MARK: Bottom Minimalist Metal L-Lip Ledge

    private func paintBottomMetalLedge(
        _ gc: GraphicsContext,
        slotRect: CGRect,
        ledgeRect: CGRect,
        flangeRect: CGRect,
        shadowSpace: CGFloat,
        isOccupied: Bool,
        finishPalette: SlatWallPlugin.LedgeFinish.Palette,
        tonePalette: SlatWallPlugin.LightTone.Palette,
        isPlaying: Bool,
        slatsClipPath: Path?
    ) {
        // 1. 空きスロット時: L字レッジ背面の垂直取付フランジ + 左右極小ビス2本
        if !isOccupied, flangeRect.width > 0, flangeRect.height > 0 {
            paintEmptyMountingFlange(
                gc,
                flangeRect: flangeRect,
                ledgeTopY: ledgeRect.minY,
                finishPalette: finishPalette,
                slatsClipPath: slatsClipPath
            )
        }

        // 2. レッジ下端からスラットへ落ちるドロップシャドウ(Wall=None 時はスラット上のみへ落とす)
        let shadowH = min(7.5, shadowSpace)
        if shadowH >= 2.0 {
            var shadowGC = gc
            if let slatsClipPath {
                shadowGC.clip(to: slatsClipPath)
            }
            let shadowRect = CGRect(
                x: ledgeRect.minX + 1.0,
                y: ledgeRect.maxY,
                width: max(0, ledgeRect.width - 1.2),
                height: shadowH
            )
            shadowGC.fill(
                Path(shadowRect),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: Color.black.opacity(0.46), location: 0.0),
                        .init(color: Color.black.opacity(0.16), location: 0.45),
                        .init(color: .clear, location: 1.0),
                    ]),
                    startPoint: CGPoint(x: shadowRect.midX, y: shadowRect.minY),
                    endPoint: CGPoint(x: shadowRect.midX, y: shadowRect.maxY)
                )
            )
        }

        // 3. 占有ジャケット下端に前唇が密着するごく細いコンタクトシャドウ
        if isOccupied {
            let contactRect = CGRect(
                x: slotRect.minX,
                y: ledgeRect.minY - 1.2,
                width: slotRect.width,
                height: 1.2
            )
            gc.fill(
                Path(contactRect),
                with: .linearGradient(
                    Gradient(colors: [
                        .clear,
                        Color.black.opacity(0.32),
                    ]),
                    startPoint: CGPoint(x: contactRect.midX, y: contactRect.minY),
                    endPoint: CGPoint(x: contactRect.midX, y: contactRect.maxY)
                )
            )
        }

        // 4. L字レッジ前面本体(立ち上がりリップ3.5pt + 構造ベース6.5pt)
        let bodyPath = Path(roundedRect: ledgeRect, cornerRadius: 1.3)
        gc.fill(
            bodyPath,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: finishPalette.ledgeTop, location: 0.0),
                    .init(color: finishPalette.ledgeMid, location: 0.38),
                    .init(color: finishPalette.ledgeBottom, location: 1.0),
                ]),
                startPoint: CGPoint(x: ledgeRect.midX, y: ledgeRect.minY),
                endPoint: CGPoint(x: ledgeRect.midX, y: ledgeRect.maxY)
            )
        )

        // 立ち上がりリップと棚底面の境目に微かな折り曲げライン
        let bendY = slotRect.maxY
        if bendY > ledgeRect.minY + 1.0, bendY < ledgeRect.maxY - 1.0 {
            gc.fill(
                Path(CGRect(
                    x: ledgeRect.minX + 1.0,
                    y: bendY,
                    width: max(0, ledgeRect.width - 2.0),
                    height: 0.7)),
                with: .color(Color.black.opacity(0.24))
            )
        }

        // 左右エンドキャップ陰影
        paintHorizontalEndCapShading(gc, rect: ledgeRect, shade: finishPalette.endCapShade)

        // 上端エッジのシャープな金属スペキュラ線(点灯時はわずかに間接光の温みを拾う)
        gc.fill(
            Path(CGRect(
                x: ledgeRect.minX + 1.0,
                y: ledgeRect.minY + 0.25,
                width: max(0, ledgeRect.width - 2.0),
                height: 0.85)),
            with: .color(finishPalette.topSpecular)
        )
        if lightIntensity > SlatWallPlugin.lightThreshold {
            let boost = isPlaying ? 1.25 : 1.0
            gc.fill(
                Path(CGRect(
                    x: ledgeRect.minX + 2.0,
                    y: ledgeRect.minY + 0.25,
                    width: max(0, ledgeRect.width - 4.0),
                    height: 0.85)),
                with: .color(tonePalette.rimGlow.opacity(min(0.26, 0.14 * lightIntensity * boost)))
            )
        }

        // 下端の暗い面取り線
        gc.fill(
            Path(CGRect(
                x: ledgeRect.minX + 1.0,
                y: ledgeRect.maxY - 0.9,
                width: max(0, ledgeRect.width - 2.0),
                height: 0.9)),
            with: .color(Color.black.opacity(finishPalette.bottomRimOpacity))
        )
    }

    private func paintEmptyMountingFlange(
        _ gc: GraphicsContext,
        flangeRect: CGRect,
        ledgeTopY: CGFloat,
        finishPalette: SlatWallPlugin.LedgeFinish.Palette,
        slatsClipPath: Path?
    ) {
        // フランジ背後のわずかな接地影(Wall=None 時はスラット上のみへ落とす)
        var shadowGC = gc
        if let slatsClipPath {
            shadowGC.clip(to: slatsClipPath)
        }
        let backShadow = flangeRect.offsetBy(dx: 0.6, dy: 1.0)
        shadowGC.fill(
            Path(roundedRect: backShadow, cornerRadius: 1.0),
            with: .color(Color.black.opacity(0.36))
        )

        // フランジ背面プレート本体
        gc.fill(
            Path(roundedRect: flangeRect, cornerRadius: 1.0),
            with: .linearGradient(
                Gradient(colors: [
                    finishPalette.flangeTop,
                    finishPalette.flangeBottom,
                ]),
                startPoint: CGPoint(x: flangeRect.midX, y: flangeRect.minY),
                endPoint: CGPoint(x: flangeRect.midX, y: flangeRect.maxY)
            )
        )

        // フランジ上端の繊細なベベル
        gc.fill(
            Path(CGRect(
                x: flangeRect.minX + 1.0,
                y: flangeRect.minY + 0.25,
                width: max(0, flangeRect.width - 2.0),
                height: 0.7)),
            with: .color(finishPalette.topSpecular.opacity(0.65))
        )

        // 水平棚受け面の奥行き影(前唇の上端直下に暗い折り目を入れてL字トレイ感を作る)
        let trayCreaseH = max(0, min(2.2, ledgeTopY - flangeRect.minY))
        if trayCreaseH > 0 {
            let creaseRect = CGRect(
                x: flangeRect.minX,
                y: ledgeTopY - trayCreaseH,
                width: flangeRect.width,
                height: trayCreaseH
            )
            gc.fill(
                Path(creaseRect),
                with: .linearGradient(
                    Gradient(colors: [
                        .clear,
                        Color.black.opacity(0.45),
                    ]),
                    startPoint: CGPoint(x: creaseRect.midX, y: creaseRect.minY),
                    endPoint: CGPoint(x: creaseRect.midX, y: creaseRect.maxY)
                )
            )
        }

        // 左右18% / 82%位置に極小の皿ビス頭を描画
        let visibleStripTop = flangeRect.minY
        let visibleStripBottom = min(flangeRect.maxY, ledgeTopY)
        let visibleStripH = visibleStripBottom - visibleStripTop
        guard visibleStripH >= 3.0 else { return }
        let screwY = visibleStripTop + visibleStripH * 0.48

        for ratio in [CGFloat(0.18), CGFloat(0.82)] {
            let cx = flangeRect.minX + flangeRect.width * ratio
            paintMicroScrew(
                gc,
                center: CGPoint(x: cx, y: screwY),
                finishPalette: finishPalette
            )
        }
    }

    private func paintMicroScrew(
        _ gc: GraphicsContext,
        center: CGPoint,
        finishPalette: SlatWallPlugin.LedgeFinish.Palette
    ) {
        // ザグリの暗い縁
        let recessR: CGFloat = 1.45
        gc.fill(
            Path(ellipseIn: CGRect(
                x: center.x - recessR,
                y: center.y - recessR,
                width: recessR * 2,
                height: recessR * 2)),
            with: .color(Color.black.opacity(0.68))
        )
        // ビス頭本体
        let headR: CGFloat = 1.1
        gc.fill(
            Path(ellipseIn: CGRect(
                x: center.x - headR,
                y: center.y - headR,
                width: headR * 2,
                height: headR * 2)),
            with: .color(finishPalette.screwHead)
        )
        // 左上の極小ハイライト点
        gc.fill(
            Path(ellipseIn: CGRect(
                x: center.x - 0.65,
                y: center.y - 0.65,
                width: 0.65,
                height: 0.65)),
            with: .color(finishPalette.screwHighlight)
        )
        // 中央の極小マイナス/プラス窪み
        gc.fill(
            Path(CGRect(
                x: center.x - 0.55,
                y: center.y - 0.2,
                width: 1.1,
                height: 0.4)),
            with: .color(Color.black.opacity(0.55))
        )
    }

    private func paintHorizontalEndCapShading(
        _ gc: GraphicsContext,
        rect: CGRect,
        shade: Color
    ) {
        let capW = min(3.5, rect.width * 0.08)
        guard capW > 0 else { return }
        let leftCap = CGRect(x: rect.minX, y: rect.minY, width: capW, height: rect.height)
        gc.fill(
            Path(leftCap),
            with: .linearGradient(
                Gradient(colors: [shade, .clear]),
                startPoint: CGPoint(x: leftCap.minX, y: leftCap.midY),
                endPoint: CGPoint(x: leftCap.maxX, y: leftCap.midY)
            )
        )
        let rightCap = CGRect(x: rect.maxX - capW, y: rect.minY, width: capW, height: rect.height)
        gc.fill(
            Path(rightCap),
            with: .linearGradient(
                Gradient(colors: [.clear, shade]),
                startPoint: CGPoint(x: rightCap.minX, y: rightCap.midY),
                endPoint: CGPoint(x: rightCap.maxX, y: rightCap.midY)
            )
        )
    }
}
