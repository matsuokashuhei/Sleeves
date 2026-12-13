import Foundation
import MusicKit
import os

/// シェルフ(=ウィンドウ)の集合を管理する。
/// シェルフごとにShelfStoreを1つ持ち、登録データ/表示設定は
/// Application Support/Sleeves/Shelves/<shelfID>/ 下に保存する。
/// shelves.json にシェルフIDの一覧を保存し、次回起動時に
/// 全シェルフのウィンドウを開き直す(ウィンドウを閉じてもシェルフは残る)。
@MainActor
final class ShelfManager: ObservableObject {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Shelf")

    static let shared = ShelfManager()

    /// 登録済みシェルフのID(作成順)。shelves.json に永続化される
    @Published private(set) var shelfIDs: [String]
    /// 最後にキーになったシェルフウィンドウのストア。
    /// 設定画面はこれを編集する(「設定はフォーカスしているウィンドウで有効」)
    @Published private(set) var focusedStore: ShelfStore?
    /// シェルフウィンドウを開くアクション。ShelfViewが環境の
    /// openWindow(id:value:)を保持する(⇧⌘Nコマンドなど環境が
    /// 取れない場所から開くための退避。引数はシェルフID)
    var openShelfWindow: ((String) -> Void)?

    private var stores: [String: ShelfStore] = [:]
    /// 現在開いているシェルフウィンドウのID。
    /// 復元時の二重オープン防止と、値を持たないウィンドウが
    /// 重複かどうかの判定に使う
    private(set) var openShelfIDs: Set<String> = []
    /// openWindowを発行済みだがビューのアタッチ(noteWindowOpened)が
    /// まだのID。復元の遅延オープンが重複発行するのを防ぐ
    private var pendingOpenIDs: Set<String> = []
    private enum InFlightRefreshMode {
        case auto
        case manual
    }

    /// エントリごとの前回プレイリスト自動チェック成功時刻（6時間クールダウン判定用）。
    /// 起動後初回は nil となるため即時実行される。
    private var lastPlaylistRefreshByKey: [PlaylistRefreshLogic.EntryKey: Date] = [:]
    /// エントリごとの前回自動チェック失敗時刻（短い失敗バックオフ判定用。成功時にクリア）
    private var lastFailedRefreshByKey: [PlaylistRefreshLogic.EntryKey: Date] = [:]
    /// 現在メタデータ取得・アートワーク更新が進行中またはバッチ待機中の `(provider, id)` と実行モード
    private var inFlightRefreshModes: [PlaylistRefreshLogic.EntryKey: InFlightRefreshMode] = [:]
    /// 自動更新の実行中・待機中キーに対して手動「Refresh Artwork」が要求された場合の保留エントリ
    private var pendingManualRefreshEntries: [PlaylistRefreshLogic.EntryKey: MediaEntry] = [:]
    /// 常駐中の定期プレイリスト更新タスク（シングルトンで 1 本だけ維持）
    private var periodicRefreshTask: Task<Void, Never>?

    private init() {
        // 旧名(Records)のデータディレクトリを先に移行してから
        // shelves.json等を読む(順序が逆だと旧データを見失う)
        ShelfStore.migrateLegacyDataDirectoryIfNeeded()
        Self.migrateLegacyFiles()
        shelfIDs = Self.loadShelfIDs()
        saveShelfIDs()
    }

    /// 起動時に開く値を持たないウィンドウが使うシェルフ
    var primaryShelfID: String { shelfIDs[0] }

    /// シェルフID→ストア。同じIDには常に同じインスタンスを返す
    func store(for shelfID: String) -> ShelfStore {
        if let store = stores[shelfID] { return store }
        let store = ShelfStore(shelfID: shelfID)
        stores[shelfID] = store
        return store
    }

    /// シェルフウィンドウがキーになった通知。設定画面の編集対象を切り替える
    func shelfWindowBecameKey(_ store: ShelfStore) {
        if focusedStore !== store {
            Self.logger.notice("focused shelf changed: \(store.shelfID, privacy: .public)")
            focusedStore = store
        }
    }

