//
//  SocialShareServices.swift
//  Sleeves
//
//  NSSharingServicePicker に追加するカスタム共有サービス
//  （X / Instagram / Threads / Facebook）、
//  不要なシステム共有サービスの除外、Retina 対応ベクターアイコン生成、
//  クリップボード／一時ファイル書き出し、SharePickerDelegate および非モーダル共有トーストビュー。
//

import AppKit
import SwiftUI
import os

/// シェルフウィンドウ下部中央に一時表示する非モーダル共有トーストの状態。
struct ShareToast: Equatable {
    let id = UUID()
    let symbolName: String
    let message: String
}

/// 共有操作の結果（クリップボードコピー／Finder 表示）を知らせるガラス調カプセル。
struct ShareToastView: View {
    let toast: ShareToast

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: toast.symbolName)
                .font(.system(size: 13, weight: .semibold))
            Text(toast.message)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .glassEffect(.regular.tint(.black.opacity(0.6)), in: Capsule())
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .allowsHitTesting(false)
    }
}

/// NSSharingServicePicker の delegate。
/// picker.delegate は weak 参照なので、呼び出し側 (ShelfView.sharePickerDelegates) が
/// didChoose まで生存を保証する。
/// カスタム共有サービスを先頭へ挿入し、除外対象のシステム共有サービスをフィルタリングする。
final class SharePickerDelegate: NSObject, NSSharingServicePickerDelegate {
    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "UI"
    )

    private static let excludedSystemServiceNames: [NSSharingService.Name] = [
        .sendViaAirDrop,
        .composeEmail,
        NSSharingService.Name("com.apple.Notes.SharingExtension"),
        NSSharingService.Name("com.apple.reminders.sharingextension"),
        NSSharingService.Name("com.apple.shortcuts.ShareExtension"),
    ]

    private let shelfID: String
    private let customServices: [NSSharingService]
    private let onFinish: @MainActor (SharePickerDelegate, NSSharingService?) -> Void

    init(
        shelfID: String,
        customServices: [NSSharingService],
        onFinish: @escaping @MainActor (SharePickerDelegate, NSSharingService?) -> Void
    ) {
        self.shelfID = shelfID
        self.customServices = customServices
        self.onFinish = onFinish
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        sharingServicesForItems items: [Any],
        proposedSharingServices proposedServices: [NSSharingService]
    ) -> [NSSharingService] {
        let runtimeExcludedTitles = Set(
            Self.excludedSystemServiceNames.compactMap { NSSharingService(named: $0)?.title }
        )

        var keptProposed: [NSSharingService] = []
        var excludedTitles: [String] = []
        for service in proposedServices {
            if ShareDestination.isExcludedSystemService(
                title: service.title,
                additionalExcludedTitles: runtimeExcludedTitles
            ) {
                excludedTitles.append(service.title)
            } else {
                keptProposed.append(service)
            }
        }

        let customTitles = customServices.map(\.title).joined(separator: ",")
        let excludedSummary = excludedTitles.joined(separator: ",")
        let keptSummary = keptProposed.map(\.title).joined(separator: ",")
        Self.logger.notice(
            "share picker services prepared: shelf=\(self.shelfID, privacy: .public) custom=\(self.customServices.count, privacy: .public)[\(customTitles, privacy: .public)] excluded=\(excludedTitles.count, privacy: .public)[\(excludedSummary, privacy: .public)] keptProposed=\(keptProposed.count, privacy: .public)[\(keptSummary, privacy: .public)]"
        )
        return customServices + keptProposed
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        didChoose service: NSSharingService?
    ) {
        // AppKit の delegate コールバックはメインスレッドで呼ばれる。
        // onFinish 内で chrome(@MainActor) に触るため MainActor で実行する。
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                onFinish(self, service)
            }
        } else {
            Task { @MainActor in
                onFinish(self, service)
            }
        }
    }
}

/// カスタム共有サービスの生成・アイコン描画・実行。
enum SocialShareServices {
    private static let logger = Logger(
        subsystem: "com.cacheandbuffer.Sleeves", category: "UI"
    )

