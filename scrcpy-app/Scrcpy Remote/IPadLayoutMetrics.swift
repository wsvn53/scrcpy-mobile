//
//  IPadLayoutMetrics.swift
//  Scrcpy Remote
//
//  Centralized iPadOS / wide-screen layout calculations, floating panel safe-area
//  clamping, adaptive sheet presentation sizing, and pointer hover helpers.
//

import SwiftUI
import UIKit

/// Direction chosen for expanding a secondary popover/panel relative to an anchor button.
@objc public enum ScrcpyPopupDirection: Int {
    case above = 0
    case below = 1
    case left = 2
    case right = 3
}

/// Pure, testable layout calculation engine shared across SwiftUI pages and UIKit
/// floating overlays (`ScrcpyMenuView`, `HardwareKeyPanelView`, `RemoteCameraPiPView`).
public enum IPadLayoutMetrics {
    /// Returns the recommended grid column count for Sessions / Actions cards.
    /// - Compact width (iPhone / iPad narrow Slide Over): 1 column
    /// - Regular portrait (~700–959pt): 2 columns
    /// - Regular landscape / large iPad (>= 960pt): 3 columns
    public static func sessionGridColumnCount(containerWidth: CGFloat, isRegularWidth: Bool) -> Int {
        guard isRegularWidth else { return 1 }
        if containerWidth >= 980 {
            return 3
        }
        if containerWidth >= 620 {
            return 2
        }
        return 1
    }

    /// Recommended horizontal page padding based on size class.
    public static func pageHorizontalPadding(isRegularWidth: Bool) -> CGFloat {
        isRegularWidth ? 24 : ScrcpyDesign.pageHorizontalPadding
    }

    /// Recommended max readable width for wide-screen grids on iPad.
    public static let maxGridContainerWidth: CGFloat = 1220

    /// Recommended max readable width for forms, connection status, and QR pairing cards on iPad.
    public static let maxCardContainerWidth: CGFloat = 540

    /// Recommended QR canvas dimension that fits comfortably on both iPhone and iPad
    /// without clipping in portrait, landscape, or iPad form sheets.
    public static func qrCanvasDimension(availableWidth: CGFloat, availableHeight: CGFloat, isRegularWidth: Bool) -> CGFloat {
        let baseMax: CGFloat = isRegularWidth ? 280 : 268
        let minDim: CGFloat = 180
        let widthBound = availableWidth - 88
        let heightBound = availableHeight * 0.42
        let candidate = min(baseMax, widthBound, heightBound)
        return max(minDim, min(baseMax, candidate))
    }

    /// Clamps any floating overlay rect (capsule, menu bar, hardware key panel, PiP card)
    /// strictly inside `bounds` inset by `safeAreaInsets` and `margin`.
    public static func clampedFloatingRect(
        _ rect: CGRect,
        within bounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        margin: CGFloat = 10
    ) -> CGRect {
        let safeLeft = bounds.minX + max(safeAreaInsets.left, margin)
        let safeRight = bounds.maxX - max(safeAreaInsets.right, margin)
        let safeTop = bounds.minY + max(safeAreaInsets.top, margin)
        let safeBottom = bounds.maxY - max(safeAreaInsets.bottom, margin)

        let maxAllowedWidth = max(40, safeRight - safeLeft)
        let maxAllowedHeight = max(40, safeBottom - safeTop)

        let width = min(rect.width, maxAllowedWidth)
        let height = min(rect.height, maxAllowedHeight)

        let minX = safeLeft
        let maxX = max(minX, safeRight - width)
        let minY = safeTop
        let maxY = max(minY, safeBottom - height)

        let clampedX = min(max(rect.origin.x, minX), maxX)
        let clampedY = min(max(rect.origin.y, minY), maxY)
        return CGRect(x: clampedX, y: clampedY, width: width, height: height)
    }

