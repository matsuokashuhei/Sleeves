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
    /// In-app SoundCloud HTML5 Widget player (`SoundCloudPlayer`).
    case soundcloud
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
    let trackURL: URL?

    init(
        source: NowPlayingSource,
        entryID: String?,
        albumTitle: String?,
        title: String,
        subtitle: String?,
        artworkURL: URL?,
        trackURL: URL? = nil
    ) {
        self.source = source
        self.entryID = entryID
        self.albumTitle = albumTitle
        self.title = title
        self.subtitle = subtitle
        self.artworkURL = artworkURL
        self.trackURL = trackURL
    }

    /// Builds a track model with trimmed title/subtitle and fallback values.
    static func make(
        source: NowPlayingSource,
        entryID: String?,
        albumTitle: String?,
        title: String?,
        subtitle: String?,
        fallbackArtist: String? = nil,
        artworkURL: URL?,
        trackURL: URL? = nil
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
            artworkURL: artworkURL,
            trackURL: trackURL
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
        case .appleMusicInApp, .soundcloud:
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

    /// Resolves a single unified state from the four playback sources with
    /// deterministic priority:
    /// 1. Playing: `inApp` -> `soundcloud` -> `musicApp` -> `spotify`
    /// 2. Paused:  `inApp` -> `soundcloud` -> `musicApp` -> `spotify`
    /// 3. Otherwise `.inactive`.
    static func resolveUnified(
        inApp: NowPlayingState,
        musicApp: NowPlayingState,
        spotify: NowPlayingState,
        soundcloud: NowPlayingState = .inactive
    ) -> NowPlayingState {
        let candidates = [inApp, soundcloud, musicApp, spotify]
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
    let trackURI: String?

    init(
        state: ExternalPlayerState,
        album: String?,
        trackTitle: String?,
        artist: String?,
        artworkURL: URL?,
        trackURI: String? = nil
    ) {
        self.state = state
        self.album = album
        self.trackTitle = trackTitle
        self.artist = artist
        self.artworkURL = artworkURL
        self.trackURI = trackURI
    }

    var isPlaying: Bool { state == .playing }

    /// Parses delimited AppleScript output:
    /// `<state><sep><album>[<sep><trackTitle>[<sep><artist>[<sep><artworkURL>[<sep><trackURI>]]]]`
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
        let trackURI = parts.count >= 6 ? NowPlayingTrack.normalizedNonEmpty(parts[5]) : nil

        return ExternalNowPlayingInfo(
            state: state,
            album: album,
            trackTitle: trackTitle,
            artist: artist,
            artworkURL: artworkURL,
            trackURI: trackURI
        )
    }
}

/// Primary deep-link / web URL and optional fallback URL for opening the
/// shelf's registered album, playlist, or track entry in its source service.
struct TrackOpenTargets: Equatable, Sendable {
    let primary: URL
    let fallback: URL?
}

/// Pure resolver that maps a `NowPlayingTrack`'s playback source and its
/// matched shelf `MediaEntry` into openable URLs for the registered album,
/// playlist, or track page in Apple Music, Spotify, and SoundCloud.
enum NowPlayingTrackOpenResolver {
    static func resolve(track: NowPlayingTrack, matchedEntry: MediaEntry) -> TrackOpenTargets? {
        switch track.source {
        case .appleMusicInApp, .musicApp:
            return resolveAppleMusic(matchedEntry: matchedEntry)
        case .spotify:
            return resolveSpotify(matchedEntry: matchedEntry)
        case .soundcloud:
            return resolveSoundCloud(matchedEntry: matchedEntry)
        }
    }

    private static func resolveAppleMusic(matchedEntry: MediaEntry) -> TrackOpenTargets? {
        guard let candidateURL = validAppleMusicCandidate(urlFromString(matchedEntry.url)) else {
            return nil
        }

        let scheme = candidateURL.scheme?.lowercased()
        if scheme == "music" {
            return TrackOpenTargets(primary: candidateURL, fallback: nil)
        }
        if (scheme == "http" || scheme == "https"),
           let host = candidateURL.host?.lowercased(),
           host == "music.apple.com" || host.hasSuffix(".music.apple.com"),
           var components = URLComponents(url: candidateURL, resolvingAgainstBaseURL: false) {
            components.scheme = "music"
            if let deepLink = components.url {
                return TrackOpenTargets(primary: deepLink, fallback: candidateURL)
            }
        }
        return TrackOpenTargets(primary: candidateURL, fallback: nil)
    }

