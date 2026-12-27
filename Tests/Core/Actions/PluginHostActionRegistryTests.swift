import Carbon
import MacToolsPluginKit
@testable import SavedScriptsPlugin
import SwiftUI
import XCTest
@testable import MacTools

@MainActor
final class PluginHostActionRegistryTests: XCTestCase {

    func testSavedScriptSourceChangeDuringConfirmationIsRejectedBeforeExecution() async throws {
        let suiteName = "PluginHostActionRegistryTests.saved-scripts-revision.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let plugin = SavedScriptsPlugin(context: PluginRuntimeContext(
            pluginID: "saved-scripts",
            storage: UserDefaultsPluginStorage(
                pluginID: "saved-scripts",
                userDefaults: defaults
            )
        ))
        var script = try plugin.saveScript(SavedScript(
            name: "Mutable Script",
            kind: .zsh,
            source: "echo original"
        )).get()
        let host = makePluginHostForTests(plugins: [plugin])
        host.actionConfirmationService.setHandler { _ in
            script.source = "echo substituted"
            _ = plugin.saveScript(script)
            return true
        }

        let outcome = await host.actionExecutor.execute(ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: plugin.metadata.id, actionID: script.actionID)
            ),
            source: .actionGrid,
            mode: .foreground
        ))

        XCTAssertEqual(outcome, .rejected(.providerChanged))
        XCTAssertNil(plugin.executionStore.record(for: script.id))
    }

    func testHostPublishesNativeLegacyAndApplicationActionsThroughOneRegistry() async {
        let native = NativeActionTestPlugin()
        let legacy = LegacyActionTestPlugin()
        let host = makePluginHostForTests(plugins: [native, legacy])
        var presentationRequests: [AppPresentationRequest] = []
        host.appPresentationHandler = { presentationRequests.append($0) }

        let catalogKeys = Set(host.actionCatalogEntries.map(\.reference.key))
        XCTAssertTrue(host.actionRegistryIssues.isEmpty)
        XCTAssertTrue(catalogKeys.contains(native.definition.key))
        XCTAssertTrue(
            catalogKeys.contains(ActionKey(providerID: legacy.metadata.id, actionID: "sleep"))
        )
        XCTAssertTrue(
            catalogKeys.contains(
                ActionKey(
                    providerID: "mactools",
                    actionID: AppShortcutAction.openSettings.rawValue
                )
            )
        )

        let nativeOutcome = await host.actionExecutor.execute(
            ActionInvocation(
                reference: ActionReference(key: native.definition.key),
                source: .test,
                mode: .background
            )
        )
        XCTAssertEqual(nativeOutcome, .completed(.succeeded(message: "native")))
        XCTAssertEqual(native.beginCount, 1)

        let legacyReference = ActionReference(
            key: ActionKey(providerID: legacy.metadata.id, actionID: "sleep")
        )
        XCTAssertFalse(
            host.actionRegistry.definition(for: legacyReference.key)?
                .capabilities.contains(.background) ?? true
        )
        let backgroundLegacyOutcome = await host.actionExecutor.execute(
            ActionInvocation(
                reference: legacyReference,
                source: .test,
                mode: .background
            )
        )
        XCTAssertEqual(backgroundLegacyOutcome, .rejected(.backgroundExecutionUnsupported))
        XCTAssertTrue(legacy.performedCommandIDs.isEmpty)

        let legacyOutcome = await host.actionExecutor.execute(
            ActionInvocation(
                reference: legacyReference,
                source: .test,
                mode: .foreground
            )
        )
        XCTAssertEqual(legacyOutcome, .completed(.succeeded()))
        XCTAssertEqual(legacy.performedCommandIDs, ["sleep"])

        let appOutcome = await host.actionExecutor.execute(
            ActionInvocation(
                reference: ActionReference(
                    key: ActionKey(
                        providerID: "mactools",
                        actionID: AppShortcutAction.openSettings.rawValue
                    )
                ),
                source: .test,
                mode: .foreground
            )
        )
        XCTAssertEqual(appOutcome, .completed(.succeeded()))
        XCTAssertEqual(presentationRequests, [.settings(.settings)])
    }

    func testPluginStateChangeUnregistersShortcutWhenDynamicActionDisappears() async throws {
        let suiteName = "PluginHostActionRegistryTests.dynamic-removal.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let plugin = NativeActionTestPlugin()
        let dynamicDefinition = ActionDefinition(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "dynamic-source"),
            title: "Dynamic Source",
            description: "Switch to a dynamic source.",
            systemImage: "keyboard",
            capabilities: [.foregroundInteractive]
        )
        plugin.additionalDefinitions = [dynamicDefinition]
        let shortcutManager = GlobalShortcutManager(registrar: FakeCarbonHotKeyRegistrar())
        let host = makeIsolatedHost(
            plugin: plugin,
            defaults: defaults,
            shortcutManager: shortcutManager,
            pluginStateChangeRebuildDelay: .milliseconds(10)
        )
        let reference = ActionReference(key: dynamicDefinition.key)
        let binding = ShortcutBinding(
            keyCode: UInt16(kVK_ANSI_R),
            modifiers: [.command, .option]
        )

        XCTAssertEqual(host.setActionShortcutBinding(binding, to: reference), .success)
        XCTAssertEqual(registrations(for: reference, in: host, manager: shortcutManager).count, 1)

        plugin.additionalDefinitions = []
        plugin.onStateChange?()
        await host.waitForScheduledPluginStateRebuildForTests()

        XCTAssertTrue(registrations(for: reference, in: host, manager: shortcutManager).isEmpty)
        guard case .unavailable = host.actionShortcutCatalogItems.first(where: {
            $0.reference == reference
        })?.status else {
            return XCTFail("Expected the preserved shortcut assignment to become unavailable")
        }
    }

    func testPluginStateChangeRegistersPersistedShortcutWhenDynamicActionAppears() async throws {
        let suiteName = "PluginHostActionRegistryTests.dynamic-reappearance.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let plugin = NativeActionTestPlugin()
        let dynamicDefinition = ActionDefinition(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "dynamic-source"),
            title: "Dynamic Source",
            description: "Switch to a dynamic source.",
            systemImage: "keyboard",
            capabilities: [.foregroundInteractive]
        )
        let reference = ActionReference(key: dynamicDefinition.key)
        let binding = ShortcutBinding(
            keyCode: UInt16(kVK_ANSI_R),
            modifiers: [.command, .option]
        )
        XCTAssertEqual(
            ActionShortcutAssignmentStore(userDefaults: defaults).replaceAll([
                ActionShortcutAssignmentRecord(reference: reference, binding: binding),
            ]),
            .committed
        )
        let shortcutManager = GlobalShortcutManager(registrar: FakeCarbonHotKeyRegistrar())
        let host = makeIsolatedHost(
            plugin: plugin,
            defaults: defaults,
            shortcutManager: shortcutManager,
            pluginStateChangeRebuildDelay: .milliseconds(10)
        )

        XCTAssertTrue(registrations(for: reference, in: host, manager: shortcutManager).isEmpty)

        plugin.additionalDefinitions = [dynamicDefinition]
        plugin.onStateChange?()
        await host.waitForScheduledPluginStateRebuildForTests()

        XCTAssertEqual(registrations(for: reference, in: host, manager: shortcutManager).count, 1)
        XCTAssertEqual(
            host.actionShortcutCatalogItems.first(where: { $0.reference == reference })?.status,
            .assigned
        )
    }

    func testPluginStateChangeNotifiesActionShortcutConsumersWhenDynamicActionAppearsWithoutBindingChange() async throws {
        let suiteName = "PluginHostActionRegistryTests.dynamic-catalog-notify.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let plugin = NativeActionTestPlugin()
        let dynamicDefinition = ActionDefinition(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "dynamic-shortcut"),
            title: "Dynamic Shortcut",
            description: "Run a dynamically discovered shortcut.",
            systemImage: "sparkles",
            capabilities: [.foregroundInteractive]
        )
        let refreshedDefinition = ActionDefinition(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "refreshed-shortcut"),
            title: "Refreshed Shortcut",
            description: "Run a shortcut added during presentation refresh.",
            systemImage: "sparkles",
            capabilities: [.foregroundInteractive]
        )
        let host = makeIsolatedHost(
            plugin: plugin,
            defaults: defaults,
            shortcutManager: GlobalShortcutManager(registrar: FakeCarbonHotKeyRegistrar()),
            pluginStateChangeRebuildDelay: .milliseconds(10)
        )
        let contextProvider = try XCTUnwrap(plugin.inlineShortcutSettingsContextProvider)
        XCTAssertNil(
            contextProvider().actionShortcutItems.first { $0.actionID == dynamicDefinition.key.actionID }
        )

        let baselineCount = plugin.actionShortcutAssignmentChangeCount
        plugin.additionalDefinitions = [dynamicDefinition]
        plugin.onStateChange?()
        await host.waitForScheduledPluginStateRebuildForTests()

        XCTAssertEqual(plugin.actionShortcutAssignmentChangeCount, baselineCount + 1)
        let dynamicItem = try XCTUnwrap(
            contextProvider().actionShortcutItems.first { $0.actionID == dynamicDefinition.key.actionID }
        )
        XCTAssertEqual(dynamicItem.title, dynamicDefinition.title)
        XCTAssertTrue(dynamicItem.bindingText.isEmpty)
        XCTAssertTrue(dynamicItem.canAssign)
        XCTAssertFalse(dynamicItem.canClear)

        plugin.additionalDefinitions = [dynamicDefinition, refreshedDefinition]
        host.refreshActionPresentations(providerIDs: [plugin.metadata.id])

        XCTAssertEqual(plugin.actionShortcutAssignmentChangeCount, baselineCount + 2)
        let refreshedItem = try XCTUnwrap(
            contextProvider().actionShortcutItems.first { $0.actionID == refreshedDefinition.key.actionID }
        )
        XCTAssertEqual(refreshedItem.title, refreshedDefinition.title)
        XCTAssertTrue(refreshedItem.bindingText.isEmpty)
        XCTAssertTrue(refreshedItem.canAssign)
        XCTAssertFalse(refreshedItem.canClear)

        host.refreshActionPresentations(providerIDs: [plugin.metadata.id])
        XCTAssertEqual(plugin.actionShortcutAssignmentChangeCount, baselineCount + 2)
    }

    func testActionSafetyStateChangeRebuildsRegistrySynchronously() async {
        let plugin = SafetyStateActionTestPlugin()
        let host = makePluginHostForTests(plugins: [plugin])

        XCTAssertEqual(
            host.actionRegistry.definition(for: plugin.actionKey)?.risk,
            .safe
        )
        XCTAssertEqual(
            host.actionRegistry.definition(for: plugin.actionKey)?.externalInvocationPolicy,
            .confirmAlways
        )

        plugin.requiresConfirmation = true
        plugin.allowsRunLink = false
        plugin.onActionSafetyStateChange?()

        XCTAssertEqual(
            host.actionRegistry.definition(for: plugin.actionKey)?.risk,
            .confirmationRequired
        )
        XCTAssertEqual(
            host.actionRegistry.definition(for: plugin.actionKey)?.externalInvocationPolicy,
            .unavailable
        )

        let localOutcome = await host.actionExecutor.execute(
            ActionInvocation(
                reference: ActionReference(key: plugin.actionKey),
                source: .manual,
                mode: .background
            ),
            confirmationService: ActionExecutorConfirmationService { false }
        )
        XCTAssertEqual(localOutcome, .rejected(.confirmationDenied))
        let runLinkOutcome = await host.actionExecutor.execute(
            ActionInvocation(
                reference: ActionReference(key: plugin.actionKey),
                source: .runLink,
                mode: .background
            )
        )
        XCTAssertEqual(runLinkOutcome, .rejected(.externalInvocationUnavailable))
        XCTAssertEqual(plugin.beginCount, 0)
    }

    func testSearchRejectsPendingTitleChangeDuringConfirmation() async throws {
        let plugin = SafetyStateActionTestPlugin()
        plugin.requiresConfirmation = true
        plugin.catalogTitle = "Mute"
        let host = makePluginHostForTests(plugins: [plugin], pluginStateChangeRebuildDelay: .seconds(60))
        let reference = ActionReference(key: plugin.actionKey)
        let opening = MacToolsSearchIndexBuilder.openingSections(pluginHost: host, recentReferences: [reference])
        let displayed = try XCTUnwrap(opening.first?.results.first)
        let definition = try XCTUnwrap(host.actionRegistry.definition(for: plugin.actionKey))
        plugin.onStateChange?()
        XCTAssertTrue(MacToolsSearchIndexBuilder.isCurrentAction(displayed, pluginHost: host))

        let start = await host.actionExecutor.startSurfaceIndependentTrackingCompletion(
            ActionInvocation(reference: reference, source: .unifiedSearch, mode: .background),
            expectedDefinition: definition,
            confirmationService: ActionExecutorConfirmationService {
                // The toggle keeps the same reference and definition as its state changes.
                plugin.catalogTitle = "Unmute"
                plugin.onStateChange?()
                return true
            },
            admissionCheck: { MacToolsSearchIndexBuilder.isCurrentAction(displayed, pluginHost: host) }
        )

        XCTAssertEqual(start.outcome, .cancelled)
        XCTAssertEqual(plugin.beginCount, 0)
    }

    func testSearchUsesPublishedAvailabilityAndExecutionRechecksTheProvider() async throws {
        let plugin = NativeActionTestPlugin()
        plugin.availability = .unavailable("Waiting for device")
        let host = makePluginHostForTests(plugins: [plugin])
        let reference = ActionReference(key: plugin.definition.key)
        plugin.availability = .unavailable("目标已断开连接")

        let opening = MacToolsSearchIndexBuilder.openingSections(pluginHost: host, recentReferences: [reference])
        let recent = try XCTUnwrap(opening.first?.results.first)
        XCTAssertTrue(recent.detail.contains("Waiting for device"))
        let index = try await MacToolsSearchIndexBuilder.build(pluginHost: host)
        XCTAssertEqual(index.results(matching: "Waiting for device").first, recent)

        let outcome = await host.actionExecutor.execute(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )

        XCTAssertEqual(outcome, .rejected(.unavailable("目标已断开连接")))
        XCTAssertEqual(plugin.beginCount, 0)

        host.refreshActionAvailability(for: reference)
        let refreshed = try await MacToolsSearchIndexBuilder.build(pluginHost: host)
        XCTAssertEqual(refreshed.results(matching: "目标已断开连接").first?.action, .executeAction(reference))
        XCTAssertTrue(refreshed.results(matching: "Waiting for device").isEmpty)
        XCTAssertTrue(MacToolsSearchIndexBuilder.isCurrentAction(recent, pluginHost: host))
    }

    func testActionShortcutSuppressesRecursiveSyntheticRetrigger() async throws {
        let registrar = FakeCarbonHotKeyRegistrar()
        let shortcutManager = GlobalShortcutManager(registrar: registrar)
        let plugin = NativeActionTestPlugin()
        let host = makePluginHostForTests(
            plugins: [plugin],
            globalShortcutManager: shortcutManager
        )
        let reference = ActionReference(key: plugin.definition.key)
        let binding = ShortcutBinding(keyCode: 8, modifiers: [.command, .option])
        XCTAssertEqual(host.setActionShortcutBinding(binding, to: reference), .success)
        let shortcutID = try XCTUnwrap(
            shortcutManager.debugRegistrationsForTests.first(where: {
                $0.binding == binding
            })?.shortcutID
        )
        plugin.operation = { _ in
            shortcutManager.triggerForTests(shortcutID: shortcutID)
            await Task.yield()
            return .succeeded()
        }

        shortcutManager.triggerForTests(shortcutID: shortcutID)
        for _ in 0 ..< 20 where plugin.beginCount == 0 {
            await Task.yield()
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        XCTAssertEqual(plugin.beginCount, 1)
    }

    func testHostProjectsProviderOwnedActionPermissionRequirements() {
        let plugin = NativeActionTestPlugin()
        let host = makePluginHostForTests(plugins: [plugin])

        XCTAssertEqual(
            host.actionPermissionTitles(for: ActionReference(key: plugin.definition.key)),
            ["测试权限"]
        )
        XCTAssertEqual(
            host.actionShortcutCatalogItems.first(where: {
                $0.reference.key == plugin.definition.key
            })?.permissionSummary,
            FeatureL10n.format("所需权限：%@", "测试权限")
        )
    }

    func testActionBackedPluginShortcutMigratesIntoCentralEditorOnly() throws {
        let registrar = FakeCarbonHotKeyRegistrar()
        let shortcutManager = GlobalShortcutManager(registrar: registrar)
        let plugin = ActionBackedShortcutTestPlugin()
        let suiteName = "PluginHostActionRegistryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let legacyBinding = ShortcutBinding(
            keyCode: UInt16(kVK_ANSI_A),
            modifiers: [.command, .option]
        )
        let shortcutStore = ShortcutStore(userDefaults: defaults)
        shortcutStore.setCustomization(
            .custom(legacyBinding),
            for: ActionBackedShortcutTestPlugin.shortcutItemID
        )
        let host = PluginHost(
            plugins: [plugin],
            shortcutStore: shortcutStore,
            pluginOrderingStore: PluginOrderingStore(
                userDefaults: defaults
            ),
            preferencesBackupStore: PreferencesBackupStore(userDefaults: defaults),
            globalShortcutManager: shortcutManager
        )
        let reference = ActionReference(key: plugin.definition.key)

        XCTAssertEqual(
            host.shortcutAssignmentService.assignment(for: reference)?.binding,
            legacyBinding
        )
        XCTAssertEqual(
            shortcutStore.customization(for: ActionBackedShortcutTestPlugin.shortcutItemID),
            .cleared
        )
        XCTAssertEqual(
            host.shortcutAssignmentService.assignments.filter {
                $0.reference == reference
            }.count,
            1
        )
        XCTAssertFalse(host.shortcutItems.contains {
            $0.id == ActionBackedShortcutTestPlugin.shortcutItemID
        })
        XCTAssertEqual(
            host.actionShortcutSettingsItem(for: reference)?.bindingText,
            ShortcutFormatter.displayString(for: legacyBinding)
        )
        let initialRegistrations = registrations(
            for: reference,
            in: host,
            manager: shortcutManager
        )
        XCTAssertEqual(initialRegistrations.count, 1)
        XCTAssertTrue(initialRegistrations.first?.shortcutID.hasPrefix("action-shortcut.") ?? false)

        let centralEditorBinding = ShortcutBinding(
            keyCode: UInt16(kVK_ANSI_B),
            modifiers: [.command, .option]
        )
        XCTAssertEqual(
            host.setActionShortcutBinding(centralEditorBinding, to: reference),
            .success
        )
        XCTAssertEqual(
            host.shortcutAssignmentService.assignment(for: reference)?.binding,
            centralEditorBinding
        )
        XCTAssertEqual(
            host.actionShortcutSettingsItem(for: reference)?.bindingText,
            ShortcutFormatter.displayString(for: centralEditorBinding)
        )
        XCTAssertEqual(registrations(for: reference, in: host, manager: shortcutManager).count, 1)

        let replacementBinding = ShortcutBinding(
            keyCode: UInt16(kVK_ANSI_N),
            modifiers: [.command, .shift]
        )
        XCTAssertEqual(
            host.setActionShortcutBinding(replacementBinding, to: reference),
            .success
        )
        XCTAssertEqual(
            host.actionShortcutSettingsItem(for: reference)?.assignment.binding,
            replacementBinding
        )
        XCTAssertEqual(registrations(for: reference, in: host, manager: shortcutManager).count, 1)

        host.clearActionShortcut(for: reference)
        XCTAssertNil(host.actionShortcutSettingsItem(for: reference))

        XCTAssertEqual(
            host.setActionShortcutBinding(plugin.defaultBinding, to: reference),
            .success
        )
        XCTAssertEqual(
            host.shortcutAssignmentService.assignment(for: reference)?.binding,
            plugin.defaultBinding
        )
        XCTAssertEqual(registrations(for: reference, in: host, manager: shortcutManager).count, 1)
    }

    func testShortcutRunLinkWorkflowAndRuleSurviveIsolatedHostRelaunch() async throws {
        let suiteName = "PluginHostActionRegistryTests.integration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let firstPlugin = ParameterizedActionTestPlugin()
        let firstManager = GlobalShortcutManager(registrar: FakeCarbonHotKeyRegistrar())
        let firstHost = makeIsolatedHost(
            plugin: firstPlugin,
            defaults: defaults,
            shortcutManager: firstManager
        )
        let reference = try firstPlugin.reference(target: "display-1")
        let binding = ShortcutBinding(
            keyCode: UInt16(kVK_ANSI_3),
            modifiers: [.control, .command]
        )

        XCTAssertEqual(firstHost.setActionShortcutBinding(binding, to: reference), .success)
        let runLink = try firstHost.createActionRunLink(for: reference).get()
        let workflow = try XCTUnwrap(firstHost.automationController.createWorkflow())
        firstHost.automationController.addStep(workflowID: workflow.id, reference: reference)
        let rule = try XCTUnwrap(
            firstHost.automationController.createRule(workflowID: workflow.id)
        )

        let secondPlugin = ParameterizedActionTestPlugin()
        let secondManager = GlobalShortcutManager(registrar: FakeCarbonHotKeyRegistrar())
        let secondHost = makeIsolatedHost(
            plugin: secondPlugin,
            defaults: defaults,
            shortcutManager: secondManager
        )

        XCTAssertEqual(
            secondHost.shortcutAssignmentService.assignment(for: reference)?.binding,
            binding
        )
        XCTAssertEqual(
            secondHost.automationController.workflows.first(where: { $0.id == workflow.id })?.steps.map(\.reference),
            [reference]
        )
        XCTAssertEqual(
            secondHost.automationController.rules(workflowID: workflow.id).map(\.id),
            [rule.id]
        )
        guard case let .available(reloadedRunLink, presetID) = secondHost.actionRunLinkPresentation(
            for: reference
        ) else {
            return XCTFail("Expected the Run Link preset to survive relaunch")
        }
        XCTAssertEqual(reloadedRunLink, runLink)
        XCTAssertNotNil(presetID)

        let outcome = await secondHost.actionExecutor.execute(
            ActionInvocation(reference: reference, source: .test, mode: .foreground)
        )
        XCTAssertEqual(outcome, .completed(.succeeded()))
        XCTAssertEqual(secondPlugin.invocations.map(\.reference), [reference])
    }

    private func makeIsolatedHost(
        plugin: any MacToolsPlugin,
        defaults: UserDefaults,
        shortcutManager: GlobalShortcutManager,
        pluginStateChangeRebuildDelay: Duration = .milliseconds(80)
    ) -> PluginHost {
        PluginHost(
            plugins: [plugin],
            shortcutStore: ShortcutStore(userDefaults: defaults),
            pluginOrderingStore: PluginOrderingStore(userDefaults: defaults),
            preferencesBackupStore: PreferencesBackupStore(userDefaults: defaults),
            globalShortcutManager: shortcutManager,
            pluginStateChangeRebuildDelay: pluginStateChangeRebuildDelay,
            loadDynamicPluginsOnInit: false,
            actionURLScheme: "mactools-tests"
        )
    }

    private func registrations(
        for reference: ActionReference,
        in host: PluginHost,
        manager: GlobalShortcutManager
    ) -> [GlobalShortcutManager.Registration] {
        guard let binding = host.actionShortcutSettingsItem(for: reference)?.assignment.binding else {
            return []
        }
        return manager.debugRegistrationsForTests.filter {
            $0.binding == binding
        }
    }
}

