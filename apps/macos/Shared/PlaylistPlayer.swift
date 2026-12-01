import Foundation
import MusicKit
import os

/// プレイリストを本アプリ内のプレイヤー(MusicKit ApplicationMusicPlayer)で再生する。
///
/// 「音楽を再生」ショートカットはプレイリストURLを解決できない(実測済み)ため、
/// プレイリストの再生だけこの経路を使う。音声は本アプリプロセスから出るため、
/// Musicアプリの画面は関与しない(Now PlayingはControl Centerに表示される)。
enum PlaylistPlayer {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Playlist")

    static func play(_ entry: MediaEntry) async throws {
        logger.notice("play() start id=\(entry.id, privacy: .public) authStatus=\(MusicAuthorization.currentStatus.rawValue, privacy: .public)")

        // MusicアプリとSpotifyが再生中なら先に止める(二重再生の防止)
        await PlaybackEngine.stopMusicApp()
        await PlaybackEngine.stopSpotifyApp()

        try await MediaCatalogClient.ensureAuthorized()

        let request = MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: MusicItemID(entry.id))
        let response = try await request.response()
        logger.notice("catalog response count=\(response.items.count, privacy: .public)")
        guard let playlist = response.items.first else {
            throw PlaybackEngine.PlaybackError.failed(String(localized: "Playlist not found: \(entry.title)"))
        }

        let player = ApplicationMusicPlayer.shared
        player.queue = ApplicationMusicPlayer.Queue(for: [playlist])
        logger.notice("queue set, calling play()...")
        try await player.play()
        logger.notice("play() returned OK")
    }

    static func stop() {
        logger.notice("stop()")
        ApplicationMusicPlayer.shared.stop()
    }

    static func pause() {
        logger.notice("pause()")
        ApplicationMusicPlayer.shared.pause()
    }

    static func resume() async throws {
        logger.notice("resume() start")
        do {
            try await ApplicationMusicPlayer.shared.play()
            logger.notice("resume() returned OK")
        } catch {
            logger.error("resume() failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    static func skipToNext() async throws {
        logger.notice("skipToNext() start")
        do {
            try await ApplicationMusicPlayer.shared.skipToNextEntry()
            logger.notice("skipToNext() returned OK")
        } catch {
            logger.error("skipToNext() failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    static func skipToPrevious() async throws {
        let player = ApplicationMusicPlayer.shared
        let elapsed = player.playbackTime
        logger.notice("skipToPrevious() start playbackTime=\(elapsed, privacy: .public)")
        if elapsed > 3 {
            player.restartCurrentEntry()
            logger.notice("skipToPrevious() restarted current entry")
        } else {
            do {
                try await player.skipToPreviousEntry()
                logger.notice("skipToPrevious() skipped to previous entry OK")
            } catch {
                logger.error("skipToPrevious() failed: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
    }
}
