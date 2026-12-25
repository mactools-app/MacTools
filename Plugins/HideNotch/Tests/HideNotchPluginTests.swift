import XCTest
import MacToolsPluginKit
@testable import MacTools
@testable import HideNotchPlugin

@MainActor
final class HideNotchPluginTests: XCTestCase {
    func testPanelStateDisablesSwitchWhenNoSupportedDisplayExists() {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: false,
            supportedDisplayCount: 0,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: false,
            isProcessing: false,
            isAwaitingDisplay: false,
            errorMessage: nil
        )

        let plugin = HideNotchPlugin(controller: controller)
        let state = plugin.rowState

        XCTAssertEqual(state.subtitle, "未检测到刘海屏")
        XCTAssertFalse(state.isEnabled)
        XCTAssertFalse(state.isOn)
    }

    func testPanelStateShowsWaitingSubtitleWhenEnabledWithoutSupportedDisplay() {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: false,
            supportedDisplayCount: 0,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: true,
            isProcessing: false,
            isAwaitingDisplay: true,
            errorMessage: nil
        )

        let plugin = HideNotchPlugin(controller: controller)

        XCTAssertEqual(plugin.rowState.subtitle, "已开启")
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertFalse(plugin.rowState.isEnabled)
    }

    func testPanelStateShowsManagedDisplayCountWhenEnabled() {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: true,
            supportedDisplayCount: 2,
            managedDisplayCount: 2,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: true,
            isProcessing: false,
            isAwaitingDisplay: false,
            errorMessage: nil
        )

        let plugin = HideNotchPlugin(controller: controller)

        XCTAssertEqual(plugin.rowState.subtitle, "已开启")
        XCTAssertTrue(plugin.rowState.isOn)
    }

    func testToggleOnForwardsToController() async {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: true,
            supportedDisplayCount: 1,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: false,
            isProcessing: false,
            isAwaitingDisplay: false,
            errorMessage: nil
        )

        let plugin = HideNotchPlugin(controller: controller)
        plugin.handleAction(.setSwitch(true))
        for _ in 0 ..< 100 where controller.setEnabledCalls.isEmpty {
            await Task.yield()
        }

        XCTAssertEqual(controller.setEnabledCalls, [true])
        XCTAssertTrue(plugin.rowState.isOn)
    }

    func testPanelStateShowsEnabledSubtitleWhileProcessing() {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: true,
            supportedDisplayCount: 1,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: true,
            isProcessing: true,
            isAwaitingDisplay: false,
            errorMessage: nil
        )

        let plugin = HideNotchPlugin(controller: controller)

        XCTAssertEqual(plugin.rowState.subtitle, "已开启")
        XCTAssertFalse(plugin.rowState.isEnabled)
    }

    func testCanonicalActionUsesTheWallpaperController() async throws {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: true,
            supportedDisplayCount: 1,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: false,
            isProcessing: false,
            isAwaitingDisplay: false,
            errorMessage: nil
        )
        let plugin = HideNotchPlugin(controller: controller)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(controller.setEnabledCalls, [true])
        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["toggle", "set-enabled"])
    }

    func testCanonicalActionDefersMutationAndReportsSyncFailure() async throws {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: true,
            supportedDisplayCount: 1,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: false,
            isProcessing: false,
            isAwaitingDisplay: false,
            errorMessage: nil
        )
        controller.syncResult = .failed(message: "wallpaper sync failed")
        let plugin = HideNotchPlugin(controller: controller)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let handle = try plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        ))

        XCTAssertTrue(controller.setEnabledCalls.isEmpty)
        let result = await handle.result()
        XCTAssertEqual(result, .failed(message: "wallpaper sync failed"))
        XCTAssertEqual(controller.setEnabledCalls, [true])
    }

    func testControllerRollsBackDesiredStateWhenWallpaperSyncFails() async {
        let store = InMemoryHideNotchStateStore()
        let masks = StubHideNotchDesktopMaskManager()
        masks.synchronizeErrors = [StubHideNotchDesktopMaskWindowBuilderError.forcedFailure]
        let controller = HideNotchController(
            displayCatalog: StubHideNotchDisplayCatalog(records: [
                makeHideNotchDisplayRecord(id: 1, displayIdentifier: "built-in"),
            ]),
            maskManager: masks,
            stateStore: store,
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter()
        )

        let result = await controller.setEnabledAndWait(true)

        guard case .failed = result else {
            return XCTFail("Expected wallpaper sync failure, got \(result)")
        }
        XCTAssertFalse(store.desiredEnabled)
        XCTAssertFalse(controller.snapshot().isEnabled)
        XCTAssertGreaterThanOrEqual(masks.hideAllCallCount, 1)
    }

    func testCanonicalActionIsUnavailableWithoutANotchDisplay() throws {
        let plugin = HideNotchPlugin(controller: MockHideNotchWallpaperController())
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
    }

    func testCanonicalActionRejectsInvalidReferencesAndParameters() async throws {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: true,
            supportedDisplayCount: 1,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: false,
            isProcessing: false,
            isAwaitingDisplay: false,
            errorMessage: nil
        )
        let plugin = HideNotchPlugin(controller: controller)
        let toggleKey = ActionKey(providerID: plugin.metadata.id, actionID: "toggle")
        let setEnabledKey = ActionKey(providerID: plugin.metadata.id, actionID: "set-enabled")

        let invalidReferences: [ActionReference] = [
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "toggle")),
            ActionReference(key: toggleKey, schemaVersion: 2),
            ActionReference(key: toggleKey, schemaVersion: 0),
            ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "unknown")),
            ActionReference(
                key: toggleKey,
                parameters: try ActionParameterSet(["extra": .boolean(true)])
            ),
            ActionReference(key: setEnabledKey),
            ActionReference(
                key: setEnabledKey,
                parameters: try ActionParameterSet(["enabled": .string("true")])
            ),
            ActionReference(
                key: setEnabledKey,
                parameters: try ActionParameterSet([
                    "enabled": .boolean(true),
                    "extra": .string("unexpected"),
                ])
            ),
            ActionReference(
                key: setEnabledKey,
                schemaVersion: 2,
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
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

        XCTAssertTrue(controller.setEnabledCalls.isEmpty)
    }

    func testCanonicalActionAllowsDisablingButBlocksEnablingWhenAwaitingDisplay() async throws {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: false,
            supportedDisplayCount: 0,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: true,
            isProcessing: false,
            isAwaitingDisplay: true,
            errorMessage: nil
        )
        let plugin = HideNotchPlugin(controller: controller)
        let toggleRef = ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "toggle"))
        let enableRef = ActionReference(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(true)])
        )
        let disableRef = ActionReference(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "set-enabled"),
            parameters: try ActionParameterSet(["enabled": .boolean(false)])
        )

        XCTAssertEqual(plugin.actionAvailability(for: enableRef), .unavailable("未检测到刘海屏"))
        let enableResult = try await plugin.beginAction(
            ActionInvocation(reference: enableRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(enableResult, .failed(message: "未检测到刘海屏"))
        XCTAssertTrue(controller.setEnabledCalls.isEmpty)

        XCTAssertTrue(plugin.actionAvailability(for: disableRef).isAvailable)
        XCTAssertTrue(plugin.actionAvailability(for: toggleRef).isAvailable)
        let disableResult = try await plugin.beginAction(
            ActionInvocation(reference: disableRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(disableResult, .succeeded())
        XCTAssertEqual(controller.setEnabledCalls, [false])
    }

    func testCanonicalActionBlocksExecutionWhileProcessing() async throws {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: true,
            supportedDisplayCount: 1,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: false,
            isProcessing: true,
            isAwaitingDisplay: false,
            errorMessage: nil
        )
        let plugin = HideNotchPlugin(controller: controller)
        let toggleRef = ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "toggle"))

        XCTAssertEqual(plugin.actionAvailability(for: toggleRef), .unavailable("正在关闭"))
        let result = try await plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(result, .failed(message: "正在关闭"))
        XCTAssertTrue(controller.setEnabledCalls.isEmpty)
    }

    func testDeactivatedPluginBlocksDeferredAndDirectActions() async throws {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: true,
            supportedDisplayCount: 1,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: false,
            isProcessing: false,
            isAwaitingDisplay: false,
            errorMessage: nil
        )
        let plugin = HideNotchPlugin(controller: controller)
        let toggleRef = ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "toggle"))

        let deferredHandle = try plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        )
        plugin.deactivate(reason: .disabled)

        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertEqual(
            plugin.actionAvailability(for: toggleRef),
            .unavailable(PluginKitLocalization.actionUnavailable)
        )
        let deferredResult = await deferredHandle.result()
        XCTAssertEqual(deferredResult, .failed(message: PluginKitLocalization.actionUnavailable))

        let directResult = try await plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(directResult, .failed(message: PluginKitLocalization.actionUnavailable))

        plugin.handleAction(.setSwitch(true))
        await Task.yield()
        XCTAssertTrue(controller.setEnabledCalls.isEmpty)
    }

    func testReactivatingPluginRestoresCanonicalActions() async throws {
        let controller = MockHideNotchWallpaperController()
        controller.snapshotValue = HideNotchSnapshot(
            hasSupportedDisplay: true,
            supportedDisplayCount: 1,
            managedDisplayCount: 0,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: false,
            isProcessing: false,
            isAwaitingDisplay: false,
            errorMessage: nil
        )
        let plugin = HideNotchPlugin(controller: controller)
        let toggleRef = ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "toggle"))

        plugin.deactivate(reason: .disabled)
        plugin.activate(context: PluginRuntimeContext(pluginID: plugin.metadata.id))

        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertTrue(plugin.actionAvailability(for: toggleRef).isAvailable)
        let result = try await plugin.beginAction(
            ActionInvocation(reference: toggleRef, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(controller.setEnabledCalls, [true])
    }

    func testControllerRejectsEnablingWithoutSupportedDisplay() async {
        let store = InMemoryHideNotchStateStore()
        let masks = StubHideNotchDesktopMaskManager()
        let controller = HideNotchController(
            displayCatalog: StubHideNotchDisplayCatalog(records: []),
            maskManager: masks,
            stateStore: store,
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter()
        )

        let result = await controller.setEnabledAndWait(true)

        XCTAssertEqual(result, .failed(message: "未检测到刘海屏"))
        XCTAssertFalse(store.desiredEnabled)
        XCTAssertEqual(masks.synchronizeCallCount, 0)
    }

    func testControllerPersistsCombinedErrorWhenRollbackFails() async {
        let store = InMemoryHideNotchStateStore()
        store.desiredEnabled = true
        let masks = StubHideNotchDesktopMaskManager()
        masks.synchronizeErrors = [
            StubHideNotchDesktopMaskWindowBuilderError.forcedFailure,
            StubHideNotchDesktopMaskWindowBuilderError.forcedFailure,
        ]
        let controller = HideNotchController(
            displayCatalog: StubHideNotchDisplayCatalog(records: [
                makeHideNotchDisplayRecord(id: 1, displayIdentifier: "built-in"),
            ]),
            maskManager: masks,
            stateStore: store,
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter()
        )

        let result = await controller.setEnabledAndWait(true)

        guard case let .failed(combinedMessage) = result else {
            return XCTFail("Expected combined rollback failure, got \(result)")
        }
        XCTAssertTrue(combinedMessage.contains("forced failure"))
        XCTAssertEqual(controller.snapshot().errorMessage, combinedMessage)
    }

    func testControllerRollsBackDesiredStateAndMasksWhenCancelledMidSync() async {
        let store = InMemoryHideNotchStateStore()
        let masks = StubHideNotchDesktopMaskManager()
        let controller = HideNotchController(
            displayCatalog: StubHideNotchDisplayCatalog(records: [
                makeHideNotchDisplayRecord(id: 1, displayIdentifier: "built-in"),
            ]),
            maskManager: masks,
            stateStore: store,
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter()
        )

        var didCancel = false
        var taskRef: Task<HideNotchSyncResult, Never>?
        controller.onStateChange = {
            if !didCancel, controller.snapshot().isProcessing {
                didCancel = true
                taskRef?.cancel()
            }
        }
        let task = Task { @MainActor in
            await controller.setEnabledAndWait(true)
        }
        taskRef = task
        let result = await task.value

        XCTAssertTrue(didCancel)
        XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionUnavailable))
        XCTAssertFalse(store.desiredEnabled)
        XCTAssertTrue(masks.managedDisplayIdentifiers.isEmpty)
    }

    func testActionDefinitionsIncludeEnrichedSearchKeywords() throws {
        let plugin = HideNotchPlugin(controller: MockHideNotchWallpaperController())
        let byID = Dictionary(uniqueKeysWithValues: plugin.actionDefinitions.map { ($0.key.actionID, $0) })

        let toggle = try XCTUnwrap(byID["toggle"])
        XCTAssertTrue(toggle.keywords.contains("Hide Notch"))
        XCTAssertTrue(toggle.keywords.contains("Show Notch"))
        XCTAssertTrue(toggle.keywords.contains("notch"))
        XCTAssertTrue(toggle.keywords.contains("menu bar"))
        XCTAssertTrue(toggle.keywords.contains("刘海"))
        XCTAssertTrue(toggle.keywords.contains("toggle"))
        XCTAssertEqual(Set(toggle.keywords).count, toggle.keywords.count)

        let setEnabled = try XCTUnwrap(byID["set-enabled"])
        XCTAssertTrue(setEnabled.keywords.contains("Hide Notch"))
        XCTAssertTrue(setEnabled.keywords.contains("Show Notch"))
        XCTAssertTrue(setEnabled.keywords.contains("enable"))
        XCTAssertTrue(setEnabled.keywords.contains("disable"))
        XCTAssertEqual(Set(setEnabled.keywords).count, setEnabled.keywords.count)
    }
}
