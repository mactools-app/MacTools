import AppKit
import Foundation
import MacToolsPluginKit

/// Turns a three-finger trackpad drag over a mask into a position change.
///
/// Why the trackpad needs an explicit check, while the mouse does not
/// ------------------------------------------------------------------
/// Mouse repositioning is deliberately not implemented: the position sliders in
/// settings own that job, and a full-surface drag overlay would swallow every
/// click and scroll aimed at the web content. Three-finger dragging stays
/// available because the gesture stream is a separate, explicit input mode.
///
/// The trackpad stream is global, so the gesture would fire even while another
/// app is frontmost. `isDesktopFrontmost()` is what keeps it from moving the
/// mask then: only the Finder (the desktop) counts as "looking at the mask".
///
/// Only the window under the pointer moves. The gesture is recognised from the
/// finger travel, so a resting hand or a two-finger scroll does not nudge the
/// mask.
@MainActor
final class WebMaskTrackpadController {
    /// Minimum finger travel, in points, before a drag is recognised. Filters
    /// out the jitter of a resting hand.
    private let activationThreshold: Double = 6
    /// Trackpad frames are normalised; this is the scale used to convert them
    /// to screen points. A large value keeps the gesture usable without
    /// requiring the user to sweep the whole trackpad.
    private static let trackpadExtent: Double = 1500

    private weak var controller: WebMaskControlling?
    private let store: WebMaskConfigurationStoring

    private var service: (any TrackpadInputService)?
    private var subscriptionID: UUID?

    /// Fingers currently down, keyed by contact identifier.
    private var contacts: [Int: CGPoint] = [:]
    /// Set when a qualifying gesture has started.
    private var activeGesture: Gesture?
    private var gesturesArePaused = false

    private struct Gesture {
        let pageID: UUID
        let startOrigin: CGPoint
        /// Accumulated travel, so the adjustment is relative to the gesture's
        /// start rather than recomputed from a noisy per-frame delta.
        var accumulatedX: Double
        var accumulatedY: Double

        init(pageID: UUID, startOrigin: CGPoint) {
            self.pageID = pageID
            self.startOrigin = startOrigin
            self.accumulatedX = 0
            self.accumulatedY = 0
        }
    }

    /// Pointer position from the previous frame, used to prefer pointer travel
    /// over finger travel while a gesture is active.
    private var lastPointerLocation: CGPoint?

    /// Injected so the gesture logic can be tested without a live pointer or a
    /// real Finder in front.
    private let pointerLocation: () -> CGPoint
    private let frontmostBundleIdentifier: () -> String?