    /// 共有ピッカーの先頭に並べるカスタム共有サービスを指定順で生成する。
    /// 並び順: X, Instagram, Threads, Facebook
    static func makeCustomServices(
        shelfID: String,
        snapshotImage: NSImage,
        message: String = ShelfShareView.shareMessage,
        appURL: URL = ShelfShareView.appURL,
        onToast: @escaping @MainActor (ShareToast) -> Void
    ) -> [NSSharingService] {
        logger.notice("creating custom share services: shelf=\(shelfID, privacy: .public)")

        var services: [NSSharingService] = []

        // 1. X
        services.append(
            NSSharingService(
                title: ShareDestination.x.displayTitle,
                image: makeXIcon(),
                alternateImage: nil
            ) {
                runOnMainActor {
                    shareImageAndOpenURL(
                        destination: .x,
                        url: ShareDestination.xIntentURL(message: message, appURL: appURL),
                        shelfID: shelfID,
                        snapshotImage: snapshotImage,
                        onToast: onToast
                    )
                }
            }
        )

        // 2. Instagram
        services.append(
            NSSharingService(
                title: ShareDestination.instagram.displayTitle,
                image: makeInstagramIcon(),
                alternateImage: nil
            ) {
                runOnMainActor {
                    shareToInstagram(
                        shelfID: shelfID,
                        snapshotImage: snapshotImage,
                        message: message,
                        appURL: appURL,
                        onToast: onToast
                    )
                }
            }
        )

        // 3. Threads
        services.append(
            NSSharingService(
                title: ShareDestination.threads.displayTitle,
                image: makeThreadsIcon(),
                alternateImage: nil
            ) {
                runOnMainActor {
                    shareImageAndOpenURL(
                        destination: .threads,
                        url: ShareDestination.threadsIntentURL(message: message, appURL: appURL),
                        shelfID: shelfID,
                        snapshotImage: snapshotImage,
                        onToast: onToast
                    )
                }
            }
        )

        // 4. Facebook
        services.append(
            NSSharingService(
                title: ShareDestination.facebook.displayTitle,
                image: makeFacebookIcon(),
                alternateImage: nil
            ) {
                runOnMainActor {
                    shareImageAndOpenURL(
                        destination: .facebook,
                        url: ShareDestination.facebookShareURL(message: message, appURL: appURL),
                        shelfID: shelfID,
                        snapshotImage: snapshotImage,
                        onToast: onToast
                    )
                }
            }
        )

        return services
    }

    // MARK: - Share Actions

    @MainActor
    private static func shareImageAndOpenURL(
        destination: ShareDestination,
        url: URL?,
        shelfID: String,
        snapshotImage: NSImage,
        onToast: @escaping @MainActor (ShareToast) -> Void
    ) {
        logger.notice(
            "social share triggered: destination=\(destination.displayTitle, privacy: .public) shelf=\(shelfID, privacy: .public)"
        )

        let copied = copySnapshotImageToPasteboard(
            snapshotImage,
            destination: destination,
            shelfID: shelfID
        )

        guard let url else {
            logger.error(
                "social share aborted: failed to construct URL destination=\(destination.displayTitle, privacy: .public) shelf=\(shelfID, privacy: .public)"
            )
            return
        }

        let opened = NSWorkspace.shared.open(url)
        if opened {
            logger.notice(
                "social share browser opened: destination=\(destination.displayTitle, privacy: .public) shelf=\(shelfID, privacy: .public) url=\(url.absoluteString, privacy: .public)"
            )
        } else {
            logger.error(
                "social share browser open failed: destination=\(destination.displayTitle, privacy: .public) shelf=\(shelfID, privacy: .public) url=\(url.absoluteString, privacy: .public)"
            )
        }

        if copied {
            onToast(imageCopiedToast(for: destination))
        }
    }

