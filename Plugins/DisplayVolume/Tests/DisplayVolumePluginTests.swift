import XCTest
import MacToolsPluginKit
@testable import MacTools
@testable import DisplayVolumePlugin

@MainActor
final class DisplayVolumePluginTests: XCTestCase {

    func testPanelItemDefaultsToCollapsedRowAndRoutesSliderActions() throws {
        let controller = MockDisplayVolumeController()
        controller.snapshotValue = DisplayVolumeSnapshot(
            displays: [makeVolumeDisplay(id: 7, name: "Display", volume: 0.5)], errorMessage: nil
        )
        let plugin = DisplayVolumePlugin(controller: controller)
        let item = try XCTUnwrap(plugin.panelItems.first)
        XCTAssertEqual(plugin.panelItems.map(\.id), ["control"])
        XCTAssertEqual(item.initialPlacement, .featurePanel)
        guard case let .row(row) = item.content else { return XCTFail("Expected a row") }
        XCTAssertEqual(row.descriptor.controlStyle, .disclosure)
        XCTAssertEqual(row.descriptor.menuActionBehavior, .keepPresented)
        XCTAssertNil(row.state.detail)
        XCTAssertTrue(row.state.isEnabled)

        var notifications = 0
        plugin.onStateChange = { notifications += 1 }
        row.action(.setDisclosureExpanded(true))
        XCTAssertEqual(plugin.rowState.detail?.primaryControls.count, 1)
        row.action(.setSlider(controlID: "display.7.volume", value: 0.6, phase: .changed))
        row.action(.setSlider(controlID: "display.7.volume", value: 0.6, phase: .ended))
        XCTAssertEqual(controller.volumeWrites, [
            .init(value: 0.6, displayID: 7, phase: .changed),
            .init(value: 0.6, displayID: 7, phase: .ended)
        ])
        row.action(.setDisclosureExpanded(false))
        XCTAssertNil(plugin.rowState.detail)
        XCTAssertEqual(notifications, 4)
    }

    func testActionAvailabilityRequiresDisplays() {
        let controller = MockDisplayVolumeController()
        controller.snapshotValue = DisplayVolumeSnapshot(displays: [], errorMessage: nil)

        let plugin = DisplayVolumePlugin(controller: controller)

        let reference = ActionReference(
            key: ActionKey(providerID: "display-volume", actionID: "display-volume.increase")
        )
        let availability = plugin.actionAvailability(for: reference)

        XCTAssertFalse(availability.isAvailable)
        XCTAssertEqual(availability.reason, "未检测到可调节音量的显示器。")
    }

