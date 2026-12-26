import Accelerate
import CoreGraphics
import Foundation

enum StitchFrameOutcome: Equatable, Sendable {
    case initialized
    case stitched(addedPixels: Int, totalHeight: Int)
    case unchanged
    case lowConfidence
    case maxHeightReached
}

/// Stitches vertically scrolled viewport frames into one continuous image using `vDSP`
/// on grayscale luminance buffers, while preserving sticky headers and footers once.
final class FrameStitcher {
    let maxOutputHeight: Int

    private var width: Int = 0
    private var frameHeight: Int = 0
    private var colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()

    private var initialFrame: CGImage?
    private var lastFrame: CGImage?
    private var previousLuma: [Float] = []

    /// Detected sticky header & footer heights in pixels (locked once detected across moving frames).
    private(set) var stickyHeaderHeight: Int = 0
    private(set) var stickyFooterHeight: Int = 0
    private var hasDetectedStickyBands = false

    /// Ordered vertical body slices appended after `initialFrame` (excluding sticky header/footer).
    private var appendedSlices: [CGImage] = []

    var currentEstimatedHeight: Int {
        guard let initial = initialFrame else { return 0 }
        let added = appendedSlices.reduce(0) { $0 + $1.height }
        return initial.height + added
    }

    init(maxOutputHeight: Int = 20_000) {
        self.maxOutputHeight = maxOutputHeight
    }

    /// Processes the next viewport frame. Never stitches a low-confidence match.
    func append(frame: CGImage) -> StitchFrameOutcome {
        guard let luma = Self.grayscaleLuminance(from: frame) else {
            return .lowConfidence
        }

        guard let prev = lastFrame else {
            width = frame.width
            frameHeight = frame.height
            colorSpace = frame.colorSpace ?? CGColorSpaceCreateDeviceRGB()
            initialFrame = frame
            lastFrame = frame
            previousLuma = luma
            return .initialized
        }

        guard frame.width == width, frame.height == frameHeight else {
            return .lowConfidence
        }

        if currentEstimatedHeight >= maxOutputHeight {
            return .maxHeightReached
        }

        // 1. Check frame-to-frame similarity (tolerant of blinking cursors / small animated ads)
        let unchangedRowFraction = Self.fractionOfSimilarRows(
            lumaA: previousLuma,
            lumaB: luma,
            width: width,
            height: frameHeight,
            rowStart: 0,
            rowEnd: frameHeight,
            rowMADThreshold: 3.5
        )
        if unchangedRowFraction >= 0.94 {
            return .unchanged
        }

        // 2. Detect sticky header & footer bands on moving frames
        let detectedHeader = Self.detectUnchangedTopBand(
            lumaA: previousLuma,
            lumaB: luma,
            width: width,
            height: frameHeight,
            maxBandHeight: Int(Double(frameHeight) * 0.35)
        )
        let detectedFooter = Self.detectUnchangedBottomBand(
            lumaA: previousLuma,
            lumaB: luma,
            width: width,
            height: frameHeight,
            maxBandHeight: Int(Double(frameHeight) * 0.35)
        )

        if !hasDetectedStickyBands {
            stickyHeaderHeight = detectedHeader
            stickyFooterHeight = detectedFooter
            hasDetectedStickyBands = true
        } else {
            // Keep the conservative intersection of unchanging bands
            stickyHeaderHeight = min(stickyHeaderHeight, detectedHeader)
            stickyFooterHeight = min(stickyFooterHeight, detectedFooter)
        }

        let bodyTop = stickyHeaderHeight
        let bodyBottom = frameHeight - stickyFooterHeight
        let bodyHeight = bodyBottom - bodyTop
        guard bodyHeight >= 40 else {
            return .lowConfidence
        }

        // Re-check similarity strictly within the scrollable body band
        let bodyUnchangedFraction = Self.fractionOfSimilarRows(
            lumaA: previousLuma,
            lumaB: luma,
            width: width,
            height: frameHeight,
            rowStart: bodyTop,
            rowEnd: bodyBottom,
            rowMADThreshold: 3.5
        )
        if bodyUnchangedFraction >= 0.94 {
            return .unchanged
        }

        // 3. Match vertical scroll shift `deltaY` (content moved UP by `deltaY` pixels)
        let match = Self.findVerticalScrollOffset(
            previousLuma: previousLuma,
            currentLuma: luma,
            width: width,
            bodyTop: bodyTop,
            bodyBottom: bodyBottom
        )

        guard let bestShift = match.bestShift, match.confidence >= 0.975, match.isDistinctive, bestShift >= 4 else {
            return .lowConfidence
        }

        let remainingCapacity = max(0, maxOutputHeight - currentEstimatedHeight)
        let sliceHeight = min(bestShift, remainingCapacity)
        guard sliceHeight > 0 else {
            return .maxHeightReached
        }

        // Crop ONLY the newly revealed strip right above the sticky footer in `frame`
        let sliceRect = CGRect(
            x: 0,
            y: bodyBottom - sliceHeight,
            width: width,
            height: sliceHeight
        )
        guard let slice = frame.cropping(to: sliceRect) else {
            return .lowConfidence
        }

        _ = prev // keep reference clarity
        appendedSlices.append(slice)
        lastFrame = frame
        previousLuma = luma

        return .stitched(addedPixels: sliceHeight, totalHeight: currentEstimatedHeight)
    }

