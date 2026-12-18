import XCTest
import MacToolsPluginKit
@testable import WebWallpaperPlugin

@MainActor
private final class TrackpadTestStore: WebMaskConfigurationStoring {
    var configuration: WebMaskConfiguration

    init(configuration: WebMaskConfiguration) {
        self.configuration = configuration
    }

    func update(_ transform: (inout WebMaskConfiguration) -> Void) {
        transform(&configuration)
    }

    func reset() {
        configuration = WebMaskConfiguration()
    }
}

@MainActor
private final class TrackpadTestPageView: NSView, WebMaskPageManaging {
    var pageID: UUID?
    var onContentSizeMeasured: ((CGSize) -> Void)?
    var onLoadFailed: ((String) -> Void)?
    var onProcessTerminated: (() -> Void)?

    /// Tests treat this view's frame as screen coordinates.
    var screenFrame: CGRect { frame }
    var isInteractive = false

    override init(frame: CGRect) {
        super.init(frame: NSRectFromCGRect(frame))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setScreenFrame(_ frame: CGRect) { self.frame = NSRectFromCGRect(frame) }
    func setInteractive(_ isInteractive: Bool) {}
    func applyOpacity(_ opacity: Double) {}
    func applyInvert(_ enabled: Bool) {}
    func load(page: WebMaskPage) {}
    func reload() {}
    func stopLoading() {}
    func clearSelection() {}
    func tearDown() {}
}

@MainActor
private final class TrackpadTestController: WebMaskControlling {
    var onStateChange: (() -> Void)?
    var snapshot: WebMaskSnapshot = .idle(
        state: .init(
            isEnabled: true,
            pageCount: 1,
            visibleCount: 1,
            isHidden: false,
            recoveryRemaining: nil
        )
    )
    var pages: [WebMaskPage] = []
    var isGloballyHidden = false
    var isDragInputNeeded = true
    var recoveryRemaining: TimeInterval?
    var windows: [UUID: TrackpadTestPageView] = [:]
    var screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    var size = CGSize(width: 600, height: 400)
    private(set) var reloadCount = 0

    func activate() {}
    func deactivate(reason: PluginDeactivationReason) {}
    func reload() { reloadCount += 1 }
    func refreshBatteryState() {}
    func setEnabled(_ isEnabled: Bool) {}
    func setPageEnabled(id: UUID, isEnabled: Bool) {}
    func addPage(_ page: WebMaskPage) -> Bool { false }
    func removePage(id: UUID) {}
    func updatePage(_ page: WebMaskPage) {}
    func movePage(from source: IndexSet, to destination: Int) {}
    func reorder(id: UUID, to destination: MoveDestination) {}
    func hideAll() {}
    func showAll() {}
    func reloadPage(id: UUID) {}
    func loadErrorMessage(for pageID: UUID) -> String? { nil }

    func pageView(for pageID: UUID) -> WebMaskPageManaging? {
        windows[pageID]
    }

    func movePageView(_ pageID: UUID, toScreenOrigin origin: CGPoint) {
        guard let pageView = windows[pageID] else { return }
        let clamped = WebMaskGeometry.clampInside(
            origin: origin,
            size: pageView.frame.size,
            in: screen
        )
        pageView.setScreenFrame(CGRect(origin: clamped, size: pageView.frame.size))
    }

    func screenFrame(for page: WebMaskPage) -> CGRect { _ = page; return screen }
    func resolvedSize(for pageID: UUID) -> CGSize { size }
    func resolvedSizeIfLoaded(for pageID: UUID) -> CGSize? { size }

    /// Returns false while the pointer path owns the drag, to verify gestures yield.
    var trackpadClaimSucceeds = true
    func claimPointerDrag() -> Bool { true }
    func releasePointerDrag() {}
    func claimTrackpadDrag(for pageID: UUID) -> Bool { trackpadClaimSucceeds }
    func releaseTrackpadDrag(for pageID: UUID) {}
    func refreshDisplayTopology() {}
}

@MainActor
private final class TrackpadTestService: TrackpadInputService {
    var devices: [TrackpadSensorDevice] = []
    var gesturesArePaused = false
    private var handler: (@Sendable (TrackpadSensorEvent) -> Void)?

