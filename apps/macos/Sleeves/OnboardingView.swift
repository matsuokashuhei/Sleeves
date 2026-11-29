//
//  OnboardingView.swift
//  Sleeves
//
//  Just-in-time onboarding coordinator and warm analog "Liner Notes" UI.
//

import AppKit
import SwiftUI
import os

/// Coordinates just-in-time onboarding launch evaluation, active prompt state,
/// and cross-window share handoff.
@MainActor
final class OnboardingCoordinator: ObservableObject {

    static let shared = OnboardingCoordinator()

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves",
        category: "Onboarding"
    )

    @Published private(set) var activePrompt: OnboardingPrompt = .initial
    @Published private(set) var isPreview: Bool = false

    /// Opens the onboarding window scene; installed by ShelfView using SwiftUI's openWindow.
    var openOnboardingWindow: (() -> Void)?

    /// Per-shelf share triggers registered by open ShelfView instances.
    private var shareShelfActions: [String: () -> Void] = [:]

    /// Ensures automatic launch evaluation runs only once per app process.
    private var hasEvaluatedLaunch = false

    private init() {}

    func registerShareAction(for shelfID: String, action: @escaping () -> Void) {
        shareShelfActions[shelfID] = action
        Self.logger.debug("registered share action: shelf=\(shelfID, privacy: .public) total=\(self.shareShelfActions.count, privacy: .public)")
    }

    func unregisterShareAction(for shelfID: String) {
        shareShelfActions.removeValue(forKey: shelfID)
        Self.logger.debug("unregistered share action: shelf=\(shelfID, privacy: .public) remaining=\(self.shareShelfActions.count, privacy: .public)")
    }

    /// Evaluates launch policy once at startup and opens the onboarding window when needed.
    func evaluateAtLaunch(
        fullShelfID: String?,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        storage: OnboardingStorage = .shared
    ) {
        guard !hasEvaluatedLaunch else {
            Self.logger.debug("launch evaluation skipped: already evaluated")
            return
        }
        hasEvaluatedLaunch = true

        let hasCompletedInitial = storage.hasCompletedInitial
        var rolledValue: Int?
        let decision = OnboardingLaunchPolicy.evaluate(
            arguments: arguments,
            hasCompletedInitial: hasCompletedInitial,
            fullShelfID: fullShelfID,
            randomRoll: {
                let value = Int.random(in: 0..<OnboardingLaunchPolicy.shareProbabilityDenominator)
                rolledValue = value
                return value
            }
        )

        let rollText = rolledValue.map { "\($0)/\(OnboardingLaunchPolicy.shareProbabilityDenominator)" } ?? "n/a"

        switch decision {
        case .none:
            Self.logger.notice(
                "launch evaluation: decision=none hasCompletedInitial=\(hasCompletedInitial, privacy: .public) fullShelfID=\(fullShelfID ?? "nil", privacy: .public) roll=\(rollText, privacy: .public)"
            )
        case .present(let prompt, let isPreview):
            self.activePrompt = prompt
            self.isPreview = isPreview
            Self.logger.notice(
                "launch evaluation: decision=present prompt=\(prompt.logDescription, privacy: .public) isPreview=\(isPreview, privacy: .public) hasCompletedInitial=\(hasCompletedInitial, privacy: .public) fullShelfID=\(fullShelfID ?? "nil", privacy: .public) roll=\(rollText, privacy: .public)"
            )
            presentOnboardingWindow()
        }
    }

    /// Reopens the initial onboarding card from the Help menu.
    func openManualInitial() {
        activePrompt = .initial
        isPreview = false
        Self.logger.notice("manual onboarding open requested from Help menu")
        presentOnboardingWindow()
    }

    /// Persists initial onboarding completion when applicable.
    /// Never persists during preview mode or for `.shareFullShelf`.
    func completeInitialIfNeeded(reason: String, storage: OnboardingStorage = .shared) {
        guard activePrompt == .initial else {
            Self.logger.notice(
                "onboarding dismiss: prompt=\(self.activePrompt.logDescription, privacy: .public) reason=\(reason, privacy: .public) persisted=false (non-initial prompt)"
            )
            return
        }
        guard !isPreview else {
            Self.logger.notice(
                "onboarding dismiss: prompt=initial reason=\(reason, privacy: .public) persisted=false (preview mode)"
            )
            return
        }
        storage.markInitialCompleted(isPreview: false)
        Self.logger.notice(
            "onboarding dismiss: prompt=initial reason=\(reason, privacy: .public) persisted=true"
        )
    }

    /// Triggers Sleeves' real `shareShelf()` action for the target full shelf.
    func triggerShareShelf(for shelfID: String?) {
        Self.logger.notice(
            "share CTA clicked: targetShelf=\(shelfID ?? "nil", privacy: .public) isPreview=\(self.isPreview, privacy: .public)"
        )
        if isPreview {
            Self.logger.notice("share CTA in preview mode: dismissed cleanly without mutating UserDefaults")
            return
        }

        let targetID = shelfID ?? ShelfManager.shared.primaryShelfID
        if let action = shareShelfActions[targetID] {
            Self.logger.notice("invoking shareShelf() on shelf=\(targetID, privacy: .public)")
            DispatchQueue.main.async {
                action()
            }
        } else if let fallback = shareShelfActions.first {
            Self.logger.notice(
                "target shelf=\(targetID, privacy: .public) share action unavailable; falling back to shelf=\(fallback.key, privacy: .public)"
            )
            DispatchQueue.main.async {
                fallback.value()
            }
        } else {
            Self.logger.error("share CTA failed: no registered shareShelf() action available")
        }
    }

    private func presentOnboardingWindow() {
        if let openOnboardingWindow {
            openOnboardingWindow()
        } else {
            Self.logger.error("openOnboardingWindow action not installed")
        }
    }
}

