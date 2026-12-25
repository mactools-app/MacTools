import XCTest
import MacToolsPluginKit
@testable import DisplaySleepPlugin

@MainActor
final class DisplaySleepPluginTests: XCTestCase {
    func testPluginContract() {
        let plugin = DisplaySleepPlugin()
        let validReference = ActionReference(
            key: ActionKey(providerID: "display-sleep", actionID: "execute")
        )

        XCTAssertEqual(plugin.metadata.id, "display-sleep")
        XCTAssertEqual(plugin.rowDescriptor.controlStyle, .button)
        XCTAssertEqual(plugin.rowDescriptor.menuActionBehavior, .dismissBeforeHandling)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(plugin.commandDefinitions.count, 1)
        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["execute"])
        XCTAssertEqual(plugin.actionDefinitions.first?.parameterSchemaVersion, 1)
        XCTAssertEqual(plugin.actionDefinitions.first?.externalInvocationPolicy, .confirmAlways)
        XCTAssertNotNil(plugin.actionDefinitions.first?.confirmation)
        XCTAssertTrue(plugin.actionDefinitions.first?.capabilities.contains(
            .changesDisplayConfiguration
        ) == true)
        XCTAssertEqual(plugin.actionAvailability(for: validReference), .available)

        let actionKeywords = Set(plugin.actionDefinitions.first?.keywords ?? [])
        let commandKeywords = Set(plugin.commandDefinitions.first?.keywords ?? [])
        for expected in ["display", "sleep", "turn off displays", "screen off", "关闭显示器", "息屏"] {
            XCTAssertTrue(actionKeywords.contains(expected), "Missing action keyword: \(expected)")
            XCTAssertTrue(commandKeywords.contains(expected), "Missing command keyword: \(expected)")
        }
    }

    func testRunLinkConfirmationSwitchesLanguageWithoutRecreatingPlugin() throws {
        let original = UserDefaults.standard.string(
            forKey: PluginRuntimeLocalization.preferenceUserDefaultsKey
        )
        defer { PluginRuntimeLocalization.source.setPreference(original) }
        let resource = try makeLocalizationBundle()
        defer { try? FileManager.default.removeItem(at: resource.directory) }
        let plugin = DisplaySleepPlugin(
            localization: PluginLocalization(bundle: resource.bundle)
        )

        PluginRuntimeLocalization.source.setPreference("en")
        XCTAssertEqual(
            try XCTUnwrap(plugin.actionDefinitions.first?.confirmation).title,
            "Put Displays to Sleep?"
        )

        PluginRuntimeLocalization.source.setPreference("ar")
        XCTAssertEqual(
            try XCTUnwrap(plugin.actionDefinitions.first?.confirmation).confirmButtonTitle,
            "سكون"
        )
    }

    func testCanonicalActionRejectsInvalidKeySchemaVersionAndParameters() async throws {
        @MainActor
        final class Counter {
            var prepareCount = 0
            var sleepCount = 0
        }
        let counter = Counter()
        let plugin = DisplaySleepPlugin(
            presentationPreparation: { counter.prepareCount += 1 },
            displaySleepRequest: {
                counter.sleepCount += 1
                return true
            }
        )

        let invalidReferences: [ActionReference] = [
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "execute")),
            ActionReference(key: ActionKey(providerID: "display-sleep", actionID: "unknown")),
            ActionReference(
                key: ActionKey(providerID: "display-sleep", actionID: "execute"),
                schemaVersion: 0
            ),
            ActionReference(
                key: ActionKey(providerID: "display-sleep", actionID: "execute"),
                schemaVersion: 2
            ),
            ActionReference(
                key: ActionKey(providerID: "display-sleep", actionID: "execute"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["force": .boolean(true)])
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
                mode: .background
            )).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionInvalidParameters))
        }

        XCTAssertEqual(counter.prepareCount, 0)
        XCTAssertEqual(counter.sleepCount, 0)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testDeactivatedPluginGuardsCanonicalActionsCommandsAndPanelActions() async throws {
        @MainActor
        final class Counter {
            var prepareCount = 0
            var sleepCount = 0
        }
        let counter = Counter()
        var stateChanges = 0
        let plugin = DisplaySleepPlugin(
            presentationPreparation: { counter.prepareCount += 1 },
            displaySleepRequest: {
                counter.sleepCount += 1
                return true
            }
        )
        plugin.onStateChange = { stateChanges += 1 }
        let reference = ActionReference(
            key: ActionKey(providerID: "display-sleep", actionID: "execute")
        )
        let invocation = ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )

        let pendingHandle = try plugin.beginAction(invocation)
        plugin.deactivate(reason: .disabled)

        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertEqual(
            plugin.actionAvailability(for: reference),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )
        let pendingResult = await pendingHandle.result()
        XCTAssertEqual(
            pendingResult,
            .failed(message: PluginKitLocalization.actionUnavailable)
        )
        let deactivatedResult = try await plugin.beginAction(invocation).result()
        XCTAssertEqual(
            deactivatedResult,
            .failed(message: PluginKitLocalization.actionUnavailable)
        )

        plugin.handleCommand(id: "execute")
        plugin.handleAction(.invokeAction(controlID: "execute"))
        await Task.yield()

        XCTAssertEqual(counter.prepareCount, 0)
        XCTAssertEqual(counter.sleepCount, 0)
        XCTAssertEqual(stateChanges, 0)

        plugin.activate(context: PluginRuntimeContext(pluginID: "display-sleep"))
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertEqual(plugin.actionAvailability(for: reference), .available)
        let reactivatedResult = try await plugin.beginAction(invocation).result()
        XCTAssertEqual(reactivatedResult, .succeeded())
        XCTAssertEqual(counter.prepareCount, 1)
        XCTAssertEqual(counter.sleepCount, 1)
    }

    func testCanonicalActionReportsDisplaySleepFailureAndClearsOnRecovery() async throws {
        @MainActor
        final class SleepOutcomeBox {
            var shouldSucceed = false
        }
        let outcome = SleepOutcomeBox()
        var stateChanges = 0
        let plugin = DisplaySleepPlugin(
            presentationPreparation: {},
            displaySleepRequest: { outcome.shouldSucceed }
        )
        plugin.onStateChange = { stateChanges += 1 }
        let reference = ActionReference(
            key: ActionKey(providerID: "display-sleep", actionID: "execute")
        )

        let failureResult = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()

        guard case let .failed(message) = failureResult else {
            return XCTFail("Expected display sleep failure, got \(failureResult)")
        }
        XCTAssertEqual(plugin.rowState.errorMessage, message)
        XCTAssertEqual(stateChanges, 1)

        outcome.shouldSucceed = true
        let recoveryResult = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()

        XCTAssertEqual(recoveryResult, .succeeded())
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChanges, 2)

        outcome.shouldSucceed = false
        let panelFailureUpdated = expectation(description: "panel action reports failure")
        plugin.onStateChange = { panelFailureUpdated.fulfill() }
        plugin.handleAction(.invokeAction(controlID: "execute"))
        await fulfillment(of: [panelFailureUpdated], timeout: 2.0)
        XCTAssertEqual(plugin.rowState.errorMessage, message)
    }

    func testCancelledAndStaleSleepFailuresDoNotCorruptRowState() async throws {
        @MainActor
        final class RequestQueue {
            var continuations: [CheckedContinuation<Bool, Never>] = []

            func enqueue() async -> Bool {
                await withCheckedContinuation { continuation in
                    continuations.append(continuation)
                }
            }
        }

        let queue = RequestQueue()
        var stateChanges = 0
        let plugin = DisplaySleepPlugin(
            presentationPreparation: {},
            displaySleepRequest: { await queue.enqueue() }
        )
        plugin.onStateChange = { stateChanges += 1 }
        let reference = ActionReference(
            key: ActionKey(providerID: "display-sleep", actionID: "execute")
        )
        let invocation = ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )

        let cancelledHandle = try plugin.beginAction(invocation)
        let cancelledTask = Task { @MainActor in
            await cancelledHandle.result()
        }
        while queue.continuations.isEmpty { await Task.yield() }
        cancelledHandle.cancel()
        queue.continuations.removeFirst().resume(returning: false)
        let cancelledResult = await cancelledTask.value
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChanges, 0)

        plugin.handleAction(.invokeAction(controlID: "execute"))
        while queue.continuations.isEmpty { await Task.yield() }
        plugin.deactivate(reason: .disabled)
        plugin.activate(context: PluginRuntimeContext(pluginID: "display-sleep"))
        queue.continuations.removeFirst().resume(returning: false)
        await Task.yield()
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChanges, 0)

        let olderHandle = try plugin.beginAction(invocation)
        let olderTask = Task { @MainActor in
            await olderHandle.result()
        }
        while queue.continuations.isEmpty { await Task.yield() }
        let olderContinuation = queue.continuations.removeFirst()

        let newerHandle = try plugin.beginAction(invocation)
        let newerTask = Task { @MainActor in
            await newerHandle.result()
        }
        while queue.continuations.isEmpty { await Task.yield() }
        let newerContinuation = queue.continuations.removeFirst()

        newerContinuation.resume(returning: true)
        let newerResult = await newerTask.value
        XCTAssertEqual(newerResult, .succeeded())

        olderContinuation.resume(returning: false)
        let olderResult = await olderTask.value
        guard case .failed = olderResult else {
            return XCTFail("Expected older invocation failure, got \(olderResult)")
        }
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(stateChanges, 0)
    }

    func testRunDisplaySleepCommandReportsProcessOutcomesTruthfully() async {
        let missingExecutable = URL(
            fileURLWithPath: "/nonexistent/mactools-display-sleep-\(UUID().uuidString)"
        )
        let missingSucceeded = await DisplaySleepPlugin.runDisplaySleepCommand(
            executableURL: missingExecutable,
            arguments: []
        )
        XCTAssertFalse(missingSucceeded)

        let nonZeroExit = await DisplaySleepPlugin.runDisplaySleepCommand(
            executableURL: URL(fileURLWithPath: "/usr/bin/false"),
            arguments: []
        )
        XCTAssertFalse(nonZeroExit)

        let signalTermination = await DisplaySleepPlugin.runDisplaySleepCommand(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "kill -TERM $$"]
        )
        XCTAssertFalse(signalTermination)

        let zeroExit = await DisplaySleepPlugin.runDisplaySleepCommand(
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            arguments: []
        )
        XCTAssertTrue(zeroExit)
    }

    private func makeLocalizationBundle() throws -> (bundle: Bundle, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundleURL = directory.appendingPathComponent("DisplaySleepTests.bundle", isDirectory: true)
        for (language, values) in [
            "en": [
                "action.confirmation.title": "Put Displays to Sleep?",
                "action.confirmation.confirm": "Sleep",
            ],
            "ar": [
                "action.confirmation.title": "وضع شاشات العرض في السكون؟",
                "action.confirmation.confirm": "سكون",
            ],
        ] {
            let languageURL = bundleURL.appendingPathComponent("\(language).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: languageURL, withIntermediateDirectories: true)
            try values.map { "\"\($0.key)\" = \"\($0.value)\";" }
                .joined(separator: "\n")
                .write(
                    to: languageURL.appendingPathComponent("Localizable.strings"),
                    atomically: true,
                    encoding: .utf8
                )
        }
        return (try XCTUnwrap(Bundle(url: bundleURL)), directory)
    }
}
