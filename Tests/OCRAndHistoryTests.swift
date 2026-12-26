import AppKit
import CoreGraphics
import XCTest
@testable import QuickShot

final class OCRAndHistoryTests: XCTestCase {

    // MARK: - Offline Vision OCR Tests

    func testVisionOCRExtractsCodeAndUITextOffline() async throws {
        let image = makeRenderedTextImage(
            lines: [
                "func helloWorld() {",
                "    return 42",
                "}"
            ],
            size: CGSize(width: 800, height: 260)
        )

        let service = VisionOCRService()
        let extracted = try await service.recognizeText(in: image, usesLanguageCorrection: false)

        XCTAssertTrue(extracted.contains("helloWorld"), "Expected 'helloWorld' in OCR output, got: \(extracted)")
        XCTAssertTrue(extracted.contains("42"), "Expected '42' in OCR output, got: \(extracted)")
    }

    func testVisionOCRThrowsNoTextFoundOnBlankImage() async {
        let blank = makeSolidImage(width: 200, height: 100, color: .white)
        let service = VisionOCRService()

        do {
            _ = try await service.recognizeText(in: blank, usesLanguageCorrection: false)
            XCTFail("Expected OCRError.noTextFound for blank image")
        } catch let error as OCRError {
            if case .noTextFound = error {
                // expected
            } else {
                XCTFail("Unexpected OCRError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - HistoryStore Tests

    @MainActor
    func testHistoryPersistsAcrossReloadsAndSkipsCorruptOrMissingEntries() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShotHistoryTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = HistoryStore(baseDirectory: tempDir)
        let img = makeSolidImage(width: 64, height: 64, color: .systemBlue)
        let result = CapturedImageResult(id: UUID(), createdAt: Date(), image: img, scale: 2.0, displayID: 1)

        let saved = try store.saveImageCapture(result, maxSizeMB: 100, maxAgeDays: 30)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertFalse(saved.fileName.contains("/"), "fileName must be relative")
        XCTAssertFalse(saved.thumbnailName.contains("/"), "thumbnailName must be relative")

        // Inject one corrupt entry and one entry pointing to a missing file into history.json
        let indexURL = tempDir.appendingPathComponent("history.json")
        let existingData = try Data(contentsOf: indexURL)
        var jsonArray = try XCTUnwrap(JSONSerialization.jsonObject(with: existingData) as? [Any])
        jsonArray.append(["broken": true])
        jsonArray.append([
            "id": UUID().uuidString,
            "schemaVersion": 1,
            "createdAt": "2026-01-01T00:00:00Z",
            "kind": "image",
            "fileName": "missing-file.png",
            "thumbnailName": "missing-thumb.png",
            "pixelSize": [64, 64],
            "scale": 2.0
        ])
        let patched = try JSONSerialization.data(withJSONObject: jsonArray)
        try patched.write(to: indexURL)

        // Reload in a fresh store instance (simulating restart)
        let reloaded = HistoryStore(baseDirectory: tempDir)
        XCTAssertEqual(reloaded.items.count, 1)
        XCTAssertEqual(reloaded.items.first?.id, saved.id)
    }

    @MainActor
    func testHistoryAgeLimitRemovesExpiredItems() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShotHistoryAgeTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = HistoryStore(baseDirectory: tempDir)
        let img = makeSolidImage(width: 32, height: 32, color: .systemGreen)

        let oldDate = Date().addingTimeInterval(-40 * 86_400) // 40 days ago
        let recentDate = Date()

        let oldResult = CapturedImageResult(id: UUID(), createdAt: oldDate, image: img, scale: 1.0, displayID: 1)
        let newResult = CapturedImageResult(id: UUID(), createdAt: recentDate, image: img, scale: 1.0, displayID: 1)

        _ = try store.saveImageCapture(oldResult, maxSizeMB: 100, maxAgeDays: 90)
        _ = try store.saveImageCapture(newResult, maxSizeMB: 100, maxAgeDays: 30)

        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items.first?.id, newResult.id)
    }

    // MARK: - Helpers

    private func makeSolidImage(width: Int, height: Int, color: NSColor) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func makeRenderedTextImage(lines: [String], size: CGSize) -> CGImage {
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 36, weight: .semibold),
            .foregroundColor: NSColor.black
        ]
        var y = size.height - 64
        for line in lines {
            (line as NSString).draw(at: NSPoint(x: 32, y: y), withAttributes: attrs)
            y -= 52
        }
        image.unlockFocus()
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    }
}
