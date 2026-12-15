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
                        viewport: viewport, limit: viewport.width, menuWidth: 32)
        }
        let targets = MirrorLayout.targets(for: "A", in: visible, viewport: viewport, grid: grid)
        let original = try XCTUnwrap(targets.first)
        let end = try XCTUnwrap(targets.last)
        XCTAssertEqual(layout.sort, .name)
        XCTAssertEqual(original.gap, original.frames["A"])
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

    func testToolbarLeavesOtherRowsAvailableAndStaysClearWhenScrolling() {
        let layout = MirrorLayout()
        let widths: [CGFloat] = [110, 50, 110, 50]
        let menu: CGFloat = 62
        let width: CGFloat = 180
        for height: CGFloat in [200, 52] {
            let plan = layout.grid(widths: widths, viewport: nil, limit: width, menuWidth: menu, maxHeight: height)
            let frames = plan.frames(in: CGSize(width: width, height: height))
            let button = CGRect(x: width - menu, y: 0, width: menu, height: plan.rowHeight)
            XCTAssertFalse(frames.contains { $0.intersects(button) })
            if plan.height > height {
                XCTAssertTrue(frames.allSatisfy { $0.maxX <= button.minX })
            } else {
                XCTAssertTrue(frames.dropFirst().contains { $0.maxX > button.minX })
            }
        }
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
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: true, preferPress: true), .mouse)
        XCTAssertEqual(host.pressRoute(on: CGMainDisplayID(), right: false, preferPress: false), .mouse)
        XCTAssertEqual(item("Remote", pid: 1).pressRoute(on: CGMainDisplayID(), right: false, preferPress: true), .external)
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

    func testPopupCopyClipsScrolledControlsAndRejectsAmbiguousHits() throws {
        let window = MirrorPopupWindow(id: 7, layer: 101, frame: CGRect(x: -450, y: 32, width: 280, height: 539))
        let list = CGRect(x: -450, y: 72, width: 280, height: 290)
        let toggle = UUID()
        let footer = UUID()
        let map = MirrorPopupMap(window: window, controls: [
            .init(id: toggle, frame: CGRect(x: -436, y: 350, width: 36, height: 16), clip: list),
            .init(id: UUID(), frame: CGRect(x: -436, y: 470, width: 36, height: 16), clip: list),
            .init(id: footer, frame: CGRect(x: -450, y: 458, width: 280, height: 29), clip: nil),
            .init(id: UUID(), frame: CGRect(x: -212, y: 462, width: 32, height: 22), clip: nil)
        ])
        XCTAssertEqual(map.control(at: CGPoint(x: -419, y: 356)), toggle)
        XCTAssertNil(map.control(at: CGPoint(x: -419, y: 364)))
        XCTAssertEqual(map.control(at: CGPoint(x: -419, y: 478)), footer)
        XCTAssertNil(map.control(at: CGPoint(x: -195, y: 471)))
        let anchor = MirrorAnchor(button: CGRect(x: -522, y: 380, width: 40, height: 38),
                                  panel: CGRect(x: -940, y: 302, width: 470, height: 234),
                                  area: CGRect(x: -1440, y: 40, width: 1440, height: 810))
        let copy = try XCTUnwrap(map.placement(at: anchor))
        XCTAssertEqual(copy.size, window.frame.size)
        XCTAssertTrue(anchor.area.contains(copy))
        XCTAssertFalse(copy.intersects(window.frame))
        XCTAssertFalse(copy.intersects(anchor.panel))
    }

    func testLiveCopyAvoidsTheWholeCoverAndFallsBackWhenThereIsNoRoom() throws {
        let window = MirrorPopupWindow(id: 7, layer: 101, frame: CGRect(x: -450, y: 32, width: 280, height: 539))
        let map = MirrorPopupMap(window: window, controls: [])
        let cover = window.frame.insetBy(dx: -56, dy: -48)
        let panel = CGRect(x: -1250, y: 302, width: 490, height: 234)
        func anchor(left: CGFloat) -> MirrorAnchor {
            MirrorAnchor(button: CGRect(x: -830, y: 380, width: 40, height: 38), panel: panel,
                         area: CGRect(x: left, y: 40, width: -left, height: 810))
        }
        let wide = anchor(left: -1650)
        let uncovered = try XCTUnwrap(map.placement(at: wide))
        XCTAssertFalse(uncovered.intersects(window.frame))
        XCTAssertTrue(uncovered.intersects(cover))
        let copy = try XCTUnwrap(map.placement(at: wide, avoiding: cover))
        XCTAssertTrue(wide.area.contains(copy))
        XCTAssertFalse(copy.intersects(cover))
        XCTAssertNil(map.placement(at: anchor(left: -1440), avoiding: cover))
    }

    func testTemporaryCoverStaysBelowTheMenuBarAndRejectsUnrelatedWindows() throws {
        let display = CGRect(x: -1500, y: 100, width: 1500, height: 1000)
        let strip = CGRect(x: -1500, y: 100, width: 1500, height: 30)
        let button = CGRect(x: -114, y: 100, width: 33, height: 30)
        func hint(_ frame: CGRect, level: CGWindowLevelKey = .popUpMenuWindow) -> MirrorPopupHint? {
            let window = MirrorPopupWindow(id: 1, layer: CGWindowLevelForKey(level), frame: frame)
            return MirrorPopupHint(window: window, button: button, strip: strip, display: display)
        }
        let frame = CGRect(x: -288, y: 131, width: 280, height: 530)
        let region = try XCTUnwrap(hint(frame)?.region)
        XCTAssertTrue(display.contains(region))
        XCTAssertTrue(region.contains(frame))
        XCTAssertFalse(region.intersects(strip))
        XCTAssertNil(hint(frame, level: .normalWindow))
        XCTAssertNil(hint(frame.offsetBy(dx: -600, dy: 0)))
        XCTAssertNil(hint(frame.offsetBy(dx: 0, dy: 130)))
        XCTAssertNil(hint(display))
    }

    func testOnlyNewAnchoredTransientSurfacesQualifyForMovement() {
        let button = CGRect(x: 180, y: 3, width: 26, height: 24)
        let strip = CGRect(x: 0, y: 0, width: 1400, height: 30)
        let popup = MirrorPopupWindow(id: 4, layer: CGWindowLevelForKey(.popUpMenuWindow),
                                      frame: CGRect(x: 180, y: 32, width: 280, height: 350))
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
