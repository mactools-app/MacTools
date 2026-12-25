import XCTest
import MacToolsPluginKit
@testable import LockScreenPlugin

@MainActor
final class LockScreenPluginTests: XCTestCase {
    func testPluginContract() {
        let plugin = LockScreenPlugin()

        XCTAssertEqual(plugin.metadata.id, "lock-screen")
        XCTAssertEqual(plugin.rowDescriptor.controlStyle, .button)
        XCTAssertEqual(plugin.rowDescriptor.menuActionBehavior, .dismissBeforeHandling)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertEqual(plugin.commandDefinitions.count, 1)
        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["execute"])
        XCTAssertEqual(plugin.actionDefinitions.first?.externalInvocationPolicy, .confirmAlways)
        XCTAssertNotNil(plugin.actionDefinitions.first?.confirmation)
    }

    func testRunLinkConfirmationUsesSelectedLanguage() throws {
        let original = UserDefaults.standard.string(
            forKey: PluginRuntimeLocalization.preferenceUserDefaultsKey
        )
        defer { PluginRuntimeLocalization.source.setPreference(original) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundleURL = directory.appendingPathComponent("LockScreenTests.bundle", isDirectory: true)
        let languageURL = bundleURL.appendingPathComponent("en.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: languageURL, withIntermediateDirectories: true)
        try [
            "\"action.confirmation.title\" = \"Lock the Screen?\";",
            "\"action.confirmation.confirm\" = \"Lock\";",
        ].joined(separator: "\n").write(
            to: languageURL.appendingPathComponent("Localizable.strings"),
            atomically: true,
            encoding: .utf8
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        PluginRuntimeLocalization.source.setPreference("en")
        let plugin = LockScreenPlugin(
            localization: PluginLocalization(bundle: try XCTUnwrap(Bundle(url: bundleURL)))
        )

        let confirmation = try XCTUnwrap(plugin.actionDefinitions.first?.confirmation)
        XCTAssertEqual(confirmation.title, "Lock the Screen?")
        XCTAssertEqual(confirmation.confirmButtonTitle, "Lock")
    }

    func testCanonicalActionReportsImmediateLockFailure() async throws {
        let plugin = LockScreenPlugin(lockRequest: { false })
        var observedStates: [PluginPanelRowState] = []
        plugin.onStateChange = { observedStates.append(plugin.rowState) }
        let reference = ActionReference(
            key: ActionKey(providerID: "lock-screen", actionID: "execute")
        )

        let result = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()

        guard case let .failed(message) = result else {
            return XCTFail("Expected lock failure, got \(result)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(plugin.rowState.errorMessage, message)
        XCTAssertEqual(observedStates.count, 2)
        XCTAssertFalse(observedStates[0].isEnabled)
        XCTAssertTrue(observedStates[1].isEnabled)
        XCTAssertEqual(observedStates[1].errorMessage, message)
    }

    func testSuccessfulRetryClearsPanelErrorAndNotifiesHost() async throws {
        let results = LockRequestResultSequence([false, true])
        let plugin = LockScreenPlugin(lockRequest: { results.next() })
        var hostState = plugin.rowState
        var stateChangeCount = 0
        plugin.onStateChange = {
            stateChangeCount += 1
            hostState = plugin.rowState
        }
        let invocation = ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: "lock-screen", actionID: "execute")
            ),
            source: .test,
            mode: .background
        )

        let failure = try await plugin.beginAction(invocation).result()
        guard case .failed = failure else {
            return XCTFail("Expected initial lock failure, got \(failure)")
        }
        XCTAssertNotNil(hostState.errorMessage)
        XCTAssertTrue(hostState.isEnabled)
        XCTAssertEqual(stateChangeCount, 2)

        let success = try await plugin.beginAction(invocation).result()
        XCTAssertEqual(success, .succeeded())
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertNil(hostState.errorMessage)
        XCTAssertTrue(hostState.isEnabled)
        XCTAssertEqual(stateChangeCount, 4)
    }

    func testCanonicalActionRejectsInvalidProviderActionSchemaAndParameters() async throws {
        let counter = LockRequestCounter()
        let plugin = LockScreenPlugin(lockRequest: {
            counter.count += 1
            return true
        })
        let nonEmptyParameters = try ActionParameterSet(["force": .boolean(true)])
        let invalidReferences = [
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "execute")),
            ActionReference(key: ActionKey(providerID: "lock-screen", actionID: "unlock")),
            ActionReference(
                key: ActionKey(providerID: "lock-screen", actionID: "execute"),
                schemaVersion: 2
            ),
            ActionReference(
                key: ActionKey(providerID: "lock-screen", actionID: "execute"),
                schemaVersion: 0
            ),
            ActionReference(
                key: ActionKey(providerID: "lock-screen", actionID: "execute"),
                parameters: nonEmptyParameters
            ),
        ]

        for reference in invalidReferences {
            let availability = plugin.actionAvailability(for: reference)
            XCTAssertFalse(availability.isAvailable, "Expected \(reference) to be unavailable")

            let result = try await plugin.beginAction(ActionInvocation(
                reference: reference,
                source: .test,
                mode: .background
            )).result()
            XCTAssertEqual(
                result,
                .failed(message: PluginKitLocalization.actionInvalidParameters),
                "Expected invalid-parameters failure for \(reference)"
            )
        }

        XCTAssertEqual(counter.count, 0)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testDeactivatedPluginBlocksActionsCommandsAndHandlesAcrossReactivation() async throws {
        let counter = LockRequestCounter()
        let plugin = LockScreenPlugin(lockRequest: {
            counter.count += 1
            return true
        })
        let reference = ActionReference(
            key: ActionKey(providerID: "lock-screen", actionID: "execute")
        )
        let invocation = ActionInvocation(reference: reference, source: .test, mode: .background)

        let pendingHandle = try plugin.beginAction(invocation)
        plugin.deactivate(reason: .disabled)

        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)

        let pendingResult = await pendingHandle.result()
        XCTAssertEqual(pendingResult, .failed(message: PluginKitLocalization.actionUnavailable))

        let deactivatedResult = try await plugin.beginAction(invocation).result()
        XCTAssertEqual(deactivatedResult, .failed(message: PluginKitLocalization.actionUnavailable))

        plugin.handleCommand(id: "execute")
        plugin.handleAction(.invokeAction(controlID: "execute"))
        await Task.yield()
        XCTAssertEqual(counter.count, 0)

        let staleHandleAfterReactivate: ActionExecutionHandle
        plugin.activate(context: PluginRuntimeContext(pluginID: "lock-screen"))
        staleHandleAfterReactivate = try plugin.beginAction(invocation)
        plugin.handleAction(.invokeAction(controlID: "execute"))
        plugin.deactivate(reason: .disabled)
        plugin.activate(context: PluginRuntimeContext(pluginID: "lock-screen"))
        await Task.yield()

        XCTAssertEqual(counter.count, 0)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertTrue(plugin.actionAvailability(for: reference).isAvailable)

        let staleResult = await staleHandleAfterReactivate.result()
        XCTAssertEqual(staleResult, .failed(message: PluginKitLocalization.actionUnavailable))
        XCTAssertEqual(counter.count, 0)

        let reactivatedResult = try await plugin.beginAction(invocation).result()
        XCTAssertEqual(reactivatedResult, .succeeded())
        XCTAssertEqual(counter.count, 1)
    }

    func testInFlightLockCancellationAndReactivationKeepHostStateSynchronized() async throws {
        let gate = LockRequestGate()
        let plugin = LockScreenPlugin(lockRequest: {
            await gate.wait()
        })
        var hostState = plugin.rowState
        plugin.onStateChange = { hostState = plugin.rowState }
        let reference = ActionReference(
            key: ActionKey(providerID: "lock-screen", actionID: "execute")
        )
        let invocation = ActionInvocation(reference: reference, source: .test, mode: .background)

        let handle = try plugin.beginAction(invocation)
        let task = Task { @MainActor in
            await handle.result()
        }
        await gate.waitUntilStarted()
        XCTAssertFalse(hostState.isEnabled)

        plugin.deactivate(reason: .disabled)
        plugin.activate(context: PluginRuntimeContext(pluginID: "lock-screen"))
        XCTAssertFalse(hostState.isEnabled)

        gate.finish(with: false)
        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertNil(hostState.errorMessage)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertTrue(hostState.isEnabled)
    }

    func testCancelledRetryNotifiesHostOfClearedErrorAndReenabledState() async throws {
        let gate = LockRequestGate()
        let calls = LockRequestCounter()
        let plugin = LockScreenPlugin(lockRequest: {
            calls.count += 1
            if calls.count == 1 {
                return false
            }
            return await gate.wait()
        })
        var hostState = plugin.rowState
        plugin.onStateChange = { hostState = plugin.rowState }
        let reference = ActionReference(
            key: ActionKey(providerID: "lock-screen", actionID: "execute")
        )
        let invocation = ActionInvocation(reference: reference, source: .test, mode: .background)

        let failure = try await plugin.beginAction(invocation).result()
        guard case .failed = failure else {
            return XCTFail("Expected initial lock failure, got \(failure)")
        }
        XCTAssertNotNil(hostState.errorMessage)

        let retryHandle = try plugin.beginAction(invocation)
        let retryTask = Task { @MainActor in
            await retryHandle.result()
        }
        await gate.waitUntilStarted()
        XCTAssertNil(hostState.errorMessage)
        XCTAssertFalse(hostState.isEnabled)

        retryHandle.cancel()
        gate.finish(with: false)
        let retryResult = await retryTask.value
        XCTAssertEqual(retryResult, .cancelled)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertNil(hostState.errorMessage)
        XCTAssertTrue(hostState.isEnabled)
    }

    func testPanelActionReservesInFlightLockSynchronouslyAgainstConcurrentAction() async throws {
        let gate = LockRequestGate()
        let counter = LockRequestCounter()
        let plugin = LockScreenPlugin(lockRequest: {
            counter.count += 1
            return await gate.wait()
        })
        var hostState = plugin.rowState
        plugin.onStateChange = { hostState = plugin.rowState }
        let reference = ActionReference(
            key: ActionKey(providerID: "lock-screen", actionID: "execute")
        )
        let invocation = ActionInvocation(reference: reference, source: .test, mode: .background)

        plugin.handleAction(.invokeAction(controlID: "execute"))
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertFalse(hostState.isEnabled)
        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)

        let concurrentHandle = try plugin.beginAction(invocation)
        await gate.waitUntilStarted()
        gate.finish(with: true)
        for _ in 0..<20 where !plugin.rowState.isEnabled {
            await Task.yield()
        }

        let concurrentResult = await concurrentHandle.result()
        XCTAssertEqual(concurrentResult, .failed(message: PluginKitLocalization.actionUnavailable))
        XCTAssertEqual(counter.count, 1)
        XCTAssertTrue(hostState.isEnabled)
        XCTAssertTrue(plugin.actionAvailability(for: reference).isAvailable)
    }

    func testConcurrentActionInvocationIsRejectedWhileLockIsInFlight() async throws {
        let gate = LockRequestGate()
        let counter = LockRequestCounter()
        let plugin = LockScreenPlugin(lockRequest: {
            counter.count += 1
            return await gate.wait()
        })
        let reference = ActionReference(
            key: ActionKey(providerID: "lock-screen", actionID: "execute")
        )
        let invocation = ActionInvocation(reference: reference, source: .test, mode: .background)

        let firstHandle = try plugin.beginAction(invocation)
        let firstTask = Task { @MainActor in
            await firstHandle.result()
        }
        await gate.waitUntilStarted()

        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)

        let secondResult = try await plugin.beginAction(invocation).result()
        XCTAssertEqual(secondResult, .failed(message: PluginKitLocalization.actionUnavailable))

        gate.finish(with: true)
        let firstResult = await firstTask.value
        XCTAssertEqual(firstResult, .succeeded())
        XCTAssertEqual(counter.count, 1)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertTrue(plugin.actionAvailability(for: reference).isAvailable)
    }

    func testActionAndCommandDefinitionsExposeEnrichedSearchKeywords() throws {
        let plugin = LockScreenPlugin()
        let actionKeywords = try XCTUnwrap(plugin.actionDefinitions.first?.keywords)
        let commandKeywords = try XCTUnwrap(plugin.commandDefinitions.first?.keywords)

        for expected in ["lock", "screen", "lock screen", "lockscreen", "锁屏", "锁定屏幕"] {
            XCTAssertTrue(actionKeywords.contains(expected), "Missing action keyword: \(expected)")
            XCTAssertTrue(commandKeywords.contains(expected), "Missing command keyword: \(expected)")
        }
        XCTAssertEqual(actionKeywords.count, Set(actionKeywords).count)
    }

    func testManifestActionsMatchRuntimeDefinitions() throws {
        let plugin = LockScreenPlugin()

        try PluginManifestActionAssertions.assertConsistency(
            pluginDirectoryName: "LockScreen",
            definitions: plugin.actionDefinitions,
            permissionIDs: { _ in [] }
        )
    }
}

@MainActor
private final class LockRequestCounter {
    var count = 0
}

@MainActor
private final class LockRequestResultSequence {
    private var results: [Bool]

    init(_ results: [Bool]) {
        self.results = results
    }

    func next() -> Bool {
        results.removeFirst()
    }
}

@MainActor
private final class LockRequestGate {
    private var started = false
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var resultContinuation: CheckedContinuation<Bool, Never>?

    func wait() async -> Bool {
        started = true
        startContinuation?.resume()
        startContinuation = nil
        return await withCheckedContinuation { continuation in
            resultContinuation = continuation
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startContinuation = continuation
        }
    }

    func finish(with succeeded: Bool) {
        resultContinuation?.resume(returning: succeeded)
        resultContinuation = nil
    }
}
