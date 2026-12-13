import AppKit
import Foundation
import os

/// 再生エンジン。
///
/// - アルバム: 「音楽を再生」ショートカットにURLを渡してMusicアプリで再生
///   (`shortcuts://run-shortcut` URLスキーム経由。LaunchServicesを介すため
///   呼び出し元の文脈に引きずられず、オートメーション許可(TCC)も不要。
///   Apple Events / shortcuts CLI はGUIアプリプロセスからだとショートカットの
///   名前解決に失敗するため不採用 — 2026-10-18 実機検証)
/// - プレイリスト: MusicKit ApplicationMusicPlayer で本アプリ内再生
///   (ショートカットの「音楽を再生」はプレイリストURLを解決できないため — 実測済み)
enum PlaybackEngine {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Playback")

    /// 対応するショートカット名(この順で優先)。
    /// "Sleeves Playback" はアプリが同梱ファイルからインストールする名前
    /// (ASCIIなのでNFD/NFC正規化の問題を踏まない)。
    /// "Records Playback"/"Recordsで再生" はアプリ名変更(Records→Sleeves)
    /// 前に作成・インストール済みのショートカットを拾うための後方互換。
    /// "Sleevesで再生" は新名での手動作成名。
    static let shortcutNameCandidates = [
        ShortcutUpdatePolicy.bundledShortcutName,
        "Sleevesで再生",
        "Records Playback",
        "Recordsで再生",
    ]

