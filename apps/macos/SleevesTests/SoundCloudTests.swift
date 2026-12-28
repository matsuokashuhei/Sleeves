//
//  SoundCloudTests.swift
//  SleevesTests
//
//  Unit tests for SoundCloud URL parsing, SoundCloudPageParser, MediaEntry
//  encoding/decoding, NowPlayingState.resolveUnified priority, and
//  PlaylistRefreshLogic track exclusion.
//

import Foundation
import Testing

struct SoundCloudURLParserTests {

    // MARK: - Track URLs

    @Test func standardTrackURL() {
        let parsed = MediaURLParser.parse("https://soundcloud.com/forss/flickermood")
        #expect(parsed?.provider == .soundcloud)
        #expect(parsed?.kind == .track)
        #expect(parsed?.id == "sc~forss~flickermood")
        #expect(parsed?.country == "")
    }

    @Test func wwwAndMobileSubdomainsAndSchemeless() {
        let www = MediaURLParser.parse("https://www.soundcloud.com/forss/flickermood/")
        #expect(www?.provider == .soundcloud)
        #expect(www?.kind == .track)
        #expect(www?.id == "sc~forss~flickermood")

        let mobile = MediaURLParser.parse("https://m.soundcloud.com/forss/flickermood")
        #expect(mobile?.provider == .soundcloud)
        #expect(mobile?.kind == .track)
        #expect(mobile?.id == "sc~forss~flickermood")

        let schemeless = MediaURLParser.parse("soundcloud.com/forss/flickermood")
        #expect(schemeless?.provider == .soundcloud)
        #expect(schemeless?.kind == .track)
        #expect(schemeless?.id == "sc~forss~flickermood")
    }

    @Test func trackURLWithQueryFragmentAndTrailingSlash() {
        let parsed = MediaURLParser.parse("https://soundcloud.com/forss/flickermood/?si=abc123&in=forss/sets/soulhack#t=0:30")
        #expect(parsed?.provider == .soundcloud)
        #expect(parsed?.kind == .track)
        #expect(parsed?.id == "sc~forss~flickermood")
    }

    // MARK: - Playlist (Set) URLs

    @Test func playlistSetURL() {
        let parsed = MediaURLParser.parse("https://soundcloud.com/forss/sets/soulhack")
        #expect(parsed?.provider == .soundcloud)
        #expect(parsed?.kind == .playlist)
        #expect(parsed?.id == "sc~forss~sets~soulhack")
        #expect(parsed?.country == "")
    }

    @Test func playlistSetURLWithMobileSubdomainAndQuery() {
        let parsed = MediaURLParser.parse("m.soundcloud.com/forss/sets/soulhack/?si=xyz999")
        #expect(parsed?.provider == .soundcloud)
        #expect(parsed?.kind == .playlist)
        #expect(parsed?.id == "sc~forss~sets~soulhack")
    }

    // MARK: - Discover Set URLs

    @Test func discoverSetURLs() {
        let standard = MediaURLParser.parse("https://soundcloud.com/discover/sets/weekly::matsuokashuhei")
        #expect(standard?.provider == .soundcloud)
        #expect(standard?.kind == .playlist)
        #expect(standard?.id == "sc~discover~sets~weekly%3A%3Amatsuokashuhei")
        #expect(standard?.country == "")

        let www = MediaURLParser.parse("https://www.soundcloud.com/discover/sets/weekly::matsuokashuhei/")
        #expect(www?.provider == .soundcloud)
        #expect(www?.kind == .playlist)
        #expect(www?.id == "sc~discover~sets~weekly%3A%3Amatsuokashuhei")

        let mobile = MediaURLParser.parse("https://m.soundcloud.com/discover/sets/weekly::matsuokashuhei?si=abc#top")
        #expect(mobile?.provider == .soundcloud)
        #expect(mobile?.kind == .playlist)
        #expect(mobile?.id == "sc~discover~sets~weekly%3A%3Amatsuokashuhei")

        let schemeless = MediaURLParser.parse("soundcloud.com/discover/sets/charts-top:all-music:jp")
        #expect(schemeless?.provider == .soundcloud)
        #expect(schemeless?.kind == .playlist)
        #expect(schemeless?.id == "sc~discover~sets~charts-top%3Aall-music%3Ajp")

        let personalized = MediaURLParser.parse("https://soundcloud.com/discover/sets/personalized-tracks::123456")
        #expect(personalized?.provider == .soundcloud)
        #expect(personalized?.kind == .playlist)
        #expect(personalized?.id == "sc~discover~sets~personalized-tracks%3A%3A123456")
    }

