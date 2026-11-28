//
//  OnboardingTests.swift
//  SleevesTests
//

import Foundation
import Testing

struct OnboardingTests {

    // MARK: - OnboardingStep

    @Test func stepNavigationBounds() {
        #expect(OnboardingStep.totalCount == 3)
        #expect(OnboardingStep.dropAndPlay.isFirst)
        #expect(!OnboardingStep.dropAndPlay.isLast)
        #expect(OnboardingStep.dropAndPlay.previous == nil)
        #expect(OnboardingStep.dropAndPlay.next == .makeItYours)

        #expect(!OnboardingStep.makeItYours.isFirst)
        #expect(!OnboardingStep.makeItYours.isLast)
        #expect(OnboardingStep.makeItYours.previous == .dropAndPlay)
        #expect(OnboardingStep.makeItYours.next == .shareAndStyle)

        #expect(!OnboardingStep.shareAndStyle.isFirst)
        #expect(OnboardingStep.shareAndStyle.isLast)
        #expect(OnboardingStep.shareAndStyle.previous == .makeItYours)
        #expect(OnboardingStep.shareAndStyle.next == nil)
    }

    @Test func stepClamping() {
        #expect(OnboardingStep.clamped(-10) == .dropAndPlay)
        #expect(OnboardingStep.clamped(0) == .dropAndPlay)
        #expect(OnboardingStep.clamped(1) == .makeItYours)
        #expect(OnboardingStep.clamped(2) == .shareAndStyle)
        #expect(OnboardingStep.clamped(99) == .shareAndStyle)
    }

    // MARK: - OnboardingLaunchPolicy

    @Test func firstRunPresentsWhenNotCompletedAndNoCLIFlags() {
        let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["/Applications/Sleeves.app/Contents/MacOS/Sleeves"],
            hasCompleted: false
        )
        #expect(mode == .firstRun)
        #expect(mode.shouldPresent)
        #expect(!mode.isPreview)
        #expect(mode.initialStep == .dropAndPlay)
    }

    @Test func completedUserDoesNotSeeOnboardingOnNormalLaunch() {
        let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves"],
            hasCompleted: true
        )
        #expect(mode == .none)
        #expect(!mode.shouldPresent)
    }

    @Test func nonOnboardingCLIFlagsSuppressFirstRun() {
        let suppressedFlags = [
            "--catalog-test",
            "--share-preview",
            "--chrome-preview",
            "--delete-dialog-preview",
        ]
        for flag in suppressedFlags {
            let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
                arguments: ["Sleeves", flag, "arg"],
                hasCompleted: false
            )
            #expect(mode == .none)
        }
    }

    @Test func previewFlagOverridesCompletionAndDefaultsToStepZero() {
        let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview"],
            hasCompleted: true
        )
        #expect(mode == .preview(step: 0))
        #expect(mode.shouldPresent)
        #expect(mode.isPreview)
        #expect(mode.initialStep == .dropAndPlay)
    }

    @Test func previewStepArgumentIsParsedAndClamped() {
        let valid = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview", "--onboarding-preview-step", "2"],
            hasCompleted: true
        )
        #expect(valid == .preview(step: 2))
        #expect(valid.initialStep == .shareAndStyle)

        let overflow = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview", "--onboarding-preview-step", "42"],
            hasCompleted: false
        )
        #expect(overflow == .preview(step: 2))

        let underflow = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview", "--onboarding-preview-step", "-3"],
            hasCompleted: false
        )
        #expect(underflow == .preview(step: 0))

        let nonNumeric = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: ["Sleeves", "--onboarding-preview", "--onboarding-preview-step", "abc"],
            hasCompleted: false
        )
        #expect(nonNumeric == .preview(step: 0))
    }

    // MARK: - OnboardingStorage & OnboardingState

    @Test func storagePersistsAndResetsCompletion() {
        let suiteName = "com.cacheandbuffer.Sleeves.tests.onboarding.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = OnboardingStorage(defaults: defaults)
        #expect(!storage.hasCompleted)

        storage.markCompleted()
        #expect(storage.hasCompleted)
        #expect(defaults.bool(forKey: "hasCompletedOnboarding"))

        storage.reset()
        #expect(!storage.hasCompleted)
    }

    @Test func stateMachineTransitionsAndPreviewDoesNotOverwriteStorage() {
        let suiteName = "com.cacheandbuffer.Sleeves.tests.state.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = OnboardingStorage(defaults: defaults)

        var previewState = OnboardingState(mode: .preview(step: 1))
        #expect(previewState.currentStep == .makeItYours)
        let previewAdvanced = previewState.advance()
        #expect(previewAdvanced)
        #expect(previewState.currentStep == .shareAndStyle)
        let previewAdvancedPastEnd = previewState.advance()
        #expect(!previewAdvancedPastEnd)
        previewState.persistCompletionIfNeeded(to: storage)
        #expect(!storage.hasCompleted)

        var firstRunState = OnboardingState(mode: .firstRun)
        let wentBackAtStart = firstRunState.goBack()
        #expect(!wentBackAtStart)
        let firstRunAdvanced = firstRunState.advance()
        #expect(firstRunAdvanced)
        #expect(firstRunState.currentStep == .makeItYours)
        let firstRunWentBack = firstRunState.goBack()
        #expect(firstRunWentBack)
        #expect(firstRunState.currentStep == .dropAndPlay)
        firstRunState.jump(to: .shareAndStyle)
        #expect(firstRunState.currentStep == .shareAndStyle)
        firstRunState.persistCompletionIfNeeded(to: storage)
        #expect(storage.hasCompleted)
    }
}
