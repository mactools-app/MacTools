import AppKit
import ApplicationServices
import XCTest
import MacToolsPluginKit
@testable import AutoInputPlugin

@MainActor
final class AutoInputStoreTests: XCTestCase {
    func testDefaultsAndPersistence() {
        let storage = AutoInputMemoryStorage()
        let store = AutoInputStore(storage: storage)
        XCTAssertTrue(store.isAutoSwitchEnabled)
        XCTAssertFalse(store.isInputHUDEnabled)
        XCTAssertFalse(store.reducesFrequentHUDPresentations)
        XCTAssertEqual(store.inputHUDReminderIntervalSeconds, 60)
        XCTAssertEqual(store.inputHUDAppSwitchReminderCount, 3)
        XCTAssertFalse(store.isInteractiveHUDEnabled)
        XCTAssertEqual(store.inputHUDSize, .standard)
        XCTAssertEqual(store.inputHUDPosition, .automatic)
        XCTAssertTrue(store.remembersLastInputSource)

        store.setAutoSwitchEnabled(false)
        store.setInputHUDEnabled(true)
        store.setReducesFrequentHUDPresentations(true)
        store.setInputHUDReminderIntervalSeconds(25)
        store.setInputHUDAppSwitchReminderCount(2)
        store.setInteractiveHUDEnabled(true)
        store.setInputHUDSize(.large)
        store.setInputHUDPosition(.atPointer)
        store.setRemembersLastInputSource(false)
        store.upsertRule(makeRule(bundleID: "com.example.editor", sourceID: "zh"))
        store.remember(inputSourceID: "en", for: "com.example.terminal")

        let reloaded = AutoInputStore(storage: storage)
        XCTAssertFalse(reloaded.isAutoSwitchEnabled)
        XCTAssertTrue(reloaded.isInputHUDEnabled)
        XCTAssertTrue(reloaded.reducesFrequentHUDPresentations)
        XCTAssertEqual(reloaded.inputHUDReminderIntervalSeconds, 25)
        XCTAssertEqual(reloaded.inputHUDAppSwitchReminderCount, 2)
        XCTAssertTrue(reloaded.isInteractiveHUDEnabled)
        XCTAssertEqual(reloaded.inputHUDSize, .large)
        XCTAssertEqual(reloaded.inputHUDPosition, .atPointer)
        XCTAssertFalse(reloaded.remembersLastInputSource)
        XCTAssertEqual(reloaded.rule(for: "com.example.editor")?.inputSourceID, "zh")
        XCTAssertEqual(reloaded.rememberedInputSourceID(for: "com.example.terminal"), "en")
    }

    func testUpsertKeepsOneRulePerBundleIdentifier() {
        let store = AutoInputStore(storage: AutoInputMemoryStorage())
        store.upsertRule(makeRule(bundleID: "com.example.app", sourceID: "en"))
        store.upsertRule(makeRule(bundleID: "com.example.app", sourceID: "zh"))

        XCTAssertEqual(store.rules.count, 1)
        XCTAssertEqual(store.rules[0].inputSourceID, "zh")
    }

    func testKeyboardModeDefaultsToSystemAndPersists() {
        let storage = AutoInputMemoryStorage()
        let store = AutoInputStore(storage: storage)
        store.upsertRule(makeRule(bundleID: "com.example.editor", sourceID: "en"))
        XCTAssertEqual(store.rule(for: "com.example.editor")?.keyboardMode, .system)
        XCTAssertFalse(store.hasKeyboardModeRules)

        store.updateRuleKeyboardMode(
            bundleIdentifier: "com.example.editor",
            keyboardMode: .standardFunctionKeys
        )

        XCTAssertTrue(store.hasKeyboardModeRules)
        let reloaded = AutoInputStore(storage: storage)
        XCTAssertEqual(
            reloaded.rule(for: "com.example.editor")?.keyboardMode,
            .standardFunctionKeys
        )
    }

    func testLegacyRulesWithoutKeyboardModeFollowSystem() {
        let storage = AutoInputMemoryStorage()
        let legacyRules = """
        [{"bundleIdentifier":"com.example.legacy","displayName":"Legacy","inputSourceID":"en"}]
        """
        storage.setRawValue(Data(legacyRules.utf8), forKey: "rules")

        let store = AutoInputStore(storage: storage)

        XCTAssertEqual(store.rules.count, 1)
        XCTAssertEqual(store.rule(for: "com.example.legacy")?.keyboardMode, .system)
    }

