import AppKit
import CoreGraphics
import IOKit.hidsystem
import XCTest
import MacToolsPluginKit
@testable import PhysicalCleanModePlugin

@MainActor
final class PhysicalCleanModePluginTests: XCTestCase {
    func testEntryButtonsPreservePermissionGuardAndStayInactiveOnDenial() throws {
        let plugin = PhysicalCleanModePlugin(
            accessibilityReader: { false },
            accessibilityRequester: { _ in false }
        )
        var guidance: [String] = []
        plugin.requestPermissionGuidance = { guidance.append($0) }
        let rowItem = try XCTUnwrap(plugin.panelItems.first)
        guard case let .row(row) = rowItem.content else { return XCTFail("Expected row") }
        XCTAssertEqual(rowItem.id, "control")
        XCTAssertEqual(rowItem.initialPlacement, .featurePanel)
        XCTAssertEqual(row.descriptor.controlStyle, .button)
        XCTAssertEqual(row.descriptor.menuActionBehavior, .dismissBeforeHandling)
        XCTAssertEqual(row.descriptor.buttonTitle, "开启")
        row.action(.invokeAction(controlID: "execute"))

        let item = try XCTUnwrap(plugin.panelItems.last)
        guard case let .widget(widget) = item.content else { return XCTFail("Expected widget") }
        XCTAssertEqual(item.id, "quick-control")
        XCTAssertNil(item.initialPlacement)
        XCTAssertFalse(widget.state.isActive)
        XCTAssertEqual(guidance, ["accessibility"])
        XCTAssertEqual(widget.state.errorMessage, plugin.rowState.errorMessage)
    }

    func testEntryButtonRequiresAnEmergencyExitShortcut() throws {
        let plugin = PhysicalCleanModePlugin(
            accessibilityReader: { true },
            accessibilityRequester: { _ in XCTFail("Should not request granted permission"); return true }
        )
        plugin.handleAction(.invokeAction(controlID: "execute"))

        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        let item = try XCTUnwrap(plugin.panelItems.last)
        guard case let .widget(widget) = item.content else { return XCTFail("Expected widget") }
        XCTAssertFalse(widget.state.isActive)
        XCTAssertEqual(widget.state.errorMessage, plugin.rowState.errorMessage)
    }

