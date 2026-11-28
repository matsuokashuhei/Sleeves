//
//  OnboardingView.swift
//  Sleeves
//

import AppKit
import SwiftUI
import os

/// オンボーディング画面の表示状態と起動時自動表示を調整するコーディネーター。
@MainActor
final class OnboardingCoordinator: ObservableObject {

    static let shared = OnboardingCoordinator()

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Onboarding")

    @Published var state = OnboardingState(step: .dropAndPlay, isPreview: false)

    /// ShelfView が環境の openWindow(id: "onboarding") を退避するクロージャ
    var openOnboardingWindow: (() -> Void)?

    private var hasHandledLaunch = false
    private var didDismissExplicitly = false
    private let storage = OnboardingStorage()

    private init() {}

    /// 起動時に1回だけ呼び出し、ポリシーに従ってオンボーディングを開く
    func handleLaunchIfNeeded(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        openWindow: @escaping () -> Void
    ) {
        guard !hasHandledLaunch else { return }
        hasHandledLaunch = true

        let hasCompleted = storage.hasCompleted
        let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: arguments,
            hasCompleted: hasCompleted
        )
        Self.logger.notice("launch policy evaluated: mode=\(String(describing: mode), privacy: .public) hasCompleted=\(hasCompleted, privacy: .public)")

        guard mode.shouldPresent else { return }
        state = OnboardingState(mode: mode)

