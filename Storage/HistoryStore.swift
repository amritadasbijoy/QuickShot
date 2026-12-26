import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum CaptureKind: String, Codable, Sendable {
    case image
    case video
    case gif
}

// MARK: - Section 5 Data Models (Shared across Milestones 2-5)

struct CodableColor: Codable, Equatable, Sendable {
    var red: CGFloat
    var green: CGFloat
    var blue: CGFloat
    var alpha: CGFloat

    init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    init(nsColor: NSColor) {
        let converted = nsColor.usingColorSpace(.sRGB) ?? nsColor
        self.red = converted.redComponent
        self.green = converted.greenComponent
        self.blue = converted.blueComponent
        self.alpha = converted.alphaComponent
    }

    var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

struct AnnotationStyle: Codable, Equatable, Sendable {
    var color: CodableColor
    var lineWidth: CGFloat
    var isFilled: Bool
    var opacity: CGFloat

    static let defaultRed = AnnotationStyle(
        color: CodableColor(red: 0.96, green: 0.26, blue: 0.21, alpha: 1.0),
        lineWidth: 4,
        isFilled: false,
        opacity: 1.0
    )
}

enum RedactionMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case solid
    case blur
    case pixelate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .solid: return "Solid Fill (Safest)"
        case .blur: return "Blur"
        case .pixelate: return "Pixelate"
        }
    }
}

enum AnnotationKind: Codable, Equatable, Sendable {
    case arrow(start: CGPoint, end: CGPoint)   // 0...1 inside frame
    case line(start: CGPoint, end: CGPoint)    // 0...1 inside frame
    case rectangle
    case ellipse
    case text(content: String, fontSize: CGFloat, hasBackground: Bool)
    case redaction(mode: RedactionMode, intensity: CGFloat)
    case counter                               // number comes from order
    case highlight(points: [CGPoint])          // 0...1 inside frame
}

struct AnnotationElement: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var frame: CGRect                // image pixels, top-left origin
    var style: AnnotationStyle
    var kind: AnnotationKind

    init(id: UUID = UUID(), frame: CGRect, style: AnnotationStyle, kind: AnnotationKind) {
        self.id = id
        self.frame = frame
        self.style = style
        self.kind = kind
    }
}

enum AspectRatioPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case auto
    case ratio16x9
    case ratio4x3
    case ratio1x1

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .ratio16x9: return "16:9"
        case .ratio4x3: return "4:3"
        case .ratio1x1: return "1:1"
        }
    }

    var ratio: CGFloat? {
        switch self {
        case .auto: return nil
        case .ratio16x9: return 16.0 / 9.0
        case .ratio4x3: return 4.0 / 3.0
        case .ratio1x1: return 1.0
        }
    }
}

enum BackgroundFill: Codable, Equatable, Sendable {
    case solid(CodableColor)
    case gradient(start: CodableColor, end: CodableColor, angleDegrees: Double)
    case image(filePath: String)
}

struct BackgroundStyle: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var padding: CGFloat
    var autoBalance: Bool
    var cornerRadius: CGFloat
    var shadowStrength: CGFloat      // 0...1
    var insetBorder: Bool
    var fill: BackgroundFill
    var aspectRatio: AspectRatioPreset

    static let defaultPreset = BackgroundStyle(
        isEnabled: false,
        padding: 48,
        autoBalance: false,
        cornerRadius: 14,
        shadowStrength: 0.45,
        insetBorder: false,
        fill: .gradient(
            start: CodableColor(red: 0.19, green: 0.36, blue: 0.88),
            end: CodableColor(red: 0.54, green: 0.25, blue: 0.85),
            angleDegrees: 135
        ),
        aspectRatio: .auto
    )
}

struct AnnotationDocument: Codable, Equatable, Sendable {
    var cropRect: CGRect?            // image pixels, top-left origin
    var background: BackgroundStyle?
    var elements: [AnnotationElement] // array order = drawing order

    init(cropRect: CGRect? = nil, background: BackgroundStyle? = nil, elements: [AnnotationElement] = []) {
        self.cropRect = cropRect
        self.background = background
        self.elements = elements
    }

    /// Computes the 1-based display number for a step counter element from array order.
    func counterNumber(for elementID: UUID) -> Int? {
        var count = 0
        for element in elements {
            if case .counter = element.kind {
                count += 1
                if element.id == elementID {
                    return count
                }
            }
        }
        return nil
    }
}

struct CaptureItem: Identifiable, Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let id: UUID
    let schemaVersion: Int
    let createdAt: Date
    let kind: CaptureKind
    var fileName: String             // relative, never an absolute path
    var thumbnailName: String        // relative
    let pixelSize: CGSize
    let scale: CGFloat
    var duration: TimeInterval?      // video and gif only
    var document: AnnotationDocument?
}

