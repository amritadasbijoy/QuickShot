import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

struct CapturedImageResult: @unchecked Sendable {
    let id: UUID
    let createdAt: Date
    let image: CGImage
    let scale: CGFloat
    let displayID: CGDirectDisplayID

    var pixelSize: CGSize {
        CGSize(width: image.width, height: image.height)
    }
}

struct FrozenDisplaySnapshot: @unchecked Sendable {
    let display: DisplayGeometry
    let scDisplay: SCDisplay
    let image: CGImage
}

struct WindowCandidate: @unchecked Sendable {
    let scWindow: SCWindow
    let title: String
    let appName: String
    /// Quartz / ScreenCaptureKit global frame (top-left origin).
    let quartzFrame: CGRect
}

struct FrozenScreenSession: @unchecked Sendable {
    let snapshots: [FrozenDisplaySnapshot]
    let windows: [WindowCandidate]
}

enum StillCaptureError: LocalizedError {
    case noDisplaysAvailable
    case displayDisconnected
    case cropFailed
    case noPreviousArea
    case imageEncodingFailed

    var errorDescription: String? {
        switch self {
        case .noDisplaysAvailable:
            return "No active displays were found."
        case .displayDisconnected:
            return "The display used for the previous capture is no longer connected."
        case .cropFailed:
            return "Could not crop the selected region."
        case .noPreviousArea:
            return "There is no previous area saved yet. Capture an area first."
        case .imageEncodingFailed:
            return "Could not encode the screenshot as PNG."
        }
    }
}

@MainActor
final class StillCaptureEngine {
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    /// Captures all connected displays simultaneously so open menus and tooltips stay frozen.
    func captureFrozenSession() async throws -> FrozenScreenSession {
        let displays = DisplayGeometry.allCurrentDisplays()
        guard !displays.isEmpty else {
            throw StillCaptureError.noDisplaysAvailable
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }

        let displayMap = Dictionary(uniqueKeysWithValues: displays.map { ($0.displayID, $0) })

        struct DisplayCaptureJob: @unchecked Sendable {
            let geometry: DisplayGeometry
            let scDisplay: SCDisplay
            let filter: SCContentFilter
            let config: SCStreamConfiguration
        }

        let jobs: [DisplayCaptureJob] = content.displays.compactMap { scDisplay in
            guard let geometry = displayMap[scDisplay.displayID] else { return nil }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: ownWindows)
            let config = SCStreamConfiguration()
            let pixelSize = geometry.capturePixelSize
            config.width = max(1, Int(pixelSize.width))
            config.height = max(1, Int(pixelSize.height))
            config.showsCursor = false
            config.captureResolution = .best
            config.scalesToFit = false
            return DisplayCaptureJob(geometry: geometry, scDisplay: scDisplay, filter: filter, config: config)
        }

        let snapshots = try await withThrowingTaskGroup(of: FrozenDisplaySnapshot.self) { group in
            for job in jobs {
                group.addTask {
                    let image = try await SCScreenshotManager.captureImage(
                        contentFilter: job.filter,
                        configuration: job.config
                    )
                    return FrozenDisplaySnapshot(display: job.geometry, scDisplay: job.scDisplay, image: image)
                }
            }

            var results: [FrozenDisplaySnapshot] = []
            for try await snapshot in group {
                results.append(snapshot)
            }
            return results
        }

        guard !snapshots.isEmpty else {
            throw StillCaptureError.noDisplaysAvailable
        }

        // Preserve front-to-back order returned by ScreenCaptureKit; filter to real visible windows.
        let candidates: [WindowCandidate] = content.windows.compactMap { window in
            guard window.isOnScreen else { return nil }
            guard window.owningApplication?.processID != ownPID else { return nil }
            guard window.frame.width >= 20, window.frame.height >= 20 else { return nil }
            // Exclude desktop/wallpaper and menubar-only layers
            guard window.windowLayer == 0 else { return nil }
            let appName = window.owningApplication?.applicationName ?? ""
            let title = window.title ?? ""
            return WindowCandidate(
                scWindow: window,
                title: title,
                appName: appName,
                quartzFrame: window.frame
            )
        }

