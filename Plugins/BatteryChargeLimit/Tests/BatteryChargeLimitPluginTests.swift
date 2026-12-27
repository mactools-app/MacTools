import XCTest
import MacToolsPluginKit
@testable import MacTools
@testable import BatteryChargeLimitPlugin

// MARK: - Mocks

@MainActor
private final class MockBatteryReader: BatteryChargeLimitReading {
    var snapshot: BatterySnapshot
    private(set) var readCount = 0

    init(snapshot: BatterySnapshot = .empty) {
        self.snapshot = snapshot
    }

    func readSnapshot() -> BatterySnapshot {
        readCount += 1
        return snapshot
    }
}

@MainActor
private final class MockBatteryWriter: BatteryChargeLimitWriting {
    var isHelperAvailable: Bool
    var isInstalledHelperAvailable: Bool
    var capabilities: BatterySMCCapabilities
    var inhibitCalls: [Int] = []
    var resumeCalls: Int = 0
    var dischargeCalls: [Bool] = []
    var nextError: BatteryChargeWriteError?
    var inhibitError: BatteryChargeWriteError?
    var resumeError: BatteryChargeWriteError?
    var dischargeError: BatteryChargeWriteError?
    var onInhibit: (@MainActor () -> Void)?
    var probeHandler: (@MainActor () async -> BatterySMCCapabilities)?

    init(
        isHelperAvailable: Bool = true,
        isInstalledHelperAvailable: Bool = true,
        capabilities: BatterySMCCapabilities = BatterySMCCapabilities(
            hasCHTE: false, hasCH0BC: true, hasBCLM: false, hasCH0I: true
        )
    ) {
        self.isHelperAvailable = isHelperAvailable
        self.isInstalledHelperAvailable = isInstalledHelperAvailable
        self.capabilities = capabilities
    }

    func probeCapabilities() -> BatterySMCCapabilities { capabilities }

    func probeCapabilitiesAsync() async -> BatterySMCCapabilities {
        if let probeHandler { return await probeHandler() }
        return capabilities
    }

    @discardableResult
    func inhibitCharging(limitPercent: Int) -> BatteryChargeWriteError? {
        inhibitCalls.append(limitPercent)
        onInhibit?()
        return inhibitError ?? nextError
    }

    @discardableResult
    func resumeCharging() -> BatteryChargeWriteError? {
        resumeCalls += 1
        return resumeError ?? nextError
    }

    @discardableResult
    func setForceDischarge(_ on: Bool) -> BatteryChargeWriteError? {
        dischargeCalls.append(on)
        return dischargeError ?? nextError
    }
}

// MARK: - Tests

@MainActor
final class BatteryChargeLimitPluginTests: XCTestCase {
    func testPortableParametersDoNotActivateAndRejectAnActiveDestination() throws {
        let source = BatteryChargeLimitStore(storage: BatteryChargeLimitMemoryStorage())
        _ = source.setLimitPercent(65)
        _ = source.setMode(.charging)
        let destination = BatteryChargeLimitStore(storage: BatteryChargeLimitMemoryStorage())
        let data = try XCTUnwrap(source.portableBackup())
        XCTAssertTrue(destination.restorePortableBackup(data))
        XCTAssertEqual(destination.limitPercent, 65)
        XCTAssertEqual(destination.mode, .charging)
        XCTAssertFalse(destination.isEnabled)
        _ = destination.setEnabled(true)
        _ = destination.setLimitPercent(80)
        XCTAssertFalse(destination.restorePortableBackup(data))
        XCTAssertEqual(destination.limitPercent, 80)
        XCTAssertTrue(destination.isEnabled)
    }


    // MARK: Metadata

    // MARK: Enable / Disable

