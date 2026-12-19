import AppKit
import ApplicationServices
import ScreenCaptureKit

struct MirrorWindow: Sendable {
    let frame: CGRect
    let layer: CGWindowLevel
    let owner: pid_t

    // Core Graphics returns windows front to back in the same coordinates as AX.
    static func onScreen() -> [Self] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.compactMap { info in
            guard let owner = info[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = info[kCGWindowLayer as String] as? CGWindowLevel,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  (info[kCGWindowAlpha as String] as? CGFloat) != 0 else { return nil }
            return Self(frame: frame, layer: layer, owner: owner)
        }
    }
}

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

    // Revealing an auto-hidden bar doesn't change visibleFrame. Measure the
    // full-width bar again at scan and click time, including after a reveal.
    func resolvingBar(in windows: [MirrorWindow]) -> Self {
        let bar = windows.first {
            $0.layer == CGWindowLevelForKey(.mainMenuWindow) && $0.frame.origin == bounds.origin
                && $0.frame.width == bounds.width && (16...64).contains($0.frame.height)
        }
        // Without a visible window, allow a large non-notched bar to reappear.
        // Geometry alone never authorizes capture or input.
        var region = strip
        region.size.height = max(strip.height, bar?.frame.height ?? 32)
        return Self(id: id, bounds: bounds, strip: region, scale: scale)
    }

    func includesMenuWindow(layer: some BinaryInteger, frame: CGRect) -> Bool {
        (layer == CGWindowLevelForKey(.mainMenuWindow) || layer == CGWindowLevelForKey(.statusWindow))
            && frame.intersects(strip) && strip.insetBy(dx: -1, dy: -2).contains(frame)
    }

    func contains(_ frame: CGRect) -> Bool {
        frame.width >= 2 && frame.width < strip.width * 0.8 && frame.height >= 6
            && frame.height <= strip.height + 3 && strip.insetBy(dx: -1, dy: -2).contains(frame)
    }

    // macOS can return the menu bar of the active display for a status item
    // on any other display, including the primary one.
    func matchesMenuBarProxy(_ frame: CGRect, from other: MirrorDisplay) -> Bool {
        other.id != id && frame.origin == other.bounds.origin && frame.width == other.bounds.width
            && frame.height >= 6 && frame.height <= other.strip.height + 3
    }
}

struct MirrorSnapshot: Sendable {
    var items: [MirrorItem]
    var images: [String: MirrorIcon]
    var blended = false
    var barHidden = false
    var unconfirmed: Set<String> = []

    // A menu animation can spoil the edge sample for one frame. Reuse only
    // a matching live image, never a preview or an already borrowed image.
    mutating func smoothBlendFailures(after previous: MirrorSnapshot) {
        guard blended, previous.blended else { return }
        for item in items where images[item.id]?.blendFailed == true {
            guard !unconfirmed.contains(item.id), previous.confirmedTarget(item)?.name == item.name,
                  var clean = previous.images[item.id], !clean.blendFailed else { continue }
            clean.blendFailed = true
            images[item.id] = clean
        }
    }

    func preview() -> Self {
        var copy = self
        for index in copy.items.indices { copy.items[index].element = nil }
        return copy
    }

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

// An immutable AX reference, never retained in a closed preview. Equality
// compares the system identity without asking the app for any attributes.
// Attribute reads belong to the owner batch (MainActor for local elements).
struct MirrorElement: @unchecked Sendable, Equatable {
    let value: AXUIElement

    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.value, rhs.value) }

    fileprivate static func at(_ point: CGPoint, in root: AXUIElement) -> Self? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success,
              let hit else { return nil }
        return Self(value: hit)
    }
}