    private static func resolveSpotify(matchedEntry: MediaEntry) -> TrackOpenTargets? {
        let trimmedID = matchedEntry.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = matchedEntry.kind.rawValue
        let entryDeepLink = trimmedID.isEmpty ? nil : URL(string: "spotify:\(kind):\(trimmedID)")
        let entryWebURL: URL? = validHTTPURL(urlFromString(matchedEntry.url))
            ?? (trimmedID.isEmpty ? nil : URL(string: "https://open.spotify.com/\(kind)/\(trimmedID)"))

        if let entryDeepLink {
            return TrackOpenTargets(primary: entryDeepLink, fallback: entryWebURL)
        }
        if let entryWebURL {
            return TrackOpenTargets(primary: entryWebURL, fallback: nil)
        }
        return nil
    }

    private static func resolveSoundCloud(matchedEntry: MediaEntry) -> TrackOpenTargets? {
        if let entryURL = validHTTPURL(urlFromString(matchedEntry.url)) {
            return TrackOpenTargets(primary: sanitizeSoundCloudURL(entryURL), fallback: nil)
        }
        if let canonical = SoundCloudPageParser.canonicalURL(fromID: matchedEntry.id),
           let canonicalURL = validHTTPURL(urlFromString(canonical)) {
            return TrackOpenTargets(primary: sanitizeSoundCloudURL(canonicalURL), fallback: nil)
        }
        return nil
    }

    /// Strips playback-context, autoplay, and tracking query parameters as well
    /// as fragments from SoundCloud URLs (`soundcloud.com` and subdomains),
    /// preserving only `secret_token` for private entries.
    static func sanitizeSoundCloudURL(_ url: URL) -> URL {
        guard let host = url.host?.lowercased(),
              host == "soundcloud.com" || host.hasSuffix(".soundcloud.com"),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        if let queryItems = components.queryItems {
            let preserved = queryItems.filter { item in
                item.name == "secret_token" && !(item.value?.isEmpty ?? true)
            }
            components.queryItems = preserved.isEmpty ? nil : preserved
        }
        components.fragment = nil
        return components.url ?? url
    }

    private static func urlFromString(_ raw: String) -> URL? {
        guard let trimmed = NowPlayingTrack.normalizedNonEmpty(raw) else { return nil }
        return URL(string: trimmed)
    }

    private static func validHTTPURL(_ url: URL?) -> URL? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    private static func validAppleMusicCandidate(_ url: URL?) -> URL? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "music" else {
            return nil
        }
        return url
    }
}

/// Pure formatting and popup-routing policy for `SoundCloudTrackWindow`.
/// Shared between the app target and `SleevesTests`.
enum SoundCloudTrackWindowPolicy {
    /// Formats the window title for a SoundCloud track viewer window.
    /// Returns `"\(trimmedTitle) — SoundCloud"` when non-empty, or `"SoundCloud"` otherwise.
    static func windowTitle(for title: String?) -> String {
        guard let trimmed = NowPlayingTrack.normalizedNonEmpty(title) else {
            return "SoundCloud"
        }
        return "\(trimmed) — SoundCloud"
    }

    /// Returns `true` when a `createWebViewWith` request should open a popup window
    /// (e.g., OAuth / JS `window.open` popups) rather than navigating in the main viewer.
    static func shouldOpenInPopup(url: URL?, hasExplicitWindowSize: Bool) -> Bool {
        if hasExplicitWindowSize {
            return true
        }
        guard let url else {
            return true
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about" {
            return true
        }
        guard let host = url.host?.lowercased() else {
            return true
        }
        let oauthExactHosts: Set<String> = [
            "accounts.google.com",
            "appleid.apple.com",
            "secure.soundcloud.com",
            "facebook.com",
            "twitter.com",
            "x.com",
        ]
        if oauthExactHosts.contains(host)
            || host.hasSuffix(".facebook.com")
            || host.hasSuffix(".twitter.com")
            || host.hasSuffix(".x.com")
            || host.hasPrefix("login.")
            || host.hasPrefix("auth.")
            || host.hasPrefix("oauth.")
            || host.hasPrefix("accounts.") {
            return true
        }
        if host == "soundcloud.com" || host.hasSuffix(".soundcloud.com") {
            let path = url.path.lowercased()
            if path.hasPrefix("/signin") || path.hasPrefix("/connect") || path.hasPrefix("/oauth") {
                return true
            }
        }
        return false
    }

    /// Resolves the URL to open in an external browser: prefers `webViewURL` only
    /// when its scheme is `http` or `https`, otherwise falls back to `fallbackURL`.
    static func externalBrowserURL(webViewURL: URL?, fallbackURL: URL?) -> URL? {
        if let webViewURL, isHTTPOrHTTPS(webViewURL) {
            return webViewURL
        }
        if let fallbackURL, isHTTPOrHTTPS(fallbackURL) {
            return fallbackURL
        }
        return nil
    }

