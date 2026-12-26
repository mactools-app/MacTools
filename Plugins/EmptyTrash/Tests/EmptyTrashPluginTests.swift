import XCTest
import MacToolsPluginKit
@testable import EmptyTrashPlugin

@MainActor
final class EmptyTrashPluginTests: XCTestCase {
    func testRowAndWidgetShareVisibleRefreshLifetime() async throws {
        let counter = TrashCountProbe(itemCount: 3)
        let plugin = EmptyTrashPlugin(countItems: { await counter.countItems() }, countRefreshDelay: .zero)
        let items = plugin.panelItems
        let rowVisibility = try XCTUnwrap(items.first { $0.id == "control" }?.visibilityHandler)
        let widgetVisibility = try XCTUnwrap(items.first { $0.id == "quick-control" }?.visibilityHandler)
        widgetVisibility(true)
        await waitForRequestCount(1, counter: counter)
        rowVisibility(true)
        widgetVisibility(false)
        plugin.refresh()
        await waitForRequestCount(2, counter: counter)
        rowVisibility(false)
        plugin.refresh()
        try await Task.sleep(for: .milliseconds(20))
        let hiddenCount = await counter.requestCountValue()
        XCTAssertEqual(hiddenCount, 2, "Hiding one view must not stop another; hiding both stops refresh work")
        widgetVisibility(true)
        await waitForRequestCount(3, counter: counter)
        widgetVisibility(false)
    }

    func testRefreshDoesNotCountItemsWhilePrimaryPanelIsHidden() async {
        let counter = TrashCountProbe(itemCount: 3)
        let plugin = EmptyTrashPlugin(
            countItems: { await counter.countItems() },
            countRefreshDelay: .zero
        )

        plugin.refresh()
        await Task.yield()

        let requestCount = await counter.requestCountValue()
        XCTAssertEqual(requestCount, 0)
        XCTAssertFalse(plugin.rowState.isEnabled)
    }

    func testPrimaryPanelVisibilityRefreshesTrashCount() async {
        let counter = TrashCountProbe(itemCount: 3)
        let plugin = EmptyTrashPlugin(
            countItems: { await counter.countItems() },
            countRefreshDelay: .zero
        )

        plugin.panelItemDidBecomeVisible("control")

        await waitForRequestCount(1, counter: counter)
        let requestCount = await counter.requestCountValue()
        XCTAssertEqual(requestCount, 1)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertEqual(plugin.rowState.subtitle, "3 个项目")
    }

    func testVisibleCountRefreshesAreDebounced() async {
        let counter = TrashCountProbe(itemCount: 2)
        let plugin = EmptyTrashPlugin(
            countItems: { await counter.countItems() },
            countRefreshDelay: .zero
        )

        plugin.panelItemDidBecomeVisible("control")
        plugin.refresh()
        plugin.refresh()

        await waitForRequestCount(1, counter: counter)
        for _ in 0..<5 {
            await Task.yield()
        }

        let requestCount = await counter.requestCountValue()
        XCTAssertEqual(requestCount, 1)
    }

    func testSupersededCountRefreshDoesNotClobberReplacementCancellationHandle() async throws {
        let firstGate = AsyncGate()
        let callCounter = TrashCountProbe(itemCount: 7)
        let plugin = EmptyTrashPlugin(
            countItems: {
                let callNumber = await callCounter.nextCallNumber()
                if callNumber == 1 {
                    await firstGate.enterAndWait()
                    throw CancellationError()
                }
                return 7
            },
            countRefreshDelay: .milliseconds(30)
        )
        var stateChanges = 0
        plugin.onStateChange = { stateChanges += 1 }

        plugin.panelItemDidBecomeVisible("control")
        await firstGate.waitUntilEntered()

        // Supersede in-flight Task 1 with delayed Task 2, let Task 1 unwind via CancellationError,
        // then hide the panel before Task 2's delay expires.
        plugin.refresh()
        await firstGate.resume()
        try await Task.sleep(for: .milliseconds(10))
        plugin.panelItemDidBecomeHidden("control")
        try await Task.sleep(for: .milliseconds(50))

        let totalCalls = await callCounter.requestCountValue()
        XCTAssertEqual(totalCalls, 1)
        XCTAssertEqual(plugin.rowState.subtitle, "废纸篓为空")
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertEqual(stateChanges, 0)
    }

