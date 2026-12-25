import CoreGraphics
import XCTest
import MacToolsPluginKit
@testable import DisplayResolutionPlugin

@MainActor
final class DisplayResolutionPluginTests: XCTestCase {
    func testParseDisplayIDAcceptsOnlyExpectedPrefix() {
        XCTAssertEqual(DisplayResolutionPlugin.parseDisplayID(from: "display.1"), 1)
        XCTAssertNil(DisplayResolutionPlugin.parseDisplayID(from: "display.abc"))
        XCTAssertNil(DisplayResolutionPlugin.parseDisplayID(from: "foo.1"))
    }

    func testOptionTitleMarksNativeDefaultAndDPI() {
        XCTAssertEqual(
            DisplayResolutionPlugin.optionTitle(for: makeMode(modeId: 1, width: 3008, height: 1692, isNative: true)),
            "3008×1692 (原生)"
        )
        XCTAssertEqual(
            DisplayResolutionPlugin.optionTitle(for: makeMode(modeId: 2, width: 3008, height: 1692, isDefault: true)),
            "3008×1692 (默认)"
        )
        XCTAssertEqual(
            DisplayResolutionPlugin.optionTitle(
                for: makeMode(
                    modeId: 3,
                    width: 4096,
                    height: 2304,
                    pixelWidth: 4096,
                    pixelHeight: 2304,
                    isHiDPI: false
                )
            ),
            "4096×2304 (LoDPI)"
        )
    }

    func testVisibleModesKeepNativeAndCurrentModes() {
        let modes = [
            makeMode(modeId: 20, width: 1728, height: 1117, isNative: true),
            makeMode(modeId: 21, width: 1440, height: 900, isCurrent: true)
        ]

        XCTAssertEqual(Set(DisplayResolutionPlugin.visibleModes(modes).map(\.modeId)), Set([20, 21]))
    }

    func testDedupeModesPrefersCurrentThenHiDPIOrHigherRefresh() {
        XCTAssertEqual(
            DisplayResolutionController.deduplicateModes([
                makeMode(modeId: 40, width: 1512, height: 982, refreshRate: 60, isCurrent: true),
                makeMode(modeId: 41, width: 1512, height: 982, refreshRate: 120)
            ]).map(\.modeId),
            [40]
        )
        XCTAssertEqual(
            DisplayResolutionController.deduplicateModes([
                makeMode(modeId: 60, width: 2560, height: 1440, pixelWidth: 2560, pixelHeight: 1440, isHiDPI: false),
                makeMode(modeId: 61, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, isHiDPI: true)
            ]).map(\.modeId),
            [61]
        )
    }

    func testSortModesOrdersByLogicalResolutionDescending() {
        let modes = [
            makeMode(modeId: 80, width: 3200, height: 1800, pixelWidth: 6400, pixelHeight: 3600),
            makeMode(modeId: 81, width: 5120, height: 2880, pixelWidth: 5120, pixelHeight: 2880, isHiDPI: false, isNative: true),
            makeMode(modeId: 82, width: 4096, height: 2304, pixelWidth: 4096, pixelHeight: 2304, isHiDPI: false),
            makeMode(modeId: 83, width: 2560, height: 1440, pixelWidth: 5120, pixelHeight: 2880, isNative: true)
        ]

        XCTAssertEqual(DisplayResolutionController.sortModes(modes).map(\.modeId), [81, 82, 80, 83])
    }

    func testCanonicalResolutionActionUsesStableDisplayAndModeProperties() async throws {
        let display = DisplayInfo(
            id: 42,
            name: "Studio Display",
            isBuiltin: false,
            isMain: true,
            vendorNumber: 1,
            modelNumber: 2,
            serialNumber: 3
        )
        let mode = makeMode(modeId: 9, width: 2560, height: 1440)
        let controller = MockDisplayResolutionController(display: display, modes: [mode])
        let plugin = DisplayResolutionPlugin(controller: controller)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        XCTAssertTrue(try XCTUnwrap(plugin.actionDefinitions.first).capabilities.contains(
            .changesDisplayConfiguration
        ))

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(controller.appliedDisplayIDs, [42])
        XCTAssertEqual(controller.appliedModes.map(\.modeId), [9])
    }

    func testStaleResolutionActionBecomesUnavailable() throws {
        let display = DisplayInfo(
            id: 42,
            name: "Built-in Display",
            isBuiltin: true,
            isMain: true,
            vendorNumber: nil,
            modelNumber: nil,
            serialNumber: nil
        )
        let controller = MockDisplayResolutionController(
            display: display,
            modes: [makeMode(modeId: 9, width: 2560, height: 1440)]
        )
        let plugin = DisplayResolutionPlugin(controller: controller)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        controller.modes = []
        plugin.refresh()

        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
    }

