import XCTest
import MacToolsPluginKit
@testable import DisplayTrueColorPlugin

@MainActor
final class DisplayTrueColorPluginTests: XCTestCase {
    func testPanelStateReflectsSupportedAndUnsupportedDisplays() {
        let enabled = DisplayTrueColorPlugin(
            client: MockTrueToneClient(isSupported: true, isEnabled: true)
        )
        let unsupported = DisplayTrueColorPlugin(
            client: MockTrueToneClient(isSupported: false, isEnabled: nil)
        )

        XCTAssertTrue(enabled.rowState.isOn)
        XCTAssertTrue(enabled.rowState.isEnabled)
        XCTAssertFalse(unsupported.rowState.isOn)
        XCTAssertFalse(unsupported.rowState.isEnabled)
        XCTAssertEqual(unsupported.rowState.subtitle, "不支持")
    }

    func testSwitchUpdatesClientAndPanelState() {
        let client = MockTrueToneClient(isSupported: true, isEnabled: false)
        let plugin = DisplayTrueColorPlugin(client: client)

        plugin.handleAction(.setSwitch(true))

        XCTAssertEqual(client.lastSetEnabled, true)
        XCTAssertTrue(plugin.rowState.isOn)
    }

    func testSwitchIsIgnoredWhenUnsupported() {
        let client = MockTrueToneClient(isSupported: false, isEnabled: nil)
        let plugin = DisplayTrueColorPlugin(client: client)

        plugin.handleAction(.setSwitch(true))

        XCTAssertNil(client.lastSetEnabled)
    }

    func testRefreshReadsExternalState() {
        let client = MockTrueToneClient(isSupported: true, isEnabled: false)
        let plugin = DisplayTrueColorPlugin(client: client)

        client.stubbedEnabled = true
        plugin.refresh()

        XCTAssertTrue(plugin.rowState.isOn)
    }

