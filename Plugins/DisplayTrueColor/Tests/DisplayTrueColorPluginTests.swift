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

        dynamicClient.stubbedSupported = true
        dynamicClient.stubbedEnabled = true
        dynamicPlugin.refresh()
        XCTAssertTrue(dynamicPlugin.rowState.isEnabled)
        XCTAssertTrue(dynamicPlugin.rowState.isOn)
        XCTAssertEqual(dynamicPlugin.actionAvailability(for: toggleRef), .available)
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