    /// 現在のシェルフ数が上限未満で新規作成できるか
    var canCreateShelf: Bool {
        ShelfLimits.current.canCreateShelf(currentCount: shelfIDs.count)
    }

    /// 新しいシェルフを作ってそのIDを返す(⇧⌘N / コンテキストメニュー)。
    /// 上限に達している場合は作成を拒否して nil を返す。
    /// ウィンドウを開くのは呼び出し側の役目(ShelfViewは自身のopenWindow
    /// 環境で、SleevesAppのコマンドはopenShelfWindow経由で開く)
    func createShelf() -> String? {
        guard canCreateShelf else {
            Self.logger.notice("createShelf refused: limit reached count=\(self.shelfIDs.count, privacy: .public) max=\(ShelfLimits.current.maxShelfCount, privacy: .public)")
            return nil
        }
        let id = "shelf-" + UUID().uuidString.prefix(8).lowercased()
        shelfIDs.append(id)
        Self.logger.notice("shelf created: \(id, privacy: .public) total=\(self.shelfIDs.count, privacy: .public)")
        saveShelfIDs()
        return id
    }

    /// シェルフウィンドウの開閉を記録する
    func noteWindowOpened(_ shelfID: String) {
        openShelfIDs.insert(shelfID)
        pendingOpenIDs.remove(shelfID)
    }

    func noteWindowClosed(_ shelfID: String) {
        openShelfIDs.remove(shelfID)
        if openShelfIDs.isEmpty {
            stopPeriodicPlaylistRefresh()
        }
    }

