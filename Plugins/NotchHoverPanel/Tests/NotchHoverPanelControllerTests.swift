import AppKit
import MacToolsPluginKit
import XCTest
@testable import NotchHoverPanelPlugin

@MainActor
private final class NotchHoverMemoryStorage: PluginStorage {
    var values: [String: Any] = [:]

    func object(forKey key: String) -> Any? { values[key] }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func string(forKey key: String) -> String? { values[key] as? String }
    func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    func migrateValueIfNeeded(fromLegacyKey legacyKey: String, to key: String) {
        guard legacyKey != key, values[key] == nil, let value = values[legacyKey] else { return }
        values[key] = value
        values.removeValue(forKey: legacyKey)
    }
}

@MainActor
private final class TestState<Value> {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}

@MainActor
final class NotchHoverPanelControllerTests: XCTestCase {
    func testPanelStylePickerChangesPersistedStyle() throws {
        let storage = NotchHoverMemoryStorage()
        let controller = makeController(storage: storage)
        let plugin = NotchHoverPanelPlugin(controller: controller, supportsPanelStyleSelection: true)
        let row = try XCTUnwrap(panelStyleRow(in: plugin))
        guard case let .picker(selectionID, options, _) = row.control else {
            return XCTFail("Panel style should use a picker")
        }
        XCTAssertEqual(selectionID, "morph")
        XCTAssertEqual(options.map(\.id), ["morph", "classic"])

        plugin.handleSettingsAction(.setSelection(controlID: row.id, optionID: "classic"))
        XCTAssertEqual(controller.snapshot.panelStyle, .classic)
        XCTAssertEqual(makeController(storage: storage).snapshot.panelStyle, .classic)

        plugin.handleSettingsAction(.setSelection(controlID: row.id, optionID: "morph"))
        XCTAssertEqual(makeController(storage: storage).snapshot.panelStyle, .morph)
    }

    func testPanelStylePickerRequiresHostSupport() {
        let controller = makeController(storage: NotchHoverMemoryStorage())
        let plugin = NotchHoverPanelPlugin(controller: controller, supportsPanelStyleSelection: false)

        XCTAssertNil(panelStyleRow(in: plugin))
        plugin.handleSettingsAction(.setSelection(controlID: "panel-style", optionID: "classic"))
        XCTAssertEqual(controller.snapshot.panelStyle, .morph)
    }

    func testTriggerGeometrySettingsOnlyAppearForClassicStyle() {
        let controller = makeController(storage: NotchHoverMemoryStorage())
        let plugin = NotchHoverPanelPlugin(controller: controller, supportsPanelStyleSelection: true)

        XCTAssertNil(settingsRow(id: "trigger-width", in: plugin))
        XCTAssertNil(settingsRow(id: "enable-below-trigger", in: plugin))
        XCTAssertNil(settingsRow(id: "vertical-trigger-reach", in: plugin))

        plugin.handleSettingsAction(.setSelection(controlID: "panel-style", optionID: "classic"))

        XCTAssertNotNil(settingsRow(id: "trigger-width", in: plugin))
        XCTAssertNotNil(settingsRow(id: "enable-below-trigger", in: plugin))
        let reachRow = settingsRow(id: "vertical-trigger-reach", in: plugin)
        XCTAssertEqual(reachRow?.isEnabled, true)

        controller.setEnableBelowTrigger(false)
        XCTAssertEqual(
            settingsRow(id: "vertical-trigger-reach", in: plugin)?.isEnabled,
            false,
            "The lower reach follows the lower trigger switch."
        )

        plugin.handleSettingsAction(.setSelection(controlID: "panel-style", optionID: "morph"))
        XCTAssertNil(settingsRow(id: "trigger-width", in: plugin))
        XCTAssertNil(settingsRow(id: "enable-below-trigger", in: plugin))
        XCTAssertNil(settingsRow(id: "vertical-trigger-reach", in: plugin))
    }

