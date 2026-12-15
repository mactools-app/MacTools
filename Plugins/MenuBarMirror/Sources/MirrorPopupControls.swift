import AppKit
import ApplicationServices
import ScreenCaptureKit

/// Some SwiftUI extras keep a popup-level window after dismissal. Use its
/// geometry as a hint only. The live dialog must match before forwarding input.
struct MirrorPopupHint: Equatable, Sendable {
    let window: MirrorPopupWindow
    let region: CGRect

    init?(window: MirrorPopupWindow, button: CGRect, strip: CGRect, display: CGRect) {
        let frame = window.frame
        guard window.layer == CGWindowLevelForKey(.popUpMenuWindow),
              (100...480).contains(frame.width), (60...720).contains(frame.height),
              frame.minY >= strip.maxY - 4, frame.minY <= strip.maxY + 8,
              display.contains(frame), frame.insetBy(dx: -42, dy: 0).minX <= button.midX,
              frame.maxX + 42 >= button.midX else { return nil }
        // Allow for the popup shadow and a small shift in the menu bar layout.
        let area = display.intersection(CGRect(x: display.minX, y: strip.maxY,
                                               width: display.width, height: display.height))
        let region = frame.insetBy(dx: -56, dy: -48).integral.intersection(area)
        guard region.contains(frame), region.width * region.height <= display.width * display.height * 0.24 else { return nil }
        self.window = window
        self.region = region
    }
}

extension MirrorSource {
    func popupHint(for item: MirrorItem, on display: MirrorDisplay) -> MirrorPopupHint? {
        popupHint(for: item, on: display, open: nil)
    }

    private func popupHint(for item: MirrorItem, on display: MirrorDisplay,
                           open: MirrorPopupWindow?) -> MirrorPopupHint? {
        guard #available(macOS 27, *), !item.isOwned, !Task.isCancelled,
              let owner = NSRunningApplication(processIdentifier: item.pid),
              owner.activationPolicy == .accessory, owner.bundleIdentifier?.hasPrefix("com.apple.") != true,
              let extras = application(item.pid).extras?.children, extras.count == 1,
              extras[0].process == item.pid, extras[0].menuChild == nil,
              let windows = windowsForOwner(pid: item.pid, includeHidden: true) else { return nil }
        let popups = windows.filter { $0.window.layer == CGWindowLevelForKey(.popUpMenuWindow) }
        guard popups.count == 1, let popup = popups.first,
              popup.visible == (open != nil), open == nil || popup.window == open else { return nil }
        return MirrorPopupHint(window: popup.window, button: item.frame, strip: display.strip, display: display.bounds)
    }

    // A freshly launched app may have no recorded popup bounds. Capture the
    // background without that exact window once its identity is known.
    func openBackdrop(_ id: UUID) async -> (MirrorPopupHint, CGImage)? {
        guard let session = menuSession, session.id == id, let popup = session.dialog,
              AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              let hint = popupHint(for: session.item, on: session.display, open: popup),
              canCancelPopup(session.root),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let screen = content.displays.first(where: { $0.displayID == session.display.id }),
              let window = content.windows.first(where: {
                  $0.windowID == popup.id && $0.owningApplication?.processID == session.item.pid &&
                      $0.frame == popup.frame && $0.isOnScreen
              }), !Task.isCancelled else { return nil }
        let filter = SCContentFilter(display: screen, excludingWindows: [window])
        guard let image = await captureBackdrop(hint, on: session.display, filter: filter),
              menuSession?.id == id, !Task.isCancelled, session.root.bounds == popup.frame,
              AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              visibleWindows(pid: session.item.pid)?.contains(popup) == true else { return nil }
        return (hint, image)
    }

    private func canCancelPopup(_ dialog: AXUIElement) -> Bool {
        var actions: CFArray?
        return dialog.attribute(kAXModalAttribute) as? Bool != true &&
            dialog.attribute(kAXCloseButtonAttribute) == nil &&
            dialog.children.first?.attribute(kAXSubroleAttribute) as? String == "AXHostingView" &&
            AXUIElementCopyActionNames(dialog, &actions) == .success &&
            (actions as? [String])?.contains(kAXCancelAction) == true
    }