    @MainActor
    private static func shareToInstagram(
        shelfID: String,
        snapshotImage: NSImage,
        message: String,
        appURL: URL,
        onToast: @escaping @MainActor (ShareToast) -> Void
    ) {
        logger.notice("social share triggered: destination=Instagram shelf=\(shelfID, privacy: .public)")

        guard let pngData = pngData(from: snapshotImage) else {
            logger.error("Instagram share aborted: PNG encoding failed shelf=\(shelfID, privacy: .public)")
            return
        }

        let fileURL = ShareDestination.temporarySnapshotURL()
        let dirURL = fileURL.deletingLastPathComponent()

        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try pngData.write(to: fileURL, options: .atomic)
            logger.notice(
                "Instagram share PNG saved: shelf=\(shelfID, privacy: .public) path=\(fileURL.path, privacy: .public) bytes=\(pngData.count, privacy: .public)"
            )
        } catch {
            logger.error(
                "Instagram share PNG save failed: shelf=\(shelfID, privacy: .public) path=\(fileURL.path, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
            return
        }

        let caption = ShareDestination.instagramCaption(message: message, appURL: appURL)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let copied = pasteboard.setString(caption, forType: .string)
        if copied {
            logger.notice(
                "Instagram share caption copied: shelf=\(shelfID, privacy: .public) length=\(caption.count, privacy: .public)"
            )
        } else {
            logger.error("Instagram share caption copy failed: shelf=\(shelfID, privacy: .public)")
        }

        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        logger.notice(
            "Instagram share Finder reveal requested: shelf=\(shelfID, privacy: .public) file=\(fileURL.lastPathComponent, privacy: .public)"
        )

        let instagramURL = ShareDestination.instagramURL
        let opened = NSWorkspace.shared.open(instagramURL)
        if opened {
            logger.notice(
                "Instagram share browser opened: shelf=\(shelfID, privacy: .public) url=\(instagramURL.absoluteString, privacy: .public)"
            )
        } else {
            logger.error(
                "Instagram share browser open failed: shelf=\(shelfID, privacy: .public) url=\(instagramURL.absoluteString, privacy: .public)"
            )
        }

        onToast(
            ShareToast(
                symbolName: "checkmark.circle",
                message: String(localized: "Caption copied & image revealed in Finder for Instagram.")
            )
        )
    }

    // MARK: - Helpers

