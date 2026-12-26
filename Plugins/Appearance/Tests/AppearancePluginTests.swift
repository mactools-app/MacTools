import XCTest
import MacToolsPluginKit
@testable import AppearancePlugin

@MainActor
final class AppearancePluginTests: XCTestCase {
    private final class VoiceAppearanceController: SystemAppearanceControlling {
        var snapshot = SystemAppearanceSnapshot(mode: .auto, isDark: false)
        func read() throws -> SystemAppearanceSnapshot { snapshot }
        func setMode(_ mode: SystemAppearanceMode) throws { XCTFail("A voice query must not write appearance") }
    }
    func testVoiceReadsFreshPolicyAndRenderedTheme() async throws {
        let controller = VoiceAppearanceController()
        let plugin = AppearancePlugin(appearanceController: controller)
        controller.snapshot = .init(mode: .auto, isDark: true)
        let value = try JSONSerialization.jsonObject(with: Data(try await plugin.readVoiceQuery(id: "appearance-state").utf8)) as? [String: Any]
        XCTAssertEqual(value?["mode"] as? String, "auto")
        XCTAssertEqual(value?["isDark"] as? Bool, true)
    }

    func testManifestActionsMatchRuntimePolicy() throws {
        let plugin = AppearancePlugin()

        try PluginManifestActionAssertions.assertConsistency(
            pluginDirectoryName: "Appearance",
            definitions: plugin.actionDefinitions,
            permissionIDs: plugin.permissionRequirementIDs(for:)
        )
    }