    func showPopupControls(_ hint: MirrorPopupHint, item: MirrorItem, on display: MirrorDisplay) async -> MirrorMenu? {
        let point = CGPoint(x: item.frame.midX, y: item.frame.midY)
        var hit: AXUIElement?
        guard validatedTarget(item, on: display) != nil, popupHint(for: item, on: display) == hint,
              AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit, hit.process == item.pid, hit.attribute(kAXRoleAttribute) as? String == kAXMenuBarItemRole,
              let frame = hit.bounds, frame.contains(point), item.frame.insetBy(dx: -2, dy: -2).contains(frame),
              hit.canPress, !Task.isCancelled, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { return nil }
        AXUIElementSetMessagingTimeout(hit, 0.35)
        // An uncertain press must never be repeated. Only observe the expected
        // window, even if the sender timed out.
        let status = AXUIElementPerformAction(hit, kAXPressAction as CFString)
        guard status == .success || status == .cannotComplete else { return nil }
        let app = application(item.pid)
        let deadline = ContinuousClock.now + .milliseconds(700)
        while ContinuousClock.now < deadline {
            if !Task.isCancelled { try? await Task.sleep(for: .milliseconds(38)) }
            guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
                  CGDisplayBounds(display.id) == display.bounds else { return nil }
            guard let candidate = visibleWindows(pid: item.pid)?.first(where: { $0.id == hint.window.id }),
                  let dialogs = app.attribute(kAXWindowsAttribute) as? [AXUIElement],
                  let dialog = dialogs.first(where: { $0.process == item.pid && $0.bounds == candidate.frame &&
                      $0.attribute(kAXSubroleAttribute) as? String == "AXSystemDialog" }) else {
                if Task.isCancelled { return nil }
                continue
            }
            guard candidate.layer == hint.window.layer, hint.region.contains(candidate.frame),
                  candidate.frame.minX <= point.x, candidate.frame.maxX >= point.x,
                  abs(candidate.frame.minY - hint.window.frame.minY) < 4,
                  canCancelPopup(dialog) else { return nil }
            if !Task.isCancelled, let menu = dialogMenu(dialog, popup: candidate, item: item, display: display) {
                return menu
            }
            cancelDialog(dialog, popup: candidate, pid: item.pid)
            return nil
        }
        return nil
    }

    private func cancelDialog(_ root: AXUIElement, popup: MirrorPopupWindow, pid: pid_t) {
        guard AXIsProcessTrusted(), root.process == pid, root.bounds == popup.frame,
              root.attribute(kAXSubroleAttribute) as? String == "AXSystemDialog",
              visibleWindows(pid: pid)?.contains(popup) == true else { return }
        AXUIElementSetMessagingTimeout(root, 0.14)
        AXUIElementPerformAction(root, kAXCancelAction as CFString)
    }

    func finishPopupControls(_ id: UUID, command: UUID?) async -> Bool {
        guard let session = menuSession, session.id == id, let popup = session.dialog else { return false }
        let result = command.map { perform($0, in: id) } ?? true
        discardMenu(id)
        cancelDialog(session.root, popup: popup, pid: session.item.pid)
        for _ in 0..<10 where !Task.isCancelled && isPopupVisible(popup.id) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return result
    }
}

