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

    /// Bottom part of each stitched frame. It runs down to the frame's bottom edge because the
    /// sticky footer estimate can still shrink after the strip was stored.
    private struct Strip {
        let image: CGImage
        let topRow: Int
        let addedRows: Int
        /// Column ranges that stayed still while the page scrolled (side menus, chat boxes).
        let fixedColumns: [Range<Int>]
    }
    private var strips: [Strip] = []

    var currentEstimatedHeight: Int {
        guard let initial = initialFrame else { return 0 }
        let added = strips.reduce(0) { $0 + $1.addedRows }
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

        guard lastFrame != nil else {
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

        // 1. Estimate sticky header & footer bands (kept only if this frame is stitched)
        let maxBand = Int(Double(frameHeight) * 0.35)
        var header = Self.detectUnchangedTopBand(
            lumaA: previousLuma, lumaB: luma, width: width, height: frameHeight, maxBandHeight: maxBand
        )
        var footer = Self.detectUnchangedBottomBand(
            lumaA: previousLuma, lumaB: luma, width: width, height: frameHeight, maxBandHeight: maxBand
        )
        if hasDetectedStickyBands {
            // Keep the conservative intersection of unchanging bands
            header = min(header, stickyHeaderHeight)
            footer = min(footer, stickyFooterHeight)
        }

        let bodyTop = header
        let bodyBottom = frameHeight - footer
        guard bodyBottom - bodyTop >= 40 else {
            return previousLuma == luma ? .unchanged : .lowConfidence
        }

        // 2. Match vertical scroll shift (content moved UP by `shift` pixels)
        let shift: Int
        let fixedColumns: [Range<Int>]
        switch Self.findVerticalScroll(
            previousLuma: previousLuma,
            currentLuma: luma,
            width: width,
            bodyTop: bodyTop,
            bodyBottom: bodyBottom
        ) {
        case .still:
            return .unchanged
        case .unknown:
            return .lowConfidence
        case .moved(let rows, let fixed):
            shift = rows
            fixedColumns = fixed
        }
        // Tiny moves wait for the next frame; a blinking cursor also matches best at 0.
        guard shift >= 4 else {
            return .unchanged
        }
        guard currentEstimatedHeight + shift <= maxOutputHeight else {
            return .maxHeightReached
        }

        let topRow = bodyBottom - shift
        guard let image = copyRows(of: frame, from: topRow) else {
            return .lowConfidence
        }

        stickyHeaderHeight = header
        stickyFooterHeight = footer
        hasDetectedStickyBands = true
        strips.append(Strip(image: image, topRow: topRow, addedRows: shift, fixedColumns: fixedColumns))
        lastFrame = frame
        previousLuma = luma

        return .stitched(addedPixels: shift, totalHeight: currentEstimatedHeight)
    }

    /// Copies the rows from `topRow` to the bottom, so the full frame is not kept in memory.
    private func copyRows(of frame: CGImage, from topRow: Int) -> CGImage? {
        let height = frameHeight - topRow
        guard let part = frame.cropping(to: CGRect(x: 0, y: topRow, width: width, height: height)),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// Builds the final stitched image with sticky header once at top and sticky footer once at bottom.
    func finalizeImage() -> CGImage? {
        guard let initial = initialFrame else { return nil }
        if strips.isEmpty {
            return initial
        }

        let initialTopHeight = frameHeight - stickyFooterHeight
        let appendedHeight = strips.reduce(0) { $0 + $1.addedRows }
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

        // Fixed side columns appear once, so the space below them is filled with plain background.
        let hasFixedColumns = strips.contains { !$0.fixedColumns.isEmpty }
        if hasFixedColumns {
            ctx.setFillColor(backgroundColor(of: initial, in: strips.flatMap(\.fixedColumns)))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: totalHeight))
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
        for strip in strips {
            let h = strip.addedRows
            let firstRow = initialTopHeight - h - strip.topRow
            guard let slice = strip.image.cropping(to: CGRect(x: 0, y: firstRow, width: width, height: h)) else {
                return nil
            }
            let cgY = totalHeight - cursorFromTop - h
            draw(slice, in: CGRect(x: 0, y: cgY, width: width, height: h), skipping: strip.fixedColumns, ctx: ctx)
            cursorFromTop += h
        }

        // 3. Sticky footer once at the very bottom (taken from the last frame)
        if stickyFooterHeight > 0, let last = lastFrame {
            let footerCrop = CGRect(x: 0, y: frameHeight - stickyFooterHeight, width: width, height: stickyFooterHeight)
            if let footerImage = last.cropping(to: footerCrop) {
                draw(
                    footerImage,
                    in: CGRect(x: 0, y: 0, width: width, height: stickyFooterHeight),
                    skipping: strips.last?.fixedColumns ?? [],
                    ctx: ctx
                )
            }
        }

        // 4. Lowest rows of the fixed columns, which the first frame above left out with the footer
        if stickyFooterHeight > 0, let fixed = strips.first?.fixedColumns, !fixed.isEmpty {
            ctx.saveGState()
            ctx.clip(to: fixed.map {
                CGRect(x: $0.lowerBound, y: totalHeight - frameHeight, width: $0.count, height: stickyFooterHeight)
            })
            ctx.draw(initial, in: CGRect(x: 0, y: totalHeight - frameHeight, width: width, height: frameHeight))
            ctx.restoreGState()
        }

        return ctx.makeImage()
    }

    private func draw(_ image: CGImage, in rect: CGRect, skipping fixed: [Range<Int>], ctx: CGContext) {
        var visible: [CGRect] = []
        var x = 0
        for range in fixed {
            if range.lowerBound > x {
                visible.append(CGRect(x: CGFloat(x), y: rect.minY, width: CGFloat(range.lowerBound - x), height: rect.height))
            }
            x = range.upperBound
        }
        if x < width {
            visible.append(CGRect(x: CGFloat(x), y: rect.minY, width: CGFloat(width - x), height: rect.height))
        }
        guard !visible.isEmpty else { return }
        ctx.saveGState()
        ctx.clip(to: visible)
        ctx.draw(image, in: rect)
        ctx.restoreGState()
    }

    /// Most common color inside the given columns of an image.
    private func backgroundColor(of image: CGImage, in columns: [Range<Int>]) -> CGColor {
        let fallback = CGColor(gray: 1, alpha: 1)
        var pixels = [UInt32](repeating: 0, count: image.width * image.height)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { return fallback }

        var counts: [UInt32: Int] = [:]
        for column in Set(columns) {
            for y in stride(from: 0, to: image.height, by: 4) {
                for x in stride(from: column.lowerBound, to: column.upperBound, by: 4) {
                    counts[pixels[y * image.width + x], default: 0] += 1
                }
            }
        }
        guard let common = counts.max(by: { $0.value < $1.value })?.key else { return fallback }
        let components = withUnsafeBytes(of: common) { $0.map { CGFloat($0) / 255 } }
        return CGColor(colorSpace: colorSpace, components: components) ?? fallback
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

    private enum ScrollMatch {
        case still
        case moved(rows: Int, fixedColumns: [Range<Int>])
        case unknown
    }

    private static let signatureBins = 64
    /// Limits how much one changing area (video, ad) can influence the match.
    private static let maxBinDifference: Float = 30

    /// Finds how far the body scrolled by comparing the WHOLE overlap of both frames.
    ///
    /// Each row is reduced to a few averaged bins, and only the columns that changed are compared,
    /// so side menus that stay still do not hide the scrolling. A shift is trusted only when the
    /// overlap has enough visible structure and no other shift explains it about as well, so blank
    /// or repeating content gives `.unknown` instead of a guess.
    private static func findVerticalScroll(
        previousLuma: [Float],
        currentLuma: [Float],
        width: Int,
        bodyTop: Int,
        bodyBottom: Int
    ) -> ScrollMatch {
        let rows = bodyBottom - bodyTop
        let allBins = min(signatureBins, width)
        let previousAll = rowSignatures(luma: previousLuma, width: width, rows: bodyTop..<bodyBottom, bins: allBins)
        let currentAll = rowSignatures(luma: currentLuma, width: width, rows: bodyTop..<bodyBottom, bins: allBins)

        // Rows that changed in each bin
        var changedRows = [Int](repeating: 0, count: allBins)
        for row in 0..<rows {
            for bin in 0..<allBins where abs(previousAll[row * allBins + bin] - currentAll[row * allBins + bin]) > 2 {
                changedRows[bin] += 1
            }
        }
        let mostChanged = changedRows.max() ?? 0
        guard mostChanged > 0 else { return .still }
        // A blinking cursor or similar is too small to be scrolling.
        let isTinyChange = Double(changedRows.reduce(0, +)) <= Double(rows * allBins) * 0.005

        let moving = (0..<allBins).filter { changedRows[$0] * 4 >= mostChanged }
        let bins = moving.count
        let previous = selectBins(moving, from: previousAll, rows: rows, bins: allBins)
        let current = selectBins(moving, from: currentAll, rows: rows, bins: allBins)

        var scratch = [Float](repeating: 0, count: rows * bins)
        func difference(_ a: [Float], _ rowA: Int, _ b: [Float], _ rowB: Int, rows: Int) -> Float {
            let count = vDSP_Length(rows * bins)
            var low: Float = 0
            var high = maxBinDifference
            var sum: Float = 0
            a.withUnsafeBufferPointer { ptrA in
                b.withUnsafeBufferPointer { ptrB in
                    vDSP_vsub(ptrB.baseAddress! + rowB * bins, 1, ptrA.baseAddress! + rowA * bins, 1, &scratch, 1, count)
                }
            }
            vDSP_vabs(scratch, 1, &scratch, 1, count)
            vDSP_vclip(scratch, 1, &low, &high, &scratch, 1, count)
            vDSP_sve(scratch, 1, &sum, count)
            return sum / Float(bins)
        }

        // Running totals of row-to-row change = how much visible structure a range of rows has.
        func structureTotals(_ signature: [Float]) -> [Float] {
            var totals = [Float](repeating: 0, count: rows)
            for row in 1..<rows {
                totals[row] = totals[row - 1] + difference(signature, row, signature, row - 1, rows: 1)
            }
            return totals
        }
        let previousTotals = structureTotals(previous)
        let currentTotals = structureTotals(current)
        let requiredStructure = max(40, previousTotals[rows - 1] * 0.05)

        let minOverlap = max(20, rows / 10)
        var scores = [Float](repeating: 0, count: rows - minOverlap + 1)
        for shift in scores.indices {
            let overlap = rows - shift
            let structure = (previousTotals[rows - 1] - previousTotals[shift] + currentTotals[overlap - 1]) / 2
            guard structure >= requiredStructure else { continue }
            scores[shift] = structure - 3 * difference(previous, shift, current, 0, rows: overlap)
        }

        guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] > 0,
              !scores.indices.contains(where: { abs($0 - best) > 2 && scores[$0] >= scores[best] * 0.7 }) else {
            return isTinyChange ? .still : .unknown
        }
        guard best > 0 else { return .still }

        // A bin is fixed when "did not move" explains it far better than the scroll does.
        var fixedColumns: [Range<Int>] = []
        for bin in 0..<allBins {
            var stillError: Float = 0
            var scrollError: Float = 0
            for row in 0..<(rows - best) {
                let value = currentAll[row * allBins + bin]
                stillError += min(maxBinDifference, abs(value - previousAll[row * allBins + bin]))
                scrollError += min(maxBinDifference, abs(value - previousAll[(row + best) * allBins + bin]))
            }
            guard scrollError >= 20, stillError <= scrollError * 0.25 else { continue }
            let range = (bin * width / allBins)..<((bin + 1) * width / allBins)
            if let last = fixedColumns.last, last.upperBound == range.lowerBound {
                fixedColumns[fixedColumns.count - 1] = last.lowerBound..<range.upperBound
            } else {
                fixedColumns.append(range)
            }
        }
        return .moved(rows: best, fixedColumns: fixedColumns)
    }

    private static func selectBins(_ selected: [Int], from signature: [Float], rows: Int, bins: Int) -> [Float] {
        guard selected.count < bins else { return signature }
        var result: [Float] = []
        result.reserveCapacity(rows * selected.count)
        for row in 0..<rows {
            for bin in selected { result.append(signature[row * bins + bin]) }
        }
        return result
    }

    /// Averages every row into `bins` values.
    private static func rowSignatures(luma: [Float], width: Int, rows: Range<Int>, bins: Int) -> [Float] {
        var signature = [Float](repeating: 0, count: rows.count * bins)
        luma.withUnsafeBufferPointer { ptr in
            for (index, row) in rows.enumerated() {
                for bin in 0..<bins {
                    let start = bin * width / bins
                    let end = (bin + 1) * width / bins
                    vDSP_meanv(ptr.baseAddress! + row * width + start, 1, &signature[index * bins + bin], vDSP_Length(end - start))
                }
            }
        }
        return signature
    }
}