    func subscribe(
        purpose: TrackpadInputPurpose,
        handler: @escaping @Sendable (TrackpadSensorEvent) -> Void
    ) -> UUID? {
        self.handler = handler
        return UUID()
    }

    func unsubscribe(_ subscriptionID: UUID) {
        handler = nil
    }

    func emit(_ frame: TrackpadSensorFrame) {
        handler?(.frame(frame))
    }

    func emitEvent(_ event: TrackpadSensorEvent) {
        handler?(event)
    }
}

@MainActor
final class WebMaskTrackpadControllerTests: XCTestCase {
    private var controller: TrackpadTestController!
    private var store: TrackpadTestStore!
    private var service: TrackpadTestService!
    private var trackpad: WebMaskTrackpadController!
    private var page: WebMaskPage!
    private var frontmostBundleID = "com.apple.finder"
    private var pointerPosition: CGPoint?

    override func setUp() {
        super.setUp()
        frontmostBundleID = "com.apple.finder"

        page = WebMaskPage(name: "trackpad", localPath: "/tmp/trackpad.html")
        page.sizeMode = .manual
        page.width = 600
        page.height = 400
        page.isInteractive = true
        page.positionPreset = .custom
        page.offsetX = 200
        page.offsetY = 300

        store = TrackpadTestStore(configuration: WebMaskConfiguration(isEnabled: true, pages: [page]))
        controller = TrackpadTestController()
        controller.pages = store.configuration.pages
        controller.windows[page.id] = TrackpadTestPageView(
            frame: CGRect(x: 200, y: 300, width: 600, height: 400)
        )
        service = TrackpadTestService()

        let frontmost = { [weak self] in self?.frontmostBundleID }
        trackpad = WebMaskTrackpadController(
            controller: controller,
            store: store,
            pointerLocation: { [weak self] in self?.pointerPosition ?? CGPoint(x: 400, y: 400) },
            frontmostBundleIdentifier: frontmost
        )
        trackpad.setTrackpadInputService(service)
    }

    override func tearDown() {
        trackpad = nil
        service = nil
        controller = nil
        store = nil
        page = nil
        super.tearDown()
    }

    /// Regression: the gesture stream is subscribed only while the controller
    /// has active drag demand; idle, disabled, or hidden masks release it.
    func testSubscriptionFollowsControllerDemand() {
        trackpad.stop()
        XCTAssertFalse(trackpad.isSubscribed)

        controller.isDragInputNeeded = false
        trackpad.start()
        XCTAssertFalse(trackpad.isSubscribed)

        controller.isDragInputNeeded = true
        trackpad.start()
        XCTAssertTrue(trackpad.isSubscribed)

        controller.isDragInputNeeded = false
        trackpad.start()
        XCTAssertFalse(trackpad.isSubscribed)

        let replacement = TrackpadTestService()
        trackpad.setTrackpadInputService(replacement)
        XCTAssertFalse(
            trackpad.isSubscribed,
            "handing over a service while idle must not subscribe"
        )

        controller.isDragInputNeeded = true
        trackpad.start()
        XCTAssertTrue(trackpad.isSubscribed)
    }

    /// A three-finger drag must move the window one point per point, and the
    /// persisted offset must equal the window's final origin so the position
    /// sliders show the same number.
    func testGestureMovesWindowAndPersistsMatchingOffset() async throws {
        try await seed(0.5, 0.5)
        // Ignore the first 20/10 of travel: this frame only arms the gesture.
        try await move(to: 0.5 + 20.0 / 1500.0, 0.5 + 10.0 / 1500.0)
        // Then move 80/50, which must be applied one-to-one.
        try await move(to: 0.5 + 100.0 / 1500.0, 0.5 + 60.0 / 1500.0)

        let window = try XCTUnwrap(controller.windows[page.id])
        XCTAssertEqual(window.frame.origin.x, 280, accuracy: 0.001)
        XCTAssertEqual(window.frame.origin.y, 350, accuracy: 0.001)

        try await finish()

        let stored = store.configuration.pages[0]
        XCTAssertEqual(stored.positionPreset, .custom)
        XCTAssertEqual(stored.offsetX, Double(window.frame.origin.x), accuracy: 0.001)
        XCTAssertEqual(stored.offsetY, Double(window.frame.origin.y), accuracy: 0.001)
        XCTAssertEqual(controller.reloadCount, 1, "the settings sliders must be refreshed")
    }

