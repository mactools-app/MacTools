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

    func testStaleCountRefreshDoesNotOverwriteNewerCount() async throws {
        let firstGate = AsyncGate()
        let callCounter = TrashCountProbe(itemCount: 5)
        let plugin = EmptyTrashPlugin(
            countItems: {
                let callNumber = await callCounter.nextCallNumber()
                if callNumber == 1 {
                    await firstGate.enterAndWait()
                    return 99
                }
                return 5
            },
            countRefreshDelay: .zero
        )

        plugin.panelItemDidBecomeVisible("control")
        await firstGate.waitUntilEntered()

        plugin.refresh()
        await waitForRequestCount(2, counter: callCounter)
        for _ in 0..<5 {
            await Task.yield()
        }
        XCTAssertEqual(plugin.rowState.subtitle, "5 个项目")

        await firstGate.resume()
        for _ in 0..<5 {
            await Task.yield()
        }
        XCTAssertEqual(plugin.rowState.subtitle, "5 个项目")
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

    func testUserCancelledAppleScriptEmptyReturnsCancelledWithoutPermissionError() async throws {
        var guidanceRequests: [String] = []
        let plugin = EmptyTrashPlugin(
            countItems: { 3 },
            emptyItems: {
                try await EmptyTrashPlugin.emptyTrashViaAppleScript { _ in
                    (output: nil, errorNumber: -128, errorMessage: "User canceled.")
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
                    (output: nil, errorNumber: -1743, errorMessage: "Not authorized to send Apple events to Finder.")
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

    func testAppleScriptGeneralFinderErrorSurfacesDetailWithoutPermissionError() async throws {
        var guidanceRequests: [String] = []
        let detail = "The operation can’t be completed because the item is in use."
        let plugin = EmptyTrashPlugin(
            countItems: { 2 },
            emptyItems: {
                try await EmptyTrashPlugin.emptyTrashViaAppleScript { _ in
                    (output: nil, errorNumber: -8072, errorMessage: detail)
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
        XCTAssertEqual(message, detail)
        XCTAssertEqual(plugin.rowState.errorMessage, detail)
        XCTAssertTrue(plugin.permissionState(for: "automation").isGranted)
        XCTAssertTrue(guidanceRequests.isEmpty)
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
