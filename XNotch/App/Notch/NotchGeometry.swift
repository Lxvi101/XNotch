import AppKit
import SwiftUI

/// Shell geometry: `width` is the straight body; the top flares extend
/// `topCornerRadius` past it on each side.
struct NotchShellGeometry: VectorArithmetic {
    var width: CGFloat
    var height: CGFloat
    var topCornerRadius: CGFloat
    var bottomRadius: CGFloat

    var outerWidth: CGFloat { width + 2 * topCornerRadius }

    static let zero = NotchShellGeometry(width: 0, height: 0, topCornerRadius: 0, bottomRadius: 0)

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(
            width: lhs.width + rhs.width,
            height: lhs.height + rhs.height,
            topCornerRadius: lhs.topCornerRadius + rhs.topCornerRadius,
            bottomRadius: lhs.bottomRadius + rhs.bottomRadius
        )
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        Self(
            width: lhs.width - rhs.width,
            height: lhs.height - rhs.height,
            topCornerRadius: lhs.topCornerRadius - rhs.topCornerRadius,
            bottomRadius: lhs.bottomRadius - rhs.bottomRadius
        )
    }

    mutating func scale(by rhs: Double) {
        width *= rhs
        height *= rhs
        topCornerRadius *= rhs
        bottomRadius *= rhs
    }

    var magnitudeSquared: Double {
        Double(width * width + height * height + topCornerRadius * topCornerRadius + bottomRadius * bottomRadius)
    }
}

/// Additive, transient deformation on top of the resting geometry: pointer
/// attraction, press squash and drop impact.
struct NotchDeformation: VectorArithmetic {
    var width: CGFloat = 0
    var height: CGFloat = 0
    var offsetX: CGFloat = 0
    var shadow: CGFloat = 0

    static let zero = NotchDeformation()

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(width: lhs.width + rhs.width, height: lhs.height + rhs.height,
             offsetX: lhs.offsetX + rhs.offsetX, shadow: lhs.shadow + rhs.shadow)
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        Self(width: lhs.width - rhs.width, height: lhs.height - rhs.height,
             offsetX: lhs.offsetX - rhs.offsetX, shadow: lhs.shadow - rhs.shadow)
    }

    mutating func scale(by rhs: Double) {
        width *= rhs
        height *= rhs
        offsetX *= rhs
        shadow *= rhs
    }

    var magnitudeSquared: Double {
        Double(width * width + height * height + offsetX * offsetX + shadow * shadow)
    }

    func isClose(to other: Self) -> Bool {
        abs(width - other.width) < 0.2 && abs(height - other.height) < 0.2
            && abs(offsetX - other.offsetX) < 0.2 && abs(shadow - other.shadow) < 0.01
    }
}

enum NotchMetrics {
    static let fallbackNotchSize = CGSize(width: 200, height: 32)

    static let closedTopCornerRadius: CGFloat = 8
    static let closedBottomRadius: CGFloat = 14
    static let wingWidth: CGFloat = 58
    static let headphonesWingWidth: CGFloat = 66
    static let alertWingWidth: CGFloat = 92
    /// A message banner: the width the alert wings reach, and its name and
    /// one or two lines of text under the camera.
    static let messageWidth: CGFloat = 392
    static let messageAvatar: CGFloat = 46
    static let messageTextFont = NSFont.systemFont(ofSize: 12.5)

    static let dropZoneSize = CGSize(width: 372, height: 126)
    static let dropZoneTopCornerRadius: CGFloat = 16
    static let dropZoneBottomRadius: CGFloat = 30

    static let shelfSize = CGSize(width: 432, height: 140)
    static let shelfTopCornerRadius: CGFloat = 22
    static let shelfBottomRadius: CGFloat = 34

    /// The strip under the camera where the eyes sit, and their size.
    static let eyesStrip: CGFloat = 40
    static let eyesUnit: CGFloat = 46

    static let autoCollapseDelay: TimeInterval = 0.8
    static let wingsToastDuration: TimeInterval = 2.6
    static let headphonesToastDuration: TimeInterval = 4
    static let alertDuration: TimeInterval = 5

    /// Available height runs from the top of the display to the Dock or screen edge.
    static func pageLimit(notch: CGSize, availableHeight: CGFloat) -> CGFloat {
        max(0, availableHeight - notch.height - pageBottomPadding - 48)
    }

    /// Keep a stable canvas across page switches. The largest grid can sit below
    /// any resting surface, including a two-line notification.
    static func canvasSize(notch: CGSize, tallestPage: CGFloat) -> CGSize {
        let resting = [closed(notch), wings(notch), headphonesWings(notch), alertWings(notch),
                       mediaWings(notch), eyes(notch), message(notch, twoLines: true)]
        let grids = resting.flatMap { surface in
            [false, true].map { DestinationGrid(count: .max, resting: surface, iconOnly: $0).geometry }
        }
        let surfaces = grids + [shelf, media(notch), DropZoneLayout.geometry(faces: DropZoneLayout.maxFaces),
                                extensionPage(contentHeight: tallestPage, notch: notch)]
        // Allow for pointer pull, spring overshoot and the shadow below the shell.
        let width = surfaces.map(\.outerWidth).max() ?? 0
        let height = surfaces.map(\.height).max() ?? 0
        return CGSize(width: max(640, ceil(width / 2) * 2 + 160), height: ceil(height * 1.04) + 56)
    }