    /// macOS translates a three-finger drag into mouse events. When the pointer
    /// path already owns the gesture, the trackpad path must yield.
    func testGestureYieldsWhenPointerOwnsTheDrag() async throws {
        controller.trackpadClaimSucceeds = false
        try await seed(0.5, 0.5)
        try await move(to: 0.5 + 20.0 / 1500.0, 0.5 + 10.0 / 1500.0)
        try await move(to: 0.5 + 100.0 / 1500.0, 0.5 + 60.0 / 1500.0)

        let window = try XCTUnwrap(controller.windows[page.id])
        XCTAssertEqual(window.frame.origin.x, 200, accuracy: 0.001, "gestures must not move the window while the pointer owns the drag")
        XCTAssertEqual(window.frame.origin.y, 300, accuracy: 0.001)
    }

    /// Dragging past the edge must clamp both the window and the persisted    /// offset, so the slider maximum is exactly where the window stops.
    func testGestureClampsAtTheScreenEdge() async throws {
        try await seed(0.5, 0.5)
        try await move(to: 0.5 + 20.0 / 1500.0, 0.5 + 10.0 / 1500.0)
        try await move(to: 0.5 + 5000.0 / 1500.0, 0.5 + 5000.0 / 1500.0)

        let window = try XCTUnwrap(controller.windows[page.id])
        XCTAssertEqual(window.frame.maxX, controller.screen.maxX, accuracy: 0.001)
        XCTAssertEqual(window.frame.maxY, controller.screen.maxY, accuracy: 0.001)

        try await finish()

        let stored = store.configuration.pages[0]
        XCTAssertEqual(stored.offsetX, Double(controller.screen.width - 600), accuracy: 0.001)
        XCTAssertEqual(stored.offsetY, Double(controller.screen.height - 400), accuracy: 0.001)
    }

    /// Overshooting the edge and reversing must respond immediately instead of
    /// first retracing the invisible overshoot.
    func testReversingAfterOvershootMovesImmediately() async throws {
        try await seed(0.5, 0.5)
        try await move(to: 0.5 + 20.0 / 1500.0, 0.5)
        try await move(to: 0.5 + 5000.0 / 1500.0, 0.5)
        // Come back 10 points from the edge.
        try await move(to: 0.5 + 4990.0 / 1500.0, 0.5)

        let window = try XCTUnwrap(controller.windows[page.id])
        XCTAssertEqual(window.frame.maxX, controller.screen.maxX - 10, accuracy: 0.001)
    }

    /// With another app frontmost the gesture is not for the mask.
    func testGestureIsIgnoredWhenAnotherAppIsFrontmost() async throws {
        frontmostBundleID = "com.apple.Safari"
        try await seed(0.5, 0.5)
        try await move(to: 0.5 + 100.0 / 1500.0, 0.5 + 60.0 / 1500.0)

        let window = try XCTUnwrap(controller.windows[page.id])
        XCTAssertEqual(window.frame.origin, CGPoint(x: 200, y: 300))
    }

    /// Losing the desktop mid-gesture commits nothing beyond the last valid
    /// frame.
    func testLosingDesktopMidGestureStopsMoving() async throws {
        try await seed(0.5, 0.5)
        try await move(to: 0.5 + 20.0 / 1500.0, 0.5)
        try await move(to: 0.5 + 80.0 / 1500.0, 0.5)

        let before = try XCTUnwrap(controller.windows[page.id]).frame.origin
        frontmostBundleID = "com.apple.Safari"
        try await move(to: 0.5 + 200.0 / 1500.0, 0.5)

        let after = try XCTUnwrap(controller.windows[page.id]).frame.origin
        XCTAssertEqual(after, before)
    }

