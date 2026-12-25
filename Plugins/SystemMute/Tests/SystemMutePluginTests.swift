import XCTest
import MacToolsPluginKit
@testable import SystemMutePlugin

@MainActor
final class SystemMutePluginTests: XCTestCase {
    func testVoiceDistinguishesFreshMuteStateFromUnavailableDevice() async throws {
        let controller = MockController(muteState: false)
        let plugin = SystemMutePlugin(controller: controller)
        controller.muteState = true
        let value = try JSONSerialization.jsonObject(with: Data(try await plugin.readVoiceQuery(id: "system-output-state").utf8)) as? [String: Any]
        XCTAssertEqual(value?["muted"] as? Bool, true)
        controller.observationAvailable = false
        do { _ = try await plugin.readVoiceQuery(id: "system-output-state"); XCTFail("Unavailable must not be reported as unmuted") }
        catch {}
        controller.observedVolume = 34.5
        let result = try await plugin.readVoiceQuery(id: "system-output-state")
        let volumeOnly = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        XCTAssertEqual(volumeOnly?["volumePercent"] as? Double, 34.5)
        XCTAssertNil(volumeOnly?["muted"])
    }

    private final class MockController: SystemAudioControlling {
        var muteState: Bool
        var observationAvailable = true
        var setMuteResult: Bool
        var setMuteCalls: [Bool] = []
        var observedVolume: Double?
        var volumeWrites: [Double] = []
        var volumeResult: Result<Double, SystemOutputVolumeError>?

        init(muteState: Bool, setMuteResult: Bool = true) {
            self.muteState = muteState
            self.setMuteResult = setMuteResult
        }

        func readMuteState() -> Bool { muteState }
        func setVolumePercent(_ percent: Double) async throws -> Double {
            volumeWrites.append(percent)
            return try volumeResult?.get() ?? percent
        }
        func observedOutputState() -> (muted: Bool?, volumePercent: Double?) {
            (observationAvailable ? muteState : nil, observedVolume)
        }
        func setMuteState(_ muted: Bool) -> Bool {
            setMuteCalls.append(muted)
            if setMuteResult {
                muteState = muted
            }
            return setMuteResult
        }
    }

    func testConformsToCompactSwitchProvidingForControlRow() {
        let plugin = SystemMutePlugin(controller: MockController(muteState: false))
        let compactProvider: any PluginPanelCompactSwitchProviding = plugin

        XCTAssertEqual(compactProvider.compactSwitchItemIDs, ["control"])
        let switchRowIDs = Set(plugin.panelItems.compactMap { item -> String? in
            guard case let .row(row) = item.content, row.descriptor.controlStyle == .switch else {
                return nil
            }
            return item.id
        })
        XCTAssertTrue(compactProvider.compactSwitchItemIDs.isSubset(of: switchRowIDs))
    }

    func testActionAvailabilityAcceptsValidSchemaVersionOneReferences() throws {
        let plugin = SystemMutePlugin(controller: MockController(muteState: false))
        let validReferences: [ActionReference] = plugin.actionCatalogEntries.map(\.reference) + [
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["percent": .double(0)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["percent": .double(50.5)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["percent": .double(100)])
            ),
        ]

        XCTAssertEqual(validReferences.count, 6)
        for reference in validReferences {
            XCTAssertEqual(plugin.actionAvailability(for: reference), .available)
        }
    }

