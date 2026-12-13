import Foundation
import AppKit
import os

/// 再生用ショートカットの存在確認・状態判定とインストール/更新。
///
/// アルバム再生は shortcuts://run-shortcut 経由でユーザー側の
/// ショートカット(「Sleeves Playback」。Playアクションのパラメータに
/// Shortcut Input)を呼ぶため、ショートカットが無いとアルバムは鳴らない。
/// OSにショートカットをサイレント作成するAPIは無いので、
/// 未導入・旧名・旧バージョンを検知したらバンドル同梱の署名済み .shortcut ファイルを
/// 開き、Shortcutsアプリのインポート画面でユーザーに追加/置換してもらう。
/// (インポート画面の「Add Shortcut」/「Replace」クリックは必ずユーザー操作が必要)
///
/// 同梱ファイルは `shortcuts sign --mode anyone` で署名した AEA ファイル。
/// 中身にショートカット名は含まれず、インポート時の名前はファイル名から取られるため、
/// リソース名を「Sleeves Playback.shortcut」にしている(2026-11-08 実機検証)。
@MainActor
final class ShortcutInstaller: ObservableObject {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Shortcut")

    static let shared = ShortcutInstaller()

    /// 直近の状態判定結果。まだ一度も取得できていない場合は `nil`。
    @Published private(set) var status: ShortcutInstallStatus?

    /// 新名「Sleeves Playback」と共存して残っている旧名ショートカット一覧。
    @Published private(set) var remainingLegacyNames: [String] = []

    /// 次に提示するアラートの種別（新規インストール / 旧名からの移行 / バージョン更新）。
    @Published private(set) var pendingPrompt: ShortcutPromptKind?

    /// インストール/更新案内の要求回数。アラートは「要求があった時点で
    /// キーになっているウィンドウ」だけが出す(ShelfViewのonChangeで
    /// 値が変わるたびに各窓が自分のkey状態を見て、keyの窓だけが提示)。
    /// Boolではなくカウンタにするのは、連続要求でも必ずonChangeが
    /// 発火するため
    @Published var installRequest = 0

    /// `refreshStatus()` の並行実行時に古い結果で新しい `status` を上書きしないための世代カウンタ。
    private var refreshGeneration: UInt64 = 0

    private init() {}

