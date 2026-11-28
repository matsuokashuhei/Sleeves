//
//  SleevesApp.swift
//  Sleeves
//
//  Created by Shuhei Matsuoka on 2026/10/18.
//

import AppKit
import SwiftUI
import os

/// 起動後処理を載せるデリゲート。Dockアイコンの再適用はNSAppが
/// 使えるようになってからでないとできない(App.init時点では
/// NSAppの準備が保証されない)ため、didFinishLaunchingで行う。
/// --catalog-test(CLI)経路でも呼ばれるが、Dockアイコンの適用は
/// ウィンドウを出さなくても害がない処理なので分岐は入れない
private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppIconManager.applySaved()
    }
}

@main
struct SleevesApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    /// Sparkleのアップデーター。--catalog-test(CLI)モードでは生成しない:
    /// その経路はウィンドウを出さず即exitするため、Sparkleのスケジューラを
    /// 起動してはいけない。起動時の自動チェックはUpdateController側の
    /// startingUpdater:true + Info.plistのSUEnableAutomaticChecksに任せる
    /// (アプリ側にトリガーコードは要らない)。
    private let updaterController: UpdateController?

    init() {
        // デバッグ: `--catalog-test <url>` で起動するとUIを出さずに
        // MediaCatalogClient.fetch を実行して結果をログに出す。
        // MusicKit(App Service)の有効性をCLIから検証するための経路。
        if let url = Self.catalogTestArgument() {
            updaterController = nil
            let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "CatalogTest")
            logger.notice("catalog-test start url=\(url, privacy: .public)")
            let shouldPlay = ProcessInfo.processInfo.arguments.contains("--play")
            Task {
                defer { exit(0) }
                guard let parsed = MediaURLParser.parse(url) else {
                    logger.error("catalog-test: parse failed")
                    return
                }
                do {
                    let entry = try await MediaCatalogClient.fetch(parsed)
                    logger.notice("catalog-test OK: \(entry.kind.rawValue, privacy: .public) \(entry.title, privacy: .public) / \(entry.artist, privacy: .public) artwork=\(entry.artworkURL, privacy: .public)")
                    // `--play` も付いていたら再生まで試す(ApplicationMusicPlayerの検証用)
                    if shouldPlay {
                        try await PlaybackEngine.play(entry)
                        logger.notice("catalog-test play() OK, observing for 10s")
                        try await Task.sleep(nanoseconds: 10_000_000_000)
                    }
                } catch {
                    logger.error("catalog-test FAILED: \(String(describing: error), privacy: .public)")
                }
            }
        } else if let outputPath = Self.sharePreviewArgument() {
            updaterController = nil
            let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "SharePreview")
            logger.notice("share-preview start output=\(outputPath, privacy: .public)")
            Task { @MainActor in
                let exitCode = await Self.runSharePreview(outputPath: outputPath, logger: logger)
                exit(exitCode)
            }
        } else {
            updaterController = UpdateController()
        }
    }

    private static func catalogTestArgument() -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--catalog-test"), args.indices.contains(i + 1) else {
            return nil
        }
        return args[i + 1]
    }

    private static func sharePreviewArgument() -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--share-preview"), args.indices.contains(i + 1) else {
            return nil
        }
        return args[i + 1]
    }

    @MainActor
    private static func runSharePreview(outputPath: String, logger: Logger) async -> Int32 {
        let manager = ShelfManager.shared
        let store = manager.store(for: manager.primaryShelfID)
        let slots = store.paddedSlots()
        let visibleEntries = slots.compactMap { $0 }
        logger.notice("share-preview artwork collection started: shelf=\(store.shelfID, privacy: .public) entries=\(visibleEntries.count, privacy: .public)")
        var artworks: [String: NSImage] = [:]
        for entry in visibleEntries {
            if let image = await ShelfStore.artworkImage(for: entry) {
                artworks[entry.id] = image
            }
        }
        logger.notice("share-preview artwork collection done: loaded=\(artworks.count, privacy: .public)/\(visibleEntries.count, privacy: .public)")

        let watermarkAssetName = AppIconManager.AppIconPreset.default.assetName
        let watermarkIcon = NSImage(named: watermarkAssetName)
        if watermarkIcon != nil {
            logger.notice("share-preview watermark icon loaded: asset=\(watermarkAssetName, privacy: .public)")
        } else {
            logger.error("share-preview watermark icon missing: asset=\(watermarkAssetName, privacy: .public)")
        }

        let renderer = ImageRenderer(content: ShelfShareView(
            settings: store.settings,
            slots: slots,
            artworks: artworks,
            watermarkIcon: watermarkIcon
        ))
        renderer.scale = 2
        guard let cgImage = renderer.cgImage else {
            logger.error("share-preview render failed: cgImage=nil")
            return 1
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            logger.error("share-preview PNG encoding failed")
            return 1
        }
        let outputURL = URL(fileURLWithPath: outputPath)
        do {
            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try pngData.write(to: outputURL, options: .atomic)
            logger.notice("share-preview OK: path=\(outputPath, privacy: .public) pixels=\(cgImage.width, privacy: .public)x\(cgImage.height, privacy: .public) bytes=\(pngData.count, privacy: .public)")
            return 0
        } catch {
            logger.error("share-preview write failed: path=\(outputPath, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return 1
        }
    }

    var body: some Scene {
        // 1シェルフ=1ウィンドウ。ウィンドウの値(シェルフID)でShelfStoreを
        // 引き当てる。起動時にシステムが作る値を持たないウィンドウは
        // プライマリシェルフになり、残りのシェルフのウィンドウを
        // 開き直す役目も担う(ShelfView.onAppear)。
        // ウィンドウサイズはShelfViewが設定(枚数・アートワークサイズ)から
        // 計算した固定フレームで決まる。contentSizeでmin=max扱い。
        WindowGroup(id: "shelf", for: String.self) { $shelfID in
            ShelfView(shelfID: $shelfID)
        }
        // 起動時に必ず1枚作る。復元された補助ウィンドウ(設定画面など)
        // だけが残った状態で起動すると、既定の.automaticでは
        // WindowGroupのウィンドウが作られないことがあるため
        .defaultLaunchBehavior(.presented)
        // ウィンドウ復元は自前で行う(shelves.jsonの全シェルフを
        // ShelfView側で開き直す)。macOS側の復元に任せると、
        // シェルフを閉じた状態で終了した場合に復元されない
        // (「閉じてもシェルフは残る」が崩れる)のと、
        // 自前オープンとの二重化が起きうるため無効化する
        .restorationBehavior(.disabled)
        // タイトルバーをネイティブに隠す。styleMaskの手動変更だけだと
        // contentLayoutRectがタイトルバー帯を含まず、帯の下端に
        // セパレータ線が残る(macOS 26実測)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands {
            // 標準の"New Window"(⌘N)を置き換えて ⇧⌘N で新シェルフを開く
            CommandGroup(replacing: .newItem) {
                NewShelfMenuButton()
            }
            // 「Check for Updates…」をアプリメニュー(Aboutの下)に追加。
            // 確認UI(最新です/新バージョンあり/進捗)はすべてSparkle標準に任せる
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Update")
                    logger.notice("menu: Check for Updates clicked")
                    if let updater = updaterController?.updater {
                        updater.checkForUpdates()
                    } else {
                        // --catalog-test経路ではUpdaterを作らない(メニュー自体
                        // 表示されないはずだが、来たらno-opでなくログに残す)
                        logger.error("check for updates: updater not initialized")
                    }
                }
            }
            CommandGroup(before: .help) {
                Button("Welcome to Sleeves…") {
                    let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Onboarding")
                    logger.notice("menu: Welcome to Sleeves clicked")
                    if let openOnboardingWindow = ShelfManager.shared.openOnboardingWindow {
                        openOnboardingWindow()
                    } else {
                        logger.error("Welcome to Sleeves: openOnboardingWindow action not installed")
                    }
                }
            }
        }

        // オンボーディング画面。初回起動時またはメニューの「Welcome to Sleeves…」から開く
        Window("Welcome to Sleeves", id: "onboarding") {
            OnboardingView(
                launchMode: OnboardingLaunchPolicy.shouldPresentOnLaunch(
                    arguments: ProcessInfo.processInfo.arguments,
                    hasCompleted: OnboardingStorage().hasCompleted
                )
            )
        }
        .restorationBehavior(.disabled)
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)

        // 設定画面。シェルフ右上のツールバー(3点リーダー)→「Settings…」から開く
        // (SettingsシーンのCmd+,は廃止)。編集対象は最後にキーになった
        // シェルフのストア(ShelfManager.focusedStore)。
        Window("Settings", id: "settings") {
            SettingsView()
        }
        // 設定画面が単独で復元されると、WindowGroupの初期ウィンドウが
        // 作られない「部分復元」状態になることがあるため復元しない
        .restorationBehavior(.disabled)
        .windowResizability(.contentSize)
    }
}

/// メニューバーの「New Shelf」(⇧⌘N)ボタン。
/// ShelfManager.shared を @ObservedObject で購読して上限到達時の
/// 無効化状態をリアルタイムに反映するため、App本体から切り出している。
private struct NewShelfMenuButton: View {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "UI")

    @ObservedObject private var manager = ShelfManager.shared

    var body: some View {
        // コマンドにはopenWindow環境が無いので、ShelfViewが
        // managerに退避したopenShelfWindow経由で開く
        Button("New Shelf") {
            Self.logger.notice("new shelf requested via menu command")
            guard let id = manager.createShelf() else { return }
            if let openShelfWindow = manager.openShelfWindow {
                openShelfWindow(id)
            } else {
                Self.logger.error("New Shelf: openShelfWindow action not installed")
            }
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
        .disabled(!manager.canCreateShelf)
    }
}