    func testRejectedWritesDoNotPublishBooleanOrRuleCandidates() {
        let storage = AutoInputMemoryStorage()
        storage.blockedSetKeys = [
            "isAutoSwitchEnabled",
            "isInputHUDEnabled",
            "reducesFrequentHUDPresentations",
            "inputHUDReminderIntervalSeconds",
            "inputHUDAppSwitchReminderCount",
            "isInteractiveHUDEnabled",
            "inputHUDSize",
            "inputHUDPosition",
            "rules",
        ]
        let store = AutoInputStore(storage: storage)

        XCTAssertEqual(store.setAutoSwitchEnabled(false), .rejected(rollbackSucceeded: true))
        XCTAssertEqual(store.setInputHUDEnabled(true), .rejected(rollbackSucceeded: true))
        XCTAssertEqual(
            store.setReducesFrequentHUDPresentations(true),
            .rejected(rollbackSucceeded: true)
        )
        XCTAssertEqual(
            store.setInputHUDReminderIntervalSeconds(25),
            .rejected(rollbackSucceeded: true)
        )
        XCTAssertEqual(
            store.setInputHUDAppSwitchReminderCount(2),
            .rejected(rollbackSucceeded: true)
        )
        XCTAssertEqual(store.setInteractiveHUDEnabled(true), .rejected(rollbackSucceeded: true))
        XCTAssertEqual(store.setInputHUDSize(.large), .rejected(rollbackSucceeded: true))
        XCTAssertEqual(store.setInputHUDPosition(.above), .rejected(rollbackSucceeded: true))
        XCTAssertTrue(store.isAutoSwitchEnabled)
        XCTAssertFalse(store.isInputHUDEnabled)
        XCTAssertFalse(store.reducesFrequentHUDPresentations)
        XCTAssertEqual(store.inputHUDReminderIntervalSeconds, 60)
        XCTAssertEqual(store.inputHUDAppSwitchReminderCount, 3)
        XCTAssertFalse(store.isInteractiveHUDEnabled)
        XCTAssertEqual(store.inputHUDSize, .standard)
        XCTAssertEqual(store.inputHUDPosition, .automatic)
        XCTAssertEqual(
            store.upsertRule(makeRule(bundleID: "com.example.app", sourceID: "en")),
            .rejected(rollbackSucceeded: true)
        )
        XCTAssertTrue(store.rules.isEmpty)

        let reloaded = AutoInputStore(storage: storage)
        XCTAssertTrue(reloaded.isAutoSwitchEnabled)
        XCTAssertFalse(reloaded.isInputHUDEnabled)
        XCTAssertFalse(reloaded.reducesFrequentHUDPresentations)
        XCTAssertEqual(reloaded.inputHUDReminderIntervalSeconds, 60)
        XCTAssertEqual(reloaded.inputHUDAppSwitchReminderCount, 3)
        XCTAssertFalse(reloaded.isInteractiveHUDEnabled)
        XCTAssertEqual(reloaded.inputHUDSize, .standard)
        XCTAssertEqual(reloaded.inputHUDPosition, .automatic)
        XCTAssertTrue(reloaded.rules.isEmpty)
    }

    func testRuleLookupIndexAndKeyboardModeCountStayConsistentAcrossMutations() {
        let storage = AutoInputMemoryStorage()
        let store = AutoInputStore(storage: storage)

        store.upsertRule(AutoInputRule(
            bundleIdentifier: "com.example.zeta",
            displayName: "Zeta",
            bundleURL: nil,
            inputSourceID: "en",
            keyboardMode: .system
        ))
        store.upsertRule(AutoInputRule(
            bundleIdentifier: "com.example.alpha",
            displayName: "Alpha",
            bundleURL: nil,
            inputSourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))
        store.upsertRule(AutoInputRule(
            bundleIdentifier: "com.example.mid",
            displayName: "Mid",
            bundleURL: nil,
            inputSourceID: "ja",
            keyboardMode: .mediaShortcuts
        ))

        XCTAssertEqual(store.rules.map(\.bundleIdentifier), [
            "com.example.alpha",
            "com.example.mid",
            "com.example.zeta",
        ])
        XCTAssertEqual(store.rule(for: "com.example.alpha")?.inputSourceID, "zh")
        XCTAssertEqual(store.rule(for: "com.example.mid")?.inputSourceID, "ja")
        XCTAssertEqual(store.rule(for: "com.example.zeta")?.inputSourceID, "en")
        XCTAssertNil(store.rule(for: "com.example.missing"))
        XCTAssertTrue(store.hasKeyboardModeRules)

        store.upsertRule(AutoInputRule(
            bundleIdentifier: "com.example.zeta",
            displayName: "AAA Zeta",
            bundleURL: nil,
            inputSourceID: "fr",
            keyboardMode: .system
        ))
        XCTAssertEqual(store.rules.map(\.bundleIdentifier), [
            "com.example.zeta",
            "com.example.alpha",
            "com.example.mid",
        ])
        XCTAssertEqual(store.rule(for: "com.example.zeta")?.inputSourceID, "fr")
        XCTAssertEqual(store.rule(for: "com.example.alpha")?.inputSourceID, "zh")
        XCTAssertEqual(store.rule(for: "com.example.mid")?.inputSourceID, "ja")

        store.updateRule(bundleIdentifier: "com.example.mid", inputSourceID: "ko")
        store.updateRule(bundleIdentifier: "com.example.missing", inputSourceID: "en")
        XCTAssertEqual(store.rule(for: "com.example.mid")?.inputSourceID, "ko")

        store.updateRuleKeyboardMode(bundleIdentifier: "com.example.alpha", keyboardMode: .mediaShortcuts)
        XCTAssertTrue(store.hasKeyboardModeRules)
        XCTAssertEqual(store.rule(for: "com.example.alpha")?.keyboardMode, .mediaShortcuts)

        store.updateRuleKeyboardMode(bundleIdentifier: "com.example.alpha", keyboardMode: .system)
        XCTAssertTrue(store.hasKeyboardModeRules)

        store.removeRule(bundleIdentifier: "com.example.missing")
        store.removeRule(bundleIdentifier: "com.example.zeta")
        XCTAssertNil(store.rule(for: "com.example.zeta"))
        XCTAssertEqual(store.rule(for: "com.example.alpha")?.inputSourceID, "zh")
        XCTAssertEqual(store.rule(for: "com.example.mid")?.inputSourceID, "ko")
        XCTAssertTrue(store.hasKeyboardModeRules)

        storage.blockedSetKeys = ["rules"]
        XCTAssertEqual(
            store.removeRule(bundleIdentifier: "com.example.mid"),
            .rejected(rollbackSucceeded: true)
        )
        XCTAssertEqual(
            store.updateRuleKeyboardMode(bundleIdentifier: "com.example.mid", keyboardMode: .system),
            .rejected(rollbackSucceeded: true)
        )
        XCTAssertEqual(store.rule(for: "com.example.mid")?.keyboardMode, .mediaShortcuts)
        XCTAssertTrue(store.hasKeyboardModeRules)

        storage.blockedSetKeys = []
        store.removeRule(bundleIdentifier: "com.example.mid")
        XCTAssertNil(store.rule(for: "com.example.mid"))
        XCTAssertEqual(store.rule(for: "com.example.alpha")?.inputSourceID, "zh")
        XCTAssertFalse(store.hasKeyboardModeRules)
    }