    @Test func discoverPathsWithoutSlugAreRejected() {
        #expect(MediaURLParser.parse("https://soundcloud.com/discover") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/discover/") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/discover/sets") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/discover/sets/") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/discover/something") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/discover/sets/weekly%20mix") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/discover/sets/weekly/extra") == nil)
    }

    // MARK: - API URLs

    @Test func apiTrackAndPlaylistURLs() {
        let track = MediaURLParser.parse("https://api.soundcloud.com/tracks/293")
        #expect(track?.provider == .soundcloud)
        #expect(track?.kind == .track)
        #expect(track?.id == "sc~tracks~293")

        let playlist = MediaURLParser.parse("https://api.soundcloud.com/playlists/405726/")
        #expect(playlist?.provider == .soundcloud)
        #expect(playlist?.kind == .playlist)
        #expect(playlist?.id == "sc~playlists~405726")

        let schemelessAPI = MediaURLParser.parse("api.soundcloud.com/tracks/123456")
        #expect(schemelessAPI?.provider == .soundcloud)
        #expect(schemelessAPI?.kind == .track)
        #expect(schemelessAPI?.id == "sc~tracks~123456")
    }

    // MARK: - Rejected URLs

    @Test func userProfileAloneIsRejected() {
        #expect(MediaURLParser.parse("https://soundcloud.com/forss") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/forss/") == nil)
    }

    @Test func userCollectionPathsAreRejected() {
        let collections = [
            "tracks", "sets", "albums", "likes", "reposts",
            "popular-tracks", "followers", "following", "comments",
        ]
        for path in collections {
            #expect(MediaURLParser.parse("https://soundcloud.com/forss/\(path)") == nil)
        }
    }

    @Test func systemPathsAreRejected() {
        let systemPaths = [
            "stream", "search", "you", "upload", "pro", "go",
            "stations", "charts", "people", "messages", "notifications",
            "settings", "pages", "terms-of-use", "imprint", "jobs", "mobile",
            "tracks", "playlists",
        ]
        for path in systemPaths {
            #expect(MediaURLParser.parse("https://soundcloud.com/\(path)/something") == nil)
            #expect(MediaURLParser.parse("https://soundcloud.com/\(path)/sets/something") == nil)
        }
        // discover is only allowed for /discover/sets/<slug>
        #expect(MediaURLParser.parse("https://soundcloud.com/discover") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/discover/something") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/discover/sets") == nil)
        // Web URLs under /tracks/<num> or /playlists/<num> must not collide with API IDs
        #expect(MediaURLParser.parse("https://soundcloud.com/tracks/123") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/playlists/456") == nil)
    }

    @Test func invalidAPIAndExtraPathSegmentsAreRejected() {
        #expect(MediaURLParser.parse("https://api.soundcloud.com/tracks/abc") == nil)
        #expect(MediaURLParser.parse("https://api.soundcloud.com/users/123") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/forss/other/foo") == nil)
        #expect(MediaURLParser.parse("https://soundcloud.com/forss/sets/soulhack/extra") == nil)
    }

    @Test func generatedIDsAreFilenameSafe() {
        let samples = [
            "https://soundcloud.com/forss/flickermood",
            "https://soundcloud.com/forss/sets/soulhack",
            "https://soundcloud.com/discover/sets/weekly::matsuokashuhei",
            "https://soundcloud.com/discover/sets/charts-top:all-music:jp",
            "https://api.soundcloud.com/tracks/293",
            "https://api.soundcloud.com/playlists/405726",
        ]
        for sample in samples {
            let id = MediaURLParser.parse(sample)?.id
            #expect(id != nil)
            #expect(!(id?.contains("/") ?? true))
            #expect(!(id?.contains(":") ?? true))
        }
    }
}

