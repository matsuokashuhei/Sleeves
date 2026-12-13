import Foundation
import AppKit
import os

/// 1シェルフ(=1ウィンドウ)の「シェルフの内容」。
/// 非サンドボックスの個人ビルドのため、Application Support 下のファイルで永続化する。
/// シェルフの生成/管理はShelfManagerが行い、ストアはシェルフIDごとに1つ。
/// 可変状態(entries等)はメインアクター上でのみ扱う。
@MainActor
final class ShelfStore: ObservableObject {

    nonisolated private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Shelf")

    /// このストアが表すシェルフのID(shelves.jsonに登録されたもの)
    let shelfID: String

    @Published private(set) var entries: [MediaEntry]
    /// 表示設定(列数×行数・アートワークサイズ、エフェクトプラグイン)。
    /// settings.json に永続化される。
    @Published private(set) var settings: ShelfSettings
    /// 最後にsettings.jsonへ書いたsettings。
    /// updateSettingsTransient(ドラッグ中の連続更新)はメモリ上のsettings
    /// だけを進めるので、commitSettingsで「保存済みとの差分」判定に使う
    private var persistedSettings: ShelfSettings
    /// アートワークがダウンロードされるたびに増加(ビュー再描画のトリガー)
    @Published private(set) var artworkRevision = 0

    /// 現在の設定での表示スロット数(列×行)。entries自体はこれを超えて保持しうる
    /// (縮小しても登録は消さず、slotIndex >= capacityのものは非表示になるだけ。
    ///  グリッドを広げれば同じスロット位置に再び見える)。
    var capacity: Int { settings.capacity }

    /// 表示範囲[0, capacity)の先頭の空きスロット。無ければnil(=満杯)。
    /// 「満杯」の判定はentries.countではなくこれで行う —
    /// slotIndex >= capacity の非表示エントリが居ても、表示上の
    /// 空きスロットがある限り追加を受理するため
    var firstEmptySlot: Int? {
        ShelfPlacement.firstEmptySlot(entries: entries, capacity: capacity)
    }

    /// デコード済みジャケット画像のキャッシュ(entry.id → NSImage)。
    /// セルの body が走るたびに同期ディスク読み込み+デコードしないためのもの。
    /// アートワークは全シェルフで共有するためキャッシュもstatic共有。
    private static var imageCache: [String: NSImage] = [:]
    /// エントリ単位のキャッシュ世代カウンタ。
    /// `invalidateImageCache(for:)` / `remove(_:)` でインクリメントし、
    /// `artworkImage(for:)` の非同期ディスク読み込み中に世代が進んだ場合は
    /// 古い読み込み結果をキャッシュへ書き戻さずに最新ファイルを再読込する。
    private static var imageCacheGeneration: [String: Int] = [:]

    #if DEBUG
    /// 展示モード中に退避しておく本物の登録データ。
    /// 展示モード終了時にそのまま復帰させ、albums.json / Artwork/ を一切汚さない。
    private var savedProductionEntries: [MediaEntry] = []
    /// このストアが現在展示モードで動作中か
    private var isShowcaseActive = false
    #endif

    init(shelfID: String) {
        self.shelfID = shelfID
        Self.ensureDirectories(shelfID)
        let loadedSettings = ShelfSettings.loadFromDisk(shelfID: shelfID)
        settings = loadedSettings
        persistedSettings = loadedSettings
        // 読み込み時にslotIndexを正規化する(自由配置マイグレーション):
        // 旧フォーマット(キー無し=-1)・重複・衝突はファイル順のまま先頭の
        // 空きスロットへ割り当て、slotIndex昇順に並べる。
        // 変更があった場合だけalbums.jsonを即座に保存する
        let normalized = ShelfPlacement.normalized(Self.readFromDisk(shelfID: shelfID))
        #if DEBUG
        if ShowcaseMode.shared.isEnabled {
            savedProductionEntries = normalized.entries
            isShowcaseActive = true
            let dir = ShowcaseCatalog.resolveMaterialsDirectory()
            entries = ShowcaseCatalog.loadEntries(from: dir)
            Self.logger.notice("shelf initialized in showcase mode: shelf=\(shelfID, privacy: .public) showcaseEntries=\(self.entries.count, privacy: .public) preservedProduction=\(self.savedProductionEntries.count, privacy: .public)")
        } else {
            entries = normalized.entries
            if normalized.changed {
                Self.logger.notice("slotIndex normalized: shelf=\(shelfID, privacy: .public) entries=\(self.entries.count, privacy: .public) slots=\(self.entries.map(\.slotIndex).description, privacy: .public) — migrated albums.json saved")
                save()
            }
            ensureArtworkDownloaded()
        }
        #else
        entries = normalized.entries
        if normalized.changed {
            Self.logger.notice("slotIndex normalized: shelf=\(shelfID, privacy: .public) entries=\(self.entries.count, privacy: .public) slots=\(self.entries.map(\.slotIndex).description, privacy: .public) — migrated albums.json saved")
            save()
        }
        ensureArtworkDownloaded()
        #endif
    }