    /// Computes the optimal non-clipped frame and expansion direction (above / below / left / right)
    /// for a secondary panel anchored to `anchorRect` (for example the Hardware Keys button inside
    /// the floating menu bar), guaranteed to stay within `safeAreaInsets`.
    public static func popupPlacement(
        panelSize: CGSize,
        anchorRect: CGRect,
        menuRect: CGRect,
        in bounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        spacing: CGFloat = 10,
        margin: CGFloat = 10
    ) -> (frame: CGRect, direction: ScrcpyPopupDirection) {
        let safeLeft = bounds.minX + max(safeAreaInsets.left, margin)
        let safeRight = bounds.maxX - max(safeAreaInsets.right, margin)
        let safeTop = bounds.minY + max(safeAreaInsets.top, margin)
        let safeBottom = bounds.maxY - max(safeAreaInsets.bottom, margin)

        let safeWidth = max(40, safeRight - safeLeft)
        let safeHeight = max(40, safeBottom - safeTop)
        let fittedSize = CGSize(
            width: min(panelSize.width, safeWidth),
            height: min(panelSize.height, safeHeight)
        )

        let referenceRect = menuRect.isEmpty ? anchorRect : menuRect
        let spaceAbove = referenceRect.minY - safeTop
        let spaceBelow = safeBottom - referenceRect.maxY
        let spaceLeft = referenceRect.minX - safeLeft
        let spaceRight = safeRight - referenceRect.maxX

        let neededVertical = fittedSize.height + spacing
        let neededHorizontal = fittedSize.width + spacing

        let direction: ScrcpyPopupDirection
        let rawOrigin: CGPoint

        if spaceAbove >= neededVertical && spaceAbove >= spaceBelow {
            direction = .above
            rawOrigin = CGPoint(
                x: anchorRect.midX - fittedSize.width / 2.0,
                y: referenceRect.minY - fittedSize.height - spacing
            )
        } else if spaceBelow >= neededVertical {
            direction = .below
            rawOrigin = CGPoint(
                x: anchorRect.midX - fittedSize.width / 2.0,
                y: referenceRect.maxY + spacing
            )
        } else if spaceAbove >= spaceBelow && spaceAbove >= neededVertical * 0.7 {
            direction = .above
            rawOrigin = CGPoint(
                x: anchorRect.midX - fittedSize.width / 2.0,
                y: referenceRect.minY - fittedSize.height - spacing
            )
        } else if spaceLeft >= neededHorizontal && spaceLeft >= spaceRight {
            direction = .left
            rawOrigin = CGPoint(
                x: referenceRect.minX - fittedSize.width - spacing,
                y: anchorRect.midY - fittedSize.height / 2.0
            )
        } else if spaceRight >= neededHorizontal {
            direction = .right
            rawOrigin = CGPoint(
                x: referenceRect.maxX + spacing,
                y: anchorRect.midY - fittedSize.height / 2.0
            )
        } else if spaceAbove >= spaceBelow {
            direction = .above
            rawOrigin = CGPoint(
                x: anchorRect.midX - fittedSize.width / 2.0,
                y: referenceRect.minY - fittedSize.height - spacing
            )
        } else {
            direction = .below
            rawOrigin = CGPoint(
                x: anchorRect.midX - fittedSize.width / 2.0,
                y: referenceRect.maxY + spacing
            )
        }

        let clamped = clampedFloatingRect(
            CGRect(origin: rawOrigin, size: fittedSize),
            within: bounds,
            safeAreaInsets: safeAreaInsets,
            margin: margin
        )
        return (clamped, direction)
    }
}

// MARK: - Objective-C Bridge for Floating Bounds & Menu Sizing

@objc public final class ScrcpyIPadLayoutBridge: NSObject {
    @objc public static func clampedRect(
        _ rect: CGRect,
        withinBounds bounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        margin: CGFloat
    ) -> CGRect {
        IPadLayoutMetrics.clampedFloatingRect(
            rect,
            within: bounds,
            safeAreaInsets: safeAreaInsets,
            margin: margin
        )
    }

    @objc public static func maxMenuWidth(forWindowWidth windowWidth: CGFloat, isPad: Bool) -> CGFloat {
        if isPad {
            return min(740.0, max(320.0, windowWidth - 24.0))
        }
        return min(460.0, max(280.0, windowWidth - 10.0))
    }

    @objc public static func installPointerHover(on view: UIView) {
        if #available(iOS 13.4, *) {
            if view.interactions.contains(where: { $0 is UIPointerInteraction }) {
                return
            }
            if let button = view as? UIButton {
                button.isPointerInteractionEnabled = true
            } else {
                let interaction = UIPointerInteraction(delegate: ScrcpyHighlightPointerDelegate.shared)
                view.addInteraction(interaction)
            }
        }
    }
}

@available(iOS 13.4, *)
private final class ScrcpyHighlightPointerDelegate: NSObject, UIPointerInteractionDelegate {
    static let shared = ScrcpyHighlightPointerDelegate()

    func pointerInteraction(
        _ interaction: UIPointerInteraction,
        styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
        guard let view = interaction.view else { return nil }
        let targeted = UITargetedPreview(view: view)
        return UIPointerStyle(effect: .highlight(targeted))
    }
}

// MARK: - SwiftUI iPadOS Helpers

private struct AdaptiveIPadSheetSizingModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.presentationSizing(.form)
        } else {
            content
        }
    }
}

extension View {
    /// Applies clean form-sheet presentation sizing on iPadOS 18+ while remaining a no-op on earlier OS versions.
    func adaptiveIPadSheetSizing() -> some View {
        modifier(AdaptiveIPadSheetSizingModifier())
    }

    /// Adds pointer hover feedback for iPad trackpad/mouse without affecting touch behavior.
    func adaptivePointerHover(_ effect: HoverEffect = .highlight) -> some View {
        self.hoverEffect(effect)
    }
}
