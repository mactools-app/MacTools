import XCTest
import MacToolsPluginKit
@testable import AutoHideDockPlugin

@MainActor
final class AutoHideDockPluginTests: XCTestCase {
    func testInitialStateReflectsStateReader() {
        let plugin = AutoHideDockPlugin(
            commandRunner: MockDockCommandRunner(),
            stateReader: { true }
        )

        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.subtitle, "已开启")
    }

    func testAutomationPermissionIsReportedAsOnDemand() {
        let state = AutoHideDockPlugin(
            commandRunner: MockDockCommandRunner(),
            stateReader: { false }
        ).permissionState(for: "automation")

        XCTAssertFalse(state.isGranted)
        XCTAssertEqual(state.statusText, "按需确认")
        XCTAssertEqual(state.statusTone, .neutral)
    }

    func testSwitchUpdatesDockState() {
        let runner = MockDockCommandRunner()
        let plugin = AutoHideDockPlugin(commandRunner: runner, stateReader: { false })

        plugin.handleAction(.setSwitch(true))

        XCTAssertEqual(runner.calls, [true])
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testSwitchFailureKeepsStateAndReportsError() {
        let runner = MockDockCommandRunner(shouldFail: true)
        let plugin = AutoHideDockPlugin(commandRunner: runner, stateReader: { false })

        plugin.handleAction(.setSwitch(true))

        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertNotNil(plugin.rowState.errorMessage)
    }

    func testActionExecutesThroughSameDockMutation() async throws {
        let runner = MockDockCommandRunner()
        let plugin = AutoHideDockPlugin(commandRunner: runner, stateReader: { false })
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let handle = try plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )
        XCTAssertTrue(runner.calls.isEmpty)

        let result = await handle.result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(runner.calls, [true])
        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["toggle", "set-enabled"])
        XCTAssertEqual(plugin.actionCatalogEntries.first?.presentationState, .active)
    }

    func testSetEnabledActionAppliesExplicitValue() async throws {
        let runner = MockDockCommandRunner()
        let plugin = AutoHideDockPlugin(commandRunner: runner, stateReader: { true })
        let reference = ActionReference(
            key: ActionKey(providerID: "auto-hide-dock", actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(false)])
        )

        XCTAssertTrue(plugin.actionAvailability(for: reference).isAvailable)
        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(runner.calls, [false])
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testCancelledHandleDoesNotMutateDock() async throws {
        let runner = MockDockCommandRunner()
        let plugin = AutoHideDockPlugin(commandRunner: runner, stateReader: { false })
        let reference = ActionReference(
            key: ActionKey(providerID: "auto-hide-dock", actionID: "toggle")
        )

        let handle = try plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )
        handle.cancel()

        let result = await handle.result()
        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testActionFailureReportsRunnerErrorAndPreservesRealDockState() async throws {
        var actualState = false
        let runner = MockDockCommandRunner(
            error: NSError(
                domain: "AutoHideDockPluginTests",
                code: -1743,
                userInfo: [NSLocalizedDescriptionKey: "Automation denied for System Events."]
            )
        )
        let plugin = AutoHideDockPlugin(commandRunner: runner, stateReader: { actualState })
        let reference = ActionReference(
            key: ActionKey(providerID: "auto-hide-dock", actionID: "toggle")
        )

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .failed(message: "Automation denied for System Events."))
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.errorMessage, "Automation denied for System Events.")
        XCTAssertEqual(plugin.actionCatalogEntries.first?.presentationState, .inactive)

        actualState = true
        let resyncResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(resyncResult, .failed(message: "Automation denied for System Events."))
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.errorMessage, "Automation denied for System Events.")
    }
}

private final class MockDockCommandRunner: DockCommandRunning {
    let error: Error?
    private(set) var calls: [Bool] = []

    init(shouldFail: Bool = false) {
        self.error = shouldFail ? NSError(domain: "AutoHideDockPluginTests", code: 1) : nil
    }

    init(error: Error) {
        self.error = error
    }

    func setDockAutohide(_ isEnabled: Bool) throws {
        if let error {
            throw error
        }
        calls.append(isEnabled)
    }
}
