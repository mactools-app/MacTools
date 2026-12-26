import XCTest
import MacToolsPluginKit
@testable import AutoHideMenuBarPlugin

@MainActor
final class AutoHideMenuBarPluginTests: XCTestCase {
    func testInitialStateReflectsExactMode() {
        let plugin = makePlugin(mode: .desktopOnly)
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.subtitle, "On Desktop Only")
    }

    func testAutomationPermissionIsReportedAsOnDemand() {
        let state = makePlugin().permissionState(for: "automation")
        XCTAssertFalse(state.isGranted)
        XCTAssertEqual(state.statusText, "按需确认")
        XCTAssertEqual(state.statusTone, .neutral)
    }

    func testSwitchMapsToAlwaysAndNeverWithoutChangingSetEnabledCompatibility() {
        let controller = MockMenuBarAutoHideController(mode: .never)
        let plugin = makePlugin(controller: controller)
        plugin.handleAction(.setSwitch(true))
        plugin.handleAction(.setSwitch(false))
        XCTAssertEqual(controller.calls, [.always, .never])
        XCTAssertFalse(plugin.rowState.isOn)
    }

    func testSwitchFailureKeepsStateAndReportsError() {
        let controller = MockMenuBarAutoHideController(mode: .never, shouldFail: true)
        let plugin = makePlugin(controller: controller)
        plugin.handleAction(.setSwitch(true))
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertNotNil(plugin.rowState.errorMessage)
    }

    func testRefreshPublishesExternalModeChange() {
        let controller = MockMenuBarAutoHideController(mode: .never)
        let plugin = makePlugin(controller: controller)
        var notificationCount = 0
        plugin.onStateChange = { notificationCount += 1 }
        controller.mode = .fullScreenOnly
        plugin.refresh()
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.subtitle, "In Full Screen Only")
        XCTAssertEqual(notificationCount, 1)
    }

    func testEveryPreferencePairResolvesToDistinctMode() {
        XCTAssertEqual(MenuBarAutoHideController.resolvedMode(desktopAutoHide: true, visibleInFullScreen: false), .always)
        XCTAssertEqual(MenuBarAutoHideController.resolvedMode(desktopAutoHide: true, visibleInFullScreen: true), .desktopOnly)
        XCTAssertEqual(MenuBarAutoHideController.resolvedMode(desktopAutoHide: false, visibleInFullScreen: false), .fullScreenOnly)
        XCTAssertEqual(MenuBarAutoHideController.resolvedMode(desktopAutoHide: false, visibleInFullScreen: true), .never)
    }

    func testSetModeActionUsesExactModeAndPublishesActiveEntry() async throws {
        let controller = MockMenuBarAutoHideController(mode: .never)
        let plugin = makePlugin(controller: controller)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first {
            $0.reference.key.actionID == "set-mode"
                && $0.reference.parameters["mode"] == .string("desktop-only")
        }?.reference)
        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(controller.calls, [.desktopOnly])
        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["toggle", "set-enabled", "set-mode"])
        XCTAssertEqual(plugin.actionCatalogEntries.first {
            $0.reference.parameters["mode"] == .string("desktop-only")
        }?.presentationState, .active)
    }

    func testCanonicalActionValidationRejectsSchemaVersionUnexpectedParametersAndUnknownActions() async throws {
        let controller = MockMenuBarAutoHideController(mode: .never)
        let plugin = makePlugin(controller: controller)
        let pluginID = plugin.metadata.id

        let invalidReferences: [(ActionReference, String)] = [
            (
                ActionReference(
                    key: ActionKey(providerID: pluginID, actionID: "toggle"),
                    schemaVersion: 2
                ),
                PluginKitLocalization.actionInvalidParameters
            ),
            (
                ActionReference(
                    key: ActionKey(providerID: pluginID, actionID: "toggle"),
                    parameters: try ActionParameterSet(["extra": .boolean(true)])
                ),
                PluginKitLocalization.actionInvalidParameters
            ),
            (
                ActionReference(
                    key: ActionKey(providerID: pluginID, actionID: "set-enabled"),
                    parameters: try ActionParameterSet(["enabled": .boolean(true), "extra": .string("1")])
                ),
                PluginKitLocalization.actionInvalidParameters
            ),
            (
                ActionReference(
                    key: ActionKey(providerID: pluginID, actionID: "set-mode"),
                    parameters: try ActionParameterSet(["mode": .string("always"), "extra": .boolean(false)])
                ),
                PluginKitLocalization.actionInvalidParameters
            ),
            (
                ActionReference(
                    key: ActionKey(providerID: pluginID, actionID: "set-mode"),
                    parameters: try ActionParameterSet(["mode": .string("invalid")])
                ),
                PluginKitLocalization.actionInvalidParameters
            ),
            (
                ActionReference(key: ActionKey(providerID: pluginID, actionID: "unknown")),
                PluginKitLocalization.actionUnavailable
            ),
            (
                ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "toggle")),
                PluginKitLocalization.actionUnavailable
            ),
        ]

        for (reference, expectedReason) in invalidReferences {
            XCTAssertEqual(plugin.actionAvailability(for: reference), .unavailable(expectedReason))
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            ).result()
            XCTAssertEqual(result, .failed(message: expectedReason))
        }

        XCTAssertTrue(controller.calls.isEmpty)
        XCTAssertEqual(
            plugin.permissionRequirementIDs(for: ActionKey(providerID: pluginID, actionID: "toggle")),
            ["automation"]
        )
        XCTAssertTrue(
            plugin.permissionRequirementIDs(for: ActionKey(providerID: pluginID, actionID: "unknown")).isEmpty
        )
        XCTAssertTrue(
            plugin.permissionRequirementIDs(for: ActionKey(providerID: "other-plugin", actionID: "toggle")).isEmpty
        )
    }

    func testInactivePluginBlocksActionsAndRecoversAfterActivation() async throws {
        let controller = MockMenuBarAutoHideController(mode: .never)
        let plugin = makePlugin(controller: controller)
        let toggleRef = ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "toggle"))

        let pendingHandle = try plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        )
        plugin.deactivate(reason: .disabled)

        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertEqual(
            plugin.actionAvailability(for: toggleRef),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )
        let pendingResult = await pendingHandle.result()
        XCTAssertEqual(pendingResult, .failed(message: PluginKitLocalization.actionUnavailable))

        let deactivatedResult = try await plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(deactivatedResult, .failed(message: PluginKitLocalization.actionUnavailable))

        plugin.handleAction(.setSwitch(true))
        XCTAssertTrue(controller.calls.isEmpty)

        plugin.activate(context: PluginRuntimeContext(pluginID: plugin.metadata.id))
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertEqual(plugin.actionAvailability(for: toggleRef), .available)
        let reactivatedResult = try await plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(reactivatedResult, .succeeded())
        XCTAssertEqual(controller.calls, [.always])
    }

    func testToggleFailureReportsControllerErrorAndReadVerificationFailure() async throws {
        let automationDenied = NSError(
            domain: "AutoHideMenuBarPlugin",
            code: -1743,
            userInfo: [NSLocalizedDescriptionKey: "Not authorized to send Apple events to System Events."]
        )
        let desktop = false
        var fullScreenVisible = true
        var desktopWriteAttempts = 0
        let realController = MenuBarAutoHideController(access: .init(
            readDesktopAutoHide: { desktop },
            readVisibleInFullScreen: { fullScreenVisible },
            writeDesktopAutoHide: { _ in
                desktopWriteAttempts += 1
                throw automationDenied
            },
            writeVisibleInFullScreen: { fullScreenVisible = $0 }
        ))
        let realPlugin = AutoHideMenuBarPlugin(controller: realController)
        let toggleRef = ActionReference(key: ActionKey(providerID: realPlugin.metadata.id, actionID: "toggle"))

        let writeFailureResult = try await realPlugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(writeFailureResult, .failed(message: "Not authorized to send Apple events to System Events."))
        XCTAssertEqual(realPlugin.rowState.errorMessage, "Not authorized to send Apple events to System Events.")
        XCTAssertEqual(try realController.read(), .never)
        XCTAssertEqual(desktopWriteAttempts, 1)
        XCTAssertFalse(realPlugin.rowState.isOn)

        let readFailingController = MockMenuBarAutoHideController(mode: .never, readError: automationDenied)
        let readFailingPlugin = makePlugin(controller: readFailingController)
        let readFailureResult = try await readFailingPlugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(readFailureResult, .failed(message: "Not authorized to send Apple events to System Events."))
        XCTAssertTrue(readFailingController.calls.isEmpty)

        let mismatchController = MockMenuBarAutoHideController(mode: .never, persistWrites: false)
        let mismatchPlugin = makePlugin(controller: mismatchController)
        let mismatchResult = try await mismatchPlugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        guard case let .failed(message) = mismatchResult else {
            return XCTFail("Expected verification mismatch to fail, got \(mismatchResult)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(mismatchPlugin.rowState.errorMessage, message)
        XCTAssertFalse(mismatchPlugin.rowState.isOn)
    }

    func testActionDefinitionsProvideSearchKeywordsForEveryAction() {
        let plugin = makePlugin()
        for definition in plugin.actionDefinitions {
            let normalized = Set(definition.keywords.map { $0.lowercased() })
            XCTAssertTrue(normalized.contains("menu bar"))
            XCTAssertTrue(normalized.contains("menubar"))
        }
    }

    private func makePlugin(
        mode: MenuBarAutoHideMode = .never,
        controller: MockMenuBarAutoHideController? = nil
    ) -> AutoHideMenuBarPlugin {
        AutoHideMenuBarPlugin(controller: controller ?? MockMenuBarAutoHideController(mode: mode))
    }
}

@MainActor
private final class MockMenuBarAutoHideController: MenuBarAutoHideControlling {
    var mode: MenuBarAutoHideMode
    let writeError: Error?
    let readError: Error?
    let persistWrites: Bool
    private(set) var calls: [MenuBarAutoHideMode] = []

    init(
        mode: MenuBarAutoHideMode,
        shouldFail: Bool = false,
        writeError: Error? = nil,
        readError: Error? = nil,
        persistWrites: Bool = true
    ) {
        self.mode = mode
        self.writeError = writeError ?? (shouldFail ? NSError(domain: "AutoHideMenuBarPluginTests", code: 1) : nil)
        self.readError = readError
        self.persistWrites = persistWrites
    }

    func read() throws -> MenuBarAutoHideMode {
        if let readError { throw readError }
        return mode
    }

    func setMode(_ mode: MenuBarAutoHideMode) throws {
        if let writeError { throw writeError }
        calls.append(mode)
        if persistWrites {
            self.mode = mode
        }
    }
}
