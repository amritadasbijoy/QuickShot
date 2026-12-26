import AppKit
import AVFoundation
import AVKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum GIFExportError: LocalizedError {
    case emptyVideo
    case destinationCreationFailed
    case finalizationFailed
    case cancelled
    case ffmpegFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyVideo: return "Could not extract any frames from the video."
        case .destinationCreationFailed: return "Could not create GIF output file."
        case .finalizationFailed: return "Could not finalize GIF file."
        case .cancelled: return "GIF export was cancelled."
        case .ffmpegFailed(let msg): return "ffmpeg GIF export failed: \(msg)"
        }
    }
}

struct GIFExportOptions: Sendable {
    var fps: Int = 15                     // 12...20
    var maxWidth: Int? = 800              // nil keeps original width
    var useFFmpegIfAvailable: Bool = false
    var trimRange: ClosedRange<Double>? = nil // seconds
}

/// Converts a finished MP4 recording into an animated looping GIF (ImageIO default, optional ffmpeg palette).
enum GIFExporter {
    static func installedFFmpegPath() -> String? {
        for path in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    static func exportGIF(
        from mp4URL: URL,
        to destinationURL: URL,
        options: GIFExportOptions = GIFExportOptions(),
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        if options.useFFmpegIfAvailable, let ffmpeg = installedFFmpegPath() {
            try await exportWithFFmpeg(
                ffmpegPath: ffmpeg,
                from: mp4URL,
                to: destinationURL,
                options: options,
                progress: progress
            )
            return
        }

        try await exportWithImageIO(
            from: mp4URL,
            to: destinationURL,
            options: options,
            progress: progress
        )
    }

    private static func exportWithImageIO(
        from mp4URL: URL,
        to destinationURL: URL,
        options: GIFExportOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let asset = AVURLAsset(url: mp4URL)
        let duration = try await asset.load(.duration)
        let totalSeconds = CMTimeGetSeconds(duration)
        guard totalSeconds > 0.05 else { throw GIFExportError.emptyVideo }

        let startSec = max(0, options.trimRange?.lowerBound ?? 0)
        let endSec = min(totalSeconds, options.trimRange?.upperBound ?? totalSeconds)
        let clipDuration = max(0.1, endSec - startSec)

        let clampedFPS = min(max(options.fps, 12), 20)
        let frameDelay = 1.0 / Double(clampedFPS)
        let frameCount = max(1, Int((clipDuration * Double(clampedFPS)).rounded()))

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: frameDelay * 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: frameDelay * 0.4, preferredTimescale: 600)
        if let maxWidth = options.maxWidth, maxWidth > 0 {
            generator.maximumSize = CGSize(width: CGFloat(maxWidth), height: CGFloat(maxWidth * 2))
        }

        guard let destination = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            UTType.gif.identifier as CFString,
            frameCount,
            nil
        ) else {
            throw GIFExportError.destinationCreationFailed
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0 // Infinite loop
            ]
        ]
        CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
                kCGImagePropertyGIFDelayTime: frameDelay
            ]
        ]

        var writtenFrames = 0
        for i in 0..<frameCount {
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: destinationURL)
                throw GIFExportError.cancelled
            }
            let t = startSec + Double(i) * frameDelay
            let cmTime = CMTime(seconds: t, preferredTimescale: 600)
            if let cgImage = try? await generator.image(at: cmTime).image {
                CGImageDestinationAddImage(destination, cgImage, frameProperties as CFDictionary)
                writtenFrames += 1
            }
            progress?(Double(i + 1) / Double(frameCount))
        }

        guard writtenFrames > 0 else {
            try? FileManager.default.removeItem(at: destinationURL)
            throw GIFExportError.emptyVideo
        }

        guard CGImageDestinationFinalize(destination) else {
            throw GIFExportError.finalizationFailed
        }
    }

    private static func exportWithFFmpeg(
        ffmpegPath: String,
        from mp4URL: URL,
        to destinationURL: URL,
        options: GIFExportOptions,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        progress?(0.1)
        let fps = min(max(options.fps, 12), 20)
        let scaleFilter = options.maxWidth.map { "scale=\($0):-1:flags=lanczos" } ?? "scale=iw:-1:flags=lanczos"
        let vf = "fps=\(fps),\(scaleFilter),split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse"

        var args: [String] = ["-y"]
        if let trim = options.trimRange {
            args += ["-ss", String(format: "%.3f", trim.lowerBound), "-to", String(format: "%.3f", trim.upperBound)]
        }
        args += ["-i", mp4URL.path, "-vf", vf, "-loop", "0", destinationURL.path]

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpegPath)
            process.arguments = args
            let errPipe = Pipe()
            process.standardError = errPipe

            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    progress?(1.0)
                    continuation.resume()
                } else {
                    let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "exit \(proc.terminationStatus)"
                    continuation.resume(throwing: GIFExportError.ffmpegFailed(msg))
                }
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