        return FrozenScreenSession(snapshots: snapshots, windows: candidates)
    }

    /// Crops a top-left image pixel rect from a frozen display snapshot.
    func crop(pixelRect: CGRect, from snapshot: FrozenDisplaySnapshot) throws -> CapturedImageResult {
        let clamped = CoordinateSpace.clampPixelRect(pixelRect, to: snapshot.display)
        guard clamped.width >= 1, clamped.height >= 1,
              let cropped = snapshot.image.cropping(to: clamped) else {
            throw StillCaptureError.cropFailed
        }

        return CapturedImageResult(
            id: UUID(),
            createdAt: Date(),
            image: cropped,
            scale: snapshot.display.scale,
            displayID: snapshot.display.displayID
        )
    }

    /// Captures a single window independently so windows in front of it are excluded.
    func captureWindow(
        _ candidate: WindowCandidate,
        on display: DisplayGeometry,
        includeShadow: Bool
    ) async throws -> CapturedImageResult {
        let filter = SCContentFilter(desktopIndependentWindow: candidate.scWindow)
        let config = SCStreamConfiguration()
        let contentScale = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : display.scale
        let rect = filter.contentRect.isEmpty ? candidate.quartzFrame : filter.contentRect
        config.width = max(1, Int((rect.width * contentScale).rounded()))
        config.height = max(1, Int((rect.height * contentScale).rounded()))
        config.showsCursor = false
        config.captureResolution = .best
        config.scalesToFit = false
        config.ignoreShadowsSingleWindow = !includeShadow

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return CapturedImageResult(
            id: UUID(),
            createdAt: Date(),
            image: image,
            scale: contentScale,
            displayID: display.displayID
        )
    }

    /// Captures the full display currently containing the mouse cursor.
    func captureFullscreenUnderCursor() async throws -> CapturedImageResult {
        let displays = DisplayGeometry.allCurrentDisplays()
        guard !displays.isEmpty else {
            throw StillCaptureError.noDisplaysAvailable
        }

        let cursorLocation = NSEvent.mouseLocation
        let targetGeometry = CoordinateSpace.display(containingAppKitPoint: cursorLocation, in: displays) ?? displays[0]

        return try await captureDisplay(targetGeometry)
    }

    /// Re-captures the previously selected area on its remembered display.
    func capturePreviousArea(_ previous: PreviousAreaSelection) async throws -> CapturedImageResult {
        let displays = DisplayGeometry.allCurrentDisplays()
        guard let targetGeometry = displays.first(where: { $0.displayID == previous.displayID }) else {
            throw StillCaptureError.displayDisconnected
        }

        let fullResult = try await captureDisplay(targetGeometry)
        let clamped = CoordinateSpace.clampPixelRect(previous.pixelRect, to: targetGeometry)
        guard clamped.width >= 1, clamped.height >= 1,
              let cropped = fullResult.image.cropping(to: clamped) else {
            throw StillCaptureError.cropFailed
        }

        return CapturedImageResult(
            id: UUID(),
            createdAt: Date(),
            image: cropped,
            scale: targetGeometry.scale,
            displayID: targetGeometry.displayID
        )
    }

    private func captureDisplay(_ geometry: DisplayGeometry) async throws -> CapturedImageResult {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == geometry.displayID }) else {
            throw StillCaptureError.displayDisconnected
        }
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: ownWindows)
        let config = SCStreamConfiguration()
        let pixelSize = geometry.capturePixelSize
        config.width = max(1, Int(pixelSize.width))
        config.height = max(1, Int(pixelSize.height))
        config.showsCursor = false
        config.captureResolution = .best
        config.scalesToFit = false

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return CapturedImageResult(
            id: UUID(),
            createdAt: Date(),
            image: image,
            scale: geometry.scale,
            displayID: geometry.displayID
        )
    }

    // MARK: - PNG Export & Clipboard Helpers (preserving source color profile)

    nonisolated static func encodePNG(image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw StillCaptureError.imageEncodingFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw StillCaptureError.imageEncodingFailed
        }
        return data as Data
    }

    static func writeTempDragPNG(for result: CapturedImageResult) throws -> URL {
        let dir = SettingsStore.tempDragDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let stamp = formatter.string(from: result.createdAt)
        let shortID = result.id.uuidString.prefix(6)
        let fileURL = dir.appendingPathComponent("QuickShot-\(stamp)-\(shortID).png")
        let pngData = try encodePNG(image: result.image)
        try pngData.write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// Removes the temporary drag copies of one capture.
    static func removeTempDragPNGs(for id: UUID) throws {
        let dir = SettingsStore.tempDragDirectory
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        let suffix = "-\(id.uuidString.prefix(6)).png"
        for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasSuffix(suffix) {
            try FileManager.default.removeItem(at: file)
        }
    }

    static func copyToClipboard(image: CGImage, scale: CGFloat) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let pngData = try? encodePNG(image: image) {
            pasteboard.setData(pngData, forType: .png)
        }
        let pointSize = NSSize(
            width: CGFloat(image.width) / max(scale, 1.0),
            height: CGFloat(image.height) / max(scale, 1.0)
        )
        let nsImage = NSImage(cgImage: image, size: pointSize)
        pasteboard.writeObjects([nsImage])
    }
}
