import Foundation
import MacToolsPluginKit
import XCTest
@testable import AppleShortcutsPlugin

@MainActor
final class AppleShortcutsPluginTests: XCTestCase {
    func testPublishesOptionalAutomationRequirement() {
        let plugin = makePlugin(runner: AppleShortcutsRunnerStub(shortcuts: []))

        XCTAssertEqual(plugin.permissionRequirements.map(\.id), ["automation"])
        let state = plugin.permissionState(for: "automation")
        XCTAssertFalse(state.isGranted)
        XCTAssertEqual(state.statusText, "按需确认")
        XCTAssertEqual(state.statusTone, .neutral)
    }

    func testPublishesEveryDiscoveredShortcutAcrossRename() async throws {
        let id = UUID()
        let runner = AppleShortcutsRunnerStub(shortcuts: [AppleShortcutItem(id: id, name: "Old")])
        let plugin = makePlugin(runner: runner)

        await plugin.controller.performRefresh()
        let original = try XCTUnwrap(plugin.actionDefinitions.first)
        await runner.setShortcuts([AppleShortcutItem(id: id, name: "New")])
        await plugin.controller.performRefresh()
        let renamed = try XCTUnwrap(plugin.actionDefinitions.first)

        XCTAssertEqual(original.key.actionID, "run.\(id.uuidString.lowercased())")
        XCTAssertEqual(original.key, renamed.key)
        XCTAssertEqual(renamed.title, "New")
        XCTAssertEqual(plugin.item(id: id)?.name, renamed.title)
        XCTAssertEqual(renamed.risk, .confirmationRequired)
    }

    func testRemovingShortcutUnpublishesIt() async throws {
        let id = UUID()
        let runner = AppleShortcutsRunnerStub(shortcuts: [AppleShortcutItem(id: id, name: "Temporary")])
        let plugin = makePlugin(runner: runner)
        await plugin.controller.performRefresh()
        XCTAssertEqual(plugin.actionDefinitions.count, 1)

        await runner.setShortcuts([])
        await plugin.controller.performRefresh()

        XCTAssertTrue(plugin.actionDefinitions.isEmpty)
        XCTAssertTrue(plugin.actionCatalogEntries.isEmpty)
        XCTAssertNil(plugin.item(id: id))
    }

    func testAllShortcutsPublishConfirmedRunLinks() async throws {
        let id = UUID()
        let runner = AppleShortcutsRunnerStub(shortcuts: [AppleShortcutItem(id: id, name: "Secure")])
        let plugin = makePlugin(runner: runner)
        await plugin.controller.performRefresh()

        var definition = try XCTUnwrap(plugin.actionDefinitions.first)
        let template = try PluginManifestActionAssertions.dynamicTemplate(
            pluginDirectoryName: "AppleShortcuts",
            id: "run-shortcut"
        )
        XCTAssertEqual(template["riskVariesByEntry"] as? Bool, true)
        XCTAssertNil(template["automaticEligibilityVariesByEntry"])
        XCTAssertEqual(template["automaticEligible"] as? Bool, false)
        let surfaces = Set(template["surfaces"] as? [String] ?? [])
        XCTAssertFalse(surfaces.contains("automatic-rule"))
        XCTAssertFalse(surfaces.contains("app-intent"))
        XCTAssertEqual(definition.risk, .confirmationRequired)
        XCTAssertEqual(definition.externalInvocationPolicy, .confirmAlways)
        XCTAssertFalse(definition.capabilities.contains(.automatic))
        XCTAssertNotNil(definition.confirmation)

        try plugin.store.setRequiresConfirmation(false, for: id).get()
        definition = try XCTUnwrap(plugin.actionDefinitions.first)
        XCTAssertEqual(definition.risk, .safe)
        XCTAssertEqual(definition.externalInvocationPolicy, .confirmAlways)
        XCTAssertFalse(definition.capabilities.contains(.automatic))
        XCTAssertNotNil(definition.confirmation)
    }

    func testPolicyChangesRequestImmediateSafetyRegistryRebuild() async throws {
        let id = UUID()
        let runner = AppleShortcutsRunnerStub(shortcuts: [AppleShortcutItem(id: id, name: "Safety")])
        let plugin = makePlugin(runner: runner)
        await plugin.controller.performRefresh()
        var safetyChangeCount = 0
        plugin.onActionSafetyStateChange = { safetyChangeCount += 1 }

        try plugin.store.setRequiresConfirmation(false, for: id).get()

        XCTAssertEqual(safetyChangeCount, 1)
    }

