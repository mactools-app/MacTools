import AppKit
import MacToolsPluginKit
import XCTest
@testable import MenuBarMirrorPlugin

final class MenuBarMirrorPluginTests: XCTestCase {
    private func item(_ name: String, pid: pid_t = 77, x: CGFloat = 10) -> MirrorItem {
        MirrorItem(id: name, pid: pid, name: name, frame: CGRect(x: x, y: 0, width: 28, height: 24))
    }

    func testWideReadoutStaysIntactInNarrowAndPinnedLayouts() {
        var layout = MirrorLayout()
        layout.style = .column
        let widths: [CGFloat] = [280, 32, 40, 58]
        for available: CGFloat in [180, 900] {
            let limit = layout.lineLimit(available: available, widest: 280)
            XCTAssertEqual(MirrorLayout.rows(widths: widths, maxWidth: limit, spacing: 4), [0..<1, 1..<4])
        }
        XCTAssertEqual(MirrorLayout.rows(widths: [30, 30], maxWidth: 30, spacing: 4), [0..<1, 1..<2])
    }

    func testManualLayoutPreservesMissingAppsAndDoesNotChangeSourceOrder() throws {
        let apps = [item("Zoom"), item("Clock"), item("Music")]
        var layout = MirrorLayout()
        layout.sort = .name
        XCTAssertEqual(layout.sorted(apps).map(\.id), ["Clock", "Music", "Zoom"])
        layout.move("Zoom", before: "Clock", hiding: false, items: apps)
        layout.move("Clock", before: nil, hiding: true, items: Array(apps.dropLast()))
        let restored = try JSONDecoder().decode(MirrorLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(restored.hidden, ["Clock"])
        XCTAssertEqual(restored.sorted(apps + [item("New")]).map(\.id), ["Zoom", "Music", "Clock", "New"])
        layout.move("Clock", before: "Music", hiding: false, items: apps)
        XCTAssertTrue(layout.hidden.isEmpty)
        layout.sort = .original
        XCTAssertEqual(layout.sorted(apps), apps)
    }

    func testCommandDragUsesVisibleRowsAndPreservesHiddenItems() throws {
        var layout = MirrorLayout()
        layout.sort = .name
        layout.hidden = ["B"]
        let items = ["D", "A", "C", "B"].map { item($0) }
        let visible = layout.sorted(items).filter { !layout.hidden.contains($0.id) }
        let viewport = CGSize(width: 200, height: 110)
        func grid(_ group: [MirrorItem]) -> MirrorLayout.Grid {
            layout.grid(widths: group.map { $0.id == "A" ? 184 : 44 },
                        viewport: viewport, limit: viewport.width)
        }
        let targets = MirrorLayout.targets(for: "A", in: visible, viewport: viewport, grid: grid)
        let original = try XCTUnwrap(targets.first)
        let end = try XCTUnwrap(targets.last)
        XCTAssertEqual(layout.sort, .name)
        XCTAssertEqual(original.gap, original.frames["A"])
        XCTAssertEqual(original.gap.origin, .zero)
        XCTAssertEqual(end.frames["C"]?.origin, original.gap.origin)
        XCTAssertEqual(end.gap.minX, original.gap.minX)
        XCTAssertLessThan(try XCTUnwrap(end.frames["C"]).midY, try XCTUnwrap(original.frames["C"]).midY)
        XCTAssertGreaterThan(end.gap.midY, try XCTUnwrap(end.frames["D"]).midY)
        XCTAssertNil(end.frames["B"])
        layout.reorder("A", to: original.insertion, items: items)
        XCTAssertEqual(layout.sort, .name)
        layout.reorder("A", to: end.insertion, items: items)
        XCTAssertEqual(layout.sort, .manual)
        XCTAssertEqual(layout.sorted(items).filter { !layout.hidden.contains($0.id) }.map(\.id), ["C", "D", "A"])
        XCTAssertEqual(layout.hidden, ["B"])
        let moved = layout.sorted(items).filter { !layout.hidden.contains($0.id) }
        let back = try XCTUnwrap(MirrorLayout.targets(for: "A", in: moved, viewport: viewport, grid: grid).first)
        layout.reorder("A", to: back.insertion, items: items)
        XCTAssertEqual(layout.sorted(items).filter { !layout.hidden.contains($0.id) }.map(\.id), ["A", "C", "D"])
    }

    func testWideDragCanReturnHomeOrReachEachNeighborDespiteOverlappingGaps() throws {
        let items = ["A", "B", "Wide", "C"].map { item($0) }
        let viewport = CGSize(width: 410, height: 164)
        let visible = CGRect(origin: .zero, size: viewport)
        var layout = MirrorLayout()
        let targets = MirrorLayout.targets(for: "Wide", in: items, viewport: viewport) { group in
            layout.grid(widths: group.map { $0.id == "Wide" ? 390 : 36 }, viewport: viewport, limit: viewport.width)
        }
        let cells = targets[2].frames
        func move(over id: String, fraction: CGFloat, expected: [String]) throws {
            let cell = try XCTUnwrap(cells[id])
            let point = CGPoint(x: cell.minX + fraction * cell.width, y: cell.midY)
            let target = try XCTUnwrap(MirrorLayout.dropTarget(for: "Wide", among: targets, at: point,
                                                               visible: visible, previous: targets[1].insertion))
            layout = MirrorLayout()
            layout.reorder("Wide", to: target.insertion, items: items)
            XCTAssertEqual(layout.sorted(items).map(\.id), expected)
        }
        try move(over: "Wide", fraction: 0.5, expected: ["A", "B", "Wide", "C"])
        XCTAssertEqual(layout.sort, .original)
        try move(over: "A", fraction: 0.2, expected: ["Wide", "A", "B", "C"])
        try move(over: "B", fraction: 0.2, expected: ["A", "Wide", "B", "C"])
        try move(over: "C", fraction: 0.8, expected: ["A", "B", "C", "Wide"])

        let mixed = items + [item("Strip")]
        let widths: [String: CGFloat] = ["Wide": 350, "C": 65, "Strip": 390]
        let overlapping = MirrorLayout.targets(for: "Wide", in: mixed, viewport: viewport) { group in
            layout.grid(widths: group.map { widths[$0.id] ?? 36 }, viewport: viewport, limit: viewport.width)
        }
        let neighbor = try XCTUnwrap(overlapping[2].frames["B"])
        let point = CGPoint(x: neighbor.minX + 2, y: neighbor.midY)
        let drop = MirrorLayout.dropTarget(for: "Wide", among: overlapping, at: point, visible: visible, previous: nil)
        XCTAssertEqual(drop?.insertion, .init(id: "B", after: false))
    }

    func testReadoutWidthIgnoresJitterAndShrinksAfterStableCapturesOrFit() {
        var widths = MirrorWidths()
        var old: [MirrorItem] = []
        func update(_ width: CGFloat, fit: Bool = false) -> CGFloat? {
            let next = [MirrorItem(id: "a", pid: 7, name: "Stats",
                                   frame: CGRect(x: 0, y: 0, width: width, height: 28))]
            widths.update(next, after: old, unconfirmed: [], fit: fit)
            old = next
            return widths.values["a"]
        }
        let wide = update(409)
        XCTAssertEqual(update(407), wide)
        XCTAssertEqual(update(30), wide)
        widths.interrupt()
        XCTAssertEqual(update(30), wide)
        let narrow = update(30)
        XCTAssertNotEqual(narrow, wide)
        XCTAssertEqual(update(409), wide)
        XCTAssertEqual(update(30, fit: true), narrow)
    }

    func testSearchAndTabFollowVisibleOrderAndReturnToSearch() {
        var layout = MirrorLayout()
        layout.sort = .manual
        layout.order = ["Network", "Tail hidden", "Tail status", "Clock"]
        layout.hidden = ["Tail hidden"]
        var network = item("Network")
        network.appName = "Tailscale"
        let items = [item("Tail status"), item("Tail hidden"), item("Clock"), network]
        let results = layout.visible(items, matching: "  tAiL ")
        XCTAssertEqual(results.map(\.id), ["Network", "Tail status"])
        XCTAssertEqual(MirrorLayout.tabStop(in: results, from: nil, backwards: false), "Network")
        XCTAssertEqual(MirrorLayout.tabStop(in: results, from: "Network", backwards: false), "Tail status")
        XCTAssertNil(MirrorLayout.tabStop(in: results, from: "Tail status", backwards: false))
        XCTAssertEqual(MirrorLayout.tabStop(in: results, from: nil, backwards: true), "Tail status")
        XCTAssertNil(MirrorLayout.tabStop(in: results, from: "Network", backwards: true))
        XCTAssertTrue(layout.visible(items, matching: "hidden").isEmpty)
        XCTAssertEqual(layout.visible(items).map(\.id), ["Network", "Tail status", "Clock"])
    }

    func testRememberedSizeFitsEachScreenAndCanReturnToAutomaticSizing() throws {
        var layout = MirrorLayout()
        layout.pinned = true
        layout.order = ["B", "A"]
        let decoder = JSONDecoder()
        let original = try decoder.decode(MirrorLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertNil(original.sizes)
        let regular = CGSize(width: 650, height: 270)
        let smaller = CGSize(width: 420, height: 200)
        layout.remember(regular, on: "external")
        layout.remember(smaller, on: "built-in")
        var saved = try decoder.decode(MirrorLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(saved.size(on: "external", available: smaller), smaller)
        XCTAssertEqual(saved.size(on: "external", available: regular), regular)
        let legacy = CGSize(width: 250, height: 110)
        saved.remember(legacy, on: "external")
        XCTAssertEqual(saved.size(on: "external", available: regular), MirrorLayout.minimumSize)
        XCTAssertEqual(saved.size(on: "external", available: legacy), legacy)
        saved.remember(nil, on: "external")
        XCTAssertNil(saved.size(on: "external", available: regular))
        XCTAssertEqual(saved.size(on: "built-in", available: regular), smaller)
        saved.remember(nil, on: "built-in")
        XCTAssertEqual(saved, original)
    }

    func testGridReflowsAndKeepsWideItemsTogetherInCompactPanels() {
        let layout = MirrorLayout()
        let widths: [CGFloat] = [42, 60, 380, 36, 52, 43, 42]
        let small = layout.grid(widths: widths, viewport: CGSize(width: 220, height: 85), limit: 410)
        let large = layout.grid(widths: widths, viewport: CGSize(width: 740, height: 270), limit: 410)
        XCTAssertTrue(small.widths.allSatisfy { $0 <= 220 })
        XCTAssertTrue(small.rows.contains(2..<3))
        XCTAssertEqual(small.rows.flatMap { $0 }, Array(widths.indices))
        XCTAssertGreaterThan(small.rows.count, large.rows.count)
        XCTAssertGreaterThan(small.height, 85)
        XCTAssertGreaterThan(large.iconHeight, small.iconHeight)
    }

    private func iconBitmap(width: Int = 40) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 0.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 32))
        return context
    }