    #if DEBUG
    /// 展示モードへ切り替える。現在の本物データをメモリ上に退避し、
    /// `assets/showcase/` の画像から生成した展示用エントリへ差し替える。
    /// `albums.json` や `Artwork/` には一切触れない。
    func enterShowcaseMode() {
        guard !isShowcaseActive else { return }
        savedProductionEntries = entries
        isShowcaseActive = true
        let dir = ShowcaseCatalog.resolveMaterialsDirectory()
        entries = ShowcaseCatalog.loadEntries(from: dir)
        artworkRevision += 1
        Self.logger.notice("shelf entered showcase mode: shelf=\(self.shelfID, privacy: .public) showcaseEntries=\(self.entries.count, privacy: .public) preservedProduction=\(self.savedProductionEntries.count, privacy: .public)")
    }

    /// 展示モードを終了し、退避していた本物データをそのまま復帰する。
    func exitShowcaseMode() {
        guard isShowcaseActive else { return }
        isShowcaseActive = false
        entries = savedProductionEntries
        savedProductionEntries = []
        artworkRevision += 1
        Self.logger.notice("shelf exited showcase mode: shelf=\(self.shelfID, privacy: .public) restoredProduction=\(self.entries.count, privacy: .public)")
        ensureArtworkDownloaded()
    }
    #endif

    // MARK: - ストレージ

