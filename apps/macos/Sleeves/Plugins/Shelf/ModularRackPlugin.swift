//
//  ModularRackPlugin.swift
//  Sleeves
//
//  プラグイン「モジュラーラック」(構造系、shelfStyle=.modular)。
//  USM Haller に着想を得たスイス・モダニスト様式のモジュラーレコードラック:
//  鏡面クローム等の金属チューブフレーム、全格子交点の球形ボールジョイント、
//  マット粉体塗装スチールパネル(および背面透過の Open Back モード)、
//  2.5D パースのキュービー内壁・アンビエントオクルージョン・マイクロ棚ダボ穴、
//  そして透明切り欠き上に立つクローム脚とレベリンググライドを描く。
//
//  座標はすべて「padding適用済みグリッドの左上原点」
//  (=ShelfStructureContextの定義するフレーム)で計算する。
//  ModularGeometry を shelfPaddingInsets / shelfSpacingInset /
//  slotContentOffset / shelfTransparentRegions / shelfBackdrop / shelfOverlay の
//  すべてで共有し、チューブ・ボールジョイント・キュービー床・レコード下端・
//  脚間の透明切り欠きをサブピクセル精度で一致させる。
//

import SwiftUI
import os

struct ModularRackPlugin: ShelfPlugin {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "Plugins")

    /// パラメータID。PluginState.values の永続化キーになるため変更しない
    private enum Param {
        static let panel = "modular-panel"
        static let frame = "modular-frame"
        static let depth = "modular-depth"
        static let feet = "modular-feet"
    }

    /// 粉体塗装スチールパネルの色(および背面透過の Open Back)。
    /// rawValue は settings.json の永続化値のため変更しない
    enum PanelColor: String, CaseIterable, PluginOption {
        case pureWhite = "pure-white"
        case graphite = "graphite"
        case pureOrange = "pure-orange"
        case goldenYellow = "golden-yellow"
        case steelBlue = "steel-blue"
        case forestGreen = "forest-green"
        case rubyRed = "ruby-red"
        case open = "open"

        /// 表示ラベル(Localizable.xcstrings のキー)
        var label: String {
            switch self {
            case .pureWhite:    return "Pure White"
            case .graphite:     return "Graphite Black"
            case .pureOrange:   return "Pure Orange"
            case .goldenYellow: return "Golden Yellow"
            case .steelBlue:    return "Steel Blue"
            case .forestGreen:  return "Forest Green"
            case .rubyRed:      return "Ruby Red"
            case .open:         return "Open Back"
            }
        }

        /// 設定メニューの見本スウォッチ
        var icon: PluginParameterSpec.Options.Choice.Icon? {
            switch self {
            case .pureWhite:
                return .color(red: 0.914, green: 0.898, blue: 0.863)
            case .graphite:
                return .color(red: 0.153, green: 0.165, blue: 0.180)
            case .pureOrange:
                return .color(red: 0.871, green: 0.353, blue: 0.133)
            case .goldenYellow:
                return .color(red: 0.898, green: 0.698, blue: 0.157)
            case .steelBlue:
                return .color(red: 0.176, green: 0.345, blue: 0.482)
            case .forestGreen:
                return .color(red: 0.137, green: 0.357, blue: 0.267)
            case .rubyRed:
                return .color(red: 0.663, green: 0.149, blue: 0.169)
            case .open:
                return .transparent
            }
        }

        /// 共有スナップショット透かし文字色(暗背景向け)の判定
        var isDark: Bool {
            switch self {
            case .graphite, .steelBlue, .forestGreen, .rubyRed:
                return true
            case .pureWhite, .pureOrange, .goldenYellow, .open:
                return false
            }
        }

        /// パネル面の物理ベースRGB(Open Back は底面トレイ用の Pure White を返す)
        fileprivate var baseRGB: (r: Double, g: Double, b: Double) {
            switch self {
            case .pureWhite, .open:
                return (0.914, 0.898, 0.863)
            case .graphite:
                return (0.153, 0.165, 0.180)
            case .pureOrange:
                return (0.871, 0.353, 0.133)
            case .goldenYellow:
                return (0.898, 0.698, 0.157)
            case .steelBlue:
                return (0.176, 0.345, 0.482)
            case .forestGreen:
                return (0.137, 0.357, 0.267)
            case .rubyRed:
                return (0.663, 0.149, 0.169)
            }
        }

        /// Metal シェーダ用の sRGB SIMD3
        fileprivate var baseSRGBFloat3: SIMD3<Float> {
            let b = baseRGB
            return SIMD3<Float>(Float(b.r), Float(b.g), Float(b.b))
        }

        /// キュービー各面(天井・側壁・床・背板)用の陰影付きカラーパレット
        fileprivate var palette: PanelPalette {
            let b = baseRGB
            func adjust(scale: Double, lift: Double = 0, coolShift: Double = 0) -> Color {
                let r = min(1, max(0, b.r * scale + lift - coolShift * 0.5))
                let g = min(1, max(0, b.g * scale + lift))
                let bl = min(1, max(0, b.b * scale + lift + coolShift))
                return Color(red: r, green: g, blue: bl)
            }

            if self == .graphite {
                return PanelPalette(
                    backTop: adjust(scale: 0.78),
                    backBottom: adjust(scale: 1.02, lift: 0.006),
                    ceilingNear: adjust(scale: 0.72),
                    ceilingFar: adjust(scale: 0.48),
                    sideNear: adjust(scale: 0.96, lift: 0.008),
                    sideFar: adjust(scale: 0.68),
                    floorNear: adjust(scale: 1.32, lift: 0.035),
                    floorFar: adjust(scale: 0.94, lift: 0.005),
                    floorFrontHighlight: Color.white.opacity(0.24),
                    cornerSeam: Color.black.opacity(0.45),
                    revealSeam: Color.black.opacity(0.65),
                    pinhole: Color.black.opacity(0.62),
                    contactShadowOpacity: 0.60,
                    ambientShadowOpacity: 0.32
                )
            }

            return PanelPalette(
                backTop: adjust(scale: 0.88, coolShift: 0.004),
                backBottom: adjust(scale: 0.97),
                ceilingNear: adjust(scale: 0.82),
                ceilingFar: adjust(scale: 0.67),
                sideNear: adjust(scale: 0.95),
                sideFar: adjust(scale: 0.80),
                floorNear: adjust(scale: 1.03, lift: 0.045),
                floorFar: adjust(scale: 0.91),
                floorFrontHighlight: Color.white.opacity(isDark ? 0.28 : 0.62),
                cornerSeam: Color.black.opacity(isDark ? 0.34 : 0.16),
                revealSeam: Color.black.opacity(isDark ? 0.52 : 0.34),
                pinhole: Color.black.opacity(isDark ? 0.46 : 0.28),
                contactShadowOpacity: isDark ? 0.56 : 0.40,
                ambientShadowOpacity: isDark ? 0.28 : 0.17
            )
        }
    }

    fileprivate struct PanelPalette {
        let backTop: Color
        let backBottom: Color
        let ceilingNear: Color
        let ceilingFar: Color
        let sideNear: Color
        let sideFar: Color
        let floorNear: Color
        let floorFar: Color
        let floorFrontHighlight: Color
        let cornerSeam: Color
        let revealSeam: Color
        let pinhole: Color
        let contactShadowOpacity: Double
        let ambientShadowOpacity: Double
    }

    /// 金属チューブ・ボールジョイント・脚の仕上げ。
    /// rawValue は settings.json の永続化値のため変更しない
    enum FrameFinish: String, CaseIterable, PluginOption {
        case chrome = "chrome"
        case blackChrome = "black-chrome"
        case brass = "brass"

        /// 表示ラベル(Localizable.xcstrings のキー)
        var label: String {
            switch self {
            case .chrome:      return "Polished Chrome"
            case .blackChrome: return "Matte Black"
            case .brass:       return "Brushed Brass"
            }
        }

        /// 設定メニューの丸色見本
        var icon: PluginParameterSpec.Options.Choice.Icon? {
            switch self {
            case .chrome:
                return .color(red: 0.82, green: 0.84, blue: 0.87)
            case .blackChrome:
                return .color(red: 0.17, green: 0.18, blue: 0.20)
            case .brass:
                return .color(red: 0.79, green: 0.65, blue: 0.34)
            }
        }

        /// Metal PBR シェーダ用の仕上げモード
        fileprivate var metalMode: ModularRackMetalRenderer.FinishMode {
            switch self {
            case .chrome:      return .chrome
            case .blackChrome: return .blackChrome
            case .brass:       return .brass
            }
        }

        /// チューブ断面(軸と直交方向)のマルチストップ金属グラデーション
        fileprivate var tubeGradient: Gradient {
            switch self {
            case .chrome:
                return Gradient(stops: [
                    .init(color: Color(red: 0.28, green: 0.30, blue: 0.34), location: 0.00),
                    .init(color: Color(red: 0.72, green: 0.74, blue: 0.78), location: 0.11),
                    .init(color: Color(red: 0.99, green: 0.995, blue: 1.00), location: 0.25),
                    .init(color: Color(red: 0.85, green: 0.86, blue: 0.88), location: 0.38),
                    .init(color: Color(red: 0.48, green: 0.50, blue: 0.54), location: 0.50),
                    .init(color: Color(red: 0.17, green: 0.19, blue: 0.22), location: 0.62),
                    .init(color: Color(red: 0.58, green: 0.60, blue: 0.64), location: 0.75),
                    .init(color: Color(red: 0.87, green: 0.86, blue: 0.83), location: 0.86),
                    .init(color: Color(red: 0.50, green: 0.51, blue: 0.54), location: 0.95),
                    .init(color: Color(red: 0.24, green: 0.25, blue: 0.29), location: 1.00),
                ])
            case .blackChrome:
                return Gradient(stops: [
                    .init(color: Color(red: 0.06, green: 0.065, blue: 0.075), location: 0.00),
                    .init(color: Color(red: 0.18, green: 0.19, blue: 0.21), location: 0.14),
                    .init(color: Color(red: 0.36, green: 0.38, blue: 0.42), location: 0.28),
                    .init(color: Color(red: 0.20, green: 0.21, blue: 0.24), location: 0.45),
                    .init(color: Color(red: 0.09, green: 0.095, blue: 0.11), location: 0.64),
                    .init(color: Color(red: 0.21, green: 0.22, blue: 0.25), location: 0.84),
                    .init(color: Color(red: 0.06, green: 0.065, blue: 0.075), location: 1.00),
                ])
            case .brass:
                return Gradient(stops: [
                    .init(color: Color(red: 0.34, green: 0.26, blue: 0.11), location: 0.00),
                    .init(color: Color(red: 0.75, green: 0.61, blue: 0.30), location: 0.13),
                    .init(color: Color(red: 0.98, green: 0.92, blue: 0.72), location: 0.27),
                    .init(color: Color(red: 0.81, green: 0.67, blue: 0.34), location: 0.42),
                    .init(color: Color(red: 0.36, green: 0.27, blue: 0.12), location: 0.61),
                    .init(color: Color(red: 0.78, green: 0.64, blue: 0.33), location: 0.80),
                    .init(color: Color(red: 0.54, green: 0.43, blue: 0.20), location: 0.93),
                    .init(color: Color(red: 0.28, green: 0.21, blue: 0.09), location: 1.00),
                ])
            }
        }

        /// ボールジョイント球面のオフセンター放射グラデーション
        fileprivate var ballGradient: Gradient {
            switch self {
            case .chrome:
                return Gradient(stops: [
                    .init(color: Color(red: 1.00, green: 1.00, blue: 1.00), location: 0.00),
                    .init(color: Color(red: 0.92, green: 0.93, blue: 0.95), location: 0.22),
                    .init(color: Color(red: 0.66, green: 0.68, blue: 0.72), location: 0.46),
                    .init(color: Color(red: 0.23, green: 0.25, blue: 0.29), location: 0.68),
                    .init(color: Color(red: 0.54, green: 0.56, blue: 0.59), location: 0.86),
                    .init(color: Color(red: 0.32, green: 0.34, blue: 0.38), location: 1.00),
                ])
            case .blackChrome:
                return Gradient(stops: [
                    .init(color: Color(red: 0.46, green: 0.48, blue: 0.52), location: 0.00),
                    .init(color: Color(red: 0.26, green: 0.28, blue: 0.31), location: 0.26),
                    .init(color: Color(red: 0.14, green: 0.15, blue: 0.17), location: 0.56),
                    .init(color: Color(red: 0.08, green: 0.085, blue: 0.10), location: 0.82),
                    .init(color: Color(red: 0.16, green: 0.17, blue: 0.19), location: 1.00),
                ])
            case .brass:
                return Gradient(stops: [
                    .init(color: Color(red: 1.00, green: 0.96, blue: 0.82), location: 0.00),
                    .init(color: Color(red: 0.90, green: 0.77, blue: 0.45), location: 0.25),
                    .init(color: Color(red: 0.68, green: 0.54, blue: 0.24), location: 0.52),
                    .init(color: Color(red: 0.34, green: 0.25, blue: 0.10), location: 0.76),
                    .init(color: Color(red: 0.62, green: 0.49, blue: 0.22), location: 0.92),
                    .init(color: Color(red: 0.32, green: 0.24, blue: 0.10), location: 1.00),
                ])
            }
        }

        /// ボールジョイント外周の微細リム線
        fileprivate var ballRimColor: Color {
            switch self {
            case .chrome:      return Color(red: 0.20, green: 0.22, blue: 0.26).opacity(0.65)
            case .blackChrome: return Color(red: 0.04, green: 0.04, blue: 0.05).opacity(0.85)
            case .brass:       return Color(red: 0.26, green: 0.19, blue: 0.08).opacity(0.72)
            }
        }

        /// ボールジョイント球面の下部反射ハイライト
        fileprivate var lowerBounceColor: Color {
            switch self {
            case .chrome:      return Color(red: 0.94, green: 0.93, blue: 0.89).opacity(0.45)
            case .blackChrome: return Color(red: 0.32, green: 0.34, blue: 0.38).opacity(0.32)
            case .brass:       return Color(red: 0.96, green: 0.86, blue: 0.56).opacity(0.42)
            }
        }

        /// チューブ長手方向の微かな環境光変化
        fileprivate var longitudinalSheen: Color {
            switch self {
            case .chrome:      return Color.white.opacity(0.14)
            case .blackChrome: return Color.white.opacity(0.06)
            case .brass:       return Color(red: 1.0, green: 0.95, blue: 0.78).opacity(0.12)
            }
        }

        /// グライド脚の金属ベベルカラーグラデーション
        fileprivate var glideCollarGradient: Gradient {
            switch self {
            case .chrome:
                return Gradient(stops: [
                    .init(color: Color(red: 0.34, green: 0.36, blue: 0.40), location: 0.00),
                    .init(color: Color(red: 0.96, green: 0.97, blue: 0.99), location: 0.30),
                    .init(color: Color(red: 0.46, green: 0.48, blue: 0.52), location: 0.62),
                    .init(color: Color(red: 0.82, green: 0.83, blue: 0.85), location: 0.84),
                    .init(color: Color(red: 0.30, green: 0.32, blue: 0.35), location: 1.00),
                ])
            case .blackChrome:
                return Gradient(stops: [
                    .init(color: Color(red: 0.08, green: 0.085, blue: 0.10), location: 0.00),
                    .init(color: Color(red: 0.30, green: 0.32, blue: 0.36), location: 0.32),
                    .init(color: Color(red: 0.12, green: 0.13, blue: 0.15), location: 0.68),
                    .init(color: Color(red: 0.22, green: 0.23, blue: 0.26), location: 0.86),
                    .init(color: Color(red: 0.07, green: 0.075, blue: 0.09), location: 1.00),
                ])
            case .brass:
                return Gradient(stops: [
                    .init(color: Color(red: 0.36, green: 0.27, blue: 0.11), location: 0.00),
                    .init(color: Color(red: 0.96, green: 0.88, blue: 0.62), location: 0.30),
                    .init(color: Color(red: 0.50, green: 0.39, blue: 0.17), location: 0.62),
                    .init(color: Color(red: 0.80, green: 0.66, blue: 0.33), location: 0.84),
                    .init(color: Color(red: 0.32, green: 0.24, blue: 0.10), location: 1.00),
                ])
            }
        }
    }

    /// モジュラーラック全体の単一幾何モデル。
    /// shelfPaddingInsets / shelfSpacingInset / slotContentOffset /
    /// shelfTransparentRegions / shelfBackdrop / shelfOverlay の全箇所で共有する
    struct ModularGeometry {
        static let pipeDiameter: CGFloat = 8.0
        static let pipeRadius: CGFloat = 4.0
        static let ballRadius: CGFloat = 5.2
        /// 外周チューブ中心の窓端からのインセット(ボール半径5.2pt + 外周微細影の余裕)
        static let outerInset: CGFloat = 7.0
        static let edgePaddingInset: CGFloat = 24.0
        static let topPaddingInset: CGFloat = 28.0
        static let bottomBasePaddingInset: CGFloat = 24.0
        static let columnSpacingInset: CGFloat = 34.0
        static let rowSpacingInset: CGFloat = 46.0
        /// 脚＋グライドディスク＋接地影を保護する水平クリアランス半径(pt)
        static let footClearHalfWidth: CGFloat = 9.5

        let context: ShelfStructureContext
        let canvasSize: CGSize
        let cols: Int
        let rows: Int
        let depth: Double
        let feet: Double
        let footHeight: CGFloat

        /// 脚スライダー値(0...1)から脚帯の高さ(pt)を決定論的に算出する
        /// (0.01以下は0、有効時は12...30pt、既定0.70で24pt)
        static func footHeight(feet: Double) -> CGFloat {
            let clamped = max(0, min(1, feet))
            guard clamped > 0.01 else { return 0 }
            return (11.5 + clamped * 18.0).rounded()
        }

        /// ShelfStructureContext からキャンバス全体サイズを算出する
        /// (ShelfView / ShelfShareView の padding 適用済みグリッド寸法と完全一致)
        static func canvasSize(context: ShelfStructureContext) -> CGSize {
            let cols = max(1, context.gridColumns)
            let rows = max(1, context.gridRows)
            let width = context.edgePadding * 2
                + CGFloat(cols) * context.cellSize
                + CGFloat(cols - 1) * context.columnSpacing
            let height = context.topPadding + context.bottomPadding
                + CGFloat(rows) * context.cellSize
                + CGFloat(rows - 1) * context.rowSpacing
            return CGSize(width: max(0, width), height: max(0, height))
        }

        init(
            context: ShelfStructureContext,
            canvasSize: CGSize? = nil,
            depth: Double,
            feet: Double
        ) {
            self.context = context
            self.canvasSize = canvasSize ?? Self.canvasSize(context: context)
            self.cols = max(1, context.gridColumns)
            self.rows = max(1, context.gridRows)
            self.depth = max(0, min(1, depth))
            self.feet = max(0, min(1, feet))
            self.footHeight = Self.footHeight(feet: self.feet)
        }

        /// 縦チューブ・ボールジョイントの中心X座標(col = 0...cols)
        func nodeX(col: Int) -> CGFloat {
            let clamped = max(0, min(cols, col))
            if clamped == 0 {
                return Self.outerInset
            }
            if clamped == cols {
                return max(Self.outerInset, canvasSize.width - Self.outerInset)
            }
            return context.edgePadding
                + CGFloat(clamped) * (context.cellSize + context.columnSpacing)
                - context.columnSpacing / 2
        }

        /// 横チューブ・ボールジョイントの中心Y座標(row = 0...rows)
        func nodeY(row: Int) -> CGFloat {
            let clamped = max(0, min(rows, row))
            if clamped == 0 {
                return Self.outerInset
            }
            if clamped == rows {
                return max(Self.outerInset, canvasSize.height - footHeight - Self.outerInset)
            }
            return context.topPadding
                + CGFloat(clamped) * (context.cellSize + context.rowSpacing)
                - context.rowSpacing / 2
        }

        /// Metal シェーダ用ノードX座標配列 (count = cols + 1)
        var nodeXs: [CGFloat] {
            (0...cols).map { nodeX(col: $0) }
        }

        /// Metal シェーダ用ノードY座標配列 (count = rows + 1)
        var nodeYs: [CGFloat] {
            (0...rows).map { nodeY(row: $0) }
        }

        /// 占有スロットの視覚矩形一覧 (Metal 背板/床面シャドウ用)
        var occupiedVisualRects: [CGRect] {
            var rects: [CGRect] = []
            let total = cols * rows
            rects.reserveCapacity(total)
            for slot in 0..<total where context.isSlotOccupied(slot) {
                let rect = slotVisualRect(slot: slot)
                if rect.width > 0, rect.height > 0 {
                    rects.append(rect)
                }
            }
            return rects
        }

        /// スロット(col, row)の生セル矩形(ピッチ位置)
        func slotRect(col: Int, row: Int) -> CGRect {
            CGRect(
                x: context.edgePadding
                    + CGFloat(col) * (context.cellSize + context.columnSpacing),
                y: context.topPadding
                    + CGFloat(row) * (context.cellSize + context.rowSpacing),
                width: context.cellSize,
                height: context.cellSize
            )
        }

        /// キュービー(col, row)の内側開口矩形(隣接チューブ内縁で囲まれた領域)
        func cubbyOpening(col: Int, row: Int) -> CGRect {
            let minX = nodeX(col: col) + Self.pipeRadius
            let maxX = nodeX(col: col + 1) - Self.pipeRadius
            let minY = nodeY(row: row) + Self.pipeRadius
            let maxY = nodeY(row: row + 1) - Self.pipeRadius
            return CGRect(
                x: minX,
                y: minY,
                width: max(0, maxX - minX),
                height: max(0, maxY - minY)
            )
        }

        /// 床パネル手前縁からレコード底面までの奥行きマージン(pt)。
        /// レコードを前チューブ直前に貼り付けず、白い床板の中央付近へ自然に着地させる
        func floorFrontGap(forOpeningHeight openingHeight: CGFloat) -> CGFloat {
            let verticalRoom = max(0, openingHeight - context.cellSize)
            guard depth > 0.001 else {
                return min(3.0, verticalRoom * 0.25)
            }
            return min(16.0, max(7.0, verticalRoom * 0.23))
        }

        /// キュービー(col, row)の2.5D奥行きインセット量と背板矩形。
        /// 天井・側壁はレコード外側の余白内に厳密に収めて前後逆転(occlusion reversal)を防ぎ、
        /// 床の奥行き(recessBottom)は必ず floorFrontGap より深くして
        /// 背板/床シームがレコード下端の「背後」へ覗く正しい立体配置を保証する
        func cubbyBackRect(for opening: CGRect) -> (backRect: CGRect, recess: CGFloat) {
            guard depth > 0.001, opening.width > 2, opening.height > 2 else {
                return (opening, 0)
            }
            let sideRoom = max(0, (opening.width - context.cellSize) * 0.5)
            let verticalRoom = max(0, opening.height - context.cellSize)
            let frontGap = floorFrontGap(forOpeningHeight: opening.height)
            let topRoom = max(0, verticalRoom - frontGap)

            let desired = min(opening.width, opening.height) * CGFloat(0.03 + depth * 0.075)
            let rawRecessTop = min(desired * 0.72, max(4.0, topRoom * 0.42))
            let rawRecessX = min(desired * 0.85, max(4.0, sideRoom * 0.72))
            let rawRecessBottom = min(
                opening.height * 0.24,
                frontGap + max(6.0, desired * 0.58)
            )

            let recessX = min(rawRecessX, opening.width * 0.35)
            let recessTop = min(rawRecessTop, opening.height * 0.35)
            let recessBottom = min(rawRecessBottom, opening.height * 0.35)

            let backRect = CGRect(
                x: opening.minX + recessX,
                y: opening.minY + recessTop,
                width: max(0, opening.width - recessX * 2),
                height: max(0, opening.height - recessTop - recessBottom)
            )
            return (backRect, recessX)
        }

        /// スロットごとのレコード平行移動量:
        /// 水平はキュービー開口中央に揃え、垂直は下側スチール床パネルの中央付近へ
        /// 手前の白い床帯(floorFrontGap)を残して自然に着地させる(dy >= 0 保証)
        func slotContentOffset(slot: Int) -> CGSize {
            guard slot >= 0, slot < cols * rows else { return .zero }
            let col = slot % cols
            let row = slot / cols
            let cell = slotRect(col: col, row: row)
            let opening = cubbyOpening(col: col, row: row)
            let frontGap = floorFrontGap(forOpeningHeight: opening.height)
            let targetBottom = opening.maxY - frontGap
            let dy = max(0, targetBottom - cell.maxY)
            let dx = opening.width >= cell.width ? (opening.midX - cell.midX) : 0
            return CGSize(width: dx, height: dy)
        }

        /// オフセット適用後のレコード視覚矩形(接地影の位置合わせ用)
        func slotVisualRect(slot: Int) -> CGRect {
            guard slot >= 0, slot < cols * rows else { return .zero }
            let col = slot % cols
            let row = slot / cols
            let offset = slotContentOffset(slot: slot)
            return slotRect(col: col, row: row).offsetBy(dx: offset.width, dy: offset.height)
        }

        /// 脚の間の開放空間をデスクトップ透過にする切り欠き矩形群。
        /// 最下段横チューブ＋ボールジョイントの下端より下の非インタラクティブ帯のみを返す
        func transparentRegions() -> [CGRect] {
            guard footHeight > 0 else { return [] }
            let stripTop = nodeY(row: rows) + Self.pipeRadius + 1.5
            let stripHeight = canvasSize.height - stripTop
            guard stripHeight > 1 else { return [] }

            var regions: [CGRect] = []
            regions.reserveCapacity(cols)
            for col in 0..<cols {
                let left = nodeX(col: col) + Self.footClearHalfWidth
                let right = nodeX(col: col + 1) - Self.footClearHalfWidth
                let width = right - left
                if width > 1 {
                    regions.append(CGRect(
                        x: left,
                        y: stripTop,
                        width: width,
                        height: stripHeight
                    ))
                }
            }
            return regions
        }
    }

    /// デフォルト値
    private static let defaultPanelColor = PanelColor.pureWhite
    private static let defaultFrameFinish = FrameFinish.chrome
    static let defaultDepth: Double = 0.65
    static let defaultFeet: Double = 0.70

    let id = "modular-rack"
    let displayName = "Modular Rack"
    let category: ShelfPluginCategory = .shelf
    let defaultEnabled = true
    let shelfStyle: ShelfSettings.ShelfStyle? = .modular

    init() {
        Self.logger.info("plugin registered: modular-rack ('Modular Rack')")
    }

    var parameterSpecs: [PluginParameterSpec] {
        [
            .options(.init(
                id: Param.panel,
                label: "Panel Color",
                choices: PanelColor.allCases.map { .init($0) },
                defaultValue: Self.defaultPanelColor.rawValue
            )),
            .options(.init(
                id: Param.frame,
                label: "Frame Finish",
                choices: FrameFinish.allCases.map { .init($0) },
                defaultValue: Self.defaultFrameFinish.rawValue
            )),
            .slider(.init(
                id: Param.depth,
                label: "Cabinet Depth",
                range: 0...1,
                step: 0.05,
                defaultValue: Self.defaultDepth
            )),
            .slider(.init(
                id: Param.feet,
                label: "Chrome Feet",
                range: 0...1,
                step: 0.05,
                defaultValue: Self.defaultFeet
            )),
        ]
    }

    // MARK: - 壁バックドロップ抑止・透かし文字色

    /// 独立型のモジュラースチール家具のため壁・ガラス背景を抑止する
    /// (脚間の透明空間および Open Back 透過のため)
    func suppressesWallBackdrop(context: ShelfStructureContext) -> Bool {
        true
    }

    /// 暗色パネル選択時は共有スナップショットの透かしを淡色にする
    func prefersDarkWatermark(context: ShelfStructureContext) -> Bool {
        resolvedPanelColor(values: context.values).isDark
    }

    // MARK: - (b) ジャケット面オーバーレイ(キュービー天井落ち影・内壁AO・接地エッジ)

    /// キュービー内部に収まったレコードジャケットへ天井からの柔らかな落ち影、
    /// 左右側壁の微細アンビエントオクルージョン、下端の接地エッジを重ねる。
    /// フック(b)のため角丸クリップおよび LeanDepth 等の面変形に自動で追従し、
    /// 明るい白系ジャケットもキュービー背板と同じスタジオ照明下へ自然に馴染む
    func jacketOverlay(context: ShelfPluginContext) -> AnyView? {
        let depth = resolvedDepth(values: context.values)
        let panel = resolvedPanelColor(values: context.values)
        if depth <= 0.01 && panel == .open {
            return nil
        }

        let isOpen = (panel == .open)
        let openScale = isOpen ? 0.42 : 1.0
        // 既定 depth=0.65 (enclosed) で上端 opacity ≈ 0.18、8% で 0.10、18% で 0.03、26% で 0.0
        let ceilingStrength = (0.06 + depth * 0.185) * openScale
        let sideStrength = (0.03 + depth * 0.035) * (isOpen ? 0.25 : 1.0)
        let bottomStrength = 0.085 + depth * 0.015
        let shadowTone = Color(red: 0.08, green: 0.075, blue: 0.065)

        return AnyView(
            ZStack(alignment: .bottom) {
                // 1. キュービー天井からの柔らかなオーバーヘッド落ち影(上部 26%)
                LinearGradient(
                    stops: [
                        .init(color: shadowTone.opacity(ceilingStrength), location: 0.00),
                        .init(color: shadowTone.opacity(ceilingStrength * 0.56), location: 0.08),
                        .init(color: shadowTone.opacity(ceilingStrength * 0.17), location: 0.18),
                        .init(color: .clear, location: 0.26),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                // 2. 左右側壁に囲まれた微細なアンビエントオクルージョン(左右 4%)
                if sideStrength > 0.002 {
                    LinearGradient(
                        stops: [
                            .init(color: shadowTone.opacity(sideStrength), location: 0.00),
                            .init(color: .clear, location: 0.04),
                            .init(color: .clear, location: 0.96),
                            .init(color: shadowTone.opacity(sideStrength * 1.12), location: 1.00),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }

                // 3. 棚床に接するジャケット底面の繊細な接地グラウンディング縁(下端 2pt)
                LinearGradient(
                    colors: [.clear, shadowTone.opacity(bottomStrength)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 2.0)
            }
            .allowsHitTesting(false)
        )
    }

    // MARK: - (g) 外周余白への追加要求(inset)

    func shelfPaddingInsets(
        values: [String: PluginParameterValue]
    ) -> (edge: CGFloat, top: CGFloat, bottom: CGFloat) {
        let feet = resolvedFeet(values: values)
        let footH = ModularGeometry.footHeight(feet: feet)
        return (
            edge: ModularGeometry.edgePaddingInset,
            top: ModularGeometry.topPaddingInset,
            bottom: ModularGeometry.bottomBasePaddingInset + footH
        )
    }

    // MARK: - (h) レコード間隔への追加要求(spacing inset)

    func shelfSpacingInset(
        values: [String: PluginParameterValue]
    ) -> (column: CGFloat, row: CGFloat) {
        (
            column: ModularGeometry.columnSpacingInset,
            row: ModularGeometry.rowSpacingInset
        )
    }

    // MARK: - (i) スロットごとのコンテンツオフセット

    func slotContentOffset(
        slot: Int, context: ShelfStructureContext
    ) -> CGSize {
        let geo = ModularGeometry(
            context: context,
            depth: resolvedDepth(values: context.values),
            feet: resolvedFeet(values: context.values)
        )
        return geo.slotContentOffset(slot: slot)
    }

    // MARK: - (j) 窓の透明領域(脚間の開放空間)

    func shelfTransparentRegions(context: ShelfStructureContext) -> [CGRect] {
        let geo = ModularGeometry(
            context: context,
            depth: resolvedDepth(values: context.values),
            feet: resolvedFeet(values: context.values)
        )
        return geo.transparentRegions()
    }

    // MARK: - (e) グリッド背面(Metal PBR キュービー内壁・背板・接地影)

    func shelfBackdrop(context: ShelfStructureContext) -> AnyView? {
        let panelColor = resolvedPanelColor(values: context.values)
        let frameFinish = resolvedFrameFinish(values: context.values)
        let depth = resolvedDepth(values: context.values)
        let feet = resolvedFeet(values: context.values)
        logAppliedOnce(
            panelColor: panelColor,
            frameFinish: frameFinish,
            depth: depth,
            feet: feet,
            columns: context.gridColumns,
            rows: context.gridRows
        )

        return AnyView(
            ModularBackdropView(
                context: context,
                panelColor: panelColor,
                frameFinish: frameFinish,
                depth: depth,
                feet: feet
            )
            .allowsHitTesting(false)
        )
    }

    // MARK: - (f) グリッド前面(Metal PBR クロームチューブ・ボールジョイント・クローム脚)

    func shelfOverlay(context: ShelfStructureContext) -> AnyView? {
        let panelColor = resolvedPanelColor(values: context.values)
        let frameFinish = resolvedFrameFinish(values: context.values)
        let depth = resolvedDepth(values: context.values)
        let feet = resolvedFeet(values: context.values)

        return AnyView(
            ModularHardwareOverlayView(
                context: context,
                panelColor: panelColor,
                frameFinish: frameFinish,
                depth: depth,
                feet: feet
            )
            .allowsHitTesting(false)
        )
    }

    /// Metal 非対応環境向けフォールバック: キュービー内壁と背板を描く
    fileprivate static func paintFallbackBackdrop(
        _ gc: GraphicsContext,
        size: CGSize,
        context: ShelfStructureContext,
        panelColor: PanelColor,
        frameFinish: FrameFinish,
        depth: Double,
        feet: Double
    ) {
        guard size.width > 0, size.height > 0, context.cellSize > 0 else { return }
        let geo = ModularGeometry(
            context: context,
            canvasSize: size,
            depth: depth,
            feet: feet
        )
        let palette = panelColor.palette

        for row in 0..<geo.rows {
            for col in 0..<geo.cols {
                let opening = geo.cubbyOpening(col: col, row: row)
                guard opening.width > 0, opening.height > 0 else { continue }
                let slot = row * geo.cols + col
                let isOccupied = context.isSlotOccupied(slot)
                let visualRect = isOccupied ? geo.slotVisualRect(slot: slot) : .zero

                if panelColor == .open {
                    paintOpenCubby(
                        gc,
                        opening: opening,
                        geo: geo,
                        palette: palette,
                        isOccupied: isOccupied,
                        visualRect: visualRect
                    )
                } else {
                    paintEnclosedCubby(
                        gc,
                        opening: opening,
                        geo: geo,
                        palette: palette,
                        isOccupied: isOccupied,
                        visualRect: visualRect
                    )
                }
            }
        }
    }

    /// Metal 非対応環境向けフォールバック: 金属フレーム・ボールジョイントを描く
    fileprivate static func paintFallbackHardware(
        _ gc: GraphicsContext,
        size: CGSize,
        context: ShelfStructureContext,
        panelColor: PanelColor,
        frameFinish: FrameFinish,
        depth: Double,
        feet: Double
    ) {
        guard size.width > 0, size.height > 0, context.cellSize > 0 else { return }
        let geo = ModularGeometry(
            context: context,
            canvasSize: size,
            depth: depth,
            feet: feet
        )

        if panelColor != .open {
            paintTubeEdgeShadows(gc, geo: geo)
        }
        if geo.footHeight > 0 {
            paintFeet(gc, geo: geo, finish: frameFinish)
        }
        paintHorizontalTubes(gc, geo: geo, finish: frameFinish)
        paintVerticalTubes(gc, geo: geo, finish: frameFinish)
        paintBallJoints(gc, geo: geo, finish: frameFinish)
    }

    // MARK: - キュービー内部描画(背面パネルあり)

    private static func paintEnclosedCubby(
        _ gc: GraphicsContext,
        opening: CGRect,
        geo: ModularGeometry,
        palette: PanelPalette,
        isOccupied: Bool,
        visualRect: CGRect
    ) {
        let (backRect, recess) = geo.cubbyBackRect(for: opening)

        // (a) 背板パネル(マット粉体塗装の上下緩やかな陰影)
        if backRect.width > 0, backRect.height > 0 {
            gc.fill(
                Path(backRect),
                with: .linearGradient(
                    Gradient(colors: [palette.backTop, palette.backBottom]),
                    startPoint: CGPoint(x: backRect.midX, y: backRect.minY),
                    endPoint: CGPoint(x: backRect.midX, y: backRect.maxY)
                )
            )
            // 背板4辺のアンビエントオクルージョン(角で重なって奥行きを深める)
            paintPanelAO(gc, rect: backRect, topStrength: 0.20, sideStrength: 0.11, bottomStrength: 0.08)
        }

        // (b) 4枚の台形内壁(天井・左右側壁・床)
        let floorPath: Path
        if recess > 0.5 {
            let ceilingPath = trapezoidPath(
                CGPoint(x: opening.minX, y: opening.minY),
                CGPoint(x: opening.maxX, y: opening.minY),
                CGPoint(x: backRect.maxX, y: backRect.minY),
                CGPoint(x: backRect.minX, y: backRect.minY)
            )
            gc.fill(
                ceilingPath,
                with: .linearGradient(
                    Gradient(colors: [palette.ceilingNear, palette.ceilingFar]),
                    startPoint: CGPoint(x: opening.midX, y: opening.minY),
                    endPoint: CGPoint(x: opening.midX, y: backRect.minY)
                )
            )

            let leftPath = trapezoidPath(
                CGPoint(x: opening.minX, y: opening.minY),
                CGPoint(x: backRect.minX, y: backRect.minY),
                CGPoint(x: backRect.minX, y: backRect.maxY),
                CGPoint(x: opening.minX, y: opening.maxY)
            )
            gc.fill(
                leftPath,
                with: .linearGradient(
                    Gradient(colors: [palette.sideNear, palette.sideFar]),
                    startPoint: CGPoint(x: opening.minX, y: opening.midY),
                    endPoint: CGPoint(x: backRect.minX, y: opening.midY)
                )
            )

            let rightPath = trapezoidPath(
                CGPoint(x: backRect.maxX, y: backRect.minY),
                CGPoint(x: opening.maxX, y: opening.minY),
                CGPoint(x: opening.maxX, y: opening.maxY),
                CGPoint(x: backRect.maxX, y: backRect.maxY)
            )
            gc.fill(
                rightPath,
                with: .linearGradient(
                    Gradient(colors: [palette.sideNear, palette.sideFar]),
                    startPoint: CGPoint(x: opening.maxX, y: opening.midY),
                    endPoint: CGPoint(x: backRect.maxX, y: opening.midY)
                )
            )

            floorPath = trapezoidPath(
                CGPoint(x: backRect.minX, y: backRect.maxY),
                CGPoint(x: backRect.maxX, y: backRect.maxY),
                CGPoint(x: opening.maxX, y: opening.maxY),
                CGPoint(x: opening.minX, y: opening.maxY)
            )
            gc.fill(
                floorPath,
                with: .linearGradient(
                    Gradient(colors: [palette.floorFar, palette.floorNear]),
                    startPoint: CGPoint(x: opening.midX, y: backRect.maxY),
                    endPoint: CGPoint(x: opening.midX, y: opening.maxY)
                )
            )

            // 側壁奥側のマイクロ棚ダボ穴列(USM Haller 側板ディテール)
            if geo.depth >= 0.35, recess >= 6 {
                paintSidePerforations(
                    gc,
                    opening: opening,
                    backRect: backRect,
                    recess: recess,
                    color: palette.pinhole
                )
            }

            // 背板周囲の繊細なパネル合わせ目のみ描く(ハードな45°対角アウトラインは描かない)
            gc.stroke(Path(backRect), with: .color(palette.cornerSeam.opacity(0.45)), lineWidth: 0.5)
        } else {
            floorPath = Path(CGRect(
                x: opening.minX,
                y: max(opening.minY, opening.maxY - 6),
                width: opening.width,
                height: min(6, opening.height)
            ))
        }

        // (c) 床パネル手前縁の繊細なハイライト(上方照明を受ける鋼板の折り目)
        gc.fill(
            Path(CGRect(
                x: opening.minX + 1,
                y: opening.maxY - 1.5,
                width: max(0, opening.width - 2),
                height: 1.0
            )),
            with: .color(palette.floorFrontHighlight)
        )

        // (d) 占有スロットの床面接地影(レコード下端直下)
        if isOccupied, visualRect.width > 0 {
            paintRecordFloorShadow(
                gc,
                clipPath: floorPath,
                visualRect: visualRect,
                palette: palette
            )
        }

        // (e) チューブ溝にパネルが収まる USM 特有のパネルリビール細溝
        gc.stroke(
            Path(opening.insetBy(dx: 0.5, dy: 0.5)),
            with: .color(palette.revealSeam),
            lineWidth: 1.0
        )
    }

    // MARK: - キュービー内部描画(Open Back 透過モード)

    private static func paintOpenCubby(
        _ gc: GraphicsContext,
        opening: CGRect,
        geo: ModularGeometry,
        palette: PanelPalette,
        isOccupied: Bool,
        visualRect: CGRect
    ) {
        let (backRect, recess) = geo.cubbyBackRect(for: opening)

        // 背面は一切塗らずデスクトップをそのまま透かす。
        // 水平の白い底面トレイ棚板と極細の左右チャンネル縁だけを描く
        let shelfPath: Path
        let shelfBackY: CGFloat
        if recess > 0.5 {
            shelfBackY = backRect.maxY
            shelfPath = trapezoidPath(
                CGPoint(x: backRect.minX, y: backRect.maxY),
                CGPoint(x: backRect.maxX, y: backRect.maxY),
                CGPoint(x: opening.maxX, y: opening.maxY),
                CGPoint(x: opening.minX, y: opening.maxY)
            )
        } else {
            let stripH = min(7.0, opening.height * 0.10)
            shelfBackY = opening.maxY - stripH
            shelfPath = Path(CGRect(
                x: opening.minX,
                y: shelfBackY,
                width: opening.width,
                height: stripH
            ))
        }

        // 水平底面トレイ
        gc.fill(
            shelfPath,
            with: .linearGradient(
                Gradient(colors: [palette.floorFar, palette.floorNear]),
                startPoint: CGPoint(x: opening.midX, y: shelfBackY),
                endPoint: CGPoint(x: opening.midX, y: opening.maxY)
            )
        )
        // 底面トレイ下の柔らかな落ち影(鋼板トレイがフレームに収まる立体感)
        let underShadowH = min(2.4, max(0, opening.maxY - shelfBackY))
        if underShadowH > 0.5 {
            let underShadow = CGRect(
                x: opening.minX,
                y: opening.maxY - underShadowH,
                width: opening.width,
                height: underShadowH
            )
            gc.fill(
                Path(underShadow),
                with: .linearGradient(
                    Gradient(colors: [.clear, .black.opacity(0.24)]),
                    startPoint: CGPoint(x: underShadow.midX, y: underShadow.minY),
                    endPoint: CGPoint(x: underShadow.midX, y: underShadow.maxY)
                )
            )
        }
        // 奥縁の薄い鋼板エッジと手前ハイライト
        gc.stroke(shelfPath, with: .color(Color.black.opacity(0.20)), lineWidth: 0.75)
        gc.fill(
            Path(CGRect(
                x: opening.minX + 1,
                y: opening.maxY - 1.5,
                width: max(0, opening.width - 2),
                height: 1.0
            )),
            with: .color(palette.floorFrontHighlight)
        )

        // 左右のスリムなチャンネルリップ(フレーム内縁の精密感)
        let lipW: CGFloat = 2.0
        let leftLip = CGRect(x: opening.minX, y: opening.minY, width: lipW, height: opening.height)
        let rightLip = CGRect(x: opening.maxX - lipW, y: opening.minY, width: lipW, height: opening.height)
        gc.fill(Path(leftLip), with: .color(palette.sideNear.opacity(0.65)))
        gc.fill(Path(rightLip), with: .color(palette.sideNear.opacity(0.65)))

        // 占有スロットの接地影(底面トレイ内にクリップし透過背景へはみ出させない)
        if isOccupied, visualRect.width > 0 {
            paintRecordFloorShadow(
                gc,
                clipPath: shelfPath,
                visualRect: visualRect,
                palette: palette
            )
        }
    }

    // MARK: - キュービー補助描画(AO・ダボ穴・接地影)

    private static func paintPanelAO(
        _ gc: GraphicsContext,
        rect: CGRect,
        topStrength: Double,
        sideStrength: Double,
        bottomStrength: Double
    ) {
        let topH = min(22, rect.height * 0.24)
        if topH > 0 {
            let band = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: topH)
            gc.fill(
                Path(band),
                with: .linearGradient(
                    Gradient(colors: [.black.opacity(topStrength), .clear]),
                    startPoint: CGPoint(x: band.midX, y: band.minY),
                    endPoint: CGPoint(x: band.midX, y: band.maxY)
                )
            )
        }

        let sideW = min(14, rect.width * 0.16)
        if sideW > 0 {
            let leftBand = CGRect(x: rect.minX, y: rect.minY, width: sideW, height: rect.height)
            gc.fill(
                Path(leftBand),
                with: .linearGradient(
                    Gradient(colors: [.black.opacity(sideStrength), .clear]),
                    startPoint: CGPoint(x: leftBand.minX, y: leftBand.midY),
                    endPoint: CGPoint(x: leftBand.maxX, y: leftBand.midY)
                )
            )
            let rightBand = CGRect(x: rect.maxX - sideW, y: rect.minY, width: sideW, height: rect.height)
            gc.fill(
                Path(rightBand),
                with: .linearGradient(
                    Gradient(colors: [.black.opacity(sideStrength), .clear]),
                    startPoint: CGPoint(x: rightBand.maxX, y: rightBand.midY),
                    endPoint: CGPoint(x: rightBand.minX, y: rightBand.midY)
                )
            )
        }

        let bottomH = min(12, rect.height * 0.14)
        if bottomH > 0 {
            let band = CGRect(x: rect.minX, y: rect.maxY - bottomH, width: rect.width, height: bottomH)
            gc.fill(
                Path(band),
                with: .linearGradient(
                    Gradient(colors: [.black.opacity(bottomStrength), .clear]),
                    startPoint: CGPoint(x: band.midX, y: band.maxY),
                    endPoint: CGPoint(x: band.midX, y: band.minY)
                )
            )
        }
    }

    /// 側壁奥縁に沿って並ぶ微細な棚ダボ穴列
    private static func paintSidePerforations(
        _ gc: GraphicsContext,
        opening: CGRect,
        backRect: CGRect,
        recess: CGFloat,
        color: Color
    ) {
        let dotDiameter: CGFloat = 1.15
        let spacing: CGFloat = 7.5
        let insetFromBack = max(2.2, recess * 0.22)
        let leftX = backRect.minX - insetFromBack
        let rightX = backRect.maxX + insetFromBack
        let startY = backRect.minY + 8
        let endY = backRect.maxY - 8
        guard endY > startY else { return }

        var dots = Path()
        var y = startY
        while y <= endY {
            dots.addEllipse(in: CGRect(
                x: leftX - dotDiameter / 2,
                y: y - dotDiameter / 2,
                width: dotDiameter,
                height: dotDiameter
            ))
            dots.addEllipse(in: CGRect(
                x: rightX - dotDiameter / 2,
                y: y - dotDiameter / 2,
                width: dotDiameter,
                height: dotDiameter
            ))
            y += spacing
        }
        gc.fill(dots, with: .color(color))
    }

    /// 占有スロットのレコード下端に落ちる床面接地影
    private static func paintRecordFloorShadow(
        _ gc: GraphicsContext,
        clipPath: Path,
        visualRect: CGRect,
        palette: PanelPalette
    ) {
        var clipped = gc
        clipped.clip(to: clipPath)

        // 1. レコード背後の床面へ落ちる暗影(立てかけたスリーブの裏側)
        let rearRect = CGRect(
            x: visualRect.minX - 4,
            y: visualRect.maxY - 7.5,
            width: visualRect.width + 8,
            height: 8.0
        )
        clipped.fill(
            Path(roundedRect: rearRect, cornerRadius: 3.0),
            with: .linearGradient(
                Gradient(colors: [
                    .clear,
                    .black.opacity(palette.ambientShadowOpacity * 1.15),
                ]),
                startPoint: CGPoint(x: rearRect.midX, y: rearRect.minY),
                endPoint: CGPoint(x: rearRect.midX, y: rearRect.maxY)
            )
        )

        // 2. 手前の白い床帯へ柔らかく広がる前方フェザー影
        let forwardRect = CGRect(
            x: visualRect.minX - 6,
            y: visualRect.maxY - 1.0,
            width: visualRect.width + 12,
            height: 9.0
        )
        clipped.fill(
            Path(roundedRect: forwardRect, cornerRadius: 4.0),
            with: .linearGradient(
                Gradient(colors: [
                    .black.opacity(palette.ambientShadowOpacity * 0.90),
                    .black.opacity(palette.ambientShadowOpacity * 0.25),
                    .clear,
                ]),
                startPoint: CGPoint(x: forwardRect.midX, y: forwardRect.minY),
                endPoint: CGPoint(x: forwardRect.midX, y: forwardRect.maxY)
            )
        )

        // 3. ジャケット底面直下の締まった接地ライン影
        let contactRect = CGRect(
            x: visualRect.minX + 1,
            y: visualRect.maxY - 0.7,
            width: max(0, visualRect.width - 2),
            height: 2.6
        )
        clipped.fill(
            Path(roundedRect: contactRect, cornerRadius: 1.2),
            with: .linearGradient(
                Gradient(colors: [
                    .black.opacity(palette.contactShadowOpacity),
                    .black.opacity(palette.contactShadowOpacity * 0.30),
                    .clear,
                ]),
                startPoint: CGPoint(x: contactRect.midX, y: contactRect.minY),
                endPoint: CGPoint(x: contactRect.midX, y: contactRect.maxY)
            )
        )
    }

    // MARK: - 脚＋レベリンググライド描画

    private static func paintFeet(
        _ gc: GraphicsContext,
        geo: ModularGeometry,
        finish: FrameFinish
    ) {
        let bottomNodeY = geo.nodeY(row: geo.rows)
        let footBottomY = geo.canvasSize.height - 1.5
        let glideHeight: CGFloat = 4.2
        let glideWidth: CGFloat = 14.0
        let collarHeight: CGFloat = 1.9
        let rubberHeight: CGFloat = glideHeight - collarHeight
        let stemHeight: CGFloat = 2.4
        let stemWidth: CGFloat = 3.8
        let shaftWidth: CGFloat = ModularGeometry.pipeDiameter - 0.6

        let glideTopY = footBottomY - glideHeight
        let stemTopY = glideTopY - stemHeight
        let shaftTopY = bottomNodeY + ModularGeometry.pipeRadius * 0.65
        let shaftHeight = max(0, stemTopY - shaftTopY)

        for col in 0...geo.cols {
            let cx = geo.nodeX(col: col)

            // 1. 脚チューブ本体(円筒金属グラデーション)
            if shaftHeight > 0.5 {
                let shaftRect = CGRect(
                    x: cx - shaftWidth / 2,
                    y: shaftTopY,
                    width: shaftWidth,
                    height: shaftHeight
                )
                gc.fill(
                    Path(shaftRect),
                    with: .linearGradient(
                        finish.tubeGradient,
                        startPoint: CGPoint(x: shaftRect.minX, y: shaftRect.midY),
                        endPoint: CGPoint(x: shaftRect.maxX, y: shaftRect.midY)
                    )
                )
                // ボールジョイント直下のソケット落ち影
                let socketShadowH = min(4.0, shaftHeight)
                let socketRect = CGRect(
                    x: shaftRect.minX,
                    y: shaftRect.minY,
                    width: shaftRect.width,
                    height: socketShadowH
                )
                gc.fill(
                    Path(socketRect),
                    with: .linearGradient(
                        Gradient(colors: [.black.opacity(0.45), .clear]),
                        startPoint: CGPoint(x: socketRect.midX, y: socketRect.minY),
                        endPoint: CGPoint(x: socketRect.midX, y: socketRect.maxY)
                    )
                )
                // チューブ左右の極細輪郭
                gc.stroke(
                    Path(shaftRect),
                    with: .color(.black.opacity(0.22)),
                    lineWidth: 0.5
                )
            }

            // 2. 細いネジ式レベリング軸
            let stemRect = CGRect(
                x: cx - stemWidth / 2,
                y: stemTopY,
                width: stemWidth,
                height: stemHeight + 0.5
            )
            gc.fill(
                Path(stemRect),
                with: .linearGradient(
                    finish.tubeGradient,
                    startPoint: CGPoint(x: stemRect.minX, y: stemRect.midY),
                    endPoint: CGPoint(x: stemRect.maxX, y: stemRect.midY)
                )
            )
            gc.fill(
                Path(CGRect(x: stemRect.minX, y: stemRect.minY, width: stemRect.width, height: 1.0)),
                with: .color(.black.opacity(0.38))
            )

            // 3. 床面の微細な接地影
            let groundShadowRect = CGRect(
                x: cx - glideWidth * 0.54,
                y: footBottomY - 0.6,
                width: glideWidth * 1.08,
                height: 2.0
            )
            gc.fill(
                Path(ellipseIn: groundShadowRect),
                with: .color(.black.opacity(0.28))
            )

            // 4. 切削金属ベベルカラー(グライド上部)
            let collarRect = CGRect(
                x: cx - glideWidth * 0.44,
                y: glideTopY,
                width: glideWidth * 0.88,
                height: collarHeight + 0.4
            )
            gc.fill(
                Path(roundedRect: collarRect, cornerRadius: 0.9),
                with: .linearGradient(
                    finish.glideCollarGradient,
                    startPoint: CGPoint(x: collarRect.minX, y: collarRect.midY),
                    endPoint: CGPoint(x: collarRect.maxX, y: collarRect.midY)
                )
            )

            // 5. マットダークラバー製レベリングパッド(グライド底部)
            let rubberRect = CGRect(
                x: cx - glideWidth / 2,
                y: glideTopY + collarHeight,
                width: glideWidth,
                height: rubberHeight
            )
            gc.fill(
                Path(roundedRect: rubberRect, cornerRadius: 1.0),
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0.22, green: 0.23, blue: 0.25),
                        Color(red: 0.10, green: 0.11, blue: 0.13),
                    ]),
                    startPoint: CGPoint(x: rubberRect.midX, y: rubberRect.minY),
                    endPoint: CGPoint(x: rubberRect.midX, y: rubberRect.maxY)
                )
            )
            gc.stroke(
                Path(roundedRect: rubberRect, cornerRadius: 1.0),
                with: .color(.black.opacity(0.35)),
                lineWidth: 0.5
            )
        }
    }

    // MARK: - オーバーレイ描画(金属チューブ・ボールジョイント)

    /// チューブ内縁からキュービー側へ落ちる柔らかな縁影
    private static func paintTubeEdgeShadows(
        _ gc: GraphicsContext,
        geo: ModularGeometry
    ) {
        let r = ModularGeometry.pipeRadius
        let hShadowDepth: CGFloat = 2.8
        let vShadowDepth: CGFloat = 2.0

        for row in 0..<geo.rows {
            let topY = geo.nodeY(row: row) + r
            let bottomY = geo.nodeY(row: row + 1) - r
            for col in 0..<geo.cols {
                let leftX = geo.nodeX(col: col) + r
                let rightX = geo.nodeX(col: col + 1) - r
                let width = rightX - leftX
                let height = bottomY - topY
                guard width > 1, height > 1 else { continue }

                // 上チューブ下縁の落ち影
                let topBand = CGRect(x: leftX, y: topY, width: width, height: min(hShadowDepth, height))
                gc.fill(
                    Path(topBand),
                    with: .linearGradient(
                        Gradient(colors: [.black.opacity(0.22), .clear]),
                        startPoint: CGPoint(x: topBand.midX, y: topBand.minY),
                        endPoint: CGPoint(x: topBand.midX, y: topBand.maxY)
                    )
                )

                // 左右チューブ内縁の微細縁影
                let sideW = min(vShadowDepth, width * 0.25)
                let leftBand = CGRect(x: leftX, y: topY, width: sideW, height: height)
                gc.fill(
                    Path(leftBand),
                    with: .linearGradient(
                        Gradient(colors: [.black.opacity(0.14), .clear]),
                        startPoint: CGPoint(x: leftBand.minX, y: leftBand.midY),
                        endPoint: CGPoint(x: leftBand.maxX, y: leftBand.midY)
                    )
                )
                let rightBand = CGRect(x: rightX - sideW, y: topY, width: sideW, height: height)
                gc.fill(
                    Path(rightBand),
                    with: .linearGradient(
                        Gradient(colors: [.black.opacity(0.14), .clear]),
                        startPoint: CGPoint(x: rightBand.maxX, y: rightBand.midY),
                        endPoint: CGPoint(x: rightBand.minX, y: rightBand.midY)
                    )
                )
            }
        }
    }

    /// 水平チューブセグメント群
    private static func paintHorizontalTubes(
        _ gc: GraphicsContext,
        geo: ModularGeometry,
        finish: FrameFinish
    ) {
        let r = ModularGeometry.pipeRadius
        let d = ModularGeometry.pipeDiameter
        let ballInset = ModularGeometry.ballRadius * 0.72

        for row in 0...geo.rows {
            let cy = geo.nodeY(row: row)
            for col in 0..<geo.cols {
                let startX = geo.nodeX(col: col) + ballInset
                let endX = geo.nodeX(col: col + 1) - ballInset
                let width = endX - startX
                guard width > 0.5 else { continue }

                let rect = CGRect(x: startX, y: cy - r, width: width, height: d)
                gc.fill(
                    Path(rect),
                    with: .linearGradient(
                        finish.tubeGradient,
                        startPoint: CGPoint(x: rect.midX, y: rect.minY),
                        endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                    )
                )

                // 長手方向の緩やかなスタジオ環境光グラデーション
                gc.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(colors: [.clear, finish.longitudinalSheen, .clear]),
                        startPoint: CGPoint(x: rect.minX, y: rect.midY),
                        endPoint: CGPoint(x: rect.maxX, y: rect.midY)
                    )
                )

                // 両端ボールジョイント接合部の微細ソケット影
                paintTubeEndSocketAO(gc, rect: rect, horizontal: true)

                // 上下縁のシャープな金属エッジ線
                gc.fill(
                    Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 0.5)),
                    with: .color(.black.opacity(0.26))
                )
                gc.fill(
                    Path(CGRect(x: rect.minX, y: rect.maxY - 0.5, width: rect.width, height: 0.5)),
                    with: .color(.black.opacity(0.32))
                )
            }
        }
    }

    /// 垂直チューブセグメント群
    private static func paintVerticalTubes(
        _ gc: GraphicsContext,
        geo: ModularGeometry,
        finish: FrameFinish
    ) {
        let r = ModularGeometry.pipeRadius
        let d = ModularGeometry.pipeDiameter
        let ballInset = ModularGeometry.ballRadius * 0.72

        for col in 0...geo.cols {
            let cx = geo.nodeX(col: col)
            for row in 0..<geo.rows {
                let startY = geo.nodeY(row: row) + ballInset
                let endY = geo.nodeY(row: row + 1) - ballInset
                let height = endY - startY
                guard height > 0.5 else { continue }

                let rect = CGRect(x: cx - r, y: startY, width: d, height: height)
                gc.fill(
                    Path(rect),
                    with: .linearGradient(
                        finish.tubeGradient,
                        startPoint: CGPoint(x: rect.minX, y: rect.midY),
                        endPoint: CGPoint(x: rect.maxX, y: rect.midY)
                    )
                )

                // 長手方向の緩やかなスタジオ環境光グラデーション
                gc.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(colors: [.clear, finish.longitudinalSheen, .clear]),
                        startPoint: CGPoint(x: rect.midX, y: rect.minY),
                        endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                    )
                )

                // 上下端ボールジョイント接合部の微細ソケット影
                paintTubeEndSocketAO(gc, rect: rect, horizontal: false)

                // 左右縁のシャープな金属エッジ線
                gc.fill(
                    Path(CGRect(x: rect.minX, y: rect.minY, width: 0.5, height: rect.height)),
                    with: .color(.black.opacity(0.24))
                )
                gc.fill(
                    Path(CGRect(x: rect.maxX - 0.5, y: rect.minY, width: 0.5, height: rect.height)),
                    with: .color(.black.opacity(0.30))
                )
            }
        }
    }

    /// チューブ両端がボールジョイントへ差し込まれる接合溝のAO
    private static func paintTubeEndSocketAO(
        _ gc: GraphicsContext,
        rect: CGRect,
        horizontal: Bool
    ) {
        let capLen = min(4.5, (horizontal ? rect.width : rect.height) * 0.25)
        guard capLen > 0.5 else { return }

        if horizontal {
            let leftCap = CGRect(x: rect.minX, y: rect.minY, width: capLen, height: rect.height)
            gc.fill(
                Path(leftCap),
                with: .linearGradient(
                    Gradient(colors: [.black.opacity(0.42), .clear]),
                    startPoint: CGPoint(x: leftCap.minX, y: leftCap.midY),
                    endPoint: CGPoint(x: leftCap.maxX, y: leftCap.midY)
                )
            )
            let rightCap = CGRect(x: rect.maxX - capLen, y: rect.minY, width: capLen, height: rect.height)
            gc.fill(
                Path(rightCap),
                with: .linearGradient(
                    Gradient(colors: [.black.opacity(0.42), .clear]),
                    startPoint: CGPoint(x: rightCap.maxX, y: rightCap.midY),
                    endPoint: CGPoint(x: rightCap.minX, y: rightCap.midY)
                )
            )
        } else {
            let topCap = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: capLen)
            gc.fill(
                Path(topCap),
                with: .linearGradient(
                    Gradient(colors: [.black.opacity(0.42), .clear]),
                    startPoint: CGPoint(x: topCap.midX, y: topCap.minY),
                    endPoint: CGPoint(x: topCap.midX, y: topCap.maxY)
                )
            )
            let bottomCap = CGRect(x: rect.minX, y: rect.maxY - capLen, width: rect.width, height: capLen)
            gc.fill(
                Path(bottomCap),
                with: .linearGradient(
                    Gradient(colors: [.black.opacity(0.42), .clear]),
                    startPoint: CGPoint(x: bottomCap.midX, y: bottomCap.maxY),
                    endPoint: CGPoint(x: bottomCap.midX, y: bottomCap.minY)
                )
            )
        }
    }

    /// 全格子交点の球形ボールジョイントコネクタ群
    private static func paintBallJoints(
        _ gc: GraphicsContext,
        geo: ModularGeometry,
        finish: FrameFinish
    ) {
        let br = ModularGeometry.ballRadius
        let diameter = br * 2

        for row in 0...geo.rows {
            let cy = geo.nodeY(row: row)
            for col in 0...geo.cols {
                let cx = geo.nodeX(col: col)
                let sphereRect = CGRect(x: cx - br, y: cy - br, width: diameter, height: diameter)
                let spherePath = Path(ellipseIn: sphereRect)

                // 1. 球体の極小ドロップシャドウ(立体的な浮き出し)
                gc.fill(
                    Path(ellipseIn: sphereRect.offsetBy(dx: 0.6, dy: 1.0)),
                    with: .color(.black.opacity(0.24))
                )

                // 2. 接続チューブ方向のダークソケットリング(USM ボールコネクタの象徴的ディテール)
                paintBallSocketRings(
                    gc,
                    center: CGPoint(x: cx, y: cy),
                    radius: br,
                    hasLeft: col > 0,
                    hasRight: col < geo.cols,
                    hasTop: row > 0,
                    hasBottom: row < geo.rows || geo.footHeight > 0
                )

                // 3. 球体本体のオフセンター金属放射グラデーション
                let highlightCenter = CGPoint(x: cx - br * 0.30, y: cy - br * 0.32)
                gc.fill(
                    spherePath,
                    with: .radialGradient(
                        finish.ballGradient,
                        center: highlightCenter,
                        startRadius: 0,
                        endRadius: br * 1.48
                    )
                )

                // 4. 球面内の下部バウンス反射と極小ピンポイント・キャッチライト
                var ballClip = gc
                ballClip.clip(to: spherePath)

                let bounceRect = CGRect(
                    x: cx - br * 0.72,
                    y: cy + br * 0.24,
                    width: br * 1.44,
                    height: br * 0.72
                )
                ballClip.fill(
                    Path(ellipseIn: bounceRect),
                    with: .linearGradient(
                        Gradient(colors: [.clear, finish.lowerBounceColor, .clear]),
                        startPoint: CGPoint(x: bounceRect.midX, y: bounceRect.minY),
                        endPoint: CGPoint(x: bounceRect.midX, y: bounceRect.maxY)
                    )
                )

                let catchlightR = br * 0.28
                let catchlightRect = CGRect(
                    x: cx - br * 0.36 - catchlightR / 2,
                    y: cy - br * 0.38 - catchlightR / 2,
                    width: catchlightR * 1.2,
                    height: catchlightR * 0.9
                )
                ballClip.fill(
                    Path(ellipseIn: catchlightRect),
                    with: .color(.white.opacity(finish == .blackChrome ? 0.38 : 0.88))
                )

                // 5. シャープな金属リム輪郭
                gc.stroke(spherePath, with: .color(finish.ballRimColor), lineWidth: 0.65)
            }
        }
    }

    /// ボールジョイントのチューブ接続方向に入る微細なソケット溝リング
    private static func paintBallSocketRings(
        _ gc: GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        hasLeft: Bool,
        hasRight: Bool,
        hasTop: Bool,
        hasBottom: Bool
    ) {
        let grooveColor = Color.black.opacity(0.48)
        let grooveThickness: CGFloat = 1.1
        let pipeSpan = ModularGeometry.pipeDiameter * 0.86

        if hasLeft {
            gc.fill(
                Path(CGRect(
                    x: center.x - radius - 0.6,
                    y: center.y - pipeSpan / 2,
                    width: grooveThickness,
                    height: pipeSpan
                )),
                with: .color(grooveColor)
            )
        }
        if hasRight {
            gc.fill(
                Path(CGRect(
                    x: center.x + radius - 0.5,
                    y: center.y - pipeSpan / 2,
                    width: grooveThickness,
                    height: pipeSpan
                )),
                with: .color(grooveColor)
            )
        }
        if hasTop {
            gc.fill(
                Path(CGRect(
                    x: center.x - pipeSpan / 2,
                    y: center.y - radius - 0.6,
                    width: pipeSpan,
                    height: grooveThickness
                )),
                with: .color(grooveColor)
            )
        }
        if hasBottom {
            gc.fill(
                Path(CGRect(
                    x: center.x - pipeSpan / 2,
                    y: center.y + radius - 0.5,
                    width: pipeSpan,
                    height: grooveThickness
                )),
                with: .color(grooveColor)
            )
        }
    }

    /// 4頂点から台形パスを生成する
    private static func trapezoidPath(
        _ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint
    ) -> Path {
        var path = Path()
        path.move(to: p0)
        path.addLine(to: p1)
        path.addLine(to: p2)
        path.addLine(to: p3)
        path.closeSubpath()
        return path
    }

    // MARK: - パラメータ解決

    private func resolvedPanelColor(
        values: [String: PluginParameterValue]
    ) -> PanelColor {
        let raw = values[Param.panel]?.string ?? Self.defaultPanelColor.rawValue
        return PanelColor(rawValue: raw) ?? Self.defaultPanelColor
    }

    private func resolvedFrameFinish(
        values: [String: PluginParameterValue]
    ) -> FrameFinish {
        let raw = values[Param.frame]?.string ?? Self.defaultFrameFinish.rawValue
        return FrameFinish(rawValue: raw) ?? Self.defaultFrameFinish
    }

    private func resolvedDepth(
        values: [String: PluginParameterValue]
    ) -> Double {
        let raw = values[Param.depth]?.number ?? Self.defaultDepth
        return max(0, min(1, raw))
    }

    private func resolvedFeet(
        values: [String: PluginParameterValue]
    ) -> Double {
        let raw = values[Param.feet]?.number ?? Self.defaultFeet
        return max(0, min(1, raw))
    }

    // MARK: - 1回限りの適用ログ

    private static var didLogApplied = false
    private func logAppliedOnce(
        panelColor: PanelColor,
        frameFinish: FrameFinish,
        depth: Double,
        feet: Double,
        columns: Int,
        rows: Int
    ) {
        guard !Self.didLogApplied else { return }
        Self.didLogApplied = true
        let footH = ModularGeometry.footHeight(feet: feet)
        Self.logger.notice("modular-rack applied: panel=\(panelColor.rawValue, privacy: .public) frame=\(frameFinish.rawValue, privacy: .public) depth=\(depth, privacy: .public) feet=\(feet, privacy: .public)(h=\(footH, privacy: .public)) columns=\(columns, privacy: .public) rows=\(rows, privacy: .public)")
    }
}

