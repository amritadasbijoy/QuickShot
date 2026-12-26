import AppKit
import Foundation

@MainActor
final class CaptureCoordinator {
    let settings: SettingsStore
    let permissions: PermissionManager
    let hotkeys: HotkeyManager
    let history: HistoryStore
    let ocrService: any OCRService

    let quickAccessManager = QuickAccessManager()
    let pinnedManager = PinnedWindowManager()
    let editorController = EditorWindowController()
    let videoRecorder = VideoRecorderEngine()
    let recordingPreviewController = RecordingPreviewWindowController()
    let scrollingEngine = ScrollingCaptureEngine()

    var onOpenEditorRequested: ((CaptureItem, CGImage) -> Void)?
    var onOpenRecordingPreviewRequested: ((RecordingResult, _ savedToHistory: Bool) -> Void)?
    var onRecordingStateChanged: (() -> Void)?

    private let stillEngine = StillCaptureEngine()
    private let overlayController = SelectionOverlayController()
    private let toastHUD = ToastHUDController()

    private enum PendingOverlayIntent {
        case stillCapture
        case ocr
        case recordVideo
        case scrollingCapture
    }

    private var isCapturing = false
    private var isQuitting = false
    private var pendingIntent: PendingOverlayIntent = .stillCapture

    init(
        settings: SettingsStore = .shared,
        permissions: PermissionManager = .shared,
        hotkeys: HotkeyManager = HotkeyManager(),
        history: HistoryStore = .shared,
        ocrService: any OCRService = VisionOCRService()
    ) {
        self.settings = settings
        self.permissions = permissions
        self.hotkeys = hotkeys
        self.history = history
        self.ocrService = ocrService

        quickAccessManager.onPinRequested = { [weak self] result in
            self?.pinnedManager.pin(result: result)
        }

        quickAccessManager.onOCRRequested = { [weak self] result in
            self?.runOCR(on: result.image)
        }

        quickAccessManager.onAnnotateRequested = { [weak self] item, result in
            self?.onOpenEditorRequested?(item, result.image)
        }

        quickAccessManager.onDeleteHistoryItem = { [weak self] itemID in
            self?.history.delete(itemID: itemID)
        }

        hotkeys.onTrigger = { [weak self] action in
            self?.perform(action)
        }

        videoRecorder.onRecordingFinished = { [weak self] outcome in
            guard let self else { return }
            self.onRecordingStateChanged?()
            switch outcome {
            case .success(let recording):
                self.handleFinishedRecording(recording)
            case .failure(let error):
                self.handleCaptureError(error)
            }
        }

        scrollingEngine.onStoppedEarly = { [weak self] message in
            self?.toastHUD.show(message: message, duration: 6)
        }

        scrollingEngine.onFinished = { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .success(let result):
                self.presentCaptureResult(result)
            case .failure(let error):
                self.handleCaptureError(error)
            }
        }
    }

    /// Finishes a running recording so it is safely in History before the app quits.
    func finishRecordingBeforeQuit() async {
        isQuitting = true
        await videoRecorder.stopRecording()
    }

    /// Saves the recording straight away, so closing the preview or quitting cannot lose it.
    private func handleFinishedRecording(_ recording: RecordingResult) {
        do {
            let item = try history.saveMediaCapture(
                kind: .video,
                sourceFileURL: recording.fileURL,
                thumbnailImage: recording.thumbnailImage,
                pixelSize: recording.pixelSize,
                scale: recording.scale,
                duration: recording.duration,
                maxSizeMB: settings.historyMaxSizeMB,
                maxAgeDays: settings.historyMaxAgeDays,
                moveSource: true
            )
            guard !isQuitting else { return }
            let saved = RecordingResult(
                fileURL: history.fileURL(for: item),
                duration: recording.duration,
                pixelSize: recording.pixelSize,
                scale: recording.scale,
                thumbnailImage: recording.thumbnailImage
            )
            onOpenRecordingPreviewRequested?(saved, true)
        } catch {
            if isQuitting {
                presentInfoAlert(
                    title: "Recording Not Saved to History",
                    message: "\(error.localizedDescription)\n\nThe video is still here:\n\(recording.fileURL.path)"
                )
            } else {
                onOpenRecordingPreviewRequested?(recording, false)
            }
        }
    }

    func start() {
        SettingsStore.cleanupTempDragFiles()
        history.enforceLimits(maxSizeMB: settings.historyMaxSizeMB, maxAgeDays: settings.historyMaxAgeDays)
        permissions.requestScreenRecordingOnFirstLaunchIfNeeded()
        hotkeys.registerAll(from: settings)
    }

    func reloadHotkeys() {
        hotkeys.registerAll(from: settings)
    }

    func perform(_ action: CaptureAction) {
        if action == .recordVideo && videoRecorder.isRecording {
            stopVideoRecording()
            return
        }
        guard !isCapturing else { return }
        guard permissions.ensureScreenRecordingPermission() else { return }

        switch action {
        case .areaCapture:
            pendingIntent = .stillCapture
            startInteractiveCapture(initialMode: .area)
        case .windowCapture:
            pendingIntent = .stillCapture
            startInteractiveCapture(initialMode: .window)
        case .fullscreenCapture:
            captureFullscreen()
        case .previousAreaCapture:
            capturePreviousArea()
        case .ocrCapture:
            pendingIntent = .ocr
            startInteractiveCapture(initialMode: .area)
        case .recordVideo:
            pendingIntent = .recordVideo
            startInteractiveCapture(initialMode: .area)
        case .scrollingCapture:
            if scrollingEngine.isRunning {
                scrollingEngine.stop(deliverResult: true)
                return
            }
            pendingIntent = .scrollingCapture
            startInteractiveCapture(initialMode: .area)
        }
    }

    func togglePauseVideoRecording() {
        videoRecorder.togglePause()
        onRecordingStateChanged?()
    }

    func stopVideoRecording() {
        Task { @MainActor in
            await videoRecorder.stopRecording()
            onRecordingStateChanged?()
        }
    }

    func startFullscreenRecording() {
        guard !videoRecorder.isRecording else { return }
        guard permissions.ensureScreenRecordingPermission() else { return }
        let displays = DisplayGeometry.allCurrentDisplays()
        guard let target = CoordinateSpace.display(containingAppKitPoint: NSEvent.mouseLocation, in: displays) ?? displays.first else {
            return
        }
        beginVideoRecording(target: .fullscreen(display: target))
    }

    private func beginVideoRecording(target: RecordingTarget) {
        Task { @MainActor in
            var useMic = settings.recordMicrophone
            if useMic {
                let granted = await permissions.ensureMicrophonePermission()
                if !granted {
                    useMic = false
                }
            }
            do {
                try await videoRecorder.startRecording(
                    target: target,
                    captureSystemAudio: settings.recordSystemAudio,
                    captureMicrophone: useMic,
                    codec: settings.videoCodec
                )
                onRecordingStateChanged?()
            } catch {
                handleCaptureError(error)
            }
        }
    }

    func runOCR(on image: CGImage) {
        let usesLanguageCorrection = settings.ocrUsesLanguageCorrection
        let service = ocrService
        Task { @MainActor in
            do {
                let text = try await service.recognizeText(
                    in: image,
                    usesLanguageCorrection: usesLanguageCorrection
                )
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                let preview = text.replacingOccurrences(of: "\n", with: " ").prefix(42)
                self.toastHUD.show(message: "Copied text: \(preview)")
            } catch let error as OCRError {
                self.toastHUD.show(message: error.localizedDescription)
            } catch {
                self.toastHUD.show(message: "OCR failed: \(error.localizedDescription)")
            }
        }
    }

    func copyHistoryItem(_ item: CaptureItem) {
        if item.kind == .image, let image = history.loadCGImage(for: item) {
            StillCaptureEngine.copyToClipboard(image: image, scale: item.scale)
            toastHUD.show(message: "Copied image to clipboard")
        } else {
            let url = history.fileURL(for: item)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([url as NSURL])
            toastHUD.show(message: "Copied file to clipboard")
        }
    }

    func openHistoryItem(_ item: CaptureItem) {
        if item.kind == .image, let image = history.loadCGImage(for: item) {
            onOpenEditorRequested?(item, image)
            return
        }
        let url = history.fileURL(for: item)
        NSWorkspace.shared.open(url)
    }

    private func startInteractiveCapture(initialMode: OverlaySelectionMode) {
        isCapturing = true
        Task { @MainActor in
            do {
                let session = try await stillEngine.captureFrozenSession()
                overlayController.present(session: session, initialMode: initialMode) { [weak self] selection in
                    guard let self else { return }
                    self.handleOverlaySelection(selection)
                }
            } catch {
                self.isCapturing = false
                self.pendingIntent = .stillCapture
                self.handleCaptureError(error)
            }
        }
    }

    private func handleOverlaySelection(_ selection: OverlaySelectionResult) {
        let intent = pendingIntent
        pendingIntent = .stillCapture

        switch selection {
        case .cancelled:
            isCapturing = false

        case .area(let snapshot, let pixelRect):
            defer { isCapturing = false }
            if intent == .recordVideo {
                beginVideoRecording(target: .area(display: snapshot.display, pixelRect: pixelRect))
                return
            }
            if intent == .scrollingCapture {
                scrollingEngine.start(
                    display: snapshot.display,
                    pixelRect: pixelRect,
                    initialMode: .manual,
                    permissions: permissions
                )
                return
            }
            do {
                let result = try stillEngine.crop(pixelRect: pixelRect, from: snapshot)
                if intent == .ocr {
                    runOCR(on: result.image)
                } else {
                    settings.previousArea = PreviousAreaSelection(
                        displayID: snapshot.display.displayID,
                        pixelRect: pixelRect
                    )
                    presentCaptureResult(result)
                }
            } catch {
                handleCaptureError(error)
            }

        case .window(let candidate, let display):
            if intent == .recordVideo {
                isCapturing = false
                beginVideoRecording(target: .window(candidate: candidate, display: display))
                return
            }
            Task { @MainActor in
                defer { self.isCapturing = false }
                do {
                    let result = try await self.stillEngine.captureWindow(
                        candidate,
                        on: display,
                        includeShadow: self.settings.includeWindowShadow
                    )
                    if intent == .ocr {
                        self.runOCR(on: result.image)
                    } else {
                        self.presentCaptureResult(result)
                    }
                } catch {
                    self.handleCaptureError(error)
                }
            }
        }
    }

    private func captureFullscreen() {
        isCapturing = true
        Task { @MainActor in
            defer { self.isCapturing = false }
            do {
                let result = try await stillEngine.captureFullscreenUnderCursor()
                presentCaptureResult(result)
            } catch {
                handleCaptureError(error)
            }
        }
    }

    private func capturePreviousArea() {
        guard let previous = settings.previousArea else {
            presentInfoAlert(
                title: "No Previous Area",
                message: StillCaptureError.noPreviousArea.localizedDescription
            )
            return
        }

        isCapturing = true
        Task { @MainActor in
            defer { self.isCapturing = false }
            do {
                let result = try await stillEngine.capturePreviousArea(previous)
                presentCaptureResult(result)
            } catch {
                handleCaptureError(error)
            }
        }
    }

    func presentCaptureResult(_ result: CapturedImageResult) {
        if settings.autoCopyToClipboard {
            StillCaptureEngine.copyToClipboard(image: result.image, scale: result.scale)
        }
        var historyItem: CaptureItem?
        do {
            historyItem = try history.saveImageCapture(
                result,
                maxSizeMB: settings.historyMaxSizeMB,
                maxAgeDays: settings.historyMaxAgeDays
            )
        } catch {
            toastHUD.show(message: "Not saved to History: \(error.localizedDescription)", duration: 6)
        }
        quickAccessManager.present(
            result: result,
            historyItem: historyItem,
            autoCopied: settings.autoCopyToClipboard,
            settings: settings
        )
    }

    func showToast(_ message: String) {
        toastHUD.show(message: message)
    }

    private func handleCaptureError(_ error: Error) {
        if permissions.isPermissionError(error) {
            permissions.handleScreenRecordingPermissionLost()
            return
        }
        presentInfoAlert(
            title: "Capture Failed",
            message: error.localizedDescription
        )
    }

    private func presentInfoAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

/// Short non-activating toast HUD for OCR & clipboard feedback.
@MainActor
final class ToastHUDController {
    private var panel: NSPanel?
    private var dismissTimer: Timer?

    func show(message: String, duration: TimeInterval = 2.4) {
        dismissTimer?.invalidate()
        panel?.orderOut(nil)

        let label = NSTextField(labelWithString: message)
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        label.sizeToFit()

        let width = min(max(label.frame.width + 32, 180), 420)
        let height: CGFloat = 38
        label.frame = NSRect(x: 16, y: (height - label.frame.height) / 2, width: width - 32, height: label.frame.height)

        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(
            x: visible.midX - width / 2,
            y: visible.minY + 48,
            width: width,
            height: height
        )

        let hud = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hud.level = .floating
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = true
        hud.ignoresMouseEvents = true
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.cornerRadius = height / 2
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        container.addSubview(label)
        hud.contentView = container

        panel = hud
        hud.orderFrontRegardless()

        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.panel?.orderOut(nil)
                self?.panel = nil
            }
        }
    }
}
