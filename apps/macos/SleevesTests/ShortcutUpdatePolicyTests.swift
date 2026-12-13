//
//  ShortcutUpdatePolicyTests.swift
//  SleevesTests
//
//  Unit tests for playback shortcut status evaluation, prompt mapping,
//  NFD/NFC equivalence, coexistence priority, and version storage.
//

import Foundation
import Testing

struct ShortcutUpdatePolicyTests {

    private let candidates = [
        "Sleeves Playback",
        "Sleevesで再生",
        "Records Playback",
        "Recordsで再生",
    ]

    // MARK: - evaluate() State Transitions

    @Test func emptyInstalledListReturnsMissing() {
        let status = ShortcutUpdatePolicy.evaluate(
            installedNames: [],
            recordedVersion: 0,
            candidates: candidates
        )
        #expect(status == .missing)
    }

    @Test func unrelatedShortcutsReturnMissing() {
        let status = ShortcutUpdatePolicy.evaluate(
            installedNames: ["Morning Routine", "Resize Image"],
            recordedVersion: ShortcutUpdatePolicy.bundledShortcutVersion,
            candidates: candidates
        )
        #expect(status == .missing)
    }

    @Test func legacyShortcutOnlyReturnsLegacyOnly() {
        let status = ShortcutUpdatePolicy.evaluate(
            installedNames: ["Morning Routine", "Records Playback"],
            recordedVersion: 0,
            candidates: candidates
        )
        #expect(status == .legacyOnly(legacyName: "Records Playback"))
    }

    @Test func legacyShortcutRespectsCandidatePriorityOrder() {
        let status = ShortcutUpdatePolicy.evaluate(
            installedNames: ["Recordsで再生", "Records Playback", "Sleevesで再生"],
            recordedVersion: 0,
            candidates: candidates
        )
        #expect(status == .legacyOnly(legacyName: "Sleevesで再生"))
    }

    @Test func bundledShortcutWithUnrecordedVersionReturnsOutdated() {
        let status = ShortcutUpdatePolicy.evaluate(
            installedNames: [ShortcutUpdatePolicy.bundledShortcutName],
            recordedVersion: 0,
            candidates: candidates
        )
        #expect(status == .outdatedVersion(recordedVersion: 0))
    }

    @Test func bundledShortcutWithOlderVersionReturnsOutdated() {
        let status = ShortcutUpdatePolicy.evaluate(
            installedNames: [ShortcutUpdatePolicy.bundledShortcutName],
            recordedVersion: 1,
            bundledVersion: 2,
            candidates: candidates
        )
        #expect(status == .outdatedVersion(recordedVersion: 1))
    }

    @Test func bundledShortcutWithMatchingOrNewerVersionReturnsUpToDate() {
        let exact = ShortcutUpdatePolicy.evaluate(
            installedNames: [ShortcutUpdatePolicy.bundledShortcutName],
            recordedVersion: ShortcutUpdatePolicy.bundledShortcutVersion,
            candidates: candidates
        )
        #expect(exact == .upToDate)

        let newer = ShortcutUpdatePolicy.evaluate(
            installedNames: [ShortcutUpdatePolicy.bundledShortcutName],
            recordedVersion: ShortcutUpdatePolicy.bundledShortcutVersion + 1,
            candidates: candidates
        )
        #expect(newer == .upToDate)
    }

    // MARK: - NFD / NFC Equivalence

    @Test func legacyNameMatchesAcrossNFDAndNFC() {
        let nfdLegacy = "Recordsで再生".decomposedStringWithCanonicalMapping
        let nfcLegacy = "Recordsで再生".precomposedStringWithCanonicalMapping
        #expect(Array(nfdLegacy.utf8) != Array(nfcLegacy.utf8))

        let status = ShortcutUpdatePolicy.evaluate(
            installedNames: [nfdLegacy],
            recordedVersion: 0,
            candidates: [ShortcutUpdatePolicy.bundledShortcutName, nfcLegacy]
        )
        #expect(status == .legacyOnly(legacyName: nfcLegacy))
        #expect(status == .legacyOnly(legacyName: nfdLegacy))
    }

    @Test func sleevesJapaneseLegacyNameMatchesAcrossNFDAndNFC() {
        let nfdLegacy = "Sleevesで再生".decomposedStringWithCanonicalMapping
        let nfcLegacy = "Sleevesで再生".precomposedStringWithCanonicalMapping
        #expect(Array(nfdLegacy.utf8) != Array(nfcLegacy.utf8))

        let status = ShortcutUpdatePolicy.evaluate(
            installedNames: [nfdLegacy],
            recordedVersion: 0,
            candidates: candidates
        )
        #expect(status == .legacyOnly(legacyName: nfcLegacy))
    }

    @Test func bundledNameMatchesCanonicalEquivalence() {
        let decomposed = ShortcutUpdatePolicy.bundledShortcutName.decomposedStringWithCanonicalMapping
        let status = ShortcutUpdatePolicy.evaluate(
            installedNames: [decomposed],
            recordedVersion: ShortcutUpdatePolicy.bundledShortcutVersion,
            candidates: candidates
        )
        #expect(status == .upToDate)
    }

    // MARK: - Coexistence Priority (Bundled Name Over Legacy Name)

