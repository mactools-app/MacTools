import AppKit

// Shared by the runtime catalog and the optional offline Debug pack generator.
struct AuthColorSVG: Decodable, Sendable {
    static let version = "1.2.40"
    static let digest = "f281b782f78684ffc97bfaac8bcd297f0fd7c882e1b1af9a0b6956f504614765"

    struct Drawing: Decodable, Sendable {
        let body: String
        let width: Double?
        let height: Double?
        let left: Double?
        let top: Double?
        let hidden: Bool?
    }
    struct Alias: Decodable, Sendable { let parent: String }
    let prefix: String
    let width: Double
    let height: Double
    let left: Double?
    let top: Double?
    let icons: [String: Drawing]
    let aliases: [String: Alias]

    // Reject declarations, processing instructions, and entity references before XML parsing.
    private static let forbiddenMarkup = CharacterSet(charactersIn: "!?&")

    func validatedSVG(for drawing: Drawing) -> Data? {
        let width = drawing.width ?? self.width
        let height = drawing.height ?? self.height
        let left = drawing.left ?? self.left ?? 0
        let top = drawing.top ?? self.top ?? 0
        guard (0.1...32_768).contains(width), (0.1...32_768).contains(height),
              abs(left) <= 32_768, abs(top) <= 32_768, max(width, height) / min(width, height) <= 256,
              !drawing.body.isEmpty, drawing.body.utf8.count <= 128 * 1024,
              drawing.body.rangeOfCharacter(from: Self.forbiddenMarkup) == nil else { return nil }
        // Preserve the upstream viewBox, while keeping CoreSVG's intrinsic pixel size bounded.
        let scale = 128 / max(width, height)
        let wrapped = """
        <svg xmlns="http://www.w3.org/2000/svg" width="\(width * scale)" height="\(height * scale)" viewBox="\(left) \(top) \(width) \(height)">\(drawing.body)</svg>
        """
        let data = Data(wrapped.utf8)
        let validation = SafeDrawing()
        let parser = XMLParser(data: data)
        parser.delegate = validation
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), validation.isValid else { return nil }
        return validation.hasTransformedClip ? Self.splitClippedGroups(in: data) : data
    }

    // AppKit can clip in the wrong coordinate space when both attributes are on one group.
    private static func splitClippedGroups(in data: Data) -> Data? {
        guard let document = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever),
              let groups = try? document.nodes(forXPath: "//*[local-name()='g' and @clip-path and @transform]")
        else { return nil }
        for case let group as XMLElement in groups {
            guard let parent = group.parent as? XMLElement, let transform = group.attribute(forName: "transform")
            else { return nil }
            let outer = XMLElement(name: "g")
            let index = group.index
            transform.detach()
            outer.addAttribute(transform)
            group.detach()
            parent.insertChild(outer, at: index)
            outer.addChild(group)
        }
        return document.rootElement().map { Data($0.xmlString(options: .nodeCompactEmptyElement).utf8) }
    }
}

private final class SafeDrawing: NSObject, XMLParserDelegate {
    var isValid = true
    var hasTransformedClip = false
    private var depth = 0
    private static let forbiddenValue = CharacterSet(charactersIn: "\\:/@")
    private static let nonPath = CharacterSet(charactersIn: "MmZzLlHhVvCcSsQqTtAaEe0123456789.,+- \t\r\n").inverted