        // プライマリシェルフの初期表示後に前面へ出す
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            Self.logger.notice("auto-presenting onboarding window: step=\(self.state.currentStep.rawValue, privacy: .public) preview=\(self.state.isPreview, privacy: .public)")
            openWindow()
        }
    }

    /// メニュー「Welcome to Sleeves…」から手動で開く
    func openManually() {
        Self.logger.notice("manual open requested from menu")
        state = OnboardingState(step: .dropAndPlay, isPreview: false)
        if let openOnboardingWindow {
            openOnboardingWindow()
        } else {
            Self.logger.error("manual open failed: openOnboardingWindow action not installed")
        }
    }

    func goBack() {
        let from = state.currentStep
        guard state.goBack() else { return }
        Self.logger.notice("step changed (back): \(from.rawValue, privacy: .public) -> \(self.state.currentStep.rawValue, privacy: .public)")
    }

    func advanceOrComplete(dismiss: () -> Void) {
        let from = state.currentStep
        if state.advance() {
            Self.logger.notice("step changed (next): \(from.rawValue, privacy: .public) -> \(self.state.currentStep.rawValue, privacy: .public)")
        } else {
            complete(dismiss: dismiss)
        }
    }

    func jump(to step: OnboardingStep) {
        let from = state.currentStep
        guard from != step else { return }
        state.jump(to: step)
        Self.logger.notice("step changed (dot): \(from.rawValue, privacy: .public) -> \(step.rawValue, privacy: .public)")
    }

    func skip(dismiss: () -> Void) {
        didDismissExplicitly = true
        Self.logger.notice("onboarding skipped at step=\(self.state.currentStep.rawValue, privacy: .public) preview=\(self.state.isPreview, privacy: .public)")
        state.persistCompletionIfNeeded(to: storage)
        dismiss()
    }

    func complete(dismiss: () -> Void) {
        didDismissExplicitly = true
        Self.logger.notice("onboarding completed preview=\(self.state.isPreview, privacy: .public)")
        state.persistCompletionIfNeeded(to: storage)
        dismiss()
    }

    func handleWindowAppear() {
        didDismissExplicitly = false
    }

    /// ⌘W やウィンドウクローズによる終了時にも完了状態を永続化しログを残す
    func handleWindowDisappear() {
        defer { didDismissExplicitly = false }
        guard !didDismissExplicitly else { return }
        Self.logger.notice("onboarding dismissed via window close at step=\(self.state.currentStep.rawValue, privacy: .public) preview=\(self.state.isPreview, privacy: .public)")
        state.persistCompletionIfNeeded(to: storage)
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

// MARK: - Main Onboarding View (Pattern A: "Liner Notes")

struct OnboardingView: View {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Onboarding")

    @ObservedObject private var coordinator = OnboardingCoordinator.shared
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isKeyFocused: Bool

    var body: some View {
        ZStack {
            paperBackground

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, 24)
                    .padding(.top, 16)
                    .padding(.bottom, 10)

                Rectangle()
                    .fill(LinerNotesPalette.rule)
                    .frame(height: 1)
                    .padding(.horizontal, 24)

                stageContainer
                    .padding(.horizontal, 24)
                    .padding(.top, 14)

                copySection
                    .padding(.horizontal, 26)
                    .padding(.top, 14)

                Spacer(minLength: 8)

                Rectangle()
                    .fill(LinerNotesPalette.rule)
                    .frame(height: 1)
                    .padding(.horizontal, 24)

                footerBar
                    .padding(.horizontal, 24)
                    .padding(.vertical, 13)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(LinerNotesPalette.rule, lineWidth: 1)
                    .padding(6)
                    .allowsHitTesting(false)
            )
        }
        .frame(width: 540, height: 430)
        .ignoresSafeArea()
        .background(OnboardingWindowConfigurator())
        .focusable()
        .focusEffectDisabled()
        .focused($isKeyFocused)
        .onAppear {
            coordinator.handleWindowAppear()
            Self.logger.notice("onboarding view appeared: step=\(self.coordinator.state.currentStep.rawValue, privacy: .public) preview=\(self.coordinator.state.isPreview, privacy: .public)")
            isKeyFocused = true
        }
        .onDisappear {
            coordinator.handleWindowDisappear()
        }
        .onKeyPress(.leftArrow) {
            coordinator.goBack()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            if !coordinator.state.currentStep.isLast {
                coordinator.advanceOrComplete { dismiss() }
            }
            return .handled
        }
        .onKeyPress(.return) {
            coordinator.advanceOrComplete { dismiss() }
            return .handled
        }
        .onKeyPress(.escape) {
            coordinator.skip { dismiss() }
            return .handled
        }
    }

    // MARK: - Paper Background

    private var paperBackground: some View {
        ZStack {
            LinerNotesPalette.paperBase
            Image("paper-laid")
                .resizable(resizingMode: .tile)
                .opacity(0.32)
                .blendMode(.multiply)
            RadialGradient(
                colors: [
                    Color.clear,
                    LinerNotesPalette.inkPrimary.opacity(0.05),
                ],
                center: .center,
                startRadius: 180,
                endRadius: 360
            )
        }
        .ignoresSafeArea()
    }

    // MARK: - Header

    private var headerBar: some View {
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

            Text("\(coordinator.state.currentStep.stepNumber) / \(OnboardingStep.totalCount)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(LinerNotesPalette.inkSecondary)
                .padding(.trailing, 6)

            Button {
                coordinator.skip { dismiss() }
            } label: {
                Text("Skip")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LinerNotesPalette.inkSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Interactive Visual Stage

    private var stageContainer: some View {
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

            Group {
                switch coordinator.state.currentStep {
                case .dropAndPlay:
                    DropAndPlayStage()
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                case .makeItYours:
                    MakeItYoursStage()
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                case .shareAndStyle:
                    ShareAndStyleStage()
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                }
            }
            .animation(.easeInOut(duration: 0.24), value: coordinator.state.currentStep)
        }
        .frame(height: 194)
    }

    // MARK: - Editorial Copy

    private var copySection: some View {
        let step = coordinator.state.currentStep
        return VStack(alignment: .leading, spacing: 6) {
            Text(stepTitle(for: step))
                .font(.system(size: 22, weight: .semibold, design: .serif))
                .foregroundStyle(LinerNotesPalette.inkPrimary)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(stepBullets(for: step).enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Circle()
                            .fill(LinerNotesPalette.accentRust)
                            .frame(width: 4.5, height: 4.5)
                            .offset(y: -1)
                        Text(line)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(LinerNotesPalette.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stepTitle(for step: OnboardingStep) -> LocalizedStringKey {
        switch step {
        case .dropAndPlay: "Drop & Play"
        case .makeItYours: "Make It Yours"
        case .shareAndStyle: "Share & Style"
        }
    }

    private func stepBullets(for step: OnboardingStep) -> [LocalizedStringKey] {
        switch step {
        case .dropAndPlay:
            return [
                "Drag & drop albums or playlists from Apple Music or Spotify onto the shelf.",
                "Click any sleeve to play or pause your music instantly.",
            ]
        case .makeItYours:
            return [
                "Adjust shelf count, size, and style — Store Shelf, Wood Ledges, or Record Rack.",
                "Drag records directly on the shelf to reorder your collection anytime.",
            ]
        case .shareAndStyle:
            return [
                "Share a framed snapshot of your record shelf to social media.",
                "Customize the app icon freely with built-in sleeves or your own image.",
            ]
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            if !coordinator.state.currentStep.isFirst {
                Button {
                    coordinator.goBack()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Back")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(LinerNotesPalette.inkPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .strokeBorder(LinerNotesPalette.rule, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Color.clear.frame(width: 72, height: 28)
            }

            Spacer()

            HStack(spacing: 7) {
                ForEach(OnboardingStep.allCases) { step in
                    let isSelected = step == coordinator.state.currentStep
                    Button {
                        coordinator.jump(to: step)
                    } label: {
                        Capsule()
                            .fill(isSelected ? LinerNotesPalette.accentRust : LinerNotesPalette.inkPrimary.opacity(0.22))
                            .frame(width: isSelected ? 20 : 6.5, height: 6.5)
                            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: coordinator.state.currentStep)
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer()

            Button {
                coordinator.advanceOrComplete { dismiss() }
            } label: {
                HStack(spacing: 5) {
                    Text(coordinator.state.currentStep.isLast ? "Start Listening" : "Next")
                        .font(.system(size: 12.5, weight: .semibold))
                    Image(systemName: coordinator.state.currentStep.isLast ? "play.fill" : "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                }
                .foregroundStyle(LinerNotesPalette.paperBase)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(coordinator.state.currentStep.isLast ? LinerNotesPalette.accentRust : LinerNotesPalette.inkPrimary)
                )
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Step 1 Stage: Drop & Play

private struct DropAndPlayStage: View {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Onboarding")

    @State private var hasDropped = false
    @State private var isPlaying = true

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                sourcePill(icon: "music.note", title: "Apple Music")
                sourcePill(icon: "waveform", title: "Spotify")
                Spacer()
                Text(isPlaying ? "NOW SPINNING" : "PAUSED")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(isPlaying ? LinerNotesPalette.accentRust : LinerNotesPalette.inkSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            Spacer(minLength: 0)

            ZStack(alignment: .bottom) {
                // Miniature walnut ledge
                walnutBar(width: 420, height: 14)

                HStack(alignment: .bottom, spacing: 26) {
                    MiniSleeveArt(
                        palette: [Color(red: 0.20, green: 0.31, blue: 0.38), Color(red: 0.11, green: 0.18, blue: 0.24)],
                        accent: Color(red: 0.87, green: 0.72, blue: 0.44),
                        title: "BLUE HOUR",
                        motif: .rings
                    )
                    .frame(width: 84, height: 84)
                    .opacity(0.92)

                    // Featured interactive sleeve that drops onto the shelf and toggles playback
                    Button {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                            isPlaying.toggle()
                        }
                        Self.logger.notice("onboarding step1 preview playback toggled: isPlaying=\(self.isPlaying, privacy: .public)")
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
                                        endRadius: 42
                                    )
                                )
                                .overlay(
                                    Circle()
                                        .fill(LinerNotesPalette.accentRust)
                                        .frame(width: 24, height: 24)
                                        .overlay(Circle().fill(LinerNotesPalette.paperBase).frame(width: 5, height: 5))
                                )
                                .frame(width: 82, height: 82)
                                .offset(x: isPlaying ? 24 : 8)

                            ZStack {
                                MiniSleeveArt(
                                    palette: [Color(red: 0.76, green: 0.34, blue: 0.22), Color(red: 0.45, green: 0.17, blue: 0.12)],
                                    accent: Color(red: 0.96, green: 0.88, blue: 0.72),
                                    title: "SIDE A",
                                    motif: .sunburst
                                )
                                .frame(width: 92, height: 92)

                                // Play / Pause medallion
                                Circle()
                                    .fill(LinerNotesPalette.inkPrimary.opacity(0.76))
                                    .frame(width: 30, height: 30)
                                    .overlay(
                                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundStyle(LinerNotesPalette.paperBase)
                                            .offset(x: isPlaying ? 0 : 1)
                                    )
                            }
                        }
                        .offset(y: hasDropped ? 0 : -24)
                        .scaleEffect(hasDropped ? 1.0 : 1.05)
                    }
                    .buttonStyle(.plain)

                    MiniSleeveArt(
                        palette: [Color(red: 0.25, green: 0.36, blue: 0.26), Color(red: 0.14, green: 0.22, blue: 0.16)],
                        accent: Color(red: 0.90, green: 0.83, blue: 0.68),
                        title: "FERN",
                        motif: .bars
                    )
                    .frame(width: 84, height: 84)
                    .opacity(0.92)
                }
                .padding(.bottom, 12)
            }
            .padding(.bottom, 14)
        }
        .onAppear {
            hasDropped = false
            withAnimation(.spring(response: 0.55, dampingFraction: 0.76).delay(0.12)) {
                hasDropped = true
            }
        }
    }

    private func sourcePill(icon: String, title: String) -> some View {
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

// MARK: - Step 2 Stage: Make It Yours

private struct MakeItYoursStage: View {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Onboarding")

    enum DemoShelfStyle: String, CaseIterable, Identifiable {
        case store
        case ledge
        case rack

        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .store: "Store Shelf"
            case .ledge: "Wood Ledges"
            case .rack: "Record Rack"
            }
        }
    }

    struct DemoSleeve: Identifiable, Equatable {
        let id: String
        let title: String
        let palette: [Color]
        let accent: Color
        let motif: MiniSleeveArt.Motif
    }

    @State private var style: DemoShelfStyle = .store
    @State private var sleeves: [DemoSleeve] = [
        DemoSleeve(
            id: "a",
            title: "VELVET",
            palette: [Color(red: 0.67, green: 0.27, blue: 0.20), Color(red: 0.38, green: 0.14, blue: 0.11)],
            accent: Color(red: 0.96, green: 0.87, blue: 0.72),
            motif: .sunburst
        ),
        DemoSleeve(
            id: "b",
            title: "HARBOR",
            palette: [Color(red: 0.19, green: 0.34, blue: 0.42), Color(red: 0.10, green: 0.19, blue: 0.25)],
            accent: Color(red: 0.88, green: 0.77, blue: 0.56),
            motif: .rings
        ),
        DemoSleeve(
            id: "c",
            title: "MOSS",
            palette: [Color(red: 0.29, green: 0.39, blue: 0.26), Color(red: 0.17, green: 0.24, blue: 0.16)],
            accent: Color(red: 0.92, green: 0.85, blue: 0.68),
            motif: .bars
        ),
    ]

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                ForEach(DemoShelfStyle.allCases) { item in
                    let selected = style == item
                    Button {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                            style = item
                        }
                        Self.logger.notice("onboarding step2 style switched: \(item.rawValue, privacy: .public)")
                    } label: {
                        Text(item.title)
                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? LinerNotesPalette.paperBase : LinerNotesPalette.inkPrimary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(selected ? LinerNotesPalette.inkPrimary : LinerNotesPalette.paperBase.opacity(0.85))
                                    .overlay(Capsule().strokeBorder(LinerNotesPalette.rule, lineWidth: selected ? 0 : 1))
                            )
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
                        if let first = sleeves.first {
                            sleeves.removeFirst()
                            sleeves.append(first)
                        }
                    }
                    Self.logger.notice("onboarding step2 reorder preview triggered: order=\(self.sleeves.map(\.id).joined(separator: ","), privacy: .public)")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("Reorder")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(LinerNotesPalette.accentRust)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(LinerNotesPalette.paperBase.opacity(0.9))
                            .overlay(Capsule().strokeBorder(LinerNotesPalette.accentRust.opacity(0.35), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            Spacer(minLength: 0)

            shelfPreview

            Text("Multiple shelves · Adjustable size")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(LinerNotesPalette.inkSecondary)
                .padding(.bottom, 10)
        }
    }

    @ViewBuilder
    private var shelfPreview: some View {
        switch style {
        case .store:
            // Store Shelf: walnut cubby frame with vertical dividers
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(LinerNotesPalette.darkWalnut.opacity(0.88))
                    .frame(width: 344, height: 104)
                    .shadow(color: .black.opacity(0.16), radius: 5, y: 3)

                HStack(spacing: 8) {
                    ForEach(sleeves) { sleeve in
                        ZStack {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(LinerNotesPalette.paperBase.opacity(0.28))
                                .frame(width: 102, height: 88)
                            MiniSleeveArt(
                                palette: sleeve.palette,
                                accent: sleeve.accent,
                                title: sleeve.title,
                                motif: sleeve.motif
                            )
                            .frame(width: 78, height: 78)
                        }
                    }
                }
            }

        case .ledge:
            // Wood Ledges: continuous walnut shelf rail
            ZStack(alignment: .bottom) {
                walnutBar(width: 364, height: 13)
                HStack(spacing: 22) {
                    ForEach(sleeves) { sleeve in
                        MiniSleeveArt(
                            palette: sleeve.palette,
                            accent: sleeve.accent,
                            title: sleeve.title,
                            motif: sleeve.motif
                        )
                        .frame(width: 82, height: 82)
                    }
                }
                .padding(.bottom, 11)
            }
            .frame(height: 104, alignment: .bottom)

        case .rack:
            // Record Rack: slightly leaned sleeves resting inside a dark plinth rail
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(LinerNotesPalette.darkWalnut)
                    .frame(width: 356, height: 20)
                    .shadow(color: .black.opacity(0.22), radius: 5, y: 3)

                HStack(spacing: 20) {
                    ForEach(sleeves) { sleeve in
                        MiniSleeveArt(
                            palette: sleeve.palette,
                            accent: sleeve.accent,
                            title: sleeve.title,
                            motif: sleeve.motif
                        )
                        .frame(width: 80, height: 80)
                        .rotation3DEffect(.degrees(10), axis: (x: 1, y: 0, z: 0), perspective: 0.45)
                    }
                }
                .padding(.bottom, 12)

                // Front retaining lip
                walnutBar(width: 356, height: 7)
                    .padding(.bottom, 1)
            }
            .frame(height: 104, alignment: .bottom)
        }
    }
}

// MARK: - Step 3 Stage: Share & Style

private struct ShareAndStyleStage: View {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Onboarding")

    @State private var selectedPreset: AppIconManager.AppIconPreset = .default

    var body: some View {
        HStack(spacing: 14) {
            // Left: Miniature Share Card preview
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LinerNotesPalette.paperBase)
                        .shadow(color: .black.opacity(0.10), radius: 6, y: 3)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(LinerNotesPalette.rule, lineWidth: 1)
                        )

                    VStack(spacing: 8) {
                        HStack {
                            Text("MY SHELF")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .tracking(1.0)
                                .foregroundStyle(LinerNotesPalette.inkSecondary)
                            Spacer()
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(LinerNotesPalette.accentRust)
                        }

                        ZStack(alignment: .bottom) {
                            walnutBar(width: 174, height: 8)
                            HStack(spacing: 8) {
                                MiniSleeveArt(
                                    palette: [Color(red: 0.72, green: 0.30, blue: 0.20), Color(red: 0.42, green: 0.16, blue: 0.12)],
                                    accent: Color(red: 0.96, green: 0.87, blue: 0.72),
                                    title: "A",
                                    motif: .sunburst
                                )
                                .frame(width: 46, height: 46)

                                MiniSleeveArt(
                                    palette: [Color(red: 0.20, green: 0.33, blue: 0.41), Color(red: 0.11, green: 0.19, blue: 0.25)],
                                    accent: Color(red: 0.88, green: 0.77, blue: 0.56),
                                    title: "B",
                                    motif: .rings
                                )
                                .frame(width: 46, height: 46)

                                MiniSleeveArt(
                                    palette: [Color(red: 0.29, green: 0.39, blue: 0.26), Color(red: 0.17, green: 0.24, blue: 0.16)],
                                    accent: Color(red: 0.92, green: 0.85, blue: 0.68),
                                    title: "C",
                                    motif: .bars
                                )
                                .frame(width: 46, height: 46)
                            }
                            .padding(.bottom, 7)
                        }

                        HStack(spacing: 4) {
                            Spacer()
                            Image(selectedPreset.assetName)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 13, height: 13)
                                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                            Text("Sleeves")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(LinerNotesPalette.inkSecondary)
                        }
                    }
                    .padding(11)
                }
                .frame(width: 204, height: 126)

                Text("Share Card")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(LinerNotesPalette.inkSecondary)
            }

            Rectangle()
                .fill(LinerNotesPalette.rule)
                .frame(width: 1, height: 132)

            // Right: Interactive App Icon preset selector
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Image(selectedPreset.assetName)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 58, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .shadow(color: .black.opacity(0.18), radius: 5, y: 3)
                        .id(selectedPreset.assetName)
                        .transition(.scale(scale: 0.92).combined(with: .opacity))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("App Icon")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(LinerNotesPalette.inkSecondary)
                        Text(LocalizedStringKey(selectedPreset.label))
                            .font(.system(size: 15, weight: .semibold, design: .serif))
                            .foregroundStyle(LinerNotesPalette.inkPrimary)
                        Text("Tap to preview")
                            .font(.system(size: 10.5))
                            .foregroundStyle(LinerNotesPalette.inkSecondary)
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 8) {
                    ForEach(AppIconManager.AppIconPreset.allCases) { preset in
                        let isSelected = preset == selectedPreset
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                selectedPreset = preset
                            }
                            Self.logger.notice("onboarding step3 icon preview selected: \(preset.rawValue, privacy: .public)")
                        } label: {
                            Image(preset.assetName)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 34, height: 34)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(
                                            isSelected ? LinerNotesPalette.accentRust : Color.clear,
                                            lineWidth: 2
                                        )
                                )
                                .scaleEffect(isSelected ? 1.07 : 1.0)
                                .shadow(color: .black.opacity(isSelected ? 0.18 : 0.08), radius: 3, y: 1.5)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 18)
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
                    .frame(width: 34, height: 34)
                    .offset(y: -4)
                Rectangle()
                    .fill(palette.last?.opacity(0.65) ?? .black)
                    .frame(height: 22)
                    .offset(y: 26)
            case .rings:
                Circle()
                    .strokeBorder(accent.opacity(0.8), lineWidth: 2.5)
                    .frame(width: 44, height: 44)
                Circle()
                    .strokeBorder(accent.opacity(0.45), lineWidth: 1.5)
                    .frame(width: 24, height: 24)
            case .bars:
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1).fill(accent.opacity(0.85)).frame(width: 7, height: 36)
                    RoundedRectangle(cornerRadius: 1).fill(accent.opacity(0.55)).frame(width: 7, height: 26)
                    RoundedRectangle(cornerRadius: 1).fill(accent.opacity(0.85)).frame(width: 7, height: 42)
                }
            }

            VStack {
                Spacer()
                Text(title)
                    .font(.system(size: 7.5, weight: .bold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(accent.opacity(0.95))
                    .padding(.bottom, 5)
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

private struct OnboardingWindowConfigurator: NSViewRepresentable {

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.center()
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
