import AppKit
import XCTest
import MacToolsPluginKit
@testable import ClipboardClearPlugin

@MainActor
final class ClipboardClearPluginTests: XCTestCase {
    func testCanonicalActionRequiresConfirmationAndClearsThePasteboard() async throws {
        let pasteboard = makePasteboard(initialString: "private test value")
        let plugin = ClipboardClearPlugin(pasteboard: pasteboard)
        let definition = try XCTUnwrap(plugin.actionDefinitions.first)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertEqual(definition.risk, .confirmationRequired)
        XCTAssertEqual(definition.externalInvocationPolicy, .confirmAlways)
        XCTAssertTrue(plugin.actionAvailability(for: reference).isAvailable)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testCanonicalActionRejectsUnknownActionsUnsupportedSchemasAndUnexpectedParameters() async throws {
        let pasteboard = makePasteboard(initialString: "do not clear")
        let plugin = ClipboardClearPlugin(pasteboard: pasteboard)
        let validKey = ActionKey(providerID: ClipboardClearPlugin.pluginID, actionID: "clear")
        let nonEmptyParameters = try ActionParameterSet(["force": .boolean(true)])

        let unknownReferences = [
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "clear")),
            ActionReference(key: ActionKey(providerID: ClipboardClearPlugin.pluginID, actionID: "unknown")),
        ]
        for reference in unknownReferences {
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(PluginKitLocalization.actionUnavailable)
            )
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            ).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionUnavailable))
        }

        let invalidParameterReferences = [
            ActionReference(key: validKey, schemaVersion: 0),
            ActionReference(key: validKey, schemaVersion: 2),
            ActionReference(key: validKey, schemaVersion: 1, parameters: nonEmptyParameters),
        ]
        for reference in invalidParameterReferences {
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(PluginKitLocalization.actionInvalidParameters)
            )
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            ).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionInvalidParameters))
        }

        XCTAssertEqual(pasteboard.string(forType: .string), "do not clear")
    }

    func testDeactivationInvalidatesPendingAndInactiveHandlesAcrossReactivation() async throws {
        let pasteboard = makePasteboard(initialString: "keep while inactive")
        let plugin = ClipboardClearPlugin(pasteboard: pasteboard)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let pendingHandle = try plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )
        let staleAcrossReactivation = try plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )
        plugin.deactivate(reason: .disabled)

        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertEqual(
            plugin.actionAvailability(for: reference),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )

        let pendingResult = await pendingHandle.result()
        XCTAssertEqual(pendingResult, .failed(message: PluginKitLocalization.actionUnavailable))
        XCTAssertEqual(pasteboard.string(forType: .string), "keep while inactive")

        let inactiveHandle = try plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )
        plugin.handleAction(.invokeAction(controlID: "execute"))
        XCTAssertEqual(pasteboard.string(forType: .string), "keep while inactive")

        plugin.activate(context: PluginRuntimeContext(pluginID: ClipboardClearPlugin.pluginID))
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertTrue(plugin.actionAvailability(for: reference).isAvailable)

        let staleResult = await staleAcrossReactivation.result()
        XCTAssertEqual(staleResult, .failed(message: PluginKitLocalization.actionUnavailable))
        let inactiveResult = await inactiveHandle.result()
        XCTAssertEqual(inactiveResult, .failed(message: PluginKitLocalization.actionUnavailable))
        XCTAssertEqual(pasteboard.string(forType: .string), "keep while inactive")

        let reactivatedResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(reactivatedResult, .succeeded())
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    func testCancellingHandleBeforeExecutionPreservesPasteboard() async throws {
        let pasteboard = makePasteboard(initialString: "cancelled value")
        let plugin = ClipboardClearPlugin(pasteboard: pasteboard)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let handle = try plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )
        handle.cancel()

        let result = await handle.result()
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(pasteboard.string(forType: .string), "cancelled value")
    }

    func testCanonicalActionReflectsLivePasteboardStateWithoutRefresh() async throws {
        let pasteboard = makePasteboard(initialString: nil)
        let plugin = ClipboardClearPlugin(pasteboard: pasteboard)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        var stateChanges = 0
        plugin.onStateChange = { stateChanges += 1 }

        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
        let emptyResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        guard case .failed = emptyResult else {
            return XCTFail("Expected empty clipboard invocation to fail, got \(emptyResult)")
        }
        XCTAssertEqual(stateChanges, 0)

        pasteboard.setString("fresh value", forType: .string)
        XCTAssertTrue(plugin.actionAvailability(for: reference).isAvailable)
        let clearedResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(clearedResult, .succeeded())
        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertEqual(stateChanges, 1)
    }

    func testFailedClearReportsErrorAndNotifiesWhenClearedOnRefreshOrReactivate() async throws {
        var stillHasContents = true
        var clearCalls = 0
        let plugin = ClipboardClearPlugin(
            hasContentsProvider: { stillHasContents },
            clearContentsHandler: { clearCalls += 1 }
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        var stateChanges = 0
        plugin.onStateChange = { stateChanges += 1 }

        let failedClearResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(clearCalls, 1)
        guard case .failed = failedClearResult else {
            return XCTFail("Expected failed clear when contents remain, got \(failedClearResult)")
        }
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChanges, 1)

        plugin.activate(context: PluginRuntimeContext(pluginID: ClipboardClearPlugin.pluginID))
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChanges, 2)

        _ = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertNotNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChanges, 3)

        stillHasContents = false
        plugin.refresh()
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChanges, 4)
    }

    func testActionSearchKeywordsIncludeExpectedMultilingualTermsWithoutDuplicates() throws {
        let pasteboard = makePasteboard(initialString: nil)
        let plugin = ClipboardClearPlugin(pasteboard: pasteboard)
        let definition = try XCTUnwrap(plugin.actionDefinitions.first)
        let lowered = definition.keywords.map { $0.lowercased() }

        XCTAssertEqual(Set(lowered).count, lowered.count)
        for expected in ["clipboard", "pasteboard", "clear", "empty", "wipe", "剪贴板"] {
            XCTAssertTrue(
                lowered.contains(expected),
                "Expected keyword '\(expected)' in \(definition.keywords)"
            )
        }
    }

    private func makePasteboard(initialString: String?) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: .init("ClipboardClearPluginTests.\(UUID().uuidString)"))
        pasteboard.clearContents()
        if let initialString {
            pasteboard.setString(initialString, forType: .string)
        }
        return pasteboard
    }
}