    private static let elements: Set<String> = [
        "svg", "path", "g", "circle", "ellipse", "rect", "defs", "stop", "linearGradient", "radialGradient",
        "filter", "feGaussianBlur", "feColorMatrix", "feComposite", "feFlood", "feBlend", "feOffset",
        "feMerge", "feMergeNode", "feMorphology", "feDropShadow", "mask", "clipPath", "use", "symbol"
    ]
    private static let attributes: Set<String> = [
        "xmlns", "width", "height", "viewBox", "d", "fill", "fill-rule", "fill-opacity",
        "opacity", "transform", "stroke", "stroke-width", "stroke-linejoin", "stroke-linecap",
        "stroke-miterlimit", "stroke-opacity", "x", "y", "x1", "x2", "y1", "y2",
        "rx", "ry", "r", "cx", "cy", "fx", "fy", "gradientUnits", "gradientTransform",
        "stop-color", "stop-opacity", "offset", "color-interpolation-filters", "id", "filterUnits",
        "maskUnits", "stdDeviation", "result", "in", "in2", "values", "k2", "k3", "operator",
        "flood-opacity", "dx", "dy", "radius", "style", "href", "filter", "clip-path", "mask",
        "class", "clip-rule", "clipPathUnits", "color", "display", "flood-color", "mask-type", "mode",
        "paint-order", "stroke-dasharray", "vector-effect"
    ]

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes values: [String: String]) {
        depth += 1
        if elementName == "g", values["clip-path"] != nil, values["transform"] != nil {
            hasTransformedClip = true
        }
        guard depth <= 64, (depth == 1) == (elementName == "svg"),
              Self.elements.contains(elementName), values.allSatisfy({ validAttribute($0.key, value: $0.value) }) else {
            isValid = false
            parser.abortParsing()
            return
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        depth -= 1
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            isValid = false
            parser.abortParsing()
        }
    }

    private func validAttribute(_ key: String, value: String) -> Bool {
        guard Self.attributes.contains(key) else { return false }
        if key == "d" { return value.rangeOfCharacter(from: Self.nonPath) == nil }
        if key == "xmlns" { return value == "http://www.w3.org/2000/svg" }
        if key == "href" { return matches(value, #"^#[A-Za-z_][A-Za-z0-9_.-]*$"#) }
        if key == "style" {
            let plainPaint: Set<String> = ["fill", "fill-opacity", "fill-rule", "stroke", "stroke-width",
                "stroke-opacity", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
                "opacity", "mask-type", "stop-color", "stop-opacity", "display", "color"]
            return value.split(separator: ";").allSatisfy { clause in
                let pair = clause.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { return false }
                let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let cssValue = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
                return plainPaint.contains(name) && validAttribute(name, value: cssValue)
            }
        }
        if value.range(of: "url", options: .caseInsensitive) != nil {
            return ["fill", "filter", "mask", "clip-path", "stroke"].contains(key)
                && matches(value, #"^url\(#[A-Za-z_][A-Za-z0-9_.-]*\)$"#)
        }
        return value.rangeOfCharacter(from: Self.forbiddenValue) == nil
    }

    private func matches(_ value: String, _ regex: String) -> Bool {
        value.range(of: regex, options: .regularExpression).map { $0 == value.startIndex..<value.endIndex } ?? false
    }
}

struct AuthColorRaster {
    enum Backdrop: String, Decodable, Sendable { case light, dark }

    let bitmap: NSBitmapImageRep
    let backdrop: Backdrop?
    let hasDistinctColor: Bool
    let compact: Bool

    @MainActor static func render(_ data: Data) -> Self? {
        let side = 64
        guard let source = NSImage(data: data), source.isValid, source.size.width > 0, source.size.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32),
              let ctx = NSGraphicsContext(bitmapImageRep: rep)
        else { return nil }
        let scale = CGFloat(side) / max(source.size.width, source.size.height)
        let size = CGSize(width: source.size.width * scale, height: source.size.height * scale)
        let box = CGRect(x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2,
                         width: size.width, height: size.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.clear(CGRect(x: 0, y: 0, width: side, height: side))
        source.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()

        guard let pixels = rep.bitmapData else { return nil }
        var visible = 0
        var dark = 0
        var light = 0
        var chromatic = 0
        for y in 0..<side {
            for x in 0..<side {
                let offset = y * rep.bytesPerRow + x * 4
                let alpha = Int(pixels[offset + 3])
                guard alpha >= 24 else { continue }
                visible += 1
                let brightness = 255 * (2126 * Int(pixels[offset]) + 7152 * Int(pixels[offset + 1])
                    + 722 * Int(pixels[offset + 2])) / (10000 * alpha)
                let red = Int(pixels[offset]), green = Int(pixels[offset + 1]), blue = Int(pixels[offset + 2])
                if (max(red, green, blue) - min(red, green, blue)) * 100 >= 12 * alpha { chromatic += 1 }
                if brightness < 82 { dark += 1 }
                if brightness > 197 { light += 1 }
            }
        }
        guard visible > 0 else { return nil }
        let backdrop: Backdrop? = dark * 100 >= visible * 78 ? .light : light * 100 >= visible * 78 ? .dark : nil
        return Self(bitmap: rep, backdrop: backdrop, hasDistinctColor: chromatic * 100 >= visible * 5,
                    compact: size.width >= size.height * 0.60 && size.height >= size.width * 0.60)
    }
}