// MARK: - Metal-Backed SwiftUI Views (Live & Snapshot Safe)

private struct ModularBackdropView: View {
    let context: ShelfStructureContext
    let panelColor: ModularRackPlugin.PanelColor
    let frameFinish: ModularRackPlugin.FrameFinish
    let depth: Double
    let feet: Double

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let canvasSize = ModularRackPlugin.ModularGeometry.canvasSize(context: context)
        let geo = ModularRackPlugin.ModularGeometry(
            context: context,
            canvasSize: canvasSize,
            depth: depth,
            feet: feet
        )
        let request = ModularRackMetalRenderer.BackdropRequest(
            canvasSize: canvasSize,
            displayScale: displayScale,
            nodeXs: geo.nodeXs,
            nodeYs: geo.nodeYs,
            pipeRadius: ModularRackPlugin.ModularGeometry.pipeRadius,
            ballRadius: ModularRackPlugin.ModularGeometry.ballRadius,
            cellSize: context.cellSize,
            depth: depth,
            panelBaseSRGB: panelColor.baseSRGBFloat3,
            isDarkPanel: panelColor.isDark,
            isGraphite: panelColor == .graphite,
            isOpenBack: panelColor == .open,
            occupiedRects: geo.occupiedVisualRects
        )

        if let rendered = ModularRackMetalRenderer.shared.renderBackdrop(request) {
            Image(decorative: rendered.image, scale: rendered.scale)
                .resizable()
        } else {
            Canvas { gc, size in
                ModularRackPlugin.paintFallbackBackdrop(
                    gc,
                    size: size,
                    context: context,
                    panelColor: panelColor,
                    frameFinish: frameFinish,
                    depth: depth,
                    feet: feet
                )
            }
        }
    }
}