@MainActor
private final class NativeActionTestPlugin:
    MacToolsPlugin,
    PluginActionProviding,
    PluginActionExposureProviding,
    PluginActionPermissionProviding,
    PluginRetiredActionShortcutProviding,
    PluginActionShortcutPresetApplying,
    PluginActionShortcutReplacementTransactionApplying,
    PluginInlineShortcutSettingsContextConsuming,
    PluginActionShortcutAssignmentChangeHandling,
    ActionSurfaceAssignmentSummarizing
{
    let metadata = PluginMetadata(
        id: "action-provider",
        title: "操作插件",
        iconName: "bolt",
        iconTint: .blue,
        order: 1,
        defaultDescription: "测试操作"
    )
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?
    var inlineShortcutSettingsContextProvider: (() -> PluginSettingsContext)?
    var availability: ActionAvailability = .available
    var appIntentExposurePolicy: ActionExposurePolicy = .automatic
    var beginCount = 0
    var summarizedReference: ActionReference?
    var permissionTitles = ["测试权限"]
    var additionalDefinitions: [ActionDefinition] = []
    var actionConcurrencyPolicy: ActionConcurrencyPolicy = .rejectWhileRunning
    var retiredActionShortcutIDs: Set<String> = []
    var previewActionShortcutPreset: ((
        Set<String>,
        [String: ShortcutBinding]
    ) -> PluginActionShortcutPresetPreview)?
    var applyActionShortcutPreset: ((Set<String>, [String: ShortcutBinding]) -> String?)?
    var currentActionShortcutBindings: ((Set<String>) -> [String: [ShortcutBinding]])?
    var performActionShortcutReplacementTransaction: ((
        Set<String>,
        [String: ShortcutBinding],
        () -> String?
    ) -> String?)?
    private(set) var actionShortcutAssignmentChangeCount = 0
    var operation: @MainActor @Sendable (ActionInvocation) async -> ActionExecutionResult = { _ in
        .succeeded(message: "native")
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        permissionTitles.enumerated().map { index, title in
            PluginPermissionRequirement(
                id: "test-permission-\(index)",
                kind: .accessibility,
                title: title,
                description: "测试操作所需权限"
            )
        }
    }

    var definition: ActionDefinition {
        ActionDefinition(
            key: ActionKey(providerID: "action-provider", actionID: "toggle"),
            title: "切换",
            description: "切换测试状态",
            systemImage: "bolt",
            externalInvocationPolicy: .allowed,
            capabilities: [.background, .foregroundInteractive],
            concurrencyPolicy: actionConcurrencyPolicy
        )
    }

    var actionDefinitions: [ActionDefinition] {
        [definition] + additionalDefinitions
    }

    func actionShortcutAssignmentsDidChange() {
        actionShortcutAssignmentChangeCount += 1
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        availability
    }

    func exposurePolicy(
        for reference: ActionReference,
        on surface: ActionExposureSurface
    ) -> ActionExposurePolicy {
        surface == .appIntents ? appIntentExposurePolicy : .automatic
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        beginCount += 1
        return ActionExecutionHandle {
            await self.operation(invocation)
        }
    }

    func actionSurfaceAssignmentSummary(
        for reference: ActionReference
    ) -> ActionSurfaceAssignmentSummary? {
        guard reference == summarizedReference else { return nil }
        return ActionSurfaceAssignmentSummary(
            surfaceID: metadata.id,
            surfaceTitle: metadata.title,
            systemImage: metadata.iconName,
            detail: "已分配"
        )
    }

    func permissionRequirementIDs(for actionKey: ActionKey) -> [String] {
        actionKey == definition.key
            ? permissionTitles.indices.map { "test-permission-\($0)" }
            : []
    }
}

