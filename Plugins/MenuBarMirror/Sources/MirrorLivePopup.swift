import AppKit
import CoreImage
import ScreenCaptureKit
import os

/// Frames and controls use top-left coordinates in points. The video is
/// unscaled, apart from the screen backing scale.
struct MirrorPopupMap: Sendable {
    struct Control: Sendable {
        let id: UUID
        let frame: CGRect
        let clip: CGRect?
    }

    let window: MirrorPopupWindow
    let controls: [Control]

    func control(at point: CGPoint) -> UUID? {
        guard window.frame.contains(point) else { return nil }
        let hits = controls.filter { $0.frame.contains(point) && ($0.clip?.contains(point) ?? true) }
        return hits.count == 1 ? hits[0].id : nil
    }

    func placement(at anchor: MirrorAnchor, avoiding cover: CGRect? = nil) -> CGRect? {
        let size = window.frame.size
        let reserved = (cover ?? .null).union(window.frame).insetBy(dx: -8, dy: -8)
        guard size.width <= anchor.area.width, size.height <= anchor.area.height,
              anchor.area.contains(anchor.button) else { return nil }
        let x = min(max(anchor.button.midX - size.width / 2, anchor.area.minX), anchor.area.maxX - size.width)
        let y = min(max(anchor.button.midY - size.height / 2, anchor.area.minY), anchor.area.maxY - size.height)
        let left = CGPoint(x: anchor.panel.minX - 12 - size.width, y: y)
        let right = CGPoint(x: anchor.panel.maxX + 12, y: y)
        var origins = [CGPoint(x: x, y: anchor.panel.maxY + 12),
                       CGPoint(x: x, y: anchor.panel.minY - size.height - 12)]
        origins += anchor.button.midX < anchor.panel.midX ? [left, right] : [right, left]
        return origins.map { CGRect(origin: CGPoint(x: $0.x.rounded(), y: $0.y.rounded()), size: size) }
            .first { anchor.area.contains($0) && !$0.intersects(reserved) }
    }
}

extension MirrorSource {
    func popupMap(_ id: UUID) -> MirrorPopupMap? {
        guard var session = menuSession, session.id == id, let popup = session.dialog,
              session.root.bounds == popup.frame, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              visibleWindows(pid: session.item.pid)?.contains(popup) == true else { return nil }
        let live = dialogControls(session.root, pid: session.item.pid, visual: true)
        session.liveControls = Dictionary(uniqueKeysWithValues: live.map { (UUID(), $0) })
        let controls = session.liveControls.compactMap { key, control -> MirrorPopupMap.Control? in
            guard let frame = control.frame, !frame.isEmpty else { return nil }
            return .init(id: key, frame: frame, clip: control.clip)
        }
        guard !controls.isEmpty else { return nil }
        menuSession = session
        return MirrorPopupMap(window: popup, controls: controls)
    }

    func pressLiveControl(_ key: UUID, in id: UUID) -> Bool {
        guard let session = menuSession, session.id == id, let popup = session.dialog,
              session.liveControls[key]?.frame != nil else { return false }
        return performControl(key, session: session, popup: popup)
    }

    func scrollLivePopup(_ id: UUID, viewport: CGRect, delta: CGFloat) -> Bool {
        guard let session = menuSession, session.id == id, let popup = session.dialog,
              !session.item.isOwned, !Task.isCancelled, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              session.root.bounds == popup.frame, session.root.process == session.item.pid,
              CGDisplayBounds(session.display.id) == session.display.bounds,
              let area = session.liveControls.values.first(where: { $0.clip == viewport })?.scroll,
              area.process == session.item.pid, area.bounds == viewport,
              let raw = area.attribute(kAXVerticalScrollBarAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID()
        else { return false }
        let bar = raw as! AXUIElement
        var writable: DarwinBoolean = false
        guard bar.process == session.item.pid, bar.attribute(kAXRoleAttribute) as? String == kAXScrollBarRole,
              AXUIElementIsAttributeSettable(bar, kAXValueAttribute as CFString, &writable) == .success,
              writable.boolValue, let current = bar.attribute(kAXValueAttribute) as? Double,
              (0...1).contains(current), delta.isFinite,
              visibleWindows(pid: session.item.pid)?.contains(popup) == true, !Task.isCancelled else { return false }
        let extent = session.liveControls.values.filter { $0.clip == viewport }
            .compactMap(\.frame).reduce(CGRect.null) { $0.union($1) }
        let span = max(80, extent.height - viewport.height)
        let next = min(1, max(0, current - delta / span))
        return next == current || AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString,
                                                               NSNumber(value: next)) == .success
    }
}

