import AVFoundation
import CoreGraphics
import ScreenCaptureKit
import XCTest
@testable import QuickShot

/// One or more tests for each serious bug found in the audit.
final class AuditRegressionTests: XCTestCase {

    // MARK: - Recording

    private enum Event {
        case frame, system, mic, pause, resume, keepAlive
    }

    private func record(
        system: Bool,
        mic: Bool,
        events: [(at: Double, kind: Event, pts: Double)],
        end: Double
    ) async throws -> (video: Double, audio: Double, loudFraction: Double) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("QuickShotTest-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let state = try WriterPipelineState(
            outputURL: url, width: 64, height: 64, codec: .h264, captureSystemAudio: system, captureMicrophone: mic
        )
        for event in events.sorted(by: { $0.at < $1.at }) {
            switch event.kind {
            case .frame: state.ingest(try makeFrame(event.pts), of: .screen)
            case .system: state.ingest(try makeAudio(event.pts, amplitude: 0), of: .audio)
            case .mic: state.ingest(try makeAudio(event.pts, amplitude: 0.5), of: .microphone)
            case .pause: state.setPaused(true, at: time(event.pts))
            case .resume: state.setPaused(false, at: time(event.pts))
            case .keepAlive: state.keepAlive(at: time(event.pts))
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        try await state.finish(at: time(end))

        let asset = AVURLAsset(url: url)
        var video = 0.0, audio = 0.0, loud = 0, total = 0
        for track in try await asset.load(.tracks) {
            let range = try await track.load(.timeRange)
            guard track.mediaType == .audio else {
                video = range.duration.seconds
                continue
            }
            audio = range.duration.seconds
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false
            ])
            reader.add(output)
            reader.startReading()
            while let sample = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sample) {
                let length = CMBlockBufferGetDataLength(block)
                var floats = [Float](repeating: 0, count: length / 4)
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &floats)
                for start in stride(from: 0, to: floats.count - 960, by: 960) {
                    total += 1
                    if floats[start..<start + 960].contains(where: { abs($0) > 0.05 }) { loud += 1 }
                }
            }
        }
        return (video, audio, total == 0 ? 0 : Double(loud) / Double(total))
    }

    private func every(_ step: Double, _ range: Range<Double>, _ kind: Event, delay: Double = 0) -> [(at: Double, kind: Event, pts: Double)] {
        stride(from: range.lowerBound, to: range.upperBound, by: step).map { ($0 + delay, kind, $0) }
    }

    func testStillScreenKeepsFullRecordingLength() async throws {
        let result = try await record(system: false, mic: false, events: every(0.05, 0..<1, .frame), end: 6)
        XCTAssertEqual(result.video, 6, accuracy: 0.1)
    }

    func testPauseOnStillScreenRemovesOnlyThePause() async throws {
        var events = every(0.05, 0..<1, .frame) + every(0.05, 7..<9, .frame)
        events += every(0.02, 0..<9, .system, delay: 0.02) + every(0.25, 0..<9, .keepAlive)
        events += [(4, .pause, 4), (5, .resume, 5)]
        let result = try await record(system: true, mic: false, events: events, end: 9)
        XCTAssertEqual(result.video, 8, accuracy: 0.1)
        XCTAssertEqual(result.audio, 8, accuracy: 0.1)
    }

    func testStoppingWhilePausedEndsAtThePause() async throws {
        let events = every(0.05, 0..<1, .frame) + [(3, .pause, 3)]
        let result = try await record(system: false, mic: false, events: events, end: 10)
        XCTAssertEqual(result.video, 3, accuracy: 0.1)
    }

    func testLateMicrophoneAudioIsKept() async throws {
        for delay in [0.0, 0.03, 0.06, 0.15] {
            let events = every(0.05, 0..<2, .frame)
                + every(0.02, 0..<2, .system, delay: 0.02)
                + every(0.02, 0..<2, .mic, delay: 0.02 + delay)
            let result = try await record(system: true, mic: true, events: events, end: 2)
            XCTAssertGreaterThan(result.loudFraction, 0.85, "Mic lost when \(Int(delay * 1000)) ms late")
        }
    }

    func testMixerAlignsMicrophoneByTimestamp() {
        let mixer = AudioMixer()
        mixer.pushSystem(samples: [Float](repeating: 0, count: 8), pts: CMTime(value: 100, timescale: 48_000))
        XCTAssertTrue(mixer.drain(flush: false).isEmpty, "Must wait for the microphone")
        // Starts 1000 frames early and ends 2 frames into the system buffer.
        mixer.pushMicrophone(samples: [Float](repeating: 0.5, count: 1002 * 2), pts: CMTime(value: -900, timescale: 48_000))
        XCTAssertEqual(mixer.drain(flush: true).first?.samples, [0.5, 0.5, 0.5, 0.5, 0, 0, 0, 0])
    }

    // MARK: - Crop

    func testCanvasPointsAreCorrectAfterCrop() {
        let visible = ImageCompositor.visibleRect(
            imageWidth: 400, imageHeight: 300, cropRect: CGRect(x: 200, y: 150, width: 200, height: 150)
        )
        let mapping = CanvasMapping(visibleRect: visible, displaySize: CGSize(width: 400, height: 300))
        XCTAssertEqual(mapping.imagePoint(from: CGPoint(x: 200, y: 150)), CGPoint(x: 300, y: 225))
        XCTAssertEqual(mapping.imagePoint(from: CGPoint(x: -50, y: 900)), CGPoint(x: 200, y: 300))
        XCTAssertEqual(
            mapping.viewRect(for: CGRect(x: 300, y: 225, width: 10, height: 10)),
            CGRect(x: 200, y: 150, width: 20, height: 20)
        )
    }

    func testOverlayTextErrorDoesNotCloseTheApp() {
        // A wrong font value makes the system text code throw, like the crash in the capture overlay.
        let broken: [NSAttributedString.Key: Any] = [.font: "not a font"]
        XCTAssertEqual(QSSafeTextSize("X:1 Y:2", broken), .zero)
        let good: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)]
        XCTAssertGreaterThan(QSSafeTextSize("X:1 Y:2", good).width, 0)
    }

    @MainActor
    func testClickDoesNotLeaveATinyElement() {
        let viewModel = EditorViewModel(baseImage: noisePage(width: 100, height: 100, blank: nil), document: AnnotationDocument())
        func draw(_ size: CGSize) {
            let element = AnnotationElement(
                frame: CGRect(origin: CGPoint(x: 10, y: 10), size: size),
                style: .defaultRed,
                kind: .redaction(mode: .solid, intensity: 1)
            )
            viewModel.beginDragTransaction()
            viewModel.document.elements.append(element)
            viewModel.selectedElementID = element.id
            viewModel.discardIfTooSmall(elementID: element.id, minimumSize: 4)
            viewModel.endDragTransaction(actionName: "Add Annotation")
        }

        draw(CGSize(width: 2, height: 2))
        XCTAssertTrue(viewModel.document.elements.isEmpty)
        XCTAssertNil(viewModel.selectedElementID)
        XCTAssertFalse(viewModel.undoManager.canUndo, "A click must not add an undo step")

        draw(CGSize(width: 50, height: 2)) // a thin horizontal line is real
        XCTAssertEqual(viewModel.document.elements.count, 1)
        XCTAssertTrue(viewModel.undoManager.canUndo)
    }

    // MARK: - History

    @MainActor
    private func makeStore() -> (HistoryStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuickShotAudit-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return (HistoryStore(baseDirectory: dir), dir)
    }

    @MainActor
    func testDeleteOriginalReplacesFilesAndReportsFailure() throws {
        let (store, _) = makeStore()
        let original = noisePage(width: 60, height: 60, blank: nil)
        let result = CapturedImageResult(id: UUID(), createdAt: Date(), image: original, scale: 1, displayID: 1)
        let item = try store.saveImageCapture(result, maxSizeMB: 100, maxAgeDays: 30)
        let oldThumbnail = try Data(contentsOf: store.thumbnailURL(for: item))

        try store.replaceBaseImageWithFlattened(noisePage(width: 60, height: 60, blank: 0..<60), for: item.id)
        XCTAssertNotEqual(try Data(contentsOf: store.thumbnailURL(for: item)), oldThumbnail)

        XCTAssertThrowsError(try store.replaceBaseImageWithFlattened(original, for: UUID()))
    }

    @MainActor
    func testDeleteOriginalRemovesOnlyItsOwnDragCopy() throws {
        let image = noisePage(width: 20, height: 20, blank: nil)
        let mine = CapturedImageResult(id: UUID(), createdAt: Date(), image: image, scale: 1, displayID: 1)
        let other = CapturedImageResult(id: UUID(), createdAt: Date(), image: image, scale: 1, displayID: 1)
        let mineURL = try StillCaptureEngine.writeTempDragPNG(for: mine)
        let otherURL = try StillCaptureEngine.writeTempDragPNG(for: other)
        defer { try? FileManager.default.removeItem(at: otherURL) }

        try StillCaptureEngine.removeTempDragPNGs(for: mine.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mineURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherURL.path))
    }

    @MainActor
    func testFailedHistorySaveThrows() throws {
        let (store, dir) = makeStore()
        try FileManager.default.removeItem(at: dir)
        try Data().write(to: dir) // a file where the folder should be
        let result = CapturedImageResult(id: UUID(), createdAt: Date(), image: noisePage(width: 20, height: 20, blank: nil), scale: 1, displayID: 1)
        XCTAssertThrowsError(try store.saveImageCapture(result, maxSizeMB: 100, maxAgeDays: 30))
    }

    @MainActor
    func testFinishedRecordingIsMovedAndDoesNotPushOutScreenshots() throws {
        let (store, dir) = makeStore()
        let shot = CapturedImageResult(id: UUID(), createdAt: Date(), image: noisePage(width: 20, height: 20, blank: nil), scale: 1, displayID: 1)
        try store.saveImageCapture(shot, maxSizeMB: 1, maxAgeDays: 30)
        let source = dir.appendingPathComponent("recording.mp4")
        try Data(count: 2 * 1024 * 1024).write(to: source)

        let item = try store.saveMediaCapture(
            kind: .video, sourceFileURL: source, thumbnailImage: nil, pixelSize: .zero, scale: 1,
            duration: 1, maxSizeMB: 1, maxAgeDays: 30, moveSource: true
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL(for: item).path))
        XCTAssertEqual(store.items.count, 2)
    }

    // MARK: - Scrolling

    func testBlankAreasDoNotLoseContent() throws {
        let page = noisePage(width: 200, height: 1200, blank: 200..<420)
        let stitcher = FrameStitcher()
        let offsets = [0, 60, 160, 260, 360, 460]
        for offset in offsets {
            let outcome = stitcher.append(frame: view(of: page, at: offset))
            XCTAssertNotEqual(outcome, .lowConfidence, "offset \(offset)")
        }
        let stitched = try XCTUnwrap(stitcher.finalizeImage())
        XCTAssertEqual(stitched.height, 760)
        XCTAssertEqual(bytes(stitched), bytes(page.cropping(to: CGRect(x: 0, y: 0, width: 200, height: 760))!))
    }

    func testFixedSideColumnsAppearOnceWhileMiddleScrolls() throws {
        // Left 100 px and right 100 px stay still; the middle 200 px scrolls under them.
        let feed = noisePage(width: 200, height: 900, blank: nil)
        let menu = page(width: 100, height: 300) { x, y in x > 20 && x < 70 && y % 40 < 12 ? 40 : 230 }
        func frame(_ offset: Int) -> CGImage {
            let ctx = CGContext(
                data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(menu, in: CGRect(x: 0, y: 0, width: 100, height: 300))
            ctx.draw(view(of: feed, at: offset), in: CGRect(x: 100, y: 0, width: 200, height: 300))
            ctx.draw(menu, in: CGRect(x: 300, y: 0, width: 100, height: 300))
            return ctx.makeImage()!
        }

        let stitcher = FrameStitcher()
        XCTAssertEqual(stitcher.append(frame: frame(0)), .initialized)
        for step in 1...4 {
            XCTAssertEqual(
                stitcher.append(frame: frame(step * 100)),
                .stitched(addedPixels: 100, totalHeight: 300 + step * 100)
            )
        }
        XCTAssertEqual(stitcher.append(frame: frame(400)), .unchanged)

        let result = try XCTUnwrap(stitcher.finalizeImage())
        func part(_ image: CGImage, _ x: Int, _ y: Int, _ width: Int, _ height: Int) -> [UInt8] {
            bytes(image.cropping(to: CGRect(x: x, y: y, width: width, height: height))!)
        }
        XCTAssertEqual(part(result, 100, 0, 200, 700), part(feed, 0, 0, 200, 700))
        for x in [0, 300] {
            XCTAssertEqual(part(result, x, 0, 100, 300), bytes(menu))
            let below = part(result, x, 300, 100, 400)
            XCTAssertTrue(stride(from: 0, to: below.count, by: 4).allSatisfy { below[$0] == 230 }, "Menu repeated below")
        }
    }

    func testSideColumnThatScrollsDifferentlyDoesNotBlockTheFeed() throws {
        // Like Facebook: the feed scrolls 100 px per step, the right column only 10 px, then stops.
        // The right column overlaps more, so it must not be followed just for matching better.
        let feed = noisePage(width: 200, height: 900, blank: nil)
        let side = noisePage(width: 160, height: 400, blank: nil)
        func frame(_ offset: Int, side sideOffset: Int) -> CGImage {
            let ctx = CGContext(
                data: nil, width: 600, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 300))
            ctx.draw(view(of: feed, at: offset), in: CGRect(x: 200, y: 0, width: 200, height: 300))
            ctx.draw(view(of: side, at: sideOffset), in: CGRect(x: 440, y: 0, width: 160, height: 300))
            return ctx.makeImage()!
        }

        let stitcher = FrameStitcher()
        XCTAssertEqual(stitcher.append(frame: frame(0, side: 0)), .initialized)
        for (step, sideOffset) in [(1, 10), (2, 20), (3, 20)] {
            XCTAssertEqual(
                stitcher.append(frame: frame(step * 100, side: sideOffset)),
                .stitched(addedPixels: 100, totalHeight: 300 + step * 100)
            )
        }
        let result = try XCTUnwrap(stitcher.finalizeImage())
        let stitchedFeed = try XCTUnwrap(result.cropping(to: CGRect(x: 200, y: 0, width: 200, height: 600)))
        let expectedFeed = try XCTUnwrap(feed.cropping(to: CGRect(x: 0, y: 0, width: 200, height: 600)))
        XCTAssertEqual(bytes(stitchedFeed), bytes(expectedFeed))
    }

    func testPlayingVideoDoesNotBlockScrolling() {
        // The top 80 rows of the page are a video that shows a new picture in every frame.
        let page = noisePage(width: 200, height: 900, blank: nil)
        let video = noisePage(width: 200, height: 1500, blank: nil)
        func frame(_ offset: Int, picture: Int) -> CGImage {
            let ctx = CGContext(
                data: nil, width: 200, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(view(of: page, at: offset), in: CGRect(x: 0, y: 0, width: 200, height: 300))
            let part = video.cropping(to: CGRect(x: 0, y: 900 + picture * 190, width: 200, height: 80))!
            ctx.draw(part, in: CGRect(x: 0, y: 220 + offset, width: 200, height: 80))
            return ctx.makeImage()!
        }

        let stitcher = FrameStitcher()
        XCTAssertEqual(stitcher.append(frame: frame(0, picture: 0)), .initialized)
        XCTAssertEqual(stitcher.append(frame: frame(0, picture: 1)), .unchanged)
        XCTAssertEqual(stitcher.append(frame: frame(60, picture: 2)), .stitched(addedPixels: 60, totalHeight: 360))
    }

    func testSlidingPhotosAndFloatingButtonDoNotBlockScrolling() {
        // A photo slider fills the lower part of the screen and a button floats on the right edge.
        let text = noisePage(width: 400, height: 900, blank: nil)
        let photos = noisePage(width: 400, height: 1500, blank: nil)
        let button = noisePage(width: 25, height: 1500, blank: nil)
        func frame(_ offset: Int, photo: Int) -> CGImage {
            let ctx = CGContext(
                data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(view(of: text, at: offset), in: CGRect(x: 0, y: 0, width: 400, height: 300))
            let part = photos.cropping(to: CGRect(x: 0, y: 900 + photo * 190, width: 400, height: 180))!
            ctx.draw(part, in: CGRect(x: 0, y: offset - 40, width: 400, height: 180)) // starts 160 px down the page
            let floating = button.cropping(to: CGRect(x: 0, y: 1300, width: 25, height: 200))!
            ctx.draw(floating, in: CGRect(x: 375, y: 50, width: 25, height: 200))
            return ctx.makeImage()!
        }

        let stitcher = FrameStitcher()
        XCTAssertEqual(stitcher.append(frame: frame(0, photo: 0)), .initialized)
        XCTAssertEqual(stitcher.append(frame: frame(50, photo: 1)), .stitched(addedPixels: 50, totalHeight: 350))
    }

    func testAutoScrollStartsDownWhenAVideoIsPlaying() {
        var policy = AutoScrollPolicy()
        XCTAssertEqual(policy.next(after: .lowConfidence), .scroll(fraction: 0.35))
        XCTAssertEqual(policy.next(after: .lowConfidence), .wait)
    }

    func testRepeatingContentIsNotGuessed() {
        let stitcher = FrameStitcher()
        let stripes = stripedPage(width: 200, height: 900, period: 20)
        XCTAssertEqual(stitcher.append(frame: view(of: stripes, at: 0)), .initialized)
        XCTAssertEqual(stitcher.append(frame: view(of: stripes, at: 107)), .lowConfidence)
    }

    func testStitcherRecoversAfterScrollingBack() {
        let page = noisePage(width: 200, height: 1200, blank: nil)
        let stitcher = FrameStitcher()
        _ = stitcher.append(frame: view(of: page, at: 0))
        XCTAssertEqual(stitcher.append(frame: view(of: page, at: 290)), .lowConfidence)
        XCTAssertEqual(stitcher.append(frame: view(of: page, at: 100)), .stitched(addedPixels: 100, totalHeight: 400))
    }

    func testAutoScrollRetriesThenAlwaysStops() {
        var policy = AutoScrollPolicy()
        XCTAssertEqual(policy.next(after: .initialized), .scroll(fraction: 0.35))
        XCTAssertEqual(policy.next(after: .lowConfidence), .wait)
        XCTAssertEqual(policy.next(after: .lowConfidence), .scroll(fraction: -0.35))
        XCTAssertEqual(policy.next(after: .unchanged), .scroll(fraction: 0.175))
        // Losing the place right after going back must not scroll up again.
        XCTAssertEqual(policy.next(after: .lowConfidence), .scroll(fraction: -0.175))
        XCTAssertEqual(policy.next(after: .lowConfidence), .scroll(fraction: 0.1))

        var actions: [AutoScrollPolicy.Action] = []
        for _ in 0..<10 { actions.append(policy.next(after: .lowConfidence)) }
        XCTAssertTrue(actions.contains(.finishLost))

        policy = AutoScrollPolicy()
        XCTAssertEqual(policy.next(after: .unchanged), .scroll(fraction: 0.35)) // before the first scroll
        XCTAssertEqual(policy.next(after: .unchanged), .scroll(fraction: 0.35))
        XCTAssertEqual(policy.next(after: .unchanged), .finishAtEnd)
    }

    // MARK: - Helpers

    private func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: 100 + seconds, preferredTimescale: 48_000)
    }

    private func makeFrame(_ pts: Double) throws -> CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixelBuffer)
        let image = try XCTUnwrap(pixelBuffer)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time(pts), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: image, formatDescription: try XCTUnwrap(format), sampleTiming: &timing, sampleBufferOut: &sample
        )
        let result = try XCTUnwrap(sample)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true)) as NSArray
        (attachments[0] as? NSMutableDictionary)?[SCStreamFrameInfo.status.rawValue] = SCFrameStatus.complete.rawValue
        return result
    }

    private func makeAudio(_ pts: Double, amplitude: Float) throws -> CMSampleBuffer {
        var samples: [Float] = []
        for i in 0..<960 {
            let value = amplitude * Float(sin(Double(i) * 0.1))
            samples += [value, value]
        }
        return try XCTUnwrap(AudioMixer().makeStereoCMSampleBuffer(from: samples, pts: time(pts)))
    }

    private func page(width: Int, height: Int, gray: (_ x: Int, _ y: Int) -> UInt8) -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = gray(x, y)
                for channel in 0..<3 { pixels[(y * width + x) * 4 + channel] = value }
            }
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(pixels) as CFData)!,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func noisePage(width: Int, height: Int, blank: Range<Int>?) -> CGImage {
        var state: UInt32 = 12_345
        return page(width: width, height: height) { _, y in
            state = state &* 1_664_525 &+ 1_013_904_223
            return blank?.contains(y) == true ? 255 : UInt8(truncatingIfNeeded: state >> 24)
        }
    }

    private func stripedPage(width: Int, height: Int, period: Int) -> CGImage {
        page(width: width, height: height) { _, y in y % period < period / 2 ? 40 : 230 }
    }

    private func view(of page: CGImage, at offset: Int) -> CGImage {
        page.cropping(to: CGRect(x: 0, y: offset, width: page.width, height: 300))!
    }

    private func bytes(_ image: CGImage) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
        buffer.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return buffer
    }
}