    func testRestorePortableBackupRebuildsRuleIndexAndPreservesBundleURL() throws {
        let storage = AutoInputMemoryStorage()
        let store = AutoInputStore(storage: storage)
        let editorURL = URL(fileURLWithPath: "/Applications/Editor.app")
        store.upsertRule(AutoInputRule(
            bundleIdentifier: "com.example.editor",
            displayName: "Editor",
            bundleURL: editorURL,
            inputSourceID: "en",
            keyboardMode: .standardFunctionKeys
        ))
        store.upsertRule(makeRule(bundleID: "com.example.removed", sourceID: "zh"))

        let incoming = AutoInputStore(storage: AutoInputMemoryStorage())
        incoming.upsertRule(AutoInputRule(
            bundleIdentifier: "com.example.editor",
            displayName: "Editor",
            bundleURL: nil,
            inputSourceID: "zh",
            keyboardMode: .system
        ))
        incoming.upsertRule(AutoInputRule(
            bundleIdentifier: "com.example.new",
            displayName: "New App",
            bundleURL: nil,
            inputSourceID: "en",
            keyboardMode: .mediaShortcuts
        ))

        let backup = try XCTUnwrap(incoming.portableBackup())
        XCTAssertTrue(store.restorePortableBackup(backup))
        XCTAssertNil(store.rule(for: "com.example.removed"))
        XCTAssertEqual(store.rule(for: "com.example.editor")?.inputSourceID, "zh")
        XCTAssertEqual(store.rule(for: "com.example.editor")?.bundleURL, editorURL)
        XCTAssertEqual(store.rule(for: "com.example.new")?.keyboardMode, .mediaShortcuts)
        XCTAssertTrue(store.hasKeyboardModeRules)
    }

}

