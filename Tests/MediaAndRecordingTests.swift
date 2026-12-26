import AVFoundation
import CoreGraphics
import CoreMedia
import ImageIO
import XCTest
@testable import QuickShot

final class MediaAndRecordingTests: XCTestCase {

    func testEvenDimensionAlwaysReturnsEvenNumberAtLeast2() {
        XCTAssertEqual(VideoRecorderEngine.evenDimension(101), 100)
        XCTAssertEqual(VideoRecorderEngine.evenDimension(100), 100)
        XCTAssertEqual(VideoRecorderEngine.evenDimension(1), 2)
        XCTAssertEqual(VideoRecorderEngine.evenDimension(1919.6), 1920)
    }

    func testTimestampShifterRemovesPauseGapCompletely() {
        var shifter = TimestampShifter()

        let t0 = CMTime(seconds: 10.0, preferredTimescale: 600)
        XCTAssertEqual(shifter.adjustedPTS(for: t0).seconds, 10.0, accuracy: 0.0001)

        // Pause at t=15s, resume at t=22s (7s pause)
        shifter.pause(at: CMTime(seconds: 15.0, preferredTimescale: 600))
        shifter.resume(at: CMTime(seconds: 22.0, preferredTimescale: 600))

        let afterResume = CMTime(seconds: 22.0, preferredTimescale: 600)
        XCTAssertEqual(shifter.adjustedPTS(for: afterResume).seconds, 15.0, accuracy: 0.0001)

        // Second pause: 3s
        shifter.pause(at: CMTime(seconds: 25.0, preferredTimescale: 600))
        shifter.resume(at: CMTime(seconds: 28.0, preferredTimescale: 600))

        let later = CMTime(seconds: 30.0, preferredTimescale: 600)
        XCTAssertEqual(shifter.adjustedPTS(for: later).seconds, 20.0, accuracy: 0.0001)
    }

    func testAudioMixerCombinesSystemAndMicWithSoftClipping() {
        let system: [Float] = [0.4, -0.5, 0.8, -0.9]
        let mic: [Float] = [0.3, 0.2, 0.5, -0.4]

        let mixed = AudioMixer.mixFloatSamples(system: system, mic: mic)
        XCTAssertEqual(mixed.count, 4)
        XCTAssertEqual(mixed[0], 0.7, accuracy: 0.0001)
        XCTAssertEqual(mixed[1], -0.3, accuracy: 0.0001)
        XCTAssertEqual(mixed[2], 1.0, accuracy: 0.0001)  // clamped
        XCTAssertEqual(mixed[3], -1.0, accuracy: 0.0001) // clamped
    }

    func testGIFExporterProducesLoopingAnimatedGIFFromMP4() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShotGIFTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mp4URL = tempDir.appendingPathComponent("sample.mp4")
        let gifURL = tempDir.appendingPathComponent("sample.gif")

        // Generate a tiny 0.5-second 64x64 MP4 with 8 frames
        try await writeSyntheticMP4(to: mp4URL, width: 64, height: 64, frameCount: 8, fps: 16)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mp4URL.path))

        var options = GIFExportOptions()
        options.fps = 12
        options.maxWidth = 64
        options.useFFmpegIfAvailable = false

        try await GIFExporter.exportGIF(from: mp4URL, to: gifURL, options: options)

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
        let count = CGImageSourceGetCount(source)
        XCTAssertGreaterThanOrEqual(count, 4, "Exported GIF should contain multiple frames")

        let props = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
        let gifDict = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let loopCount = gifDict?[kCGImagePropertyGIFLoopCount] as? Int
        XCTAssertEqual(loopCount, 0, "GIF must loop infinitely (loopCount == 0)")
    }

    // MARK: - Synthetic MP4 Helper

    private func writeSyntheticMP4(to url: URL, width: Int, height: Int, frameCount: Int, fps: Int32) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        for i in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
            if let pb = pixelBuffer {
                CVPixelBufferLockBaseAddress(pb, [])
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    memset(base, Int32((i * 30) % 255), CVPixelBufferGetDataSize(pb))
                }
                CVPixelBufferUnlockBaseAddress(pb, [])
                let pts = CMTime(value: CMTimeValue(i), timescale: fps)
                adaptor.append(pb, withPresentationTime: pts)
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        if let err = writer.error {
            throw err
        }
    }
}
