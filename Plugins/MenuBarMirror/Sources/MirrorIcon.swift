import CoreGraphics
import Foundation

/// Most status items need only a template. Keep colored artwork separate
/// so the text beside it can still follow the panel's appearance.
struct MirrorIcon: Sendable {
    let image: CGImage
    var isTemplate = false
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
        return Surface(background: background, inset: 0)
    }

    static func blended(_ image: CGImage, activity: Bool = false) -> MirrorIcon? {
        let w = image.width, h = image.height
        guard (4...8192).contains(w), (8...256).contains(h) else { return nil }
        func bitmap() -> CGContext? {
            CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        }
        guard let context = bitmap(), let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        func pixel(_ i: Int) -> RGB {
            RGB(r: Int(pixels[i]), g: Int(pixels[i + 1]), b: Int(pixels[i + 2]))
        }

        guard let surface = surface(width: w, height: h, activity: activity, pixel: pixel) else { return nil }
        let inset = surface.inset
        let tint = surface.tint
        let background = surface.background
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
                let base = background[x * background.count / w]
                let value = pixel(i)
                if value.r == base.r, value.g == base.g, value.b == base.b {
                    pixels[i + 3] = 0
                    continue
                }
                let light = tint != nil || base.sum < 3 * 136
                if let alpha = value.templateOpacity(over: base, light: light, tolerance: activity ? 10 : 26) {
                    if alpha > 25 { ink += 1 }
                    strength = max(strength, alpha)
                    pixels[i + 3] = UInt8(alpha)
                } else {
                    guard tint == nil else { return nil }
                    if accents == nil {
                        accents = bitmap()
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