    func testCanonicalActionUsesTheTrueToneClient() async throws {
        let client = MockTrueToneClient(isSupported: true, isEnabled: false)
        let plugin = DisplayTrueColorPlugin(client: client)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(client.lastSetEnabled, true)
        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["toggle", "set-enabled"])
        XCTAssertEqual(plugin.actionCatalogEntries.first?.presentationState, .active)
    }

    func testCanonicalActionIsUnavailableOnUnsupportedHardware() throws {
        let plugin = DisplayTrueColorPlugin(
            client: MockTrueToneClient(isSupported: false, isEnabled: nil)
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
    }

    func testCanonicalActionFailsWhenSetterDoesNotChangeTrueTone() async throws {
        let client = MockTrueToneClient(isSupported: true, isEnabled: false)
        client.acceptsWrites = false
        let plugin = DisplayTrueColorPlugin(client: client)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()

        XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionFailed))
        XCTAssertNotEqual(result, .failed(message: "不支持"))
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertTrue(plugin.rowState.isEnabled)
    }

    func testCanonicalActionRejectsInvalidSchemaUnknownActionsAndMalformedParameters() async throws {
        let client = MockTrueToneClient(isSupported: true, isEnabled: false)
        let plugin = DisplayTrueColorPlugin(client: client)
        let toggleKey = ActionKey(providerID: "display-true-color", actionID: "toggle")
        let setEnabledKey = ActionKey(providerID: "display-true-color", actionID: "set-enabled")

        let invalidReferences: [ActionReference] = [
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "toggle")),
            ActionReference(key: ActionKey(providerID: "display-true-color", actionID: "unknown")),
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
                parameters: try ActionParameterSet(["extra": .string("unexpected")])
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
                    "extra": .boolean(false),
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
        XCTAssertNil(client.lastSetEnabled)
    }

    func testCanonicalSetEnabledRunsLazilyAndHonorsCancellation() async throws {
        let client = MockTrueToneClient(isSupported: true, isEnabled: false)
        let plugin = DisplayTrueColorPlugin(client: client)
        let enableRef = ActionReference(
            key: ActionKey(providerID: "display-true-color", actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(true)])
        )
        let disableRef = ActionReference(
            key: ActionKey(providerID: "display-true-color", actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(false)])
        )

        let cancelledHandle = try plugin.beginAction(
            ActionInvocation(reference: enableRef, source: .test, mode: .background)
        )
        XCTAssertNil(client.lastSetEnabled)
        cancelledHandle.cancel()
        let cancelledResult = await cancelledHandle.result()
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertNil(client.lastSetEnabled)

        let enableHandle = try plugin.beginAction(
            ActionInvocation(reference: enableRef, source: .test, mode: .background)
        )
        XCTAssertNil(client.lastSetEnabled)
        let enableResult = await enableHandle.result()
        XCTAssertEqual(enableResult, .succeeded())
        XCTAssertEqual(client.lastSetEnabled, true)
        XCTAssertTrue(plugin.rowState.isOn)

        let disableResult = try await plugin.beginAction(
            ActionInvocation(reference: disableRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(disableResult, .succeeded())
        XCTAssertEqual(client.lastSetEnabled, false)
        XCTAssertFalse(plugin.rowState.isOn)
    }

    func testDeactivationRejectsPendingNewActionsAndPanelSwitchesUntilReactivated() async throws {
        let client = MockTrueToneClient(isSupported: true, isEnabled: false)
        let plugin = DisplayTrueColorPlugin(client: client)
        let toggleRef = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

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

        let newResult = try await plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(newResult, .failed(message: PluginKitLocalization.actionUnavailable))

        plugin.handleAction(.setSwitch(true))
        XCTAssertNil(client.lastSetEnabled)

        plugin.activate(context: PluginRuntimeContext(pluginID: "display-true-color"))
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertEqual(plugin.actionAvailability(for: toggleRef), .available)

        let resumedResult = try await plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(resumedResult, .succeeded())
        XCTAssertEqual(client.lastSetEnabled, true)
    }

    func testUnsupportedHardwareAndVerificationMismatchReportTruthfulFailures() async throws {
        let unsupportedClient = MockTrueToneClient(isSupported: false, isEnabled: nil)
        let unsupportedPlugin = DisplayTrueColorPlugin(client: unsupportedClient)
        let toggleRef = try XCTUnwrap(unsupportedPlugin.actionCatalogEntries.first?.reference)

        XCTAssertEqual(unsupportedPlugin.actionAvailability(for: toggleRef), .unavailable("不支持"))
        let unsupportedResult = try await unsupportedPlugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(unsupportedResult, .failed(message: "不支持"))
        XCTAssertNil(unsupportedClient.lastSetEnabled)

        let dynamicClient = MockTrueToneClient(isSupported: true, isEnabled: true)
        let dynamicPlugin = DisplayTrueColorPlugin(client: dynamicClient)
        dynamicClient.stubbedSupported = false
        let dynamicResult = try await dynamicPlugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(dynamicResult, .failed(message: "不支持"))
        XCTAssertFalse(dynamicPlugin.rowState.isEnabled)
        XCTAssertFalse(dynamicPlugin.rowState.isOn)
        XCTAssertNil(dynamicClient.lastSetEnabled)

        let mismatchClient = MockTrueToneClient(isSupported: true, isEnabled: false)
        mismatchClient.persistsWriteToState = false
        let mismatchPlugin = DisplayTrueColorPlugin(client: mismatchClient)
        let mismatchResult = try await mismatchPlugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(mismatchResult, .failed(message: PluginKitLocalization.actionFailed))
        XCTAssertFalse(mismatchPlugin.rowState.isOn)
    }

    func testActionDefinitionsIncludeEnrichedSearchKeywords() throws {
        let plugin = DisplayTrueColorPlugin(
            client: MockTrueToneClient(isSupported: true, isEnabled: false)
        )
        let definitionsByID = Dictionary(
            uniqueKeysWithValues: plugin.actionDefinitions.map { ($0.key.actionID, $0) }
        )
        let toggleKeywords = Set(try XCTUnwrap(definitionsByID["toggle"]).keywords.map { $0.lowercased() })
        let setEnabledKeywords = Set(try XCTUnwrap(definitionsByID["set-enabled"]).keywords.map { $0.lowercased() })

        for shared in ["true tone", "true color", "display", "color", "ambient light", "原彩显示", "原彩", "色温"] {
            XCTAssertTrue(toggleKeywords.contains(shared), "toggle missing keyword \(shared)")
            XCTAssertTrue(setEnabledKeywords.contains(shared), "set-enabled missing keyword \(shared)")
        }
        XCTAssertTrue(toggleKeywords.contains("toggle"))
        XCTAssertTrue(setEnabledKeywords.contains("enable"))
        XCTAssertTrue(setEnabledKeywords.contains("disable"))
    }
}

@MainActor
private final class MockTrueToneClient: TrueToneClient {
    var stubbedSupported: Bool
    var stubbedEnabled: Bool?
    var acceptsWrites = true
    var persistsWriteToState = true
    private(set) var lastSetEnabled: Bool?

    init(isSupported: Bool, isEnabled: Bool?) {
        stubbedSupported = isSupported
        stubbedEnabled = isEnabled
    }

    var isSupported: Bool { stubbedSupported }
    var isEnabled: Bool? { stubbedEnabled }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        guard acceptsWrites else { return false }
        lastSetEnabled = enabled
        if persistsWriteToState {
            stubbedEnabled = enabled
        }
        return true
    }
}
