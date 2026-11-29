//
//  OnboardingView.swift
//  Sleeves
//
//  Just-in-time onboarding coordinator and compact macOS 26 Liquid Glass UI.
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

/// Compact just-in-time onboarding window content (440x330pt fixed).
struct OnboardingView: View {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves",
        category: "Onboarding"
    )

    private static let cardWidth: CGFloat = 440
    private static let cardHeight: CGFloat = 330

    @ObservedObject private var coordinator = OnboardingCoordinator.shared
    @Environment(\.dismiss) private var dismiss

    @State private var didDismissExplicitly = false
    @State private var isDemoPlaying = false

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
        .background {
            ZStack {
                GlassBackgroundView()
                LinearGradient(
                    colors: [
                        Color(nsColor: .windowBackgroundColor).opacity(0.30),
                        Color(red: 0.96, green: 0.94, blue: 0.89).opacity(0.14)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .ignoresSafeArea()
        }
        .background(OnboardingWindowConfigurator())
        .onAppear {
            didDismissExplicitly = false
            isDemoPlaying = false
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

    // MARK: - Initial Prompt

    private var initialPromptContent: some View {
        VStack(spacing: 0) {
            // Header: bundled AppIconDefault squircle + title + 1-line subtitle
            HStack(spacing: 12) {
                appIconBadge
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Sleeves")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("Two quick gestures to get started.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 16)

            // Two crisp gesture rows
            VStack(spacing: 10) {
                dragDropRow
                clickToPlayRow
            }
            .padding(.horizontal, 22)

            Spacer(minLength: 14)

            // Footer: single primary action + hidden Escape handler
            HStack {
                Button("Dismiss") {
                    dismissInitial(reason: "escape_key")
                }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)

                Spacer()

                Button("Get Started") {
                    dismissInitial(reason: "get_started_button")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
    }

    private var appIconBadge: some View {
        Group {
            if let nsImage = NSImage(named: AppIconManager.AppIconPreset.default.assetName) {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
    }

    private var dragDropRow: some View {
        HStack(spacing: 14) {
            // Mini drop visual
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                Color.primary.opacity(0.18),
                                style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                            )
                    )

                VStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.90, green: 0.45, blue: 0.34),
                                    Color(red: 0.72, green: 0.28, blue: 0.42)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 24, height: 24)
                        .overlay(
                            Circle()
                                .fill(Color.white.opacity(0.28))
                                .frame(width: 8, height: 8)
                        )
                        .shadow(color: .black.opacity(0.16), radius: 2, y: 1)

                    Image(systemName: "arrow.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 4) {
                Text("Drag & Drop Albums")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("Drop albums or playlists onto the shelf.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    sourcePill(
                        title: "Apple Music",
                        systemImage: "music.note",
                        tint: Color(red: 0.95, green: 0.24, blue: 0.36)
                    )
                    sourcePill(
                        title: "Spotify",
                        systemImage: "waveform",
                        tint: Color(red: 0.11, green: 0.73, blue: 0.33)
                    )
                }
                .padding(.top, 1)
            }

            Spacer(minLength: 0)
        }
        .padding(12)
        .background(rowCardBackground)
    }

    private var clickToPlayRow: some View {
        HStack(spacing: 14) {
            // Interactive mini sleeve demo toggle
            Button {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.76)) {
                    isDemoPlaying.toggle()
                }
                Self.logger.notice("interactive play demo toggled: isPlaying=\(self.isDemoPlaying, privacy: .public)")
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: isDemoPlaying
                                    ? [
                                        Color(red: 0.20, green: 0.45, blue: 0.68),
                                        Color(red: 0.13, green: 0.25, blue: 0.46)
                                    ]
                                    : [
                                        Color(red: 0.28, green: 0.36, blue: 0.50),
                                        Color(red: 0.17, green: 0.21, blue: 0.30)
                                    ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    isDemoPlaying ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.22),
                                    lineWidth: isDemoPlaying ? 1.5 : 0.8
                                )
                        )

                    Circle()
                        .fill(.ultraThinMaterial)
                        .frame(width: 26, height: 26)
                        .overlay(
                            Image(systemName: isDemoPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: isDemoPlaying ? 0 : 1)
                        )
                }
                .frame(width: 56, height: 56)
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1.5)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Click to try playing and pausing")

            VStack(alignment: .leading, spacing: 4) {
                Text("Click to Play & Pause")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("Click any sleeve to start or pause playback.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Circle()
                        .fill(isDemoPlaying ? Color.accentColor : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)
                    Text(isDemoPlaying ? "Playing preview — click to pause" : "Try clicking the sleeve")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isDemoPlaying ? Color.accentColor : .secondary)
                }
                .padding(.top, 1)
            }

            Spacer(minLength: 0)
        }
        .padding(12)
        .background(rowCardBackground)
    }

    private func sourcePill(title: LocalizedStringKey, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.88))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private var rowCardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.48))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
    }

    private func dismissInitial(reason: String) {
        didDismissExplicitly = true
        coordinator.completeInitialIfNeeded(reason: reason)
        dismiss()
    }

    // MARK: - Full-Shelf Share Prompt

    private func shareFullShelfContent(shelfID: String?) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)

            // Miniature full-shelf celebration visual
            miniFullShelfVisual
                .padding(.bottom, 18)

            Text("Your Shelf Is Full")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.bottom, 6)

            Text("Share a snapshot of your record wall on social media.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)

            Spacer(minLength: 20)

            HStack(spacing: 10) {
                Spacer()

                Button("Not Now") {
                    didDismissExplicitly = true
                    Self.logger.notice(
                        "share prompt dismissed via Not Now: shelf=\(shelfID ?? "nil", privacy: .public) isPreview=\(coordinator.isPreview, privacy: .public)"
                    )
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)

                Button("Share Shelf") {
                    didDismissExplicitly = true
                    dismiss()
                    coordinator.triggerShareShelf(for: shelfID)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)

                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 22)
        }
    }

    private var miniFullShelfVisual: some View {
        let sleevePalettes: [(Color, Color)] = [
            (Color(red: 0.87, green: 0.44, blue: 0.32), Color(red: 0.62, green: 0.24, blue: 0.26)),
            (Color(red: 0.26, green: 0.56, blue: 0.64), Color(red: 0.16, green: 0.34, blue: 0.46)),
            (Color(red: 0.86, green: 0.69, blue: 0.34), Color(red: 0.68, green: 0.46, blue: 0.22)),
            (Color(red: 0.44, green: 0.40, blue: 0.68), Color(red: 0.26, green: 0.24, blue: 0.48))
        ]

        return ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                HStack(spacing: 7) {
                    ForEach(0..<sleevePalettes.count, id: \.self) { index in
                        let pair = sleevePalettes[index]
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [pair.0, pair.1],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 48, height: 48)
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                            )
                            .shadow(color: .black.opacity(0.20), radius: 3, y: 2)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 8)

                // Tactile shelf ledge bar
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.65, green: 0.48, blue: 0.33),
                                Color(red: 0.49, green: 0.34, blue: 0.22)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 228, height: 8)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
            }
            .fixedSize(horizontal: true, vertical: false)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.55))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
                    )
            )

            // Subtle completion badge
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(
                    Circle()
                        .fill(Color.accentColor)
                        .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
                )
                .offset(x: 7, y: -7)
        }
    }
}

/// Configures the onboarding NSWindow for Liquid Glass transparency and clean chrome.
private struct OnboardingWindowConfigurator: NSViewRepresentable {

    final class HelperView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configure(window)
        }

        func configure(_ window: NSWindow?) {
            guard let window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = true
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

    func updateNSView(_ nsView: HelperView, context: Context) {
        // Avoid recentering on every SwiftUI update; only ensure flags stay consistent.
        guard let window = nsView.window else { return }
        if window.isOpaque {
            window.isOpaque = false
            window.backgroundColor = .clear
        }
    }
}
