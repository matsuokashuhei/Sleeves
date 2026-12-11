//
//  WindowGlass.swift
//  Sleeves
//
//  Created by Shuhei Matsuoka on 2026/10/18.
//

import AppKit
import QuartzCore
import SwiftUI
import os

/// 上部コントロール（信号ボタン背面・右上ツールバー）・下部 Now Playing ピル・
/// アルバムホバーの再生/停止サークルボタンおよび透明背景アクティブ時の背面ガラスで
/// 共有する Liquid Glass スタイル定数。
enum ChromeGlassStyle {
    static let tintOpacity: Double = 0.45
    /// 透明背景（`suppressWall == true`）かつクローム表示中に背面へ敷く薄い Liquid Glass の不透明度
    static let activeBackdropOpacity: CGFloat = 0.65
    /// クローム（ツールバー / Now Playing ピル / 背面ガラス）のフェード時間
    static let fadeDuration: TimeInterval = 0.15
}

/// ウィンドウ全面に敷くリキッドグラス背景。
/// macOS 26のNSGlassEffectViewを使い、背面(デスクトップ)を透過して見せる。
/// `isVisible` の変化時は `ChromeGlassStyle.fadeDuration` でフェードし、
/// 非表示完了後に `isHidden = true` にして完全透明化する。
struct GlassBackgroundView: NSViewRepresentable {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "UI")

    var style: NSGlassEffectView.Style = .regular
    var activeAlpha: CGFloat = 1.0
    var isVisible: Bool = true
    var ignoresHitTesting: Bool = false

    final class BackingView: NSGlassEffectView {
        var ignoresHitTesting: Bool = false
        var targetVisible: Bool = true
        var targetAlpha: CGFloat = 1.0
        var animationGeneration: Int = 0

        override func hitTest(_ point: NSPoint) -> NSView? {
            ignoresHitTesting ? nil : super.hitTest(point)
        }
    }

    func makeNSView(context: Context) -> BackingView {
        let view = BackingView()
        view.wantsLayer = true
        view.style = style
        // ウィンドウ全幅に敷くので角丸は0(ウィンドウ側の角丸でクリップされる)
        view.cornerRadius = 0
        view.ignoresHitTesting = ignoresHitTesting
        view.targetVisible = isVisible
        view.targetAlpha = activeAlpha
        view.alphaValue = isVisible ? activeAlpha : 0
        view.isHidden = !isVisible
        return view
    }

    func updateNSView(_ nsView: BackingView, context: Context) {
        if nsView.style != style {
            nsView.style = style
        }
        if nsView.ignoresHitTesting != ignoresHitTesting {
            nsView.ignoresHitTesting = ignoresHitTesting
        }
        guard nsView.targetVisible != isVisible else {
            if nsView.targetAlpha != activeAlpha {
                nsView.targetAlpha = activeAlpha
                if isVisible {
                    nsView.alphaValue = activeAlpha
                }
            }
            return
        }

        nsView.targetVisible = isVisible
        nsView.targetAlpha = activeAlpha
        nsView.animationGeneration &+= 1
        let gen = nsView.animationGeneration
        let destinationAlpha: CGFloat = isVisible ? activeAlpha : 0

        if isVisible {
            nsView.isHidden = false
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = ChromeGlassStyle.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true
            nsView.animator().alphaValue = destinationAlpha
        }, completionHandler: { [weak nsView] in
            guard let nsView,
                  gen == nsView.animationGeneration,
                  !nsView.targetVisible else { return }
            nsView.isHidden = true
        })

        let styleName: String
        switch style {
        case .clear: styleName = "clear"
        case .regular: styleName = "regular"
        @unknown default: styleName = "unknown(\(style.rawValue))"
        }
        Self.logger.notice("active backdrop glass visibility changed: \(isVisible, privacy: .public) (style=\(styleName, privacy: .public) alpha=\(activeAlpha, privacy: .public) windowNumber=\(nsView.window?.windowNumber ?? 0, privacy: .public))")
    }
}

