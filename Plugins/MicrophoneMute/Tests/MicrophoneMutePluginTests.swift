import XCTest
import MacToolsPluginKit
@testable import MicrophoneMutePlugin

@MainActor
final class MicrophoneMutePluginTests: XCTestCase {
    private final class MockController: MicrophoneControlling {
        var hasInputDevice: Bool
        var muteState: Bool
        var setMuteResult: Bool
        var updatesMuteStateOnSuccess: Bool
        private(set) var setMuteCallCount = 0

        init(
            muteState: Bool,
            setMuteResult: Bool = true,
            hasInputDevice: Bool = true,
            updatesMuteStateOnSuccess: Bool = true
        ) {
            self.hasInputDevice = hasInputDevice
            self.muteState = muteState
            self.setMuteResult = setMuteResult
            self.updatesMuteStateOnSuccess = updatesMuteStateOnSuccess
        }

        func readInputState() -> MicrophoneInputState {
            hasInputDevice ? .available(isMuted: muteState) : .unavailable
        }

        func setMuteState(_ muted: Bool) -> MicrophoneMuteWriteResult {
            guard hasInputDevice else {
                return .unavailable
            }
            setMuteCallCount += 1
            if setMuteResult, updatesMuteStateOnSuccess {
                muteState = muted
                return .succeeded(observedMuted: muteState)
            }
            return .failed(observedMuted: muteState)
        }
    }

    func testPanelStateReflectsMuteState() {
        let unmuted = MicrophoneMutePlugin(controller: MockController(muteState: false))
        let muted = MicrophoneMutePlugin(controller: MockController(muteState: true))

        XCTAssertFalse(unmuted.rowState.isOn)
        XCTAssertEqual(unmuted.rowState.subtitle, "未静音")
        XCTAssertTrue(muted.rowState.isOn)
        XCTAssertEqual(muted.rowState.subtitle, "已静音")
    }

    func testSwitchUpdatesStateAndNotifiesHost() {
        let plugin = MicrophoneMutePlugin(controller: MockController(muteState: false))
        var notificationCount = 0
        plugin.onStateChange = { notificationCount += 1 }

        plugin.handleAction(.setSwitch(true))

        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(notificationCount, 1)
    }

