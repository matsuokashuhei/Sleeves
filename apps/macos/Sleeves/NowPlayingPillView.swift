//
//  NowPlayingPillView.swift
//  Sleeves
//
//  Floating Liquid Glass Now Playing pill for Apple Music (in-app albums &
//  playlists, external Music.app) and Spotify playback. Owns its own
//  PlaybackMonitor observation so ShelfView does not re-render on playback
//  state changes.
//

import AppKit
import MusicKit
import SwiftUI
import os

/// Shelf-scoped overlay that displays the floating Now Playing pill only on
/// shelves whose visible slots contain a match for the active playing track.
struct NowPlayingPillOverlay: View {
    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "UI")

    @ObservedObject var store: ShelfStore
    @ObservedObject private var monitor = PlaybackMonitor.shared

    private struct DisplayedContext: Equatable {
        let state: NowPlayingState
        let track: NowPlayingTrack
        let matchedEntry: MediaEntry
    }

    private var displayedContext: DisplayedContext? {
        guard let track = monitor.nowPlayingState.track else { return nil }
        let visibleEntries = store.paddedSlots().compactMap { $0 }
        guard let matchedEntry = track.matchingEntry(in: visibleEntries) else { return nil }
        return DisplayedContext(
            state: monitor.nowPlayingState,
            track: track,
            matchedEntry: matchedEntry
        )
    }

    var body: some View {
        Group {
            if let context = displayedContext {
                let musicKitArtwork = context.track.source == .appleMusicInApp ? monitor.currentInAppArtwork : nil
                NowPlayingPillContent(
                    track: context.track,
                    matchedEntry: context.matchedEntry,
                    musicKitArtwork: musicKitArtwork,
                    isPlaying: context.state.isPlaying,
                    onPrevious: {
                        Self.logger.notice("now playing pill clicked: previous source=\(context.track.source.rawValue, privacy: .public)")
                        monitor.skipNowPlayingPrevious()
                    },
                    onTogglePlayPause: {
                        Self.logger.notice("now playing pill clicked: togglePlayPause source=\(context.track.source.rawValue, privacy: .public) isPlaying=\(context.state.isPlaying, privacy: .public)")
                        monitor.toggleNowPlayingPlayPause()
                    },
                    onNext: {
                        Self.logger.notice("now playing pill clicked: next source=\(context.track.source.rawValue, privacy: .public)")
                        monitor.skipNowPlayingNext()
                    },
                    onOpenTrack: { target in
                        Self.logger.notice("now playing pill clicked: openTrack target=\(target.rawValue, privacy: .public) source=\(context.track.source.rawValue, privacy: .public) title='\(context.track.title, privacy: .public)'")
                        monitor.openNowPlayingTrack(matchedEntry: context.matchedEntry)
                    }
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .onAppear {
                    Self.logger.notice("now playing pill appeared: source=\(context.track.source.rawValue, privacy: .public) entryID=\(context.matchedEntry.id, privacy: .public) title=\(context.track.title, privacy: .public) hasMusicKitArtwork=\(musicKitArtwork != nil, privacy: .public)")
                }
                .onDisappear {
                    Self.logger.notice("now playing pill disappeared")
                }
            }
        }
        .animation(.easeInOut(duration: 0.22), value: displayedContext?.state)
    }
}

private enum OpenTrackTarget: String {
    case title
    case artwork
}