/// Materialize frames on the capture queue. Keep only the newest image and
/// release the capture surface before ScreenCaptureKit needs its buffer back.
final class MirrorPopupFrames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let state = OSAllocatedUnfairLock(initialState: (image: Optional<CGImage>.none, stopped: false))

    func take() -> (image: CGImage?, stopped: Bool) {
        state.withLock { value in
            defer { value.image = nil }
            return value
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        state.withLock { $0.stopped = true }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int else { return }
        // An unchanged desktop is idle, not a capture failure.
        if status == SCFrameStatus.stopped.rawValue || status == SCFrameStatus.blank.rawValue ||
            status == SCFrameStatus.suspended.rawValue {
            state.withLock { $0.stopped = true }
            return
        }
        guard status == SCFrameStatus.complete.rawValue,
              let pixels = buffer.imageBuffer else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        guard let frame = context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                colorSpace: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                                deferred: false) else { return }
        state.withLock { $0.image = frame }
    }
}

@MainActor
final class MirrorLivePopup: NSPanel {
    override var canBecomeKey: Bool { acceptsEscape }
    private var acceptsEscape = false

    override func cancelOperation(_ sender: Any?) {
        if acceptsEscape { end() } else { super.cancelOperation(sender) }
    }
    override var canBecomeMain: Bool { false }
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var activeMap: MirrorPopupMap?
    private var down: UUID?
    private var pending: UUID?
    private var scrollArea: CGRect?
    private var scrollDelta: CGFloat = 0
    private var tracking = false
    private var stopped = false

    /// Default mouse delivery would close the source popup as an outside
    /// click. Claim a press only when this window is frontmost at that point.
    private func handle(_ type: CGEventType, at screenPoint: CGPoint, delta: CGFloat) -> Bool {
        guard isVisible, !stopped, type == .leftMouseDown || type == .leftMouseUp || type == .scrollWheel else { return false }
        let point = NSPoint(x: screenPoint.x, y: CGDisplayBounds(CGMainDisplayID()).height - screenPoint.y)
        let inside = frame.contains(point) && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == windowNumber
        let local = activeMap.map { map in
            CGPoint(x: map.window.frame.minX + point.x - frame.minX, y: map.window.frame.minY + frame.maxY - point.y)
        }
        if type == .scrollWheel {
            guard inside, let local, let activeMap,
                  let clip = activeMap.controls.compactMap(\.clip).first(where: { $0.contains(local) }) else { return false }
            if scrollArea != clip { scrollDelta = 0 }
            scrollArea = clip
            scrollDelta += delta
            down = nil
            return true
        }
        let key = local.flatMap { activeMap?.control(at: $0) }
        if type == .leftMouseDown {
            tracking = inside
            down = inside ? key : nil
            return inside
        }
        guard tracking else { return false }
        tracking = false
        if inside, let down, down == key, pending == nil { pending = down }
        down = nil
        return true
    }

