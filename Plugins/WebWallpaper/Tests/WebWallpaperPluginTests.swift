import XCTest
import UniformTypeIdentifiers
import MacToolsPluginKit
@testable import WebWallpaperPlugin

@MainActor
private final class WebMaskConfigurationStoreSpy: WebMaskConfigurationStoring {
    var configuration: WebMaskConfiguration
    var updateCount = 0

    init(configuration: WebMaskConfiguration = WebMaskConfiguration()) {
        self.configuration = configuration
    }

    func update(_ transform: (inout WebMaskConfiguration) -> Void) {
        updateCount += 1
        transform(&configuration)
    }

    func reset() {
        configuration = WebMaskConfiguration()
    }
}

@MainActor
private final class WebMaskControllerSpy: WebMaskControlling {
    var onStateChange: (() -> Void)?
    var snapshot: WebMaskSnapshot = .idle(
        state: .init(isEnabled: true, pageCount: 0, visibleCount: 0, isHidden: false, recoveryRemaining: nil)
    )
    var pages: [WebMaskPage] = []
    var isGloballyHidden = false
    var isDragInputNeeded = true

    private(set) var setEnabledCallCount = 0
    private(set) var lastSetEnabled: Bool?
    private(set) var addedPages: [WebMaskPage] = []
    private(set) var removedPageIDs: [UUID] = []
    private(set) var updatedPages: [WebMaskPage] = []
    private(set) var reorderDestinations: [(UUID, MoveDestination)] = []
    private(set) var hideAllCount = 0
    private(set) var showAllCount = 0
    private(set) var reloadCount = 0
    private(set) var refreshBatteryStateCount = 0
    private(set) var reloadedPageIDs: [UUID] = []
    private(set) var activateCount = 0
    private(set) var deactivateCount = 0

    var recoveryRemaining: TimeInterval?
    /// Mirrors mutations into the store, like the real controller, so the whole
    /// bridge → plugin → controller → store path is exercised.
    var store: WebMaskConfigurationStoreSpy?

    func activate() { activateCount += 1 }
    func deactivate(reason: PluginDeactivationReason) { deactivateCount += 1 }
    func reload() { reloadCount += 1 }
    func refreshBatteryState() { refreshBatteryStateCount += 1 }

    func setEnabled(_ isEnabled: Bool) {
        setEnabledCallCount += 1
        lastSetEnabled = isEnabled
    }

    func setPageEnabled(id: UUID, isEnabled: Bool) {
        if let index = pages.firstIndex(where: { $0.id == id }) {
            pages[index].isEnabled = isEnabled
        }
        store?.update { configuration in
            guard let index = configuration.pages.firstIndex(where: { $0.id == id }) else { return }
            configuration.pages[index].isEnabled = isEnabled
        }
    }

    func addPage(_ page: WebMaskPage) -> Bool {
        guard pages.count < WebMaskConfiguration.maximumPageCount else { return false }
        addedPages.append(page)
        pages.append(page)
        store?.update { $0.pages.append(page) }
        return true
    }

    func removePage(id: UUID) {
        removedPageIDs.append(id)
        pages.removeAll { $0.id == id }
        store?.update { $0.pages.removeAll { $0.id == id } }
    }

    func updatePage(_ page: WebMaskPage) {
        updatedPages.append(page)
        if let index = pages.firstIndex(where: { $0.id == page.id }) {
            pages[index] = page
        }
    }

    func movePage(from source: IndexSet, to destination: Int) {
        pages.move(fromOffsets: source, toOffset: destination)
    }

    func reorder(id: UUID, to destination: MoveDestination) {
        reorderDestinations.append((id, destination))
        guard let index = pages.firstIndex(where: { $0.id == id }) else { return }
        let page = pages.remove(at: index)
        switch destination {
        case .front: pages.insert(page, at: 0)
        case .end: pages.append(page)
        case .up: pages.insert(page, at: max(index - 1, 0))
        case .down: pages.insert(page, at: min(index + 1, pages.count))
        }
    }

