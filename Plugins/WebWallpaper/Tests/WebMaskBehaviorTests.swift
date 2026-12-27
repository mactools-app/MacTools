import XCTest
import MacToolsPluginKit
@testable import WebWallpaperPlugin

@MainActor
private final class StubBatteryMonitor: WebMaskBatteryMonitoring {
    var isOnBattery = false
}

@MainActor
private final class BehaviorStoreSpy: WebMaskConfigurationStoring {
    var configuration: WebMaskConfiguration
    init(configuration: WebMaskConfiguration = WebMaskConfiguration()) {
        self.configuration = configuration
    }
    func update(_ transform: (inout WebMaskConfiguration) -> Void) { transform(&configuration) }
    func reset() { configuration = WebMaskConfiguration() }
}

@MainActor
private final class BehaviorScreenProvider: WebMaskScreenProviding {
    var displayList: [WebMaskDisplay] = []
    func currentScreenFrame(for configuration: WebMaskConfiguration) -> CGRect {
        _ = configuration
        return displayList.first?.frame ?? .zero
    }
    func displays() -> [WebMaskDisplay] { displayList }
}

/// Behaviour switches: automatic recovery and battery suspension.
@MainActor
final class WebMaskBehaviorTests: XCTestCase {

    private var store: BehaviorStoreSpy!
    private var battery: StubBatteryMonitor!
    private var controller: WebMaskController!

    override func setUp() {
        super.setUp()
        store = BehaviorStoreSpy()
        battery = StubBatteryMonitor()
        controller = WebMaskController(
            store: store,
            batteryMonitoring: battery,
            localization: PluginLocalization(bundle: .main)
        )
    }

    override func tearDown() {
        controller.deactivate(reason: .disabled)
        controller = nil
        battery = nil
        store = nil
        super.tearDown()
    }

    /// "Immediate" must really restore; interval == 0 used to be treated as "never".
    func testImmediateRecoveryShowsAgain() async throws {
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [], recoveryInterval: 0)
        controller.activate()

