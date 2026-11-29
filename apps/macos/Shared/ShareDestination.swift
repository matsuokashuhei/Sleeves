//
//  ShareDestination.swift
//  Sleeves
//
//  SNS カスタム共有先（X / Instagram / Threads / Facebook）
//  およびシステム共有サービス除外の純ロジック。
//  URL 組み立て・キャプション生成・一時 PNG ファイル名生成・除外判定を担当する。
//  AppKit / SwiftUI に依存せず、SleevesTests から直接テスト可能。
//

import Foundation

/// カスタム共有サービスの送信先。
enum ShareDestination: String, CaseIterable, Sendable {
    case x
    case instagram
    case threads
    case facebook

    /// メニューに表示するサービス名（固有名詞のためローカライズしない）。
    var displayTitle: String {
        switch self {
        case .x:
            return "X"
        case .instagram:
            return "Instagram"
        case .threads:
            return "Threads"
        case .facebook:
            return "Facebook"
        }
    }

    /// Instagram Web トップ URL。
    static let instagramURL = URL(string: "https://www.instagram.com/")!

    /// 一時共有スナップショットを保存するサブディレクトリ名。
    static let temporaryShareDirectoryName = "Sleeves-Share"

    /// 共有ピッカーから除外するシステム共有サービスの既知タイトル一覧（全7対応言語）。
    /// 対象: AirDrop / Mail / Notes / Reminders / Shortcuts。
    /// 実行時には `NSSharingService(named:)` から取得した現在ロケールのタイトルとも併用する。
    static let excludedSystemServiceTitles: Set<String> = [
        // AirDrop
        "AirDrop", "エアドロップ", "隔空投送",
        // Mail
        "Mail", "メール", "Correo", "메일", "邮件",
        // Notes
        "Notes", "メモ", "Notizen", "Notas", "메모", "备忘录",
        // Reminders
        "Reminders", "リマインダー", "Erinnerungen", "Recordatorios", "Rappels", "미리 알림", "提醒事项",
        // Shortcuts
        "Shortcuts", "ショートカット", "Kurzbefehle", "Atajos", "Raccourcis", "단축어", "快捷指令",
    ]

    private static let normalizedExcludedSystemServiceTitles: Set<String> = Set(
        excludedSystemServiceTitles.map { normalizeServiceTitle($0) }
    )

    /// 指定タイトルのシステム共有サービスを除外すべきか判定する。
    /// `additionalExcludedTitles` には `NSSharingService(named:)` から得た現在ロケールのタイトルを渡す。
    static func isExcludedSystemService(
        title: String,
        additionalExcludedTitles: Set<String> = []
    ) -> Bool {
        let normalized = normalizeServiceTitle(title)
        guard !normalized.isEmpty else { return false }
        if normalizedExcludedSystemServiceTitles.contains(normalized) {
            return true
        }
        return additionalExcludedTitles.contains { normalizeServiceTitle($0) == normalized }
    }

    private static func normalizeServiceTitle(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// X の投稿インテント URL (`https://x.com/intent/post?text=...&url=...`) を組み立てる。
    static func xIntentURL(message: String, appURL: URL) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "x.com"
        components.path = "/intent/post"
        components.queryItems = [
            URLQueryItem(name: "text", value: message),
            URLQueryItem(name: "url", value: appURL.absoluteString),
        ]
        return components.url
    }

    /// Threads の投稿インテント URL (`https://www.threads.net/intent/post?text=...`) を組み立てる。
    static func threadsIntentURL(message: String, appURL: URL) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.threads.net"
        components.path = "/intent/post"
        components.queryItems = [
            URLQueryItem(name: "text", value: instagramCaption(message: message, appURL: appURL)),
        ]
        return components.url
    }

    /// Facebook の共有ダイアログ URL (`https://www.facebook.com/sharer/sharer.php?u=...&quote=...`) を組み立てる。
    static func facebookShareURL(message: String, appURL: URL) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.facebook.com"
        components.path = "/sharer/sharer.php"
        components.queryItems = [
            URLQueryItem(name: "u", value: appURL.absoluteString),
            URLQueryItem(name: "quote", value: message),
        ]
        return components.url
    }

    /// Instagram 用にクリップボードへコピーするキャプション（および Threads の本文）を組み立てる。
    static func instagramCaption(message: String, appURL: URL) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return appURL.absoluteString
        }
        return "\(trimmed) \(appURL.absoluteString)"
    }

    /// 一時保存するスナップショット PNG のファイル名 (`Sleeves-Shelf-YYYYMMDD-HHmmss.png`) を生成する。
    static func snapshotFileName(
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "Sleeves-Shelf-\(formatter.string(from: date)).png"
    }

    /// 一時共有ディレクトリ配下のスナップショット PNG 保存先 URL を生成する。
    static func temporarySnapshotURL(
        baseDirectory: URL = FileManager.default.temporaryDirectory,
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> URL {
        baseDirectory
            .appendingPathComponent(temporaryShareDirectoryName, isDirectory: true)
            .appendingPathComponent(
                snapshotFileName(date: date, timeZone: timeZone),
                isDirectory: false
            )
    }
}
