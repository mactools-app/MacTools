import XCTest
@testable import WebWallpaperPlugin

/// Global drag coordinator: hit testing, incremental movement, and commit on end.
@MainActor
final class WebMaskDragCoordinatorTests: XCTestCase {

    private var coordinator: WebMaskDragCoordinator!
    private var frames: [UUID: CGRect] = [:]
    private var interactive: Set<UUID> = []
    private var covered: Set<CGPoint> = []
    private var ids: [UUID] = []

    override func setUp() {
        super.setUp()
        coordinator = WebMaskDragCoordinator()
        coordinator.frameProvider = { [weak self] in self?.frames[$0] ?? .zero }
        coordinator.interactionProvider = { [weak self] in self?.interactive.contains($0) ?? false }
        coordinator.pageIDsProvider = { [weak self] in self?.ids ?? [] }
        coordinator.coverageProvider = { [weak self] in self?.covered.contains($0) ?? false }
    }

    override func tearDown() {
        coordinator.stop()
        coordinator = nil
        super.tearDown()
    }

    private let pageA = UUID()
    private let pageB = UUID()

    func testStartsDraggingAnInteractivePageUnderThePointer() {
        ids = [pageA, pageB]
        frames = [pageA: CGRect(x: 100, y: 100, width: 300, height: 200),
                  pageB: CGRect(x: 500, y: 100, width: 300, height: 200)]
        interactive = [pageA]

        coordinator.begin(at: CGPoint(x: 150, y: 150))

        var moved: CGPoint?
        coordinator.onDragChanged = { _, origin in moved = origin }
        coordinator.drag(to: CGPoint(x: 250, y: 200))
        XCTAssertEqual(moved, CGPoint(x: 200, y: 150))

        var ended: (UUID, CGPoint)?
        coordinator.onDragEnded = { id, origin in ended = (id, origin) }
        coordinator.finish()
        XCTAssertEqual(ended?.0, pageA)
        XCTAssertEqual(ended?.1, CGPoint(x: 200, y: 150))
    }

    func testIgnoredWhenAnotherWindowCoversThePoint() {
        ids = [pageA]
        frames = [pageA: CGRect(x: 100, y: 100, width: 300, height: 200)]
        interactive = [pageA]
        covered = [CGPoint(x: 150, y: 150)]

        coordinator.begin(at: CGPoint(x: 150, y: 150))
        var changed = false
        coordinator.onDragChanged = { _, _ in changed = true }
        coordinator.drag(to: CGPoint(x: 250, y: 200))
        XCTAssertFalse(changed)

        // No end callback without an active drag
        var ended = false
        coordinator.onDragEnded = { _, _ in ended = true }
        coordinator.finish()
        XCTAssertFalse(ended)
    }

    func testTopmostOverlappingPageWinsTheDrag() {
        // Later pages render on top, so hit testing must run back to front.
        ids = [pageA, pageB]
        frames = [pageA: CGRect(x: 100, y: 100, width: 300, height: 200),
                  pageB: CGRect(x: 120, y: 120, width: 300, height: 200)]
        interactive = [pageA, pageB]

        var ended: (UUID, CGPoint)?
        coordinator.onDragEnded = { id, origin in ended = (id, origin) }
        coordinator.begin(at: CGPoint(x: 150, y: 150))
        coordinator.drag(to: CGPoint(x: 160, y: 160))
        coordinator.finish()

        XCTAssertEqual(ended?.0, pageB, "重叠时应拖动最上层（列表末尾）的页面")
    }

    func testNonInteractivePagesNeverCaptureTheDrag() {
        ids = [pageA]
        frames = [pageA: CGRect(x: 100, y: 100, width: 300, height: 200)]
        interactive = []

        coordinator.begin(at: CGPoint(x: 150, y: 150))
        var changed = false
        coordinator.onDragChanged = { _, _ in changed = true }
        coordinator.drag(to: CGPoint(x: 250, y: 200))
        XCTAssertFalse(changed)
    }

    func testMissesSkipCoverageProvider() {
        ids = [pageA]
        frames = [pageA: CGRect(x: 100, y: 100, width: 300, height: 200)]
        interactive = []
        var coverageCalls = 0
        coordinator.coverageProvider = { _ in
            coverageCalls += 1
            return false
        }

        coordinator.begin(at: CGPoint(x: 150, y: 150))
        XCTAssertEqual(coverageCalls, 0)
    }

    func testDragsOutsideThePageStillMoveIt() {
        ids = [pageA]
        frames = [pageA: CGRect(x: 100, y: 100, width: 300, height: 200)]
        interactive = [pageA]

        coordinator.begin(at: CGPoint(x: 200, y: 150))
        var moved: CGPoint?
        coordinator.onDragChanged = { _, origin in moved = origin }
        coordinator.drag(to: CGPoint(x: 600, y: 400))
        XCTAssertEqual(moved, CGPoint(x: 500, y: 350))
    }

