import AppKit
import ApplicationServices

/// Position a transient window using the controls' bounds. Control Center
/// often supplies a full-height transparent window with controls on only one side.
struct MirrorAnchor: Sendable {
    let button: CGRect
    let panel: CGRect
    let area: CGRect

    @MainActor init?(view: NSView, display: MirrorDisplay) {
        guard let window = view.window, window.isVisible, let screen = window.screen,
              MirrorDisplay(screen) == display else { return nil }
        let visible = view.bounds.intersection(view.visibleRect)
        guard !visible.isEmpty else { return nil }
        func quartz(_ rect: CGRect) -> CGRect {
            CGRect(x: display.bounds.minX + rect.minX - screen.frame.minX,
                   y: display.bounds.minY + screen.frame.maxY - rect.maxY,
                   width: rect.width, height: rect.height)
        }
        self.init(button: quartz(window.convertToScreen(view.convert(visible, to: nil))),
                  panel: quartz(window.frame), area: quartz(screen.visibleFrame).insetBy(dx: 10, dy: 10))
    }

    init(button: CGRect, panel: CGRect, area: CGRect) {
        self.button = button
        self.panel = panel
        self.area = area
    }

    func origin(window: CGRect, controls: CGRect) -> CGPoint? {
        guard !controls.isEmpty, !controls.isNull, window.contains(controls),
              controls.width >= 100, controls.height >= 42, area.contains(button) else { return nil }
        // Leave margin for the edges of the glass and late-arriving device rows.
        var content = controls.insetBy(dx: -18, dy: -18)
        content.size.height = max(content.height, min(window.height, 440))
        guard content.width <= area.width, content.height <= area.height else { return nil }
        let right = panel.maxX + 6
        let left = panel.minX - 6 - content.width
        let x: CGFloat
        let y: CGFloat
        if panel.maxY + 6 + content.height <= area.maxY {
            x = button.midX - content.width / 2
            y = panel.maxY + 6
        } else if panel.minY - 6 - content.height >= area.minY {
            x = button.midX - content.width / 2
            y = panel.minY - 6 - content.height
        } else {
            let preferLeft = button.midX < panel.midX
            if left >= area.minX && (preferLeft || right + content.width > area.maxX) { x = left }
            else if right + content.width <= area.maxX { x = right }
            else { return nil }
            y = button.midY - content.height / 2
        }
        return CGPoint(x: (min(max(x, area.minX), area.maxX - content.width) - content.minX + window.minX).rounded(),
                       y: (min(max(y, area.minY), area.maxY - content.height) - content.minY + window.minY).rounded())
    }
}

/// A press on our own accessibility tree calls AppKit targets synchronously on
/// the calling thread. Keep the complete in-process action on the main actor.
@MainActor
final class MirrorOwnedPress: NSObject {
    private weak var opened: NSPopover?

    @objc private func willShow(_ notification: Notification) {
        opened = notification.object as? NSPopover
    }

    func perform(_ item: MirrorItem, on display: MirrorDisplay, from anchor: NSView) -> (Bool, NSPopover?) {
        let point = CGPoint(x: item.frame.midX, y: item.frame.midY)
        var hit: AXUIElement?
        guard item.isOwned, !Task.isCancelled, CGDisplayBounds(display.id) == display.bounds,
              AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit, hit.process == item.pid,
              hit.attribute(kAXRoleAttribute) as? String == kAXMenuBarItemRole,
              let frame = hit.bounds, frame.contains(point),
              item.frame.insetBy(dx: -2, dy: -2).contains(frame), hit.canPress,
              anchor.window?.isVisible == true, !anchor.visibleRect.isEmpty else { return (false, nil) }

        // Only consider a popover shown synchronously by this specific action.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willShow(_:)), name: NSPopover.willShowNotification, object: nil)
        defer { center.removeObserver(self, name: NSPopover.willShowNotification, object: nil) }
        guard AXUIElementPerformAction(hit, kAXPressAction as CFString) == .success else { return (false, nil) }
        guard let popover = opened, popover.isShown, popover.behavior == .applicationDefined,
              popover.contentViewController != nil, !Task.isCancelled,
              anchor.window?.isVisible == true, !anchor.visibleRect.isEmpty else { return (true, nil) }
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: anchor.isFlipped ? .maxY : .minY)
        return (true, popover)
    }
}

