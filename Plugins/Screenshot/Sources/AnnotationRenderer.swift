import AppKit

enum Shape {
    case rect(NSRect)
    case ellipse(NSRect)
    case line(from: NSPoint, to: NSPoint)
    case arrow(from: NSPoint, to: NSPoint)
    case pen([NSPoint])
    case text(String, at: NSPoint)
    case tag(Int, at: NSPoint)
    case redaction(NSRect)
    case mosaic(NSRect)
    case spotlight(NSRect)
}

struct Stroke {
    var color: NSColor
    var width: CGFloat
    var filled = false

    /// Stroke presets also select text sizes, matching the annotation toolbar.
    var fontSize: CGFloat {
        switch width {
        case 2: return 14
        case 4: return 18
        default: return 24
        }
    }
}

struct Item {
    let shape: Shape
    let stroke: Stroke

    var editableRect: NSRect? {
        switch shape {
        case .rect(let rect), .ellipse(let rect), .spotlight(let rect): return rect
        default: return nil
        }
    }

    func replacingEditableRect(_ rect: NSRect) -> Item? {
        switch shape {
        case .rect: return Item(shape: .rect(rect), stroke: stroke)
        case .ellipse: return Item(shape: .ellipse(rect), stroke: stroke)
        case .spotlight: return Item(shape: .spotlight(rect), stroke: stroke)
        default: return nil
        }
    }

    static func qrMask(_ rect: NSRect) -> Item {
        Item(shape: .redaction(rect.insetBy(dx: -6, dy: -6)), stroke: Stroke(color: .black, width: 0))
    }

    var supportsFill: Bool {
        switch shape {
        case .rect, .ellipse: return true
        default: return false
        }
    }

    /// Opaque covers draw after source-sampling effects so nothing beneath them can show through.
    var isMask: Bool {
        if case .redaction = shape { return true }
        return supportsFill && stroke.filled
    }

    /// Ellipses hit-test their outline path; other editable shapes use their bounds.
    func contains(_ point: NSPoint) -> Bool {
        if case .ellipse(let rect) = shape {
            guard rect.contains(point) else { return false }
            return NSBezierPath(ovalIn: rect).contains(point)
        }
        return editableRect?.contains(point) == true
    }
}

/// Draw annotations and export the frozen image without depending on overlay interaction state.
@MainActor
final class AnnotationRenderer {
    private struct RectKey: Hashable {
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let height: CGFloat

        init(_ rect: NSRect) {
            x = rect.origin.x
            y = rect.origin.y
            width = rect.size.width
            height = rect.size.height
        }
    }

    private struct TagLabelKey: Hashable {
        let number: Int
        let darkText: Bool
    }

    private struct CachedTagLabel {
        let attributed: NSAttributedString
        let size: NSSize
    }

    private struct TextLabelKey: Hashable {
        let string: String
        let fontSize: CGFloat
        let color: NSColor
    }

    private struct SpotlightCacheKey: Equatable {
        let clippedSelection: RectKey
        let pixelWidth: Int
        let pixelHeight: Int
        let regions: [RectKey]
    }

    private struct SpotlightCacheEntry {
        let key: SpotlightCacheKey
        let colorSpace: CGColorSpace
        let image: CGImage
    }

    private let cgImage: CGImage
    private let scale: CGFloat
    private let bounds: NSRect
    private let renderColorSpace: CGColorSpace?
    private var mosaicCache: [RectKey: CGImage] = [:]
    private var mosaicSampleBuffer: [UInt8] = []
    private var tagLabelCache: [TagLabelKey: CachedTagLabel] = [:]
    private var textLabelCache: [TextLabelKey: NSAttributedString] = [:]
    private var spotlightCache: SpotlightCacheEntry?
    private var lastSpotlightCandidate: (key: SpotlightCacheKey, colorSpace: CGColorSpace)?
    /// One random seed per capture keeps preview and export identical while varying between captures.
    private let mosaicSeed = UInt64.random(in: .min ... .max)