        controller.hideAll()
        XCTAssertTrue(controller.isGloballyHidden)

        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertFalse(controller.isGloballyHidden, "「立即」应在很短时间内自动恢复")
    }

    /// "Never" must not restore automatically.
    func testNeverRecoveryKeepsHidden() async throws {
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [], recoveryInterval: -1)
        controller.activate()

        controller.hideAll()
        XCTAssertTrue(controller.isGloballyHidden)

        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertTrue(controller.isGloballyHidden)
    }

    /// Hide on battery power and restore after reconnecting power.
    func testSuspendOnBatteryHidesAndRestores() {
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [], suspendOnBattery: true)
        controller.activate()

        battery.isOnBattery = true
        controller.evaluateBatteryState()
        XCTAssertTrue(controller.isGloballyHidden)

        battery.isOnBattery = false
        controller.evaluateBatteryState()
        XCTAssertFalse(controller.isGloballyHidden)
    }

    /// Turning off "Disable on battery" must stop hiding for battery power.
    func testBatterySuspendCanBeDisabled() {
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [], suspendOnBattery: false)
        controller.activate()

        battery.isOnBattery = true
        controller.evaluateBatteryState()
        XCTAssertFalse(controller.isGloballyHidden)
    }

    /// Regression: toggling the preference must take effect immediately even
    /// though demand-gated polling is stopped once the option is turned off.
    func testChangingBatterySuspendPreferenceAppliesImmediately() {
        var page = WebMaskPage(name: "battery", localPath: "/tmp/webmask-battery-test.html")
        page.sizeMode = .manual
        page.width = 480
        page.height = 320
        store.configuration = WebMaskConfiguration(
            isEnabled: true,
            pages: [page],
            suspendOnBattery: true
        )
        battery.isOnBattery = true
        controller.activate()
        XCTAssertTrue(controller.isGloballyHidden)

        store.update { $0.suspendOnBattery = false }
        controller.refreshBatteryState()
        XCTAssertFalse(controller.isGloballyHidden, "turning off battery suspension must restore pages")
        XCTAssertFalse(controller.isBatteryPollingActive)

        store.update { $0.suspendOnBattery = true }
        controller.refreshBatteryState()
        XCTAssertTrue(controller.isGloballyHidden, "turning battery suspension back on must hide on battery")
        XCTAssertTrue(controller.isBatteryPollingActive)
    }

    /// The global window list uses a top-left origin while the pointer uses a bottom-left origin.
    func testWindowListCoordinateConversionFlipsVertically() {
        let converted = WebMaskController.windowListPoint(
            from: CGPoint(x: 120, y: 100),
            primaryHeight: 982
        )
        XCTAssertEqual(converted, CGPoint(x: 120, y: 882))
    }

    /// When the pointer claims the session first the three-finger gesture yields; after release the next gesture can take over.
    func testDragOwnershipIsExclusiveAndReleased() {
        XCTAssertTrue(controller.claimPointerDrag())
        XCTAssertFalse(controller.claimTrackpadDrag(for: UUID()), "指针占用中，手势不能开始")
        controller.releasePointerDrag()
        let page = UUID()
        XCTAssertTrue(controller.claimTrackpadDrag(for: page))
        controller.releaseTrackpadDrag(for: page)
        XCTAssertTrue(controller.claimPointerDrag(), "释放后应可再次接管")
    }

    /// After the user manually shows the mask on battery power, the next poll must not hide it again immediately.
    func testManualShowDuringBatteryIsNotReHiddenByPoll() {
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [], suspendOnBattery: true)
        battery.isOnBattery = true
        controller.activate()
        XCTAssertTrue(controller.isGloballyHidden)

        controller.showAll()
        controller.evaluateBatteryState()
        XCTAssertFalse(controller.isGloballyHidden, "手动显示后轮询不应再次隐藏")
    }

    /// Manual hiding and battery hiding are independent: reconnecting power only clears the battery reason.
    func testPluggingInKeepsManualHide() {
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [], suspendOnBattery: true)
        controller.activate()
        controller.hideAll()

        battery.isOnBattery = true
        controller.evaluateBatteryState()
        battery.isOnBattery = false
        controller.evaluateBatteryState()

        XCTAssertTrue(controller.isGloballyHidden, "插电不应解除用户的手动隐藏")
    }

    /// Manually hiding while battery-hidden stays hidden after reconnecting power; only an explicit show restores it.
    func testManualHideDuringBatterySurvivesPlugIn() {
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [], suspendOnBattery: true)
        battery.isOnBattery = true
        controller.activate()
        XCTAssertTrue(controller.isGloballyHidden)

        controller.hideAll()
        battery.isOnBattery = false
        controller.evaluateBatteryState()
        XCTAssertTrue(controller.isGloballyHidden)

        controller.showAll()
        XCTAssertFalse(controller.isGloballyHidden)
    }

    /// Disabling a page must stop its auto-refresh timer instead of leaving it spinning.
    func testDisablingPageStopsItsRefreshTimer() async throws {
        var page = WebMaskPage(name: "slow", localPath: "/tmp/webmask-sleep-test.html")
        page.sizeMode = .manual
        page.width = 480
        page.height = 320
        page.refreshInterval = 3600
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])

        controller.activate()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(controller.hasScheduledRefreshTimer(for: page.id))

        controller.setPageEnabled(id: page.id, isEnabled: false)
        XCTAssertFalse(
            controller.hasScheduledRefreshTimer(for: page.id),
            "禁用页面后旧定时器仍在，会持续空转并耗电"
        )
    }

    /// System/display sleep pauses auto-refresh and wake resumes it.
    func testRefreshTimersPauseDuringSleepAndResumeOnWake() async throws {
        var page = WebMaskPage(name: "slow", localPath: "/tmp/webmask-sleep-test.html")
        page.sizeMode = .manual
        page.width = 480
        page.height = 320
        page.refreshInterval = 3600
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])

        controller.activate()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(controller.hasScheduledRefreshTimer(for: page.id), "激活后应已排定刷新定时器")

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(controller.hasScheduledRefreshTimer(for: page.id), "睡眠期间应暂停刷新")
        XCTAssertEqual(controller.managedPageCount, 0)

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(controller.hasScheduledRefreshTimer(for: page.id), "唤醒后应恢复刷新")
        XCTAssertEqual(controller.managedPageCount, 1)
    }

    /// Regression: refresh timers must be recreated after hide/show, battery
    /// suspension/resume, and disable/enable, and never run while inactive.
    func testRefreshTimerIsRecreatedAfterPresentationChanges() async throws {
        var page = WebMaskPage(name: "slow", localPath: "/tmp/webmask-refresh-test.html")
        page.sizeMode = .manual
        page.width = 480
        page.height = 320
        page.refreshInterval = 3600
        store.configuration = WebMaskConfiguration(
            isEnabled: true,
            pages: [page],
            suspendOnBattery: true
        )

        controller.activate()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(controller.hasScheduledRefreshTimer(for: page.id))

        controller.hideAll()
        XCTAssertTrue(controller.isGloballyHidden)
        XCTAssertFalse(controller.hasScheduledRefreshTimer(for: page.id))
        controller.showAll()
        XCTAssertTrue(
            controller.hasScheduledRefreshTimer(for: page.id),
            "hide/show must recreate the refresh timer"
        )

        battery.isOnBattery = true
        controller.evaluateBatteryState()
        XCTAssertTrue(controller.isGloballyHidden)
        XCTAssertFalse(controller.hasScheduledRefreshTimer(for: page.id))
        battery.isOnBattery = false
        controller.evaluateBatteryState()
        XCTAssertTrue(
            controller.hasScheduledRefreshTimer(for: page.id),
            "battery resume must recreate the refresh timer"
        )

        controller.setEnabled(false)
        XCTAssertFalse(controller.hasScheduledRefreshTimer(for: page.id))
        controller.updatePage(page)
        XCTAssertFalse(
            controller.hasScheduledRefreshTimer(for: page.id),
            "editing a page while disabled must not schedule a timer"
        )
        controller.setEnabled(true)
        XCTAssertTrue(
            controller.hasScheduledRefreshTimer(for: page.id),
            "re-enabling must recreate the refresh timer"
        )
    }

    /// Regression: a hidden mask with a pending recovery must report the
    /// remaining countdown, and clearing the hide must clear it.
    func testRecoveryRemainingIsReportedWhileHidden() throws {
        store.configuration = WebMaskConfiguration(
            isEnabled: true,
            pages: [],
            recoveryInterval: 10
        )
        controller.activate()
        controller.hideAll()

        let remaining = try XCTUnwrap(controller.recoveryRemaining)
        XCTAssertGreaterThan(remaining, 0)
        XCTAssertLessThanOrEqual(remaining, 10)

        controller.showAll()
        XCTAssertNil(controller.recoveryRemaining)
    }

    /// Regression: ambient monitors run only while the controller is active,
    /// enabled, visible, and has demand; drag monitoring also needs an enabled
    /// interactive page while the battery timer also requires its preference.
    func testAmbientMonitorsFollowDemand() {
        var page = WebMaskPage(name: "passive", localPath: "/tmp/webmask-monitor-test.html")
        page.isInteractive = false
        store.configuration = WebMaskConfiguration(
            isEnabled: false,
            pages: [page],
            suspendOnBattery: true
        )

        controller.activate()
        XCTAssertFalse(controller.isPointerMonitoringActive)
        XCTAssertFalse(controller.isBatteryPollingActive)

        controller.setEnabled(true)
        XCTAssertFalse(
            controller.isPointerMonitoringActive,
            "a passive-only mask must not install the pointer monitor"
        )
        XCTAssertTrue(controller.isBatteryPollingActive)

        page.isInteractive = true
        controller.updatePage(page)
        XCTAssertTrue(controller.isPointerMonitoringActive)

        controller.hideAll()
        XCTAssertTrue(controller.isGloballyHidden)
        XCTAssertFalse(controller.isPointerMonitoringActive)
        XCTAssertFalse(controller.isBatteryPollingActive)

        controller.showAll()
        XCTAssertTrue(controller.isPointerMonitoringActive)
        XCTAssertTrue(controller.isBatteryPollingActive)

        controller.setEnabled(false)
        XCTAssertFalse(controller.isPointerMonitoringActive)
        XCTAssertFalse(controller.isBatteryPollingActive)

        controller.setEnabled(true)
        XCTAssertTrue(controller.isPointerMonitoringActive)
        controller.deactivate(reason: .disabled)
        XCTAssertFalse(controller.isPointerMonitoringActive)
        XCTAssertFalse(controller.isBatteryPollingActive)
    }

    /// Regression: the controller must resolve the display stored for the
    /// page, not always the primary display.
    func testScreenFrameResolvesThePagesDisplay() {
        let main = WebMaskDisplay(id: "main", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let second = WebMaskDisplay(
            id: "second",
            frame: CGRect(x: 1728, y: -300, width: 1920, height: 1080)
        )
        let screens = BehaviorScreenProvider()
        screens.displayList = [main, second]

        var page = WebMaskPage(name: "external", localPath: "/tmp/webmask-external.html")
        page.screenID = "second"
        page.sizeMode = .manual
        page.width = 600
        page.height = 400
        page.offsetX = 1728 + 100
        page.offsetY = -300 + 50
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])

        let external = WebMaskController(
            store: store,
            screenProviding: screens,
            batteryMonitoring: battery,
            localization: PluginLocalization(bundle: .main)
        )
        XCTAssertEqual(external.screenFrame(for: page), second.frame)
        XCTAssertEqual(external.resolvedSize(for: page.id), CGSize(width: 600, height: 400))
    }
}