extension MirrorItem {
    var isOwned: Bool { pid == ProcessInfo.processInfo.processIdentifier }

    enum PressRoute { case mainActor, external, mouse }

    func pressRoute(on display: CGDirectDisplayID, right: Bool, preferPress: Bool) -> PressRoute {
        guard preferPress, !right else { return .mouse }
        guard isOwned else { return .external }
        // A secondary display may only expose a proxy for the primary status item.
        return display == CGMainDisplayID() ? .mainActor : .mouse
    }
}

/// AppKit exposes popovers as children of the pressed extra. SwiftUI menu bar
/// windows can instead appear in the owner's window list as popup-level dialogs.
struct MirrorPopupWindow: Equatable, Sendable {
    let id: CGWindowID
    let layer: Int32
    let frame: CGRect

    func isCandidate(previous: Set<CGWindowID>, item: CGRect, strip: CGRect) -> Bool {
        !previous.contains(id) && frame.width >= 100 && frame.height >= 42
            && frame.minY >= strip.minY - 1 && frame.minY <= strip.maxY + 6
            && frame.minX <= item.midX && frame.maxX >= item.midX
            && layer >= CGWindowLevelForKey(.floatingWindow)
    }

    func accepts(role: String?, subrole: String?, attached: Bool) -> Bool {
        if attached { return role == "AXPopover" }
        return layer == CGWindowLevelForKey(.popUpMenuWindow)
            && role == kAXWindowRole && subrole == "AXSystemDialog"
    }
}

extension MirrorSource {
    struct PopupWatch {
        let pid: pid_t
        let previous: Set<CGWindowID>
        let delegated: Bool
    }

    func visibleWindows(pid: pid_t) -> [MirrorPopupWindow]? {
        windowsForOwner(pid: pid, includeHidden: false)?.map(\.window)
    }

    func windowsForOwner(pid: pid_t, includeHidden: Bool) -> [(window: MirrorPopupWindow, visible: Bool)]? {
        var options: CGWindowListOption = [.excludeDesktopElements]
        if !includeHidden { options.insert(.optionOnScreenOnly) }
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        return windows.compactMap { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let layer = window[kCGWindowLayer as String] as? Int32,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            return (MirrorPopupWindow(id: id, layer: layer, frame: frame),
                    window[kCGWindowIsOnscreen as String] as? Bool == true)
        }
    }

    func popupWatch(for item: MirrorItem, hit: AXUIElement) -> PopupWatch? {
        guard #available(macOS 27, *), !item.isOwned, hit.process == item.pid else { return nil }
        // macOS hosts the menu bar and its controls in separate processes.
        let delegated = NSRunningApplication(processIdentifier: item.pid)?.bundleIdentifier == "com.apple.MenuBarAgent"
        let pid: pid_t
        if delegated {
            var names: CFArray?
            guard AXUIElementCopyActionNames(hit, &names) == .success,
                  (names as? [String])?.contains(kAXShowMenuAction) == true,
                  let owner = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first
            else { return nil }
            pid = owner.processIdentifier
        } else {
            pid = item.pid
        }
        guard let before = visibleWindows(pid: pid) else { return nil }
        return PopupWatch(pid: pid, previous: Set(before.map(\.id)), delegated: delegated)
    }

