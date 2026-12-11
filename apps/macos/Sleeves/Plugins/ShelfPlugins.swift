//
//  ShelfPlugins.swift
//  Sleeves
//
//  シェルフエフェクトプラグインの基盤。
//  永続化モデル(PluginState/PluginParameterSpec/PluginParameterValue)は
//  Shared/ShelfPluginModel.swift、設定UIはSettingsView.swiftの
//  ShelfEffectSettings、合成点はShelfView.swiftのAlbumSlotView。
//

import AppKit
import SwiftUI
import os

/// ジャケット描画まわりでプラグイン基盤とセルが共有する定数・形状
enum ShelfPluginLayout {
    /// ジャケットの角丸半径。実物のレコードジャケットは完全な直角では
    /// なく角ごとにわずかに丸いので、角ごとに1または2ptで丸める。
    /// 半径はセルindexだけから決まる決定論的疑似乱数(sinハッシュ、
    /// 摩耗プラグインと同じ方式)で選ぶため、同じセルは再描画・
    /// リロード・再起動を経ても同じ角丸になる
    static func jacketCornerRadii(cellIndex: Int) -> RectangleCornerRadii {
        RectangleCornerRadii(
            topLeading: cornerRadius(cellIndex: cellIndex, corner: 0),
            bottomLeading: cornerRadius(cellIndex: cellIndex, corner: 1),
            bottomTrailing: cornerRadius(cellIndex: cellIndex, corner: 2),
            topTrailing: cornerRadius(cellIndex: cellIndex, corner: 3)
        )
    }

    /// ジャケットの輪郭(角ごとの角丸入り)。AlbumSlotViewの
    /// clipShape/contentShapeとジャケットオーバーレイのクリップ、
    /// ドラッグゴーストのマスクで同じ形を使う
    static func jacketShape(cellIndex: Int) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            cornerRadii: jacketCornerRadii(cellIndex: cellIndex))
    }

    /// 角(0=左上,1=左下,2=右下,3=右上)の半径を1または2ptで返す
    private static func cornerRadius(cellIndex: Int, corner: Int) -> CGFloat {
        let seed = Double(cellIndex) * 127.1 + Double(corner) * 311.7 + 74.7
        let v = sin(seed) * 43758.5453123
        return (v - v.rounded(.down)) < 0.5 ? 1 : 2
    }
}

/// 窓コンテンツの透明切り欠き(プラグインフック(j)
/// shelfTransparentRegions用)。全域から宣言された矩形を減算した
/// 「残り領域」を複数矩形の和として構成する。
/// 抜けた領域はガラスも含めて描画されず、窓の向こう側
/// (デスクトップ)がそのまま透ける。
/// 使い方: `.clipShape(WindowNotchShape(regions: r))`。
/// 切り欠き内部はSwiftUIのヒット判定も無くなるので、
/// インタラクティブな要素が必要な領域は切り欠きに
/// 含めてはいけない。clipShapeはFillStyleを指定できないので
/// even-oddの穴抜きは使えず、減算した残りを矩形和で構成する。
/// regionsが空なら全域=クリップなしと同じ
struct WindowNotchShape: Shape {
    let regions: [CGRect]
    func path(in rect: CGRect) -> Path {
        // 残り矩形集合 = 全域から各切り欠きを順に減算
        var remaining = [rect]
        for notch in regions {
            remaining = remaining.flatMap {
                Self.subtracting(notch, from: $0)
            }
        }
        var path = Path()
        for r in remaining where r.width > 0 && r.height > 0 {
            path.addRect(r)
        }
        return path
    }

    /// rectからnotchの交差部を除いた残りを最大4矩形(上下左右)に
    /// 分割して返す(交差なし=そのまま)
    private static func subtracting(
        _ notch: CGRect, from rect: CGRect
    ) -> [CGRect] {
        let inter = rect.intersection(notch)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else {
            return [rect]
        }
        var out: [CGRect] = []
        if inter.minY > rect.minY {
            out.append(CGRect(
                x: rect.minX, y: rect.minY,
                width: rect.width, height: inter.minY - rect.minY))
        }
        if inter.maxY < rect.maxY {
            out.append(CGRect(
                x: rect.minX, y: inter.maxY,
                width: rect.width, height: rect.maxY - inter.maxY))
        }
        if inter.minX > rect.minX {
            out.append(CGRect(
                x: rect.minX, y: inter.minY,
                width: inter.minX - rect.minX, height: inter.height))
        }
        if inter.maxX < rect.maxX {
            out.append(CGRect(
                x: inter.maxX, y: inter.minY,
                width: rect.maxX - inter.maxX, height: inter.height))
        }
        return out
    }
}

/// プラグインが設定画面のどのセクションに属するか(表示上の分類)。
/// レジストリ順(=適用順)とは独立で、永続化スキーマにも影響しない。
/// プラグインファイルもおおむねこの分類ごとのサブディレクトリ
/// (Sleeves/Plugins/{Record,Shelf,Placement})に置く。
/// 壁だけは設定画面で独立したサイドメニュー項目にするため
/// .wallを分けてあるが、ファイルは棚構造の仲間なのでShelf/のまま
enum ShelfPluginCategory {
    /// レコード(ジャケット)の見た目。色調・摩耗など
    case record
    /// 壁(グリッド背面)。設定画面では独立ペイン
    case wall
    /// 棚(構造)。棚板・レッジなどの支え
    case shelf
    /// 照明。光の当たり方に関する効果(スリーブ光沢・暖色被せ・
    /// 周辺減光など)。設定画面ではplacementと一緒に「飾り方」
    /// ペインへ表示される
    case lighting
    /// レコードの置き方。傾きなど配置に関わる見た目。
    /// 設定画面ではlightingと一緒に「飾り方」ペインへ表示される
    case placement
}