@MainActor
private final class LegacyActionTestPlugin: MacToolsPlugin, PluginCommandProviding {
    let metadata = PluginMetadata(
        id: "legacy-provider",
        title: "旧操作插件",
        iconName: "moon",
        iconTint: .gray,
        order: 2,
        defaultDescription: "测试旧操作"
    )
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?
    var performedCommandIDs: [String] = []

    var commandDefinitions: [PluginCommandDefinition] {
        [
            PluginCommandDefinition(
                id: "sleep",
                title: "休眠",
                description: "立即休眠",
                systemImage: "moon"
            ),
        ]
    }

    func handleCommand(id: String) {
        performedCommandIDs.append(id)
    }
}

@MainActor
private final class ParameterizedActionTestPlugin: MacToolsPlugin, PluginActionProviding {
    let metadata = PluginMetadata(
        id: "parameterized-action-provider",
        title: "Parameterized Actions",
        iconName: "slider.horizontal.3",
        iconTint: .blue,
        order: 4,
        defaultDescription: "Integration test actions"
    )
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?
    private(set) var invocations: [ActionInvocation] = []
    var targets = ["display-1"]

    let definition = ActionDefinition(
        key: ActionKey(providerID: "parameterized-action-provider", actionID: "select"),
        title: "Select Target",
        description: "Select a deterministic test target.",
        systemImage: "scope",
        parameters: [
            ActionParameterDefinition(id: "target", title: "Target", kind: .string),
        ],
        externalInvocationPolicy: .allowed,
        capabilities: [.foregroundInteractive]
    )