    /// The page window's own press is authoritative: it already reached us, so a
    /// covering window (including invisible overlays) must not block the drag.
    func testWindowPressStartsDraggingEvenWhenAnotherWindowCoversThePoint() {
        ids = [pageA]
        frames = [pageA: CGRect(x: 100, y: 100, width: 300, height: 200)]
        interactive = [pageA]
        covered = [CGPoint(x: 150, y: 150)]

        coordinator.beginFromWindow(at: CGPoint(x: 150, y: 150))

        var moved: CGPoint?
        coordinator.onDragChanged = { _, origin in moved = origin }
        coordinator.drag(to: CGPoint(x: 250, y: 200))
        XCTAssertEqual(moved, CGPoint(x: 200, y: 150))

        var ended: (UUID, CGPoint)?
        coordinator.onDragEnded = { id, origin in ended = (id, origin) }
        coordinator.finish()
        XCTAssertEqual(ended?.0, pageA)
    }

    /// A second report of the same press (window plus global monitor) must not
    /// restart the session and lose the pointer offset.
    func testSecondReportOfSamePressIsIgnored() {
        ids = [pageA]
        frames = [pageA: CGRect(x: 100, y: 100, width: 300, height: 200)]
        interactive = [pageA]

        coordinator.beginFromWindow(at: CGPoint(x: 150, y: 150))
        coordinator.begin(at: CGPoint(x: 150, y: 150))

        var moved: CGPoint?
        coordinator.onDragChanged = { _, origin in moved = origin }
        coordinator.drag(to: CGPoint(x: 250, y: 200))
        XCTAssertEqual(moved, CGPoint(x: 200, y: 150), "重复上报不应重置起点")
    }

    /// The window path still respects per-page drag permission and page bounds.
    func testWindowPressRespectsInteractionAndBounds() {
        ids = [pageA]
        frames = [pageA: CGRect(x: 100, y: 100, width: 300, height: 200)]
        interactive = []

        coordinator.beginFromWindow(at: CGPoint(x: 150, y: 150))
        var changed = false
        coordinator.onDragChanged = { _, _ in changed = true }
        coordinator.drag(to: CGPoint(x: 250, y: 200))
        XCTAssertFalse(changed)

        interactive = [pageA]
        coordinator.beginFromWindow(at: CGPoint(x: 900, y: 900))
        coordinator.drag(to: CGPoint(x: 950, y: 950))
        XCTAssertFalse(changed, "a press outside the page must not start a drag")
    }

    /// Regression: a plain click on an interactive page must not emit a stale
    /// drag endpoint, and must not move the page.
    func testClickWithoutMovementDoesNotEmitDragEnded() {
        ids = [pageA, pageB]
        frames = [
            pageA: CGRect(x: 100, y: 100, width: 300, height: 200),
            pageB: CGRect(x: 500, y: 100, width: 300, height: 200),
        ]
        interactive = [pageA, pageB]

        var ended: [(UUID, CGPoint)] = []
        coordinator.onDragEnded = { ended.append(($0, $1)) }
        var changed = false
        coordinator.onDragChanged = { _, _ in changed = true }

        // Start and finish with real movement to leave a non-zero endpoint behind.
        coordinator.begin(at: CGPoint(x: 150, y: 150))
        coordinator.drag(to: CGPoint(x: 230, y: 210))
        coordinator.finish()
        XCTAssertEqual(ended.last?.0, pageA)
        XCTAssertEqual(ended.last?.1, CGPoint(x: 180, y: 160))

        // A second click on another page must neither move nor persist a stale endpoint.
        coordinator.begin(at: CGPoint(x: 550, y: 150))
        coordinator.finish()
        XCTAssertEqual(ended.count, 1, "a click without movement must not finish a drag")
        XCTAssertTrue(changed)
    }

    /// Regression: a press that misses every interactive page must not claim
    /// drag ownership; otherwise every later drag is rejected.
    func testPressOutsideInteractivePagesDoesNotClaimOwnership() {
        ids = [pageA, pageB]
        frames = [
            pageA: CGRect(x: 100, y: 100, width: 300, height: 200),
            pageB: CGRect(x: 500, y: 100, width: 300, height: 200),
        ]
        interactive = [pageA]

        var owner: UUID?
        coordinator.canStartPointerDrag = { [weak self] in
            guard let self, owner == nil else { return false }
            owner = self.pageA
            return true
        }
        coordinator.onPointerSessionEnded = { owner = nil }

        // Uncovered desktop click: no hit, no ownership claim.
        coordinator.begin(at: CGPoint(x: 50, y: 50))
        coordinator.finish()
        XCTAssertNil(owner, "a click on the desktop must not claim the drag session")

        // Non-interactive page click: same.
        coordinator.begin(at: CGPoint(x: 550, y: 150))
        coordinator.finish()
        XCTAssertNil(owner, "a click on a non-interactive page must not claim the drag session")

        // A later interactive press still works.
        coordinator.begin(at: CGPoint(x: 150, y: 150))
        XCTAssertEqual(owner, pageA)
        coordinator.finish()
        XCTAssertNil(owner, "ending a session must release ownership")

        // Stopping mid-drag must also release ownership.
        coordinator.begin(at: CGPoint(x: 150, y: 150))
        XCTAssertEqual(owner, pageA)
        coordinator.drag(to: CGPoint(x: 180, y: 180))
        coordinator.stop()
        XCTAssertNil(owner, "stopping mid-drag must release ownership")

        // And the next press is accepted again.
        coordinator.begin(at: CGPoint(x: 150, y: 150))
        XCTAssertEqual(owner, pageA)
    }
}
