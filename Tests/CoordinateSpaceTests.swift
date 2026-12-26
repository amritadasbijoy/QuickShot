import XCTest
@testable import QuickShot

final class CoordinateSpaceTests: XCTestCase {
    // 2x main display: 1440 x 900 points -> 2880 x 1800 pixels
    private let primaryHeight: CGFloat = 900
    private var mainDisplay: DisplayGeometry {
        DisplayGeometry(
            displayID: 1,
            appKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            scale: 2.0,
            primaryDisplayHeight: primaryHeight
        )
    }

    // 1x secondary display: 1920 x 1080 points -> 1920 x 1080 pixels
    private func secondaryDisplay(appKitOrigin: CGPoint) -> DisplayGeometry {
        DisplayGeometry(
            displayID: 2,
            appKitFrame: CGRect(origin: appKitOrigin, size: CGSize(width: 1920, height: 1080)),
            scale: 1.0,
            primaryDisplayHeight: primaryHeight
        )
    }

    // MARK: - Main 2x Display

    func testMainDisplayCapturePixelSize() {
        XCTAssertEqual(mainDisplay.capturePixelSize, CGSize(width: 2880, height: 1800))
        XCTAssertEqual(mainDisplay.quartzFrame, CGRect(x: 0, y: 0, width: 1440, height: 900))
    }

    func testMainDisplayLocalAppKitToImagePixelsAndRoundTrip() {
        // Rect near top-left in AppKit local points: x=100, y=700, w=200, h=150
        // Top edge in AppKit is 850 -> top-left Y in points is 900 - 850 = 50 -> 100 px
        let localRect = CGRect(x: 100, y: 700, width: 200, height: 150)
        let pixels = CoordinateSpace.localAppKitToImagePixels(localRect, in: mainDisplay)

        XCTAssertEqual(pixels, CGRect(x: 200, y: 100, width: 400, height: 300))

        let roundTrip = CoordinateSpace.imagePixelsToLocalAppKit(pixels, in: mainDisplay)
        XCTAssertEqual(roundTrip, localRect)
    }

    func testSelectionClampedToSingleDisplay() {
        // Selection spills outside the right and bottom edges of mainDisplay
        let oversized = CGRect(x: 1400, y: -50, width: 200, height: 150)
        let pixels = CoordinateSpace.localAppKitToImagePixels(oversized, in: mainDisplay)
        // Clamped local rect: x=1400, y=0, w=40, h=100 -> topLeftY = 900 - 100 = 800
        XCTAssertEqual(pixels, CGRect(x: 2800, y: 1600, width: 80, height: 200))
    }

    // MARK: - Secondary 1x Display Placed LEFT of Main 2x Display