/// プラグインのフックに渡される実行コンテキスト。
/// パラメータ値はspecのデフォルトで解決済み(キー欠損を気にしない)。
struct ShelfPluginContext {
    /// セル(ジャケット)1辺のポイント数。サイズ比例の効果に使う
    let cellSize: CGFloat
    /// グリッド内の行優先スロット位置(0始まり)。角ごとの角丸半径
    /// (ShelfPluginLayout.jacketCornerRadii)の種に使う
    let cellIndex: Int
    /// パラメータID→値(specのデフォルト値で解決済み)
    let values: [String: PluginParameterValue]
    /// このセル中心の、グリッド内での正規化座標(0〜1)。
    /// (0,0)=グリッド左上端、(1,1)=右下端。照明位置からの距離減衰など
    /// 棚全体にまたがる空間効果に使う。スロットindexと列数から
    /// (列+0.5)/columns, (行+0.5)/rows で計算した均一マッピング
    /// (セル間隔は含まない)
    let cellCenter: CGPoint
    /// グリッドの列数(1以上)。全セル中心の列挙に使う
    let gridColumns: Int
    /// グリッドの行数(1以上)。全セル中心の列挙に使う
    let gridRows: Int
    /// このセルに配置されているメディアエントリ(任意)。
    /// 作品ごとのメタデータやIDに依存する装飾に使う
    let entry: MediaEntry?
    /// 共有スナップショット(ShelfShareView / ImageRenderer)描画中か。
    /// true のときは連続アニメーション等を抑止して静的に描く
    let isSnapshot: Bool
    /// ロード済みジャケット画像(未ロード/プレースホルダ時はnil)。
    /// GPUメッシュ変形等でロード完了判定やテクスチャキャッシュ識別子に使う
    let artwork: NSImage?
    /// シェルフ全体の設定(任意)。他プラグイン有効状態からテクスチャキャッシュの
    /// フィンガープリントを算出する等、セル単位フックでの参照に使う
    let settings: ShelfSettings?

    init(
        cellSize: CGFloat,
        cellIndex: Int,
        values: [String: PluginParameterValue],
        cellCenter: CGPoint,
        gridColumns: Int,
        gridRows: Int,
        entry: MediaEntry? = nil,
        isSnapshot: Bool = false,
        artwork: NSImage? = nil,
        settings: ShelfSettings? = nil
    ) {
        self.cellSize = cellSize
        self.cellIndex = cellIndex
        self.values = values
        self.cellCenter = cellCenter
        self.gridColumns = gridColumns
        self.gridRows = gridRows
        self.entry = entry
        self.isSnapshot = isSnapshot
        self.artwork = artwork
        self.settings = settings
    }

    /// 数値パラメータ。未設定/型違いはfallback
    func number(_ id: String, default fallback: Double = 0) -> Double {
        values[id]?.number ?? fallback
    }
    /// Boolパラメータ(将来のトグル型spec用)
    func flag(_ id: String, default fallback: Bool = false) -> Bool {
        values[id]?.boolean ?? fallback
    }
    /// 文字列パラメータ(将来のenum選択型spec用)
    func text(_ id: String, default fallback: String = "") -> String {
        values[id]?.string ?? fallback
    }
}

/// 棚レベルフック(shelfBackdrop/shelfOverlay)に渡される実行コンテキスト。
/// グリッドの幾何定数(セルサイズ・行列数・間隔・余白)と解決済み
/// パラメータ値を持つ。座標はすべて「padding適用済みグリッドの
/// 左上原点」(=ShelfViewのgridフレーム)で解釈する。
/// 余白3辺はShelfPluginRegistry.effectivePaddingの実効値
/// (導出値+プラグインのshelfPaddingInset要求の合計)、
/// 間隔2辺はShelfPluginRegistry.effectiveSpacingの実効値
/// (設定値+プラグインのshelfSpacingInset要求の合計)が渡る前提で
/// 読むこと(生の設定/導出値だとプラグインの部材とレコード位置が
/// ずれる)
struct ShelfStructureContext {
    /// セル(ジャケット)1辺のポイント数
    let cellSize: CGFloat
    /// グリッドの列数(1以上)
    let gridColumns: Int
    /// グリッドの行数(1以上)
    let gridRows: Int
    /// セル間の水平間隔(effectiveSpacingの実効値=設定値+
    /// プラグインのshelfSpacingInset要求の合計)
    let columnSpacing: CGFloat
    /// セル間の垂直間隔(棚板が入る行間帯の高さ。
    /// 同じくeffectiveSpacingの実効値)
    let rowSpacing: CGFloat
    /// 左右の余白
    let edgePadding: CGFloat
    /// 上端の余白
    let topPadding: CGFloat
    /// 下端の余白
    let bottomPadding: CGFloat
    /// パラメータID→値(specのデフォルト値で解決済み)
    let values: [String: PluginParameterValue]
    /// 生のシェルフ設定。自分以外のプラグインの値(選択中の壁など)を
    /// 参照する必要があるプラグイン向け。解決済みの自分の値は
    /// values を使い、こちらは他プラグインの状態を読むためだけに使う
    /// (例: ambient-light が選択中の壁の AgingProfile を引く)
    let settings: ShelfSettings
    /// 表示スロットごとのメディアエントリ配列(行優先・空きスロットはnil)。
    /// 空きスロットと占有スロットで構造描画を変えたいプラグイン向け
    let slotEntries: [MediaEntry?]
    /// 共有スナップショット(ShelfShareView / ImageRenderer)描画中か。
    /// true のときは連続アニメーション等を抑止して静的に描く
    let isSnapshot: Bool