    func testActionExecutesByIdentifierAndCapturesOutput() async throws {
        let id = UUID()
        let runner = AppleShortcutsRunnerStub(
            shortcuts: [AppleShortcutItem(id: id, name: "Run")],
            runResult: .success(AppleShortcutsCommandResult(
                exitCode: 0,
                standardOutput: "done\n",
                standardError: "",
                outputWasTruncated: false
            ))
        )
        let plugin = makePlugin(runner: runner)
        await plugin.controller.performRefresh()
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let handle = try plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .workflow,
            mode: .background
        ))
        let result = await handle.result()
        let runIDs = await runner.observedRunIDs()

        XCTAssertEqual(result, .succeeded(message: "done"))
        XCTAssertEqual(runIDs, [id])
    }

    func testPortablePreferencesBackUpSafetyExceptions() async throws {
        let id = UUID()
        let runner = AppleShortcutsRunnerStub(shortcuts: [AppleShortcutItem(id: id, name: "Backup")])
        let plugin = makePlugin(runner: runner)
        await plugin.controller.performRefresh()
        try plugin.store.setRequiresConfirmation(false, for: id).get()
        let backup = try XCTUnwrap(plugin.makePortablePreferencesBackup())

        XCTAssertEqual(plugin.actionReferences(inPortablePreferences: backup)?.first?.key.actionID,
                       AppleShortcutsStore.actionID(for: id))

        let restored = makePlugin(runner: AppleShortcutsRunnerStub())
        XCTAssertTrue(restored.restorePortablePreferencesReportingResult(from: backup))
        XCTAssertFalse(restored.store.policy(for: id).requiresConfirmation)
    }

    func testProviderRejectsNoncanonicalUppercaseActionIdentity() async throws {
        let id = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let runner = AppleShortcutsRunnerStub(shortcuts: [AppleShortcutItem(id: id, name: "Canonical")])
        let plugin = makePlugin(runner: runner)
        await plugin.controller.performRefresh()
        let reference = ActionReference(key: ActionKey(
            providerID: plugin.metadata.id,
            actionID: "run.\(id.uuidString)"
        ))

        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
        XCTAssertEqual(plugin.backupDisposition(for: reference), .excluded)
    }

    func testActionsAreExcludedFromAppIntentsToPreventShortcutRecursion() async throws {
        let id = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let runner = AppleShortcutsRunnerStub(
            shortcuts: [AppleShortcutItem(id: id, name: "No Recursion")]
        )
        let plugin = makePlugin(runner: runner)
        await plugin.controller.performRefresh()
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertEqual(
            plugin.exposurePolicy(for: reference, on: .appIntents),
            .excluded
        )
        XCTAssertEqual(
            plugin.exposurePolicy(
                for: reference,
                on: ActionExposureSurface(rawValue: "future-surface")
            ),
            .automatic
        )
    }

    func testSettingsSearchEntriesExposeWorkspaceAnchorsAndDiscoveredFolderKeywords() async throws {
        let workFolder = AppleShortcutFolder(id: UUID(), name: "Work")
        let personalFolder = AppleShortcutFolder(id: UUID(), name: "Personal")
        let item = AppleShortcutItem(id: UUID(), name: "Daily Standup")
        let runner = AppleShortcutsRunnerStub(
            shortcuts: [item],
            folders: [workFolder, personalFolder],
            memberships: [workFolder.id: .success([item])]
        )
        let plugin = makePlugin(runner: runner)

        XCTAssertEqual(
            plugin.settingsSearchEntries.map(\.id),
            [
                AppleShortcutsSettingsSearchEntryID.library,
                AppleShortcutsSettingsSearchEntryID.folders,
            ]
        )

        await plugin.controller.performRefresh()

        let entries = plugin.settingsSearchEntries
        XCTAssertEqual(
            entries.map(\.id),
            [
                AppleShortcutsSettingsSearchEntryID.library,
                AppleShortcutsSettingsSearchEntryID.folders,
                AppleShortcutsSettingsSearchEntryID.runSettings,
                AppleShortcutsSettingsSearchEntryID.globalShortcut,
            ]
        )
        XCTAssertTrue(entries.allSatisfy { !$0.title.isEmpty && !$0.description.isEmpty && !$0.systemImage.isEmpty })
        let foldersEntry = try XCTUnwrap(entries.first { $0.id == AppleShortcutsSettingsSearchEntryID.folders })
        XCTAssertTrue(foldersEntry.keywords.contains("Work"))
        XCTAssertTrue(foldersEntry.keywords.contains("Personal"))
        XCTAssertEqual(plugin.folder(id: workFolder.id)?.name, "Work")
        XCTAssertEqual(plugin.folder(id: personalFolder.id)?.name, "Personal")
        XCTAssertNil(plugin.folder(id: UUID()))
    }

    func testInlineActionShortcutContextPrefersLiveProviderAndTracksAssignmentRevisions() async throws {
        let id = UUID()
        let item = AppleShortcutItem(id: id, name: "Launch Notes")
        let runner = AppleShortcutsRunnerStub(shortcuts: [item])
        let plugin = makePlugin(runner: runner)
        await plugin.controller.performRefresh()

        let fallbackContext = PluginSettingsContext(
            pluginID: plugin.metadata.id,
            actionShortcutItems: [
                PluginSettingsActionShortcutItem(
                    actionID: item.actionID,
                    title: item.name,
                    description: "Fallback",
                    bindingText: "",
                    canAssign: true,
                    canClear: false
                ),
            ]
        )

        let fallbackIndexed = plugin.actionShortcutItemsByActionID(fallback: fallbackContext)
        XCTAssertEqual(fallbackIndexed[item.actionID]?.bindingText, "")
        XCTAssertEqual(fallbackIndexed[item.actionID]?.canClear, false)

        var recordedActionID: String?
        var clearedActionID: String?
        plugin.inlineShortcutSettingsContextProvider = {
            PluginSettingsContext(
                pluginID: plugin.metadata.id,
                actionShortcutItems: [
                    PluginSettingsActionShortcutItem(
                        actionID: item.actionID,
                        title: item.name,
                        description: "Live",
                        bindingText: "⌘⇧N",
                        canAssign: true,
                        canClear: true
                    ),
                ],
                recordActionShortcut: { actionID, _ in
                    recordedActionID = actionID
                    return nil
                },
                clearActionShortcut: { actionID in
                    clearedActionID = actionID
                }
            )
        }

        let initialRevision = plugin.actionShortcutObserver.revision
        plugin.actionShortcutAssignmentsDidChange()
        XCTAssertEqual(plugin.actionShortcutObserver.revision, initialRevision &+ 1)

        let liveContext = plugin.resolvedActionShortcutContext(fallback: fallbackContext)
        let liveIndexed = plugin.actionShortcutItemsByActionID(fallback: fallbackContext)
        XCTAssertEqual(liveIndexed[item.actionID]?.bindingText, "⌘⇧N")
        XCTAssertEqual(liveIndexed[item.actionID]?.canClear, true)

        let binding = ShortcutBinding(keyCode: 45, modifiers: [.command, .shift])
        XCTAssertEqual(liveContext.recordActionShortcut(binding, for: item.actionID), .accepted)
        XCTAssertEqual(recordedActionID, item.actionID)
        liveContext.clearActionShortcut(for: item.actionID)
        XCTAssertEqual(clearedActionID, item.actionID)
    }

    func testSettingsIndexOrdersShortcutsIndexesFoldersAndFiltersWithCachedFoldedKeys() throws {
        let workFolder = AppleShortcutFolder(id: UUID(), name: "Work")
        let cafeFolder = AppleShortcutFolder(id: UUID(), name: "Café")
        let zID = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let aID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let cafeItem = AppleShortcutItem(
            id: zID,
            name: "Café Routine",
            folderIDs: [workFolder.id, cafeFolder.id]
        )
        let alphaItem = AppleShortcutItem(
            id: aID,
            name: "Alpha Deploy",
            folderIDs: [workFolder.id]
        )
        let discovery = AppleShortcutsDiscovery(
            shortcuts: [cafeItem, alphaItem],
            shortcutsByID: [cafeItem.id: cafeItem, alphaItem.id: alphaItem],
            folders: [workFolder, cafeFolder],
            folderMemberships: [
                workFolder.id: [cafeItem.id, alphaItem.id],
                cafeFolder.id: [cafeItem.id],
            ],
            failedFolderIDs: []
        )

        let index = AppleShortcutsSettingsIndex(discovery: discovery, locale: Locale(identifier: "en_US"))

        XCTAssertEqual(index.rows.map(\.id), [alphaItem.id, cafeItem.id])
        XCTAssertEqual(index.row(for: cafeItem.id)?.folderNames, ["Café", "Work"])
        XCTAssertEqual(index.visibleRows(source: .all, searchText: "  cafe  ").map(\.id), [cafeItem.id])
        XCTAssertEqual(index.visibleRows(source: .all, searchText: "work").map(\.id), [alphaItem.id, cafeItem.id])
        XCTAssertEqual(index.visibleRows(source: .folder(cafeFolder.id), searchText: "").map(\.id), [cafeItem.id])
        XCTAssertEqual(index.visibleRows(source: .folder(cafeFolder.id), searchText: "alpha").map(\.id), [])
        XCTAssertEqual(index.visibleRows(source: .all, searchText: "AAAA-BBBB").map(\.id), [alphaItem.id])
        XCTAssertEqual(index.visibleRows(source: .all, searchText: "   ").map(\.id), [alphaItem.id, cafeItem.id])
        XCTAssertEqual(index.visibleRows(source: .all, searchText: "\u{0301}").map(\.id), [])
        XCTAssertEqual(
            AppleShortcutsSettingsFiltering.visibleRows(
                from: index.rows,
                source: .folder(workFolder.id),
                searchText: "",
                folderIDsByShortcut: [:],
                locale: Locale(identifier: "en_US")
            ).map(\.id),
            []
        )
        XCTAssertEqual(
            AppleShortcutsSettingsFiltering.visibleRows(
                from: index.rows,
                source: .folder(workFolder.id),
                searchText: "alpha",
                folderIDsByShortcut: [:],
                locale: Locale(identifier: "en_US")
            ).map(\.id),
            []
        )
    }

    private func makePlugin(runner: AppleShortcutsRunnerStub) -> AppleShortcutsPlugin {
        AppleShortcutsPlugin(
            context: PluginRuntimeContext(
                pluginID: "apple-shortcuts",
                storage: AppleShortcutsTestStorage()
            ),
            runner: runner,
            visualMetadataLoader: AppleShortcutsVisualMetadataStub()
        )
    }
}
