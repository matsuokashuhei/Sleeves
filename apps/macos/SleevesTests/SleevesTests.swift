//
//  SleevesTests.swift
//  SleevesTests
//
//  Created by Shuhei Matsuoka on 2026/10/18.
//

import CoreGraphics
import Foundation
import ImageIO
import MusicKit
import Testing
import simd

/// MediaURLParser(Shared/MediaEntry.swift)の純ロジックテスト。
/// MediaEntry.swift はこのターゲットに直接コンパイルされるため @testable 不要。
struct MediaURLParserTests {

    // MARK: - 素のID

    @Test func bareNumericIDIsAlbum() {
        let parsed = MediaURLParser.parse("1440842296")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "1440842296")
        #expect(parsed?.country == "jp")
    }

    @Test func tinyNumberIsRejected() {
        // 100_000以下はカタログIDとして扱わない
        #expect(MediaURLParser.parse("42") == nil)
    }

    @Test func nonNumericTextIsRejected() {
        #expect(MediaURLParser.parse("hello") == nil)
        #expect(MediaURLParser.parse("") == nil)
    }

    // MARK: - アルバムURL

    @Test func albumURLWithSlug() {
        let parsed = MediaURLParser.parse("https://music.apple.com/jp/album/brown-sugar/1440842296")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "1440842296")
        #expect(parsed?.country == "jp")
    }

    @Test func albumURLWithoutSlug() {
        let parsed = MediaURLParser.parse("https://music.apple.com/jp/album/1440842296")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "1440842296")
    }

    @Test func albumURLCountryCode() {
        let parsed = MediaURLParser.parse("https://music.apple.com/us/album/thriller/269572838")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "269572838")
        #expect(parsed?.country == "us")
    }

    @Test func albumURLWithoutCountry() {
        // 国コードなしパスはデフォルト jp
        let parsed = MediaURLParser.parse("https://music.apple.com/album/brown-sugar/1440842296")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "1440842296")
        #expect(parsed?.country == "jp")
    }

    @Test func albumURLWithTrackParam() {
        // ?i= はクエリなのでパス解析の対象外。アルバムIDが取れる
        let parsed = MediaURLParser.parse("https://music.apple.com/jp/album/brown-sugar/1440842296?i=1440842467")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "1440842296")
    }

    // MARK: - プレイリストURL

    @Test func playlistURL() {
        let parsed = MediaURLParser.parse("https://music.apple.com/jp/playlist/lo-fi-japan/pl.38eb70f47b834187a21cf4e8e5833f35")
        #expect(parsed?.kind == .playlist)
        #expect(parsed?.id == "pl.38eb70f47b834187a21cf4e8e5833f35")
        #expect(parsed?.country == "jp")
    }

    @Test func playlistURLWithoutSlug() {
        let parsed = MediaURLParser.parse("https://music.apple.com/us/playlist/pl.38eb70f47b834187a21cf4e8e5833f35")
        #expect(parsed?.kind == .playlist)
        #expect(parsed?.id == "pl.38eb70f47b834187a21cf4e8e5833f35")
        #expect(parsed?.country == "us")
    }

    // MARK: - music:// とスキーム省略

    @Test func musicSchemeDeepLink() {
        let parsed = MediaURLParser.parse("music://music.apple.com/jp/album/brown-sugar/1440842296")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "1440842296")
    }

    @Test func schemelessAppleMusicURL() {
        let parsed = MediaURLParser.parse("music.apple.com/jp/album/brown-sugar/1440842296")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "1440842296")
    }

    // MARK: - 拒否ケース

    @Test func nonAppleHostIsRejected() {
        #expect(MediaURLParser.parse("https://example.com/jp/album/x/1440842296") == nil)
    }

    @Test func unknownPathIsRejected() {
        #expect(MediaURLParser.parse("https://music.apple.com/jp/artist/dangelo/123456789") == nil)
    }

    @Test func surroundingWhitespaceIsTrimmed() {
        let parsed = MediaURLParser.parse("  https://music.apple.com/jp/album/brown-sugar/1440842296\n")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "1440842296")
    }
}

/// ShelfPlacement(Shared/MediaEntry.swift)の自由配置ロジックテスト。
/// スロットは0始まりの行優先index。各エントリのslotIndexは一意
private func placementEntry(_ id: String, slot: Int) -> MediaEntry {
    MediaEntry(
        kind: .album, id: id, title: id, artist: "", country: "jp",
        url: "", artworkURL: "", addedAt: .distantPast, slotIndex: slot
    )
}

private func slotsByID(_ entries: [MediaEntry]) -> [String: Int] {
    Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.slotIndex) })
}

struct ShelfPlacementTests {

    // MARK: - 正規化(読み込み時マイグレーション)

    @Test func normalizeAssignsFirstFreeSlotsInFileOrder() {
        // 旧フォーマット(全員-1): ファイル順のまま先頭から0,1,2
        let entries = [placementEntry("a", slot: -1),
                       placementEntry("b", slot: -1),
                       placementEntry("c", slot: -1)]
        let result = ShelfPlacement.normalized(entries)
        #expect(result.changed)
        #expect(result.entries.map(\.slotIndex) == [0, 1, 2])
        #expect(result.entries.map(\.id) == ["a", "b", "c"])
    }

    @Test func normalizeResolvesCollisionKeepingFileOrder() {
        // bとcが同じスロット: 先に現れたbが2を保持、cは空きの0へ。
        // 結果はslotIndex昇順に並ぶ
        let entries = [placementEntry("a", slot: 1),
                       placementEntry("b", slot: 2),
                       placementEntry("c", slot: 2)]
        let result = ShelfPlacement.normalized(entries)
        #expect(result.changed)
        #expect(slotsByID(result.entries) == ["a": 1, "b": 2, "c": 0])
        #expect(result.entries.map(\.id) == ["c", "a", "b"])
    }

    @Test func normalizeUnchangedWhenAlreadyValid() {
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 3)]
        let result = ShelfPlacement.normalized(entries)
        #expect(!result.changed)
        #expect(result.entries == entries)
    }

    // MARK: - paddedSlots

    @Test func paddedSlotsHonorsSlotIndexWithGaps() {
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 3)]
        let slots = ShelfPlacement.paddedSlots(entries, capacity: 5)
        #expect(slots.map(\.?.id) == ["a", nil, nil, "b", nil])
    }

    @Test func paddedSlotsHidesOutOfRangeEntries() {
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("hidden", slot: 9)]
        let slots = ShelfPlacement.paddedSlots(entries, capacity: 4)
        #expect(slots.compactMap(\.?.id) == ["a"])
    }

    // MARK: - 密配置の並び替え(旧moveと同じ結果)

    @Test func denseReorderBeforeMatchesOldMove() {
        // cをaの直前へ → 順序[c,a,b]、スロットは0,1,2のまま
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 1),
                       placementEntry("c", slot: 2)]
        let result = ShelfPlacement.reorder(
            entries: entries, draggedID: "c", targetSlotIndex: 0, after: false
        )
        #expect(result?.map(\.id) == ["c", "a", "b"])
        #expect(result?.map(\.slotIndex) == [0, 1, 2])
    }

    @Test func denseReorderAfterMatchesOldMove() {
        // aをcの直後へ → 順序[b,c,a]
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 1),
                       placementEntry("c", slot: 2)]
        let result = ShelfPlacement.reorder(
            entries: entries, draggedID: "a", targetSlotIndex: 2, after: true
        )
        #expect(result?.map(\.id) == ["b", "c", "a"])
        #expect(result?.map(\.slotIndex) == [0, 1, 2])
    }

    // MARK: - ギャップありのスライド

    @Test func gapReorderSlidesOnlyBetweenRecords() {
        // a@0, b@3, c@5。cの直前へaをドロップ → 占有位置[0,3,5]は不変で
        // 順序が[b,a,c]に: b@0, a@3, c@5(間のレコードだけ1スロットずつスライド)
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 3),
                       placementEntry("c", slot: 5)]
        let result = ShelfPlacement.reorder(
            entries: entries, draggedID: "a", targetSlotIndex: 5, after: false
        )
        #expect(slotsByID(result ?? []) == ["a": 3, "b": 0, "c": 5])
    }

    @Test func gapReorderKeepsRecordsBeyondGap() {
        // a@0, b@3, c@5, d@8。bをaの直前へ → [b,a,c,d] →
        // b@0, a@3, c@5, d@8(c,dは動かない)
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 3),
                       placementEntry("c", slot: 5),
                       placementEntry("d", slot: 8)]
        let result = ShelfPlacement.reorder(
            entries: entries, draggedID: "b", targetSlotIndex: 0, after: false
        )
        #expect(slotsByID(result ?? []) == ["a": 3, "b": 0, "c": 5, "d": 8])
    }

    @Test func hiddenOutOfRangeEntryStaysPutDuringReorder() {
        // capacity外の非表示エントリは最大側=順序末尾なので動かない
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 1),
                       placementEntry("h", slot: 9)]
        let result = ShelfPlacement.reorder(
            entries: entries, draggedID: "a", targetSlotIndex: 1, after: true
        )
        #expect(slotsByID(result ?? []) == ["a": 1, "b": 0, "h": 9])
    }

    // MARK: - 空きスロットへの配置(他は動かない)

    @Test func placeToEmptySlotMovesOnlyDragged() {
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 3)]
        let result = ShelfPlacement.place(
            entries: entries, draggedID: "a", atSlot: 7, capacity: 10
        )
        #expect(slotsByID(result ?? []) == ["a": 7, "b": 3])
    }

    @Test func placeToSameSlotIsNoOp() {
        let entries = [placementEntry("a", slot: 0)]
        #expect(ShelfPlacement.place(entries: entries, draggedID: "a", atSlot: 0, capacity: 10) == nil)
    }

    @Test func placeToOccupiedSlotIsRejected() {
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 3)]
        #expect(ShelfPlacement.place(entries: entries, draggedID: "a", atSlot: 3, capacity: 10) == nil)
    }

    // MARK: - no-op(自分自身・隣接の同順位置)

    @Test func dropOnSelfIsNoOp() {
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 1)]
        #expect(ShelfPlacement.reorder(
            entries: entries, draggedID: "a", targetSlotIndex: 0, after: false
        ) == nil)
        #expect(ShelfPlacement.reorder(
            entries: entries, draggedID: "a", targetSlotIndex: 0, after: true
        ) == nil)
    }

    @Test func dropOnAdjacentSameOrderIsNoOp() {
        // a@0をb@1の直前へ = 元と同じ順序
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 1)]
        #expect(ShelfPlacement.reorder(
            entries: entries, draggedID: "a", targetSlotIndex: 1, after: false
        ) == nil)
        // b@1をa@0の直後へ = 元と同じ順序
        #expect(ShelfPlacement.reorder(
            entries: entries, draggedID: "b", targetSlotIndex: 0, after: true
        ) == nil)
    }

    // MARK: - 挿入シフト

    @Test func insertAtEmptySlotPlacesExactly() {
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 2)]
        let result = ShelfPlacement.insertionShift(
            entries: entries, inserting: placementEntry("x", slot: -1), at: 1, capacity: 10
        )
        #expect(slotsByID(result ?? []) == ["a": 0, "b": 2, "x": 1])
    }

    @Test func insertShiftRightPushesOccupiedRun() {
        // a@0,b@1,c@2。s=1へ挿入 → ラン[0,2]の右に空きがあるので
        // b,cが+1へ、xは1へ
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 1),
                       placementEntry("c", slot: 2)]
        let result = ShelfPlacement.insertionShift(
            entries: entries, inserting: placementEntry("x", slot: -1), at: 1, capacity: 10
        )
        #expect(slotsByID(result ?? []) == ["a": 0, "b": 2, "c": 3, "x": 1])
    }

    @Test func insertShiftLeftFallbackWhenRightBlocked() {
        // capacity4でa@1,b@2,c@3(ランの右が詰まり、左の0が空き)。
        // s=2へ挿入 → 占有[1..2]が-1へ、xは2へ、右のcは動かない
        let entries = [placementEntry("a", slot: 1),
                       placementEntry("b", slot: 2),
                       placementEntry("c", slot: 3)]
        let result = ShelfPlacement.insertionShift(
            entries: entries, inserting: placementEntry("x", slot: -1), at: 2, capacity: 4
        )
        #expect(slotsByID(result ?? []) == ["a": 0, "b": 1, "c": 3, "x": 2])
    }

    @Test func insertShiftKeepsHiddenEntries() {
        // 非表示(slotIndex>=capacity)のエントリはシフト対象外
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("h", slot: 9)]
        let result = ShelfPlacement.insertionShift(
            entries: entries, inserting: placementEntry("x", slot: -1), at: 0, capacity: 4
        )
        #expect(slotsByID(result ?? []) == ["a": 1, "h": 9, "x": 0])
    }

    @Test func insertShiftReturnsNilWhenFull() {
        // capacity2で両方占有 → 左右どちらにもずらせない
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 1)]
        #expect(ShelfPlacement.insertionShift(
            entries: entries, inserting: placementEntry("x", slot: -1), at: 0, capacity: 2
        ) == nil)
    }

    // MARK: - 最近傍空きスロット

    @Test func nearestEmptySlotResolvesByDistance() {
        // 2列グリッド(cell=10, gap=0): 0,1が上段、2,3が下段。
        // a@0のみ占有。スロット0の中心へのドロップ → 最近傍の空きは1
        let entries = [placementEntry("a", slot: 0)]
        let found = ShelfPlacement.nearestEmptySlot(
            entries: entries, capacity: 4, columns: 2,
            cell: 10, columnSpacing: 0, rowSpacing: 0,
            at: CGPoint(x: 5, y: 5)
        )
        #expect(found == 1)
        // スロット3の中心(15,15)付近 → 3
        let far = ShelfPlacement.nearestEmptySlot(
            entries: entries, capacity: 4, columns: 2,
            cell: 10, columnSpacing: 0, rowSpacing: 0,
            at: CGPoint(x: 14, y: 16)
        )
        #expect(far == 3)
    }

    @Test func nearestEmptySlotReturnsNilWhenFull() {
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 1)]
        #expect(ShelfPlacement.nearestEmptySlot(
            entries: entries, capacity: 2, columns: 2,
            cell: 10, columnSpacing: 0, rowSpacing: 0,
            at: CGPoint(x: 5, y: 5)
        ) == nil)
    }

    @Test func nearestEmptySlotUsesVisualCenterWhenOffset() {
        // slotOffsetを渡すと距離判定はピッチ中心ではなく
        // 見た目の中心(ピッチ+オフセット)で行われる。
        // 2列1行(cell=10, gap=0、全空き): ピッチ中心は
        // スロット0=(5,5)、スロット1=(15,5)。点(8,5)は
        // オフセット無しならスロット0が最近傍(d=3<7)だが、
        // スロット0へ+6・スロット1へ−7のオフセットを掛けると
        // 見た目中心は(11,5)/(8,5)になりスロット1へ変わる
        #expect(ShelfPlacement.nearestEmptySlot(
            entries: [], capacity: 2, columns: 2,
            cell: 10, columnSpacing: 0, rowSpacing: 0,
            at: CGPoint(x: 8, y: 5)
        ) == 0)
        #expect(ShelfPlacement.nearestEmptySlot(
            entries: [], capacity: 2, columns: 2,
            cell: 10, columnSpacing: 0, rowSpacing: 0,
            at: CGPoint(x: 8, y: 5)
        ) { i in
            CGSize(width: i == 0 ? 6 : -7, height: 0)
        } == 1)
    }

    // MARK: - firstEmptySlot(満杯判定)

    @Test func firstEmptySlotFindsHeadGap() {
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("b", slot: 3)]
        #expect(ShelfPlacement.firstEmptySlot(entries: entries, capacity: 4) == 1)
    }

    @Test func firstEmptySlotIgnoresHiddenEntries() {
        // slotIndex >= capacity の非表示エントリは占有として数えない:
        // count >= capacity でも空きがあれば満杯ではない
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("h", slot: 9)]
        #expect(ShelfPlacement.firstEmptySlot(entries: entries, capacity: 4) == 1)
    }

    @Test func firstEmptySlotBoundaryCapacities() {
        let full = [placementEntry("a", slot: 0),
                    placementEntry("b", slot: 1)]
        #expect(ShelfPlacement.firstEmptySlot(entries: full, capacity: 2) == nil)
        // capacity=0 は常に空きなし、capacity=1 の空シェルフはスロット0
        #expect(ShelfPlacement.firstEmptySlot(entries: [], capacity: 0) == nil)
        #expect(ShelfPlacement.firstEmptySlot(entries: [], capacity: 1) == 0)
        #expect(ShelfPlacement.firstEmptySlot(entries: [placementEntry("a", slot: 0)], capacity: 1) == nil)
    }

    // MARK: - capacity=0/1 の境界

    @Test func capacityZeroRejectsEverything() {
        let entries = [placementEntry("a", slot: 0)]
        #expect(ShelfPlacement.paddedSlots(entries, capacity: 0).isEmpty)
        #expect(ShelfPlacement.firstEmptySlot(entries: [], capacity: 0) == nil)
        #expect(ShelfPlacement.nearestEmptySlot(
            entries: [], capacity: 0, columns: 1,
            cell: 10, columnSpacing: 0, rowSpacing: 0, at: CGPoint(x: 0, y: 0)) == nil)
        #expect(ShelfPlacement.insertionShift(
            entries: [], inserting: placementEntry("x", slot: -1), at: 0, capacity: 0) == nil)
        #expect(ShelfPlacement.place(
            entries: entries, draggedID: "a", atSlot: 0, capacity: 0) == nil)
    }

    @Test func capacityOneInsertShift() {
        // capacity=1: 空なら置ける、占有ならどちらにもずらせない
        #expect(ShelfPlacement.insertionShift(
            entries: [], inserting: placementEntry("x", slot: -1), at: 0, capacity: 1
        )?.map(\.slotIndex) == [0])
        let occupied = [placementEntry("a", slot: 0)]
        #expect(ShelfPlacement.insertionShift(
            entries: occupied, inserting: placementEntry("x", slot: -1), at: 0, capacity: 1
        ) == nil)
    }

    // MARK: - normalized の混在ケース

    @Test func normalizeMixedUnsetAndValidSlots() {
        // -1と有効slotIndexの混在: 有効なbは2を保持、aは空きの先頭0へ
        let entries = [placementEntry("a", slot: -1),
                       placementEntry("b", slot: 2)]
        let result = ShelfPlacement.normalized(entries)
        #expect(result.changed)
        #expect(slotsByID(result.entries) == ["a": 0, "b": 2])
    }

    @Test func normalizePreservesOutOfCapacitySlots() {
        // slotIndex >= capacity(グリッド縮小で非表示になったエントリ)は
        // 正規化で再配置しない。値が有効かつ一意ならそのまま保持する
        let entries = [placementEntry("a", slot: 0),
                       placementEntry("h", slot: 9)]
        let result = ShelfPlacement.normalized(entries)
        #expect(!result.changed)
        #expect(slotsByID(result.entries) == ["a": 0, "h": 9])
    }

    // MARK: - slotIndex=-1混入(防御)

    @Test func reorderWithUnplacedEntryKeepsItsSlot() {
        // 未配置(-1)が混ざっていても占有位置集合は[-1,0,1]のまま動く:
        // a@0をb@1の直後へ → 順序[x,b,a] → x@-1,b@0,a@1
        let entries = [placementEntry("x", slot: -1),
                       placementEntry("a", slot: 0),
                       placementEntry("b", slot: 1)]
        let result = ShelfPlacement.reorder(
            entries: entries, draggedID: "a", targetSlotIndex: 1, after: true
        )
        #expect(slotsByID(result ?? []) == ["x": -1, "a": 1, "b": 0])
    }

    @Test func placeWithUnplacedEntry() {
        let entries = [placementEntry("x", slot: -1)]
        let result = ShelfPlacement.place(
            entries: entries, draggedID: "x", atSlot: 2, capacity: 5
        )
        #expect(slotsByID(result ?? []) == ["x": 2])
    }

    // MARK: - topDragStripHeight(上辺ドラッグ帯の高さ)

    @Test func topDragStripHeightKeepsTopPaddingForZeroAndDownwardOffset() {
        // オフセット無し(デフォルト)・明示ゼロ・下方向(dy > 0)ではtopPaddingを維持
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 14, columns: 4) == 14)
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 14, columns: 4) { _ in
            CGSize(width: 5, height: 0)
        } == 14)
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 14, columns: 4) { _ in
            CGSize(width: 0, height: 6)
        } == 14)
    }

    @Test func topDragStripHeightShrinksForUpwardOffset() {
        // Record Rackでdepth > rowSpacing/2により1段目が上(dy < 0)へずれるケース:
        // ドラッグ帯は1段目レコードの見た目上端(topPadding + dy)まで縮む
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 40, columns: 5) { _ in
            CGSize(width: 0, height: -12)
        } == 28)
    }

    @Test func topDragStripHeightMatchesHighestRisingColumn() {
        // 列ごとに異なるオフセットがある場合は、最も上へせり上がった列に合わせる
        let dys: [CGFloat] = [4, -3, -9, -1]
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 20, columns: dys.count) { c in
            CGSize(width: 0, height: dys[c])
        } == 11)
    }

    @Test func topDragStripHeightBoundaries() {
        // 極端な負オフセット(topPadding + dy < 0)は0へクランプ
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 10, columns: 3) { _ in
            CGSize(width: 0, height: -15)
        } == 0)
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 10, columns: 3) { _ in
            CGSize(width: 0, height: -10)
        } == 0)
        // topPadding <= 0 は常に0
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 0, columns: 4) == 0)
        #expect(ShelfPlacement.topDragStripHeight(topPadding: -6, columns: 4) == 0)
        #expect(ShelfPlacement.topDragStripHeight(topPadding: -6, columns: 0) == 0)
        // columns <= 0 はtopPaddingを返す(slotOffsetを呼ばない)
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 14, columns: 0) { _ in
            CGSize(width: 0, height: -10)
        } == 14)
        #expect(ShelfPlacement.topDragStripHeight(topPadding: 14, columns: -2) { _ in
            CGSize(width: 0, height: -10)
        } == 14)
    }
}