/// Coordinates menu bar reads away from AppKit. All coordinates here use Quartz display space.
actor MirrorSource {
    private struct Candidate: Sendable {
        let frame: CGRect
        let element: MirrorElement
        let owner: pid_t
    }

    private var filter: SCContentFilter?
    private var filteredDisplay: MirrorDisplay?

    // A local hit can invoke AppKit inline. Limit the main-actor lookup to
    // our own application. Composited bars and foreign windows require a
    // system hit on this actor; setting its timeout would affect all of MacTools.
    private func withHit<T: Sendable>(at point: CGPoint, windows: [MirrorWindow],
                                      _ use: @Sendable (MirrorElement?) -> T) async -> T {
        guard !Task.isCancelled, let front = windows.first(where: { $0.frame.contains(point) }) else {
            return use(nil)
        }
        if front.owner == getpid() {
            return await MainActor.run {
                use(MirrorElement.at(point, in: AXUIElementCreateApplication(getpid())))
            }
        }
        return use(MirrorElement.at(point, in: AXUIElementCreateSystemWide()))
    }

    func application(_ pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.12)
        return element
    }

    private func candidates(_ display: MirrorDisplay) async -> [Candidate] {
        // macOS 27 composites the extras into one window per display. Its children
        // can be wrappers around an element from the owning application.
        if #available(macOS 27, *),
           let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
            .first?.processIdentifier,
           let windows = application(pid).attribute(kAXWindowsAttribute) as? [AXUIElement] {
            var bars: [[Candidate]] = []
            for window in windows {
                var result: [Candidate] = []
                guard !Task.isCancelled else { return [] }
                AXUIElementSetMessagingTimeout(window, 0.12)
                guard let bar = window.bounds, bar.intersects(display.strip) else { continue }
                let children = window.children
                // Direct local children (as opposed to agent wrappers) also
                // dispatch AppKit getters inline on the querying thread.
                // Collapsed extras keep their original widths at the overflow button.
                for child in children { AXUIElementSetMessagingTimeout(child, 0.12) }
                let overflow = children.first { child in
                    child.process == pid &&
                        child.attribute(kAXIdentifierAttribute) as? String == "menu-bar-overflow-indicator"
                }
                let overflowFrame = overflow?.bounds
                for child in children {
                    guard !Task.isCancelled else { return [] }
                    let reference = MirrorElement(value: child)
                    let bounds = child.process == getpid()
                        ? await MainActor.run { reference.value.bounds } : child.bounds
                    guard let rect = bounds, display.contains(rect) else { continue }
                    if let overflow, let overflowFrame, !CFEqual(child, overflow),
                       rect.intersects(overflowFrame) { continue }
                    var source = child
                    for _ in 0..<4 where source.process == pid {
                        guard source.attribute(kAXRoleAttribute) as? String == kAXGroupRole else { break }
                        guard let next = source.children.first else { break }
                        source = next
                    }
                    guard let owner = source.process else { continue }
                    result.append(Candidate(frame: rect, element: MirrorElement(value: source), owner: owner))
                }
                if !result.isEmpty { bars.append(result) }
            }
            guard bars.count > 1 else { return bars.first ?? [] }
            // In a full-screen Space, MenuBarAgent can keep both the desktop
            // and the revealed bar. Only trust differing slots that hit a live item.
            let visibleWindows = MirrorWindow.onScreen()
            var active: [Candidate] = []
            for bar in bars {
                for candidate in bar {
                    let frame = candidate.frame, owner = candidate.owner
                    let shared = bars.allSatisfy { group in
                        group.contains { $0.frame == frame && $0.owner == owner }
                    }
                    if shared {
                        active.append(candidate)
                    } else if await matchingHit(frame, owner: owner, on: display,
                                                forClick: true, windows: visibleWindows) != nil {
                        active.append(candidate)
                    }
                }
            }
            return active
        }

        // Older systems expose their items through each app's extras menu.
        var result: [Candidate] = []
        for app in NSWorkspace.shared.runningApplications {
            if Task.isCancelled { return [] }
            let pid = app.processIdentifier
            if pid == getpid() {
                result += await MainActor.run { Self.extras(pid, on: display) }
            } else {
                result += Self.extras(pid, on: display)
            }
        }
        return result
    }

    private static func extras(_ pid: pid_t, on display: MirrorDisplay) -> [Candidate] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard let extras = app.extras else { return [] }
        return extras.children.compactMap { child in
            guard child.process == pid else { return nil }
            AXUIElementSetMessagingTimeout(child, 0.12)
            guard let rect = child.bounds, display.contains(rect) else { return nil }
            return Candidate(frame: rect, element: MirrorElement(value: child), owner: pid)
        }
    }

    struct Metadata: Sendable {
        let key: String
        let pid: pid_t
        let name: String
        let frame: CGRect
        var appName: String?
        var element: MirrorElement?
        var ownerExtraCount: Int?
    }

    // MenuBarAgent includes status-only indicators such as the screen recording
    // dot. A successful read can explicitly report no role and no identifier.
    static func isSystemIndicator(owner: String, identifier: Any, role: Any) -> Bool {
        func hasNoValue(_ field: Any) -> Bool {
            guard CFGetTypeID(field as CFTypeRef) == AXValueGetTypeID() else { return false }
            let value = field as! AXValue
            var error = AXError.success
            return AXValueGetType(value) == .axError && AXValueGetValue(value, .axError, &error) && error == .noValue
        }
        return owner == "com.apple.MenuBarAgent" && hasNoValue(role) && hasNoValue(identifier)
    }

    // AXUIElement is not Sendable. Each batch owns the elements of one
    // process for a single scan. Only its one reader touches those handles.
    private struct OwnerBatch: Sendable {
        let pid: pid_t
        let elements: [Candidate]

        func read(retryTimeout: Bool) async -> [Metadata] {
            if pid == getpid() {
                return await MainActor.run { readAttributes(retryTimeout: false) }
            }
            return readAttributes(retryTimeout: retryTimeout)
        }

        private func readAttributes(retryTimeout: Bool) -> [Metadata] {
            let app = NSRunningApplication(processIdentifier: pid)
            let owner = app?.bundleIdentifier ?? "pid-\(pid)"
            let keys = [kAXIdentifierAttribute, kAXDescriptionAttribute, kAXRoleAttribute] as CFArray
            // MenuBarAgent can expose an AXButton where the system hit test
            // returns a separate AXMenuBarItem. Resolve the latter while
            // scanning so a later same-owner replacement cannot pass as it.
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.12)
            let extras = application.extras
            if let extras { AXUIElementSetMessagingTimeout(extras, 0.12) }
            let children = extras?.children.filter { $0.process == pid } ?? []
            let slots: [(AXUIElement, CGRect)] = children.compactMap { child in
                AXUIElementSetMessagingTimeout(child, 0.12)
                guard let frame = child.bounds else { return nil }
                return (child, frame)
            }
            var result: [Metadata] = []
            var canRetry = retryTimeout
            for candidate in elements {
                guard !Task.isCancelled else { return [] }
                let element = candidate.element.value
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
                guard error == .success, let fields = values as? [Any], fields.count == 3 else { return [] }
                guard let role = fields[2] as? String else {
                    if MirrorSource.isSystemIndicator(owner: owner, identifier: fields[0], role: fields[2]) {
                        continue
                    }
                    return []
                }
                let identifier = fields[0] as? String ?? ""
                let description = fields[1] as? String
                var identity: MirrorElement? = candidate.element
                if role == kAXButtonRole, let frame = element.bounds {
                    let matches = slots.filter { $0.1 == frame }
                    if matches.count == 1, let match = matches.first {
                        identity = MirrorElement(value: match.0)
                    }
                } else if role == kAXApplicationRole {
                    // An application proxy can represent several different slots.
                    // Never compare two such proxies as if they were the same control.
                    if elements.count == 1, children.count == 1, let only = children.first {
                        identity = MirrorElement(value: only)
                    } else {
                        let matches = slots.filter { MirrorItem.matchesSlot(candidate.frame, control: $0.1) }
                        if slots.count == children.count, matches.count == 1, let match = matches.first {
                            identity = MirrorElement(value: match.0)
                        } else {
                            identity = nil
                        }
                    }
                }
                // An inactive display may expose the application instead of its
                // status item. Keep the resolved item's label across display changes.
                let statusDescription = role == kAXApplicationRole
                    ? identity?.value.attribute(kAXDescriptionAttribute) as? String : nil
                let name = [statusDescription, description, app?.localizedName, identifier]
                    .compactMap { $0 }.first { !$0.isEmpty } ?? owner
                result.append(Metadata(key: "\(owner)/\(identifier)", pid: pid, name: name,
                                       frame: candidate.frame, appName: app?.localizedName, element: identity,
                                       ownerExtraCount: children.count))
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
        let perOwner = Dictionary(grouping: sorted, by: \.pid)
        for entry in sorted {
            let index = counts[entry.key, default: 0]
            counts[entry.key] = index + 1
            let siblings = perOwner[entry.pid] ?? []
            let anonymous = entry.key.hasSuffix("/")
            let ambiguous = anonymous
                ? siblings.count != 1 || entry.ownerExtraCount != 1
                : siblings.count(where: { $0.key == entry.key }) > 1
            // A shared handle cannot disambiguate even a freshly selected slot.
            let identity = entry.element.flatMap { element in
                siblings.count(where: { $0.element == element }) == 1 ? element : nil
            }
            items.append(MirrorItem(id: "\(entry.key)/\(index)", pid: entry.pid, name: entry.name,
                                    frame: entry.frame, appName: entry.appName,
                                    requiresLiveElement: ambiguous || identity == nil, element: identity,
                                    anonymousHint: anonymous ? identity.map { CFHash($0.value) } : nil))
        }
        return items
    }

    private static func resolve(_ batches: [OwnerBatch], retry: Bool = true) async -> [MirrorItem] {
        await withTaskGroup(of: [Metadata].self) { group in
            var metadata: [Metadata] = []
            let concurrency = 6
            for (index, batch) in batches.enumerated() {
                if index >= concurrency, let next = await group.next() { metadata += next }
                guard !Task.isCancelled else { return [] }
                group.addTask { await batch.read(retryTimeout: retry) }
            }
            for await next in group { metadata += next }
            return ordered(metadata)
        }
    }

    private func discover(_ display: MirrorDisplay) async -> [MirrorItem] {
        await Self.resolve(Self.batches(await candidates(display)), retry: false)
    }

    private func screenshotSelectionCovers(_ display: MirrorDisplay) -> Bool {
        // Both macOS screenshot shortcuts put a selection window over the menu bar.
        // Check only when item hit testing fails. Keep screenshot selection distinct from auto-hide.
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
        let display = display.resolvingBar(in: MirrorWindow.onScreen())
        if filteredDisplay != display || filter == nil {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            guard let target = content.displays.first(where: { $0.displayID == display.id }) else {
                throw Failure.unavailable
            }
            // An inclusion filter cannot fall through to an arbitrary desktop
            // window when the menu bar retracts during an asynchronous capture.
            if #available(macOS 14.2, *) {
                let isolated = SCContentFilter(display: target, including: [])
                isolated.includeMenuBar = true
                filter = isolated
            } else {
                // Before includeMenuBar, select only menu/status windows in the strip.
                let windows = content.windows.filter {
                    display.includesMenuWindow(layer: $0.windowLayer, frame: $0.frame)
                }
                guard !windows.isEmpty else { throw Failure.unavailable }
                filter = SCContentFilter(display: target, including: windows)
            }
            // A fixed inclusion list becomes obsolete when a status window is recreated.
            if #available(macOS 14.2, *) { filteredDisplay = display }
        }
        guard let filter else { throw Failure.unavailable }
        let candidates = await candidates(display)
        try Task.checkCancellation()
        // A hidden bar can retain stale AX frames. Do not mirror application content behind it.
        guard await barVisible(candidates, on: display) else {
            if screenshotSelectionCovers(display) { throw Failure.screenshotSelection }
            return MirrorSnapshot(items: [], images: [:], blended: blendIcons, barHidden: true)
        }
        // Screen capture and the first AX handshake with each owner are
        // independent once the visible strip has been verified.
        let batches = Self.batches(candidates)
        async let resolved = Self.resolve(batches)
        let region = candidates.reduce(CGRect.null) { $0.union($1.frame) }.integral.intersection(display.bounds)
        guard !region.isEmpty else { throw Failure.unavailable }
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
        let current = await self.candidates(display)
        guard candidates.elementsEqual(current, by: {
            $0.owner == $1.owner && $0.frame == $1.frame && $0.element == $1.element
        }), await barVisible(current, on: display), !screenshotSelectionCovers(display) else {
            throw Failure.unstable
        }
        var items = await resolved
        guard Self.canDeliver(on: display), !items.isEmpty else { throw Failure.unavailable }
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
        // Keep the accessibility frames unchanged for clicks, ordering and layout.
        // Include dividers even when their owner did not answer the metadata query.
        let narrowEdges = candidates.compactMap { $0.frame.width < $0.frame.height ? $0.frame.maxX : nil }
        let crops = await withTaskGroup(of: (String, MirrorIcon).self) { group in
            var result: [String: MirrorIcon] = [:]
            for item in items {
                guard !Task.isCancelled else { break }
                let local = item.frame.offsetBy(dx: -region.minX, dy: -region.minY)
                let adjacent = narrowEdges.contains { abs($0 - item.frame.minX) * transform.a <= 1 }
                guard let crop = MirrorIcon.crop(local.applying(transform).integral, from: image,
                                                 afterNarrowItem: adjacent) else { continue }
                if blendIcons {
                    group.addTask {
                        let icon = MirrorIcon.blended(crop, activity: item.isActivity)
                            ?? MirrorIcon(image: crop, blendFailed: true)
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
        guard !crops.isEmpty else { throw Failure.unavailable }
        return MirrorSnapshot(items: items.filter { crops[$0.id] != nil }, images: crops,
                              blended: blendIcons, unconfirmed: Set(waiting.map(\.id)))
    }

    enum Failure: Error { case unavailable, screenshotSelection, unstable }

    static func target(_ requested: MirrorItem, in live: [MirrorItem]) -> MirrorItem? {
        live.first { $0.matchesIdentity(of: requested) && $0.frame == requested.frame }
    }

    private func matchingHit(_ bounds: CGRect, owner: pid_t, on display: MirrorDisplay, forClick: Bool = false,
                             windows: [MirrorWindow] = MirrorWindow.onScreen()) async -> MirrorElement? {
        let point = CGPoint(x: bounds.midX, y: bounds.midY)
        // Full-screen apps can cover every stale AX frame. Avoid a remote
        // hit test per candidate when no menu window covers this slot.
        guard !Task.isCancelled, windows.contains(where: {
            $0.frame.contains(point) && display.includesMenuWindow(layer: $0.layer, frame: $0.frame)
        }), let reference = await withHit(at: point, windows: windows, { $0 }),
              let pid = reference.value.process, !Task.isCancelled else { return nil }
        let hit = reference.value
        let rect: CGRect?
        if pid == getpid() {
            rect = await MainActor.run { reference.value.bounds }
        } else {
            AXUIElementSetMessagingTimeout(hit, 0.12)
            rect = hit.bounds
        }
        guard let frame = rect else { return nil }
        if display.contains(frame), frame.contains(point), bounds.insetBy(dx: -2, dy: -2).contains(frame) {
            if pid == owner { return reference }
            // Prove that a menu bar proxy actually wraps the expected owner.
            guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.MenuBarAgent"
            else { return nil }
            var node = hit
            for _ in 0..<4 {
                guard node.process == pid, let child = node.children.first else { return nil }
                if child.process == owner { return reference }
                node = child
            }
            return nil
        }
        // Only a direct item hit may establish that the bar is visible for capture.
        guard #available(macOS 27, *), forClick, pid == owner else { return nil }
        let role = pid == getpid()
            ? await MainActor.run { reference.value.attribute(kAXRoleAttribute) as? String }
            : hit.attribute(kAXRoleAttribute) as? String
        switch role {
        case kAXMenuBarRole:
            // Check the remote bar and the exact local slot independently.
            let remoteBar = await MainActor.run {
                NSScreen.screens.contains { screen in
                    guard let other = MirrorDisplay(screen) else { return false }
                    return display.matchesMenuBarProxy(frame, from: other.resolvingBar(in: windows))
                }
            }
            guard remoteBar,
                  let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first,
                  let windows = application(agent.processIdentifier).attribute(kAXWindowsAttribute) as? [AXUIElement]
            else { return nil }
            let visible = windows.contains { window in
                guard window.bounds?.contains(point) == true else { return false }
                return window.children.contains {
                    $0.process == agent.processIdentifier && $0.bounds == bounds && $0.children.first?.process == pid
                }
            }
            return visible ? reference : nil
        case kAXWindowRole:
            // Live activities can hit their containing bar rather than the activity itself.
            guard frame.contains(point), NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.MenuBarAgent"
            else { return nil }
            let visible = hit.children.contains { child in
                child.process == pid && child.bounds == bounds && child.attribute(kAXSubroleAttribute) as? String == "AXLiveActivity"
            }
            return visible ? reference : nil
        default:
            return nil
        }
    }

    private func barVisible(_ candidates: [Candidate], on display: MirrorDisplay) async -> Bool {
        let windows = MirrorWindow.onScreen()
        for candidate in candidates.reversed() {
            if Task.isCancelled { return false }
            if await matchingHit(candidate.frame, owner: candidate.owner, on: display, windows: windows) != nil {
                return true
            }
        }
        return false
    }

    // Full screen can shift extras. Only follow a moved item when it was
    // the owner's sole item in both snapshots, with an unchanged identity.
    static func revealedTarget(_ requested: MirrorItem, wasOnlyItem: Bool, in live: [MirrorItem]) -> MirrorItem? {
        if let same = target(requested, in: live) { return same }
        guard wasOnlyItem else { return nil }
        let owned = live.filter { $0.pid == requested.pid }
        guard owned.count == 1, let item = owned.first, item.matchesIdentity(of: requested),
              item.name == requested.name else { return nil }
        return item
    }

    // Auto-hide responds to a short approach to the edge. Never change the
    // user's menu bar preference or press an item to reveal the strip.
    func revealForClick(_ item: MirrorItem, on display: MirrorDisplay, wasOnlyItem: Bool = false) async -> MirrorItem? {
        func permitted() -> Bool {
            !Task.isCancelled && AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
                && CGDisplayBounds(display.id) == display.bounds
                && !CGEventSource.buttonState(.combinedSessionState, button: .left)
                && !CGEventSource.buttonState(.combinedSessionState, button: .right)
        }
        func resolve() async -> MirrorItem? {
            let display = display.resolvingBar(in: MirrorWindow.onScreen())
            guard let live = Self.revealedTarget(item, wasOnlyItem: wasOnlyItem, in: await discover(display)),
                  await matchingHit(live.frame, owner: live.pid, on: display, forClick: true) != nil else { return nil }
            return live
        }
        guard permitted(), !screenshotSelectionCovers(display) else { return nil }
        let current = display.resolvingBar(in: MirrorWindow.onScreen())
        if await barVisible(candidates(current), on: current) {
            return await resolve()
        }
        guard let origin = CGEvent(source: nil)?.location else { return nil }

        var last = origin
        func stillAtEdge() -> Bool {
            guard let cursor = CGEvent(source: nil)?.location else { return false }
            return hypot(cursor.x - last.x, cursor.y - last.y) < 2
        }
        defer {
            // Respect pointer movement during the transition.
            if last != origin, stillAtEdge(), CGDisplayBounds(display.id) == display.bounds,
               !CGEventSource.buttonState(.combinedSessionState, button: .left),
               !CGEventSource.buttonState(.combinedSessionState, button: .right) {
                // A synthetic move here can hide the bar before the verified
                // action reaches its owner. Restore the cursor without a move event.
                CGWarpMouseCursorPosition(origin)
            }
        }
        for offset: CGFloat in [12, 4, 1, 0, 0, 0] {
            let edge = CGPoint(x: display.bounds.minX + display.bounds.width * 0.75, y: display.bounds.minY + offset)
            guard permitted(), stillAtEdge(),
                  let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                     mouseCursorPosition: edge, mouseButton: .left) else { return nil }
            move.setIntegerValueField(.mouseEventDeltaY, value: -4)
            move.post(tap: .cghidEventTap)
            last = edge
            // A posted move can outlive this task. Finish the current interval
            // even on cancellation so it cannot overwrite the deferred warp.
            await Task { try? await Task.sleep(for: .milliseconds(45)) }.value
        }
        let deadline = ContinuousClock.now + .milliseconds(600)
        while .now < deadline, permitted(), stillAtEdge() {
            if let live = await resolve(), permitted(), stillAtEdge(), !screenshotSelectionCovers(display) {
                return live
            }
            try? await Task.sleep(for: .milliseconds(55))
        }
        return nil
    }

    private func validatedHit(_ item: MirrorItem, on display: MirrorDisplay) async -> (MirrorItem, MirrorElement)? {
        let display = display.resolvingBar(in: MirrorWindow.onScreen())
        guard Self.canDeliver(on: display),
              let live = Self.target(item, in: await discover(display)),
              let hit = await matchingHit(live.frame, owner: live.pid, on: display, forClick: true),
              Self.canDeliver(on: display) else { return nil }
        if hit.value.process == live.pid, hit != live.element {
            // A direct status item must be exactly the one discovered. The
            // only indirect hits allowed here are the verified proxies above.
            let role = live.isOwned
                ? await MainActor.run { hit.value.attribute(kAXRoleAttribute) as? String }
                : hit.value.attribute(kAXRoleAttribute) as? String
            guard role == kAXMenuBarRole || role == kAXWindowRole else { return nil }
        }
        return (live, hit)
    }

    func validatedOwnedTarget(_ item: MirrorItem, on display: MirrorDisplay) async -> MirrorItem? {
        guard item.isOwned, let (live, hit) = await validatedHit(item, on: display),
              hit.value.process == getpid(), hit == live.element else { return nil }
        return live
    }

    static func canDeliver(on display: MirrorDisplay) -> Bool {
        !Task.isCancelled && CGDisplayBounds(display.id) == display.bounds
            && AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
    }

    // A missing or replaced hit is never permission to send a coordinate click.
    // Keep the last comparison and the actual delivery on the same executor.
    static func deliver(expected: MirrorElement, actual: MirrorElement?, post: () -> Bool) -> Bool {
        guard !Task.isCancelled, actual == expected else { return false }
        return post()
    }

    func postVerifiedClick(at point: CGPoint, hit: MirrorElement, on display: MirrorDisplay,
                           right: Bool, modifiers: CGEventFlags) async -> Bool {
        guard Self.canDeliver(on: display) else { return false }
        return await withHit(at: point, windows: MirrorWindow.onScreen()) { actual in
            Self.deliver(expected: hit, actual: actual) {
                Self.canDeliver(on: display) && Self.postClick(at: point, right: right, modifiers: modifiers)
            }
        }
    }

    func click(_ item: MirrorItem, on display: MirrorDisplay, right: Bool, modifiers: CGEventFlags) async -> Bool {
        guard let (live, original) = await validatedHit(item, on: display) else { return false }
        let point = CGPoint(x: live.frame.midX, y: live.frame.midY)
        // Both buttons go straight to the owning app. AXPress can perform a
        // different action or time out while the native menu is tracking.
        if !live.isOwned, original.value.process == live.pid {
            guard let role = original.value.attribute(kAXRoleAttribute) as? String else { return false }
            if role == kAXMenuBarItemRole {
                guard live.element == original,
                      original.value.attribute(kAXEnabledAttribute) as? Bool != false else { return false }
            }
        }
        // Recheck the target after any Accessibility calls.
        guard let (_, finalHit) = await validatedHit(live, on: display), finalHit == original else { return false }
        return await postVerifiedClick(at: point, hit: finalHit, on: display, right: right, modifiers: modifiers)
    }

    private static func postClick(at point: CGPoint, right: Bool, modifiers: CGEventFlags) -> Bool {
        let button: CGMouseButton = right ? .right : .left
        guard let down = CGEvent(mouseEventSource: nil, mouseType: right ? .rightMouseDown : .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: nil, mouseType: right ? .rightMouseUp : .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: button) else { return false }
        for event in [down, up] {
            event.flags = modifiers.intersection([.maskAlternate, .maskControl, .maskShift, .maskCommand])
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    // Keep the pointer at a native fallback. Only return it when the controls
    // are beside Mirror and the user hasn't moved it since the posted click.
    static func restoreCursor(_ previous: CGPoint?, from point: CGPoint, on display: MirrorDisplay) {
        guard let previous, let cursor = CGEvent(source: nil)?.location,
              hypot(cursor.x - point.x, cursor.y - point.y) < 2, !Task.isCancelled,
              CGDisplayBounds(display.id) == display.bounds else { return }
        CGWarpMouseCursorPosition(previous)
    }
}