/// Reconstruct the desktop beneath the popup, excluding both the source
/// window and this panel. The initial still only bridges capture startup.
/// Consume clicks on the cover so they cannot reach an obscured control.
@MainActor
final class MirrorPopupCover: NSPanel {
    private let target: MirrorDisplay
    private var monitor: Timer?
    private var deadline: ContinuousClock.Instant? = .now + .seconds(3)
    private var stream: SCStream?
    private var refresh: Timer?
    private var stop: (() -> Void)?
    private var checkPopup: (() -> Bool)?
    let region: CGRect
    private var dismiss: (() -> Void)?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init?(hint: MirrorPopupHint, image: CGImage, display: MirrorDisplay, anchor: MirrorAnchor,
          onCancel: @escaping () -> Void) {
        guard let screen = NSScreen.screens.first(where: { MirrorDisplay($0) == display }),
              !hint.region.intersects(anchor.panel) else { return nil }
        let rect = CGRect(x: screen.frame.minX + hint.region.minX - display.bounds.minX,
                          y: screen.frame.maxY - hint.region.maxY + display.bounds.minY,
                          width: hint.region.width, height: hint.region.height)
        target = display
        region = hint.region
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isMovable = false
        hidesOnDeactivate = false
        hasShadow = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) + 1)
        let view = NSImageView(frame: CGRect(origin: .zero, size: rect.size))
        view.imageScaling = .scaleAxesIndependently
        view.image = NSImage(cgImage: image, size: rect.size)
        view.setAccessibilityElement(false)
        contentView = view
        stop = onCancel
        orderFrontRegardless()
        displayIfNeeded()
        guard isVisible, frame == rect else { clear(); return nil }
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let deadline = self.deadline, .now >= deadline {
                    self.abort()
                    return
                }
                guard self.isVisible, self.frame == rect, AXIsProcessTrusted(),
                      CGPreflightScreenCaptureAccess(), CGDisplayBounds(display.id) == display.bounds,
                      self.screen.flatMap(MirrorDisplay.init) == display,
                      self.checkPopup?() != false else { self.abort(); return }
            }
        }
        monitor = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func track(_ id: CGWindowID, pid: pid_t, dismiss: @escaping () -> Void) async -> Bool {
        let layer = CGWindowLevelForKey(.popUpMenuWindow)
        checkPopup = { [region] in
            guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
                  let row = info.first, row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int32 == layer,
                  row[kCGWindowIsOnscreen as String] as? Bool == true,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return region.contains(frame)
        }
        guard isVisible, !Task.isCancelled, checkPopup?() == true,
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              isVisible, !Task.isCancelled, let display = content.displays.first(where: { $0.displayID == target.id }),
              let popup = content.windows.first(where: {
                  $0.windowID == id && $0.owningApplication?.processID == pid && $0.isOnScreen &&
                      $0.windowLayer == Int(layer) && region.contains($0.frame)
              }),
              let cover = content.windows.first(where: {
                  $0.windowID == windowNumber && $0.owningApplication?.processID == getpid() &&
                      $0.isOnScreen && $0.windowLayer == level.rawValue && $0.frame == region
              }) else { return false }

        let filter = SCContentFilter(display: display, excludingWindows: [popup, cover])
        let config = target.backdropConfiguration(region)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 24)
        config.queueDepth = 3
        let frames = MirrorPopupFrames()
        let stream = SCStream(filter: filter, configuration: config, delegate: frames)
        do {
            try stream.addStreamOutput(frames, type: .screen,
                                       sampleHandlerQueue: DispatchQueue(label: "MenuBarMirror.backdrop"))
            try await stream.startCapture()
        } catch { return false }
        self.stream = stream
        guard isVisible, !Task.isCancelled, checkPopup?() == true else {
            stopTracking()
            return false
        }
        self.dismiss = dismiss
        // Common modes keep the backdrop live during native menu tracking.
        let timer = Timer(timeInterval: 1.0 / 24, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let view = self.contentView as? NSImageView else { return }
                let next = frames.take()
                if next.stopped { self.abort(); return }
                if let image = next.image {
                    view.image = NSImage(cgImage: image, size: self.region.size)
                    self.deadline = nil
                }
            }
        }
        refresh = timer
        RunLoop.main.add(timer, forMode: .common)
        return true
    }

    func stopTracking() {
        // Bound teardown if the owner hangs while dismissing its window.
        deadline = .now + .seconds(1)
        refresh?.invalidate()
        refresh = nil
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        dismiss = nil
        checkPopup = nil
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            if let dismiss { dismiss() } else { abort() }
        default: break
        }
    }

    private func abort() {
        let cancel = stop
        clear()
        cancel?()
    }

    func clear() {
        stop = nil
        stopTracking()
        monitor?.invalidate()
        monitor = nil
        orderOut(nil)
        contentView = nil
    }
}