    var actionDefinitions: [ActionDefinition] { [definition] }

    var actionCatalogEntries: [ActionCatalogEntry] {
        targets.map { target in
            ActionCatalogEntry(
                reference: try! reference(target: target),
                title: definition.title,
                subtitle: metadata.title
            )
        }
    }

    func reference(target: String) throws -> ActionReference {
        ActionReference(
            key: definition.key,
            parameters: try ActionParameterSet(["target": .string(target)])
        )
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        invocations.append(invocation)
        return ActionExecutionHandle { .succeeded() }
    }
}

@MainActor
private class ActionBackedShortcutTestPlugin:
    MacToolsPlugin,
    PluginActionProviding,
    PluginLegacyActionShortcutProviding
{
    static let shortcutItemID = "action-backed-shortcut.shortcut.toggle"

    let metadata = PluginMetadata(
        id: "action-backed-shortcut",
        title: "共享快捷键",
        iconName: "command",
        iconTint: .blue,
        order: 3,
        defaultDescription: "测试共享快捷键"
    )
    let defaultBinding = ShortcutBinding(
        keyCode: UInt16(kVK_ANSI_M),
        modifiers: [.command, .option]
    )
    let definition = ActionDefinition(
        key: ActionKey(providerID: "action-backed-shortcut", actionID: "toggle"),
        title: "切换",
        description: "切换测试状态",
        systemImage: "command",
        externalInvocationPolicy: .allowed,
        capabilities: [.foregroundInteractive]
    )
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    var shortcutDefinitions: [PluginShortcutDefinition] {
        [
            PluginShortcutDefinition(
                id: "toggle",
                title: "切换",
                description: "切换测试状态",
                actionID: definition.key.actionID,
                scope: .global,
                defaultBinding: defaultBinding,
                isRequired: false
            ),
        ]
    }

    var actionDefinitions: [ActionDefinition] { [definition] }

    var legacyActionShortcutAssignments: [LegacyActionShortcutAssignment] {
        guard let binding = shortcutBindingResolver?("toggle") else { return [] }
        return [
            LegacyActionShortcutAssignment(
                reference: ActionReference(key: definition.key),
                binding: binding,
                legacyShortcutDefinitionID: "toggle"
            ),
        ]
    }

    func legacyActionShortcutsDidMigrate() {}

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        ActionExecutionHandle { .succeeded() }
    }
}

