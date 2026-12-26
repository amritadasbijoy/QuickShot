import AppKit
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// Manages stacked Quick Access floating cards in the configured screen corner.
@MainActor
final class QuickAccessManager {
    private var cards: [QuickAccessCardPanel] = []
    private let cardSize = NSSize(width: 344, height: 208)
    private let cardSpacing: CGFloat = 12
    private let edgeMargin: CGFloat = 18

    var onPinRequested: ((CapturedImageResult) -> Void)?
    var onOCRRequested: ((CapturedImageResult) -> Void)?
    var onAnnotateRequested: ((CaptureItem, CapturedImageResult) -> Void)?
    var onDeleteHistoryItem: ((UUID) -> Void)?

    func present(result: CapturedImageResult, historyItem: CaptureItem? = nil, autoCopied: Bool = false, settings: SettingsStore) {
        let tempDragURL = try? StillCaptureEngine.writeTempDragPNG(for: result)

        let panel = QuickAccessCardPanel(
            result: result,
            tempDragURL: tempDragURL,
            autoCopied: autoCopied,
            autoDismissSeconds: settings.autoDismissSeconds,
            size: cardSize,
            onCopy: {
                StillCaptureEngine.copyToClipboard(image: result.image, scale: result.scale)
            },
            onSave: { [weak self] panel in
                self?.saveCapture(result, panel: panel)
            },
            onPin: { [weak self] panel in
                self?.onPinRequested?(result)
                self?.dismiss(panel: panel, deleteTempFile: false)
            },
            onOCR: { [weak self] in
                self?.onOCRRequested?(result)
            },
            onAnnotate: onAnnotateRequested.map { handler in
                { [weak self] panel in
                    if let historyItem {
                        handler(historyItem, result)
                    }
                    self?.dismiss(panel: panel, deleteTempFile: false)
                }
            },
            onDelete: { [weak self] panel in
                if let historyItem {
                    self?.onDeleteHistoryItem?(historyItem.id)
                }
                self?.dismiss(panel: panel, deleteTempFile: true)
            },
            onDismiss: { [weak self] panel in
                // Closing the panel never deletes the capture.
                self?.dismiss(panel: panel, deleteTempFile: false)
            }
        )

        cards.append(panel)
        layoutCards(corner: settings.overlayCorner, animated: true)
        panel.orderFrontRegardless()
    }

    private func dismiss(panel: QuickAccessCardPanel, deleteTempFile: Bool) {
        panel.invalidateTimer()
        if deleteTempFile, let url = panel.tempDragURL {
            try? FileManager.default.removeItem(at: url)
        }
        panel.orderOut(nil)
        cards.removeAll { $0 === panel }
        layoutCards(corner: SettingsStore.shared.overlayCorner, animated: true)
    }

    private func saveCapture(_ result: CapturedImageResult, panel: QuickAccessCardPanel) {
        panel.pauseAutoDismiss()
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.png]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        savePanel.nameFieldStringValue = "QuickShot \(formatter.string(from: result.createdAt)).png"
        savePanel.canCreateDirectories = true

        NSApp.activate(ignoringOtherApps: true)
        let response = savePanel.runModal()
        if response == .OK, let url = savePanel.url {
            if let pngData = try? StillCaptureEngine.encodePNG(image: result.image) {
                try? pngData.write(to: url, options: .atomic)
            }
            dismiss(panel: panel, deleteTempFile: false)
        } else {
            panel.resumeAutoDismiss()
        }
    }

    private func layoutCards(corner: OverlayCorner, animated: Bool) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame

        for (index, panel) in cards.enumerated() {
            let x: CGFloat
            switch corner {
            case .bottomLeft:
                x = visible.minX + edgeMargin
            case .bottomRight:
                x = visible.maxX - cardSize.width - edgeMargin
            }
            let y = visible.minY + edgeMargin + CGFloat(index) * (cardSize.height + cardSpacing)
            let targetFrame = NSRect(origin: NSPoint(x: x, y: y), size: cardSize)

            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(targetFrame, display: true)
                }
            } else {
                panel.setFrame(targetFrame, display: true)
            }
        }
    }
}

private final class QuickAccessCardPanel: NSPanel {
    let tempDragURL: URL?
    private let autoDismissSeconds: Double
    private var dismissTimer: Timer?
    private var isHovered = false
    private var isPausedForModal = false
    private let onDismissCallback: (QuickAccessCardPanel) -> Void