    init(
        controller: WebMaskControlling,
        store: WebMaskConfigurationStoring,
        pointerLocation: @escaping () -> CGPoint = { NSEvent.mouseLocation },
        frontmostBundleIdentifier: @escaping () -> String? = {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
    ) {
        self.controller = controller
        self.store = store
        self.pointerLocation = pointerLocation
        self.frontmostBundleIdentifier = frontmostBundleIdentifier
    }

    /// True while subscribed to the host's gesture stream.
    var isSubscribed: Bool { subscriptionID != nil }

    /// Ensures the gesture stream is subscribed exactly while the controller
    /// needs drag input. Calling this after every state change is idempotent;
    /// an idle, disabled, hidden, or interactive-less mask never subscribes
    /// (so the Multitouch driver is not kept awake).
    func start() {
        guard controller?.isDragInputNeeded == true else {
            stop()
            return
        }
        guard let service, subscriptionID == nil else { return }
        subscriptionID = service.subscribe(purpose: .gestures) { [weak self] event in
            Task { @MainActor in
                self?.handle(event)
            }
        }
    }

    func stop() {
        if let subscriptionID {
            service?.unsubscribe(subscriptionID)
            self.subscriptionID = nil
        }
        if let gesture = activeGesture {
            controller?.releaseTrackpadDrag(for: gesture.pageID)
        }
        contacts.removeAll()
        activeGesture = nil
    }

    /// Stores the host service and subscribes only once there is active
    /// demand. The host hands the service over before activation and again
    /// when devices appear, so an existing subscription is replaced cleanly.
    func setTrackpadInputService(_ service: any TrackpadInputService) {
        if let subscriptionID {
            self.service?.unsubscribe(subscriptionID)
            self.subscriptionID = nil
        }
        self.service = service
        start()
    }

    func trackpadInputPauseDidChange(_ isPaused: Bool) {
        if isPaused {
            WebMaskDiagnostics.log("trackpad gesture end reason=host-paused")
            // The mask may already have moved; commit before dropping the
            // gesture so the position is not lost.
            finishGesture()
            contacts.removeAll()
            activeGesture = nil
        }
        gesturesArePaused = isPaused
    }

    // MARK: - Frame handling

    private func handle(_ event: TrackpadSensorEvent) {
        switch event {
        case let .frame(frame):
            process(contacts: frame.contacts)
        case .interrupted:
            // A device switch or a cancelled stream must not strand the window
            // at a position that was never persisted.
            WebMaskDiagnostics.log("trackpad gesture end reason=interrupted")
            finishGesture()
            contacts.removeAll()
        }
    }

    private func process(contacts newContacts: [TrackpadSensorContact]) {
        guard !gesturesArePaused else { return }

        let previous = contacts
        contacts = Dictionary(
            uniqueKeysWithValues: newContacts.map { contact in
                (
                    contact.identifier,
                    CGPoint(
                        x: contact.x * Self.trackpadExtent,
                        y: contact.y * Self.trackpadExtent
                    )
                )
            }
        )

        guard contacts.count >= 3 else {
            if previous.count >= 3 {
                WebMaskDiagnostics.log("trackpad gesture end reason=fingers-lifted count=\(contacts.count)")
                finishGesture()
            }
            return
        }

        let centroid = Self.centroid(of: Array(contacts.values))
        let previousCentroid = Self.centroid(of: Array(previous.values))
        guard let centroid, let previousCentroid else { return }

        if activeGesture == nil {
            let deltaX = centroid.x - previousCentroid.x
            let deltaY = centroid.y - previousCentroid.y
            guard hypot(deltaX, deltaY) >= activationThreshold else { return }
            guard let pageID = pageIDUnderPointer(),
                  let pageView = controller?.pageView(for: pageID)
            else {
                return
            }
            // macOS translates a three-finger drag into mouse events. If the
            // pointer path already owns this gesture, let it drive.
            guard controller?.claimTrackpadDrag(for: pageID) == true else {
                WebMaskDiagnostics.log("trackpad gesture suppressed page=\(pageID.uuidString.prefix(8)) reason=pointer-owns-drag")
                return
            }
            activeGesture = Gesture(pageID: pageID, startOrigin: pageView.screenFrame.origin)
            lastPointerLocation = pointerLocation()
            WebMaskDiagnostics.log(
                "trackpad gesture start page=\(pageID.uuidString.prefix(8)) origin=\(pageView.screenFrame.origin) pointer=\(pointerLocation()) frontmost=\(frontmostBundleIdentifier() ?? "nil")"
            )
            return
        }

        guard var gesture = activeGesture else { return }

        // Prefer pointer travel when it exists: macOS translates a three-finger
        // drag into pointer movement, so following the pointer makes the gesture
        // feel exactly like a mouse drag. The finger centroid remains the source
        // when the system does not move the pointer (raw sensor input).
        let pointer = pointerLocation()
        let previousPointer = lastPointerLocation ?? pointer
        lastPointerLocation = pointer
        let pointerDeltaX = pointer.x - previousPointer.x
        let pointerDeltaY = pointer.y - previousPointer.y

        if hypot(pointerDeltaX, pointerDeltaY) > 0.5 {
            gesture.accumulatedX += Double(pointerDeltaX)
            gesture.accumulatedY += Double(pointerDeltaY)
        } else {
            gesture.accumulatedX += centroid.x - previousCentroid.x
            gesture.accumulatedY += centroid.y - previousCentroid.y
        }

        // Re-check on every frame. A gesture that started on the desktop can
        // end up under another app's window, and continuing to move the mask
        // there is the bug the user reported.
        guard isDesktopFrontmost() else {
            WebMaskDiagnostics.log("trackpad gesture end reason=not-desktop frontmost=\(frontmostBundleIdentifier() ?? "nil")")
            finishGesture()
            return
        }

        let origin = CGPoint(
            x: gesture.startOrigin.x + gesture.accumulatedX,
            y: gesture.startOrigin.y + gesture.accumulatedY
        )
        let clamped = clampedOrigin(origin, for: gesture.pageID)
        // If the mask hit an edge, fold the overshoot out of the accumulator so
        // reversing the fingers moves the mask immediately instead of first
        // retracing the invisible overshoot.
        if clamped.x != origin.x {
            gesture.accumulatedX += clamped.x - origin.x
        }
        if clamped.y != origin.y {
            gesture.accumulatedY += clamped.y - origin.y
        }
        controller?.movePageView(gesture.pageID, toScreenOrigin: clamped)
        frameCounter += 1
        if frameCounter % 12 == 0 {
            WebMaskDiagnostics.log(
                "trackpad move page=\(gesture.pageID.uuidString.prefix(8)) origin=\(clamped) accumulated=(\(round(gesture.accumulatedX)),\(round(gesture.accumulatedY))) contacts=\(contacts.count)"
            )
        }
        activeGesture = gesture
    }

    private var frameCounter = 0

    /// Commits the current gesture's position to the page configuration.
    private func finishGesture() {
        guard let gesture = activeGesture else { return }
        activeGesture = nil
        let origin = clampedOrigin(
            CGPoint(
                x: gesture.startOrigin.x + gesture.accumulatedX,
                y: gesture.startOrigin.y + gesture.accumulatedY
            ),
            for: gesture.pageID
        )
        WebMaskDiagnostics.log("trackpad commit page=\(gesture.pageID.uuidString.prefix(8)) origin=\(origin)")
        lastPointerLocation = nil
        controller?.releaseTrackpadDrag(for: gesture.pageID)
        store.update { configuration in
            guard let index = configuration.pages.firstIndex(where: { $0.id == gesture.pageID }) else { return }
            configuration.pages[index].positionPreset = .custom
            configuration.pages[index].offsetX = Double(origin.x)
            configuration.pages[index].offsetY = Double(origin.y)
        }
        // Reloading re-applies the committed origin and, because the controller
        // publishes a state change, refreshes the settings sliders so they show
        // exactly the position the gesture produced.
        controller?.reload()
        // The system's three-finger drag also selects text under the pointer;
        // drop that highlight so it does not linger on the mask.
        controller?.pageView(for: gesture.pageID)?.clearSelection()
    }

    /// The same clamp the window layout uses, so a gesture can never persist an
    /// origin outside the screen while the sliders only cover the inside.
    private func clampedOrigin(_ origin: CGPoint, for pageID: UUID) -> CGPoint {
        guard let controller else { return origin }
        let size = controller.pageView(for: pageID)?.screenFrame.size
            ?? controller.resolvedSize(for: pageID)
        let page = store.configuration.pages.first { $0.id == pageID } ?? WebMaskPage()
        return WebMaskGeometry.clampInside(
            origin: origin,
            size: size,
            in: controller.screenFrame(for: page)
        )
    }

    /// The page whose window currently sits under the pointer, but only when
    /// the user is looking at the desktop.
    ///
    /// Two conditions must hold:
    /// 1. The frontmost application is the Finder (the desktop itself). Any
    ///    other app being frontmost means the gesture is meant for that app.
    /// 2. The pointer is over one of the mask windows.
    ///
    /// `NSEvent.mouseLocation` is the reference point, not the trackpad
    /// centroid — the pointer is where the gesture starts, so it is what
    /// decides which window the user meant.
    private func pageIDUnderPointer() -> UUID? {
        guard isDesktopFrontmost() else { return nil }

        let location = pointerLocation()
        let configuration = store.configuration
        // Later pages render on top, so search from the end.
        for page in configuration.enabledPages.reversed() {
            // The page's own drag toggle must be on.
            guard page.isInteractive else { continue }
            guard let pageView = controller?.pageView(for: page.id) else { continue }
            if pageView.screenFrame.contains(location) {
                return page.id
            }
        }
        return nil
    }

    /// True when the desktop itself is frontmost.
    ///
    /// Checking the frontmost *application* rather than "is any window
    /// covering the pointer" is what makes this reliable: a three-finger
    /// gesture is a system-wide event, so without this check the mask would
    /// move while the user works in any other app.
    private func isDesktopFrontmost() -> Bool {
        frontmostBundleIdentifier() == "com.apple.finder"
    }

    private static func centroid(of points: [CGPoint]) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }
}