    /// An interrupted stream must persist the position the mask already has,
    /// otherwise the next reload snaps it back to the old place.
    func testInterruptionCommitsTheCurrentPosition() async throws {
        try await seed(0.5, 0.5)
        try await move(to: 0.5 + 20.0 / 1500.0, 0.5)
        try await move(to: 0.5 + 90.0 / 1500.0, 0.5)

        let origin = try XCTUnwrap(controller.windows[page.id]).frame.origin
        service.emitEvent(.interrupted)
        try await settle()

        let stored = store.configuration.pages[0]
        XCTAssertEqual(stored.offsetX, Double(origin.x), accuracy: 0.001)
        XCTAssertEqual(stored.offsetY, Double(origin.y), accuracy: 0.001)
        XCTAssertEqual(controller.reloadCount, 1)
    }

    /// Pausing the gesture stream (weighing mode) must also commit.
    func testPausingCommitsTheCurrentPosition() async throws {
        try await seed(0.5, 0.5)
        try await move(to: 0.5 + 20.0 / 1500.0, 0.5)
        try await move(to: 0.5 + 90.0 / 1500.0, 0.5)

        let origin = try XCTUnwrap(controller.windows[page.id]).frame.origin
        trackpad.trackpadInputPauseDidChange(true)
        try await settle()

        let stored = store.configuration.pages[0]
        XCTAssertEqual(stored.offsetX, Double(origin.x), accuracy: 0.001)
        XCTAssertEqual(stored.offsetY, Double(origin.y), accuracy: 0.001)
    }

    /// With three-finger drag enabled the system moves the pointer too; the
    /// gesture follows pointer travel 1:1 like a mouse drag instead of finger travel.
    func testPointerTravelDrivesTheGestureWhenAvailable() async throws {
        pointerPosition = CGPoint(x: 400, y: 400)
        try await seed(0.5, 0.5)
        // Finger travel arms the gesture; this frame does not move the page.
        try await move(to: 0.5 + 20.0 / 1500.0, 0.5 + 10.0 / 1500.0)

        // Fingers then rest while the pointer moves by (30, 15) per frame.
        for _ in 0..<3 {
            let base = pointerPosition ?? CGPoint(x: 400, y: 400)
            pointerPosition = CGPoint(x: base.x + 30, y: base.y + 15)
            service.emit(frame(0.5 + 20.0 / 1500.0, 0.5 + 10.0 / 1500.0))
            try await settle()
        }

        let window = try XCTUnwrap(controller.windows[page.id])
        XCTAssertEqual(window.frame.origin.x, 290, accuracy: 0.001, "should follow pointer travel")
        XCTAssertEqual(window.frame.origin.y, 345, accuracy: 0.001)
    }

    /// When the pointer does not move (no accessibility translation) finger travel still moves the page.
    func testFingerTravelStillUsedWhenPointerDoesNotMove() async throws {
        pointerPosition = CGPoint(x: 400, y: 400)
        try await seed(0.5, 0.5)
        try await move(to: 0.5 + 20.0 / 1500.0, 0.5 + 10.0 / 1500.0)
        try await move(to: 0.5 + 100.0 / 1500.0, 0.5 + 60.0 / 1500.0)

        let window = try XCTUnwrap(controller.windows[page.id])
        XCTAssertEqual(window.frame.origin.x, 280, accuracy: 0.001)
        XCTAssertEqual(window.frame.origin.y, 350, accuracy: 0.001)
    }

    // MARK: - Helpers

    private func seed(_ x: Double, _ y: Double) async throws {
        service.emit(frame(x, y))
        try await settle()
    }

    private func move(to x: Double, _ y: Double) async throws {
        service.emit(frame(x, y))
        try await settle()
    }

    private func finish() async throws {
        service.emit(TrackpadSensorFrame(deviceID: 1, timestamp: 2, contacts: []))
        try await settle()
    }

    private func frame(_ x: Double, _ y: Double) -> TrackpadSensorFrame {
        TrackpadSensorFrame(
            deviceID: 1,
            timestamp: 1,
            contacts: (1...3).map {
                TrackpadSensorContact(identifier: $0, x: x, y: y)
            }
        )
    }

    private func settle() async throws {
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}