@MainActor
final class AutoInputControllerTests: XCTestCase {
    func testFixedRuleTakesPriorityOverRememberedSource() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(bundleID: fixture.app.bundleIdentifier, sourceID: "zh"))
        fixture.store.remember(inputSourceID: "en", for: fixture.app.bundleIdentifier)

        fixture.controller.start()

        XCTAssertEqual(fixture.sources.selectedIDs, ["zh"])
        XCTAssertEqual(fixture.controller.target(for: fixture.app.bundleIdentifier)?.reason, .fixedRule)
    }

    func testRememberedSourceIsRestoredWithoutFixedRule() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.remember(inputSourceID: "zh", for: fixture.app.bundleIdentifier)

        fixture.controller.start()

        XCTAssertEqual(fixture.sources.selectedIDs, ["zh"])
        XCTAssertEqual(fixture.controller.target(for: fixture.app.bundleIdentifier)?.reason, .remembered)
    }

    func testUnavailableFixedRuleFallsBackToRememberedSource() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(bundleID: fixture.app.bundleIdentifier, sourceID: "missing"))
        fixture.store.remember(inputSourceID: "zh", for: fixture.app.bundleIdentifier)

        fixture.controller.start()

        XCTAssertEqual(fixture.sources.selectedIDs, ["zh"])
    }

    func testDisabledPluginDoesNotSwitchOrRemember() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(bundleID: fixture.app.bundleIdentifier, sourceID: "zh"))
        fixture.store.setAutoSwitchEnabled(false)

        fixture.controller.start()
        fixture.sources.currentSourceID = "zh"
        fixture.sources.emitChange()

        XCTAssertTrue(fixture.sources.selectedIDs.isEmpty)
        XCTAssertNil(fixture.store.rememberedInputSourceID(for: fixture.app.bundleIdentifier))
    }

    func testSourceChangeRemembersCurrentInputSourceForFrontmostApp() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.controller.start()

        fixture.sources.currentSourceID = "zh"
        fixture.sources.emitChange()

        XCTAssertEqual(fixture.store.rememberedInputSourceID(for: fixture.app.bundleIdentifier), "zh")
    }

    func testSelectionFailurePublishesError() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.sources.selectionError = AutoInputSourceError.selectionFailed(-1)
        fixture.store.upsertRule(makeRule(bundleID: fixture.app.bundleIdentifier, sourceID: "zh"))

        fixture.controller.start()

        XCTAssertEqual(fixture.controller.errorMessage, "无法切换输入法")
    }

    func testStopRemovesObservers() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.controller.start()
        fixture.controller.stop()

        XCTAssertEqual(fixture.sources.stopCount, 1)
        XCTAssertEqual(fixture.applications.stopCount, 1)
        XCTAssertEqual(fixture.focusObserver.stopCount, 0)
        XCTAssertGreaterThanOrEqual(fixture.hud.dismissCount, 1)
    }

    func testHUDStartsOnlyWhenEnabledAndAccessibilityIsGranted() {
        let fixture = makeFixture(currentSourceID: "en", accessibilityGranted: true)

        fixture.controller.start()
        XCTAssertEqual(fixture.focusObserver.startCount, 0)

        fixture.store.setInputHUDEnabled(true)
        fixture.controller.configurationDidChange()

        XCTAssertEqual(fixture.focusObserver.startCount, 1)
        fixture.focusObserver.focus(AutoInputEditableFocus(frame: CGRect(x: 100, y: 200, width: 300, height: 24)))
        XCTAssertEqual(fixture.hud.presentations.last?.sourceName, "ABC")
        XCTAssertEqual(
            fixture.hud.presentations.last?.configuration,
            AutoInputHUDConfiguration(size: .standard, position: .automatic)
        )
    }

    func testHUDPermissionDenialDoesNotDisableAutomaticSwitching() {
        let fixture = makeFixture(currentSourceID: "en", accessibilityGranted: false)
        fixture.store.upsertRule(makeRule(bundleID: fixture.app.bundleIdentifier, sourceID: "zh"))
        fixture.store.setInputHUDEnabled(true)

        fixture.controller.start()

        XCTAssertEqual(fixture.sources.selectedIDs, ["zh"])
        XCTAssertEqual(fixture.focusObserver.startCount, 0)
        XCTAssertFalse(fixture.controller.isAccessibilityGranted)
    }

    func testAccessibilityRevocationStopsHUDAndPreservesAutomaticSwitching() {
        let fixture = makeFixture(currentSourceID: "en", accessibilityGranted: true)
        fixture.store.setInputHUDEnabled(true)
        fixture.controller.start()
        fixture.focusObserver.focus(AutoInputEditableFocus(frame: CGRect(x: 100, y: 200, width: 300, height: 24)))

        fixture.accessibility.isTrusted = false
        fixture.focusObserver.invalidateAccessibility()

        XCTAssertFalse(fixture.controller.isAccessibilityGranted)
        XCTAssertEqual(fixture.focusObserver.stopCount, 1)
        XCTAssertGreaterThanOrEqual(fixture.hud.dismissCount, 1)
        XCTAssertEqual(fixture.applications.stopCount, 0)
    }

    func testHUDRestartsIfTrustReturnsBeforeInvalidationIsHandled() {
        let fixture = makeFixture(currentSourceID: "en", accessibilityGranted: true)
        fixture.store.setInputHUDEnabled(true)
        fixture.controller.start()

        fixture.focusObserver.invalidateAccessibility()

        XCTAssertTrue(fixture.controller.isAccessibilityGranted)
        XCTAssertEqual(fixture.focusObserver.startCount, 2)
        fixture.focusObserver.focus(AutoInputEditableFocus(frame: CGRect(x: 100, y: 200, width: 300, height: 24)))
        XCTAssertEqual(fixture.hud.presentations.last?.sourceName, "ABC")
    }

    func testKeyboardModeAppliesForRuleWhileAppIsFrontmost() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))

        fixture.controller.start()

        XCTAssertEqual(fixture.functionKeys.writes, [true])
        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
    }

    func testKeyboardModeAppliesWithoutAutomaticSwitching() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.setAutoSwitchEnabled(false)
        fixture.store.setInputHUDEnabled(false)
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))

        fixture.controller.start()

        XCTAssertEqual(fixture.functionKeys.writes, [true])
        XCTAssertTrue(fixture.sources.selectedIDs.isEmpty)
    }

    func testKeyboardModeRestoresForAppWithoutRule() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.functionKeys.changeSystemSetting(to: true)
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .mediaShortcuts
        ))

        fixture.controller.start()
        XCTAssertEqual(fixture.functionKeys.writes, [false])

        fixture.applications.activate(AutoInputApplication(
            bundleIdentifier: "com.example.other",
            displayName: "Other",
            bundleURL: nil,
            processIdentifier: 202
        ))

        XCTAssertEqual(fixture.functionKeys.writes, [false, true])
        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
    }

    func testStopRestoresKeyboardMode() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))
        fixture.controller.start()
        XCTAssertEqual(fixture.functionKeys.writes, [true])

        fixture.controller.stop()

        XCTAssertEqual(fixture.functionKeys.writes, [true, false])
        XCTAssertFalse(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
    }

    func testKeyboardModeRestoresTheLatestSystemSetting() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))
        let other = makeApplication(bundleIdentifier: "com.example.other", processIdentifier: 202)

        fixture.controller.start()
        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)

        fixture.applications.activate(other)
        XCTAssertFalse(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)

        // Change the system setting while no rule is active.
        fixture.functionKeys.changeSystemSetting(to: true)

        fixture.applications.activate(fixture.app)
        fixture.applications.activate(other)

        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        // Every transition re-asserts the mode, so the original value is written again even
        // though the live mode already matches it.
        XCTAssertEqual(fixture.functionKeys.writes, [true, false, true, true])
    }

    func testKeyboardModeKeepsTheOriginalValueAcrossRules() {
        let fixture = makeFixture(currentSourceID: "en")
        let other = makeApplication(bundleIdentifier: "com.example.other", processIdentifier: 202)
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))
        fixture.store.upsertRule(makeRule(
            bundleID: other.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .mediaShortcuts
        ))

        fixture.controller.start()
        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)

        fixture.applications.activate(other)
        XCTAssertFalse(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)

        fixture.applications.activate(fixture.app)
        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)

        fixture.controller.stop()

        XCTAssertFalse(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        XCTAssertEqual(fixture.functionKeys.writes, [true, false, true, false])
    }

    func testKeyboardModeApplyFailureIsRetried() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))
        fixture.functionKeys.writeResult = false

        fixture.controller.start()

        XCTAssertFalse(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        XCTAssertNotNil(fixture.controller.keyboardModeError)

        fixture.functionKeys.writeResult = true
        fixture.controller.refresh()

        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        XCTAssertNil(fixture.controller.keyboardModeError)
        XCTAssertEqual(fixture.functionKeys.writes, [true, true])
    }

    func testKeyboardModeRestoreFailureIsRetried() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.functionKeys.changeSystemSetting(to: true)
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .mediaShortcuts
        ))
        let other = makeApplication(bundleIdentifier: "com.example.other", processIdentifier: 202)

        fixture.controller.start()
        XCTAssertFalse(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)

        fixture.functionKeys.writeResult = false
        fixture.applications.activate(other)

        XCTAssertFalse(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        XCTAssertNotNil(fixture.controller.keyboardModeError)

        fixture.functionKeys.writeResult = true
        fixture.controller.refresh()

        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        XCTAssertNil(fixture.controller.keyboardModeError)
        XCTAssertEqual(fixture.functionKeys.writes, [false, true, true])
    }

    func testRestoreDefersInputAndFunctionKeyChangesUntilRealApplicationActivation() throws {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.controller.start()
        defer { fixture.controller.stop() }
        let incoming = AutoInputStore(storage: AutoInputMemoryStorage())
        incoming.upsertRule(makeRule(bundleID: fixture.app.bundleIdentifier, sourceID: "zh", keyboardMode: .standardFunctionKeys))
        XCTAssertTrue(fixture.store.restorePortableBackup(try XCTUnwrap(incoming.portableBackup())))
        fixture.controller.configurationDidRestore()
        fixture.controller.refresh()
        fixture.focusObserver.refreshFocusedElement()
        XCTAssertTrue(fixture.sources.selectedIDs.isEmpty)
        XCTAssertTrue(fixture.functionKeys.writes.isEmpty)
        fixture.applications.activate(fixture.app)
        XCTAssertEqual(fixture.sources.selectedIDs, ["zh"])
        XCTAssertEqual(fixture.functionKeys.writes, [true])
    }

    func testKeyboardModeRestoresWhenThePreferenceDriftsFromTheLiveMode() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))
        let other = makeApplication(bundleIdentifier: "com.example.other", processIdentifier: 202)

        fixture.controller.start()
        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)

        // The stored preference reports the original value again while the top row still
        // uses F1–F12, which is what leaves the shortcut mode stuck in the old design.
        fixture.functionKeys.preferenceIsStandardFunctionKeysEnabled = false

        fixture.applications.activate(other)

        XCTAssertFalse(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        XCTAssertEqual(fixture.functionKeys.writes, [true, false])
    }

    func testKeyboardModeReassertsTheModeWhenTheLiveValueDrifts() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))

        fixture.controller.start()
        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)

        // Something outside the plugin dropped the live mode while the rule still applies.
        fixture.functionKeys.liveIsStandardFunctionKeysEnabled = false
        fixture.applications.activate(fixture.app)

        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        XCTAssertEqual(fixture.functionKeys.writes, [true, true])
    }

    func testKeyboardModeReappliesAfterWake() {
        let fixture = makeFixture(currentSourceID: "en")
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))

        fixture.controller.start()
        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)

        fixture.functionKeys.liveIsStandardFunctionKeysEnabled = false
        fixture.applications.resume()

        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        XCTAssertEqual(fixture.functionKeys.writes, [true, true])
    }

    func testKeyboardModeRetriesAFailedChange() async throws {
        let fixture = makeFixture(
            currentSourceID: "en",
            keyboardModeRetryDelays: [.milliseconds(10)]
        )
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))
        fixture.functionKeys.writeResult = false

        fixture.controller.start()
        XCTAssertNotNil(fixture.controller.keyboardModeError)

        fixture.functionKeys.writeResult = true
        var attempts = 0
        while !fixture.functionKeys.liveIsStandardFunctionKeysEnabled, attempts < 100 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(fixture.functionKeys.liveIsStandardFunctionKeysEnabled)
        XCTAssertNil(fixture.controller.keyboardModeError)
    }

    func testKeyboardModeRetryStaysBoundedWhenAnAppSwitchCancelsAPendingRetry() async throws {
        let fixture = makeFixture(
            currentSourceID: "en",
            keyboardModeRetryDelays: [.milliseconds(30)]
        )
        fixture.store.upsertRule(makeRule(
            bundleID: fixture.app.bundleIdentifier,
            sourceID: "zh",
            keyboardMode: .standardFunctionKeys
        ))
        fixture.functionKeys.writeResult = false

        fixture.controller.start()

        // The writer keeps failing, so the switch cancels the still-pending first chain and
        // starts a new one. The cancelled chain must not clear the new chain's handle:
        // otherwise the next failure would spawn yet another chain and keep retrying.
        fixture.applications.activate(fixture.app)
        var attempts = 0
        while fixture.functionKeys.writes.count < 3, attempts < 100 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(10))
        }
        // Leave enough time for a wrongly spawned replacement chain to write again.
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(fixture.functionKeys.writes.count, 3)
        XCTAssertNotNil(fixture.controller.keyboardModeError)
    }

    func testSourceLookupIndexTracksDynamicSourceUpdatesAndSingleCurrentSourceReadPerSwitch() {
        let fixture = makeFixture(currentSourceID: "en")
        let appB = makeApplication(bundleIdentifier: "com.example.notes", processIdentifier: 202)
        fixture.store.upsertRule(makeRule(bundleID: fixture.app.bundleIdentifier, sourceID: "zh"))
        fixture.store.remember(inputSourceID: "ja", for: appB.bundleIdentifier)

        fixture.controller.start()
        XCTAssertEqual(fixture.controller.target(for: fixture.app.bundleIdentifier), AutoInputTarget(
            source: AutoInputSource(id: "zh", name: "中文"),
            reason: .fixedRule
        ))
        XCTAssertNil(fixture.controller.target(for: appB.bundleIdentifier))

        fixture.sources.sources = [
            AutoInputSource(id: "en", name: "ABC"),
            AutoInputSource(id: "zh", name: "Pinyin"),
            AutoInputSource(id: "ja", name: "Japanese"),
        ]
        fixture.sources.emitChange()

        XCTAssertEqual(fixture.controller.target(for: fixture.app.bundleIdentifier), AutoInputTarget(
            source: AutoInputSource(id: "zh", name: "Pinyin"),
            reason: .fixedRule
        ))
        XCTAssertEqual(fixture.controller.target(for: appB.bundleIdentifier), AutoInputTarget(
            source: AutoInputSource(id: "ja", name: "Japanese"),
            reason: .remembered
        ))

        fixture.sources.currentSourceReadCount = 0
        fixture.applications.activate(appB)
        XCTAssertEqual(fixture.sources.selectedIDs.last, "ja")
        XCTAssertEqual(fixture.sources.currentSourceReadCount, 1)

        fixture.sources.sources = [
            AutoInputSource(id: "en", name: "ABC"),
            AutoInputSource(id: "zh", name: "Pinyin"),
        ]
        fixture.sources.emitChange()
        XCTAssertNil(fixture.controller.target(for: appB.bundleIdentifier))
    }

    func testHUDEnablementAfterAppSwitchesWithHUDDisabled() {
        let fixture = makeFixture(currentSourceID: "en", accessibilityGranted: true)
        let appB = makeApplication(bundleIdentifier: "com.example.notes", processIdentifier: 202)
        fixture.store.upsertRule(makeRule(bundleID: fixture.app.bundleIdentifier, sourceID: "zh"))
        fixture.store.upsertRule(makeRule(bundleID: appB.bundleIdentifier, sourceID: "en"))

        fixture.controller.start()
        fixture.applications.activate(appB)
        fixture.applications.activate(fixture.app)
        XCTAssertEqual(fixture.sources.selectedIDs, ["zh", "en", "zh"])
        XCTAssertTrue(fixture.hud.presentations.isEmpty)

        fixture.store.setInputHUDEnabled(true)
        fixture.controller.configurationDidChange()
        fixture.focusObserver.focus(AutoInputEditableFocus(
            frame: CGRect(x: 100, y: 200, width: 300, height: 24),
            applicationProcessIdentifier: fixture.app.processIdentifier,
            applicationBundleIdentifier: fixture.app.bundleIdentifier
        ))
        XCTAssertEqual(fixture.hud.presentations.last?.sourceName, "中文")
    }

    private func makeFixture(
        currentSourceID: String,
        accessibilityGranted: Bool = false,
        application: AutoInputApplication? = nil,
        hudLabelResolver: InputSourceHUDLabelResolving = StandardInputSourceHUDLabelResolver(),
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        keyboardModeRetryDelays: [Duration] = []
    ) -> AutoInputFixture {
        let storage = AutoInputMemoryStorage()
        let store = AutoInputStore(storage: storage)
        let sources = FakeAutoInputSourceController(
            sources: [
                AutoInputSource(id: "en", name: "ABC"),
                AutoInputSource(id: "zh", name: "中文")
            ],
            currentSourceID: currentSourceID
        )
        let app = application ?? AutoInputApplication(
            bundleIdentifier: "com.example.editor",
            displayName: "Editor",
            bundleURL: URL(fileURLWithPath: "/Applications/Editor.app"),
            processIdentifier: 101
        )
        let applications = FakeAutoInputApplicationMonitor(frontmostApplication: app)
        let focusObserver = FakeAutoInputFocusObserver()
        let hud = FakeInputSourceHUDPresenter()
        let accessibility = FakeAutoInputAccessibilityCheck(isTrusted: accessibilityGranted)
        let functionKeys = FakeAutoInputFunctionKeyController()
        let applicationNotificationCenter = NotificationCenter()
        let controller = AutoInputController(
            store: store,
            sourceController: sources,
            applicationMonitor: applications,
            focusObserver: focusObserver,
            hudPresenter: hud,
            hudLabelResolver: hudLabelResolver,
            accessibilityCheck: accessibility,
            functionKeyController: functionKeys,
            applicationNotificationCenter: applicationNotificationCenter,
            now: now,
            keyboardModeRetryDelays: keyboardModeRetryDelays
        )
        return AutoInputFixture(
            store: store,
            sources: sources,
            applications: applications,
            focusObserver: focusObserver,
            hud: hud,
            accessibility: accessibility,
            functionKeys: functionKeys,
            applicationNotificationCenter: applicationNotificationCenter,
            controller: controller,
            app: app
        )
    }
}