    func testCanonicalActionCountsAndEmptiesWithoutOpeningThePanel() async throws {
        let counter = TrashCountProbe(itemCount: 3)
        let emptyProbe = TrashEmptyProbe()
        let plugin = EmptyTrashPlugin(
            countItems: { await counter.countItems() },
            emptyItems: { await emptyProbe.empty() },
            countRefreshDelay: .zero
        )
        let definition = try XCTUnwrap(plugin.actionDefinitions.first)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertEqual(definition.risk, .confirmationRequired)
        XCTAssertEqual(definition.externalInvocationPolicy, .confirmAlways)
        XCTAssertFalse(definition.capabilities.contains(.cancellable))
        XCTAssertEqual(definition.executionTimeoutSeconds, 600)
        XCTAssertEqual(plugin.permissionRequirements.map(\.id), ["automation"])
        XCTAssertEqual(
            plugin.permissionRequirementIDs(for: definition.key),
            ["automation"]
        )

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        let emptyCount = await emptyProbe.emptyCount()
        XCTAssertEqual(emptyCount, 1)
        XCTAssertEqual(plugin.rowState.subtitle, "废纸篓为空")
    }

    func testCanonicalActionFailsWhenTrashCannotBeCounted() async throws {
        struct CountFailure: Error {}
        let emptyProbe = TrashEmptyProbe()
        let plugin = EmptyTrashPlugin(
            countItems: { throw CountFailure() },
            emptyItems: { await emptyProbe.empty() },
            countRefreshDelay: .zero
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()

        guard case .failed = result else {
            return XCTFail("Expected count failure, got \(result)")
        }
        let emptyCount = await emptyProbe.emptyCount()
        XCTAssertEqual(emptyCount, 0)
    }

    func testCanonicalActionRejectsInvalidProviderActionSchemaVersionAndParameters() async throws {
        let counter = TrashCountProbe(itemCount: 2)
        let emptyProbe = TrashEmptyProbe()
        let plugin = EmptyTrashPlugin(
            countItems: { await counter.countItems() },
            emptyItems: { await emptyProbe.empty() },
            countRefreshDelay: .zero
        )
        let validKey = ActionKey(providerID: plugin.metadata.id, actionID: "empty")
        let unexpectedParams = try ActionParameterSet(["force": .boolean(true)])

        let wrongProvider = ActionReference(
            key: ActionKey(providerID: "other-plugin", actionID: "empty"),
            schemaVersion: 1
        )
        let wrongAction = ActionReference(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "unknown"),
            schemaVersion: 1
        )
        let wrongSchema = ActionReference(key: validKey, schemaVersion: 2)
        let extraParameters = ActionReference(key: validKey, schemaVersion: 1, parameters: unexpectedParams)

        XCTAssertEqual(
            plugin.actionAvailability(for: wrongProvider),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )
        XCTAssertEqual(
            plugin.actionAvailability(for: wrongAction),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )
        XCTAssertEqual(
            plugin.actionAvailability(for: wrongSchema),
            .unavailable(PluginKitLocalization.actionInvalidParameters)
        )
        XCTAssertEqual(
            plugin.actionAvailability(for: extraParameters),
            .unavailable(PluginKitLocalization.actionInvalidParameters)
        )

        for invalidReference in [wrongProvider, wrongAction, wrongSchema, extraParameters] {
            let result = try await plugin.beginAction(
                ActionInvocation(reference: invalidReference, source: .test, mode: .background)
            ).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionInvalidParameters))
        }

        let countCalls = await counter.requestCountValue()
        let emptyCalls = await emptyProbe.emptyCount()
        XCTAssertEqual(countCalls, 0)
        XCTAssertEqual(emptyCalls, 0)
    }

    func testDeactivatedPluginRejectsActionsAndInvalidatesPriorHandles() async throws {
        let counter = TrashCountProbe(itemCount: 4)
        let emptyProbe = TrashEmptyProbe()
        let plugin = EmptyTrashPlugin(
            countItems: { await counter.countItems() },
            emptyItems: { await emptyProbe.empty() },
            countRefreshDelay: .zero
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        plugin.panelItemDidBecomeVisible("control")
        await waitForRequestCount(1, counter: counter)
        XCTAssertTrue(plugin.rowState.isEnabled)

        let staleHandle = try plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )

        plugin.deactivate(reason: .disabled)

        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertEqual(
            plugin.actionAvailability(for: reference),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )

        let deactivatedResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(deactivatedResult, .failed(message: PluginKitLocalization.actionUnavailable))

        plugin.panelItemDidBecomeVisible("control")
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "execute"))
        try await Task.sleep(for: .milliseconds(20))

        let countWhileInactive = await counter.requestCountValue()
        let emptyWhileInactive = await emptyProbe.emptyCount()
        XCTAssertEqual(countWhileInactive, 1)
        XCTAssertEqual(emptyWhileInactive, 0)

        plugin.activate(context: PluginRuntimeContext(pluginID: plugin.metadata.id))
        XCTAssertEqual(plugin.actionAvailability(for: reference), .available)

        let staleHandleResult = await staleHandle.result()
        XCTAssertEqual(staleHandleResult, .cancelled)
        let emptyAfterStaleHandle = await emptyProbe.emptyCount()
        XCTAssertEqual(emptyAfterStaleHandle, 0)

        let reactivatedResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(reactivatedResult, .succeeded())
        let emptyAfterReactivate = await emptyProbe.emptyCount()
        XCTAssertEqual(emptyAfterReactivate, 1)
    }

    func testCanonicalCountNotifiesStateChangesAndCancelsCleanlyOnDeactivateOrHandleCancel() async throws {
        let gate = AsyncGate()
        let emptyProbe = TrashEmptyProbe()
        let plugin = EmptyTrashPlugin(
            countItems: {
                await gate.enterAndWait()
                try Task.checkCancellation()
                return 3
            },
            emptyItems: { await emptyProbe.empty() },
            countRefreshDelay: .zero
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        var stateChanges = 0
        plugin.onStateChange = { stateChanges += 1 }

        let cancelHandle = try plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )
        let cancelTask = Task { await cancelHandle.result() }

        await gate.waitUntilEntered()
        XCTAssertEqual(stateChanges, 1)
        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
        XCTAssertFalse(plugin.rowState.isEnabled)

        let overlapResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        guard case .failed = overlapResult else {
            return XCTFail("Expected overlapping action to fail while count is in progress, got \(overlapResult)")
        }

        cancelHandle.cancel()
        await gate.resume()

        let cancelledResult = await cancelTask.value
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertEqual(stateChanges, 2)
        XCTAssertEqual(plugin.actionAvailability(for: reference), .available)

        let deactivateGate = AsyncGate()
        let deactivatePlugin = EmptyTrashPlugin(
            countItems: {
                await deactivateGate.enterAndWait()
                return 3
            },
            emptyItems: { await emptyProbe.empty() },
            countRefreshDelay: .zero
        )
        let deactivateHandle = try deactivatePlugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )
        let deactivateTask = Task { await deactivateHandle.result() }

        await deactivateGate.waitUntilEntered()
        deactivatePlugin.deactivate(reason: .disabled)
        await deactivateGate.resume()

        let deactivatedResult = await deactivateTask.value
        XCTAssertEqual(deactivatedResult, .cancelled)
        let emptyCalls = await emptyProbe.emptyCount()
        XCTAssertEqual(emptyCalls, 0)

        deactivatePlugin.activate(context: PluginRuntimeContext(pluginID: deactivatePlugin.metadata.id))
        XCTAssertEqual(deactivatePlugin.actionAvailability(for: reference), .available)
    }

    func testUserCancelledAppleScriptEmptyReturnsCancelledWithoutPermissionError() async throws {
        var guidanceRequests: [String] = []
        let plugin = EmptyTrashPlugin(
            countItems: { 3 },
            emptyItems: {
                try await EmptyTrashPlugin.emptyTrashViaAppleScript { _ in
                    EmptyTrashScriptExecutionResult(
                        terminationStatus: 1,
                        standardError: "0:37: execution error: Finder got an error: User canceled. (-128)"
                    )
                }
            },
            countRefreshDelay: .zero
        )
        plugin.requestPermissionGuidance = { guidanceRequests.append($0) }
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .cancelled)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(plugin.rowState.subtitle, "3 个项目")
        XCTAssertTrue(plugin.permissionState(for: "automation").isGranted)
        XCTAssertTrue(guidanceRequests.isEmpty)
        XCTAssertEqual(plugin.actionAvailability(for: reference), .available)
    }

    func testAppleScriptAutomationDeniedMarksPermissionAndRequestsGuidance() async throws {
        var guidanceRequests: [String] = []
        let plugin = EmptyTrashPlugin(
            countItems: { 2 },
            emptyItems: {
                try await EmptyTrashPlugin.emptyTrashViaAppleScript { _ in
                    EmptyTrashScriptExecutionResult(
                        terminationStatus: 1,
                        standardError: "0:37: execution error: Not authorized to send Apple events to Finder. (-1743)"
                    )
                }
            },
            countRefreshDelay: .zero
        )
        plugin.requestPermissionGuidance = { guidanceRequests.append($0) }
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        guard case let .failed(message) = result else {
            return XCTFail("Expected permission denial failure, got \(result)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(plugin.rowState.errorMessage, message)
        XCTAssertFalse(plugin.permissionState(for: "automation").isGranted)
        XCTAssertEqual(plugin.permissionState(for: "automation").footnote, message)
        XCTAssertEqual(guidanceRequests, ["automation"])
    }

    func testAppleScriptFinderItemErrorSurfacesDetailWithoutFalsePermissionError() async throws {
        var guidanceRequests: [String] = []
        let stderr = "0:37: execution error: Finder got an error: The operation can’t be completed because the item “user canceled.txt” is in use. (-8072)"
        let plugin = EmptyTrashPlugin(
            countItems: { 2 },
            emptyItems: {
                try await EmptyTrashPlugin.emptyTrashViaAppleScript { _ in
                    EmptyTrashScriptExecutionResult(
                        terminationStatus: 1,
                        standardError: stderr
                    )
                }
            },
            countRefreshDelay: .zero
        )
        plugin.requestPermissionGuidance = { guidanceRequests.append($0) }
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        guard case let .failed(message) = result else {
            return XCTFail("Expected Finder failure, got \(result)")
        }
        XCTAssertTrue(message.contains("user canceled.txt"))
        XCTAssertFalse(message.hasPrefix("0:37:"))
        XCTAssertEqual(plugin.rowState.errorMessage, message)
        XCTAssertTrue(plugin.permissionState(for: "automation").isGranted)
        XCTAssertTrue(guidanceRequests.isEmpty)
    }

    func testAppleScriptResultParsersClassifyErrorsAndEdgeCases() throws {
        XCTAssertEqual(
            try EmptyTrashPlugin.parseTrashCountResult(
                EmptyTrashScriptExecutionResult(terminationStatus: 0, standardOutput: "5")
            ),
            5
        )
        XCTAssertThrowsError(
            try EmptyTrashPlugin.parseTrashCountResult(
                EmptyTrashScriptExecutionResult(terminationStatus: 0, standardOutput: "-1")
            )
        ) { error in
            XCTAssertEqual(error as? TrashOperationError, .countUnavailable)
        }
        XCTAssertThrowsError(
            try EmptyTrashPlugin.parseTrashCountResult(
                EmptyTrashScriptExecutionResult(
                    terminationStatus: 1,
                    standardError: "execution error: Finder got an error: User canceled. (-128)"
                )
            )
        ) { error in
            XCTAssertEqual(error as? TrashOperationError, .cancelled)
        }
        XCTAssertThrowsError(
            try EmptyTrashPlugin.validateEmptyTrashResult(
                EmptyTrashScriptExecutionResult(
                    terminationStatus: 1,
                    standardError: "execution error: Item “Not authorized to send Apple events.txt” is locked. (-8072)"
                )
            )
        ) { error in
            XCTAssertEqual(
                error as? TrashOperationError,
                .emptyFailed(detail: "Item “Not authorized to send Apple events.txt” is locked. (-8072)")
            )
        }
        XCTAssertThrowsError(
            try EmptyTrashPlugin.validateEmptyTrashResult(
                EmptyTrashScriptExecutionResult(
                    terminationStatus: 1,
                    standardError: "execution error: Finder got an error: User canceled."
                )
            )
        ) { error in
            XCTAssertEqual(error as? TrashOperationError, .cancelled)
        }
        XCTAssertThrowsError(
            try EmptyTrashPlugin.validateEmptyTrashResult(
                EmptyTrashScriptExecutionResult(terminationStatus: 1, standardError: "")
            )
        ) { error in
            XCTAssertEqual(error as? TrashOperationError, .emptyFailed(detail: nil))
        }
    }

    private func waitForRequestCount(
        _ expectedRequestCount: Int,
        counter: TrashCountProbe,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<20 {
            if await counter.requestCountValue() == expectedRequestCount {
                return
            }

            await Task.yield()
        }

        try? await Task.sleep(for: .milliseconds(50))
        if await counter.requestCountValue() == expectedRequestCount {
            return
        }

        let requestCount = await counter.requestCountValue()
        XCTAssertEqual(requestCount, expectedRequestCount, file: file, line: line)
    }
}

private actor TrashCountProbe {
    private(set) var requestCount = 0
    private let itemCount: Int

    init(itemCount: Int) {
        self.itemCount = itemCount
    }

    func nextCallNumber() -> Int {
        requestCount += 1
        return requestCount
    }

    func countItems() async -> Int {
        requestCount += 1
        return itemCount
    }

    func requestCountValue() -> Int {
        requestCount
    }
}

private actor TrashEmptyProbe {
    private var count = 0

    func empty() {
        count += 1
    }

    func emptyCount() -> Int {
        count
    }
}

private actor AsyncGate {
    private var entered = false
    private var resumed = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        guard !resumed else { return }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            enterWaiter = continuation
        }
    }

    func resume() {
        resumed = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
