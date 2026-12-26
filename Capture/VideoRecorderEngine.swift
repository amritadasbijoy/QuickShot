import AppKit
import AVFoundation
import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit
import SwiftUI

enum VideoCodecOption: String, CaseIterable, Codable, Identifiable, Sendable {
    case h264
    case hevc

    var id: String { rawValue }

    var title: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC (H.265)"
        }
    }

    var avCodec: AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return .hevc
        }
    }
}

struct RecordingResult: @unchecked Sendable {
    let fileURL: URL
    let duration: TimeInterval
    let pixelSize: CGSize
    let scale: CGFloat
    let thumbnailImage: CGImage?
}

enum RecordingTarget {
    case area(display: DisplayGeometry, pixelRect: CGRect)
    case window(candidate: WindowCandidate, display: DisplayGeometry)
    case fullscreen(display: DisplayGeometry)
}

enum VideoRecorderError: LocalizedError {
    case alreadyRecording
    case displayNotFound
    case writerSetupFailed(String)
    case lowDiskSpace(availableMB: Int)
    case noFramesCaptured

    var errorDescription: String? {
        switch self {
        case .alreadyRecording: return "A recording is already in progress."
        case .displayNotFound: return "Could not find the target display for recording."
        case .writerSetupFailed(let reason): return "Video writer setup failed: \(reason)"
        case .lowDiskSpace(let mb): return "Low disk space (\(mb) MB available). Free up space before recording."
        case .noFramesCaptured: return "No video frames were captured. Check Screen Recording permission and try again."
        }
    }
}

/// Live screen recorder using `SCStream` -> `AVAssetWriter` (via `AVAssetWriterInputPixelBufferAdaptor`)
/// with single-track audio mixing and pause/resume timestamp shifting.
@MainActor
final class VideoRecorderEngine: NSObject, ObservableObject {
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var elapsedSeconds: TimeInterval = 0

    var onRecordingFinished: ((Result<RecordingResult, Error>) -> Void)?

    private var stream: SCStream?
    private var borderPanel: RecordingBorderPanel?
    private var controlBarPanel: NSPanel?
    private var writerState: WriterPipelineState?
    private var elapsedTimer: Timer?
    private var activeStartDate: Date?
    private var accumulatedActiveTime: TimeInterval = 0
    private var currentOutputURL: URL?
    private var currentPixelSize: CGSize = .zero
    private var currentScale: CGFloat = 1.0
    private var stopTask: Task<Void, Never>?

    /// True while recording or while the finished file is still being written.
    var isBusy: Bool { isRecording || stopTask != nil }

    /// Current time on the clock ScreenCaptureKit uses for its timestamps.
    private var captureClockNow: CMTime {
        CMClockGetTime(stream?.synchronizationClock ?? CMClockGetHostTimeClock())
    }

    private let videoQueue = DispatchQueue(label: "com.amrita.quickshot.video", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "com.amrita.quickshot.audio", qos: .userInitiated)

    /// Rounds any positive dimension down to an even number >= 2 (required by H.264/HEVC encoders).
    nonisolated static func evenDimension(_ value: CGFloat) -> Int {
        let rounded = max(2, Int(value.rounded()))
        return rounded - (rounded % 2)
    }

    static func availableDiskSpaceMB() -> Int {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = values.volumeAvailableCapacityForImportantUsage {
            return Int(bytes / (1024 * 1024))
        }
        return Int.max
    }

    func startRecording(
        target: RecordingTarget,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        codec: VideoCodecOption
    ) async throws {
        guard !isBusy else { throw VideoRecorderError.alreadyRecording }

        let freeMB = Self.availableDiskSpaceMB()
        if freeMB < 500 {
            throw VideoRecorderError.lowDiskSpace(availableMB: freeMB)
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == ownPID }

        let filter: SCContentFilter
        let config = SCStreamConfiguration()
        let borderFrameAppKit: CGRect?

        switch target {
        case .area(let display, let pixelRect):
            guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayID }) else {
                throw VideoRecorderError.displayNotFound
            }
            let localAppKit = CoordinateSpace.imagePixelsToLocalAppKit(pixelRect, in: display)
            let globalAppKit = CoordinateSpace.localAppKitToGlobal(localAppKit, in: display)
            borderFrameAppKit = globalAppKit

            let evenW = Self.evenDimension(pixelRect.width)
            let evenH = Self.evenDimension(pixelRect.height)
            currentPixelSize = CGSize(width: evenW, height: evenH)
            currentScale = display.scale

            filter = SCContentFilter(display: scDisplay, excludingApplications: ownApps, exceptingWindows: [])
            config.sourceRect = CGRect(
                x: pixelRect.minX / display.scale,
                y: pixelRect.minY / display.scale,
                width: CGFloat(evenW) / display.scale,
                height: CGFloat(evenH) / display.scale
            )
            config.width = evenW
            config.height = evenH