@MainActor
final class AutoInputPluginPanelTests: XCTestCase {

    func testCanonicalActionCanPauseAutoInput() async throws {
        let storage = AutoInputMemoryStorage()
        let plugin = AutoInputPlugin(
            context: PluginRuntimeContext(pluginID: "auto-input", storage: storage),
            sourceController: FakeAutoInputSourceController(sources: [], currentSourceID: nil),
            applicationMonitor: FakeAutoInputApplicationMonitor(frontmostApplication: nil),
            functionKeyController: FakeAutoInputFunctionKeyController()
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.last?.reference)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertFalse(plugin.rowState.isOn)
    }

    func testCanonicalMutationIsDeferredAndRejectedPersistenceReturnsFailure() async throws {
        let storage = AutoInputMemoryStorage()
        storage.blockedSetKeys = ["isAutoSwitchEnabled"]
        let sources = FakeAutoInputSourceController(sources: [], currentSourceID: nil)
        let plugin = AutoInputPlugin(
            context: PluginRuntimeContext(pluginID: "auto-input", storage: storage),
            sourceController: sources,
            applicationMonitor: FakeAutoInputApplicationMonitor(frontmostApplication: nil),
            functionKeyController: FakeAutoInputFunctionKeyController()
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.last?.reference)

        let handle = try plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        ))
        XCTAssertTrue(plugin.rowState.isOn)

        let result = await handle.result()

        guard case .failed = result else { return XCTFail("expected persistence failure") }
        XCTAssertTrue(plugin.rowState.isOn)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        XCTAssertTrue(sources.selectedIDs.isEmpty)
        XCTAssertTrue(AutoInputStore(storage: storage).isAutoSwitchEnabled)
    }

    func testCanonicalInputSourceSelectionWorksWhenAutomaticSwitchingAndHUDAreOff() async throws {
        let storage = AutoInputMemoryStorage()
        AutoInputStore(storage: storage).setAutoSwitchEnabled(false)
        let sources = FakeAutoInputSourceController(
            sources: [
                AutoInputSource(id: "en", name: "ABC"),
                AutoInputSource(id: "zh", name: "中文"),
            ],
            currentSourceID: "en"
        )
        let applications = FakeAutoInputApplicationMonitor(frontmostApplication: nil)
        let plugin = AutoInputPlugin(
            context: PluginRuntimeContext(pluginID: "auto-input", storage: storage),
            sourceController: sources,
            applicationMonitor: applications,
            functionKeyController: FakeAutoInputFunctionKeyController()
        )
        plugin.activate(context: PluginRuntimeContext(pluginID: "auto-input"))

        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first {
            $0.reference.parameters["inputSourceID"] == .string("zh")
        }?.reference)
        let result = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(sources.selectedIDs, ["zh"])
        XCTAssertEqual(sources.startCount, 1)
        XCTAssertEqual(applications.startCount, 0)
        XCTAssertEqual(plugin.permissionRequirements.map(\.id), ["accessibility"])
        XCTAssertEqual(
            plugin.actionCatalogEntries.first { $0.reference == reference }?.presentationState,
            .active
        )
    }

    func testRemovedInputSourceMakesStoredActionUnavailableAndFailsClearly() async throws {
        let sources = FakeAutoInputSourceController(
            sources: [AutoInputSource(id: "en", name: "ABC")],
            currentSourceID: nil
        )
        let plugin = AutoInputPlugin(
            context: PluginRuntimeContext(
                pluginID: "auto-input",
                storage: AutoInputMemoryStorage()
            ),
            sourceController: sources,
            applicationMonitor: FakeAutoInputApplicationMonitor(frontmostApplication: nil),
            functionKeyController: FakeAutoInputFunctionKeyController()
        )
        plugin.activate(context: PluginRuntimeContext(pluginID: "auto-input"))
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first {
            $0.reference.key.actionID == "select-input-source"
        }?.reference)

        sources.sources = []
        sources.emitChange()

        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
        let result = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()
        guard case let .failed(message) = result else {
            return XCTFail("expected unavailable input source failure")
        }
        XCTAssertEqual(message, "输入法已停用或不可用。")
        XCTAssertTrue(sources.selectedIDs.isEmpty)
    }

}