/// Spotify URL/URIのパース(MediaURLParser)テスト。
/// MediaEntry.swiftはテストターゲットに直接コンパイルされる
struct SpotifyURLParserTests {

    @Test func spotifyAlbumURL() {
        let parsed = MediaURLParser.parse("https://open.spotify.com/album/4LH4d3cOWNNsVw41Gqt2kv")
        #expect(parsed?.kind == .album)
        #expect(parsed?.provider == .spotify)
        #expect(parsed?.id == "4LH4d3cOWNNsVw41Gqt2kv")
    }

    @Test func spotifyPlaylistURL() {
        let parsed = MediaURLParser.parse("https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M")
        #expect(parsed?.kind == .playlist)
        #expect(parsed?.provider == .spotify)
        #expect(parsed?.id == "37i9dQZF1DXcBWIGoYBM5M")
    }

    @Test func spotifyIntlPrefixedURL() {
        let parsed = MediaURLParser.parse("https://open.spotify.com/intl-ja/album/4LH4d3cOWNNsVw41Gqt2kv")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "4LH4d3cOWNNsVw41Gqt2kv")
    }

    @Test func spotifyURLWithTrackingQuery() {
        // ?si=... の共有トラッキングパラメータはパス解析の対象外
        let parsed = MediaURLParser.parse("https://open.spotify.com/album/4LH4d3cOWNNsVw41Gqt2kv?si=abc123")
        #expect(parsed?.kind == .album)
        #expect(parsed?.id == "4LH4d3cOWNNsVw41Gqt2kv")
    }

    @Test func schemelessSpotifyURL() {
        // スキーム省略もmusic.apple.comと同じくhttps://補完される
        let parsed = MediaURLParser.parse("open.spotify.com/album/4LH4d3cOWNNsVw41Gqt2kv")
        #expect(parsed?.kind == .album)
        #expect(parsed?.provider == .spotify)
        #expect(parsed?.id == "4LH4d3cOWNNsVw41Gqt2kv")
    }

    @Test func spotifyURIForms() {
        let album = MediaURLParser.parse("spotify:album:4LH4d3cOWNNsVw41Gqt2kv")
        #expect(album?.kind == .album)
        #expect(album?.provider == .spotify)
        #expect(album?.id == "4LH4d3cOWNNsVw41Gqt2kv")
        let playlist = MediaURLParser.parse("spotify:playlist:37i9dQZF1DXcBWIGoYBM5M")
        #expect(playlist?.kind == .playlist)
        #expect(playlist?.id == "37i9dQZF1DXcBWIGoYBM5M")
    }

    @Test func spotifyNonAlbumPlaylistTypesRejected() {
        // track/artist/episode/show等は対象外
        #expect(MediaURLParser.parse("https://open.spotify.com/track/4LH4d3cOWNNsVw41Gqt2kv") == nil)
        #expect(MediaURLParser.parse("https://open.spotify.com/artist/4LH4d3cOWNNsVw41Gqt2kv") == nil)
        #expect(MediaURLParser.parse("https://open.spotify.com/episode/4LH4d3cOWNNsVw41Gqt2kv") == nil)
        #expect(MediaURLParser.parse("spotify:track:4LH4d3cOWNNsVw41Gqt2kv") == nil)
    }

    @Test func spotifyInvalidIDRejected() {
        // 短すぎるID・非base62文字を含むIDは拒否
        #expect(MediaURLParser.parse("https://open.spotify.com/album/abc") == nil)
        #expect(MediaURLParser.parse("https://open.spotify.com/album/4LH4d3cOWNNsVw41Gqt2k-") == nil)
        #expect(MediaURLParser.parse("spotify:album:") == nil)
    }

    @Test func appleMusicURLsKeepAppleProvider() {
        // 既存経路のproviderはappleMusicのまま
        #expect(MediaURLParser.parse("https://music.apple.com/jp/album/x/1440842296")?.provider == .appleMusic)
        #expect(MediaURLParser.parse("1440842296")?.provider == .appleMusic)
    }
}

/// MediaEntry.providerの後方互換デコードテスト
struct MediaEntryProviderTests {

    private func decode(_ json: String) -> MediaEntry? {
        try? JSONDecoder().decode(MediaEntry.self, from: Data(json.utf8))
    }

    @Test func missingProviderKeyDecodesAsAppleMusic() {
        // 旧フォーマット(providerキー無し)はappleMusicに倒す
        let entry = decode(#"{"kind":"album","id":"1440842296","title":"t","artist":"a","country":"jp","url":"u","artworkURL":"","addedAt":0}"#)
        #expect(entry?.provider == .appleMusic)
        // slotIndexも同時に後方互換(未配置=-1)
        #expect(entry?.slotIndex == -1)
    }

    @Test func spotifyProviderDecodes() {
        let entry = decode(#"{"kind":"playlist","provider":"spotify","id":"37i9dQZF1DXcBWIGoYBM5M","title":"t","artist":"Spotify","country":"","url":"https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M","artworkURL":"","addedAt":0,"slotIndex":2}"#)
        #expect(entry?.provider == .spotify)
        #expect(entry?.slotIndex == 2)
    }

    @Test func unknownProviderValueDecodesAsAppleMusic() {
        // 未知のprovider値はappleMusicに倒す(slotIndexの方針と同じ)
        let entry = decode(#"{"kind":"album","provider":"deezer","id":"1","title":"t","artist":"a","country":"jp","url":"u","artworkURL":"","addedAt":0}"#)
        #expect(entry?.provider == .appleMusic)
    }

    @Test func providerRoundTrips() throws {
        var entry = placementEntry("s", slot: 0)
        entry.provider = .spotify
        let data = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(MediaEntry.self, from: data)
        #expect(decoded.provider == .spotify)
        #expect(decoded == entry)
    }
}

/// SpotifyのページHTML(og:メタタグ)パース純ロジックのテスト
struct SpotifyPageParserTests {

    // MARK: - metaContent

    @Test func metaContentFindsStandardTag() {
        let html = #"<html><head><meta property="og:description" content="Pink Floyd · album · 1973 · 10 songs"/></head></html>"#
        #expect(SpotifyPageParser.metaContent(in: html, property: "og:description") == "Pink Floyd · album · 1973 · 10 songs")
    }

    @Test func metaContentFindsReversedAttributeOrder() {
        // contentがpropertyより先に来る形も拾う
        let html = #"<meta content="Playlist · Spotify · 50 items" property="og:description" data-rh="true">"#
        #expect(SpotifyPageParser.metaContent(in: html, property: "og:description") == "Playlist · Spotify · 50 items")
    }

    @Test func metaContentPicksRequestedPropertyOnly() {
        let html = """
        <meta property="og:title" content="Today's Top Hits"/>
        <meta property="og:description" content="Playlist · Spotify · 50 items"/>
        <meta property="og:image" content="https://example.com/x.jpg"/>
        """
        #expect(SpotifyPageParser.metaContent(in: html, property: "og:title") == "Today's Top Hits")
        #expect(SpotifyPageParser.metaContent(in: html, property: "og:description") == "Playlist · Spotify · 50 items")
        #expect(SpotifyPageParser.metaContent(in: html, property: "og:image") == "https://example.com/x.jpg")
    }

    @Test func metaContentDecodesEntities() {
        let html = #"<meta property="og:title" content="Tom &amp; Jerry &#8212; &quot;Show&quot;"/>"#
        #expect(SpotifyPageParser.metaContent(in: html, property: "og:title") == "Tom & Jerry — \"Show\"")
    }

    @Test func metaContentReturnsNilWhenMissing() {
        #expect(SpotifyPageParser.metaContent(in: "<html></html>", property: "og:description") == nil)
    }

    // MARK: - artist(fromOgDescription:)

    @Test func artistFromAlbumDescription() {
        // " · "(U+00B7)区切りの先頭セグメント
        #expect(SpotifyPageParser.artist(
            fromOgDescription: "Pink Floyd · album · 1973 · 10 songs", kind: .album
        ) == "Pink Floyd")
    }

    @Test func artistFromPlaylistDescription() {
        // 先頭が"Playlist"なら2番目セグメントがキュレーター
        #expect(SpotifyPageParser.artist(
            fromOgDescription: "Playlist · Spotify · 50 items · 33.6M saves", kind: .playlist
        ) == "Spotify")
    }

    @Test func artistFromNonstandardPlaylistDescription() {
        // "Playlist · ..."形式でなければ"Spotify"に倒す
        #expect(SpotifyPageParser.artist(
            fromOgDescription: "50 items · 33.6M saves", kind: .playlist
        ) == "Spotify")
        #expect(SpotifyPageParser.artist(
            fromOgDescription: "", kind: .playlist
        ) == "Spotify")
    }

    @Test func artistFromShortDescription() {
        // セグメント不足の変則: アルバムは先頭そのもの、空なら空
        #expect(SpotifyPageParser.artist(
            fromOgDescription: "Single Artist", kind: .album
        ) == "Single Artist")
        #expect(SpotifyPageParser.artist(
            fromOgDescription: "", kind: .album
        ) == "")
    }

    // MARK: - decodeHTMLEntities

    @Test func decodesNamedAndNumericEntities() {
        #expect(SpotifyPageParser.decodeHTMLEntities("&amp;") == "&")
        #expect(SpotifyPageParser.decodeHTMLEntities("&lt;&gt;") == "<>")
        #expect(SpotifyPageParser.decodeHTMLEntities("&quot;") == "\"")
        #expect(SpotifyPageParser.decodeHTMLEntities("&#39;") == "'")
        #expect(SpotifyPageParser.decodeHTMLEntities("&#x27;") == "'")
        #expect(SpotifyPageParser.decodeHTMLEntities("&apos;") == "'")
    }

    @Test func doesNotDoubleDecodeAmpersand() {
        // &amp;lt; → "&lt;"(エスケープ済みリテラル)であって"<"ではない
        #expect(SpotifyPageParser.decodeHTMLEntities("&amp;lt;") == "&lt;")
    }
}

