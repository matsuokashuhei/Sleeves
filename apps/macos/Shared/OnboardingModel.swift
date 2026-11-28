//
//  OnboardingModel.swift
//  Sleeves
//

import Foundation

/// オンボーディング(Pattern C: Listening Room Deck)の4チャプター。
enum OnboardingChapter: Int, CaseIterable, Identifiable, Sendable {
    case dropAndPlay = 0
    case shapeYourShelf = 1
    case shareYourWall = 2
    case pickYourIcon = 3

    var id: Int { rawValue }

    var stepNumber: Int { rawValue + 1 }

    static var totalCount: Int { allCases.count }

    var isFirst: Bool { self == .dropAndPlay }

    var isLast: Bool { self == .pickYourIcon }

    var next: OnboardingChapter? {
        OnboardingChapter(rawValue: rawValue + 1)
    }

    var previous: OnboardingChapter? {
        OnboardingChapter(rawValue: rawValue - 1)
    }

    /// 任意の整数をチャプター範囲(0..<totalCount)へクランプして返す。
    static func clamped(_ index: Int) -> OnboardingChapter {
        let clampedIndex = min(max(index, 0), allCases.count - 1)
        return OnboardingChapter(rawValue: clampedIndex) ?? .dropAndPlay
    }
}

/// 起動時のオンボーディング表示モード。
enum OnboardingLaunchMode: Equatable, Sendable {
    case none
    case firstRun
    case preview(chapter: OnboardingChapter)

    var shouldPresent: Bool {
        self != .none
    }

    var isPreview: Bool {
        if case .preview = self { return true }
        return false
    }

    var initialChapter: OnboardingChapter {
        switch self {
        case .preview(let chapter): chapter
        case .firstRun, .none: .dropAndPlay
        }
    }
}

/// オンボーディング完了状態の永続化(テスト用に UserDefaults を差し替え可能)。
struct OnboardingStorage {
    static let completedKey = "hasCompletedOnboarding"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var hasCompleted: Bool {
        defaults.bool(forKey: Self.completedKey)
    }

    func markCompleted() {
        defaults.set(true, forKey: Self.completedKey)
    }

    func reset() {
        defaults.removeObject(forKey: Self.completedKey)
    }
}

/// 起動引数と完了状態からオンボーディング表示可否を判定する純ロジック。
enum OnboardingLaunchPolicy {
    static let previewFlag = "--onboarding-preview"
    static let previewStepFlag = "--onboarding-preview-step"

    /// オンボーディングの自動表示を抑止する非オンボーディングCLIフラグ群。
    static let suppressingFlags: Set<String> = [
        "--catalog-test",
        "--share-preview",
        "--chrome-preview",
        "--delete-dialog-preview"
    ]

    static func shouldPresentOnLaunch(
        arguments: [String],
        hasCompleted: Bool
    ) -> OnboardingLaunchMode {
        if arguments.contains(previewFlag) {
            let chapter: OnboardingChapter
            if let flagIndex = arguments.firstIndex(of: previewStepFlag),
               arguments.indices.contains(flagIndex + 1),
               let parsedStep = Int(arguments[flagIndex + 1]) {
                chapter = OnboardingChapter.clamped(parsedStep)
            } else {
                chapter = .dropAndPlay
            }
            return .preview(chapter: chapter)
        }

        if arguments.contains(where: { suppressingFlags.contains($0) }) {
            return .none
        }

        return hasCompleted ? .none : .firstRun
    }
}

/// Chapter 2 のミニシェルフデモで切り替えるスタイル。
enum OnboardingDemoShelfStyle: String, CaseIterable, Identifiable, Sendable {
    case store
    case ledges
    case rack

    var id: String { rawValue }
}

/// Chapter 2 のミニシェルフデモで切り替えるジャケットサイズ。
enum OnboardingDemoSize: String, CaseIterable, Identifiable, Sendable {
    case small
    case medium
    case large

    var id: String { rawValue }

    var tileLength: Double {
        switch self {
        case .small: 54
        case .medium: 66
        case .large: 76
        }
    }
}

/// オンボーディング進行の純状態機械。
struct OnboardingDemoDeckState: Equatable, Sendable {
    var chapter: OnboardingChapter
    var isPreview: Bool

    init(chapter: OnboardingChapter = .dropAndPlay, isPreview: Bool = false) {
        self.chapter = chapter
        self.isPreview = isPreview
    }

    /// 次のチャプターへ進む。最終チャプターに到達済みなら false を返す。
    @discardableResult
    mutating func goNext() -> Bool {
        guard let next = chapter.next else { return false }
        chapter = next
        return true
    }

    /// 前のチャプターへ戻る。先頭チャプターなら false を返す。
    @discardableResult
    mutating func goBack() -> Bool {
        guard let previous = chapter.previous else { return false }
        chapter = previous
        return true
    }

    mutating func select(_ chapter: OnboardingChapter) {
        self.chapter = chapter
    }
}
