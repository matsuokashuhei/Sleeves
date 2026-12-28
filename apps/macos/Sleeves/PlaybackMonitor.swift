//
//  PlaybackMonitor.swift
//  Sleeves
//
//  Created by Shuhei Matsuoka on 2026/10/18.
//

import Foundation
import AppKit
import Combine
import MusicKit
import os

/// 本アプリ内プレイヤー(Apple Music アルバム/プレイリスト)・外部Musicアプリ・Spotify.appの
/// 再生状態を監視し、どのエントリが再生中かおよび統合Now Playing状態を追跡する。
@MainActor
final class PlaybackMonitor: ObservableObject {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Monitor")

    static let shared = PlaybackMonitor()

    /// Musicアプリ側の再生状態
    @Published private(set) var musicAppPlaying = false
    /// 本アプリ内プレイヤー(ApplicationMusicPlayer)の再生状態
    @Published private(set) var inAppPlaying = false
    /// 全再生ソース(Apple Musicプレイリスト/アルバム、Spotify)の統合Now Playing状態
    @Published private(set) var nowPlayingState: NowPlayingState = .inactive
    /// ApplicationMusicPlayer 再生中トラックの MusicKit.Artwork
    /// (`musicKit://artwork/transient/...` は AsyncImage で取得できないため ArtworkImage で直接描画する)
    @Published private(set) var currentInAppArtwork: MusicKit.Artwork?
    /// Spotify.app側の再生状態
    @Published private(set) var spotifyPlaying = false
    /// SoundCloud Widget プレイヤーの再生状態
    @Published private(set) var soundcloudPlaying = false
    /// Musicアプリで再生中のアルバム名
    @Published private(set) var currentAlbumTitle: String?
    /// Spotify.appで再生中のアルバム名(`album of current track`)
    @Published private(set) var currentSpotifyAlbumTitle: String?
    /// 自分が最後に鳴らしたエントリのID(in-app Apple Music / Spotifyプレイリスト表示用)
    @Published private(set) var activeEntryID: String?
    /// 再生を要求したが、実際の再生開始がまだ観測できていないエントリのID。
    /// 要求してから再生が始まるまでの間も停止アイコンを表示するために使う。
    @Published private(set) var pendingEntryID: String?
    /// 自分が最後に鳴らしたエントリ本体(ソース判別・stale in-app状態抑止用)
    private var activeEntry: MediaEntry?
    /// pending中のエントリ(再生開始の確認にkind/titleが必要)
    private var pendingEntry: MediaEntry?
    /// 再生要求を出した時刻(pendingのタイムアウト用)
    private var pendingSince: Date?
    /// 再生開始を確認するまでの待機上限(秒)。
    /// これを超えても再生が観測できなければ要求は失敗したとみなす
    private static let pendingTimeout: TimeInterval = 30

    private var inAppState: NowPlayingState = .inactive
    private var musicAppState: NowPlayingState = .inactive
    private var spotifyState: NowPlayingState = .inactive
    private var soundcloudState: NowPlayingState = .inactive
    /// SpotifyはAppleScriptにstopがなくpauseのみのため、ユーザー操作で停止・切替した直後の
    /// `.paused` ポーリング結果でピルが復活しないよう抑止するフラグ。
    private var spotifyPausedDismissed = false

