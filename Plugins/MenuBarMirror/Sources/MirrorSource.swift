import AppKit
import ApplicationServices
import ScreenCaptureKit

struct MirrorDisplay: Equatable, Sendable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let strip: CGRect
    let scale: CGFloat
}

extension MirrorDisplay {
    @MainActor init?(_ screen: NSScreen) {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        id = number.uint32Value
        bounds = CGDisplayBounds(id)
        scale = screen.backingScaleFactor
        // The status item thickness can be 22 pt even on a 30 pt menu bar.
        let reserved = screen.frame.maxY - screen.visibleFrame.maxY
        let height = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top, reserved)
        strip = CGRect(origin: bounds.origin, size: CGSize(width: bounds.width, height: height))
    }

    func backdropConfiguration(_ region: CGRect) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.sourceRect = region.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        config.width = Int(region.width * scale)
        config.height = Int(region.height * scale)
        config.showsCursor = false
        return config
    }

    func contains(_ frame: CGRect) -> Bool {
        frame.width >= 2 && frame.width < strip.width * 0.8 && frame.height >= 6
            && frame.height <= strip.height + 3 && strip.insetBy(dx: -1, dy: -2).contains(frame)
    }
}

struct MirrorSnapshot: Sendable {
    var items: [MirrorItem]
    let images: [String: MirrorIcon]
    var blended = false
    var unconfirmed: Set<String> = []

    func confirmedTarget(_ item: MirrorItem) -> MirrorItem? {
        guard !unconfirmed.contains(item.id) else { return nil }
        return MirrorSource.target(item, in: items)
    }
}

extension AXUIElement {
    func attribute(_ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &result) == .success else { return nil }
        return result
    }

    var children: [AXUIElement] { attribute(kAXChildrenAttribute) as? [AXUIElement] ?? [] }

    var process: pid_t? {
        var value: pid_t = 0
        return AXUIElementGetPid(self, &value) == .success && value > 0 ? value : nil
    }

    var bounds: CGRect? {
        func read<T>(_ key: String, _ type: AXValueType, into value: inout T) -> Bool {
            guard let raw = attribute(key), CFGetTypeID(raw) == AXValueGetTypeID() else { return false }
            return withUnsafeMutablePointer(to: &value) { AXValueGetValue(raw as! AXValue, type, $0) }
        }
        var frame = CGRect.zero
        if read("AXFrame", .cgRect, into: &frame) { return frame }
        guard read(kAXPositionAttribute, .cgPoint, into: &frame.origin),
              read(kAXSizeAttribute, .cgSize, into: &frame.size) else { return nil }
        return frame
    }

    var extras: AXUIElement? {
        guard let raw = attribute(kAXExtrasMenuBarAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }
}

