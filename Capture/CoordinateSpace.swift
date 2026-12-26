import AppKit
import CoreGraphics
import Foundation

/// Immutable geometric description of a single display.
/// All coordinate conversions in QuickShot go through `CoordinateSpace`.
struct DisplayGeometry: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    /// Display frame in AppKit global points (bottom-left origin of primary display).
    let appKitFrame: CGRect
    /// Backing scale factor of this display (e.g. 2.0 for Retina, 1.0 for standard).
    let scale: CGFloat
    /// Height in points of the primary display (used to flip between AppKit and Quartz/SCK).
    let primaryDisplayHeight: CGFloat

    /// Display frame in Quartz / ScreenCaptureKit global points (top-left origin of primary display).
    var quartzFrame: CGRect {
        CoordinateSpace.appKitGlobalToQuartzGlobal(appKitFrame, primaryDisplayHeight: primaryDisplayHeight)
    }

    /// Output pixel dimensions for capturing this display (`points * scale`).
    var capturePixelSize: CGSize {
        CGSize(
            width: (appKitFrame.width * scale).rounded(),
            height: (appKitFrame.height * scale).rounded()
        )
    }

    /// Bounds of this display in its own local point space.
    var localPointBounds: CGRect {
        CGRect(origin: .zero, size: appKitFrame.size)
    }

    /// Bounds of this display in its own image pixel space (top-left origin).
    var pixelBounds: CGRect {
        CGRect(origin: .zero, size: capturePixelSize)
    }

    @MainActor
    static func from(screen: NSScreen, primaryDisplayHeight: CGFloat) -> DisplayGeometry? {
        guard let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return DisplayGeometry(
            displayID: CGDirectDisplayID(screenNumber.uint32Value),
            appKitFrame: screen.frame,
            scale: screen.backingScaleFactor,
            primaryDisplayHeight: primaryDisplayHeight
        )
    }

    @MainActor
    static func allCurrentDisplays() -> [DisplayGeometry] {
        let screens = NSScreen.screens
        guard let primaryHeight = primaryDisplayHeight(for: screens) else {
            return []
        }
        return screens.compactMap { DisplayGeometry.from(screen: $0, primaryDisplayHeight: primaryHeight) }
    }

    @MainActor
    static func primaryDisplayHeight(for screens: [NSScreen] = NSScreen.screens) -> CGFloat? {
        if let primary = screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return screens.first?.frame.height
    }
}

/// The single source of truth for every coordinate conversion in QuickShot.
///
/// Conventions:
/// - **AppKit global points**: origin at bottom-left of primary display, +Y up.
/// - **Quartz / ScreenCaptureKit global points**: origin at top-left of primary display, +Y down.
/// - **Display-local AppKit points**: origin at bottom-left of the display, +Y up.
/// - **Image pixels**: origin at top-left of the display's captured image, +Y down, scaled by `display.scale`.
enum CoordinateSpace {

    // MARK: - Global AppKit <-> Global Quartz (ScreenCaptureKit)