    init(
        cellSize: CGFloat,
        gridColumns: Int,
        gridRows: Int,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        edgePadding: CGFloat,
        topPadding: CGFloat,
        bottomPadding: CGFloat,
        values: [String: PluginParameterValue],
        settings: ShelfSettings,
        slotEntries: [MediaEntry?] = [],
        isSnapshot: Bool = false
    ) {
        self.cellSize = cellSize
        self.gridColumns = gridColumns
        self.gridRows = gridRows
        self.columnSpacing = columnSpacing
        self.rowSpacing = rowSpacing
        self.edgePadding = edgePadding
        self.topPadding = topPadding
        self.bottomPadding = bottomPadding
        self.values = values
        self.settings = settings
        self.slotEntries = slotEntries
        self.isSnapshot = isSnapshot
    }

    /// 指定スロットのメディアエントリを返す(範囲外・空きスロットはnil)
    func entry(at slot: Int) -> MediaEntry? {
        guard slot >= 0 && slot < slotEntries.count else { return nil }
        return slotEntries[slot]
    }

    /// 指定スロットにレコードが配置されているか
    func isSlotOccupied(_ slot: Int) -> Bool {
        entry(at: slot) != nil
    }

    /// 数値パラメータ。未設定/型違いはfallback
    func number(_ id: String, default fallback: Double = 0) -> Double {
        values[id]?.number ?? fallback
    }
    /// Boolパラメータ(将来のトグル型spec用)
    func flag(_ id: String, default fallback: Bool = false) -> Bool {
        values[id]?.boolean ?? fallback
    }
    /// 文字列パラメータ(将来のenum選択型spec用)
    func text(_ id: String, default fallback: String = "") -> String {
        values[id]?.string ?? fallback
    }
}

/// シェルフエフェクトプラグイン。
///
/// 実装は具象型を作って ShelfPluginRegistry.all に登録するだけで
/// 設定画面への列挙・永続化・セルへの合成まで全部通る。
/// フックは必要なものだけオーバーライドする(デフォルト=何もしない)。
///
/// 棚レベルの効果(壁・棚板・前柵等)は shelfBackdrop/shelfOverlay
/// フックで実装する。ShelfView側のグリッドを包む合成点
/// (.background/.overlay)はShelfGridに実装済み。
/// パラメータ型も PluginParameterSpec にcaseを足せばよい
/// (永続化のPluginParameterValueは number/bool/string を受理済み)。
protocol ShelfPlugin {
    /// 安定なID。settings.jsonの "plugins" 辞書キーになるので
    /// 一度決めたら変更しない(変えると保存済みの有効/値が別物扱いになる)
    var id: String { get }
    /// 設定画面のトグル行に出す表示名
    var displayName: String { get }
    /// 調整可能パラメータの定義(並び=設定画面の表示順)
    var parameterSpecs: [PluginParameterSpec] { get }
    /// settings.pluginsにこのプラグインのキーが無い(未保存)時の
    /// 有効状態。構造系など既定でONにしたいプラグインだけtrueにする
    /// (レジストリのresolve/resolveShelfと設定画面のトグル表示が
    ///  同じ規則で未保存時を解釈する)
    var defaultEnabled: Bool { get }

    /// ユーザーが設定画面のトグルで無効化できるか。
    /// false=常に有効。トグル行を出さず、resolve/resolveShelfでも
    /// settingsのenabledフラグを無視して常に解決する
    /// (壁のようにON/OFFをパラメータ選択肢(None等)側で制御するプラグイン向け。
    ///  過去にenabled=falseで保存された値も無効化しない)
    var canDisable: Bool { get }

    /// 設定画面での分類(ShelfPluginCategory)。設定画面はこの値で
    /// プラグインを「レコード」「壁」「棚」「照明」「レコードの
    /// 置き方」のセクションに振り分ける(placementとlightingは
    /// 「飾り方」ペインがまとめて表示する)。レジストリ順(適用順)とは独立
    var category: ShelfPluginCategory { get }

    /// このプラグインが担当するシェルフ構造スタイル。
    /// nil=スタイル非依存(壁・効果系など常に動くプラグイン)。
    /// 非nil=構造プラグイン(棚板・レッジ等の支え)で、
    /// settings.shelfStyleと一致するときだけresolveされる
    /// (選択されていない構造プラグインは有効フラグに関わらず
    ///  一切動かず、設定画面の一覧にも出さない)
    var shelfStyle: ShelfSettings.ShelfStyle? { get }

    /// (a) ジャケット画像本体への修飾(色調・フィルタ等)。
    /// 入力はクリップ済みジャケット。修飾を積んだビューを返す。
    /// レジストリ順に前のプラグインの出力が次の入力になる。
    /// ここでの修飾はジャケット画像にだけ掛かり、後段の
    /// jacketOverlay で重ねる描画には掛からない。
    /// ジャケット面全体の幾何変形(3D回転等)はここではなく
    /// transformJacketSurface に実装すること(ここに回転を積むと
    /// オーバーレイが面からずれて浮いて見える)
    func transformJacket(_ jacket: AnyView, context: ShelfPluginContext) -> AnyView

