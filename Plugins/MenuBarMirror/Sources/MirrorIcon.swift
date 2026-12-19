import CoreGraphics
import Foundation

/// Most status items need only a template. Keep colored artwork separate
/// so the text beside it can still follow the panel's appearance.
struct MirrorIcon: Sendable {
    let image: CGImage
    var isTemplate = false
    var blendFailed = false
    var colors: CGImage?
    var tint: CGColor?

    private struct RGB {
        let r, g, b: Int
        var sum: Int { r + g + b }
        var saturation: Int { max(r, g, b) - min(r, g, b) }

        func distance(to other: RGB) -> Int {
            max(abs(r - other.r), abs(g - other.g), abs(b - other.b))
        }

        // Neutral ink interpolates between the local background and white or black.
        func templateOpacity(over base: RGB, light: Bool, tolerance: Int) -> Int? {
            let range = light ? 765 - base.sum : base.sum
            let delta = light ? sum - base.sum : base.sum - sum
            let alpha = max(0, min(255, delta * 255 / max(1, range)))
            let end = light ? 255 : 0
            func expected(_ c: Int) -> Int { c + (end - c) * alpha / 255 }
            let neutral = RGB(r: expected(base.r), g: expected(base.g), b: expected(base.b))
            return distance(to: neutral) <= tolerance ? alpha : nil
        }

        // Minimum opacity for a colored pixel to reproduce the observed
        // channel over its background without going outside the RGB gamut.
        func opacity(over base: RGB) -> Int {
            func channel(_ value: Int, _ background: Int) -> Int {
                let span = value > background ? 255 - background : background
                return abs(value - background) * 255 / max(1, span)
            }
            return max(channel(r, base.r), channel(g, base.g), channel(b, base.b))
        }
    }

    private struct Surface {
        let background: [RGB]
        let inset: Int
        var tint: CGColor?
        var selectionBase: [RGB]?

        func isSelectionEdge(_ value: RGB, in part: Int) -> Bool {
            guard let outer = selectionBase?[part] else { return false }
            let base = background[part]
            return value.distance(to: outer) + value.distance(to: base) <= outer.distance(to: base) + 9
        }

        // A gradient can cross middle gray inside a single glyph. Infer one
        // ink direction from the strokes, still using each strip's own base.
        func usesLightInk(width w: Int, height h: Int, activity: Bool, pixel: (Int) -> RGB) -> Bool {
            if tint != nil { return true }
            let margin = activity ? h / 4 : 0
            let top = max(margin, inset)
            var contrast = 0
            for y in top..<(h - top) {
                for x in margin..<(w - margin) {
                    let part = x * background.count / w
                    let base = background[part]
                    let value = pixel((y * w + x) * 4)
                    let delta = value.sum - base.sum
                    // Ignore background variation and colored artwork. Give
                    // solid strokes more weight than their antialiased edges.
                    guard abs(delta) > 3 * 12, !isSelectionEdge(value, in: part),
                          value.templateOpacity(over: base, light: delta > 0, tolerance: 12) != nil else { continue }
                    contrast += delta * abs(delta)
                }
            }
            return contrast >= 0
        }
    }

    private static func surface(width w: Int, height h: Int, activity: Bool,
                                pixel: (Int) -> RGB) -> Surface? {
        // Reject busy edges instead of guessing at the contents of the icon.
        func sample(_ columns: Range<Int>, inset: Int) -> RGB? {
            guard !columns.isEmpty else { return nil }
            var edge = [RGB]()
            for x in columns {
                edge.append(pixel((inset * w + x) * 4))
                edge.append(pixel(((h - 1 - inset) * w + x) * 4))
            }
            func median(_ channel: (RGB) -> Int) -> Int { edge.map(channel).sorted()[edge.count / 2] }
            let base = RGB(r: median(\.r), g: median(\.g), b: median(\.b))
            let clean = edge.filter { $0.distance(to: base) < 12 }
            return clean.count * 10 >= edge.count * 9 ? base : nil
        }

        var background: [RGB] = []
        if activity {
            // The accessibility frame hugs the capsule. Its four corners
            // contain wallpaper, while the inner horizontal rails are clear.
            guard w >= h, let base = sample((h / 3)..<(w - h / 3), inset: h / 8) else { return nil }
            return Surface(background: [base], inset: max(2, h / 12))
        }

        // Estimate short stretches independently for wide, live readouts.
        let count = max(1, w / max(h, 32))
        for part in 0..<count {
            guard let base = sample((part * w / count)..<((part + 1) * w / count), inset: 0)
            else { return nil }
            background.append(base)
        }

        // Some active indicators have a solid colored field extending
        // to both sides, with a narrow strip of menu bar above and below.
        // Carry that state color on the glyph once the field is removed.
        if w >= h / 2, w <= h * 2,
           let fill = sample(0..<w, inset: h / 6), fill.saturation >= 48,
           fill.distance(to: background[0]) > 40,
           [0, w - 1].allSatisfy({ x in
               [h / 3, h / 2, h * 2 / 3].allSatisfy { y in
                   pixel((y * w + x) * 4).distance(to: fill) < 12
               }
           }) {
            let tint = CGColor(red: CGFloat(fill.r) / 255, green: CGFloat(fill.g) / 255,
                               blue: CGFloat(fill.b) / 255, alpha: 1)
            return Surface(background: [fill], inset: h / 6, tint: tint)
        }
        // Check just inside both rounded ends, even when the item spans
        // several readings. A proportional inset can land on a digit.
        let side = min(w / 10, h / 6)
        let ends = [side, w - 1 - side]
        if w >= h * 3 / 4, ends.allSatisfy({ x in
            let center = pixel((h / 2 * w + x) * 4)
            return (12...90).contains(center.distance(to: background[x * count / w]))
        }) {
            // Sample the highlighted rails over the same stretches as the
            // wallpaper. Both can vary across a wide status item.
            let margin = min(w / 3, h / 3)
            let fills = (0..<count).compactMap { part in
                let start = max(margin, part * w / count)
                let end = min(w - margin, (part + 1) * w / count)
                return sample(start..<end, inset: h / 6)
            }
            if fills.count == count, ends.allSatisfy({ x in
                let fill = fills[x * count / w]
                return [h * 2 / 5, h / 2, h * 3 / 5].allSatisfy { y in
                    pixel((y * w + x) * 4).distance(to: fill) < 9
                }
            }) {
                return Surface(background: fills, inset: max(1, h / 16), selectionBase: background)
            }
        }
        return Surface(background: background, inset: 0)
    }

