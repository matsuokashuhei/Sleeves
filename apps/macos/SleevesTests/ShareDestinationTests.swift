//
//  ShareDestinationTests.swift
//  SleevesTests
//
//  Unit tests for custom share URL/caption/filename builders
//  and system share service exclusion.
//

import Foundation
import Testing

struct ShareDestinationTests {

    private let sampleMessage = "Now on my shelf #Sleeves"
    private let sampleAppURL = URL(string: "https://apps.apple.com/app/id6838206412")!

    // MARK: - Display Titles

    @Test func displayTitlesMatchBrandNames() {
        #expect(ShareDestination.allCases == [.x, .instagram, .threads, .facebook])
        #expect(ShareDestination.x.displayTitle == "X")
        #expect(ShareDestination.instagram.displayTitle == "Instagram")
        #expect(ShareDestination.threads.displayTitle == "Threads")
        #expect(ShareDestination.facebook.displayTitle == "Facebook")
    }

    // MARK: - X Intent URL

    @Test func xIntentURLBuildsValidEndpointAndEncodesQueryItems() throws {
        let url = try #require(
            ShareDestination.xIntentURL(message: sampleMessage, appURL: sampleAppURL)
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.scheme == "https")
        #expect(components.host == "x.com")
        #expect(components.path == "/intent/post")

