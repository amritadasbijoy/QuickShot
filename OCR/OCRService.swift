import CoreGraphics
import Foundation

enum OCRError: LocalizedError {
    case noTextFound
    case recognitionFailed(String)

    var errorDescription: String? {
        switch self {
        case .noTextFound:
            return "No text was found in the selected area."
        case .recognitionFailed(let reason):
            return "Text recognition failed: \(reason)"
        }
    }
}

/// Protocol behind OCR so alternate engines (e.g. for Bangla) can be plugged in later.
protocol OCRService: Sendable {
    func recognizeText(in image: CGImage, usesLanguageCorrection: Bool) async throws -> String
}