/// Simple lossless/fast start-end trim for MP4 recordings.
enum VideoTrimmer {
    static func trim(
        sourceURL: URL,
        to destinationURL: URL,
        startSeconds: Double,
        endSeconds: Double
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let start = CMTime(seconds: max(0, startSeconds), preferredTimescale: 600)
        let end = CMTime(seconds: max(startSeconds + 0.1, endSeconds), preferredTimescale: 600)
        let timeRange = CMTimeRange(start: start, end: end)

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }

        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw StillCaptureError.imageEncodingFailed
        }
        exporter.timeRange = timeRange
        try await exporter.export(to: destinationURL, as: .mp4)
    }
}

// MARK: - Recording Preview, Trim & GIF Export Window

@MainActor
final class RecordingPreviewWindowController {
    private var openWindows: [UUID: NSWindow] = [:]

    func present(
        result: RecordingResult,
        savedToHistory: Bool,
        history: HistoryStore,
        settings: SettingsStore,
        onRegisterWindow: @escaping (NSWindow) -> Void,
        windowDelegate: NSWindowDelegate
    ) {
        let id = UUID()
        let view = RecordingPreviewView(
            result: result,
            savedToHistory: savedToHistory,
            onSaveToHistory: { kind, fileURL, duration in
                _ = try history.saveMediaCapture(
                    kind: kind,
                    sourceFileURL: fileURL,
                    thumbnailImage: result.thumbnailImage,
                    pixelSize: result.pixelSize,
                    scale: result.scale,
                    duration: duration,
                    maxSizeMB: settings.historyMaxSizeMB,
                    maxAgeDays: settings.historyMaxAgeDays
                )
            }
        )
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = "QuickShot Recording Preview"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 760, height: 560))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = windowDelegate

        openWindows[id] = window
        onRegisterWindow(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func handleWindowClosed(_ window: NSWindow) {
        if let match = openWindows.first(where: { $0.value === window }) {
            openWindows.removeValue(forKey: match.key)
        }
    }
}

private struct RecordingPreviewView: View {
    let result: RecordingResult
    let savedToHistory: Bool
    let onSaveToHistory: (CaptureKind, URL, TimeInterval) throws -> Void

    @State private var player: AVPlayer
    @State private var trimStart: Double = 0
    @State private var trimEnd: Double
    @State private var gifFPS: Double = 15
    @State private var gifDownscale: Bool = true
    @State private var useFFmpeg: Bool = GIFExporter.installedFFmpegPath() != nil
    @State private var exportProgress: Double?
    @State private var exportTask: Task<Void, Never>?
    @State private var statusText: String?
    @State private var lastSavedURL: URL?

    private var sourceFileSizeText: String {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: result.fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    init(
        result: RecordingResult,
        savedToHistory: Bool,
        onSaveToHistory: @escaping (CaptureKind, URL, TimeInterval) throws -> Void
    ) {
        self.result = result
        self.savedToHistory = savedToHistory
        _statusText = State(initialValue: savedToHistory
            ? "Saved in History"
            : "Could not save to History. Use Save MP4… to keep this video.")
        self.onSaveToHistory = onSaveToHistory
        _player = State(initialValue: AVPlayer(url: result.fileURL))
        _trimEnd = State(initialValue: max(0.2, result.duration))
    }

    private var selectedDuration: Double {
        max(0.1, trimEnd - trimStart)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("\(Int(result.pixelSize.width))×\(Int(result.pixelSize.height))  •  \(VideoRecorderEngine.formattedDuration(result.duration))  •  \(sourceFileSizeText)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
            }

            VideoPlayer(player: player)
                .frame(minHeight: 300)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            // Simple Start / End Trim Controls
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Trim: \(String(format: "%.1fs", trimStart)) – \(String(format: "%.1fs", trimEnd))  (\(String(format: "%.1fs", selectedDuration)))")
                        .font(.caption.monospacedDigit())
                    Spacer()
                }
                HStack {
                    Text("Start").font(.caption2).frame(width: 34, alignment: .leading)
                    Slider(value: $trimStart, in: 0...max(0.1, trimEnd - 0.1))
                }
                HStack {
                    Text("End").font(.caption2).frame(width: 34, alignment: .leading)
                    Slider(value: $trimEnd, in: min(result.duration, trimStart + 0.1)...max(0.2, result.duration))
                }
            }
            .padding(.horizontal, 4)

