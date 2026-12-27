import XCTest
import MacToolsPluginKit
@testable import FanControlPlugin

@MainActor
final class FanControlPluginTests: XCTestCase {

    func testVoiceDistinguishesUnavailableFanReadingsFromZeros() async throws {
        let reader = MockSMCReader()
        let plugin = makePlugin(reader: reader)
        do {
            _ = try await plugin.readVoiceQuery(id: "fan-speed")
            XCTFail("Missing fan count should be unavailable")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .featureUnsupported) }
        reader.snapshot = FanSnapshot(fanCount: 2, fanSpeeds: [0, 0], fanMinSpeeds: [], fanMaxSpeeds: [],
                                      cpuTemperature: nil, unavailableSpeedIndices: [1])
        let json = try await plugin.readVoiceQuery(id: "fan-speed")
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let rpm = try XCTUnwrap(state["rpm"] as? [Any])
        XCTAssertEqual(rpm.first as? Int, 0)
        XCTAssertTrue(rpm.last is NSNull)
    }

    func testSelectingBuiltInPresetAppliesStrategy() async {
        let writer = MockSMCWriter()
        let plugin = makePlugin(writer: writer)

        plugin.handleAction(.setSelection(controlID: "fan-preset-list", optionID: FanPresetBuiltInID.fullSpeed))
        await plugin.waitForPendingHardware()

        XCTAssertEqual(writer.appliedStrategy, .fullSpeed)
    }

    func testSliderEndedUpdatesCustomPresetRPM() async {
        let writer = MockSMCWriter()
        let plugin = makePlugin(writer: writer)
        let preset = plugin.presetStore.addCustomPreset()!
        plugin.presetStore.setActivePreset(id: preset.id)

        plugin.handleAction(.setSlider(controlID: "fan-custom-rpm", value: 4000, phase: .ended))
        await plugin.waitForPendingHardware()

        XCTAssertEqual(writer.appliedStrategy, .fixed(rpm: 4000))
    }

    func testWriteErrorAppearsAndCollapseClearsIt() async throws {
        let original = UserDefaults.standard.string(
            forKey: PluginRuntimeLocalization.preferenceUserDefaultsKey
        )
        defer { PluginRuntimeLocalization.source.setPreference(original) }
        let resource = try makeLocalizationBundle()
        defer { try? FileManager.default.removeItem(at: resource.directory) }
        PluginRuntimeLocalization.source.setPreference("en")
        let writer = MockSMCWriter()
        writer.queuedWriteErrors = [.writeFailed(.fullSpeedPartial), nil]
        let plugin = makePlugin(
            writer: writer,
            localization: PluginLocalization(bundle: resource.bundle)
        )

        plugin.handleAction(.setDisclosureExpanded(true))
        plugin.handleAction(.setSelection(controlID: "fan-preset-list", optionID: FanPresetBuiltInID.fullSpeed))
        await plugin.waitForPendingHardware()
        XCTAssertEqual(plugin.rowState.errorMessage, "English write error: English detail")
        let strategies = writer.appliedStrategies
        PluginRuntimeLocalization.source.setPreference("ar")
        XCTAssertEqual(plugin.rowState.errorMessage, "خطأ الكتابة: \u{2068}تفاصيل عربية\u{2069}")
        XCTAssertEqual(writer.appliedStrategies, strategies)

        plugin.handleAction(.setDisclosureExpanded(false))
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testDeletingActiveCustomPresetResetsToAuto() async {
        let writer = MockSMCWriter()
        let plugin = makePlugin(writer: writer)
        let preset = plugin.presetStore.addCustomPreset()!
        plugin.presetStore.setActivePreset(id: preset.id)

        plugin.handleAction(.invokeAction(controlID: "fan-delete-preset"))
        await plugin.waitForPendingHardware()

        XCTAssertEqual(writer.appliedStrategy, .auto)
    }

    func testDeactivateAfterSuccessfulManualPresetRestoresAuto() async {
        let writer = MockSMCWriter()
        let plugin = makePlugin(writer: writer)

        plugin.handleAction(.setSelection(controlID: "fan-preset-list", optionID: FanPresetBuiltInID.fullSpeed))
        await plugin.waitForPendingHardware()
        plugin.deactivate(reason: .hostShutdown)

        XCTAssertEqual(writer.appliedStrategies, [.fullSpeed, .auto])
    }

    func testSystemWillSleepDuringInFlightSwitchFromAutoRestoresAuto() async {
        let writer = MockSMCWriter()
        let applyStarted = expectation(description: "manual apply started")
        var applyContinuation: CheckedContinuation<FanWriteError?, Never>?
        writer.applyAsyncHandler = { strategy, _ in
            guard case .fullSpeed = strategy else { return nil }
            return await withCheckedContinuation { continuation in
                applyContinuation = continuation
                applyStarted.fulfill()
            }
        }
        let plugin = makePlugin(writer: writer)
        defer { applyContinuation?.resume(returning: nil) }

        plugin.handleAction(.setSelection(controlID: "fan-preset-list", optionID: FanPresetBuiltInID.fullSpeed))
        await fulfillment(of: [applyStarted], timeout: 2)

        XCTAssertEqual(plugin.presetStore.activePresetID, FanPresetBuiltInID.auto)
        plugin.handleSystemWillSleep()
        applyContinuation?.resume(returning: nil)
        applyContinuation = nil
        await plugin.waitForPendingHardware()

        XCTAssertEqual(writer.appliedStrategies, [.fullSpeed, .auto])
        XCTAssertEqual(plugin.presetStore.activePresetID, FanPresetBuiltInID.auto)
    }

    func testCanonicalActionsPublishAndApplyEveryFanPreset() async throws {
        let writer = MockSMCWriter()
        let plugin = makePlugin(writer: writer)
        let custom = plugin.presetStore.addCustomPreset()!
        plugin.presetStore.updateCustomPresetRPM(id: custom.id, rpm: 3800)

        XCTAssertEqual(plugin.actionCatalogEntries.count, 3)
        let customReference = try XCTUnwrap(
            plugin.actionCatalogEntries.first(where: { $0.title.contains(custom.name) })?.reference
        )

        let result = try await plugin.beginAction(
            ActionInvocation(reference: customReference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(plugin.presetStore.activePresetID, custom.id)
        XCTAssertEqual(writer.appliedStrategy, .fixed(rpm: 3800))
        XCTAssertEqual(plugin.actionDefinitions.first?.externalInvocationPolicy, .confirmAlways)
    }

    func testCanonicalPresetWriteFailureRestoresPreviousHardwareAndPreferences() async throws {
        let writer = MockSMCWriter()
        let plugin = makePlugin(writer: writer)
        plugin.handleAction(.setSelection(
            controlID: "fan-preset-list",
            optionID: FanPresetBuiltInID.fullSpeed
        ))
        await plugin.waitForPendingHardware()
        writer.queuedWriteErrors = [.writeFailed(.systemMessage("target failed")), nil]
        let automatic = try XCTUnwrap(plugin.actionCatalogEntries.first(where: {
            $0.reference.parameters["preset"] == .string(FanPresetBuiltInID.auto)
        })?.reference)

        let result = try await plugin.beginAction(ActionInvocation(
            reference: automatic,
            source: .test,
            mode: .background
        )).result()

        guard case .failed = result else {
            return XCTFail("Expected preset failure, got \(result)")
        }
        XCTAssertEqual(plugin.presetStore.activePresetID, FanPresetBuiltInID.fullSpeed)
        XCTAssertEqual(writer.appliedStrategies.suffix(2), [.auto, .fullSpeed])
    }

    func testCanonicalPresetPersistenceFailureRestoresPreviousHardwareAndPreferences() async throws {
        let storage = FanControlMemoryStorage()
        let writer = MockSMCWriter()
        let plugin = makePlugin(storage: storage, writer: writer)
        plugin.handleAction(.setSelection(
            controlID: "fan-preset-list",
            optionID: FanPresetBuiltInID.fullSpeed
        ))
        await plugin.waitForPendingHardware()
        storage.blockedSetKeys = ["active-preset-id"]
        let automatic = try XCTUnwrap(plugin.actionCatalogEntries.first(where: {
            $0.reference.parameters["preset"] == .string(FanPresetBuiltInID.auto)
        })?.reference)

        let result = try await plugin.beginAction(ActionInvocation(
            reference: automatic,
            source: .test,
            mode: .background
        )).result()

        guard case .failed = result else {
            return XCTFail("Expected persistence failure, got \(result)")
        }
        XCTAssertEqual(plugin.presetStore.activePresetID, FanPresetBuiltInID.fullSpeed)
        XCTAssertEqual(writer.appliedStrategies.suffix(2), [.auto, .fullSpeed])
        storage.blockedSetKeys = []
        XCTAssertEqual(
            makePlugin(storage: storage).presetStore.activePresetID,
            FanPresetBuiltInID.fullSpeed
        )
    }

    func testDeletedCustomPresetActionBecomesUnavailable() throws {
        let plugin = makePlugin()
        let custom = plugin.presetStore.addCustomPreset()!
        let reference = try XCTUnwrap(
            plugin.actionCatalogEntries.first(where: { $0.title.contains(custom.name) })?.reference
        )

        plugin.presetStore.deleteCustomPreset(id: custom.id)

        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
    }

    func testPresetMutationsPublishOnlyAfterDurablePersistence() throws {
        let storage = FanControlMemoryStorage()
        let plugin = makePlugin(storage: storage)
        let preset = try XCTUnwrap(plugin.presetStore.addCustomPreset())
        XCTAssertTrue(plugin.presetStore.setActivePreset(id: preset.id))
        var notifications = 0
        plugin.onStateChange = { notifications += 1 }
        storage.blockedSetKeys = ["custom-presets"]

        XCTAssertFalse(plugin.presetStore.renameCustomPreset(id: preset.id, newName: "Quiet"))
        XCTAssertFalse(plugin.presetStore.deleteCustomPreset(id: preset.id))

        XCTAssertEqual(plugin.presetStore.customPresets.first?.name, preset.name)
        XCTAssertEqual(plugin.presetStore.activePresetID, preset.id)
        XCTAssertEqual(notifications, 0)
        storage.blockedSetKeys = []
        let reloaded = makePlugin(storage: storage)
        XCTAssertEqual(reloaded.presetStore.customPresets.first?.name, preset.name)
        XCTAssertEqual(reloaded.presetStore.activePresetID, preset.id)
    }

    func testPortablePreferencesPreserveCustomPresetActionIdentifiers() throws {
        let source = makePlugin()
        let preset = source.presetStore.addCustomPreset()!
        source.presetStore.renameCustomPreset(id: preset.id, newName: "Quiet")
        source.presetStore.updateCustomPresetRPM(id: preset.id, rpm: 3_800)
        source.presetStore.setActivePreset(id: preset.id)
        let reference = try XCTUnwrap(
            source.actionCatalogEntries.first(where: { $0.reference.parameters["preset"] == .string(preset.id) })?.reference
        )
        let backup = try XCTUnwrap(source.makePortablePreferencesBackup())

        let restored = makePlugin()
        restored.restorePortablePreferences(from: backup)

        XCTAssertEqual(restored.presetStore.activePresetID, preset.id)
        XCTAssertTrue(restored.actionCatalogEntries.contains(where: { $0.reference == reference }))
        XCTAssertTrue(restored.actionAvailability(for: reference).isAvailable)
    }

    func testFailedActiveRestoreRollsBackPreferencesAndHardwareStrategy() async throws {
        let autoBackup = try XCTUnwrap(makePlugin().makePortablePreferencesBackup())
        let writer = MockSMCWriter()
        let plugin = makePlugin(writer: writer)
        plugin.activate(context: PluginRuntimeContext(pluginID: "fan-control"))
        plugin.handleAction(.setSelection(
            controlID: "fan-preset-list",
            optionID: FanPresetBuiltInID.fullSpeed
        ))
        await plugin.waitForPendingHardware()
        writer.queuedWriteErrors = [.writeFailed(.systemMessage("restore failed")), nil]

        XCTAssertFalse(plugin.restorePortablePreferencesReportingResult(from: autoBackup))
        XCTAssertEqual(plugin.presetStore.activePresetID, FanPresetBuiltInID.fullSpeed)
        XCTAssertEqual(writer.appliedStrategies.suffix(2), [.auto, .fullSpeed])
        XCTAssertNotNil(plugin.rowState.errorMessage)

        plugin.deactivate(reason: .hostShutdown)
    }

    func testActivateAndRefreshSkipSMCReadsWhileHiddenAndPollWhenVisible() async throws {
        let reader = MockSMCReader(
            snapshot: FanSnapshot(
                fanCount: 1,
                fanSpeeds: [2100],
                fanMinSpeeds: [1200],
                fanMaxSpeeds: [5500],
                cpuTemperature: 52.0
            )
        )
        let plugin = makePlugin(
            reader: reader,
            monitoringActiveInterval: .milliseconds(25),
            monitoringIdleInterval: .milliseconds(25)
        )

        plugin.activate(context: PluginRuntimeContext(pluginID: "fan-control"))
        plugin.refresh()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(reader.readCount, 0)

        plugin.panelItemDidBecomeVisible("control")
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && reader.readCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(reader.readCount, 1)
        XCTAssertTrue(plugin.rowState.subtitle.contains("2100"))

        plugin.handleAction(.setDisclosureExpanded(true))
        plugin.panelItemDidBecomeHidden("control")
        let countAfterHide = reader.readCount
        plugin.refresh()
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertEqual(reader.readCount, countAfterHide)

        plugin.deactivate(reason: .hostShutdown)
        plugin.refresh()
        XCTAssertEqual(reader.readCount, countAfterHide)
    }

    func testOpeningSettingsDirectlyReadsHardwareFanLimits() throws {
        let reader = MockSMCReader(
            snapshot: FanSnapshot(
                fanCount: 1,
                fanSpeeds: [2400],
                fanMinSpeeds: [1200],
                fanMaxSpeeds: [6400],
                cpuTemperature: 55.0
            )
        )
        let plugin = makePlugin(reader: reader)
        plugin.activate(context: PluginRuntimeContext(pluginID: "fan-control"))
        XCTAssertEqual(reader.readCount, 0)

        let page = try XCTUnwrap(plugin.settingsPage)
        page.visibilityHandler?(true)
        XCTAssertEqual(reader.readCount, 1)

        page.visibilityHandler?(false)
        plugin.refresh()
        XCTAssertEqual(reader.readCount, 1)
        plugin.deactivate(reason: .hostShutdown)
    }

    private func makeLocalizationBundle() throws -> (bundle: Bundle, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundleURL = directory.appendingPathComponent("LocalizationTests.bundle", isDirectory: true)
        for (language, values) in [
            "en": [
                "writeError.writeFailed": "English write error: %@",
                "writer.error.fullSpeedPartial": "English detail",
            ],
            "ar": [
                "writeError.writeFailed": "خطأ الكتابة: %@",
                "writer.error.fullSpeedPartial": "تفاصيل عربية",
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

    private func makePlugin(
        storage: FanControlMemoryStorage? = nil,
        reader: MockSMCReader? = nil,
        writer: MockSMCWriter? = nil,
        monitoringActiveInterval: Duration = .seconds(2),
        monitoringIdleInterval: Duration = .seconds(10),
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) -> FanControlPlugin {
        FanControlPlugin(
            context: PluginRuntimeContext(
                pluginID: "fan-control",
                storage: storage ?? FanControlMemoryStorage()
            ),
            smcReader: reader ?? MockSMCReader(),
            smcWriter: writer ?? MockSMCWriter(),
            localization: localization,
            monitoringActiveInterval: monitoringActiveInterval,
            monitoringIdleInterval: monitoringIdleInterval
        )
    }
}

@MainActor
private final class MockSMCReader: FanControlSMCReading {
    var snapshot: FanSnapshot
    var snapshots: [FanSnapshot]
    private(set) var readCount = 0

    init(snapshot: FanSnapshot = .empty, snapshots: [FanSnapshot] = []) {
        self.snapshot = snapshot
        self.snapshots = snapshots
    }

    func readSnapshot() -> FanSnapshot {
        readCount += 1
        guard !snapshots.isEmpty else {
            return snapshot
        }
        return snapshots.removeFirst()
    }
}

@MainActor
private final class MockSMCWriter: FanControlSMCWriting {
    var isHelperAvailable = true
    var isInstalledHelperAvailable = true
    var appliedStrategy: FanControlStrategy?
    var appliedStrategies: [FanControlStrategy] = []
    var writeError: FanWriteError?
    var queuedWriteErrors: [FanWriteError?] = []
    var applyAsyncHandler: (@MainActor (FanControlStrategy, FanSnapshot) async -> FanWriteError?)?

    func apply(strategy: FanControlStrategy, snapshot _: FanSnapshot) -> FanWriteError? {
        appliedStrategy = strategy
        appliedStrategies.append(strategy)
        if !queuedWriteErrors.isEmpty {
            return queuedWriteErrors.removeFirst()
        }
        return writeError
    }

    func applyAsync(strategy: FanControlStrategy, snapshot: FanSnapshot) async -> FanWriteError? {
        appliedStrategy = strategy
        appliedStrategies.append(strategy)
        if let applyAsyncHandler {
            return await applyAsyncHandler(strategy, snapshot)
        }
        if !queuedWriteErrors.isEmpty {
            return queuedWriteErrors.removeFirst()
        }
        return writeError
    }
}

@MainActor
private final class FanControlMemoryStorage: PluginStorage {
    private var values: [String: Any] = [:]
    var blockedSetKeys: Set<String> = []

    func object(forKey key: String) -> Any? { values[key] }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func string(forKey key: String) -> String? { values[key] as? String }
    func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) {
        guard !blockedSetKeys.contains(key) else { return }
        values[key] = value
    }
    func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    func migrateValueIfNeeded(fromLegacyKey legacyKey: String, to key: String) {
        guard values[key] == nil, let value = values[legacyKey] else { return }
        values[key] = value
        values.removeValue(forKey: legacyKey)
    }

    func setRawValue(_ value: Any, forKey key: String) {
        values[key] = value
    }

    func rawValue(forKey key: String) -> Any? {
        values[key]
    }
}