/// Coordinates menu bar reads away from AppKit. All coordinates here use Quartz display space.
actor MirrorSource {
    private struct Candidate {
        let frame: CGRect
        let element: AXUIElement
        let owner: pid_t
    }

    var menuSession: MenuSession?
    private var filter: SCContentFilter?
    private var filteredDisplay: MirrorDisplay?

    func application(_ pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.12)
        return element
    }

    private func candidates(_ display: MirrorDisplay) -> [Candidate] {
        // macOS 27 composites the extras into one window per display. Its children
        // can be wrappers around an element from the owning application.
        if #available(macOS 27, *),
           let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
            .first?.processIdentifier,
           let windows = application(pid).attribute(kAXWindowsAttribute) as? [AXUIElement] {
            var result: [Candidate] = []
            for window in windows {
                guard !Task.isCancelled else { return [] }
                AXUIElementSetMessagingTimeout(window, 0.12)
                guard let bar = window.bounds, bar.intersects(display.strip) else { continue }
                let children = window.children
                // Collapsed extras keep their original widths at the overflow button.
                for child in children { AXUIElementSetMessagingTimeout(child, 0.12) }
                let overflow = children.first {
                    $0.attribute(kAXIdentifierAttribute) as? String == "menu-bar-overflow-indicator"
                }
                let overflowFrame = overflow?.bounds
                for child in children {
                    guard !Task.isCancelled else { return [] }
                    guard let rect = child.bounds, display.contains(rect) else { continue }
                    if let overflow, let overflowFrame, !CFEqual(child, overflow),
                       rect.intersects(overflowFrame) { continue }
                    var source = child
                    for _ in 0..<4 where source.process == pid {
                        guard source.attribute(kAXRoleAttribute) as? String == kAXGroupRole else { break }
                        guard let next = source.children.first else { break }
                        source = next
                    }
                    result.append(Candidate(frame: rect, element: source, owner: source.process ?? pid))
                }
            }
            return result
        }

        // Older systems expose their items through each app's extras menu.
        var result: [Candidate] = []
        for app in NSWorkspace.shared.runningApplications {
            if Task.isCancelled { return [] }
            let pid = app.processIdentifier
            guard let extras = application(pid).extras else { continue }
            for child in extras.children {
                AXUIElementSetMessagingTimeout(child, 0.12)
                guard let rect = child.bounds, display.contains(rect) else { continue }
                result.append(Candidate(frame: rect, element: child, owner: pid))
            }
        }
        return result
    }

    struct Metadata: Sendable {
        let key: String
        let pid: pid_t
        let name: String
        let frame: CGRect
    }

    // AXUIElement is not Sendable. Each batch owns the elements of one
    // process for a single scan. Only its one reader touches those handles.
    private struct OwnerBatch: @unchecked Sendable {
        let pid: pid_t
        let elements: [Candidate]

        func read(retryTimeout: Bool = false) -> [Metadata] {
            let app = NSRunningApplication(processIdentifier: pid)
            let owner = app?.bundleIdentifier ?? "pid-\(pid)"
            let keys = [kAXIdentifierAttribute, kAXDescriptionAttribute] as CFArray
            var result: [Metadata] = []
            var canRetry = retryTimeout
            for candidate in elements {
                guard !Task.isCancelled else { return [] }
                let element = candidate.element
                AXUIElementSetMessagingTimeout(element, 0.12)
                var values: CFArray?
                var error = AXUIElementCopyMultipleAttributeValues(element, keys, [], &values)
                // The first connection can outlast one timeout while an app
                // is busy. Allow one extra read per owner only for display.
                if error == .cannotComplete, canRetry, !Task.isCancelled {
                    canRetry = false
                    values = nil
                    error = AXUIElementCopyMultipleAttributeValues(element, keys, [], &values)
                }
                // If an app is hung, retry it next refresh. A partial set
                // could give another one of its unnamed items the wrong ID.
                guard error != .cannotComplete else { return [] }
                let identifier: String
                let description: String?
                if error == .success, let fields = values as? [Any], fields.count == 2 {
                    identifier = fields[0] as? String ?? ""
                    description = fields[1] as? String
                } else {
                    identifier = element.attribute(kAXIdentifierAttribute) as? String ?? ""
                    description = element.attribute(kAXDescriptionAttribute) as? String
                }
                let name = [description, app?.localizedName, identifier]
                    .compactMap { $0 }.first { !$0.isEmpty } ?? owner
                result.append(Metadata(key: "\(owner)/\(identifier)", pid: pid, name: name, frame: candidate.frame))
            }
            return result
        }
    }

    private static func batches(_ candidates: [Candidate]) -> [OwnerBatch] {
        // Remove duplicate frames before parallel reads so the winner is deterministic.
        var unique: [Candidate] = []
        for candidate in candidates where !unique.contains(where: { $0.frame == candidate.frame }) {
            unique.append(candidate)
        }
        return Dictionary(grouping: unique, by: \.owner).map { OwnerBatch(pid: $0.key, elements: $0.value) }
    }

    // Always assign duplicate suffixes in menu bar order, independent of
    // reply order. Never persist a changing title or measurement as an ID.
    static func ordered(_ metadata: [Metadata]) -> [MirrorItem] {
        var counts: [String: Int] = [:]
        var items: [MirrorItem] = []
        let sorted = metadata.sorted {
            if $0.frame.minX != $1.frame.minX { return $0.frame.minX < $1.frame.minX }
            if $0.frame.minY != $1.frame.minY { return $0.frame.minY < $1.frame.minY }
            if $0.frame.width != $1.frame.width { return $0.frame.width < $1.frame.width }
            return $0.frame.height < $1.frame.height
        }
        for entry in sorted {
            let index = counts[entry.key, default: 0]
            counts[entry.key] = index + 1
            items.append(MirrorItem(id: "\(entry.key)/\(index)", pid: entry.pid, name: entry.name, frame: entry.frame))
        }
        return items
    }

    private static func resolve(_ batches: [OwnerBatch]) async -> [MirrorItem] {
        await withTaskGroup(of: [Metadata].self) { group in
            var metadata: [Metadata] = []
            let concurrency = 6
            for (index, batch) in batches.enumerated() {
                if index >= concurrency, let next = await group.next() { metadata += next }
                guard !Task.isCancelled else { return [] }
                group.addTask { batch.read(retryTimeout: true) }
            }
            for await next in group { metadata += next }
            return ordered(metadata)
        }
    }

    private func discover(_ display: MirrorDisplay) -> [MirrorItem] {
        Self.ordered(Self.batches(candidates(display)).flatMap { $0.read() })
    }

    private func screenshotSelectionCovers(_ display: MirrorDisplay) -> Bool {
        // Both macOS screenshot shortcuts put a selection window over the menu bar.
        // Check only when item hit testing fails. A hidden bar still clears the panel.
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.contains { window in
            guard window[kCGWindowOwnerName as String] as? String == "screencapture",
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer > CGWindowLevelForKey(.popUpMenuWindow),
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return frame.contains(display.strip)
        }
    }

    // An AX timeout is not a removal. Reuse only the slot of an unchanged
    // candidate and crop it from this frame. Its old identity cannot route input.
    static func waitingItems(previous: [MirrorItem], resolved: [MirrorItem],
                             unanswered: [pid_t: [CGRect]]) -> [MirrorItem] {
        guard !unanswered.isEmpty else { return [] }
        let taken = Set(resolved.map(\.id))
        return previous.filter {
            !taken.contains($0.id) && unanswered[$0.pid]?.contains($0.frame) == true
        }
    }

    func snapshot(for display: MirrorDisplay, blendIcons: Bool = false,
                  previous: [MirrorItem] = []) async throws -> MirrorSnapshot {
        try Task.checkCancellation()
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              CGDisplayBounds(display.id) == display.bounds else { throw Failure.unavailable }
        let candidates = candidates(display)
        try Task.checkCancellation()
        // A hidden bar can retain stale AX frames. Do not mirror application content behind it.
        guard candidates.reversed().contains(where: { hitMatches($0.frame, owner: $0.owner, on: display) }) else {
            if screenshotSelectionCovers(display) { throw Failure.screenshotSelection }
            return MirrorSnapshot(items: [], images: [:])
        }
        // Screen capture and the first AX handshake with each owner are
        // independent once the visible strip has been verified.
        let batches = Self.batches(candidates)
        async let resolved = Self.resolve(batches)
        let region = candidates.reduce(CGRect.null) { $0.union($1.frame) }.integral.intersection(display.bounds)
        guard !region.isEmpty else { throw Failure.unavailable }
        if filteredDisplay != display || filter == nil {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            guard let target = content.displays.first(where: { $0.displayID == display.id }) else {
                throw Failure.unavailable
            }
            filter = SCContentFilter(display: target, excludingWindows: [])
            if #available(macOS 14.2, *) { filter?.includeMenuBar = true }
            filteredDisplay = display
        }
        guard let filter else { throw Failure.unavailable }
        let config = SCStreamConfiguration()
        config.sourceRect = region.offsetBy(dx: -display.bounds.minX, dy: -display.bounds.minY)
        config.width = Int(region.width * display.scale)
        config.height = Int(region.height * display.scale)
        config.showsCursor = false
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            self.filter = nil
            throw error
        }
        try Task.checkCancellation()
        guard CGDisplayBounds(display.id) == display.bounds, AXIsProcessTrusted(),
              CGPreflightScreenCaptureAccess() else { throw Failure.unavailable }
        var items = await resolved
        try Task.checkCancellation()
        let owners = Set(items.map(\.pid))
        let unanswered = Dictionary(uniqueKeysWithValues: batches.compactMap { batch in
            owners.contains(batch.pid) ? nil : (batch.pid, batch.elements.map(\.frame))
        })
        let waiting = Self.waitingItems(previous: previous, resolved: items, unanswered: unanswered)
        if !waiting.isEmpty {
            items += waiting
            items.sort { $0.frame.minX < $1.frame.minX }
        }
        let transform = CGAffineTransform(scaleX: CGFloat(image.width) / region.width,
                                          y: CGFloat(image.height) / region.height)
        let crops = await withTaskGroup(of: (String, MirrorIcon).self) { group in
            var result: [String: MirrorIcon] = [:]
            for item in items {
                guard !Task.isCancelled else { break }
                let local = item.frame.offsetBy(dx: -region.minX, dy: -region.minY)
                guard let crop = image.cropping(to: local.applying(transform).integral) else { continue }
                if blendIcons {
                    group.addTask {
                        let icon = MirrorIcon.blended(crop, activity: item.isActivity) ?? MirrorIcon(image: crop)
                        return (item.id, icon)
                    }
                } else {
                    result[item.id] = MirrorIcon(image: crop)
                }
            }
            for await (id, icon) in group { result[id] = icon }
            return result
        }
        try Task.checkCancellation()
        return MirrorSnapshot(items: items.filter { crops[$0.id] != nil }, images: crops,
                              blended: blendIcons, unconfirmed: Set(waiting.map(\.id)))
    }

    func backdrop(for hint: MirrorPopupHint, item: MirrorItem, on display: MirrorDisplay) async -> CGImage? {
        guard let filter, filteredDisplay == display,
              validatedTarget(item, on: display) != nil, popupHint(for: item, on: display) == hint else { return nil }
        return await captureBackdrop(hint, on: display, filter: filter)
    }

    func captureBackdrop(_ hint: MirrorPopupHint, on display: MirrorDisplay, filter: SCContentFilter) async -> CGImage? {
        let config = display.backdropConfiguration(hint.region)
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    enum Failure: Error { case unavailable, screenshotSelection }

    static func target(_ requested: MirrorItem, in live: [MirrorItem]) -> MirrorItem? {
        live.first { $0.id == requested.id && $0.pid == requested.pid && $0.frame == requested.frame }
    }

    private func hitMatches(_ bounds: CGRect, owner: pid_t, on display: MirrorDisplay,
                            forClick: Bool = false) -> Bool {
        let point = CGPoint(x: bounds.midX, y: bounds.midY)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit, let pid = hit.process,
              pid == owner || NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.MenuBarAgent",
              let frame = hit.bounds,
              !Task.isCancelled else { return false }
        if display.contains(frame), frame.contains(point), bounds.insetBy(dx: -2, dy: -2).contains(frame) {
            return true
        }
        // Only a direct item hit may establish that the bar is visible for capture.
        guard #available(macOS 27, *), forClick, pid == owner else { return false }
        switch hit.attribute(kAXRoleAttribute) as? String {
        case kAXMenuBarRole:
            // On another display the remote extra can hit its owner's main-screen menu bar.
            // The item itself must still be visible in the live MenuBarAgent window.
            let main = CGDisplayBounds(CGMainDisplayID())
            guard display.id != CGMainDisplayID(), frame.origin == main.origin, frame.width == main.width,
                  let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first,
                  let windows = application(agent.processIdentifier).attribute(kAXWindowsAttribute) as? [AXUIElement]
            else { return false }
            return windows.contains { window in
                guard window.bounds?.contains(point) == true else { return false }
                return window.children.contains { $0.bounds == bounds && $0.children.first?.process == pid }
            }
        case kAXWindowRole:
            // Live activities can hit their containing bar rather than the activity itself.
            guard frame.contains(point), NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.MenuBarAgent"
            else { return false }
            return hit.children.contains { child in
                child.bounds == bounds && child.attribute(kAXSubroleAttribute) as? String == "AXLiveActivity"
            }
        default:
            return false
        }
    }

    func validatedTarget(_ item: MirrorItem, on display: MirrorDisplay) -> MirrorItem? {
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(), !Task.isCancelled,
              CGDisplayBounds(display.id) == display.bounds,
              let live = Self.target(item, in: discover(display)),
              hitMatches(live.frame, owner: live.pid, on: display, forClick: true), !Task.isCancelled,
              AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { return nil }
        return live
    }

    func click(_ item: MirrorItem, on display: MirrorDisplay, right: Bool, modifiers: CGEventFlags,
               preferPress: Bool, anchor: MirrorAnchor?) async -> (posted: Bool, popup: Presentation?) {
        guard let live = validatedTarget(item, on: display) else { return (false, nil) }
        let point = CGPoint(x: live.frame.midX, y: live.frame.midY)
        // For a custom popover, ask the owning item to open it without moving the pointer.
        // Only a definite lack of support permits a second, coordinate-based attempt.
        let route = live.pressRoute(on: display.id, right: right, preferPress: preferPress)
        guard route != .mainActor else { return (false, nil) }
        if route == .external {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
               let hit, hit.process == live.pid, hit.attribute(kAXRoleAttribute) as? String == kAXMenuBarItemRole,
               let frame = hit.bounds, frame.contains(point), live.frame.insetBy(dx: -2, dy: -2).contains(frame),
               hit.canPress {
                guard !Task.isCancelled, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { return (false, nil) }
                let watch = anchor == nil ? nil : popupWatch(for: live, hit: hit)
                guard !Task.isCancelled else { return (false, nil) }
                AXUIElementSetMessagingTimeout(hit, 0.6)
                switch AXUIElementPerformAction(hit, kAXPressAction as CFString) {
                case .success:
                    guard let watch, let anchor else { return (true, nil) }
                    let popup = await positionPopup(watch, hit: hit, item: live, display: display, anchor: anchor)
                    return (true, popup)
                case .actionUnsupported, .notImplemented: break
                default: return (false, nil)
                }
            }
        }
        guard !Task.isCancelled, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { return (false, nil) }
        let button: CGMouseButton = right ? .right : .left
        guard let down = CGEvent(mouseEventSource: nil, mouseType: right ? .rightMouseDown : .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: nil, mouseType: right ? .rightMouseUp : .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: button) else { return (false, nil) }
        for event in [down, up] {
            event.flags = modifiers.intersection([.maskAlternate, .maskControl, .maskShift, .maskCommand])
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
        return (true, nil)
    }
}
