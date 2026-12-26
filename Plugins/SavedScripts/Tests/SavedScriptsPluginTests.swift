import MacToolsPluginKit
import XCTest
@testable import MacTools
@testable import SavedScriptsPlugin

@MainActor
final class SavedScriptsPluginTests: XCTestCase {
    func testEverySavedScriptBecomesAStableCanonicalAction() throws {
        let storage = SavedScriptsTestStorage()
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(pluginID: "saved-scripts", storage: storage),
            runner: SavedScriptRunnerStub()
        )
        let script = try plugin.store.save(SavedScript(
            name: "Daily Report",
            kind: .zsh,
            source: "echo report",
            confirmOutsideManager: true,
            allowExternalInvocation: false
        )).get()

        let definition = try XCTUnwrap(plugin.actionDefinitions.first)

        XCTAssertEqual(definition.key.providerID, "saved-scripts")
        XCTAssertEqual(definition.key.actionID, script.actionID)
        XCTAssertEqual(definition.title, "Daily Report")
        XCTAssertEqual(definition.risk, .confirmationRequired)
        XCTAssertNotNil(definition.confirmation)
        XCTAssertEqual(definition.externalInvocationPolicy, .unavailable)
        XCTAssertFalse(definition.capabilities.contains(.automatic))
        XCTAssertTrue(definition.capabilities.contains(.cancellable))
        XCTAssertTrue(definition.capabilities.contains(.reportsProgress))