struct SoundCloudPageParserTests {

    @Test func canonicalURLFromID() {
        #expect(
            SoundCloudPageParser.canonicalURL(fromID: "sc~forss~flickermood")
                == "https://soundcloud.com/forss/flickermood"
        )
        #expect(
            SoundCloudPageParser.canonicalURL(fromID: "sc~forss~sets~soulhack")
                == "https://soundcloud.com/forss/sets/soulhack"
        )
        #expect(
            SoundCloudPageParser.canonicalURL(fromID: "sc~discover~sets~weekly%3A%3Amatsuokashuhei")
                == "https://soundcloud.com/discover/sets/weekly::matsuokashuhei"
        )
        #expect(
            SoundCloudPageParser.canonicalURL(fromID: "sc~discover~sets~charts-top%3Aall-music%3Ajp")
                == "https://soundcloud.com/discover/sets/charts-top:all-music:jp"
        )
        #expect(
            SoundCloudPageParser.canonicalURL(fromID: "sc~tracks~293")
                == "https://api.soundcloud.com/tracks/293"
        )
        #expect(
            SoundCloudPageParser.canonicalURL(fromID: "sc~playlists~405726")
                == "https://api.soundcloud.com/playlists/405726"
        )
        #expect(SoundCloudPageParser.canonicalURL(fromID: "invalid") == nil)
        #expect(SoundCloudPageParser.canonicalURL(fromID: "sc~onlyone") == nil)
        #expect(SoundCloudPageParser.canonicalURL(fromID: "sc~forss~other~slug") == nil)
    }

    @Test func cleanTitleRemovesExactAuthorSuffix() {
        #expect(
            SoundCloudPageParser.cleanTitle(oEmbedTitle: "Flickermood by Forss", authorName: "Forss")
                == "Flickermood"
        )
        // Case mismatch is not stripped (exact match first)
        #expect(
            SoundCloudPageParser.cleanTitle(oEmbedTitle: "Flickermood by forss", authorName: "Forss")
                == "Flickermood by forss"
        )
        // Missing author returns trimmed title
        #expect(
            SoundCloudPageParser.cleanTitle(oEmbedTitle: "  Flickermood  ", authorName: nil)
                == "Flickermood"
        )
        // Guard against empty result
        #expect(
            SoundCloudPageParser.cleanTitle(oEmbedTitle: " by Forss", authorName: "Forss")
                == "by Forss"
        )
    }

    @Test func extractWidgetResourceURLFromOEmbedHTML() {
        let html = """
        <iframe width="100%" height="400" scrolling="no" frameborder="no" src="https://w.soundcloud.com/player/?visual=true&amp;url=https%3A%2F%2Fapi.soundcloud.com%2Ftracks%2F293&amp;show_artwork=true"></iframe>
        """
        #expect(
            SoundCloudPageParser.extractWidgetResourceURL(fromOEmbedHTML: html)
                == "https://api.soundcloud.com/tracks/293"
        )

        let singleQuoted = "<iframe src='https://w.soundcloud.com/player/?url=https%3A%2F%2Fapi.soundcloud.com%2Fplaylists%2F405726'></iframe>"
        #expect(
            SoundCloudPageParser.extractWidgetResourceURL(fromOEmbedHTML: singleQuoted)
                == "https://api.soundcloud.com/playlists/405726"
        )

        #expect(SoundCloudPageParser.extractWidgetResourceURL(fromOEmbedHTML: "<div>no iframe</div>") == nil)
    }

    @Test func discoverSetPredicates() {
        #expect(SoundCloudPageParser.isDiscoverSetURL("https://soundcloud.com/discover/sets/weekly::matsuokashuhei"))
        #expect(SoundCloudPageParser.isDiscoverSetURL("m.soundcloud.com/discover/sets/charts-top:all-music:jp?si=1"))
        #expect(!SoundCloudPageParser.isDiscoverSetURL("https://soundcloud.com/discover"))
        #expect(!SoundCloudPageParser.isDiscoverSetURL("https://soundcloud.com/discover/sets"))
        #expect(!SoundCloudPageParser.isDiscoverSetURL("https://soundcloud.com/forss/sets/soulhack"))

        #expect(SoundCloudPageParser.isDiscoverSetID("sc~discover~sets~weekly%3A%3Amatsuokashuhei"))
        #expect(!SoundCloudPageParser.isDiscoverSetID("sc~forss~sets~soulhack"))
        #expect(!SoundCloudPageParser.isDiscoverSetID("sc~discover~sets~"))
        #expect(!SoundCloudPageParser.isDiscoverSetID("sc~forss~flickermood"))
    }

    @Test func cleanPageTitleStripsSoundCloudSuffixes() {
        #expect(
            SoundCloudPageParser.cleanPageTitle("SoundCloud Weekly | Listen online for free on SoundCloud")
                == "SoundCloud Weekly"
        )
        #expect(
            SoundCloudPageParser.cleanPageTitle("Top 50: All Music | Free Listening on SoundCloud")
                == "Top 50: All Music"
        )
        #expect(
            SoundCloudPageParser.cleanPageTitle("My Playlist on SoundCloud")
                == "My Playlist"
        )
        #expect(
            SoundCloudPageParser.cleanPageTitle("  Daily Drops - SoundCloud  ")
                == "Daily Drops"
        )
        #expect(
            SoundCloudPageParser.cleanPageTitle("SoundCloud")
                == "SoundCloud"
        )
        // Multiline DOM title with glued PRIVATE badge and subtitle
        #expect(
            SoundCloudPageParser.cleanPageTitle("Weekly WavePRIVATE\nMade for matsuokashuhei")
                == "Weekly Wave"
        )
        #expect(
            SoundCloudPageParser.cleanPageTitle("Daily Drops\nMade for user")
                == "Daily Drops"
        )
        // Normal titles containing "Private" or standalone "PRIVATE" are not mangled
        #expect(
            SoundCloudPageParser.cleanPageTitle("Private Dancer")
                == "Private Dancer"
        )
        #expect(
            SoundCloudPageParser.cleanPageTitle("PRIVATE")
                == "PRIVATE"
        )
    }

    @Test func avatarDetectionAndBestArtworkSelection() {
        #expect(SoundCloudPageParser.isAvatarArtworkURL("https://i1.sndcdn.com/avatars-AFzEOknTpK0TNMdj-DOPQ8A-t120x120.jpg"))
        #expect(SoundCloudPageParser.isAvatarArtworkURL("https://a1.sndcdn.com/images/default_avatar_large.png"))
        #expect(!SoundCloudPageParser.isAvatarArtworkURL("https://al.sndcdn.com/labs-951c47f3-0-t1080x1080.jpg?q=abc"))
        #expect(!SoundCloudPageParser.isAvatarArtworkURL("https://i1.sndcdn.com/artworks-000183667825-1rpjus-t500x500.jpg"))

        // Skips user avatar and tracking pixels, unwraps CSS url(), returns playlist artwork
        let picked = SoundCloudPageParser.selectBestArtworkURL(from: [
            #"url("https://i1.sndcdn.com/avatars-AFzEOknTpK0TNMdj-DOPQ8A-t120x120.jpg")"#,
            "https://cdn.cookielaw.org/logos/static/ot_company_logo.png",
            "https://ams-pageview-public.s3.amazonaws.com/1x1-pixel.png?id=1",
            #"url("https://al.sndcdn.com/labs-951c47f3-0-t1080x1080.jpg?q=abc")"#,
            "https://al.sndcdn.com/labs-951c47f3-0-t500x500.jpg?q=abc",
        ])
        #expect(picked == "https://al.sndcdn.com/labs-951c47f3-0-t1080x1080.jpg?q=abc")

        // Upgrades low-res artworks-* URLs to t500x500
        let upgraded = SoundCloudPageParser.selectBestArtworkURL(from: [
            "https://i1.sndcdn.com/avatars-123-t120x120.jpg",
            "https://i1.sndcdn.com/artworks-000183667825-1rpjus-t120x120.jpg",
        ])
        #expect(upgraded == "https://i1.sndcdn.com/artworks-000183667825-1rpjus-t500x500.jpg")

        // Returns nil when only avatars or invalid values exist
        #expect(SoundCloudPageParser.selectBestArtworkURL(from: [
            "none",
            "https://i1.sndcdn.com/avatars-123-t120x120.jpg",
        ]) == nil)
    }

    @Test func upgradeArtworkResolutionOnlyUpgradesLowResArtworks() {
        #expect(
            SoundCloudPageParser.upgradeArtworkResolution("https://i1.sndcdn.com/artworks-001-large.jpg")
                == "https://i1.sndcdn.com/artworks-001-t500x500.jpg"
        )
        #expect(
            SoundCloudPageParser.upgradeArtworkResolution("https://i1.sndcdn.com/artworks-001-t500x500.jpg")
                == "https://i1.sndcdn.com/artworks-001-t500x500.jpg"
        )
        #expect(
            SoundCloudPageParser.upgradeArtworkResolution("https://al.sndcdn.com/labs-951c47f3-0-t1080x1080.jpg?q=abc")
                == "https://al.sndcdn.com/labs-951c47f3-0-t1080x1080.jpg?q=abc"
        )
    }

    @Test func extractCSSBackgroundImageURLParsesQuotesAndUnquoted() {
        #expect(
            SoundCloudPageParser.extractCSSBackgroundImageURL(#"url("https://i1.sndcdn.com/artworks-001-t500x500.jpg")"#)
                == "https://i1.sndcdn.com/artworks-001-t500x500.jpg"
        )
        #expect(
            SoundCloudPageParser.extractCSSBackgroundImageURL("url('https://i1.sndcdn.com/artworks-002-large.jpg')")
                == "https://i1.sndcdn.com/artworks-002-large.jpg"
        )
        #expect(
            SoundCloudPageParser.extractCSSBackgroundImageURL("url(https://i1.sndcdn.com/artworks-003.jpg)")
                == "https://i1.sndcdn.com/artworks-003.jpg"
        )
        #expect(
            SoundCloudPageParser.extractCSSBackgroundImageURL(#"linear-gradient(#000, #fff), url("https://i1.sndcdn.com/artworks-004.jpg")"#)
                == "https://i1.sndcdn.com/artworks-004.jpg"
        )
        #expect(SoundCloudPageParser.extractCSSBackgroundImageURL("none") == nil)
        #expect(SoundCloudPageParser.extractCSSBackgroundImageURL("") == nil)
    }
}