    /// (b) ジャケット面上へのオーバーレイ重畳。nil=オーバーレイ無し。
    /// transformJacket適用後のジャケットのレイアウト境界に重なり、
    /// 角丸(clipShape)で切られる。複数プラグインはレジストリ順に重なる。
    /// オーバーレイはジャケット面の一部として扱われ、後段の
    /// transformJacketSurface の変形(後傾の3D回転等)に
    /// ジャケットと一緒に追従する
    func jacketOverlay(context: ShelfPluginContext) -> AnyView?

    /// (c) ジャケット面そのものの変形(3D回転等)。
    /// (a)で修飾したジャケット画像+(b)の全オーバーレイを重ねた
    /// 合成物を1枚の面として受け取り、面全体に掛かる変形を積んで返す。
    /// transformJacket(ジャケット画像だけへの修飾)と違い、
    /// オーバーレイにも同じ変形が掛かる。
    /// ジャケット合成の最後の段として、レジストリ順に前の
    /// プラグインの出力が次の入力になる
    func transformJacketSurface(_ surface: AnyView, context: ShelfPluginContext) -> AnyView

    /// (d) セル単位の装飾(影・光等)。セル全体(ジャケット面+
    /// 既定の影+ホバー表示)を包む修飾を返す
    func transformCell(_ cell: AnyView, context: ShelfPluginContext) -> AnyView

    /// (e) グリッド背面への描画(壁など)。nil=描画なし。
    /// padding適用済みグリッドの .background にレジストリ順で重畳される
    /// (座標はグリッドのpadding込みフレームの左上原点)
    func shelfBackdrop(context: ShelfStructureContext) -> AnyView?

    /// (f) グリッド前面への描画(棚板・前柵など)。nil=描画なし。
    /// padding適用済みグリッドの .overlay にレジストリ順で重畳され、
    /// 合成側が .allowsHitTesting(false) を掛けるので、ここで返す
    /// ビューは再生タップ・D&D・右クリック・ドロップゾーンを潰さない
    func shelfOverlay(context: ShelfStructureContext) -> AnyView?

    /// (g) 外周余白への追加要求(inset)。構造プラグインが「この太さの
    /// 部材を、間隔から導出される余白とは別に、外周へ専有の帯と
    /// して確保したい」と宣言するフック(既定0=要求なし)。
    /// valuesはspecのデフォルト値で解決済み。
    /// この値は導出padding(edgePadding=columnSpacing、
    /// topPadding=max(4,rowSpacing)、bottomPadding=rowSpacing)へ
    /// **加算**される: レジストリは有効プラグインの要求を辺ごとの
    /// 最大値でresolvePaddingInsetに解決し、effectivePaddingが
    /// 各辺で 導出値+inset を返す。導出値は常に保持されるので、
    /// 導出値を配置領域として使う部材(開口の残り=leftover等)の
    /// 見え方はinsetの有無で変わらず、部材の太さと間隔系
    /// スライダーが独立する(レコードの位置とピッチは変わらない —
    /// ウィンドウがinset分だけ大きくなるだけ)
    func shelfPaddingInset(values: [String: PluginParameterValue]) -> CGFloat

    /// (g)の辺別版。全辺均一でよければshelfPaddingInsetだけ
    /// 実装すればよい(デフォルト実装がその値を全辺へ展開する)。
    /// 特定の辺にだけ追加したい構造プラグインがこちらを
    /// オーバーライドする(例: Record Rackの奥行きは天板の上に
    /// 見える上面の帯なのでtop辺へだけdepthを足す)。
    /// 戻り値の成分解釈はshelfPaddingInsetと同じ(各辺の導出値への加算)
    func shelfPaddingInsets(
        values: [String: PluginParameterValue]
    ) -> (edge: CGFloat, top: CGFloat, bottom: CGFloat)

    /// (h) レコード間隔への追加要求(spacing inset)。構造プラグインが
    /// 「内部部材(棚板・縦仕切り等)のために、間隔から導出される残り
    /// とは別に、レコードピッチへ専有の帯として追加の間隔を
    /// 確保したい」と宣言するフック(既定(column:0,row:0)=要求なし)。
    /// valuesはspecのデフォルト値で解決済み。
    /// 戻り値のcolumn/rowはcolumnSpacing/rowSpacing設定値へ
    /// **加算**される: レジストリは有効プラグインの要求を成分ごとに
    /// 最大値でresolveSpacingInsetに解決し、effectiveSpacingが
    /// (設定値+inset)を返す。間隔由来の残り(部材前面に対する
    /// recess)は設定値ぶんのまま保持されるので、内部部材の太さと
    /// Spacing系スライダーが独立する(ピッチはinset分だけ広がり
    /// ウィンドウもその分だけ大きくなるが、レコード同士の見た目の
    /// 隙間=残りは設定値のまま)
    func shelfSpacingInset(values: [String: PluginParameterValue]) -> (column: CGFloat, row: CGFloat)

    /// (i) スロットごとのコンテンツ(レコード)オフセット。
    /// 構造プラグインが「開口の中でレコードをどこへ置くか」を
    /// ピッチ位置(セルrect)からの平行移動量で宣言する
    /// (既定.zero=ピッチ位置そのまま=従来どおり)。
    /// ShelfView/ShelfShareViewは各スロットの描画・ヒット判定・
    /// ドロップ先ハイライト・ゴーストの着地位置にこのずれを
    /// 反映する(グリッドのピッチ・余白・ウィンドウサイズは
    /// 変わらない。動くのはレコードの見た目の位置だけ)
    func slotContentOffset(
        slot: Int, context: ShelfStructureContext
    ) -> CGSize