        case .window(let candidate, let display):
            borderFrameAppKit = nil
            filter = SCContentFilter(desktopIndependentWindow: candidate.scWindow)
            let scale = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : display.scale
            let rect = filter.contentRect.isEmpty ? candidate.quartzFrame : filter.contentRect
            let evenW = Self.evenDimension(rect.width * scale)
            let evenH = Self.evenDimension(rect.height * scale)
            currentPixelSize = CGSize(width: evenW, height: evenH)
            currentScale = scale
            config.width = evenW
            config.height = evenH

        case .fullscreen(let display):
            guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayID }) else {
                throw VideoRecorderError.displayNotFound
            }
            borderFrameAppKit = display.appKitFrame
            let evenW = Self.evenDimension(display.capturePixelSize.width)
            let evenH = Self.evenDimension(display.capturePixelSize.height)
            currentPixelSize = CGSize(width: evenW, height: evenH)
            currentScale = display.scale
            filter = SCContentFilter(display: scDisplay, excludingApplications: ownApps, exceptingWindows: [])
            config.width = evenW
            config.height = evenH
        }

        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 6 // one frame is held to repeat while the screen is still
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.capturesAudio = captureSystemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.captureMicrophone = captureMicrophone

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShot-Recording-\(UUID().uuidString).mp4")
        currentOutputURL = outputURL

        let state = try WriterPipelineState(
            outputURL: outputURL,
            width: Int(currentPixelSize.width),
            height: Int(currentPixelSize.height),
            codec: codec.avCodec,
            captureSystemAudio: captureSystemAudio,
            captureMicrophone: captureMicrophone
        )
        writerState = state

        if let borderRect = borderFrameAppKit {
            let panel = RecordingBorderPanel(targetRect: borderRect)
            panel.orderFrontRegardless()
            borderPanel = panel
        }

        showRecordingControlBar(near: borderFrameAppKit)

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(state, type: .screen, sampleHandlerQueue: videoQueue)
        if captureSystemAudio {
            try scStream.addStreamOutput(state, type: .audio, sampleHandlerQueue: audioQueue)
        }
        if captureMicrophone {
            try scStream.addStreamOutput(state, type: .microphone, sampleHandlerQueue: audioQueue)
        }

        stream = scStream
        do {
            try await scStream.startCapture()
        } catch {
            borderPanel?.orderOut(nil)
            borderPanel = nil
            controlBarPanel?.orderOut(nil)
            controlBarPanel = nil
            stream = nil
            writerState = nil
            throw error
        }

        isRecording = true
        isPaused = false
        accumulatedActiveTime = 0
        activeStartDate = Date()
        elapsedSeconds = 0
        startElapsedTimer()
    }

    func togglePause() {
        guard isRecording, let state = writerState else { return }
        if isPaused {
            state.setPaused(false, at: captureClockNow)
            isPaused = false
            activeStartDate = Date()
        } else {
            state.setPaused(true, at: captureClockNow)
            if let start = activeStartDate {
                accumulatedActiveTime += Date().timeIntervalSince(start)
            }
            activeStartDate = nil
            isPaused = true
        }
    }

    /// Stops and finishes the file. Extra callers wait for the same file to be finished.
    func stopRecording() async {
        if let stopTask {
            await stopTask.value
            return
        }
        guard isRecording else { return }
        let task = Task { await self.finishRecording() }
        stopTask = task
        await task.value
    }

    private func finishRecording() async {
        defer { stopTask = nil }
        let endTime = captureClockNow
        isRecording = false
        isPaused = false
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        borderPanel?.orderOut(nil)
        borderPanel = nil
        controlBarPanel?.orderOut(nil)
        controlBarPanel = nil

        if let start = activeStartDate {
            accumulatedActiveTime += Date().timeIntervalSince(start)
            activeStartDate = nil
        }

        let activeStream = stream
        stream = nil
        try? await activeStream?.stopCapture()

        guard let state = writerState, let outputURL = currentOutputURL else { return }
        writerState = nil

        do {
            try await state.finish(at: endTime)
            let thumbnail = await Self.firstFrameThumbnail(of: outputURL)
            let result = RecordingResult(
                fileURL: outputURL,
                duration: max(0.1, accumulatedActiveTime),
                pixelSize: currentPixelSize,
                scale: currentScale,
                thumbnailImage: thumbnail
            )
            onRecordingFinished?(.success(result))
        } catch {
            onRecordingFinished?(.failure(error))
        }
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                let running = self.activeStartDate.map { Date().timeIntervalSince($0) } ?? 0
                self.elapsedSeconds = self.accumulatedActiveTime + running
                self.writerState?.keepAlive(at: self.captureClockNow)
            }
        }
    }

    static func formattedDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    private func showRecordingControlBar(near targetRect: CGRect?) {
        controlBarPanel?.orderOut(nil)
        let barSize = NSSize(width: 244, height: 42)
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let origin: NSPoint
        if let rect = targetRect {
            let x = min(max(rect.midX - barSize.width / 2, screenFrame.minX + 12), screenFrame.maxX - barSize.width - 12)
            var y = rect.minY - barSize.height - 12
            if y < screenFrame.minY + 12 {
                y = min(rect.maxY + 12, screenFrame.maxY - barSize.height - 12)
            }
            origin = NSPoint(x: x, y: y)
        } else {
            origin = NSPoint(
                x: screenFrame.midX - barSize.width / 2,
                y: screenFrame.maxY - barSize.height - 16
            )
        }

        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: barSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = RecordingControlBarView(
            recorder: self,
            onTogglePause: { [weak self] in
                self?.togglePause()
            },
            onStop: { [weak self] in
                Task { @MainActor in
                    await self?.stopRecording()
                }
            }
        )
        panel.contentView = NSHostingView(rootView: view)
        panel.orderFrontRegardless()
        controlBarPanel = panel
    }

    private static func firstFrameThumbnail(of url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        return try? await generator.image(at: .zero).image
    }
}