    /// Builds the final stitched image with sticky header once at top and sticky footer once at bottom.
    func finalizeImage() -> CGImage? {
        guard let initial = initialFrame else { return nil }
        if appendedSlices.isEmpty {
            return initial
        }

        let initialTopHeight = frameHeight - stickyFooterHeight
        let appendedHeight = appendedSlices.reduce(0) { $0 + $1.height }
        let totalHeight = initialTopHeight + appendedHeight + stickyFooterHeight

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        // Draw from top-down in CG bottom-left coordinates
        var cursorFromTop = 0

        // 1. Initial frame (sticky header + initial scrollable body, without its sticky footer)
        let initialCrop = CGRect(x: 0, y: 0, width: width, height: initialTopHeight)
        if let topPart = initial.cropping(to: initialCrop) {
            let cgY = totalHeight - cursorFromTop - initialTopHeight
            ctx.draw(topPart, in: CGRect(x: 0, y: cgY, width: width, height: initialTopHeight))
            cursorFromTop += initialTopHeight
        }

        // 2. Newly revealed scrollable slices in order
        for slice in appendedSlices {
            let h = slice.height
            let cgY = totalHeight - cursorFromTop - h
            ctx.draw(slice, in: CGRect(x: 0, y: cgY, width: width, height: h))
            cursorFromTop += h
        }

        // 3. Sticky footer once at the very bottom (taken from the last frame)
        if stickyFooterHeight > 0, let last = lastFrame {
            let footerCrop = CGRect(x: 0, y: frameHeight - stickyFooterHeight, width: width, height: stickyFooterHeight)
            if let footerImage = last.cropping(to: footerCrop) {
                ctx.draw(footerImage, in: CGRect(x: 0, y: 0, width: width, height: stickyFooterHeight))
            }
        }

        return ctx.makeImage()
    }

    // MARK: - vDSP Grayscale & Matching Internals

    private static func grayscaleLuminance(from image: CGImage) -> [Float]? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        var grayBytes = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(
            data: &grayBytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var floats = [Float](repeating: 0, count: w * h)
        vDSP_vfltu8(grayBytes, 1, &floats, 1, vDSP_Length(w * h))
        return floats
    }

    private static func rowMeanAbsDiff(
        lumaA: [Float],
        rowA: Int,
        lumaB: [Float],
        rowB: Int,
        width: Int
    ) -> Float {
        var diff = [Float](repeating: 0, count: width)
        var absDiff = [Float](repeating: 0, count: width)
        lumaA.withUnsafeBufferPointer { ptrA in
            lumaB.withUnsafeBufferPointer { ptrB in
                let a = ptrA.baseAddress! + rowA * width
                let b = ptrB.baseAddress! + rowB * width
                vDSP_vsub(b, 1, a, 1, &diff, 1, vDSP_Length(width))
                vDSP_vabs(diff, 1, &absDiff, 1, vDSP_Length(width))
            }
        }
        var sum: Float = 0
        vDSP_sve(absDiff, 1, &sum, vDSP_Length(width))
        return sum / Float(width)
    }

