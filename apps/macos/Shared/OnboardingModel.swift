//
//  OnboardingModel.swift
//  Sleeves
//

import Foundation

/// オンボーディングの各ステップ(3ステップ構成)。
/// rawValue は 0 始まりのステップ番号で、CLI 引数 `--onboarding-preview-step` とも対応する。
enum OnboardingStep: Int, CaseIterable, Identifiable, Sendable {
    case dropAndPlay = 0
    case makeItYours = 1
    case shareAndStyle = 2

    var id: Int { rawValue }

    /// 1 始まりの表示用ステップ番号
    var stepNumber: Int { rawValue + 1 }

    static var totalCount: Int { allCases.count }

    var isFirst: Bool { self == .dropAndPlay }

    var isLast: Bool { self == .shareAndStyle }

    var previous: OnboardingStep? {
        OnboardingStep(rawValue: rawValue - 1)
    }

    var next: OnboardingStep? {
        OnboardingStep(rawValue: rawValue + 1)
    }

    /// 任意の整数を有効なステップ範囲にクランプして返す
    static func clamped(_ index: Int) -> OnboardingStep {
        let bounded = min(max(index, 0), allCases.count - 1)
        return OnboardingStep(rawValue: bounded) ?? .dropAndPlay
    }
}

/// 起動時のオンボーディング表示モード
enum OnboardingLaunchMode: Equatable, Sendable {
    /// 表示しない
    case none
    /// 初回起動としての通常表示(完了時に UserDefaults へ記録する)
    case firstRun
    /// `--onboarding-preview` による検証表示(完了しても UserDefaults を書き換えない)
    case preview(step: Int)

    var shouldPresent: Bool {
        self != .none
    }

    var isPreview: Bool {
        if case .preview = self { return true }
        return false
    }

    var initialStep: OnboardingStep {
        switch self {
        case .preview(let step):
            return OnboardingStep.clamped(step)
        case .firstRun, .none:
            return .dropAndPlay
        }
    }
}

/// オンボーディング完了状態の永続化(テスト用に UserDefaults を注入可能)
final class OnboardingStorage {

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

/// 起動引数と完了フラグからオンボーディング表示可否を判定する純ロジック
enum OnboardingLaunchPolicy {

    static let previewFlag = "--onboarding-preview"
    static let previewStepFlag = "--onboarding-preview-step"

    /// オンボーディングの初回自動表示を抑止する非オンボーディング CLI 検証フラグ群
    static let suppressedCLIFlags: Set<String> = [
        "--catalog-test",
        "--share-preview",
        "--chrome-preview",
        "--delete-dialog-preview",
    ]

    static func shouldPresentOnLaunch(
        arguments: [String],
        hasCompleted: Bool
    ) -> OnboardingLaunchMode {
        if arguments.contains(previewFlag) {
            let requestedStep: Int
            if let index = arguments.firstIndex(of: previewStepFlag),
               arguments.indices.contains(index + 1),
               let parsed = Int(arguments[index + 1]) {
                requestedStep = OnboardingStep.clamped(parsed).rawValue
            } else {
                requestedStep = OnboardingStep.dropAndPlay.rawValue
            }
            return .preview(step: requestedStep)
        }

        guard !hasCompleted else {
            return .none
        }

        let hasSuppressedFlag = arguments.contains { suppressedCLIFlags.contains($0) }
        if hasSuppressedFlag {
            return .none
        }

        return .firstRun
    }
}

/// オンボーディング画面の遷移・完了ロジック(純状態機械)
struct OnboardingState: Equatable, Sendable {
    var currentStep: OnboardingStep
    let isPreview: Bool

    init(mode: OnboardingLaunchMode) {
        self.currentStep = mode.initialStep
        self.isPreview = mode.isPreview
    }

    init(step: OnboardingStep = .dropAndPlay, isPreview: Bool = false) {
        self.currentStep = step
        self.isPreview = isPreview
    }

    /// 次ステップへ進む。最終ステップにいる場合は遷移せず false を返す
    @discardableResult
    mutating func advance() -> Bool {
        guard let next = currentStep.next else { return false }
        currentStep = next
        return true
    }

    /// 前ステップへ戻る。最初のステップにいる場合は遷移せず false を返す
    @discardableResult
    mutating func goBack() -> Bool {
        guard let previous = currentStep.previous else { return false }
        currentStep = previous
        return true
    }

    mutating func jump(to step: OnboardingStep) {
        currentStep = step
    }

    /// 完了またはスキップ時の永続化。プレビューモードでは既存の完了状態を書き換えない
    func persistCompletionIfNeeded(to storage: OnboardingStorage) {
        guard !isPreview else { return }
        storage.markCompleted()
    }
}
