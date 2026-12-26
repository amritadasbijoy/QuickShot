import XCTest
@testable import QuickShot

final class AnnotationDocumentTests: XCTestCase {

    func testDeletingStep2RenumbersRemainingSteps() {
        let step1 = AnnotationElement(frame: CGRect(x: 10, y: 10, width: 40, height: 40), style: .defaultRed, kind: .counter)
        let step2 = AnnotationElement(frame: CGRect(x: 60, y: 10, width: 40, height: 40), style: .defaultRed, kind: .counter)
        let step3 = AnnotationElement(frame: CGRect(x: 110, y: 10, width: 40, height: 40), style: .defaultRed, kind: .counter)

        var doc = AnnotationDocument(elements: [step1, step2, step3])
        XCTAssertEqual(doc.counterNumber(for: step1.id), 1)
        XCTAssertEqual(doc.counterNumber(for: step2.id), 2)
        XCTAssertEqual(doc.counterNumber(for: step3.id), 3)

        // Delete step 2
        doc.elements.removeAll { $0.id == step2.id }

        XCTAssertEqual(doc.counterNumber(for: step1.id), 1)
        XCTAssertNil(doc.counterNumber(for: step2.id))
        XCTAssertEqual(doc.counterNumber(for: step3.id), 2)
    }

    func testAnnotationDocumentCodableRoundTrip() throws {
        let doc = AnnotationDocument(
            cropRect: CGRect(x: 10, y: 20, width: 300, height: 200),
            background: .defaultPreset,
            elements: [
                AnnotationElement(frame: CGRect(x: 0, y: 0, width: 100, height: 50), style: .defaultRed, kind: .arrow(start: .zero, end: CGPoint(x: 1, y: 1))),
                AnnotationElement(frame: CGRect(x: 20, y: 20, width: 80, height: 40), style: .defaultRed, kind: .redaction(mode: .solid, intensity: 0.7)),
                AnnotationElement(frame: CGRect(x: 40, y: 40, width: 120, height: 30), style: .defaultRed, kind: .text(content: "Hello", fontSize: 20, hasBackground: true))
            ]
        )

        let data = try JSONEncoder().encode(doc)
        let decoded = try JSONDecoder().decode(AnnotationDocument.self, from: data)
        XCTAssertEqual(decoded, doc)
    }

    @MainActor
    func testUndoAndRedoSnapshots() {
        let base = makeTestImage(width: 200, height: 200)
        let vm = EditorViewModel(baseImage: base, document: AnnotationDocument())
        let rect = AnnotationElement(frame: CGRect(x: 10, y: 10, width: 50, height: 50), style: .defaultRed, kind: .rectangle)

        vm.commitMutation(actionName: "Add Rect") {
            vm.document.elements.append(rect)
        }
        XCTAssertEqual(vm.document.elements.count, 1)

        vm.undo()
        XCTAssertEqual(vm.document.elements.count, 0)

        vm.redo()
        XCTAssertEqual(vm.document.elements.count, 1)
        XCTAssertEqual(vm.document.elements.first?.id, rect.id)
    }

    private func makeTestImage(width: Int, height: Int) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }
}