    /// The camera notch on `screen`, or on a display without one, the notch
    /// XNotch draws there.
    @MainActor
    static func notchSize(on screen: NSScreen, drawnHeight: DrawnNotchHeight) -> CGSize {
        if let camera = cameraNotchSize(on: screen) { return camera }
        switch drawnHeight {
        case .menuBar:
            // A hidden menu bar, or none (displays sharing one space), leaves no inset to measure.
            let menuBar = screen.frame.maxY - screen.visibleFrame.maxY
            return CGSize(width: fallbackNotchSize.width, height: menuBar > 0 ? menuBar : NSStatusBar.system.thickness)
        case .notch:
            let real = NSScreen.screens.lazy.compactMap(cameraNotchSize).first
            return CGSize(width: fallbackNotchSize.width, height: real?.height ?? fallbackNotchSize.height)
        }
    }

    static func cameraNotchSize(on screen: NSScreen) -> CGSize? {
        let top = screen.safeAreaInsets.top
        guard top > 0,
              let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea else { return nil }
        return CGSize(width: screen.frame.width - left.width - right.width, height: top)
    }

    static func closed(_ notch: CGSize) -> NotchShellGeometry {
        NotchShellGeometry(width: notch.width, height: notch.height,
                           topCornerRadius: closedTopCornerRadius, bottomRadius: closedBottomRadius)
    }

    static func wings(_ notch: CGSize) -> NotchShellGeometry {
        NotchShellGeometry(width: notch.width + 2 * wingWidth, height: notch.height,
                           topCornerRadius: closedTopCornerRadius, bottomRadius: closedBottomRadius)
    }

    static func headphonesWings(_ notch: CGSize) -> NotchShellGeometry {
        NotchShellGeometry(width: notch.width + 2 * headphonesWingWidth, height: notch.height,
                           topCornerRadius: closedTopCornerRadius, bottomRadius: closedBottomRadius)
    }

    static func alertWings(_ notch: CGSize) -> NotchShellGeometry {
        NotchShellGeometry(width: notch.width + 2 * alertWingWidth, height: notch.height,
                           topCornerRadius: closedTopCornerRadius, bottomRadius: closedBottomRadius)
    }

    static func message(_ notch: CGSize, text: String) -> NotchShellGeometry {
        let width = max(messageWidth, notch.width + 2 * alertWingWidth)
        let fits = (text as NSString).size(withAttributes: [.font: messageTextFont]).width <= messageTextWidth(width)
        return message(notch, twoLines: !fits)
    }

    private static func message(_ notch: CGSize, twoLines: Bool) -> NotchShellGeometry {
        NotchShellGeometry(width: max(messageWidth, notch.width + 2 * alertWingWidth),
                           height: notch.height + (twoLines ? 62 : 46),
                           topCornerRadius: 14, bottomRadius: 30)
    }

    /// From the edge of the body: the gap, then the picture, then the words.
    static let messageInset: CGFloat = 16

    static func messageTextWidth(_ bodyWidth: CGFloat) -> CGFloat {
        bodyWidth - 2 * messageInset - messageAvatar - 12 - 4
    }

    static func mediaWings(_ notch: CGSize) -> NotchShellGeometry {
        NotchShellGeometry(width: notch.width + 2 * MediaLayout.wingWidth, height: notch.height,
                           topCornerRadius: closedTopCornerRadius, bottomRadius: closedBottomRadius)
    }

    static func eyes(_ notch: CGSize) -> NotchShellGeometry {
        NotchShellGeometry(width: notch.width + 40, height: notch.height + eyesStrip,
                           topCornerRadius: 12, bottomRadius: 24)
    }

    static func media(_ notch: CGSize) -> NotchShellGeometry {
        NotchShellGeometry(width: MediaLayout.openWidth, height: MediaLayout.openHeight(notch),
                           topCornerRadius: shelfTopCornerRadius, bottomRadius: shelfBottomRadius)
    }

    static let dropZone = NotchShellGeometry(
        width: dropZoneSize.width, height: dropZoneSize.height,
        topCornerRadius: dropZoneTopCornerRadius, bottomRadius: dropZoneBottomRadius
    )

    static let shelf = NotchShellGeometry(
        width: shelfSize.width, height: shelfSize.height,
        topCornerRadius: shelfTopCornerRadius, bottomRadius: shelfBottomRadius
    )

    /// Space below an extension page's content, matching the shelf.
    static let pageBottomPadding: CGFloat = 10

    static func extensionPage(contentHeight: CGFloat, notch: CGSize) -> NotchShellGeometry {
        NotchShellGeometry(width: shelfSize.width, height: notch.height + contentHeight + pageBottomPadding,
                           topCornerRadius: shelfTopCornerRadius, bottomRadius: shelfBottomRadius)
    }
}
