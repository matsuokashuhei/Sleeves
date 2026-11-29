//
//  OnboardingView.swift
//  Sleeves
//

import AppKit
import SwiftUI
import os

/// オンボーディングウィンドウの起動判定と状態共有を行うコーディネーター。
@MainActor
final class OnboardingCoordinator: ObservableObject {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Onboarding")

    static let shared = OnboardingCoordinator()

    @Published private(set) var deckState = OnboardingDemoDeckState()

    var activeChapter: OnboardingChapter { deckState.chapter }
    var isPreviewSession: Bool { deckState.isPreview }

    /// メニューコマンド(環境からopenWindowを取れない経路)からウィンドウを開くためのクロージャ。
    var openOnboardingWindow: (() -> Void)?

    private var hasEvaluatedLaunch = false

    private init() {}

    func evaluateLaunchIfNeeded(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        storage: OnboardingStorage = OnboardingStorage(),
        openWindow: @escaping () -> Void
    ) {
        guard !hasEvaluatedLaunch else { return }
        hasEvaluatedLaunch = true

        let mode = OnboardingLaunchPolicy.shouldPresentOnLaunch(
            arguments: arguments,
            hasCompleted: storage.hasCompleted
        )
        Self.logger.notice(
            "launch policy evaluated: shouldPresent=\(mode.shouldPresent, privacy: .public) isPreview=\(mode.isPreview, privacy: .public) chapter=\(mode.initialChapter.rawValue, privacy: .public)"
        )

        guard mode.shouldPresent else { return }

        deckState = OnboardingDemoDeckState(
            chapter: mode.initialChapter,
            isPreview: mode.isPreview
        )

        // プライマリシェルフの初期レイアウト直後に前面へ表示する
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            openWindow()
            NSApp.activate()
        }
    }

    func openFromMenu() {
        Self.logger.notice("onboarding opened from menu command")
        deckState = OnboardingDemoDeckState(chapter: .dropAndPlay, isPreview: false)
        if let openOnboardingWindow {
            openOnboardingWindow()
            NSApp.activate()
        } else {
            Self.logger.error("onboarding menu open failed: openOnboardingWindow not installed")
        }
    }

    @discardableResult
    func selectChapter(_ chapter: OnboardingChapter) -> Bool {
        guard deckState.chapter != chapter else { return false }
        deckState.select(chapter)
        return true
    }

    @discardableResult
    func stepForward() -> Bool {
        deckState.goNext()
    }

    @discardableResult
    func stepBackward() -> Bool {
        deckState.goBack()
    }
}

// MARK: - Listening Room Deck Palette

private enum DeckPalette {
    static let canvasBg = Color(red: 0.075, green: 0.078, blue: 0.090)
    static let railBg = Color(red: 0.098, green: 0.102, blue: 0.118)
    static let stageWell = Color(red: 0.055, green: 0.058, blue: 0.068)
    static let elevated = Color(red: 0.145, green: 0.150, blue: 0.172)
    static let amber = Color(red: 0.910, green: 0.655, blue: 0.305)
    static let amberBright = Color(red: 0.965, green: 0.775, blue: 0.455)
    static let ivory = Color(red: 0.955, green: 0.945, blue: 0.925)
    static let muted = Color(red: 0.615, green: 0.625, blue: 0.665)
    static let hairline = Color.white.opacity(0.085)
}

// MARK: - OnboardingView (Pattern C: Listening Room Deck)

struct OnboardingView: View {

    private static let logger = Logger(subsystem: "com.cacheandbuffer.Sleeves", category: "Onboarding")

    @ObservedObject var coordinator: OnboardingCoordinator
    @Environment(\.dismissWindow) private var dismissWindow
    @FocusState private var isDeckFocused: Bool

    // Chapter 1 state
    @State private var isDemoPlaying = true

    // Chapter 2 state
    @State private var demoStyle: OnboardingDemoShelfStyle = .ledges
    @State private var demoSize: OnboardingDemoSize = .medium
    @State private var demoSleeveOrder: [Int] = [0, 1, 2, 3]
    @State private var shelfCountDemo: Int = min(2, max(1, min(ShelfLimits.current.maxShelfCount, 4)))

    // Chapter 3 state
    @State private var sharePulse = false

    // Chapter 4 state
    @State private var selectedIconPreset: AppIconManager.AppIconPreset = .default
    @State private var iconBounce = false