    func testSwitchFailureKeepsStateAndReportsError() {
        let plugin = MicrophoneMutePlugin(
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
            "en": ["error.muteFailed": "Failed to mute microphone."],
            "ar": ["error.muteFailed": "فشل كتم صوت الميكروفون."],
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = MockController(muteState: false, setMuteResult: false)
        let plugin = MicrophoneMutePlugin(
            controller: controller,
            localization: localization
        )

        PluginRuntimeLocalization.source.setPreference("en")
        plugin.handleAction(.setSwitch(true))
        XCTAssertEqual(plugin.rowState.errorMessage, "Failed to mute microphone.")

        PluginRuntimeLocalization.source.setPreference("ar")
        XCTAssertEqual(plugin.rowState.errorMessage, "فشل كتم صوت الميكروفون.")
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        let failure = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(failure, .failed(message: "فشل كتم صوت الميكروفون."))

        controller.setMuteResult = true
        plugin.handleAction(.setSwitch(true))
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testActionCatalogProvidesIdempotentMuteChoicesAndRunLinkConfirmation() async throws {
        let plugin = MicrophoneMutePlugin(controller: MockController(muteState: false))
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["toggle", "set-enabled"])
        XCTAssertEqual(
            plugin.actionCatalogEntries.map(\.title),
            ["恢复麦克风", "麦克风静音", "恢复麦克风"]
        )
        XCTAssertEqual(plugin.actionCatalogEntries.first?.presentationState, .active)
        XCTAssertEqual(plugin.actionDefinitions.first?.externalInvocationPolicy, .confirmAlways)
        XCTAssertNotNil(plugin.actionDefinitions.first?.confirmation)
        XCTAssertEqual(result, .succeeded())
        XCTAssertTrue(plugin.rowState.isOn)
    }

    func testRunLinkConfirmationSwitchesLanguageWithoutRecreatingPlugin() throws {
        let original = UserDefaults.standard.string(
            forKey: PluginRuntimeLocalization.preferenceUserDefaultsKey
        )
        defer { PluginRuntimeLocalization.source.setPreference(original) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundleURL = directory.appendingPathComponent("MicrophoneMuteTests.bundle", isDirectory: true)
        for (language, values) in [
            "en": [
                "action.confirmation.title": "Confirm Microphone Change",
                "action.confirmation.confirm": "Continue",
            ],
            "ar": [
                "action.confirmation.title": "تأكيد تغيير حالة الميكروفون",
                "action.confirmation.confirm": "متابعة",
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
        defer { try? FileManager.default.removeItem(at: directory) }
        let plugin = MicrophoneMutePlugin(
            controller: MockController(muteState: false),
            localization: PluginLocalization(bundle: try XCTUnwrap(Bundle(url: bundleURL)))
        )

        PluginRuntimeLocalization.source.setPreference("en")
        XCTAssertEqual(
            try XCTUnwrap(plugin.actionDefinitions.first?.confirmation).confirmButtonTitle,
            "Continue"
        )

        PluginRuntimeLocalization.source.setPreference("ar")
        XCTAssertEqual(
            try XCTUnwrap(plugin.actionDefinitions.first?.confirmation).title,
            "تأكيد تغيير حالة الميكروفون"
        )
    }

    func testActionValidationRejectsSchemaMismatchUnknownIDsAndUnexpectedParameters() async throws {
        let controller = MockController(muteState: false)
        let plugin = MicrophoneMutePlugin(controller: controller)
        let toggleKey = ActionKey(providerID: plugin.metadata.id, actionID: "toggle")
        let setEnabledKey = ActionKey(providerID: plugin.metadata.id, actionID: "set-enabled")

        let invalidReferences: [ActionReference] = [
            ActionReference(key: toggleKey, schemaVersion: 2),
            ActionReference(key: toggleKey, schemaVersion: 0),
            ActionReference(
                key: toggleKey,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(
                key: toggleKey,
                parameters: try ActionParameterSet(["unexpected": .string("value")])
            ),
            ActionReference(
                key: setEnabledKey,
                schemaVersion: 2,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            ActionReference(key: setEnabledKey, parameters: .empty),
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
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "toggle")),
            ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "unknown")),
        ]

        for reference in invalidReferences {
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(PluginKitLocalization.actionInvalidParameters),
                "Expected invalid reference \(reference) to be unavailable"
            )
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            ).result()
            XCTAssertEqual(
                result,
                .failed(message: PluginKitLocalization.actionInvalidParameters),
                "Expected invalid reference \(reference) to fail"
            )
        }

        XCTAssertEqual(controller.setMuteCallCount, 0)
        XCTAssertFalse(plugin.rowState.isOn)

        let validSetEnabled = ActionReference(
            key: setEnabledKey,
            parameters: try ActionParameterSet(["enabled": .boolean(true)])
        )
        XCTAssertEqual(plugin.actionAvailability(for: validSetEnabled), .available)
        let setResult = try await plugin.beginAction(
            ActionInvocation(reference: validSetEnabled, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(setResult, .succeeded())
        XCTAssertTrue(plugin.rowState.isOn)
    }

    func testNoInputDeviceReportsUnavailableStateAndSkipsHardwareWrite() async throws {
        let original = UserDefaults.standard.string(
            forKey: PluginRuntimeLocalization.preferenceUserDefaultsKey
        )
        defer { PluginRuntimeLocalization.source.setPreference(original) }
        let (localization, directory) = try makeLocalization([
            "en": [
                "error.noInputDevice": "No audio input device available.",
                "panel.subtitle.muted": "Muted",
            ],
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        PluginRuntimeLocalization.source.setPreference("en")

        let controller = MockController(muteState: true, hasInputDevice: false)
        let plugin = MicrophoneMutePlugin(controller: controller, localization: localization)
        let toggleRef = ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "toggle"))
        let setEnabledRef = ActionReference(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(true)])
        )

        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertTrue(plugin.rowState.isAvailable)
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.subtitle, "No audio input device available.")
        XCTAssertNil(plugin.actionCatalogEntries.first?.presentationState)
        XCTAssertEqual(
            plugin.actionAvailability(for: toggleRef),
            .unavailable("No audio input device available.")
        )
        XCTAssertEqual(
            plugin.actionAvailability(for: setEnabledRef),
            .unavailable("No audio input device available.")
        )

