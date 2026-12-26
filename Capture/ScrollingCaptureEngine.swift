import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
import SwiftUI

enum ScrollingCaptureMode: String, CaseIterable, Identifiable {
    case manual
    case auto

    var id: String { rawValue }
    var title: String {
        switch self {
        case .manual: return "Manual Scroll"
        case .auto: return "Auto-Scroll"
        }
    }
}

/// Captures long scrolling content in Manual or Auto-Scroll mode and stitches frames via `FrameStitcher`.
@MainActor
final class ScrollingCaptureEngine: ObservableObject {
    @Published private(set) var isRunning = false
    @Published var mode: ScrollingCaptureMode = .manual
    @Published private(set) var totalHeightPixels: Int = 0
    @Published private(set) var framesStitched: Int = 0
    @Published private(set) var statusMessage: String = "Scroll slowly inside the selected region"

    var onFinished: ((Result<CapturedImageResult, Error>) -> Void)?

    private var display: DisplayGeometry?
    private var pixelRect: CGRect = .zero
    private var stitcher: FrameStitcher?
    private var captureTask: Task<Void, Never>?
    private var hudPanel: NSPanel?
    private var borderPanel: NSPanel?
    private var globalEscMonitor: Any?
    private var localEscMonitor: Any?

    func start(
        display: DisplayGeometry,
        pixelRect: CGRect,
        initialMode: ScrollingCaptureMode,
        permissions: PermissionManager
    ) {
        stop(deliverResult: false)

        if initialMode == .auto && !permissions.ensureAccessibilityPermission() {
            mode = .manual
        } else {
            mode = initialMode
        }

        self.display = display
        self.pixelRect = pixelRect
        self.stitcher = FrameStitcher(maxOutputHeight: 20_000)
        self.totalHeightPixels = Int(pixelRect.height)
        self.framesStitched = 0
        self.statusMessage = mode == .manual
            ? "Scroll your trackpad or mouse wheel slowly down. Press Esc or Done when finished."
            : "Auto-scrolling… Keep cursor inside region. Press Esc or Done anytime."
        self.isRunning = true

        showBorderAndHUD(display: display, pixelRect: pixelRect, permissions: permissions)
        installEscapeMonitors()
        startCaptureLoop()
    }

    func switchMode(to newMode: ScrollingCaptureMode, permissions: PermissionManager) {
        if newMode == .auto && !permissions.ensureAccessibilityPermission() {
            return
        }
        mode = newMode
        statusMessage = newMode == .manual
            ? "Manual mode — scroll down slowly."
            : "Auto-scrolling… Press Esc or Stop anytime."
    }

    func stop(deliverResult: Bool = true) {
        captureTask?.cancel()
        captureTask = nil
        removeEscapeMonitors()
        hudPanel?.orderOut(nil)
        hudPanel = nil
        borderPanel?.orderOut(nil)
        borderPanel = nil

        let wasRunning = isRunning
        isRunning = false

        guard deliverResult, wasRunning, let display, let stitcher else { return }

        if let finalImage = stitcher.finalizeImage() {
            let result = CapturedImageResult(
                id: UUID(),
                createdAt: Date(),
                image: finalImage,
                scale: display.scale,
                displayID: display.displayID
            )
            onFinished?(.success(result))
        } else {
            onFinished?(.failure(StillCaptureError.cropFailed))
        }
    }

