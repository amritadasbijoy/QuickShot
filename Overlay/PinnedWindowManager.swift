import AppKit
import CoreGraphics
import Foundation

/// Manages frameless, always-on-top pinned screenshot windows.
@MainActor
final class PinnedWindowManager {
    private var pinnedPanels: [PinnedScreenshotPanel] = []

    func pin(result: CapturedImageResult) {
        let basePointSize = NSSize(
            width: CGFloat(result.image.width) / max(result.scale, 1.0),
            height: CGFloat(result.image.height) / max(result.scale, 1.0)
        )

        // Fit comfortably inside the active screen if the image is huge
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = screenFrame.width * 0.75
        let maxH = screenFrame.height * 0.75
        let fitScale = min(1.0, min(maxW / max(basePointSize.width, 1), maxH / max(basePointSize.height, 1)))
        let initialSize = NSSize(
            width: max(80, (basePointSize.width * fitScale).rounded()),
            height: max(80, (basePointSize.height * fitScale).rounded())
        )

        let cascadeOffset = CGFloat(pinnedPanels.count % 8) * 22
        let origin = NSPoint(
            x: screenFrame.midX - initialSize.width / 2 + cascadeOffset,
            y: screenFrame.midY - initialSize.height / 2 - cascadeOffset
        )

        let panel = PinnedScreenshotPanel(
            image: result.image,
            basePointSize: basePointSize,
            initialFrame: NSRect(origin: origin, size: initialSize),
            onClose: { [weak self] closingPanel in
                self?.unpin(closingPanel)
            }
        )
        pinnedPanels.append(panel)
        panel.orderFrontRegardless()
    }

    func unpin(_ panel: PinnedScreenshotPanel) {
        panel.orderOut(nil)
        pinnedPanels.removeAll { $0 === panel }
    }

    func unpinAll() {
        for panel in pinnedPanels {
            panel.orderOut(nil)
        }
        pinnedPanels.removeAll()
    }
}

final class PinnedScreenshotPanel: NSPanel {
    private let basePointSize: NSSize
    private var zoomScale: CGFloat
    private let onCloseCallback: (PinnedScreenshotPanel) -> Void

    init(
        image: CGImage,
        basePointSize: NSSize,
        initialFrame: NSRect,
        onClose: @escaping (PinnedScreenshotPanel) -> Void
    ) {
        self.basePointSize = basePointSize
        self.zoomScale = initialFrame.width / max(basePointSize.width, 1)
        self.onCloseCallback = onClose

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = PinnedImageView(
            frame: NSRect(origin: .zero, size: initialFrame.size),
            image: image,
            onDoubleClick: { [weak self] in
                guard let self else { return }
                self.onCloseCallback(self)
            },
            onScrollZoom: { [weak self] deltaY, isOptionPressed in
                guard let self else { return }
                if isOptionPressed {
                    self.adjustOpacity(delta: deltaY * 0.01)
                } else {
                    self.adjustZoom(delta: deltaY)
                }
            },
            onSetOpacity: { [weak self] value in
                self?.alphaValue = value
            },
            onClose: { [weak self] in
                guard let self else { return }
                self.onCloseCallback(self)
            }
        )
        view.autoresizingMask = [.width, .height]
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private func adjustZoom(delta: CGFloat) {
        let factor = 1.0 + (delta * 0.015)
        let newZoom = min(max(zoomScale * factor, 0.2), 4.0)
        guard abs(newZoom - zoomScale) > 0.001 else { return }
        zoomScale = newZoom

        let newSize = NSSize(
            width: max(60, (basePointSize.width * zoomScale).rounded()),
            height: max(60, (basePointSize.height * zoomScale).rounded())
        )
        let currentCenter = NSPoint(x: frame.midX, y: frame.midY)
        let newOrigin = NSPoint(
            x: currentCenter.x - newSize.width / 2,
            y: currentCenter.y - newSize.height / 2
        )
        setFrame(NSRect(origin: newOrigin, size: newSize), display: true)
    }

    private func adjustOpacity(delta: CGFloat) {
        alphaValue = min(max(alphaValue + delta, 0.2), 1.0)
    }
}

private final class PinnedImageView: NSView {
    private let cgImage: CGImage
    private let onDoubleClick: () -> Void
    private let onScrollZoom: (CGFloat, Bool) -> Void
    private let onSetOpacity: (CGFloat) -> Void
    private let onClose: () -> Void

    init(
        frame: NSRect,
        image: CGImage,
        onDoubleClick: @escaping () -> Void,
        onScrollZoom: @escaping (CGFloat, Bool) -> Void,
        onSetOpacity: @escaping (CGFloat) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.cgImage = image
        self.onDoubleClick = onDoubleClick
        self.onScrollZoom = onScrollZoom
        self.onSetOpacity = onSetOpacity
        self.onClose = onClose
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
        toolTip = "Scroll to zoom • Option+Scroll or Right-click for opacity • Double-click to close"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: bounds)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick()
        } else {
            super.mouseDown(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.5 : event.scrollingDeltaY * 3.0
        onScrollZoom(delta, event.modifierFlags.contains(.option))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for level in [100, 85, 70, 50, 30] {
            let item = NSMenuItem(
                title: "Opacity \(level)%",
                action: #selector(selectOpacity(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = level
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let closeItem = NSMenuItem(title: "Close Pinned Screenshot", action: #selector(handleClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)
        return menu
    }

    @objc private func selectOpacity(_ sender: NSMenuItem) {
        onSetOpacity(CGFloat(sender.tag) / 100.0)
    }

    @objc private func handleClose() {
        onClose()
    }
}
