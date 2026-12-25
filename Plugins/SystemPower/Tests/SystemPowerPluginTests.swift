import CoreServices
import XCTest
import MacToolsPluginKit
@testable import SystemPowerPlugin

@MainActor
final class SystemPowerPluginTests: XCTestCase {
    func testManifestActionsMatchRuntimeDefinitions() throws {
        let plugin = makePlugin()

        try PluginManifestActionAssertions.assertConsistency(
            pluginDirectoryName: "SystemPower",
            definitions: plugin.actionDefinitions,
            permissionIDs: plugin.permissionRequirementIDs(for:)
        )
    }

    func testCanonicalActionsAreForegroundOnlyAndUnavailableToRunLinks() {
        let plugin = makePlugin()

        XCTAssertEqual(
            plugin.actionDefinitions.map(\.key.actionID),
            ["sleep", "log-out", "restart", "shut-down"]
        )
        for definition in plugin.actionDefinitions {
            XCTAssertEqual(definition.risk, .safe)
            XCTAssertEqual(definition.externalInvocationPolicy, .unavailable)
            XCTAssertEqual(definition.capabilities, [.foregroundInteractive])
        }
    }

    func testAutomationPermissionIsMappedOnlyToLoginWindowActions() throws {
        let plugin = makePlugin()
        let requirement = try XCTUnwrap(plugin.permissionRequirements.first)

        XCTAssertEqual(requirement.id, "automation")
        XCTAssertEqual(
            plugin.permissionRequirementIDs(
                for: ActionKey(providerID: "system-power", actionID: "sleep")
            ),
            []
        )
        for actionID in ["log-out", "restart", "shut-down"] {
            XCTAssertEqual(
                plugin.permissionRequirementIDs(
                    for: ActionKey(providerID: "system-power", actionID: actionID)
                ),
                ["automation"]
            )
        }
    }

    func testCanonicalActionsDispatchTheRequestedOperation() async throws {
        let recorder = SystemPowerOperationRecorder()
        let plugin = makePlugin { operation in
            recorder.operations.append(operation)
            return .succeeded
        }

        for definition in plugin.actionDefinitions {
            let reference = ActionReference(key: definition.key)
            let result = try await plugin.beginAction(ActionInvocation(
                reference: reference,
                source: .test,
                mode: .foreground
            )).result()
            XCTAssertEqual(result, .succeeded())
        }

        XCTAssertEqual(recorder.operations, SystemPowerOperation.allCases)
    }