    @State private var didDismissExplicitly = false

    private let storage = OnboardingStorage()

    private var maxDemoShelves: Int {
        max(1, min(ShelfLimits.current.maxShelfCount, 4))
    }

    var body: some View {
        HStack(spacing: 0) {
            leftRail
                .frame(width: 210)
                .background(DeckPalette.railBg.ignoresSafeArea())

            Rectangle()
                .fill(DeckPalette.hairline)
                .frame(width: 1)
                .ignoresSafeArea()

            rightStage
                .frame(width: 429)
                .background(stageBackground.ignoresSafeArea())
        }
        .frame(width: 640, height: 420)
        .background(DeckWindowConfigurator())
        .preferredColorScheme(.dark)
        .focusable()
        .focusEffectDisabled()
        .focused($isDeckFocused)
        .onKeyPress(.upArrow) {
            stepBackward(trigger: "key-up")
            return .handled
        }
        .onKeyPress(.leftArrow) {
            stepBackward(trigger: "key-left")
            return .handled
        }
        .onKeyPress(.downArrow) {
            stepForward(trigger: "key-down")
            return .handled
        }
        .onKeyPress(.rightArrow) {
            stepForward(trigger: "key-right")
            return .handled
        }
        .onKeyPress(.return) {
            if coordinator.activeChapter.isLast {
                completeOnboarding(trigger: "key-return")
            } else {
                stepForward(trigger: "key-return")
            }
            return .handled
        }
        .onKeyPress(.escape) {
            skipOnboarding(trigger: "key-escape")
            return .handled
        }
        .onAppear {
            didDismissExplicitly = false
            shelfCountDemo = min(shelfCountDemo, maxDemoShelves)
            if !coordinator.isPreviewSession,
               case .preset(let savedPreset) = AppIconManager.saved {
                selectedIconPreset = savedPreset
            } else {
                selectedIconPreset = .sunburst
            }
            isDeckFocused = true
            Self.logger.notice(
                "onboarding appeared: chapter=\(coordinator.activeChapter.rawValue, privacy: .public) isPreview=\(coordinator.isPreviewSession, privacy: .public)"
            )
        }
        .onDisappear {
            guard !didDismissExplicitly else { return }
            Self.logger.notice(
                "onboarding closed via window chrome: chapter=\(coordinator.activeChapter.rawValue, privacy: .public) isPreview=\(coordinator.isPreviewSession, privacy: .public)"
            )
            if !coordinator.isPreviewSession {
                storage.markCompleted()
            }
        }
    }

    // MARK: - Stage Background

    private var stageBackground: some View {
        ZStack {
            DeckPalette.canvasBg
            RadialGradient(
                colors: [
                    DeckPalette.amber.opacity(0.11),
                    Color.clear
                ],
                center: .init(x: 0.52, y: 0.42),
                startRadius: 12,
                endRadius: 230
            )
        }
    }

    // MARK: - Left Rail

