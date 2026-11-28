//
//  OnboardingTests.swift
//  SleevesTests
//

import Foundation
import Testing

struct OnboardingChapterTests {

    @Test func chapterNavigationAndBoundaries() {
        #expect(OnboardingChapter.totalCount == 4)
        #expect(OnboardingChapter.dropAndPlay.isFirst)
        #expect(!OnboardingChapter.dropAndPlay.isLast)
        #expect(OnboardingChapter.dropAndPlay.previous == nil)
        #expect(OnboardingChapter.dropAndPlay.next == .shapeYourShelf)

        #expect(OnboardingChapter.shapeYourShelf.previous == .dropAndPlay)
        #expect(OnboardingChapter.shapeYourShelf.next == .shareYourWall)

        #expect(OnboardingChapter.shareYourWall.previous == .shapeYourShelf)
        #expect(OnboardingChapter.shareYourWall.next == .pickYourIcon)

        #expect(!OnboardingChapter.pickYourIcon.isFirst)
        #expect(OnboardingChapter.pickYourIcon.isLast)
        #expect(OnboardingChapter.pickYourIcon.previous == .shareYourWall)
        #expect(OnboardingChapter.pickYourIcon.next == nil)
    }

    @Test func chapterClampingHandlesOutOfBoundsIndices() {
        #expect(OnboardingChapter.clamped(-10) == .dropAndPlay)
        #expect(OnboardingChapter.clamped(0) == .dropAndPlay)
        #expect(OnboardingChapter.clamped(1) == .shapeYourShelf)
        #expect(OnboardingChapter.clamped(2) == .shareYourWall)
        #expect(OnboardingChapter.clamped(3) == .pickYourIcon)
        #expect(OnboardingChapter.clamped(99) == .pickYourIcon)
    }

    @Test func chapterStepNumbersAreOneBased() {
        #expect(OnboardingChapter.dropAndPlay.stepNumber == 1)
        #expect(OnboardingChapter.pickYourIcon.stepNumber == 4)
    }
}

struct OnboardingStorageTests {

    @Test func storageDefaultsToIncompleteAndPersistsCompletion() throws {
        let suiteName = "com.cacheandbuffer.Sleeves.OnboardingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = OnboardingStorage(defaults: defaults)
        #expect(!storage.hasCompleted)

        storage.markCompleted()
        #expect(storage.hasCompleted)
        #expect(defaults.bool(forKey: OnboardingStorage.completedKey))

        storage.reset()
        #expect(!storage.hasCompleted)
    }
}

struct OnboardingLaunchPolicyTests {

    @Test func firstRunPresentsWhenNotCompletedAndNoSuppressingFlags() {
        let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves"],
            hasCompleted: false
        )
        #expect(mode == .firstRun)
        #expect(mode.shouldPresent)
        #expect(!mode.isPreview)
        #expect(mode.initialChapter == .dropAndPlay)
    }

    @Test func returningUserDoesNotPresentOnboarding() {
        let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves"],
            hasCompleted: true
        )
        #expect(mode == .none)
        #expect(!mode.shouldPresent)
    }

    @Test func previewFlagPresentsEvenWhenAlreadyCompleted() {
        let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview"],
            hasCompleted: true
        )
        #expect(mode == .preview(chapter: .dropAndPlay))
        #expect(mode.shouldPresent)
        #expect(mode.isPreview)
        #expect(mode.initialChapter == .dropAndPlay)
    }

    @Test func previewStepSelectsAndClampsChapter() {
        let step2 = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview", "--onboarding-preview-step", "2"],
            hasCompleted: true
        )
        #expect(step2 == .preview(chapter: .shareYourWall))

        let highClamp = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview", "--onboarding-preview-step", "42"],
            hasCompleted: false
        )
        #expect(highClamp == .preview(chapter: .pickYourIcon))

        let lowClamp = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview", "--onboarding-preview-step", "-3"],
            hasCompleted: false
        )
        #expect(lowClamp == .preview(chapter: .dropAndPlay))

        let invalidStep = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview", "--onboarding-preview-step", "abc"],
            hasCompleted: false
        )
        #expect(invalidStep == .preview(chapter: .dropAndPlay))

        let missingValue = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview", "--onboarding-preview-step"],
            hasCompleted: false
        )
        #expect(missingValue == .preview(chapter: .dropAndPlay))
    }

    @Test func nonOnboardingCLIFlagsSuppressFirstRunPresentation() {
        for flag in ["--catalog-test", "--share-preview", "--chrome-preview", "--delete-dialog-preview"] {
            let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
                arguments: ["Sleeves", flag],
                hasCompleted: false
            )
            #expect(mode == .none, "Expected \(flag) to suppress onboarding")
        }
    }
}

struct OnboardingDemoDeckStateTests {

    @Test func deckStateStepsForwardBackwardAndSelects() {
        var state = OnboardingDemoDeckState()
        #expect(state.chapter == .dropAndPlay)

        let backAtStart = state.goBack()
        #expect(!backAtStart)

        let forwardFromStart = state.goNext()
        #expect(forwardFromStart)
        #expect(state.chapter == .shapeYourShelf)

        state.select(.pickYourIcon)
        #expect(state.chapter == .pickYourIcon)

        let forwardAtEnd = state.goNext()
        #expect(!forwardAtEnd)

        let backFromEnd = state.goBack()
        #expect(backFromEnd)
        #expect(state.chapter == .shareYourWall)
    }
}