    /// まだウィンドウが開かれていないシェルフを開く。
    /// 値を持たないウィンドウ(起動時やドックアイコンでシステムが
    /// 作るもの)から呼ぶ。他のウィンドウがアタッチしてID登録を
    /// 済ませる時間を取るため少し遅延させる
    func openMissingShelfWindows(using openWindow: @escaping (String) -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            for id in self.shelfIDs
            where !self.openShelfIDs.contains(id) && !self.pendingOpenIDs.contains(id) {
                Self.logger.notice("opening missing shelf window: \(id, privacy: .public)")
                self.pendingOpenIDs.insert(id)
                openWindow(id)
            }
        }
    }

    /// シェルフを削除する。登録データと設定ファイルも消す。
    /// 最後の1枚は削除しない(シェルフ0枚の状態は作らない)
    func deleteShelf(_ shelfID: String) {
        guard shelfIDs.count > 1, let i = shelfIDs.firstIndex(of: shelfID) else {
            Self.logger.notice("deleteShelf refused: shelfID=\(shelfID, privacy: .public) count=\(self.shelfIDs.count, privacy: .public)")
            return
        }
        Self.logger.notice("shelf deleted: \(shelfID, privacy: .public)")
        shelfIDs.remove(at: i)
        stores.removeValue(forKey: shelfID)
        if focusedStore?.shelfID == shelfID { focusedStore = nil }
        do {
            try FileManager.default.removeItem(at: ShelfStore.shelfDirectory(shelfID))
        } catch {
            Self.logger.error("deleteShelf: dir removal failed: \(error.localizedDescription, privacy: .public)")
        }
        saveShelfIDs()
    }

    /// 他のシェルフ(閉じているもののファイルを含む)がそのエントリを
    /// 使っているか。アートワークファイルを消してよいかの判定に使う。
    /// (アートワークは全シェルフで共有するため)
    func isEntryUsedElsewhere(_ entryID: String, excluding shelfID: String) -> Bool {
        for id in shelfIDs where id != shelfID {
            let entries = stores[id]?.entries ?? ShelfStore.readFromDisk(shelfID: id)
            if entries.contains(where: { $0.id == entryID }) { return true }
        }
        return false
    }

    /// 現在開いているシェルフの表示中エントリIDの和集合
    /// (閉じたシェルフは含めない)。
    /// PlaybackMonitorの「アクティブエントリが非表示になったら止める」判定用
    var allVisibleEntryIDs: Set<String> {
        Set(
            openShelfIDs
                .compactMap { stores[$0] }
                .flatMap { $0.paddedSlots().compactMap(\.?.id) }
        )
    }

    /// 開いているシェルフのいずれかにSpotifyエントリが登録されているか。
    /// entries全体(slotIndex>=capacityの非表示エントリも含む)を見る。
    /// PlaybackMonitorのSpotifyポーリングをゲートするために使う —
    /// Spotify不使用のユーザーに毎2秒osascriptをspawnさせないため
    var anyOpenShelfHasSpotify: Bool {
        openShelfIDs
            .compactMap { stores[$0] }
            .contains { $0.entries.contains { $0.provider == .spotify } }
    }

    #if DEBUG
    /// 展示モードのON/OFF切替を生成済みの全シェルフストアへ即座に反映する。
    func applyShowcaseModeChange(enabled: Bool) {
        Self.logger.notice("applying showcase mode change to stores: enabled=\(enabled, privacy: .public) count=\(self.stores.count, privacy: .public)")
        for store in stores.values {
            if enabled {
                store.enterShowcaseMode()
            } else {
                store.exitShowcaseMode()
            }
        }
    }
    #endif

    // MARK: - プレイリスト・アートワーク更新

    private var isShowcaseModeActive: Bool {
        #if DEBUG
        ShowcaseMode.shared.isEnabled
        #else
        false
        #endif
    }

    private func isShowcaseEntry(_ entry: MediaEntry) -> Bool {
        #if DEBUG
        ShowcaseCatalog.isShowcaseEntry(entry)
        #else
        false
        #endif
    }

    /// ロード済みかつ展示モードでないシェルフストアのうち、指定 `(provider, id)` を持つものを返す。
    private func loadedStoresContaining(provider: MediaEntry.Provider, id: String) -> [ShelfStore] {
        shelfIDs.compactMap { idKey -> ShelfStore? in
            guard let store = stores[idKey], !store.isInShowcaseMode, store.contains(id, provider: provider) else {
                return nil
            }
            return store
        }
    }

    /// 常駐中の定期プレイリスト自動更新タイマーを 1 本だけ起動する。
    /// クールダウン（6 時間）より短い周期（30 分）でチェックを回すことで、
    /// 初回更新完了時刻とのズレによる実質 12 時間化を防ぎつつ、
    /// 各エントリの 6 時間クールダウンおよび 5 分失敗バックオフは `PlaylistRefreshLogic` で制御する。
    /// CLI 実行経路（--catalog-test / --share-preview）では起動しない。
    func startPeriodicPlaylistRefreshIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        guard !PlaylistRefreshLogic.shouldSuppressAutoRefresh(arguments: args) else {
            Self.logger.debug("periodic playlist refresh suppressed by CLI arguments")
            return
        }
        guard periodicRefreshTask == nil else { return }
        let checkInterval = PlaylistRefreshLogic.periodicCheckInterval
        Self.logger.notice("periodic playlist refresh timer started: checkInterval=\(Int(checkInterval), privacy: .public)s cooldown=\(Int(PlaylistRefreshLogic.defaultInterval), privacy: .public)s")
        periodicRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(checkInterval))
                guard !Task.isCancelled, let self else { break }
                guard !self.openShelfIDs.isEmpty else {
                    Self.logger.debug("periodic playlist refresh tick skipped: no open shelf windows")
                    continue
                }
                self.refreshPlaylistsIfNeeded(reason: "periodic-timer")
            }
        }
    }

    private func stopPeriodicPlaylistRefresh() {
        guard let task = periodicRefreshTask else { return }
        task.cancel()
        periodicRefreshTask = nil
        Self.logger.notice("periodic playlist refresh timer stopped: no open shelf windows")
    }

    /// 全ロード済みシェルフ横断でプレイリスト（Spotify / Apple Music）のアートワーク・メタデータ自動更新を行う。
    /// - アルバム（`kind == .album`）は対象外。
    /// - 同一 `(provider, id)` は 1 回だけ取得し、該当エントリを持つ全ロード済みシェルフへ反映する。
    /// - Apple Music は未認可時に `MusicAuthorization.request()` を呼ばずスキップする。
    /// - 成功時 6 時間クールダウン・失敗時 5 分バックオフ・`inFlightRefreshModes` による多重実行防止を適用する。
    func refreshPlaylistsIfNeeded(reason: String) {
        guard !isShowcaseModeActive else {
            Self.logger.debug("playlist auto refresh skipped in showcase mode: reason=\(reason, privacy: .public)")
            return
        }
        let args = ProcessInfo.processInfo.arguments
        guard !PlaylistRefreshLogic.shouldSuppressAutoRefresh(arguments: args) else {
            Self.logger.debug("playlist auto refresh suppressed by CLI arguments: reason=\(reason, privacy: .public)")
            return
        }

        var candidateEntries: [MediaEntry] = []
        for id in shelfIDs {
            guard let store = stores[id], !store.isInShowcaseMode else { continue }
            for entry in store.entries where !isShowcaseEntry(entry) {
                candidateEntries.append(entry)
            }
        }

        let now = Date()
        let targets = PlaylistRefreshLogic.selectAutoRefreshTargets(
            from: candidateEntries,
            lastCheckedAt: lastPlaylistRefreshByKey,
            lastFailedAt: lastFailedRefreshByKey,
            inFlight: Set(inFlightRefreshModes.keys),
            now: now,
            interval: PlaylistRefreshLogic.defaultInterval,
            failureBackoff: PlaylistRefreshLogic.defaultFailureBackoff
        )
        guard !targets.isEmpty else { return }

        // バックグラウンド自動更新では Apple Music の認可プロンプトを出さない
        let appleMusicStatus = MusicAuthorization.currentStatus
        let isAppleMusicAuthorized = (appleMusicStatus == .authorized)
        var runnableTargets: [MediaEntry] = []
        var skippedAppleMusicCount = 0
        for target in targets {
            if target.provider == .appleMusic && !isAppleMusicAuthorized {
                skippedAppleMusicCount += 1
                continue
            }
            runnableTargets.append(target)
        }
        if skippedAppleMusicCount > 0 {
            Self.logger.notice("playlist auto refresh skipped \(skippedAppleMusicCount, privacy: .public) Apple Music playlist(s): not authorized (status=\(appleMusicStatus.rawValue, privacy: .public), prompt suppressed) reason=\(reason, privacy: .public)")
        }
        guard !runnableTargets.isEmpty else { return }

        let keys = runnableTargets.map(PlaylistRefreshLogic.EntryKey.init(entry:))
        for key in keys {
            inFlightRefreshModes[key] = .auto
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            var remainingKeys = Set(keys)
            defer {
                for key in remainingKeys {
                    self.inFlightRefreshModes.removeValue(forKey: key)
                    if self.pendingManualRefreshEntries.removeValue(forKey: key) != nil {
                        Self.logger.notice("pending manual refresh cleared on auto refresh abort: provider=\(key.provider.rawValue, privacy: .public) id=\(key.id, privacy: .public)")
                    }
                }
            }
            Self.logger.notice("playlist auto refresh start: reason=\(reason, privacy: .public) count=\(runnableTargets.count, privacy: .public)")
            var updatedCount = 0
            var failedCount = 0
            for target in runnableTargets {
                let key = PlaylistRefreshLogic.EntryKey(entry: target)
                defer {
                    self.inFlightRefreshModes.removeValue(forKey: key)
                    self.pendingManualRefreshEntries.removeValue(forKey: key)
                    remainingKeys.remove(key)
                }
                guard !self.isShowcaseModeActive else {
                    Self.logger.notice("playlist auto refresh stopped: showcase mode activated reason=\(reason, privacy: .public)")
                    break
                }

                // バッチ順番待ち中に手動更新が要求されていれば、ここで手動設定へ昇格して 1 回で実行する
                if let manualEntry = self.pendingManualRefreshEntries.removeValue(forKey: key) {
                    self.inFlightRefreshModes[key] = .manual
                    Self.logger.notice("auto refresh promoted to manual refresh: provider=\(key.provider.rawValue, privacy: .public) id=\(key.id, privacy: .public)")
                    let manualOutcome = await self.performRefresh(
                        for: manualEntry,
                        forceArtworkDownload: true,
                        allowAuthorizationPrompt: true
                    )
                    self.recordManualOutcome(manualOutcome, for: key)
                    switch manualOutcome {
                    case .updated: updatedCount += 1
                    case .failed: failedCount += 1
                    case .unchanged, .skipped: break
                    }
                    continue
                }

                let outcome = await self.performRefresh(
                    for: target,
                    forceArtworkDownload: false,
                    allowAuthorizationPrompt: false
                )
                switch outcome {
                case .updated:
                    self.lastPlaylistRefreshByKey[key] = Date()
                    self.lastFailedRefreshByKey.removeValue(forKey: key)
                    updatedCount += 1
                case .unchanged:
                    self.lastPlaylistRefreshByKey[key] = Date()
                    self.lastFailedRefreshByKey.removeValue(forKey: key)
                case .failed:
                    self.lastFailedRefreshByKey[key] = Date()
                    failedCount += 1
                case .skipped:
                    break
                }

                // 自動更新の実行中に手動更新が要求されていたら、直後に強制手動更新を追走実行する
                if let manualEntry = self.pendingManualRefreshEntries.removeValue(forKey: key) {
                    guard !self.isShowcaseModeActive else {
                        Self.logger.notice("queued manual refresh skipped: showcase mode activated provider=\(key.provider.rawValue, privacy: .public) id=\(key.id, privacy: .public)")
                        break
                    }
                    self.inFlightRefreshModes[key] = .manual
                    Self.logger.notice("running queued manual refresh after auto refresh: provider=\(key.provider.rawValue, privacy: .public) id=\(key.id, privacy: .public)")
                    let manualOutcome = await self.performRefresh(
                        for: manualEntry,
                        forceArtworkDownload: true,
                        allowAuthorizationPrompt: true
                    )
                    self.recordManualOutcome(manualOutcome, for: key)
                    switch manualOutcome {
                    case .updated:
                        if case .updated = outcome { break }
                        updatedCount += 1
                    case .failed:
                        failedCount += 1
                    case .unchanged, .skipped:
                        break
                    }
                }
            }
            Self.logger.notice("playlist auto refresh finished: reason=\(reason, privacy: .public) checked=\(runnableTargets.count, privacy: .public) updated=\(updatedCount, privacy: .public) failed=\(failedCount, privacy: .public)")
        }
    }

    /// 右クリックメニュー「Refresh Artwork」からの手動更新。
    /// プレイリスト・アルバム問わず最新メタデータを取得し、`artworkURL` が同一でも
    /// `force: true` で画像を再ダウンロード・キャッシュ破棄・該当エントリを持つ全シェルフへ反映する。
    /// Apple Music の場合は必要に応じて認可プロンプト（`ensureAuthorized()`）を実行する。
    /// 自動更新の実行中・待機中キーに対する手動要求は握りつぶさず保留し、昇格または追走実行する。
    func refreshEntryManually(_ entry: MediaEntry) async {
        guard !isShowcaseModeActive, !isShowcaseEntry(entry) else {
            Self.logger.notice("manual artwork refresh skipped in showcase mode: id=\(entry.id, privacy: .public)")
            return
        }
        let key = PlaylistRefreshLogic.EntryKey(entry: entry)
        if let existingMode = inFlightRefreshModes[key] {
            switch existingMode {
            case .manual:
                Self.logger.notice("manual artwork refresh skipped (manual refresh already in-flight): provider=\(entry.provider.rawValue, privacy: .public) id=\(entry.id, privacy: .public)")
                return
            case .auto:
                if pendingManualRefreshEntries[key] != nil {
                    Self.logger.notice("manual artwork refresh skipped (manual refresh already queued): provider=\(entry.provider.rawValue, privacy: .public) id=\(entry.id, privacy: .public)")
                } else {
                    pendingManualRefreshEntries[key] = entry
                    Self.logger.notice("manual artwork refresh queued behind auto refresh: provider=\(entry.provider.rawValue, privacy: .public) id=\(entry.id, privacy: .public)")
                }
                return
            }
        }
        inFlightRefreshModes[key] = .manual
        defer { inFlightRefreshModes.removeValue(forKey: key) }

        Self.logger.notice("manual artwork refresh start: provider=\(entry.provider.rawValue, privacy: .public) kind=\(entry.kind.rawValue, privacy: .public) id=\(entry.id, privacy: .public) title='\(entry.title, privacy: .public)'")
        let outcome = await performRefresh(
            for: entry,
            forceArtworkDownload: true,
            allowAuthorizationPrompt: true
        )
        recordManualOutcome(outcome, for: key)
    }

    private func recordManualOutcome(_ outcome: RefreshOutcome, for key: PlaylistRefreshLogic.EntryKey) {
        switch outcome {
        case .updated, .unchanged:
            lastPlaylistRefreshByKey[key] = Date()
            lastFailedRefreshByKey.removeValue(forKey: key)
            Self.logger.notice("manual artwork refresh succeeded: provider=\(key.provider.rawValue, privacy: .public) id=\(key.id, privacy: .public)")
        case .skipped:
            Self.logger.notice("manual artwork refresh skipped: provider=\(key.provider.rawValue, privacy: .public) id=\(key.id, privacy: .public)")
        case .failed:
            Self.logger.error("manual artwork refresh failed: provider=\(key.provider.rawValue, privacy: .public) id=\(key.id, privacy: .public)")
        }
    }

    private enum RefreshOutcome {
        case updated
        case unchanged
        case skipped
        case failed
    }

    private func performRefresh(
        for target: MediaEntry,
        forceArtworkDownload: Bool,
        allowAuthorizationPrompt: Bool
    ) async -> RefreshOutcome {
        guard !isShowcaseModeActive, !isShowcaseEntry(target) else {
            Self.logger.notice("refresh skipped in showcase mode: id=\(target.id, privacy: .public)")
            return .skipped
        }

        let parsed = MediaURLParser.Parsed(
            kind: target.kind,
            provider: target.provider,
            country: target.country,
            id: target.id
        )
        let fetched: MediaEntry
        do {
            fetched = try await MediaCatalogClient.fetch(
                parsed,
                allowAuthorizationPrompt: allowAuthorizationPrompt,
                ignoreCache: true
            )
        } catch {
            Self.logger.error("refresh catalog fetch failed: provider=\(target.provider.rawValue, privacy: .public) kind=\(target.kind.rawValue, privacy: .public) id=\(target.id, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            return .failed
        }

        guard !isShowcaseModeActive else {
            Self.logger.notice("refresh aborted (showcase mode activated during fetch): id=\(target.id, privacy: .public)")
            return .skipped
        }

        let matchingStores = loadedStoresContaining(provider: target.provider, id: target.id)
        guard !matchingStores.isEmpty else {
            Self.logger.notice("refresh skipped (entry no longer present on loaded shelves): provider=\(target.provider.rawValue, privacy: .public) id=\(target.id, privacy: .public)")
            return .skipped
        }

        let localArtworkExists = FileManager.default.fileExists(
            atPath: ShelfStore.artworkFileURL(for: target).path
        )
        var anyArtworkURLChanged = false
        var effectiveDownloadEntry = target
        for store in matchingStores {
            guard let existing = store.entry(provider: target.provider, id: target.id) else { continue }
            let merged = PlaylistRefreshLogic.merge(existing: existing, fetched: fetched)
            if merged.artworkURLChanged {
                anyArtworkURLChanged = true
            }
            if !merged.entry.artworkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                effectiveDownloadEntry = merged.entry
            }
        }

        let shouldDownloadArtwork: Bool
        if forceArtworkDownload {
            shouldDownloadArtwork = !effectiveDownloadEntry.artworkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } else {
            shouldDownloadArtwork = PlaylistRefreshLogic.needsArtworkDownload(
                artworkURLChanged: anyArtworkURLChanged,
                localArtworkExists: localArtworkExists,
                effectiveArtworkURL: effectiveDownloadEntry.artworkURL
            )
        }

        // ネットワーク取得と検証のみを先に行い、ディスク書込前に展示モード・エントリ残存を再確認する
        var validatedArtworkData: Data?
        var artworkDownloadFailed = false
        if shouldDownloadArtwork {
            do {
                validatedArtworkData = try await ShelfStore.fetchValidatedArtworkData(
                    for: effectiveDownloadEntry,
                    ignoreCache: true
                )
            } catch {
                artworkDownloadFailed = true
                Self.logger.error("refresh artwork download failed: provider=\(target.provider.rawValue, privacy: .public) id=\(target.id, privacy: .public) url=\(effectiveDownloadEntry.artworkURL, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            }
        }

        guard !isShowcaseModeActive else {
            Self.logger.notice("refresh aborted (showcase mode activated during download; disk untouched): id=\(target.id, privacy: .public)")
            return .skipped
        }

        let targetStores = loadedStoresContaining(provider: target.provider, id: target.id)
        guard !targetStores.isEmpty else {
            Self.logger.notice("refresh aborted (entry removed during download; disk untouched): provider=\(target.provider.rawValue, privacy: .public) id=\(target.id, privacy: .public)")
            return .skipped
        }

        var artworkWritten = false
        if let data = validatedArtworkData {
            do {
                _ = try ShelfStore.writeArtworkData(data, for: effectiveDownloadEntry)
                artworkWritten = true
            } catch {
                artworkDownloadFailed = true
                Self.logger.error("refresh artwork write failed: provider=\(target.provider.rawValue, privacy: .public) id=\(target.id, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            }
        }

        if artworkWritten {
            ShelfStore.invalidateImageCache(for: target.id)
        }

        var anyStoreUpdated = artworkWritten
        for store in targetStores {
            let before = store.entry(provider: target.provider, id: target.id)
            store.applyRefreshedMetadata(
                fetched,
                preserveExistingArtworkURL: artworkDownloadFailed,
                bumpArtworkRevision: artworkWritten
            )
            let after = store.entry(provider: target.provider, id: target.id)
            if before != after {
                anyStoreUpdated = true
            }
        }

        if artworkDownloadFailed {
            return .failed
        }
        return anyStoreUpdated ? .updated : .unchanged
    }

    // MARK: - 永続化・マイグレーション

    private static var registryFile: URL {
        ShelfStore.baseDirectory.appendingPathComponent("shelves.json")
    }

    /// 単一シェルフ時代のレイアウト(ルートのalbums.json/settings.json)が
    /// 残っていれば Shelves/main/ へ移動する。
    /// ルートのalbums.jsonが無ければ何もしない
    private static func migrateLegacyFiles() {
        let fm = FileManager.default
        let legacyAlbums = ShelfStore.baseDirectory.appendingPathComponent("albums.json")
        guard fm.fileExists(atPath: legacyAlbums.path) else { return }
        let dir = ShelfStore.shelfDirectory("main")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            logger.error("migration: Shelves/main dir creation failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        for name in ["albums.json", "settings.json"] {
            let src = ShelfStore.baseDirectory.appendingPathComponent(name)
            let dst = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path) else { continue }
            do {
                if fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: src)
                } else {
                    try fm.moveItem(at: src, to: dst)
                }
            } catch {
                logger.error("migration of \(name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        logger.notice("migrated legacy albums.json/settings.json into Shelves/main/")
    }

    private static func loadShelfIDs() -> [String] {
        do {
            let data = try Data(contentsOf: registryFile)
            let ids = try JSONDecoder().decode([String].self, from: data)
            if !ids.isEmpty { return ids }
            logger.error("shelves.json is empty; recreating with primary shelf")
        } catch {
            logger.notice("shelves.json not readable, creating registry: \(error.localizedDescription, privacy: .public)")
        }
        return ["main"]
    }

    private func saveShelfIDs() {
        do {
            let data = try JSONEncoder().encode(shelfIDs)
            try data.write(to: Self.registryFile, options: .atomic)
        } catch {
            Self.logger.error("shelves.json save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
