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

    func testStatusPressNeverInvokesAnInProcessTargetFromTheWorker() {
        let host = item("Local", pid: ProcessInfo.processInfo.processIdentifier)
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: false, preferPress: true), .mainActor)
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: true, preferPress: true), .mainActor)
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: true, preferPress: false), .mainActor)
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: false, preferPress: false), .mouse)
        let remote = item("Remote", pid: 1)
        XCTAssertEqual(remote.pressRoute(on: CGMainDisplayID(), right: false, preferPress: true), .external)
        XCTAssertEqual(remote.pressRoute(on: CGMainDisplayID(), right: true, preferPress: true), .mouse)
    }

    func testAppMenuFallbackExcludesUnrelatedSystemAndDocumentCommands() {
        let settings = MirrorAppCommand(title: "Einstellungen…", identifier: nil, key: ",", modifiers: 0)
        XCTAssertTrue(settings.isSupported(inAppMenu: true))
        XCTAssertFalse(settings.isSupported(inAppMenu: false))
        let global = MirrorAppCommand(title: "Hide Others", identifier: "hideOtherApplications:", key: "H", modifiers: 2)
        let document = MirrorAppCommand(title: "Close All", identifier: "closeAll:", key: "W", modifiers: 2)
        XCTAssertFalse(global.isSupported(inAppMenu: true))
        XCTAssertFalse(document.isSupported(inAppMenu: false))
        let action = MirrorAppCommand(title: "Change Theme", identifier: "menuAction:", key: "A", modifiers: 4)
        XCTAssertTrue(action.isSupported(inAppMenu: false))
    }

    func testOnlyNewAnchoredTransientSurfacesQualifyForMovement() {
        let button = CGRect(x: 180, y: 3, width: 26, height: 24)
        let strip = CGRect(x: 0, y: 0, width: 1400, height: 30)
        let popup = MirrorPopupWindow(id: 4, layer: CGWindowLevelForKey(.popUpMenuWindow),
                                      frame: CGRect(x: 180, y: 32, width: 280, height: 350))
        let shadow = MirrorPopupWindow(id: 5, layer: popup.layer, frame: popup.frame.insetBy(dx: -75, dy: -75))
        XCTAssertTrue(shadow.containsMenu(popup.frame, previous: [2], item: button, strip: strip))
        XCTAssertFalse(shadow.containsMenu(popup.frame, previous: [5], item: button, strip: strip))
        XCTAssertFalse(shadow.containsMenu(popup.frame, previous: [], item: button.offsetBy(dx: 350, dy: 0), strip: strip))
        XCTAssertFalse(shadow.containsMenu(popup.frame.offsetBy(dx: 0, dy: 50), previous: [], item: button, strip: strip))
        XCTAssertTrue(popup.isCandidate(previous: [2], item: button, strip: strip))
        XCTAssertFalse(popup.isCandidate(previous: [4], item: button, strip: strip))
        XCTAssertFalse(popup.isCandidate(previous: [], item: button.offsetBy(dx: 350, dy: 0), strip: strip))
        XCTAssertTrue(popup.accepts(role: "AXWindow", subrole: "AXSystemDialog", attached: false))
        XCTAssertFalse(popup.accepts(role: "AXWindow", subrole: "AXStandardWindow", attached: false))
        let attached = MirrorPopupWindow(id: 5, layer: CGWindowLevelForKey(.statusWindow), frame: popup.frame)
        XCTAssertTrue(attached.accepts(role: "AXPopover", subrole: nil, attached: true))
        XCTAssertFalse(attached.accepts(role: "AXPopover", subrole: nil, attached: false))
        XCTAssertFalse(attached.accepts(role: "AXWindow", subrole: "AXSystemDialog", attached: false))
    }

    func testSystemPopoverKeepsControlsVisibleOnAnOffsetDisplay() throws {
        let area = CGRect(x: -1500, y: 120, width: 1480, height: 908)
        let anchor = MirrorAnchor(button: CGRect(x: -820, y: 577, width: 40, height: 38),
                                  panel: CGRect(x: -980, y: 480, width: 460, height: 220), area: area)
        let window = CGRect(x: -520, y: 115, width: 522, height: 1000)
        let controls = CGRect(x: -478, y: 129, width: 280, height: 535)
        let point = try XCTUnwrap(anchor.origin(window: window, controls: controls))
        let moved = controls.offsetBy(dx: point.x - window.minX, dy: point.y - window.minY)
        XCTAssertTrue(area.contains(moved))
        XCTAssertFalse(moved.intersects(anchor.panel))
        XCTAssertNil(anchor.origin(window: window, controls: window))
        XCTAssertNil(anchor.origin(window: window, controls: .null))
        // When a full-size panel leaves no space, keep the owner's original placement.
        let full = MirrorAnchor(button: anchor.button, panel: area, area: area)
        XCTAssertNil(full.origin(window: window, controls: controls))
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
        XCTAssertEqual(MirrorSource.target(before[0], in: refreshed)?.name, "70%")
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

    func testTemporarilyUnavailableOwnerKeepsOnlyMatchingSlotsWithoutAcceptingClicks() {
        let original = item("Music")
        let previous = [original, item("Removed", x: 45), item("Other", pid: 23, x: 90)]
        let waiting = MirrorSource.waitingItems(previous: previous, resolved: [],
                                               unanswered: [original.pid: [original.frame, previous[2].frame]])
        XCTAssertEqual(waiting, [original])
        let pending = MirrorSnapshot(items: waiting, images: [:], unconfirmed: [original.id])
        XCTAssertNil(pending.confirmedTarget(original))
        let refreshed = MirrorSnapshot(items: [original], images: [:])
        XCTAssertEqual(refreshed.confirmedTarget(original), original)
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
        guard case .row(let row) = try XCTUnwrap(plugin.panelItems.first).content else {
            return XCTFail("Expected a panel button")
        }
        row.action(.invokeAction(controlID: "execute"))
        grants.insert("accessibility")
        let action = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        XCTAssertTrue(plugin.actionShortcutSettingsConfiguration.actionIDs.contains(action.key.actionID))
        let invocation = ActionInvocation(reference: action, source: .globalShortcut, mode: .foreground)
        _ = try await plugin.beginAction(invocation).result()
        plugin.deactivate(reason: .disabled)
        row.action(.invokeAction(controlID: "execute"))
        XCTAssertEqual(requested, ["accessibility", "screen-recording"])
    }
}
