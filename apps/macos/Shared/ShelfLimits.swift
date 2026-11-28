import Foundation

/// シェルフの個数およびグリッド寸法の上限ポリシー。
/// 無料版の制限値と将来のアプリ内購入(IAP)アンロック後の上限を
/// 単一の型で表現する。現在有効な上限は `ShelfLimits.current` を経由して参照する。
struct ShelfLimits: Equatable, Sendable {
    let maxShelfCount: Int
    let maxColumns: Int
    let maxRows: Int

    /// 無料版の上限(最大2シェルフ・最大4列×3行)
    static let free = ShelfLimits(maxShelfCount: 2, maxColumns: 4, maxRows: 3)

    /// アンロック後の上限(シェルフ数無制限・最大10列×10行)
    static let unlocked = ShelfLimits(maxShelfCount: Int.max, maxColumns: 10, maxRows: 10)

    /// 現在有効な上限を返す単一の窓口(今後の StoreKit 2 購入状態連携ポイント)
    static var current: ShelfLimits { .free }

    func canCreateShelf(currentCount: Int) -> Bool {
        currentCount < maxShelfCount
    }

    func clampColumns(_ value: Int) -> Int {
        min(max(value, 1), maxColumns)
    }

    func clampRows(_ value: Int) -> Int {
        min(max(value, 1), maxRows)
    }
}
