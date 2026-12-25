import XCTest
import MacToolsPluginKit
@testable import StageManagerPlugin

@MainActor
final class StageManagerPluginTests: XCTestCase {
    func testInitialStateReflectsStateReader() {
        let plugin = StageManagerPlugin(
            commandRunner: MockStageManagerCommandRunner(),
            stateReader: { true }
        )

        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertEqual(plugin.rowState.subtitle, "已开启")
    }

    func testSwitchUpdatesStageManagerState() {
        let runner = MockStageManagerCommandRunner()
        let plugin = StageManagerPlugin(commandRunner: runner, stateReader: { false })

        plugin.handleAction(.setSwitch(true))

        XCTAssertEqual(runner.calls, [true])
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testSwitchFailureKeepsStateAndReportsError() {
        let runner = MockStageManagerCommandRunner(shouldFail: true)
        let plugin = StageManagerPlugin(commandRunner: runner, stateReader: { false })

        plugin.handleAction(.setSwitch(true))

        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertNotNil(plugin.rowState.errorMessage)
    }

    func testCanonicalActionUsesTheStageManagerCommand() async throws {
        let runner = MockStageManagerCommandRunner()
        let plugin = StageManagerPlugin(commandRunner: runner, stateReader: { false })
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(runner.calls, [true])
        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["toggle", "set-enabled"])
        XCTAssertEqual(plugin.actionCatalogEntries.first?.presentationState, .active)
    }

    func testCanonicalSetEnabledActionAppliesExplicitValue() async throws {
        let runner = MockStageManagerCommandRunner()
        let plugin = StageManagerPlugin(commandRunner: runner, stateReader: { true })
        let disableReference = ActionReference(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(false)])
        )

        XCTAssertEqual(plugin.actionAvailability(for: disableReference), .available)
        let result = try await plugin.beginAction(
            ActionInvocation(reference: disableReference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(runner.calls, [false])
        XCTAssertFalse(plugin.rowState.isOn)
    }

    func testCanonicalActionReportsCommandFailure() async throws {
        let runner = MockStageManagerCommandRunner(
            error: NSError(
                domain: "StageManagerPluginTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Stage Manager write failed"]
            )
        )
        let plugin = StageManagerPlugin(commandRunner: runner, stateReader: { false })
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .failed(message: "Stage Manager write failed"))
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.errorMessage, "Stage Manager write failed")
        XCTAssertEqual(plugin.actionCatalogEntries.first?.presentationState, .inactive)
    }

    func testActionValidationRejectsUnknownProviderActionSchemaAndInvalidParameters() async throws {
        let runner = MockStageManagerCommandRunner()
        let plugin = StageManagerPlugin(commandRunner: runner, stateReader: { false })
        let toggleKey = ActionKey(providerID: plugin.metadata.id, actionID: "toggle")
        let setEnabledKey = ActionKey(providerID: plugin.metadata.id, actionID: "set-enabled")

        let invalidReferences: [ActionReference] = [
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "toggle")),
            ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "unknown")),
            ActionReference(key: toggleKey, schemaVersion: 0),
            ActionReference(key: toggleKey, schemaVersion: 2),
            ActionReference(
                key: setEnabledKey,
                schemaVersion: 2,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(
                key: toggleKey,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(
                key: toggleKey,
                parameters: try ActionParameterSet(["extra": .string("value")])
            ),
            ActionReference(key: setEnabledKey),
            ActionReference(
                key: setEnabledKey,
                parameters: try ActionParameterSet(["enabled": .string("true")])
            ),
            ActionReference(
                key: setEnabledKey,
                parameters: try ActionParameterSet([
                    "enabled": .boolean(true),
                    "extra": .string("unexpected"),
                ])
            ),
        ]

        for reference in invalidReferences {
            XCTAssertFalse(
                plugin.actionAvailability(for: reference).isAvailable,
                "Expected unavailable for \(reference)"
            )
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            ).result()
            guard case .failed = result else {
                return XCTFail("Expected failed result for \(reference)")
            }
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testDeactivationGuardsPendingActionsNewActionsAndPanelControls() async throws {
        let runner = MockStageManagerCommandRunner()
        var currentState = false
        let plugin = StageManagerPlugin(commandRunner: runner, stateReader: { currentState })
        let toggleReference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let pendingHandle = try plugin.beginAction(
            ActionInvocation(reference: toggleReference, source: .test, mode: .background)
        )
        plugin.deactivate(reason: .disabled)

        let pendingResult = await pendingHandle.result()
        XCTAssertEqual(pendingResult, .failed(message: PluginKitLocalization.actionUnavailable))
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertFalse(plugin.actionAvailability(for: toggleReference).isAvailable)

        let rejectedAfterDeactivate = try await plugin.beginAction(
            ActionInvocation(reference: toggleReference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(rejectedAfterDeactivate, .failed(message: PluginKitLocalization.actionUnavailable))

        plugin.handleAction(.setSwitch(true))
        currentState = true
        plugin.refresh()
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertTrue(runner.calls.isEmpty)

        plugin.activate(context: PluginRuntimeContext(pluginID: plugin.metadata.id))
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertEqual(plugin.actionAvailability(for: toggleReference), .available)
    }

    func testDefaultsCommandRunnerVerifiesPersistedWrite() throws {
        let suiteName = "cc.ggbond.mactools.tests.stagemanager.\(UUID().uuidString)"
        defer {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        var notifications = 0
        let runner = DefaultsStageManagerCommandRunner(
            domain: suiteName,
            postNotification: { notifications += 1 }
        )

        try runner.setStageManagerEnabled(true)
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(
            UserDefaults(suiteName: suiteName)?.object(forKey: StageManagerDefaults.globallyEnabledKey) as? Bool,
            true
        )
    }

    func testActionDefinitionsExposeEnrichedDeduplicatedSearchKeywords() throws {
        let plugin = StageManagerPlugin(
            commandRunner: MockStageManagerCommandRunner(),
            stateReader: { false }
        )
        let definitionsByID = Dictionary(
            uniqueKeysWithValues: plugin.actionDefinitions.map { ($0.key.actionID, $0) }
        )

        let toggle = try XCTUnwrap(definitionsByID["toggle"])
        let setEnabled = try XCTUnwrap(definitionsByID["set-enabled"])

        XCTAssertEqual(toggle.keywords.count, Set(toggle.keywords).count)
        XCTAssertEqual(setEnabled.keywords.count, Set(setEnabled.keywords).count)
        XCTAssertTrue(toggle.keywords.contains("Stage Manager"))
        XCTAssertTrue(toggle.keywords.contains("toggle"))
        XCTAssertTrue(setEnabled.keywords.contains("Stage Manager"))
        XCTAssertTrue(setEnabled.keywords.contains("enabled"))
    }
}

private final class MockStageManagerCommandRunner: StageManagerCommandRunning {
    let error: Error?
    private(set) var calls: [Bool] = []

    init(shouldFail: Bool = false, error: Error? = nil) {
        if let error {
            self.error = error
        } else if shouldFail {
            self.error = NSError(domain: "StageManagerPluginTests", code: 1)
        } else {
            self.error = nil
        }
    }

    func setStageManagerEnabled(_ isEnabled: Bool) throws {
        if let error {
            throw error
        }
        calls.append(isEnabled)
    }
}
