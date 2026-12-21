import AppKit

/// Handles page dragging through global mouse events.
///
/// Why not the window's own `mouseDown`: desktop-level windows are usually not
/// the key window, so the first click often only activates the window and never
/// reaches the view (new pages especially). A global monitor does not depend on
/// window state, and the hit test stays in our hands.
///
/// Misclick protection: a drag is only taken over while the pointer is inside a
/// page that allows dragging and the point is not covered by another app's
/// window; otherwise the event is left to the window underneath.
@MainActor
final class WebMaskDragCoordinator {
    /// Called on every drag frame (page id + target screen origin).
    var onDragChanged: ((UUID, CGPoint) -> Void)?
    /// Called when a drag that actually moved a page ends.
    var onDragEnded: ((UUID, CGPoint) -> Void)?

    /// Current screen frame of a page.
    var frameProvider: (UUID) -> CGRect = { _ in .zero }
    /// Whether a page allows dragging.
    var interactionProvider: (UUID) -> Bool = { _ in false }
    /// Every page id that may be dragged, in front-to-back order.
    var pageIDsProvider: () -> [UUID] = { [] }
    /// Whether another app's window covers the point (transparent overlays do not count).
    var coverageProvider: (CGPoint) -> Bool = { _ in false }

    private var monitor: Any?
    private var draggingPageID: UUID?
    private var startPointer = CGPoint.zero
    private var startOrigin = CGPoint.zero
    private var lastTarget = CGPoint.zero
    private var hasMoved = false

    /// True while the global mouse monitor is installed.
    var isMonitoring: Bool { monitor != nil }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            // Global monitor events arrive on the main thread. Handling them
            // inline keeps down/drag/up in order; only hop if that ever changes.
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handle(event)
                }
            } else {
                Task { @MainActor in
                    self?.handle(event)
                }
            }
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        cancelDrag()
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            begin(at: NSEvent.mouseLocation)
        case .leftMouseDragged:
            guard draggingPageID != nil else { return }
            drag(to: NSEvent.mouseLocation)
        case .leftMouseUp:
            guard draggingPageID != nil else { return }
            finish()
        default:
            break
        }
    }

    /// Set by the controller: a trackpad gesture may already own this drag.
    /// Called only after a hit test found an interactive page.
    var canStartPointerDrag: (() -> Bool)?
    /// Called once whenever an active pointer session ends, so ownership is released.
    var onPointerSessionEnded: (() -> Void)?

    /// Global-monitor entry: only takes over when nothing else covers the point.
    func begin(at point: CGPoint) {
        // The page window's own mouse events and the global monitor can both
        // report the same press; only the first one may open a session.
        guard draggingPageID == nil else { return }
        let covered = coverageProvider(point)
        WebMaskDiagnostics.log("begin point=\(point) covered=\(covered) pages=[\(pageSummaries())]")
        guard !covered else { return }
        startDrag(at: point, source: "monitor")
    }

    /// Window entry: the system already delivered this press to the page, so no
    /// coverage guess is needed (and none is possible without stealing clicks).
    func beginFromWindow(at point: CGPoint) {
        guard draggingPageID == nil else { return }
        startDrag(at: point, source: "window")
    }

    private func startDrag(at point: CGPoint, source: String) {
        // Later pages render on top, so hit-test from the end of the list:
        // dragging an overlap must move the page the user can actually see.
        guard let hit = interactivePage(at: point) else { return }
        // Claim the drag only after a page matched, so a press on uncovered
        // desktop never leaves a stale owner behind.
        guard canStartPointerDrag?() ?? true else { return }
        draggingPageID = hit.id
        startPointer = point
        startOrigin = hit.frame.origin
        // A click without movement must not emit a stale target; start from the
        // page's current origin and only persist once the pointer actually moved.
        lastTarget = hit.frame.origin
        hasMoved = false
        WebMaskDiagnostics.log("drag start source=\(source) page=\(hit.id.uuidString.prefix(8))")
    }

    private func interactivePage(at point: CGPoint) -> (id: UUID, frame: CGRect)? {
        for pageID in pageIDsProvider().reversed() {
            guard interactionProvider(pageID) else { continue }
            let frame = frameProvider(pageID)
            guard frame.contains(point) else { continue }
            return (pageID, frame)
        }
        return nil
    }

    func drag(to point: CGPoint) {
        guard let pageID = draggingPageID else { return }
        let target = CGPoint(x: startOrigin.x + point.x - startPointer.x,
                             y: startOrigin.y + point.y - startPointer.y)
        guard target != lastTarget else { return }
        lastTarget = target
        hasMoved = true
        onDragChanged?(pageID, target)
    }

    func finish() {
        guard let pageID = draggingPageID else { return }
        let target = lastTarget
        let moved = hasMoved
        cancelDrag()
        if moved {
            onDragEnded?(pageID, target)
        }
    }

    private func cancelDrag() {
        guard draggingPageID != nil else { return }
        draggingPageID = nil
        hasMoved = false
        onPointerSessionEnded?()
    }

    /// One line per page: id, drag permission, and current screen frame.
    private func pageSummaries() -> String {
        pageIDsProvider().map { id in
            "\(id.uuidString.prefix(8)) interactive=\(interactionProvider(id)) frame=\(frameProvider(id))"
        }.joined(separator: " ; ")
    }
}