private func makeRule(
    bundleID: String,
    sourceID: String,
    keyboardMode: AutoInputKeyboardMode = .system
) -> AutoInputRule {
    AutoInputRule(
        bundleIdentifier: bundleID,
        displayName: bundleID,
        bundleURL: nil,
        inputSourceID: sourceID,
        keyboardMode: keyboardMode
    )
}

private func makeApplication(
    bundleIdentifier: String,
    processIdentifier: pid_t
) -> AutoInputApplication {
    AutoInputApplication(
        bundleIdentifier: bundleIdentifier,
        displayName: bundleIdentifier,
        bundleURL: nil,
        processIdentifier: processIdentifier
    )
}

@MainActor
private struct AutoInputFixture {
    let store: AutoInputStore
    let sources: FakeAutoInputSourceController
    let applications: FakeAutoInputApplicationMonitor
    let focusObserver: FakeAutoInputFocusObserver
    let hud: FakeInputSourceHUDPresenter
    let accessibility: FakeAutoInputAccessibilityCheck
    let functionKeys: FakeAutoInputFunctionKeyController
    let applicationNotificationCenter: NotificationCenter
    let controller: AutoInputController
    let app: AutoInputApplication
}

@MainActor
private final class FakeAutoInputSourceController: AutoInputSourceControlling {
    var onSourcesChanged: (() -> Void)?
    var sources: [AutoInputSource]
    private var storedCurrentSourceID: String?
    var currentSourceReadCount = 0
    var currentSourceID: String? {
        get {
            currentSourceReadCount += 1
            return storedCurrentSourceID
        }
        set {
            storedCurrentSourceID = newValue
        }
    }
    var selectedIDs: [String] = []
    var selectionAttemptIDs: [String] = []
    var startCount = 0
    var stopCount = 0
    var refreshCount = 0
    var selectionError: Error?