// MARK: - Editorial Palette

private enum LinerNotesPalette {
    static let paperBase = Color(red: 0.964, green: 0.944, blue: 0.904)
    static let plateFill = Color(red: 0.930, green: 0.900, blue: 0.848)
    static let inkPrimary = Color(red: 0.165, green: 0.125, blue: 0.095)
    static let inkSecondary = Color(red: 0.415, green: 0.345, blue: 0.285)
    static let accentRust = Color(red: 0.725, green: 0.295, blue: 0.185)
    static let rule = Color(red: 0.165, green: 0.125, blue: 0.095).opacity(0.14)
    static let darkWalnut = Color(red: 0.24, green: 0.16, blue: 0.11)
}

// MARK: - Main Onboarding View (Just-in-Time + Liner Notes Aesthetic)

/// Compact just-in-time onboarding window content (520x400pt fixed).
struct OnboardingView: View {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves",
        category: "Onboarding"
    )

    private static let cardWidth: CGFloat = 520
    private static let cardHeight: CGFloat = 400

    @ObservedObject private var coordinator = OnboardingCoordinator.shared
    @Environment(\.dismiss) private var dismiss

    @State private var didDismissExplicitly = false

    var body: some View {
        Group {
            switch coordinator.activePrompt {
            case .initial:
                initialPromptContent
            case .shareFullShelf(let shelfID):
                shareFullShelfContent(shelfID: shelfID)
            }
        }
        // Keep the fixed content frame WITHOUT .ignoresSafeArea() so macOS
        // .hiddenTitleBar does not introduce a 32pt empty gap at the bottom.
        .frame(width: Self.cardWidth, height: Self.cardHeight)
        .background(paperBackground.ignoresSafeArea())
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LinerNotesPalette.rule, lineWidth: 1)
                .padding(8)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
        .background(OnboardingWindowConfigurator())
        .onAppear {
            didDismissExplicitly = false
            Self.logger.notice(
                "onboarding view appeared: prompt=\(coordinator.activePrompt.logDescription, privacy: .public) isPreview=\(coordinator.isPreview, privacy: .public)"
            )
        }
        .onDisappear {
            let prompt = coordinator.activePrompt
            let preview = coordinator.isPreview
            Self.logger.notice(
                "onboarding view disappeared: prompt=\(prompt.logDescription, privacy: .public) isPreview=\(preview, privacy: .public) didDismissExplicitly=\(self.didDismissExplicitly, privacy: .public)"
            )
            if !didDismissExplicitly && !preview && prompt == .initial {
                coordinator.completeInitialIfNeeded(reason: "window_closed")
            }
            didDismissExplicitly = false
        }
    }

    // MARK: - Paper Background & Shared Chrome

    private var paperBackground: some View {
        ZStack {
            LinerNotesPalette.paperBase
            Image("paper-laid")
                .resizable(resizingMode: .tile)
                .opacity(0.32)
                .blendMode(.multiply)
            Image("paper-kraft")
                .resizable(resizingMode: .tile)
                .opacity(0.08)
                .blendMode(.multiply)
            RadialGradient(
                colors: [
                    Color.clear,
                    LinerNotesPalette.inkPrimary.opacity(0.05),
                ],
                center: .center,
                startRadius: 170,
                endRadius: 340
            )
        }
        .ignoresSafeArea()
    }

    private func headerBar(tag: String) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "opticaldisc.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(LinerNotesPalette.accentRust)
                Text("SLEEVES · LINER NOTES")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .tracking(1.3)
                    .foregroundStyle(LinerNotesPalette.inkSecondary)
            }

            Spacer()

            Text(tag)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .tracking(1.1)
                .foregroundStyle(LinerNotesPalette.inkSecondary)
        }
        .padding(.horizontal, 24)
        .padding(.top, 2)
        .padding(.bottom, 10)
    }

    private var horizontalRule: some View {
        Rectangle()
            .fill(LinerNotesPalette.rule)
            .frame(height: 1)
            .padding(.horizontal, 24)
    }

    private func stagePlate<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LinerNotesPalette.plateFill)
                .overlay(
                    Image("paper-kraft")
                        .resizable(resizingMode: .tile)
                        .opacity(0.14)
                        .blendMode(.multiply)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(LinerNotesPalette.rule, lineWidth: 1)
                )

            content()
        }
        .frame(height: 184)
        .padding(.horizontal, 24)
        .padding(.top, 14)
    }

    // MARK: - Initial Prompt ("Drop & Play")

    private var initialPromptContent: some View {
        VStack(spacing: 0) {
            headerBar(tag: "WELCOME")

            horizontalRule

            stagePlate {
                DropAndPlayStage()
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("Drop & Play")
                    .font(.system(size: 22, weight: .bold, design: .serif))
                    .foregroundStyle(LinerNotesPalette.inkPrimary)

                VStack(alignment: .leading, spacing: 5) {
                    bulletRow("Drag & drop albums or playlists from Apple Music or Spotify onto the shelf.")
                    bulletRow("Click any sleeve to play or pause your music instantly.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 26)
            .padding(.top, 14)

            Spacer(minLength: 8)

            horizontalRule

            HStack {
                Button("Dismiss") {
                    dismissInitial(reason: "escape_key")
                }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)

                Spacer()

                Button {
                    dismissInitial(reason: "get_started_button")
                } label: {
                    Text("Get Started")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(LinerNotesPalette.paperBase)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 7.5)
                        .background(
                            Capsule()
                                .fill(LinerNotesPalette.inkPrimary)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
    }

    private func bulletRow(_ key: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle()
                .fill(LinerNotesPalette.accentRust)
                .frame(width: 4.5, height: 4.5)
                .offset(y: -1)
            Text(key)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(LinerNotesPalette.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func dismissInitial(reason: String) {
        didDismissExplicitly = true
        coordinator.completeInitialIfNeeded(reason: reason)
        dismiss()
    }

    // MARK: - Collection Share Prompt ("Love Your Shelf")

    private func shareFullShelfContent(shelfID: String?) -> some View {
        VStack(spacing: 0) {
            headerBar(tag: "COLLECTION")

            horizontalRule

            stagePlate {
                FullShelfShareStage()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Love Your Shelf")
                    .font(.system(size: 22, weight: .bold, design: .serif))
                    .foregroundStyle(LinerNotesPalette.inkPrimary)

                Text("Share a snapshot of your collection on social media.")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(LinerNotesPalette.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 26)
            .padding(.top, 16)

            Spacer(minLength: 8)

            horizontalRule

            HStack(spacing: 10) {
                Spacer()

                Button {
                    didDismissExplicitly = true
                    Self.logger.notice(
                        "share prompt dismissed via Not Now: shelf=\(shelfID ?? "nil", privacy: .public) isPreview=\(coordinator.isPreview, privacy: .public)"
                    )
                    dismiss()
                } label: {
                    Text("Not Now")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(LinerNotesPalette.inkPrimary)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 7)
                        .background(
                            Capsule()
                                .strokeBorder(LinerNotesPalette.rule, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .keyboardShortcut(.cancelAction)

                Button {
                    didDismissExplicitly = true
                    dismiss()
                    coordinator.triggerShareShelf(for: shelfID)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Share Shelf")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(LinerNotesPalette.paperBase)
                    .padding(.horizontal, 17)
                    .padding(.vertical, 7.5)
                    .background(
                        Capsule()
                            .fill(LinerNotesPalette.inkPrimary)
                    )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
    }
}

// MARK: - Initial Stage: Drop & Play

private struct DropAndPlayStage: View {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves",
        category: "Onboarding"
    )

    @State private var hasDropped = false
    @State private var isPlaying = true

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                sourcePill(icon: "music.note", title: "Apple Music")
                sourcePill(icon: "waveform", title: "Spotify")
                Spacer()
                Text(isPlaying ? "NOW SPINNING" : "CLICK TO PLAY")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(isPlaying ? LinerNotesPalette.accentRust : LinerNotesPalette.inkSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            Spacer(minLength: 0)

            ZStack(alignment: .bottom) {
                // Miniature walnut ledge
                walnutBar(width: 400, height: 14)

                HStack(alignment: .bottom, spacing: 24) {
                    MiniSleeveArt(
                        palette: [Color(red: 0.20, green: 0.31, blue: 0.38), Color(red: 0.11, green: 0.18, blue: 0.24)],
                        accent: Color(red: 0.87, green: 0.72, blue: 0.44),
                        title: "BLUE HOUR",
                        motif: .rings
                    )
                    .frame(width: 80, height: 80)
                    .opacity(0.92)

                    // Featured interactive sleeve that drops onto the shelf and toggles playback
                    Button {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                            isPlaying.toggle()
                        }
                        Self.logger.notice("interactive play demo toggled: isPlaying=\(self.isPlaying, privacy: .public)")
                    } label: {
                        ZStack(alignment: .trailing) {
                            // Vinyl record peeking out when playing
                            Circle()
                                .fill(
                                    RadialGradient(
                                        colors: [
                                            Color(red: 0.13, green: 0.12, blue: 0.12),
                                            Color(red: 0.06, green: 0.06, blue: 0.06),
                                            Color(red: 0.16, green: 0.15, blue: 0.15),
                                        ],
                                        center: .center,
                                        startRadius: 8,
                                        endRadius: 40
                                    )
                                )
                                .overlay(
                                    Circle()
                                        .fill(LinerNotesPalette.accentRust)
                                        .frame(width: 22, height: 22)
                                        .overlay(Circle().fill(LinerNotesPalette.paperBase).frame(width: 4.5, height: 4.5))
                                )
                                .frame(width: 78, height: 78)
                                .offset(x: isPlaying ? 23 : 7)

                            ZStack {
                                MiniSleeveArt(
                                    palette: [Color(red: 0.76, green: 0.34, blue: 0.22), Color(red: 0.45, green: 0.17, blue: 0.12)],
                                    accent: Color(red: 0.96, green: 0.88, blue: 0.72),
                                    title: "SIDE A",
                                    motif: .sunburst
                                )
                                .frame(width: 88, height: 88)

                                // Play / Pause medallion
                                Circle()
                                    .fill(LinerNotesPalette.inkPrimary.opacity(0.76))
                                    .frame(width: 28, height: 28)
                                    .overlay(
                                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                            .font(.system(size: 10.5, weight: .bold))
                                            .foregroundStyle(LinerNotesPalette.paperBase)
                                            .offset(x: isPlaying ? 0 : 1)
                                    )
                            }
                        }
                        .offset(y: hasDropped ? 0 : -22)
                        .scaleEffect(hasDropped ? 1.0 : 1.05)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("Click to try playing and pausing")

                    MiniSleeveArt(
                        palette: [Color(red: 0.25, green: 0.36, blue: 0.26), Color(red: 0.14, green: 0.22, blue: 0.16)],
                        accent: Color(red: 0.90, green: 0.83, blue: 0.68),
                        title: "FERN",
                        motif: .bars
                    )
                    .frame(width: 80, height: 80)
                    .opacity(0.92)
                }
                .padding(.bottom, 12)
            }
            .padding(.bottom, 13)
        }
        .onAppear {
            hasDropped = false
            withAnimation(.spring(response: 0.55, dampingFraction: 0.76).delay(0.12)) {
                hasDropped = true
            }
        }
    }

    private func sourcePill(icon: String, title: LocalizedStringKey) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(LinerNotesPalette.accentRust)
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(LinerNotesPalette.inkPrimary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            Capsule()
                .fill(LinerNotesPalette.paperBase.opacity(0.85))
                .overlay(Capsule().strokeBorder(LinerNotesPalette.rule, lineWidth: 1))
        )
    }
}

// MARK: - Full-Shelf Share Stage

private struct FullShelfShareStage: View {

    var body: some View {
        ZStack {
            // Polaroid-like framed analog share card resting on warm paper
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(LinerNotesPalette.paperBase)
                .shadow(color: .black.opacity(0.11), radius: 7, y: 3)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(LinerNotesPalette.rule, lineWidth: 1)
                )

            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("READY TO SHARE")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .tracking(0.9)
                        .foregroundStyle(LinerNotesPalette.accentRust)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill(LinerNotesPalette.accentRust.opacity(0.09))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(LinerNotesPalette.accentRust.opacity(0.32), lineWidth: 0.8)
                                )
                        )

                    Spacer()

                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(LinerNotesPalette.accentRust)
                }

                Spacer(minLength: 6)

                // 4 full sleeves lined up across a miniature walnut ledge
                ZStack(alignment: .bottom) {
                    walnutBar(width: 296, height: 10)

                    HStack(spacing: 11) {
                        MiniSleeveArt(
                            palette: [Color(red: 0.76, green: 0.34, blue: 0.22), Color(red: 0.45, green: 0.17, blue: 0.12)],
                            accent: Color(red: 0.96, green: 0.88, blue: 0.72),
                            title: "SIDE A",
                            motif: .sunburst
                        )
                        .frame(width: 58, height: 58)

                        MiniSleeveArt(
                            palette: [Color(red: 0.20, green: 0.31, blue: 0.38), Color(red: 0.11, green: 0.18, blue: 0.24)],
                            accent: Color(red: 0.87, green: 0.72, blue: 0.44),
                            title: "BLUE",
                            motif: .rings
                        )
                        .frame(width: 58, height: 58)

                        MiniSleeveArt(
                            palette: [Color(red: 0.78, green: 0.58, blue: 0.26), Color(red: 0.52, green: 0.35, blue: 0.15)],
                            accent: Color(red: 0.98, green: 0.93, blue: 0.80),
                            title: "GOLD",
                            motif: .bars
                        )
                        .frame(width: 58, height: 58)

                        MiniSleeveArt(
                            palette: [Color(red: 0.25, green: 0.36, blue: 0.26), Color(red: 0.14, green: 0.22, blue: 0.16)],
                            accent: Color(red: 0.90, green: 0.83, blue: 0.68),
                            title: "FERN",
                            motif: .rings
                        )
                        .frame(width: 58, height: 58)
                    }
                    .padding(.bottom, 8)
                }

                Spacer(minLength: 8)

                // Matte bottom-right watermark with bundled AppIconDefault + Sleeves wordmark
                HStack(spacing: 4.5) {
                    Spacer()
                    watermarkAppIcon
                    Text(verbatim: "Sleeves")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(LinerNotesPalette.inkSecondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 10)
        }
        .frame(width: 332, height: 146)
    }

    private var watermarkAppIcon: some View {
        Group {
            if let nsImage = NSImage(named: AppIconManager.AppIconPreset.default.assetName) {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(LinerNotesPalette.inkSecondary)
            }
        }
        .frame(width: 14, height: 14)
        .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
    }
}

// MARK: - Shared Miniature Visual Helpers

private func walnutBar(width: CGFloat, height: CGFloat) -> some View {
    Image("wood-walnut")
        .resizable()
        .aspectRatio(contentMode: .fill)
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 2.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.24), radius: 4, y: 2.5)
}

private struct MiniSleeveArt: View {

    enum Motif {
        case sunburst
        case rings
        case bars
    }

    let palette: [Color]
    let accent: Color
    let title: String
    let motif: Motif

    var body: some View {
        ZStack {
            LinearGradient(
                colors: palette,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            switch motif {
            case .sunburst:
                Circle()
                    .fill(accent.opacity(0.88))
                    .frame(width: 30, height: 30)
                    .offset(y: -4)
                Rectangle()
                    .fill(palette.last?.opacity(0.65) ?? .black)
                    .frame(height: 18)
                    .offset(y: 22)
            case .rings:
                Circle()
                    .strokeBorder(accent.opacity(0.8), lineWidth: 2.2)
                    .frame(width: 36, height: 36)
                Circle()
                    .strokeBorder(accent.opacity(0.45), lineWidth: 1.4)
                    .frame(width: 20, height: 20)
            case .bars:
                HStack(spacing: 3.5) {
                    RoundedRectangle(cornerRadius: 1).fill(accent.opacity(0.85)).frame(width: 6, height: 28)
                    RoundedRectangle(cornerRadius: 1).fill(accent.opacity(0.55)).frame(width: 6, height: 20)
                    RoundedRectangle(cornerRadius: 1).fill(accent.opacity(0.85)).frame(width: 6, height: 34)
                }
            }

            VStack {
                Spacer()
                Text(title)
                    .font(.system(size: 7, weight: .bold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(accent.opacity(0.95))
                    .padding(.bottom, 4.5)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6)
        )
        .shadow(color: .black.opacity(0.22), radius: 4, y: 2.5)
    }
}

// MARK: - Window Configurator

/// Configures the onboarding NSWindow for borderless Liner Notes presentation.
private struct OnboardingWindowConfigurator: NSViewRepresentable {

    final class HelperView: NSView {
        private var didConfigure = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !didConfigure else { return }
            didConfigure = true
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = true
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.center()
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
    }

    func makeNSView(context: Context) -> HelperView {
        HelperView()
    }

    func updateNSView(_ nsView: HelperView, context: Context) {}
}
