//
//  OnboardingModel.swift
//  Sleeves
//

import Foundation

/// The 6 core capabilities highlighted in the Sleeves onboarding experience.
enum OnboardingFeature: String, CaseIterable, Identifiable, Sendable {
    case dragAndDrop
    case clickToPlay
    case reorder
    case customShelves
    case share
    case appIcons

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .dragAndDrop: "Drag & Drop Music"
        case .clickToPlay: "Click to Play"
        case .reorder: "Reorder Freely"
        case .customShelves: "Custom Shelves"
        case .share: "Share Your Shelf"
        case .appIcons: "Switch App Icons"
        }
    }

    var descriptionKey: String {
        switch self {
        case .dragAndDrop:
            "Drop albums or playlists from Apple Music or Spotify straight onto the shelf."
        case .clickToPlay:
            "Click any sleeve to start or pause playback instantly."
        case .reorder:
            "Drag sleeves anywhere on the grid to curate your wall."
        case .customShelves:
            "Adjust shelf count, switch styles (Store, Ledges, Rack), and resize sleeves."
        case .share:
            "Export a clean snapshot of your wall to social media."
        case .appIcons:
            "Pick a built-in record icon or drop your own custom image."
        }
    }

    var symbolName: String {
        switch self {
        case .dragAndDrop: "tray.and.arrow.down.fill"
        case .clickToPlay: "play.circle.fill"
        case .reorder: "square.grid.2x2"
        case .customShelves: "books.vertical"
        case .share: "square.and.arrow.up"
        case .appIcons: "app.dashed"
        }
    }
}

/// Interactive shelf style options cycled on the Custom Shelves tile.
enum OnboardingShelfStyleOption: String, CaseIterable, Identifiable, Sendable {
    case storeShelf
    case woodLedges
    case recordRack

    var id: String { rawValue }

    var labelKey: String {
        switch self {
        case .storeShelf: "Store Shelf"
        case .woodLedges: "Wood Ledges"
        case .recordRack: "Record Rack"
        }
    }

    var symbolName: String {
        switch self {
        case .storeShelf: "square.split.2x2"
        case .woodLedges: "rectangle.split.1x2"
        case .recordRack: "books.vertical"
        }
    }

    func next() -> Self {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return .storeShelf }
        return all[(index + 1) % all.count]
    }
}

/// Built-in app icon options cycled on the Switch App Icons tile.
enum OnboardingIconOption: String, CaseIterable, Identifiable, Sendable {
    case `default`
    case sunburst
    case prism
    case waves
    case portraits

    var id: String { rawValue }

    var assetName: String {
        switch self {
        case .default: "AppIconDefault"
        case .sunburst: "AppIconRecord1"
        case .prism: "AppIconRecord2"
        case .waves: "AppIconRecord3"
        case .portraits: "AppIconRecord4"
        }
    }

    var labelKey: String {
        switch self {
        case .default: "Default"
        case .sunburst: "Sunburst"
        case .prism: "Prism"
        case .waves: "Waves"
        case .portraits: "Portraits"
        }
    }

    func next() -> Self {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return .default }
        return all[(index + 1) % all.count]
    }
}

/// Determines why (or whether) onboarding should be presented at app launch.
enum OnboardingLaunchMode: String, Equatable, Sendable {
    case preview
    case firstRun
    case none
}

/// Pure launch decision logic for presenting the onboarding window.
enum OnboardingLaunchPolicy {
    static let previewFlag = "--onboarding-preview"

    static let suppressedFlags: Set<String> = [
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
            return .preview
        }
        if !hasCompleted && !arguments.contains(where: { suppressedFlags.contains($0) }) {
            return .firstRun
        }
        return .none
    }
}

/// Persistence wrapper for onboarding completion state, injectable for unit tests.
struct OnboardingStorage {
    static let hasCompletedKey = "hasCompletedOnboarding"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var hasCompleted: Bool {
        get { defaults.bool(forKey: Self.hasCompletedKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.hasCompletedKey) }
    }

    func markCompleted() {
        hasCompleted = true
    }

    func reset() {
        defaults.removeObject(forKey: Self.hasCompletedKey)
    }

    /// Persists completion unless running in `--onboarding-preview` mode.
    /// Returns `true` if completion was persisted, `false` if skipped for preview.
    @discardableResult
    func markCompletedIfNeeded(for mode: OnboardingLaunchMode) -> Bool {
        guard mode != .preview else { return false }
        markCompleted()
        return true
    }
}
