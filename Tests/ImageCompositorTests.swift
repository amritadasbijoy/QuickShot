import AppKit
import CoreGraphics
import ImageIO
import XCTest
@testable import QuickShot

final class ImageCompositorTests: XCTestCase {

    func testSolidRedactionDestroysOriginalPixelsInExportedPNG() throws {
        // Base image: bright red (255, 0, 0) across 200x200
        let base = makeSolidImage(width: 200, height: 200, r: 1.0, g: 0.0, b: 0.0)

        // Solid black redaction over center 100x100 (top-left origin: 50, 50, 100, 100)
        var style = AnnotationStyle.defaultRed
        style.color = CodableColor(red: 0, green: 0, blue: 0, alpha: 1)
        let redaction = AnnotationElement(
            frame: CGRect(x: 50, y: 50, width: 100, height: 100),
            style: style,
            kind: .redaction(mode: .solid, intensity: 1.0)
        )
        let doc = AnnotationDocument(elements: [redaction])

        let rendered = ImageCompositor.render(baseImage: base, document: doc)
        let pngData = try StillCaptureEngine.encodePNG(image: rendered)

        // Decode exported PNG back into pixels and inspect center pixel (100, 100) and outside pixel (10, 10)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))

        XCTAssertEqual(decoded.width, 200)
        XCTAssertEqual(decoded.height, 200)

        let centerRGBA = samplePixel(decoded, x: 100, y: 100)
        XCTAssertEqual(centerRGBA.r, 0, "Original red pixels must be completely gone inside solid redaction")
        XCTAssertEqual(centerRGBA.g, 0)
        XCTAssertEqual(centerRGBA.b, 0)

        let outsideRGBA = samplePixel(decoded, x: 10, y: 10)
        XCTAssertGreaterThan(outsideRGBA.r, 240, "Pixels outside redaction should remain red")
    }

    func testNonDestructiveCropKeepsOriginalAnnotationCoordinates() {
        let base = makeSolidImage(width: 400, height: 300, r: 1, g: 1, b: 1)
        var style = AnnotationStyle.defaultRed
        style.color = CodableColor(red: 0, green: 0, blue: 1, alpha: 1)
        let redaction = AnnotationElement(
            frame: CGRect(x: 120, y: 120, width: 40, height: 40),
            style: style,
            kind: .redaction(mode: .solid, intensity: 1.0)
        )
        let doc = AnnotationDocument(
            cropRect: CGRect(x: 100, y: 100, width: 100, height: 100),
            elements: [redaction]
        )

        let rendered = ImageCompositor.render(baseImage: base, document: doc)
        XCTAssertEqual(rendered.width, 100)
        XCTAssertEqual(rendered.height, 100)

        // Annotation at (120, 120) should now appear at (20, 20) in the cropped image
        let pixel = samplePixel(rendered, x: 30, y: 30)
        XCTAssertGreaterThan(pixel.b, 200)
        XCTAssertLessThan(pixel.r, 20)
    }

    func testBackgroundFramingAspectRatiosAndPadding() {
        let base = makeSolidImage(width: 200, height: 100, r: 0.2, g: 0.8, b: 0.3)

        var bg = BackgroundStyle.defaultPreset
        bg.isEnabled = true
        bg.padding = 50
        bg.aspectRatio = .ratio1x1
        bg.fill = .solid(CodableColor(red: 0.1, green: 0.1, blue: 0.9, alpha: 1))

        let doc = AnnotationDocument(background: bg)
        let rendered = ImageCompositor.render(baseImage: base, document: doc)

        // Base 200 + 100 padding = 300; 1:1 aspect ratio expands height to 300
        XCTAssertEqual(rendered.width, 300)
        XCTAssertEqual(rendered.height, 300)

        // Corner pixel should match the solid blue background
        let corner = samplePixel(rendered, x: 5, y: 5)
        XCTAssertGreaterThan(corner.b, 200)
    }

    func testAutoBalanceTrimsUnevenMargins() {
        // 200x200 white image with a dark box placed unevenly: left=10, top=10, right=60, bottom=60
        let ctx = CGContext(
            data: nil,
            width: 200,
            height: 200,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        // CG bottom-left rect: x=10..140, y=60..190 -> top-left margins: left=10, top=10, right=60, bottom=60
        ctx.fill(CGRect(x: 10, y: 60, width: 130, height: 130))
        let uneven = ctx.makeImage()!

        let balanced = ImageCompositor.autoBalanceMargins(of: uneven)
        // Trims 50px off right and 50px off bottom -> 150x150
        XCTAssertEqual(balanced.width, 150)
        XCTAssertEqual(balanced.height, 150)
    }

    // MARK: - Helpers

    private func makeSolidImage(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func samplePixel(_ image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let w = image.width
        let h = image.height
        let bytesPerRow = w * 4
        var buffer = [UInt8](repeating: 0, count: h * bytesPerRow)
        let ctx = CGContext(
            data: &buffer,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let idx = y * bytesPerRow + x * 4
        return (buffer[idx], buffer[idx + 1], buffer[idx + 2], buffer[idx + 3])
    }
}