/// AppIconImageProcessor(Shared/AppIconImageProcessor.swift)の純ロジックテスト
struct AppIconImageProcessorTests {

    private struct RGBA: Equatable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    /// テスト用画像を生成して PNG (または EXIF orientation 付き JPEG/TIFF/PNG) にエンコードする。
    /// draw ブロックは CGContext (左下原点, width×height) に描画する。
    private func makeImageData(
        width: Int,
        height: Int,
        orientation: CGImagePropertyOrientation? = nil,
        type: String = "public.png",
        draw: (CGContext) -> Void
    ) -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        draw(ctx)
        let image = ctx.makeImage()!
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, type as CFString, 1, nil)!
        let options: [CFString: Any]? = orientation.map { [kCGImagePropertyOrientation: $0.rawValue] }
        CGImageDestinationAddImage(dest, image, options as CFDictionary?)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    /// PNG データをデコードし、指定ピクセル座標(左上原点 x, y)の RGBA 値を返す
    private func decodeAndSample(_ pngData: Data, x: Int, y: Int) -> (width: Int, height: Int, pixel: RGBA)? {
        guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let offset = y * bytesPerRow + x * 4
        let pixel = RGBA(r: buffer[offset], g: buffer[offset + 1], b: buffer[offset + 2], a: buffer[offset + 3])
        return (width, height, pixel)
    }

    // MARK: - centerSquareCropRect

    @Test func centerSquareCropRectSquare() {
        #expect(AppIconImageProcessor.centerSquareCropRect(width: 200, height: 200) == CGRect(x: 0, y: 0, width: 200, height: 200))
    }

    @Test func centerSquareCropRectLandscape() {
        #expect(AppIconImageProcessor.centerSquareCropRect(width: 300, height: 100) == CGRect(x: 100, y: 0, width: 100, height: 100))
    }

    @Test func centerSquareCropRectPortrait() {
        #expect(AppIconImageProcessor.centerSquareCropRect(width: 100, height: 300) == CGRect(x: 0, y: 100, width: 100, height: 100))
    }

    @Test func centerSquareCropRectInvalidSizes() {
        #expect(AppIconImageProcessor.centerSquareCropRect(width: 0, height: 100) == .zero)
        #expect(AppIconImageProcessor.centerSquareCropRect(width: 100, height: 0) == .zero)
        #expect(AppIconImageProcessor.centerSquareCropRect(width: -10, height: 100) == .zero)
        #expect(AppIconImageProcessor.centerSquareCropRect(width: 100, height: -5) == .zero)
    }

    // MARK: - normalizeSquarePNG

    @Test func normalizeSquareImageProduces824PNG() {
        let input = makeImageData(width: 100, height: 100) { ctx in
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        }
        let png = AppIconImageProcessor.normalizeSquarePNG(from: input)
        #expect(png != nil)
        let sampled = png.flatMap { decodeAndSample($0, x: 412, y: 412) }
        #expect(sampled?.width == 824)
        #expect(sampled?.height == 824)
        #expect(sampled?.pixel == RGBA(r: 0, g: 0, b: 255, a: 255))
    }

    @Test func normalizeLandscapeCropsCenterSquare() {
        // 横長 300×100: 左赤・中央緑・右青 → 中央正方形(緑)のみ残る
        let input = makeImageData(width: 300, height: 100) { ctx in
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
            ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 100, y: 0, width: 100, height: 100))
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 200, y: 0, width: 100, height: 100))
        }
        let png = AppIconImageProcessor.normalizeSquarePNG(from: input)
        #expect(png != nil)
        let leftEdge = png.flatMap { decodeAndSample($0, x: 20, y: 412) }
        let center = png.flatMap { decodeAndSample($0, x: 412, y: 412) }
        let rightEdge = png.flatMap { decodeAndSample($0, x: 804, y: 412) }
        #expect(center?.width == 824)
        #expect(center?.height == 824)
        #expect(leftEdge?.pixel == RGBA(r: 0, g: 255, b: 0, a: 255))
        #expect(center?.pixel == RGBA(r: 0, g: 255, b: 0, a: 255))
        #expect(rightEdge?.pixel == RGBA(r: 0, g: 255, b: 0, a: 255))
    }

    @Test func normalizePortraitCropsCenterSquare() {
        // 縦長 100×300: 下赤・中央緑・上青(CGContext座標) → 中央正方形(緑)のみ残る
        let input = makeImageData(width: 100, height: 300) { ctx in
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
            ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 100, width: 100, height: 100))
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 200, width: 100, height: 100))
        }
        let png = AppIconImageProcessor.normalizeSquarePNG(from: input)
        #expect(png != nil)
        let topEdge = png.flatMap { decodeAndSample($0, x: 412, y: 20) }
        let center = png.flatMap { decodeAndSample($0, x: 412, y: 412) }
        let bottomEdge = png.flatMap { decodeAndSample($0, x: 412, y: 804) }
        #expect(center?.width == 824)
        #expect(center?.height == 824)
        #expect(topEdge?.pixel == RGBA(r: 0, g: 255, b: 0, a: 255))
        #expect(center?.pixel == RGBA(r: 0, g: 255, b: 0, a: 255))
        #expect(bottomEdge?.pixel == RGBA(r: 0, g: 255, b: 0, a: 255))
    }

    @Test func normalizeAppliesExifOrientation6BeforeCropping() {
        // 生ピクセルは横長 300×100、EXIF orientation=6 (90°CW → 正立時は縦長 100×300)。
        // 生の中央1/3(x: 100..<200)の上半分(y: 50..<100)を緑、下半分(y: 0..<50)を青にする。
        // 90°CW で正立させると、生の上半分が正立の右半分へ、生の下半分が正立の左半分へ写る。
        // TIFF 形式で書き出すことで EXIF orientation タグを確実に保持する。
        let input = makeImageData(width: 300, height: 100, orientation: .right, type: "public.tiff") { ctx in
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 100))
            ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 100, y: 50, width: 100, height: 50))
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 100, y: 0, width: 100, height: 50))
        }
        let png = AppIconImageProcessor.normalizeSquarePNG(from: input)
        #expect(png != nil)
        let leftHalf = png.flatMap { decodeAndSample($0, x: 200, y: 412) }
        let rightHalf = png.flatMap { decodeAndSample($0, x: 624, y: 412) }
        #expect(leftHalf?.width == 824)
        #expect(leftHalf?.height == 824)
        #expect(leftHalf?.pixel == RGBA(r: 0, g: 0, b: 255, a: 255))
        #expect(rightHalf?.pixel == RGBA(r: 0, g: 255, b: 0, a: 255))
    }

    @Test func normalizePreservesTransparency() {
        let input = makeImageData(width: 100, height: 100) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 100, height: 100))
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 25, y: 25, width: 50, height: 50))
        }
        let png = AppIconImageProcessor.normalizeSquarePNG(from: input)
        #expect(png != nil)
        let corner = png.flatMap { decodeAndSample($0, x: 10, y: 10) }
        let center = png.flatMap { decodeAndSample($0, x: 412, y: 412) }
        #expect(corner?.pixel.a == 0)
        #expect(center?.pixel == RGBA(r: 255, g: 0, b: 0, a: 255))
    }

    @Test func normalizeRejectsEmptyOrInvalidData() {
        #expect(AppIconImageProcessor.normalizeSquarePNG(from: Data()) == nil)
        #expect(AppIconImageProcessor.normalizeSquarePNG(from: Data("not an image".utf8)) == nil)
        let valid = makeImageData(width: 10, height: 10) { ctx in
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
        }
        #expect(AppIconImageProcessor.normalizeSquarePNG(from: valid, targetSize: 0) == nil)
        #expect(AppIconImageProcessor.normalizeSquarePNG(from: valid, targetSize: -1) == nil)
    }
}

#if DEBUG
struct ShowcaseCatalogTests {

    @Test func defaultDirectoryResolvesRepoAssetsShowcaseAndLoadsSortedImages() {
        let dir = ShowcaseCatalog.defaultMaterialsDirectory()
        #expect(dir.lastPathComponent == "showcase")
        #expect(dir.deletingLastPathComponent().lastPathComponent == "assets")

        let entries = ShowcaseCatalog.loadEntries(from: dir)
        #expect(entries.count == 18)
        #expect(entries.first?.id == "showcase:01_jazz_midnight_corridor.jpg")
        #expect(entries.first?.slotIndex == 0)
        #expect(entries.last?.id == "showcase:18_rnb_warm_honey.jpg")
        #expect(entries.last?.slotIndex == 17)
        for (i, entry) in entries.enumerated() {
            #expect(entry.slotIndex == i)
            #expect(ShowcaseCatalog.isShowcaseEntry(entry))
            let fileURL = ShowcaseCatalog.localArtworkURL(for: entry)
            #expect(fileURL != nil)
            #expect(fileURL?.isFileURL == true)
            #expect(FileManager.default.fileExists(atPath: fileURL?.path ?? ""))
        }
    }

    @Test func resolveMaterialsDirectoryRespectsEnvOverride() {
        let custom = "/tmp/custom-showcase-dir"
        let resolved = ShowcaseCatalog.resolveMaterialsDirectory(
            environment: [ShowcaseCatalog.directoryEnvKey: custom]
        )
        #expect(resolved.path == custom)

        let whitespaceOnly = ShowcaseCatalog.resolveMaterialsDirectory(
            environment: [ShowcaseCatalog.directoryEnvKey: "   "]
        )
        #expect(whitespaceOnly.path == ShowcaseCatalog.defaultMaterialsDirectory().path)
    }

    @Test func loadEntriesFiltersExtensionsAndSortsAscending() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sleeves-showcase-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let filenames = [
            "03_cover.PNG",
            "01_cover.jpg",
            "02_cover.jpeg",
            "README.md",
            ".hidden.jpg",
            "notes.txt",
        ]
        for name in filenames {
            try Data([0x00]).write(to: tmpDir.appendingPathComponent(name))
        }

        let entries = ShowcaseCatalog.loadEntries(from: tmpDir)
        #expect(entries.map(\.id) == [
            "showcase:01_cover.jpg",
            "showcase:02_cover.jpeg",
            "showcase:03_cover.PNG",
        ])
        #expect(entries.map(\.slotIndex) == [0, 1, 2])
        #expect(entries.map(\.title) == ["01_cover", "02_cover", "03_cover"])
    }

    @Test func loadEntriesReturnsEmptyForMissingDirectory() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("sleeves-nonexistent-\(UUID().uuidString)", isDirectory: true)
        let entries = ShowcaseCatalog.loadEntries(from: missing)
        #expect(entries.isEmpty)
    }

    @Test func localArtworkURLReturnsNilForNonShowcaseEntry() {
        let real = MediaEntry(
            kind: .album,
            provider: .appleMusic,
            id: "1440842296",
            title: "Brown Sugar",
            artist: "D'Angelo",
            country: "jp",
            url: "https://music.apple.com/jp/album/brown-sugar/1440842296",
            artworkURL: "file:///tmp/fake.jpg",
            addedAt: Date(timeIntervalSince1970: 0),
            slotIndex: 0
        )
        #expect(!ShowcaseCatalog.isShowcaseEntry(real))
        #expect(ShowcaseCatalog.localArtworkURL(for: real) == nil)
    }
}
#endif

/// ShareWatermarkLayout(Shared/ShareWatermarkLayout.swift)の寸法・切り欠き回避テスト
struct ShareWatermarkLayoutTests {

    @Test func smallCanvasClampsSizeTo24() {
        let layout = ShareWatermarkLayout.compute(
            canvasSize: CGSize(width: 200, height: 180),
            transparentRegions: []
        )
        // size = 24 -> fontSize = (24 * 20 / 34).rounded() = 14
        // iconTextSpacing = max(6, (24 * 11 / 34).rounded()) = 8
        let expectedCornerRadius: CGFloat = 24 * (185.0 / 824.0)
        #expect(layout.size == 24)
        #expect(layout.cornerRadius == expectedCornerRadius)
        #expect(layout.fontSize == 14)
        #expect(layout.iconTextSpacing == 8)
        #expect(layout.tracking == 14 * -0.02)
        #expect(layout.trailingMargin == 10)
        #expect(layout.bottomMargin == 10)
        #expect(layout.opacity == 0.8)
    }

    @Test func mediumCanvasScalesProportionally() {
        let layout = ShareWatermarkLayout.compute(
            canvasSize: CGSize(width: 600, height: 400),
            transparentRegions: []
        )
        // shortSide = 400 -> (400 * 0.085).rounded() = 34
        // fontSize = (34 * 20 / 34).rounded() = 20
        // iconTextSpacing = max(6, (34 * 11 / 34).rounded()) = 11
        // baseMargin = max(10, (34 * 0.35).rounded()) = 12
        let expectedCornerRadius: CGFloat = 34 * (185.0 / 824.0)
        #expect(layout.size == 34)
        #expect(layout.cornerRadius == expectedCornerRadius)
        #expect(layout.fontSize == 20)
        #expect(layout.iconTextSpacing == 11)
        #expect(layout.tracking == 20 * -0.02)
        #expect(layout.trailingMargin == 12)
        #expect(layout.bottomMargin == 12)
        #expect(layout.opacity == 0.8)
    }

    @Test func largeCanvasClampsSizeTo44() {
        let layout = ShareWatermarkLayout.compute(
            canvasSize: CGSize(width: 1200, height: 800),
            transparentRegions: []
        )
        // size = 44 -> fontSize = (44 * 20 / 34).rounded() = 26
        // iconTextSpacing = max(6, (44 * 11 / 34).rounded()) = 14
        // baseMargin = max(10, (44 * 0.35).rounded()) = 15
        let expectedCornerRadius: CGFloat = 44 * (185.0 / 824.0)
        #expect(layout.size == 44)
        #expect(layout.cornerRadius == expectedCornerRadius)
        #expect(layout.fontSize == 26)
        #expect(layout.iconTextSpacing == 14)
        #expect(layout.tracking == 26 * -0.02)
        #expect(layout.trailingMargin == 15)
        #expect(layout.bottomMargin == 15)
        #expect(layout.opacity == 0.8)
    }

    @Test func bottomRightNotchShiftsTrailingMarginOnly() {
        let canvas = CGSize(width: 600, height: 400)
        let leftNotch = CGRect(x: 0, y: 340, width: 48, height: 60)
        let topRightNotch = CGRect(x: 540, y: 0, width: 60, height: 40)
        let innerRegion = CGRect(x: 200, y: 200, width: 80, height: 80)
        let emptyNotch = CGRect(x: 600, y: 400, width: 0, height: 0)

        let unaffected = ShareWatermarkLayout.compute(
            canvasSize: canvas,
            transparentRegions: [leftNotch, topRightNotch, innerRegion, emptyNotch]
        )
        #expect(unaffected.trailingMargin == 12)
        #expect(unaffected.bottomMargin == 12)

        let rightNotchSmall = CGRect(x: 560, y: 360, width: 40, height: 40)
        let rightNotchLarge = CGRect(x: 540, y: 350, width: 60, height: 50)
        let shifted = ShareWatermarkLayout.compute(
            canvasSize: canvas,
            transparentRegions: [leftNotch, rightNotchSmall, rightNotchLarge]
        )
        let expectedTrailingMargin: CGFloat = 60 + 12
        #expect(shifted.trailingMargin == expectedTrailingMargin)
        #expect(shifted.bottomMargin == 12)
    }
}

/// ShelfLimits(Shared/ShelfLimits.swift)の純ロジックテスト
struct ShelfLimitsTests {

    @Test func freePresetValues() {
        #expect(ShelfLimits.free.maxShelfCount == 2)
        #expect(ShelfLimits.free.maxColumns == 4)
        #expect(ShelfLimits.free.maxRows == 3)
        #expect(ShelfLimits.current == .free)
    }

    @Test func unlockedPresetValues() {
        #expect(ShelfLimits.unlocked.maxShelfCount == Int.max)
        #expect(ShelfLimits.unlocked.maxColumns == 10)
        #expect(ShelfLimits.unlocked.maxRows == 10)
    }