    func testLegacySwitchAndUnknownActionsCannotEnterMode() {
        var permissionReads = 0
        let plugin = PhysicalCleanModePlugin(
            accessibilityReader: { permissionReads += 1; return false },
            accessibilityRequester: { _ in XCTFail("Unexpected permission request"); return false }
        )
        permissionReads = 0
        plugin.handleAction(.setSwitch(true))
        plugin.handleAction(.setSwitch(false))
        plugin.handleAction(.invokeAction(controlID: "unknown"))

        XCTAssertEqual(permissionReads, 0)
        XCTAssertFalse(plugin.rowState.isOn)
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testCanonicalEnterActionIsGuardedAndForegroundOnly() throws {
        let plugin = PhysicalCleanModePlugin(
            accessibilityReader: { false },
            accessibilityRequester: { _ in false }
        )
        let definition = try XCTUnwrap(plugin.actionDefinitions.first)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertEqual(definition.key.actionID, "enter")
        XCTAssertEqual(definition.risk, .confirmationRequired)
        XCTAssertEqual(definition.externalInvocationPolicy, .unavailable)
        XCTAssertEqual(definition.capabilities, [.foregroundInteractive])
        XCTAssertEqual(
            plugin.permissionRequirementIDs(for: definition.key),
            ["accessibility"]
        )
        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
    }

    func testCanonicalEnterActionRequiresAValidEmergencyExitShortcut() throws {
        let plugin = PhysicalCleanModePlugin(
            accessibilityReader: { true },
            accessibilityRequester: { _ in true }
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)

        plugin.shortcutBindingResolver = { id in
            guard id == "exit-physical-clean-mode" else { return nil }
            return ShortcutBinding(keyCode: 53, modifiers: [.control, .command])
        }

        XCTAssertTrue(plugin.actionAvailability(for: reference).isAvailable)
    }

    func testActionShortcutSettingsExposesCanonicalEnterActionAfterControlSection() throws {
        let plugin = PhysicalCleanModePlugin(
            accessibilityReader: { true },
            accessibilityRequester: { _ in true }
        )
        let actionDefinition = try XCTUnwrap(plugin.actionDefinitions.first)
        let shortcutConfig = plugin.actionShortcutSettingsConfiguration

        XCTAssertEqual(shortcutConfig.actionIDs, [actionDefinition.key.actionID])
        XCTAssertFalse(shortcutConfig.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertFalse(shortcutConfig.systemImage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertEqual(shortcutConfig.placementAfterSectionID, "control")

        let page = try XCTUnwrap(plugin.settingsPage)
        try PluginSettingsValidator.validate(page)
        guard case let .form(sections) = page.body else {
            return XCTFail("Expected declarative form settings page")
        }
        XCTAssertTrue(sections.contains { $0.id == shortcutConfig.placementAfterSectionID && $0.isVisible })

        let exitShortcut = try XCTUnwrap(plugin.shortcutDefinitions.first)
        XCTAssertEqual(exitShortcut.id, "exit-physical-clean-mode")
        XCTAssertTrue(exitShortcut.isRequired)
    }

    func testDeclarativeSettingsRowCarriesSearchKeywordsAndPreservesGuards() throws {
        let deniedPlugin = PhysicalCleanModePlugin(
            accessibilityReader: { false },
            accessibilityRequester: { _ in false }
        )
        var guidance: [String] = []
        deniedPlugin.requestPermissionGuidance = { guidance.append($0) }

        let initialPage = try XCTUnwrap(deniedPlugin.settingsPage)
        guard case let .form(sections) = initialPage.body,
              let section = sections.first,
              case let .rows(rows) = section.content,
              let enterRow = rows.first else {
            return XCTFail("Expected declarative control row")
        }

        XCTAssertEqual(enterRow.id, "enter")
        XCTAssertEqual(enterRow.systemImage, deniedPlugin.metadata.iconName)
        XCTAssertTrue(enterRow.isEnabled)
        guard case let .action(buttonTitle, _) = enterRow.control else {
            return XCTFail("Expected action control on enter row")
        }
        XCTAssertTrue(enterRow.keywords.contains(buttonTitle))
        XCTAssertTrue(enterRow.keywords.contains(deniedPlugin.metadata.defaultDescription))
        XCTAssertFalse(enterRow.keywords.contains(deniedPlugin.actionShortcutSettingsConfiguration.title))
        XCTAssertFalse(enterRow.keywords.contains(where: { $0 == deniedPlugin.shortcutDefinitions.first?.settingsGroupTitle }))

        deniedPlugin.handleSettingsAction(.invoke(controlID: "unknown"))
        XCTAssertTrue(guidance.isEmpty)
        XCTAssertNil(deniedPlugin.rowState.errorMessage)

        deniedPlugin.handleSettingsAction(.invoke(controlID: enterRow.id))
        XCTAssertEqual(guidance, ["accessibility"])
        XCTAssertFalse(deniedPlugin.rowState.isOn)
        XCTAssertNotNil(deniedPlugin.rowState.errorMessage)

        guard case let .form(updatedSections) = try XCTUnwrap(deniedPlugin.settingsPage).body,
              case let .rows(updatedRows) = updatedSections.first?.content,
              let updatedEnterRow = updatedRows.first else {
            return XCTFail("Expected updated declarative control row")
        }
        XCTAssertEqual(updatedEnterRow.error, deniedPlugin.rowState.errorMessage)

        let missingExitShortcutPlugin = PhysicalCleanModePlugin(
            accessibilityReader: { true },
            accessibilityRequester: { _ in XCTFail("Should not request granted permission"); return true }
        )
        missingExitShortcutPlugin.handleSettingsAction(.invoke(controlID: enterRow.id))
        XCTAssertFalse(missingExitShortcutPlugin.rowState.isOn)
        XCTAssertNotNil(missingExitShortcutPlugin.rowState.errorMessage)
    }

    func testSystemDefinedEventFilterSwallowsOnlyAllowlistedMediaKeys() throws {
        let systemDefinedBit = CGEventMask(1) << UInt64(PhysicalCleanModeSession.systemDefinedEventTypeRawValue)
        XCTAssertNotEqual(PhysicalCleanModeSession.interceptedEventMask & systemDefinedBit, 0)

        let swallowedKeys: [Int32] = [
            NX_KEYTYPE_SOUND_UP,
            NX_KEYTYPE_SOUND_DOWN,
            NX_KEYTYPE_MUTE,
            NX_KEYTYPE_BRIGHTNESS_UP,
            NX_KEYTYPE_BRIGHTNESS_DOWN,
            NX_KEYTYPE_PLAY,
            NX_KEYTYPE_NEXT,
            NX_KEYTYPE_PREVIOUS,
            NX_KEYTYPE_FAST,
            NX_KEYTYPE_REWIND,
            NX_KEYTYPE_ILLUMINATION_UP,
            NX_KEYTYPE_ILLUMINATION_DOWN,
            NX_KEYTYPE_ILLUMINATION_TOGGLE
        ]
        for keyCode in swallowedKeys {
            XCTAssertTrue(
                PhysicalCleanModeSession.shouldSwallowSystemDefinedEvent(
                    try makeAuxControlEvent(keyCode: keyCode, keyFlags: 0xA00)
                ),
                "Expected aux-control key \(keyCode) key-down to be swallowed"
            )
            XCTAssertTrue(
                PhysicalCleanModeSession.shouldSwallowSystemDefinedEvent(
                    try makeAuxControlEvent(keyCode: keyCode, keyFlags: 0xB00)
                ),
                "Expected aux-control key \(keyCode) key-up to be swallowed"
            )
        }

        let passthroughKeys: [Int32] = [
            NX_POWER_KEY,
            NX_KEYTYPE_EJECT,
            NX_KEYTYPE_CAPS_LOCK,
            NX_KEYTYPE_VIDMIRROR,
            NX_NOSPECIALKEY,
            99
        ]
        for keyCode in passthroughKeys {
            XCTAssertFalse(
                PhysicalCleanModeSession.shouldSwallowSystemDefinedEvent(
                    try makeAuxControlEvent(keyCode: keyCode)
                ),
                "Expected aux-control key \(keyCode) to pass through"
            )
        }

        XCTAssertFalse(
            PhysicalCleanModeSession.shouldSwallowSystemDefinedEvent(
                try makeAuxControlEvent(subtype: 0, keyCode: NX_KEYTYPE_PLAY)
            )
        )
        XCTAssertFalse(
            PhysicalCleanModeSession.shouldSwallowSystemDefinedEvent(
                try makeAuxControlEvent(subtype: 7, keyCode: NX_KEYTYPE_PLAY)
            )
        )
    }

    func testSystemDefinedEventFilterIgnoresNonSystemDefinedEvents() throws {
        let applicationDefined = try makeAuxControlEvent(
            type: .applicationDefined,
            keyCode: NX_KEYTYPE_PLAY
        )
        XCTAssertFalse(PhysicalCleanModeSession.shouldSwallowSystemDefinedEvent(applicationDefined))

        let keyDown = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "a",
                charactersIgnoringModifiers: "a",
                isARepeat: false,
                keyCode: 0
            )
        )
        XCTAssertFalse(PhysicalCleanModeSession.shouldSwallowSystemDefinedEvent(keyDown))
    }

    func testMakeEventTapPrefersHIDAndFallsBackToSession() {
        var hidFirstAttempts: [CGEventTapLocation] = []
        let hidTap = PhysicalCleanModeSession.makeEventTap { location -> String? in
            hidFirstAttempts.append(location)
            return location == .cghidEventTap ? "hid" : "session"
        }
        XCTAssertEqual(hidTap, "hid")
        XCTAssertEqual(hidFirstAttempts, [.cghidEventTap])

        var fallbackAttempts: [CGEventTapLocation] = []
        let sessionTap = PhysicalCleanModeSession.makeEventTap { location -> String? in
            fallbackAttempts.append(location)
            return location == .cgSessionEventTap ? "session" : nil
        }
        XCTAssertEqual(sessionTap, "session")
        XCTAssertEqual(fallbackAttempts, [.cghidEventTap, .cgSessionEventTap])

        var exhaustedAttempts: [CGEventTapLocation] = []
        let unavailableTap: String? = PhysicalCleanModeSession.makeEventTap { location in
            exhaustedAttempts.append(location)
            return nil
        }
        XCTAssertNil(unavailableTap)
        XCTAssertEqual(exhaustedAttempts, [.cghidEventTap, .cgSessionEventTap])
    }

    private func makeAuxControlEvent(
        type: NSEvent.EventType = .systemDefined,
        subtype: Int16 = PhysicalCleanModeSession.auxControlButtonsSubtype,
        keyCode: Int32,
        keyFlags: Int32 = 0xA00
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.otherEvent(
                with: type,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: subtype,
                data1: (Int(keyCode) << 16) | Int(keyFlags),
                data2: -1
            )
        )
    }
}