    func testFailureIsReportedInThePanelState() async throws {
        let plugin = makePlugin { _ in .failed }
        let reference = ActionReference(
            key: ActionKey(providerID: "system-power", actionID: "restart")
        )

        let result = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .foreground
        )).result()

        guard case .failed = result else {
            return XCTFail("Expected the operation to fail, got \(result)")
        }
        XCTAssertNotNil(plugin.rowState.errorMessage)
    }

    func testSuccessfulRetryClearsPanelErrorAndNotifiesTheHost() async throws {
        let results = SystemPowerOperationResultSequence([.failed, .succeeded])
        let plugin = makePlugin { _ in results.next() }
        var stateChangeCount = 0
        var lastObservedRowEnabled: Bool?
        plugin.onStateChange = {
            stateChangeCount += 1
            lastObservedRowEnabled = plugin.rowState.isEnabled
        }
        let invocation = ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: "system-power", actionID: "restart")
            ),
            source: .test,
            mode: .foreground
        )

        let failure = try await plugin.beginAction(invocation).result()
        guard case .failed = failure else {
            return XCTFail("Expected the first operation to fail, got \(failure)")
        }
        XCTAssertNotNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChangeCount, 2)
        XCTAssertEqual(lastObservedRowEnabled, true)

        let success = try await plugin.beginAction(invocation).result()
        XCTAssertEqual(success, .succeeded())
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChangeCount, 4)
        XCTAssertEqual(lastObservedRowEnabled, true)
    }

    func testAutomationDenialShowsGuidanceAndSuccessfulRetryRestoresPermissionState() async throws {
        let results = SystemPowerOperationResultSequence([
            .automationPermissionDenied,
            .succeeded,
        ])
        let plugin = makePlugin { _ in results.next() }
        var requestedPermissionID: String?
        var guidanceObservedRowEnabled: Bool?
        var guidanceObservedSleepAvailable: Bool?
        var guidanceObservedShutDownAvailable: Bool?
        var stateChangeCount = 0
        let sleepReference = ActionReference(
            key: ActionKey(providerID: "system-power", actionID: "sleep")
        )
        let reference = ActionReference(
            key: ActionKey(providerID: "system-power", actionID: "shut-down")
        )
        plugin.requestPermissionGuidance = {
            requestedPermissionID = $0
            guidanceObservedRowEnabled = plugin.rowState.isEnabled
            guidanceObservedSleepAvailable = plugin.actionAvailability(for: sleepReference).isAvailable
            guidanceObservedShutDownAvailable = plugin.actionAvailability(for: reference).isAvailable
        }
        plugin.onStateChange = { stateChangeCount += 1 }
        let invocation = ActionInvocation(
            reference: reference,
            source: .test,
            mode: .foreground
        )

        let result = try await plugin.beginAction(invocation).result()

        guard case .failed = result else {
            return XCTFail("Expected the denied operation to fail, got \(result)")
        }
        XCTAssertEqual(requestedPermissionID, "automation")
        XCTAssertEqual(guidanceObservedRowEnabled, true)
        XCTAssertEqual(guidanceObservedSleepAvailable, true)
        XCTAssertEqual(guidanceObservedShutDownAvailable, false)
        XCTAssertFalse(plugin.permissionState(for: "automation").isGranted)
        XCTAssertNotNil(plugin.permissionState(for: "automation").footnote)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChangeCount, 2)

        let retryResult = try await plugin.beginAction(invocation).result()

        XCTAssertEqual(retryResult, .succeeded())
        XCTAssertTrue(plugin.permissionState(for: "automation").isGranted)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChangeCount, 4)
    }

    func testInvalidSchemaParametersAndUnknownActionsAreRejected() async throws {
        let recorder = SystemPowerOperationRecorder()
        var preparationCount = 0
        let plugin = SystemPowerPlugin(
            presentationPreparation: { preparationCount += 1 },
            performOperation: { operation in
                recorder.operations.append(operation)
                return .succeeded
            },
            automationPermissionStatus: { .needsConsent }
        )

        let unknownReferences = [
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "sleep")),
            ActionReference(key: ActionKey(providerID: "system-power", actionID: "hibernate")),
        ]
        for reference in unknownReferences {
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(PluginKitLocalization.actionUnavailable)
            )
            XCTAssertEqual(plugin.permissionRequirementIDs(for: reference.key), [])
            let result = try await plugin.beginAction(ActionInvocation(
                reference: reference,
                source: .test,
                mode: .foreground
            )).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionUnavailable))
        }

        let validKey = ActionKey(providerID: "system-power", actionID: "sleep")
        let invalidReferences = [
            ActionReference(key: validKey, schemaVersion: 0),
            ActionReference(key: validKey, schemaVersion: 2),
            ActionReference(
                key: validKey,
                schemaVersion: 1,
                parameters: try ActionParameterSet(["delay": .integer(5)])
            ),
        ]
        for reference in invalidReferences {
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(PluginKitLocalization.actionInvalidParameters)
            )
            let result = try await plugin.beginAction(ActionInvocation(
                reference: reference,
                source: .test,
                mode: .foreground
            )).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionInvalidParameters))
        }

        plugin.handleAction(.invokeAction(controlID: "hibernate"))
        await Task.yield()

        XCTAssertTrue(recorder.operations.isEmpty)
        XCTAssertEqual(preparationCount, 0)
    }

    func testUnsupportedModesAndSourcesAreRejected() async throws {
        let recorder = SystemPowerOperationRecorder()
        var preparationCount = 0
        let plugin = SystemPowerPlugin(
            presentationPreparation: { preparationCount += 1 },
            performOperation: { operation in
                recorder.operations.append(operation)
                return .succeeded
            },
            automationPermissionStatus: { .needsConsent }
        )
        let reference = ActionReference(key: ActionKey(providerID: "system-power", actionID: "sleep"))
        let rejectedInvocations = [
            ActionInvocation(reference: reference, source: .test, mode: .background),
            ActionInvocation(reference: reference, source: .automaticRule, mode: .foreground),
            ActionInvocation(reference: reference, source: .runLink, mode: .foreground),
            ActionInvocation(reference: reference, source: .appIntent, mode: .foreground),
            ActionInvocation(reference: reference, source: .cli, mode: .foreground),
        ]

        for invocation in rejectedInvocations {
            let result = try await plugin.beginAction(invocation).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionUnavailable))
        }

        XCTAssertTrue(recorder.operations.isEmpty)
        XCTAssertEqual(preparationCount, 0)
    }

    func testDeactivationInvalidatesPendingAndQueuedActionsAcrossReactivation() async throws {
        let recorder = SystemPowerOperationRecorder()
        var permissionProbeCount = 0
        let statusBox = SystemPowerPermissionStatusBox(.needsConsent)
        let plugin = makePlugin(
            performOperation: { operation in
                recorder.operations.append(operation)
                return .succeeded
            },
            automationPermissionStatus: {
                permissionProbeCount += 1
                return statusBox.status
            }
        )
        var stateChangeCount = 0
        plugin.onStateChange = { stateChangeCount += 1 }
        let sleepReference = ActionReference(
            key: ActionKey(providerID: "system-power", actionID: "sleep")
        )
        let shutDownReference = ActionReference(
            key: ActionKey(providerID: "system-power", actionID: "shut-down")
        )
        let preDeactivateHandle = try plugin.beginAction(ActionInvocation(
            reference: shutDownReference,
            source: .test,
            mode: .foreground
        ))
        plugin.handleAction(.invokeAction(controlID: "log-out"))

        plugin.deactivate(reason: .disabled)

        XCTAssertEqual(stateChangeCount, 0)
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertTrue(
            plugin.rowState.detail?.primaryControls.allSatisfy { !$0.isEnabled } ?? false
        )
        for definition in plugin.actionDefinitions {
            XCTAssertEqual(
                plugin.actionAvailability(for: ActionReference(key: definition.key)),
                .unavailable(PluginKitLocalization.actionUnavailable)
            )
        }

        let whileInactiveHandle = try plugin.beginAction(ActionInvocation(
            reference: sleepReference,
            source: .test,
            mode: .foreground
        ))

        plugin.handleAction(.invokeAction(controlID: "sleep"))
        plugin.refresh()
        await Task.yield()

        XCTAssertTrue(recorder.operations.isEmpty)
        XCTAssertEqual(permissionProbeCount, 0)

        plugin.activate(context: PluginRuntimeContext(pluginID: "system-power"))
        await Task.yield()

        XCTAssertEqual(permissionProbeCount, 1)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertEqual(plugin.actionAvailability(for: sleepReference), .available)

        let preDeactivateResult = await preDeactivateHandle.result()
        XCTAssertEqual(preDeactivateResult, .failed(message: PluginKitLocalization.actionUnavailable))

        let whileInactiveResult = await whileInactiveHandle.result()
        XCTAssertEqual(whileInactiveResult, .failed(message: PluginKitLocalization.actionUnavailable))
        XCTAssertTrue(recorder.operations.isEmpty)

        let reactivatedResult = try await plugin.beginAction(ActionInvocation(
            reference: sleepReference,
            source: .test,
            mode: .foreground
        )).result()
        XCTAssertEqual(reactivatedResult, .succeeded())
        XCTAssertEqual(recorder.operations, [.sleep])
    }

    func testInFlightOperationNotifiesBlocksOverlapsAndCancelsWithoutSideEffects() async throws {
        let gate = SystemPowerOperationGate()
        let recorder = SystemPowerOperationRecorder()
        var requestedPermissionID: String?
        let plugin = makePlugin { operation in
            recorder.operations.append(operation)
            return await gate.wait()
        }
        var observedEnabledStates: [Bool] = []
        plugin.onStateChange = {
            observedEnabledStates.append(plugin.rowState.isEnabled)
        }
        plugin.requestPermissionGuidance = { requestedPermissionID = $0 }

        let restartReference = ActionReference(
            key: ActionKey(providerID: "system-power", actionID: "restart")
        )
        let sleepReference = ActionReference(
            key: ActionKey(providerID: "system-power", actionID: "sleep")
        )

        let firstHandle = try plugin.beginAction(ActionInvocation(
            reference: restartReference,
            source: .test,
            mode: .foreground
        ))
        let firstTask = Task { @MainActor in
            await firstHandle.result()
        }
        await gate.waitUntilEntered()

        XCTAssertEqual(observedEnabledStates, [false])
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertEqual(
            plugin.actionAvailability(for: restartReference),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )
        XCTAssertEqual(
            plugin.actionAvailability(for: sleepReference),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )

        let overlappingResult = try await plugin.beginAction(ActionInvocation(
            reference: sleepReference,
            source: .test,
            mode: .foreground
        )).result()
        XCTAssertEqual(overlappingResult, .failed(message: PluginKitLocalization.actionUnavailable))

        plugin.handleAction(.invokeAction(controlID: "sleep"))
        await Task.yield()
        XCTAssertEqual(recorder.operations, [.restart])

        gate.resume(with: .succeeded)
        let firstResult = await firstTask.value
        XCTAssertEqual(firstResult, .succeeded())
        XCTAssertEqual(observedEnabledStates, [false, true])
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertEqual(plugin.actionAvailability(for: sleepReference), .available)

        let cancelledHandle = try plugin.beginAction(ActionInvocation(
            reference: restartReference,
            source: .test,
            mode: .foreground
        ))
        let cancelledTask = Task { @MainActor in
            await cancelledHandle.result()
        }
        await gate.waitUntilEntered()

        cancelledHandle.cancel()
        gate.resume(with: .automationPermissionDenied)

        let cancelledResult = await cancelledTask.value
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertNil(requestedPermissionID)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertTrue(plugin.permissionState(for: "automation").isGranted)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertEqual(observedEnabledStates, [false, true, false, true])

        let deactivatedHandle = try plugin.beginAction(ActionInvocation(
            reference: restartReference,
            source: .test,
            mode: .foreground
        ))
        let deactivatedTask = Task { @MainActor in
            await deactivatedHandle.result()
        }
        await gate.waitUntilEntered()

        plugin.deactivate(reason: .updating)
        gate.resume(with: .automationPermissionDenied)

        let deactivatedResult = await deactivatedTask.value
        XCTAssertEqual(deactivatedResult, .cancelled)
        XCTAssertNil(requestedPermissionID)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertTrue(plugin.permissionState(for: "automation").isGranted)
    }

    func testAutomationPermissionAndAvailabilityRecoverAcrossDenialGrantAndLocaleChange() async throws {
        let statusBox = SystemPowerPermissionStatusBox(.denied)
        let results = SystemPowerOperationResultSequence([
            .automationPermissionDenied,
            .succeeded,
        ])
        let plugin = makePlugin(
            performOperation: { _ in results.next() },
            automationPermissionStatus: { statusBox.status }
        )
        var stateChangeCount = 0
        plugin.onStateChange = { stateChangeCount += 1 }

        let unknownPermission = plugin.permissionState(for: "unknown-permission")
        XCTAssertTrue(unknownPermission.isGranted)
        XCTAssertNil(unknownPermission.footnote)

        let initialAutomation = plugin.permissionState(for: "automation")
        XCTAssertTrue(initialAutomation.isGranted)
        XCTAssertEqual(initialAutomation.statusTone, .neutral)

        let sleepReference = ActionReference(
            key: ActionKey(providerID: "system-power", actionID: "sleep")
        )
        let loginWindowReferences = ["log-out", "restart", "shut-down"].map {
            ActionReference(key: ActionKey(providerID: "system-power", actionID: $0))
        }

        plugin.activate(context: PluginRuntimeContext(pluginID: "system-power"))
        XCTAssertFalse(plugin.permissionState(for: "automation").isGranted)
        XCTAssertEqual(plugin.actionAvailability(for: sleepReference), .available)
        for reference in loginWindowReferences {
            XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
        }

        let denied = try await plugin.beginAction(ActionInvocation(
            reference: loginWindowReferences[2],
            source: .test,
            mode: .foreground
        )).result()
        guard case .failed = denied else {
            return XCTFail("Expected Automation denial to fail, got \(denied)")
        }

        let sleepResult = try await plugin.beginAction(ActionInvocation(
            reference: sleepReference,
            source: .test,
            mode: .foreground
        )).result()
        XCTAssertEqual(sleepResult, .succeeded())
        XCTAssertFalse(plugin.permissionState(for: "automation").isGranted)
        for reference in loginWindowReferences {
            XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
        }

        statusBox.status = nil
        let countBeforeUnknownRefresh = stateChangeCount
        plugin.refresh()
        XCTAssertEqual(stateChangeCount, countBeforeUnknownRefresh)
        XCTAssertFalse(plugin.permissionState(for: "automation").isGranted)

        statusBox.status = .granted
        XCTAssertEqual(plugin.actionAvailability(for: loginWindowReferences[1]), .available)
        let grantedState = plugin.permissionState(for: "automation")
        XCTAssertTrue(grantedState.isGranted)
        XCTAssertNil(grantedState.footnote)
        XCTAssertNil(grantedState.statusText)
        XCTAssertNil(plugin.rowState.errorMessage)
        for reference in loginWindowReferences {
            XCTAssertEqual(plugin.actionAvailability(for: reference), .available)
        }

        XCTAssertEqual(
            SystemPowerController.automationPermissionStatus(for: noErr),
            .granted
        )
        XCTAssertEqual(
            SystemPowerController.automationPermissionStatus(for: OSStatus(errAEEventNotPermitted)),
            .denied
        )
        XCTAssertEqual(
            SystemPowerController.automationPermissionStatus(
                for: OSStatus(errAEEventWouldRequireUserConsent)
            ),
            .needsConsent
        )
        XCTAssertNil(
            SystemPowerController.automationPermissionStatus(for: OSStatus(procNotFound))
        )
    }

    private func makePlugin(
        performOperation: @escaping @MainActor @Sendable (SystemPowerOperation) async -> SystemPowerOperationResult = { _ in .succeeded },
        automationPermissionStatus: @escaping @MainActor @Sendable () -> SystemPowerAutomationPermissionStatus? = { .needsConsent }
    ) -> SystemPowerPlugin {
        SystemPowerPlugin(
            presentationPreparation: {},
            performOperation: performOperation,
            automationPermissionStatus: automationPermissionStatus
        )
    }
}

@MainActor
private final class SystemPowerOperationRecorder {
    var operations: [SystemPowerOperation] = []
}

@MainActor
private final class SystemPowerOperationResultSequence {
    private var results: [SystemPowerOperationResult]

    init(_ results: [SystemPowerOperationResult]) {
        self.results = results
    }

    func next() -> SystemPowerOperationResult {
        results.removeFirst()
    }
}

@MainActor
private final class SystemPowerOperationGate {
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var resultContinuation: CheckedContinuation<SystemPowerOperationResult, Never>?
    private var hasEntered = false

    func wait() async -> SystemPowerOperationResult {
        hasEntered = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        return await withCheckedContinuation { continuation in
            resultContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        if hasEntered {
            hasEntered = false
            return
        }
        await withCheckedContinuation { continuation in
            enteredContinuation = continuation
        }
        hasEntered = false
    }

    func resume(with result: SystemPowerOperationResult) {
        let continuation = resultContinuation
        resultContinuation = nil
        continuation?.resume(returning: result)
    }
}

@MainActor
private final class SystemPowerPermissionStatusBox {
    var status: SystemPowerAutomationPermissionStatus?

    init(_ status: SystemPowerAutomationPermissionStatus?) {
        self.status = status
    }
}