    init(sources: [AutoInputSource], currentSourceID: String?) {
        self.sources = sources
        self.storedCurrentSourceID = currentSourceID
    }

    func start() { startCount += 1 }
    func stop() { stopCount += 1 }
    func refresh() { refreshCount += 1 }

    func selectSource(id: String) throws {
        selectionAttemptIDs.append(id)
        if let selectionError { throw selectionError }
        selectedIDs.append(id)
        storedCurrentSourceID = id
    }

    func emitChange() {
        onSourcesChanged?()
    }
}

@MainActor
private final class FakeAutoInputApplicationMonitor: AutoInputApplicationMonitoring {
    var onApplicationActivated: ((AutoInputApplication) -> Void)?
    var onSystemDidResume: (() -> Void)?
    var frontmostApplication: AutoInputApplication?
    var stopCount = 0
    var startCount = 0

    init(frontmostApplication: AutoInputApplication?) {
        self.frontmostApplication = frontmostApplication
    }

    func start() { startCount += 1 }
    func stop() { stopCount += 1 }

    func activate(_ application: AutoInputApplication) {
        frontmostApplication = application
        onApplicationActivated?(application)
    }

    func resume() {
        onSystemDidResume?()
    }
}

@MainActor
private final class FakeAutoInputFocusObserver: AutoInputFocusObserving {
    var onEditableFocusChanged: ((AutoInputEditableFocus?) -> Void)?
    var onAccessibilityInvalidated: (() -> Void)?
    var startCount = 0
    var stopCount = 0
    var refreshCount = 0
    private(set) var currentFocus: AutoInputEditableFocus?

