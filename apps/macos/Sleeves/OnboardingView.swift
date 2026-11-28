//
//  OnboardingView.swift
//  Sleeves
//

import AppKit
import SwiftUI
import os

/// Pattern B: "Liquid Glass Quick-Tour" — native macOS 26 single-page 2x3 feature grid.
struct OnboardingView: View {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves",
        category: "Onboarding"
    )

    let launchMode: OnboardingLaunchMode

    @Environment(\.dismiss) private var dismiss

    @State private var selectedFeature: OnboardingFeature?
    @State private var hoveredFeature: OnboardingFeature?
    @State private var hasHandledDismiss = false

    // Interactive micro-preview state per tile
    @State private var musicServiceIsSpotify = false
    @State private var isPlayingPreview = false
    @State private var isReorderedPreview = false
    @State private var shelfStylePreview: OnboardingShelfStyleOption = .storeShelf
    @State private var isShareReadyPreview = false
    @State private var appIconPreview: OnboardingIconOption = .default

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    init(launchMode: OnboardingLaunchMode) {
        self.launchMode = launchMode
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            featureGrid
            footer
        }
        .padding(.horizontal, 24)
        .padding(.top, 26)
        .padding(.bottom, 20)
        .frame(width: 608, height: 484)
        .background {
            GlassBackgroundView()
                .ignoresSafeArea()
        }
        .background {
            OnboardingWindowAccessor()
        }
        .onAppear {
            hasHandledDismiss = false
            Self.logger.notice("onboarding appeared: mode=\(self.launchMode.rawValue, privacy: .public)")
        }
        .onDisappear {
            guard !hasHandledDismiss else { return }
            hasHandledDismiss = true
            let storage = OnboardingStorage()
            let persisted = storage.markCompletedIfNeeded(for: launchMode)
            Self.logger.notice("onboarding dismissed: action=window_close mode=\(self.launchMode.rawValue, privacy: .public) persisted=\(persisted, privacy: .public)")
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 14) {
            Image("AppIconDefault")
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.22), lineWidth: 0.75)
                }
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)

            VStack(alignment: .leading, spacing: 3) {
                Text("Welcome to Sleeves")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("Your wall of records, right on the desktop.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: - 2x3 Feature Grid

    private var featureGrid: some View {
        GlassEffectContainer(spacing: 12) {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(OnboardingFeature.allCases) { feature in
                    featureTile(for: feature)
                }
            }
        }
    }

    private func featureTile(for feature: OnboardingFeature) -> some View {
        let isSelected = selectedFeature == feature
        let isHovered = hoveredFeature == feature
        let tintColor = accentColor(for: feature)

        return Button {
            handleTileTap(feature)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 8) {
                    tileBadge(for: feature, tint: tintColor)
                    Spacer(minLength: 4)
                    previewPill(for: feature, tint: tintColor, emphasized: isSelected || isHovered)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(feature.titleKey))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(LocalizedStringKey(feature.descriptionKey))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 100, maxHeight: 100, alignment: .topLeading)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .glassEffect(
            tileGlass(isSelected: isSelected, isHovered: isHovered, tint: tintColor),
            in: .rect(cornerRadius: 14)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? tintColor.opacity(0.55)
                        : Color.primary.opacity(isHovered ? 0.16 : 0.07),
                    lineWidth: isSelected ? 1.25 : 0.75
                )
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                if hovering {
                    hoveredFeature = feature
                } else if hoveredFeature == feature {
                    hoveredFeature = nil
                }
            }
        }
    }

    private func tileGlass(isSelected: Bool, isHovered: Bool, tint: Color) -> Glass {
        if isSelected {
            return .regular.tint(tint.opacity(0.18)).interactive()
        }
        if isHovered {
            return .regular.tint(.primary.opacity(0.06)).interactive()
        }
        return .regular.interactive()
    }

    @ViewBuilder
    private func tileBadge(for feature: OnboardingFeature, tint: Color) -> some View {
        if feature == .appIcons {
            Image(appIconPreview.assetName)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(.white.opacity(0.25), lineWidth: 0.6)
                }
                .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                .id(appIconPreview.assetName)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(tint.opacity(0.16))
                    .frame(width: 28, height: 28)
                Image(systemName: activeSymbolName(for: feature))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(tint)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
    }

    private func previewPill(for feature: OnboardingFeature, tint: Color, emphasized: Bool) -> some View {
        let pillKey = previewPillKey(for: feature)
        return Text(LocalizedStringKey(pillKey))
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(emphasized ? tint : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background {
                Capsule()
                    .fill(emphasized ? tint.opacity(0.14) : Color.primary.opacity(0.06))
            }
            .lineLimit(1)
            .animation(.spring(duration: 0.22), value: pillKey)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Text("Click tiles to preview")
                .font(.caption)
                .foregroundStyle(.tertiary)

            Spacer(minLength: 0)

            Button("Close") {
                finish(action: "close")
            }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(.glass)
            .controlSize(.large)

            Button("Get Started") {
                finish(action: "get_started")
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.glassProminent)
            .controlSize(.large)
        }
    }

    // MARK: - Actions & Preview State

    private func handleTileTap(_ feature: OnboardingFeature) {
        withAnimation(.spring(duration: 0.25, bounce: 0.2)) {
            selectedFeature = feature
            switch feature {
            case .dragAndDrop:
                musicServiceIsSpotify.toggle()
            case .clickToPlay:
                isPlayingPreview.toggle()
            case .reorder:
                isReorderedPreview.toggle()
            case .customShelves:
                shelfStylePreview = shelfStylePreview.next()
            case .share:
                isShareReadyPreview.toggle()
            case .appIcons:
                appIconPreview = appIconPreview.next()
            }
        }
        let stateDescription = previewPillKey(for: feature)
        Self.logger.notice("onboarding tile tapped: feature=\(feature.rawValue, privacy: .public) preview=\(stateDescription, privacy: .public)")
    }

    private func finish(action: String) {
        hasHandledDismiss = true
        let storage = OnboardingStorage()
        let persisted = storage.markCompletedIfNeeded(for: launchMode)
        Self.logger.notice("onboarding dismissed: action=\(action, privacy: .public) mode=\(self.launchMode.rawValue, privacy: .public) persisted=\(persisted, privacy: .public)")
        dismiss()
    }

    private func activeSymbolName(for feature: OnboardingFeature) -> String {
        switch feature {
        case .clickToPlay:
            return isPlayingPreview ? "pause.circle.fill" : "play.circle.fill"
        case .customShelves:
            return shelfStylePreview.symbolName
        default:
            return feature.symbolName
        }
    }

    private func previewPillKey(for feature: OnboardingFeature) -> String {
        switch feature {
        case .dragAndDrop:
            return musicServiceIsSpotify ? "Spotify" : "Apple Music"
        case .clickToPlay:
            return isPlayingPreview ? "Playing" : "Paused"
        case .reorder:
            return isReorderedPreview ? "Swapped" : "Free Grid"
        case .customShelves:
            return shelfStylePreview.labelKey
        case .share:
            return isShareReadyPreview ? "Ready to Share" : "PNG Snapshot"
        case .appIcons:
            return appIconPreview.labelKey
        }
    }

    private func accentColor(for feature: OnboardingFeature) -> Color {
        switch feature {
        case .dragAndDrop: musicServiceIsSpotify ? .green : .pink
        case .clickToPlay: .blue
        case .reorder: .indigo
        case .customShelves: .orange
        case .share: .teal
        case .appIcons: .purple
        }
    }
}

/// Configures the onboarding NSWindow for transparent Liquid Glass rendering and clean chrome.
private struct OnboardingWindowAccessor: NSViewRepresentable {

    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves",
        category: "Onboarding"
    )

    final class View: NSView {
        private var hasCentered = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            if !hasCentered {
                hasCentered = true
                window.center()
                OnboardingWindowAccessor.logger.notice("onboarding window configured: windowNumber=\(window.windowNumber, privacy: .public)")
            }
        }
    }

    func makeNSView(context: Context) -> View {
        View()
    }

    func updateNSView(_ nsView: View, context: Context) {}
}
