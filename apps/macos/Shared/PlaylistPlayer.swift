import Foundation
import MusicKit
import os

/// Apple Music のアルバムおよびプレイリストを本アプリ内のプレイヤー
/// (MusicKit ApplicationMusicPlayer)で再生する。
///
/// 音声は本アプリプロセスから出るため、Musicアプリの画面は関与しない
/// (Now PlayingはControl Centerと本アプリ内のピルに表示される)。
enum PlaylistPlayer {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "InAppPlayer")

    static func play(_ entry: MediaEntry) async throws {
        logger.notice("play() start kind=\(entry.kind.rawValue, privacy: .public) id=\(entry.id, privacy: .public) authStatus=\(MusicAuthorization.currentStatus.rawValue, privacy: .public)")

        // Musicアプリ・Spotify・SoundCloudが再生中なら先に止める(二重再生の防止)
        await SoundCloudPlayer.shared.stop()
        await PlaybackEngine.stopMusicApp()
        await PlaybackEngine.stopSpotifyApp()

        do {
            try await MediaCatalogClient.ensureAuthorized()

            let player = ApplicationMusicPlayer.shared
            switch entry.kind {
            case .album:
                let request = MusicCatalogResourceRequest<Album>(matching: \.id, equalTo: MusicItemID(entry.id))
                let response = try await request.response()
                logger.notice("album catalog response count=\(response.items.count, privacy: .public)")
                guard let album = response.items.first else {
                    throw PlaybackEngine.PlaybackError.failed(String(localized: "Album not found: \(entry.title)"))
                }
                player.queue = ApplicationMusicPlayer.Queue(for: [album])
            case .playlist:
                let request = MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: MusicItemID(entry.id))
                let response = try await request.response()
                logger.notice("playlist catalog response count=\(response.items.count, privacy: .public)")
                guard let playlist = response.items.first else {
                    throw PlaybackEngine.PlaybackError.failed(String(localized: "Playlist not found: \(entry.title)"))
                }
                player.queue = ApplicationMusicPlayer.Queue(for: [playlist])
            case .track:
                throw PlaybackEngine.PlaybackError.failed(String(localized: "Single tracks are not supported for Apple Music playback."))
            }

            logger.notice("queue set, calling play()...")
            try await player.play()
            logger.notice("play() returned OK kind=\(entry.kind.rawValue, privacy: .public) id=\(entry.id, privacy: .public)")
        } catch {
            logger.error("play() failed kind=\(entry.kind.rawValue, privacy: .public) id=\(entry.id, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            throw error
        }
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