    /// (j) 窓コンテンツを「何も描かない=デスクトップまで透明」で
    /// 抜く矩形群。構造プラグインが「キャビネットのシルエットに
    /// 含めない領域」(例: Record Rackの後退した台座の両脇の空き)
    /// を宣言するフック(既定[]=抜きなし)。
    /// ShelfView/ShelfShareViewはグリッドとガラス背景へ
    /// WindowNotchShapeのclipShapeで抜く。切り欠き内部はSwiftUIの
    /// ヒット判定も無くなるので、操作に必要な領域は宣言しては
    /// いけない(座標はグリッドのpadding込み
    /// フレームの左上原点=ShelfStructureContextと同じ系)
    func shelfTransparentRegions(context: ShelfStructureContext) -> [CGRect]

    /// 壁バックドロップ(WallPlugin / AmbientLightPlugin)および
    /// ウィンドウのガラス背景(GlassBackgroundView)を抑止し、
    /// 背景をデスクトップ透過にするかどうかを宣言するフック(既定false)。
    /// WallPlugin の None 選択時や Pegboard スタイル時などに true を返すと、
    /// ShelfView / ShelfShareView が WallPlugin・AmbientLightPlugin・
    /// GlassBackgroundView をスキップする
    func suppressesWallBackdrop(context: ShelfStructureContext) -> Bool

    /// 共有スナップショット(ShelfShareView)の透かし文字色を暗背景向け(淡色)にするか(既定false)。
    /// suppressWallBackdrop が true のときは WallPlugin / AmbientLightPlugin の宣言を除外して評価する
    func prefersDarkWatermark(context: ShelfStructureContext) -> Bool

    /// 設定画面で指定パラメータの操作UIを有効にするか(既定true)。
    /// values はこのプラグインの spec 解決済み値マップ。
    /// プラグイン自体は有効でも他パラメータの選択状態により意味を持たない
    /// パラメータ(例: Wall=None 時の経年スライダー群)を無効化するために使う
    func isParameterEnabled(
        _ paramID: String,
        values: [String: PluginParameterValue]
    ) -> Bool
}

extension ShelfPlugin {
    var parameterSpecs: [PluginParameterSpec] { [] }
    var defaultEnabled: Bool { false }
    var canDisable: Bool { true }
    var shelfStyle: ShelfSettings.ShelfStyle? { nil }
    func transformJacket(_ jacket: AnyView, context: ShelfPluginContext) -> AnyView { jacket }
    func jacketOverlay(context: ShelfPluginContext) -> AnyView? { nil }
    func transformJacketSurface(_ surface: AnyView, context: ShelfPluginContext) -> AnyView { surface }
    func transformCell(_ cell: AnyView, context: ShelfPluginContext) -> AnyView { cell }
    func shelfBackdrop(context: ShelfStructureContext) -> AnyView? { nil }
    func shelfOverlay(context: ShelfStructureContext) -> AnyView? { nil }
    func shelfPaddingInset(values: [String: PluginParameterValue]) -> CGFloat { 0 }
    func shelfPaddingInsets(
        values: [String: PluginParameterValue]
    ) -> (edge: CGFloat, top: CGFloat, bottom: CGFloat) {
        // 既定は均一要求を全辺へ展開(辺別要求は必要なプラグインが
        // オーバーライドする)
        let uniform = shelfPaddingInset(values: values)
        return (edge: uniform, top: uniform, bottom: uniform)
    }
    func shelfSpacingInset(values: [String: PluginParameterValue]) -> (column: CGFloat, row: CGFloat) { (0, 0) }
    func slotContentOffset(
        slot: Int, context: ShelfStructureContext
    ) -> CGSize { .zero }
    func shelfTransparentRegions(context: ShelfStructureContext) -> [CGRect] { [] }
    func suppressesWallBackdrop(context: ShelfStructureContext) -> Bool { false }
    func prefersDarkWatermark(context: ShelfStructureContext) -> Bool { false }
    func isParameterEnabled(
        _ paramID: String,
        values: [String: PluginParameterValue]
    ) -> Bool { true }
}

/// 有効化済みプラグインと解決済みコンテキストのペア
struct ResolvedShelfPlugin {
    let plugin: any ShelfPlugin
    let context: ShelfPluginContext
}

/// 棚レベルフック((e)(f))用の、有効化済みプラグインと
/// 解決済みコンテキストのペア
struct ResolvedShelfStructure {
    let plugin: any ShelfPlugin
    let context: ShelfStructureContext
}