/// `suppressWall == true`（Wall の None 選択時や Pegboard スタイル時）に
/// `GlassBackgroundView` の代わりとして敷く透明なヒットテスト面。
/// 見た目は完全透明のまま、空きスロットや余白のクリック・ホバーを受け止める。
struct TransparentHitBackgroundView: NSViewRepresentable {

    final class HitView: NSView {
        override var wantsUpdateLayer: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func updateLayer() {
            layer?.backgroundColor = NSColor.clear.cgColor
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            bounds.contains(convert(point, from: superview)) ? self : nil
        }
    }

    func makeNSView(context: Context) -> HitView {
        let view = HitView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        return view
    }

    func updateNSView(_ nsView: HitView, context: Context) {}
}

/// NSGlassEffectViewがデスクトップ側を透過するにはウィンドウ自体を
/// 透明にする必要があるため、NSWindowの設定を行うだけのビュー。
/// 複数ウィンドウ対応として、ウィンドウ確定(onWindowReady)と
/// キー化(onBecameKey)を呼び出し側へ通知できる。
struct WindowConfigurator: NSViewRepresentable {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "UI")

    /// ビューがウィンドウにアタッチ/デタッチされたとき呼ぶ
    var onWindowReady: ((NSWindow?) -> Void)?
    /// このビューのウィンドウがキーになったとき呼ぶ(フォーカス中の
    /// シェルフを追跡するため)
    var onBecameKey: (() -> Void)?
    /// このビューのウィンドウがキーになった/外れたとき呼ぶ(右上の
    /// ツールバーを信号ボタンと同じように出し入れするため)
    var onActiveChanged: ((Bool) -> Void)?
    /// 信号ボタン(タイトルバー)を表示するか。呼び出し側が
    /// 「アクティブ かつ 直近にマウスが動いた」を計算して渡す
    var showTrafficLights: Bool = true
    /// `suppressWall == true` 時にウィンドウ背景の極薄アルファで
    /// 透明領域（余白・タイトルバー帯）のクリックと mouseMoved を拾うか。
    /// false の場合は `.clear` のままにして RackShelfPlugin の切り欠き透過を保つ
    var captureTransparentHits: Bool = false

    /// makeNSView時点ではview.windowがnilのことがあるため、
    /// viewDidMoveToWindowでwindow確定後にconfigureする。
    final class View: NSView {
        private var observers: [NSObjectProtocol] = []
        var onWindowReady: ((NSWindow?) -> Void)?
        var onBecameKey: (() -> Void)?
        var onActiveChanged: ((Bool) -> Void)?
        var showTrafficLights = true
        var captureTransparentHits = false
        /// ウィンドウがクローズ処理に入った/閉じたか。
        /// 閉じた後にSwiftUIのupdateNSViewが走っても、refreshChromeや
        /// onWindowReady経由でイベントモニタが再登録されてリークしないよう遮断する
        private(set) var isClosing = false
        /// 信号ボタンの背面に敷くLiquid Glassのカプセル(ウィンドウごと)
        private var trafficLightGlass: NSGlassEffectView?
        /// 信号ボタンの位置を書き換えた回数(再適用が収束しているかの確認用)
        private var repositionCount = 0

        /// 信号ボタンの位置をMusicアプリのミニプレーヤーに合わせ直し、
        /// 表示を「キー状態 && 呼び出し側の表示フラグ」で決める。
        /// 位置はAppKitがタイトルバーをレイアウトし直すと標準に戻るため、
        /// ウィンドウ更新のたびに冪等に再適用する
        func refreshChrome() {
            guard !isClosing else { return }
            let visible = showTrafficLights && (window?.isKeyWindow ?? false)
            // AppKitがタイトルバーをレイアウトし直すと標準位置へ戻るので毎回適用する。
            // 収束したか(毎回リセットされていないか)をログで追えるよう、
            // 実際に書き換えたときだけ回数付きで出す
            if WindowConfigurator.applyTrafficLightInset(window) > 0 {
                repositionCount += 1
                WindowConfigurator.logger.notice("traffic light repositioned: count=\(self.repositionCount, privacy: .public) windowNumber=\(self.window?.windowNumber ?? 0, privacy: .public)")
            }
            WindowConfigurator.updateTrafficLightVisibility(window, visible: visible)
            updateTrafficLightGlass(visible: visible)
        }

        /// 信号ボタンの背面にLiquid Glassのカプセルを敷く。
        /// 閉じる/最小化の外接矩形+5ptの余白で、角丸は高さの半分(カプセル)。
        /// ボタンはタイトルバー側(コンテンツビューの上)にあるので、
        /// ガラスはコンテンツビューへ追加すればちょうど背面になる
        private func updateTrafficLightGlass(visible: Bool) {
            guard let window, let contentView = window.contentView else { return }
            if trafficLightGlass == nil {
                let glass = HitTestlessGlassEffectView()
                glass.style = .regular
                // 右上ツールバー・Now Playing ピル(SwiftUI)と同じ共有定数で染め、
                // 3つのガラスの見た目を揃える
                glass.tintColor = NSColor.black.withAlphaComponent(ChromeGlassStyle.tintOpacity)
                contentView.addSubview(glass)
                trafficLightGlass = glass
                WindowConfigurator.logger.notice("traffic light glass created (windowNumber=\(window.windowNumber, privacy: .public))")
            }
            guard let glass = trafficLightGlass else { return }
            var union: CGRect?
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton] {
                guard let button = window.standardWindowButton(kind), !button.isHidden else { continue }
                let rect = button.convert(button.bounds, to: nil)
                union = union.map { $0.union(rect) } ?? rect
            }
            guard let buttons = union else {
                if !glass.isHidden { glass.isHidden = true }
                return
            }
            let windowRect = buttons.insetBy(dx: -5, dy: -5)
            let frame = contentView.convert(windowRect, from: nil)
            // didUpdateのたびに呼ばれるので、変化が無いときは触らない。
            // 毎回frameを代入するとレイアウトが再走し、タイトルバーの
            // レイアウト(信号ボタンが標準位置へ戻る)→再適用のループになる
            if glass.frame != frame {
                glass.frame = frame
            }
            let cornerRadius = windowRect.height / 2
            if abs(glass.cornerRadius - cornerRadius) > 0.5 {
                glass.cornerRadius = cornerRadius
            }
            if glass.isHidden != !visible {
                glass.isHidden = !visible
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                trafficLightGlass?.removeFromSuperview()
                trafficLightGlass = nil
            } else {
                isClosing = false
            }
            WindowConfigurator.configure(window, captureTransparentHits: captureTransparentHits)
            refreshChrome()
            WindowConfigurator.logMetrics(window)
            onWindowReady?(window)
            // Musicのミニプレーヤー同様、ウィンドウが非アクティブなら
            // 信号ボタンを隠す。key状態の変化を監視して切り替える。
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers = []
            // デタッチ時(window=nil)にobject=nilで登録すると全ウィンドウ
            // (設定画面など)のkey通知を拾って他窓の信号ボタンまで切り替えてしまう
            guard let window else { return }
            let keyNames = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification]
            observers = keyNames.map { name in
                NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] notification in
                    let window = notification.object as? NSWindow
                    self?.refreshChrome()
                    self?.onActiveChanged?(window?.isKeyWindow ?? false)
                }
            }
            // クローズ検知: 閉じたウィンドウへのupdateNSViewでonWindowReady→
            // イベントモニタ再登録が起きてリークするのを防ぐ
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification, object: window, queue: .main
                ) { [weak self] notification in
                    let closingWindow = notification.object as? NSWindow
                    self?.isClosing = true
                    WindowConfigurator.logger.notice("window will close: windowNumber=\(closingWindow?.windowNumber ?? 0, privacy: .public)")
                }
            )
            // タイトルバーのレイアウトで信号ボタンが標準位置へ戻される
            // ことがあるため、ウィンドウ更新のたびに位置を適用し直す
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didUpdateNotification, object: window, queue: .main
                ) { [weak self] _ in
                    self?.refreshChrome()
                }
            )
            // 「フォーカス中のシェルフ」の追跡。アタッチ時にすでに
            // keyなら即通知する(ウィンドウは通常keyになってから
            // コンテンツが載る順だが、順序に依存しないため)
            if window.isKeyWindow {
                onBecameKey?()
                // キー状態の変化が来ないままアタッチされることがあるので、
                // 初期値をここでも渡す(chromeの表示条件に使っている)
                onActiveChanged?(true)
            }
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
                ) { [weak self] _ in
                    self?.onBecameKey?()
                }
            )
        }

        deinit {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }
    }

    func makeNSView(context: Context) -> NSView {
        let view = View()
        view.onWindowReady = onWindowReady
        view.onBecameKey = onBecameKey
        view.onActiveChanged = onActiveChanged
        view.showTrafficLights = showTrafficLights
        view.captureTransparentHits = captureTransparentHits
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let view = nsView as? View {
            guard !view.isClosing else {
                Self.logger.debug("updateNSView skipped: window is closing (windowNumber=\(view.window?.windowNumber ?? 0, privacy: .public))")
                return
            }
            view.onWindowReady = onWindowReady
            view.onBecameKey = onBecameKey
            view.onActiveChanged = onActiveChanged
            view.showTrafficLights = showTrafficLights
            view.captureTransparentHits = captureTransparentHits
            // フルスクリーン出入り等でAppKitがタイトルバークロームを再構築すると
            // isHiddenが巻き戻ることがあるため、更新のたびに冪等に再適用する
            view.refreshChrome()
            // SwiftUI側の状態(@StateObject等)が再構築されてもNSViewが
            // 再利用されるとviewDidMoveToWindowは再発火しないため、
            // ここでもonWindowReadyを呼んで呼び出し側のwindow参照・
            // イベントモニタを最新状態に再同期させる
            view.onWindowReady?(view.window)
        }
        Self.configure(nsView.window, captureTransparentHits: captureTransparentHits)
    }

    private static let transparentHitBackgroundColor = NSColor(white: 0.0, alpha: 0.001)

    private static func configure(_ window: NSWindow?, captureTransparentHits: Bool) {
        guard let window else { return }
        // マウス移動(mouseMoved)をウィンドウに配信させる。
        // ShelfViewがこのイベントでツールバー/信号ボタンの自動表示を駆動する
        if !window.acceptsMouseMovedEvents {
            window.acceptsMouseMovedEvents = true
        }
        if window.ignoresMouseEvents {
            window.ignoresMouseEvents = false
        }
        let flagsConfigured = window.styleMask.contains(.fullSizeContentView)
            && !window.isOpaque
            && window.titlebarAppearsTransparent
            && window.titleVisibility == .hidden
            && window.titlebarSeparatorStyle == .none
            && !window.hasShadow
        if !flagsConfigured {
            // コンテンツをタイトルバー領域まで拡張し、ウィンドウ全面をガラスにする。
            // separatorStyle=.noneでタイトルバー下の境界線を消し、帯と同色に見せる
            window.styleMask.insert(.fullSizeContentView)
            window.isOpaque = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            // ドロップシャドウを切る。切り欠き(台座両脇の透明部分)で
            // 壁紙が透けると、影のハローが窓の縁を強調して
            // 「枠線」として目立つため(システムの枠線自体は残るが
            // 影が無いぶん縁の主張が弱まる)
            window.hasShadow = false
            logger.notice("glass window configured: transparent + hidden title + fullSizeContentView + no separator")
        }
        // suppressWall 時（Wall の None 選択時や Pegboard スタイル時）は極薄アルファで
        // WindowServer にクリック・mouseMoved を配信させ、非抑止時は .clear のまま
        // にして RackShelfPlugin の切り欠き透過を維持する
        let desiredBackgroundColor: NSColor = captureTransparentHits ? transparentHitBackgroundColor : .clear
        if window.backgroundColor != desiredBackgroundColor {
            window.backgroundColor = desiredBackgroundColor
            logger.notice("window transparent hit capture changed: \(captureTransparentHits, privacy: .public) (windowNumber=\(window.windowNumber, privacy: .public))")
        }
    }

    /// 信号ボタンを標準位置(左上9pt)から4pt内側へ寄せる。
    /// ガラスカプセル/右上ツールバーの「枠との余白」を揃えるための調整で、
    /// AppKitがタイトルバーをレイアウトし直すと標準位置に戻るため、
    /// ウィンドウ更新のたびに冪等に再適用する。
    /// 戻り値は実際に位置を書き換えたボタン数(0なら収束済み)
    @discardableResult
    static func applyTrafficLightInset(_ window: NSWindow?) -> Int {
        guard let window else { return 0 }
        var moved = 0
        let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for (index, kind) in kinds.enumerated() {
            guard let button = window.standardWindowButton(kind),
                  let superview = button.superview else { continue }
            let rect = button.convert(button.bounds, to: nil)
            let desiredWindowOrigin = CGPoint(
                x: trafficLightLeftInset + CGFloat(index) * trafficLightSpacing,
                y: window.frame.height - trafficLightTopInset - rect.height
            )
            let desired = superview.convert(desiredWindowOrigin, from: nil)
            guard abs(button.frame.origin.x - desired.x) > 0.5
                    || abs(button.frame.origin.y - desired.y) > 0.5 else { continue }
            button.frame.origin = desired
            moved += 1
        }
        return moved
    }

    /// 信号ボタンのウィンドウ左上からの余白とボタン間隔
    /// (標準は左上9pt。枠との余白を4pt広げて13ptにしている)
    static let trafficLightLeftInset: CGFloat = 13
    static let trafficLightTopInset: CGFloat = 13
    static let trafficLightSpacing: CGFloat = 23

    /// ウィンドウの寸法と信号ボタンの位置を1回ログへ出す(レイアウト検証用)。
    /// コンテンツはignoresSafeAreaでタイトルバー帯の下まで広がる構成なので、
    /// ウィンドウ高とグリッド高の差・タイトルバー帯の高さを実測できるように
    /// しておく(ShelfView.titlebarInset の値がOSで変わったらここで分かる)。
    /// 信号ボタンはAppKitがタイトルバーをレイアウトするたびに標準位置へ戻る
    /// ため、アタッチ直後ではなくレイアウトが落ち着いてから測る
    static func logMetrics(_ window: NSWindow?) {
        guard let window else { return }
        let inset = window.frame.height - window.contentLayoutRect.height
        logger.notice("window metrics: frame=\(NSStringFromRect(window.frame), privacy: .public) contentLayoutRect=\(NSStringFromRect(window.contentLayoutRect), privacy: .public) titlebarInset=\(inset, privacy: .public)")
        // 信号ボタンの位置(ウィンドウ左上からの距離)とガラスの寸法。
        // ガラス/右上ツールバーと中心が揃っているかを実測するためのログ
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak window] in
            guard let window else { return }
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = window.standardWindowButton(kind) else { continue }
                let rect = button.convert(button.bounds, to: nil)
                logger.notice("traffic light frame: kind=\(kind.rawValue, privacy: .public) left=\(rect.minX, privacy: .public) top=\(window.frame.height - rect.maxY, privacy: .public) size=\(rect.width, privacy: .public)x\(rect.height, privacy: .public) hidden=\(button.isHidden, privacy: .public)")
            }
        }
    }

    /// 信号ボタン(閉じる/最小化/ズーム)の表示を切り替える。
    /// Musicのミニプレーヤーと同じく、非アクティブ時と「しばらくマウスが
    /// 動いていない間」は3つとも隠す。表示条件は呼び出し側が決める
    static func updateTrafficLightVisibility(_ window: NSWindow?, visible: Bool) {
        guard let window else { return }
        let hidden = !visible
        var changed = false
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton] {
            // クローム再構築の途中ではボタンが取れないことがある。
            // その場合は次のviewDidMoveToWindow/updateNSViewで再適用される
            guard let button = window.standardWindowButton(kind),
                  button.isHidden != hidden else { continue }
            button.isHidden = hidden
            changed = true
        }
        // ズームは固定サイズのウィンドウなので意味がない。常に隠す
        if let zoom = window.standardWindowButton(.zoomButton), !zoom.isHidden {
            zoom.isHidden = true
            changed = true
        }
        // 状態変化があったときだけログ(key通知のたびに出るのを防ぐ)。
        // windowNumberは将来の複数窓でログを見分けるため。
        if changed {
            logger.notice("traffic lights \(hidden ? "hidden" : "shown", privacy: .public) (windowNumber=\(window.windowNumber, privacy: .public) isKeyWindow=\(window.isKeyWindow, privacy: .public))")
        }
    }
}