    static func appKitGlobalToQuartzGlobal(_ point: CGPoint, primaryDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    static func quartzGlobalToAppKitGlobal(_ point: CGPoint, primaryDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    static func appKitGlobalToQuartzGlobal(_ rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        let std = rect.standardized
        return CGRect(
            x: std.minX,
            y: primaryDisplayHeight - std.maxY,
            width: std.width,
            height: std.height
        )
    }

    static func quartzGlobalToAppKitGlobal(_ rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        let std = rect.standardized
        return CGRect(
            x: std.minX,
            y: primaryDisplayHeight - std.maxY,
            width: std.width,
            height: std.height
        )
    }

    // MARK: - Global AppKit <-> Display-Local AppKit

    static func appKitGlobalToLocal(_ point: CGPoint, in display: DisplayGeometry) -> CGPoint {
        CGPoint(
            x: point.x - display.appKitFrame.minX,
            y: point.y - display.appKitFrame.minY
        )
    }

    static func localAppKitToGlobal(_ point: CGPoint, in display: DisplayGeometry) -> CGPoint {
        CGPoint(
            x: point.x + display.appKitFrame.minX,
            y: point.y + display.appKitFrame.minY
        )
    }

    static func appKitGlobalToLocal(_ rect: CGRect, in display: DisplayGeometry) -> CGRect {
        let std = rect.standardized
        return CGRect(
            x: std.minX - display.appKitFrame.minX,
            y: std.minY - display.appKitFrame.minY,
            width: std.width,
            height: std.height
        )
    }

    static func localAppKitToGlobal(_ rect: CGRect, in display: DisplayGeometry) -> CGRect {
        let std = rect.standardized
        return CGRect(
            x: std.minX + display.appKitFrame.minX,
            y: std.minY + display.appKitFrame.minY,
            width: std.width,
            height: std.height
        )
    }

    // MARK: - Display-Local AppKit <-> Image Pixels (Top-Left Origin)

    static func localAppKitToImagePixels(_ point: CGPoint, in display: DisplayGeometry) -> CGPoint {
        let topLeftY = display.appKitFrame.height - point.y
        return CGPoint(
            x: (point.x * display.scale).rounded(),
            y: (topLeftY * display.scale).rounded()
        )
    }

    static func imagePixelsToLocalAppKit(_ point: CGPoint, in display: DisplayGeometry) -> CGPoint {
        let localX = point.x / display.scale
        let localY = display.appKitFrame.height - (point.y / display.scale)
        return CGPoint(x: localX, y: localY)
    }

    /// Converts a display-local AppKit rect (bottom-left origin, points) into
    /// top-left image pixel coordinates clamped to the display's pixel bounds.
    static func localAppKitToImagePixels(_ rect: CGRect, in display: DisplayGeometry) -> CGRect {
        let clampedLocal = clampToDisplay(rect, in: display)
        guard !clampedLocal.isEmpty else { return .zero }

        let topLeftY = display.appKitFrame.height - clampedLocal.maxY
        let rawPixels = CGRect(
            x: (clampedLocal.minX * display.scale).rounded(),
            y: (topLeftY * display.scale).rounded(),
            width: (clampedLocal.width * display.scale).rounded(),
            height: (clampedLocal.height * display.scale).rounded()
        )
        return clampPixelRect(rawPixels, to: display)
    }

    static func imagePixelsToLocalAppKit(_ pixelRect: CGRect, in display: DisplayGeometry) -> CGRect {
        let std = pixelRect.standardized
        let widthPts = std.width / display.scale
        let heightPts = std.height / display.scale
        let xPts = std.minX / display.scale
        let yPts = display.appKitFrame.height - (std.maxY / display.scale)
        return CGRect(x: xPts, y: yPts, width: widthPts, height: heightPts)
    }

    // MARK: - Quartz Global (ScreenCaptureKit) <-> Display-Local AppKit & Image Pixels

    static func quartzGlobalToLocalAppKit(_ rect: CGRect, in display: DisplayGeometry) -> CGRect {
        let appKitGlobal = quartzGlobalToAppKitGlobal(rect, primaryDisplayHeight: display.primaryDisplayHeight)
        return appKitGlobalToLocal(appKitGlobal, in: display)
    }

    static func quartzGlobalToImagePixels(_ rect: CGRect, in display: DisplayGeometry) -> CGRect {
        let std = rect.standardized
        let qFrame = display.quartzFrame
        let clipped = std.intersection(qFrame)
        guard !clipped.isNull, !clipped.isEmpty else { return .zero }

        let localX = clipped.minX - qFrame.minX
        let localY = clipped.minY - qFrame.minY
        let rawPixels = CGRect(
            x: (localX * display.scale).rounded(),
            y: (localY * display.scale).rounded(),
            width: (clipped.width * display.scale).rounded(),
            height: (clipped.height * display.scale).rounded()
        )
        return clampPixelRect(rawPixels, to: display)
    }

    static func imagePixelsToQuartzGlobal(_ pixelRect: CGRect, in display: DisplayGeometry) -> CGRect {
        let std = pixelRect.standardized
        let qFrame = display.quartzFrame
        return CGRect(
            x: qFrame.minX + std.minX / display.scale,
            y: qFrame.minY + std.minY / display.scale,
            width: std.width / display.scale,
            height: std.height / display.scale
        )
    }

    // MARK: - Clamping & Display Lookup

    /// Clamps a display-local AppKit rect to the display's point bounds so selections
    /// never spill across displays.
    static func clampToDisplay(_ localRect: CGRect, in display: DisplayGeometry) -> CGRect {
        let std = localRect.standardized
        let clipped = std.intersection(display.localPointBounds)
        return clipped.isNull ? .zero : clipped
    }

    /// Clamps a pixel rect to the display's integer pixel bounds.
    static func clampPixelRect(_ pixelRect: CGRect, to display: DisplayGeometry) -> CGRect {
        let std = pixelRect.standardized
        let clipped = std.intersection(display.pixelBounds)
        return clipped.isNull ? .zero : clipped
    }

    /// Finds the display containing a given AppKit global point.
    static func display(containingAppKitPoint point: CGPoint, in displays: [DisplayGeometry]) -> DisplayGeometry? {
        displays.first { $0.appKitFrame.contains(point) }
    }
}