extension CaptureItem {
    /// Item for a capture that could not be saved to history, so it can still be edited and exported.
    init(unsaved result: CapturedImageResult) {
        self.init(
            id: result.id,
            schemaVersion: Self.currentSchemaVersion,
            createdAt: result.createdAt,
            kind: .image,
            fileName: "\(result.id.uuidString).png",
            thumbnailName: "\(result.id.uuidString)-thumb.png",
            pixelSize: result.pixelSize,
            scale: result.scale,
            duration: nil,
            document: nil
        )
    }
}

enum HistoryStoreError: LocalizedError {
    case itemNotFound

    var errorDescription: String? {
        "This capture is not in QuickShot History."
    }
}

// MARK: - Local History Store

@MainActor
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()

    @Published private(set) var items: [CaptureItem] = []

    let baseDirectory: URL
    private let capturesDirectory: URL
    private let thumbnailsDirectory: URL
    private let indexURL: URL

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.baseDirectory = appSupport.appendingPathComponent("QuickShot", isDirectory: true)
        }
        self.capturesDirectory = self.baseDirectory.appendingPathComponent("Captures", isDirectory: true)
        self.thumbnailsDirectory = self.baseDirectory.appendingPathComponent("Thumbnails", isDirectory: true)
        self.indexURL = self.baseDirectory.appendingPathComponent("history.json")

        ensureDirectories()
        load()
    }

    func fileURL(for item: CaptureItem) -> URL {
        capturesDirectory.appendingPathComponent(item.fileName)
    }

    func thumbnailURL(for item: CaptureItem) -> URL {
        thumbnailsDirectory.appendingPathComponent(item.thumbnailName)
    }

    func load() {
        ensureDirectories()
        guard let data = try? Data(contentsOf: indexURL) else {
            items = []
            return
        }

        // Decode leniently: if individual records are damaged or files are missing, skip without crashing.
        guard let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            items = []
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var validItems: [CaptureItem] = []
        for entry in rawArray {
            guard JSONSerialization.isValidJSONObject(entry),
                  let entryData = try? JSONSerialization.data(withJSONObject: entry),
                  let item = try? decoder.decode(CaptureItem.self, from: entryData) else {
                continue
            }
            guard FileManager.default.fileExists(atPath: fileURL(for: item).path) else {
                continue
            }
            validItems.append(item)
        }

        items = validItems.sorted { $0.createdAt > $1.createdAt }
        persistIndex()
    }

    @discardableResult
    func saveImageCapture(
        _ result: CapturedImageResult,
        maxSizeMB: Double,
        maxAgeDays: Int
    ) throws -> CaptureItem {
        ensureDirectories()
        let fileName = "\(result.id.uuidString).png"
        let thumbName = "\(result.id.uuidString)-thumb.png"

        let pngData = try StillCaptureEngine.encodePNG(image: result.image)
        try pngData.write(to: capturesDirectory.appendingPathComponent(fileName), options: .atomic)

        if let thumbData = Self.makeThumbnailPNG(from: result.image, maxPixelDimension: 420) {
            try? thumbData.write(to: thumbnailsDirectory.appendingPathComponent(thumbName), options: .atomic)
        }

        let item = CaptureItem(
            id: result.id,
            schemaVersion: CaptureItem.currentSchemaVersion,
            createdAt: result.createdAt,
            kind: .image,
            fileName: fileName,
            thumbnailName: thumbName,
            pixelSize: result.pixelSize,
            scale: result.scale,
            duration: nil,
            document: nil
        )

        items.insert(item, at: 0)
        enforceLimits(maxSizeMB: maxSizeMB, maxAgeDays: maxAgeDays)
        try writeIndex()
        return item
    }

    @discardableResult
    func saveMediaCapture(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        kind: CaptureKind,
        sourceFileURL: URL,
        thumbnailImage: CGImage?,
        pixelSize: CGSize,
        scale: CGFloat,
        duration: TimeInterval,
        maxSizeMB: Double,
        maxAgeDays: Int,
        moveSource: Bool = false
    ) throws -> CaptureItem {
        ensureDirectories()
        let ext = (kind == .gif) ? "gif" : "mp4"
        let fileName = "\(id.uuidString).\(ext)"
        let thumbName = "\(id.uuidString)-thumb.png"

        let destination = capturesDirectory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        if moveSource {
            try FileManager.default.moveItem(at: sourceFileURL, to: destination)
        } else {
            try FileManager.default.copyItem(at: sourceFileURL, to: destination)
        }

        if let thumbnailImage, let thumbData = Self.makeThumbnailPNG(from: thumbnailImage, maxPixelDimension: 420) {
            try? thumbData.write(to: thumbnailsDirectory.appendingPathComponent(thumbName), options: .atomic)
        }

        let item = CaptureItem(
            id: id,
            schemaVersion: CaptureItem.currentSchemaVersion,
            createdAt: createdAt,
            kind: kind,
            fileName: fileName,
            thumbnailName: thumbName,
            pixelSize: pixelSize,
            scale: scale,
            duration: duration,
            document: nil
        )

        items.insert(item, at: 0)
        enforceLimits(maxSizeMB: maxSizeMB, maxAgeDays: maxAgeDays)
        try writeIndex()
        return item
    }

    func updateDocument(_ document: AnnotationDocument, for itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        items[index].document = document
        persistIndex()
    }

    /// Replaces the stored base image and thumbnail with a flattened redacted image
    /// and clears the annotation document so original pixels are permanently gone.
    func replaceBaseImageWithFlattened(_ flattened: CGImage, for itemID: UUID) throws {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else {
            throw HistoryStoreError.itemNotFound
        }
        let item = items[index]
        let pngData = try StillCaptureEngine.encodePNG(image: flattened)
        try pngData.write(to: fileURL(for: item), options: .atomic)

        // Remove the old thumbnail first: it still shows the original pixels.
        let thumbnail = thumbnailURL(for: item)
        if FileManager.default.fileExists(atPath: thumbnail.path) {
            try FileManager.default.removeItem(at: thumbnail)
        }
        if let thumbData = Self.makeThumbnailPNG(from: flattened, maxPixelDimension: 420) {
            try? thumbData.write(to: thumbnail, options: .atomic)
        }

        var updated = item
        updated.document = nil
        items[index] = updated
        try writeIndex()
    }

    func loadCGImage(for item: CaptureItem) -> CGImage? {
        let url = fileURL(for: item)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    func loadThumbnailNSImage(for item: CaptureItem) -> NSImage? {
        let thumbPath = thumbnailURL(for: item)
        if let image = NSImage(contentsOf: thumbPath) {
            return image
        }
        if item.kind == .image {
            return NSImage(contentsOf: fileURL(for: item))
        }
        return nil
    }

    func delete(itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let removed = items.remove(at: index)
        try? FileManager.default.removeItem(at: fileURL(for: removed))
        try? FileManager.default.removeItem(at: thumbnailURL(for: removed))
        persistIndex()
    }

    func enforceLimits(maxSizeMB: Double, maxAgeDays: Int, now: Date = Date()) {
        // 1. Age limit
        if maxAgeDays > 0 {
            let cutoff = now.addingTimeInterval(-TimeInterval(maxAgeDays) * 86_400)
            let expired = items.filter { $0.createdAt < cutoff }
            for item in expired {
                try? FileManager.default.removeItem(at: fileURL(for: item))
                try? FileManager.default.removeItem(at: thumbnailURL(for: item))
            }
            items.removeAll { $0.createdAt < cutoff }
        }

        // 2. Total size limit (remove oldest first). An item that is bigger than the whole limit
        //    is not counted, so one long recording cannot push out every other capture.
        let maxBytes = Int64(max(1.0, maxSizeMB) * 1024.0 * 1024.0)
        let counted = items.map { (item: $0, size: fileByteSize(for: $0)) }.filter { $0.size <= maxBytes }
        var totalBytes = counted.reduce(Int64(0)) { $0 + $1.size }
        for entry in counted.reversed() where totalBytes > maxBytes {
            try? FileManager.default.removeItem(at: fileURL(for: entry.item))
            try? FileManager.default.removeItem(at: thumbnailURL(for: entry.item))
            items.removeAll { $0.id == entry.item.id }
            totalBytes -= entry.size
        }

        persistIndex()
    }

    private func fileByteSize(for item: CaptureItem) -> Int64 {
        let mainSize = (try? FileManager.default.attributesOfItem(atPath: fileURL(for: item).path)[.size] as? NSNumber)?.int64Value ?? 0
        let thumbSize = (try? FileManager.default.attributesOfItem(atPath: thumbnailURL(for: item).path)[.size] as? NSNumber)?.int64Value ?? 0
        return mainSize + thumbSize
    }

    private func ensureDirectories() {
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: capturesDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
    }

    private func persistIndex() {
        try? writeIndex()
    }

    private func writeIndex() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(items).write(to: indexURL, options: .atomic)
    }

    static func makeThumbnailPNG(from image: CGImage, maxPixelDimension: CGFloat) -> Data? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        guard w > 0, h > 0 else { return nil }
        let ratio = min(1.0, maxPixelDimension / max(w, h))
        let targetW = max(1, Int((w * ratio).rounded()))
        let targetH = max(1, Int((h * ratio).rounded()))

        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return try? StillCaptureEngine.encodePNG(image: image)
        }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let scaled = ctx.makeImage() else { return nil }
        return try? StillCaptureEngine.encodePNG(image: scaled)
    }
}
