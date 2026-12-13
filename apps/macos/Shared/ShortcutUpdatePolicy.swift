//
//  ShortcutUpdatePolicy.swift
//  Sleeves
//
//  Playback shortcut installation status evaluation, prompt mapping,
//  and version storage. Pure logic shared between the app target and SleevesTests.
//

import Foundation

/// Installed state of the playback shortcut on the user's Mac.
enum ShortcutInstallStatus: Equatable, Sendable {
    /// No known playback shortcut (current or legacy) is installed.
    case missing
    /// Only a legacy-named shortcut (e.g. "Records Playback") is installed.
    case legacyOnly(legacyName: String)
    /// The current-named shortcut ("Sleeves Playback") is installed,
    /// but the recorded installed version is older than the bundled version.
    case outdatedVersion(recordedVersion: Int)
    /// The current-named shortcut is installed and matches or exceeds the bundled version.
    case upToDate

    /// Stable identifier for structured logging.
    var logDescription: String {
        switch self {
        case .missing:
            return "missing"
        case .legacyOnly(let legacyName):
            return "legacyOnly(legacyName=\(legacyName))"
        case .outdatedVersion(let recordedVersion):
            return "outdatedVersion(recordedVersion=\(recordedVersion))"
        case .upToDate:
            return "upToDate"
        }
    }
}

/// Kind of user-facing prompt to present for installing or updating the playback shortcut.
enum ShortcutPromptKind: Equatable, Sendable {
    case install
    case updateLegacy(legacyName: String)
    case updateVersion

    /// Stable identifier for structured logging.
    var logDescription: String {
        switch self {
        case .install:
            return "install"
        case .updateLegacy(let legacyName):
            return "updateLegacy(legacyName=\(legacyName))"
        case .updateVersion:
            return "updateVersion"
        }
    }
}

/// Pure policy for evaluating playback shortcut installation and update state.
enum ShortcutUpdatePolicy {
    /// Resource base name of the bundled `.shortcut` file and the expected shortcut name.
    static let bundledShortcutName = "Sleeves Playback"
    /// Current revision of the bundled playback shortcut (v2: orange musicSquareStack icon + updated input classes).
    static let bundledShortcutVersion = 2

    /// Evaluates the current shortcut installation status from the installed shortcut names
    /// and the last recorded installed version.
    ///
    /// String comparisons use Swift's canonical equivalence (`==`) so NFD/NFC differences
    /// returned by `shortcuts list` are absorbed transparently.
    static func evaluate(
        installedNames: [String],
        recordedVersion: Int,
        bundledVersion: Int = bundledShortcutVersion,
        candidates: [String]
    ) -> ShortcutInstallStatus {
        if installedNames.contains(where: { $0 == bundledShortcutName }) {
            if recordedVersion >= bundledVersion {
                return .upToDate
            }
            return .outdatedVersion(recordedVersion: recordedVersion)
        }

        for candidate in candidates where candidate != bundledShortcutName {
            if let matched = installedNames.first(where: { $0 == candidate }) {
                return .legacyOnly(legacyName: matched)
            }
        }

        return .missing
    }

    /// Maps an evaluated status to the corresponding user prompt, or `nil` when up to date.
    static func promptKind(for status: ShortcutInstallStatus) -> ShortcutPromptKind? {
        switch status {
        case .missing:
            return .install
        case .legacyOnly(let legacyName):
            return .updateLegacy(legacyName: legacyName)
        case .outdatedVersion:
            return .updateVersion
        case .upToDate:
            return nil
        }
    }

    /// Returns legacy shortcut names that are still installed alongside `bundledShortcutName`,
    /// ordered by `candidates` without duplicates (using the `candidate` display spelling).
    ///
    /// Returns an empty array when `bundledShortcutName` is not installed, so the app never
    /// instructs the user to delete their only working playback shortcut.
    static func remainingLegacyNames(
        installedNames: [String],
        candidates: [String]
    ) -> [String] {
        guard installedNames.contains(where: { $0 == bundledShortcutName }) else {
            return []
        }

        var remaining: [String] = []
        for candidate in candidates where candidate != bundledShortcutName {
            guard installedNames.contains(where: { $0 == candidate }) else { continue }
            if !remaining.contains(where: { $0 == candidate }) {
                remaining.append(candidate)
            }
        }
        return remaining
    }
}

/// Persistence wrapper for the last installed bundled playback shortcut version.
/// Injectable `UserDefaults` enables isolated unit testing.
final class ShortcutVersionStorage {
    static let versionKey = "installedPlaybackShortcutVersion"
    static let shared = ShortcutVersionStorage()

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    /// Last recorded installed version (`0` if never recorded).
    var installedVersion: Int {
        userDefaults.integer(forKey: Self.versionKey)
    }

    /// Records that the bundled playback shortcut version has been installed/opened for import.
    func markBundledVersionInstalled(version: Int = ShortcutUpdatePolicy.bundledShortcutVersion) {
        userDefaults.set(version, forKey: Self.versionKey)
    }

    /// Removes the stored shortcut version.
    func reset() {
        userDefaults.removeObject(forKey: Self.versionKey)
    }
}