/// 利用可能なプラグインの登録簿。
/// all の並び = 適用順(決定論的)。設定画面では category ごとの
/// セクションに分かれ、セクション内の表示順はこの並びを保つ。
/// プラグイン追加はここに具象型を登録するだけで
/// 設定画面・永続化・合成まで通る。
enum ShelfPluginRegistry {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "Plugins")

    /// 登録済みプラグイン一覧。ここに足すだけで設定画面・永続化・
    /// セル合成まで全部通る
    static let all: [any ShelfPlugin] = [
        // 構造系(壁・棚板・レッジ・ラック・ペグボード・物干しロープ・
        // モジュラーラック・スラットウォール)は効果系より上に表示するため先頭に置く。
        // 壁はスタイル非依存、各構造プラグインはshelfStyleで排他
        WallPlugin(),
        // 照明レイヤー(暖色被せ・周辺減光)は壁backdropの直上に重ねる
        // ためWallPluginの直後に置く
        AmbientLightPlugin(),
        StoreShelfPlugin(),
        LedgeShelfPlugin(),
        RackShelfPlugin(),
        PegboardShelfPlugin(),
        ClotheslineShelfPlugin(),
        ModularRackPlugin(),
        SlatWallPlugin(),
        LeanDepthPlugin(),
        SleeveGlossPlugin(),
        SunFadePlugin(),
        EdgeWearPlugin(),
        YellowingPlugin(),
        RingWearPlugin(),
        ScuffsPlugin(),
    ]

    static func plugin(id: String) -> (any ShelfPlugin)? {
        all.first { $0.id == id }
    }

    /// settingsで有効なプラグインをレジストリ順に、解決済み
    /// コンテキストつきで返す。未登録/無効は含まない。
    /// cellIndexはグリッド内の行優先スロット位置(0始まり)で、
    /// セル中心の正規化座標はここで1回だけ計算する
    /// セル描画のたびに呼ばれる軽量な変換(辞書参照+マージ+数式数個)
    static func resolve(
        settings: ShelfSettings,
        cellSize: CGFloat,
        cellIndex: Int,
        entry: MediaEntry? = nil,
        isSnapshot: Bool = false,
        artwork: NSImage? = nil
    ) -> [ResolvedShelfPlugin] {
        checkDuplicateIDs()
        // グリッド次元はsettingsから1以上に正規化
        // (設定UIが1以上に制約しているが、手編集値もここで保護する)
        let columns = max(1, settings.columns)
        let rows = max(1, settings.rows)
        // 行優先index→(列,行)→セル中心の正規化座標(0〜1)
        let col = cellIndex % columns
        let row = cellIndex / columns
        let cellCenter = CGPoint(
            x: (Double(col) + 0.5) / Double(columns),
            y: (Double(row) + 0.5) / Double(rows)
        )
        return all.compactMap { plugin in
            guard let values = resolvedValuesIfActive(
                for: plugin, settings: settings) else { return nil }
            return ResolvedShelfPlugin(
                plugin: plugin,
                context: ShelfPluginContext(
                    cellSize: cellSize,
                    cellIndex: cellIndex,
                    values: values,
                    cellCenter: cellCenter,
                    gridColumns: columns,
                    gridRows: rows,
                    entry: entry,
                    isSnapshot: isSnapshot,
                    artwork: artwork,
                    settings: settings
                )
            )
        }
    }

    /// settingsで有効なプラグインをレジストリ順に、棚レベルフック用の
    /// 解決済みコンテキストつきで返す。未登録/無効は含まない。
    /// グリッド次元はsettingsから1以上に正規化し、間隔・余白は
    /// 呼び出し側(ShelfViewのグリッド定数)からそのまま渡す。
    /// 間隔2辺にはeffectiveSpacingの実効値、余白3辺には
    /// effectivePaddingの実効値を渡すこと(生の設定/導出値だと
    /// プラグインの部材とレコード位置がずれる)。
    /// フックがnilを返すプラグインもここでは除外しない
    /// (合成側がcompactMapでnilを落とす)
    static func resolveShelf(
        settings: ShelfSettings,
        cellSize: CGFloat,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        edgePadding: CGFloat,
        topPadding: CGFloat,
        bottomPadding: CGFloat,
        slotEntries: [MediaEntry?] = [],
        isSnapshot: Bool = false
    ) -> [ResolvedShelfStructure] {
        checkDuplicateIDs()
        return all.compactMap { plugin in
            guard let values = resolvedValuesIfActive(
                for: plugin, settings: settings) else { return nil }
            return ResolvedShelfStructure(
                plugin: plugin,
                context: ShelfStructureContext(
                    cellSize: cellSize,
                    gridColumns: max(1, settings.columns),
                    gridRows: max(1, settings.rows),
                    columnSpacing: columnSpacing,
                    rowSpacing: rowSpacing,
                    edgePadding: edgePadding,
                    topPadding: topPadding,
                    bottomPadding: bottomPadding,
                    values: values,
                    settings: settings,
                    slotEntries: slotEntries,
                    isSnapshot: isSnapshot
                )
            )
        }
    }

    /// (i) スロットごとのコンテンツオフセットの解決。
    /// 有効プラグイン全てのslotContentOffsetを**合算**して返す。
    /// フックは全プラグインへ呼ぶが、実装していないプラグインは
    /// 既定の.zeroを返すだけなので実質構造プラグインの値
    /// (構造プラグインはshelfStyleごとに高々1つ有効)。
    /// レコードの描画位置・ヒット判定・
    ///  ドロップゾーン・ゴースト着地など「見た目の位置」を読む側は
    ///  すべてこの値を反映すること
    static func slotContentOffset(
        slot: Int, resolved: [ResolvedShelfStructure]
    ) -> CGSize {
        resolved.reduce(CGSize.zero) { acc, r in
            let d = r.plugin.slotContentOffset(
                slot: slot, context: r.context)
            return CGSize(
                width: acc.width + d.width,
                height: acc.height + d.height)
        }
    }

    /// settingsだけから解決する版(グリッド描画外のヒット判定・
    /// 座標変換など、resolvedShelfを持たない経路用)。
    /// 間隔・余白はeffective値、セルは設定値から導く
    static func slotContentOffset(
        slot: Int, settings: ShelfSettings
    ) -> CGSize {
        let spacing = effectiveSpacing(settings: settings)
        let padding = effectivePadding(settings: settings)
        return slotContentOffset(
            slot: slot,
            resolved: resolveShelf(
                settings: settings,
                cellSize: settings.artworkSize.points,
                columnSpacing: spacing.column,
                rowSpacing: spacing.row,
                edgePadding: padding.edge,
                topPadding: padding.top,
                bottomPadding: padding.bottom))
    }

    /// (j) 有効プラグインが宣言する窓の透明領域の合成
    /// (全プラグインの矩形を結合して返す)。
    /// ShelfView/ShelfShareViewの窓クリップ用
    static func transparentRegions(
        resolved: [ResolvedShelfStructure]
    ) -> [CGRect] {
        resolved.flatMap {
            $0.plugin.shelfTransparentRegions(context: $0.context)
        }
    }

    /// いずれかの有効プラグインが壁バックドロップ(WallPlugin /
    /// AmbientLightPlugin / GlassBackgroundView)の抑止を要求しているか
    static func suppressesWallBackdrop(
        resolved: [ResolvedShelfStructure]
    ) -> Bool {
        resolved.contains {
            $0.plugin.suppressesWallBackdrop(context: $0.context)
        }
    }

    /// 共有スナップショット(ShelfShareView)の透かし文字色を暗背景向け(淡色)にするか。
    /// suppressWallBackdrop が true のときは、描画が抑止される
    /// WallPlugin / AmbientLightPlugin の宣言を除外して評価する
    static func prefersDarkWatermark(
        resolved: [ResolvedShelfStructure]
    ) -> Bool {
        let suppressWall = suppressesWallBackdrop(resolved: resolved)
        return resolved.contains { entry in
            if suppressWall && (entry.plugin is WallPlugin || entry.plugin is AmbientLightPlugin) {
                return false
            }
            return entry.plugin.prefersDarkWatermark(context: entry.context)
        }
    }

    /// 有効プラグインが要求する外周余白への追加分(成分ごとの
    /// 最大値)。shelfPaddingInsetsフックをアクティブなプラグインへ
    /// 呼び、edge/top/bottomそれぞれの最大値を返す。
    /// 値が変わったときだけnoticeログを出す
    /// (グリッド計算のたびに呼ばれるので毎回は出さない)
    static func resolvePaddingInset(
        settings: ShelfSettings
    ) -> (edge: CGFloat, top: CGFloat, bottom: CGFloat) {
        checkDuplicateIDs()
        var inset = (edge: CGFloat(0), top: CGFloat(0), bottom: CGFloat(0))
        for plugin in all {
            guard let values = resolvedValuesIfActive(
                for: plugin, settings: settings) else { continue }
            let requested = plugin.shelfPaddingInsets(values: values)
            inset.edge = max(inset.edge, requested.edge)
            inset.top = max(inset.top, requested.top)
            inset.bottom = max(inset.bottom, requested.bottom)
        }
        if inset.edge != lastPaddingInset.edge
            || inset.top != lastPaddingInset.top
            || inset.bottom != lastPaddingInset.bottom {
            logger.notice("shelf padding inset changed: edge \(lastPaddingInset.edge, privacy: .public)->\(inset.edge, privacy: .public) top \(lastPaddingInset.top, privacy: .public)->\(inset.top, privacy: .public) bottom \(lastPaddingInset.bottom, privacy: .public)->\(inset.bottom, privacy: .public)")
            lastPaddingInset = inset
        }
        return inset
    }

    /// 外周余白の実効値 = 辺ごとに 導出padding + プラグインの
    /// 余白inset(加算。導出値は常に保持される)。グリッドレイアウト・
    /// resolveShelfのコンテキスト・画面座標変換はすべてこの値を
    /// 使うこと。導出値をそのまま使うとプラグインが描く部材と
    /// レコード位置がずれる
    static func effectivePadding(
        settings: ShelfSettings
    ) -> (edge: CGFloat, top: CGFloat, bottom: CGFloat) {
        let inset = resolvePaddingInset(settings: settings)
        return (
            edge: CGFloat(settings.edgePadding) + inset.edge,
            top: CGFloat(settings.topPadding) + inset.top,
            bottom: CGFloat(settings.bottomPadding) + inset.bottom
        )
    }

    /// 有効プラグインが要求するレコード間隔への追加分(成分ごとの
    /// 最大値)。shelfSpacingInsetフックをアクティブなプラグインへ
    /// 呼び、column/rowそれぞれの最大値を返す。値が変わったときだけ
    /// noticeログを出す(グリッド計算のたびに呼ばれるので毎回は出さない)
    static func resolveSpacingInset(
        settings: ShelfSettings
    ) -> (column: CGFloat, row: CGFloat) {
        checkDuplicateIDs()
        var inset = (column: CGFloat(0), row: CGFloat(0))
        for plugin in all {
            guard let values = resolvedValuesIfActive(
                for: plugin, settings: settings) else { continue }
            let requested = plugin.shelfSpacingInset(values: values)
            inset.column = max(inset.column, requested.column)
            inset.row = max(inset.row, requested.row)
        }
        if inset.column != lastSpacingInset.column
            || inset.row != lastSpacingInset.row {
            logger.notice("shelf spacing inset changed: col \(lastSpacingInset.column, privacy: .public)->\(inset.column, privacy: .public) row \(lastSpacingInset.row, privacy: .public)->\(inset.row, privacy: .public)")
            lastSpacingInset = inset
        }
        return inset
    }

    /// レコード間隔の実効値 = 設定値(columnSpacing/rowSpacing) +
    /// プラグインの間隔inset(成分ごとの加算)。レコードピッチを
    /// 読む側(グリッド計算・resolveShelfのコンテキスト・
    /// スロット矩形・最近傍空きスロット等)はすべてこの値を
    /// 使うこと。生の設定値を使うとプラグインが描く内部部材
    /// (棚板・縦仕切り)とレコード位置がずれる
    static func effectiveSpacing(
        settings: ShelfSettings
    ) -> (column: CGFloat, row: CGFloat) {
        let inset = resolveSpacingInset(settings: settings)
        return (
            column: CGFloat(settings.columnSpacing) + inset.column,
            row: CGFloat(settings.rowSpacing) + inset.row
        )
    }

    /// プラグインのアクティベーション判定とspec解決済み値の
    /// 共通部品。resolve/resolveShelf/resolvePaddingInset/
    /// resolveSpacingInsetの系統で同じ規則を使うためここへ集約する:
    ///  - 構造プラグインは選択中のshelfStyleのものだけ動かす
    ///    (非選択側は有効フラグに関わらず除外)
    ///  - 未保存のプラグインはdefaultEnabledで有効状態を決める
    ///    (構造系は既定ON、効果系は既定OFF)
    ///  - canDisable=falseのプラグインはenabledフラグを見ず常に有効
    /// 無効/非選択スタイルならnil
    private static func resolvedValuesIfActive(
        for plugin: any ShelfPlugin,
        settings: ShelfSettings
    ) -> [String: PluginParameterValue]? {
        if let style = plugin.shelfStyle, style != settings.shelfStyle {
            return nil
        }
        let state = settings.plugins[plugin.id]
            ?? PluginState(enabled: plugin.defaultEnabled)
        guard !plugin.canDisable || state.enabled else { return nil }
        return state.resolvedValues(specs: plugin.parameterSpecs)
    }

    /// resolvePaddingInsetの前回値(変化検出ログ用)
    private static var lastPaddingInset:
        (edge: CGFloat, top: CGFloat, bottom: CGFloat) = (0, 0, 0)

    /// resolveSpacingInsetの前回値(変化検出ログ用)
    private static var lastSpacingInset: (column: CGFloat, row: CGFloat) = (column: 0, row: 0)

    /// id衝突の検出(resolveの初回呼び出し時に1回だけ走る)。
    /// 衝突は先勝ちで動作自体はするが意図しないのでerrorを出す
    private static var didCheckDuplicateIDs = false
    private static func checkDuplicateIDs() {
        guard !didCheckDuplicateIDs else { return }
        didCheckDuplicateIDs = true
        let counts = Dictionary(grouping: all, by: { $0.id })
        let dupes = counts.filter { $0.value.count > 1 }.keys.sorted()
        if !dupes.isEmpty {
            logger.error("duplicate plugin ids registered: \(dupes.joined(separator: ","), privacy: .public) — first registration wins")
        }
    }
}