    func testEnableTogglePersistsAndInhibitsCharging() async {
        let writer = MockBatteryWriter()
        let plugin = makePlugin(reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)), writer: writer)
        plugin.refresh()

        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()

        XCTAssertTrue(plugin.store.isEnabled)
        XCTAssertEqual(writer.inhibitCalls, [BatteryChargeLimits.defaultPercent])
    }

    func testDisableTogglePersistsAndResumesCharging() async {
        let writer = MockBatteryWriter()
        let plugin = makePlugin(reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)), writer: writer)
        plugin.refresh()

        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()

        XCTAssertFalse(plugin.store.isEnabled)
        XCTAssertGreaterThanOrEqual(writer.resumeCalls, 1)
    }

    func testFailedDisableFromDischargingReappliesPreviousHardwareMode() async {
        let writer = MockBatteryWriter()
        let plugin = makePlugin(
            reader: MockBatteryReader(snapshot: makeSnapshot(level: 90)),
            writer: writer
        )
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()
        plugin.handleAction(.invokeAction(controlID: "battery-discharge-action"))
        await plugin.waitForPendingHardware()
        writer.inhibitCalls = []
        writer.dischargeCalls = []
        writer.resumeCalls = 0
        writer.resumeError = .writeFailed(.resumeCharging)

        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()

        XCTAssertTrue(plugin.store.isEnabled)
        XCTAssertEqual(plugin.store.mode, .discharging)
        XCTAssertEqual(writer.dischargeCalls, [false, true])
        XCTAssertEqual(writer.inhibitCalls, [BatteryChargeLimits.defaultPercent])
        XCTAssertEqual(writer.resumeCalls, 1)
        XCTAssertNotNil(plugin.rowState.errorMessage)
    }

    func testEnableWithUnsupportedHardwareSurfacesError() async {
        let writer = MockBatteryWriter(capabilities: .none)
        let plugin = makePlugin(reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)), writer: writer)
        plugin.refresh()

        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()

        XCTAssertFalse(plugin.store.isEnabled)
        XCTAssertNotNil(plugin.rowState.errorMessage)
    }

    func testFailedEnableRestoresDisabledStateAndReportsFailure() async throws {
        let writer = MockBatteryWriter()
        writer.inhibitError = .writeFailed(.inhibitCharging)
        let plugin = makePlugin(
            reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)),
            writer: writer
        )
        plugin.refresh()
        let enable = try XCTUnwrap(
            plugin.actionCatalogEntries.first(where: {
                $0.reference.key.actionID == "set-enabled"
            })?.reference
        )

        let result = try await plugin.beginAction(ActionInvocation(
            reference: enable,
            source: .test,
            mode: .background
        )).result()

        guard case .failed = result else {
            return XCTFail("Expected enable failure, got \(result)")
        }
        XCTAssertFalse(plugin.store.isEnabled)
        XCTAssertEqual(plugin.store.mode, .holdAtLimit)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        XCTAssertTrue(writer.dischargeCalls.contains(false))
        XCTAssertGreaterThan(writer.resumeCalls, 0)
    }

    func testRefreshNotifiesOnlyWhenSnapshotChangesAndSafetyModePollsWhileDisplayAsleep() async {
        let reader = MockBatteryReader(snapshot: makeSnapshot(level: 90))
        let writer = MockBatteryWriter()
        let plugin = makePlugin(
            reader: reader,
            writer: writer,
            pollingInterval: .milliseconds(20),
            pollingTolerance: .zero
        )
        defer { plugin.deactivate(reason: .disabled) }
        var notifications = 0
        plugin.onStateChange = { notifications += 1 }

        plugin.refresh()
        XCTAssertEqual(notifications, 1)

        plugin.refresh()
        XCTAssertEqual(notifications, 1)

        reader.snapshot = makeSnapshot(level: 85)
        plugin.refresh()
        XCTAssertEqual(notifications, 2)

        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()
        plugin.handleAction(.invokeAction(controlID: "battery-discharge-action"))
        await plugin.waitForPendingHardware()
        let readsBeforeSleep = reader.readCount
        plugin.applicationActivityStateDidChange(.displayAsleep)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && reader.readCount == readsBeforeSleep {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(reader.readCount, readsBeforeSleep)
    }

    func testRefreshDoesNotCancelInFlightActivation() async {
        let storage = BatteryChargeLimitMemoryStorage()
        storage.set(true, forKey: "is-enabled")
        let reader = MockBatteryReader(snapshot: makeSnapshot(level: 60))
        let writer = MockBatteryWriter()
        let probeStarted = expectation(description: "probe started")
        var probeContinuation: CheckedContinuation<BatterySMCCapabilities, Never>?
        writer.probeHandler = {
            await withCheckedContinuation { continuation in
                probeContinuation = continuation
                probeStarted.fulfill()
            }
        }
        let plugin = makePlugin(
            storage: storage,
            reader: reader,
            writer: writer,
            pollingInterval: .milliseconds(20),
            pollingTolerance: .zero
        )
        defer {
            probeContinuation?.resume(returning: writer.capabilities)
            plugin.deactivate(reason: .disabled)
        }

        plugin.activate(context: PluginRuntimeContext(pluginID: "battery-charge-limit", storage: storage))
        await fulfillment(of: [probeStarted], timeout: 2)

        plugin.refresh()
        probeContinuation?.resume(returning: writer.capabilities)
        probeContinuation = nil
        await plugin.waitForPendingHardware()

        XCTAssertEqual(writer.inhibitCalls, [BatteryChargeLimits.defaultPercent])
    }

    func testActivateStartsMonitoringEvenWhenWakeSupersedesActivationTask() async {
        let storage = BatteryChargeLimitMemoryStorage()
        storage.set(true, forKey: "is-enabled")
        let reader = MockBatteryReader(snapshot: makeSnapshot(level: 60))
        let writer = MockBatteryWriter()
        let probeStarted = expectation(description: "probe started")
        var probeContinuation: CheckedContinuation<BatterySMCCapabilities, Never>?
        writer.probeHandler = {
            await withCheckedContinuation { continuation in
                probeContinuation = continuation
                probeStarted.fulfill()
            }
        }
        let plugin = makePlugin(
            storage: storage,
            reader: reader,
            writer: writer,
            pollingInterval: .milliseconds(20),
            pollingTolerance: .zero
        )
        defer {
            probeContinuation?.resume(returning: writer.capabilities)
            plugin.deactivate(reason: .disabled)
        }

        plugin.activate(context: PluginRuntimeContext(pluginID: "battery-charge-limit", storage: storage))
        await fulfillment(of: [probeStarted], timeout: 2)

        plugin.handleSystemDidWake()
        let readsAfterWake = reader.readCount
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && reader.readCount == readsAfterWake {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(reader.readCount, readsAfterWake)
    }

    func testCanonicalReassertReturnsCancelledWhenDeactivatedMidWrite() async throws {
        let writer = MockBatteryWriter()
        let plugin = makePlugin(reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)), writer: writer)
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()

        let enable = try XCTUnwrap(
            plugin.actionCatalogEntries.first(where: {
                $0.reference.key.actionID == "set-enabled"
            })?.reference
        )
        writer.onInhibit = { [weak plugin] in
            plugin?.deactivate(reason: .disabled)
        }
        let result = try await plugin.beginAction(ActionInvocation(
            reference: enable,
            source: .test,
            mode: .background
        )).result()

        XCTAssertEqual(result, .cancelled)
    }

    func testDeactivateWhenEnabledRestoresUnrestrictedCharging() async {
        let writer = MockBatteryWriter()
        let plugin = makePlugin(reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)), writer: writer)
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()
        writer.resumeCalls = 0
        writer.dischargeCalls = []

        plugin.deactivate(reason: .hostShutdown)

        XCTAssertEqual(writer.resumeCalls, 1)
        XCTAssertEqual(writer.dischargeCalls, [false])
    }

    // MARK: Limit Changes

    func testLimitSliderUpdatesPersistedLimitOnEnd() async {
        let writer = MockBatteryWriter()
        let plugin = makePlugin(reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)), writer: writer)
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()

        plugin.handleAction(.setSlider(controlID: "battery-limit-slider", value: 70, phase: .ended))
        await plugin.waitForPendingHardware()

        XCTAssertEqual(plugin.store.limitPercent, 70)
        // Limit change re-applies holdAtLimit using the new value.
        XCTAssertTrue(writer.inhibitCalls.contains(70))
    }

    // MARK: Mode Transitions

    func testStartChargingResumesAndTransitionsToCharging() async {
        let writer = MockBatteryWriter()
        let plugin = makePlugin(reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)), writer: writer)
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()
        writer.resumeCalls = 0

        plugin.handleAction(.invokeAction(controlID: "battery-charge-action"))
        await plugin.waitForPendingHardware()

        XCTAssertEqual(plugin.store.mode, .charging)
        XCTAssertGreaterThanOrEqual(writer.resumeCalls, 1)
    }

    func testReachingLimitWhileChargingTransitionsBackToHold() async {
        let writer = MockBatteryWriter()
        let reader = MockBatteryReader(snapshot: makeSnapshot(level: 60))
        let plugin = makePlugin(reader: reader, writer: writer)
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()
        plugin.handleAction(.invokeAction(controlID: "battery-charge-action"))
        await plugin.waitForPendingHardware()
        XCTAssertEqual(plugin.store.mode, .charging)

        // Simulate the battery reaching the configured limit.
        reader.snapshot = makeSnapshot(level: BatteryChargeLimits.defaultPercent)
        plugin.refresh()
        await plugin.waitForPendingHardware()

        XCTAssertEqual(plugin.store.mode, .holdAtLimit)
    }

    func testForceDischargeStartsWhenSupportedAndAboveLimit() async {
        let writer = MockBatteryWriter()
        let reader = MockBatteryReader(snapshot: makeSnapshot(level: 90))
        let plugin = makePlugin(reader: reader, writer: writer)
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()

        plugin.handleAction(.invokeAction(controlID: "battery-discharge-action"))
        await plugin.waitForPendingHardware()

        XCTAssertEqual(plugin.store.mode, .discharging)
        XCTAssertTrue(writer.dischargeCalls.contains(true))
    }

    func testEnablePersistenceFailureRollsHardwareBackAndKeepsDisabledState() async {
        let storage = BatteryChargeLimitMemoryStorage()
        storage.blockedSetKeys = ["is-enabled"]
        let writer = MockBatteryWriter()
        let plugin = makePlugin(
            storage: storage,
            reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)),
            writer: writer
        )
        plugin.refresh()

        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()

        XCTAssertFalse(plugin.store.isEnabled)
        XCTAssertFalse(writer.inhibitCalls.isEmpty)
        XCTAssertGreaterThan(writer.resumeCalls, 0)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        XCTAssertFalse(BatteryChargeLimitStore(storage: storage).isEnabled)
    }

    func testCanonicalActionsRequireForegroundWhenHelperIsNotInstalled() async throws {
        let writer = MockBatteryWriter(isInstalledHelperAvailable: false)
        let plugin = makePlugin(
            reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)),
            writer: writer
        )
        plugin.refresh()
        let enable = try XCTUnwrap(
            plugin.actionCatalogEntries.first(where: {
                $0.reference.key.actionID == "set-enabled"
            })?.reference
        )

        XCTAssertTrue(plugin.actionDefinitions.allSatisfy {
            !$0.capabilities.contains(.background)
                && $0.capabilities.contains(.foregroundInteractive)
        })
        let result = try await plugin.beginAction(ActionInvocation(
            reference: enable,
            source: .workflow,
            mode: .background
        )).result()

        XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionUnavailable))
        XCTAssertFalse(plugin.store.isEnabled)
        XCTAssertTrue(writer.inhibitCalls.isEmpty)
    }

    func testCanonicalDischargeFailsWhenInhibitFailsEvenIfForceDischargeSucceeds() async throws {
        let writer = MockBatteryWriter()
        let plugin = makePlugin(
            reader: MockBatteryReader(snapshot: makeSnapshot(level: 90)),
            writer: writer
        )
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()
        let discharge = try XCTUnwrap(
            plugin.actionCatalogEntries.first(where: {
                $0.reference.key.actionID == "discharge"
            })?.reference
        )
        writer.inhibitError = .writeFailed(.inhibitCharging)
        writer.dischargeCalls = []

        let result = try await plugin.beginAction(ActionInvocation(
            reference: discharge,
            source: .test,
            mode: .background
        )).result()

        guard case .failed = result else {
            return XCTFail("Expected discharge failure, got \(result)")
        }
        XCTAssertEqual(plugin.store.mode, .holdAtLimit)
        XCTAssertTrue(writer.dischargeCalls.contains(true))
        XCTAssertTrue(writer.dischargeCalls.contains(false))
        XCTAssertNotNil(plugin.rowState.errorMessage)
    }

    func testForceDischargeStopsWhenReachingLimit() async {
        let writer = MockBatteryWriter()
        let reader = MockBatteryReader(snapshot: makeSnapshot(level: 90))
        let plugin = makePlugin(reader: reader, writer: writer)
        plugin.refresh()
        plugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await plugin.waitForPendingHardware()
        plugin.handleAction(.invokeAction(controlID: "battery-discharge-action"))
        await plugin.waitForPendingHardware()

        reader.snapshot = makeSnapshot(level: BatteryChargeLimits.defaultPercent)
        plugin.refresh()
        await plugin.waitForPendingHardware()

        XCTAssertEqual(plugin.store.mode, .holdAtLimit)
    }

    func testSettingsSearchIndexesDeclarativeRowsWithoutDuplicates() async throws {
        let plugin = makePlugin(
            reader: MockBatteryReader(snapshot: makeSnapshot(level: 60)),
            writer: MockBatteryWriter(capabilities: .none)
        )
        let host = makePluginHostForTests(plugins: [plugin], loadDynamicPluginsOnInit: false)
        let index = try await MacToolsSearchIndexBuilder.build(pluginHost: host)

        let entryIDs = batterySettingEntryIDs(in: index.items)
        XCTAssertEqual(entryIDs.count, Set(entryIDs).count)
        XCTAssertEqual(Set(entryIDs), ["battery-limit-slider", "no-auto-resume", "control-method"])
        XCTAssertTrue(batterySettingEntryIDs(in: index.results(matching: "limit")).contains("battery-limit-slider"))
        XCTAssertTrue(batterySettingEntryIDs(in: index.results(matching: "resume")).contains("no-auto-resume"))
        XCTAssertTrue(batterySettingEntryIDs(in: index.results(matching: "SMC")).contains("control-method"))
        XCTAssertTrue(batterySettingEntryIDs(in: index.results(matching: "CHTE")).isEmpty)
        XCTAssertTrue(batterySettingEntryIDs(in: index.results(matching: "BCLM")).isEmpty)
    }

    func testSettingsSearchConditionalRowsMatchProbedHardwareCapabilities() async throws {
        let appleSiliconPlugin = makePlugin(
            reader: MockBatteryReader(snapshot: makeSnapshot(level: 85)),
            writer: MockBatteryWriter(
                capabilities: BatterySMCCapabilities(
                    hasCHTE: false,
                    hasCH0BC: true,
                    hasBCLM: false,
                    hasCH0I: true
                )
            )
        )
        defer { appleSiliconPlugin.deactivate(reason: .hostShutdown) }
        appleSiliconPlugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await appleSiliconPlugin.waitForPendingHardware()

        let appleSiliconHost = makePluginHostForTests(
            plugins: [appleSiliconPlugin],
            loadDynamicPluginsOnInit: false
        )
        let appleSiliconIndex = try await MacToolsSearchIndexBuilder.build(pluginHost: appleSiliconHost)
        let appleSiliconEntryIDs = batterySettingEntryIDs(in: appleSiliconIndex.items)
        XCTAssertEqual(appleSiliconEntryIDs.count, Set(appleSiliconEntryIDs).count)
        XCTAssertEqual(
            Set(appleSiliconEntryIDs),
            ["battery-limit-slider", "no-auto-resume", "control-method", "force-discharge"]
        )
        XCTAssertTrue(
            batterySettingEntryIDs(in: appleSiliconIndex.results(matching: "CH0B")).contains("control-method")
        )
        XCTAssertTrue(
            batterySettingEntryIDs(in: appleSiliconIndex.results(matching: "discharge")).contains("force-discharge")
        )

        let bclmPlugin = makePlugin(
            reader: MockBatteryReader(snapshot: makeSnapshot(level: 85)),
            writer: MockBatteryWriter(
                capabilities: BatterySMCCapabilities(
                    hasCHTE: false,
                    hasCH0BC: false,
                    hasBCLM: true,
                    hasCH0I: false
                )
            )
        )
        defer { bclmPlugin.deactivate(reason: .hostShutdown) }
        bclmPlugin.handleAction(.invokeAction(controlID: "battery-enable-action"))
        await bclmPlugin.waitForPendingHardware()

        let bclmHost = makePluginHostForTests(
            plugins: [bclmPlugin],
            loadDynamicPluginsOnInit: false
        )
        let bclmIndex = try await MacToolsSearchIndexBuilder.build(pluginHost: bclmHost)
        let bclmEntryIDs = batterySettingEntryIDs(in: bclmIndex.items)
        XCTAssertEqual(bclmEntryIDs.count, Set(bclmEntryIDs).count)
        XCTAssertEqual(
            Set(bclmEntryIDs),
            ["battery-limit-slider", "no-auto-resume", "control-method", "intel-limit"]
        )
        XCTAssertEqual(
            Set(batterySettingEntryIDs(in: bclmIndex.results(matching: "BCLM"))),
            ["control-method", "intel-limit"]
        )
        XCTAssertTrue(
            batterySettingEntryIDs(in: bclmIndex.results(matching: "Intel")).contains("intel-limit")
        )
    }

    private func batterySettingEntryIDs(in results: [MacToolsSearchResult]) -> [String] {
        results.compactMap { result in
            guard result.kind == .setting,
                  case let .navigate(
                      destination: .plugins(.configuration("battery-charge-limit")),
                      target: .plugin(target)
                  ) = result.action
            else {
                return nil
            }
            return target.entryID
        }
    }

    // MARK: Permissions
    private func makePlugin(
        storage: PluginStorage? = nil,
        reader: MockBatteryReader? = nil,
        writer: MockBatteryWriter? = nil,
        pollingInterval: Duration = .seconds(5),
        pollingTolerance: Duration = .seconds(1)
    ) -> BatteryChargeLimitPlugin {
        let resolvedStorage: PluginStorage
        if let supplied = storage {
            resolvedStorage = supplied
        } else {
            let suiteName = "BatteryChargeLimitPluginTests-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
            resolvedStorage = UserDefaultsPluginStorage(
                pluginID: "battery-charge-limit",
                userDefaults: defaults
            )
        }
        let context = PluginRuntimeContext(
            pluginID: "battery-charge-limit",
            storage: resolvedStorage
        )
        return BatteryChargeLimitPlugin(
            context: context,
            reader: reader ?? MockBatteryReader(),
            writer: writer ?? MockBatteryWriter(),
            pollingInterval: pollingInterval,
            pollingTolerance: pollingTolerance
        )
    }

    private func makeSnapshot(level: Int, state: BatteryPowerState = .acPower, isOnAdapter: Bool = true) -> BatterySnapshot {
        BatterySnapshot(
            isAvailable: true,
            levelPercent: level,
            state: state,
            isOnAdapter: isOnAdapter
        )
    }
}

@MainActor
private final class BatteryChargeLimitMemoryStorage: PluginStorage {
    var blockedSetKeys: Set<String> = []
    private var values: [String: Any] = [:]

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
    func migrateValueIfNeeded(fromLegacyKey legacyKey: String, to key: String) {}
}
