import XCTest
import MacToolsPluginKit
@testable import LaunchpadPlugin

@MainActor
final class LaunchpadPluginActionTests: XCTestCase {
    func testPublishesForegroundActionAndLegacyShortcutMigration() throws {
        let plugin = LaunchpadPlugin(
            context: PluginRuntimeContext(
                pluginID: "launchpad",
                storage: FakePluginStorage()
            )
        )
        plugin.shortcutBindingResolver = { shortcutID in
            guard shortcutID == "launchpad.toggle" else { return nil }
            return ShortcutBinding(keyCode: 40, modifiers: [.command, .option])
        }

        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), ["toggleLaunchpad"])
        XCTAssertEqual(plugin.actionCatalogEntries.map(\.title), ["打开启动台"])
        XCTAssertEqual(
            plugin.legacyActionShortcutAssignments.first?.legacyShortcutDefinitionID,
            "launchpad.toggle"
        )
        XCTAssertEqual(
            plugin.legacyActionShortcutAssignments.first?.reference,
            plugin.actionCatalogEntries.first?.reference
        )
    }

    func testSettingsSearchEntriesGateConditionalControlsOnVisibility() throws {
        let plugin = LaunchpadPlugin(
            context: PluginRuntimeContext(
                pluginID: "launchpad",
                storage: FakePluginStorage()
            )
        )
        var stateChangeCount = 0
        plugin.onStateChange = { stateChangeCount += 1 }

        XCTAssertEqual(
            plugin.settingsSearchEntries.map(\.id),
            [
                LaunchpadSettingsSearchEntryID.windowMode,
                LaunchpadSettingsSearchEntryID.hotCorner,
                LaunchpadSettingsSearchEntryID.showNames,
                LaunchpadSettingsSearchEntryID.iconSize,
                LaunchpadSettingsSearchEntryID.labelSize,
                LaunchpadSettingsSearchEntryID.labelWeight,
                LaunchpadSettingsSearchEntryID.labelColor,
                LaunchpadSettingsSearchEntryID.backgroundStyle,
                LaunchpadSettingsSearchEntryID.autoColumns,
            ]
        )

        plugin.preferences.windowMode = .compact
        XCTAssertEqual(stateChangeCount, 1)
        XCTAssertTrue(plugin.settingsSearchEntries.contains { $0.id == LaunchpadSettingsSearchEntryID.windowSize })
        let compactModeEntry = try XCTUnwrap(
            plugin.settingsSearchEntries.first { $0.id == LaunchpadSettingsSearchEntryID.windowMode }
        )
        XCTAssertEqual(
            compactModeEntry.description,
            LaunchpadPreferences.WindowMode.compact.description(localization: PluginLocalization(bundle: .main))
        )

        plugin.preferences.backgroundStyle = .custom
        XCTAssertEqual(stateChangeCount, 2)
        XCTAssertTrue(plugin.settingsSearchEntries.contains { $0.id == LaunchpadSettingsSearchEntryID.backgroundMaterial })
        XCTAssertTrue(plugin.settingsSearchEntries.contains { $0.id == LaunchpadSettingsSearchEntryID.backgroundDim })

        plugin.preferences.columns = 7
        XCTAssertEqual(stateChangeCount, 3)
        XCTAssertTrue(plugin.settingsSearchEntries.contains { $0.id == LaunchpadSettingsSearchEntryID.columns })

        plugin.preferences.columns = 8
        XCTAssertEqual(stateChangeCount, 3)

        plugin.layoutStore.materializeIfNeeded(from: [
            LaunchpadAppItem(
                id: "/Applications/Safari.app",
                name: "Safari",
                url: URL(fileURLWithPath: "/Applications/Safari.app")
            ),
        ])
        XCTAssertEqual(stateChangeCount, 4)
        XCTAssertTrue(plugin.settingsSearchEntries.contains { $0.id == LaunchpadSettingsSearchEntryID.customOrder })

        plugin.preferences.hide("/Applications/Safari.app")
        XCTAssertEqual(stateChangeCount, 5)
        let hiddenEntry = try XCTUnwrap(
            plugin.settingsSearchEntries.first { $0.id == LaunchpadSettingsSearchEntryID.hiddenApps }
        )
        XCTAssertTrue(hiddenEntry.keywords.contains("Safari"))

        XCTAssertEqual(
            plugin.settingsSearchEntries.map(\.id),
            [
                LaunchpadSettingsSearchEntryID.windowMode,
                LaunchpadSettingsSearchEntryID.hotCorner,
                LaunchpadSettingsSearchEntryID.windowSize,
                LaunchpadSettingsSearchEntryID.showNames,
                LaunchpadSettingsSearchEntryID.iconSize,
                LaunchpadSettingsSearchEntryID.labelSize,
                LaunchpadSettingsSearchEntryID.labelWeight,
                LaunchpadSettingsSearchEntryID.labelColor,
                LaunchpadSettingsSearchEntryID.backgroundStyle,
                LaunchpadSettingsSearchEntryID.backgroundMaterial,
                LaunchpadSettingsSearchEntryID.backgroundDim,
                LaunchpadSettingsSearchEntryID.autoColumns,
                LaunchpadSettingsSearchEntryID.columns,
                LaunchpadSettingsSearchEntryID.customOrder,
                LaunchpadSettingsSearchEntryID.hiddenApps,
            ]
        )

        plugin.preferences.windowMode = .fullscreen
        plugin.preferences.backgroundStyle = .deep
        plugin.preferences.columns = LaunchpadPreferences.autoColumns
        plugin.layoutStore.resetToAlphabetical()
        plugin.preferences.unhideAll()

        XCTAssertEqual(stateChangeCount, 10)
        XCTAssertFalse(plugin.settingsSearchEntries.contains {
            [
                LaunchpadSettingsSearchEntryID.windowSize,
                LaunchpadSettingsSearchEntryID.backgroundMaterial,
                LaunchpadSettingsSearchEntryID.backgroundDim,
                LaunchpadSettingsSearchEntryID.columns,
                LaunchpadSettingsSearchEntryID.customOrder,
                LaunchpadSettingsSearchEntryID.hiddenApps,
            ].contains($0.id)
        })
    }
}