    func testBeginActionIncreasesVolumeByOnePercent() async throws {
        let controller = MockDisplayVolumeController()
        controller.snapshotValue = DisplayVolumeSnapshot(
            displays: [
                makeVolumeDisplay(id: 7, name: "Studio Display", volume: 0.50)
            ],
            errorMessage: nil
        )

        let plugin = DisplayVolumePlugin(controller: controller)

        let invocation = ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: "display-volume", actionID: "display-volume.increase")
            ),
            source: .test,
            mode: .background
        )
        let handle = try plugin.beginAction(invocation)
        let result = await handle.result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(controller.volumeWrites.last?.value ?? 0, 0.51, accuracy: 0.001)
    }

    func testBeginActionDecreasesVolumeByOnePercent() async throws {
        let controller = MockDisplayVolumeController()
        controller.snapshotValue = DisplayVolumeSnapshot(
            displays: [
                makeVolumeDisplay(id: 7, name: "Studio Display", volume: 0.50)
            ],
            errorMessage: nil
        )

        let plugin = DisplayVolumePlugin(controller: controller)

        let invocation = ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: "display-volume", actionID: "display-volume.decrease")
            ),
            source: .test,
            mode: .background
        )
        let handle = try plugin.beginAction(invocation)
        let result = await handle.result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(controller.volumeWrites.last?.value ?? 0, 0.49, accuracy: 0.001)
    }

    func testDeactivateCancelsOutstandingWrites() {
        let controller = MockDisplayVolumeController()
        let plugin = DisplayVolumePlugin(controller: controller)

        plugin.deactivate(reason: .updating)

        XCTAssertEqual(controller.cancelOutstandingWritesCount, 1)
    }

    func testSettingsPageEnrichesShortcutTargetRowWithoutDuplicateCustomSearchEntries() throws {
        let controller = MockDisplayVolumeController()
        let storage = DisplayVolumeMemoryStorage()
        let plugin = DisplayVolumePlugin(
            controller: controller,
            shortcutPreferences: DisplayVolumeShortcutPreferences(storage: storage)
        )

        XCTAssertFalse(plugin as Any is any PluginSettingsSearchProviding)
        XCTAssertFalse(plugin as Any is any PluginActionShortcutSettingsProviding)
        XCTAssertEqual(
            plugin.shortcutDefinitions.map(\.actionID),
            ["display-volume.decrease", "display-volume.increase"]
        )
        XCTAssertTrue(
            plugin.shortcutDefinitions.allSatisfy { $0.settingsGroupID == "display-volume.shortcuts" }
        )

        let page = try XCTUnwrap(plugin.settingsPage)
        try PluginSettingsValidator.validate(page)
        guard case let .form(sections) = page.body else {
            return XCTFail("Expected a declarative form settings page")
        }
        XCTAssertEqual(sections.map(\.id), ["shortcut-target"])
        guard case let .rows(rows) = sections[0].content, let row = rows.first else {
            return XCTFail("Expected shortcut-target row")
        }
        XCTAssertEqual(row.id, "shortcut-target")
        XCTAssertEqual(row.systemImage, "cursorarrow.motionlines")
        XCTAssertEqual(row.keywords, ["屏幕", "选择音量快捷键控制的显示器范围。"])
    }

    func testBeginActionCancelsRemainingDisplaysMidFlightInAllDisplaysMode() async throws {
        let controller = CancellingDisplayVolumeController(
            displays: [
                makeVolumeDisplay(id: 7, name: "Primary", volume: 0.50),
                makeVolumeDisplay(id: 8, name: "Secondary", volume: 0.30)
            ]
        )
        let storage = DisplayVolumeMemoryStorage()
        let plugin = DisplayVolumePlugin(
            controller: controller,
            shortcutPreferences: DisplayVolumeShortcutPreferences(storage: storage),
            mouseDisplayIDProvider: { 7 }
        )

        plugin.handleSettingsAction(
            .setSelection(controlID: "shortcut-target", optionID: "allDisplays")
        )
        let invocation = ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: "display-volume", actionID: "display-volume.increase")
            ),
            source: .test,
            mode: .background
        )
        let handle = try plugin.beginAction(invocation)
        controller.onWrite = { displayID in
            if displayID == 7 {
                handle.cancel()
            }
        }

        let result = await handle.result()
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(controller.writtenDisplayIDs, [7])
    }

}

@MainActor
private final class CancellingDisplayVolumeController: DisplayVolumeControlling {
    var onStateChange: (() -> Void)?
    var onWrite: ((CGDirectDisplayID) -> Void)?
    private var snapshotValue: DisplayVolumeSnapshot
    private(set) var writtenDisplayIDs: [CGDirectDisplayID] = []

    init(displays: [DisplayVolumeDisplay]) {
        self.snapshotValue = DisplayVolumeSnapshot(displays: displays, errorMessage: nil)
    }

    func refresh() {}
    func snapshot() -> DisplayVolumeSnapshot { snapshotValue }
    func setVolume(_ value: Double, for displayID: CGDirectDisplayID, phase: PluginPanelAction.SliderPhase) {}

    func setVolumeAndWait(
        _ value: Double,
        for displayID: CGDirectDisplayID
    ) async -> DisplayVolumeWriteResult {
        writtenDisplayIDs.append(displayID)
        onWrite?(displayID)
        await Task.yield()
        return .succeeded
    }

    func cancelOutstandingWrites() {}
}
