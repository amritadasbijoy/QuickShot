import CoreGraphics
import Foundation
import Vision

/// Offline Apple Vision OCR using `VNRecognizeTextRequest` at `.accurate` level.
struct VisionOCRService: OCRService {
    func recognizeText(in image: CGImage, usesLanguageCorrection: Bool) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = usesLanguageCorrection

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                throw OCRError.recognitionFailed(error.localizedDescription)
            }

            let observations = request.results ?? []
            let lines = observations.compactMap { $0.topCandidates(1).first?.string }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            guard !lines.isEmpty else {
                throw OCRError.noTextFound
            }

            return lines.joined(separator: "\n")
        }.value
    }
}
