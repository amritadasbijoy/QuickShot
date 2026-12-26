import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Shared rendering engine used by BOTH the Editor live preview and final PNG/JPEG/Clipboard export
/// so preview and export always match pixel-for-pixel.
enum ImageCompositor {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Renders the base image with all annotations, non-destructive crop, and optional background framing.
    /// Preserves the source display color profile.
    static func render(baseImage: CGImage, document: AnnotationDocument) -> CGImage {
        let colorSpace = baseImage.colorSpace ?? CGColorSpaceCreateDeviceRGB()

        // 1. Render annotations onto full-size base image (top-left pixel coordinate space)
        let annotated = renderAnnotations(onto: baseImage, document: document, colorSpace: colorSpace)

        // 2. Apply non-destructive crop (annotations keep original image pixel coordinates)
        let visible = visibleRect(imageWidth: annotated.width, imageHeight: annotated.height, cropRect: document.cropRect)
        let working = annotated.cropping(to: visible) ?? annotated

        // 3. Apply background & framing if enabled
        guard let background = document.background, background.isEnabled else {
            return working
        }

        return renderBackground(around: working, style: background, colorSpace: colorSpace)
    }

    /// Part of the base image that is shown after cropping (image pixels, top-left origin).
    static func visibleRect(imageWidth: Int, imageHeight: Int, cropRect: CGRect?) -> CGRect {
        let bounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        guard let cropRect else { return bounds }
        let clamped = cropRect.standardized.integral.intersection(bounds)
        guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else { return bounds }
        return clamped
    }

    // MARK: - Step 1: Annotations (Top-Left Image Pixels)

    private static func renderAnnotations(
        onto baseImage: CGImage,
        document: AnnotationDocument,
        colorSpace: CGColorSpace
    ) -> CGImage {
        guard !document.elements.isEmpty else { return baseImage }

        let width = baseImage.width
        let height = baseImage.height
        guard let ctx = makeContext(width: width, height: height, colorSpace: colorSpace) else {
            return baseImage
        }

        // Draw base image upright in standard CG coordinates (bottom-left origin)
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Render each element in array order
        for element in document.elements {
            switch element.kind {
            case .redaction(let mode, let intensity):
                drawRedaction(element: element, mode: mode, intensity: intensity, in: ctx, imageHeight: height)
            default:
                ctx.saveGState()
                // Flip into top-left image pixel coordinates for vector/text annotations
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1, y: -1)
                ctx.setAlpha(element.style.opacity)
                drawVectorElement(element, document: document, in: ctx)
                ctx.restoreGState()
            }
        }

