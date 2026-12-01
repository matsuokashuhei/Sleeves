//
//  SleevesApp.swift
//  Sleeves
//
//  Created by Shuhei Matsuoka on 2026/10/18.
//

import AppKit
import MusicKit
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

    init() {
        // デバッグ: `--catalog-test <url> [--play] [--stop]` で起動するとUIを出さずに
        // MediaCatalogClient.fetch (および任意の再生・停止検証)を実行して結果をログに出す。
        // MusicKit(App Service)や App Sandbox 下の AppleEvent 再生制御をCLIから検証するための経路。
        if let url = Self.catalogTestArgument() {
            let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "CatalogTest")
            let shouldPlay = ProcessInfo.processInfo.arguments.contains("--play")
            let shouldStop = ProcessInfo.processInfo.arguments.contains("--stop")
            logger.notice("catalog-test start url=\(url, privacy: .public) play=\(shouldPlay, privacy: .public) stop=\(shouldStop, privacy: .public)")
            Task {
                let exitCode = await Self.runCatalogTest(
                    url: url,
                    shouldPlay: shouldPlay,
                    shouldStop: shouldStop,
                    logger: logger
                )
                exit(exitCode)
            }
        } else if let outputPath = Self.sharePreviewArgument() {
            let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "SharePreview")
            logger.notice("share-preview start output=\(outputPath, privacy: .public)")
            Task { @MainActor in
                let exitCode = await Self.runSharePreview(outputPath: outputPath, logger: logger)
                exit(exitCode)
            }
        }
    }

    private static func catalogTestArgument() -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--catalog-test"), args.indices.contains(i + 1) else {
            return nil
        }
        return args[i + 1]
    }

    private static func runCatalogTest(
        url: String,
        shouldPlay: Bool,
        shouldStop: Bool,
        logger: Logger
    ) async -> Int32 {
        guard let parsed = MediaURLParser.parse(url) else {
            logger.error("catalog-test: parse failed")
            return shouldStop ? 1 : 0
        }
        do {
            let entry = try await MediaCatalogClient.fetch(parsed)
            logger.notice("catalog-test OK: \(entry.provider.rawValue, privacy: .public) \(entry.kind.rawValue, privacy: .public) \(entry.title, privacy: .public) / \(entry.artist, privacy: .public) artwork=\(entry.artworkURL, privacy: .public)")

            if shouldPlay && shouldStop {
                try await PlaybackEngine.play(entry)
                logger.notice("catalog-test play() requested, waiting for isPlaying=true (up to 15s)")
                let started = await waitForPlaybackState(
                    for: entry,
                    expectedPlaying: true,
                    timeout: 15,
                    logger: logger
                )
                guard started else {
                    logger.error("catalog-test FAILED: playback did not start within 15s")
                    return 1
                }

                try await PlaybackEngine.stop(entry)
                logger.notice("catalog-test stop() requested, waiting for isPlaying=false (up to 10s)")
                let stopped = await waitForPlaybackState(
                    for: entry,
                    expectedPlaying: false,
                    timeout: 10,
                    logger: logger
                )
                guard stopped else {
                    logger.error("catalog-test FAILED: playback did not stop within 10s")
                    return 1
                }
                logger.notice("catalog-test play+stop verification PASSED")
                return 0
            } else if shouldPlay {
                // `--play` 単独は後方互換: 再生して10秒間観測する
                try await PlaybackEngine.play(entry)
                logger.notice("catalog-test play() OK, observing for 10s")
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return 0
            } else if shouldStop {
                try await PlaybackEngine.stop(entry)
                logger.notice("catalog-test stop() requested, waiting for isPlaying=false (up to 10s)")
                let stopped = await waitForPlaybackState(
                    for: entry,
                    expectedPlaying: false,
                    timeout: 10,
                    logger: logger
                )
                guard stopped else {
                    logger.error("catalog-test FAILED: playback did not stop within 10s")
                    return 1
                }
                logger.notice("catalog-test stop verification PASSED")
                return 0
            }
            return 0
        } catch {
            logger.error("catalog-test FAILED: \(String(describing: error), privacy: .public)")
            return shouldStop ? 1 : 0
        }
    }

    private static func currentPlaybackState(for entry: MediaEntry) async -> (isPlaying: Bool, album: String?)? {
        switch entry.provider {
        case .appleMusic:
            switch entry.kind {
            case .album:
                guard let info = await PlaybackEngine.nowPlayingInfo() else { return nil }
                return (info.isPlaying, info.album)
            case .playlist:
                let playing = ApplicationMusicPlayer.shared.state.playbackStatus == .playing
                return (playing, entry.title)
            }
        case .spotify:
            guard let info = await PlaybackEngine.spotifyNowPlayingInfo() else { return nil }
            return (info.isPlaying, info.album)
        }
    }

    private static func waitForPlaybackState(
        for entry: MediaEntry,
        expectedPlaying: Bool,
        timeout: TimeInterval,
        logger: Logger
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var lastInfo: (isPlaying: Bool, album: String?)?
        while true {
            let info = await currentPlaybackState(for: entry)
            lastInfo = info
            if info?.isPlaying == expectedPlaying {
                logger.notice("catalog-test state confirmed: provider=\(entry.provider.rawValue, privacy: .public) isPlaying=\(expectedPlaying, privacy: .public) album=\(info?.album ?? "(none)", privacy: .public)")
                return true
            }
            if Date() >= deadline {
                break
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let actualText = lastInfo.map { String($0.isPlaying) } ?? "nil"
        logger.error("catalog-test state timeout(\(timeout, privacy: .public)s): provider=\(entry.provider.rawValue, privacy: .public) expected=\(expectedPlaying, privacy: .public) actual=\(actualText, privacy: .public)")
        return false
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
            CommandGroup(replacing: .help) {
                Button("Welcome to Sleeves…") {
                    OnboardingCoordinator.shared.openManualInitial()
                }
            }
        }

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

        // ジャストインタイム・オンボーディング。初回起動時(2つの基本操作)と、
        // 満杯シェルフがある場合の起動時(1/10確率でシェア提案)、または
        // Helpメニューの「Welcome to Sleeves…」から開く。
        Window("Welcome to Sleeves", id: "onboarding") {
            OnboardingView()
        }
        .restorationBehavior(.disabled)
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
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