    init(
        result: CapturedImageResult,
        tempDragURL: URL?,
        autoCopied: Bool,
        autoDismissSeconds: Double,
        size: NSSize,
        onCopy: @escaping () -> Void,
        onSave: @escaping (QuickAccessCardPanel) -> Void,
        onPin: @escaping (QuickAccessCardPanel) -> Void,
        onOCR: @escaping () -> Void,
        onAnnotate: ((QuickAccessCardPanel) -> Void)?,
        onDelete: @escaping (QuickAccessCardPanel) -> Void,
        onDismiss: @escaping (QuickAccessCardPanel) -> Void
    ) {
        self.tempDragURL = tempDragURL
        self.autoDismissSeconds = autoDismissSeconds
        self.onDismissCallback = onDismiss

        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let rootView = QuickAccessCardView(
            frame: NSRect(origin: .zero, size: size),
            result: result,
            tempDragURL: tempDragURL,
            autoCopied: autoCopied,
            onHoverChanged: { [weak self] hovering in
                self?.handleHoverChanged(hovering)
            },
            onCopy: onCopy,
            onSave: { [weak self] in
                guard let self else { return }
                onSave(self)
            },
            onPin: { [weak self] in
                guard let self else { return }
                onPin(self)
            },
            onOCR: onOCR,
            onAnnotate: onAnnotate.map { handler in
                { [weak self] in
                    guard let self else { return }
                    handler(self)
                }
            },
            onDelete: { [weak self] in
                guard let self else { return }
                onDelete(self)
            },
            onClose: { [weak self] in
                guard let self else { return }
                onDismiss(self)
            }
        )

        contentView = rootView
        scheduleAutoDismiss()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func pauseAutoDismiss() {
        isPausedForModal = true
        invalidateTimer()
    }

    func resumeAutoDismiss() {
        isPausedForModal = false
        if !isHovered {
            scheduleAutoDismiss()
        }
    }

    func invalidateTimer() {
        dismissTimer?.invalidate()
        dismissTimer = nil
    }

    private func handleHoverChanged(_ hovering: Bool) {
        isHovered = hovering
        if hovering {
            invalidateTimer()
        } else if !isPausedForModal {
            scheduleAutoDismiss()
        }
    }

    private func scheduleAutoDismiss() {
        invalidateTimer()
        guard autoDismissSeconds > 0 else { return }
        dismissTimer = Timer.scheduledTimer(withTimeInterval: autoDismissSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isHovered, !self.isPausedForModal else { return }
                self.onDismissCallback(self)
            }
        }
    }
}

private final class QuickAccessCardView: NSView {
    private let onHoverChanged: (Bool) -> Void
    private var trackingArea: NSTrackingArea?
    private let copyFeedbackLabel = NSTextField(labelWithString: "Copied")
    private let dragHintLabel = NSTextField(labelWithString: "Drag to share")

    private let onCopy: () -> Void
    private let onSave: () -> Void
    private let onPin: () -> Void
    private let onOCR: () -> Void
    private let onAnnotate: (() -> Void)?
    private let onDelete: () -> Void
    private let onClose: () -> Void

    init(
        frame: NSRect,
        result: CapturedImageResult,
        tempDragURL: URL?,
        autoCopied: Bool,
        onHoverChanged: @escaping (Bool) -> Void,
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onPin: @escaping () -> Void,
        onOCR: @escaping () -> Void,
        onAnnotate: (() -> Void)?,
        onDelete: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.onHoverChanged = onHoverChanged
        self.onCopy = onCopy
        self.onSave = onSave
        self.onPin = onPin
        self.onOCR = onOCR
        self.onAnnotate = onAnnotate
        self.onDelete = onDelete
        self.onClose = onClose
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        let visualEffect = NSVisualEffectView(frame: bounds)
        visualEffect.autoresizingMask = [.width, .height]
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        addSubview(visualEffect)

        // Draggable thumbnail area
        let thumbFrame = NSRect(x: 10, y: 44, width: bounds.width - 20, height: bounds.height - 56)
        let thumbnailView = DraggableThumbnailView(
            frame: thumbFrame,
            image: result.image,
            dragFileURL: tempDragURL
        )
        addSubview(thumbnailView)

        // Close button (top-right, does not delete capture)
        let closeButton = NSButton(
            image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close")!,
            target: self,
            action: #selector(handleClose)
        )
        closeButton.isBordered = false
        closeButton.contentTintColor = NSColor.white.withAlphaComponent(0.85)
        closeButton.frame = NSRect(x: bounds.width - 28, y: bounds.height - 28, width: 20, height: 20)
        closeButton.toolTip = "Close panel"
        addSubview(closeButton)

        // Dimension badge on thumbnail bottom-left
        let dimText = autoCopied
            ? "\(result.image.width)×\(result.image.height) • Copied"
            : "\(result.image.width)×\(result.image.height)"
        let dimLabel = NSTextField(labelWithString: dimText)
        dimLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
        dimLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        dimLabel.drawsBackground = true
        dimLabel.backgroundColor = NSColor.black.withAlphaComponent(0.62)
        dimLabel.wantsLayer = true
        dimLabel.layer?.cornerRadius = 4
        dimLabel.sizeToFit()
        dimLabel.frame = NSRect(
            x: 16,
            y: 50,
            width: dimLabel.frame.width + 8,
            height: dimLabel.frame.height + 2
        )
        addSubview(dimLabel)

        // Subtle "Drag to share" affordance shown on hover
        dragHintLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        dragHintLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        dragHintLabel.drawsBackground = true
        dragHintLabel.backgroundColor = NSColor.black.withAlphaComponent(0.65)
        dragHintLabel.alignment = .center
        dragHintLabel.wantsLayer = true
        dragHintLabel.layer?.cornerRadius = 5
        dragHintLabel.frame = NSRect(x: bounds.width - 96, y: 50, width: 80, height: 18)
        dragHintLabel.isHidden = true
        addSubview(dragHintLabel)

        // Copied feedback badge
        copyFeedbackLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        copyFeedbackLabel.textColor = .white
        copyFeedbackLabel.drawsBackground = true
        copyFeedbackLabel.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.9)
        copyFeedbackLabel.alignment = .center
        copyFeedbackLabel.wantsLayer = true
        copyFeedbackLabel.layer?.cornerRadius = 6
        copyFeedbackLabel.frame = NSRect(x: (bounds.width - 70) / 2, y: 98, width: 70, height: 22)
        copyFeedbackLabel.isHidden = true
        addSubview(copyFeedbackLabel)

