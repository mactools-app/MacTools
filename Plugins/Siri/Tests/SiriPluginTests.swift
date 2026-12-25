import MacToolsPluginKit
import XCTest
@testable import SiriPlugin

@MainActor
final class SiriPluginTests: XCTestCase {
    func testPanelOpensInputWhenIdleAndCancelsWhenBusy() async throws {
        let client = SiriPanelTestClient()
        let plugin = SiriPlugin(client: client)
        var requests: [ActionKey] = []
        plugin.requestActionInput = { requests.append($0) }
        let idleTitle = plugin.rowDescriptor.buttonTitle
        XCTAssertTrue(plugin.rowState.isEnabled)
        plugin.handleAction(.invokeAction(controlID: "execute"))
        XCTAssertEqual(requests, [plugin.actionDefinitions[0].key])
        let callsBeforeSend = await client.calls
        XCTAssertTrue(callsBeforeSend.isEmpty, "Opening the composer must not launch Siri or create a chat")
        let handle = try XCTUnwrap(plugin.controller.start("test message"))
        XCTAssertNotEqual(plugin.rowDescriptor.buttonTitle, idleTitle)
        plugin.handleAction(.invokeAction(controlID: "execute"))
        _ = await handle.result()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(plugin.controller.phase, .cancelled)
        XCTAssertEqual(plugin.rowDescriptor.buttonTitle, idleTitle)
    }

    func testFailedSendKeepsExplanationAndCanOpenInputAgain() async throws {
        let plugin = SiriPlugin(client: SiriPanelTestClient(failsVerification: true))
        _ = await plugin.controller.start("test message")?.result()
        XCTAssertEqual(plugin.controller.phase, .uncertain)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        var requests = 0
        plugin.requestActionInput = { _ in requests += 1 }
        plugin.handleAction(.invokeAction(controlID: "execute"))
        XCTAssertEqual(requests, 1)
        XCTAssertNotNil(plugin.rowState.errorMessage, "Opening input must not erase uncertain delivery guidance")
    }

    func testOnlyNewConversationIsExposedAndTextIsNeverAPreset() throws {
        let plugin = SiriPlugin()
        XCTAssertEqual(plugin.metadata.id, "siri")
        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["ask-new-conversation"])
        XCTAssertTrue(plugin.actionCatalogEntries.isEmpty)
        XCTAssertEqual(plugin.actionInputDescriptors.first?.aliases, ["ask siri"])
        let parameter = try XCTUnwrap(plugin.actionDefinitions.first?.parameters.first)
        XCTAssertEqual(parameter.privacy, .sensitive)
        XCTAssertEqual(parameter.portability, .localOnly)
        XCTAssertFalse(plugin.actionDefinitions[0].capabilities.contains(.automatic))
        XCTAssertEqual(plugin.actionDefinitions[0].externalInvocationPolicy, .unavailable)
        XCTAssertEqual(plugin.permissionRequirementIDs(for: plugin.actionDefinitions[0].key), ["accessibility"])
    }

    func testGlobalShortcutOpensComposerWhenIdleAndIgnoresUnknownOrBusyState() async throws {
        let client = SiriPanelTestClient()
        let plugin = SiriPlugin(client: client)
        let shortcut = try XCTUnwrap(plugin.shortcutDefinitions.first)
        XCTAssertEqual(plugin.shortcutDefinitions.count, 1)
        XCTAssertEqual(shortcut.id, "ask-siri")
        XCTAssertEqual(shortcut.actionID, "ask-siri")
        XCTAssertEqual(shortcut.scope, .global)
        XCTAssertNil(shortcut.defaultBinding)
        XCTAssertFalse(shortcut.isRequired)
        XCTAssertFalse(shortcut.title.isEmpty)
        XCTAssertFalse(shortcut.description.isEmpty)

        var requests: [ActionKey] = []
        plugin.requestActionInput = { requests.append($0) }

        plugin.handleShortcutAction(id: "unknown")
        XCTAssertTrue(requests.isEmpty)

        plugin.handleShortcutAction(id: shortcut.actionID)
        XCTAssertEqual(requests, [plugin.actionDefinitions[0].key])
        let callsAfterShortcut = await client.calls
        XCTAssertTrue(callsAfterShortcut.isEmpty, "Triggering the shortcut must open the composer without launching Siri")

        let handle = try XCTUnwrap(plugin.controller.start("test message"))
        plugin.handleShortcutAction(id: shortcut.actionID)
        XCTAssertEqual(requests.count, 1, "Triggering the shortcut while busy must not open another composer")
        XCTAssertTrue(plugin.controller.isBusy, "Triggering the shortcut while busy must not cancel an active send")

        plugin.controller.cancel()
        _ = await handle.result()
        plugin.handleShortcutAction(id: shortcut.actionID)
        XCTAssertEqual(requests.count, 2)
    }

    func testSettingsSearchIndexesCustomStatusSectionAndPageValidates() throws {
        let plugin = SiriPlugin()
        let page = try XCTUnwrap(plugin.settingsPage)
        XCTAssertNoThrow(try PluginSettingsValidator.validate(page))

        guard case let .form(sections) = page.body else {
            return XCTFail("Expected Siri settings page to use form layout")
        }
        XCTAssertEqual(sections.map(\.id), ["status"])
        guard case .custom = sections[0].content else {
            return XCTFail("Expected Siri status section to use custom content")
        }

        let entry = try XCTUnwrap(plugin.settingsSearchEntries.first)
        XCTAssertEqual(plugin.settingsSearchEntries.count, 1)
        XCTAssertEqual(entry.id, "status")
        XCTAssertFalse(entry.title.isEmpty)
        XCTAssertFalse(entry.description.isEmpty)
        XCTAssertTrue(entry.keywords.contains("ask siri"))
        XCTAssertEqual(entry.systemImage, "sparkles")
    }
}

private actor SiriPanelTestClient: SiriClient {
    let failsVerification: Bool
    var calls: [String] = []
    init(failsVerification: Bool = false) { self.failsVerification = failsVerification }
    func prepareNewConversation() async throws { calls.append("prepare") }
    func enter(_ message: String) async throws { calls.append("enter") }
    func submit(_ message: String) async throws { calls.append("submit") }
    func verify(_ message: String) async throws {
        calls.append("verify")
        if failsVerification { throw SiriFailure.timedOut }
    }
    func finish() async { calls.append("finish") }
}