    @Test func canCreateShelfBoundaries() {
        #expect(ShelfLimits.free.canCreateShelf(currentCount: 0))
        #expect(ShelfLimits.free.canCreateShelf(currentCount: 1))
        #expect(!ShelfLimits.free.canCreateShelf(currentCount: 2))
        #expect(!ShelfLimits.free.canCreateShelf(currentCount: 3))

        #expect(ShelfLimits.unlocked.canCreateShelf(currentCount: 0))
        #expect(ShelfLimits.unlocked.canCreateShelf(currentCount: 100))
        #expect(!ShelfLimits.unlocked.canCreateShelf(currentCount: Int.max))
    }

    @Test func clampColumnsAndRowsBoundaries() {
        // 下限(1未満)は1へクランプ
        #expect(ShelfLimits.free.clampColumns(-5) == 1)
        #expect(ShelfLimits.free.clampColumns(0) == 1)
        #expect(ShelfLimits.free.clampRows(-2) == 1)
        #expect(ShelfLimits.free.clampRows(0) == 1)

        // 範囲内はそのまま
        #expect(ShelfLimits.free.clampColumns(1) == 1)
        #expect(ShelfLimits.free.clampColumns(4) == 4)
        #expect(ShelfLimits.free.clampRows(1) == 1)
        #expect(ShelfLimits.free.clampRows(3) == 3)

        // 上限超過はmaxColumns/maxRowsへクランプ
        #expect(ShelfLimits.free.clampColumns(5) == 4)
        #expect(ShelfLimits.free.clampColumns(10) == 4)
        #expect(ShelfLimits.free.clampRows(4) == 3)
        #expect(ShelfLimits.free.clampRows(10) == 3)

        // unlocked上限(10×10)
        #expect(ShelfLimits.unlocked.clampColumns(0) == 1)
        #expect(ShelfLimits.unlocked.clampColumns(10) == 10)
        #expect(ShelfLimits.unlocked.clampColumns(15) == 10)
        #expect(ShelfLimits.unlocked.clampRows(0) == 1)
        #expect(ShelfLimits.unlocked.clampRows(10) == 10)
        #expect(ShelfLimits.unlocked.clampRows(15) == 10)
    }
}

/// ShelfSettings(Shared/ShelfSettings.swift)の寸法クランプ・デコードテスト
struct ShelfSettingsTests {

    @Test func defaultIsWithinFreeLimits() {
        let def = ShelfSettings.default
        #expect(def.columns == 3)
        #expect(def.rows == 2)
        #expect(def.artworkSize == .l)
        #expect(def.shelfStyle == .ledge)
        #expect(def.columnSpacing == 55)
        #expect(def.rowSpacing == 24)
        #expect(def.confirmDelete == false)
        #expect(def.plugins.isEmpty)
        #expect((1...ShelfLimits.free.maxColumns).contains(def.columns))
        #expect((1...ShelfLimits.free.maxRows).contains(def.rows))
    }

    @Test func decodePreservesLegacyFallbacksWhenKeysMissing() throws {
        let json = #"{"columns":3,"rows":2,"artworkSize":"l"}"#
        let decoded = try JSONDecoder().decode(ShelfSettings.self, from: Data(json.utf8))
        #expect(decoded.shelfStyle == .store)
        #expect(decoded.confirmDelete == true)
        #expect(decoded.columnSpacing == ShelfSettings.defaultColumnSpacing)
        #expect(decoded.rowSpacing == ShelfSettings.defaultRowSpacing)
        #expect(decoded.plugins.isEmpty)
    }

    @Test func initClampsOutOfRangeValuesToCurrentLimits() {
        let over = ShelfSettings(columns: 10, rows: 10, artworkSize: .m)
        #expect(over.columns == 4)
        #expect(over.rows == 3)

        let under = ShelfSettings(columns: 0, rows: -3, artworkSize: .s)
        #expect(under.columns == 1)
        #expect(under.rows == 1)
    }

    @Test func jsonDecodeClampsOversizedDimensionsToCurrentLimits() throws {
        let json = #"{"columns":8,"rows":6,"artworkSize":"l"}"#
        let decoded = try JSONDecoder().decode(ShelfSettings.self, from: Data(json.utf8))
        #expect(decoded.columns == 4)
        #expect(decoded.rows == 3)
        #expect(decoded.artworkSize == .l)

        // 旧フォーマット(capacity: 20 → 5×4)も現行上限4×3にクランプされる
        let legacyJSON = #"{"capacity":20,"artworkSize":"m"}"#
        let legacyDecoded = try JSONDecoder().decode(ShelfSettings.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.columns == 4)
        #expect(legacyDecoded.rows == 3)
    }

    @Test func clampedToUnlockedAllowsUpTo10x10() {
        var expanded = ShelfSettings(columns: 4, rows: 3, artworkSize: .l)
        expanded.columns = 10
        expanded.rows = 10
        let unlocked = expanded.clamped(to: .unlocked)
        #expect(unlocked.columns == 10)
        #expect(unlocked.rows == 10)

        let overUnlocked = ShelfSettings(columns: 12, rows: 15, artworkSize: .l, limits: .unlocked)
        #expect(overUnlocked.columns == 10)
        #expect(overUnlocked.rows == 10)

        // デフォルト(.current = .free)でクランプすると4×3に収まる
        let backToFree = unlocked.clamped()
        #expect(backToFree.columns == 4)
        #expect(backToFree.rows == 3)
    }

    @Test func pegboardShelfStyleRoundTripsThroughJSON() throws {
        #expect(ShelfSettings.ShelfStyle.pegboard.rawValue == "pegboard")
        #expect(ShelfSettings.ShelfStyle.pegboard.label == "Pegboard")

        let original = ShelfSettings(
            columns: 3,
            rows: 2,
            artworkSize: .m,
            shelfStyle: .pegboard,
            plugins: [
                "pegboard-shelf": PluginState(
                    enabled: true,
                    values: [
                        "neon-color": .string("cyber-cyan"),
                        "neon-brightness": .number(0.75),
                        "glow-spread": .number(0.60),
                        "hole-size": .number(7.0),
                        "hook-lip": .number(4.0),
                    ]
                )
            ]
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ShelfSettings.self, from: data)
        #expect(decoded == original)
        #expect(decoded.shelfStyle == .pegboard)

        // 未知のshelfStyle値は従来通り .store にフォールバックする
        let unknownJSON = #"{"columns":3,"rows":2,"artworkSize":"l","shelfStyle":"future-style"}"#
        let unknownDecoded = try JSONDecoder().decode(ShelfSettings.self, from: Data(unknownJSON.utf8))
        #expect(unknownDecoded.shelfStyle == .store)
    }

    @Test func pegboardMultiZoneGradientPresetsRoundTripThroughJSON() throws {
        for preset in ["cyber-gradient", "sunset-gradient", "aurora-gradient"] {
            let original = ShelfSettings(
                columns: 3,
                rows: 2,
                artworkSize: .l,
                shelfStyle: .pegboard,
                plugins: [
                    "pegboard-shelf": PluginState(
                        enabled: true,
                        values: [
                            "neon-color": .string(preset),
                            "neon-brightness": .number(0.88),
                            "glow-spread": .number(0.70),
                        ]
                    )
                ]
            )
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(ShelfSettings.self, from: data)
            #expect(decoded == original)
            #expect(decoded.plugins["pegboard-shelf"]?.values["neon-color"] == .string(preset))
        }
    }

    @Test func pegboardBoardColorRoundTripsThroughJSON() throws {
        for boardColor in ["black", "white"] {
            let original = ShelfSettings(
                columns: 3,
                rows: 2,
                artworkSize: .l,
                shelfStyle: .pegboard,
                plugins: [
                    "pegboard-shelf": PluginState(
                        enabled: true,
                        values: [
                            "board-color": .string(boardColor),
                            "neon-color": .string("cyber-gradient"),
                            "neon-brightness": .number(0.88),
                            "glow-spread": .number(0.70),
                        ]
                    )
                ]
            )
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(ShelfSettings.self, from: data)
            #expect(decoded == original)
            #expect(decoded.plugins["pegboard-shelf"]?.values["board-color"] == .string(boardColor))
        }
    }

    @Test func pegboardNeonMotionAndNowPlayingRoundTripThroughJSON() throws {
        for motion in ["static", "flicker", "breathe", "flow"] {
            let original = ShelfSettings(
                columns: 3,
                rows: 2,
                artworkSize: .l,
                shelfStyle: .pegboard,
                plugins: [
                    "pegboard-shelf": PluginState(
                        enabled: true,
                        values: [
                            "board-color": .string("black"),
                            "neon-color": .string("now-playing"),
                            "neon-motion": .string(motion),
                            "neon-brightness": .number(0.88),
                            "glow-spread": .number(0.70),
                        ]
                    )
                ]
            )
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(ShelfSettings.self, from: data)
            #expect(decoded == original)
            #expect(decoded.plugins["pegboard-shelf"]?.values["neon-color"] == .string("now-playing"))
            #expect(decoded.plugins["pegboard-shelf"]?.values["neon-motion"] == .string(motion))
        }
    }

    @Test func clotheslineShelfStyleRoundTripsThroughJSON() throws {
        #expect(ShelfSettings.ShelfStyle.clothesline.rawValue == "clothesline")
        #expect(ShelfSettings.ShelfStyle.clothesline.label == "Clothesline")

        let cases: [(pins: String, rope: String)] = [
            ("wood", "hemp"),
            ("pastel", "white"),
            ("brass", "wire"),
        ]
        for pair in cases {
            let original = ShelfSettings(
                columns: 4,
                rows: 2,
                artworkSize: .m,
                shelfStyle: .clothesline,
                plugins: [
                    "clothesline-shelf": PluginState(
                        enabled: true,
                        values: [
                            "clothesline-pins": .string(pair.pins),
                            "clothesline-rope": .string(pair.rope),
                            "clothesline-breeze": .number(0.60),
                            "clothesline-wave": .number(0.75),
                            "clothesline-sag": .number(0.50),
                        ]
                    )
                ]
            )
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(ShelfSettings.self, from: data)
            #expect(decoded == original)
            #expect(decoded.shelfStyle == .clothesline)
            #expect(decoded.plugins["clothesline-shelf"]?.values["clothesline-pins"] == .string(pair.pins))
            #expect(decoded.plugins["clothesline-shelf"]?.values["clothesline-rope"] == .string(pair.rope))
            #expect(decoded.plugins["clothesline-shelf"]?.values["clothesline-breeze"] == .number(0.60))
            #expect(decoded.plugins["clothesline-shelf"]?.values["clothesline-wave"] == .number(0.75))
            #expect(decoded.plugins["clothesline-shelf"]?.values["clothesline-sag"] == .number(0.50))
        }
    }

    @Test func modularShelfStyleRoundTripsThroughJSON() throws {
        #expect(ShelfSettings.ShelfStyle.modular.rawValue == "modular")
        #expect(ShelfSettings.ShelfStyle.modular.label == "Modular Rack")

        let cases: [(panel: String, frame: String)] = [
            ("pure-white", "chrome"),
            ("graphite", "black-chrome"),
            ("open", "brass"),
        ]
        for pair in cases {
            let original = ShelfSettings(
                columns: 4,
                rows: 2,
                artworkSize: .m,
                shelfStyle: .modular,
                plugins: [
                    "modular-rack": PluginState(
                        enabled: true,
                        values: [
                            "modular-panel": .string(pair.panel),
                            "modular-frame": .string(pair.frame),
                            "modular-depth": .number(0.65),
                            "modular-feet": .number(0.70),
                        ]
                    )
                ]
            )
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(ShelfSettings.self, from: data)
            #expect(decoded == original)
            #expect(decoded.shelfStyle == .modular)
            #expect(decoded.plugins["modular-rack"]?.values["modular-panel"] == .string(pair.panel))
            #expect(decoded.plugins["modular-rack"]?.values["modular-frame"] == .string(pair.frame))
            #expect(decoded.plugins["modular-rack"]?.values["modular-depth"] == .number(0.65))
            #expect(decoded.plugins["modular-rack"]?.values["modular-feet"] == .number(0.70))
        }
    }

    @Test func slatWallShelfStyleRoundTripsThroughJSON() throws {
        #expect(ShelfSettings.ShelfStyle.slatWall.rawValue == "slat-wall")
        #expect(ShelfSettings.ShelfStyle.slatWall.label == "Slat Wall")

        let cases: [(wood: String, lip: String, tone: String)] = [
            ("oak", "black", "warm"),
            ("walnut", "brass", "amber"),
            ("pine", "aluminum", "neutral"),
        ]
        for combo in cases {
            let original = ShelfSettings(
                columns: 3,
                rows: 2,
                artworkSize: .l,
                shelfStyle: .slatWall,
                plugins: [
                    "slat-wall": PluginState(
                        enabled: true,
                        values: [
                            "slat-wood": .string(combo.wood),
                            "slat-lip": .string(combo.lip),
                            "slat-light-tone": .string(combo.tone),
                            "slat-density": .number(0.50),
                            "slat-light": .number(0.75),
                        ]
                    )
                ]
            )
            let data = try JSONEncoder().encode(original)
            let decoded = try JSONDecoder().decode(ShelfSettings.self, from: data)
            #expect(decoded == original)
            #expect(decoded.shelfStyle == .slatWall)
            #expect(decoded.plugins["slat-wall"]?.values["slat-wood"] == .string(combo.wood))
            #expect(decoded.plugins["slat-wall"]?.values["slat-lip"] == .string(combo.lip))
            #expect(decoded.plugins["slat-wall"]?.values["slat-light-tone"] == .string(combo.tone))
            #expect(decoded.plugins["slat-wall"]?.values["slat-density"] == .number(0.50))
            #expect(decoded.plugins["slat-wall"]?.values["slat-light"] == .number(0.75))
        }
    }

    @Test func unknownShelfStyleFallsBackToStore() throws {
        for rawStyle in ["future-whimsical-shelf", "unknown", ""] {
            let json = #"{"columns":3,"rows":2,"artworkSize":"l","shelfStyle":"\#(rawStyle)"}"#
            let decoded = try JSONDecoder().decode(ShelfSettings.self, from: Data(json.utf8))
            #expect(decoded.shelfStyle == .store)
        }
    }

    @Test func pluginChoiceGradientIconEquatability() {
        typealias Icon = PluginParameterSpec.Options.Choice.Icon
        let cyberA = Icon.gradient([
            .init(red: 0.06, green: 0.90, blue: 1.0),
            .init(red: 0.28, green: 0.22, blue: 1.0),
            .init(red: 1.0, green: 0.16, blue: 0.58),
        ])
        let cyberB = Icon.gradient([
            .init(red: 0.06, green: 0.90, blue: 1.0),
            .init(red: 0.28, green: 0.22, blue: 1.0),
            .init(red: 1.0, green: 0.16, blue: 0.58),
        ])
        let sunset = Icon.gradient([
            .init(red: 1.0, green: 0.58, blue: 0.10),
            .init(red: 1.0, green: 0.16, blue: 0.58),
            .init(red: 0.58, green: 0.20, blue: 1.0),
        ])
        let solid = Icon.color(red: 0.06, green: 0.90, blue: 1.0)

        #expect(cyberA == cyberB)
        #expect(cyberA != sunset)
        #expect(cyberA != solid)
    }

    @Test func wallNoneRoundTripsThroughJSON() throws {
        let original = ShelfSettings(
            columns: 3,
            rows: 2,
            artworkSize: .l,
            shelfStyle: .store,
            plugins: [
                "wall": PluginState(
                    enabled: true,
                    values: [
                        "wall": .string("none"),
                        "aging-sepia": .number(0.26),
                        "aging-stains": .number(0.39),
                        "aging-fade-marks": .number(0.28),
                    ]
                )
            ]
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ShelfSettings.self, from: data)
        #expect(decoded == original)
        #expect(decoded.plugins["wall"]?.enabled == true)
        #expect(decoded.plugins["wall"]?.values["wall"] == .string("none"))
    }