    enum PlaybackError: LocalizedError {
        case shortcutMissing(visible: [String])
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .shortcutMissing(let visible):
                let names = visible.isEmpty
                    ? String(localized: "(No shortcuts are visible to the shortcuts command.)")
                    : String(localized: "Found shortcuts: \(visible.joined(separator: ", "))")
                return String(localized: "Playback shortcut (\(shortcutNameCandidates.joined(separator: " / "))) not found.\n\(names)")
            case .failed(let detail):
                return String(localized: "Playback failed: \(detail)")
            }
        }
    }

    /// 種類に応じて再生する
    static func play(_ entry: MediaEntry) async throws {
        logger.notice("play() start provider=\(entry.provider.rawValue, privacy: .public) kind=\(entry.kind.rawValue, privacy: .public) url=\(entry.url, privacy: .public)")
        switch entry.provider {
        case .appleMusic:
            switch entry.kind {
            case .album:
                try await playAlbum(entry)
            case .playlist:
                try await PlaylistPlayer.play(entry)
            }
        case .spotify:
            try await playSpotify(entry)
        }
        logger.notice("play() requested OK")
    }

    private static let musicBundleID = "com.apple.Music"
    private static let spotifyBundleID = "com.spotify.client"

    /// `NSAppleScript` をメインスレッド外で直列実行する専用キュー。
    /// App Sandbox 下では `/usr/bin/osascript` 子プロセスからの AppleEvent 送信が
    /// `-10004` (`errAEPrivilegeError`) で拒否されるため、自プロセス内で実行する。
    private static let appleScriptQueue = DispatchQueue(label: "com.cacheandbuffer.Sleeves.applescript")

    /// ポーリング経路の同一エラー連打を防ぐための直前エラー番号記録
    private static let lastPollErrorByKey = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])

    private static func isApplicationRunning(bundleIdentifier: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    private static func appleScriptErrorHint(for errorNumber: Int?) -> String {
        switch errorNumber {
        case -10004:
            return "App Sandbox privilege error (errAEPrivilegeError)"
        case -1743:
            return "Automation permission denied (errAEEventNotPermitted)"
        default:
            return "AppleScript error"
        }
    }

    private static func recordAppleScriptError(
        pollKey: String?,
        label: String,
        errorNumber: Int?,
        errorMessage: String
    ) {
        let codeValue = errorNumber ?? Int.min
        if let pollKey {
            let shouldLog = lastPollErrorByKey.withLock { state -> Bool in
                if state[pollKey] == codeValue {
                    return false
                }
                state[pollKey] = codeValue
                return true
            }
            guard shouldLog else { return }
        }
        let codeText = errorNumber.map(String.init) ?? "unknown"
        let hint = appleScriptErrorHint(for: errorNumber)
        logger.error("AppleScript failed [\(label, privacy: .public)] \(hint, privacy: .public) code=\(codeText, privacy: .public) message=\(errorMessage, privacy: .public)")
    }

    private static func clearPollError(for pollKey: String?, label: String) {
        guard let pollKey else { return }
        let previous = lastPollErrorByKey.withLock { $0.removeValue(forKey: pollKey) }
        if let previous {
            let codeText = previous == Int.min ? "unknown" : String(previous)
            logger.notice("AppleScript recovered [\(label, privacy: .public)] previousCode=\(codeText, privacy: .public)")
        }
    }

    /// 自プロセス内で `NSAppleScript` を実行する。
    /// `pollKey` を指定すると、同一エラー番号の連続ログ出力を抑制しつつ初回・変化時に必ず記録する。
    @discardableResult
    private static func runAppleScript(
        _ source: String,
        label: String,
        pollKey: String? = nil
    ) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            appleScriptQueue.async {
                guard let appleScript = NSAppleScript(source: source) else {
                    let message = "Failed to initialize NSAppleScript"
                    Self.recordAppleScriptError(pollKey: pollKey, label: label, errorNumber: nil, errorMessage: message)
                    continuation.resume(throwing: PlaybackError.failed("\(label): \(message)"))
                    return
                }
                var errorInfo: NSDictionary?
                let descriptor = appleScript.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let errorNumber = errorInfo[NSAppleScript.errorNumber] as? Int
                    let errorMessage = (errorInfo[NSAppleScript.errorMessage] as? String)
                        ?? (errorInfo[NSAppleScript.errorBriefMessage] as? String)
                        ?? String(describing: errorInfo)
                    Self.recordAppleScriptError(
                        pollKey: pollKey,
                        label: label,
                        errorNumber: errorNumber,
                        errorMessage: errorMessage
                    )
                    let codeText = errorNumber.map(String.init) ?? "unknown"
                    let hint = Self.appleScriptErrorHint(for: errorNumber)
                    continuation.resume(throwing: PlaybackError.failed("\(hint) (code \(codeText)): \(errorMessage)"))
                    return
                }
                Self.clearPollError(for: pollKey, label: label)
                continuation.resume(returning: descriptor.stringValue)
            }
        }
    }

    /// 停止
    static func stop(_ entry: MediaEntry) async throws {
        logger.notice("stop() provider=\(entry.provider.rawValue, privacy: .public) kind=\(entry.kind.rawValue, privacy: .public)")
        switch entry.provider {
        case .appleMusic:
            switch entry.kind {
            case .album:
                guard isApplicationRunning(bundleIdentifier: musicBundleID) else {
                    logger.notice("stop(): Music.app is not running; skipping")
                    return
                }
                try await runAppleScript(Self.stopMusicScript, label: "stopMusic")
            case .playlist:
                PlaylistPlayer.stop()
            }
        case .spotify:
            guard isApplicationRunning(bundleIdentifier: spotifyBundleID) else {
                logger.notice("stop(): Spotify.app is not running; skipping")
                return
            }
            try await runAppleScript(Self.stopSpotifyScript, label: "stopSpotify")
        }
    }

    /// `is running` ガード付きの停止スクリプト。
    /// `NSRunningApplication` で事前確認したうえで、直前の終了競合でも
    /// 未起動のMusic.appを起動しないよう `is running` で囲む。
    private static let stopMusicScript = """
    if application "Music" is running then
        tell application "Music" to stop
    end if
    """

    /// Musicアプリの再生を止める(二重再生の防止用)
    static func stopMusicApp() async {
        guard isApplicationRunning(bundleIdentifier: musicBundleID) else { return }
        _ = try? await runAppleScript(Self.stopMusicScript, label: "stopMusicApp")
    }

    /// `is running` ガード付きの停止スクリプト(stopMusicScriptと同じパターン。
    /// 未起動のSpotify.appを起動させない)
    private static let stopSpotifyScript = """
    if application "Spotify" is running then
        tell application "Spotify" to pause
    end if
    """

    /// Spotifyの再生を止める(二重再生の防止用)。
    /// Apple Music側の再生開始時に呼ぶ。未インストール・未起動でも安全
    /// (NSRunningApplication で未起動を弾き、AppleScript 失敗はログ後に握り潰す)
    static func stopSpotifyApp() async {
        guard isApplicationRunning(bundleIdentifier: spotifyBundleID) else { return }
        _ = try? await runAppleScript(Self.stopSpotifyScript, label: "stopSpotifyApp")
    }

    /// Musicアプリの再生/一時停止を切り替える
    static func toggleMusicPlayPause() async {
        guard isApplicationRunning(bundleIdentifier: musicBundleID) else {
            logger.notice("toggleMusicPlayPause(): Music.app is not running; skipping")
            return
        }
        logger.notice("toggleMusicPlayPause() start")
        let script = """
        if application "Music" is running then
            tell application "Music" to playpause
        end if
        """
        do {
            try await runAppleScript(script, label: "toggleMusicPlayPause")
            logger.notice("toggleMusicPlayPause() OK")
        } catch {
            logger.error("toggleMusicPlayPause() failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Musicアプリで次のトラックへ進む
    static func nextMusicTrack() async {
        guard isApplicationRunning(bundleIdentifier: musicBundleID) else {
            logger.notice("nextMusicTrack(): Music.app is not running; skipping")
            return
        }
        logger.notice("nextMusicTrack() start")
        let script = """
        if application "Music" is running then
            tell application "Music" to next track
        end if
        """
        do {
            try await runAppleScript(script, label: "nextMusicTrack")
            logger.notice("nextMusicTrack() OK")
        } catch {
            logger.error("nextMusicTrack() failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Musicアプリで前のトラックへ戻る
    static func previousMusicTrack() async {
        guard isApplicationRunning(bundleIdentifier: musicBundleID) else {
            logger.notice("previousMusicTrack(): Music.app is not running; skipping")
            return
        }
        logger.notice("previousMusicTrack() start")
        let script = """
        if application "Music" is running then
            tell application "Music" to previous track
        end if
        """
        do {
            try await runAppleScript(script, label: "previousMusicTrack")
            logger.notice("previousMusicTrack() OK")
        } catch {
            logger.error("previousMusicTrack() failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Spotifyの再生/一時停止を切り替える
    static func toggleSpotifyPlayPause() async {
        guard isApplicationRunning(bundleIdentifier: spotifyBundleID) else {
            logger.notice("toggleSpotifyPlayPause(): Spotify.app is not running; skipping")
            return
        }
        logger.notice("toggleSpotifyPlayPause() start")
        let script = """
        if application "Spotify" is running then
            tell application "Spotify" to playpause
        end if
        """
        do {
            try await runAppleScript(script, label: "toggleSpotifyPlayPause")
            logger.notice("toggleSpotifyPlayPause() OK")
        } catch {
            logger.error("toggleSpotifyPlayPause() failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Spotifyで次のトラックへ進む
    static func nextSpotifyTrack() async {
        guard isApplicationRunning(bundleIdentifier: spotifyBundleID) else {
            logger.notice("nextSpotifyTrack(): Spotify.app is not running; skipping")
            return
        }
        logger.notice("nextSpotifyTrack() start")
        let script = """
        if application "Spotify" is running then
            tell application "Spotify" to next track
        end if
        """
        do {
            try await runAppleScript(script, label: "nextSpotifyTrack")
            logger.notice("nextSpotifyTrack() OK")
        } catch {
            logger.error("nextSpotifyTrack() failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Spotifyで前のトラックへ戻る
    static func previousSpotifyTrack() async {
        guard isApplicationRunning(bundleIdentifier: spotifyBundleID) else {
            logger.notice("previousSpotifyTrack(): Spotify.app is not running; skipping")
            return
        }
        logger.notice("previousSpotifyTrack() start")
        let script = """
        if application "Spotify" is running then
            tell application "Spotify" to previous track
        end if
        """
        do {
            try await runAppleScript(script, label: "previousSpotifyTrack")
            logger.notice("previousSpotifyTrack() OK")
        } catch {
            logger.error("previousSpotifyTrack() failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Musicアプリの現在の再生状態とメタデータ。
    /// Music.appが起動していなければ AppleScript を実行せず stopped 状態を返す
    /// (PlaybackMonitor が2秒おきに呼ぶため、ガードがないとMusic.appを起動し続ける)。
    static func nowPlayingInfo() async -> ExternalNowPlayingInfo? {
        guard isApplicationRunning(bundleIdentifier: musicBundleID) else {
            clearPollError(for: "musicNowPlaying", label: "nowPlayingInfo")
            return ExternalNowPlayingInfo(state: .stopped, album: nil, trackTitle: nil, artist: nil, artworkURL: nil)
        }
        let script = """
        set sep to ASCII character 31
        if application "Music" is running then
            tell application "Music"
                set s to player state as text
                set a to ""
                set t to ""
                set ar to ""
                try
                    set v to album of current track
                    if v is not missing value then set a to v as text
                end try
                try
                    set v to name of current track
                    if v is not missing value then set t to v as text
                end try
                try
                    set v to artist of current track
                    if v is not missing value then set ar to v as text
                end try
                return s & sep & a & sep & t & sep & ar
            end tell
        else
            return "stopped" & sep & sep & sep
        end if
        """
        guard let out = try? await runAppleScript(script, label: "nowPlayingInfo", pollKey: "musicNowPlaying") else {
            return nil
        }
        return ExternalNowPlayingInfo.parse(delimitedOutput: out, separator: ExternalNowPlayingInfo.unitSeparator)
    }

    /// Spotifyの現在の再生状態とメタデータ。
    /// Spotify.appが起動していなければ AppleScript を実行せず stopped 状態を返す。
    static func spotifyNowPlayingInfo() async -> ExternalNowPlayingInfo? {
        guard isApplicationRunning(bundleIdentifier: spotifyBundleID) else {
            clearPollError(for: "spotifyNowPlaying", label: "spotifyNowPlayingInfo")
            return ExternalNowPlayingInfo(state: .stopped, album: nil, trackTitle: nil, artist: nil, artworkURL: nil)
        }
        let script = """
        set sep to ASCII character 31
        if application "Spotify" is running then
            tell application "Spotify"
                set s to player state as text
                set a to ""
                set t to ""
                set ar to ""
                set u to ""
                try
                    set v to album of current track
                    if v is not missing value then set a to v as text
                end try
                try
                    set v to name of current track
                    if v is not missing value then set t to v as text
                end try
                try
                    set v to artist of current track
                    if v is not missing value then set ar to v as text
                end try
                try
                    set v to artwork url of current track
                    if v is not missing value then set u to v as text
                end try
                return s & sep & a & sep & t & sep & ar & sep & u
            end tell
        else
            return "stopped" & sep & sep & sep & sep
        end if
        """
        guard let out = try? await runAppleScript(script, label: "spotifyNowPlayingInfo", pollKey: "spotifyNowPlaying") else {
            return nil
        }
        return ExternalNowPlayingInfo.parse(delimitedOutput: out, separator: ExternalNowPlayingInfo.unitSeparator)
    }

    // MARK: - アルバム(Musicアプリ + ショートカット)

    private static func playAlbum(_ entry: MediaEntry) async throws {
        // 本アプリ内プレイヤーとSpotifyが再生中なら先に止める
        // (二重再生の防止。PlaylistPlayer.playがMusicアプリと
        // Spotifyを止めるのと対称)
        PlaylistPlayer.stop()
        await stopSpotifyApp()

        // ショートカット名の解決には `shortcuts list` を使う
        // (一覧の取得はアプリプロセスからでも動作することを確認済み)
        let installed: [String]
        do {
            installed = try await listShortcutNames()
        } catch {
            throw PlaybackError.failed(String(localized: "Failed to list shortcuts: \(error.localizedDescription)"))
        }
        logger.notice("installed shortcuts: \(installed.joined(separator: " | "), privacy: .public)")

        // 呼び出し名は `shortcuts list` が返す表記をそのまま使う。
        // Shortcutsはショートカット名をNFD(濁点分解)で保存するため、
        // ソース上のNFCリテラルをpercent-encodingして送ると
        // run-shortcut側の名解決が失敗する(2026-11-08実機:
        // NFC名→「Could not find the shortcut」、NFD名→成功)。
        // SwiftのString == は正準等価で比較するためマッチ自体は
        // NFC候補でも成立し、ここで得るのはストレージ上の表記。
        // 優先順は候補リスト側を外側に回す(出現順では効かない)
        guard let name = shortcutNameCandidates
            .compactMap({ candidate in installed.first(where: { $0 == candidate }) })
            .first else {
            logger.error("no candidate name installed")
            throw PlaybackError.shortcutMissing(visible: installed)
        }

        // shortcuts://run-shortcut?name=<enc>&input=<enc>
        let encoded = "shortcuts://run-shortcut?name=\(percentEncoded(name))&input=\(percentEncoded(entry.url))"
        guard let target = URL(string: encoded) else {
            throw PlaybackError.failed(String(localized: "Failed to build the shortcut URL."))
        }
        logger.notice("opening \(encoded, privacy: .public)")

        // LaunchServices経由でShortcutsアプリに実行させる(/usr/bin/open)
        try await runTool("/usr/bin/open", [target.absoluteString])
    }

    static func listShortcutNames() async throws -> [String] {
        let output = try await runTool("/usr/bin/shortcuts", ["list"], captureOutput: true) ?? ""
        return output
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func percentEncoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }

    // MARK: - Spotify(Spotify.appをAppleScriptで制御)

    /// Spotify.appで `spotify:<kind>:<id>` のURIを再生する。
    /// アルバムもプレイリストも `play track` で再生できる(実機検証済み)。
    /// `tell application "Spotify"` は未起動なら起動する(再生には
    /// 起動が必要なのでここでは起動ガードを付けない)。
    /// 未インストール・コマンド失敗は NSAppleScript のエラー→PlaybackError.failed
    private static func playSpotify(_ entry: MediaEntry) async throws {
        // 本アプリ内プレイヤーとMusicアプリが再生中なら先に止める
        // (二重再生の防止。playAlbum/PlaylistPlayer.playと対称)
        PlaylistPlayer.stop()
        await stopMusicApp()
        let script = "tell application \"Spotify\" to play track \"spotify:\(entry.kind.rawValue):\(entry.id)\""
        try await runAppleScript(script, label: "playSpotify")
    }

    /// 子プロセスが応答しなくなった場合の打ち切り時間(秒)
    private static let toolTimeout: TimeInterval = 15

    /// terminate()を無視する子プロセスにSIGKILLを送るまでの猶予(秒)
    private static let killGracePeriod: TimeInterval = 2

    /// 外部プロセスを実行する。
    /// - 標準出力/標準エラーはプロセス終了を待たず別スレッドで排出する。
    ///   (terminationHandler 内だけで読むと、子が64KB超を出力した時点で
    ///   パイプバッファが満杯→子がwriteでブロック→終了しないデッドロックになる)
    /// - `toolTimeout` 秒で応答がなければ terminate して継続を解放する。
    @discardableResult
    static func runTool(_ toolPath: String, _ arguments: [String], captureOutput: Bool = false) async throws -> String? {
        logger.notice("run \(toolPath, privacy: .public) \(arguments.joined(separator: " "), privacy: .public)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: toolPath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        /// 継続の多重resume防止と、排出スレッドからの結果受け取り用
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var stdout = Data()
            var stderr = Data()
            var resumed = false
        }

        return try await withCheckedThrowingContinuation { continuation in
            let state = State()
            @Sendable func resumeOnce(with result: Result<String?, Error>) {
                state.lock.lock()
                defer { state.lock.unlock() }
                guard !state.resumed else { return }
                state.resumed = true
                continuation.resume(with: result)
            }

            // 排出は run() 前から開始する(パイプデッドロック防止)
            let drained = DispatchGroup()
            drained.enter()
            DispatchQueue.global().async {
                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                state.lock.lock(); state.stdout = data; state.lock.unlock()
                drained.leave()
            }
            drained.enter()
            DispatchQueue.global().async {
                let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                state.lock.lock(); state.stderr = data; state.lock.unlock()
                drained.leave()
            }

            process.terminationHandler = { proc in
                // EOFはプロセス終了直後に来るので、排出スレッドの完了を待ってから結果を読む
                drained.wait()
                let stdoutText = String(data: state.stdout, encoding: .utf8) ?? ""
                let stderrText = String(data: state.stderr, encoding: .utf8) ?? ""
                logger.notice("exit=\(proc.terminationStatus, privacy: .public) stdout='\(stdoutText, privacy: .public)' stderr='\(stderrText, privacy: .public)'")

                if proc.terminationReason == .exit && proc.terminationStatus == 0 {
                    resumeOnce(with: .success(captureOutput ? stdoutText : nil))
                } else {
                    resumeOnce(with: .failure(PlaybackError.failed(
                        (stdoutText + stderrText).isEmpty ? "exited \(proc.terminationStatus)" : (stdoutText + stderrText)
                    )))
                }
            }

            // タイムアウト: ハングした子プロセスを終了させ、継続を必ず一度だけ解放する
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.toolTimeout) {
                state.lock.lock(); let done = state.resumed; state.lock.unlock()
                guard !done else { return }
                logger.error("timeout(\(Self.toolTimeout, privacy: .public)s): terminating \(toolPath, privacy: .public)")
                process.terminate()
                // terminate()を無視する子へのエスカレーション。放置すると排出スレッドと
                // terminationHandler内のdrained.wait()が永久にリークする。
                DispatchQueue.global().asyncAfter(deadline: .now() + Self.killGracePeriod) {
                    if process.isRunning {
                        logger.error("still running after terminate(); SIGKILL pid=\(process.processIdentifier, privacy: .public)")
                        kill(process.processIdentifier, SIGKILL)
                    }
                }
                resumeOnce(with: .failure(PlaybackError.failed(String(localized: "\(toolPath) timed out."))))
            }

            do {
                try process.run()
            } catch {
                logger.error("spawn failed: \(error.localizedDescription, privacy: .public)")
                // spawn失敗時は誰も書き込まないので書き込み端を閉じ、排出スレッドをEOFで抜けさせる
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()
                resumeOnce(with: .failure(error))
            }
        }
    }
}