    func testTriggerGeometrySettingsRemainVisibleWithoutPanelStyleSupport() {
        let plugin = NotchHoverPanelPlugin(
            controller: makeController(storage: NotchHoverMemoryStorage()),
            supportsPanelStyleSelection: false
        )

        XCTAssertNotNil(
            settingsRow(id: "trigger-width", in: plugin),
            "Hosts without the style picker only support the Classic presentation."
        )
        XCTAssertNotNil(settingsRow(id: "enable-below-trigger", in: plugin))
        XCTAssertNotNil(settingsRow(id: "vertical-trigger-reach", in: plugin))
    }

    func testDynamicIslandStyleIgnoresSavedTriggerGeometryUntilClassicIsSelected() {
        let mouse = TestState(NSPoint.zero)
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { mouse.value }
        )
        let plugin = NotchHoverPanelPlugin(
            controller: controller,
            supportsPanelStyleSelection: true
        )
        controller.setShowDelay(0)
        controller.setHideDelay(0.05)

        var isPanelVisible = false
        var presentations = 0
        controller.isPresentedMenuBarPanelVisible = { isPanelVisible }
        controller.requestMenuBarPanelPresentation = { _ in
            presentations += 1
            isPanelVisible = true
            return true
        }
        controller.requestMenuBarPanelDismissal = { _ in
            isPanelVisible = false
            return true
        }

        controller.setTriggerWidth(52)
        controller.setVerticalTriggerReach(72)

        mouse.value = NSPoint(x: 640, y: 960)
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        mouse.value = Self.triggerPointBelowNotch
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertEqual(
            presentations, 0,
            "The Dynamic Island style must ignore the side and lower trigger extensions."
        )

        plugin.handleSettingsAction(.setSelection(controlID: "panel-style", optionID: "classic"))