    @Test func pluginChoiceTransparentIconEquatability() {
        typealias Icon = PluginParameterSpec.Options.Choice.Icon
        let transparentA = Icon.transparent
        let transparentB = Icon.transparent
        let solid = Icon.color(red: 0.5, green: 0.5, blue: 0.5)
        let texture = Icon.texture("concrete")

        #expect(transparentA == transparentB)
        #expect(transparentA != solid)
        #expect(transparentA != texture)
    }
}

/// App Sandbox 下での AppleEvent 再生制御に関する再発防止テスト。
/// 子プロセス `/usr/bin/osascript` 呼び出しの混入と entitlements の欠落を防ぐ。
struct AppSandboxAppleEventsTests {

    private static var macOSAppRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SleevesTests
            .deletingLastPathComponent() // apps/macos
    }

    private static func stripComments(from source: String) -> [(lineNumber: Int, code: String)] {
        var results: [(Int, String)] = []
        var blockCommentDepth = 0
        let lines = source.components(separatedBy: .newlines)

        for (index, line) in lines.enumerated() {
            let chars = Array(line)
            var i = 0
            var inString = false
            var escaped = false
            var code = ""

            while i < chars.count {
                let c = chars[i]
                let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil

                if blockCommentDepth > 0 {
                    if c == "/" && next == "*" {
                        blockCommentDepth += 1
                        i += 2
                    } else if c == "*" && next == "/" {
                        blockCommentDepth -= 1
                        i += 2
                    } else {
                        i += 1
                    }
                    continue
                }

                if inString {
                    code.append(c)
                    if escaped {
                        escaped = false
                    } else if c == "\\" {
                        escaped = true
                    } else if c == "\"" {
                        inString = false
                    }
                    i += 1
                    continue
                }

                if c == "/" && next == "/" {
                    break
                } else if c == "/" && next == "*" {
                    blockCommentDepth += 1
                    i += 2
                } else {
                    if c == "\"" {
                        inString = true
                    }
                    code.append(c)
                    i += 1
                }
            }
            results.append((index + 1, code))
        }
        return results
    }

    @Test func noOsascriptSubprocessInAppSources() throws {
        let root = Self.macOSAppRootURL
        let directories = [
            root.appendingPathComponent("Shared", isDirectory: true),
            root.appendingPathComponent("Sleeves", isDirectory: true),
        ]

        var swiftFiles: [URL] = []
        for dir in directories {
            guard let enumerator = FileManager.default.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey]
            ) else {
                Issue.record("Failed to enumerate \(dir.path)")
                return
            }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                swiftFiles.append(fileURL)
            }
        }

        #expect(!swiftFiles.isEmpty)

        var violations: [String] = []
        for fileURL in swiftFiles {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            for (lineNumber, code) in Self.stripComments(from: content) {
                if code.contains("\"/usr/bin/osascript\"") {
                    let relativePath = fileURL.path.replacingOccurrences(of: root.path + "/", with: "")
                    violations.append("\(relativePath):\(lineNumber)")
                }
            }
        }

        #expect(
            violations.isEmpty,
            "App Sandbox forbids /usr/bin/osascript subprocesses; use NSAppleScript instead. Found in: \(violations.joined(separator: ", "))"
        )
    }

    @Test func sandboxEntitlementsIncludeAppleEventExceptions() throws {
        let entitlementsURL = Self.macOSAppRootURL
            .appendingPathComponent("Sleeves/Sleeves.entitlements")
        let data = try Data(contentsOf: entitlementsURL)
        let plistObject = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        )
        let plist = try #require(plistObject as? [String: Any])

        try #require((plist["com.apple.security.app-sandbox"] as? Bool) == true)
        let exceptions = try #require(
            plist["com.apple.security.temporary-exception.apple-events"] as? [String]
        )
        #expect(exceptions.contains("com.apple.Music"))
        #expect(exceptions.contains("com.spotify.client"))
        #expect(!exceptions.contains("com.apple.shortcuts.events"))
    }
}

/// Unified NowPlayingTrack / NowPlayingState / ExternalNowPlayingInfo
/// (Shared/InAppPlaybackModel.swift) の純ロジックテスト
struct NowPlayingModelTests {

    private let sampleArtworkURL = URL(string: "https://example.com/art-120x120.jpg")

    private func makeEntry(
        id: String,
        provider: MediaEntry.Provider,
        kind: MediaEntry.Kind,
        title: String
    ) -> MediaEntry {
        MediaEntry(
            kind: kind,
            provider: provider,
            id: id,
            title: title,
            artist: "Artist",
            country: "jp",
            url: "https://example.com/\(id)",
            artworkURL: "",
            addedAt: .distantPast,
            slotIndex: 0
        )
    }

    // MARK: - Title & subtitle fallback

    @Test func subtitleTrimsWhitespaceAndPrefersExplicitSubtitle() {
        let track = NowPlayingTrack.make(
            source: .appleMusicInApp,
            entryID: "pl.123",
            albumTitle: nil,
            title: "  Midnight Groove ",
            subtitle: "  The Night Owls \n",
            fallbackArtist: "Fallback Artist",
            artworkURL: sampleArtworkURL
        )
        #expect(track?.source == .appleMusicInApp)
        #expect(track?.entryID == "pl.123")
        #expect(track?.title == "Midnight Groove")
        #expect(track?.subtitle == "The Night Owls")
        #expect(track?.artworkURL == sampleArtworkURL)
    }

    @Test func subtitleFallsBackToArtistAndTitleFallsBackToAlbum() {
        let fromNilSubtitle = NowPlayingTrack.make(
            source: .appleMusicInApp,
            entryID: "pl.123",
            albumTitle: nil,
            title: "Track A",
            subtitle: nil,
            fallbackArtist: "  Artist A  ",
            artworkURL: nil
        )
        #expect(fromNilSubtitle?.subtitle == "Artist A")

        let fromBlankSubtitle = NowPlayingTrack.make(
            source: .appleMusicInApp,
            entryID: "pl.123",
            albumTitle: nil,
            title: "Track B",
            subtitle: "   \t\n ",
            fallbackArtist: "Artist B",
            artworkURL: nil
        )
        #expect(fromBlankSubtitle?.subtitle == "Artist B")

        let titleFromAlbum = NowPlayingTrack.make(
            source: .musicApp,
            entryID: nil,
            albumTitle: "  Kind of Blue ",
            title: "   ",
            subtitle: "  ",
            fallbackArtist: "\n",
            artworkURL: nil
        )
        #expect(titleFromAlbum?.title == "Kind of Blue")
        #expect(titleFromAlbum?.albumTitle == "Kind of Blue")
        #expect(titleFromAlbum?.subtitle == nil)

        let emptyBoth = NowPlayingTrack.make(
            source: .musicApp,
            entryID: nil,
            albumTitle: " ",
            title: nil,
            subtitle: "Artist",
            artworkURL: nil
        )
        #expect(emptyBoth == nil)
    }

    // MARK: - ExternalNowPlayingInfo.parse