    func testSecondary1xPlacedLeft() {
        // Top-aligned with primary: AppKit origin (-1920, -180) so maxY = 900
        let left = secondaryDisplay(appKitOrigin: CGPoint(x: -1920, y: -180))
        XCTAssertEqual(left.capturePixelSize, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(left.quartzFrame, CGRect(x: -1920, y: 0, width: 1920, height: 1080))

        // A window on the left display at Quartz global (-1820, 100, 500, 400)
        let scWindowFrame = CGRect(x: -1820, y: 100, width: 500, height: 400)
        let pixels = CoordinateSpace.quartzGlobalToImagePixels(scWindowFrame, in: left)
        XCTAssertEqual(pixels, CGRect(x: 100, y: 100, width: 500, height: 400))

        // Local AppKit rect for overlay highlight:
        // localAppKit y = 1080 - (100 + 400) = 580
        let localAppKit = CoordinateSpace.quartzGlobalToLocalAppKit(scWindowFrame, in: left)
        XCTAssertEqual(localAppKit, CGRect(x: 100, y: 580, width: 500, height: 400))

        // Converting that local AppKit rect back to pixels yields the exact same pixels
        XCTAssertEqual(CoordinateSpace.localAppKitToImagePixels(localAppKit, in: left), pixels)
        XCTAssertEqual(CoordinateSpace.imagePixelsToQuartzGlobal(pixels, in: left), scWindowFrame)
    }

    // MARK: - Secondary 1x Display Placed RIGHT of Main 2x Display

    func testSecondary1xPlacedRight() {
        // Bottom-aligned with primary: AppKit origin (1440, 0) so maxY = 1080
        let right = secondaryDisplay(appKitOrigin: CGPoint(x: 1440, y: 0))
        XCTAssertEqual(right.capturePixelSize, CGSize(width: 1920, height: 1080))
        // Quartz Y = 900 - 1080 = -180
        XCTAssertEqual(right.quartzFrame, CGRect(x: 1440, y: -180, width: 1920, height: 1080))

        // Window on the right display at Quartz global (1540, -80, 600, 300)
        // Local top-left offset: x = 100, y = -80 - (-180) = 100
        let scWindowFrame = CGRect(x: 1540, y: -80, width: 600, height: 300)
        let pixels = CoordinateSpace.quartzGlobalToImagePixels(scWindowFrame, in: right)
        XCTAssertEqual(pixels, CGRect(x: 100, y: 100, width: 600, height: 300))

        let localAppKit = CoordinateSpace.quartzGlobalToLocalAppKit(scWindowFrame, in: right)
        XCTAssertEqual(localAppKit, CGRect(x: 100, y: 680, width: 600, height: 300))
        XCTAssertEqual(CoordinateSpace.localAppKitToImagePixels(localAppKit, in: right), pixels)
        XCTAssertEqual(CoordinateSpace.imagePixelsToQuartzGlobal(pixels, in: right), scWindowFrame)
    }

    // MARK: - Secondary 1x Display Placed ABOVE Main 2x Display

    func testSecondary1xPlacedAbove() {
        // Directly above primary: AppKit origin (0, 900), maxY = 1980
        let above = secondaryDisplay(appKitOrigin: CGPoint(x: 0, y: 900))
        // Quartz Y = 900 - 1980 = -1080
        XCTAssertEqual(above.quartzFrame, CGRect(x: 0, y: -1080, width: 1920, height: 1080))

        // Window near bottom-left of the above display in Quartz: (50, -300, 400, 200)
        // Local top-left Y = -300 - (-1080) = 780
        let scWindowFrame = CGRect(x: 50, y: -300, width: 400, height: 200)
        let pixels = CoordinateSpace.quartzGlobalToImagePixels(scWindowFrame, in: above)
        XCTAssertEqual(pixels, CGRect(x: 50, y: 780, width: 400, height: 200))

        // Local AppKit Y = 1080 - (780 + 200) = 100
        let localAppKit = CoordinateSpace.quartzGlobalToLocalAppKit(scWindowFrame, in: above)
        XCTAssertEqual(localAppKit, CGRect(x: 50, y: 100, width: 400, height: 200))
        XCTAssertEqual(CoordinateSpace.localAppKitToImagePixels(localAppKit, in: above), pixels)
        XCTAssertEqual(CoordinateSpace.imagePixelsToQuartzGlobal(pixels, in: above), scWindowFrame)
    }

    // MARK: - Secondary 1x Display Placed BELOW Main 2x Display

    func testSecondary1xPlacedBelow() {
        // Directly below primary: AppKit origin (0, -1080), maxY = 0
        let below = secondaryDisplay(appKitOrigin: CGPoint(x: 0, y: -1080))
        // Quartz Y = 900 - 0 = 900
        XCTAssertEqual(below.quartzFrame, CGRect(x: 0, y: 900, width: 1920, height: 1080))

        // Window on the below display in Quartz: (200, 1000, 300, 250)
        // Local top-left Y = 1000 - 900 = 100
        let scWindowFrame = CGRect(x: 200, y: 1000, width: 300, height: 250)
        let pixels = CoordinateSpace.quartzGlobalToImagePixels(scWindowFrame, in: below)
        XCTAssertEqual(pixels, CGRect(x: 200, y: 100, width: 300, height: 250))

        // Local AppKit Y = 1080 - (100 + 250) = 730
        let localAppKit = CoordinateSpace.quartzGlobalToLocalAppKit(scWindowFrame, in: below)
        XCTAssertEqual(localAppKit, CGRect(x: 200, y: 730, width: 300, height: 250))
        XCTAssertEqual(CoordinateSpace.localAppKitToImagePixels(localAppKit, in: below), pixels)
        XCTAssertEqual(CoordinateSpace.imagePixelsToQuartzGlobal(pixels, in: below), scWindowFrame)
    }

    // MARK: - Point Conversions & Display Lookup

    func testGlobalPointLookupAcrossAllPlacements() {
        let left = secondaryDisplay(appKitOrigin: CGPoint(x: -1920, y: -180))
        let displays = [mainDisplay, left]

        let onMain = CoordinateSpace.display(containingAppKitPoint: CGPoint(x: 500, y: 400), in: displays)
        XCTAssertEqual(onMain?.displayID, mainDisplay.displayID)

        let onLeft = CoordinateSpace.display(containingAppKitPoint: CGPoint(x: -500, y: 100), in: displays)
        XCTAssertEqual(onLeft?.displayID, left.displayID)
    }

    func testPointAppKitQuartzRoundTrip() {
        let pt = CGPoint(x: 320, y: 150)
        let quartz = CoordinateSpace.appKitGlobalToQuartzGlobal(pt, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(quartz, CGPoint(x: 320, y: 750))
        XCTAssertEqual(
            CoordinateSpace.quartzGlobalToAppKitGlobal(quartz, primaryDisplayHeight: primaryHeight),
            pt
        )
    }
}
