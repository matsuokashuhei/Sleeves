import Foundation
import os

/// SoundCloud の公開 oEmbed エンドポイントからトラック・プレイリスト（セット）の
/// メタデータを取得する。認証・API キーは不要。
/// - `https://soundcloud.com/oembed?format=json&url=<canonical>`
enum SoundCloudCatalogClient {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "SoundCloud")

    enum CatalogError: LocalizedError {
        case invalidID
        case notFound
        case signInRequired
        case network(String)

        var errorDescription: String? {
            switch self {
            case .invalidID:
                return String(localized: "The SoundCloud URL format was not recognized.")
            case .notFound:
                return String(localized: "Not found on SoundCloud.")
            case .signInRequired:
                return String(localized: "Sign in to SoundCloud in Settings to add this playlist.")
            case .network(let detail):
                return String(localized: "Could not fetch from SoundCloud: \(detail)")
            }
        }
    }

    private struct OEmbedResponse: Decodable {
        let title: String
        let authorName: String?
        let thumbnailURL: String?
        let html: String?

        private enum CodingKeys: String, CodingKey {
            case title
            case authorName = "author_name"
            case thumbnailURL = "thumbnail_url"
            case html
        }
    }

    /// parse 済みの SoundCloud URL から `MediaEntry` を組み立てる。
    /// - Parameter ignoreCache: true のときは URLRequest に `.reloadIgnoringLocalCacheData` を設定する。
    static func fetch(_ parsed: MediaURLParser.Parsed, ignoreCache: Bool = false) async throws -> MediaEntry {
        guard let canonical = SoundCloudPageParser.canonicalURL(fromID: parsed.id) else {
            logger.error("fetch invalid SoundCloud id=\(parsed.id, privacy: .public)")
            throw CatalogError.invalidID
        }

        logger.notice("fetch start kind=\(parsed.kind.rawValue, privacy: .public) id=\(parsed.id, privacy: .public) url=\(canonical, privacy: .public) ignoreCache=\(ignoreCache, privacy: .public)")

        if SoundCloudPageParser.isDiscoverSetID(parsed.id) {
            logger.notice("fetch: Discover set detected; using authenticated web metadata path id=\(parsed.id, privacy: .public)")
            return try await fetchViaAuthenticatedWeb(canonical: canonical, parsed: parsed)
        }

        do {
            let oembed = try await fetchOEmbed(canonical: canonical, ignoreCache: ignoreCache)
            let cleanedTitle = SoundCloudPageParser.cleanTitle(
                oEmbedTitle: oembed.title,
                authorName: oembed.authorName
            )
            let artist = oembed.authorName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let artworkURL = oembed.thumbnailURL ?? ""

            if let html = oembed.html,
               let resourceURL = SoundCloudPageParser.extractWidgetResourceURL(fromOEmbedHTML: html) {
                logger.notice("oEmbed widget resource url=\(resourceURL, privacy: .public)")
            }

            let entry = MediaEntry(
                kind: parsed.kind,
                provider: .soundcloud,
                id: parsed.id,
                title: cleanedTitle,
                artist: artist,
                country: "",
                url: canonical,
                artworkURL: artworkURL,
                addedAt: .now
            )
            logger.notice("fetch ok title=\(entry.title, privacy: .public) artist=\(entry.artist, privacy: .public) artwork=\(entry.artworkURL, privacy: .public)")
            return entry
        } catch CatalogError.notFound {
            logger.notice("fetch: oEmbed returned notFound; checking SoundCloud sign-in for web fallback id=\(parsed.id, privacy: .public)")
            return try await fetchViaAuthenticatedWeb(canonical: canonical, parsed: parsed)
        } catch {
            logger.error("fetch failed id=\(parsed.id, privacy: .public): \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    private static func fetchViaAuthenticatedWeb(canonical: String, parsed: MediaURLParser.Parsed) async throws -> MediaEntry {
        let signedIn = await SoundCloudAuthManager.shared.refreshAuthStatus()
        guard signedIn else {
            logger.error("fetch requires SoundCloud sign-in id=\(parsed.id, privacy: .public)")
            throw CatalogError.signInRequired
        }
        do {
            return try await SoundCloudWebMetadataFetcher.fetch(url: canonical, parsed: parsed)
        } catch {
            logger.error("web metadata fetch failed id=\(parsed.id, privacy: .public): \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    private static func fetchOEmbed(canonical: String, ignoreCache: Bool) async throws -> OEmbedResponse {
        var components = URLComponents(string: "https://soundcloud.com/oembed")!
        components.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "url", value: canonical),
        ]
        guard let url = components.url else {
            throw CatalogError.network("failed to build oEmbed URL")
        }

        logger.notice("oEmbed GET \(url.absoluteString, privacy: .public) ignoreCache=\(ignoreCache, privacy: .public)")
        var request = URLRequest(url: url)
        if ignoreCache {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CatalogError.network("no HTTP response")
        }
        guard http.statusCode == 200 else {
            logger.error("oEmbed status=\(http.statusCode, privacy: .public) url=\(canonical, privacy: .public)")
            throw CatalogError.notFound
        }
        guard let decoded = try? JSONDecoder().decode(OEmbedResponse.self, from: data) else {
            throw CatalogError.network("oEmbed response not decodable")
        }
        return decoded
    }
}