    private static func fractionOfSimilarRows(
        lumaA: [Float],
        lumaB: [Float],
        width: Int,
        height: Int,
        rowStart: Int,
        rowEnd: Int,
        rowMADThreshold: Float
    ) -> Double {
        let total = max(1, rowEnd - rowStart)
        var similar = 0
        for row in rowStart..<rowEnd {
            if rowMeanAbsDiff(lumaA: lumaA, rowA: row, lumaB: lumaB, rowB: row, width: width) <= rowMADThreshold {
                similar += 1
            }
        }
        return Double(similar) / Double(total)
    }

    private static func detectUnchangedTopBand(
        lumaA: [Float],
        lumaB: [Float],
        width: Int,
        height: Int,
        maxBandHeight: Int
    ) -> Int {
        var band = 0
        for row in 0..<min(height, maxBandHeight) {
            let mad = rowMeanAbsDiff(lumaA: lumaA, rowA: row, lumaB: lumaB, rowB: row, width: width)
            if mad <= 2.0 {
                band += 1
            } else {
                break
            }
        }
        return band
    }

    private static func detectUnchangedBottomBand(
        lumaA: [Float],
        lumaB: [Float],
        width: Int,
        height: Int,
        maxBandHeight: Int
    ) -> Int {
        var band = 0
        for offset in 0..<min(height, maxBandHeight) {
            let row = height - 1 - offset
            let mad = rowMeanAbsDiff(lumaA: lumaA, rowA: row, lumaB: lumaB, rowB: row, width: width)
            if mad <= 2.0 {
                band += 1
            } else {
                break
            }
        }
        return band
    }

    /// Searches for vertical scroll shift `deltaY` where rows `[bodyBottom - templateH ..< bodyBottom]`
    /// in `previousLuma` match rows `[bodyBottom - templateH - deltaY ..< bodyBottom - deltaY]` in `currentLuma`.
    private static func findVerticalScrollOffset(
        previousLuma: [Float],
        currentLuma: [Float],
        width: Int,
        bodyTop: Int,
        bodyBottom: Int
    ) -> (bestShift: Int?, confidence: Double, isDistinctive: Bool) {
        let bodyHeight = bodyBottom - bodyTop
        let templateHeight = min(48, max(20, bodyHeight / 5))
        let templateStartInPrev = bodyBottom - templateHeight
        let maxShift = bodyHeight - templateHeight

        guard maxShift >= 4 else { return (nil, 0, false) }

        let count = templateHeight * width
        var diff = [Float](repeating: 0, count: count)
        var absDiff = [Float](repeating: 0, count: count)

        var bestShift: Int?
        var bestMAD: Float = .greatestFiniteMagnitude
        var sampleMADs: [Float] = []

        func evaluate(shift: Int) -> Float {
            let prevStart = templateStartInPrev * width
            let currStart = (templateStartInPrev - shift) * width
            var sum: Float = 0
            previousLuma.withUnsafeBufferPointer { ptrA in
                currentLuma.withUnsafeBufferPointer { ptrB in
                    vDSP_vsub(
                        ptrB.baseAddress! + currStart, 1,
                        ptrA.baseAddress! + prevStart, 1,
                        &diff, 1,
                        vDSP_Length(count)
                    )
                    vDSP_vabs(diff, 1, &absDiff, 1, vDSP_Length(count))
                    vDSP_sve(absDiff, 1, &sum, vDSP_Length(count))
                }
            }
            return sum / Float(count)
        }

        for shift in stride(from: 4, through: maxShift, by: 2) {
            let mad = evaluate(shift: shift)
            sampleMADs.append(mad)
            if mad < bestMAD {
                bestMAD = mad
                bestShift = shift
            }
        }

        if let coarse = bestShift {
            let lo = max(4, coarse - 2)
            let hi = min(maxShift, coarse + 2)
            for shift in lo...hi {
                let mad = evaluate(shift: shift)
                if mad < bestMAD {
                    bestMAD = mad
                    bestShift = shift
                }
            }
        }

        let sortedMADs = sampleMADs.sorted()
        let medianMAD = sortedMADs.isEmpty ? 0 : sortedMADs[sortedMADs.count / 2]
        let isDistinctive = bestMAD <= 2.5 || (medianMAD > 0 && bestMAD <= medianMAD * 0.45)
        let confidence = max(0.0, 1.0 - Double(bestMAD) / 255.0)
        return (bestShift, confidence, isDistinctive)
    }
}