/// 信号ボタン背面のLiquid Glass。クリックは下のレコードへ素通しさせる
/// (ヒットテストを持つとジャケットの上の数ptが反応しなくなる)
private final class HitTestlessGlassEffectView: NSGlassEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// ウィンドウ上端のドラッグ移動帯(AppKitベース)。
/// SwiftUIのWindowDragGestureは複数シェルフ環境で上部ドラッグが効かなくなる
/// ことがあるため、NSViewのhitTestとNSWindow.performDrag(with:)で確実に
/// ウィンドウ移動を駆動する。acceptsFirstMouse=trueにより非アクティブ窓からでも
/// 1回目のクリック&ドラッグで即座に移動できる。
/// 右上ツールバー表示中の矩形(excludedRect)と可視の標準信号ボタンはhitTestで
/// nilを返して素通しさせ、ボタン操作を絶対に奪わない。
struct WindowDragStrip: NSViewRepresentable {

    /// ログ識別用のシェルフID
    var shelfID: String
    /// ウィンドウ左上原点・帯ローカル座標でヒット判定から除外する矩形
    /// (右上ツールバー表示中のみ非nil)
    var excludedRect: CGRect?

    final class DragStripNSView: NSView {
        private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "UI")

        var shelfID: String = ""
        var excludedRect: CGRect?

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard bounds.contains(local) else { return nil }
            if let excludedRect, excludedRect.contains(local) {
                return nil
            }
            if let window {
                let windowPoint = convert(local, to: nil)
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    guard let button = window.standardWindowButton(kind), !button.isHidden else { continue }
                    if button.convert(button.bounds, to: nil).contains(windowPoint) {
                        return nil
                    }
                }
            }
            return self
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                super.mouseDown(with: event)
                return
            }
            guard let window else {
                Self.logger.error("window drag aborted: no window shelf=\(self.shelfID, privacy: .public)")
                return
            }
            let loc = event.locationInWindow
            Self.logger.notice("window drag started: windowNumber=\(window.windowNumber, privacy: .public) shelf=\(self.shelfID, privacy: .public) loc=(\(loc.x, privacy: .public), \(loc.y, privacy: .public)) stripH=\(self.bounds.height, privacy: .public)")
            window.performDrag(with: event)
        }
    }

    func makeNSView(context: Context) -> DragStripNSView {
        let view = DragStripNSView()
        view.shelfID = shelfID
        view.excludedRect = excludedRect
        return view
    }

    func updateNSView(_ nsView: DragStripNSView, context: Context) {
        nsView.shelfID = shelfID
        nsView.excludedRect = excludedRect
    }
}
