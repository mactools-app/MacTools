import Carbon
import SwiftUI
import XCTest
@testable import MacToolsPluginKit
@testable import MacTools

@MainActor
final class MacToolsSearchActionShortcutsTests: XCTestCase {
    func testFormPluginActionShortcutSectionIsAutoIndexedWithMatchingTitlesAndBindings() async throws {
        let plugin = AutoIndexedActionShortcutTestPlugin(id: "auto-shortcut-form")
        let host = makePluginHostForTests(
            plugins: [plugin],
            loadDynamicPluginsOnInit: false,
            globalShortcutManager: GlobalShortcutManager(registrar: FakeCarbonHotKeyRegistrar())
        )
        let includedReference = ActionReference(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "toggle")
        )
        let binding = ShortcutBinding(
            keyCode: UInt16(kVK_ANSI_K),
            modifiers: [.command, .shift]
        )
        XCTAssertEqual(host.setActionShortcutBinding(binding, to: includedReference), .success)

        let index = try await MacToolsSearchIndexBuilder.build(pluginHost: host)
        let result = try XCTUnwrap(index.items.first {
            $0.id == "action-shortcuts.\(plugin.metadata.id)"
        })

        let expectedTarget = PluginSettingsSearchTarget(
            pluginID: plugin.metadata.id,
            entryID: PluginActionShortcutSettingsConfiguration.settingsSearchEntryID
        )
        XCTAssertEqual(result.kind, .setting)
        XCTAssertEqual(result.title, plugin.actionShortcutSettingsConfiguration.title)
        XCTAssertEqual(result.detail, plugin.actionShortcutSettingsConfiguration.description)
        XCTAssertEqual(result.systemImage, plugin.actionShortcutSettingsConfiguration.systemImage)
        XCTAssertEqual(
            result.action,
            .navigate(
                destination: .plugins(.configuration(plugin.metadata.id)),
                target: .plugin(expectedTarget)
            )
        )
        XCTAssertTrue(host.hasPluginSettingsSearchTarget(expectedTarget))
        XCTAssertTrue(
            result.keywords.contains(
                AppL10n.settings("plugins.configuration.section.shortcuts", defaultValue: "快捷键")
            )
        )
        XCTAssertTrue(result.keywords.contains("Toggle Feature"))
        XCTAssertTrue(result.keywords.contains(ShortcutFormatter.displayString(for: binding)))
        XCTAssertFalse(result.keywords.contains("Unlisted Action"))
    }

    func testPluginProvidedActionShortcutsSearchEntrySuppressesAutoIndexedDuplicate() async throws {
        let plugin = CustomProvidedActionShortcutTestPlugin(id: "custom-shortcut-form")
        let host = makePluginHostForTests(
            plugins: [plugin],
            loadDynamicPluginsOnInit: false,
            globalShortcutManager: GlobalShortcutManager(registrar: FakeCarbonHotKeyRegistrar())
        )
        let index = try await MacToolsSearchIndexBuilder.build(pluginHost: host)

        let matchingTargets = index.items.filter { result in
            guard case let .navigate(
                .plugins(.configuration(pluginID)),
                .plugin(target)
            ) = result.action else {
                return false
            }
            return pluginID == plugin.metadata.id
                && target.entryID == PluginActionShortcutSettingsConfiguration.settingsSearchEntryID
        }

        XCTAssertEqual(matchingTargets.count, 1)
        XCTAssertEqual(matchingTargets.first?.title, "Custom Action Shortcuts")
        XCTAssertFalse(index.items.contains { $0.id == "action-shortcuts.\(plugin.metadata.id)" })
        XCTAssertTrue(
            host.hasPluginSettingsSearchTarget(
                PluginSettingsSearchTarget(
                    pluginID: plugin.metadata.id,
                    entryID: PluginActionShortcutSettingsConfiguration.settingsSearchEntryID
                )
            )
        )
    }

    func testWorkspacePluginDoesNotAutoIndexFormActionShortcutSection() async throws {
        let plugin = WorkspaceActionShortcutTestPlugin(id: "workspace-shortcut")
        let host = makePluginHostForTests(
            plugins: [plugin],
            loadDynamicPluginsOnInit: false,
            globalShortcutManager: GlobalShortcutManager(registrar: FakeCarbonHotKeyRegistrar())
        )
        let index = try await MacToolsSearchIndexBuilder.build(pluginHost: host)

        XCTAssertFalse(index.items.contains { $0.id == "action-shortcuts.\(plugin.metadata.id)" })
        XCTAssertFalse(
            host.hasPluginSettingsSearchTarget(
                PluginSettingsSearchTarget(
                    pluginID: plugin.metadata.id,
                    entryID: PluginActionShortcutSettingsConfiguration.settingsSearchEntryID
                )
            )
        )
    }
}