    func testActionAvailabilityAndBeginActionRejectInvalidSchemaProviderAndParameters() async throws {
        let controller = MockController(muteState: false)
        let plugin = SystemMutePlugin(controller: controller)
        let invalidReferences: [ActionReference] = [
            ActionReference(key: ActionKey(providerID: "system-mute", actionID: "toggle"), schemaVersion: 0),
            ActionReference(key: ActionKey(providerID: "system-mute", actionID: "toggle"), schemaVersion: 2),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-enabled"),
                schemaVersion: 2,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 2,
                parameters: try ActionParameterSet(["percent": .double(50)])
            ),
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "toggle"), schemaVersion: 1),
            ActionReference(
                key: ActionKey(providerID: "other-plugin", actionID: "set-enabled"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(
                key: ActionKey(providerID: "other-plugin", actionID: "set-output-volume"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["percent": .double(50)])
            ),
            ActionReference(key: ActionKey(providerID: "system-mute", actionID: "unknown"), schemaVersion: 1),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "toggle"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-enabled"),
                schemaVersion: 1
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-enabled"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["enabled": .string("true")])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-enabled"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["muted": .boolean(true)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-enabled"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["enabled": .boolean(true), "extra": .boolean(false)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 1
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["percent": .integer(50)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["percent": .double(-0.1)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["percent": .double(100.1)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["percent": .double(50), "extra": .string("ignored")])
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

        XCTAssertTrue(controller.setMuteCalls.isEmpty)
        XCTAssertTrue(controller.volumeWrites.isEmpty)
        XCTAssertFalse(plugin.rowState.isOn)
    }

    func testBeginActionDefersMuteMutationUntilResultAndRespectsCancellation() async throws {
        let controller = MockController(muteState: false)
        let plugin = SystemMutePlugin(controller: controller)
        let setEnabledRef = ActionReference(
            key: ActionKey(providerID: "system-mute", actionID: "set-enabled"),
            schemaVersion: 1,
            parameters: try ActionParameterSet(["enabled": .boolean(true)])
        )
        let handle = try plugin.beginAction(
            ActionInvocation(reference: setEnabledRef, source: .test, mode: .background)
        )

        XCTAssertTrue(controller.setMuteCalls.isEmpty)
        handle.cancel()
        let result = await handle.result()

        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(controller.setMuteCalls.isEmpty)
        XCTAssertFalse(plugin.rowState.isOn)
    }

    func testBeginActionInFlightCancellationSkipsMuteAndVolumeWrites() async throws {
        let controller = MockController(muteState: false)
        let plugin = SystemMutePlugin(controller: controller)
        var stateChanges = 0
        plugin.onStateChange = { stateChanges += 1 }

        let references: [ActionReference] = [
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-enabled"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "toggle"),
                schemaVersion: 1
            ),
            ActionReference(
                key: ActionKey(providerID: "system-mute", actionID: "set-output-volume"),
                schemaVersion: 1,
                parameters: try ActionParameterSet(["percent": .double(40)])
            ),
        ]

        for reference in references {
            let handle = try plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            )
            let resultTask = Task { @MainActor in
                await handle.result()
            }
            let cancelTask = Task { @MainActor in
                handle.cancel()
            }
            await cancelTask.value
            let result = await resultTask.value

            XCTAssertEqual(result, .cancelled)
        }

        XCTAssertTrue(controller.setMuteCalls.isEmpty)
        XCTAssertTrue(controller.volumeWrites.isEmpty)
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertEqual(stateChanges, 0)
    }

    func testPanelStateReflectsMuteState() {
        let unmuted = SystemMutePlugin(controller: MockController(muteState: false))
        let muted = SystemMutePlugin(controller: MockController(muteState: true))

        XCTAssertFalse(unmuted.rowState.isOn)
        XCTAssertEqual(unmuted.rowState.subtitle, "未静音")
        XCTAssertTrue(muted.rowState.isOn)
        XCTAssertEqual(muted.rowState.subtitle, "已静音")
    }

    func testSwitchUpdatesStateAndNotifiesHost() {
        let plugin = SystemMutePlugin(controller: MockController(muteState: false))
        var notificationCount = 0
        plugin.onStateChange = { notificationCount += 1 }

        plugin.handleAction(.setSwitch(true))

        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(notificationCount, 1)
    }

    func testSwitchFailureKeepsStateAndReportsError() {
        let plugin = SystemMutePlugin(
            controller: MockController(muteState: false, setMuteResult: false)
        )

        plugin.handleAction(.setSwitch(true))

        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertNotNil(plugin.rowState.errorMessage)
    }

    func testFailureRelocalizesAndClearsOnSamePluginInstance() async throws {
        let original = UserDefaults.standard.string(
            forKey: PluginRuntimeLocalization.preferenceUserDefaultsKey
        )
        defer { PluginRuntimeLocalization.source.setPreference(original) }
        let (localization, directory) = try makeLocalization([
            "en": ["error.muteFailed": "Failed to mute audio."],
            "ar": ["error.muteFailed": "فشل كتم الصوت."],
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = MockController(muteState: false, setMuteResult: false)
        let plugin = SystemMutePlugin(
            controller: controller,
            localization: localization
        )

        PluginRuntimeLocalization.source.setPreference("en")
        plugin.handleAction(.setSwitch(true))
        XCTAssertEqual(plugin.rowState.errorMessage, "Failed to mute audio.")

        PluginRuntimeLocalization.source.setPreference("ar")
        XCTAssertEqual(plugin.rowState.errorMessage, "فشل كتم الصوت.")
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        let failure = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(failure, .failed(message: "فشل كتم الصوت."))

        controller.setMuteResult = true
        plugin.handleAction(.setSwitch(true))
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testRefreshDoesNotNotifyWhenStateIsUnchanged() {
        let plugin = SystemMutePlugin(controller: MockController(muteState: false))
        var notificationCount = 0
        plugin.onStateChange = { notificationCount += 1 }

        plugin.refresh()

        XCTAssertEqual(notificationCount, 0)
    }

    func testActionCatalogProvidesIdempotentMuteChoices() async throws {
        let plugin = SystemMutePlugin(controller: MockController(muteState: false))
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(
            plugin.actionCatalogEntries.map(\.title),
            ["恢复系统音频", "静音系统音频", "恢复系统音频"]
        )
        XCTAssertEqual(plugin.actionCatalogEntries.first?.presentationState, .active)
        XCTAssertEqual(result, .succeeded())
        XCTAssertTrue(plugin.rowState.isOn)
    }

    func testVoiceActionSetsAbsoluteVolumeAtEndpointsAndFractionalPercentages() async throws {
        let controller = MockController(muteState: true)
        let plugin = SystemMutePlugin(controller: controller)
        let actionID = try XCTUnwrap(plugin.voiceParameterizedActionIDs.first)
        let percentages = [0.0, 25.0, 25.5, 100.0]

        for percent in percentages {
            let result = try await setVolume(.double(percent), actionID: actionID, plugin: plugin)
            guard case .succeeded = result else { return XCTFail("Expected a verified change at \(percent)%") }
        }

        XCTAssertEqual(controller.volumeWrites, percentages)
        XCTAssertTrue(controller.muteState)
    }

    func testVoiceVolumeAcceptsDifferencesUnderHalfAPercentagePoint() async throws {
        let controller = MockController(muteState: false)
        let plugin = SystemMutePlugin(controller: controller)
        let actionID = try XCTUnwrap(plugin.voiceParameterizedActionIDs.first)
        controller.volumeResult = .success(25)

        for requested in [24.501, 25.011, 25.499] {
            let result = try await setVolume(.double(requested), actionID: actionID, plugin: plugin)
            guard case .succeeded = result else { return XCTFail("Expected a close match at \(requested)%") }
        }

        for requested in [24.5, 25.5] {
            let result = try await setVolume(.double(requested), actionID: actionID, plugin: plugin)
            guard case .failed = result else { return XCTFail("Expected a mismatch at \(requested)%") }
        }
    }

    func testOutOfRangeOrWronglyTypedVoiceVolumeDoesNotWrite() async throws {
        let controller = MockController(muteState: false)
        let plugin = SystemMutePlugin(controller: controller)
        let actionID = try XCTUnwrap(plugin.voiceParameterizedActionIDs.first)

        for input: ActionParameterValue in [.double(-0.1), .double(100.1), .string("25")] {
            let result = try await setVolume(input, actionID: actionID, plugin: plugin)
            guard case .failed = result else { return XCTFail("Expected invalid input to fail") }
        }

        XCTAssertTrue(controller.volumeWrites.isEmpty)
    }

    func testVoiceVolumeDoesNotReportExactSuccessWhenReadbackDiffersOrIsUnavailable() async throws {
        let controller = MockController(muteState: false)
        let plugin = SystemMutePlugin(controller: controller)
        let actionID = try XCTUnwrap(plugin.voiceParameterizedActionIDs.first)

        for readback: Result<Double, SystemOutputVolumeError> in [
            .success(30), .failure(.unavailable), .failure(.unverified),
        ] {
            controller.volumeResult = readback
            let result = try await setVolume(.double(25), actionID: actionID, plugin: plugin)
            guard case .failed(message: let message) = result else {
                return XCTFail("Expected an unverified exact volume change to fail")
            }
            if case .success = readback {
                XCTAssertTrue(message.contains("30"))
            }
        }

        XCTAssertEqual(controller.volumeWrites, [25, 25, 25])
    }

    private func setVolume(
        _ input: ActionParameterValue, actionID: String, plugin: SystemMutePlugin
    ) async throws -> ActionExecutionResult {
        let reference = ActionReference(
            key: .init(providerID: plugin.metadata.id, actionID: actionID),
            parameters: try ActionParameterSet(["percent": input])
        )
        return try await plugin.beginAction(.init(reference: reference, source: .test, mode: .background)).result()
    }

    private func makeLocalization(
        _ valuesByLanguage: [String: [String: String]]
    ) throws -> (PluginLocalization, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundleURL = directory.appendingPathComponent("SystemMuteTests.bundle", isDirectory: true)
        for (language, values) in valuesByLanguage {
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
        return (
            PluginLocalization(bundle: try XCTUnwrap(Bundle(url: bundleURL))),
            directory
        )
    }
}
