//
//  ShareWatermarkLayout.swift
//  Sleeves
//

import CoreGraphics

struct ShareWatermarkLayout: Equatable {
    let size: CGFloat
    let cornerRadius: CGFloat
    let trailingMargin: CGFloat
    let bottomMargin: CGFloat
    let opacity: Double

    static func compute(
        canvasSize: CGSize,
        transparentRegions: [CGRect]
    ) -> ShareWatermarkLayout {
        let shortSide = min(canvasSize.width, canvasSize.height)
        let size = min(44, max(24, (shortSide * 0.085).rounded()))
        let cornerRadius = size * (185.0 / 824.0)
        let baseMargin = max(10, (size * 0.35).rounded())

        let notchWidth = transparentRegions
            .filter { region in
                region.maxX >= canvasSize.width - 0.5
                    && region.maxY >= canvasSize.height - 0.5
                    && region.width > 0
                    && region.height > 0
            }
            .map(\.width)
            .max() ?? 0

        let trailingMargin = notchWidth > 0 ? notchWidth + baseMargin : baseMargin

        return ShareWatermarkLayout(
            size: size,
            cornerRadius: cornerRadius,
            trailingMargin: trailingMargin,
            bottomMargin: baseMargin,
            opacity: 0.7
        )
    }
}