        // Clean, uncluttered action bar: prominent Copy & Edit + compact icon buttons with tooltips
        var actionButtons: [NSButton] = [
            makeActionButton(title: "Copy", symbol: "doc.on.doc", action: #selector(handleCopy), tooltip: "Copy image to clipboard")
        ]
        if onAnnotate != nil {
            actionButtons.append(
                makeActionButton(title: "Edit", symbol: "pencil.tip.crop.circle", action: #selector(handleAnnotate), tooltip: "Annotate & frame screenshot")
            )
        }
        actionButtons.append(contentsOf: [
            makeIconButton(symbol: "square.and.arrow.down", action: #selector(handleSave), tooltip: "Save PNG…"),
            makeIconButton(symbol: "pin", action: #selector(handlePin), tooltip: "Pin on top of screen"),
            makeIconButton(symbol: "text.viewfinder", action: #selector(handleOCR), tooltip: "Copy text (OCR)"),
            makeIconButton(symbol: "trash", action: #selector(handleDelete), tooltip: "Delete capture", tint: .systemRed)
        ])

        let stack = NSStackView(views: actionButtons)
        stack.orientation = .horizontal
        stack.distribution = .gravityAreas
        stack.spacing = 6
        stack.frame = NSRect(x: 10, y: 8, width: bounds.width - 20, height: 28)
        addSubview(stack)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        dragHintLabel.isHidden = false
        onHoverChanged(true)
    }

    override func mouseExited(with event: NSEvent) {
        dragHintLabel.isHidden = true
        onHoverChanged(false)
    }

    private func makeActionButton(
        title: String,
        symbol: String,
        action: Selector,
        tooltip: String,
        tint: NSColor? = nil
    ) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        button.toolTip = tooltip
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            button.image = image
            button.imagePosition = .imageLeading
        }
        if let tint {
            button.contentTintColor = tint
        }
        return button
    }

    private func makeIconButton(
        symbol: String,
        action: Selector,
        tooltip: String,
        tint: NSColor? = nil
    ) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.toolTip = tooltip
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) {
            button.image = image
            button.imagePosition = .imageOnly
        }
        if let tint {
            button.contentTintColor = tint
        }
        return button
    }

    @objc private func handleCopy() {
        onCopy()
        copyFeedbackLabel.isHidden = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            self.copyFeedbackLabel.isHidden = true
        }
    }

    @objc private func handleSave() { onSave() }
    @objc private func handlePin() { onPin() }
    @objc private func handleOCR() { onOCR() }
    @objc private func handleAnnotate() { onAnnotate?() }
    @objc private func handleDelete() { onDelete() }
    @objc private func handleClose() { onClose() }
}

/// Thumbnail view that writes/holds a real temporary PNG and drags that file URL into Finder/browsers/apps.
private final class DraggableThumbnailView: NSView, NSDraggingSource {
    private let cgImage: CGImage
    private let dragFileURL: URL?
    private var mouseDownPoint: NSPoint?

    init(frame: NSRect, image: CGImage, dragFileURL: URL?) {
        self.cgImage = image
        self.dragFileURL = dragFileURL
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        toolTip = "Drag to drop PNG into Finder, browser, or apps"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let imgSize = CGSize(width: cgImage.width, height: cgImage.height)
        guard imgSize.width > 0, imgSize.height > 0 else { return }

        let scale = min(bounds.width / imgSize.width, bounds.height / imgSize.height)
        let drawW = imgSize.width * scale
        let drawH = imgSize.height * scale
        let drawRect = CGRect(
            x: (bounds.width - drawW) / 2,
            y: (bounds.height - drawH) / 2,
            width: drawW,
            height: drawH
        )
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: drawRect)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let downPoint = mouseDownPoint, let fileURL = dragFileURL else { return }
        let current = convert(event.locationInWindow, from: nil)
        let distance = hypot(current.x - downPoint.x, current.y - downPoint.y)
        guard distance >= 4 else { return }
        mouseDownPoint = nil

        let draggingItem = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        let previewSize = NSSize(width: min(bounds.width, 180), height: min(bounds.height, 120))
        let previewImage = NSImage(cgImage: cgImage, size: previewSize)
        draggingItem.setDraggingFrame(NSRect(origin: .zero, size: previewSize), contents: previewImage)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        return .copy
    }
}