    func testPublishesIdempotentLightAndDarkActions() {
        let plugin = AppearancePlugin()

        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["toggle", "set-enabled", "set-mode"])
        XCTAssertEqual(Array(plugin.actionCatalogEntries.dropFirst().prefix(2).map(\.title)), [
            "启用深色模式",
            "启用浅色模式",
        ])
        XCTAssertEqual(
            plugin.actionCatalogEntries.first?.presentationState,
            plugin.rowState.isOn ? .active : .inactive
        )
        XCTAssertTrue(
            plugin.actionDefinitions[0].capabilities.contains(.background)
        )
        XCTAssertEqual(
            plugin.actionDefinitions[0].externalInvocationPolicy,
            .allowed
        )
    }

    func testAutomationPermissionIsReportedAsOnDemand() {
        let state = AppearancePlugin().permissionState(for: "automation")

        XCTAssertFalse(state.isGranted)
        XCTAssertEqual(state.statusText, "按需确认")
        XCTAssertEqual(state.statusTone, .neutral)
    }

    func testCanonicalActionsRejectInvalidSchemaProviderActionAndParameters() async throws {
        let controller = MutableAppearanceController(snapshot: .init(mode: .light, isDark: false))
        let plugin = AppearancePlugin(
            appearanceController: controller,
            readSystemDarkMode: { controller.snapshot.isDark },
            applyDarkMode: { value in controller.applyDarkMode(value) }
        )

        let invalidReferences: [ActionReference] = [
            ActionReference(key: ActionKey(providerID: "other", actionID: "toggle")),
            ActionReference(key: ActionKey(providerID: "appearance", actionID: "unknown")),
            ActionReference(key: ActionKey(providerID: "appearance", actionID: "toggle"), schemaVersion: 2),
            ActionReference(
                key: ActionKey(providerID: "appearance", actionID: "set-enabled"),
                schemaVersion: 2,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(
                key: ActionKey(providerID: "appearance", actionID: "set-mode"),
                schemaVersion: 0,
                parameters: try ActionParameterSet(["mode": .string("dark")])
            ),
            ActionReference(
                key: ActionKey(providerID: "appearance", actionID: "toggle"),
                parameters: try ActionParameterSet(["extra": .boolean(true)])
            ),
            ActionReference(key: ActionKey(providerID: "appearance", actionID: "set-enabled")),
            ActionReference(
                key: ActionKey(providerID: "appearance", actionID: "set-enabled"),
                parameters: try ActionParameterSet(["enabled": .string("true")])
            ),
            ActionReference(
                key: ActionKey(providerID: "appearance", actionID: "set-enabled"),
                parameters: try ActionParameterSet(["enabled": .boolean(true), "extra": .string("unexpected")])
            ),
            ActionReference(key: ActionKey(providerID: "appearance", actionID: "set-mode")),
            ActionReference(
                key: ActionKey(providerID: "appearance", actionID: "set-mode"),
                parameters: try ActionParameterSet(["mode": .string("sepia")])
            ),
            ActionReference(
                key: ActionKey(providerID: "appearance", actionID: "set-mode"),
                parameters: try ActionParameterSet(["mode": .string("dark"), "extra": .boolean(false)])
            ),
        ]

        for reference in invalidReferences {
            XCTAssertFalse(
                plugin.actionAvailability(for: reference).isAvailable,
                "Expected invalid reference \(reference) to be unavailable"
            )
            let result = await (try plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            )).result()
            guard case .failed = result else {
                return XCTFail("Expected invalid reference \(reference) to fail, got \(result)")
            }
        }

        XCTAssertTrue(controller.appliedDarkModes.isEmpty)
        XCTAssertTrue(controller.writtenModes.isEmpty)
        XCTAssertEqual(plugin.permissionRequirementIDs(for: ActionKey(providerID: "appearance", actionID: "unknown")), [])
        XCTAssertEqual(plugin.permissionRequirementIDs(for: ActionKey(providerID: "other", actionID: "toggle")), [])
    }

    func testDeactivationRejectsPendingAndNewActionsUntilReactivated() async throws {
        let controller = MutableAppearanceController(snapshot: .init(mode: .light, isDark: false))
        let plugin = AppearancePlugin(
            appearanceController: controller,
            readSystemDarkMode: { controller.snapshot.isDark },
            applyDarkMode: { value in controller.applyDarkMode(value) }
        )

        let toggleRef = ActionReference(key: ActionKey(providerID: "appearance", actionID: "toggle"))
        let modeRef = ActionReference(
            key: ActionKey(providerID: "appearance", actionID: "set-mode"),
            parameters: try ActionParameterSet(["mode": .string("dark")])
        )

        let pendingHandle = try plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        )
        XCTAssertTrue(controller.appliedDarkModes.isEmpty, "Canonical action must not run before its handle is executed")

        plugin.deactivate(reason: .disabled)

        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertFalse(plugin.actionAvailability(for: toggleRef).isAvailable)
        XCTAssertFalse(plugin.actionAvailability(for: modeRef).isAvailable)

        let pendingResult = await pendingHandle.result()
        guard case .failed = pendingResult else {
            return XCTFail("Expected pending handle to fail after deactivation, got \(pendingResult)")
        }

        let newResult = await (try plugin.beginAction(
            ActionInvocation(reference: modeRef, source: .test, mode: .background)
        )).result()
        guard case .failed = newResult else {
            return XCTFail("Expected new action to fail while inactive, got \(newResult)")
        }

        plugin.handleAction(.setSwitch(true))
        XCTAssertTrue(controller.appliedDarkModes.isEmpty)
        XCTAssertTrue(controller.writtenModes.isEmpty)

        plugin.activate(context: PluginRuntimeContext(pluginID: "appearance"))
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertTrue(plugin.actionAvailability(for: toggleRef).isAvailable)
        let reactivatedResult = await (try plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        )).result()
        XCTAssertEqual(reactivatedResult, .succeeded())
        XCTAssertEqual(controller.appliedDarkModes, [true])
        XCTAssertTrue(plugin.rowState.isOn)
    }

    func testToggleAndSetEnabledReportTruthfulFailureWhenApplyFailsOrStateDoesNotChange() async throws {
        let controller = MutableAppearanceController(snapshot: .init(mode: .light, isDark: false))
        controller.applyReturnsSuccess = false
        controller.mutateObservedState = false
        let plugin = AppearancePlugin(
            appearanceController: controller,
            readSystemDarkMode: { controller.snapshot.isDark },
            applyDarkMode: { value in controller.applyDarkMode(value) }
        )

        let toggleRef = ActionReference(key: ActionKey(providerID: "appearance", actionID: "toggle"))
        let enableDarkRef = ActionReference(
            key: ActionKey(providerID: "appearance", actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(true)])
        )

        let applyFailure = await (try plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        )).result()
        guard case let .failed(applyMessage) = applyFailure else {
            return XCTFail("Expected toggle to fail when applyDarkMode returns false")
        }
        XCTAssertFalse(applyMessage.isEmpty)
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.errorMessage, applyMessage)

        controller.applyReturnsSuccess = true
        controller.mutateObservedState = false
        let verificationFailure = await (try plugin.beginAction(
            ActionInvocation(reference: enableDarkRef, source: .test, mode: .background)
        )).result()
        guard case let .failed(verifyMessage) = verificationFailure else {
            return XCTFail("Expected set-enabled to fail when observed dark mode does not match")
        }
        XCTAssertFalse(verifyMessage.isEmpty)
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.errorMessage, verifyMessage)

        controller.mutateObservedState = true
        let success = await (try plugin.beginAction(
            ActionInvocation(reference: enableDarkRef, source: .test, mode: .background)
        )).result()
        XCTAssertEqual(success, .succeeded())
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testActionDefinitionsExposeEnrichedSearchKeywords() {
        let plugin = AppearancePlugin()
        let definitionsByID = Dictionary(uniqueKeysWithValues: plugin.actionDefinitions.map { ($0.key.actionID, $0) })

        let toggleKeywords = Set((definitionsByID["toggle"]?.keywords ?? []).map { $0.lowercased() })
        let setEnabledKeywords = Set((definitionsByID["set-enabled"]?.keywords ?? []).map { $0.lowercased() })
        let setModeKeywords = Set((definitionsByID["set-mode"]?.keywords ?? []).map { $0.lowercased() })

        XCTAssertTrue(toggleKeywords.isSuperset(of: ["appearance", "dark mode", "light mode", "theme", "toggle"]))
        XCTAssertTrue(setEnabledKeywords.isSuperset(of: ["appearance", "dark mode", "light mode", "theme"]))
        XCTAssertTrue(setModeKeywords.isSuperset(of: ["appearance", "automatic", "auto", "light", "dark", "theme"]))
    }

    private final class MutableAppearanceController: SystemAppearanceControlling {
        var snapshot: SystemAppearanceSnapshot
        var writtenModes: [SystemAppearanceMode] = []
        var appliedDarkModes: [Bool] = []
        var applyReturnsSuccess = true
        var mutateObservedState = true

        init(snapshot: SystemAppearanceSnapshot) {
            self.snapshot = snapshot
        }

        func read() throws -> SystemAppearanceSnapshot { snapshot }

        func setMode(_ mode: SystemAppearanceMode) throws {
            writtenModes.append(mode)
            if mutateObservedState {
                snapshot = .init(mode: mode, isDark: mode == .dark)
            }
        }

        func applyDarkMode(_ enabled: Bool) -> Bool {
            appliedDarkModes.append(enabled)
            if mutateObservedState {
                snapshot = .init(mode: enabled ? .dark : .light, isDark: enabled)
            }
            return applyReturnsSuccess
        }
    }
}
