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

    func testBeginActionDefersMutationUntilResultAndRespectsCancellation() async throws {
        let controller = MutableAppearanceController(snapshot: .init(mode: .light, isDark: false))
        let plugin = AppearancePlugin(
            appearanceController: controller,
            readSystemDarkMode: { controller.snapshot.isDark },
            applyDarkMode: { value in controller.applyDarkMode(value) }
        )

        let toggleRef = ActionReference(key: ActionKey(providerID: "appearance", actionID: "toggle"))
        let cancelledHandle = try plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        )
        XCTAssertTrue(controller.appliedDarkModes.isEmpty)
        cancelledHandle.cancel()
        let cancelledResult = await cancelledHandle.result()
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertTrue(controller.appliedDarkModes.isEmpty)

        let handle = try plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        )
        XCTAssertTrue(controller.appliedDarkModes.isEmpty)
        let result = await handle.result()
        XCTAssertEqual(result, .succeeded())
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

    private final class MutableAppearanceController: SystemAppearanceControlling {
        var snapshot: SystemAppearanceSnapshot
        var appliedDarkModes: [Bool] = []
        var applyReturnsSuccess = true
        var mutateObservedState = true

        init(snapshot: SystemAppearanceSnapshot) {
            self.snapshot = snapshot
        }

        func read() throws -> SystemAppearanceSnapshot { snapshot }

        func setMode(_ mode: SystemAppearanceMode) throws {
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