    /// インストール済みショートカット一覧を取得し、現在の状態を更新して返す。
    /// 一覧取得自体に失敗(TCC拒否・タイムアウト等)した場合はエラーログを出して
    /// `nil` を返し、既存の `status` は安易に `.missing` へ上書きしない。
    func refreshStatus() async -> ShortcutInstallStatus? {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        Self.logger.notice("shortcut status refresh: start generation=\(generation, privacy: .public) (bundledName=\(ShortcutUpdatePolicy.bundledShortcutName, privacy: .public), bundledVersion=\(ShortcutUpdatePolicy.bundledShortcutVersion, privacy: .public))")
        let installed: [String]
        do {
            installed = try await PlaybackEngine.listShortcutNames()
        } catch {
            if generation != refreshGeneration {
                Self.logger.notice("shortcut status refresh: discarding stale failure generation=\(generation, privacy: .public) latest=\(self.refreshGeneration, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            } else {
                Self.logger.error("shortcut status refresh: list failed generation=\(generation, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            return nil
        }

        guard generation == refreshGeneration else {
            Self.logger.notice("shortcut status refresh: discarding stale result generation=\(generation, privacy: .public) latest=\(self.refreshGeneration, privacy: .public)")
            return status
        }

        let recordedVersion = ShortcutVersionStorage.shared.installedVersion
        let evaluated = ShortcutUpdatePolicy.evaluate(
            installedNames: installed,
            recordedVersion: recordedVersion,
            bundledVersion: ShortcutUpdatePolicy.bundledShortcutVersion,
            candidates: PlaybackEngine.shortcutNameCandidates
        )
        let legacy = ShortcutUpdatePolicy.remainingLegacyNames(
            installedNames: installed,
            candidates: PlaybackEngine.shortcutNameCandidates
        )
        if status != evaluated {
            status = evaluated
        }
        if remainingLegacyNames != legacy {
            remainingLegacyNames = legacy
        }
        Self.logger.notice("shortcut status refresh: OK generation=\(generation, privacy: .public) status=\(evaluated.logDescription, privacy: .public) remainingLegacy=\(legacy.joined(separator: " | "), privacy: .public) recordedVersion=\(recordedVersion, privacy: .public) bundledVersion=\(ShortcutUpdatePolicy.bundledShortcutVersion, privacy: .public) installed=\(installed.joined(separator: " | "), privacy: .public)")
        return evaluated
    }

    /// 起動時チェック。未インストール・旧名のみ・旧バージョンならアラートを出す。
    func checkAtLaunch() async {
        Self.logger.notice("shortcut checkAtLaunch: start")
        guard let evaluated = await refreshStatus() else {
            Self.logger.notice("shortcut checkAtLaunch: status unavailable; skipping prompt")
            return
        }
        guard let kind = ShortcutUpdatePolicy.promptKind(for: evaluated) else {
            Self.logger.notice("shortcut checkAtLaunch: status=\(evaluated.logDescription, privacy: .public); no prompt needed")
            return
        }
        pendingPrompt = kind
        installRequest += 1
        Self.logger.notice("shortcut checkAtLaunch: prompting kind=\(kind.logDescription, privacy: .public) request=\(self.installRequest, privacy: .public)")
    }

    /// 再生失敗(shortcutMissing)からの呼び出し。未インストールを
    /// 再確認せず即アラートを出す(play側が直前に一覧を確認済みなので
    /// 二重確認は避ける)
    func promptForMissing() {
        if status != .missing {
            status = .missing
        }
        if !remainingLegacyNames.isEmpty {
            remainingLegacyNames = []
        }
        pendingPrompt = .install
        installRequest += 1
        Self.logger.notice("playback failed: shortcut missing; prompting kind=\(ShortcutPromptKind.install.logDescription, privacy: .public) request=\(self.installRequest, privacy: .public)")
    }

    /// 同梱の .shortcut を開いてShortcutsアプリのインポート画面を出す。
    /// バンドルリソースを直接開くと複数シェルフ/再実行で同一ファイルを
    /// 使い回すため、呼び出しごとの専用一時サブディレクトリへコピーしてから開く
    /// (アラートと設定画面の同時呼び出しによるファイル競合を防ぎつつ、
    /// インポート名はベース名「Sleeves Playback.shortcut」を維持する)。
    /// `/usr/bin/open` が成功したら同梱バージョンをインストール済みとして記録する。
    func install() async throws {
        let bundledName = ShortcutUpdatePolicy.bundledShortcutName
        let bundledVersion = ShortcutUpdatePolicy.bundledShortcutVersion
        Self.logger.notice("shortcut install: start name=\(bundledName, privacy: .public) version=\(bundledVersion, privacy: .public)")

        guard let src = Bundle.main.url(forResource: bundledName, withExtension: "shortcut") else {
            Self.logger.error("shortcut install: bundled shortcut resource not found: \(bundledName, privacy: .public).shortcut")
            throw PlaybackEngine.PlaybackError.failed(String(localized: "Bundled shortcut file not found."))
        }
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SleevesShortcut-\(UUID().uuidString)", isDirectory: true)
        let tmp = tmpDir.appendingPathComponent("\(bundledName).shortcut")
        do {
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: src, to: tmp)
        } catch {
            Self.logger.error("shortcut install: copy to tmp failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }

        Self.logger.notice("shortcut install: opening bundled shortcut for import path=\(tmp.path, privacy: .public)")
        do {
            // LaunchServices経由でShortcutsアプリに開かせる(/usr/bin/open)
            try await PlaybackEngine.runTool("/usr/bin/open", [tmp.path])
        } catch {
            Self.logger.error("shortcut install: open failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }

        ShortcutVersionStorage.shared.markBundledVersionInstalled(version: bundledVersion)
        Self.logger.notice("shortcut install: opened OK; recorded installedVersion=\(bundledVersion, privacy: .public)")
    }

    /// 公式 URL スキーム (`shortcuts://`) で Shortcuts アプリを開く。
    /// 旧ショートカットの片付け案内等から呼ばれる。
    func openShortcutsApp() async throws {
        let urlString = "shortcuts://"
        Self.logger.notice("shortcut openShortcutsApp: start url=\(urlString, privacy: .public)")
        do {
            try await PlaybackEngine.runTool("/usr/bin/open", [urlString])
        } catch {
            Self.logger.error("shortcut openShortcutsApp: failed url=\(urlString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            throw error
        }
        Self.logger.notice("shortcut openShortcutsApp: OK url=\(urlString, privacy: .public)")
    }
}