    @Test func parseMusicAppFourFieldOutput() {
        let sep = ExternalNowPlayingInfo.unitSeparator
        let playing = ExternalNowPlayingInfo.parse(
            delimitedOutput: "playing\(sep)Brown Sugar\(sep)Lady\(sep)D'Angelo\n"
        )
        #expect(playing == ExternalNowPlayingInfo(
            state: .playing,
            album: "Brown Sugar",
            trackTitle: "Lady",
            artist: "D'Angelo",
            artworkURL: nil
        ))
        #expect(playing?.isPlaying == true)

        let paused = ExternalNowPlayingInfo.parse(
            delimitedOutput: "paused\(sep)Brown Sugar\(sep)Lady\(sep)D'Angelo"
        )
        #expect(paused?.state == .paused)
        #expect(paused?.isPlaying == false)

        let stopped = ExternalNowPlayingInfo.parse(
            delimitedOutput: "stopped\(sep)\(sep)\(sep)"
        )
        #expect(stopped == ExternalNowPlayingInfo(
            state: .stopped,
            album: nil,
            trackTitle: nil,
            artist: nil,
            artworkURL: nil
        ))
    }

    @Test func parseSpotifyFiveFieldOutputAndPreservesPipeCharacters() {
        let sep = ExternalNowPlayingInfo.unitSeparator
        let urlString = "https://i.scdn.co/image/ab67616d0000b2731234"
        let parsed = ExternalNowPlayingInfo.parse(
            delimitedOutput: "playing\(sep)Live | Tokyo\(sep)Part I | Part II\(sep)A | B\(sep)\(urlString)"
        )
        #expect(parsed == ExternalNowPlayingInfo(
            state: .playing,
            album: "Live | Tokyo",
            trackTitle: "Part I | Part II",
            artist: "A | B",
            artworkURL: URL(string: urlString)
        ))
    }

    @Test func parseRejectsMalformedOutputAndInvalidArtworkURL() {
        let sep = ExternalNowPlayingInfo.unitSeparator
        #expect(ExternalNowPlayingInfo.parse(delimitedOutput: "") == nil)
        #expect(ExternalNowPlayingInfo.parse(delimitedOutput: "playing") == nil)
        #expect(ExternalNowPlayingInfo.parse(delimitedOutput: "unknown\(sep)Album") == nil)

        let missingArt = ExternalNowPlayingInfo.parse(
            delimitedOutput: "playing\(sep)Album\(sep)Track\(sep)Artist\(sep)missing value"
        )
        #expect(missingArt?.state == .playing)
        #expect(missingArt?.artworkURL == nil)
    }

    @Test func parseSpotifySixFieldOutputWithTrackURIAndBackwardCompatibility() {
        let sep = ExternalNowPlayingInfo.unitSeparator
        let artURLString = "https://i.scdn.co/image/ab67616d0000b2731234"
        let trackURI = "spotify:track:4cOdK2wGLETKBW3PvgPWqT"

        let sixFields = ExternalNowPlayingInfo.parse(
            delimitedOutput: "playing\(sep)Album\(sep)Track\(sep)Artist\(sep)\(artURLString)\(sep)\(trackURI)\n"
        )
        #expect(sixFields == ExternalNowPlayingInfo(
            state: .playing,
            album: "Album",
            trackTitle: "Track",
            artist: "Artist",
            artworkURL: URL(string: artURLString),
            trackURI: trackURI
        ))

        let stoppedSixFields = ExternalNowPlayingInfo.parse(
            delimitedOutput: "stopped\(sep)\(sep)\(sep)\(sep)\(sep)"
        )
        #expect(stoppedSixFields == ExternalNowPlayingInfo(
            state: .stopped,
            album: nil,
            trackTitle: nil,
            artist: nil,
            artworkURL: nil,
            trackURI: nil
        ))

        // Backward compatibility with 2..5 fields
        let twoFields = ExternalNowPlayingInfo.parse(delimitedOutput: "playing\(sep)AlbumOnly")
        #expect(twoFields == ExternalNowPlayingInfo(
            state: .playing,
            album: "AlbumOnly",
            trackTitle: nil,
            artist: nil,
            artworkURL: nil,
            trackURI: nil
        ))

        let threeFields = ExternalNowPlayingInfo.parse(delimitedOutput: "paused\(sep)Album\(sep)Song")
        #expect(threeFields == ExternalNowPlayingInfo(
            state: .paused,
            album: "Album",
            trackTitle: "Song",
            artist: nil,
            artworkURL: nil,
            trackURI: nil
        ))
    }

    // MARK: - NowPlayingTrackOpenResolver

    @Test func resolveOpenTargetsForAppleMusic() {
        let albumEntry = MediaEntry(
            kind: .album,
            provider: .appleMusic,
            id: "1440842296",
            title: "Brown Sugar",
            artist: "D'Angelo",
            country: "jp",
            url: "https://music.apple.com/jp/album/brown-sugar/1440842296",
            artworkURL: "",
            addedAt: .distantPast,
            slotIndex: 0
        )

        // Ignores track.trackURL and resolves matchedEntry.url (album) -> music:// primary + https:// fallback
        let songTrack = NowPlayingTrack(
            source: .appleMusicInApp,
            entryID: albumEntry.id,
            albumTitle: albumEntry.title,
            title: "Lady",
            subtitle: "D'Angelo",
            artworkURL: nil,
            trackURL: URL(string: "https://music.apple.com/jp/album/lady/1440842296?i=1440842304")
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: songTrack, matchedEntry: albumEntry) == TrackOpenTargets(
            primary: URL(string: "music://music.apple.com/jp/album/brown-sugar/1440842296")!,
            fallback: URL(string: "https://music.apple.com/jp/album/brown-sugar/1440842296")
        ))

        // Playlist entry -> opens playlist URL even when track.trackURL points to a single song
        let playlistEntry = MediaEntry(
            kind: .playlist,
            provider: .appleMusic,
            id: "pl.38eb70f47b834187a21cf4e8e5833f35",
            title: "Lo-Fi Japan",
            artist: "Apple Music",
            country: "jp",
            url: "https://music.apple.com/jp/playlist/lo-fi-japan/pl.38eb70f47b834187a21cf4e8e5833f35",
            artworkURL: "",
            addedAt: .distantPast,
            slotIndex: 1
        )
        let playlistTrack = NowPlayingTrack(
            source: .appleMusicInApp,
            entryID: playlistEntry.id,
            albumTitle: nil,
            title: "Midnight Tea",
            subtitle: "Lo-Fi Artist",
            artworkURL: nil,
            trackURL: URL(string: "https://music.apple.com/jp/album/midnight-tea/999999999?i=999999991")
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: playlistTrack, matchedEntry: playlistEntry) == TrackOpenTargets(
            primary: URL(string: "music://music.apple.com/jp/playlist/lo-fi-japan/pl.38eb70f47b834187a21cf4e8e5833f35")!,
            fallback: URL(string: "https://music.apple.com/jp/playlist/lo-fi-japan/pl.38eb70f47b834187a21cf4e8e5833f35")
        ))

        // External Music.app source -> resolves matchedEntry.url
        let musicAppTrack = NowPlayingTrack(
            source: .musicApp,
            entryID: nil,
            albumTitle: albumEntry.title,
            title: "Lady",
            subtitle: "D'Angelo",
            artworkURL: nil,
            trackURL: nil
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: musicAppTrack, matchedEntry: albumEntry) == TrackOpenTargets(
            primary: URL(string: "music://music.apple.com/jp/album/brown-sugar/1440842296")!,
            fallback: URL(string: "https://music.apple.com/jp/album/brown-sugar/1440842296")
        ))

        // Subdomain *.music.apple.com -> converts to music:// primary + https:// fallback
        var subdomainEntry = albumEntry
        subdomainEntry.url = "https://beta.music.apple.com/jp/album/brown-sugar/1440842296"
        #expect(NowPlayingTrackOpenResolver.resolve(track: songTrack, matchedEntry: subdomainEntry) == TrackOpenTargets(
            primary: URL(string: "music://beta.music.apple.com/jp/album/brown-sugar/1440842296")!,
            fallback: URL(string: "https://beta.music.apple.com/jp/album/brown-sugar/1440842296")
        ))

        // Already music:// on matchedEntry.url -> primary as-is, fallback nil
        var alreadyDeepLinkEntry = albumEntry
        alreadyDeepLinkEntry.url = "music://music.apple.com/jp/album/brown-sugar/1440842296"
        #expect(NowPlayingTrackOpenResolver.resolve(track: songTrack, matchedEntry: alreadyDeepLinkEntry) == TrackOpenTargets(
            primary: URL(string: "music://music.apple.com/jp/album/brown-sugar/1440842296")!,
            fallback: nil
        ))

        // Non-music.apple.com host on matchedEntry.url -> kept as https primary without music:// conversion
        var nonAppleMusicHostEntry = albumEntry
        nonAppleMusicHostEntry.url = "https://example.com/jp/album/brown-sugar/1440842296"
        #expect(NowPlayingTrackOpenResolver.resolve(track: songTrack, matchedEntry: nonAppleMusicHostEntry) == TrackOpenTargets(
            primary: URL(string: "https://example.com/jp/album/brown-sugar/1440842296")!,
            fallback: nil
        ))

        // Empty or invalid scheme on matchedEntry.url -> nil even if track.trackURL is valid
        var emptyURLEntry = albumEntry
        emptyURLEntry.url = ""
        #expect(NowPlayingTrackOpenResolver.resolve(track: songTrack, matchedEntry: emptyURLEntry) == nil)

        var invalidSchemeEntry = albumEntry
        invalidSchemeEntry.url = "javascript:alert(1)"
        #expect(NowPlayingTrackOpenResolver.resolve(track: songTrack, matchedEntry: invalidSchemeEntry) == nil)
    }

    @Test func resolveOpenTargetsForSpotify() {
        let albumEntry = MediaEntry(
            kind: .album,
            provider: .spotify,
            id: "4LH4d3cOWNNsVw41Gqt2kv",
            title: "The Dark Side of the Moon",
            artist: "Pink Floyd",
            country: "",
            url: "https://open.spotify.com/album/4LH4d3cOWNNsVw41Gqt2kv",
            artworkURL: "",
            addedAt: .distantPast,
            slotIndex: 0
        )

        // Ignores spotify:track:<id> and resolves matchedEntry (album)
        let trackURI = NowPlayingTrack(
            source: .spotify,
            entryID: albumEntry.id,
            albumTitle: albumEntry.title,
            title: "Time",
            subtitle: "Pink Floyd",
            artworkURL: nil,
            trackURL: URL(string: "spotify:track:3TO7bbrUKrOSPGRTB5MeCz")
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: trackURI, matchedEntry: albumEntry) == TrackOpenTargets(
            primary: URL(string: "spotify:album:4LH4d3cOWNNsVw41Gqt2kv")!,
            fallback: URL(string: "https://open.spotify.com/album/4LH4d3cOWNNsVw41Gqt2kv")
        ))

        // Ignores https://open.spotify.com/track/<id> and resolves matchedEntry (album)
        let webTrack = NowPlayingTrack(
            source: .spotify,
            entryID: albumEntry.id,
            albumTitle: albumEntry.title,
            title: "Time",
            subtitle: "Pink Floyd",
            artworkURL: nil,
            trackURL: URL(string: "https://open.spotify.com/track/3TO7bbrUKrOSPGRTB5MeCz?si=abc123")
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: webTrack, matchedEntry: albumEntry) == TrackOpenTargets(
            primary: URL(string: "spotify:album:4LH4d3cOWNNsVw41Gqt2kv")!,
            fallback: URL(string: "https://open.spotify.com/album/4LH4d3cOWNNsVw41Gqt2kv")
        ))

        // Playlist entry with single-track URL -> resolves spotify:playlist:<id> + matchedEntry.url
        let playlistEntry = MediaEntry(
            kind: .playlist,
            provider: .spotify,
            id: "37i9dQZF1DXcBWIGoYBM5M",
            title: "Today's Top Hits",
            artist: "Spotify",
            country: "",
            url: "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=keepme",
            artworkURL: "",
            addedAt: .distantPast,
            slotIndex: 0
        )
        let playlistTrack = NowPlayingTrack(
            source: .spotify,
            entryID: playlistEntry.id,
            albumTitle: nil,
            title: "Some Track",
            subtitle: "Some Artist",
            artworkURL: nil,
            trackURL: URL(string: "spotify:track:3TO7bbrUKrOSPGRTB5MeCz")
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: playlistTrack, matchedEntry: playlistEntry) == TrackOpenTargets(
            primary: URL(string: "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M")!,
            fallback: URL(string: "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=keepme")
        ))

        // Empty matchedEntry.url -> constructs open.spotify.com fallback from kind + id
        var playlistEntryNoURL = playlistEntry
        playlistEntryNoURL.url = ""
        #expect(NowPlayingTrackOpenResolver.resolve(track: playlistTrack, matchedEntry: playlistEntryNoURL) == TrackOpenTargets(
            primary: URL(string: "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M")!,
            fallback: URL(string: "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M")
        ))

        // Empty id with valid HTTP(S) matchedEntry.url -> uses URL as primary, fallback nil
        let urlOnlyEntry = MediaEntry(
            kind: .playlist,
            provider: .spotify,
            id: "   ",
            title: "URL Only",
            artist: "Spotify",
            country: "",
            url: "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M",
            artworkURL: "",
            addedAt: .distantPast,
            slotIndex: 0
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: playlistTrack, matchedEntry: urlOnlyEntry) == TrackOpenTargets(
            primary: URL(string: "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M")!,
            fallback: nil
        ))

        // Empty id and invalid/empty matchedEntry.url -> nil even when track.trackURL is set
        var invalidEntry = urlOnlyEntry
        invalidEntry.url = "javascript:alert(1)"
        #expect(NowPlayingTrackOpenResolver.resolve(track: playlistTrack, matchedEntry: invalidEntry) == nil)
    }

    @Test func resolveOpenTargetsForSoundCloud() {
        let setEntry = MediaEntry(
            kind: .playlist,
            provider: .soundcloud,
            id: "sc~artist~sets~mix",
            title: "Night Mix",
            artist: "Artist",
            country: "",
            url: "https://soundcloud.com/artist/sets/mix",
            artworkURL: "",
            addedAt: .distantPast,
            slotIndex: 0
        )

        // Ignores track.trackURL and resolves matchedEntry.url (playlist/set)
        let withTrackURL = NowPlayingTrack(
            source: .soundcloud,
            entryID: setEntry.id,
            albumTitle: nil,
            title: "Track 1",
            subtitle: "Artist",
            artworkURL: nil,
            trackURL: URL(string: "https://soundcloud.com/artist/track-1")
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: setEntry) == TrackOpenTargets(
            primary: URL(string: "https://soundcloud.com/artist/sets/mix")!,
            fallback: nil
        ))

        // Preserves Discover playlist URL (weekly::...) while stripping query params & fragment
        let discoverEntry = MediaEntry(
            kind: .playlist,
            provider: .soundcloud,
            id: "sc~discover~sets~weekly%3A%3Amatsuokashuhei",
            title: "SoundCloud Weekly",
            artist: "SoundCloud",
            country: "",
            url: "https://soundcloud.com/discover/sets/weekly::matsuokashuhei?si=abc&utm_source=share&in_system_playlist=weekly%3A%3Amatsuokashuhei#t=0:30",
            artworkURL: "",
            addedAt: .distantPast,
            slotIndex: 0
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: discoverEntry) == TrackOpenTargets(
            primary: URL(string: "https://soundcloud.com/discover/sets/weekly::matsuokashuhei")!,
            fallback: nil
        ))

        // Strips ?in=...&si=...&utm_medium=... and #top fragment from matchedEntry.url
        var querySetEntry = setEntry
        querySetEntry.url = "https://soundcloud.com/artist/sets/mix?in=artist/sets/other&si=xyz&utm_medium=share#top"
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: querySetEntry) == TrackOpenTargets(
            primary: URL(string: "https://soundcloud.com/artist/sets/mix")!,
            fallback: nil
        ))

        // Preserves secret_token query parameter while stripping other parameters and fragments
        var privateQueryTokenEntry = setEntry
        privateQueryTokenEntry.url = "https://soundcloud.com/artist/sets/private?secret_token=s-12345&in=artist/sets/other&si=abc#t=1:00"
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: privateQueryTokenEntry) == TrackOpenTargets(
            primary: URL(string: "https://soundcloud.com/artist/sets/private?secret_token=s-12345")!,
            fallback: nil
        ))

        // Preserves path-style secret link (/s-XXXXX) while stripping extraneous query parameters
        var privatePathTokenEntry = setEntry
        privatePathTokenEntry.url = "https://soundcloud.com/artist/sets/private/s-12345?in_system_playlist=weekly&si=abc"
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: privatePathTokenEntry) == TrackOpenTargets(
            primary: URL(string: "https://soundcloud.com/artist/sets/private/s-12345")!,
            fallback: nil
        ))

        // Sanitizes subdomains (e.g. m.soundcloud.com) as well
        var mobileSubdomainEntry = setEntry
        mobileSubdomainEntry.url = "https://m.soundcloud.com/artist/sets/mix?auto_play=true&utm_source=test#t=0:15"
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: mobileSubdomainEntry) == TrackOpenTargets(
            primary: URL(string: "https://m.soundcloud.com/artist/sets/mix")!,
            fallback: nil
        ))

        // Falls back to canonicalURL(fromID:) when matchedEntry.url is empty (ignores track.trackURL)
        var emptyURLEntry = setEntry
        emptyURLEntry.url = ""
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: emptyURLEntry) == TrackOpenTargets(
            primary: URL(string: "https://soundcloud.com/artist/sets/mix")!,
            fallback: nil
        ))

        var emptyDiscoverURLEntry = discoverEntry
        emptyDiscoverURLEntry.url = ""
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: emptyDiscoverURLEntry) == TrackOpenTargets(
            primary: URL(string: "https://soundcloud.com/discover/sets/weekly::matsuokashuhei")!,
            fallback: nil
        ))

        // Rejects non-HTTP(S) schemes on matchedEntry.url and falls back to canonicalURL(fromID:)
        var badSchemeResolvableIDEntry = setEntry
        badSchemeResolvableIDEntry.url = "javascript:alert(1)"
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: badSchemeResolvableIDEntry) == TrackOpenTargets(
            primary: URL(string: "https://soundcloud.com/artist/sets/mix")!,
            fallback: nil
        ))

        // Returns nil when matchedEntry.url has non-HTTP(S) scheme and ID is unresolvable (even with valid track.trackURL)
        let nonHTTPEntry = MediaEntry(
            kind: .playlist,
            provider: .soundcloud,
            id: "invalid-id",
            title: "Invalid",
            artist: "Artist",
            country: "",
            url: "file:///tmp/track.mp3",
            artworkURL: "",
            addedAt: .distantPast,
            slotIndex: 0
        )
        #expect(NowPlayingTrackOpenResolver.resolve(track: withTrackURL, matchedEntry: nonHTTPEntry) == nil)
    }

    // MARK: - NowPlayingTrack.matchingEntry(in:)

    @Test func matchingEntryPrefersEntryIDAndDoesNotCrossMatch() {
        let appleAlbum = makeEntry(id: "am.1", provider: .appleMusic, kind: .album, title: "Shared Title")
        let applePlaylist = makeEntry(id: "pl.1", provider: .appleMusic, kind: .playlist, title: "Shared Title")
        let spotifyAlbum = makeEntry(id: "sp.1", provider: .spotify, kind: .album, title: "Shared Title")
        let spotifyPlaylist = makeEntry(id: "sp.pl.1", provider: .spotify, kind: .playlist, title: "Shared Title")
        let entries = [appleAlbum, applePlaylist, spotifyAlbum, spotifyPlaylist]

        let inAppPlaylistByID = NowPlayingTrack(
            source: .appleMusicInApp,
            entryID: "pl.1",
            albumTitle: "Shared Title",
            title: "Song",
            subtitle: nil,
            artworkURL: nil
        )
        #expect(inAppPlaylistByID.matchingEntry(in: entries)?.id == "pl.1")

        let inAppAlbumByID = NowPlayingTrack(
            source: .appleMusicInApp,
            entryID: "am.1",
            albumTitle: "Shared Title",
            title: "Song",
            subtitle: nil,
            artworkURL: nil
        )
        #expect(inAppAlbumByID.matchingEntry(in: entries)?.id == "am.1")

        let missingID = NowPlayingTrack(
            source: .musicApp,
            entryID: "am.other",
            albumTitle: "Shared Title",
            title: "Song",
            subtitle: nil,
            artworkURL: nil
        )
        #expect(missingID.matchingEntry(in: entries) == nil)

        let musicAppByAlbum = NowPlayingTrack(
            source: .musicApp,
            entryID: nil,
            albumTitle: "Shared Title",
            title: "Song",
            subtitle: nil,
            artworkURL: nil
        )
        #expect(musicAppByAlbum.matchingEntry(in: entries)?.id == "am.1")

        let spotifyByAlbum = NowPlayingTrack(
            source: .spotify,
            entryID: nil,
            albumTitle: "Shared Title",
            title: "Song",
            subtitle: nil,
            artworkURL: nil
        )
        #expect(spotifyByAlbum.matchingEntry(in: entries)?.id == "sp.1")

        let inAppWithoutID = NowPlayingTrack(
            source: .appleMusicInApp,
            entryID: nil,
            albumTitle: "Shared Title",
            title: "Song",
            subtitle: nil,
            artworkURL: nil
        )
        #expect(inAppWithoutID.matchingEntry(in: entries) == nil)
    }

    // MARK: - NowPlayingState.resolveInApp & resolveUnified

    @Test func resolveInAppTransitionsAcrossPlaybackStatuses() {
        let playlistTrack = NowPlayingTrack(
            source: .appleMusicInApp,
            entryID: "pl.123",
            albumTitle: nil,
            title: "Song 1",
            subtitle: "Artist 1",
            artworkURL: sampleArtworkURL
        )

        let playing = NowPlayingState.resolveInApp(
            playbackStatus: .playing,
            activeEntryID: "pl.123",
            track: playlistTrack
        )
        #expect(playing == .playing(playlistTrack))
        #expect(playing.isPlaying)
        #expect(!playing.isPaused)
        #expect(playing.track == playlistTrack)

        let paused = NowPlayingState.resolveInApp(
            playbackStatus: .paused,
            activeEntryID: "pl.123",
            track: playlistTrack
        )
        #expect(paused == .paused(playlistTrack))
        #expect(!paused.isPlaying)
        #expect(paused.isPaused)
        #expect(paused.track == playlistTrack)

        let albumTrack = NowPlayingTrack(
            source: .appleMusicInApp,
            entryID: "1440842296",
            albumTitle: "Brown Sugar",
            title: "Lady",
            subtitle: "D'Angelo",
            artworkURL: sampleArtworkURL
        )
        #expect(NowPlayingState.resolveInApp(
            playbackStatus: .playing,
            activeEntryID: "1440842296",
            track: albumTrack
        ) == .playing(albumTrack))
        #expect(NowPlayingState.resolveInApp(
            playbackStatus: .paused,
            activeEntryID: "1440842296",
            track: albumTrack
        ) == .paused(albumTrack))

        for inactiveStatus: MusicPlayer.PlaybackStatus in [.stopped, .interrupted, .seekingForward, .seekingBackward] {
            let resolved = NowPlayingState.resolveInApp(
                playbackStatus: inactiveStatus,
                activeEntryID: "pl.123",
                track: playlistTrack
            )
            #expect(resolved == .inactive)
        }

        let externalMusicTrack = NowPlayingTrack(
            source: .musicApp,
            entryID: nil,
            albumTitle: "Brown Sugar",
            title: "Lady",
            subtitle: "D'Angelo",
            artworkURL: nil
        )
        #expect(NowPlayingState.resolveInApp(playbackStatus: .playing, activeEntryID: nil, track: externalMusicTrack) == .inactive)
        #expect(NowPlayingState.resolveInApp(playbackStatus: .paused, activeEntryID: nil, track: playlistTrack) == .inactive)
        #expect(NowPlayingState.resolveInApp(playbackStatus: .playing, activeEntryID: "pl.other", track: playlistTrack) == .inactive)
        #expect(NowPlayingState.resolveInApp(playbackStatus: .playing, activeEntryID: "pl.123", track: nil) == .inactive)
    }

    @Test func resolveUnifiedFollowsDeterministicPriority() {
        let inAppTrack = NowPlayingTrack(
            source: .appleMusicInApp,
            entryID: "1440842296",
            albumTitle: "Brown Sugar",
            title: "In-App Song",
            subtitle: "A",
            artworkURL: nil
        )
        let musicTrack = NowPlayingTrack(
            source: .musicApp,
            entryID: nil,
            albumTitle: "Album",
            title: "Album Song",
            subtitle: "B",
            artworkURL: nil
        )
        let spotifyTrack = NowPlayingTrack(
            source: .spotify,
            entryID: "sp.1",
            albumTitle: "Spotify Album",
            title: "Spotify Song",
            subtitle: "C",
            artworkURL: sampleArtworkURL
        )

        // Playing priority: inApp > musicApp > spotify
        #expect(NowPlayingState.resolveUnified(
            inApp: .playing(inAppTrack),
            musicApp: .playing(musicTrack),
            spotify: .playing(spotifyTrack)
        ) == .playing(inAppTrack))

        #expect(NowPlayingState.resolveUnified(
            inApp: .paused(inAppTrack),
            musicApp: .playing(musicTrack),
            spotify: .playing(spotifyTrack)
        ) == .playing(musicTrack))

        #expect(NowPlayingState.resolveUnified(
            inApp: .paused(inAppTrack),
            musicApp: .paused(musicTrack),
            spotify: .playing(spotifyTrack)
        ) == .playing(spotifyTrack))

        // Paused priority: inApp > musicApp > spotify
        #expect(NowPlayingState.resolveUnified(
            inApp: .paused(inAppTrack),
            musicApp: .paused(musicTrack),
            spotify: .paused(spotifyTrack)
        ) == .paused(inAppTrack))

        #expect(NowPlayingState.resolveUnified(
            inApp: .inactive,
            musicApp: .paused(musicTrack),
            spotify: .paused(spotifyTrack)
        ) == .paused(musicTrack))

        #expect(NowPlayingState.resolveUnified(
            inApp: .inactive,
            musicApp: .inactive,
            spotify: .paused(spotifyTrack)
        ) == .paused(spotifyTrack))

        // All inactive
        #expect(NowPlayingState.resolveUnified(
            inApp: .inactive,
            musicApp: .inactive,
            spotify: .inactive
        ) == .inactive)
    }

    // MARK: - AppleScriptTimeoutWrapper

    @Test func appleScriptTimeoutWrapperWrapsBodyAndClampsNonPositiveTimeout() {
        let singleLine = AppleScriptTimeoutWrapper.wrap(
            #"tell application "Spotify" to playpause"#,
            timeoutSeconds: 10
        )
        #expect(singleLine == """
        with timeout of 10 seconds
        tell application "Spotify" to playpause
        end timeout
        """)

        let multiLine = AppleScriptTimeoutWrapper.wrap(
            "line1\nline2",
            timeoutSeconds: AppleScriptTimeoutWrapper.defaultPollTimeoutSeconds
        )
        #expect(multiLine == """
        with timeout of 4 seconds
        line1
        line2
        end timeout
        """)

        let clampedZero = AppleScriptTimeoutWrapper.wrap("return 1", timeoutSeconds: 0)
        #expect(clampedZero.hasPrefix("with timeout of 1 seconds\n"))
        #expect(clampedZero.hasSuffix("\nend timeout"))

        let clampedNegative = AppleScriptTimeoutWrapper.wrap("return 1", timeoutSeconds: -5)
        #expect(clampedNegative.hasPrefix("with timeout of 1 seconds\n"))
    }

    @Test func appleScriptNonTransientErrorDetection() {
        #expect(AppleScriptTimeoutWrapper.isNonTransientError(-1743))
        #expect(AppleScriptTimeoutWrapper.isNonTransientError(-10004))
        #expect(!AppleScriptTimeoutWrapper.isNonTransientError(-1712))
        #expect(!AppleScriptTimeoutWrapper.isNonTransientError(-600))
        #expect(!AppleScriptTimeoutWrapper.isNonTransientError(0))
        #expect(!AppleScriptTimeoutWrapper.isNonTransientError(nil))
    }

    // MARK: - SpotifyPlaybackScript

    @Test func spotifyPlaybackScriptGeneratesAdResumeAndPlayTrackBranches() {
        let uri = "spotify:album:4LH4d3cOWNNsVw41Gqt2kv"
        let script = SpotifyPlaybackScript.makePlayScript(uri: uri)

        #expect(script.hasPrefix(#"tell application "Spotify""#))
        #expect(script.contains(#"    set currentTrackID to """#))
        #expect(script.contains("    try\n        set v to id of current track\n        if v is not missing value then set currentTrackID to v as text\n    end try"))
        #expect(script.contains(#"    if currentTrackID starts with "spotify:ad:" then"#))
        #expect(script.contains("\n        play\n        return \"ad-resumed\"\n    else\n        play track \"\(uri)\"\n        return \"track-started\"\n    end if\nend tell"))

        let wrapped = AppleScriptTimeoutWrapper.wrap(
            script,
            timeoutSeconds: AppleScriptTimeoutWrapper.defaultControlTimeoutSeconds
        )
        #expect(wrapped.hasPrefix("with timeout of 10 seconds\ntell application \"Spotify\"\n"))
        #expect(wrapped.hasSuffix("\nend tell\nend timeout"))
    }

    @Test func spotifyPlaybackScriptSupportsPlaylistURIAndParsesOutcomes() {
        let playlistURI = "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M"
        let playlistScript = SpotifyPlaybackScript.makePlayScript(uri: playlistURI)
        #expect(playlistScript.contains(#"play track "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M""#))
        #expect(playlistScript.contains(#"return "track-started""#))

        let escapedScript = SpotifyPlaybackScript.makePlayScript(uri: #"spotify:album:a"b\c"#)
        #expect(escapedScript.contains(#"play track "spotify:album:a\"b\\c""#))

        #expect(SpotifyPlaybackScript.parsePlayOutcome("ad-resumed") == .spotifyAdResumed)
        #expect(SpotifyPlaybackScript.parsePlayOutcome(" ad-resumed\n") == .spotifyAdResumed)
        #expect(SpotifyPlaybackScript.parsePlayOutcome("track-started") == .started)
        #expect(SpotifyPlaybackScript.parsePlayOutcome("") == .started)
        #expect(SpotifyPlaybackScript.parsePlayOutcome(nil) == .started)
    }

    // MARK: - SpotifyPlaybackPolicy

    @Test func spotifyPlaybackPolicyMatchesAlbumDuringAdAndRejectsOtherAlbum() {
        let albumA = makeEntry(id: "sp.alb.a", provider: .spotify, kind: .album, title: "Album A")
        let albumB = makeEntry(id: "sp.alb.b", provider: .spotify, kind: .album, title: "Album B")
        let playlist = makeEntry(id: "sp.pl.1", provider: .spotify, kind: .playlist, title: "My Playlist")
        let appleAlbum = makeEntry(id: "am.alb.a", provider: .appleMusic, kind: .album, title: "Album A")

        // Normal album match by title
        #expect(SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: albumA,
            spotifyPlaying: true,
            currentAlbumTitle: "Album A",
            activeEntryID: nil
        ))
        // Ad playback (album == nil): matches only activeEntryID
        #expect(SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: albumA,
            spotifyPlaying: true,
            currentAlbumTitle: nil,
            activeEntryID: albumA.id
        ))
        #expect(!SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: albumB,
            spotifyPlaying: true,
            currentAlbumTitle: nil,
            activeEntryID: albumA.id
        ))
        #expect(!SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: albumA,
            spotifyPlaying: true,
            currentAlbumTitle: nil,
            activeEntryID: nil
        ))
        // Switched to another album: stale activeEntryID must not match Album A
        #expect(!SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: albumA,
            spotifyPlaying: true,
            currentAlbumTitle: "Album B",
            activeEntryID: albumA.id
        ))
        #expect(SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: albumB,
            spotifyPlaying: true,
            currentAlbumTitle: "Album B",
            activeEntryID: albumA.id
        ))
        // Paused/stopped: never playing
        #expect(!SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: albumA,
            spotifyPlaying: false,
            currentAlbumTitle: "Album A",
            activeEntryID: albumA.id
        ))
        // Playlist matches solely by activeEntryID
        #expect(SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: playlist,
            spotifyPlaying: true,
            currentAlbumTitle: "Any Song Album",
            activeEntryID: playlist.id
        ))
        #expect(SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: playlist,
            spotifyPlaying: true,
            currentAlbumTitle: nil,
            activeEntryID: playlist.id
        ))
        #expect(!SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: playlist,
            spotifyPlaying: true,
            currentAlbumTitle: "My Playlist",
            activeEntryID: nil
        ))
        // Non-Spotify entries are rejected
        #expect(!SpotifyPlaybackPolicy.isEntryPlayingNow(
            entry: appleAlbum,
            spotifyPlaying: true,
            currentAlbumTitle: "Album A",
            activeEntryID: appleAlbum.id
        ))
    }

    @Test func spotifyPlaybackPolicyResolvesStartOutcomeForAdResumeAndNormalStart() {
        let albumA = makeEntry(id: "sp.alb.a", provider: .spotify, kind: .album, title: "Album A")
        let albumB = makeEntry(id: "sp.alb.b", provider: .spotify, kind: .album, title: "Album B")
        let playlist = makeEntry(id: "sp.pl.1", provider: .spotify, kind: .playlist, title: "Playlist")
        let appleAlbum = makeEntry(id: "am.alb.1", provider: .appleMusic, kind: .album, title: "Apple Album")

        // Normal start on Spotify album primes album title
        let normalAlbum = SpotifyPlaybackPolicy.resolveStart(
            requestedEntry: albumA,
            previousActiveEntry: nil,
            outcome: .started
        )
        #expect(normalAlbum == SpotifyPlaybackPolicy.StartResolution(
            activeEntry: albumA,
            shouldClearPending: false,
            shouldPrimeAlbumTitle: true,
            restoredPreviousSpotifyEntry: false
        ))

        // Normal start on Spotify playlist or Apple Music album does not prime Spotify album title
        #expect(!SpotifyPlaybackPolicy.resolveStart(
            requestedEntry: playlist,
            previousActiveEntry: nil,
            outcome: .started
        ).shouldPrimeAlbumTitle)
        #expect(!SpotifyPlaybackPolicy.resolveStart(
            requestedEntry: appleAlbum,
            previousActiveEntry: nil,
            outcome: .started
        ).shouldPrimeAlbumTitle)

        // Ad resumed while another Spotify entry was active: restore previous & clear pending
        let switchedDuringAd = SpotifyPlaybackPolicy.resolveStart(
            requestedEntry: albumB,
            previousActiveEntry: albumA,
            outcome: .spotifyAdResumed
        )
        #expect(switchedDuringAd == SpotifyPlaybackPolicy.StartResolution(
            activeEntry: albumA,
            shouldClearPending: true,
            shouldPrimeAlbumTitle: false,
            restoredPreviousSpotifyEntry: true
        ))

        // Ad resumed from stopped (previousActiveEntry == nil): track requested without priming album title
        let resumedFromIdle = SpotifyPlaybackPolicy.resolveStart(
            requestedEntry: albumA,
            previousActiveEntry: nil,
            outcome: .spotifyAdResumed
        )
        #expect(resumedFromIdle == SpotifyPlaybackPolicy.StartResolution(
            activeEntry: albumA,
            shouldClearPending: false,
            shouldPrimeAlbumTitle: false,
            restoredPreviousSpotifyEntry: false
        ))

        // Ad resumed when previous active entry was Apple Music: do not restore Apple Music entry
        let resumedFromAppleMusic = SpotifyPlaybackPolicy.resolveStart(
            requestedEntry: albumA,
            previousActiveEntry: appleAlbum,
            outcome: .spotifyAdResumed
        )
        #expect(resumedFromAppleMusic == SpotifyPlaybackPolicy.StartResolution(
            activeEntry: albumA,
            shouldClearPending: false,
            shouldPrimeAlbumTitle: false,
            restoredPreviousSpotifyEntry: false
        ))
    }

    @Test func spotifyPlaybackPolicyClearsStaleActiveEntryOnExternalAlbumChange() {
        let albumA = makeEntry(id: "sp.alb.a", provider: .spotify, kind: .album, title: "Album A")
        let playlist = makeEntry(id: "sp.pl.1", provider: .spotify, kind: .playlist, title: "Playlist")
        let appleAlbum = makeEntry(id: "am.alb.1", provider: .appleMusic, kind: .album, title: "Album A")

        // External switch to a different album clears stale activeEntry
        #expect(SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange(
            activeEntry: albumA,
            observedAlbumTitle: "Album B",
            pendingEntryID: nil
        ))

        // Same album does not clear
        #expect(!SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange(
            activeEntry: albumA,
            observedAlbumTitle: "Album A",
            pendingEntryID: nil
        ))

        // Empty or nil album title (ad) does not clear
        #expect(!SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange(
            activeEntry: albumA,
            observedAlbumTitle: nil,
            pendingEntryID: nil
        ))
        #expect(!SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange(
            activeEntry: albumA,
            observedAlbumTitle: "",
            pendingEntryID: nil
        ))

        // Pending confirmation for the active album does not clear prematurely
        #expect(!SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange(
            activeEntry: albumA,
            observedAlbumTitle: "Album B",
            pendingEntryID: albumA.id
        ))

        // Playlists, Apple Music entries, and nil activeEntry are never cleared by album mismatch
        #expect(!SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange(
            activeEntry: playlist,
            observedAlbumTitle: "Album B",
            pendingEntryID: nil
        ))
        #expect(!SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange(
            activeEntry: appleAlbum,
            observedAlbumTitle: "Album B",
            pendingEntryID: nil
        ))
        #expect(!SpotifyPlaybackPolicy.shouldClearActiveEntryForExternalAlbumChange(
            activeEntry: nil,
            observedAlbumTitle: "Album B",
            pendingEntryID: nil
        ))
    }

    @Test func soundCloudTrackWindowTitleFormatting() {
        #expect(SoundCloudTrackWindowPolicy.windowTitle(for: "Flickermood") == "Flickermood — SoundCloud")
        #expect(SoundCloudTrackWindowPolicy.windowTitle(for: "  Flickermood  ") == "Flickermood — SoundCloud")
        #expect(SoundCloudTrackWindowPolicy.windowTitle(for: nil) == "SoundCloud")
        #expect(SoundCloudTrackWindowPolicy.windowTitle(for: "") == "SoundCloud")
        #expect(SoundCloudTrackWindowPolicy.windowTitle(for: "   \n ") == "SoundCloud")
    }

    @Test func soundCloudTrackWindowPopupRouting() {
        // Regular SoundCloud track/profile links load in the same webView
        #expect(!SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: URL(string: "https://soundcloud.com/forss/flickermood"),
            hasExplicitWindowSize: false
        ))
        #expect(!SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: URL(string: "https://soundcloud.com/forss/sets/soulhack"),
            hasExplicitWindowSize: false
        ))

        // OAuth providers and SoundCloud sign-in/connect paths open in a popup window
        #expect(SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: URL(string: "https://accounts.google.com/o/oauth2/v2/auth"),
            hasExplicitWindowSize: false
        ))
        #expect(SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: URL(string: "https://appleid.apple.com/auth/authorize"),
            hasExplicitWindowSize: false
        ))
        #expect(SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: URL(string: "https://secure.soundcloud.com/connect"),
            hasExplicitWindowSize: false
        ))
        #expect(SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: URL(string: "https://soundcloud.com/signin"),
            hasExplicitWindowSize: false
        ))

        // Explicit JS window.open dimensions or nil/about:blank URLs open in a popup
        #expect(SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: URL(string: "https://soundcloud.com/forss/flickermood"),
            hasExplicitWindowSize: true
        ))
        #expect(SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: nil,
            hasExplicitWindowSize: false
        ))
        #expect(SoundCloudTrackWindowPolicy.shouldOpenInPopup(
            url: URL(string: "about:blank"),
            hasExplicitWindowSize: false
        ))
    }

    @Test func soundCloudTrackWindowExternalBrowserURLResolution() {
        let trackURL = URL(string: "https://soundcloud.com/forss/flickermood")!
        let navigatedURL = URL(string: "https://soundcloud.com/forss/sets/soulhack")!
        let httpURL = URL(string: "http://soundcloud.com/forss/flickermood")!
        let aboutBlank = URL(string: "about:blank")!
        let fileURL = URL(string: "file:///tmp/test.html")!

        // Uses HTTP(S) webView URL when present
        #expect(SoundCloudTrackWindowPolicy.externalBrowserURL(webViewURL: navigatedURL, fallbackURL: trackURL) == navigatedURL)
        #expect(SoundCloudTrackWindowPolicy.externalBrowserURL(webViewURL: httpURL, fallbackURL: trackURL) == httpURL)

        // Falls back to requested URL when webView URL is nil or non-HTTP(S)
        #expect(SoundCloudTrackWindowPolicy.externalBrowserURL(webViewURL: nil, fallbackURL: trackURL) == trackURL)
        #expect(SoundCloudTrackWindowPolicy.externalBrowserURL(webViewURL: aboutBlank, fallbackURL: trackURL) == trackURL)
        #expect(SoundCloudTrackWindowPolicy.externalBrowserURL(webViewURL: fileURL, fallbackURL: trackURL) == trackURL)

        // Returns nil when neither URL is HTTP(S)
        #expect(SoundCloudTrackWindowPolicy.externalBrowserURL(webViewURL: aboutBlank, fallbackURL: nil) == nil)
        #expect(SoundCloudTrackWindowPolicy.externalBrowserURL(webViewURL: nil, fallbackURL: aboutBlank) == nil)
    }
}