@MainActor
private class AutoIndexedActionShortcutTestPlugin:
    MacToolsPlugin,
    PluginActionProviding,
    PluginActionShortcutSettingsProviding {
    let metadata: PluginMetadata
    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .button,
        menuActionBehavior: .dismissBeforeHandling
    )
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    init(id: String) {
        metadata = PluginMetadata(
            id: id,
            title: "Action Shortcut Plugin",
            iconName: "command",
            iconTint: .accentColor,
            order: 1,
            defaultDescription: "Test plugin for auto-indexed action shortcuts"
        )
    }

    var panelItems: [PluginPanelItem] {
        [
            .row(
                id: "control",
                initialPlacement: .featurePanel,
                descriptor: rowDescriptor,
                state: PluginPanelRowState(
                    subtitle: metadata.defaultDescription,
                    isOn: false,
                    isEnabled: true,
                    isAvailable: true,
                    detail: nil,
                    errorMessage: nil
                ),
                action: { [weak self] in self?.handleAction($0) }
            )
        ]
    }

    var settingsPage: PluginSettingsPage? {
        .form(
            description: metadata.defaultDescription,
            sections: [
                PluginSettingsSection(
                    id: "general",
                    title: "General",
                    rows: [
                        PluginSettingsRow(
                            id: "enabled",
                            title: "Enabled",
                            control: .toggle(isOn: true)
                        )
                    ]
                )
            ]
        )
    }

    var actionShortcutSettingsConfiguration: PluginActionShortcutSettingsConfiguration {
        PluginActionShortcutSettingsConfiguration(
            title: "Inline Shortcuts",
            description: "Assign a global shortcut for toggling.",
            systemImage: "keyboard",
            actionIDs: ["toggle"],
            placementAfterSectionID: "general"
        )
    }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: "toggle"),
                title: "Toggle Feature",
                description: "Toggle test feature.",
                keywords: ["toggle"],
                systemImage: "power",
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: "other"),
                title: "Unlisted Action",
                description: "Not shown in inline shortcuts.",
                keywords: ["other"],
                systemImage: "gear",
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .foregroundInteractive]
            ),
        ]
    }

    var actionCatalogEntries: [ActionCatalogEntry] {
        [
            ActionCatalogEntry(
                reference: ActionReference(key: ActionKey(providerID: metadata.id, actionID: "toggle")),
                title: "Toggle Feature"
            ),
            ActionCatalogEntry(
                reference: ActionReference(key: ActionKey(providerID: metadata.id, actionID: "other")),
                title: "Unlisted Action"
            ),
        ]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        .available
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        ActionExecutionHandle { .succeeded() }
    }

    func handleAction(_ action: PluginPanelAction) {}
}

@MainActor
private final class CustomProvidedActionShortcutTestPlugin:
    AutoIndexedActionShortcutTestPlugin,
    PluginSettingsSearchProviding {
    var settingsSearchEntries: [PluginSettingsSearchEntry] {
        [
            PluginSettingsSearchEntry(
                id: PluginActionShortcutSettingsConfiguration.settingsSearchEntryID,
                title: "Custom Action Shortcuts",
                description: "Plugin-owned search entry.",
                keywords: ["custom"],
                systemImage: "command"
            )
        ]
    }
}

@MainActor
private final class WorkspaceActionShortcutTestPlugin: AutoIndexedActionShortcutTestPlugin {
    override var settingsPage: PluginSettingsPage? {
        .workspace(description: metadata.defaultDescription) { _ in
            EmptyView()
        }
    }
}