        for reference in [toggleRef, setEnabledRef] {
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            ).result()
            XCTAssertEqual(result, .failed(message: "No audio input device available."))
        }
        XCTAssertEqual(controller.setMuteCallCount, 0)

        var notifications = 0
        plugin.onStateChange = { notifications += 1 }
        controller.hasInputDevice = true
        controller.muteState = true
        plugin.refresh()

        XCTAssertEqual(notifications, 1)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertEqual(plugin.rowState.subtitle, "Muted")
        XCTAssertEqual(plugin.actionAvailability(for: toggleRef), .available)

        controller.hasInputDevice = false
        let unpluggedResult = try await plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(unpluggedResult, .failed(message: "No audio input device available."))
        XCTAssertEqual(controller.setMuteCallCount, 0)
        XCTAssertFalse(plugin.rowState.isEnabled)
    }

    func testTruthfulFailureReportingForUnmuteFailureSilentMismatchAndCancellation() async throws {
        let original = UserDefaults.standard.string(
            forKey: PluginRuntimeLocalization.preferenceUserDefaultsKey
        )
        defer { PluginRuntimeLocalization.source.setPreference(original) }
        let (localization, directory) = try makeLocalization([
            "en": [
                "error.muteFailed": "Failed to mute microphone.",
                "error.unmuteFailed": "Failed to unmute microphone.",
            ],
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        PluginRuntimeLocalization.source.setPreference("en")

        let failingUnmuteController = MockController(muteState: true, setMuteResult: false)
        let unmutePlugin = MicrophoneMutePlugin(
            controller: failingUnmuteController,
            localization: localization
        )
        let unmuteRef = ActionReference(
            key: ActionKey(providerID: unmutePlugin.metadata.id, actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(false)])
        )
        let unmuteResult = try await unmutePlugin.beginAction(
            ActionInvocation(reference: unmuteRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(unmuteResult, .failed(message: "Failed to unmute microphone."))
        XCTAssertTrue(unmutePlugin.rowState.isOn)
        XCTAssertEqual(unmutePlugin.rowState.errorMessage, "Failed to unmute microphone.")

        let mismatchController = MockController(
            muteState: false,
            setMuteResult: true,
            updatesMuteStateOnSuccess: false
        )
        let mismatchPlugin = MicrophoneMutePlugin(
            controller: mismatchController,
            localization: localization
        )
        let muteRef = ActionReference(
            key: ActionKey(providerID: mismatchPlugin.metadata.id, actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(true)])
        )
        let mismatchResult = try await mismatchPlugin.beginAction(
            ActionInvocation(reference: muteRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(mismatchResult, .failed(message: "Failed to mute microphone."))
        XCTAssertFalse(mismatchPlugin.rowState.isOn)
        XCTAssertEqual(mismatchPlugin.rowState.errorMessage, "Failed to mute microphone.")

        let cancelController = MockController(muteState: false)
        let cancelPlugin = MicrophoneMutePlugin(controller: cancelController, localization: localization)
        let toggleRef = ActionReference(key: ActionKey(providerID: cancelPlugin.metadata.id, actionID: "toggle"))
        let handle = try cancelPlugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        )
        handle.cancel()
        let cancelResult = await handle.result()
        XCTAssertEqual(cancelResult, .cancelled)
        XCTAssertEqual(cancelController.setMuteCallCount, 0)
    }

    func testActionSearchKeywordsIncludeBilingualTermsWithoutDuplicates() throws {
        let plugin = MicrophoneMutePlugin(controller: MockController(muteState: false))
        let toggle = try XCTUnwrap(plugin.actionDefinitions.first { $0.key.actionID == "toggle" })
        let setEnabled = try XCTUnwrap(plugin.actionDefinitions.first { $0.key.actionID == "set-enabled" })

        for definition in [toggle, setEnabled] {
            XCTAssertEqual(Set(definition.keywords).count, definition.keywords.count)
            for term in ["microphone", "mic", "mute", "unmute", "麦克风", "静音", "取消静音"] {
                XCTAssertTrue(
                    definition.keywords.contains(term),
                    "Expected \(definition.key.actionID) keywords to include \(term)"
                )
            }
        }
        XCTAssertTrue(toggle.keywords.contains("toggle"))
        XCTAssertTrue(setEnabled.keywords.contains("set"))
        XCTAssertTrue(setEnabled.keywords.contains("enabled"))
    }

    private func makeLocalization(
        _ valuesByLanguage: [String: [String: String]]
    ) throws -> (PluginLocalization, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundleURL = directory.appendingPathComponent("MicrophoneMuteTests.bundle", isDirectory: true)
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