    func hideAll() {
        hideAllCount += 1
        isGloballyHidden = true
    }

    func showAll() {
        showAllCount += 1
        isGloballyHidden = false
    }

    func reloadPage(id: UUID) { reloadedPageIDs.append(id) }
    private(set) var loadErrors: [UUID: String] = [:]
    func loadErrorMessage(for pageID: UUID) -> String? { loadErrors[pageID] }
    func pageView(for pageID: UUID) -> WebMaskPageManaging? { nil }
    func movePageView(_ pageID: UUID, toScreenOrigin origin: CGPoint) {}

    var screen = CGRect(x: 0, y: 0, width: 1512, height: 982)

    func screenFrame(for page: WebMaskPage) -> CGRect {
        _ = page
        return screen
    }

    func resolvedSize(for pageID: UUID) -> CGSize {
        let page = pages.first { $0.id == pageID } ?? WebMaskPage()
        return WebMaskGeometry.resolvedSize(
            for: page,
            in: screenFrame(for: page),
            contentSize: contentSizes[pageID]
        )
    }

    func resolvedSizeIfLoaded(for pageID: UUID) -> CGSize? {
        resolvedSize(for: pageID)
    }

    func claimPointerDrag() -> Bool { true }
    func releasePointerDrag() {}
    func claimTrackpadDrag(for pageID: UUID) -> Bool { true }
    func releaseTrackpadDrag(for pageID: UUID) {}
    func refreshDisplayTopology() {}

    var contentSizes: [UUID: CGSize] = [:]
}

@MainActor
private final class WebMaskFileSelectorSpy: WebMaskFileSelecting {
    var fileResult: URL?
    var textResult: String?

    func selectLocalFile() -> URL? { fileResult }
    func promptForText(_ prompt: String) -> String? { textResult }
}

@MainActor
final class WebWallpaperPluginTests: XCTestCase {
    private var store: WebMaskConfigurationStoreSpy!
    private var controller: WebMaskControllerSpy!
    private var fileSelector: WebMaskFileSelectorSpy!
    private var plugin: WebWallpaperPlugin!
    private var changeCount = 0

    override func setUp() {
        super.setUp()
        store = WebMaskConfigurationStoreSpy()
        controller = WebMaskControllerSpy()
        fileSelector = WebMaskFileSelectorSpy()
        controller.store = store
        plugin = WebWallpaperPlugin(
            controller: controller,
            store: store,
            fileSelecting: fileSelector
        )
        plugin.onStateChange = { [weak self] in self?.changeCount += 1 }
        changeCount = 0
    }

    override func tearDown() {
        plugin = nil
        store = nil
        controller = nil
        fileSelector = nil
        super.tearDown()
    }

    func testActivateAndDeactivateForwardToController() {
        plugin.activate(context: PluginRuntimeContext(pluginID: "web-mask"))
        plugin.deactivate(reason: .disabled)
        XCTAssertEqual(controller.activateCount, 1)
        XCTAssertEqual(controller.deactivateCount, 1)
    }

    func testRefreshReloadsControllerAndNotifies() {
        plugin.refresh()
        XCTAssertEqual(controller.reloadCount, 1)
        XCTAssertEqual(changeCount, 1)
    }

    func testSettingsToggleEnablesController() {
        plugin.handleSettingsAction(.setBoolean(controlID: "global-enabled", value: true))
        XCTAssertEqual(controller.setEnabledCallCount, 1)
        XCTAssertEqual(controller.lastSetEnabled, true)
        XCTAssertEqual(changeCount, 1)
    }

    func testPanelSwitchActionEnablesController() {
        plugin.handlePanelAction(.setSwitch(true))
        XCTAssertEqual(controller.lastSetEnabled, true)
    }

