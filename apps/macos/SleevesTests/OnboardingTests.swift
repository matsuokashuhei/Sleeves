//
//  OnboardingTests.swift
//  SleevesTests
//

import Foundation
import Testing

struct OnboardingTests {

    // MARK: - Feature & Preview Models

    @Test func featureCatalogCoversAllSixCapabilities() {
        let features = OnboardingFeature.allCases
        #expect(features.count == 6)
        #expect(features == [
            .dragAndDrop,
            .clickToPlay,
            .reorder,
            .customShelves,
            .share,
            .appIcons,
        ])
        for feature in features {
            #expect(!feature.id.isEmpty)
            #expect(!feature.titleKey.isEmpty)
            #expect(!feature.descriptionKey.isEmpty)
            #expect(!feature.symbolName.isEmpty)
        }
    }

    @Test func shelfStylePreviewCyclesThroughAllThreeStyles() {
        var style: OnboardingShelfStyleOption = .storeShelf
        #expect(style.labelKey == "Store Shelf")
        style = style.next()
        #expect(style == .woodLedges)
        #expect(style.labelKey == "Wood Ledges")
        style = style.next()
        #expect(style == .recordRack)
        #expect(style.labelKey == "Record Rack")
        style = style.next()
        #expect(style == .storeShelf)
    }

    @Test func appIconPreviewCyclesThroughAllFiveIcons() {
        var icon: OnboardingIconOption = .default
        #expect(icon.assetName == "AppIconDefault")
        icon = icon.next()
        #expect(icon == .sunburst)
        #expect(icon.assetName == "AppIconRecord1")
        icon = icon.next()
        #expect(icon == .prism)
        #expect(icon.assetName == "AppIconRecord2")
        icon = icon.next()
        #expect(icon == .waves)
        #expect(icon.assetName == "AppIconRecord3")
        icon = icon.next()
        #expect(icon == .portraits)
        #expect(icon.assetName == "AppIconRecord4")
        icon = icon.next()
        #expect(icon == .default)
    }

    // MARK: - Launch Policy

    @Test func previewFlagAlwaysReturnsPreviewMode() {
        #expect(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                arguments: ["Sleeves", "--onboarding-preview"],
                hasCompleted: false
            ) == .preview
        )
        #expect(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                arguments: ["Sleeves", "--onboarding-preview"],
                hasCompleted: true
            ) == .preview
        )
        #expect(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                arguments: ["Sleeves", "--chrome-preview", "--onboarding-preview"],
                hasCompleted: true
            ) == .preview
        )
    }

    @Test func firstRunPresentsWhenNotCompletedAndNoSuppressedFlags() {
        #expect(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                arguments: ["Sleeves"],
                hasCompleted: false
            ) == .firstRun
        )
    }

    @Test func completedLaunchReturnsNone() {
        #expect(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                arguments: ["Sleeves"],
                hasCompleted: true
            ) == .none
        )
    }

    @Test func suppressedCLIFlagsPreventFirstRunPresentation() {
        let suppressedFlags = [
            "--catalog-test",
            "--share-preview",
            "--chrome-preview",
            "--delete-dialog-preview",
        ]
        for flag in suppressedFlags {
            #expect(
                OnboardingLaunchPolicy.shouldPresentOnLaunch(
                    arguments: ["Sleeves", flag],
                    hasCompleted: false
                ) == .none
            )
        }
    }

    // MARK: - Storage

    @Test func storagePersistsAndResetsCompletion() throws {
        let suiteName = "com.cacheandbuffer.Sleeves.tests.onboarding.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = OnboardingStorage(defaults: defaults)
        #expect(storage.hasCompleted == false)

        storage.markCompleted()
        #expect(storage.hasCompleted == true)
        #expect(defaults.bool(forKey: "hasCompletedOnboarding") == true)

        storage.reset()
        #expect(storage.hasCompleted == false)
    }

    @Test func previewModeDoesNotOverwriteRealCompletionFlag() throws {
        let suiteName = "com.cacheandbuffer.Sleeves.tests.onboarding.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = OnboardingStorage(defaults: defaults)
        #expect(storage.hasCompleted == false)

        let persistedInPreview = storage.markCompletedIfNeeded(for: .preview)
        #expect(persistedInPreview == false)
        #expect(storage.hasCompleted == false)

        let persistedInFirstRun = storage.markCompletedIfNeeded(for: .firstRun)
        #expect(persistedInFirstRun == true)
        #expect(storage.hasCompleted == true)
    }
}
