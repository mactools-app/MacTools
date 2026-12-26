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

    func testInvalidCanonicalActionReferencesAreRejectedWithoutMutation() async throws {
        let runner = MockDockCommandRunner()
        let plugin = AutoHideDockPlugin(commandRunner: runner, stateReader: { false })

        let invalidReferences: [ActionReference] = [
            ActionReference(key: ActionKey(providerID: "other", actionID: "toggle")),
            ActionReference(key: ActionKey(providerID: "auto-hide-dock", actionID: "unknown")),
            ActionReference(
                key: ActionKey(providerID: "auto-hide-dock", actionID: "toggle"),
                schemaVersion: 2
            ),
            ActionReference(
                key: ActionKey(providerID: "auto-hide-dock", actionID: "set-enabled"),
                schemaVersion: 0,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(
                key: ActionKey(providerID: "auto-hide-dock", actionID: "toggle"),
                parameters: try ActionParameterSet(["unexpected": .boolean(true)])
            ),
            ActionReference(
                key: ActionKey(providerID: "auto-hide-dock", actionID: "set-enabled"),
                parameters: .empty
            ),
            ActionReference(
                key: ActionKey(providerID: "auto-hide-dock", actionID: "set-enabled"),
                parameters: try ActionParameterSet(["enabled": .string("true")])
            ),
            ActionReference(
                key: ActionKey(providerID: "auto-hide-dock", actionID: "set-enabled"),
                parameters: try ActionParameterSet([
                    "enabled": .boolean(true),
                    "extra": .string("ignored"),
                ])
            ),
        ]

        for reference in invalidReferences {
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(PluginKitLocalization.actionInvalidParameters)
            )
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            ).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionInvalidParameters))
        }

        XCTAssertTrue(runner.calls.isEmpty)
        XCTAssertEqual(
            plugin.permissionRequirementIDs(for: ActionKey(providerID: "other", actionID: "toggle")),
            []
        )
        XCTAssertEqual(
            plugin.permissionRequirementIDs(for: ActionKey(providerID: "auto-hide-dock", actionID: "unknown")),
            []
        )
    }

    func testInactivePluginRejectsNewPendingAndPanelActionsUntilReactivated() async throws {
        let runner = MockDockCommandRunner()
        let plugin = AutoHideDockPlugin(commandRunner: runner, stateReader: { false })
        let toggleReference = ActionReference(
            key: ActionKey(providerID: "auto-hide-dock", actionID: "toggle")
        )

        var stateChangeNotifications = 0
        plugin.onStateChange = { stateChangeNotifications += 1 }
        let pendingHandle = try plugin.beginAction(
            ActionInvocation(reference: toggleReference, source: .test, mode: .background)
        )
        plugin.deactivate(reason: .disabled)

        XCTAssertEqual(stateChangeNotifications, 0)
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertEqual(
            plugin.actionAvailability(for: toggleReference),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )

        let pendingResult = await pendingHandle.result()
        XCTAssertEqual(pendingResult, .failed(message: PluginKitLocalization.actionUnavailable))

        let newResult = try await plugin.beginAction(
            ActionInvocation(reference: toggleReference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(newResult, .failed(message: PluginKitLocalization.actionUnavailable))

        let invalidWhileInactive = ActionReference(
            key: ActionKey(providerID: "auto-hide-dock", actionID: "unknown")
        )
        let invalidInactiveResult = try await plugin.beginAction(
            ActionInvocation(reference: invalidWhileInactive, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(invalidInactiveResult, .failed(message: PluginKitLocalization.actionUnavailable))

        plugin.handleAction(.setSwitch(true))
        XCTAssertTrue(runner.calls.isEmpty)

        plugin.activate(context: PluginRuntimeContext(pluginID: "auto-hide-dock"))
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertTrue(plugin.actionAvailability(for: toggleReference).isAvailable)

        let reactivatedResult = try await plugin.beginAction(
            ActionInvocation(reference: toggleReference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(reactivatedResult, .succeeded())
        XCTAssertEqual(runner.calls, [true])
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

    func testActionDefinitionsExposeEnrichedSearchKeywords() throws {
        let plugin = AutoHideDockPlugin(commandRunner: MockDockCommandRunner(), stateReader: { false })
        let byID = Dictionary(uniqueKeysWithValues: plugin.actionDefinitions.map { ($0.key.actionID, $0) })

        let toggleKeywords = try XCTUnwrap(byID["toggle"]?.keywords)
        XCTAssertTrue(toggleKeywords.contains("Dock"))
        XCTAssertTrue(toggleKeywords.contains("auto-hide"))
        XCTAssertTrue(toggleKeywords.contains("hide dock"))
        XCTAssertTrue(toggleKeywords.contains("show dock"))
        XCTAssertTrue(toggleKeywords.contains("toggle"))
        XCTAssertTrue(toggleKeywords.contains("隐藏程序坞"))
        XCTAssertTrue(toggleKeywords.contains("显示程序坞"))

        let setEnabledKeywords = try XCTUnwrap(byID["set-enabled"]?.keywords)
        XCTAssertTrue(setEnabledKeywords.contains("Dock"))
        XCTAssertTrue(setEnabledKeywords.contains("auto-hide"))
        XCTAssertTrue(setEnabledKeywords.contains("enable"))
        XCTAssertTrue(setEnabledKeywords.contains("disable"))
        XCTAssertTrue(setEnabledKeywords.contains("隐藏程序坞"))
        XCTAssertTrue(setEnabledKeywords.contains("显示程序坞"))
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
