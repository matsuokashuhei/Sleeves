import Foundation

/// プレイリスト自動更新・手動更新に関する UI・ネットワーク非依存の純ロジック。
/// SleevesTests から直接コンパイルして検証できるように Shared/ に分離している。
enum PlaylistRefreshLogic {

    /// 自動更新の既定クールダウン間隔（6時間）
    static let defaultInterval: TimeInterval = 6 * 60 * 60

    /// 定期タイマーのチェック周期（30分）。
    /// クールダウン（6時間）より十分短くすることで、初回チェック完了時刻とのズレによる
    /// 実質 12 時間化を防ぎつつ、各エントリの 6 時間クールダウンは `shouldRefresh` で制御する。
    static let periodicCheckInterval: TimeInterval = 30 * 60

    /// 取得・画像ダウンロード失敗時の短いバックオフ間隔（5分）。
    /// 失敗を 6 時間ロックせず次回チェックで再試行可能にしつつ、
    /// ウィンドウアクティブ化連打時の連続ネットワーク発行を抑止する。
    static let defaultFailureBackoff: TimeInterval = 5 * 60

    /// CLI 実行時に自動更新を抑止する起動引数
    static let suppressedLaunchArguments: Set<String> = [
        "--catalog-test",
        "--share-preview",
    ]

    /// 全シェルフ横断で同一エントリを識別する複合キー。
    /// ID 空間は provider ごとに独立しているため (provider, id) で一意にする。
    struct EntryKey: Hashable, Sendable {
        let provider: MediaEntry.Provider
        let id: String

        init(provider: MediaEntry.Provider, id: String) {
            self.provider = provider
            self.id = id
        }

        init(entry: MediaEntry) {
            self.provider = entry.provider
            self.id = entry.id
        }
    }

    /// メタデータマージの結果。
    struct MergeResult: Equatable {
        /// 既存エントリに取得結果をマージしたエントリ（slotIndex 等を保持）
        let entry: MediaEntry
        /// 有効な artworkURL が既存値から変化したか
        let artworkURLChanged: Bool
        /// entry 全体として既存値から何らかの変化があったか
        let metadataChanged: Bool
    }

    /// 起動引数に基づきバックグラウンド自動更新を抑止すべきかを判定する。
    static func shouldSuppressAutoRefresh(arguments: [String]) -> Bool {
        arguments.contains { suppressedLaunchArguments.contains($0) }
    }

    /// クールダウン・失敗バックオフ判定。
    /// - `lastCheckedAt == nil` かつ `lastFailedAt == nil`（起動後初回など）は即時実行を許可（true）。
    /// - 前回成功（`lastCheckedAt`）からの経過時間が `interval` 未満なら false（6時間クールダウン）。
    /// - 前回失敗（`lastFailedAt`）からの経過時間が `failureBackoff` 未満なら false（短い失敗バックオフ）。
    /// - システム時計の巻き戻し等（経過時間が負）は false（クールダウン中扱い）。
    static func shouldRefresh(
        lastCheckedAt: Date?,
        lastFailedAt: Date? = nil,
        now: Date,
        interval: TimeInterval = defaultInterval,
        failureBackoff: TimeInterval = defaultFailureBackoff
    ) -> Bool {
        if let lastCheckedAt, now.timeIntervalSince(lastCheckedAt) < max(0, interval) {
            return false
        }
        if let lastFailedAt, now.timeIntervalSince(lastFailedAt) < max(0, failureBackoff) {
            return false
        }
        return true
    }

    /// 複数シェルフのエントリ群から自動更新対象のプレイリストを抽出し、
    /// `(provider, id)` で重複排除した代表エントリ一覧を返す。
    /// - `kind == .playlist` のみを対象とし、`.album` は除外する。
    /// - `inFlight` に含まれるキーは除外する。
    /// - クールダウンまたは失敗バックオフ未経過（`shouldRefresh == false`）のキーは除外する。
    /// - 入力の出現順序を維持する（決定的な順序）。
    static func selectAutoRefreshTargets(
        from entries: [MediaEntry],
        lastCheckedAt: [EntryKey: Date] = [:],
        lastFailedAt: [EntryKey: Date] = [:],
        inFlight: Set<EntryKey> = [],
        now: Date,
        interval: TimeInterval = defaultInterval,
        failureBackoff: TimeInterval = defaultFailureBackoff
    ) -> [MediaEntry] {
        var seen = Set<EntryKey>()
        var targets: [MediaEntry] = []
        for entry in entries {
            guard entry.kind == .playlist else { continue }
            let key = EntryKey(entry: entry)
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            guard !inFlight.contains(key) else { continue }
            guard shouldRefresh(
                lastCheckedAt: lastCheckedAt[key],
                lastFailedAt: lastFailedAt[key],
                now: now,
                interval: interval,
                failureBackoff: failureBackoff
            ) else {
                continue
            }
            targets.append(entry)
        }
        return targets
    }

    /// 既存の `MediaEntry` に最新の取得結果 `fetched` を安全にマージする。
    /// - 不変項目（`kind`, `provider`, `id`, `country`, `url`, `addedAt`, `slotIndex`）は
    ///   必ず `existing` の値を維持する。
    /// - `fetched` の `title` / `artist` / `artworkURL` が空文字（または空白のみ）の場合は
    ///   `existing` の値を維持し、空文字で上書きしない。
    /// - `preserveExistingArtworkURL == true` の場合（画像ダウンロード失敗時など）は、
    ///   `artworkURL` を `existing` のまま維持して次回チェックで再試行できるようにする。
    static func merge(
        existing: MediaEntry,
        fetched: MediaEntry,
        preserveExistingArtworkURL: Bool = false
    ) -> MergeResult {
        var merged = existing
        if !fetched.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            merged.title = fetched.title
        }
        if !fetched.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            merged.artist = fetched.artist
        }
        if !preserveExistingArtworkURL,
           !fetched.artworkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            merged.artworkURL = fetched.artworkURL
        }
        let artworkURLChanged = merged.artworkURL != existing.artworkURL
        let metadataChanged = merged != existing
        return MergeResult(
            entry: merged,
            artworkURLChanged: artworkURLChanged,
            metadataChanged: metadataChanged
        )
    }

    /// 自動更新時に画像ダウンロードが必要かどうかを判定する。
    /// `artworkURL` が変化したか、ローカル画像ファイルが欠落している場合に true。
    static func needsArtworkDownload(
        artworkURLChanged: Bool,
        localArtworkExists: Bool,
        effectiveArtworkURL: String
    ) -> Bool {
        guard !effectiveArtworkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return artworkURLChanged || !localArtworkExists
    }
}