    private static let mosaicBlock: CGFloat = 14
    private static let maxRenderDimension = 32_768
    private static let maxRenderPixels = 268_435_456
    private static let maxMosaicGridDimension = 2_048
    private static let maxMosaicSamplePixels = 16_777_216
    private static let maxCacheEntries = 256
    private static let deviceRGBColorSpace = CGColorSpaceCreateDeviceRGB()
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private static let spotlightDimColor = NSColor.black.withAlphaComponent(0.5)
    private static let tagFont = NSFont.boldSystemFont(ofSize: 13)
    private static let textFontSmall = NSFont.systemFont(ofSize: 14)
    private static let textFontMedium = NSFont.systemFont(ofSize: 18)
    private static let textFontLarge = NSFont.systemFont(ofSize: 24)
    private static let arrowSpread: CGFloat = .pi / 7

    init(image: CGImage, scale: CGFloat, size: NSSize) {
        cgImage = image
        self.scale = scale
        bounds = NSRect(origin: .zero, size: size)
        let sourceColorSpace = image.colorSpace
        renderColorSpace = sourceColorSpace?.model == .rgb ? sourceColorSpace : Self.sRGBColorSpace
    }

    func clearCache() {
        mosaicCache.removeAll()
        mosaicSampleBuffer.removeAll()
        tagLabelCache.removeAll()
        textLabelCache.removeAll()
        spotlightCache = nil
        lastSpotlightCandidate = nil
    }

    static func shadowMargin(for shadowSize: CGFloat) -> CGFloat {
        guard shadowSize.isFinite, shadowSize > 0 else { return 0 }
        let margin = (shadowSize * 2 + shadowOffset(for: shadowSize)).rounded(.up)
        return margin.isFinite ? margin : 0
    }

    private static func shadowOffset(for shadowSize: CGFloat) -> CGFloat {
        (shadowSize / 3).rounded()
    }

    private static func isValidPositiveRect(_ rect: NSRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.size.width > 0 && rect.size.height > 0
    }

    private static func isFinitePoint(_ point: NSPoint) -> Bool {
        point.x.isFinite && point.y.isFinite
    }

    private static func textFont(forStrokeWidth width: CGFloat) -> NSFont {
        switch width {
        case 2: return textFontSmall
        case 4: return textFontMedium
        default: return textFontLarge
        }
    }

    private static func strokeWidth(for width: CGFloat, in cg: CGContext) -> CGFloat {
        width > 0 ? width : 1 / max(hypot(cg.ctm.a, cg.ctm.b), 1)
    }