struct SoundCloudModelAndPlaybackTests {

    @Test func mediaEntryRoundTripForSoundCloudTrackAndPlaylist() throws {
        let track = MediaEntry(
            kind: .track,
            provider: .soundcloud,
            id: "sc~forss~flickermood",
            title: "Flickermood",
            artist: "Forss",
            country: "",
            url: "https://soundcloud.com/forss/flickermood",
            artworkURL: "https://i1.sndcdn.com/artworks-000000000001-t500x500.jpg",
            addedAt: Date(timeIntervalSince1970: 1_700_000_000),
            slotIndex: 2
        )
        let encoded = try JSONEncoder().encode(track)
        let decoded = try JSONDecoder().decode(MediaEntry.self, from: encoded)
        #expect(decoded == track)
        #expect(decoded.provider == .soundcloud)
        #expect(decoded.kind == .track)
    }

    @Test func resolveUnifiedPrioritizesSoundCloudBetweenInAppAndMusicApp() {
        let inAppTrack = NowPlayingTrack(
            source: .appleMusicInApp, entryID: "am-1", albumTitle: nil,
            title: "AM Song", subtitle: "AM Artist", artworkURL: nil
        )
        let scTrack = NowPlayingTrack(
            source: .soundcloud, entryID: "sc~forss~flickermood", albumTitle: nil,
            title: "Flickermood", subtitle: "Forss", artworkURL: nil
        )
        let musicTrack = NowPlayingTrack(
            source: .musicApp, entryID: nil, albumTitle: "Album",
            title: "Music Song", subtitle: "Artist", artworkURL: nil
        )
        let spotifyTrack = NowPlayingTrack(
            source: .spotify, entryID: "sp-1", albumTitle: "Sp Album",
            title: "Sp Song", subtitle: "Sp Artist", artworkURL: nil
        )

        // Playing priority: inApp > soundcloud > musicApp > spotify
        #expect(
            NowPlayingState.resolveUnified(
                inApp: .playing(inAppTrack),
                musicApp: .playing(musicTrack),
                spotify: .playing(spotifyTrack),
                soundcloud: .playing(scTrack)
            ) == .playing(inAppTrack)
        )
        #expect(
            NowPlayingState.resolveUnified(
                inApp: .inactive,
                musicApp: .playing(musicTrack),
                spotify: .playing(spotifyTrack),
                soundcloud: .playing(scTrack)
            ) == .playing(scTrack)
        )

        // Paused priority: inApp > soundcloud > musicApp > spotify
        #expect(
            NowPlayingState.resolveUnified(
                inApp: .inactive,
                musicApp: .paused(musicTrack),
                spotify: .paused(spotifyTrack),
                soundcloud: .paused(scTrack)
            ) == .paused(scTrack)
        )

        // Playing always beats paused regardless of source order
        #expect(
            NowPlayingState.resolveUnified(
                inApp: .paused(inAppTrack),
                musicApp: .inactive,
                spotify: .inactive,
                soundcloud: .playing(scTrack)
            ) == .playing(scTrack)
        )

        // Default argument backward compatibility (3 arguments)
        #expect(
            NowPlayingState.resolveUnified(
                inApp: .inactive,
                musicApp: .inactive,
                spotify: .playing(spotifyTrack)
            ) == .playing(spotifyTrack)
        )
    }

    @Test func matchingEntryMatchesSoundCloudByEntryID() {
        let scEntry = MediaEntry(
            kind: .track,
            provider: .soundcloud,
            id: "sc~forss~flickermood",
            title: "Flickermood",
            artist: "Forss",
            country: "",
            url: "https://soundcloud.com/forss/flickermood",
            artworkURL: "",
            addedAt: Date(timeIntervalSince1970: 1_700_000_000),
            slotIndex: 0
        )
        let matchedTrack = NowPlayingTrack(
            source: .soundcloud,
            entryID: "sc~forss~flickermood",
            albumTitle: nil,
            title: "Flickermood",
            subtitle: "Forss",
            artworkURL: nil
        )
        #expect(matchedTrack.matchingEntry(in: [scEntry]) == scEntry)

        let unmatchedTrack = NowPlayingTrack(
            source: .soundcloud,
            entryID: nil,
            albumTitle: "Flickermood",
            title: "Flickermood",
            subtitle: "Forss",
            artworkURL: nil
        )
        #expect(unmatchedTrack.matchingEntry(in: [scEntry]) == nil)
    }

    @Test func playlistRefreshLogicExcludesTracksAndIncludesSoundCloudPlaylists() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let scTrack = MediaEntry(
            kind: .track,
            provider: .soundcloud,
            id: "sc~forss~flickermood",
            title: "Flickermood",
            artist: "Forss",
            country: "",
            url: "https://soundcloud.com/forss/flickermood",
            artworkURL: "https://example.com/1.jpg",
            addedAt: now,
            slotIndex: 0
        )
        let scPlaylist = MediaEntry(
            kind: .playlist,
            provider: .soundcloud,
            id: "sc~forss~sets~soulhack",
            title: "Soulhack",
            artist: "Forss",
            country: "",
            url: "https://soundcloud.com/forss/sets/soulhack",
            artworkURL: "https://example.com/2.jpg",
            addedAt: now,
            slotIndex: 1
        )
        let targets = PlaylistRefreshLogic.selectAutoRefreshTargets(
            from: [scTrack, scPlaylist],
            now: now
        )
        #expect(targets.map(\.id) == ["sc~forss~sets~soulhack"])
    }
}