/// PegboardNeonLogic (Shared/PegboardNeonLogic.swift) の単体テスト。
struct PegboardNeonLogicTests {

    private func makeTestImage(
        width: Int = 24,
        height: Int = 24,
        pixel: (_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)
    ) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        for y in 0..<height {
            for x in 0..<width {
                let c = pixel(x, y)
                let offset = y * bytesPerRow + x * 4
                bytes[offset] = c.r
                bytes[offset + 1] = c.g
                bytes[offset + 2] = c.b
                bytes[offset + 3] = c.a
            }
        }
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        return ctx.makeImage()!
    }

    private func hueDegrees(of linear: SIMD3<Float>) -> Double {
        let srgb = ArtworkNeonPaletteExtractor.linearToSRGB(linear)
        let (h, _, _) = ArtworkNeonPaletteExtractor.rgbToHSB(r: srgb.r, g: srgb.g, b: srgb.b)
        return h * 360.0
    }

    private func circularDegreeDistance(_ a: Double, _ b: Double) -> Double {
        let diff = abs(a - b).truncatingRemainder(dividingBy: 360.0)
        return min(diff, 360.0 - diff)
    }

    // MARK: - 色抽出: 単色青＋微小ノイズ

    @Test func singleBlueJacketWithNoiseStaysBlue() {
        // 全体の約95%が青(RGB: 25, 100, 220)、右下わずかにマゼンタ/緑のノイズピクセル混入
        let img = makeTestImage { x, y in
            if x >= 21 && y >= 21 {
                return (230, 20, 210, 255) // 9px (約1.5%) のマゼンタノイズ
            }
            if x >= 21 && y < 3 {
                return (30, 220, 40, 255) // 9px (約1.5%) の緑ノイズ
            }
            return (25, 100, 220, 255)
        }

        let zones = ArtworkNeonPaletteExtractor.extractZones(from: img)
        #expect(zones != nil)
        guard let z = zones else { return }

        for zone in [z.0, z.1, z.2] {
            let deg = hueDegrees(of: zone)
            // 青系 (185°〜255°) に収まり、マゼンタ(300°)や緑(120°)にならないこと
            #expect(deg >= 185.0 && deg <= 255.0, "Expected blue hue, got \(deg)°")
            #expect(zone.z > zone.x && zone.z > zone.y)
        }
    }

    // MARK: - 色抽出: 茶・オレンジ単色

    @Test func brownOrangeJacketStaysWarmWithoutGreen() {
        // 落ち着いた茶〜オレンジ系ジャケット (RGB: 138, 76, 36; hue ≈ 24°)
        let img = makeTestImage { _, _ in
            (138, 76, 36, 255)
        }

        let zones = ArtworkNeonPaletteExtractor.extractZones(from: img)
        #expect(zones != nil)
        guard let z = zones else { return }

        for zone in [z.0, z.1, z.2] {
            let deg = hueDegrees(of: zone)
            // 暖色系 (赤〜オレンジ〜アンバー: 0°〜55° または 345°〜360°) に収まり緑にならない
            let isWarm = (deg >= 0.0 && deg <= 55.0) || deg >= 345.0
            #expect(isWarm, "Expected warm red/orange/amber hue, got \(deg)°")
            #expect(zone.x >= zone.y && zone.x > zone.z)
        }
    }

    // MARK: - 色抽出: 白黒・グレースケール

    @Test func grayscaleJacketReturnsNeutralPalette() {
        // 白黒チェッカー＋ごくわずかな色ノイズ (2%未満)
        let img = makeTestImage { x, y in
            if x == 0 && y == 0 {
                return (200, 80, 80, 255)
            }
            let v: UInt8 = ((x + y) % 2 == 0) ? 225 : 40
            return (v, v, v, 255)
        }

        let zones = ArtworkNeonPaletteExtractor.extractZones(from: img)
        #expect(zones != nil)
        guard let z = zones else { return }

        // fallbackZones(青紫)ではなくニュートラル(RGBバランスが近い白/シルバー系)
        for zone in [z.0, z.1, z.2] {
            let maxC = max(zone.x, max(zone.y, zone.z))
            let minC = min(zone.x, min(zone.y, zone.z))
            #expect(minC >= 0.75, "Expected neutral bright channels, got \(zone)")
            #expect(maxC - minC <= 0.20, "Expected balanced RGB channels, got \(zone)")
        }
    }

    // MARK: - 色抽出: 明確な2色・3色ジャケット

    @Test func twoColorJacketExtractsBothHuesAndNaturalBridge() {
        // 左半分: 赤 (0°), 右半分: 青 (240°) → 2色が抽出され、中点(300°マゼンタ)で自然につながる
        let img = makeTestImage { x, _ in
            x < 12 ? (230, 35, 35, 255) : (35, 50, 235, 255)
        }

        let zones = ArtworkNeonPaletteExtractor.extractZones(from: img)
        #expect(zones != nil)
        guard let z = zones else { return }

        let hues = [hueDegrees(of: z.0), hueDegrees(of: z.1), hueDegrees(of: z.2)]
        #expect(hues.contains { circularDegreeDistance($0, 0.0) <= 20.0 })
        #expect(hues.contains { circularDegreeDistance($0, 240.0) <= 20.0 })
        // 補色ではないため短い弧の中点(300°付近)が使われ、緑(120°)は出ない
        #expect(!hues.contains { circularDegreeDistance($0, 120.0) <= 35.0 })
    }

    @Test func complementaryTwoColorJacketAvoidsUnrelatedMidpoint() {
        // 補色関係: 赤 (0°) と シアン (180°) → 中点(90°黄緑)を捏造しないこと
        let img = makeTestImage { x, _ in
            x < 12 ? (235, 30, 30, 255) : (30, 235, 235, 255)
        }

        let zones = ArtworkNeonPaletteExtractor.extractZones(from: img)
        #expect(zones != nil)
        guard let z = zones else { return }

        let hues = [hueDegrees(of: z.0), hueDegrees(of: z.1), hueDegrees(of: z.2)]
        #expect(hues.contains { circularDegreeDistance($0, 0.0) <= 20.0 })
        #expect(hues.contains { circularDegreeDistance($0, 180.0) <= 20.0 })
        #expect(!hues.contains { circularDegreeDistance($0, 90.0) <= 30.0 })
    }

    @Test func threeColorJacketExtractsAllThreeHues() {
        // 3分割: 赤(0°), 緑(120°), 青(240°)
        let img = makeTestImage { x, _ in
            if x < 8 { return (235, 30, 30, 255) }
            if x < 16 { return (30, 225, 35, 255) }
            return (30, 45, 235, 255)
        }

        let zones = ArtworkNeonPaletteExtractor.extractZones(from: img)
        #expect(zones != nil)
        guard let z = zones else { return }

        let hues = [hueDegrees(of: z.0), hueDegrees(of: z.1), hueDegrees(of: z.2)]
        #expect(hues.contains { circularDegreeDistance($0, 0.0) <= 20.0 })
        #expect(hues.contains { circularDegreeDistance($0, 120.0) <= 20.0 })
        #expect(hues.contains { circularDegreeDistance($0, 240.0) <= 20.0 })
    }

    @Test func lowSaturationPastelRetainsSoftness() {
        // 淡いパステルピンク (RGB: 240, 185, 200; s ≈ 0.23) が極端な原色赤に押し上げられないこと
        let img = makeTestImage { _, _ in
            (240, 185, 200, 255)
        }

        let zones = ArtworkNeonPaletteExtractor.extractZones(from: img)
        #expect(zones != nil)
        guard let z = zones else { return }

        let srgb = ArtworkNeonPaletteExtractor.linearToSRGB(z.1)
        let (_, sat, _) = ArtworkNeonPaletteExtractor.rgbToHSB(r: srgb.r, g: srgb.g, b: srgb.b)
        // 旧実装の 0.86 以上へ張り付かず、パステルらしい柔らかさを残す
        #expect(sat < 0.70, "Expected soft pastel saturation, got \(sat)")
    }

    // MARK: - アートワーク解決優先度: プレイリスト vs アルバム

    @Test func playlistPrioritizesTrackURLOverEntryLocal() {
        let trackURL = URL(string: "https://is1-ssl.mzstatic.com/image/track-a.jpg")!
        let playlistURL = URL(string: "https://is1-ssl.mzstatic.com/image/playlist-cover.jpg")!

        let plan = PegboardArtworkResolver.resolve(
            matchedEntryKind: .playlist,
            entryID: "pl.12345",
            trackArtworkURL: trackURL,
            entryArtworkURL: playlistURL,
            hasMatchedEntry: true
        )

        #expect(plan == .trackURLFirst(
            trackURL: trackURL,
            fallbackEntryKey: "entry:pl.12345",
            fallbackURL: playlistURL
        ))
    }

    @Test func playlistFallsBackToEntryOnlyWhenTrackURLMissing() {
        let playlistURL = URL(string: "https://is1-ssl.mzstatic.com/image/playlist-cover.jpg")!

        let plan = PegboardArtworkResolver.resolve(
            matchedEntryKind: .playlist,
            entryID: "pl.12345",
            trackArtworkURL: nil,
            entryArtworkURL: playlistURL,
            hasMatchedEntry: true
        )

        #expect(plan == .entryFallback(
            entryKey: "entry:pl.12345",
            fallbackURL: playlistURL
        ))
    }

    @Test func unmatchedTrackPrioritizesTrackURL() {
        let trackURL = URL(string: "https://i.scdn.co/image/track-xyz")!

        let plan = PegboardArtworkResolver.resolve(
            matchedEntryKind: nil,
            entryID: nil,
            trackArtworkURL: trackURL,
            entryArtworkURL: nil,
            hasMatchedEntry: false
        )

        #expect(plan == .trackURLFirst(
            trackURL: trackURL,
            fallbackEntryKey: nil,
            fallbackURL: nil
        ))
    }

    @Test func albumPrioritizesEntryCacheAndLocalArtwork() {
        let trackURL = URL(string: "https://is1-ssl.mzstatic.com/image/album-track.jpg")!
        let albumURL = URL(string: "https://is1-ssl.mzstatic.com/image/album-cover.jpg")!

        let plan = PegboardArtworkResolver.resolve(
            matchedEntryKind: .album,
            entryID: "1440842296",
            trackArtworkURL: trackURL,
            entryArtworkURL: albumURL,
            hasMatchedEntry: true
        )

        #expect(plan == .albumFirst(
            entryKey: "entry:1440842296",
            trackURL: trackURL,
            fallbackURL: albumURL
        ))
    }

    @Test func nonHTTPTrackURLIsIgnoredAndFallsBack() {
        let transientURL = URL(string: "musicKit://artwork/transient/abc")!
        let playlistURL = URL(string: "https://is1-ssl.mzstatic.com/image/playlist-cover.jpg")!

        let plan = PegboardArtworkResolver.resolve(
            matchedEntryKind: .playlist,
            entryID: "pl.12345",
            trackArtworkURL: transientURL,
            entryArtworkURL: playlistURL,
            hasMatchedEntry: true
        )

        #expect(plan == .entryFallback(
            entryKey: "entry:pl.12345",
            fallbackURL: playlistURL
        ))
    }

    // MARK: - 曲切り替えチラつき抑止ガード

    @Test func pendingSeedGuardSuppressesStaleTrackUntilMatchExpiryOrStop() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var guardState = PegboardPendingSeedGuard()
        guardState.arm(entryID: "new-entry", now: t0, ttl: 3.5)

        // 期限内に旧曲通知が来たら抑止
        #expect(
            guardState.evaluate(observedEntryID: "old-entry", hasTrack: true, now: t0.addingTimeInterval(1.0))
                == .suppressStale(pendingEntryID: "new-entry")
        )
        #expect(
            guardState.evaluate(observedEntryID: nil, hasTrack: true, now: t0.addingTimeInterval(2.0))
                == .suppressStale(pendingEntryID: "new-entry")
        )

        // 新曲(一致エントリ)が来たら解除して許可
        #expect(
            guardState.evaluate(observedEntryID: "new-entry", hasTrack: true, now: t0.addingTimeInterval(2.2))
                == .allow
        )
        #expect(guardState.entryID == nil)

        // 期限切れでも解除して許可
        guardState.arm(entryID: "new-entry", now: t0, ttl: 3.5)
        #expect(
            guardState.evaluate(observedEntryID: "old-entry", hasTrack: true, now: t0.addingTimeInterval(3.5))
                == .allow
        )
        #expect(guardState.entryID == nil)

        // 停止(hasTrack == false)でも解除して許可
        guardState.arm(entryID: "new-entry", now: t0, ttl: 3.5)
        #expect(
            guardState.evaluate(observedEntryID: nil, hasTrack: false, now: t0.addingTimeInterval(0.5))
                == .allow
        )
        #expect(guardState.entryID == nil)

        // clearIfMatching は一致する entryID のみ解除する
        guardState.arm(entryID: "new-entry", now: t0, ttl: 3.5)
        let clearedOther = guardState.clearIfMatching(entryID: "other-entry")
        #expect(!clearedOther)
        #expect(guardState.entryID == "new-entry")
        let clearedMatching = guardState.clearIfMatching(entryID: "new-entry")
        #expect(clearedMatching)
        #expect(guardState.entryID == nil)
    }

    @Test func inAppArtworkURLIsOnlyUsedForAppleMusicInAppSource() {
        let inAppURL = URL(string: "https://is1-ssl.mzstatic.com/image/in-app.jpg")!
        let trackURL = URL(string: "https://i.scdn.co/image/spotify-track.jpg")!

        // .appleMusicInApp で trackArtworkURL が nil なら inAppArtworkURL を採用
        #expect(
            PegboardArtworkResolver.resolveTrackArtworkURL(
                source: .appleMusicInApp,
                trackArtworkURL: nil,
                inAppArtworkURL: inAppURL
            ) == inAppURL
        )

        // 外部 Music.app / Spotify / SoundCloud では停止中 inAppArtworkURL を混入させない
        #expect(
            PegboardArtworkResolver.resolveTrackArtworkURL(
                source: .musicApp,
                trackArtworkURL: nil,
                inAppArtworkURL: inAppURL
            ) == nil
        )
        #expect(
            PegboardArtworkResolver.resolveTrackArtworkURL(
                source: .spotify,
                trackArtworkURL: nil,
                inAppArtworkURL: inAppURL
            ) == nil
        )
        #expect(
            PegboardArtworkResolver.resolveTrackArtworkURL(
                source: .soundcloud,
                trackArtworkURL: nil,
                inAppArtworkURL: inAppURL
            ) == nil
        )

        // trackArtworkURL がある場合はそちらが優先される
        #expect(
            PegboardArtworkResolver.resolveTrackArtworkURL(
                source: .spotify,
                trackArtworkURL: trackURL,
                inAppArtworkURL: inAppURL
            ) == trackURL
        )
    }
}
