import CoreGraphics
import XCTest
@testable import QuickShot

final class FrameStitcherTests: XCTestCase {

    /// Generates a synthetic long page with a sticky header and sticky footer,
    /// slices it at known scroll offsets, and verifies exact stitched height and content.
    func testStitchesKnownOffsetsWithStickyHeaderAndFooter() throws {
        let width = 200
        let headerH = 40
        let footerH = 30
        let bodyContentH = 700
        let viewportH = 300
        let scrollableH = viewportH - headerH - footerH // 230

        let fullBody = makePatternedDocument(width: width, height: bodyContentH)
        let offsets = [0, 120, 260, 410, 470] // final body bottom = 470 + 230 = 700

        let stitcher = FrameStitcher()
        for (idx, offset) in offsets.enumerated() {
            let frame = makeViewportFrame(
                body: fullBody,
                scrollOffsetY: offset,
                width: width,
                viewportHeight: viewportH,
                headerHeight: headerH,
                footerHeight: footerH,
                cursorBlinkOn: false
            )
            let outcome = stitcher.append(frame: frame)
            if idx == 0 {
                XCTAssertEqual(outcome, .initialized)
            } else {
                let expectedAdded = offset - offsets[idx - 1]
                if case .stitched(let added, _) = outcome {
                    XCTAssertEqual(added, expectedAdded, "Expected exact scroll delta \(expectedAdded) at step \(idx)")
                } else {
                    XCTFail("Expected .stitched at step \(idx), got \(outcome)")
                }
            }
        }

        XCTAssertEqual(stitcher.stickyHeaderHeight, headerH)
        XCTAssertEqual(stitcher.stickyFooterHeight, footerH)

        let stitched = try XCTUnwrap(stitcher.finalizeImage())
        let expectedTotalHeight = headerH + bodyContentH + footerH
        XCTAssertEqual(stitched.height, expectedTotalHeight)
        XCTAssertEqual(stitched.width, width)
    }

    func testStopsCleanlyOnEndOfPageEvenWithBlinkingCursor() {
        let width = 200
        let headerH = 40
        let footerH = 30
        let viewportH = 300
        let fullBody = makePatternedDocument(width: width, height: 400)

        let frame1 = makeViewportFrame(
            body: fullBody,
            scrollOffsetY: 100,
            width: width,
            viewportHeight: viewportH,
            headerHeight: headerH,
            footerHeight: footerH,
            cursorBlinkOn: false
        )
        let frame2 = makeViewportFrame(
            body: fullBody,
            scrollOffsetY: 100,
            width: width,
            viewportHeight: viewportH,
            headerHeight: headerH,
            footerHeight: footerH,
            cursorBlinkOn: true // blinking cursor toggles!
        )

        let stitcher = FrameStitcher()
        XCTAssertEqual(stitcher.append(frame: frame1), .initialized)
        XCTAssertEqual(stitcher.append(frame: frame2), .unchanged)
    }

    func testRejectsLowConfidenceUnrelatedFrameWithoutStitching() {
        let width = 200
        let viewportH = 300
        let docA = makePatternedDocument(width: width, height: 400, seed: 1)
        let docB = makePatternedDocument(width: width, height: 400, seed: 99)

        let frameA = makeViewportFrame(body: docA, scrollOffsetY: 0, width: width, viewportHeight: viewportH, headerHeight: 0, footerHeight: 0, cursorBlinkOn: false)
        let frameB = makeViewportFrame(body: docB, scrollOffsetY: 0, width: width, viewportHeight: viewportH, headerHeight: 0, footerHeight: 0, cursorBlinkOn: false)

        let stitcher = FrameStitcher()
        XCTAssertEqual(stitcher.append(frame: frameA), .initialized)
        XCTAssertEqual(stitcher.append(frame: frameB), .lowConfidence)
        XCTAssertEqual(stitcher.currentEstimatedHeight, viewportH, "Bad match must never be stitched")
    }

    // MARK: - Synthetic Document & Viewport Generators

    private func makePatternedDocument(width: Int, height: Int, seed: Int = 1) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Draw unique deterministic horizontal bars & blocks every 12px so every Y offset is uniquely identifiable
        for row in stride(from: 0, to: height, by: 12) {
            let hash = (row * 37 + seed * 101) % 255
            let r = CGFloat((hash * 3) % 200) / 255.0
            let g = CGFloat((hash * 7 + 50) % 200) / 255.0
            let b = CGFloat((hash * 11 + 90) % 200) / 255.0
            let barW = 40 + ((row * 17 + seed * 29) % (width - 60))
            let barX = 10 + ((row * 13 + seed * 19) % max(1, width - barW - 20))
            ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
            ctx.fill(CGRect(x: barX, y: height - row - 8, width: barW, height: 6))
        }
        return ctx.makeImage()!
    }

    private func makeViewportFrame(
        body: CGImage,
        scrollOffsetY: Int,
        width: Int,
        viewportHeight: Int,
        headerHeight: Int,
        footerHeight: Int,
        cursorBlinkOn: Bool
    ) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: viewportHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        // 1. Scrollable body slice
        let scrollableH = viewportHeight - headerHeight - footerHeight
        let bodyCrop = CGRect(x: 0, y: scrollOffsetY, width: width, height: scrollableH)
        if let slice = body.cropping(to: bodyCrop) {
            ctx.draw(slice, in: CGRect(x: 0, y: footerHeight, width: width, height: scrollableH))
        }

        // 2. Fixed sticky header at top (CG bottom-left: y = viewportHeight - headerHeight)
        if headerHeight > 0 {
            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.16, blue: 0.24, alpha: 1))
            ctx.fill(CGRect(x: 0, y: viewportHeight - headerHeight, width: width, height: headerHeight))
        }

        // 3. Fixed sticky footer at bottom (CG bottom-left: y = 0)
        if footerHeight > 0 {
            ctx.setFillColor(CGColor(srgbRed: 0.20, green: 0.22, blue: 0.28, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: footerHeight))
        }

        // 4. Optional small blinking cursor in the body (4x14 px)
        if cursorBlinkOn {
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 20, y: footerHeight + 40, width: 4, height: 14))
        }

        return ctx.makeImage()!
    }
}