    private func popupElement(_ popup: MirrorPopupWindow, in app: AXUIElement, watch: PopupWatch,
                              hit: AXUIElement) -> (AXUIElement, CGRect)? {
        func matches(_ element: AXUIElement, attached: Bool) -> Bool {
            element.process == watch.pid && element.bounds == popup.frame &&
                popup.accepts(role: element.attribute(kAXRoleAttribute) as? String,
                              subrole: element.attribute(kAXSubroleAttribute) as? String, attached: attached)
        }
        if !watch.delegated, let child = hit.children.first(where: { matches($0, attached: true) }) {
            return (child, popup.frame)
        }
        guard popup.layer == CGWindowLevelForKey(.popUpMenuWindow),
              let windows = app.attribute(kAXWindowsAttribute) as? [AXUIElement],
              let dialog = windows.first(where: { matches($0, attached: false) }),
              dialog.attribute(kAXModalAttribute) as? Bool != true,
              dialog.attribute(kAXCloseButtonAttribute) == nil,
              dialog.attribute(kAXMinimizeButtonAttribute) == nil,
              let group = dialog.children.first, group.attribute(kAXRoleAttribute) as? String == kAXGroupRole
        else { return nil }
        guard watch.delegated else { return (dialog, popup.frame) }
        // Control Center includes a large transparent region around the controls.
        let children = group.children
        guard (2...64).contains(children.count) else { return nil }
        return (dialog, children.compactMap(\.bounds).reduce(CGRect.null) { $0.union($1) })
    }

    struct Presentation: Sendable {
        let id: CGWindowID
        let menu: MirrorMenu?

        init(_ id: CGWindowID, menu: MirrorMenu? = nil) {
            self.id = id
            self.menu = menu
        }
    }

    func positionPopup(_ watch: PopupWatch, hit: AXUIElement, item: MirrorItem,
                       display: MirrorDisplay, anchor: MirrorAnchor) async -> Presentation? {
        let app = AXUIElementCreateApplication(watch.pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        AXUIElementSetMessagingTimeout(hit, 0.08)
        func candidates() -> [MirrorPopupWindow]? {
            visibleWindows(pid: watch.pid)?.filter {
                $0.isCandidate(previous: watch.previous, item: item.frame, strip: display.strip)
            }
        }
        // Wait for the initial system layout pass before moving the controls.
        let deadline = ContinuousClock.now + .milliseconds(720)
        if watch.delegated { try? await Task.sleep(for: .milliseconds(125)) }
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(45))
            guard !Task.isCancelled, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
                  CGDisplayBounds(display.id) == display.bounds,
                  let windows = candidates(), windows.count <= 1 else { return nil }
            guard let popup = windows.first,
                  let (element, controls) = popupElement(popup, in: app, watch: watch, hit: hit)
            else { continue }
            var movable: DarwinBoolean = false
            let canMove = AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &movable) == .success
                && movable.boolValue
            guard !Task.isCancelled, ContinuousClock.now < deadline, candidates() == [popup],
                  element.bounds == popup.frame, hit.process == item.pid,
                  hit.bounds?.contains(CGPoint(x: item.frame.midX, y: item.frame.midY)) == true,
                  CGDisplayBounds(display.id) == display.bounds, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess()
            else { return nil }
            if canMove, var target = anchor.origin(window: popup.frame, controls: controls),
               let value = AXValueCreate(.cgPoint, &target), !Task.isCancelled,
               AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success {
                // Some status windows report success but ignore or undo the move.
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let current = visibleWindows(pid: watch.pid)?.first(where: { $0.id == popup.id })
                else { return nil }
                if abs(current.frame.minX - target.x) <= 2, abs(current.frame.minY - target.y) <= 2 {
                    return Presentation(popup.id)
                }
            }
            guard !watch.delegated, candidates() == [popup], element.bounds == popup.frame,
                  element.attribute(kAXSubroleAttribute) as? String == "AXSystemDialog",
                  let menu = dialogMenu(element, popup: popup, item: item, display: display) else { return nil }
            return Presentation(popup.id, menu: menu)
        }
        return nil
    }

    func isPopupVisible(_ id: CGWindowID) -> Bool {
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
        return info?.first?[kCGWindowIsOnscreen as String] as? Bool == true
    }
}