    private func startInput() -> Bool {
        let mask = (CGEventMask(1) << CGEventType.leftMouseDown.rawValue) |
            (CGEventMask(1) << CGEventType.leftMouseUp.rawValue) |
            (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let panel = Unmanaged<MirrorLivePopup>.fromOpaque(context).takeUnretainedValue()
            let point = event.location
            let delta = type == .scrollWheel ? event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1) : 0
            let handled = MainActor.assumeIsolated { panel.handle(type, at: point, delta: delta) }
            return handled ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }
        self.tap = tap
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return CGEvent.tapIsEnabled(tap: tap)
    }

    func end() {
        stopped = true
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
            CFMachPortInvalidate(tap)
        }
        tap = nil
        runLoopSource = nil
        activeMap = nil
        orderOut(nil)
        contentView = nil
    }

    private func live(_ popup: MirrorPopupWindow, pid: pid_t, display: MirrorDisplay) -> Bool {
        guard !stopped, !Task.isCancelled, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
              CGDisplayBounds(display.id) == display.bounds,
              let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, popup.id) as? [[String: Any]],
              let row = info.first, row[kCGWindowOwnerPID as String] as? pid_t == pid,
              row[kCGWindowLayer as String] as? Int32 == popup.layer,
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              let rect = row[kCGWindowBounds as String] as? [String: Any],
              CGRect(dictionaryRepresentation: rect as CFDictionary) == popup.frame else { return false }
        return true
    }

    /// Return false only when the caller can still offer the native menu.
    @available(macOS 27, *)
    func present(_ id: UUID, source: MirrorSource, item: MirrorItem, display: MirrorDisplay,
                 anchor: MirrorAnchor, host: NSPanel, avoiding cover: CGRect? = nil) async -> Bool {
        defer { end() }
        guard let map = await source.popupMap(id), let target = map.placement(at: anchor, avoiding: cover),
              let screen = host.screen, MirrorDisplay(screen) == display,
              live(map.window, pid: item.pid, display: display),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = content.windows.first(where: {
                  $0.windowID == map.window.id && $0.owningApplication?.processID == item.pid &&
                    $0.frame == map.window.frame && $0.isOnScreen
              }), !Task.isCancelled, !stopped else { return false }

        let config = SCStreamConfiguration()
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.shouldBeOpaque = false
        config.width = Int(target.width * display.scale)
        config.height = Int(target.height * display.scale)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 20)
        config.queueDepth = 3
        let frames = MirrorPopupFrames()
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window),
                              configuration: config, delegate: frames)
        do {
            try stream.addStreamOutput(frames, type: .screen,
                                       sampleHandlerQueue: DispatchQueue(label: "MenuBarMirror.popup"))
            try await stream.startCapture()
        } catch { return false }
        defer { stream.stopCapture(completionHandler: nil) }

        let rect = CGRect(x: screen.frame.minX + target.minX - display.bounds.minX,
                          y: screen.frame.maxY - target.maxY + display.bounds.minY,
                          width: target.width, height: target.height)
        setFrame(rect, display: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
        level = .popUpMenu
        title = host.title + " — " + item.name
        let view = NSImageView(frame: CGRect(origin: .zero, size: rect.size))
        view.imageScaling = .scaleAxesIndependently
        contentView = view
        let deadline = ContinuousClock.now + .seconds(1)
        var shown = false
        var refresh: ContinuousClock.Instant?
        var sourceChanged = false
        var lastRead = ContinuousClock.now
        while host.isVisible, live(map.window, pid: item.pid, display: display) {
            let next = frames.take()
            if next.stopped { break }
            if let image = next.image {
                if shown { sourceChanged = true }
                view.image = NSImage(cgImage: image, size: rect.size)
                if !shown {
                    guard self.frame == rect, startInput() else { break }
                    activeMap = map
                    acceptsEscape = cover != nil
                    if acceptsEscape { makeKeyAndOrderFront(nil) } else { orderFrontRegardless() }
                    shown = true
                }
            }
            if !shown && ContinuousClock.now > deadline { break }
            if shown, let tap, !CGEvent.tapIsEnabled(tap: tap) { break }
            if let area = scrollArea, scrollDelta != 0 {
                let delta = scrollDelta
                scrollDelta = 0
                pending = nil
                _ = await source.scrollLivePopup(id, viewport: area, delta: delta)
                refresh = .now + .milliseconds(95)
            } else if let key = pending, refresh == nil {
                pending = nil
                if !(await source.pressLiveControl(key, in: id)) { NSSound.beep() }
                refresh = .now + .milliseconds(70)
            }
            // Changes made in the original window also move controls in the copy.
            // Never replace the identity of a target between mouse down and up.
            if refresh == nil, sourceChanged, !tracking, pending == nil,
               ContinuousClock.now >= lastRead + .milliseconds(350) {
                refresh = .now
            }
            if let time = refresh, ContinuousClock.now >= time {
                guard let updated = await source.popupMap(id) else { break }
                sourceChanged = false
                lastRead = .now
                pending = nil
                activeMap = updated
                refresh = nil
            }
            try? await Task.sleep(for: .milliseconds(35))
        }
        return shown
    }
}