private struct NowPlayingPillContent: View {
    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "UI")

    let track: NowPlayingTrack
    let matchedEntry: MediaEntry
    let musicKitArtwork: MusicKit.Artwork?
    let isPlaying: Bool
    let onPrevious: () -> Void
    let onTogglePlayPause: () -> Void
    let onNext: () -> Void
    let onOpenTrack: (OpenTrackTarget) -> Void

    @State private var fallbackArtwork: NSImage?
    @State private var isTitleHovered = false
    @State private var isArtworkHovered = false

    private var openTrackHelpText: LocalizedStringKey {
        switch track.source {
        case .appleMusicInApp, .musicApp:
            return "Open in Apple Music"
        case .spotify:
            return "Open in Spotify"
        case .soundcloud:
            return "Open on SoundCloud"
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            fullPill
            compactPill
        }
        .glassEffect(.regular.tint(.black.opacity(ChromeGlassStyle.tintOpacity)).interactive(), in: Capsule())
        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .task(id: matchedEntry.id) {
            fallbackArtwork = nil
            let loaded = await ShelfStore.artworkImage(for: matchedEntry)
            guard !Task.isCancelled else { return }
            fallbackArtwork = loaded
            Self.logger.notice("now playing pill artwork loaded: entryID=\(matchedEntry.id, privacy: .public) artworkURL=\(track.artworkURL?.absoluteString ?? "nil", privacy: .public) hasMusicKitArtwork=\(musicKitArtwork != nil, privacy: .public) hasFallback=\(loaded != nil, privacy: .public)")
        }
        .onChange(of: track) { _, newTrack in
            Self.logger.notice("now playing pill track changed: source=\(newTrack.source.rawValue, privacy: .public) title=\(newTrack.title, privacy: .public) artworkURL=\(newTrack.artworkURL?.absoluteString ?? "nil", privacy: .public) hasMusicKitArtwork=\(musicKitArtwork != nil, privacy: .public) hasFallback=\(fallbackArtwork != nil, privacy: .public)")
        }
    }

    private var fullPill: some View {
        HStack(spacing: 14) {
            transportControls

            HStack(spacing: 10) {
                Button(action: { onOpenTrack(.artwork) }) {
                    artworkView
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .fixedSize()
                .onHover { hovering in
                    isArtworkHovered = hovering
                }
                .onDisappear {
                    isArtworkHovered = false
                }
                .help(Text(openTrackHelpText))

                VStack(alignment: .leading, spacing: 1) {
                    Button(action: { onOpenTrack(.title) }) {
                        Text(track.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .underline(isTitleHovered)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { hovering in
                        isTitleHovered = hovering
                    }
                    .onDisappear {
                        isTitleHovered = false
                    }
                    .help(Text(openTrackHelpText))
                    if let subtitle = track.subtitle {
                        Text(subtitle)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: 220, alignment: .leading)
                .layoutPriority(0)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 18)
        .padding(.vertical, 6)
    }

    private var compactPill: some View {
        transportControls
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }

    private var transportControls: some View {
        HStack(spacing: 4) {
            transportButton(
                systemName: "backward.fill",
                symbolSize: 12,
                helpText: "Previous Track",
                color: .white,
                action: onPrevious
            )
            transportButton(
                systemName: isPlaying ? "pause.fill" : "play.fill",
                symbolSize: 15,
                helpText: isPlaying ? "Pause" : "Play",
                color: .white,
                action: onTogglePlayPause
            )
            transportButton(
                systemName: "forward.fill",
                symbolSize: 12,
                helpText: "Next Track",
                color: .white,
                action: onNext
            )
        }
        .fixedSize()
    }

    private var artworkView: some View {
        Group {
            if let musicKitArtwork {
                ZStack {
                    fallbackArtworkView
                    ArtworkImage(musicKitArtwork, width: 36, height: 36)
                }
            } else if let url = track.artworkURL {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    default:
                        fallbackArtworkView
                    }
                }
            } else {
                fallbackArtworkView
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.white.opacity(isArtworkHovered ? 0.14 : 0))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(.white.opacity(isArtworkHovered ? 0.45 : 0.2), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private var fallbackArtworkView: some View {
        if let fallbackArtwork {
            Image(nsImage: fallbackArtwork)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                Color.white.opacity(0.15)
                Image(systemName: "music.note")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }

    private func transportButton(
        systemName: String,
        symbolSize: CGFloat,
        helpText: LocalizedStringKey,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: symbolSize, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(Text(helpText))
    }
}
