import AppKit
import CoreGraphics
import Foundation

enum OverlaySelectionMode: Equatable {
    case area
    case window
}

enum OverlaySelectionResult {
    case area(snapshot: FrozenDisplaySnapshot, pixelRect: CGRect)
    case window(candidate: WindowCandidate, display: DisplayGeometry)
    case cancelled
}

/// Manages one frozen-screen overlay panel per connected display.
@MainActor
final class SelectionOverlayController {
    private var panels: [SelectionOverlayPanel] = []
    private var mode: OverlaySelectionMode = .area
    private var completion: ((OverlaySelectionResult) -> Void)?
    private var previousCursorPushed = false

    func present(
        session: FrozenScreenSession,
        initialMode: OverlaySelectionMode,
        completion: @escaping (OverlaySelectionResult) -> Void
    ) {
        dismiss()
        self.mode = initialMode
        self.completion = completion

        let cursorGlobal = NSEvent.mouseLocation
        var keyPanel: SelectionOverlayPanel?

        for snapshot in session.snapshots {
            let panel = SelectionOverlayPanel(
                snapshot: snapshot,
                windows: session.windows,
                initialMode: initialMode,
                onToggleMode: { [weak self] in
                    self?.toggleMode()
                },
                onComplete: { [weak self] result in
                    self?.finish(with: result)
                }
            )
            panels.append(panel)
            panel.orderFrontRegardless()
            if snapshot.display.appKitFrame.contains(cursorGlobal) {
                keyPanel = panel
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        (keyPanel ?? panels.first)?.makeKeyAndOrderFront(nil)
        NSCursor.crosshair.push()
        previousCursorPushed = true
    }

    func dismiss() {
        if previousCursorPushed {
            NSCursor.pop()
            previousCursorPushed = false
        }
        for panel in panels {
            panel.orderOut(nil)
        }
        panels.removeAll()
        completion = nil
    }

    private func toggleMode() {
        mode = (mode == .area) ? .window : .area
        for panel in panels {
            panel.setMode(mode)
        }
    }

    private func finish(with result: OverlaySelectionResult) {
        let callback = completion
        dismiss()
        callback?(result)
    }
}

private final class SelectionOverlayPanel: NSPanel {
    private let overlayView: SelectionOverlayView

    init(
        snapshot: FrozenDisplaySnapshot,
        windows: [WindowCandidate],
        initialMode: OverlaySelectionMode,
        onToggleMode: @escaping () -> Void,
        onComplete: @escaping (OverlaySelectionResult) -> Void
    ) {
        self.overlayView = SelectionOverlayView(
            snapshot: snapshot,
            windows: windows,
            initialMode: initialMode,
            onToggleMode: onToggleMode,
            onComplete: onComplete
        )

        super.init(
            contentRect: snapshot.display.appKitFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .screenSaver
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        overlayView.frame = NSRect(origin: .zero, size: snapshot.display.appKitFrame.size)
        contentView = overlayView
        makeFirstResponder(overlayView)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    func setMode(_ mode: OverlaySelectionMode) {
        overlayView.mode = mode
    }
}

private final class SelectionOverlayView: NSView {
    private let snapshot: FrozenDisplaySnapshot
    private let windows: [WindowCandidate]
    private let onToggleMode: () -> Void
    private let onComplete: (OverlaySelectionResult) -> Void

    var mode: OverlaySelectionMode {
        didSet {
            if mode == .window {
                dragStartLocal = nil
                dragCurrentLocal = nil
                updateHoveredWindow()
            } else {
                hoveredWindow = nil
            }
            needsDisplay = true
        }
    }

    private var cursorLocal: CGPoint?
    private var dragStartLocal: CGPoint?
    private var dragCurrentLocal: CGPoint?
    private var hoveredWindow: WindowCandidate?
    private var trackingArea: NSTrackingArea?

    init(
        snapshot: FrozenDisplaySnapshot,
        windows: [WindowCandidate],
        initialMode: OverlaySelectionMode,
        onToggleMode: @escaping () -> Void,
        onComplete: @escaping (OverlaySelectionResult) -> Void
    ) {
        self.snapshot = snapshot
        self.windows = windows
        self.mode = initialMode
        self.onToggleMode = onToggleMode
        self.onComplete = onComplete
        super.init(frame: NSRect(origin: .zero, size: snapshot.display.appKitFrame.size))

        let globalMouse = NSEvent.mouseLocation
        if snapshot.display.appKitFrame.contains(globalMouse) {
            cursorLocal = CoordinateSpace.appKitGlobalToLocal(globalMouse, in: snapshot.display)
            if initialMode == .window {
                updateHoveredWindow()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Keyboard Events

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Esc
            onComplete(.cancelled)
        case 49: // Space
            onToggleMode()
        default:
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onComplete(.cancelled)
    }

    // MARK: - Mouse Events

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        cursorLocal = local
        if mode == .window {
            updateHoveredWindow()
        }
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        window?.makeKey()
        let local = convert(event.locationInWindow, from: nil)
        cursorLocal = local
        if mode == .window {
            updateHoveredWindow()
        }
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        if dragStartLocal == nil {
            cursorLocal = nil
            hoveredWindow = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        cursorLocal = local

        if mode == .window {
            updateHoveredWindow()
            if let candidate = hoveredWindow {
                onComplete(.window(candidate: candidate, display: snapshot.display))
            }
            return
        }

        dragStartLocal = local
        dragCurrentLocal = local
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard mode == .area, dragStartLocal != nil else { return }
        let local = convert(event.locationInWindow, from: nil)
        // Clamp strictly to this single display's bounds
        let clampedX = min(max(local.x, 0), bounds.width)
        let clampedY = min(max(local.y, 0), bounds.height)
        let clampedPoint = CGPoint(x: clampedX, y: clampedY)
        cursorLocal = clampedPoint
        dragCurrentLocal = clampedPoint
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard mode == .area, let start = dragStartLocal, let current = dragCurrentLocal else { return }
        let localSelection = CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
        let pixelRect = CoordinateSpace.localAppKitToImagePixels(localSelection, in: snapshot.display)
        dragStartLocal = nil
        dragCurrentLocal = nil

        if pixelRect.width >= 2, pixelRect.height >= 2 {
            onComplete(.area(snapshot: snapshot, pixelRect: pixelRect))
        } else {
            needsDisplay = true
        }
    }

    private func updateHoveredWindow() {
        guard let cursorLocal else {
            hoveredWindow = nil
            return
        }
        let globalAppKit = CoordinateSpace.localAppKitToGlobal(cursorLocal, in: snapshot.display)
        let globalQuartz = CoordinateSpace.appKitGlobalToQuartzGlobal(
            globalAppKit,
            primaryDisplayHeight: snapshot.display.primaryDisplayHeight
        )
        hoveredWindow = windows.first { $0.quartzFrame.contains(globalQuartz) }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. Draw the frozen display image at exact 1:1 display bounds
        ctx.interpolationQuality = .none
        ctx.draw(snapshot.image, in: bounds)

        // 2. Dim overlay
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.fill(bounds)

        if mode == .area {
            drawAreaMode(in: ctx)
        } else {
            drawWindowMode(in: ctx)
        }

        drawModeHintPill()
    }

    private func drawAreaMode(in ctx: CGContext) {
        if let start = dragStartLocal, let current = dragCurrentLocal {
            let selection = CoordinateSpace.clampToDisplay(
                CGRect(
                    x: min(start.x, current.x),
                    y: min(start.y, current.y),
                    width: abs(current.x - start.x),
                    height: abs(current.y - start.y)
                ),
                in: snapshot.display
            )

            if selection.width > 0, selection.height > 0 {
                // Reveal sharp un-dimmed frozen image inside selection
                ctx.saveGState()
                ctx.clip(to: selection)
                ctx.draw(snapshot.image, in: bounds)
                ctx.restoreGState()

                // Crisp selection border
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
                ctx.setLineWidth(1.5)
                ctx.stroke(selection.insetBy(dx: 0.75, dy: 0.75))

                // Pixel size badge (W x H)
                let pixelRect = CoordinateSpace.localAppKitToImagePixels(selection, in: snapshot.display)
                let sizeLabel = "\(Int(pixelRect.width)) × \(Int(pixelRect.height)) px"
                drawBadge(
                    text: sizeLabel,
                    near: CGPoint(x: selection.minX, y: selection.maxY + 8)
                )
            }
        }

        if let cursorLocal {
            drawCrosshair(at: cursorLocal, in: ctx)
            drawMagnifierLoupe(at: cursorLocal, in: ctx)
        }
    }

    private func drawWindowMode(in ctx: CGContext) {
        guard let candidate = hoveredWindow else { return }
        let localWindowRect = CoordinateSpace.clampToDisplay(
            CoordinateSpace.quartzGlobalToLocalAppKit(candidate.quartzFrame, in: snapshot.display),
            in: snapshot.display
        )
        guard !localWindowRect.isEmpty else { return }

        // Reveal un-dimmed window region
        ctx.saveGState()
        ctx.clip(to: localWindowRect)
        ctx.draw(snapshot.image, in: bounds)
        ctx.restoreGState()

        // Highlight tint + border
        ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor)
        ctx.fill(localWindowRect)
        ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
        ctx.setLineWidth(3.0)
        ctx.stroke(localWindowRect.insetBy(dx: 1.5, dy: 1.5))

        let label = candidate.title.isEmpty
            ? candidate.appName
            : "\(candidate.appName) — \(candidate.title)"
        if !label.isEmpty {
            drawBadge(
                text: String(label.prefix(50)),
                near: CGPoint(x: localWindowRect.minX + 12, y: localWindowRect.maxY - 34)
            )
        }
    }

    private func drawCrosshair(at point: CGPoint, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.65).cgColor)
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: [4, 4])

        ctx.move(to: CGPoint(x: 0, y: point.y))
        ctx.addLine(to: CGPoint(x: bounds.width, y: point.y))
        ctx.move(to: CGPoint(x: point.x, y: 0))
        ctx.addLine(to: CGPoint(x: point.x, y: bounds.height))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawMagnifierLoupe(at point: CGPoint, in ctx: CGContext) {
        let loupeDiameter: CGFloat = 112
        let samplePixelRadius: CGFloat = 14 // 28x28 pixels zoomed to 112x112
        let offset: CGFloat = 24

        // Place loupe away from screen edges
        var loupeX = point.x + offset
        var loupeY = point.y - loupeDiameter - offset
        if loupeX + loupeDiameter > bounds.maxX - 12 {
            loupeX = point.x - loupeDiameter - offset
        }
        if loupeY < bounds.minY + 12 {
            loupeY = point.y + offset
        }
        let loupeRect = CGRect(x: loupeX, y: loupeY, width: loupeDiameter, height: loupeDiameter)

        let centerPixel = CoordinateSpace.localAppKitToImagePixels(point, in: snapshot.display)
        let cropPixelRect = CoordinateSpace.clampPixelRect(
            CGRect(
                x: centerPixel.x - samplePixelRadius,
                y: centerPixel.y - samplePixelRadius,
                width: samplePixelRadius * 2,
                height: samplePixelRadius * 2
            ),
            to: snapshot.display
        )

        guard cropPixelRect.width >= 2, cropPixelRect.height >= 2,
              let zoomedImage = snapshot.image.cropping(to: cropPixelRect) else {
            return
        }

        ctx.saveGState()
        let circlePath = CGPath(ellipseIn: loupeRect, transform: nil)
        ctx.addPath(circlePath)
        ctx.clip()

        ctx.interpolationQuality = .none
        ctx.draw(zoomedImage, in: loupeRect)

        // Center pixel reticle
        let midX = loupeRect.midX
        let midY = loupeRect.midY
        ctx.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.9).cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(CGRect(x: midX - 3, y: midY - 3, width: 6, height: 6))
        ctx.restoreGState()

        // Outer ring
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(2.0)
        ctx.strokeEllipse(in: loupeRect)
        ctx.restoreGState()

        // Coordinates label below loupe
        let coordText = "X:\(Int(centerPixel.x)) Y:\(Int(centerPixel.y))"
        drawBadge(
            text: coordText,
            near: CGPoint(x: loupeRect.minX, y: max(8, loupeRect.minY - 26))
        )
    }

    private func drawModeHintPill() {
        let text = mode == .area
            ? "Area Capture  •  Space: Window Mode  •  Esc: Cancel"
            : "Window Capture  •  Click Window  •  Space: Area Mode  •  Esc: Cancel"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pillW = size.width + 24
        let pillH = size.height + 12
        let pillRect = CGRect(
            x: (bounds.width - pillW) / 2,
            y: bounds.height - pillH - 36,
            width: pillW,
            height: pillH
        )
        let path = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
        NSColor.black.withAlphaComponent(0.75).setFill()
        path.fill()

        (text as NSString).draw(
            at: CGPoint(x: pillRect.minX + 12, y: pillRect.minY + 6),
            withAttributes: attrs
        )
    }

    private func drawBadge(text: String, near origin: CGPoint) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let paddingX: CGFloat = 8
        let paddingY: CGFloat = 4
        let badgeW = textSize.width + paddingX * 2
        let badgeH = textSize.height + paddingY * 2

        let clampedX = min(max(origin.x, 8), bounds.width - badgeW - 8)
        let clampedY = min(max(origin.y, 8), bounds.height - badgeH - 8)
        let rect = CGRect(x: clampedX, y: clampedY, width: badgeW, height: badgeH)

        let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        NSColor.black.withAlphaComponent(0.78).setFill()
        path.fill()

        (text as NSString).draw(
            at: CGPoint(x: rect.minX + paddingX, y: rect.minY + paddingY),
            withAttributes: attrs
        )
    }
}