    /// NSShadow blur and offset use device pixels; offscreen Retina output supplies its scale.
    func drawShadow(for rect: NSRect, radius: CGFloat, shadowSize: CGFloat,
                    shadowColor: NSColor, deviceScale: CGFloat) {
        guard shadowSize.isFinite, shadowSize > 0,
              deviceScale.isFinite, deviceScale > 0,
              Self.isValidPositiveRect(rect) else { return }
        let safeRadius = radius.isFinite ? max(0, radius) : 0
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let shadow = NSShadow()
        shadow.shadowBlurRadius = shadowSize * deviceScale
        shadow.shadowOffset = NSSize(width: 0, height: -Self.shadowOffset(for: shadowSize) * deviceScale)
        shadow.shadowColor = shadowColor.withAlphaComponent(0.5)
        shadow.set()
        shadowColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: safeRadius, yRadius: safeRadius).fill()
    }

    func drawItems(_ items: [Item], draft: Item? = nil, selection: NSRect) {
        guard !items.isEmpty || draft != nil,
              Self.isValidPositiveRect(bounds),
              Self.isValidPositiveRect(selection),
              let cg = NSGraphicsContext.current?.cgContext else { return }
        let clippedSelection = selection.intersection(bounds)

        var hasSpotlight = false
        var hasMask = false
        for item in items {
            if item.isMask {
                hasMask = true
                continue
            }
            if case .spotlight = item.shape {
                hasSpotlight = true
                continue
            }
            draw(item, cache: true, clippedSelection: clippedSelection, in: cg)
        }
        // Draft geometry changes every frame, so it must not grow the caches.
        if let draft, !draft.isMask {
            if case .spotlight = draft.shape {
                hasSpotlight = true
            } else {
                draw(draft, cache: false, clippedSelection: clippedSelection, in: cg)
            }
        }
        if hasSpotlight, !clippedSelection.isEmpty {
            drawSpotlights(items, draft: draft, clippedSelection: clippedSelection, in: cg)
        }
        // Mosaic samples the frozen source; keep masks above it.
        if hasMask {
            for item in items where item.isMask {
                draw(item, cache: true, clippedSelection: clippedSelection, in: cg)
            }
        }
        if let draft, draft.isMask {
            draw(draft, cache: false, clippedSelection: clippedSelection, in: cg)
        }
    }

    private func draw(_ item: Item, cache: Bool, clippedSelection: NSRect, in cg: CGContext) {
        let width = item.stroke.width
        switch item.shape {
        case .rect(let r):
            guard Self.isValidPositiveRect(r) else { return }
            if item.stroke.filled {
                guard !clippedSelection.isEmpty else { return }
                let fillRect = deviceAligned(r, in: cg).intersection(clippedSelection)
                guard !fillRect.isEmpty else { return }
                cg.saveGState()
                item.stroke.color.withAlphaComponent(1).setFill()
                cg.fill(fillRect)
                cg.restoreGState()
            } else {
                guard width.isFinite, width >= 0 else { return }
                cg.saveGState()
                item.stroke.color.setStroke()
                cg.setLineWidth(Self.strokeWidth(for: width, in: cg))
                cg.stroke(r)
                cg.restoreGState()
            }
        case .ellipse(let r):
            guard Self.isValidPositiveRect(r) else { return }
            if item.stroke.filled {
                guard !clippedSelection.isEmpty else { return }
                cg.saveGState()
                cg.clip(to: clippedSelection)
                item.stroke.color.withAlphaComponent(1).setFill()
                NSBezierPath(ovalIn: r).fill()
                cg.restoreGState()
            } else {
                guard width.isFinite, width >= 0 else { return }
                cg.saveGState()
                item.stroke.color.setStroke()
                let path = NSBezierPath(ovalIn: r)
                path.lineWidth = width
                path.stroke()
                cg.restoreGState()
            }
        case .line(let from, let to):
            guard Self.isFinitePoint(from), Self.isFinitePoint(to), width.isFinite, width >= 0 else { return }
            cg.saveGState()
            item.stroke.color.setStroke()
            cg.setLineWidth(Self.strokeWidth(for: width, in: cg))
            cg.beginPath()
            cg.move(to: from)
            cg.addLine(to: to)
            cg.strokePath()
            cg.restoreGState()
        case .arrow(let from, let to):
            guard Self.isFinitePoint(from), Self.isFinitePoint(to), width.isFinite, width >= 0 else { return }
            let dx = to.x - from.x
            let dy = to.y - from.y
            guard dx != 0 || dy != 0 else { return }
            cg.saveGState()
            item.stroke.color.set()
            cg.setLineWidth(Self.strokeWidth(for: width, in: cg))
            cg.beginPath()
            cg.move(to: from)
            cg.addLine(to: to)
            cg.strokePath()
            let angle = atan2(dy, dx)
            let len = 8 + width * 2
            let spread = Self.arrowSpread
            cg.beginPath()
            cg.move(to: to)
            cg.addLine(to: NSPoint(x: to.x - len * cos(angle - spread), y: to.y - len * sin(angle - spread)))
            cg.addLine(to: NSPoint(x: to.x - len * cos(angle + spread), y: to.y - len * sin(angle + spread)))
            cg.closePath()
            cg.fillPath()
            cg.restoreGState()
        case .pen(let points):
            guard points.count > 1, width.isFinite, width >= 0 else { return }
            cg.saveGState()
            item.stroke.color.setStroke()
            cg.setLineWidth(Self.strokeWidth(for: width, in: cg))
            cg.setLineJoin(.round)
            cg.setLineCap(.round)
            cg.setFlatness(NSBezierPath.defaultFlatness)
            cg.beginPath()
            cg.addLines(between: points)
            cg.strokePath()
            cg.restoreGState()
        case .text(let string, let origin):
            guard !string.isEmpty, Self.isFinitePoint(origin) else { return }
            let attributed = textAttributedString(string, stroke: item.stroke, cache: cache)
            attributed.draw(at: origin)
        case .tag(let number, let at):
            guard Self.isFinitePoint(at) else { return }
            let r = NSRect(x: at.x - 11, y: at.y - 11, width: 22, height: 22)
            item.stroke.color.setFill()
            NSBezierPath(ovalIn: r).fill()
            let cached = cachedTagLabel(number: number, darkText: item.stroke.color == .white)
            cached.attributed.draw(at: NSPoint(x: r.midX - cached.size.width / 2, y: r.midY - cached.size.height / 2))
        case .redaction(let r):
            guard Self.isValidPositiveRect(r), !clippedSelection.isEmpty else { return }
            let fillRect = deviceAligned(r, in: cg).intersection(clippedSelection)
            guard !fillRect.isEmpty else { return }
            cg.saveGState()
            cg.setBlendMode(.copy)
            cg.setFillColor(CGColor.black)
            cg.fill(fillRect)
            cg.restoreGState()
        case .mosaic(let r):
            guard Self.isValidPositiveRect(r), !clippedSelection.isEmpty else { return }
            drawMosaic(in: r, cache: cache, clippedSelection: clippedSelection, in: cg)
        case .spotlight:
            break // All spotlight regions share one dimming layer.
        }
    }

    private func textAttributedString(_ string: String, stroke: Stroke, cache: Bool) -> NSAttributedString {
        let key = TextLabelKey(string: string, fontSize: stroke.fontSize, color: stroke.color)
        if cache, let hit = textLabelCache[key] {
            return hit
        }
        let built = NSAttributedString(string: string, attributes: [
            .font: Self.textFont(forStrokeWidth: stroke.width),
            .foregroundColor: stroke.color,
        ])
        if cache {
            if textLabelCache.count >= Self.maxCacheEntries {
                textLabelCache.removeAll(keepingCapacity: true)
            }
            textLabelCache[key] = built
        }
        return built
    }

    private func cachedTagLabel(number: Int, darkText: Bool) -> CachedTagLabel {
        let key = TagLabelKey(number: number, darkText: darkText)
        if let hit = tagLabelCache[key] {
            return hit
        }
        let attributed = NSAttributedString(string: "\(number)", attributes: [
            .font: Self.tagFont,
            .foregroundColor: darkText ? NSColor.black : NSColor.white,
        ])
        let entry = CachedTagLabel(attributed: attributed, size: attributed.size())
        if tagLabelCache.count >= Self.maxCacheEntries {
            tagLabelCache.removeAll(keepingCapacity: true)
        }
        tagLabelCache[key] = entry
        return entry
    }

    /// Expands a cover to whole device pixels. A half-pixel edge would blend the source beneath it.
    private func deviceAligned(_ rect: NSRect, in cg: CGContext) -> NSRect {
        cg.convertToUserSpace(cg.convertToDeviceSpace(rect).integral)
    }

    private func drawSpotlights(_ items: [Item], draft: Item?, clippedSelection: NSRect, in cg: CGContext) {
        var regions: [NSRect] = []
        func appendSpotlight(_ shape: Shape) -> Bool {
            guard case .spotlight(let rect) = shape, Self.isValidPositiveRect(rect) else { return false }
            let clipped = rect.intersection(clippedSelection)
            guard clipped.width >= 2, clipped.height >= 2 else { return false }
            regions.append(clipped)
            return true
        }
        for item in items {
            _ = appendSpotlight(item.shape)
        }
        let hasDraftSpotlight = draft.map { appendSpotlight($0.shape) } ?? false
        guard !regions.isEmpty else { return }

        if hasDraftSpotlight {
            lastSpotlightCandidate = nil
        } else {
            let ctm = cg.ctm
            if ctm.b == 0, ctm.c == 0, ctm.a > 0, ctm.d > 0,
               let overlayImage = cachedSpotlightOverlay(regions: regions, clippedSelection: clippedSelection, in: cg) {
                cg.draw(overlayImage, in: clippedSelection)
                return
            }
        }

        drawSpotlightMaskAndFill(regions: regions, clippedSelection: clippedSelection, in: cg)
    }

    private func cachedSpotlightOverlay(regions: [NSRect], clippedSelection: NSRect, in cg: CGContext) -> CGImage? {
        let rawDev = cg.convertToDeviceSpace(clippedSelection)
        let dev = rawDev.integral
        guard rawDev == dev,
              Self.isValidPositiveRect(dev),
              dev.width <= CGFloat(Self.maxRenderDimension),
              dev.height <= CGFloat(Self.maxRenderDimension) else { return nil }
        let pixelWidth = Int(dev.width)
        let pixelHeight = Int(dev.height)
        guard pixelWidth <= Self.maxRenderPixels / pixelHeight,
              let colorSpace = cg.colorSpace ?? renderColorSpace else { return nil }

        let key = SpotlightCacheKey(
            clippedSelection: RectKey(clippedSelection),
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            regions: regions.map(RectKey.init)
        )
        if let cached = spotlightCache, cached.key == key, CFEqual(cached.colorSpace, colorSpace) {
            return cached.image
        }

        // Promote only after a repeated identical key so dragging a committed spotlight or selection
        // never allocates a full-selection offscreen bitmap on single-use frames.
        guard let candidate = lastSpotlightCandidate,
              candidate.key == key,
              CFEqual(candidate.colorSpace, colorSpace) else {
            lastSpotlightCandidate = (key, colorSpace)
            return nil
        }

        guard let overlayContext = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let overlayNS = NSGraphicsContext(cgContext: overlayContext, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = overlayNS
        overlayContext.scaleBy(x: dev.width / clippedSelection.width, y: dev.height / clippedSelection.height)
        overlayContext.translateBy(x: -clippedSelection.minX, y: -clippedSelection.minY)
        drawSpotlightMaskAndFill(regions: regions, clippedSelection: clippedSelection, in: overlayContext)
        NSGraphicsContext.restoreGraphicsState()

        guard let image = overlayContext.makeImage() else { return nil }
        spotlightCache = SpotlightCacheEntry(key: key, colorSpace: colorSpace, image: image)
        lastSpotlightCandidate = nil
        return image
    }

    private func drawSpotlightMaskAndFill(regions: [NSRect], clippedSelection: NSRect, in cg: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        // CoreGraphics even-odd clipping turns overlapping cutouts inside out, so intersecting
        // highlights stay in separate clip passes.
        var groups: [[NSRect]] = []
        for rect in regions {
            if let index = groups.firstIndex(where: { group in !group.contains(where: { $0.intersects(rect) }) }) {
                groups[index].append(rect)
            } else {
                groups.append([rect])
            }
        }
        for group in groups {
            let mask = NSBezierPath(rect: clippedSelection)
            for rect in group {
                let radius = min(8, min(rect.width, rect.height) / 2)
                mask.appendRoundedRect(rect, xRadius: radius, yRadius: radius)
            }
            mask.windingRule = .evenOdd
            mask.addClip()
        }
        Self.spotlightDimColor.setFill()
        cg.fill(clippedSelection)
    }

    /// Pixelation keeps only a quantized, seeded-jitter average per block. Exact block averages
    /// can be matched against rendered candidates (as Depix does), so blocks stay coarse and noisy.
    private func drawMosaic(in rect: NSRect, cache: Bool, clippedSelection: NSRect, in cg: CGContext) {
        guard scale.isFinite, scale > 0 else { return }
        let r = deviceAligned(rect, in: cg).intersection(clippedSelection)
        guard r.width >= 1, r.height >= 1 else { return }
        let key = RectKey(r)
        let image: CGImage
        if let hit = mosaicCache[key] {
            image = hit
        } else {
            let px = Geometry.cropRect(viewRect: r, scale: scale, imagePixelHeight: CGFloat(cgImage.height))
            guard Self.isValidPositiveRect(px),
                  let sub = cgImage.cropping(to: px),
                  let made = mosaicImage(from: sub, size: r.size) else { return }
            if cache {
                if mosaicCache.count >= Self.maxCacheEntries {
                    mosaicCache.removeAll(keepingCapacity: true)
                }
                mosaicCache[key] = made
            }
            image = made
        }
        cg.saveGState()
        cg.interpolationQuality = .none
        cg.draw(image, in: r)
        cg.restoreGState()
    }

    private func mosaicImage(from source: CGImage, size: NSSize) -> CGImage? {
        let rawCols = (size.width / Self.mosaicBlock).rounded()
        let rawRows = (size.height / Self.mosaicBlock).rounded()
        guard rawCols <= CGFloat(Self.maxMosaicGridDimension),
              rawRows <= CGFloat(Self.maxMosaicGridDimension) else { return nil }
        let cols = max(1, Int(rawCols))
        let rows = max(1, Int(rawRows))
        // Downsample to k×k samples per block, then average them: close to an area average
        // without visiting every source pixel of a large region.
        let k = 4, sampleCount = k * k, w = cols * k, h = rows * k
        guard w <= Self.maxMosaicSamplePixels / h else { return nil }
        let sampleByteCount = w * h * 4
        if mosaicSampleBuffer.count < sampleByteCount {
            mosaicSampleBuffer = [UInt8](repeating: 0, count: sampleByteCount)
        }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn = mosaicSampleBuffer.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: Self.deviceRGBColorSpace,
                bitmapInfo: info
            ) else { return false }
            context.setBlendMode(.copy)
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }

        guard let blockContext = CGContext(
            data: nil,
            width: cols,
            height: rows,
            bitsPerComponent: 8,
            bytesPerRow: cols * 4,
            space: Self.deviceRGBColorSpace,
            bitmapInfo: info
        ), let blockData = blockContext.data else { return nil }

        let dst = blockData.assumingMemoryBound(to: UInt8.self)
        let dstRowStride = blockContext.bytesPerRow
        let srcRowStride = w * 4
        mosaicSampleBuffer.withUnsafeBufferPointer { srcBuf in
            guard let src = srcBuf.baseAddress else { return }
            for by in 0..<rows {
                let dstRow = by * dstRowStride
                let yStart = by * k
                for bx in 0..<cols {
                    var sumR = 0
                    var sumG = 0
                    var sumB = 0
                    let xByteStart = bx * k * 4
                    for y in yStart..<(yStart + k) {
                        var i = y * srcRowStride + xByteStart
                        for _ in 0..<k {
                            sumR += Int(src[i])
                            sumG += Int(src[i + 1])
                            sumB += Int(src[i + 2])
                            i += 4
                        }
                    }
                    let jitter = mosaicNoise(bx, by)
                    let rValue = sumR / sampleCount + jitter
                    let gValue = sumG / sampleCount + jitter
                    let bValue = sumB / sampleCount + jitter
                    let o = dstRow + bx * 4
                    dst[o] = UInt8(clamping: rValue / 8 * 8 + 4)
                    dst[o + 1] = UInt8(clamping: gValue / 8 * 8 + 4)
                    dst[o + 2] = UInt8(clamping: bValue / 8 * 8 + 4)
                    // Alpha stays 255: a mosaic must never let the source show through.
                    dst[o + 3] = 255
                }
            }
        }
        return blockContext.makeImage()
    }

    /// Deterministic ±12 luminance jitter from the capture seed and block position (SplitMix64).
    private func mosaicNoise(_ x: Int, _ y: Int) -> Int {
        var z = mosaicSeed &+ UInt64(truncatingIfNeeded: x) &* 0x9E37_79B9_7F4A_7C15
            &+ UInt64(truncatingIfNeeded: y) &* 0xD1B5_4A32_D192_ED03
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Int(z % 25) - 12
    }

    /// Convert bottom-left view points to top-left frozen-image pixels.
    func crop(_ rect: NSRect, selection: NSRect) -> (CGImage, NSRect)? {
        guard scale.isFinite, scale > 0,
              Self.isValidPositiveRect(bounds),
              Self.isValidPositiveRect(selection),
              Self.isValidPositiveRect(rect) else { return nil }
        let r = rect.intersection(selection).intersection(bounds)
        guard r.width >= 1, r.height >= 1 else { return nil }
        let px = Geometry.cropRect(viewRect: r, scale: scale, imagePixelHeight: CGFloat(cgImage.height))
        guard Self.isValidPositiveRect(px), let sub = cgImage.cropping(to: px) else { return nil }
        return (sub, r)
    }

    /// Preview and export share drawing; only the destination context and scale differ.
    func render(selection: NSRect, items: [Item], draft: Item? = nil, radius: CGFloat,
                shadowSize: CGFloat, shadowColor: NSColor) -> ScreenshotRaster? {
        guard scale.isFinite, scale > 0,
              Self.isValidPositiveRect(bounds),
              Self.isValidPositiveRect(selection) else { return nil }

        let safeRadius = radius.isFinite ? max(0, radius) : 0
        let safeShadowSize = shadowSize.isFinite ? max(0, shadowSize) : 0
        let m = Self.shadowMargin(for: safeShadowSize)
        let size = NSSize(width: selection.width + m * 2, height: selection.height + m * 2)
        let rawW = (size.width * scale).rounded()
        let rawH = (size.height * scale).rounded()
        guard rawW.isFinite, rawH.isFinite,
              rawW >= 1, rawH >= 1,
              rawW <= CGFloat(Self.maxRenderDimension),
              rawH <= CGFloat(Self.maxRenderDimension) else { return nil }
        let w = Int(rawW), h = Int(rawH)
        guard w <= Self.maxRenderPixels / h else { return nil }

        // A plain screenshot needs no compositing. Encode the source crop directly so
        // translucent windows retain their captured pixels and embedded color space.
        if items.isEmpty, draft == nil, safeRadius == 0, safeShadowSize == 0,
           selection.intersection(bounds) == selection,
           let (cropped, _) = crop(selection, selection: selection) {
            return ScreenshotRaster(image: cropped, logicalSize: selection.size)
        }

        guard let colorSpace = renderColorSpace,
              let bitmapContext = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        let context = NSGraphicsContext(cgContext: bitmapContext, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        bitmapContext.scaleBy(x: scale, y: scale)
        bitmapContext.translateBy(x: m - selection.minX, y: m - selection.minY)
        drawShadow(for: selection, radius: safeRadius, shadowSize: safeShadowSize, shadowColor: shadowColor, deviceScale: scale)
        if safeRadius > 0 {
            NSBezierPath(roundedRect: selection, xRadius: safeRadius, yRadius: safeRadius).setClip()
        } else {
            bitmapContext.clip(to: selection)
        }
        bitmapContext.saveGState()
        bitmapContext.setBlendMode(.copy)
        bitmapContext.draw(cgImage, in: bounds)
        bitmapContext.restoreGState()
        drawItems(items, draft: draft, selection: selection)
        NSGraphicsContext.restoreGraphicsState()

        guard let rendered = bitmapContext.makeImage() else { return nil }
        return ScreenshotRaster(image: rendered, logicalSize: size)
    }
}