    func testDividerCrossingAnItemBoundaryDoesNotBecomePartOfTheNextIcon() throws {
        let context = try iconBitmap(width: 72)
        let rect = CGRect(x: 16, y: 0, width: 56, height: 32)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 16, y: 10, width: 1, height: 12))
        context.fillEllipse(in: CGRect(x: 24, y: 8, width: 16, height: 16))
        let ownStroke = try XCTUnwrap(context.makeImage())
        XCTAssertEqual(MirrorIcon.crop(rect, from: ownStroke, afterNarrowItem: true)?.width, 56)

        // The same stroke continues into the preceding divider's frame.
        context.fill(CGRect(x: 15, y: 10, width: 1, height: 12))
        let strip = try XCTUnwrap(context.makeImage())
        let raw = try XCTUnwrap(MirrorIcon.crop(rect, from: strip, afterNarrowItem: true))
        let blended = try XCTUnwrap(MirrorIcon.blended(raw))
        let mask = NSBitmapImageRep(cgImage: blended.image)
        XCTAssertEqual(raw.width, 55)
        XCTAssertEqual(mask.colorAt(x: 0, y: 16)?.alphaComponent, 0)
        XCTAssertEqual(mask.colorAt(x: 15, y: 16)?.alphaComponent, 1)
        XCTAssertEqual(MirrorIcon.crop(rect, from: strip, afterNarrowItem: false)?.width, 56)
    }

    func testBlendingPreservesColoredStatusBadges() throws {
        let context = try iconBitmap()
        context.setFillColor(gray: 1, alpha: 1)
        context.fillEllipse(in: CGRect(x: 10, y: 6, width: 20, height: 20))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fillEllipse(in: CGRect(x: 24, y: 12, width: 9, height: 9))

        let icon = try XCTUnwrap(MirrorIcon.blended(try XCTUnwrap(context.makeImage())))
        let mask = NSBitmapImageRep(cgImage: icon.image)
        let badge = NSBitmapImageRep(cgImage: try XCTUnwrap(icon.colors))
        XCTAssertTrue(icon.isTemplate)
        XCTAssertEqual(mask.colorAt(x: 18, y: 16)?.alphaComponent, 1)
        XCTAssertEqual(mask.colorAt(x: 28, y: 16)?.alphaComponent, 0)
        XCTAssertEqual(badge.colorAt(x: 3, y: 16)?.alphaComponent, 0)
        let red = try XCTUnwrap(badge.colorAt(x: 28, y: 16)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(red.redComponent, red.greenComponent)
    }

    func testNeutralReadoutsFollowPanelContrastAcrossAGradient() throws {
        for ink: CGFloat in [0, 1] {
            let context = try iconBitmap(width: 96)
            for x in 0..<96 {
                let gray = 0.59 - CGFloat(x) / 800
                context.setFillColor(red: gray, green: gray - 0.04, blue: gray + 0.02, alpha: 1)
                context.fill(CGRect(x: x, y: 0, width: 1, height: 32))
            }
            context.setFillColor(gray: ink, alpha: 0.92)
            context.fill(CGRect(x: 6, y: 12, width: 84, height: 8))
            let image = try XCTUnwrap(context.makeImage())
            // Both a short standalone extra and a readout crossing several
            // background samples must use the panel's foreground throughout.
            let single = try XCTUnwrap(image.cropping(to: CGRect(x: ink == 1 ? 0 : 64, y: 0, width: 32, height: 32)))
            for crop in [single, image] {
                let icon = try XCTUnwrap(MirrorIcon.blended(crop))
                XCTAssertTrue(icon.isTemplate)
                XCTAssertNil(icon.colors)
                let mask = NSBitmapImageRep(cgImage: icon.image)
                for x in [12, crop.width - 12] {
                    XCTAssertGreaterThan(try XCTUnwrap(mask.colorAt(x: x, y: 16)).alphaComponent, 0.9)
                    XCTAssertEqual(mask.colorAt(x: x, y: 2)?.alphaComponent, 0)
                }
            }
        }
    }

    func testColoredArtworkStaysColoredWithoutNeutralText() throws {
        let context = try iconBitmap()
        context.setFillColor(red: 0.05, green: 0.5, blue: 1, alpha: 1)
        context.fill(CGRect(x: 10, y: 9, width: 20, height: 14))
        let icon = try XCTUnwrap(MirrorIcon.blended(try XCTUnwrap(context.makeImage())))
        XCTAssertFalse(icon.isTemplate)
        let pixels = NSBitmapImageRep(cgImage: icon.image)
        let blue = try XCTUnwrap(pixels.colorAt(x: 18, y: 14)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(blue.blueComponent, blue.greenComponent)
        XCTAssertGreaterThan(blue.greenComponent, blue.redComponent)
        XCTAssertEqual(pixels.colorAt(x: 3, y: 14)?.alphaComponent, 0)
    }

    func testActivityBlendsTextAndArtworkWithoutWallpaperCorners() throws {
        let context = try iconBitmap(width: 64)
        let rect = CGRect(x: 0, y: 0, width: 64, height: 32)
        context.setFillColor(gray: 0.05, alpha: 1)
        context.addPath(CGPath(roundedRect: rect, cornerWidth: 16, cornerHeight: 16, transform: nil))
        context.fillPath()
        context.setFillColor(red: 0, green: 0.5, blue: 1, alpha: 1)
        context.fillEllipse(in: CGRect(x: 10, y: 10, width: 12, height: 12))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 38, y: 9, width: 6, height: 14))
        let icon = try XCTUnwrap(MirrorIcon.blended(try XCTUnwrap(context.makeImage()), activity: true))
        let mask = NSBitmapImageRep(cgImage: icon.image)
        let artwork = NSBitmapImageRep(cgImage: try XCTUnwrap(icon.colors))
        XCTAssertEqual(mask.colorAt(x: 40, y: 16)?.alphaComponent, 1)
        XCTAssertEqual(artwork.colorAt(x: 16, y: 16)?.alphaComponent, 1)
        for layer in [mask, artwork] {
            XCTAssertEqual(layer.colorAt(x: 1, y: 1)?.alphaComponent, 0)
            XCTAssertEqual(layer.colorAt(x: 32, y: 16)?.alphaComponent, 0)
        }
        // A full-bleed image cannot safely be separated from the capsule.
        context.fill(CGRect(x: 0, y: 8, width: 12, height: 16))
        XCTAssertNil(MirrorIcon.blended(try XCTUnwrap(context.makeImage()), activity: true))
    }

    func testSelectedStatusItemRemovesRoundedHighlightAndKeepsDimmedDots() throws {
        let context = try iconBitmap()
        context.setFillColor(gray: 0.32, alpha: 1)
        context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 3, width: 40, height: 26),
                               cornerWidth: 12, cornerHeight: 12, transform: nil))
        context.fillPath()
        context.setFillColor(gray: 1, alpha: 1)
        context.fillEllipse(in: CGRect(x: 12, y: 13, width: 6, height: 6))
        context.setFillColor(gray: 1, alpha: 0.4)
        context.fillEllipse(in: CGRect(x: 22, y: 13, width: 6, height: 6))
        let icon = try XCTUnwrap(MirrorIcon.blended(try XCTUnwrap(context.makeImage())))
        let mask = NSBitmapImageRep(cgImage: icon.image)
        XCTAssertEqual(mask.colorAt(x: 4, y: 16)?.alphaComponent, 0)
        XCTAssertEqual(mask.colorAt(x: 15, y: 16)?.alphaComponent, 1)
        let dim = try XCTUnwrap(mask.colorAt(x: 25, y: 16)?.alphaComponent)
        XCTAssertTrue((0.2...0.7).contains(dim))
    }

    func testWideHighlightLeavesLiveReadingsAndAdjacentArtworkVisible() throws {
        let context = try iconBitmap(width: 480)
        for x in 0..<480 {
            context.setFillColor(gray: 0.3 + CGFloat(x) / 3200, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 1, height: 32))
        }
        // The native selection extends into both adjacent item frames.
        context.setFillColor(gray: 1, alpha: 0.16)
        context.addPath(CGPath(roundedRect: CGRect(x: 38, y: 3, width: 404, height: 26),
                               cornerWidth: 13, cornerHeight: 13, transform: nil))
        context.fillPath()
        context.setFillColor(gray: 1, alpha: 1)
        for x in [18, 80, 240, 400, 458] {
            context.fill(CGRect(x: x, y: 9, width: 4, height: 14))
        }
        context.setFillColor(red: 0, green: 0.5, blue: 1, alpha: 1)
        context.fillEllipse(in: CGRect(x: 284, y: 10, width: 12, height: 12))
        let strip = try XCTUnwrap(context.makeImage())
        func blend(_ x: Int, width: Int) throws -> MirrorIcon {
            let crop = try XCTUnwrap(strip.cropping(to: CGRect(x: x, y: 0, width: width, height: 32)))
            return try XCTUnwrap(MirrorIcon.blended(crop))
        }
        let selected = try blend(40, width: 400)
        let mask = NSBitmapImageRep(cgImage: selected.image)
        for x in [42, 202, 362] {
            XCTAssertEqual(mask.colorAt(x: x, y: 16)?.alphaComponent, 1)
            XCTAssertEqual(mask.colorAt(x: x + 10, y: 16)?.alphaComponent, 0)
        }
        let colors = NSBitmapImageRep(cgImage: try XCTUnwrap(selected.colors))
        XCTAssertEqual(colors.colorAt(x: 250, y: 16)?.alphaComponent, 1)
        for (origin, edge) in [(0, 39), (440, 0)] {
            let neighbor = NSBitmapImageRep(cgImage: try blend(origin, width: 40).image)
            XCTAssertEqual(neighbor.colorAt(x: edge, y: 16)?.alphaComponent, 0)
            XCTAssertEqual(neighbor.colorAt(x: 20, y: 16)?.alphaComponent, 1)
        }
    }

    func testBlendFailureReusesOnlyOneMatchingFrame() throws {
        let original = item("Network")
        let image = try XCTUnwrap(iconBitmap().makeImage())
        let good = MirrorSnapshot(items: [original], images: [original.id: MirrorIcon(image: image, isTemplate: true)],
                                  blended: true)
        let raw = MirrorIcon(image: image, blendFailed: true)
        let failed = MirrorSnapshot(items: [original], images: [original.id: raw], blended: true)
        var first = failed
        first.smoothBlendFailures(after: good)
        XCTAssertTrue(try XCTUnwrap(first.images[original.id]).isTemplate)
        var second = failed
        second.smoothBlendFailures(after: first)
        XCTAssertFalse(try XCTUnwrap(second.images[original.id]).isTemplate)
        var replaced = failed
        replaced.items = [item(original.id, pid: 99)]
        replaced.smoothBlendFailures(after: good)
        XCTAssertFalse(try XCTUnwrap(replaced.images[original.id]).isTemplate)
    }

    func testActiveIndicatorKeepsStateColorOnGlyph() throws {
        let context = try iconBitmap(width: 24)
        context.setFillColor(red: 0.4, green: 0.5, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 4, width: 24, height: 24))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 8, y: 10, width: 8, height: 12))
        let icon = try XCTUnwrap(MirrorIcon.blended(try XCTUnwrap(context.makeImage())))
        let mask = NSBitmapImageRep(cgImage: icon.image)
        let tint = try XCTUnwrap(icon.tint?.components)
        XCTAssertGreaterThan(tint[2], tint[0])
        XCTAssertEqual(mask.colorAt(x: 12, y: 16)?.alphaComponent, 1)
        XCTAssertEqual(mask.colorAt(x: 2, y: 16)?.alphaComponent, 0)
        XCTAssertEqual(mask.colorAt(x: 12, y: 1)?.alphaComponent, 0)
    }

    func testOnlyMacToolsPopoversUseLocalPresentation() {
        let host = item("Local", pid: ProcessInfo.processInfo.processIdentifier)
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: false, preferPress: true), .mainActor)
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: true, preferPress: true), .mainActor)
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: true, preferPress: false), .mainActor)
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: false, preferPress: false), .mouse)
        let remote = item("Remote", pid: 1)
        XCTAssertEqual(remote.pressRoute(on: CGMainDisplayID(), right: false, preferPress: true), .mouse)
        XCTAssertEqual(remote.pressRoute(on: CGMainDisplayID(), right: true, preferPress: true), .mouse)
        XCTAssertEqual(remote.pressRoute(on: CGMainDisplayID(), right: true, preferPress: false), .mouse)
    }

    func testAutoHiddenExternalBarUsesRevealedHeightForItemsProxiesAndCapture() {
        let bounds = CGRect(x: -1920, y: 85, width: 1920, height: 1080)
        let hidden = MirrorDisplay(id: 2, bounds: bounds,
                                   strip: CGRect(x: -1920, y: 85, width: 1920, height: 22), scale: 2)
        let primary = MirrorDisplay(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                                    strip: CGRect(x: 0, y: 0, width: 1920, height: 34), scale: 2)
        let menu = CGWindowLevelForKey(.mainMenuWindow)
        let status = CGWindowLevelForKey(.statusWindow)
        let unrelated = [MirrorWindow(frame: primary.strip, layer: menu, owner: 1),
                         MirrorWindow(frame: bounds, layer: menu, owner: 1)]
        let fallback = hidden.resolvingBar(in: unrelated)
        for height: CGFloat in [30, 31, 32] {
            let bar = CGRect(origin: bounds.origin, size: CGSize(width: bounds.width, height: height))
            let item = CGRect(x: -90, y: bounds.minY, width: 40, height: height)
            let live = hidden.resolvingBar(in: unrelated + [MirrorWindow(frame: bar, layer: menu, owner: 1)])
            XCTAssertEqual(live.strip, bar)
            XCTAssertTrue(fallback.contains(item))
            XCTAssertTrue(live.contains(item))
            XCTAssertTrue(primary.matchesMenuBarProxy(bar, from: live))
            XCTAssertTrue(live.includesMenuWindow(layer: menu, frame: bar))
            XCTAssertTrue(live.includesMenuWindow(layer: status, frame: item))
            XCTAssertFalse(live.includesMenuWindow(layer: CGWindowLevelForKey(.normalWindow), frame: item))
            XCTAssertFalse(live.includesMenuWindow(layer: status, frame: item.offsetBy(dx: 0, dy: height)))
        }
        XCTAssertFalse(fallback.contains(CGRect(x: -90, y: bounds.minY, width: 40, height: 50)))
    }

    func testMenuBarProxyCanBelongToEitherDisplayButMustMatchTheOtherBar() {
        let primary = MirrorDisplay(id: 4, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1067),
                                    strip: CGRect(x: 0, y: 0, width: 2560, height: 31), scale: 2)
        let secondary = MirrorDisplay(id: 1, bounds: CGRect(x: -1512, y: 85, width: 1512, height: 982),
                                      strip: CGRect(x: -1512, y: 85, width: 1512, height: 32), scale: 2)
        let proxy = CGRect(x: -1512, y: 85, width: 1512, height: 33)
        XCTAssertTrue(primary.matchesMenuBarProxy(proxy, from: secondary))
        XCTAssertTrue(secondary.matchesMenuBarProxy(primary.strip, from: primary))
        XCTAssertFalse(primary.matchesMenuBarProxy(primary.strip, from: primary))
        XCTAssertFalse(primary.matchesMenuBarProxy(proxy.offsetBy(dx: 0, dy: 40), from: secondary))
        XCTAssertFalse(primary.matchesMenuBarProxy(secondary.bounds, from: secondary))
    }

    func testParallelRepliesKeepUnnamedItemsInMenuBarOrder() {
        func reading(_ x: CGFloat, name: String) -> MirrorSource.Metadata {
            .init(key: "example.app/", pid: 7, name: name, frame: item(name, x: x).frame)
        }
        let left = reading(30, name: "60%")
        let right = reading(68, name: "Ready")
        let before = MirrorSource.ordered([left, right])
        let refreshed = MirrorSource.ordered([right, reading(30, name: "70%")])
        XCTAssertEqual(refreshed.map(\.id), before.map(\.id))
        XCTAssertEqual(Set(refreshed.map(\.id)).count, 2)
        // The layout ID survives a change in readings, but a cached ordinal
        // cannot distinguish a changing reading from two extras swapping.
        XCTAssertNil(MirrorSource.target(before[0], in: refreshed))
        XCTAssertNil(MirrorSource.target(MirrorSource.ordered([left])[0], in: MirrorSource.ordered([right])))
        let control = MirrorElement(value: AXUIElementCreateApplication(getpid()))
        func stable(_ name: String) -> MirrorItem {
            MirrorSource.ordered([.init(key: "example.app/cpu", pid: 7, name: name,
                                        frame: left.frame, element: control)])[0]
        }
        let only = MirrorSnapshot(items: [stable("60%")], images: [:]).preview().items[0]
        let changed = [stable("70%")]
        XCTAssertEqual(MirrorSource.target(only, in: changed)?.name, "70%")
    }

    func testDuplicateSlotsNeedTheSameLiveElementAndNeverReplayFromCache() {
        let a = MirrorElement(value: AXUIElementCreateApplication(getpid()))
        let b = MirrorElement(value: AXUIElementCreateSystemWide())
        func pair(_ left: MirrorElement, _ right: MirrorElement) -> [MirrorItem] {
            MirrorSource.ordered([
                .init(key: "app/extra", pid: 7, name: "Left", frame: item("A").frame, element: left),
                .init(key: "app/extra", pid: 7, name: "Right", frame: item("B", x: 45).frame, element: right)
            ])
        }
        let singleton = MirrorSource.ordered([
            .init(key: "app/", pid: 7, name: "First", frame: item("A").frame, element: a, ownerExtraCount: 2)
        ])
        let singlePreview = MirrorSnapshot(items: singleton, images: [:]).preview()
        XCTAssertNil(MirrorSource.target(singlePreview.items[0], in: singleton))
        let shared = pair(a, a)
        XCTAssertNil(MirrorSource.target(shared[0], in: shared))
        XCTAssertNil(MirrorSource.target(shared[0], in: pair(a, b)))
        let items = pair(a, b)
        let preview = MirrorSnapshot(items: items, images: [:]).preview()
        XCTAssertNil(preview.items[0].element)
        XCTAssertNotNil(MirrorSource.target(items[0], in: pair(a, b)))
        XCTAssertNil(MirrorSource.target(items[0], in: pair(b, a)))
        XCTAssertNil(MirrorSource.target(preview.items[0], in: pair(b, a)))
        XCTAssertNil(MirrorSource.revealedTarget(preview.items[0], wasOnlyItem: false, in: pair(b, a)))
    }

    func testCoordinateClickRequiresTheFinalHitAndPostsOnlyOnce() {
        let expected = MirrorElement(value: AXUIElementCreateApplication(getpid()))
        let replacement = MirrorElement(value: AXUIElementCreateSystemWide())
        var posts = 0
        for hit in [nil, replacement, expected] {
            let delivered = MirrorSource.deliver(expected: expected, actual: hit) {
                posts += 1
                return true
            }
            XCTAssertEqual(delivered, hit == expected)
        }
        XCTAssertEqual(posts, 1)
    }

    func testChangingReadingsKeepNameOrderAndLiveLabelsUntilMembershipChanges() {
        var layout = MirrorLayout()
        layout.sort = .name
        let before = [item("50%"), item("40%")]
        var next = [before[0], MirrorItem(id: before[1].id, pid: 77, name: "60%", frame: before[1].frame)]
        layout.stabilizeNames(&next, after: before)
        XCTAssertEqual(layout.sorted(next).map(\.name), ["60%", "50%"])
        var changed = [item("50%"), item("60%"), item("30%")]
        layout.stabilizeNames(&changed, after: next)
        XCTAssertEqual(layout.sorted(changed).map(\.name), ["30%", "50%", "60%"])
    }

    func testSessionPreviewRequiresMatchingDisplayGeometryAndBlending() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let strip = CGRect(x: 0, y: 0, width: 800, height: 24)
        let display = MirrorDisplay(id: 1, bounds: bounds, strip: strip, scale: 2)
        let other = MirrorDisplay(id: 2, bounds: bounds, strip: strip, scale: 2)
        let snapshot = MirrorSnapshot(items: [item("Music")], images: [:])
        let preview = MirrorPreview(display: display, snapshot: snapshot, widths: [:], size: nil)
        let rescaled = MirrorDisplay(id: display.id, bounds: bounds, strip: strip, scale: 1)
        let hidden = MirrorDisplay(id: 1, bounds: bounds, strip: CGRect(x: 0, y: 0, width: 800, height: 22), scale: 2)
        XCTAssertTrue(preview.matches(hidden, blend: false))
        XCTAssertTrue(preview.matches(display, blend: false))
        XCTAssertFalse(preview.matches(other, blend: false))
        XCTAssertFalse(preview.matches(rescaled, blend: false))
        XCTAssertFalse(preview.matches(display, blend: true))
    }

    func testOnlyExplicitlyMissingSystemIndicatorFieldsCanBeSkipped() throws {
        var missing = AXError.noValue
        var timeout = AXError.cannotComplete
        let absent = try XCTUnwrap(AXValueCreate(.axError, &missing))
        let busy = try XCTUnwrap(AXValueCreate(.axError, &timeout))
        let agent = "com.apple.MenuBarAgent"
        XCTAssertTrue(MirrorSource.isSystemIndicator(owner: agent, identifier: absent, role: absent))
        XCTAssertFalse(MirrorSource.isSystemIndicator(owner: agent, identifier: "clock", role: absent))
        XCTAssertFalse(MirrorSource.isSystemIndicator(owner: agent, identifier: absent, role: busy))
        XCTAssertFalse(MirrorSource.isSystemIndicator(owner: "other.app", identifier: absent, role: absent))
    }

    func testTemporarilyUnavailableOwnerKeepsOnlyMatchingSlotsForRevalidation() throws {
        let original = item("Music")
        let previous = [original, item("Removed", x: 45), item("Other", pid: 23, x: 90)]
        let waiting = MirrorSource.waitingItems(previous: previous, resolved: [],
                                               unanswered: [original.pid: [original.frame, previous[2].frame]])
        XCTAssertEqual(waiting, [original])
        let pending = MirrorSnapshot(items: waiting, images: [:], unconfirmed: [original.id])
        XCTAssertNil(pending.confirmedTarget(original))
        let request = try XCTUnwrap(MirrorSource.target(original, in: pending.items))
        XCTAssertNil(MirrorSource.target(request, in: []))
        XCTAssertNil(MirrorSource.target(request, in: [item("Music", pid: 23)]))
        let refreshed = MirrorSnapshot(items: [original], images: [:])
        XCTAssertEqual(refreshed.confirmedTarget(request), original)
        XCTAssertTrue(MirrorSource.waitingItems(previous: previous, resolved: [], unanswered: [:]).isEmpty)
    }

    func testRevealedBarOnlyFollowsAnUnambiguousMovedItem() {
        let cached = item("Network")
        let moved = item("Network", x: 60)
        XCTAssertEqual(MirrorSource.revealedTarget(cached, wasOnlyItem: true, in: [moved]), moved)
        XCTAssertNil(MirrorSource.revealedTarget(cached, wasOnlyItem: false, in: [moved]))
        XCTAssertNil(MirrorSource.revealedTarget(cached, wasOnlyItem: true, in: [moved, item("Other")]))
        XCTAssertNil(MirrorSource.revealedTarget(cached, wasOnlyItem: true, in: [item("Network", pid: 100, x: 60)]))
        XCTAssertNil(MirrorSource.revealedTarget(cached, wasOnlyItem: true, in: [item("Other", x: 60)]))
    }

    func testStaleTargetsCannotClickAnotherAppOrAChangedFrame() {
        let selected = item("Music")
        XCTAssertNil(MirrorSource.target(selected, in: [item("Other"), item("Music", x: 20)]))
        XCTAssertNil(MirrorSource.target(selected, in: [item("Music", pid: 99)]))
        XCTAssertEqual(MirrorSource.target(selected, in: [selected]), selected)
    }

    func testPinnedPanelRemainsReachableWhenDisplayChanges() {
        let area = CGRect(x: -1600, y: -120, width: 1600, height: 900)
        let size = CGSize(width: 500, height: 110)
        let origin = MirrorLayout.position(CGPoint(x: 500, y: 900), size: size, in: area)
        XCTAssertTrue(area.contains(CGRect(origin: origin, size: size)))
    }

    @MainActor
    func testPanelAndShortcutGuideMissingPermissionsAndStopAfterDeactivation() async throws {
        let context = PluginRuntimeContext(pluginID: "menu-bar-mirror.test")
        var grants: Set<String> = []
        let plugin = MenuBarMirrorPlugin(context: context, granted: { grants.contains($0) })
        plugin.activate(context: context)
        var requested: [String] = []
        plugin.requestPermissionGuidance = { requested.append($0) }
        var presentations = 0
        plugin.requestSettingsPresentation = { presentations += 1 }
        guard case .row(let row) = try XCTUnwrap(plugin.panelItems.first).content else {
            return XCTFail("Expected a panel button")
        }
        let action = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        let first = plugin.actionAvailability(for: action)
        XCTAssertFalse(first.isAvailable)
        XCTAssertEqual(row.state.subtitle, first.reason)
        let widget = try XCTUnwrap(plugin.panelItems.first { $0.kind == .widget })
        XCTAssertEqual(widget.title, plugin.metadata.title)
        guard case .widget(let control) = widget.content else { return XCTFail("Expected a widget") }
        XCTAssertEqual(control.state.subtitle, first.reason)
        row.action(.invokeAction(controlID: "execute"))
        XCTAssertEqual(presentations, 1)
        grants.insert("accessibility")
        let second = plugin.actionAvailability(for: action)
        XCTAssertFalse(second.isAvailable)
        XCTAssertNotEqual(first.reason, second.reason)
        XCTAssertTrue(plugin.actionShortcutSettingsConfiguration.actionIDs.contains(action.key.actionID))
        let invocation = ActionInvocation(reference: action, source: .globalShortcut, mode: .foreground)
        _ = try await plugin.beginAction(invocation).result()
        grants.insert("screen-recording")
        plugin.refresh()
        XCTAssertTrue(plugin.actionAvailability(for: action).isAvailable)
        grants.remove("accessibility")
        plugin.refresh()
        XCTAssertEqual(first, plugin.actionAvailability(for: action))
        XCTAssertEqual(presentations, 1)
        plugin.deactivate(reason: .disabled)
        row.action(.invokeAction(controlID: "execute"))
        XCTAssertEqual(requested, ["accessibility", "screen-recording"])
    }

    @MainActor
    func testSettingsSearchEnrichesDeclarativeRowAndIndexesActionShortcutsWithoutDuplication() throws {
        let context = PluginRuntimeContext(pluginID: "menu-bar-mirror.test")
        let plugin = MenuBarMirrorPlugin(context: context, granted: { _ in true })
        let page = try XCTUnwrap(plugin.settingsPage)
        try PluginSettingsValidator.validate(page)

        guard case let .form(sections) = page.body else {
            return XCTFail("Expected a declarative form settings page")
        }
        let declarativeRows = sections.flatMap { section -> [PluginSettingsRow] in
            guard case let .rows(rows) = section.content else { return [] }
            return rows
        }
        let toggleRow = try XCTUnwrap(declarativeRows.first { $0.id == "toggle-panel" })
        XCTAssertEqual(toggleRow.systemImage, plugin.metadata.iconName)
        XCTAssertTrue(toggleRow.keywords.contains(plugin.metadata.title))
        XCTAssertTrue(toggleRow.keywords.contains(plugin.metadata.defaultDescription))
        XCTAssertTrue(toggleRow.keywords.contains("menu bar"))
        XCTAssertTrue(toggleRow.keywords.contains("status icons"))
        XCTAssertTrue(toggleRow.keywords.contains("floating panel"))

        let entries = plugin.settingsSearchEntries
        let declarativeRowIDs = Set(declarativeRows.map(\.id))
        XCTAssertTrue(entries.allSatisfy { !declarativeRowIDs.contains($0.id) })

        let shortcutsEntry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(shortcutsEntry.id, PluginActionShortcutSettingsConfiguration.settingsSearchEntryID)
        XCTAssertEqual(shortcutsEntry.title, plugin.actionShortcutSettingsConfiguration.title)
        XCTAssertEqual(shortcutsEntry.description, toggleRow.title)
        XCTAssertEqual(shortcutsEntry.systemImage, plugin.actionShortcutSettingsConfiguration.systemImage)
        XCTAssertTrue(shortcutsEntry.keywords.contains(plugin.metadata.title))
        XCTAssertTrue(shortcutsEntry.keywords.contains("menu bar"))
        XCTAssertTrue(shortcutsEntry.keywords.contains("shortcut"))
    }
}
