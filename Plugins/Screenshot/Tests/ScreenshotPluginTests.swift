import Foundation
import MacToolsPluginKit
import XCTest

@testable import ScreenshotPlugin

@MainActor
final class ScreenshotPluginTests: XCTestCase {
    func testPortableRecordingPreferenceKeepsDestinationFolder() throws {
        let source = ScreenshotEnvironment(storage: ScreenshotTestStorage(), localization: PluginLocalization(bundle: .main))
        source.recordingAutoZoom = false
        let storage = ScreenshotTestStorage()
        storage.set("/tmp/destination-captures", forKey: "saveFolder")
        let destination = ScreenshotEnvironment(storage: storage, localization: PluginLocalization(bundle: .main))
        XCTAssertTrue(destination.restorePortableBackup(try XCTUnwrap(source.portableBackup())))
        XCTAssertFalse(destination.recordingAutoZoom)
        XCTAssertEqual(storage.string(forKey: "saveFolder"), "/tmp/destination-captures")
        XCTAssertEqual(destination.presentationGeneration, 0)
    }

    private var permissionGranted = true
    func testHostPanelActionsShortcutsAndPermissionContracts() {
        let plugin = makePlugin()
        XCTAssertEqual(plugin.metadata.id, "screenshot")
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(plugin.permissionRequirements.map(\.id), ["screen-recording"])
        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["capture", "quick-capture"])
        XCTAssertEqual(plugin.shortcutDefinitions.map(\.actionID), ["capture", "quick-capture"])
        XCTAssertTrue(plugin.shortcutDefinitions.allSatisfy { $0.scope == .global })
        for definition in plugin.actionDefinitions {
            XCTAssertEqual(definition.externalInvocationPolicy, .unavailable)
            XCTAssertEqual(definition.capabilities, [.foregroundInteractive])
            XCTAssertEqual(plugin.permissionRequirementIDs(for: definition.key), ["screen-recording"])
        }
        XCTAssertTrue(plugin.shortcutDefinitions.allSatisfy { $0.defaultBinding == nil && !$0.isRequired })
    }

    func testShortcutSettingsUseCanonicalActionsAndFollowLegacyAssignments() {
        let captureBinding = ShortcutBinding(keyCode: 8, modifiers: [.command, .shift])
        let quickBinding = ShortcutBinding(keyCode: 9, modifiers: [.command, .shift])
        let plugin = makePlugin()
        plugin.shortcutBindingResolver = { definitionID in
            switch definitionID {
            case "capture": captureBinding
            case "quick-capture": quickBinding
            default: nil
            }
        }

        XCTAssertEqual(
            plugin.actionShortcutSettingsConfiguration.actionIDs,
            ["capture", "quick-capture"]
        )
        XCTAssertEqual(
            Set(plugin.legacyActionShortcutAssignments),
            [
                LegacyActionShortcutAssignment(
                    reference: reference(actionID: "capture"),
                    binding: captureBinding,
                    legacyShortcutDefinitionID: "capture"
                ),
                LegacyActionShortcutAssignment(
                    reference: reference(actionID: "quick-capture"),
                    binding: quickBinding,
                    legacyShortcutDefinitionID: "quick-capture"
                ),
            ]
        )
    }

    func testSavingImageBuildsMissingDirectories() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Desktop/screenshot", isDirectory: true)
        let environment = ScreenshotEnvironment(
            context: PluginRuntimeContext(pluginID: "screenshot", storage: ScreenshotTestStorage())
        )
        environment.saveFolder = folder

        let url = environment.fileURL(prefix: "Fixture", ext: "png")
        let data = Data([0, 1, 2, 3])
        try await ScreenshotImageEncoder.write(data, to: url)
        XCTAssertEqual(try Data(contentsOf: url), data)

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testPanelAndShortcutsDispatchCaptureModesAndIgnoreUnknownControls() {
        var modes: [Bool] = []
        let plugin = makePlugin(capture: { modes.append($0) })
        plugin.handleAction(.invokeAction(controlID: "unknown"))
        plugin.handleAction(.setSwitch(true))
        plugin.handleShortcutAction(id: "unknown")
        XCTAssertTrue(modes.isEmpty)
        plugin.handleAction(.invokeAction(controlID: "execute"))
        plugin.handleShortcutAction(id: "capture")
        plugin.handleShortcutAction(id: "quick-capture")
        XCTAssertEqual(modes, [false, false, true])
    }

    func testDeniedPermissionRequestsHostGuidanceWithoutCapturing() {
        var count = 0
        var requested: [String] = []
        let plugin = makePlugin(screenAccess: { false }, capture: { _ in count += 1 })
        plugin.requestPermissionGuidance = { requested.append($0) }
        plugin.handleAction(.invokeAction(controlID: "execute"))
        XCTAssertEqual(count, 0)
        XCTAssertEqual(requested, ["screen-recording"])
        XCTAssertFalse(plugin.permissionState(for: "screen-recording").isGranted)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        XCTAssertFalse(plugin.actionAvailability(for: reference()).isAvailable)
    }

    func testPermissionIsRecheckedOnEveryCaptureAndRefreshClearsPermissionError() {
        var count = 0
        let plugin = makePlugin(screenAccess: { self.permissionGranted }, capture: { _ in count += 1 })
        permissionGranted = false
        plugin.handleShortcutAction(id: "capture")
        XCTAssertEqual(count, 0)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        permissionGranted = true
        plugin.refresh()
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertTrue(plugin.permissionState(for: "screen-recording").isGranted)
        plugin.handleShortcutAction(id: "capture")
        XCTAssertEqual(count, 1)
    }

    func testPermissionActionOnlyRequestsKnownPermissionAndRefreshesState() {
        var granted = false
        var requests = 0
        let plugin = makePlugin(screenAccess: { granted }, requestScreenAccess: {
            requests += 1
            granted = true
        })
        plugin.handlePermissionAction(id: "unknown")
        XCTAssertEqual(requests, 0)
        plugin.handlePermissionAction(id: "screen-recording")
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(plugin.permissionState(for: "screen-recording").isGranted)
    }

    func testCanonicalActionRunsOnlyWhenHandleIsExecuted() async throws {
        var modes: [Bool] = []
        let plugin = makePlugin(capture: { modes.append($0) })
        let handle = try plugin.beginAction(invocation(actionID: "quick-capture"))
        XCTAssertTrue(modes.isEmpty)
        let result = await handle.result()
        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(modes, [true])
    }

    func testCancelledHandleCannotLaunchCapture() async throws {
        var count = 0
        let plugin = makePlugin(capture: { _ in count += 1 })
        let handle = try plugin.beginAction(invocation())
        handle.cancel()
        let result = await handle.result()
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(count, 0)
    }

    func testBackgroundAndAutomaticActionsCannotCapture() async throws {
        var count = 0
        let plugin = makePlugin(capture: { _ in count += 1 })
        for request in [invocation(mode: .background), invocation(source: .automaticRule)] {
            let result = await (try plugin.beginAction(request)).result()
            guard case .failed = result else { return XCTFail("Expected foreground-only rejection") }
        }
        XCTAssertEqual(count, 0)
    }

    func testUnknownProviderActionAndSchemaAreUnavailable() async throws {
        let plugin = makePlugin()
        for value in [
            ActionReference(key: ActionKey(providerID: "other", actionID: "capture")),
            reference(actionID: "unknown"),
            ActionReference(key: reference().key, schemaVersion: 2),
        ] {
            XCTAssertFalse(plugin.actionAvailability(for: value).isAvailable)
            let result = await (try plugin.beginAction(ActionInvocation(reference: value, source: .test, mode: .foreground))).result()
            guard case .failed = result else { return XCTFail("Expected unknown action rejection") }
        }
        XCTAssertEqual(plugin.permissionRequirementIDs(for: ActionKey(providerID: "other", actionID: "capture")), [])
    }

    func testDeactivationRejectsPendingAndNewActions() async throws {
        var count = 0
        let plugin = makePlugin(capture: { _ in count += 1 })
        let pending = try plugin.beginAction(invocation())
        plugin.deactivate(reason: .updating)
        let result = await pending.result()
        guard case .failed = result else { return XCTFail("Pending action must not reopen a disabled plugin") }
        plugin.handleShortcutAction(id: "capture")
        XCTAssertEqual(count, 0)
        XCTAssertFalse(plugin.rowState.isEnabled)
    }

    func testFolderSettingsPersistInPluginStorageAndCancelledPickerPreservesValue() {
        let storage = ScreenshotTestStorage()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ScreenshotPluginTests", isDirectory: true)
        var selection: URL? = folder
        var picked = 0
        let plugin = makePlugin(storage: storage, folderPicker: { _ in
            picked += 1
            return selection
        })
        plugin.handleSettingsAction(.invoke(controlID: "unknown"))
        XCTAssertEqual(picked, 0)
        plugin.handleSettingsAction(.invoke(controlID: "save-folder"))
        let environment = ScreenshotEnvironment(context: PluginRuntimeContext(pluginID: "screenshot", storage: storage))
        XCTAssertEqual(environment.saveFolder, folder)
        selection = nil
        plugin.handleSettingsAction(.invoke(controlID: "save-folder"))
        XCTAssertEqual(environment.saveFolder, folder)
        selection = URL(string: "https://example.com/")
        plugin.handleSettingsAction(.invoke(controlID: "save-folder"))
        XCTAssertEqual(environment.saveFolder, folder)
        plugin.deactivate(reason: .disabled)
        let countBeforeDeactivation = picked
        plugin.handleSettingsAction(.invoke(controlID: "save-folder"))
        XCTAssertEqual(picked, countBeforeDeactivation)
    }

    func testTimestampFormatterCacheMatchesFreshDateFormatterAndKeysByConfiguration() throws {
        let cache = ScreenshotTimestampFormatter()
        let date = Date(timeIntervalSince1970: 1_700_000_123.456)
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))

        func expected(format: String, locale: Locale, timeZone: TimeZone) -> String {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            return formatter.string(from: date)
        }

        let utcStamp = cache.string(from: date, timeZone: utc)
        XCTAssertEqual(
            utcStamp,
            expected(
                format: ScreenshotTimestampFormatter.filenameDateFormat,
                locale: ScreenshotTimestampFormatter.posixLocale,
                timeZone: utc
            )
        )
        XCTAssertEqual(cache.cachedFormatterCount, 1)

        XCTAssertEqual(cache.string(from: date, timeZone: utc), utcStamp)
        XCTAssertEqual(cache.cachedFormatterCount, 1)

        let tokyoStamp = cache.string(from: date, timeZone: tokyo)
        XCTAssertEqual(
            tokyoStamp,
            expected(
                format: ScreenshotTimestampFormatter.filenameDateFormat,
                locale: ScreenshotTimestampFormatter.posixLocale,
                timeZone: tokyo
            )
        )
        XCTAssertNotEqual(tokyoStamp, utcStamp)
        XCTAssertEqual(cache.cachedFormatterCount, 2)

        let compactStamp = cache.string(from: date, format: "yyyyMMdd-HHmmss", timeZone: utc)
        XCTAssertEqual(
            compactStamp,
            expected(format: "yyyyMMdd-HHmmss", locale: ScreenshotTimestampFormatter.posixLocale, timeZone: utc)
        )
        XCTAssertEqual(cache.cachedFormatterCount, 3)

        let frenchLocale = Locale(identifier: "fr_FR")
        let frenchStamp = cache.string(from: date, format: "EEEE yyyy-MM-dd", locale: frenchLocale, timeZone: utc)
        XCTAssertEqual(
            frenchStamp,
            expected(format: "EEEE yyyy-MM-dd", locale: frenchLocale, timeZone: utc)
        )
        XCTAssertEqual(cache.cachedFormatterCount, 4)

        let environment = ScreenshotEnvironment(
            storage: ScreenshotTestStorage(),
            localization: PluginLocalization(bundle: .main)
        )
        let url = environment.fileURL(prefix: "Fixture", ext: "png", date: date)
        XCTAssertEqual(
            url.lastPathComponent,
            "Fixture \(expected(format: ScreenshotTimestampFormatter.filenameDateFormat, locale: ScreenshotTimestampFormatter.posixLocale, timeZone: .current)).png"
        )
    }

    func testTimestampFormatterCacheIsThreadSafeUnderConcurrentFormatting() async throws {
        let cache = ScreenshotTimestampFormatter()
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let dates = (0..<24).map { Date(timeIntervalSince1970: 1_700_000_000.125 + Double($0) * 3_600.007) }
        let expectedUTC = dates.map { date -> String in
            let formatter = DateFormatter()
            formatter.locale = ScreenshotTimestampFormatter.posixLocale
            formatter.timeZone = utc
            formatter.dateFormat = ScreenshotTimestampFormatter.filenameDateFormat
            return formatter.string(from: date)
        }
        let expectedNY = dates.map { date -> String in
            let formatter = DateFormatter()
            formatter.locale = ScreenshotTimestampFormatter.posixLocale
            formatter.timeZone = newYork
            formatter.dateFormat = ScreenshotTimestampFormatter.filenameDateFormat
            return formatter.string(from: date)
        }

        let mismatches = await withTaskGroup(of: Int.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var errors = 0
                    for iteration in 0..<50 {
                        let index = (worker + iteration) % dates.count
                        let useUTC = (worker + iteration).isMultiple(of: 2)
                        let actual = cache.string(
                            from: dates[index],
                            timeZone: useUTC ? utc : newYork
                        )
                        let expected = useUTC ? expectedUTC[index] : expectedNY[index]
                        if actual != expected {
                            errors += 1
                        }
                    }
                    return errors
                }
            }
            var total = 0
            for await count in group {
                total += count
            }
            return total
        }

        XCTAssertEqual(mismatches, 0)
        XCTAssertEqual(cache.cachedFormatterCount, 2)
    }

    func testSettingsPageEnrichesDeclarativeRowsWithSearchKeywords() throws {
        let storage = ScreenshotTestStorage()
        let customFolder = "/tmp/ScreenshotSearchFixture"
        storage.set(customFolder, forKey: "saveFolder")
        let plugin = makePlugin(storage: storage)

        let page = try XCTUnwrap(plugin.settingsPage)
        guard case let .form(sections) = page.body else {
            return XCTFail("Expected declarative form settings page")
        }

        let outputSection = try XCTUnwrap(sections.first { $0.id == "output" })
        XCTAssertEqual(outputSection.systemImage, "folder")
        guard case let .rows(outputRows) = outputSection.content else {
            return XCTFail("Expected rows in output section")
        }
        let folderRow = try XCTUnwrap(outputRows.first { $0.id == "save-folder" })
        XCTAssertEqual(folderRow.systemImage, "folder")
        XCTAssertTrue(folderRow.keywords.contains("PNG"))
        XCTAssertTrue(folderRow.keywords.contains("MOV"))
        XCTAssertTrue(folderRow.keywords.contains("folder"))
        XCTAssertTrue(folderRow.keywords.contains("ScreenshotSearchFixture"))
        XCTAssertFalse(folderRow.keywords.contains(outputSection.footer ?? ""))

        let recordingSection = try XCTUnwrap(sections.first { $0.id == "recording" })
        XCTAssertEqual(recordingSection.systemImage, "record.circle")
        guard case let .rows(recordingRows) = recordingSection.content else {
            return XCTFail("Expected rows in recording section")
        }
        let autoZoomRow = try XCTUnwrap(recordingRows.first { $0.id == "recording-auto-zoom" })
        XCTAssertEqual(autoZoomRow.systemImage, "plus.magnifyingglass")
        XCTAssertTrue(autoZoomRow.keywords.contains("screen recording"))
        XCTAssertTrue(autoZoomRow.keywords.contains("auto zoom"))
        XCTAssertTrue(autoZoomRow.keywords.contains("MOV"))
    }

    private func makePlugin(
        storage: PluginStorage? = nil,
        screenAccess: @escaping @MainActor @Sendable () -> Bool = { true },
        requestScreenAccess: @escaping @MainActor @Sendable () -> Void = {},
        capture: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
        folderPicker: @escaping @MainActor @Sendable (URL) -> URL? = { _ in nil }
    ) -> ScreenshotPlugin {
        ScreenshotPlugin(
            context: PluginRuntimeContext(pluginID: "screenshot", storage: storage ?? ScreenshotTestStorage()),
            screenAccess: screenAccess,
            requestScreenAccess: requestScreenAccess,
            capture: capture,
            folderPicker: folderPicker
        )
    }

    private func reference(actionID: String = "capture") -> ActionReference {
        ActionReference(key: ActionKey(providerID: "screenshot", actionID: actionID))
    }

    private func invocation(
        actionID: String = "capture",
        source: ActionExecutionSource = .test,
        mode: ActionExecutionMode = .foreground
    ) -> ActionInvocation {
        ActionInvocation(reference: reference(actionID: actionID), source: source, mode: mode)
    }
}

@MainActor
final class ScreenshotTestStorage: PluginStorage {
    private var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func string(forKey key: String) -> String? { values[key] as? String }
    func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    func migrateValueIfNeeded(fromLegacyKey legacyKey: String, to key: String) {}
}