@MainActor
private final class SafetyStateActionTestPlugin:
    MacToolsPlugin,
    PluginActionProviding,
    PluginActionSafetyStateChangeProviding
{
    let metadata = PluginMetadata(
        id: "safety-state-action-provider",
        title: "安全状态操作插件",
        iconName: "lock.shield",
        iconTint: .blue,
        order: 1,
        defaultDescription: "测试同步安全状态"
     )
    var onStateChange: (() -> Void)?
    var onActionSafetyStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?
    var requiresConfirmation = false
    var allowsRunLink = true
    var beginCount = 0
    var catalogTitle = "Run"

    var actionCatalogEntries: [ActionCatalogEntry] {
        [ActionCatalogEntry(reference: ActionReference(key: actionKey), title: catalogTitle)]
    }

    var actionKey: ActionKey {
        ActionKey(providerID: metadata.id, actionID: "run")
     }

    var actionDefinitions: [ActionDefinition] {
         [
            ActionDefinition(
                key: actionKey,
                title: "运行",
                description: "运行测试操作",
                systemImage: "lock.shield",
                risk: requiresConfirmation ? .confirmationRequired : .safe,
                confirmation: ActionConfirmation(
                    title: "运行？",
                    message: "运行测试操作。",
                    confirmButtonTitle: "运行"
                 ),
                externalInvocationPolicy: allowsRunLink ? .confirmAlways : .unavailable,
                capabilities: [.background]
             ),
         ]
     }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        beginCount += 1
        return ActionExecutionHandle { .succeeded() }
     }
}