    private var pollTask: Task<Void, Never>?
    /// ポーリングを要求しているシェルフウィンドウの数
    /// (.onAppear→+1/.onDisappear→-1。複数ウィンドウで共有するため
    ///  片方が閉じても他方が表示中ならポーリングを継続する)
    private var pollingClients = 0
    /// 表示中のビューがポーリングを要求しているか。
    /// アプリが隠れている間はポーリングを止め、unhide時にこれがtrueなら再開する。
    private var wantsPolling = false
    /// 再生/停止の切り替え中フラグ(ダブルタップなどの再入防止)
    private var isToggling = false
    private var visibilityObservers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        // NSApp.hide(nil)はビューの.onDisappearを発火させない。
        // そのままだと非表示中も2秒おきにAppleScriptを実行し続けるため、
        // アプリのhide/unhideにポーリングを連動させる。
        // (隠蔽中に全ウィンドウが閉じられても、.onDisappear→stopPollingで
        //  pollingClientsが0になりwantsPolling=falseになるためunhideで再開しない)
        visibilityObservers = [
            NotificationCenter.default.addObserver(
                forName: NSApplication.didHideNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.pauseForHide() }
            },
            NotificationCenter.default.addObserver(
                forName: NSApplication.didUnhideNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeForUnhide() }
            },
        ]

        // ApplicationMusicPlayer の状態変化・曲送りを2秒ポーリングを待たずに即時反映する
        let player = ApplicationMusicPlayer.shared
        player.state.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncInAppPlaybackState()
            }
            .store(in: &cancellables)
        player.queue.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncInAppPlaybackState()
            }
            .store(in: &cancellables)

        // SoundCloudPlayer の状態変化・曲送りを2秒ポーリングを待たずに即時反映する
        SoundCloudPlayer.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncSoundCloudPlaybackState()
            }
            .store(in: &cancellables)
    }

    var isPlaying: Bool { musicAppPlaying || inAppPlaying || spotifyPlaying || soundcloudPlaying }

    /// このエントリが「再生中」かどうか。
    /// 再生要求から実際の再生開始を観測できるまで数秒かかるため、
    /// 要求中(pending)のエントリも再生中として扱う。
    func isCurrent(_ entry: MediaEntry) -> Bool {
        if pendingEntryID == entry.id { return true }
        return isPlayingNow(entry)
    }

    /// 実際の再生状態として観測されているか(pendingの要求は含めない)
    private func isPlayingNow(_ entry: MediaEntry) -> Bool {
        switch entry.provider {
        case .appleMusic:
            switch entry.kind {
            case .album:
                return (inAppPlaying && activeEntryID == entry.id)
                    || (musicAppPlaying && currentAlbumTitle == entry.title)
            case .playlist:
                return inAppPlaying && activeEntryID == entry.id
            case .track:
                return false
            }
        case .spotify:
            return SpotifyPlaybackPolicy.isEntryPlayingNow(
                entry: entry,
                spotifyPlaying: spotifyPlaying,
                currentAlbumTitle: currentSpotifyAlbumTitle,
                activeEntryID: activeEntryID
            )
        case .soundcloud:
            return soundcloudPlaying && activeEntryID == entry.id
        }
    }

    private var openVisibleEntries: [MediaEntry] {
        let manager = ShelfManager.shared
        return manager.openShelfIDs.flatMap {
            manager.store(for: $0).paddedSlots().compactMap { $0 }
        }
    }

    private func clearPending() {
        pendingEntry = nil
        pendingEntryID = nil
        pendingSince = nil
    }

    func start() {
        pollingClients += 1
        wantsPolling = true
        startPollingIfNeeded()
    }

    private func startPollingIfNeeded() {
        guard pollTask == nil else { return }
        // アプリが隠れている間は回さない(didUnhideNotificationで再開する)
        guard !NSApp.isHidden else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func stopPolling() {
        pollingClients = max(0, pollingClients - 1)
        guard pollingClients == 0 else { return }
        wantsPolling = false
        pollTask?.cancel()
        pollTask = nil
    }

    private func pauseForHide() {
        Self.logger.notice("app hidden; pausing playback polling")
        pollTask?.cancel()
        pollTask = nil
    }

    private func resumeForUnhide() {
        guard wantsPolling, pollTask == nil else { return }
        Self.logger.notice("app unhidden; resuming playback polling")
        startPollingIfNeeded()
    }

    func refresh() async {
        let info = await PlaybackEngine.nowPlayingInfo()
        // 変化がないときは@Publishedへの代入を避ける
        // (2秒おきの無変更publishで全セルが再描画されるのを防ぐ)
        let newMusicAppPlaying = info?.isPlaying ?? false
        if musicAppPlaying != newMusicAppPlaying { musicAppPlaying = newMusicAppPlaying }
        if currentAlbumTitle != info?.album { currentAlbumTitle = info?.album }

        // Spotifyは「開いているシェルフのいずれかにspotifyエントリが
        // 1つでも登録されている」場合だけポーリングする(Spotify不使用の
        // ユーザーに毎2秒AppleScriptを実行させないためのゲート)。
        // ゲート不成立の間はspotifyPlaying=falseを維持する
        let sinfo: ExternalNowPlayingInfo?
        if ShelfManager.shared.anyOpenShelfHasSpotify {
            sinfo = await PlaybackEngine.spotifyNowPlayingInfo()
            let newSpotifyPlaying = sinfo?.isPlaying ?? false
            if spotifyPlaying != newSpotifyPlaying { spotifyPlaying = newSpotifyPlaying }
            if currentSpotifyAlbumTitle != sinfo?.album { currentSpotifyAlbumTitle = sinfo?.album }
        } else {
            sinfo = nil
            if spotifyPlaying { spotifyPlaying = false }
            if currentSpotifyAlbumTitle != nil { currentSpotifyAlbumTitle = nil }
        }

        // Spotify側で外部操作により別アルバムへ切り替わっていたら古い activeEntry を
        // クリアし、その後の広告 (album == nil) で旧アルバムが誤再点灯するのを防ぐ
        if SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange(
            activeEntry: activeEntry,
            observedAlbumTitle: sinfo?.album,
            pendingEntryID: pendingEntryID
        ) {
            Self.logger.notice(
                "Spotify switched externally to album '\(sinfo?.album ?? "", privacy: .public)'; clearing stale activeEntry='\(self.activeEntry?.title ?? "", privacy: .public)'"
            )
            activeEntry = nil
            activeEntryID = nil
        }

        let visibleEntries = openVisibleEntries
        musicAppState = buildMusicAppState(from: info, visibleEntries: visibleEntries)
        spotifyState = buildSpotifyState(from: sinfo, visibleEntries: visibleEntries)
        syncInAppPlaybackState()
        syncSoundCloudPlaybackState()

        // 一時停止中(.paused)の間はピルを残すため activeEntryID / activeEntry を維持する
        if !isPlaying, !nowPlayingState.isPaused, activeEntryID != nil, activeEntryID != pendingEntryID {
            activeEntryID = nil
            activeEntry = nil
            musicAppState = buildMusicAppState(from: info, visibleEntries: visibleEntries)
            spotifyState = buildSpotifyState(from: sinfo, visibleEntries: visibleEntries)
            syncInAppPlaybackState()
            syncSoundCloudPlaybackState()
        }

        // pending中のエントリが実際に鳴り始めたか確認する。
        // 鳴らないままタイムアウトしたら諦める(無音失敗で
        // 停止アイコンが残り続けないようにする)
        if let pending = pendingEntry {
            if isPlayingNow(pending) {
                Self.logger.notice("pending playback confirmed for '\(pending.title, privacy: .public)'")
                clearPending()
            } else if let since = pendingSince,
                      Date().timeIntervalSince(since) > Self.pendingTimeout {
                Self.logger.notice("pending playback timed out for '\(pending.title, privacy: .public)'")
                clearPending()
            }
        }
    }

    private func buildMusicAppState(
        from info: ExternalNowPlayingInfo?,
        visibleEntries: [MediaEntry]
    ) -> NowPlayingState {
        guard let info, info.state == .playing || info.state == .paused else {
            return .inactive
        }

        guard let track = NowPlayingTrack.make(
            source: .musicApp,
            entryID: nil,
            albumTitle: info.album,
            title: info.trackTitle ?? info.album,
            subtitle: info.artist,
            artworkURL: nil
        ) else {
            return .inactive
        }

        switch info.state {
        case .playing:
            return .playing(track)
        case .paused:
            if track.matchingEntry(in: visibleEntries) != nil {
                return .paused(track)
            }
            return .inactive
        case .stopped:
            return .inactive
        }
    }

    private func buildSpotifyState(
        from info: ExternalNowPlayingInfo?,
        visibleEntries: [MediaEntry]
    ) -> NowPlayingState {
        guard let info else {
            return .inactive
        }
        switch info.state {
        case .playing:
            spotifyPausedDismissed = false
        case .stopped:
            spotifyPausedDismissed = false
            return .inactive
        case .paused:
            if spotifyPausedDismissed {
                return .inactive
            }
        }

        let matchingActiveID: String?
        if let active = activeEntry, active.provider == .spotify {
            if active.kind == .playlist || info.album == nil || info.album == active.title {
                matchingActiveID = active.id
            } else {
                matchingActiveID = nil
            }
        } else {
            matchingActiveID = nil
        }

        let trackURL: URL?
        if let rawURI = info.trackURI,
           !rawURI.lowercased().hasPrefix(SpotifyPlaybackScript.adTrackIDPrefix),
           let parsedURL = URL(string: rawURI),
           let scheme = parsedURL.scheme,
           !scheme.isEmpty {
            trackURL = parsedURL
        } else {
            trackURL = nil
        }

        guard let track = NowPlayingTrack.make(
            source: .spotify,
            entryID: matchingActiveID,
            albumTitle: info.album,
            title: info.trackTitle ?? info.album,
            subtitle: info.artist,
            artworkURL: info.artworkURL,
            trackURL: trackURL
        ) else {
            return .inactive
        }

        switch info.state {
        case .playing:
            return .playing(track)
        case .paused:
            let ownsActiveSpotify = activeEntry?.provider == .spotify
            if ownsActiveSpotify || track.matchingEntry(in: visibleEntries) != nil {
                return .paused(track)
            }
            return .inactive
        case .stopped:
            return .inactive
        }
    }

    private func syncInAppPlaybackState() {
        let player = ApplicationMusicPlayer.shared
        let status = player.state.playbackStatus
        let isActiveInApp = activeEntry?.provider == .appleMusic
        let pendingAllowsInApp = pendingEntry == nil
            || pendingEntry?.provider == .appleMusic
        let allowUnownedInApp = activeEntry == nil
            && pendingAllowsInApp
            && status == .playing
            && !musicAppPlaying
            && !spotifyPlaying
            && !soundcloudPlaying

        guard isActiveInApp || allowUnownedInApp else {
            if inAppPlaying {
                inAppPlaying = false
            }
            inAppState = .inactive
            if currentInAppArtwork != nil {
                currentInAppArtwork = nil
            }
            updateUnifiedNowPlayingState()
            return
        }

        let newInAppPlaying = status == .playing
        if inAppPlaying != newInAppPlaying {
            inAppPlaying = newInAppPlaying
        }

        let resolvedEntryID = isActiveInApp ? activeEntryID : nil
        let resolvedAlbumTitle = (isActiveInApp && activeEntry?.kind == .album) ? activeEntry?.title : nil
        let currentEntry = player.queue.currentEntry
        let track: NowPlayingTrack?
        if let currentEntry {
            let songArtistName: String?
            let itemTrackURL: URL?
            switch currentEntry.item {
            case .song(let song):
                songArtistName = song.artistName
                itemTrackURL = song.url
            case .musicVideo(let video):
                songArtistName = video.artistName
                itemTrackURL = video.url
            case nil:
                songArtistName = nil
                itemTrackURL = nil
            @unknown default:
                songArtistName = nil
                itemTrackURL = nil
            }
            let rawArtworkURL = currentEntry.artwork?.url(width: 120, height: 120)
            let fetchableArtworkURL: URL? = if let rawArtworkURL,
                                               rawArtworkURL.scheme == "https" || rawArtworkURL.scheme == "http" {
                rawArtworkURL
            } else {
                nil
            }
            track = NowPlayingTrack.make(
                source: .appleMusicInApp,
                entryID: resolvedEntryID,
                albumTitle: resolvedAlbumTitle,
                title: currentEntry.title,
                subtitle: currentEntry.subtitle,
                fallbackArtist: songArtistName,
                artworkURL: fetchableArtworkURL,
                trackURL: itemTrackURL
            )
        } else {
            track = nil
        }

        inAppState = NowPlayingState.resolveInApp(
            playbackStatus: status,
            activeEntryID: resolvedEntryID,
            track: track
        )
        let newArtwork: MusicKit.Artwork? = (inAppState.isPlaying || inAppState.isPaused) ? currentEntry?.artwork : nil
        if currentInAppArtwork != newArtwork {
            currentInAppArtwork = newArtwork
        }
        updateUnifiedNowPlayingState()
    }

    private func syncSoundCloudPlaybackState() {
        let player = SoundCloudPlayer.shared
        let ownsSoundCloud = activeEntry?.provider == .soundcloud
            || pendingEntry?.provider == .soundcloud

        guard ownsSoundCloud else {
            if soundcloudPlaying { soundcloudPlaying = false }
            soundcloudState = .inactive
            updateUnifiedNowPlayingState()
            return
        }

        let newPlaying = player.isPlaying
        if soundcloudPlaying != newPlaying {
            soundcloudPlaying = newPlaying
        }

        if newPlaying, let pending = pendingEntry, pending.provider == .soundcloud {
            Self.logger.notice("pending SoundCloud playback confirmed for '\(pending.title, privacy: .public)'")
            clearPending()
        }

        let sourceEntry = (activeEntry?.provider == .soundcloud ? activeEntry : nil)
            ?? (pendingEntry?.provider == .soundcloud ? pendingEntry : nil)
        let entryID = sourceEntry?.id ?? activeEntryID
        let fallbackTitle = sourceEntry?.title
        let fallbackArtist = sourceEntry?.artist
        let fallbackArtworkURL = sourceEntry.flatMap { URL(string: $0.artworkURL) }

        if let track = NowPlayingTrack.make(
            source: .soundcloud,
            entryID: entryID,
            albumTitle: nil,
            title: player.currentTrackTitle ?? fallbackTitle,
            subtitle: player.currentTrackArtist,
            fallbackArtist: fallbackArtist,
            artworkURL: player.currentTrackArtworkURL ?? fallbackArtworkURL,
            trackURL: player.currentTrackURL
        ) {
            if player.isPlaying {
                soundcloudState = .playing(track)
            } else if player.isPaused, activeEntry?.provider == .soundcloud {
                soundcloudState = .paused(track)
            } else {
                soundcloudState = .inactive
            }
        } else {
            soundcloudState = .inactive
        }

        updateUnifiedNowPlayingState()
    }

    private func updateUnifiedNowPlayingState() {
        let resolved = NowPlayingState.resolveUnified(
            inApp: inAppState,
            musicApp: musicAppState,
            spotify: spotifyState,
            soundcloud: soundcloudState
        )
        if nowPlayingState != resolved {
            nowPlayingState = resolved
        }
    }

    func openNowPlayingTrack(matchedEntry: MediaEntry) {
        guard let track = nowPlayingState.track else {
            Self.logger.notice("openNowPlayingTrack ignored (inactive) entryID=\(matchedEntry.id, privacy: .public)")
            return
        }
        Self.logger.notice(
            "openNowPlayingTrack start source=\(track.source.rawValue, privacy: .public) title='\(track.title, privacy: .public)' entryKind=\(matchedEntry.kind.rawValue, privacy: .public) entryTitle='\(matchedEntry.title, privacy: .public)' entryID=\(matchedEntry.id, privacy: .public) entryURL=\(matchedEntry.url, privacy: .public)"
        )
        guard let targets = NowPlayingTrackOpenResolver.resolve(track: track, matchedEntry: matchedEntry) else {
            Self.logger.error(
                "openNowPlayingTrack failed: could not resolve URL source=\(track.source.rawValue, privacy: .public) entryKind=\(matchedEntry.kind.rawValue, privacy: .public) entryTitle='\(matchedEntry.title, privacy: .public)' entryID=\(matchedEntry.id, privacy: .public) entryURL=\(matchedEntry.url, privacy: .public)"
            )
            return
        }
        if track.source == .soundcloud {
            SoundCloudTrackWindow.shared.open(url: targets.primary, title: matchedEntry.title)
            Self.logger.notice(
                "openNowPlayingTrack opened in-app SoundCloud viewer entryTitle='\(matchedEntry.title, privacy: .public)' url=\(targets.primary.absoluteString, privacy: .public)"
            )
            return
        }
        if NSWorkspace.shared.open(targets.primary) {
            Self.logger.notice("openNowPlayingTrack opened primary url=\(targets.primary.absoluteString, privacy: .public)")
            return
        }
        Self.logger.error("openNowPlayingTrack primary open failed url=\(targets.primary.absoluteString, privacy: .public)")
        guard let fallback = targets.fallback else {
            Self.logger.error("openNowPlayingTrack failed: no fallback URL available")
            return
        }
        if NSWorkspace.shared.open(fallback) {
            Self.logger.notice("openNowPlayingTrack opened fallback url=\(fallback.absoluteString, privacy: .public)")
        } else {
            Self.logger.error("openNowPlayingTrack fallback open failed url=\(fallback.absoluteString, privacy: .public)")
        }
    }

    func toggleNowPlayingPlayPause() {
        switch nowPlayingState {
        case .playing(let track):
            Self.logger.notice("nowPlaying pause requested: source=\(track.source.rawValue, privacy: .public) title=\(track.title, privacy: .public)")
            switch track.source {
            case .appleMusicInApp:
                PlaylistPlayer.pause()
                syncInAppPlaybackState()
            case .musicApp:
                Task {
                    await PlaybackEngine.toggleMusicPlayPause()
                    await self.refresh()
                }
            case .spotify:
                Task {
                    await PlaybackEngine.toggleSpotifyPlayPause()
                    await self.refresh()
                }
            case .soundcloud:
                SoundCloudPlayer.shared.pause()
                syncSoundCloudPlaybackState()
            }
        case .paused(let track):
            Self.logger.notice("nowPlaying resume requested: source=\(track.source.rawValue, privacy: .public) title=\(track.title, privacy: .public)")
            switch track.source {
            case .appleMusicInApp:
                Task {
                    do {
                        try await PlaylistPlayer.resume()
                    } catch {
                        Self.logger.error("in-app resume failed: \(error.localizedDescription, privacy: .public)")
                    }
                    self.syncInAppPlaybackState()
                }
            case .musicApp:
                Task {
                    await PlaybackEngine.toggleMusicPlayPause()
                    await self.refresh()
                }
            case .spotify:
                spotifyPausedDismissed = false
                Task {
                    await PlaybackEngine.toggleSpotifyPlayPause()
                    await self.refresh()
                }
            case .soundcloud:
                SoundCloudPlayer.shared.resume()
                syncSoundCloudPlaybackState()
            }
        case .inactive:
            Self.logger.notice("nowPlaying play/pause ignored (inactive)")
        }
    }

    func skipNowPlayingNext() {
        guard let track = nowPlayingState.track else {
            Self.logger.notice("nowPlaying skipNext ignored (inactive)")
            return
        }
        Self.logger.notice("nowPlaying skipNext requested: source=\(track.source.rawValue, privacy: .public)")
        switch track.source {
        case .appleMusicInApp:
            Task {
                do {
                    try await PlaylistPlayer.skipToNext()
                } catch {
                    Self.logger.error("in-app skipToNext failed: \(error.localizedDescription, privacy: .public)")
                }
                self.syncInAppPlaybackState()
            }
        case .musicApp:
            Task {
                await PlaybackEngine.nextMusicTrack()
                await self.refresh()
            }
        case .spotify:
            Task {
                await PlaybackEngine.nextSpotifyTrack()
                await self.refresh()
            }
        case .soundcloud:
            SoundCloudPlayer.shared.skipToNext()
        }
    }

    func skipNowPlayingPrevious() {
        guard let track = nowPlayingState.track else {
            Self.logger.notice("nowPlaying skipPrevious ignored (inactive)")
            return
        }
        Self.logger.notice("nowPlaying skipPrevious requested: source=\(track.source.rawValue, privacy: .public)")
        switch track.source {
        case .appleMusicInApp:
            Task {
                do {
                    try await PlaylistPlayer.skipToPrevious()
                } catch {
                    Self.logger.error("in-app skipToPrevious failed: \(error.localizedDescription, privacy: .public)")
                }
                self.syncInAppPlaybackState()
            }
        case .musicApp:
            Task {
                await PlaybackEngine.previousMusicTrack()
                await self.refresh()
            }
        case .spotify:
            Task {
                await PlaybackEngine.previousSpotifyTrack()
                await self.refresh()
            }
        case .soundcloud:
            SoundCloudPlayer.shared.skipToPrevious()
        }
    }

    func stopNowPlaying() {
        guard let track = nowPlayingState.track else {
            Self.logger.notice("nowPlaying stop ignored (inactive)")
            return
        }
        Self.logger.notice("nowPlaying stop requested: source=\(track.source.rawValue, privacy: .public) activeEntryID=\(self.activeEntryID ?? "nil", privacy: .public)")
        switch track.source {
        case .appleMusicInApp:
            clearPending()
            activeEntry = nil
            activeEntryID = nil
            PlaylistPlayer.stop()
            inAppState = .inactive
            if currentInAppArtwork != nil { currentInAppArtwork = nil }
            updateUnifiedNowPlayingState()
            Task { await self.refresh() }
        case .musicApp:
            musicAppState = .inactive
            updateUnifiedNowPlayingState()
            Task {
                await PlaybackEngine.stopMusicApp()
                await self.refresh()
            }
        case .spotify:
            clearPending()
            if activeEntry?.provider == .spotify {
                activeEntry = nil
                activeEntryID = nil
            }
            spotifyPausedDismissed = true
            spotifyState = .inactive
            updateUnifiedNowPlayingState()
            Task {
                await PlaybackEngine.stopSpotifyApp()
                await self.refresh()
            }
        case .soundcloud:
            clearPending()
            if activeEntry?.provider == .soundcloud {
                activeEntry = nil
                activeEntryID = nil
            }
            SoundCloudPlayer.shared.stop()
            soundcloudState = .inactive
            if soundcloudPlaying { soundcloudPlaying = false }
            updateUnifiedNowPlayingState()
            Task { await self.refresh() }
        }
    }

    /// 表示枚数の縮小などでアクティブなエントリが非表示になった場合に
    /// in-app再生(Apple Music アルバム/プレイリスト、SoundCloud)を止める。
    /// 非表示スロットには停止UIが無いため、放置するとアプリを終了するまで
    /// 止められない。外部Musicアプリ側の再生はMusicアプリから止められるので対象外。
    /// 複数シェルフがあるので、どれかのシェルフで表示されていれば止めない。
    func stopIfActiveEntryHidden() {
        let isInAppActive = inAppPlaying || inAppState.isPaused
        let isSoundCloudActive = soundcloudPlaying || soundcloudState.isPaused
        guard isInAppActive || isSoundCloudActive, let id = activeEntryID else { return }
        let visibleIDs = ShelfManager.shared.allVisibleEntryIDs
        guard !visibleIDs.contains(id) else { return }
        Self.logger.notice("active entry \(id, privacy: .public) is now hidden; stopping in-app playback")
        if isInAppActive {
            PlaylistPlayer.stop()
        }
        if isSoundCloudActive {
            SoundCloudPlayer.shared.stop()
            soundcloudState = .inactive
            if soundcloudPlaying { soundcloudPlaying = false }
        }
        activeEntry = nil
        activeEntryID = nil
        syncInAppPlaybackState()
        syncSoundCloudPlaybackState()
        Task { await refresh() }
    }

    /// クリックで再生/停止を切り替える
    func toggle(_ entry: MediaEntry) async throws {
        guard !isToggling else {
            Self.logger.notice("toggle ignored (already toggling)")
            return
        }
        isToggling = true
        defer { isToggling = false }

        if isCurrent(entry) {
            Self.logger.notice("stop \(entry.title, privacy: .public)")
            let wasPending = pendingEntry?.id == entry.id
            if wasPending { clearPending() }
            switch entry.provider {
            case .appleMusic:
                let isPlayingInApp = (inAppPlaying && activeEntryID == entry.id) || wasPending
                let isPlayingInMusicApp = entry.kind == .album
                    && musicAppPlaying
                    && currentAlbumTitle == entry.title
                if isPlayingInApp {
                    try await PlaybackEngine.stop(entry)
                    activeEntry = nil
                    activeEntryID = nil
                    inAppState = .inactive
                    if currentInAppArtwork != nil { currentInAppArtwork = nil }
                }
                if isPlayingInMusicApp {
                    await PlaybackEngine.stopMusicApp()
                    musicAppState = .inactive
                }
            case .spotify:
                try await PlaybackEngine.stop(entry)
                activeEntry = nil
                activeEntryID = nil
                spotifyPausedDismissed = true
                spotifyState = .inactive
            case .soundcloud:
                try await PlaybackEngine.stop(entry)
                activeEntry = nil
                activeEntryID = nil
                soundcloudState = .inactive
                if soundcloudPlaying { soundcloudPlaying = false }
            }
            syncInAppPlaybackState()
            syncSoundCloudPlaybackState()
        } else if entry.provider == .appleMusic,
                  inAppState.isPaused,
                  activeEntryID == entry.id {
            Self.logger.notice("resume paused in-app \(entry.kind.rawValue, privacy: .public) \(entry.title, privacy: .public)")
            try await PlaylistPlayer.resume()
            syncInAppPlaybackState()
        } else if entry.provider == .soundcloud,
                  soundcloudState.isPaused,
                  activeEntryID == entry.id {
            Self.logger.notice("resume paused soundcloud \(entry.kind.rawValue, privacy: .public) \(entry.title, privacy: .public)")
            SoundCloudPlayer.shared.resume()
            syncSoundCloudPlaybackState()
        } else {
            Self.logger.notice("play \(entry.title, privacy: .public)")
            let previousActiveEntry = activeEntry
            if entry.provider == .spotify {
                spotifyPausedDismissed = false
            } else {
                spotifyPausedDismissed = true
                spotifyState = .inactive
            }
            if entry.provider != .appleMusic {
                activeEntry = nil
                activeEntryID = nil
                if inAppPlaying { inAppPlaying = false }
                inAppState = .inactive
                if currentInAppArtwork != nil { currentInAppArtwork = nil }
            }
            if entry.provider != .soundcloud {
                if activeEntry?.provider == .soundcloud {
                    activeEntry = nil
                    activeEntryID = nil
                }
                if soundcloudPlaying { soundcloudPlaying = false }
                soundcloudState = .inactive
            }
            updateUnifiedNowPlayingState()
            pendingEntry = entry
            pendingEntryID = entry.id
            pendingSince = Date()
            let outcome: PlaybackStartOutcome
            do {
                outcome = try await PlaybackEngine.play(entry)
            } catch {
                clearPending()
                throw error
            }
            let resolution = SpotifyPlaybackPolicy.resolveStart(
                requestedEntry: entry,
                previousActiveEntry: previousActiveEntry,
                outcome: outcome
            )
            activeEntry = resolution.activeEntry
            activeEntryID = resolution.activeEntry.id
            if resolution.shouldClearPending {
                clearPending()
            }
            if resolution.restoredPreviousSpotifyEntry {
                Self.logger.notice(
                    "Spotify ad resumed; kept activeEntry='\(resolution.activeEntry.title, privacy: .public)' instead of switching to '\(entry.title, privacy: .public)'"
                )
            } else if outcome == .spotifyAdResumed {
                Self.logger.notice(
                    "Spotify ad resumed from idle; tracking activeEntry='\(resolution.activeEntry.title, privacy: .public)' without priming album title"
                )
            }
            syncInAppPlaybackState()
            syncSoundCloudPlaybackState()
            // Spotifyアルバムはポーリングが追いつくまで再生中タイトルを
            // 先に入れておく(pending→再生中の見た目の繋ぎ。広告再開時は仮代入しない)
            if resolution.shouldPrimeAlbumTitle {
                currentSpotifyAlbumTitle = entry.title
            }
        }
        await refresh()
    }
}