extension View {
    /// フック(a)〜(c)の合成: (a)ジャケット画像本体の修飾をレジストリ順に
    /// 積み、(b)その上に各プラグインのオーバーレイを角丸クリップ付きで
    /// 重ね、(c)最後に面全体の変形(3D回転等)をレジストリ順に掛ける。
    /// オーバーレイは(c)の内側で重なっているため、面の変形に
    /// ジャケットと一緒に追従する。
    /// cellIndexはオーバーレイのクリップをジャケットと同じ角丸にする
    /// ために使う(ジャケット側のclipShapeは呼び出し側が適用済み)
    /// プラグインが無ければ入力のまま(構造も変えない)
    func applyingJacketPlugins(_ resolved: [ResolvedShelfPlugin], cellIndex: Int) -> AnyView {
        guard !resolved.isEmpty else { return AnyView(self) }
        // (a) ジャケット画像本体の修飾: 前のプラグインの出力が次の入力
        var surface = resolved.reduce(AnyView(self)) { view, r in
            r.plugin.transformJacket(view, context: r.context)
        }
        // (b) オーバーレイ: nilでないものだけレジストリ順に重畳。
        // クリップは(c)の面変形より前の平面の状態で掛ける
        let overlays = resolved.compactMap {
            $0.plugin.jacketOverlay(context: $0.context)
        }
        if !overlays.isEmpty {
            surface = AnyView(surface.overlay {
                ZStack {
                    ForEach(overlays.indices, id: \.self) { overlays[$0] }
                }
                // ジャケットのclipShapeは(a)の前に積まれているため、
                // ここで改めて角丸クリップしないと、セル端まで描く
                // オーバーレイ(斜め帯等)が角丸の外にはみ出す
                .clipShape(ShelfPluginLayout.jacketShape(cellIndex: cellIndex))
            })
        }
        // (c) 面全体の変形: ジャケット+全オーバーレイの合成物を
        // 1枚の面として、前のプラグインの出力が次の入力になる
        return resolved.reduce(surface) { view, r in
            r.plugin.transformJacketSurface(view, context: r.context)
        }
    }

    /// フック(d)の合成: セル全体を包む装飾をレジストリ順に積む
    func applyingCellPlugins(_ resolved: [ResolvedShelfPlugin]) -> AnyView {
        guard !resolved.isEmpty else { return AnyView(self) }
        return resolved.reduce(AnyView(self)) { view, r in
            r.plugin.transformCell(view, context: r.context)
        }
    }
}