        let queryItems = try #require(components.queryItems)
        #expect(queryItems.first(where: { $0.name == "text" })?.value == sampleMessage)
        #expect(queryItems.first(where: { $0.name == "url" })?.value == sampleAppURL.absoluteString)
        // '#' in '#Sleeves' must be percent-encoded in the query string, not treated as a URL fragment
        #expect(components.fragment == nil)
        #expect(url.absoluteString.contains("%23Sleeves"))
    }

    @Test func xIntentURLSafelyEncodesSpecialCharactersAndUnicode() throws {
        let message = "My records & playlists 🎵 #Sleeves?foo=bar"
        let url = try #require(
            ShareDestination.xIntentURL(message: message, appURL: sampleAppURL)
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let textValue = components.queryItems?.first(where: { $0.name == "text" })?.value
        #expect(textValue == message)
    }

    // MARK: - Threads / Facebook URLs

    @Test func threadsIntentURLCombinesMessageAndAppURLAndEncodesHash() throws {
        let url = try #require(
            ShareDestination.threadsIntentURL(message: sampleMessage, appURL: sampleAppURL)
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.scheme == "https")
        #expect(components.host == "www.threads.net")
        #expect(components.path == "/intent/post")
        #expect(components.fragment == nil)
        #expect(url.absoluteString.contains("%23Sleeves"))

        let text = components.queryItems?.first(where: { $0.name == "text" })?.value
        #expect(text == "Now on my shelf #Sleeves https://apps.apple.com/app/id6838206412")
    }

    @Test func facebookShareURLSetsUAndQuoteQueryItemsAndEncodesHash() throws {
        let url = try #require(
            ShareDestination.facebookShareURL(message: sampleMessage, appURL: sampleAppURL)
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.scheme == "https")
        #expect(components.host == "www.facebook.com")
        #expect(components.path == "/sharer/sharer.php")
        #expect(components.fragment == nil)
        #expect(url.absoluteString.contains("%23Sleeves"))

        let queryItems = try #require(components.queryItems)
        #expect(queryItems.first(where: { $0.name == "u" })?.value == sampleAppURL.absoluteString)
        #expect(queryItems.first(where: { $0.name == "quote" })?.value == sampleMessage)
    }

    // MARK: - Instagram URL & Caption

    @Test func instagramURLPointsToInstagramWebRoot() {
        #expect(ShareDestination.instagramURL.absoluteString == "https://www.instagram.com/")
    }

    @Test func instagramCaptionCombinesMessageAndAppURL() {
        let caption = ShareDestination.instagramCaption(
            message: sampleMessage,
            appURL: sampleAppURL
        )
        #expect(caption == "Now on my shelf #Sleeves https://apps.apple.com/app/id6838206412")
    }

    @Test func instagramCaptionFallsBackToAppURLWhenMessageIsBlank() {
        let caption = ShareDestination.instagramCaption(
            message: "   \n  ",
            appURL: sampleAppURL
        )
        #expect(caption == sampleAppURL.absoluteString)
    }

    // MARK: - Snapshot Filename & Temp Path

    @Test func snapshotFileNameUsesDeterministicTimestampFormat() throws {
        var calendar = Calendar(identifier: .gregorian)
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        calendar.timeZone = utc
        let date = try #require(
            calendar.date(from: DateComponents(
                year: 2026, month: 11, day: 29, hour: 5, minute: 8, second: 9
            ))
        )

        let fileName = ShareDestination.snapshotFileName(date: date, timeZone: utc)
        #expect(fileName == "Sleeves-Shelf-20261129-050809.png")
    }

    @Test func temporarySnapshotURLPlacesFileInsideSleevesShareDirectory() throws {
        let baseDir = URL(fileURLWithPath: "/tmp/sleeves-unit-test", isDirectory: true)
        var calendar = Calendar(identifier: .gregorian)
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        calendar.timeZone = utc
        let date = try #require(
            calendar.date(from: DateComponents(
                year: 2026, month: 1, day: 2, hour: 13, minute: 45, second: 0
            ))
        )

        let fileURL = ShareDestination.temporarySnapshotURL(
            baseDirectory: baseDir,
            date: date,
            timeZone: utc
        )
        #expect(fileURL.path == "/tmp/sleeves-unit-test/Sleeves-Share/Sleeves-Shelf-20260102-134500.png")
        #expect(fileURL.deletingLastPathComponent().lastPathComponent == ShareDestination.temporaryShareDirectoryName)
    }

    // MARK: - System Service Exclusion

    @Test func systemServiceExclusionMatchesExcludedTargetsAcrossLocales() {
        let shouldExclude = [
            // English
            "AirDrop", "Mail", "Notes", "Reminders", "Shortcuts",
            // Case / whitespace tolerance
            " airdrop ", "MAIL",
            // Japanese
            "エアドロップ", "メール", "メモ", "リマインダー", "ショートカット",
            // German
            "Notizen", "Erinnerungen", "Kurzbefehle",
            // Spanish
            "Correo", "Notas", "Recordatorios", "Atajos",
            // French
            "Rappels", "Raccourcis",
            // Korean
            "메일", "메모", "미리 알림", "단축어",
            // Simplified Chinese
            "隔空投送", "邮件", "备忘录", "提醒事项", "快捷指令",
        ]

        for title in shouldExclude {
            #expect(
                ShareDestination.isExcludedSystemService(title: title),
                "Expected '\(title)' to be excluded"
            )
        }
    }

    @Test func systemServiceExclusionSupportsRuntimeLocalizedTitles() {
        let runtimeTitles: Set<String> = ["Promemoria", "Comandi Rapidi"]
        #expect(
            ShareDestination.isExcludedSystemService(
                title: "Promemoria",
                additionalExcludedTitles: runtimeTitles
            )
        )
        #expect(
            ShareDestination.isExcludedSystemService(
                title: "  comandi rapidi ",
                additionalExcludedTitles: runtimeTitles
            )
        )
    }

    @Test func systemServiceExclusionKeepsMessagesFreeformJournalCopyAndCustomServices() {
        let shouldKeep = [
            "Messages", "メッセージ", "Nachrichten", "Mensajes", "메시지", "信息",
            "Freeform", "フリーボード", "无边记",
            "Journal", "ジャーナル",
            "Copy", "コピー", "Kopieren", "Copiar", "Copier", "복사", "拷贝",
            "X", "Instagram", "Threads", "Facebook",
            "",
        ]

        for title in shouldKeep {
            #expect(
                !ShareDestination.isExcludedSystemService(title: title),
                "Expected '\(title)' NOT to be excluded"
            )
        }
    }
}
