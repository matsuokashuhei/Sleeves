//
//  OnboardingModel.swift
//  Sleeves
//
//  Just-in-time onboarding domain model, storage, and launch policy.
//  Pure logic shared between the app target and SleevesTests.
//

import Foundation

/// Prompt shown by the just-in-time onboarding window.
enum OnboardingPrompt: Equatable, Sendable {
    /// First-launch onboarding: drag & drop albums and click to play/pause.
    case initial
    /// Opportunistic share nudge when a shelf is completely full.
    case shareFullShelf(shelfID: String?)

    /// Stable identifier for structured logging.
    var logDescription: String {
        switch self {
        case .initial:
            return "initial"
        case .shareFullShelf(let shelfID):
            return "shareFullShelf(shelfID=\(shelfID ?? "nil"))"
        }
    }
}

/// Decision produced at app launch for whether to present onboarding.
enum OnboardingLaunchDecision: Equatable, Sendable {
    case none
    case present(prompt: OnboardingPrompt, isPreview: Bool)
}

/// Persistence wrapper for initial onboarding completion state.
/// Injectable UserDefaults enables isolated unit testing.
final class OnboardingStorage {
    static let completedKey = "hasCompletedInitialOnboarding"
    static let shared = OnboardingStorage()

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    var hasCompletedInitial: Bool {
        userDefaults.bool(forKey: Self.completedKey)
    }

    /// Marks initial onboarding as completed.
    /// Preview sessions never mutate persisted state.
    func markInitialCompleted(isPreview: Bool = false) {
        guard !isPreview else { return }
        userDefaults.set(true, forKey: Self.completedKey)
    }

    func reset() {
        userDefaults.removeObject(forKey: Self.completedKey)
    }
}

/// Pure launch policy for just-in-time onboarding.
enum OnboardingLaunchPolicy {
    static let initialPreviewFlag = "--onboarding-preview"
    static let sharePreviewFlag = "--onboarding-share-preview"
    static let shareProbabilityDenominator = 10

    static let suppressingFlags: [String] = [
        "--catalog-test",
        "--share-preview",
        "--chrome-preview",
        "--delete-dialog-preview"
    ]

    /// Returns true if any onboarding preview CLI flag is present.
    static func isPreviewMode(arguments: [String]) -> Bool {
        arguments.contains(initialPreviewFlag) || arguments.contains(sharePreviewFlag)
    }

    /// Returns true if a shelf has positive capacity and every slot is occupied.
    static func isShelfFull(occupiedCount: Int, capacity: Int) -> Bool {
        capacity > 0 && occupiedCount >= capacity
    }

    /// Evaluates whether onboarding should be presented at launch.
    static func evaluate(
        arguments: [String],
        hasCompletedInitial: Bool,
        fullShelfID: String?,
        randomRoll: () -> Int = { Int.random(in: 0..<shareProbabilityDenominator) }
    ) -> OnboardingLaunchDecision {
        if arguments.contains(initialPreviewFlag) {
            return .present(prompt: .initial, isPreview: true)
        }
        if arguments.contains(sharePreviewFlag) {
            return .present(prompt: .shareFullShelf(shelfID: fullShelfID), isPreview: true)
        }
        if suppressingFlags.contains(where: { arguments.contains($0) }) {
            return .none
        }
        if !hasCompletedInitial {
            return .present(prompt: .initial, isPreview: false)
        }
        if let fullShelfID, randomRoll() == 0 {
            return .present(prompt: .shareFullShelf(shelfID: fullShelfID), isPreview: false)
        }
        return .none
    }
}