        mouse.value = NSPoint(x: 640, y: 960)
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertEqual(presentations, 1, "Classic keeps the saved side trigger width.")
        XCTAssertTrue(controller.snapshot.isPanelVisible)
    }

    func testRejectedDismissalDuringEditingDoesNotMarkAPointerClose() {
        let mouse = TestState(Self.triggerPoint)
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { mouse.value }
        )
        controller.setShowDelay(0)
        controller.setHideDelay(0.05)

        var isPanelVisible = false
        var presentations = 0
        controller.isPresentedMenuBarPanelVisible = { isPanelVisible }
        controller.isMenuBarPanelDismissalInProgress = { false }
        controller.requestMenuBarPanelPresentation = { _ in
            presentations += 1
            isPanelVisible = true
            return true
        }
        controller.requestMenuBarPanelDismissal = { _ in false }

        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertEqual(presentations, 1)

        mouse.value = NSPoint(x: 40, y: 40)
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()

        mouse.value = Self.triggerPoint
        controller.handlePointerLocation(mouse.value)
        XCTAssertEqual(
            presentations, 1,
            "A close the host declined must not be treated as an in-flight pointer close."
        )
        XCTAssertTrue(controller.snapshot.isPanelVisible)
    }

    func testAnimationSpeedPreferencePersistsAndClamps() throws {
        let storage = NotchHoverMemoryStorage()
        let controller = makeController(storage: storage)
        let plugin = NotchHoverPanelPlugin(controller: controller, supportsAnimationSpeedControl: true)
        let row = try XCTUnwrap(animationSpeedRow(in: plugin))
        guard case let .slider(value, range, step, _) = row.control else {
            return XCTFail("Animation speed should use a slider")
        }
        XCTAssertEqual(value, 1)
        XCTAssertEqual(range, 0.5...2.0)
        XCTAssertEqual(try XCTUnwrap(step), 0.1, accuracy: 0.0001)

        plugin.handleSettingsAction(.setNumber(controlID: row.id, value: 1.5, phase: .committed))
        XCTAssertEqual(controller.snapshot.animationSpeed, 1.5)
        XCTAssertEqual(makeController(storage: storage).snapshot.animationSpeed, 1.5)

        controller.setAnimationSpeed(10)
        XCTAssertEqual(controller.snapshot.animationSpeed, 2, "Out-of-range speeds are clamped.")

        controller.setPanelStyle(.classic)
        XCTAssertFalse(
            animationSpeedRow(in: plugin)?.isEnabled ?? true,
            "The speed only applies to the Dynamic Island style."
        )
    }

    func testAnimationSpeedControlRequiresHostSupport() {
        let controller = makeController(storage: NotchHoverMemoryStorage())
        let plugin = NotchHoverPanelPlugin(controller: controller, supportsAnimationSpeedControl: false)

        XCTAssertNil(animationSpeedRow(in: plugin))
        plugin.handleSettingsAction(.setNumber(controlID: "animation-speed", value: 2, phase: .committed))
        XCTAssertEqual(controller.snapshot.animationSpeed, 1)
    }

    func testMenuBarIconDefaultsToVisibleWithoutOverridingSavedPreferences() {
        for savedPreference: Bool? in [nil, false, true] {
            let storage = NotchHoverMemoryStorage()
            storage.set(savedPreference, forKey: "notch-hover.show-menu-bar-icon")
            let controller = makeController(storage: storage)
            var requests: [Bool] = []
            controller.requestAppMenuBarIconVisibility = { requests.append($0) }

            controller.refresh()

            XCTAssertTrue(controller.snapshot.isEnabled)
            XCTAssertEqual(controller.snapshot.showsMenuBarIcon, savedPreference ?? true)
            XCTAssertEqual(requests, [savedPreference ?? true])
            XCTAssertEqual(storage.object(forKey: "notch-hover.show-menu-bar-icon") as? Bool, savedPreference)
        }
    }

    func testMenuBarIconPreferenceRequestsHostVisibilityAndPersists() {
        let storage = NotchHoverMemoryStorage()
        let controller = makeController(storage: storage)
        var requests: [Bool] = []
        controller.requestAppMenuBarIconVisibility = { requests.append($0) }

        controller.setShowsMenuBarIcon(false)

        XCTAssertEqual(requests, [false])
        XCTAssertFalse(controller.snapshot.showsMenuBarIcon)
        XCTAssertEqual(storage.object(forKey: "notch-hover.show-menu-bar-icon") as? Bool, false)
        XCTAssertFalse(makeController(storage: storage).snapshot.showsMenuBarIcon)

        controller.setEnabled(false)

        XCTAssertEqual(requests, [false, true], "Disabling the plugin must restore the host icon.")
    }

    func testBelowTriggerPreferenceDefaultsEnabledAndPersists() {
        let storage = NotchHoverMemoryStorage()
        let controller = makeController(storage: storage)

        XCTAssertTrue(
            controller.snapshot.isBelowTriggerEnabled,
            "The lower trigger must be enabled by default."
        )
        XCTAssertEqual(
            storage.object(forKey: "notch-hover.enable-below-trigger") as? Bool,
            nil,
            "The default is not written until the user changes it."
        )

        controller.setEnableBelowTrigger(false)

        XCTAssertFalse(controller.snapshot.isBelowTriggerEnabled)
        XCTAssertEqual(storage.object(forKey: "notch-hover.enable-below-trigger") as? Bool, false)
        XCTAssertFalse(makeController(storage: storage).snapshot.isBelowTriggerEnabled)

        controller.setEnableBelowTrigger(true)
        XCTAssertTrue(controller.snapshot.isBelowTriggerEnabled)
        XCTAssertEqual(storage.object(forKey: "notch-hover.enable-below-trigger") as? Bool, true)
    }

    func testDisablingBelowTriggerRemovesTheLowerTriggerArea() {
        let mouse = TestState(NSPoint.zero)
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { mouse.value }
        )
        controller.setVerticalTriggerReach(72)
        controller.setShowDelay(0)
        controller.setHideDelay(0.05)

        var isPanelVisible = false
        controller.isPresentedMenuBarPanelVisible = { isPanelVisible }
        controller.requestMenuBarPanelPresentation = { _ in
            isPanelVisible = true
            return true
        }
        controller.requestMenuBarPanelDismissal = { _ in
            isPanelVisible = false
            return true
        }

        // Moving upward from below the notch opens the panel while the lower
        // trigger is enabled.
        mouse.value = Self.triggerPointBelowNotch
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertTrue(controller.snapshot.isPanelVisible)

        // Disabling the lower trigger must stop the area from activating and let
        // the panel dismiss once the pointer leaves the refreshed triggers.
        controller.setEnableBelowTrigger(false)
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertFalse(controller.snapshot.isPanelVisible)
    }

    func testResetToDefaultsRestoresInitialPreferences() {
        let storage = NotchHoverMemoryStorage()
        let controller = makeController(storage: storage)
        controller.setShowsMenuBarIcon(false)
        controller.setPanelStyle(.classic)
        controller.setEnableBelowTrigger(false)
        controller.setTriggerWidth(NotchHoverGeometry.allowedTriggerWidthRange.upperBound)
        controller.setVerticalTriggerReach(NotchHoverGeometry.allowedVerticalTriggerReachRange.upperBound)
        controller.setAnimationSpeed(2)
        controller.setShowDelay(0.8)
        controller.setHideDelay(1)

        controller.resetToDefaults()

        let snapshot = controller.snapshot
        XCTAssertEqual(snapshot.panelStyle, .morph)
        XCTAssertEqual(snapshot.animationSpeed, 1)
        XCTAssertTrue(snapshot.isEnabled)
        XCTAssertTrue(snapshot.showsMenuBarIcon)
        XCTAssertTrue(snapshot.isBelowTriggerEnabled)
        XCTAssertEqual(snapshot.triggerWidth, Double(NotchHoverGeometry.defaultTriggerWidth))
        XCTAssertEqual(
            snapshot.verticalTriggerReach,
            Double(NotchHoverGeometry.defaultVerticalTriggerReach)
        )
        XCTAssertEqual(snapshot.showDelay, 0.18)
        XCTAssertEqual(snapshot.hideDelay, 0.28)
        XCTAssertTrue(storage.bool(forKey: "notch-hover.show-menu-bar-icon"))
    }

    func testDisplayRemovalRestoresMenuBarIconVisibility() {
        let screens = TestState([Self.notchScreenSnapshot()])
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { screens.value },
            mouseLocationProvider: { .zero }
        )
        controller.setShowsMenuBarIcon(false)
        var requests: [Bool] = []
        controller.requestAppMenuBarIconVisibility = { requests.append($0) }

        XCTAssertTrue(controller.snapshot.hasSupportedDisplay)
        controller.refresh()
        XCTAssertEqual(
            requests,
            [false],
            "With a supported display the host icon follows the user's hidden preference."
        )

        screens.value = []
        controller.refresh()

        XCTAssertFalse(controller.snapshot.hasSupportedDisplay)
        XCTAssertEqual(
            requests,
            [false, true],
            "Removing the last supported display must restore the host icon."
        )
    }

    func testRejectedDismissalKeepsOwnershipAndRetriesOnNextHover() {
        let mouse = TestState(NSPoint.zero)
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { mouse.value }
        )
        controller.setShowDelay(0)
        controller.setHideDelay(0.05)

        var isPanelVisible = false
        var dismissalRequests = 0
        controller.isPresentedMenuBarPanelVisible = { isPanelVisible }
        controller.requestMenuBarPanelPresentation = { _ in
            isPanelVisible = true
            return true
        }
        // Simulates the host rejecting dismissal while the layout is edited.
        controller.requestMenuBarPanelDismissal = { _ in
            dismissalRequests += 1
            return false
        }

        mouse.value = Self.triggerPoint
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()

        XCTAssertTrue(
            controller.snapshot.isPanelVisible,
            "Hovering the trigger should take ownership of the panel."
        )

        mouse.value = NSPoint(x: 40, y: 40)
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()

        XCTAssertEqual(dismissalRequests, 1)
        XCTAssertTrue(
            controller.snapshot.isPanelVisible,
            "A dismissal rejected by the host must keep plugin ownership."
        )

        // Hovering again must still be able to restore or keep the panel.
        mouse.value = Self.triggerPoint
        controller.handlePointerLocation(mouse.value)
        XCTAssertTrue(controller.snapshot.isPanelVisible)

        mouse.value = NSPoint(x: 40, y: 40)
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()

        XCTAssertEqual(
            dismissalRequests,
            2,
            "Ownership should let a later pointer update retry the dismissal."
        )
        XCTAssertTrue(controller.snapshot.isPanelVisible)
    }

    func testReturningDuringAnimatedDismissalReopensThePanel() {
        let mouse = TestState(Self.triggerPoint)
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { mouse.value }
        )
        controller.setShowDelay(0)
        controller.setHideDelay(0.05)

        var isPanelVisible = false
        var isClosing = false
        controller.isPresentedMenuBarPanelVisible = { isPanelVisible }
        controller.requestMenuBarPanelPresentation = { _ in
            isPanelVisible = true
            isClosing = false
            return true
        }
        controller.requestMenuBarPanelDismissal = { animated in
            isClosing = animated
            return true
        }

        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertTrue(controller.snapshot.isPanelVisible)

        mouse.value = NSPoint(x: 40, y: 40)
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertTrue(isClosing)

        mouse.value = Self.triggerPoint
        controller.handlePointerLocation(mouse.value)
        XCTAssertFalse(isClosing)
        XCTAssertTrue(controller.snapshot.isPanelVisible)
    }

    func testPointerReturnRightAfterAHostAnimatedCloseReopensThePanel() {
        let mouse = TestState(Self.triggerPoint)
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { mouse.value }
        )
        controller.setShowDelay(0)
        controller.setHideDelay(0.05)

        var isPanelVisible = false
        var presentations = 0
        controller.isPresentedMenuBarPanelVisible = { isPanelVisible }
        controller.requestMenuBarPanelPresentation = { _ in
            presentations += 1
            isPanelVisible = true
            return true
        }
        // The host is still animating the close and reports it as unfinished.
        controller.requestMenuBarPanelDismissal = { _ in false }

        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertEqual(presentations, 1)

        mouse.value = NSPoint(x: 40, y: 40)
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertTrue(controller.snapshot.isPanelVisible)

        // The host finishes folding the panel away just as the pointer returns.
        isPanelVisible = false
        mouse.value = Self.triggerPoint
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()

        XCTAssertEqual(
            presentations,
            2,
            "A pointer return right after a host-animated close should open the panel again."
        )
        XCTAssertTrue(controller.snapshot.isPanelVisible)
    }

    func testDismissedPanelStaysClosedUntilThePointerLeavesAndReturns() {
        let mouse = TestState(Self.triggerPoint)
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { mouse.value }
        )
        controller.setShowDelay(0)
        controller.setHideDelay(0.05)

        var isPanelVisible = false
        var isClosingByDismissal = false
        var presentations = 0
        controller.isPresentedMenuBarPanelVisible = { isPanelVisible }
        controller.requestMenuBarPanelPresentation = { _ in
            guard !isClosingByDismissal else { return false }
            presentations += 1
            isPanelVisible = true
            return true
        }
        controller.requestMenuBarPanelDismissal = { _ in true }

        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertEqual(presentations, 1)

        isClosingByDismissal = true
        controller.handlePointerLocation(NSPoint(x: Self.triggerPoint.x + 2, y: Self.triggerPoint.y))
        XCTAssertEqual(presentations, 1)
        isPanelVisible = false
        isClosingByDismissal = false
        controller.handlePointerLocation(NSPoint(x: Self.triggerPoint.x + 4, y: Self.triggerPoint.y))
        waitForScheduledWork()
        controller.handlePointerLocation(NSPoint(x: Self.triggerPoint.x + 6, y: Self.triggerPoint.y))
        waitForScheduledWork()
        XCTAssertEqual(presentations, 1, "A dismissed panel stays closed while the pointer stays on the island.")
        XCTAssertFalse(controller.snapshot.isPanelVisible)

        mouse.value = NSPoint(x: 40, y: 40)
        controller.handlePointerLocation(mouse.value)
        mouse.value = Self.triggerPoint
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertEqual(presentations, 2)
    }

    func testLeavingDuringAnExplicitCloseLetsTheNextReturnReopenThePanel() {
        let mouse = TestState(Self.triggerPoint)
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { mouse.value }
        )
        controller.setShowDelay(0)
        controller.setHideDelay(1)

        var isPanelVisible = false
        var isFolding = false
        var presentations = 0
        controller.isPresentedMenuBarPanelVisible = { isPanelVisible }
        controller.requestMenuBarPanelPresentation = { _ in
            guard !isFolding else { return false }
            presentations += 1
            isPanelVisible = true
            return true
        }
        controller.requestMenuBarPanelDismissal = { _ in true }

        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertEqual(presentations, 1)

        // Escape starts an explicit close, then the pointer leaves during the fold.
        isFolding = true
        mouse.value = NSPoint(x: 40, y: 40)
        controller.handlePointerLocation(mouse.value)
        XCTAssertEqual(presentations, 1)

        // The fold finishes after the pointer left, so the first return reopens.
        isFolding = false
        isPanelVisible = false
        mouse.value = Self.triggerPoint
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()

        XCTAssertEqual(presentations, 2)
        XCTAssertTrue(controller.snapshot.isPanelVisible)
    }

    func testExplicitDismissalDuringPointerCloseStaysClosedUntilThePointerLeaves() {
        let mouse = TestState(Self.triggerPoint)
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { mouse.value }
        )
        controller.setShowDelay(0)
        controller.setHideDelay(0.05)

        var isPanelVisible = false
        var isClosing = false
        var wasDismissedExplicitly = false
        var presentations = 0
        controller.isPresentedMenuBarPanelVisible = { isPanelVisible }
        controller.requestMenuBarPanelPresentation = { _ in
            guard !(isClosing && wasDismissedExplicitly) else { return false }
            presentations += 1
            isPanelVisible = true
            isClosing = false
            return true
        }
        controller.requestMenuBarPanelDismissal = { animated in
            isClosing = animated
            return true
        }

        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertEqual(presentations, 1)

        mouse.value = NSPoint(x: 40, y: 40)
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertTrue(isClosing)

        // Escape during the close makes the dismissal explicit.
        wasDismissedExplicitly = true
        mouse.value = Self.triggerPoint
        controller.handlePointerLocation(mouse.value)
        XCTAssertTrue(isClosing, "The host should not reverse an explicit dismissal.")

        // The close completes while the pointer still rests on the island.
        isPanelVisible = false
        isClosing = false
        wasDismissedExplicitly = false
        controller.handlePointerLocation(NSPoint(x: Self.triggerPoint.x + 2, y: Self.triggerPoint.y))
        waitForScheduledWork()
        controller.handlePointerLocation(NSPoint(x: Self.triggerPoint.x + 4, y: Self.triggerPoint.y))
        waitForScheduledWork()
        XCTAssertEqual(
            presentations,
            1,
            "An explicit dismissal stays closed while the pointer stays on the island."
        )
        XCTAssertFalse(controller.snapshot.isPanelVisible)

        mouse.value = NSPoint(x: 40, y: 40)
        controller.handlePointerLocation(mouse.value)
        mouse.value = Self.triggerPoint
        controller.handlePointerLocation(mouse.value)
        waitForScheduledWork()
        XCTAssertEqual(presentations, 2)
    }

    func testSettingsSearchMetadataMatchesDeclarativeRowsWithoutDuplication() throws {
        let screens = TestState([Self.notchScreenSnapshot()])
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { screens.value },
            mouseLocationProvider: { .zero }
        )
        let plugin = NotchHoverPanelPlugin(
            controller: controller,
            supportsPanelStyleSelection: true,
            supportsAnimationSpeedControl: true
        )

        XCTAssertFalse(
            plugin is any PluginSettingsSearchProviding,
            "Declarative form settings must not duplicate rows via PluginSettingsSearchProviding."
        )

        let page = try XCTUnwrap(plugin.settingsPage)
        try PluginSettingsValidator.validate(page)
        guard case let .form(sections) = page.body else {
            return XCTFail("NotchHoverPanel should use a declarative settings form.")
        }
        XCTAssertEqual(sections.map(\.id), ["hover"])
        let section = try XCTUnwrap(sections.first)
        XCTAssertTrue(section.isVisible)
        XCTAssertFalse((section.title ?? "").isEmpty)
        XCTAssertFalse((section.footer ?? "").isEmpty)

        plugin.handleSettingsAction(.setSelection(controlID: "panel-style", optionID: "classic"))
        screens.value = []
        controller.refresh()

        let fullPage = try XCTUnwrap(plugin.settingsPage)
        try PluginSettingsValidator.validate(fullPage)
        let rows = settingsRows(in: plugin)
        XCTAssertEqual(
            rows.map(\.id),
            [
                "enabled",
                "panel-style",
                "animation-speed",
                "show-menu-bar-icon",
                "trigger-width",
                "enable-below-trigger",
                "vertical-trigger-reach",
                "show-delay",
                "hide-delay",
                "reset",
                "status",
            ]
        )

        for row in rows {
            XCTAssertFalse(row.title.isEmpty, "Row \(row.id) should have a title.")
            XCTAssertFalse(
                (row.description ?? "").isEmpty,
                "Row \(row.id) should have a description for settings search detail."
            )
            XCTAssertFalse(row.keywords.isEmpty, "Row \(row.id) should expose search keywords.")
            XCTAssertTrue(
                row.keywords.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
                "Row \(row.id) must not contain blank search keywords."
            )
            let normalized = Set(
                row.keywords.map {
                    $0.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
                }
            )
            XCTAssertTrue(normalized.contains("notch"), "Row \(row.id) should match shared 'notch' query.")
            XCTAssertTrue(normalized.contains("dynamic island"), "Row \(row.id) should match 'dynamic island'.")
            XCTAssertTrue(normalized.contains("hover"), "Row \(row.id) should match 'hover'.")
        }

        let expectedTermsByRowID: [String: [String]] = [
            "enabled": ["enable", "toggle"],
            "panel-style": ["panel style", "morph", "classic", "popover"],
            "animation-speed": ["animation", "speed", "morph"],
            "show-menu-bar-icon": ["menu bar", "status icon", "hide icon"],
            "trigger-width": ["trigger width", "side reach", "hover area"],
            "enable-below-trigger": ["lower trigger", "below notch", "upward"],
            "vertical-trigger-reach": ["lower reach", "vertical", "trigger height"],
            "show-delay": ["show delay", "open delay", "dwell"],
            "hide-delay": ["hide delay", "close delay", "auto hide"],
            "reset": ["reset", "defaults", "restore"],
            "status": ["display", "screen", "compatibility", "support"],
        ]
        let rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        for (rowID, expectedTerms) in expectedTermsByRowID {
            let row = try XCTUnwrap(rowsByID[rowID])
            let normalizedKeywords = Set(
                row.keywords.map {
                    $0.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
                }
            )
            for term in expectedTerms {
                XCTAssertTrue(
                    normalizedKeywords.contains(term),
                    "Row \(rowID) should include keyword '\(term)'."
                )
            }
        }
    }

    func testSettingsRowVisibilityAndDisabledStateTrackDisplayAndPower() throws {
        let screens = TestState([Self.notchScreenSnapshot()])
        let controller = NotchHoverPanelController(
            storage: NotchHoverMemoryStorage(),
            screensProvider: { screens.value },
            mouseLocationProvider: { .zero }
        )
        let plugin = NotchHoverPanelPlugin(
            controller: controller,
            supportsPanelStyleSelection: true,
            supportsAnimationSpeedControl: true
        )

        XCTAssertEqual(
            settingsRows(in: plugin).map(\.id),
            [
                "enabled",
                "panel-style",
                "animation-speed",
                "show-menu-bar-icon",
                "show-delay",
                "hide-delay",
                "reset",
            ]
        )

        plugin.handleSettingsAction(.setSelection(controlID: "panel-style", optionID: "classic"))
        controller.setEnabled(false)
        XCTAssertEqual(settingsRow(id: "enabled", in: plugin)?.isEnabled, true)
        XCTAssertEqual(settingsRow(id: "reset", in: plugin)?.isEnabled, true)
        for dependentID in [
            "panel-style",
            "animation-speed",
            "show-menu-bar-icon",
            "trigger-width",
            "enable-below-trigger",
            "vertical-trigger-reach",
            "show-delay",
            "hide-delay",
        ] {
            XCTAssertEqual(
                settingsRow(id: dependentID, in: plugin)?.isEnabled,
                false,
                "Row \(dependentID) should be disabled when the plugin is off."
            )
        }

        screens.value = []
        controller.refresh()
        XCTAssertNotNil(settingsRow(id: "status", in: plugin))
        screens.value = [Self.notchScreenSnapshot()]
        controller.refresh()
        XCTAssertNil(settingsRow(id: "status", in: plugin))
    }

    func testSettingsKeywordsLoadLocalizedBundleTerms() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchHoverPanelLocalizationTests-\(UUID().uuidString)", isDirectory: true)
        let lproj = tempRoot.appendingPathComponent("en.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let stringsContent = """
        "settings.search.keywords.common" = "notch-token, island-token";
        "settings.style.description" = "Choose Dynamic Island or classic popover.";
        "settings.style.keywords" = "style-token, popover-token";
        "settings.showsMenuBarIcon.keywords" = "menubar-token";
        "settings.showDelay.keywords" = "dwell-token";
        """
        try stringsContent.write(
            to: lproj.appendingPathComponent("Localizable.strings"),
            atomically: true,
            encoding: .utf8
        )

        let bundle = try XCTUnwrap(Bundle(url: tempRoot))
        let controller = makeController(storage: NotchHoverMemoryStorage())
        let plugin = NotchHoverPanelPlugin(
            controller: controller,
            localization: PluginLocalization(bundle: bundle),
            supportsPanelStyleSelection: true,
            supportsAnimationSpeedControl: true
        )

        let styleRow = try XCTUnwrap(settingsRow(id: "panel-style", in: plugin))
        XCTAssertEqual(styleRow.description, "Choose Dynamic Island or classic popover.")
        XCTAssertTrue(styleRow.keywords.contains("notch-token"))
        XCTAssertTrue(styleRow.keywords.contains("island-token"))
        XCTAssertTrue(styleRow.keywords.contains("style-token"))
        XCTAssertTrue(styleRow.keywords.contains("popover-token"))

        let iconRow = try XCTUnwrap(settingsRow(id: "show-menu-bar-icon", in: plugin))
        XCTAssertTrue(iconRow.keywords.contains("menubar-token"))

        let showDelayRow = try XCTUnwrap(settingsRow(id: "show-delay", in: plugin))
        XCTAssertTrue(showDelayRow.keywords.contains("dwell-token"))
    }

    private func makeController(storage: NotchHoverMemoryStorage) -> NotchHoverPanelController {
        NotchHoverPanelController(
            storage: storage,
            screensProvider: { [Self.notchScreenSnapshot()] },
            mouseLocationProvider: { .zero }
        )
    }

    private static let triggerPoint = NSPoint(x: 700, y: 960)
    private static let triggerPointBelowNotch = NSPoint(x: 700, y: 900)

    private func panelStyleRow(in plugin: NotchHoverPanelPlugin) -> PluginSettingsRow? {
        settingsRow(id: "panel-style", in: plugin)
    }

    private func animationSpeedRow(in plugin: NotchHoverPanelPlugin) -> PluginSettingsRow? {
        settingsRow(id: "animation-speed", in: plugin)
    }

    private func settingsRows(in plugin: NotchHoverPanelPlugin) -> [PluginSettingsRow] {
        guard case let .form(sections) = plugin.settingsPage?.body else { return [] }
        return sections
            .compactMap { section -> [PluginSettingsRow]? in
                guard case let .rows(rows) = section.content else { return nil }
                return rows
            }
            .flatMap { $0 }
    }

    private func settingsRow(id: String, in plugin: NotchHoverPanelPlugin) -> PluginSettingsRow? {
        settingsRows(in: plugin).first { $0.id == id }
    }

    private func waitForScheduledWork() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    }

    private static func notchScreenSnapshot() -> NotchHoverScreenSnapshot {
        let frame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        // 220 pt of usable menu bar on each side of a 180 pt notch.
        let leftArea = CGRect(x: 0, y: frame.maxY - 32, width: 666, height: 32)
        let rightArea = CGRect(x: 846, y: frame.maxY - 32, width: 666, height: 32)
        return NotchHoverScreenSnapshot(
            displayID: 1,
            frame: frame,
            auxiliaryTopLeftArea: leftArea,
            auxiliaryTopRightArea: rightArea,
            isBuiltin: true,
            isMain: true,
            isInMirrorSet: false
        )
    }
}