        let catalogEntry = try XCTUnwrap(plugin.actionCatalogEntries.first)
        XCTAssertEqual(catalogEntry.reference.key.actionID, script.actionID)
        XCTAssertEqual(catalogEntry.title, "Daily Report")
        XCTAssertEqual(catalogEntry.subtitle, "zsh")
    }

    func testExternalInvocationIsAlwaysConfirmedWhenExplicitlyEnabled() throws {
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(
                pluginID: "saved-scripts",
                storage: SavedScriptsTestStorage()
            ),
            runner: SavedScriptRunnerStub()
        )
        _ = try plugin.store.save(SavedScript(
            name: "External",
            kind: .appleScript,
            source: "return 1",
            confirmOutsideManager: false,
            allowExternalInvocation: true
        )).get()

        let template = try PluginManifestActionAssertions.dynamicTemplate(
            pluginDirectoryName: "SavedScripts",
            id: "run-script"
        )
        XCTAssertEqual(template["riskVariesByEntry"] as? Bool, true)
        XCTAssertEqual(template["automaticEligibilityVariesByEntry"] as? Bool, true)
        XCTAssertEqual(template["externalInvocation"] as? String, "configurable")
        XCTAssertTrue(
            Set(template["surfaces"] as? [String] ?? []).isSuperset(
                of: ["run-link", "automatic-rule"]
            )
        )

        let definition = try XCTUnwrap(plugin.actionDefinitions.first)
        XCTAssertEqual(definition.risk, .safe)
        XCTAssertEqual(definition.externalInvocationPolicy, .confirmAlways)
        XCTAssertTrue(definition.capabilities.contains(.automatic))
        XCTAssertNotNil(definition.confirmation)
    }

    func testActionExecutesScriptAndCapturesOutputForStandaloneLibrary() async throws {
        let runner = SavedScriptRunnerStub(result: SavedScriptProcessResult(
            exitCode: 0,
            standardOutput: "done\n",
            standardError: "",
            outputWasTruncated: false
        ))
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(
                pluginID: "saved-scripts",
                storage: SavedScriptsTestStorage()
            ),
            runner: runner
        )
        let script = try plugin.store.save(SavedScript(
            name: "Run Me",
            kind: .bash,
            source: "echo done"
        )).get()
        let reference = ActionReference(
            key: ActionKey(providerID: "saved-scripts", actionID: script.actionID)
        )

        let handle = try plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .workflow,
            mode: .background
        ))
        let result = await handle.result()
        let receivedScriptIDs = await runner.receivedScriptIDs()

        XCTAssertEqual(result, .succeeded(message: "done"))
        XCTAssertEqual(receivedScriptIDs, [script.id])
        XCTAssertEqual(plugin.executionStore.record(for: script.id)?.status, .succeeded)
        XCTAssertEqual(plugin.executionStore.record(for: script.id)?.standardOutput, "done\n")
    }

    func testPortablePreferencesFollowPerScriptOptIn() throws {
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(
                pluginID: "saved-scripts",
                storage: SavedScriptsTestStorage()
            ),
            runner: SavedScriptRunnerStub()
        )
        _ = try plugin.store.save(SavedScript(
            name: "Backup",
            kind: .zsh,
            source: "echo backup",
            confirmOutsideManager: false,
            allowExternalInvocation: true,
            includeSourceInBackup: true
        )).get()

        let data = try XCTUnwrap(plugin.makePortablePreferencesBackup())
        let restored = SavedScriptsPlugin(
            context: PluginRuntimeContext(
                pluginID: "saved-scripts",
                storage: SavedScriptsTestStorage()
            ),
            runner: SavedScriptRunnerStub()
        )
        restored.restorePortablePreferences(from: data)

        XCTAssertEqual(restored.store.scripts.map(\.name), ["Backup"])
        XCTAssertEqual(restored.actionDefinitions.first?.risk, .confirmationRequired)
        XCTAssertEqual(restored.actionDefinitions.first?.externalInvocationPolicy, .unavailable)
    }

    func testDeactivationCancelsCanonicalExecutionOwnedByThePlugin() async throws {
        let runner = SuspendingSavedScriptRunnerStub()
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(
                pluginID: "saved-scripts",
                storage: SavedScriptsTestStorage()
            ),
            runner: runner
        )
        let script = try plugin.store.save(SavedScript(
            name: "Long Running",
            kind: .zsh,
            source: "sleep 60"
        )).get()
        let handle = try plugin.beginAction(ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: plugin.metadata.id, actionID: script.actionID)
            ),
            source: .workflow,
            mode: .background
        ))
        let resultTask = Task { @MainActor in await handle.result() }
        for _ in 0..<50 {
            if await runner.didStart() { break }
            await Task.yield()
        }

        plugin.deactivate(reason: .hostShutdown)
        let result = await resultTask.value
        let wasCancelled = await runner.wasCancelled()

        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(wasCancelled)
        XCTAssertEqual(plugin.executionStore.record(for: script.id)?.status, .cancelled)
    }

    func testSavingChangedScriptCancelsItsActiveExecutionAfterPersistence() async throws {
        let runner = SuspendingSavedScriptRunnerStub()
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(
                pluginID: "saved-scripts",
                storage: SavedScriptsTestStorage()
            ),
            runner: runner
        )
        var script = try plugin.store.save(SavedScript(
            name: "Redefine While Running",
            kind: .zsh,
            source: "sleep 60"
        )).get()
        let handle = try plugin.beginAction(ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: plugin.metadata.id, actionID: script.actionID)
            ),
            source: .workflow,
            mode: .background
        ))
        let resultTask = Task { @MainActor in await handle.result() }
        for _ in 0..<50 where !(await runner.didStart()) { await Task.yield() }

        script.source = "echo changed"
        _ = try plugin.saveScript(script).get()

        let result = await resultTask.value
        let wasCancelled = await runner.wasCancelled()
        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(wasCancelled)
        XCTAssertEqual(plugin.store.script(id: script.id)?.source, "echo changed")
    }

    func testDeletingScriptCancelsCanonicalExecutionAfterPersistence() async throws {
        let runner = SuspendingSavedScriptRunnerStub()
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(
                pluginID: "saved-scripts",
                storage: SavedScriptsTestStorage()
            ),
            runner: runner
        )
        let script = try plugin.store.save(SavedScript(
            name: "Delete While Running",
            kind: .zsh,
            source: "sleep 60"
        )).get()
        let handle = try plugin.beginAction(ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: plugin.metadata.id, actionID: script.actionID)
            ),
            source: .actionGrid,
            mode: .foreground
        ))
        let resultTask = Task { @MainActor in await handle.result() }
        for _ in 0..<50 {
            if await runner.didStart() { break }
            await Task.yield()
        }

        XCTAssertTrue(plugin.deleteScript(id: script.id))

        let result = await resultTask.value
        let wasCancelled = await runner.wasCancelled()
        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(wasCancelled)
        XCTAssertNil(plugin.executionStore.record(for: script.id))
    }

    func testFailedScriptDeleteDoesNotCancelExecutionOrRemoveRecord() async throws {
        let storage = SavedScriptsTestStorage()
        let runner = SuspendingSavedScriptRunnerStub()
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(pluginID: "saved-scripts", storage: storage),
            runner: runner
        )
        let script = try plugin.store.save(SavedScript(
            name: "Rejected Delete",
            kind: .zsh,
            source: "sleep 60"
        )).get()
        let handle = try plugin.beginAction(ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: plugin.metadata.id, actionID: script.actionID)
            ),
            source: .workflow,
            mode: .background
        ))
        let resultTask = Task { @MainActor in await handle.result() }
        for _ in 0..<50 where !(await runner.didStart()) { await Task.yield() }

        storage.blocksWrites = true
        XCTAssertFalse(plugin.deleteScript(id: script.id))
        await Task.yield()

        XCTAssertNotNil(plugin.store.script(id: script.id))
        XCTAssertNotNil(plugin.executionStore.record(for: script.id))
        let wasCancelledBeforeCleanup = await runner.wasCancelled()
        XCTAssertFalse(wasCancelledBeforeCleanup)
        plugin.cancelExecution(scriptID: script.id)
        let result = await resultTask.value
        XCTAssertEqual(result, .cancelled)
    }

    func testSettingsSearchEntriesTrackRenderedSectionsAndOutputAvailability() async throws {
        let runner = SavedScriptRunnerStub(result: SavedScriptProcessResult(
            exitCode: 0,
            standardOutput: "ok\n",
            standardError: "",
            outputWasTruncated: false
        ))
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(
                pluginID: "saved-scripts",
                storage: SavedScriptsTestStorage()
            ),
            runner: runner
        )

        XCTAssertFalse(plugin.isSettingsSearchAvailable)
        XCTAssertEqual(
            plugin.settingsSearchFocusTarget,
            PluginSettingsSearchTarget(
                pluginID: plugin.metadata.id,
                entryID: SavedScriptsSettingsSearchEntryID.library
            )
        )
        XCTAssertEqual(
            plugin.settingsSearchEntries.map(\.id),
            [SavedScriptsSettingsSearchEntryID.library, SavedScriptsSettingsSearchEntryID.safety]
        )

        let script = try plugin.store.save(SavedScript(
            name: "Check Disk",
            kind: .zsh,
            source: "df -h"
        )).get()
        XCTAssertTrue(plugin.isSettingsSearchAvailable)

        let focusController = SavedScriptsSettingsSearchFocusController()
        focusController.requestFocus()
        XCTAssertTrue(focusController.consumePendingFocusRequest())
        XCTAssertFalse(focusController.consumePendingFocusRequest())
        let handle = try plugin.beginAction(ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: plugin.metadata.id, actionID: script.actionID)
            ),
            source: .workflow,
            mode: .background
        ))
        _ = await handle.result()

        XCTAssertEqual(
            plugin.settingsSearchEntries.map(\.id),
            [
                SavedScriptsSettingsSearchEntryID.library,
                SavedScriptsSettingsSearchEntryID.output,
                SavedScriptsSettingsSearchEntryID.safety,
            ]
        )
        XCTAssertTrue(
            plugin.settingsSearchEntries
                .first { $0.id == SavedScriptsSettingsSearchEntryID.output }?
                .keywords.contains("Check Disk") == true
        )

        XCTAssertTrue(plugin.deleteScript(id: script.id))
        XCTAssertEqual(
            plugin.settingsSearchEntries.map(\.id),
            [SavedScriptsSettingsSearchEntryID.library, SavedScriptsSettingsSearchEntryID.safety]
        )
    }

    func testPortableRestoreReconcilesRemovedChangedAndRenamedExecutionRecords() async throws {
        let runner = SavedScriptRunnerStub(result: SavedScriptProcessResult(
            exitCode: 0,
            standardOutput: "hello\n",
            standardError: "",
            outputWasTruncated: false
        ))
        let plugin = SavedScriptsPlugin(
            context: PluginRuntimeContext(
                pluginID: "saved-scripts",
                storage: SavedScriptsTestStorage()
            ),
            runner: runner
        )
        var renamedOnly = try plugin.store.save(SavedScript(
            name: "Backup Name",
            kind: .zsh,
            source: "echo same",
            includeSourceInBackup: true
        )).get()
        var sourceChanged = try plugin.store.save(SavedScript(
            name: "Deploy v1",
            kind: .zsh,
            source: "echo v1",
            includeSourceInBackup: true
        )).get()
        let backupData = try XCTUnwrap(plugin.makePortablePreferencesBackup())

        renamedOnly.name = "Local Renamed"
        renamedOnly = try plugin.saveScript(renamedOnly).get()
        sourceChanged.name = "Deploy v2"
        sourceChanged.source = "echo v2"
        sourceChanged = try plugin.saveScript(sourceChanged).get()

        let localOnly = try plugin.store.save(SavedScript(
            name: "Local Script",
            kind: .zsh,
            source: "echo local",
            includeSourceInBackup: false
        )).get()

        for script in [localOnly, sourceChanged, renamedOnly] {
            let handle = try plugin.beginAction(ActionInvocation(
                reference: ActionReference(
                    key: ActionKey(providerID: plugin.metadata.id, actionID: script.actionID)
                ),
                source: .workflow,
                mode: .background
            ))
            _ = await handle.result()
        }

        XCTAssertTrue(plugin.restorePortablePreferencesReportingResult(from: backupData))
        XCTAssertNil(plugin.executionStore.record(for: localOnly.id))
        XCTAssertNil(plugin.executionStore.record(for: sourceChanged.id))
        XCTAssertEqual(plugin.executionStore.record(for: renamedOnly.id)?.scriptName, "Backup Name")
        XCTAssertTrue(
            plugin.settingsSearchEntries
                .first { $0.id == SavedScriptsSettingsSearchEntryID.output }?
                .keywords.contains("Backup Name") == true
        )
        XCTAssertFalse(
            plugin.settingsSearchEntries
                .first { $0.id == SavedScriptsSettingsSearchEntryID.output }?
                .keywords.contains("Local Renamed") == true
        )
    }
}

private actor SuspendingSavedScriptRunnerStub: SavedScriptRunning {
    private var started = false
    private var cancelled = false

    func run(_ script: SavedScript) async throws -> SavedScriptProcessResult {
        started = true
        do {
            try await Task.sleep(for: .seconds(60))
            return SavedScriptProcessResult(
                exitCode: 0,
                standardOutput: "",
                standardError: "",
                outputWasTruncated: false
            )
        } catch is CancellationError {
            cancelled = true
            throw CancellationError()
        }
    }

    func didStart() -> Bool { started }
    func wasCancelled() -> Bool { cancelled }
}

private actor SavedScriptRunnerStub: SavedScriptRunning {
    private let result: SavedScriptProcessResult
    private var scriptIDs: [UUID] = []

    init(result: SavedScriptProcessResult = SavedScriptProcessResult(
        exitCode: 0,
        standardOutput: "",
        standardError: "",
        outputWasTruncated: false
    )) {
        self.result = result
    }

    func run(_ script: SavedScript) async throws -> SavedScriptProcessResult {
        scriptIDs.append(script.id)
        return result
    }

    func receivedScriptIDs() -> [UUID] {
        scriptIDs
    }
}