    private func startCaptureLoop() {
        captureTask?.cancel()
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var consecutiveUnchanged = 0

            while !Task.isCancelled && self.isRunning {
                do {
                    guard let frame = try await self.captureCurrentRegionFrame() else {
                        try? await Task.sleep(for: .milliseconds(200))
                        continue
                    }

                    if let outcome = self.stitcher?.append(frame: frame) {
                        switch outcome {
                        case .initialized:
                            self.framesStitched = 1
                            self.totalHeightPixels = frame.height
                            consecutiveUnchanged = 0

                        case .stitched(_, let totalHeight):
                            self.framesStitched += 1
                            self.totalHeightPixels = totalHeight
                            self.statusMessage = self.mode == .manual
                                ? "Stitched \(self.framesStitched) frames (\(totalHeight) px)"
                                : "Auto-scrolling… \(totalHeight) px"
                            consecutiveUnchanged = 0

                        case .unchanged:
                            if self.mode == .auto {
                                consecutiveUnchanged += 1
                                if consecutiveUnchanged >= 2 {
                                    self.stop(deliverResult: true)
                                    return
                                }
                            }

                        case .lowConfidence:
                            self.statusMessage = "Match confidence low — scroll more slowly"

                        case .maxHeightReached:
                            self.statusMessage = "Maximum height reached"
                            self.stop(deliverResult: true)
                            return
                        }
                    }

                    if self.mode == .auto {
                        self.sendAutoScrollEvent()
                        try? await Task.sleep(for: .milliseconds(300))
                    } else {
                        try? await Task.sleep(for: .milliseconds(160))
                    }
                } catch {
                    self.stop(deliverResult: false)
                    self.onFinished?(.failure(error))
                    return
                }
            }
        }
    }

    private func captureCurrentRegionFrame() async throws -> CGImage? {
        guard let display else { return nil }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayID }) else {
            throw StillCaptureError.displayDisconnected
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: ownWindows)
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(
            x: pixelRect.minX / display.scale,
            y: pixelRect.minY / display.scale,
            width: pixelRect.width / display.scale,
            height: pixelRect.height / display.scale
        )
        config.width = max(1, Int(pixelRect.width.rounded()))
        config.height = max(1, Int(pixelRect.height.rounded()))
        config.showsCursor = false
        config.captureResolution = .best
        config.scalesToFit = false

        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    private func sendAutoScrollEvent() {
        guard let display else { return }
        // Place cursor at center of region in Quartz global coordinates before scrolling
        let quartzRect = CoordinateSpace.imagePixelsToQuartzGlobal(pixelRect, in: display)
        let centerQuartz = CGPoint(x: quartzRect.midX, y: quartzRect.midY)
        CGWarpMouseCursorPosition(centerQuartz)

        let stepPixels = max(60, Int((quartzRect.height * 0.35).rounded()))
        if let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: Int32(-stepPixels),
            wheel2: 0,
            wheel3: 0
        ) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func installEscapeMonitors() {
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Esc
                Task { @MainActor in
                    self?.stop(deliverResult: true)
                }
            }
        }
        localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.stop(deliverResult: true)
                }
                return nil
            }
            return event
        }
    }

    private func removeEscapeMonitors() {
        if let globalEscMonitor {
            NSEvent.removeMonitor(globalEscMonitor)
            self.globalEscMonitor = nil
        }
        if let localEscMonitor {
            NSEvent.removeMonitor(localEscMonitor)
            self.localEscMonitor = nil
        }
    }

    private func showBorderAndHUD(display: DisplayGeometry, pixelRect: CGRect, permissions: PermissionManager) {
        let localAppKit = CoordinateSpace.imagePixelsToLocalAppKit(pixelRect, in: display)
        let globalAppKit = CoordinateSpace.localAppKitToGlobal(localAppKit, in: display)

        // Non-interactive border around scrolling region
        let padded = globalAppKit.insetBy(dx: -2, dy: -2)
        let border = NSPanel(
            contentRect: padded,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        border.level = .floating
        border.isOpaque = false
        border.backgroundColor = .clear
        border.ignoresMouseEvents = true
        border.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let borderView = ScrollRegionBorderView(frame: NSRect(origin: .zero, size: padded.size))
        border.contentView = borderView
        border.orderFrontRegardless()
        borderPanel = border

        // Floating control HUD placed above or below the region
        let hudSize = NSSize(width: 340, height: 108)
        let hudX = min(max(globalAppKit.midX - hudSize.width / 2, display.appKitFrame.minX + 12), display.appKitFrame.maxX - hudSize.width - 12)
        var hudY = globalAppKit.minY - hudSize.height - 12
        if hudY < display.appKitFrame.minY + 12 {
            hudY = min(globalAppKit.maxY + 12, display.appKitFrame.maxY - hudSize.height - 12)
        }

        let hud = NSPanel(
            contentRect: NSRect(x: hudX, y: hudY, width: hudSize.width, height: hudSize.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hud.level = .floating
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = true
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let hudView = ScrollingHUDView(
            engine: self,
            onSwitchMode: { [weak self] newMode in
                self?.switchMode(to: newMode, permissions: permissions)
            },
            onStop: { [weak self] in
                self?.stop(deliverResult: true)
            },
            onCancel: { [weak self] in
                self?.stop(deliverResult: false)
            }
        )
        hud.contentView = NSHostingView(rootView: hudView)
        hud.orderFrontRegardless()
        hudPanel = hud
    }
}

private final class ScrollRegionBorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        path.lineWidth = 2.0
        NSColor.systemBlue.withAlphaComponent(0.9).setStroke()
        path.stroke()
    }
}

private struct ScrollingHUDView: View {
    @ObservedObject var engine: ScrollingCaptureEngine
    let onSwitchMode: (ScrollingCaptureMode) -> Void
    let onStop: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Mode", selection: Binding(
                    get: { engine.mode },
                    set: { onSwitchMode($0) }
                )) {
                    ForEach(ScrollingCaptureMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Spacer()

                Button("Cancel", action: onCancel)
                    .controlSize(.small)

                Button("Done", action: onStop)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            Text(engine.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Text("Height: \(engine.totalHeightPixels) px  •  Frames: \(engine.framesStitched)  •  Esc to finish")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.ultraThickMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
