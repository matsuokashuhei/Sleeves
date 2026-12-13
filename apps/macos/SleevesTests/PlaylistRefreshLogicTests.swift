//
//  PlaylistRefreshLogicTests.swift
//  SleevesTests
//
//  Unit tests for playlist artwork auto-refresh cooldown, target selection &
//  cross-shelf deduplication, metadata merge invariants, and CLI suppression.
//

import Foundation
import Testing

struct PlaylistRefreshLogicTests {

    private func makeEntry(
        kind: MediaEntry.Kind = .playlist,
        provider: MediaEntry.Provider = .spotify,
        id: String = "pl-1",
        title: String = "Chill Mix",
        artist: String = "Spotify",
        country: String = "",
        url: String = "https://open.spotify.com/playlist/pl-1",
        artworkURL: String = "https://i.scdn.co/image/old",
        addedAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        slotIndex: Int = 3
    ) -> MediaEntry {
        MediaEntry(
            kind: kind,
            provider: provider,
            id: id,
            title: title,
            artist: artist,
            country: country,
            url: url,
            artworkURL: artworkURL,
            addedAt: addedAt,
            slotIndex: slotIndex
        )
    }

    // MARK: - Cooldown

    @Test func shouldRefreshImmediatelyWhenNeverChecked() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(PlaylistRefreshLogic.shouldRefresh(lastCheckedAt: nil, now: now))
    }

    @Test func shouldRefreshRespectsCooldownBoundaries() {
        let interval = PlaylistRefreshLogic.defaultInterval // 6 hours (21600s)
        #expect(interval == 21_600)

        let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)

        // Within cooldown (< 6h)
        #expect(!PlaylistRefreshLogic.shouldRefresh(
            lastCheckedAt: checkedAt,
            now: checkedAt.addingTimeInterval(interval - 1),
            interval: interval
        ))
        // Exact boundary (== 6h)
        #expect(PlaylistRefreshLogic.shouldRefresh(
            lastCheckedAt: checkedAt,
            now: checkedAt.addingTimeInterval(interval),
            interval: interval
        ))
        // Past cooldown (> 6h)
        #expect(PlaylistRefreshLogic.shouldRefresh(
            lastCheckedAt: checkedAt,
            now: checkedAt.addingTimeInterval(interval + 60),
            interval: interval
        ))
        // Clock skew backwards (negative elapsed time) stays in cooldown
        #expect(!PlaylistRefreshLogic.shouldRefresh(
            lastCheckedAt: checkedAt,
            now: checkedAt.addingTimeInterval(-300),
            interval: interval
        ))
    }

    @Test func periodicIntervalAndFailureBackoffConstantsAreShorterThanCooldown() {
        #expect(PlaylistRefreshLogic.periodicCheckInterval == 1_800) // 30 minutes
        #expect(PlaylistRefreshLogic.defaultFailureBackoff == 300) // 5 minutes
        #expect(PlaylistRefreshLogic.periodicCheckInterval > 0)
        #expect(PlaylistRefreshLogic.periodicCheckInterval < PlaylistRefreshLogic.defaultInterval)
        #expect(PlaylistRefreshLogic.defaultFailureBackoff > 0)
        #expect(PlaylistRefreshLogic.defaultFailureBackoff < PlaylistRefreshLogic.defaultInterval)
    }

    @Test func failureBackoffRetriesAfterShortDelayWithoutSixHourLockout() {
        let backoff = PlaylistRefreshLogic.defaultFailureBackoff // 5 min
        let interval = PlaylistRefreshLogic.defaultInterval // 6 hours
        let failedAt = Date(timeIntervalSince1970: 1_800_000_000)

        // Never succeeded yet, failed once -> suppressed during 5 min backoff
        #expect(!PlaylistRefreshLogic.shouldRefresh(
            lastCheckedAt: nil,
            lastFailedAt: failedAt,
            now: failedAt.addingTimeInterval(backoff - 1),
            interval: interval,
            failureBackoff: backoff
        ))
        // At exact 5 min boundary -> eligible for retry (well before 6h)
        #expect(PlaylistRefreshLogic.shouldRefresh(
            lastCheckedAt: nil,
            lastFailedAt: failedAt,
            now: failedAt.addingTimeInterval(backoff),
            interval: interval,
            failureBackoff: backoff
        ))
        // Previously succeeded >6h ago, then failed -> retries after 5 min backoff
        let oldSuccess = failedAt.addingTimeInterval(-interval - 60)
        #expect(!PlaylistRefreshLogic.shouldRefresh(
            lastCheckedAt: oldSuccess,
            lastFailedAt: failedAt,
            now: failedAt.addingTimeInterval(60),
            interval: interval,
            failureBackoff: backoff
        ))
        #expect(PlaylistRefreshLogic.shouldRefresh(
            lastCheckedAt: oldSuccess,
            lastFailedAt: failedAt,
            now: failedAt.addingTimeInterval(backoff),
            interval: interval,
            failureBackoff: backoff
        ))
        // Clock skew backwards relative to lastFailedAt stays suppressed
        #expect(!PlaylistRefreshLogic.shouldRefresh(
            lastCheckedAt: nil,
            lastFailedAt: failedAt,
            now: failedAt.addingTimeInterval(-10),
            interval: interval,
            failureBackoff: backoff
        ))
    }

    // MARK: - Target Selection & Deduplication

    @Test func selectAutoRefreshTargetsIncludesOnlyPlaylistsAndDeduplicatesAcrossShelves() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let spotifyAlbum = makeEntry(kind: .album, provider: .spotify, id: "alb-sp", slotIndex: 0)
        let appleAlbum = makeEntry(kind: .album, provider: .appleMusic, id: "1440842296", country: "jp", slotIndex: 1)
        let spotifyPlaylistShelf1 = makeEntry(kind: .playlist, provider: .spotify, id: "pl-sp-1", slotIndex: 2)
        let applePlaylistShelf1 = makeEntry(kind: .playlist, provider: .appleMusic, id: "pl.am-1", country: "jp", slotIndex: 3)
        // Duplicate on another shelf with different slotIndex
        let spotifyPlaylistShelf2 = makeEntry(kind: .playlist, provider: .spotify, id: "pl-sp-1", slotIndex: 7)
        let applePlaylistShelf2 = makeEntry(kind: .playlist, provider: .appleMusic, id: "pl.am-1", country: "jp", slotIndex: 0)

        let targets = PlaylistRefreshLogic.selectAutoRefreshTargets(
            from: [
                spotifyAlbum,
                appleAlbum,
                spotifyPlaylistShelf1,
                applePlaylistShelf1,
                spotifyPlaylistShelf2,
                applePlaylistShelf2,
            ],
            now: now
        )

        #expect(targets.count == 2)
        #expect(targets[0].provider == .spotify)
        #expect(targets[0].id == "pl-sp-1")
        #expect(targets[1].provider == .appleMusic)
        #expect(targets[1].id == "pl.am-1")
    }

    @Test func selectAutoRefreshTargetsDistinguishesSameIDAcrossProviders() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let spotify = makeEntry(kind: .playlist, provider: .spotify, id: "shared-id")
        let apple = makeEntry(kind: .playlist, provider: .appleMusic, id: "shared-id", country: "us")

        let targets = PlaylistRefreshLogic.selectAutoRefreshTargets(from: [spotify, apple], now: now)
        #expect(targets.count == 2)
        #expect(targets[0].provider == .spotify)
        #expect(targets[1].provider == .appleMusic)
    }

    @Test func selectAutoRefreshTargetsExcludesInFlightCooldownAndFailureBackoffKeys() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let pFresh = makeEntry(kind: .playlist, provider: .spotify, id: "p-fresh")
        let pInFlight = makeEntry(kind: .playlist, provider: .spotify, id: "p-inflight")
        let pCooldown = makeEntry(kind: .playlist, provider: .appleMusic, id: "pl.cooldown", country: "jp")
        let pExpired = makeEntry(kind: .playlist, provider: .appleMusic, id: "pl.expired", country: "jp")
        let pFailedRecent = makeEntry(kind: .playlist, provider: .spotify, id: "p-failed-recent")
        let pFailedRetryable = makeEntry(kind: .playlist, provider: .spotify, id: "p-failed-retryable")

        let targets = PlaylistRefreshLogic.selectAutoRefreshTargets(
            from: [pFresh, pInFlight, pCooldown, pExpired, pFailedRecent, pFailedRetryable],
            lastCheckedAt: [
                .init(entry: pCooldown): now.addingTimeInterval(-3_600), // 1h ago (< 6h)
                .init(entry: pExpired): now.addingTimeInterval(-21_600), // 6h ago (>= 6h)
            ],
            lastFailedAt: [
                .init(entry: pFailedRecent): now.addingTimeInterval(-120), // 2m ago (< 5m)
                .init(entry: pFailedRetryable): now.addingTimeInterval(-300), // 5m ago (>= 5m)
            ],
            inFlight: [.init(entry: pInFlight)],
            now: now
        )

        #expect(targets.map(\.id) == ["p-fresh", "pl.expired", "p-failed-retryable"])
    }

    // MARK: - Metadata Merge Invariants

    @Test func mergePreservesImmutableFieldsAndUpdatesChangedMetadata() {
        let originalAddedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let existing = makeEntry(
            kind: .playlist,
            provider: .appleMusic,
            id: "pl.123",
            title: "Old Title",
            artist: "Old Curator",
            country: "jp",
            url: "https://music.apple.com/jp/playlist/old/pl.123",
            artworkURL: "https://is1-ssl.mzstatic.com/image/old/300x300bb.jpg",
            addedAt: originalAddedAt,
            slotIndex: 5
        )
        let fetched = makeEntry(
            kind: .album, // should never overwrite existing.kind
            provider: .spotify, // should never overwrite existing.provider
            id: "different-id", // should never overwrite existing.id
            title: "New Title",
            artist: "New Curator",
            country: "us", // should never overwrite existing.country
            url: "https://music.apple.com/us/playlist/new/pl.123", // should never overwrite existing.url
            artworkURL: "https://is1-ssl.mzstatic.com/image/new/300x300bb.jpg",
            addedAt: Date(timeIntervalSince1970: 1_900_000_000), // should never overwrite existing.addedAt
            slotIndex: -1 // fetched entries always have slotIndex = -1
        )

        let result = PlaylistRefreshLogic.merge(existing: existing, fetched: fetched)
        #expect(result.entry.kind == .playlist)
        #expect(result.entry.provider == .appleMusic)
        #expect(result.entry.id == "pl.123")
        #expect(result.entry.country == "jp")
        #expect(result.entry.url == "https://music.apple.com/jp/playlist/old/pl.123")
        #expect(result.entry.addedAt == originalAddedAt)
        #expect(result.entry.slotIndex == 5)

        #expect(result.entry.title == "New Title")
        #expect(result.entry.artist == "New Curator")
        #expect(result.entry.artworkURL == "https://is1-ssl.mzstatic.com/image/new/300x300bb.jpg")
        #expect(result.artworkURLChanged)
        #expect(result.metadataChanged)
    }

    @Test func mergeNeverOverwritesWithEmptyOrWhitespaceStrings() {
        let existing = makeEntry(
            title: "Release Radar",
            artist: "Spotify",
            artworkURL: "https://i.scdn.co/image/existing",
            slotIndex: 4
        )
        // Simulates Spotify og:description degradation (artist == "") plus blank title/artworkURL
        let fetched = makeEntry(
            title: "   ",
            artist: "",
            artworkURL: "",
            slotIndex: -1
        )

        let result = PlaylistRefreshLogic.merge(existing: existing, fetched: fetched)
        #expect(result.entry == existing)
        #expect(!result.artworkURLChanged)
        #expect(!result.metadataChanged)
    }

    @Test func mergeDetectsUnchangedArtworkURLWhenOnlyTitleChanges() {
        let existing = makeEntry(
            title: "Old Name",
            artist: "Spotify",
            artworkURL: "https://i.scdn.co/image/same",
            slotIndex: 2
        )
        let fetched = makeEntry(
            title: "Updated Name",
            artist: "Spotify",
            artworkURL: "https://i.scdn.co/image/same",
            slotIndex: -1
        )

        let result = PlaylistRefreshLogic.merge(existing: existing, fetched: fetched)
        #expect(result.entry.title == "Updated Name")
        #expect(result.entry.slotIndex == 2)
        #expect(!result.artworkURLChanged)
        #expect(result.metadataChanged)
    }

    @Test func mergeCanPreserveExistingArtworkURLOnDownloadFailure() {
        let existing = makeEntry(
            title: "Old Name",
            artist: "Old Curator",
            artworkURL: "https://i.scdn.co/image/old",
            slotIndex: 6
        )
        let fetched = makeEntry(
            title: "New Name",
            artist: "New Curator",
            artworkURL: "https://i.scdn.co/image/new",
            slotIndex: -1
        )

        let result = PlaylistRefreshLogic.merge(
            existing: existing,
            fetched: fetched,
            preserveExistingArtworkURL: true
        )
        #expect(result.entry.title == "New Name")
        #expect(result.entry.artist == "New Curator")
        #expect(result.entry.artworkURL == "https://i.scdn.co/image/old")
        #expect(result.entry.slotIndex == 6)
        #expect(!result.artworkURLChanged)
        #expect(result.metadataChanged)
    }

    // MARK: - Artwork Download Decision

    @Test func needsArtworkDownloadCoversChangedMissingAndEmptyURL() {
        // URL changed & local exists -> download
        #expect(PlaylistRefreshLogic.needsArtworkDownload(
            artworkURLChanged: true,
            localArtworkExists: true,
            effectiveArtworkURL: "https://i.scdn.co/image/new"
        ))
        // URL unchanged & local missing -> download
        #expect(PlaylistRefreshLogic.needsArtworkDownload(
            artworkURLChanged: false,
            localArtworkExists: false,
            effectiveArtworkURL: "https://i.scdn.co/image/old"
        ))
        // URL unchanged & local exists -> skip
        #expect(!PlaylistRefreshLogic.needsArtworkDownload(
            artworkURLChanged: false,
            localArtworkExists: true,
            effectiveArtworkURL: "https://i.scdn.co/image/old"
        ))
        // Empty URL -> never download even if missing
        #expect(!PlaylistRefreshLogic.needsArtworkDownload(
            artworkURLChanged: true,
            localArtworkExists: false,
            effectiveArtworkURL: ""
        ))
    }

    // MARK: - CLI Suppression

    @Test func shouldSuppressAutoRefreshForCLIFlagsOnly() {
        #expect(PlaylistRefreshLogic.shouldSuppressAutoRefresh(arguments: ["Sleeves", "--catalog-test", "https://open.spotify.com/playlist/abc"]))
        #expect(PlaylistRefreshLogic.shouldSuppressAutoRefresh(arguments: ["Sleeves", "--share-preview", "/tmp/out.png"]))
        #expect(!PlaylistRefreshLogic.shouldSuppressAutoRefresh(arguments: ["Sleeves"]))
        #expect(!PlaylistRefreshLogic.shouldSuppressAutoRefresh(arguments: ["Sleeves", "--chrome-preview"]))
    }
}