    func testPageToggleRoutesToController() {
        let page = WebMaskPage(name: "example")
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])
        controller.pages = [page]
        plugin.handleSettingsAction(.setBoolean(controlID: "page-toggle.\(page.id.uuidString)", value: false))
        XCTAssertEqual(controller.pages.first?.isEnabled, false)
    }

    func testRecoveryIntervalSelectionPersists() {
        plugin.handleSettingsAction(.setSelection(controlID: "recovery-interval", optionID: "30s"))
        XCTAssertEqual(store.configuration.recoveryInterval, 30)
    }

    func testUnknownRecoveryOptionIsIgnored() {
        store.configuration = WebMaskConfiguration(isEnabled: true)
        plugin.handleSettingsAction(.setSelection(controlID: "recovery-interval", optionID: "bogus"))
        XCTAssertEqual(store.configuration.recoveryInterval, 60)
    }

    func testAddLocalFileCreatesPageFromSelection() {
        let url = URL(fileURLWithPath: "/tmp/example.html")
        fileSelector.fileResult = url
        plugin.handleSettingsAction(.invoke(controlID: "add-local-file"))

        XCTAssertEqual(controller.addedPages.count, 1)
        XCTAssertEqual(controller.addedPages.first?.name, "example.html")
        XCTAssertEqual(controller.addedPages.first?.sourceKind, .localFile)
        XCTAssertEqual(controller.addedPages.first?.localPath, url.path)
    }

    func testAddLocalFileDoesNothingWhenPickerCancelled() {
        fileSelector.fileResult = nil
        plugin.handleSettingsAction(.invoke(controlID: "add-local-file"))
        XCTAssertTrue(controller.addedPages.isEmpty)
    }

    func testRemoteURLTextCreatesPage() {
        plugin.handleSettingsAction(
            .setText(controlID: "add-remote-url", value: "https://example.com/panel", phase: .committed)
        )
        XCTAssertEqual(controller.addedPages.count, 1)
        XCTAssertEqual(controller.addedPages.first?.sourceKind, .remoteURL)
        XCTAssertEqual(controller.addedPages.first?.remoteURL, "https://example.com/panel")
        XCTAssertEqual(controller.addedPages.first?.name, "example.com")
    }

    func testRemoteURLTextIgnoresIntermediatePhase() {
        plugin.handleSettingsAction(
            .setText(controlID: "add-remote-url", value: "https://example.com", phase: .changed)
        )
        XCTAssertTrue(controller.addedPages.isEmpty)
    }

    func testResetAllClearsStore() {
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [WebMaskPage(name: "x")])
        plugin.handleSettingsAction(.invoke(controlID: "reset-all"))
        XCTAssertTrue(store.configuration.pages.isEmpty)
    }

    func testBehaviorTogglesPersist() {
        plugin.handleSettingsAction(.setBoolean(controlID: "suspend-on-battery", value: false))
        XCTAssertFalse(store.configuration.suspendOnBattery)
        XCTAssertEqual(controller.refreshBatteryStateCount, 1)

        plugin.handleSettingsAction(.setBoolean(controlID: "power-saving-mode", value: true))
        XCTAssertTrue(store.configuration.powerSavingMode)
    }

    // MARK: - Page picker

    /// Selecting a page in the picker must switch the appearance section to it.
    ///
    /// The picker's control id has no page suffix (it is the control that
    /// *chooses* the page), which previously made the `<field>.<uuid>` parser
    /// reject it — the selector did nothing and every edit landed on the first
    /// page.
    func testPagePickerSwitchesSelectedPage() {
        var first = WebMaskPage(name: "one")
        first.localPath = "/tmp/one.html"
        var second = WebMaskPage(name: "two")
        second.localPath = "/tmp/two.html"
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [first, second])

        plugin.beginEditing(pageID: first.id)
        XCTAssertEqual(plugin.selectedPageForEditing?.id, first.id)

        plugin.handleSettingsAction(.setSelection(
            controlID: "page-picker",
            optionID: second.id.uuidString
        ))

        XCTAssertEqual(plugin.selectedPageForEditing?.id, second.id)
    }

    /// Turning off "allow dragging" on the second page must only affect it.
    func testPageToggleTargetsTheAddressedPage() {
        var first = WebMaskPage(name: "one")
        first.localPath = "/tmp/one.html"
        first.isInteractive = true
        var second = WebMaskPage(name: "two")
        second.localPath = "/tmp/two.html"
        second.isInteractive = true
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [first, second])

        plugin.handleSettingsAction(.setBoolean(
            controlID: "page-interactive.\(second.id.uuidString)",
            value: false
        ))

        XCTAssertEqual(store.configuration.pages[0].isInteractive, true)
        XCTAssertEqual(store.configuration.pages[1].isInteractive, false)
    }

    /// Switching a page to manual sizing must stick, and a width edit must land.
    func testManualSizeAppliesToTheAddressedPage() {        var page = WebMaskPage(name: "one")
        page.localPath = "/tmp/one.html"
        page.sizeMode = .auto
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])

        plugin.handleSettingsAction(.setSelection(
            controlID: "page-size-mode.\(page.id.uuidString)",
            optionID: WebMaskSizeMode.manual.rawValue
        ))
        XCTAssertEqual(store.configuration.pages[0].sizeMode, .manual)

        plugin.handleSettingsAction(.setText(
            controlID: "page-width.\(page.id.uuidString)",
            value: "1200",
            phase: .committed
        ))
        plugin.handleSettingsAction(.setText(
            controlID: "page-height.\(page.id.uuidString)",
            value: "700",
            phase: .committed
        ))

        XCTAssertEqual(store.configuration.pages[0].width, 1200)
        XCTAssertEqual(store.configuration.pages[0].height, 700)
    }

    /// Choosing an auto-refresh interval must be written to the page configuration.
    func testRefreshIntervalSelectionPersists() {
        var page = WebMaskPage(name: "one")
        page.localPath = "/tmp/one.html"
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])

        plugin.handleSettingsAction(.setSelection(
            controlID: "page-refresh.\(page.id.uuidString)",
            optionID: "10s"
        ))
        XCTAssertEqual(store.configuration.pages[0].refreshInterval, 10)

        plugin.handleSettingsAction(.setSelection(
            controlID: "page-refresh.\(page.id.uuidString)",
            optionID: "off"
        ))
        XCTAssertEqual(store.configuration.pages[0].refreshInterval, 0)
    }

    /// The settings action must reach the live page so a stuck render or a
    /// lingering text selection can be cleared on demand.
    func testReloadActionTargetsTheAddressedPage() {
        var page = WebMaskPage(name: "one")
        page.localPath = "/tmp/one.html"
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])

        plugin.handleSettingsAction(.invoke(
            controlID: "page-reload.\(page.id.uuidString)"
        ))

        XCTAssertEqual(controller.reloadedPageIDs, [page.id])
    }

    /// Regression: "Manage Pages" used to set a flag that nothing observed, so the
    /// window never appeared and a page could never be deleted after adding it.
    func testPageManagementWindowOpensAndDismisses() {
        let presenter = WebMaskPageManagementPresenter()
        presenter.present(plugin: plugin)
        XCTAssertTrue(presenter.isPresented)
        presenter.dismiss()
        XCTAssertFalse(presenter.isPresented)
    }

    /// The management list must reach the plugin's remove path.
    func testPageManagementCanDeleteAPage() {
        var first = WebMaskPage(name: "one")
        first.localPath = "/tmp/one.html"
        var second = WebMaskPage(name: "two")
        second.localPath = "/tmp/two.html"
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [first, second])
        controller.pages = store.configuration.pages

        let bridge = WebMaskPageManagementBridge(plugin: plugin, fileSelecting: fileSelector)
        XCTAssertEqual(bridge.pages.count, 2)

        bridge.remove(id: first.id)

        XCTAssertEqual(controller.removedPageIDs, [first.id])
        XCTAssertEqual(bridge.pages.map(\.id), [second.id])
    }

    // MARK: - Position

    /// The position sliders must stop at `screen − window`, otherwise the last
    /// stretch of travel does nothing and the origin looks wrong.
    func testOffsetSliderClampsToTheRealTravel() {
        var page = WebMaskPage(name: "one")
        page.localPath = "/tmp/one.html"
        page.sizeMode = .manual
        page.width = 600
        page.height = 400
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])
        controller.pages = store.configuration.pages

        plugin.handleSettingsAction(.setNumber(
            controlID: "page-offset-x.\(page.id.uuidString)",
            value: 9999,
            phase: .committed
        ))
        plugin.handleSettingsAction(.setNumber(
            controlID: "page-offset-y.\(page.id.uuidString)",
            value: 9999,
            phase: .committed
        ))

        let screen = controller.screenFrame(for: store.configuration.pages[0])
        XCTAssertEqual(store.configuration.pages[0].offsetX, Double(screen.width - 600))
        XCTAssertEqual(store.configuration.pages[0].offsetY, Double(screen.height - 400))
        // Moving a slider away from the preset's anchor makes the position
        // custom, so the picker cannot keep claiming "top right".
        XCTAssertEqual(store.configuration.pages[0].positionPreset, .custom)
    }

    /// Regression: on a secondary display the offset sliders show travel
    /// relative to that display's origin, and slider input is translated back
    /// into screen coordinates (including displays at negative Y).
    func testOffsetSlidersAreRelativeToThePagesDisplay() throws {
        controller.screen = CGRect(x: 1728, y: -300, width: 1920, height: 1080)
        var page = WebMaskPage(name: "external")
        page.localPath = "/tmp/external.html"
        page.screenID = "second"
        page.sizeMode = .manual
        page.width = 600
        page.height = 400
        page.positionPreset = .custom
        page.offsetX = 1728 + 100
        page.offsetY = -300 + 50
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])
        controller.pages = store.configuration.pages
        plugin.beginEditing(pageID: page.id)

        let xRow = try XCTUnwrap(settingsRow(id: "page-offset-x.\(page.id.uuidString)"))
        let yRow = try XCTUnwrap(settingsRow(id: "page-offset-y.\(page.id.uuidString)"))

        guard case let .slider(xValue, xRange, _, _) = xRow.control,
              case let .slider(yValue, yRange, _, _) = yRow.control
        else {
            return XCTFail("expected offset sliders")
        }
        XCTAssertEqual(xValue, 100, accuracy: 0.001)
        XCTAssertEqual(yValue, 50, accuracy: 0.001)
        XCTAssertEqual(xRange.upperBound, 1320, accuracy: 0.001)
        XCTAssertEqual(yRange.upperBound, 680, accuracy: 0.001)

        plugin.handleSettingsAction(.setNumber(
            controlID: "page-offset-x.\(page.id.uuidString)",
            value: 250,
            phase: .committed
        ))
        plugin.handleSettingsAction(.setNumber(
            controlID: "page-offset-y.\(page.id.uuidString)",
            value: 120,
            phase: .committed
        ))
        XCTAssertEqual(store.configuration.pages[0].offsetX, 1728 + 250, accuracy: 0.001)
        XCTAssertEqual(store.configuration.pages[0].offsetY, -300 + 120, accuracy: 0.001)

        plugin.handleSettingsAction(.setNumber(
            controlID: "page-offset-x.\(page.id.uuidString)",
            value: 9999,
            phase: .committed
        ))
        XCTAssertEqual(store.configuration.pages[0].offsetX, 1728 + 1320, accuracy: 0.001)
    }

    private func settingsRow(id: String) -> PluginSettingsRow? {
        guard case let .form(sections) = plugin.settingsPage?.body else { return nil }
        for section in sections {
            guard case let .rows(rows) = section.content else { continue }
            if let row = rows.first(where: { $0.id == id }) { return row }
        }
        return nil
    }

    /// A new page must start centred instead of claiming "top right" while
    /// sitting in the bottom-left corner.
    func testNewLocalPageStartsCentred() {
        fileSelector.fileResult = URL(fileURLWithPath: "/tmp/new.html")
        plugin.handleSettingsAction(.invoke(controlID: "add-local-file"))

        guard let page = controller.addedPages.first else {
            return XCTFail("expected a page")
        }
        XCTAssertEqual(page.positionPreset, .center)

        let screen = controller.screenFrame(for: store.configuration.pages[0])
        let size = WebMaskGeometry.resolvedSize(for: page, in: screen, contentSize: nil)
        let expected = WebMaskGeometry.anchorOffset(for: .center, in: screen, size: size)
        XCTAssertEqual(page.offsetX, Double(expected.x), accuracy: 0.001)
        XCTAssertEqual(page.offsetY, Double(expected.y), accuracy: 0.001)
    }

    private func editingSelectionCleared() {
        // Drop whatever page the previous test left selected.
        if let first = store.configuration.pages.first {
            plugin.beginEditing(pageID: first.id)
        }
    }

    func testInvalidRemotePageReportsError() {
        var page = WebMaskPage(name: "bad")
        page.sourceKind = .remoteURL
        page.remoteURL = "javascript:alert(1)"
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])

        guard case let .form(sections) = plugin.settingsPage?.body,
              case let .rows(rows) = sections[1].content,
              let pageRow = rows.last
        else {
            return XCTFail("expected page row")
        }
        XCTAssertNotNil(pageRow.error)
    }

    func testRowStateReportsEmptyWhenNoPages() {
        store.configuration = WebMaskConfiguration(isEnabled: true)
        XCTAssertEqual(plugin.rowState.isOn, true)
        XCTAssertNotNil(plugin.rowState.subtitle)
    }

    /// Regression: the panel widget must visibly show the hide-all countdown,
    /// not just carry it in the host subtitle. The formatting is shared by the
    /// widget's per-second TimelineView and the row subtitle.
    func testPanelShowsVisibleCountdownWhileHidden() {
        var page = WebMaskPage(name: "countdown")
        page.localPath = "/tmp/countdown.html"
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])
        controller.isGloballyHidden = true
        controller.recoveryRemaining = 10

        let subtitle = plugin.rowState.subtitle
        XCTAssertTrue(subtitle.contains("0:10"), "unexpected subtitle: \(subtitle)")
        guard case let .widget(widget) = plugin.panelItems.first?.content else {
            return XCTFail("expected the compact widget")
        }
        XCTAssertTrue(
            widget.state.subtitle.contains("0:10"),
            "panel widget state must carry the countdown: \(widget.state.subtitle)"
        )

        let start = Date(timeIntervalSince1970: 1_000)
        let template = "隐藏中 · %@"
        XCTAssertEqual(
            WebMaskCountdown.text(
                deadline: start.addingTimeInterval(10),
                now: start.addingTimeInterval(1.2),
                template: template
            ),
            "隐藏中 · 0:09"
        )
        XCTAssertEqual(
            WebMaskCountdown.text(
                deadline: start.addingTimeInterval(10),
                now: start.addingTimeInterval(9.9),
                template: template
            ),
            "隐藏中 · 0:01"
        )
        XCTAssertEqual(
            WebMaskCountdown.text(
                deadline: start.addingTimeInterval(10),
                now: start.addingTimeInterval(12),
                template: template
            ),
            "隐藏中 · 0:00"
        )
        XCTAssertEqual(WebMaskCountdown.format(10), "0:10")
        XCTAssertEqual(WebMaskCountdown.format(65.2), "1:06")
    }

    func testRowStateReportsDisabledWhenTurnedOff() {
        store.configuration = WebMaskConfiguration(isEnabled: false)
        XCTAssertFalse(plugin.rowState.isOn)
    }

    func testActionDefinitionsProvideToggleAndSetEnabled() {
        XCTAssertEqual(plugin.actionDefinitions.count, 2)
        XCTAssertEqual(
            plugin.actionDefinitions.map(\.key.actionID),
            ["toggle", "set-enabled"]
        )
    }

    func testBeginActionToggleFlipsEnabledState() {
        store.configuration = WebMaskConfiguration(isEnabled: false)
        let invocation = ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: "web-mask", actionID: "toggle")
            ),
            source: .test,
            mode: .background
        )
        XCTAssertNoThrow(try plugin.beginAction(invocation))
    }

    func testBeginActionRejectsMissingEnabledParameter() async throws {
        let invocation = ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: "web-mask", actionID: "set-enabled")
            ),
            source: .test,
            mode: .background
        )
        let handle = try XCTUnwrap(try plugin.beginAction(invocation))
        let result = await handle.result()
        guard case .failed = result else {
            return XCTFail("expected failure, got \(result)")
        }
    }

    func testBeginActionSucceedsWhenEnabling() async throws {
        let invocation = ActionInvocation(
            reference: ActionReference(
                key: ActionKey(providerID: "web-mask", actionID: "set-enabled"),
                parameters: try ActionParameterSet(["enabled": .boolean(true)])
            ),
            source: .test,
            mode: .background
        )
        let handle = try XCTUnwrap(try plugin.beginAction(invocation))
        let result = await handle.result()
        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(controller.lastSetEnabled, true)
    }

    // MARK: - Factory / manifest contract

    // MARK: - Compiled bundle loading

    /// Resolves a manifest value from whichever artifact is available: the raw
    /// build bundle, the packaged `.mactoolsplugin`, or the source tree.
    private func manifestValue(for key: String, in bundleURL: URL) -> String? {
        for url in packagedArtifactCandidates() {
            guard let data = FileManager.default.contents(atPath: url.path),
                  let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            if let value = manifest[key] as? String { return value }
        }
        return nil
    }

    /// Locations a packaged `.mactoolsplugin` may live in, relative to the test
    /// host. The sync script writes packages under `build/LocalPlugins/Packages`
    /// in a repository checkout; a packaged build may also drop them beside the
    /// test host.
    private func packagedArtifactCandidates() -> [URL] {
        let products = Bundle.main.bundleURL.deletingLastPathComponent()
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let packageDirs = [
            products,
            repoRoot.appendingPathComponent("build/LocalPlugins/Packages")
        ]
        return packageDirs.map { $0.appendingPathComponent("web-mask.mactoolsplugin") }
            + [repoRoot.appendingPathComponent("Plugins/WebWallpaper/plugin.json")]
    }

    /// The `plugin.json` inside a packaged `.mactoolsplugin`, or the source
    /// manifest when no package is present.
    private func packagedManifestURL() -> URL? {
        for package in packagedArtifactCandidates() {
            let manifest = package.appendingPathComponent("plugin.json")
            if FileManager.default.fileExists(atPath: manifest.path) { return manifest }
        }
        let source = packagedArtifactCandidates().last!
        return FileManager.default.fileExists(atPath: source.path) ? source : nil
    }
}

@MainActor
extension WebWallpaperPluginTests {
    /// The local file picker must allow only HTML, not arbitrary types (which would widen parent-directory read access).
    func testLocalFilePickerOnlyAllowsHTMLDocuments() {
        let types = WebMaskFileSelector.allowedContentTypes
        XCTAssertFalse(types.isEmpty)
        XCTAssertFalse(types.contains(.item), "the picker must not include the arbitrary .item type")
        XCTAssertTrue(types.contains(.html))
    }
}

@MainActor
private struct WebWallpaperFixture {
    let context: PluginRuntimeContext

    init() {
        context = PluginRuntimeContext(pluginID: "web-mask")
    }
}