    func start() { startCount += 1 }

    func stop() {
        stopCount += 1
        currentFocus = nil
        onEditableFocusChanged?(nil)
    }

    func refreshFocusedElement() {
        refreshCount += 1
        onEditableFocusChanged?(currentFocus)
    }

    func focus(_ focus: AutoInputEditableFocus?) {
        currentFocus = focus
        onEditableFocusChanged?(focus)
    }

    func setCurrentFocusWithoutNotification(_ focus: AutoInputEditableFocus?) {
        currentFocus = focus
    }

    func invalidateAccessibility() {
        onAccessibilityInvalidated?()
    }
}

@MainActor
private final class FakeInputSourceHUDPresenter: InputSourceHUDPresenting {
    struct Presentation: Equatable {
        let sourceName: String
        let modeIndicator: String?
        let frame: CGRect
        let avoidanceFrame: CGRect
        let configuration: AutoInputHUDConfiguration
    }

    var presentations: [Presentation] = []
    var activationHandlers: [(() -> Void)?] = []
    var dismissCount = 0

    func show(
        label: InputSourceHUDLabel,
        near focusedFrame: CGRect,
        avoiding editableFrame: CGRect,
        configuration: AutoInputHUDConfiguration,
        presentationID _: AutoInputHUDPresentationID,
        onActivate: (() -> Void)?
    ) {
        presentations.append(Presentation(
            sourceName: label.title,
            modeIndicator: label.modeIndicator,
            frame: focusedFrame,
            avoidanceFrame: editableFrame,
            configuration: configuration
        ))
        activationHandlers.append(onActivate)
    }

    func activateLastPresentation() {
        activationHandlers.last.flatMap { $0 }?()
    }

    func dismiss() {
        dismissCount += 1
    }
}

@MainActor
private final class FakeAutoInputAccessibilityCheck: AutoInputAccessibilityChecking {
    var isTrusted: Bool
    var requestResult: Bool
    var requestCount = 0

    init(isTrusted: Bool) {
        self.isTrusted = isTrusted
        self.requestResult = isTrusted
    }

    func requestTrust(prompt: Bool) -> Bool {
        if prompt { requestCount += 1 }
        isTrusted = requestResult
        return isTrusted
    }
}

@MainActor
private final class FakeAutoInputFunctionKeyController: AutoInputFunctionKeyControlling {
    /// Mirrors the persisted preference the plugin reads to capture the value to restore.
    var preferenceIsStandardFunctionKeysEnabled: Bool
    /// Mirrors the live HID mode, which is what actually decides the top-row behavior.
    var liveIsStandardFunctionKeysEnabled: Bool
    var writes: [Bool] = []
    var writeResult = true

    init(isStandardFunctionKeysEnabled: Bool = false) {
        preferenceIsStandardFunctionKeysEnabled = isStandardFunctionKeysEnabled
        liveIsStandardFunctionKeysEnabled = isStandardFunctionKeysEnabled
    }

    var isStandardFunctionKeysEnabled: Bool {
        preferenceIsStandardFunctionKeysEnabled
    }

    /// Simulates the user changing the setting outside the plugin, for example in System Settings.
    func changeSystemSetting(to isEnabled: Bool) {
        preferenceIsStandardFunctionKeysEnabled = isEnabled
        liveIsStandardFunctionKeysEnabled = isEnabled
    }

    @discardableResult
    func setStandardFunctionKeysEnabled(_ isEnabled: Bool) -> Bool {
        writes.append(isEnabled)
        guard writeResult else { return false }
        preferenceIsStandardFunctionKeysEnabled = isEnabled
        liveIsStandardFunctionKeysEnabled = isEnabled
        return true
    }
}

@MainActor
private final class AutoInputMemoryStorage: PluginStorage {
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