    private static func bitmap(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    // A neighboring highlight can extend a few pixels past its AX frame.
    // Follow only the centered, tapering cap connected to the image edge.
    // A straight divider, colored badge or isolated dim dot must survive.
    private static func clearHighlightCap(width w: Int, height h: Int, edge: Int, base: RGB,
                                          pixel: (Int) -> RGB, clear: (Int) -> Void) {
        guard h >= 16, w >= h / 2 else { return }
        let middle = h / 2
        let fill = pixel((middle * w + edge) * 4)
        guard (12...80).contains(fill.distance(to: base)),
              fill.templateOpacity(over: base, light: fill.sum > base.sum, tolerance: 14) != nil else { return }
        let direction = edge == 0 ? 1 : -1
        var runs: [Range<Int>] = []
        for offset in 0...max(2, h / 8) {
            let x = edge + direction * offset
            func matches(_ y: Int) -> Bool {
                let value = pixel((y * w + x) * 4)
                return value.distance(to: base) > 5 &&
                    value.distance(to: base) + value.distance(to: fill) <= base.distance(to: fill) + 8
            }
            if !matches(middle) { break }
            var top = middle, bottom = middle + 1
            while top > 0, matches(top - 1) { top -= 1 }
            while bottom < h, matches(bottom) { bottom += 1 }
            guard top >= h / 4, bottom <= h - h / 4, abs(top + bottom - h) <= 2,
                  bottom - top <= (runs.last?.count ?? h) + 1 else { return }
            runs.append(top..<bottom)
        }
        guard runs.count <= h / 8, let first = runs.first, let last = runs.last,
              first.count >= h / 4, first.count - last.count >= h / 10 else { return }
        for (offset, run) in runs.enumerated() {
            let x = edge + direction * offset
            for y in run { clear((y * w + x) * 4) }
        }
    }

    // A narrow status item can draw its separator across the shared edge of
    // two AX frames. Check both sides before trimming any of the next item.
    static func crop(_ rect: CGRect, from strip: CGImage, afterNarrowItem: Bool) -> CGImage? {
        guard afterNarrowItem else { return strip.cropping(to: rect) }
        let radius = max(3, (rect.height / 10).rounded())
        let edge = CGRect(x: rect.minX - radius, y: rect.minY, width: 2 * radius, height: rect.height)
        guard rect.width > radius * 2, edge.minX >= 0,
              let sample = strip.cropping(to: edge), CGFloat(sample.width) == edge.width,
              let inset = dividerOverlap(in: sample) else { return strip.cropping(to: rect) }
        return strip.cropping(to: rect.divided(atDistance: inset, from: .minXEdge).remainder)
    }

    private static func dividerOverlap(in sample: CGImage) -> CGFloat? {
        let w = sample.width, h = sample.height
        guard h >= 12, let context = bitmap(width: w, height: h), let data = context.data else { return nil }
        defer { withExtendedLifetime(context) {} }
        context.draw(sample, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        func pixel(_ x: Int, _ y: Int) -> RGB {
            let i = (y * w + x) * 4
            return RGB(r: Int(pixels[i]), g: Int(pixels[i + 1]), b: Int(pixels[i + 2]))
        }

        let mid = w / 2
        let base = pixel(0, h / 2)
        let ink = pixel(mid, h / 2)
        guard ink.distance(to: base) > 32,
              ink.templateOpacity(over: base, light: ink.sum > base.sum, tolerance: 12) != nil,
              let end = (mid..<w).first(where: { pixel($0, h / 2).distance(to: base) <= 12 }) else { return nil }
        // Require an isolated, centered stroke spanning the boundary. Preserve
        // artwork that starts inside the next icon, including vertical bars.
        for y in (h * 2 / 5)...(h * 3 / 5) {
            guard pixel(0, y).distance(to: base) <= 12, pixel(end, y).distance(to: base) <= 12,
                  pixel(mid - 1, y).distance(to: ink) <= 20,
                  pixel(mid, y).distance(to: ink) <= 12 else { return nil }
        }
        guard [h / 4, h * 3 / 4].allSatisfy({ pixel(mid, $0).distance(to: base) <= 12 }) else { return nil }
        return CGFloat(end - mid)
    }

    static func blended(_ image: CGImage, activity: Bool = false) -> MirrorIcon? {
        let w = image.width, h = image.height
        guard (4...8192).contains(w), (8...256).contains(h) else { return nil }
        guard let context = bitmap(width: w, height: h), let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        func pixel(_ i: Int) -> RGB {
            RGB(r: Int(pixels[i]), g: Int(pixels[i + 1]), b: Int(pixels[i + 2]))
        }

        guard let surface = surface(width: w, height: h, activity: activity, pixel: pixel) else { return nil }
        let inset = surface.inset
        let tint = surface.tint
        let background = surface.background
        if !activity, tint == nil, surface.selectionBase == nil {
            for edge in [0, w - 1] {
                let base = background[edge * background.count / w]
                clearHighlightCap(width: w, height: h, edge: edge, base: base, pixel: pixel) { i in
                    pixels[i] = UInt8(base.r)
                    pixels[i + 1] = UInt8(base.g)
                    pixels[i + 2] = UInt8(base.b)
                }
            }
        }
        let light = surface.usesLightInk(width: w, height: h, activity: activity, pixel: pixel)
        var accents: CGContext?
        var colorPixels: UnsafeMutablePointer<UInt8>?
        var strength = 0
        var ink = 0
        for y in 0..<h {
            let dy = max(0, h / 2 - min(y, h - 1 - y))
            for x in 0..<w {
                let i = (y * w + x) * 4
                if activity {
                    let dx = max(0, h / 2 - min(x, w - 1 - x))
                    let radius = h / 2 - inset
                    let distance = dx * dx + dy * dy
                    if distance > radius * radius {
                        pixels[i + 3] = 0
                        continue
                    }
                    // Artwork that reaches the capsule edge would be clipped.
                    if distance > (radius - 1) * (radius - 1),
                       pixel(i).distance(to: background[0]) > 24 { return nil }
                } else if y < inset || y >= h - inset {
                    pixels[i + 3] = 0
                    continue
                }
                let part = x * background.count / w
                let base = background[part]
                let value = pixel(i)
                if surface.isSelectionEdge(value, in: part) {
                    pixels[i + 3] = 0
                    continue
                }
                if value.r == base.r, value.g == base.g, value.b == base.b {
                    pixels[i + 3] = 0
                    continue
                }
                if let alpha = value.templateOpacity(over: base, light: light, tolerance: activity ? 10 : 26) {
                    if alpha > 25 { ink += 1 }
                    strength = max(strength, alpha)
                    pixels[i + 3] = UInt8(alpha)
                } else {
                    guard tint == nil else { return nil }
                    if accents == nil {
                        accents = bitmap(width: w, height: h)
                        accents?.clear(CGRect(x: 0, y: 0, width: w, height: h))
                        colorPixels = accents?.data?.bindMemory(to: UInt8.self, capacity: w * h * 4)
                    }
                    guard let colorPixels else { return nil }
                    let a = value.opacity(over: base)
                    // Store premultiplied RGB without the captured menu bar.
                    func remove(_ component: Int, _ background: Int) -> UInt8 {
                        UInt8(clamping: min(a, component - background * (255 - a) / 255))
                    }
                    colorPixels[i] = remove(value.r, base.r)
                    colorPixels[i + 1] = remove(value.g, base.g)
                    colorPixels[i + 2] = remove(value.b, base.b)
                    colorPixels[i + 3] = UInt8(a)
                    pixels[i + 3] = 0
                    ink += 1
                }
            }
        }
        guard ink > 4, ink * 4 < w * h * 3 else { return nil }
        if strength <= 50 {
            guard let color = accents?.makeImage() else { return nil }
            return MirrorIcon(image: color)
        }
        // A mask has at most 256 different opacities, including wide
        // readouts. Normalize each level once rather than once per pixel.
        let levels = (0...255).map { UInt8(clamping: max(0, $0 - 6) * 255 / (strength - 6)) }
        var i = 0
        while i < w * h * 4 {
            let alpha = levels[Int(pixels[i + 3])]
            pixels[i] = alpha
            pixels[i + 1] = alpha
            pixels[i + 2] = alpha
            pixels[i + 3] = alpha
            i += 4
        }
        let colors = accents?.makeImage()
        guard let mask = context.makeImage(), accents == nil || colors != nil else { return nil }
        return MirrorIcon(image: mask, isTemplate: true, colors: colors, tint: tint)
    }
}
