//
//  InAppPlaybackModel.swift
//  Sleeves
//
//  Unified domain model, external player output parsing, entry matching,
//  and pure state resolution for Apple Music (in-app albums & playlists,
//  external Music.app) and Spotify playback. Shared between the app target
//  and SleevesTests.
//

import Foundation
import MusicKit

/// Playback source driving the floating Now Playing pill.
enum NowPlayingSource: String, Equatable, Sendable {
    /// In-app MusicKit `ApplicationMusicPlayer` (Apple Music albums & playlists).
    case appleMusicInApp
    /// External `Music.app` (monitored and controlled via AppleScript).
    case musicApp
    /// External `Spotify.app` (monitored and controlled via AppleScript).
    case spotify
}

/// Metadata for the currently active track across all supported playback sources.
struct NowPlayingTrack: Equatable, Sendable {
    let source: NowPlayingSource
    let entryID: String?
    let albumTitle: String?
    let title: String
    let subtitle: String?
    let artworkURL: URL?

    /// Builds a track model with trimmed title/subtitle and fallback values.
    static func make(
        source: NowPlayingSource,
        entryID: String?,
        albumTitle: String?,
        title: String?,
        subtitle: String?,
        fallbackArtist: String? = nil,
        artworkURL: URL?
    ) -> NowPlayingTrack? {
        let normalizedAlbum = normalizedNonEmpty(albumTitle)
        guard let resolvedTitle = normalizedNonEmpty(title) ?? normalizedAlbum else {
            return nil
        }
        let resolvedSubtitle = normalizedNonEmpty(subtitle) ?? normalizedNonEmpty(fallbackArtist)
        return NowPlayingTrack(
            source: source,
            entryID: entryID,
            albumTitle: normalizedAlbum,
            title: resolvedTitle,
            subtitle: resolvedSubtitle,
            artworkURL: artworkURL
        )
    }

    /// Finds the shelf entry corresponding to this track.
    /// 1. If `entryID != nil`, matches strictly by `id`.
    /// 2. Else if `albumTitle != nil`, matches by `title == albumTitle` and
    ///    provider/kind corresponding to `source`.
    func matchingEntry(in entries: [MediaEntry]) -> MediaEntry? {
        if let entryID {
            return entries.first(where: { $0.id == entryID })
        }
        guard let albumTitle, !albumTitle.isEmpty else {
            return nil
        }
        switch source {
        case .musicApp:
            return entries.first(where: {
                $0.provider == .appleMusic && $0.kind == .album && $0.title == albumTitle
            })
        case .spotify:
            return entries.first(where: {
                $0.provider == .spotify && $0.kind == .album && $0.title == albumTitle
            })
        case .appleMusicInApp:
            return nil
        }
    }

    static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}

/// Unified playback state across Apple Music (in-app & Music.app) and Spotify.
enum NowPlayingState: Equatable, Sendable {
    case inactive
    case playing(NowPlayingTrack)
    case paused(NowPlayingTrack)

    var track: NowPlayingTrack? {
        switch self {
        case .inactive:
            return nil
        case .playing(let track), .paused(let track):
            return track
        }
    }

    var isPlaying: Bool {
        if case .playing = self { return true }
        return false
    }

    var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    /// Resolves MusicKit's playbackStatus into a `NowPlayingState`.
    static func resolveInApp(
        playbackStatus: MusicPlayer.PlaybackStatus,
        activeEntryID: String?,
        track: NowPlayingTrack?
    ) -> NowPlayingState {
        guard let track, track.source == .appleMusicInApp else {
            return .inactive
        }
        if let activeEntryID, track.entryID != activeEntryID {
            return .inactive
        }
        switch playbackStatus {
        case .playing:
            return .playing(track)
        case .paused:
            guard activeEntryID != nil else { return .inactive }
            return .paused(track)
        case .stopped, .interrupted, .seekingForward, .seekingBackward:
            return .inactive
        @unknown default:
            return .inactive
        }
    }

    /// Resolves a single unified state from the three playback sources with
    /// deterministic priority:
    /// 1. Playing: `inApp` -> `musicApp` -> `spotify`
    /// 2. Paused:  `inApp` -> `musicApp` -> `spotify`
    /// 3. Otherwise `.inactive`.
    static func resolveUnified(
        inApp: NowPlayingState,
        musicApp: NowPlayingState,
        spotify: NowPlayingState
    ) -> NowPlayingState {
        let candidates = [inApp, musicApp, spotify]
        if let playing = candidates.first(where: { $0.isPlaying }) {
            return playing
        }
        if let paused = candidates.first(where: { $0.isPaused }) {
            return paused
        }
        return .inactive
    }
}

/// Transport state reported by an external player (Music.app / Spotify.app).
enum ExternalPlayerState: String, Equatable, Sendable {
    case playing
    case paused
    case stopped
}

/// Parsed metadata snapshot from Music.app or Spotify.app AppleScript output.
struct ExternalNowPlayingInfo: Equatable, Sendable {
    static let unitSeparator = "\u{1F}"

    let state: ExternalPlayerState
    let album: String?
    let trackTitle: String?
    let artist: String?
    let artworkURL: URL?

    var isPlaying: Bool { state == .playing }

    /// Parses delimited AppleScript output:
    /// `<state><sep><album>[<sep><trackTitle>[<sep><artist>[<sep><artworkURL>]]]`
    static func parse(
        delimitedOutput: String,
        separator: String = ExternalNowPlayingInfo.unitSeparator
    ) -> ExternalNowPlayingInfo? {
        let trimmed = delimitedOutput.trimmingCharacters(in: .newlines)
        let parts = trimmed.components(separatedBy: separator)
        guard parts.count >= 2 else { return nil }

        let rawState = parts[0]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let state = ExternalPlayerState(rawValue: rawState) else {
            return nil
        }

        let album = NowPlayingTrack.normalizedNonEmpty(parts[1])
        let trackTitle = parts.count >= 3 ? NowPlayingTrack.normalizedNonEmpty(parts[2]) : nil
        let artist = parts.count >= 4 ? NowPlayingTrack.normalizedNonEmpty(parts[3]) : nil
        let artworkURL: URL?
        if parts.count >= 5,
           let rawURL = NowPlayingTrack.normalizedNonEmpty(parts[4]),
           let parsedURL = URL(string: rawURL),
           let scheme = parsedURL.scheme,
           !scheme.isEmpty {
            artworkURL = parsedURL
        } else {
            artworkURL = nil
        }

        return ExternalNowPlayingInfo(
            state: state,
            album: album,
            trackTitle: trackTitle,
            artist: artist,
            artworkURL: artworkURL
        )
    }
}

/// Pure helper for wrapping AppleScript source with an explicit `with timeout`
/// block so unresponsive external players never block for AppleScript's
/// default 120-second timeout.
enum AppleScriptTimeoutWrapper {
    static let defaultControlTimeoutSeconds = 10
    static let defaultPollTimeoutSeconds = 4

    static func wrap(_ source: String, timeoutSeconds: Int) -> String {
        let clamped = max(1, timeoutSeconds)
        return """
        with timeout of \(clamped) seconds
        \(source)
        end timeout
        """
    }

    /// Returns `true` for AppleScript errors that will not resolve by retrying
    /// (TCC Automation permission denied `-1743`, App Sandbox privilege error `-10004`).
    static func isNonTransientError(_ errorNumber: Int?) -> Bool {
        switch errorNumber {
        case -1743, -10004:
            return true
        default:
            return false
        }
    }
}