    /// スナップショット画像を PNG + TIFF として一般クリップボードへ書き込む共通ヘルパー。
    @MainActor
    @discardableResult
    private static func copySnapshotImageToPasteboard(
        _ snapshotImage: NSImage,
        destination: ShareDestination,
        shelfID: String
    ) -> Bool {
        let pngData = pngData(from: snapshotImage)
        let tiffData = snapshotImage.tiffRepresentation
        let pasteboardItem = NSPasteboardItem()
        if let pngData {
            pasteboardItem.setData(pngData, forType: .png)
        } else {
            logger.error(
                "social share PNG encoding failed: destination=\(destination.displayTitle, privacy: .public) shelf=\(shelfID, privacy: .public)"
            )
        }
        if let tiffData {
            pasteboardItem.setData(tiffData, forType: .tiff)
        } else {
            logger.error(
                "social share TIFF encoding failed: destination=\(destination.displayTitle, privacy: .public) shelf=\(shelfID, privacy: .public)"
            )
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let copied = pasteboard.writeObjects([pasteboardItem])
        if copied {
            logger.notice(
                "social share clipboard write succeeded: destination=\(destination.displayTitle, privacy: .public) shelf=\(shelfID, privacy: .public) pngBytes=\(pngData?.count ?? 0, privacy: .public) tiffBytes=\(tiffData?.count ?? 0, privacy: .public)"
            )
        } else {
            logger.error(
                "social share clipboard write failed: destination=\(destination.displayTitle, privacy: .public) shelf=\(shelfID, privacy: .public)"
            )
        }
        return copied
    }

    private static func imageCopiedToast(for destination: ShareDestination) -> ShareToast {
        ShareToast(
            symbolName: "doc.on.clipboard",
            message: String(localized: "Shelf image copied. Paste with ⌘V in \(destination.displayTitle).")
        )
    }

    private static func pngData(from image: NSImage) -> Data? {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            if let data = bitmap.representation(using: .png, properties: [:]) {
                return data
            }
        }
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData) else {
            return nil
        }
        return bitmap.representation(using: .png, properties: [:])
    }

    private static func runOnMainActor(_ action: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                action()
            }
        } else {
            Task { @MainActor in
                action()
            }
        }
    }

    // MARK: - Vector Menu Icons (16x16pt, Retina-ready)

    /// X 用の 16x16pt 角丸ベクターアイコン（暗色背景 + 白の X ロゴ）。
    private static func makeXIcon() -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            let backgroundColor = NSColor(srgbRed: 0.06, green: 0.06, blue: 0.07, alpha: 1.0)
            let roundedRect = NSBezierPath(roundedRect: rect, xRadius: 3.6, yRadius: 3.6)
            backgroundColor.setFill()
            roundedRect.fill()

            let borderRect = rect.insetBy(dx: 0.25, dy: 0.25)
            let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: 3.4, yRadius: 3.4)
            NSColor.white.withAlphaComponent(0.14).setStroke()
            borderPath.lineWidth = 0.5
            borderPath.stroke()

            let thinSlash = NSBezierPath()
            thinSlash.move(to: NSPoint(x: 3.7, y: 3.4))
            thinSlash.line(to: NSPoint(x: 5.05, y: 3.4))
            thinSlash.line(to: NSPoint(x: 12.2, y: 12.6))
            thinSlash.line(to: NSPoint(x: 10.85, y: 12.6))
            thinSlash.close()
            NSColor.white.setFill()
            thinSlash.fill()

            let outerBar = NSBezierPath()
            outerBar.move(to: NSPoint(x: 3.4, y: 12.6))
            outerBar.line(to: NSPoint(x: 6.3, y: 12.6))
            outerBar.line(to: NSPoint(x: 12.6, y: 3.4))
            outerBar.line(to: NSPoint(x: 9.7, y: 3.4))
            outerBar.close()
            NSColor.white.setFill()
            outerBar.fill()

            let innerCutout = NSBezierPath()
            innerCutout.move(to: NSPoint(x: 4.95, y: 11.75))
            innerCutout.line(to: NSPoint(x: 5.85, y: 11.75))
            innerCutout.line(to: NSPoint(x: 11.05, y: 4.25))
            innerCutout.line(to: NSPoint(x: 10.15, y: 4.25))
            innerCutout.close()
            backgroundColor.setFill()
            innerCutout.fill()

            return true
        }
        image.isTemplate = false
        return image
    }

    /// Instagram 用の 16x16pt 角丸ベクターアイコン（黄→ピンク→紫グラデーション + 白のカメラアイコン）。
    private static func makeInstagramIcon() -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            NSGraphicsContext.saveGraphicsState()
            let clipPath = NSBezierPath(roundedRect: rect, xRadius: 3.6, yRadius: 3.6)
            clipPath.addClip()

            let gradient = NSGradient(colorsAndLocations:
                (NSColor(srgbRed: 0.996, green: 0.827, blue: 0.451, alpha: 1.0), 0.0),
                (NSColor(srgbRed: 0.945, green: 0.322, blue: 0.271, alpha: 1.0), 0.32),
                (NSColor(srgbRed: 0.851, green: 0.180, blue: 0.498, alpha: 1.0), 0.62),
                (NSColor(srgbRed: 0.608, green: 0.212, blue: 0.718, alpha: 1.0), 0.85),
                (NSColor(srgbRed: 0.318, green: 0.357, blue: 0.831, alpha: 1.0), 1.0)
            )
            gradient?.draw(in: rect, angle: 45)
            NSGraphicsContext.restoreGraphicsState()

            let frameRect = NSRect(x: 3.3, y: 3.3, width: 9.4, height: 9.4)
            let framePath = NSBezierPath(roundedRect: frameRect, xRadius: 2.5, yRadius: 2.5)
            NSColor.white.setStroke()
            framePath.lineWidth = 1.25
            framePath.stroke()

            let lensRect = NSRect(x: 5.8, y: 5.8, width: 4.4, height: 4.4)
            let lensPath = NSBezierPath(ovalIn: lensRect)
            lensPath.lineWidth = 1.2
            lensPath.stroke()

            let dotRect = NSRect(x: 10.05, y: 10.05, width: 1.35, height: 1.35)
            let dotPath = NSBezierPath(ovalIn: dotRect)
            NSColor.white.setFill()
            dotPath.fill()

            return true
        }
        image.isTemplate = false
        return image
    }

    /// Threads 用の 16x16pt 角丸ベクターアイコン（暗色背景 + 極薄縁取り + 白の @ モチーフ）。
    private static func makeThreadsIcon() -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            let backgroundColor = NSColor(srgbRed: 0.06, green: 0.06, blue: 0.07, alpha: 1.0)
            let roundedRect = NSBezierPath(roundedRect: rect, xRadius: 3.6, yRadius: 3.6)
            backgroundColor.setFill()
            roundedRect.fill()

            let borderRect = rect.insetBy(dx: 0.25, dy: 0.25)
            let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: 3.4, yRadius: 3.4)
            NSColor.white.withAlphaComponent(0.14).setStroke()
            borderPath.lineWidth = 0.5
            borderPath.stroke()

            NSColor.white.setStroke()

            // 外側の C 字リング（右上をわずかに開けた Threads の輪郭）
            let outerArc = NSBezierPath()
            outerArc.appendArc(
                withCenter: NSPoint(x: 8.0, y: 8.0),
                radius: 4.5,
                startAngle: 42,
                endAngle: 332,
                clockwise: false
            )
            outerArc.lineWidth = 1.25
            outerArc.lineCapStyle = .round
            outerArc.stroke()

            // 内側の @ ループ（上弧から右へ降りて中央の小ループへ巻く）
            let innerGlyph = NSBezierPath()
            innerGlyph.move(to: NSPoint(x: 6.3, y: 10.0))
            innerGlyph.curve(
                to: NSPoint(x: 10.3, y: 7.4),
                controlPoint1: NSPoint(x: 8.1, y: 10.9),
                controlPoint2: NSPoint(x: 10.6, y: 9.7)
            )
            innerGlyph.curve(
                to: NSPoint(x: 6.2, y: 5.8),
                controlPoint1: NSPoint(x: 10.0, y: 5.4),
                controlPoint2: NSPoint(x: 7.5, y: 5.0)
            )
            innerGlyph.curve(
                to: NSPoint(x: 6.8, y: 8.1),
                controlPoint1: NSPoint(x: 5.2, y: 6.4),
                controlPoint2: NSPoint(x: 5.5, y: 8.0)
            )
            innerGlyph.curve(
                to: NSPoint(x: 10.7, y: 7.6),
                controlPoint1: NSPoint(x: 8.2, y: 8.2),
                controlPoint2: NSPoint(x: 9.8, y: 8.1)
            )
            innerGlyph.lineWidth = 1.15
            innerGlyph.lineCapStyle = .round
            innerGlyph.lineJoinStyle = .round
            innerGlyph.stroke()

            return true
        }
        image.isTemplate = false
        return image
    }

    /// Facebook 用の 16x16pt 角丸ベクターアイコン（#1877F2 背景 + 白の f）。
    private static func makeFacebookIcon() -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            let fbBlue = NSColor(srgbRed: 0.094, green: 0.467, blue: 0.949, alpha: 1.0)
            let roundedRect = NSBezierPath(roundedRect: rect, xRadius: 3.6, yRadius: 3.6)
            fbBlue.setFill()
            roundedRect.fill()

            // 白の f（下端から上へ伸びて右に曲がる縦棒 + 横バー）
            let fPath = NSBezierPath()
            fPath.move(to: NSPoint(x: 7.2, y: 1.6))
            fPath.line(to: NSPoint(x: 9.3, y: 1.6))
            fPath.line(to: NSPoint(x: 9.3, y: 7.3))
            fPath.line(to: NSPoint(x: 11.2, y: 7.3))
            fPath.line(to: NSPoint(x: 11.55, y: 9.3))
            fPath.line(to: NSPoint(x: 9.3, y: 9.3))
            fPath.line(to: NSPoint(x: 9.3, y: 10.65))
            fPath.curve(
                to: NSPoint(x: 10.55, y: 11.75),
                controlPoint1: NSPoint(x: 9.3, y: 11.35),
                controlPoint2: NSPoint(x: 9.75, y: 11.75)
            )
            fPath.line(to: NSPoint(x: 11.65, y: 11.75))
            fPath.line(to: NSPoint(x: 11.65, y: 13.65))
            fPath.line(to: NSPoint(x: 9.95, y: 13.65))
            fPath.curve(
                to: NSPoint(x: 7.2, y: 10.85),
                controlPoint1: NSPoint(x: 8.05, y: 13.65),
                controlPoint2: NSPoint(x: 7.2, y: 12.65)
            )
            fPath.line(to: NSPoint(x: 7.2, y: 9.3))
            fPath.line(to: NSPoint(x: 5.5, y: 9.3))
            fPath.line(to: NSPoint(x: 5.5, y: 7.3))
            fPath.line(to: NSPoint(x: 7.2, y: 7.3))
            fPath.close()

            NSColor.white.setFill()
            fPath.fill()

            return true
        }
        image.isTemplate = false
        return image
    }
}