extension VideoRecorderEngine: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.isRecording else { return }
            await self.stopRecording()
        }
    }
}

// MARK: - Thread-Safe AVAssetWriter Pipeline

final class WriterPipelineState: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let captureSystemAudio: Bool
    private let captureMicrophone: Bool
    private let audioMixer = AudioMixer()

    private var hasStartedSession = false
    private var sessionStartPTS: CMTime = .invalid
    private var resumePTS: CMTime = .invalid
    /// Newest frame seen. ScreenCaptureKit sends nothing while the screen is still, so it is repeated.
    private var lastPixelBuffer: CVPixelBuffer?
    private static let frameStep = CMTime(value: 1, timescale: 60)
    private var lastAppendedVideoPTS: CMTime = .invalid
    private var lastAppendedAudioPTS: CMTime = .invalid
    private var isFinishing = false
    private var shifter = TimestampShifter()

    init(
        outputURL: URL,
        width: Int,
        height: Int,
        codec: AVVideoCodecType,
        captureSystemAudio: Bool,
        captureMicrophone: Bool
    ) throws {
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let bitRate = min(24_000_000, max(4_000_000, width * height * 6))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw VideoRecorderError.writerSetupFailed("Cannot add video input")
        }
        writer.add(vInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )

        var aInput: AVAssetWriterInput?
        if captureSystemAudio || captureMicrophone {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                aInput = input
            }
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.pixelBufferAdaptor = adaptor
        self.audioInput = aInput
        super.init()
    }

    func setPaused(_ paused: Bool, at time: CMTime) {
        lock.withLock {
            guard !isFinishing, paused != shifter.isPaused else { return }
            if paused {
                if hasStartedSession, let lastPixelBuffer {
                    appendFrame(lastPixelBuffer, at: shifter.adjustedPTS(for: time - Self.frameStep))
                }
                flushMixer()
                audioMixer.clear()
                shifter.pause(at: time)
            } else {
                shifter.resume(at: time)
                resumePTS = time
                if let lastPixelBuffer {
                    appendFrame(lastPixelBuffer, at: shifter.adjustedPTS(for: time))
                }
            }
        }
    }

    /// Repeats the last frame while the screen is still. Runs slightly behind live
    /// time so a real frame that is on its way is never skipped.
    func keepAlive(at time: CMTime) {
        lock.withLock {
            guard hasStartedSession, !isFinishing, !shifter.isPaused, let lastPixelBuffer else { return }
            let half = CMTime(value: 1, timescale: 2)
            let pts = shifter.adjustedPTS(for: time - half)
            guard pts - lastAppendedVideoPTS >= half else { return }
            appendFrame(lastPixelBuffer, at: pts)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        ingest(sampleBuffer, of: type)
    }

    func ingest(_ sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }

        lock.lock()
        defer { lock.unlock() }

        guard !isFinishing else { return }
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid else { return }
        // Anything captured during a pause but delivered after it is also skipped.
        let isLive = !shifter.isPaused && (!resumePTS.isValid || rawPTS >= resumePTS)
        let adjustedPTS = shifter.adjustedPTS(for: rawPTS)

        if type == .screen {
            // ScreenCaptureKit sends .idle / .started / .blank buffers without image data; skip them!
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRaw),
                  status == .complete,
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                return
            }
            lastPixelBuffer = pixelBuffer
            if isLive {
                appendFrame(pixelBuffer, at: adjustedPTS)
            }
            return
        }

        // Audio is only written after the video session starts and while not paused.
        guard isLive, hasStartedSession, adjustedPTS >= sessionStartPTS else { return }

        if captureSystemAudio && captureMicrophone {
            if type == .microphone {
                audioMixer.pushMicrophone(sampleBuffer, adjustedPTS: adjustedPTS)
            } else {
                audioMixer.pushSystem(sampleBuffer, adjustedPTS: adjustedPTS)
            }
            for item in audioMixer.drain(flush: false) {
                appendAudio(audioMixer.makeStereoCMSampleBuffer(from: item.samples, pts: item.pts), at: item.pts)
            }
        } else {
            appendAudio(audioMixer.normalize(sampleBuffer, adjustedPTS: adjustedPTS), at: adjustedPTS)
        }
    }

    // MARK: - Writing (call only while holding `lock`)

    private func appendFrame(_ pixelBuffer: CVPixelBuffer, at pts: CMTime) {
        if !hasStartedSession {
            guard assetWriter.startWriting() else { return }
            assetWriter.startSession(atSourceTime: pts)
            sessionStartPTS = pts
            hasStartedSession = true
        }
        guard assetWriter.status == .writing, videoInput.isReadyForMoreMediaData else { return }
        if lastAppendedVideoPTS.isValid && pts <= lastAppendedVideoPTS { return }
        if pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: pts) {
            lastAppendedVideoPTS = pts
        }
    }

    private func appendAudio(_ buffer: CMSampleBuffer?, at pts: CMTime) {
        guard let buffer, let audioInput, assetWriter.status == .writing, audioInput.isReadyForMoreMediaData else { return }
        if lastAppendedAudioPTS.isValid && pts <= lastAppendedAudioPTS { return }
        if audioInput.append(buffer) {
            lastAppendedAudioPTS = pts
        }
    }

    private func flushMixer() {
        for item in audioMixer.drain(flush: true) {
            appendAudio(audioMixer.makeStereoCMSampleBuffer(from: item.samples, pts: item.pts), at: item.pts)
        }
    }

    func finish(at time: CMTime) async throws {
        // Give the encoder a moment so the closing frame is not dropped.
        for _ in 0..<20 {
            let ready = lock.withLock { !hasStartedSession || videoInput.isReadyForMoreMediaData }
            if ready { break }
            try? await Task.sleep(for: .milliseconds(10))
        }

        try lock.withLock {
            isFinishing = true
            guard hasStartedSession else { throw VideoRecorderError.noFramesCaptured }
            guard assetWriter.status == .writing else {
                throw assetWriter.error ?? VideoRecorderError.writerSetupFailed("The video file could not be written")
            }
            let end = shifter.adjustedPTS(for: shifter.pauseBeganPTS ?? time)
            if !shifter.isPaused, let lastPixelBuffer {
                appendFrame(lastPixelBuffer, at: end - Self.frameStep)
            }
            flushMixer()
            assetWriter.endSession(atSourceTime: max(end, lastAppendedVideoPTS + Self.frameStep))
            videoInput.markAsFinished()
            audioInput?.markAsFinished()
        }
        await assetWriter.finishWriting()
        if let error = assetWriter.error {
            throw error
        }
    }
}