    private var leftRail: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Brand header (clears hidden-titlebar traffic lights)
            HStack(spacing: 10) {
                iconImage(named: AppIconManager.AppIconPreset.default.assetName, size: 30, cornerRadius: 7)
                    .shadow(color: .black.opacity(0.45), radius: 5, y: 2)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Sleeves")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(DeckPalette.ivory)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(DeckPalette.amber)
                            .frame(width: 5, height: 5)
                        Text("Listening Room")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(DeckPalette.muted)
                    }
                }
            }
            .padding(.top, 38)
            .padding(.horizontal, 16)
            .padding(.bottom, 18)

            Rectangle()
                .fill(DeckPalette.hairline)
                .frame(height: 1)
                .padding(.horizontal, 14)

            // 4 clickable chapter items
            VStack(spacing: 6) {
                ForEach(OnboardingChapter.allCases) { chapter in
                    chapterRailRow(chapter)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 14)

            Spacer(minLength: 0)

            // Subtle hi-fi step readout
            HStack(spacing: 6) {
                Text(String(format: "%02d / %02d", coordinator.activeChapter.stepNumber, OnboardingChapter.totalCount))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DeckPalette.amber)

                if coordinator.isPreviewSession {
                    Text("PREVIEW")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(DeckPalette.canvasBg)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(DeckPalette.amber.opacity(0.85), in: Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    private func chapterRailRow(_ chapter: OnboardingChapter) -> some View {
        let isActive = coordinator.activeChapter == chapter
        return Button {
            selectChapter(chapter, trigger: "rail-click")
        } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isActive ? DeckPalette.amber : Color.clear)
                    .frame(width: 3, height: 28)

                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isActive ? DeckPalette.amber.opacity(0.18) : Color.white.opacity(0.05))
                        .frame(width: 28, height: 28)

                    Image(systemName: chapterSymbol(chapter))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isActive ? DeckPalette.amberBright : DeckPalette.muted)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(chapterTitle(chapter))
                        .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(isActive ? DeckPalette.ivory : DeckPalette.muted)
                        .lineLimit(1)

                    Text(chapterRailSubtitle(chapter))
                        .font(.system(size: 10))
                        .foregroundStyle(DeckPalette.muted.opacity(isActive ? 0.95 : 0.7))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isActive ? DeckPalette.elevated : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isActive ? DeckPalette.amber.opacity(0.28) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Right Interactive Stage

    private var rightStage: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Chapter copy header
            VStack(alignment: .leading, spacing: 5) {
                Text(chapterEyebrow(coordinator.activeChapter))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(1.1)
                    .foregroundStyle(DeckPalette.amber)

                Text(chapterHeadline(coordinator.activeChapter))
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .foregroundStyle(DeckPalette.ivory)

                Text(chapterDescription(coordinator.activeChapter))
                    .font(.system(size: 12))
                    .foregroundStyle(DeckPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(2)
            }
            .padding(.top, 26)
            .padding(.horizontal, 24)
            .padding(.bottom, 14)

            // Interactive mini-sandbox well
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DeckPalette.stageWell)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(DeckPalette.hairline, lineWidth: 1)
                    )

                activeChapterSandbox
                    .id(coordinator.activeChapter)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
            .frame(height: 228)
            .padding(.horizontal, 24)
            .animation(.easeOut(duration: 0.2), value: coordinator.activeChapter)

            Spacer(minLength: 0)

            // Footer bar
            Rectangle()
                .fill(DeckPalette.hairline)
                .frame(height: 1)

            footerBar
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var activeChapterSandbox: some View {
        switch coordinator.activeChapter {
        case .dropAndPlay:
            dropAndPlaySandbox
        case .shapeYourShelf:
            shapeYourShelfSandbox
        case .shareYourWall:
            shareYourWallSandbox
        case .pickYourIcon:
            pickYourIconSandbox
        }
    }

    // MARK: - Chapter 1: Drop & Play Sandbox

    private var dropAndPlaySandbox: some View {
        VStack(spacing: 14) {
            // Source drop badges
            HStack(spacing: 8) {
                sourceBadge(title: "Apple Music", symbol: "music.note", tint: Color(red: 0.98, green: 0.34, blue: 0.44))
                Image(systemName: "arrow.down.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(DeckPalette.amber.opacity(0.8))
                sourceBadge(title: "Spotify", symbol: "dot.radiowaves.left.and.right", tint: Color(red: 0.22, green: 0.84, blue: 0.46))
            }

            // Interactive vinyl sleeve
            Button {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.78)) {
                    isDemoPlaying.toggle()
                }
                Self.logger.notice("demo chapter 1 toggled playback: playing=\(isDemoPlaying, privacy: .public)")
            } label: {
                ZStack(alignment: .center) {
                    // Peeking vinyl record
                    vinylDisc
                        .offset(x: isDemoPlaying ? 46 : 16)
                        .animation(.spring(response: 0.42, dampingFraction: 0.76), value: isDemoPlaying)

                    // Front record sleeve
                    ZStack(alignment: .bottomTrailing) {
                        artworkTile(assetName: "AppIconRecord1", fallbackHue: 0.08, size: 112, cornerRadius: 7)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
                            )
                            .shadow(color: .black.opacity(0.6), radius: 12, y: 6)

                        // Play/Pause badge on sleeve corner
                        ZStack {
                            Circle()
                                .fill(.black.opacity(0.72))
                                .frame(width: 28, height: 28)
                                .overlay(
                                    Circle()
                                        .stroke(DeckPalette.amber.opacity(0.65), lineWidth: 1)
                                )
                            Image(systemName: isDemoPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(DeckPalette.amberBright)
                                .offset(x: isDemoPlaying ? 0 : 1)
                        }
                        .padding(7)
                    }
                    .offset(x: isDemoPlaying ? -16 : 0)
                    .animation(.spring(response: 0.42, dampingFraction: 0.76), value: isDemoPlaying)
                }
                .frame(width: 200, height: 118)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Status & hint pill
            HStack(spacing: 8) {
                EqualizerBars(isAnimating: isDemoPlaying)
                Text(isDemoPlaying ? "Playing — Click sleeve to pause" : "Paused — Click sleeve to play")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isDemoPlaying ? DeckPalette.amberBright : DeckPalette.muted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(isDemoPlaying ? DeckPalette.amber.opacity(0.14) : Color.white.opacity(0.05))
            )
            .overlay(
                Capsule()
                    .stroke(isDemoPlaying ? DeckPalette.amber.opacity(0.35) : DeckPalette.hairline, lineWidth: 1)
            )
        }
        .padding(.vertical, 10)
    }

    private var vinylDisc: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isDemoPlaying)) { context in
            let angle = isDemoPlaying
                ? Angle.degrees(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 6.0) * 60.0)
                : .zero
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(white: 0.16),
                                Color(white: 0.06),
                                Color(white: 0.12),
                                Color(white: 0.05)
                            ],
                            center: .center,
                            startRadius: 8,
                            endRadius: 52
                        )
                    )
                    .frame(width: 102, height: 102)
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.10), lineWidth: 1)
                    )
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.06), lineWidth: 1)
                            .padding(14)
                    )
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.05), lineWidth: 1)
                            .padding(24)
                    )

                // Warm amber center label
                Circle()
                    .fill(DeckPalette.amber)
                    .frame(width: 30, height: 30)
                    .overlay(
                        Circle()
                            .fill(DeckPalette.stageWell)
                            .frame(width: 6, height: 6)
                    )
            }
            .rotationEffect(angle)
            .shadow(color: .black.opacity(0.5), radius: 8, y: 4)
        }
    }

    private func sourceBadge(title: LocalizedStringKey, symbol: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(DeckPalette.ivory)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.06), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.10), lineWidth: 1))
    }

    // MARK: - Chapter 2: Shape Your Shelf Sandbox

    private var shapeYourShelfSandbox: some View {
        let tileLength = CGFloat(demoSize.tileLength)
        return VStack(spacing: 12) {
            // Live mini shelf preview
            ZStack(alignment: .bottom) {
                // Style backdrop
                shelfBackdrop(for: demoStyle)
                    .frame(height: 118)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(spacing: 0) {
                    HStack(spacing: demoSize == .large ? 8 : 10) {
                        ForEach(demoSleeveOrder, id: \.self) { index in
                            Button {
                                reorderByTapping(index)
                            } label: {
                                artworkTile(
                                    assetName: demoRecordAsset(for: index),
                                    fallbackHue: Double(index) * 0.22,
                                    size: tileLength,
                                    cornerRadius: 4
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .stroke(Color.white.opacity(0.16), lineWidth: 0.75)
                                )
                                .shadow(color: .black.opacity(0.55), radius: 6, y: 4)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.bottom, demoStyle == .store ? 10 : 4)
                    .animation(.spring(response: 0.35, dampingFraction: 0.78), value: demoSleeveOrder)
                    .animation(.spring(response: 0.3, dampingFraction: 0.8), value: demoSize)

                    // Structural shelf hardware
                    shelfHardware(for: demoStyle)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
            .padding(.horizontal, 14)

            // Tactile hi-fi control strip
            VStack(spacing: 7) {
                HStack(spacing: 8) {
                    // Style selector
                    HStack(spacing: 3) {
                        ForEach(OnboardingDemoShelfStyle.allCases) { style in
                            pillButton(
                                label: styleLabel(style),
                                isSelected: demoStyle == style
                            ) {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    demoStyle = style
                                }
                                Self.logger.notice("demo chapter 2 style changed: \(style.rawValue, privacy: .public)")
                            }
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    // Size selector
                    HStack(spacing: 3) {
                        ForEach(OnboardingDemoSize.allCases) { size in
                            pillButton(
                                label: sizeLabel(size),
                                isSelected: demoSize == size
                            ) {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                    demoSize = size
                                }
                                Self.logger.notice("demo chapter 2 size changed: \(size.rawValue, privacy: .public)")
                            }
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                HStack(spacing: 8) {
                    // Shelf count cycler
                    Button {
                        shelfCountDemo = shelfCountDemo >= maxDemoShelves ? 1 : shelfCountDemo + 1
                        Self.logger.notice("demo chapter 2 shelf count toggled: \(shelfCountDemo, privacy: .public)")
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.stack")
                                .font(.system(size: 10, weight: .semibold))
                            if shelfCountDemo == 1 {
                                Text("1 Shelf")
                                    .font(.system(size: 10.5, weight: .medium))
                            } else {
                                Text("\(shelfCountDemo) Shelves")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                        }
                        .foregroundStyle(DeckPalette.ivory)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(Color.white.opacity(0.07), in: Capsule())
                        .overlay(Capsule().stroke(DeckPalette.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    // Shuffle reorder button
                    Button {
                        shuffleDemoOrder()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Shuffle Order")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(DeckPalette.amberBright)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(DeckPalette.amber.opacity(0.14), in: Capsule())
                        .overlay(Capsule().stroke(DeckPalette.amber.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func shelfBackdrop(for style: OnboardingDemoShelfStyle) -> some View {
        switch style {
        case .store:
            LinearGradient(
                colors: [Color(red: 0.16, green: 0.16, blue: 0.19), Color(red: 0.10, green: 0.10, blue: 0.12)],
                startPoint: .top,
                endPoint: .bottom
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.white.opacity(0.09), lineWidth: 1)
            )
        case .ledges:
            LinearGradient(
                colors: [Color(red: 0.14, green: 0.12, blue: 0.11), Color(red: 0.09, green: 0.08, blue: 0.08)],
                startPoint: .top,
                endPoint: .bottom
            )
        case .rack:
            LinearGradient(
                colors: [Color(red: 0.11, green: 0.12, blue: 0.15), Color(red: 0.07, green: 0.07, blue: 0.09)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    @ViewBuilder
    private func shelfHardware(for style: OnboardingDemoShelfStyle) -> some View {
        switch style {
        case .store:
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Color.white.opacity(0.12))
                .frame(height: 3)
        case .ledges:
            ZStack {
                if let wood = NSImage(named: "wood-walnut") {
                    Image(nsImage: wood)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color(red: 0.42, green: 0.27, blue: 0.16)
                }
            }
            .frame(height: 11)
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.6), radius: 4, y: 2)
        case .rack:
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(white: 0.34), Color(white: 0.16)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(height: 12)
                    .overlay(
                        Capsule()
                            .fill(DeckPalette.amber.opacity(0.55))
                            .frame(height: 1.5)
                            .padding(.horizontal, 12),
                        alignment: .top
                    )
            }
            .shadow(color: .black.opacity(0.65), radius: 4, y: 2)
        }
    }

    private func pillButton(
        label: LocalizedStringKey,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? DeckPalette.canvasBg : DeckPalette.muted)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? DeckPalette.amber : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func reorderByTapping(_ index: Int) {
        guard let pos = demoSleeveOrder.firstIndex(of: index) else { return }
        let target = (pos + 1) % demoSleeveOrder.count
        withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) {
            demoSleeveOrder.swapAt(pos, target)
        }
        Self.logger.notice("demo chapter 2 sleeve reordered by tap: index=\(index, privacy: .public) order=\(demoSleeveOrder, privacy: .public)")
    }

    private func shuffleDemoOrder() {
        var nextOrder = demoSleeveOrder
        if let first = nextOrder.first {
            nextOrder.removeFirst()
            nextOrder.append(first)
        }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) {
            demoSleeveOrder = nextOrder
        }
        Self.logger.notice("demo chapter 2 order shuffled: order=\(demoSleeveOrder, privacy: .public)")
    }

    // MARK: - Chapter 3: Share Your Wall Sandbox

    private var shareYourWallSandbox: some View {
        VStack(spacing: 12) {
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.7)) {
                    sharePulse = true
                }
                Self.logger.notice("demo chapter 3 share card tapped")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
                    withAnimation(.easeOut(duration: 0.25)) {
                        sharePulse = false
                    }
                }
            } label: {
                ZStack {
                    // Floating social share card
                    VStack(spacing: 0) {
                        ZStack(alignment: .bottom) {
                            // Textured card wall
                            Group {
                                if let paper = NSImage(named: "paper-kraft") {
                                    Image(nsImage: paper)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    LinearGradient(
                                        colors: [Color(red: 0.22, green: 0.19, blue: 0.16), Color(red: 0.14, green: 0.12, blue: 0.10)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                }
                            }
                            .overlay(Color.black.opacity(0.28))

                            VStack(spacing: 0) {
                                HStack(spacing: 8) {
                                    ForEach(0..<4, id: \.self) { idx in
                                        artworkTile(
                                            assetName: demoRecordAsset(for: idx),
                                            fallbackHue: Double(idx) * 0.22,
                                            size: 56,
                                            cornerRadius: 3
                                        )
                                        .shadow(color: .black.opacity(0.55), radius: 5, y: 3)
                                    }
                                }
                                .padding(.top, 16)
                                .padding(.bottom, 4)

                                // Mini wood ledge
                                Group {
                                    if let wood = NSImage(named: "wood-walnut") {
                                        Image(nsImage: wood)
                                            .resizable()
                                            .scaledToFill()
                                    } else {
                                        Color(red: 0.42, green: 0.27, blue: 0.16)
                                    }
                                }
                                .frame(height: 8)
                                .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                                .padding(.horizontal, 12)

                                // Sleeves watermark bar
                                HStack {
                                    Spacer()
                                    HStack(spacing: 5) {
                                        iconImage(named: AppIconManager.AppIconPreset.default.assetName, size: 13, cornerRadius: 3)
                                        Text("Sleeves")
                                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.white.opacity(0.92))
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.black.opacity(0.36), in: Capsule())
                                }
                                .padding(.horizontal, 12)
                                .padding(.top, 10)
                                .padding(.bottom, 8)
                            }
                        }
                    }
                    .frame(width: 296, height: 130)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(sharePulse ? DeckPalette.amberBright : Color.white.opacity(0.18), lineWidth: sharePulse ? 1.5 : 1)
                    )
                    .shadow(color: DeckPalette.amber.opacity(sharePulse ? 0.28 : 0.10), radius: sharePulse ? 18 : 10, y: 6)
                    .rotationEffect(.degrees(sharePulse ? 0 : -1.2))
                    .scaleEffect(sharePulse ? 1.02 : 1.0)
                }
            }
            .buttonStyle(.plain)

            // Share capability strip
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: sharePulse ? "checkmark.circle.fill" : "square.and.arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DeckPalette.amberBright)
                    Text(sharePulse ? "Snapshot Ready to Share" : "Export Crisp PNG with Watermark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(sharePulse ? DeckPalette.amberBright : DeckPalette.ivory)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(sharePulse ? DeckPalette.amber.opacity(0.16) : Color.white.opacity(0.06))
                )
                .overlay(
                    Capsule()
                        .stroke(sharePulse ? DeckPalette.amber.opacity(0.4) : DeckPalette.hairline, lineWidth: 1)
                )
            }
        }
        .padding(.vertical, 12)
    }

    // MARK: - Chapter 4: Pick Your Icon Sandbox

    private var pickYourIconSandbox: some View {
        VStack(spacing: 14) {
            // Live Dock Preview
            VStack(spacing: 6) {
                ZStack {
                    // Simulated macOS Dock glass shelf
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(.white.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(Color.white.opacity(0.16), lineWidth: 1)
                        )
                        .frame(width: 158, height: 86)

                    VStack(spacing: 5) {
                        iconImage(named: selectedIconPreset.assetName, size: 62, cornerRadius: 14)
                            .shadow(color: .black.opacity(0.55), radius: 10, y: 5)
                            .scaleEffect(iconBounce ? 1.08 : 1.0)
                            .animation(.spring(response: 0.28, dampingFraction: 0.55), value: iconBounce)

                        Circle()
                            .fill(DeckPalette.amberBright)
                            .frame(width: 4, height: 4)
                    }
                }

                Text(LocalizedStringKey(selectedIconPreset.label))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DeckPalette.ivory)
            }

            // Real bundled icon preset strip
            HStack(spacing: 10) {
                ForEach(AppIconManager.AppIconPreset.allCases) { preset in
                    let isSelected = selectedIconPreset == preset
                    Button {
                        selectIconPreset(preset)
                    } label: {
                        iconImage(named: preset.assetName, size: 38, cornerRadius: 9)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(isSelected ? DeckPalette.amberBright : Color.white.opacity(0.14), lineWidth: isSelected ? 2 : 1)
                            )
                            .scaleEffect(isSelected ? 1.08 : 1.0)
                            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: isSelected)
                    }
                    .buttonStyle(.plain)
                    .help(LocalizedStringKey(preset.label))
                }
            }

            // Custom artwork hint
            HStack(spacing: 5) {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DeckPalette.amber)
                Text("Or drop your own artwork anytime in Settings")
                    .font(.system(size: 10.5))
                    .foregroundStyle(DeckPalette.muted)
            }
        }
        .padding(.vertical, 10)
    }

    private func selectIconPreset(_ preset: AppIconManager.AppIconPreset) {
        selectedIconPreset = preset
        iconBounce = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            iconBounce = false
        }

        if coordinator.isPreviewSession {
            Self.logger.notice(
                "demo chapter 4 icon selected (preview-only, real Dock untouched): preset=\(preset.rawValue, privacy: .public)"
            )
        } else {
            Self.logger.notice(
                "demo chapter 4 icon selected and applied: preset=\(preset.rawValue, privacy: .public)"
            )
            AppIconManager.select(.preset(preset))
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            Button {
                skipOnboarding(trigger: "footer-skip")
            } label: {
                Text("Skip")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DeckPalette.muted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.plain)

            Spacer()

            HStack(spacing: 8) {
                if !coordinator.activeChapter.isFirst {
                    Button {
                        stepBackward(trigger: "footer-back")
                    } label: {
                        Text("Back")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DeckPalette.ivory)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(DeckPalette.hairline, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    if coordinator.activeChapter.isLast {
                        completeOnboarding(trigger: "footer-enter")
                    } else {
                        stepForward(trigger: "footer-next")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(coordinator.activeChapter.isLast ? "Enter Sleeves" : "Next")
                            .font(.system(size: 12, weight: .semibold))
                        Image(systemName: coordinator.activeChapter.isLast ? "checkmark" : "arrow.right")
                            .font(.system(size: 10.5, weight: .bold))
                    }
                    .foregroundStyle(DeckPalette.canvasBg)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(
                        LinearGradient(
                            colors: [DeckPalette.amberBright, DeckPalette.amber],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .shadow(color: DeckPalette.amber.opacity(0.32), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Actions & Navigation

    private func selectChapter(_ chapter: OnboardingChapter, trigger: String) {
        let previous = coordinator.activeChapter
        guard coordinator.selectChapter(chapter) else { return }
        Self.logger.notice(
            "onboarding chapter switched: from=\(previous.rawValue, privacy: .public) to=\(chapter.rawValue, privacy: .public) trigger=\(trigger, privacy: .public)"
        )
    }

    private func stepForward(trigger: String) {
        let previous = coordinator.activeChapter
        guard coordinator.stepForward() else { return }
        Self.logger.notice(
            "onboarding chapter switched: from=\(previous.rawValue, privacy: .public) to=\(coordinator.activeChapter.rawValue, privacy: .public) trigger=\(trigger, privacy: .public)"
        )
    }

    private func stepBackward(trigger: String) {
        let previous = coordinator.activeChapter
        guard coordinator.stepBackward() else { return }
        Self.logger.notice(
            "onboarding chapter switched: from=\(previous.rawValue, privacy: .public) to=\(coordinator.activeChapter.rawValue, privacy: .public) trigger=\(trigger, privacy: .public)"
        )
    }

    private func skipOnboarding(trigger: String) {
        didDismissExplicitly = true
        Self.logger.notice(
            "onboarding skipped: chapter=\(coordinator.activeChapter.rawValue, privacy: .public) isPreview=\(coordinator.isPreviewSession, privacy: .public) trigger=\(trigger, privacy: .public)"
        )
        if !coordinator.isPreviewSession {
            storage.markCompleted()
        }
        dismissWindow(id: "onboarding")
    }

    private func completeOnboarding(trigger: String) {
        didDismissExplicitly = true
        Self.logger.notice(
            "onboarding completed: isPreview=\(coordinator.isPreviewSession, privacy: .public) trigger=\(trigger, privacy: .public)"
        )
        if !coordinator.isPreviewSession {
            storage.markCompleted()
        }
        dismissWindow(id: "onboarding")
    }

    // MARK: - Artwork Helpers

    private func demoRecordAsset(for index: Int) -> String {
        switch index {
        case 0: "AppIconRecord1"
        case 1: "AppIconRecord2"
        case 2: "AppIconRecord3"
        default: "AppIconRecord4"
        }
    }

    @ViewBuilder
    private func artworkTile(assetName: String, fallbackHue: Double, size: CGFloat, cornerRadius: CGFloat) -> some View {
        if let image = NSImage(named: assetName) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(hue: fallbackHue, saturation: 0.65, brightness: 0.72),
                            Color(hue: fallbackHue, saturation: 0.75, brightness: 0.35)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: size, height: size)
        }
    }

    @ViewBuilder
    private func iconImage(named assetName: String, size: CGFloat, cornerRadius: CGFloat) -> some View {
        if let image = NSImage(named: assetName) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(DeckPalette.amber.opacity(0.35))
                .frame(width: size, height: size)
        }
    }

    // MARK: - Localized Chapter Copy

    private func chapterSymbol(_ chapter: OnboardingChapter) -> String {
        switch chapter {
        case .dropAndPlay: "play.circle.fill"
        case .shapeYourShelf: "square.grid.2x2.fill"
        case .shareYourWall: "square.and.arrow.up.fill"
        case .pickYourIcon: "app.badge.fill"
        }
    }

    private func chapterEyebrow(_ chapter: OnboardingChapter) -> String {
        String(format: "CHAPTER %02d", chapter.stepNumber)
    }

    private func chapterTitle(_ chapter: OnboardingChapter) -> LocalizedStringKey {
        switch chapter {
        case .dropAndPlay: "Drop & Play"
        case .shapeYourShelf: "Shape Your Shelf"
        case .shareYourWall: "Share Your Wall"
        case .pickYourIcon: "Pick Your Icon"
        }
    }

    private func chapterRailSubtitle(_ chapter: OnboardingChapter) -> LocalizedStringKey {
        switch chapter {
        case .dropAndPlay: "Apple Music & Spotify"
        case .shapeYourShelf: "Styles, size & order"
        case .shareYourWall: "Social-ready snapshot"
        case .pickYourIcon: "Presets & custom art"
        }
    }

    private func chapterHeadline(_ chapter: OnboardingChapter) -> LocalizedStringKey {
        switch chapter {
        case .dropAndPlay: "Drop albums, click to spin"
        case .shapeYourShelf: "Style, size, and reorder"
        case .shareYourWall: "Share your wall anywhere"
        case .pickYourIcon: "Make the Dock icon yours"
        }
    }

    private func chapterDescription(_ chapter: OnboardingChapter) -> LocalizedStringKey {
        switch chapter {
        case .dropAndPlay:
            "Drag albums or playlists from Apple Music or Spotify onto your shelf. Click any sleeve to play or pause."
        case .shapeYourShelf:
            "Switch shelf styles (Store, Ledges, Rack), adjust shelf count and size, and drag records to reorder."
        case .shareYourWall:
            "Export a crisp snapshot of your record wall to share on social media with one click."
        case .pickYourIcon:
            "Switch your Dock icon freely between built-in vinyl presets or your own favorite artwork."
        }
    }

    private func styleLabel(_ style: OnboardingDemoShelfStyle) -> LocalizedStringKey {
        switch style {
        case .store: "Store"
        case .ledges: "Ledges"
        case .rack: "Rack"
        }
    }

    private func sizeLabel(_ size: OnboardingDemoSize) -> LocalizedStringKey {
        switch size {
        case .small: "S"
        case .medium: "M"
        case .large: "L"
        }
    }
}

// MARK: - Animated Equalizer Bars

private struct EqualizerBars: View {
    let isAnimating: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !isAnimating)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    let height: CGFloat = isAnimating
                        ? 4 + 7 * CGFloat((sin(t * 6.5 + Double(i) * 1.7) + 1) * 0.5)
                        : 3
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(isAnimating ? DeckPalette.amberBright : DeckPalette.muted.opacity(0.6))
                        .frame(width: 2.5, height: height)
                }
            }
            .frame(height: 11, alignment: .bottom)
        }
    }
}

private struct DeckWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.center()
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