private struct ModularHardwareOverlayView: View {
    let context: ShelfStructureContext
    let panelColor: ModularRackPlugin.PanelColor
    let frameFinish: ModularRackPlugin.FrameFinish
    let depth: Double
    let feet: Double

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let canvasSize = ModularRackPlugin.ModularGeometry.canvasSize(context: context)
        let geo = ModularRackPlugin.ModularGeometry(
            context: context,
            canvasSize: canvasSize,
            depth: depth,
            feet: feet
        )
        let request = ModularRackMetalRenderer.HardwareRequest(
            canvasSize: canvasSize,
            displayScale: displayScale,
            nodeXs: geo.nodeXs,
            nodeYs: geo.nodeYs,
            pipeRadius: ModularRackPlugin.ModularGeometry.pipeRadius,
            ballRadius: ModularRackPlugin.ModularGeometry.ballRadius,
            footHeight: geo.footHeight,
            finish: frameFinish.metalMode,
            isOpenBack: panelColor == .open
        )

        if let rendered = ModularRackMetalRenderer.shared.renderHardware(request) {
            Image(decorative: rendered.image, scale: rendered.scale)
                .resizable()
        } else {
            Canvas { gc, size in
                ModularRackPlugin.paintFallbackHardware(
                    gc,
                    size: size,
                    context: context,
                    panelColor: panelColor,
                    frameFinish: frameFinish,
                    depth: depth,
                    feet: feet
                )
            }
        }
    }
}