/// Thin non-interactive recording border panel (excluded from SCContentFilter via excludingApplications).
private final class RecordingBorderPanel: NSPanel {
    init(targetRect: CGRect) {
        let padded = targetRect.insetBy(dx: -3, dy: -3)
        super.init(
            contentRect: padded,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = BorderOutlineView(frame: NSRect(origin: .zero, size: padded.size))
        contentView = view
    }
}

private final class BorderOutlineView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        path.lineWidth = 3.0
        NSColor.systemRed.withAlphaComponent(0.9).setStroke()
        path.stroke()
    }
}

private struct RecordingControlBarView: View {
    @ObservedObject var recorder: VideoRecorderEngine
    let onTogglePause: () -> Void
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(recorder.isPaused ? Color.orange : Color.red)
                .frame(width: 10, height: 10)

            Text(recorder.isPaused ? "PAUSED" : "REC")
                .font(.caption.weight(.bold))
                .foregroundStyle(recorder.isPaused ? .orange : .red)

            Text(VideoRecorderEngine.formattedDuration(recorder.elapsedSeconds))
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .monospacedDigit()

            Spacer()

            Button(action: onTogglePause) {
                Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(recorder.isPaused ? "Resume Recording" : "Pause Recording")

            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)
            .help("Stop Recording")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThickMaterial)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
    }
}