    func testIdenticalExternalDisplaysResolveToTheSelectedLocalIdentifier() async throws {
        let first = DisplayInfo(
            id: 42,
            name: "Identical Display",
            isBuiltin: false,
            isMain: true,
            vendorNumber: 1,
            modelNumber: 2,
            serialNumber: nil
        )
        let second = DisplayInfo(
            id: 43,
            name: "Identical Display",
            isBuiltin: false,
            isMain: false,
            vendorNumber: 1,
            modelNumber: 2,
            serialNumber: nil
        )
        let controller = MockDisplayResolutionController(
            displays: [first, second],
            modes: [makeMode(modeId: 9, width: 2560, height: 1440)]
        )
        let plugin = DisplayResolutionPlugin(
            controller: controller,
            displayIdentifier: { "local-display-\($0.id)" }
        )
        let secondReference = try XCTUnwrap(plugin.actionCatalogEntries.first(where: {
            $0.reference.parameters["display"] == .string("local-display-43")
        })?.reference)

        let result = try await plugin.beginAction(ActionInvocation(
            reference: secondReference,
            source: .test,
            mode: .background
        )).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(controller.appliedDisplayIDs, [43])
    }

    func testActionRejectsUnknownKeyAndUnsupportedSchemaVersion() async throws {
        let display = DisplayInfo(
            id: 42,
            name: "Studio Display",
            isBuiltin: false,
            isMain: true,
            vendorNumber: 1,
            modelNumber: 2,
            serialNumber: 3
        )
        let controller = MockDisplayResolutionController(
            display: display,
            modes: [makeMode(modeId: 9, width: 2560, height: 1440)]
        )
        let plugin = DisplayResolutionPlugin(controller: controller)
        let validReference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let unknownAction = ActionReference(
            key: ActionKey(providerID: plugin.metadata.id, actionID: "unknown-action"),
            schemaVersion: 1,
            parameters: validReference.parameters
        )
        let wrongProvider = ActionReference(
            key: ActionKey(providerID: "other-plugin", actionID: validReference.key.actionID),
            schemaVersion: 1,
            parameters: validReference.parameters
        )
        for invalidKeyReference in [unknownAction, wrongProvider] {
            XCTAssertEqual(
                plugin.actionAvailability(for: invalidKeyReference),
                .unavailable(PluginKitLocalization.actionUnavailable)
            )
            let result = try await plugin.beginAction(ActionInvocation(
                reference: invalidKeyReference,
                source: .test,
                mode: .background
            )).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionUnavailable))
        }

        for schemaVersion in [0, 2] {
            let unsupportedVersion = ActionReference(
                key: validReference.key,
                schemaVersion: schemaVersion,
                parameters: validReference.parameters
            )
            XCTAssertEqual(
                plugin.actionAvailability(for: unsupportedVersion),
                .unavailable(PluginKitLocalization.actionInvalidParameters)
            )
            let result = try await plugin.beginAction(ActionInvocation(
                reference: unsupportedVersion,
                source: .test,
                mode: .background
            )).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionInvalidParameters))
        }

        XCTAssertTrue(controller.appliedDisplayIDs.isEmpty)
    }

    func testActionRejectsUnknownMissingAndInvalidParameters() async throws {
        let display = DisplayInfo(
            id: 42,
            name: "Studio Display",
            isBuiltin: false,
            isMain: true,
            vendorNumber: 1,
            modelNumber: 2,
            serialNumber: 3
        )
        let controller = MockDisplayResolutionController(
            display: display,
            modes: [makeMode(modeId: 9, width: 2560, height: 1440)]
        )
        let plugin = DisplayResolutionPlugin(controller: controller)
        let validReference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        let baseParameters: [String: ActionParameterValue] = Dictionary(
            uniqueKeysWithValues: validReference.parameters.entries.map { ($0.name, $0.value) }
        )

        var withUnknown = baseParameters
        withUnknown["extra"] = .string("unexpected")

        var missingRefreshRate = baseParameters
        missingRefreshRate.removeValue(forKey: "refresh-rate")

        var wrongTypeWidth = baseParameters
        wrongTypeWidth["width"] = .string("2560")

        var blankDisplay = baseParameters
        blankDisplay["display"] = .string("   ")

        var nonPositiveWidth = baseParameters
        nonPositiveWidth["width"] = .integer(0)

        var negativeRefreshRate = baseParameters
        negativeRefreshRate["refresh-rate"] = .double(-60)

        let invalidParameterSets = try [
            withUnknown,
            missingRefreshRate,
            wrongTypeWidth,
            blankDisplay,
            nonPositiveWidth,
            negativeRefreshRate,
        ].map { try ActionParameterSet($0) }

        for parameters in invalidParameterSets {
            let reference = ActionReference(
                key: validReference.key,
                schemaVersion: 1,
                parameters: parameters
            )
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(PluginKitLocalization.actionInvalidParameters)
            )
            let result = try await plugin.beginAction(ActionInvocation(
                reference: reference,
                source: .test,
                mode: .background
            )).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionInvalidParameters))
        }

        XCTAssertTrue(controller.appliedDisplayIDs.isEmpty)
    }

    func testActionRefreshesLiveStateAndDistinguishesDisconnectedDisplayFromVanishedMode() async throws {
        let display = DisplayInfo(
            id: 42,
            name: "Studio Display",
            isBuiltin: false,
            isMain: true,
            vendorNumber: 1,
            modelNumber: 2,
            serialNumber: 3
        )
        let controller = MockDisplayResolutionController(
            display: display,
            modes: [makeMode(modeId: 9, width: 2560, height: 1440)]
        )
        let plugin = DisplayResolutionPlugin(controller: controller)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        controller.modes = [makeMode(modeId: 10, width: 1920, height: 1080)]
        let vanishedModeResult = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()
        XCTAssertEqual(vanishedModeResult, .failed(message: "分辨率模式已失效"))
        XCTAssertEqual(
            plugin.actionAvailability(for: reference),
            .unavailable("分辨率模式已失效")
        )

        controller.displays = []
        let disconnectedResult = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()
        XCTAssertEqual(disconnectedResult, .failed(message: "显示器已断开连接"))
        XCTAssertEqual(
            plugin.actionAvailability(for: reference),
            .unavailable("显示器已断开连接")
        )
        XCTAssertTrue(controller.appliedDisplayIDs.isEmpty)
    }

    func testActionConvertsControllerFailureIntoUserUnderstandableMessage() async throws {
        let display = DisplayInfo(
            id: 42,
            name: "Studio Display",
            isBuiltin: false,
            isMain: true,
            vendorNumber: 1,
            modelNumber: 2,
            serialNumber: 3
        )
        let controller = MockDisplayResolutionController(
            display: display,
            modes: [makeMode(modeId: 9, width: 2560, height: 1440, refreshRate: 0)]
        )
        controller.applyResult = .failure(.configureFailed(.cannotComplete))
        let plugin = DisplayResolutionPlugin(controller: controller)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let result = try await plugin.beginAction(ActionInvocation(
            reference: reference,
            source: .test,
            mode: .background
        )).result()

        XCTAssertEqual(result, .failed(message: "切换失败：配置显示模式失败"))
        XCTAssertEqual(plugin.rowState.errorMessage, "切换失败：配置显示模式失败")
        XCTAssertEqual(controller.appliedDisplayIDs, [42])
    }

    private func makeMode(
        modeId: Int32,
        width: Int,
        height: Int,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        refreshRate: Double = 60,
        isHiDPI: Bool = true,
        isNative: Bool = false,
        isDefault: Bool = false,
        isCurrent: Bool = false
    ) -> DisplayResolutionInfo {
        DisplayResolutionInfo(
            modeId: modeId,
            width: width,
            height: height,
            pixelWidth: pixelWidth ?? width * 2,
            pixelHeight: pixelHeight ?? height * 2,
            refreshRate: refreshRate,
            isHiDPI: isHiDPI,
            isNative: isNative,
            isDefault: isDefault,
            isCurrent: isCurrent
        )
    }
}

@MainActor
private final class MockDisplayResolutionController: DisplayResolutionControlling {
    var displays: [DisplayInfo]
    var modes: [DisplayResolutionInfo]
    var applyResult: Result<Void, DisplayResolutionError> = .success(())
    private(set) var appliedDisplayIDs: [CGDirectDisplayID] = []
    private(set) var appliedModes: [DisplayResolutionInfo] = []

    init(display: DisplayInfo, modes: [DisplayResolutionInfo]) {
        self.displays = [display]
        self.modes = modes
    }

    init(displays: [DisplayInfo], modes: [DisplayResolutionInfo]) {
        self.displays = displays
        self.modes = modes
    }

    func listConnectedDisplays() -> [DisplayInfo] {
        displays
    }

    func listAvailableResolutions(for displayID: CGDirectDisplayID) -> [DisplayResolutionInfo] {
        modes
    }

    func applyResolution(
        _ info: DisplayResolutionInfo,
        for displayID: CGDirectDisplayID
    ) -> Result<Void, DisplayResolutionError> {
        appliedDisplayIDs.append(displayID)
        appliedModes.append(info)
        return applyResult
    }
}
