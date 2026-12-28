import AppKit
import Foundation
import os

/// 再生エンジン。
///
/// - Apple Music(アルバム・プレイリスト): MusicKit `ApplicationMusicPlayer` で本アプリ内再生
/// - Spotify(アルバム・プレイリスト): `NSAppleScript` で Spotify.app を制御
/// - 外部再生の停止・状態監視: `NSAppleScript` で Music.app / Spotify.app を制御
enum PlaybackEngine {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Playback")

    enum PlaybackError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .failed(let detail):
                return String(localized: "Playback failed: \(detail)")
            }
        }
    }

    /// 種類に応じて再生する
    @discardableResult
    static func play(_ entry: MediaEntry) async throws -> PlaybackStartOutcome {
        logger.notice("play() start provider=\(entry.provider.rawValue, privacy: .public) kind=\(entry.kind.rawValue, privacy: .public) url=\(entry.url, privacy: .public)")
        let outcome: PlaybackStartOutcome
        switch entry.provider {
        case .appleMusic:
            try await PlaylistPlayer.play(entry)
            outcome = .started
        case .spotify:
            outcome = try await playSpotify(entry)
        case .soundcloud:
            try await SoundCloudPlayer.shared.play(entry)
            outcome = .started
        }
        logger.notice("play() requested OK outcome=\(outcome.rawValue, privacy: .public)")
        return outcome
    }

    private static let musicBundleID = "com.apple.Music"
    private static let spotifyBundleID = "com.spotify.client"

    /// `NSAppleScript` をメインスレッド外で直列実行する単一キュー。
    /// App Sandbox 下では `/usr/bin/osascript` 子プロセスからの AppleEvent 送信が
    /// `-10004` (`errAEPrivilegeError`) で拒否されるため自プロセス内で実行する。
    /// `NSAppleScript`（Carbon OSA コンポーネント）はスレッドセーフではないため
    /// 必ず単一の直列キュー上で実行し、明示タイムアウトでブロッキングを防ぐ。
    private static let appleScriptQueue = DispatchQueue(label: "com.cacheandbuffer.Sleeves.applescript")

    private static let spotifyLaunchReadyTimeout: TimeInterval = 12
    private static let spotifyLaunchPollIntervalNanoseconds: UInt64 = 500_000_000
    private static let spotifyReadyProbeTimeoutSeconds = 3

    private struct AppleScriptFailure: Error {
        let code: Int?
        let detail: String

        var playbackError: PlaybackError {
            .failed(detail)
        }
    }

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
        case -1712:
            return "AppleEvent timed out (errAETimeout)"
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

    /// 自プロセス内で `NSAppleScript` を明示タイムアウト付きで単一直列キュー上で実行する。
    /// `pollKey` を指定すると、同一エラー番号の連続ログ出力を抑制しつつ初回・変化時に必ず記録する。
    @discardableResult
    private static func executeAppleScript(
        _ source: String,
        label: String,
        pollKey: String? = nil,
        timeoutSeconds: Int = AppleScriptTimeoutWrapper.defaultControlTimeoutSeconds,
        logFailure: Bool = true
    ) async throws -> String? {
        let wrappedSource = AppleScriptTimeoutWrapper.wrap(source, timeoutSeconds: timeoutSeconds)
        return try await withCheckedThrowingContinuation { continuation in
            appleScriptQueue.async {
                guard let appleScript = NSAppleScript(source: wrappedSource) else {
                    let message = "Failed to initialize NSAppleScript"
                    if logFailure {
                        Self.recordAppleScriptError(pollKey: pollKey, label: label, errorNumber: nil, errorMessage: message)
                    }
                    continuation.resume(throwing: AppleScriptFailure(code: nil, detail: "\(label): \(message)"))
                    return
                }
                var errorInfo: NSDictionary?
                let descriptor = appleScript.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let errorNumber = errorInfo[NSAppleScript.errorNumber] as? Int
                    let errorMessage = (errorInfo[NSAppleScript.errorMessage] as? String)
                        ?? (errorInfo[NSAppleScript.errorBriefMessage] as? String)
                        ?? String(describing: errorInfo)
                    if logFailure {
                        Self.recordAppleScriptError(
                            pollKey: pollKey,
                            label: label,
                            errorNumber: errorNumber,
                            errorMessage: errorMessage
                        )
                    }
                    let codeText = errorNumber.map(String.init) ?? "unknown"
                    let hint = Self.appleScriptErrorHint(for: errorNumber)
                    continuation.resume(
                        throwing: AppleScriptFailure(
                            code: errorNumber,
                            detail: "\(hint) (code \(codeText)): \(errorMessage)"
                        )
                    )
                    return
                }
                Self.clearPollError(for: pollKey, label: label)
                continuation.resume(returning: descriptor.stringValue)
            }
        }
    }

    @discardableResult
    private static func runAppleScript(
        _ source: String,
        label: String,
        pollKey: String? = nil,
        timeoutSeconds: Int = AppleScriptTimeoutWrapper.defaultControlTimeoutSeconds,
        logFailure: Bool = true
    ) async throws -> String? {
        do {
            return try await executeAppleScript(
                source,
                label: label,
                pollKey: pollKey,
                timeoutSeconds: timeoutSeconds,
                logFailure: logFailure
            )
        } catch let failure as AppleScriptFailure {
            throw failure.playbackError
        }
    }

    /// 停止
    static func stop(_ entry: MediaEntry) async throws {
        logger.notice("stop() provider=\(entry.provider.rawValue, privacy: .public) kind=\(entry.kind.rawValue, privacy: .public)")
        switch entry.provider {
        case .appleMusic:
            PlaylistPlayer.stop()
        case .spotify:
            guard isApplicationRunning(bundleIdentifier: spotifyBundleID) else {
                logger.notice("stop(): Spotify.app is not running; skipping")
                return
            }
            try await runAppleScript(Self.stopSpotifyScript, label: "stopSpotify")
        case .soundcloud:
            await SoundCloudPlayer.shared.stop()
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
        guard let out = try? await runAppleScript(
            script,
            label: "nowPlayingInfo",
            pollKey: "musicNowPlaying",
            timeoutSeconds: AppleScriptTimeoutWrapper.defaultPollTimeoutSeconds
        ) else {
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
                set tid to ""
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
                try
                    set v to id of current track
                    if v is not missing value then set tid to v as text
                end try
                return s & sep & a & sep & t & sep & ar & sep & u & sep & tid
            end tell
        else
            return "stopped" & sep & sep & sep & sep & sep
        end if
        """
        guard let out = try? await runAppleScript(
            script,
            label: "spotifyNowPlayingInfo",
            pollKey: "spotifyNowPlaying",
            timeoutSeconds: AppleScriptTimeoutWrapper.defaultPollTimeoutSeconds
        ) else {
            return nil
        }
        return ExternalNowPlayingInfo.parse(delimitedOutput: out, separator: ExternalNowPlayingInfo.unitSeparator)
    }

    // MARK: - Spotify(Spotify.appをAppleScriptで制御)

    /// 未起動の Spotify.app をバックグラウンド起動し、AppleEvent に応答可能になるまで待機する。
    /// 起動直後に `play track` を送ると応答せず AppleScript がタイムアウトする事象を防ぐ。
    private static func launchSpotifyAndWaitUntilReady() async throws {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: spotifyBundleID) else {
            logger.error("playSpotify: Spotify.app is not installed (bundleID=\(spotifyBundleID, privacy: .public))")
            throw PlaybackError.failed("Spotify app is not installed.")
        }

        logger.notice("playSpotify: launching Spotify.app url=\(appURL.path, privacy: .public)")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        do {
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            logger.notice("playSpotify: openApplication returned OK; waiting for AppleEvent readiness")
        } catch {
            logger.error("playSpotify: failed to launch Spotify.app error=\(error.localizedDescription, privacy: .public)")
            throw PlaybackError.failed("Failed to launch Spotify: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(spotifyLaunchReadyTimeout)
        let probeScript = """
        if application "Spotify" is running then
            tell application "Spotify" to get player state as text
        else
            error "Spotify not running"
        end if
        """
        var attempt = 0
        while true {
            attempt += 1
            do {
                let state = try await executeAppleScript(
                    probeScript,
                    label: "spotifyReadyProbe",
                    timeoutSeconds: spotifyReadyProbeTimeoutSeconds,
                    logFailure: false
                )
                logger.notice("playSpotify: Spotify.app ready after attempt=\(attempt, privacy: .public) state=\(state ?? "(nil)", privacy: .public)")
                return
            } catch let failure as AppleScriptFailure {
                let codeText = failure.code.map(String.init) ?? "unknown"
                if AppleScriptTimeoutWrapper.isNonTransientError(failure.code) {
                    logger.error("playSpotify: non-transient AppleScript error during readiness probe attempt=\(attempt, privacy: .public) code=\(codeText, privacy: .public) detail=\(failure.detail, privacy: .public)")
                    throw failure.playbackError
                }
                if Date() >= deadline {
                    logger.error("playSpotify: Spotify.app readiness timed out after \(spotifyLaunchReadyTimeout, privacy: .public)s attempts=\(attempt, privacy: .public) lastCode=\(codeText, privacy: .public) lastError=\(failure.detail, privacy: .public)")
                    throw PlaybackError.failed("Spotify did not become ready in time.")
                }
                logger.debug("playSpotify: Spotify.app not ready yet attempt=\(attempt, privacy: .public) code=\(codeText, privacy: .public); retrying in 0.5s")
                try await Task.sleep(nanoseconds: spotifyLaunchPollIntervalNanoseconds)
            }
        }
    }

    /// Spotify.appで `spotify:<kind>:<id>` のURIを再生する。
    /// アルバムもプレイリストも `play track` で再生できる(実機検証済み)。
    /// ただし無料プランで広告 (`spotify:ad:...`) が一時停止中の場合は `play track` が
    /// 広告スキップ防止のためサイレント無視されるため、`play` で広告を再開する。
    /// 未起動時は `NSWorkspace` で起動し AppleEvent 準備完了を待ってから再生スクリプトを送る。
    /// 未インストール・起動タイムアウト・コマンド失敗は `PlaybackError.failed`。
    private static func playSpotify(_ entry: MediaEntry) async throws -> PlaybackStartOutcome {
        // 本アプリ内プレイヤー(Apple Music / SoundCloud)とMusicアプリが再生中なら先に止める
        // (二重再生の防止。PlaylistPlayer.playと対称)
        PlaylistPlayer.stop()
        await SoundCloudPlayer.shared.stop()
        await stopMusicApp()
        if !isApplicationRunning(bundleIdentifier: spotifyBundleID) {
            try await launchSpotifyAndWaitUntilReady()
        }
        let uri = "spotify:\(entry.kind.rawValue):\(entry.id)"
        let script = SpotifyPlaybackScript.makePlayScript(uri: uri)
        let result = try await runAppleScript(
            script,
            label: "playSpotify",
            timeoutSeconds: AppleScriptTimeoutWrapper.defaultControlTimeoutSeconds
        )
        let outcome = SpotifyPlaybackScript.parsePlayOutcome(result)
        logger.notice("playSpotify: result=\(result ?? "(nil)", privacy: .public) outcome=\(outcome.rawValue, privacy: .public) uri=\(uri, privacy: .public)")
        return outcome
    }
}