            Divider()

            // GIF Options
            HStack(spacing: 12) {
                Text("GIF FPS: \(Int(gifFPS))")
                    .font(.caption.monospacedDigit())
                Slider(value: $gifFPS, in: 12...20, step: 1)
                    .frame(width: 110)

                Toggle("Downscale (800px)", isOn: $gifDownscale)
                    .font(.caption)

                if GIFExporter.installedFFmpegPath() != nil {
                    Toggle("Use ffmpeg palette", isOn: $useFFmpeg)
                        .font(.caption)
                }

                Spacer()
            }

            if selectedDuration > 15 {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Long clips (>15s) produce very large GIF files. Consider trimming first.")
                        .font(.caption)
                    Spacer()
                }
            }

            if let progress = exportProgress {
                HStack {
                    ProgressView(value: progress)
                    Button("Cancel") {
                        exportTask?.cancel()
                        exportTask = nil
                        exportProgress = nil
                        statusText = "Export cancelled"
                    }
                    .controlSize(.small)
                }
            }

            HStack {
                if let statusText {
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let savedURL = lastSavedURL {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                    }
                    .controlSize(.small)
                }
                Spacer()

                Button("Copy MP4") {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.writeObjects([result.fileURL as NSURL])
                    statusText = "Copied MP4 file to clipboard"
                }

                Button("Save MP4…") {
                    saveMP4()
                }

                Button("Export GIF…") {
                    exportGIF()
                }
                .disabled(exportProgress != nil)
            }
        }
        .padding(14)
    }

    private func addToHistory(_ kind: CaptureKind, _ url: URL, savedText: String) {
        do {
            try onSaveToHistory(kind, url, selectedDuration)
            statusText = savedText
        } catch {
            statusText = "\(savedText), but not added to History: \(error.localizedDescription)"
        }
    }

    private func saveMP4() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "QuickShot-Recording.mp4"
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        let needsTrim = trimStart > 0.05 || trimEnd < (result.duration - 0.05)
        Task { @MainActor in
            do {
                if needsTrim {
                    try await VideoTrimmer.trim(
                        sourceURL: result.fileURL,
                        to: dest,
                        startSeconds: trimStart,
                        endSeconds: trimEnd
                    )
                } else {
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    try FileManager.default.copyItem(at: result.fileURL, to: dest)
                }
                lastSavedURL = dest
                if needsTrim || !savedToHistory {
                    addToHistory(.video, dest, savedText: "Saved MP4")
                } else {
                    statusText = "Saved MP4" // the full recording is already in History
                }
            } catch {
                statusText = "Save failed: \(error.localizedDescription)"
            }
        }
    }

    private func exportGIF() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.nameFieldStringValue = "QuickShot-Recording.gif"
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        let options = GIFExportOptions(
            fps: Int(gifFPS),
            maxWidth: gifDownscale ? 800 : nil,
            useFFmpegIfAvailable: useFFmpeg,
            trimRange: trimStart...trimEnd
        )

        exportProgress = 0.01
        statusText = "Exporting GIF…"
        exportTask = Task {
            do {
                try await GIFExporter.exportGIF(from: result.fileURL, to: dest, options: options) { value in
                    Task { @MainActor in
                        self.exportProgress = value
                    }
                }
                await MainActor.run {
                    self.exportProgress = nil
                    self.exportTask = nil
                    self.lastSavedURL = dest
                    self.addToHistory(.gif, dest, savedText: "Saved GIF")
                }
            } catch {
                await MainActor.run {
                    self.exportProgress = nil
                    self.exportTask = nil
                    self.statusText = error.localizedDescription
                }
            }
        }
    }
}