    @Test func bundledNameTakesPrecedenceOverLegacyWhenBothInstalled() {
        let outdated = ShortcutUpdatePolicy.evaluate(
            installedNames: ["Records Playback", ShortcutUpdatePolicy.bundledShortcutName],
            recordedVersion: 1,
            bundledVersion: 2,
            candidates: candidates
        )
        #expect(outdated == .outdatedVersion(recordedVersion: 1))

        let upToDate = ShortcutUpdatePolicy.evaluate(
            installedNames: ["Records Playback", "Sleevesで再生", ShortcutUpdatePolicy.bundledShortcutName],
            recordedVersion: 2,
            bundledVersion: 2,
            candidates: candidates
        )
        #expect(upToDate == .upToDate)
    }

    // MARK: - promptKind(for:)

    @Test func promptKindMapsAllStatuses() {
        #expect(ShortcutUpdatePolicy.promptKind(for: .missing) == .install)
        #expect(
            ShortcutUpdatePolicy.promptKind(for: .legacyOnly(legacyName: "Records Playback"))
                == .updateLegacy(legacyName: "Records Playback")
        )
        #expect(
            ShortcutUpdatePolicy.promptKind(for: .outdatedVersion(recordedVersion: 0))
                == .updateVersion
        )
        #expect(
            ShortcutUpdatePolicy.promptKind(for: .outdatedVersion(recordedVersion: 1))
                == .updateVersion
        )
        #expect(ShortcutUpdatePolicy.promptKind(for: .upToDate) == nil)
    }

    // MARK: - remainingLegacyNames()

    @Test func remainingLegacyNamesReturnsEmptyWhenOnlyBundledInstalled() {
        let remaining = ShortcutUpdatePolicy.remainingLegacyNames(
            installedNames: [ShortcutUpdatePolicy.bundledShortcutName],
            candidates: candidates
        )
        #expect(remaining.isEmpty)
    }

    @Test func remainingLegacyNamesReturnsEmptyWhenOnlyLegacyInstalled() {
        let remaining = ShortcutUpdatePolicy.remainingLegacyNames(
            installedNames: ["Records Playback", "Recordsで再生"],
            candidates: candidates
        )
        #expect(remaining.isEmpty)
    }

    @Test func remainingLegacyNamesReturnsSingleLegacyWhenCoexistingWithBundled() {
        let remaining = ShortcutUpdatePolicy.remainingLegacyNames(
            installedNames: ["Morning Routine", "Records Playback", ShortcutUpdatePolicy.bundledShortcutName],
            candidates: candidates
        )
        #expect(remaining == ["Records Playback"])
    }

    @Test func remainingLegacyNamesHandlesMultipleLegacyNFDAndCandidateOrder() {
        let nfdSleevesJa = "Sleevesで再生".decomposedStringWithCanonicalMapping
        let nfdRecordsJa = "Recordsで再生".decomposedStringWithCanonicalMapping
        let nfcSleevesJa = "Sleevesで再生".precomposedStringWithCanonicalMapping
        let nfcRecordsJa = "Recordsで再生".precomposedStringWithCanonicalMapping
        #expect(Array(nfdSleevesJa.utf8) != Array(nfcSleevesJa.utf8))
        #expect(Array(nfdRecordsJa.utf8) != Array(nfcRecordsJa.utf8))

        let remaining = ShortcutUpdatePolicy.remainingLegacyNames(
            installedNames: [
                "Unrelated Shortcut",
                nfdRecordsJa,
                "Records Playback",
                nfdSleevesJa,
                ShortcutUpdatePolicy.bundledShortcutName,
            ],
            candidates: [
                ShortcutUpdatePolicy.bundledShortcutName,
                nfcSleevesJa,
                "Records Playback",
                nfcRecordsJa,
                "Records Playback", // duplicate candidate should be deduplicated
            ]
        )
        #expect(remaining == [nfcSleevesJa, "Records Playback", nfcRecordsJa])
        #expect(Array(remaining[0].utf8) == Array(nfcSleevesJa.utf8))
        #expect(Array(remaining[2].utf8) == Array(nfcRecordsJa.utf8))
    }

    @Test func remainingLegacyNamesExcludesUnrelatedShortcuts() {
        let remaining = ShortcutUpdatePolicy.remainingLegacyNames(
            installedNames: [
                ShortcutUpdatePolicy.bundledShortcutName,
                "Play Music",
                "Resize Image",
                "Records Backup",
            ],
            candidates: candidates
        )
        #expect(remaining.isEmpty)
    }
}

struct ShortcutVersionStorageTests {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.cacheandbuffer.Sleeves.tests.shortcut-version.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test func readWriteAndReset() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = ShortcutVersionStorage(userDefaults: defaults)
        #expect(storage.installedVersion == 0)
        #expect(defaults.object(forKey: ShortcutVersionStorage.versionKey) == nil)

        storage.markBundledVersionInstalled()
        #expect(storage.installedVersion == ShortcutUpdatePolicy.bundledShortcutVersion)
        #expect(defaults.integer(forKey: ShortcutVersionStorage.versionKey) == ShortcutUpdatePolicy.bundledShortcutVersion)
        #expect(ShortcutVersionStorage.versionKey == "installedPlaybackShortcutVersion")

        storage.markBundledVersionInstalled(version: 5)
        #expect(storage.installedVersion == 5)

        storage.reset()
        #expect(storage.installedVersion == 0)
        #expect(defaults.object(forKey: ShortcutVersionStorage.versionKey) == nil)
    }
}
