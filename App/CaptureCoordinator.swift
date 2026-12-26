import AppKit
import Foundation

@MainActor
final class CaptureCoordinator {
    let settings: SettingsStore
    let permissions: PermissionManager
    let hotkeys: HotkeyManager

    private let stillEngine = StillCaptureEngine()
    private let overlayController = SelectionOverlayController()
    private let quickAccessManager = QuickAccessManager()
    private let pinnedManager = PinnedWindowManager()

    private var isCapturing = false

    init(
        settings: SettingsStore = .shared,
        permissions: PermissionManager = .shared,
        hotkeys: HotkeyManager = HotkeyManager()
    ) {
        self.settings = settings
        self.permissions = permissions
        self.hotkeys = hotkeys

        quickAccessManager.onPinRequested = { [weak self] result in
            self?.pinnedManager.pin(result: result)
        }

        hotkeys.onTrigger = { [weak self] action in
            self?.perform(action)
        }
    }

    func start() {
        SettingsStore.cleanupTempDragFiles()
        permissions.requestScreenRecordingOnFirstLaunchIfNeeded()
        hotkeys.registerAll(from: settings)
    }

    func reloadHotkeys() {
        hotkeys.registerAll(from: settings)
    }

    func perform(_ action: CaptureAction) {
        guard !isCapturing else { return }
        guard permissions.ensureScreenRecordingPermission() else { return }

        switch action {
        case .areaCapture:
            startInteractiveCapture(initialMode: .area)
        case .windowCapture:
            startInteractiveCapture(initialMode: .window)
        case .fullscreenCapture:
            captureFullscreen()
        case .previousAreaCapture:
            capturePreviousArea()
        }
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
                self.handleCaptureError(error)
            }
        }
    }

    private func handleOverlaySelection(_ selection: OverlaySelectionResult) {
        switch selection {
        case .cancelled:
            isCapturing = false

        case .area(let snapshot, let pixelRect):
            defer { isCapturing = false }
            do {
                let result = try stillEngine.crop(pixelRect: pixelRect, from: snapshot)
                settings.previousArea = PreviousAreaSelection(
                    displayID: snapshot.display.displayID,
                    pixelRect: pixelRect
                )
                presentCaptureResult(result)
            } catch {
                handleCaptureError(error)
            }

        case .window(let candidate, let display):
            Task { @MainActor in
                defer { self.isCapturing = false }
                do {
                    let result = try await self.stillEngine.captureWindow(
                        candidate,
                        on: display,
                        includeShadow: self.settings.includeWindowShadow
                    )
                    self.presentCaptureResult(result)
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

    private func presentCaptureResult(_ result: CapturedImageResult) {
        quickAccessManager.present(result: result, settings: settings)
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
