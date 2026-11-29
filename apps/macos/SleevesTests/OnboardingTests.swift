//
//  OnboardingTests.swift
//  SleevesTests
//
//  Unit tests for just-in-time onboarding policy, shelf-full checks, and storage.
//

import Foundation
import Testing

struct OnboardingLaunchPolicyTests {

    // MARK: - First Launch

    @Test func firstLaunchAlwaysShowsInitialEvenWhenShelfIsFull() {
        var rollCalled = false
        let decision = OnboardingLaunchPolicy.evaluate(
            arguments: ["Sleeves"],
            hasCompletedInitial: false,
            fullShelfID: "main",
            randomRoll: {
                rollCalled = true
                return 0
            }
        )
        #expect(decision == .present(prompt: .initial, isPreview: false))
        #expect(!rollCalled)
    }

    @Test func firstLaunchWithNoFullShelfShowsInitial() {
        let decision = OnboardingLaunchPolicy.evaluate(
            arguments: ["Sleeves"],
            hasCompletedInitial: false,
            fullShelfID: nil,
            randomRoll: { 0 }
        )
        #expect(decision == .present(prompt: .initial, isPreview: false))
    }

    // MARK: - Subsequent Launches & 1/10 Full-Shelf Share Nudge

    @Test func subsequentLaunchWithNonFullShelfReturnsNoneEvenWhenRollIsZero() {
        var rollCalled = false
        let decision = OnboardingLaunchPolicy.evaluate(
            arguments: ["Sleeves"],
            hasCompletedInitial: true,
            fullShelfID: nil,
            randomRoll: {
                rollCalled = true
                return 0
            }
        )
        #expect(decision == .none)
        #expect(!rollCalled)
    }

    @Test func subsequentLaunchWithFullShelfShowsShareOnlyWhenRollIsZero() {
        #expect(OnboardingLaunchPolicy.shareProbabilityDenominator == 10)

        let hitDecision = OnboardingLaunchPolicy.evaluate(
            arguments: ["Sleeves"],
            hasCompletedInitial: true,
            fullShelfID: "shelf-42",
            randomRoll: { 0 }
        )
        #expect(hitDecision == .present(prompt: .shareFullShelf(shelfID: "shelf-42"), isPreview: false))

        for miss in 1..<OnboardingLaunchPolicy.shareProbabilityDenominator {
            let missDecision = OnboardingLaunchPolicy.evaluate(
                arguments: ["Sleeves"],
                hasCompletedInitial: true,
                fullShelfID: "shelf-42",
                randomRoll: { miss }
            )
            #expect(missDecision == .none)
        }
    }

    @Test func shareNudgeIsRepeatableAcrossLaunchesWithOneInTenChance() {
        var hitCount = 0
        let totalRuns = 100
        for run in 0..<totalRuns {
            let roll = run % OnboardingLaunchPolicy.shareProbabilityDenominator
            let decision = OnboardingLaunchPolicy.evaluate(
                arguments: ["Sleeves"],
                hasCompletedInitial: true,
                fullShelfID: "main",
                randomRoll: { roll }
            )
            if decision == .present(prompt: .shareFullShelf(shelfID: "main"), isPreview: false) {
                hitCount += 1
            } else {
                #expect(decision == .none)
            }
        }
        #expect(hitCount == 10)
    }

    // MARK: - Shelf-Full Boundary Cases

    @Test func isShelfFullBoundaryCases() {
        #expect(!OnboardingLaunchPolicy.isShelfFull(occupiedCount: 0, capacity: 0))
        #expect(!OnboardingLaunchPolicy.isShelfFull(occupiedCount: 1, capacity: 0))
        #expect(!OnboardingLaunchPolicy.isShelfFull(occupiedCount: 0, capacity: -1))
        #expect(!OnboardingLaunchPolicy.isShelfFull(occupiedCount: 0, capacity: 4))
        #expect(!OnboardingLaunchPolicy.isShelfFull(occupiedCount: 3, capacity: 4))
        #expect(OnboardingLaunchPolicy.isShelfFull(occupiedCount: 4, capacity: 4))
        #expect(OnboardingLaunchPolicy.isShelfFull(occupiedCount: 5, capacity: 4))
        #expect(OnboardingLaunchPolicy.isShelfFull(occupiedCount: 1, capacity: 1))
    }

    // MARK: - CLI Suppressing & Preview Flags

    @Test(arguments: [
        "--catalog-test",
        "--share-preview",
        "--chrome-preview",
        "--delete-dialog-preview"
    ])
    func suppressingFlagsPreventOnboarding(flag: String) {
        let initialDecision = OnboardingLaunchPolicy.evaluate(
            arguments: ["Sleeves", flag],
            hasCompletedInitial: false,
            fullShelfID: "main",
            randomRoll: { 0 }
        )
        #expect(initialDecision == .none)

        let shareDecision = OnboardingLaunchPolicy.evaluate(
            arguments: ["Sleeves", flag],
            hasCompletedInitial: true,
            fullShelfID: "main",
            randomRoll: { 0 }
        )
        #expect(shareDecision == .none)
    }

    @Test func initialPreviewFlagForcesInitialPreview() {
        let decision = OnboardingLaunchPolicy.evaluate(
            arguments: ["Sleeves", OnboardingLaunchPolicy.initialPreviewFlag],
            hasCompletedInitial: true,
            fullShelfID: "main",
            randomRoll: { 0 }
        )
        #expect(decision == .present(prompt: .initial, isPreview: true))
        #expect(OnboardingLaunchPolicy.isPreviewMode(arguments: ["Sleeves", "--onboarding-preview"]))
    }

    @Test func sharePreviewFlagForcesSharePreview() {
        let decisionWithShelf = OnboardingLaunchPolicy.evaluate(
            arguments: ["Sleeves", OnboardingLaunchPolicy.sharePreviewFlag],
            hasCompletedInitial: false,
            fullShelfID: "shelf-99",
            randomRoll: { 9 }
        )
        #expect(decisionWithShelf == .present(prompt: .shareFullShelf(shelfID: "shelf-99"), isPreview: true))

        let decisionWithoutShelf = OnboardingLaunchPolicy.evaluate(
            arguments: ["Sleeves", OnboardingLaunchPolicy.sharePreviewFlag],
            hasCompletedInitial: true,
            fullShelfID: nil,
            randomRoll: { 9 }
        )
        #expect(decisionWithoutShelf == .present(prompt: .shareFullShelf(shelfID: nil), isPreview: true))
        #expect(OnboardingLaunchPolicy.isPreviewMode(arguments: ["Sleeves", "--onboarding-share-preview"]))
        #expect(!OnboardingLaunchPolicy.isPreviewMode(arguments: ["Sleeves"]))
    }
}

struct OnboardingStorageTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.cacheandbuffer.Sleeves.tests.onboarding.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test func persistenceAndReset() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = OnboardingStorage(userDefaults: defaults)
        #expect(!storage.hasCompletedInitial)

        storage.markInitialCompleted()
        #expect(storage.hasCompletedInitial)
        #expect(defaults.bool(forKey: OnboardingStorage.completedKey))

        storage.reset()
        #expect(!storage.hasCompletedInitial)
    }

    @Test func previewModeNeverMutatesPersistedCompletionState() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = OnboardingStorage(userDefaults: defaults)
        #expect(!storage.hasCompletedInitial)

        storage.markInitialCompleted(isPreview: true)
        #expect(!storage.hasCompletedInitial)
        #expect(defaults.object(forKey: OnboardingStorage.completedKey) == nil)
    }
}