        return ctx.makeImage() ?? baseImage
    }

    private static func drawRedaction(
        element: AnnotationElement,
        mode: RedactionMode,
        intensity: CGFloat,
        in ctx: CGContext,
        imageHeight: Int
    ) {
        let topLeftRect = element.frame.standardized
        guard topLeftRect.width >= 1, topLeftRect.height >= 1 else { return }

        // Convert top-left rect to CGContext bottom-left rect
        let cgRect = CGRect(
            x: topLeftRect.minX,
            y: CGFloat(imageHeight) - topLeftRect.maxY,
            width: topLeftRect.width,
            height: topLeftRect.height
        )

        switch mode {
        case .solid:
            ctx.saveGState()
            ctx.setAlpha(1.0) // Always fully opaque so underlying pixels are completely destroyed
            ctx.setFillColor(element.style.color.cgColor)
            ctx.fill(cgRect)
            ctx.restoreGState()

        case .blur, .pixelate:
            guard let snapshot = ctx.makeImage() else { return }
            let bounds = CGRect(x: 0, y: 0, width: snapshot.width, height: snapshot.height)
            let cropTopLeft = topLeftRect.integral.intersection(bounds)
            guard !cropTopLeft.isNull, cropTopLeft.width >= 2, cropTopLeft.height >= 2,
                  let regionImage = snapshot.cropping(to: cropTopLeft) else {
                return
            }

            let ciInput = CIImage(cgImage: regionImage)
            let filtered: CIImage?
            if mode == .blur {
                let radius = max(4.0, intensity * 24.0)
                let clamped = ciInput.clampedToExtent()
                filtered = clamped
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: ciInput.extent)
            } else {
                let scale = max(6.0, intensity * 32.0)
                filtered = ciInput
                    .applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: scale])
                    .cropped(to: ciInput.extent)
            }

            if let output = filtered,
               let rendered = ciContext.createCGImage(output, from: ciInput.extent) {
                ctx.saveGState()
                ctx.draw(rendered, in: cgRect)
                ctx.restoreGState()
            }
        }
    }

    private static func drawVectorElement(
        _ element: AnnotationElement,
        document: AnnotationDocument,
        in ctx: CGContext
    ) {
        let frame = element.frame.standardized
        let color = element.style.color.cgColor
        let lineWidth = max(1, element.style.lineWidth)

        switch element.kind {
        case .rectangle:
            ctx.setLineWidth(lineWidth)
            if element.style.isFilled {
                ctx.setFillColor(color)
                ctx.fill(frame)
            } else {
                ctx.setStrokeColor(color)
                ctx.stroke(frame)
            }

        case .ellipse:
            ctx.setLineWidth(lineWidth)
            if element.style.isFilled {
                ctx.setFillColor(color)
                ctx.fillEllipse(in: frame)
            } else {
                ctx.setStrokeColor(color)
                ctx.strokeEllipse(in: frame)
            }

        case .line(let relStart, let relEnd):
            let p1 = absolutePoint(relStart, in: frame)
            let p2 = absolutePoint(relEnd, in: frame)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.move(to: p1)
            ctx.addLine(to: p2)
            ctx.strokePath()

        case .arrow(let relStart, let relEnd):
            let p1 = absolutePoint(relStart, in: frame)
            let p2 = absolutePoint(relEnd, in: frame)
            let angle = atan2(p2.y - p1.y, p2.x - p1.x)
            let headLength = max(14.0, lineWidth * 4.2)
            let headAngle: CGFloat = .pi / 6.5

            let shaftEnd = CGPoint(
                x: p2.x - cos(angle) * (headLength * 0.65),
                y: p2.y - sin(angle) * (headLength * 0.65)
            )

            ctx.setStrokeColor(color)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.move(to: p1)
            ctx.addLine(to: shaftEnd)
            ctx.strokePath()

            let leftWing = CGPoint(
                x: p2.x - headLength * cos(angle - headAngle),
                y: p2.y - headLength * sin(angle - headAngle)
            )
            let rightWing = CGPoint(
                x: p2.x - headLength * cos(angle + headAngle),
                y: p2.y - headLength * sin(angle + headAngle)
            )
            ctx.setFillColor(color)
            ctx.move(to: p2)
            ctx.addLine(to: leftWing)
            ctx.addLine(to: rightWing)
            ctx.closePath()
            ctx.fillPath()

        case .highlight(let points):
            guard points.count >= 2 else { return }
            ctx.saveGState()
            ctx.setBlendMode(.multiply)
            ctx.setStrokeColor(color)
            ctx.setLineWidth(max(12, lineWidth * 4))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let first = absolutePoint(points[0], in: frame)
            ctx.move(to: first)
            for pt in points.dropFirst() {
                ctx.addLine(to: absolutePoint(pt, in: frame))
            }
            ctx.strokePath()
            ctx.restoreGState()

        case .counter:
            let number = document.counterNumber(for: element.id) ?? 1
            let diameter = max(24, min(frame.width, frame.height))
            let circleRect = CGRect(
                x: frame.midX - diameter / 2,
                y: frame.midY - diameter / 2,
                width: diameter,
                height: diameter
            )
            ctx.setFillColor(color)
            ctx.fillEllipse(in: circleRect)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(max(2, diameter * 0.08))
            ctx.strokeEllipse(in: circleRect)

            let text = "\(number)"
            let font = NSFont.systemFont(ofSize: diameter * 0.56, weight: .bold)
            drawText(text, centeredIn: circleRect, font: font, color: .white, in: ctx)

        case .text(let content, let fontSize, let hasBackground):
            guard !content.isEmpty else { return }
            let font = NSFont.systemFont(ofSize: max(12, fontSize), weight: .semibold)
            let nsColor = element.style.color.nsColor

            if hasBackground {
                let pillPath = CGPath(roundedRect: frame, cornerWidth: 8, cornerHeight: 8, transform: nil)
                ctx.setFillColor(nsColor.cgColor)
                ctx.addPath(pillPath)
                ctx.fillPath()
                drawText(content, in: frame.insetBy(dx: 10, dy: 6), font: font, color: .white, in: ctx)
            } else {
                drawText(content, in: frame, font: font, color: nsColor, in: ctx)
            }

        case .redaction:
            break
        }
    }

    private static func drawText(_ text: String, in rect: CGRect, font: NSFont, color: NSColor, in ctx: CGContext) {
        let graphicsContext = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func drawText(_ text: String, centeredIn rect: CGRect, font: NSFont, color: NSColor, in ctx: CGContext) {
        let graphicsContext = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let origin = CGPoint(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2
        )
        (text as NSString).draw(at: origin, withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func absolutePoint(_ normalized: CGPoint, in frame: CGRect) -> CGPoint {
        CGPoint(
            x: frame.minX + normalized.x * frame.width,
            y: frame.minY + normalized.y * frame.height
        )
    }

    // MARK: - Step 3: Backgrounds & Framing (Milestone 3b)

    private static func renderBackground(
        around image: CGImage,
        style: BackgroundStyle,
        colorSpace: CGColorSpace
    ) -> CGImage {
        let source = style.autoBalance ? autoBalanceMargins(of: image) : image
        let padding = max(0, style.padding.rounded())

        var canvasW = CGFloat(source.width) + padding * 2
        var canvasH = CGFloat(source.height) + padding * 2

        if let targetRatio = style.aspectRatio.ratio {
            let currentRatio = canvasW / max(canvasH, 1)
            if currentRatio < targetRatio {
                canvasW = (canvasH * targetRatio).rounded()
            } else if currentRatio > targetRatio {
                canvasH = (canvasW / targetRatio).rounded()
            }
        }

        let outW = max(1, Int(canvasW.rounded()))
        let outH = max(1, Int(canvasH.rounded()))
        guard let ctx = makeContext(width: outW, height: outH, colorSpace: colorSpace) else {
            return source
        }

        let canvasRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        drawBackgroundFill(style.fill, in: canvasRect, ctx: ctx, colorSpace: colorSpace)

        let imageRect = CGRect(
            x: ((CGFloat(outW) - CGFloat(source.width)) / 2.0).rounded(),
            y: ((CGFloat(outH) - CGFloat(source.height)) / 2.0).rounded(),
            width: CGFloat(source.width),
            height: CGFloat(source.height)
        )

        let radius = min(style.cornerRadius, min(imageRect.width, imageRect.height) / 2.0)
        let roundedPath = CGPath(roundedRect: imageRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // Drop shadow
        if style.shadowStrength > 0.01 {
            ctx.saveGState()
            let blur = 12.0 + style.shadowStrength * 48.0
            let alpha = min(0.75, 0.15 + style.shadowStrength * 0.55)
            ctx.setShadow(
                offset: CGSize(width: 0, height: -8.0 * style.shadowStrength),
                blur: blur,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha)
            )
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(roundedPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Clipped rounded screenshot
        ctx.saveGState()
        ctx.addPath(roundedPath)
        ctx.clip()
        ctx.draw(source, in: imageRect)
        ctx.restoreGState()

        // Optional inset border
        if style.insetBorder {
            ctx.saveGState()
            let insetRect = imageRect.insetBy(dx: 1, dy: 1)
            let insetPath = CGPath(roundedRect: insetRect, cornerWidth: max(0, radius - 1), cornerHeight: max(0, radius - 1), transform: nil)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.35))
            ctx.setLineWidth(2.0)
            ctx.addPath(insetPath)
            ctx.strokePath()
            ctx.restoreGState()
        }

        return ctx.makeImage() ?? source
    }

    private static func drawBackgroundFill(
        _ fill: BackgroundFill,
        in rect: CGRect,
        ctx: CGContext,
        colorSpace: CGColorSpace
    ) {
        switch fill {
        case .solid(let color):
            ctx.setFillColor(color.cgColor)
            ctx.fill(rect)

        case .gradient(let start, let end, let angleDegrees):
            let colors = [start.cgColor, end.cgColor] as CFArray
            guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) else {
                ctx.setFillColor(start.cgColor)
                ctx.fill(rect)
                return
            }
            let radians = angleDegrees * .pi / 180.0
            let dx = cos(radians) * rect.width * 0.5
            let dy = sin(radians) * rect.height * 0.5
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let startPt = CGPoint(x: center.x - dx, y: center.y - dy)
            let endPt = CGPoint(x: center.x + dx, y: center.y + dy)
            ctx.drawLinearGradient(
                gradient,
                start: startPt,
                end: endPt,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )

        case .image(let filePath):
            let url = URL(fileURLWithPath: filePath)
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let bgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                // Aspect-fill background image
                let scale = max(rect.width / CGFloat(bgImage.width), rect.height / CGFloat(bgImage.height))
                let drawW = CGFloat(bgImage.width) * scale
                let drawH = CGFloat(bgImage.height) * scale
                let drawRect = CGRect(
                    x: (rect.width - drawW) / 2,
                    y: (rect.height - drawH) / 2,
                    width: drawW,
                    height: drawH
                )
                ctx.saveGState()
                ctx.clip(to: rect)
                ctx.interpolationQuality = .high
                ctx.draw(bgImage, in: drawRect)
                ctx.restoreGState()
            } else {
                ctx.setFillColor(NSColor.darkGray.cgColor)
                ctx.fill(rect)
            }
        }
    }

    /// Detects uneven empty margins matching the corner background color and trims excess
    /// margins down to the smallest margin so all four sides are balanced.
    static func autoBalanceMargins(of image: CGImage) -> CGImage {
        let w = image.width
        let h = image.height
        guard w > 16, h > 16 else { return image }

        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: h * bytesPerRow)
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let bgR = Int(pixels[0])
        let bgG = Int(pixels[1])
        let bgB = Int(pixels[2])
        let tolerance = 14

        func matchesBackground(x: Int, y: Int) -> Bool {
            let idx = y * bytesPerRow + x * 4
            return abs(Int(pixels[idx]) - bgR) <= tolerance
                && abs(Int(pixels[idx + 1]) - bgG) <= tolerance
                && abs(Int(pixels[idx + 2]) - bgB) <= tolerance
        }

        var top = 0
        while top < h / 2 {
            var uniform = true
            for x in stride(from: 0, to: w, by: max(1, w / 80)) {
                if !matchesBackground(x: x, y: top) { uniform = false; break }
            }
            if !uniform { break }
            top += 1
        }

        var bottom = 0
        while bottom < h / 2 {
            let y = h - 1 - bottom
            var uniform = true
            for x in stride(from: 0, to: w, by: max(1, w / 80)) {
                if !matchesBackground(x: x, y: y) { uniform = false; break }
            }
            if !uniform { break }
            bottom += 1
        }

        var left = 0
        while left < w / 2 {
            var uniform = true
            for y in stride(from: 0, to: h, by: max(1, h / 80)) {
                if !matchesBackground(x: left, y: y) { uniform = false; break }
            }
            if !uniform { break }
            left += 1
        }

        var right = 0
        while right < w / 2 {
            let x = w - 1 - right
            var uniform = true
            for y in stride(from: 0, to: h, by: max(1, h / 80)) {
                if !matchesBackground(x: x, y: y) { uniform = false; break }
            }
            if !uniform { break }
            right += 1
        }

        let targetMargin = min(min(top, bottom), min(left, right))
        let trimTop = max(0, top - targetMargin)
        let trimBottom = max(0, bottom - targetMargin)
        let trimLeft = max(0, left - targetMargin)
        let trimRight = max(0, right - targetMargin)

        let newW = w - trimLeft - trimRight
        let newH = h - trimTop - trimBottom
        guard newW > 8, newH > 8, (trimTop + trimBottom + trimLeft + trimRight) > 0 else {
            return image
        }

        let cropRect = CGRect(x: trimLeft, y: trimTop, width: newW, height: newH)
        return image.cropping(to: cropRect) ?? image
    }

    // MARK: - Export Encoding (Flattened Pixels + Preserved Color Profile)

    static func encodeJPEG(image: CGImage, quality: CGFloat = 0.9) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw StillCaptureError.imageEncodingFailed
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw StillCaptureError.imageEncodingFailed
        }
        return data as Data
    }

    private static func makeContext(width: Int, height: Int, colorSpace: CGColorSpace) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }
}