    nonisolated static var baseDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Sleeves", isDirectory: true)
    }

    /// 旧アプリ名(Records)時代のデータディレクトリを新名(Sleeves)へ移行する。
    /// `Application Support/Records` が存在し `Application Support/Sleeves`
    /// が存在しない場合だけ moveItem でリネームする(初回起動時の一度きり)。
    /// 失敗時は旧ディレクトリを残したまま新ディレクトリで続行する
    /// (データを消失させない)。ShelfManager.initとensureDirectoriesの
    /// 両方から呼ぶ — shelves.jsonの読み込みより必ず先に走らせるため
    nonisolated static func migrateLegacyDataDirectoryIfNeeded() {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let legacy = support.appendingPathComponent("Records", isDirectory: true)
        let current = support.appendingPathComponent("Sleeves", isDirectory: true)
        guard fm.fileExists(atPath: legacy.path) else { return }
        if fm.fileExists(atPath: current.path) {
            // 初回移行失敗→新ディレクトリ作成済みのケース。旧データが
            // Records/ に取り残されている可能性があるので警告だけ残す
            // (マージや再試行はしない — データを勝手に統合しない)
            logger.notice("data dir migration skipped: legacy data dir exists alongside current dir; skipping migration legacy=\(legacy.path, privacy: .public) current=\(current.path, privacy: .public)")
            return
        }
        logger.notice("data dir migration: moving \(legacy.path, privacy: .public) → \(current.path, privacy: .public)")
        do {
            try fm.moveItem(at: legacy, to: current)
            logger.notice("data dir migration: succeeded \(legacy.path, privacy: .public) → \(current.path, privacy: .public)")
        } catch {
            logger.error("data dir migration failed: \(legacy.path, privacy: .public) → \(current.path, privacy: .public) error=\(error.localizedDescription, privacy: .public); continuing with new directory (legacy data left in place)")
        }
    }

    nonisolated static var artworkDirectory: URL {
        baseDirectory.appendingPathComponent("Artwork", isDirectory: true)
    }

    /// 全シェルフのデータの親。サブディレクトリ名=シェルフID
    nonisolated static var shelvesDirectory: URL {
        baseDirectory.appendingPathComponent("Shelves", isDirectory: true)
    }

    nonisolated static func shelfDirectory(_ shelfID: String) -> URL {
        shelvesDirectory.appendingPathComponent(shelfID, isDirectory: true)
    }

    nonisolated static func albumFile(_ shelfID: String) -> URL {
        shelfDirectory(shelfID).appendingPathComponent("albums.json")
    }

    nonisolated static func ensureDirectories(_ shelfID: String) {
        migrateLegacyDataDirectoryIfNeeded()
        for dir in [shelfDirectory(shelfID), artworkDirectory] {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                logger.error("mkdir failed: \(dir.path, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    nonisolated static func artworkFileURL(for entry: MediaEntry) -> URL {
        #if DEBUG
        if let showcaseURL = ShowcaseCatalog.localArtworkURL(for: entry) {
            return showcaseURL
        }
        #endif
        return artworkDirectory.appendingPathComponent("\(entry.id).jpg")
    }

    nonisolated static func readFromDisk(shelfID: String) -> [MediaEntry] {
        // 読み込めない場合は空のシェルフとして起動する
        let fallback: [MediaEntry] = []
        let file = albumFile(shelfID)
        do {
            let data = try Data(contentsOf: file)
            do {
                return try JSONDecoder().decode([MediaEntry].self, from: data)
            } catch {
                // デコード失敗: ユーザーのファイルを失わないよう退避してからフォールバックで起動する
                // (読めないまま save() が走ると登録データが上書きで消えるため)
                logger.error("albums.json decode failed (\(shelfID, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                let backup = file.appendingPathExtension("corrupt")
                try? FileManager.default.removeItem(at: backup)
                if let _ = try? FileManager.default.copyItem(at: file, to: backup) {
                    logger.notice("unreadable albums.json backed up to \(backup.path, privacy: .public)")
                }
                return fallback
            }
        } catch {
            // 初回起動(まだ一度も保存していない)など
            logger.notice("albums.json not readable (\(shelfID, privacy: .public)), using fallback: \(error.localizedDescription, privacy: .public)")
            return fallback
        }
    }

    // MARK: - 編集 (メインスレッドで呼ぶこと)

    /// このストアが現在展示モードで動作中か（Release ビルドでは常に false）
    var isInShowcaseMode: Bool {
        #if DEBUG
        isShowcaseActive
        #else
        false
        #endif
    }

    /// 重複判定。IDはproviderごとの名前空間(SpotifyのIDとApple Musicの
    /// IDは実質衝突しないが、安い保険としてproviderも比較する)
    func contains(_ id: String, provider: MediaEntry.Provider) -> Bool {
        entries.contains { $0.id == id && $0.provider == provider }
    }

    /// 指定 `(provider, id)` の既存エントリを返す。存在しなければ nil
    func entry(provider: MediaEntry.Provider, id: String) -> MediaEntry? {
        entries.first { $0.id == id && $0.provider == provider }
    }

    /// リフレッシュで取得した最新メタデータをこのシェルフの該当エントリへ安全に反映する。
    /// - 展示モード中は一切変更・保存しない。
    /// - `slotIndex`, `addedAt`, `kind`, `provider`, `id`, `country`, `url` は既存エントリから維持する。
    /// - メタデータに変化があれば `entries` を更新して `albums.json` を永続化する。
    /// - `bumpArtworkRevision == true` の場合は `artworkRevision` を進めてジャケット再読込を促す。
    func applyRefreshedMetadata(
        _ fetched: MediaEntry,
        preserveExistingArtworkURL: Bool,
        bumpArtworkRevision: Bool
    ) {
        #if DEBUG
        if isShowcaseActive {
            Self.logger.notice("applyRefreshedMetadata skipped in showcase mode: shelf=\(self.shelfID, privacy: .public) id=\(fetched.id, privacy: .public)")
            return
        }
        #endif
        guard let index = entries.firstIndex(where: { $0.id == fetched.id && $0.provider == fetched.provider }) else {
            return
        }
        let existing = entries[index]
        let merged = PlaylistRefreshLogic.merge(
            existing: existing,
            fetched: fetched,
            preserveExistingArtworkURL: preserveExistingArtworkURL
        )
        if merged.metadataChanged {
            entries[index] = merged.entry
            save()
            Self.logger.notice("entry metadata updated: shelf=\(self.shelfID, privacy: .public) provider=\(existing.provider.rawValue, privacy: .public) id=\(existing.id, privacy: .public) slot=\(existing.slotIndex, privacy: .public) title='\(existing.title, privacy: .public)'->'\(merged.entry.title, privacy: .public)' artworkURLChanged=\(merged.artworkURLChanged, privacy: .public)")
        }
        if bumpArtworkRevision {
            artworkRevision += 1
            Self.logger.notice("artworkRevision bumped: shelf=\(self.shelfID, privacy: .public) id=\(existing.id, privacy: .public) revision=\(self.artworkRevision, privacy: .public)")
        }
    }

    /// 追加パイプラインの結果。シェルフへのドラッグ&ドロップが
    /// これで成否を分岐する
    enum AddOutcome {
        case added(MediaEntry)
        case duplicate
        case full
    }

    /// parse済みのURL/IDから カタログ取得→アートワーク取得→登録 までを
    /// まとめて行う。重複はfetch前に弾いて無駄なカタログアクセスを避ける。
    /// atSlotを渡すと先頭の空きではなくそのスロットへ挿入する(ドロップ位置への
    /// 直接挿入。append→moveだと末尾に一瞬出てから滑るのが見えるため)
    func addFromCatalog(_ parsed: MediaURLParser.Parsed, atSlot s: Int? = nil) async throws -> AddOutcome {
        #if DEBUG
        if isShowcaseActive {
            Self.logger.notice("addFromCatalog ignored in showcase mode: id=\(parsed.id, privacy: .public)")
            return .full
        }
        #endif
        guard !contains(parsed.id, provider: parsed.provider) else {
            Self.logger.notice("addFromCatalog: duplicate id=\(parsed.id, privacy: .public)")
            return .duplicate
        }
        // 満杯=「[0, capacity)に空きスロットが無い」。entries.countではなく
        // 空きスロットの有無で判定する(非表示エントリが居ても空きがあれば追加可)。
        // fetch前に弾く(失敗するとfetch+アートワークDLが無駄になり、
        // 登録されない孤立jpgがArtwork/に残る)
        guard firstEmptySlot != nil else {
            Self.logger.notice("addFromCatalog: shelf full (no empty slot) capacity=\(self.capacity, privacy: .public) id=\(parsed.id, privacy: .public)")
            return .full
        }
        let entry = try await MediaCatalogClient.fetch(parsed)
        Self.logger.notice("addFromCatalog: fetched '\(entry.title, privacy: .public)' id=\(entry.id, privacy: .public)")
        _ = try await Self.downloadArtwork(for: entry)
        return registerFetched(entry, atSlot: s)
    }

    /// 取得済みエントリの最終登録(重複/満杯の再判定→挿入→保存)。
    /// ドロップのプリフェッチ経路など、fetch済みのentryを直接登録する
    /// ときに使う。atSlotは挿入先スロット(nil=先頭の空きスロット)。
    /// 対象スロットが占有済みならShelfPlacement.insertionShiftが
    /// 連続ランを左右どちらかへずらしてスロットを空ける。
    /// fetch待ちの間に同じIDが追加されたり満杯になったりする場合が
    /// あるので、ここで必ず再判定する。
    /// なおinsertionShiftのずらしは常に[0, capacity)内で完結する
    /// (右シフトはb+1 < capacityが条件なので、占有エントリが
    /// capacity超へ押し出されることはない。仮に押し出す変更を入れても、
    /// 押し出されるのは既存エントリであり slotIndex >= capacity の
    /// 「登録保持・非表示」ルールで扱える)
    func registerFetched(_ entry: MediaEntry, atSlot s: Int? = nil) -> AddOutcome {
        #if DEBUG
        if isShowcaseActive {
            Self.logger.notice("registerFetched ignored in showcase mode: id=\(entry.id, privacy: .public)")
            return .full
        }
        #endif
        guard !contains(entry.id, provider: entry.provider) else {
            Self.logger.notice("registerFetched: duplicate id=\(entry.id, privacy: .public)")
            return .duplicate
        }
        // 満杯=「[0, capacity)に空きスロットが無い」。entries.countでは
        // 判定しない — 非表示エントリが居ても、atSlotが範囲内の空き
        // (またはその他の空き)を指していればcount >= capacityでも受理する
        guard firstEmptySlot != nil else {
            Self.logger.notice("registerFetched: shelf full (no empty slot) capacity=\(self.capacity, privacy: .public) id=\(entry.id, privacy: .public)")
            return .full
        }
        // 指定が範囲外なら先頭の空きスロットに倒す
        let target = (s != nil && s! >= 0 && s! < capacity) ? s : firstEmptySlot
        guard let target,
              let result = ShelfPlacement.insertionShift(
                  entries: entries, inserting: entry, at: target, capacity: capacity
              ) else {
            // 空きがあれば必ず挿入できるはず。到達不能だが防御的に
            Self.logger.error("registerFetched: no insertable slot id=\(entry.id, privacy: .public) requested=\(s ?? -1, privacy: .public) capacity=\(self.capacity, privacy: .public)")
            return .full
        }
        let oldSlots = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.slotIndex) })
        entries = result
        for e in entries {
            if e.id == entry.id {
                Self.logger.notice("registerFetched: added '\(e.title, privacy: .public)' id=\(e.id, privacy: .public) slot=\(e.slotIndex, privacy: .public) shelf=\(self.shelfID, privacy: .public)")
            } else if let old = oldSlots[e.id], old != e.slotIndex {
                Self.logger.notice("entry shifted by insert: '\(e.title, privacy: .public)' \(old, privacy: .public)→\(e.slotIndex, privacy: .public)")
            }
        }
        save()
        return .added(entries.first(where: { $0.id == entry.id }) ?? entry)
    }

    /// シミュレート済みの配置結果(ShelfPlacement.place/reorder/
    /// insertionShiftの返り値。slotIndex昇順)をそのまま確定する。
    /// ドロップの着地時に遅延適用するためのもの — perform時点で
    /// entriesを変えると、ずれ込むレコードが着地フライ中に見えて
    /// ゴーストと2個表示されるため(2026-11-03報告)。
    /// 変化のあったエントリをログに出してalbums.jsonに保存する
    func applyPlacement(_ result: [MediaEntry]) {
        guard result != entries else { return }
        let oldSlots = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.slotIndex) })
        entries = result
        for e in entries {
            if let old = oldSlots[e.id] {
                if old != e.slotIndex {
                    Self.logger.notice("entry moved: '\(e.title, privacy: .public)' \(old, privacy: .public)→\(e.slotIndex, privacy: .public)")
                }
            } else {
                Self.logger.notice("entry added by landing: '\(e.title, privacy: .public)' id=\(e.id, privacy: .public) slot=\(e.slotIndex, privacy: .public)")
            }
        }
        save()
    }

    func remove(_ id: String) {
        entries.removeAll { $0.id == id }
        // 削除したエントリのデコード済み画像もキャッシュから落とし、世代も進める
        // (同じIDを後で追加し直した場合や非同期読み込み中の古い画像が書き戻らないように)
        Self.invalidateImageCache(for: id)
        #if DEBUG
        if isShowcaseActive {
            Self.logger.notice("showcase entry removed (in-memory only): shelf=\(self.shelfID, privacy: .public) id=\(id, privacy: .public) remaining=\(self.entries.count, privacy: .public)")
            return
        }
        #endif
        // 参照されなくなったアートワークファイルも消す。
        // ただしアートワークは全シェルフ共有なので、他のシェルフが
        // 同じエントリを持っている場合は残す(再追加時はdownloadArtworkが取り直す)
        if !ShelfManager.shared.isEntryUsedElsewhere(id, excluding: shelfID) {
            let file = Self.artworkDirectory.appendingPathComponent("\(id).jpg")
            try? FileManager.default.removeItem(at: file)
        }
        Self.logger.notice("entry removed: shelf=\(self.shelfID, privacy: .public) id=\(id, privacy: .public) remaining=\(self.entries.count, privacy: .public)")
        save()
    }

    private func save() {
        #if DEBUG
        if isShowcaseActive {
            Self.logger.debug("save skipped in showcase mode: shelf=\(self.shelfID, privacy: .public)")
            return
        }
        #endif
        do {
            let data = try JSONEncoder().encode(entries)
            try data.write(to: Self.albumFile(shelfID), options: .atomic)
        } catch {
            Self.logger.error("save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 表示設定を更新してこのシェルフのsettings.jsonに保存する。
    /// 同じ値なら何もしない。登録データ(albums.json)は触らないので、
    /// 枚数を縮小しても登録は残る。
    /// スライダー等の連続変更には使わないこと(毎tickディスク書き込みと
    /// ログ洪水になる)。そういう経路はupdateSettingsTransient+commitSettings。
    func updateSettings(_ newSettings: ShelfSettings) {
        let normalized = newSettings.clamped()
        guard normalized != settings else { return }
        logSettingsChange(from: settings, to: normalized)
        settings = normalized
        persistedSettings = normalized
        ShelfSettings.saveToDisk(normalized, shelfID: shelfID)
    }

    /// settingsをメモリ上だけ更新する(永続化・変更ログなし)。
    /// @Publishedなのでセルへのライブ反映はこれだけで効く。
    /// 設定画面のスライダーのように高頻度に変わる経路用。
    /// 一連の編集が終わったら必ずcommitSettings()を呼んで永続化する
    func updateSettingsTransient(_ newSettings: ShelfSettings) {
        let normalized = newSettings.clamped()
        guard normalized != settings else { return }
        settings = normalized
    }

    /// updateSettingsTransientで進めたsettingsを確定・永続化する。
    /// 保存済みの値と同じなら何もしない(書き込みもログも出さない)
    func commitSettings() {
        guard settings != persistedSettings else { return }
        logSettingsChange(from: persistedSettings, to: settings)
        persistedSettings = settings
        ShelfSettings.saveToDisk(settings, shelfID: shelfID)
    }

    private func logSettingsChange(from old: ShelfSettings, to new: ShelfSettings) {
        Self.logger.notice("settings changed (shelf=\(self.shelfID, privacy: .public)): \(old.columns, privacy: .public)x\(old.rows, privacy: .public)(\(old.capacity, privacy: .public)枚)→\(new.columns, privacy: .public)x\(new.rows, privacy: .public)(\(new.capacity, privacy: .public)枚) artworkSize \(old.artworkSize.rawValue, privacy: .public)→\(new.artworkSize.rawValue, privacy: .public) shelfStyle \(old.shelfStyle.rawValue, privacy: .public)→\(new.shelfStyle.rawValue, privacy: .public) colGap \(old.columnSpacing, privacy: .public)→\(new.columnSpacing, privacy: .public) rowGap \(old.rowSpacing, privacy: .public)→\(new.rowSpacing, privacy: .public) edgePad \(old.edgePadding, privacy: .public)→\(new.edgePadding, privacy: .public) topPad \(old.topPadding, privacy: .public)→\(new.topPadding, privacy: .public) bottomPad \(old.bottomPadding, privacy: .public)→\(new.bottomPadding, privacy: .public) confirmDelete \(old.confirmDelete, privacy: .public)→\(new.confirmDelete, privacy: .public) plugins \(old.pluginSummary, privacy: .public)→\(new.pluginSummary, privacy: .public)")
    }

    // MARK: - 表示用

    /// 常に設定枚数分のスロットを返す。空きは nil。
    /// 自由配置モデル: slotIndexがそのままスロット位置になるので、
    /// 途中に空きがあってもよい。slotIndex >= capacityのエントリは
    /// 登録を保持したままここには現れない(非表示)
    func paddedSlots() -> [MediaEntry?] {
        ShelfPlacement.paddedSlots(entries, capacity: capacity)
    }

    // MARK: - アートワーク

    /// ジャケット画像を返す。初回のみバックグラウンドで読み込み・デコードし、
    /// 以降はメモリキャッシュを返す。読み込めない場合はキャッシュせず nil
    /// (後からダウンロードされるケースで再試行できるように)。
    /// 非同期読み込み中に `invalidateImageCache(for:)` / `remove(_:)` が走った場合は
    /// 世代カウンタの差分で検知し、古い読み込み結果をキャッシュへ書き戻さず最大 1 回再読込する。
    static func artworkImage(for entry: MediaEntry) async -> NSImage? {
        if let cached = imageCache[entry.id] { return cached }
        let path = artworkFileURL(for: entry).path
        for attempt in 0..<2 {
            let generationBefore = imageCacheGeneration[entry.id] ?? 0
            let image = await Task.detached(priority: .userInitiated) {
                NSImage(contentsOfFile: path)
            }.value
            let generationAfter = imageCacheGeneration[entry.id] ?? 0
            if generationAfter != generationBefore {
                Self.logger.notice("artworkImage discarded stale read: id=\(entry.id, privacy: .public) gen=\(generationBefore, privacy: .public)->\(generationAfter, privacy: .public) attempt=\(attempt + 1, privacy: .public)")
                if let cached = imageCache[entry.id] {
                    return cached
                }
                continue
            }
            guard let image else { return nil }
            imageCache[entry.id] = image
            return image
        }
        return imageCache[entry.id]
    }

    /// 共有デコード済み画像キャッシュから指定エントリを破棄し、世代カウンタを進める。
    /// アートワーク上書き後や削除時に呼び、進行中の古い非同期読み込みがキャッシュ汚染するのを防ぐ。
    static func invalidateImageCache(for entryID: String) {
        let hadCached = imageCache.removeValue(forKey: entryID) != nil
        let nextGeneration = (imageCacheGeneration[entryID] ?? 0) &+ 1
        imageCacheGeneration[entryID] = nextGeneration
        Self.logger.notice("imageCache invalidated: id=\(entryID, privacy: .public) hadCached=\(hadCached, privacy: .public) generation=\(nextGeneration, privacy: .public)")
    }

    /// ネットワークからアートワーク画像データを取得し、HTTP 2xx・非空・有効画像（NSImage）を検証して返す。
    /// ディスク書込は行わないため、リフレッシュ経路では完了後に展示モード・エントリ残存を再確認してから書き込める。
    nonisolated static func fetchValidatedArtworkData(
        for entry: MediaEntry,
        ignoreCache: Bool = true
    ) async throws -> Data {
        guard !entry.artworkURL.isEmpty, let url = URL(string: entry.artworkURL) else {
            throw PlaybackEngine.PlaybackError.failed(String(localized: "No artwork URL."))
        }
        logger.notice("artwork download start: id=\(entry.id, privacy: .public) ignoreCache=\(ignoreCache, privacy: .public) url=\(entry.artworkURL, privacy: .public)")
        var request = URLRequest(url: url)
        if ignoreCache {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            logger.error("artwork download failed (no HTTP response): id=\(entry.id, privacy: .public) url=\(entry.artworkURL, privacy: .public)")
            throw PlaybackEngine.PlaybackError.failed("Artwork download received no HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            logger.error("artwork download failed (HTTP \(http.statusCode, privacy: .public)): id=\(entry.id, privacy: .public) url=\(entry.artworkURL, privacy: .public)")
            throw PlaybackEngine.PlaybackError.failed("Artwork download failed with HTTP \(http.statusCode).")
        }
        guard !data.isEmpty,
              let image = NSImage(data: data),
              image.size.width > 0,
              image.size.height > 0 else {
            logger.error("artwork download failed (invalid image data, bytes=\(data.count, privacy: .public)): id=\(entry.id, privacy: .public) url=\(entry.artworkURL, privacy: .public)")
            throw PlaybackEngine.PlaybackError.failed("Downloaded artwork data is not a valid image.")
        }
        logger.notice("artwork download ok: id=\(entry.id, privacy: .public) bytes=\(data.count, privacy: .public) size=\(Int(image.size.width), privacy: .public)x\(Int(image.size.height), privacy: .public)")
        return data
    }

    /// 検証済みアートワーク画像データを `Artwork/<entry.id>.jpg` へ `.atomic` に書き込む。
    nonisolated static func writeArtworkData(_ data: Data, for entry: MediaEntry) throws -> URL {
        let destination = artworkFileURL(for: entry)
        #if DEBUG
        if ShowcaseCatalog.isShowcaseEntry(entry) {
            return destination
        }
        #endif
        try data.write(to: destination, options: .atomic)
        return destination
    }

    /// ネットワーク取得+ファイル書き込みをメインアクター外で行うため nonisolated。
    /// - Parameter force: false（既定）は既存ファイルがあればスキップ。true は既存ファイルがあっても
    ///   `.reloadIgnoringLocalCacheData` で再取得し、HTTP 2xx・非空・有効画像（NSImage）を検証した上で
    ///   `.atomic` に上書きする。検証失敗時は既存ファイルを破壊せずにエラーを投げる。
    nonisolated static func downloadArtwork(for entry: MediaEntry, force: Bool = false) async throws -> URL {
        let destination = artworkFileURL(for: entry)
        #if DEBUG
        if ShowcaseCatalog.isShowcaseEntry(entry) {
            return destination
        }
        #endif
        if !force, FileManager.default.fileExists(atPath: destination.path) { return destination }

        let data = try await fetchValidatedArtworkData(for: entry, ignoreCache: true)
        return try writeArtworkData(data, for: entry)
    }

    /// 不足しているアートワークをバックグラウンドで取得する。
    /// このクラスは@MainActorなのでTask内もメインアクターで走り、
    /// ネットワーク取得(nonisolated)のawait中だけメインを離れる。
    func ensureArtworkDownloaded() {
        #if DEBUG
        if isShowcaseActive { return }
        #endif
        Task {
            var downloadedAny = false
            for entry in entries {
                let file = Self.artworkFileURL(for: entry)
                guard !FileManager.default.fileExists(atPath: file.path) else { continue }
                if (try? await Self.downloadArtwork(for: entry)) != nil {
                    downloadedAny = true
                } else {
                    Self.logger.error("artwork download failed id=\(entry.id, privacy: .public) url=\(entry.artworkURL, privacy: .public)")
                }
            }
            if downloadedAny {
                // ダウンロード毎ではなく最後に1回だけ増やす。
                // (毎回増やすと全エントリの.taskがそのたびに再起動する)
                artworkRevision += 1
            }
        }
    }
}

// MARK: - ShelfSettings 永続化(ShelfStore のディレクトリ配置に依存)

extension ShelfSettings {

    /// 設定はシェルフごとに Shelves/<shelfID>/settings.json に保存する
    static func fileURL(shelfID: String) -> URL {
        ShelfStore.shelfDirectory(shelfID).appendingPathComponent("settings.json")
    }

    static func loadFromDisk(shelfID: String) -> ShelfSettings {
        do {
            let data = try Data(contentsOf: fileURL(shelfID: shelfID))
            let settings = try JSONDecoder().decode(ShelfSettings.self, from: data)
            logger.notice("settings.json loaded (shelf=\(shelfID, privacy: .public)): columns=\(settings.columns, privacy: .public) rows=\(settings.rows, privacy: .public) artworkSize=\(settings.artworkSize.rawValue, privacy: .public) shelfStyle=\(settings.shelfStyle.rawValue, privacy: .public) colGap=\(settings.columnSpacing, privacy: .public) rowGap=\(settings.rowSpacing, privacy: .public) edgePad=\(settings.edgePadding, privacy: .public) topPad=\(settings.topPadding, privacy: .public) bottomPad=\(settings.bottomPadding, privacy: .public) confirmDelete=\(settings.confirmDelete, privacy: .public) plugins=\(settings.pluginSummary, privacy: .public)")
            return settings
        } catch {
            // 初回起動やファイル破損時は既定値。読めなくても既定値で動作継続する。
            logger.notice("settings.json not readable (shelf=\(shelfID, privacy: .public)), using defaults: \(error.localizedDescription, privacy: .public)")
            return .default
        }
    }

    static func saveToDisk(_ settings: ShelfSettings, shelfID: String) {
        do {
            let data = try JSONEncoder().encode(settings)
            try data.write(to: fileURL(shelfID: shelfID), options: .atomic)
            logger.notice("settings.json saved (shelf=\(shelfID, privacy: .public)): columns=\(settings.columns, privacy: .public) rows=\(settings.rows, privacy: .public) artworkSize=\(settings.artworkSize.rawValue, privacy: .public) shelfStyle=\(settings.shelfStyle.rawValue, privacy: .public) colGap=\(settings.columnSpacing, privacy: .public) rowGap=\(settings.rowSpacing, privacy: .public) edgePad=\(settings.edgePadding, privacy: .public) topPad=\(settings.topPadding, privacy: .public) bottomPad=\(settings.bottomPadding, privacy: .public) confirmDelete=\(settings.confirmDelete, privacy: .public) plugins=\(settings.pluginSummary, privacy: .public)")
        } catch {
            logger.error("settings.json save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
