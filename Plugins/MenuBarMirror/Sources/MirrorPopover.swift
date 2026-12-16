import AppKit
import ApplicationServices

/// A press on our own accessibility tree calls AppKit targets synchronously on
/// the calling thread. Keep the complete in-process action on the main actor.
@MainActor
final class MirrorOwnedPress: NSObject {
    private weak var opened: NSPopover?
    private var secondaryPoint: CGPoint?

    @objc private func willShow(_ notification: Notification) {
        // MenuBarAgent recreates the event without its user data. Only accept
        // a secondary action at the verified point from our own process.
        if let secondaryPoint {
            guard let event = NSApp.currentEvent, event.type == .rightMouseDown || event.type == .rightMouseUp,
                  let click = event.cgEvent,
                  click.getIntegerValueField(.eventSourceUnixProcessID) == Int64(ProcessInfo.processInfo.processIdentifier),
                  hypot(click.location.x - secondaryPoint.x, click.location.y - secondaryPoint.y) < 2 else { return }
        }
        opened = notification.object as? NSPopover
    }

    func perform(_ item: MirrorItem, on display: MirrorDisplay, from anchor: NSView,
                 right: Bool, modifiers: CGEventFlags) async -> (Bool, NSPopover?) {
        let point = CGPoint(x: item.frame.midX, y: item.frame.midY)
        var hit: AXUIElement?
        guard item.isOwned, !Task.isCancelled, CGDisplayBounds(display.id) == display.bounds,
              AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit, hit.process == item.pid, hit.attribute(kAXEnabledAttribute) as? Bool != false,
              item.element == MirrorElement(value: hit),
              let frame = hit.bounds, frame.contains(point),
              item.frame.insetBy(dx: -2, dy: -2).contains(frame),
              anchor.window?.isVisible == true, !anchor.visibleRect.isEmpty else { return (false, nil) }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willShow(_:)), name: NSPopover.willShowNotification, object: nil)
        defer { center.removeObserver(self, name: NSPopover.willShowNotification, object: nil) }
        let previousCursor = CGEvent(source: nil)?.location
        if right {
            // AXPress would invoke the primary action, even for a right-click.
            secondaryPoint = point
            guard MirrorSource.postVerifiedClick(at: point, hit: MirrorElement(value: hit), on: display,
                                                 right: true, modifiers: modifiers) else { return (false, nil) }
            let deadline = ContinuousClock.now + .milliseconds(250)
            while opened == nil, !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        } else {
            var actions: CFArray?
            guard hit.attribute(kAXRoleAttribute) as? String == kAXMenuBarItemRole,
                  AXUIElementCopyActionNames(hit, &actions) == .success,
                  (actions as? [String])?.contains(kAXPressAction) == true,
                  AXUIElementPerformAction(hit, kAXPressAction as CFString) == .success else { return (false, nil) }
        }
        guard let popover = opened, popover.isShown, popover.behavior == .applicationDefined,
              popover.contentViewController != nil, !Task.isCancelled,
              anchor.window?.isVisible == true, !anchor.visibleRect.isEmpty else { return (true, nil) }
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: anchor.isFlipped ? .maxY : .minY)
        if right { MirrorSource.restoreCursor(previousCursor, from: point, on: display) }
        return (true, popover)
    }
}

extension MirrorItem {
    var isOwned: Bool { pid == ProcessInfo.processInfo.processIdentifier }

    enum PressRoute { case mainActor, mouse }

    func pressRoute(on display: CGDirectDisplayID, right: Bool, preferPress: Bool) -> PressRoute {
        // A secondary display may only expose a proxy for the primary status item.
        if isOwned, display == CGMainDisplayID(), right || preferPress { return .mainActor }
        return .mouse
    }
}