    private static func isHTTPOrHTTPS(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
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

/// Result of starting playback via `PlaybackEngine.play(_:)`.
enum PlaybackStartOutcome: String, Equatable, Sendable {
    /// Requested track/album/playlist playback was initiated normally.
    case started
    /// Spotify free-tier paused ad (`spotify:ad:...`) was resumed instead of switching tracks.
    case spotifyAdResumed
}

/// Pure helper for building Spotify playback AppleScript.
///
/// On Spotify's free tier, `play track "<uri>"` is silently ignored while an
/// advertisement (`spotify:ad:...`) is paused to prevent ad skipping. Calling
/// `play` resumes the paused ad instead.
enum SpotifyPlaybackScript {
    static let adTrackIDPrefix = "spotify:ad:"
    static let adResumedResult = "ad-resumed"
    static let trackStartedResult = "track-started"

    static func makePlayScript(uri: String) -> String {
        let escapedURI = uri
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        tell application "Spotify"
            set currentTrackID to ""
            try
                set v to id of current track
                if v is not missing value then set currentTrackID to v as text
            end try
            if currentTrackID starts with "\(adTrackIDPrefix)" then
                play
                return "\(adResumedResult)"
            else
                play track "\(escapedURI)"
                return "\(trackStartedResult)"
            end if
        end tell
        """
    }

    static func parsePlayOutcome(_ scriptOutput: String?) -> PlaybackStartOutcome {
        let trimmed = scriptOutput?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == adResumedResult ? .spotifyAdResumed : .started
    }
}

/// Pure state-matching and transition policy for Spotify playback, including
/// free-tier ad playback where `album of current track` is empty (`nil`).
enum SpotifyPlaybackPolicy {
    struct StartResolution: Equatable, Sendable {
        let activeEntry: MediaEntry
        let shouldClearPending: Bool
        let shouldPrimeAlbumTitle: Bool
        let restoredPreviousSpotifyEntry: Bool
    }

    /// Determines whether a Spotify entry is currently playing based on observed
    /// playback state, reported album title, and Sleeves' active entry ID.
    static func isEntryPlayingNow(
        entry: MediaEntry,
        spotifyPlaying: Bool,
        currentAlbumTitle: String?,
        activeEntryID: String?
    ) -> Bool {
        guard entry.provider == .spotify, spotifyPlaying else {
            return false
        }
        switch entry.kind {
        case .album:
            return currentAlbumTitle == entry.title
                || (currentAlbumTitle == nil && activeEntryID == entry.id)
        case .playlist:
            return activeEntryID == entry.id
        case .track:
            return false
        }
    }

    /// Resolves `activeEntry`, pending state, and optimistic album-title priming
    /// after `PlaybackEngine.play(_:)` succeeds.
    static func resolveStart(
        requestedEntry: MediaEntry,
        previousActiveEntry: MediaEntry?,
        outcome: PlaybackStartOutcome
    ) -> StartResolution {
        switch outcome {
        case .started:
            return StartResolution(
                activeEntry: requestedEntry,
                shouldClearPending: false,
                shouldPrimeAlbumTitle: requestedEntry.provider == .spotify && requestedEntry.kind == .album,
                restoredPreviousSpotifyEntry: false
            )
        case .spotifyAdResumed:
            if let previous = previousActiveEntry, previous.provider == .spotify {
                return StartResolution(
                    activeEntry: previous,
                    shouldClearPending: true,
                    shouldPrimeAlbumTitle: false,
                    restoredPreviousSpotifyEntry: true
                )
            }
            return StartResolution(
                activeEntry: requestedEntry,
                shouldClearPending: false,
                shouldPrimeAlbumTitle: false,
                restoredPreviousSpotifyEntry: false
            )
        }
    }

    /// Returns `true` when Spotify reports a concrete non-empty album title that
    /// differs from the active Spotify album entry (and that entry is not pending
    /// playback confirmation). Clearing stale `activeEntry` prevents the previous
    /// album from lighting up again when an ad (`album == nil`) starts later.
    static func shouldClearActiveEntryForExternalAlbumChange(
        activeEntry: MediaEntry?,
        observedAlbumTitle: String?,
        pendingEntryID: String?
    ) -> Bool {
        guard let activeEntry,
              activeEntry.provider == .spotify,
              activeEntry.kind == .album,
              let observedAlbumTitle,
              !observedAlbumTitle.isEmpty,
              observedAlbumTitle != activeEntry.title,
              pendingEntryID != activeEntry.id
        else {
            return false
        }
        return true
    }
}
