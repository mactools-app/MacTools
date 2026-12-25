import XCTest
import MacToolsPluginKit
@testable import WebWallpaperPlugin

@MainActor
final class WebMaskConfigurationTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private var suiteName: String!
    private var storage: UserDefaultsPluginStorage!
    private var store: WebMaskConfigurationStore!

    override func setUp() {
        super.setUp()
        suiteName = "web-mask.tests.\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: suiteName)
        storage = UserDefaultsPluginStorage(pluginID: "web-mask", userDefaults: userDefaults)
        store = WebMaskConfigurationStore(storage: storage)
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: suiteName)
        userDefaults = nil
        storage = nil
        store = nil
        super.tearDown()
    }

    func testDefaultsAreDisabledWithNoPages() {
        let configuration = store.configuration
        XCTAssertFalse(configuration.isEnabled)
        XCTAssertTrue(configuration.pages.isEmpty)
        XCTAssertEqual(configuration.recoveryInterval, 60)
        XCTAssertEqual(WebMaskConfiguration.maximumPageCount, 15)
    }

    func testCorruptedDataFallsBackToDefaults() {
        userDefaults.set(Data("not json".utf8), forKey: "plugin.web-mask.web-mask.configuration")
        let configuration = WebMaskConfiguration.decode(
            from: userDefaults.data(forKey: "plugin.web-mask.web-mask.configuration")
        )
        XCTAssertFalse(configuration.isEnabled)
        XCTAssertTrue(configuration.pages.isEmpty)
    }

    func testNilDataFallsBackToDefaults() {
        let configuration = WebMaskConfiguration.decode(from: nil)
        XCTAssertTrue(configuration.pages.isEmpty)
    }

    func testNormalizeClampsPageCountToMaximum() {
        var configuration = WebMaskConfiguration()
        configuration.pages = (0 ..< 40).map { index in
            WebMaskPage(name: "page-\(index)")
        }
        configuration.normalize()
        XCTAssertEqual(configuration.pages.count, WebMaskConfiguration.maximumPageCount)
    }

    func testNormalizeClampsDimensionsAndOpacity() {
        var page = WebMaskPage()
        page.width = -50
        page.height = 99_999
        page.opacity = 5
        page.refreshInterval = -10

        var configuration = WebMaskConfiguration()
        configuration.pages = [page]
        configuration.normalize()

        let normalized = configuration.pages[0]
        // The lower bound is the smallest size the page view can render, so a
        // persisted value never fails view creation after a reload.
        XCTAssertEqual(WebMaskPage.minimumSize, 60)
        XCTAssertEqual(normalized.width, WebMaskPage.minimumSize)
        XCTAssertEqual(normalized.height, WebMaskPage.maximumSize)
        XCTAssertEqual(normalized.opacity, 1)
        XCTAssertEqual(normalized.refreshInterval, 0)
    }

    func testRecoveryIntervalsCoverImmediateThroughNever() {
        let ids = WebMaskConfiguration.recoveryIntervals.map(\.id)
        XCTAssertEqual(
            ids,
            ["immediate", "10s", "30s", "1m", "5m", "10m", "15m", "30m", "never"]
        )
        XCTAssertEqual(WebMaskConfiguration.recoveryIntervals.last?.seconds, -1)
    }

    func testStoreRoundTripsPages() {
        var page = WebMaskPage(name: "example", isEnabled: true)
        page.sourceKind = .localFile
        page.localPath = "/tmp/example.html"

        var configuration = WebMaskConfiguration()
        configuration.isEnabled = true
        configuration.pages = [page]
        store.configuration = configuration

        let reloaded = store.configuration
        XCTAssertTrue(reloaded.isEnabled)
        XCTAssertEqual(reloaded.pages.count, 1)
        XCTAssertEqual(reloaded.pages[0].name, "example")
        XCTAssertEqual(reloaded.pages[0].localPath, "/tmp/example.html")
    }

    func testResetClearsConfiguration() {
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [WebMaskPage(name: "x")])
        store.reset()
        XCTAssertFalse(store.configuration.isEnabled)
        XCTAssertTrue(store.configuration.pages.isEmpty)
    }

    /// Regression: the store must persist through the runtime context's
    /// injected storage rather than always falling back to standard defaults.
    func testStoreDefaultsToContextStorage() throws {
        let context = PluginRuntimeContext(pluginID: "web-mask", storage: storage)
        let contextStore = WebMaskConfigurationStore(context: context)
        var page = WebMaskPage(name: "context-page")
        page.localPath = "/tmp/context-page.html"
        contextStore.configuration = WebMaskConfiguration(isEnabled: true, pages: [page])

        let data = try XCTUnwrap(storage.data(forKey: "web-mask.configuration"))
        let persisted = WebMaskConfiguration.decode(from: data)
        XCTAssertTrue(persisted.isEnabled)
        XCTAssertEqual(persisted.pages.map(\.name), ["context-page"])
        XCTAssertEqual(WebMaskConfigurationStore(context: context).configuration.pages, persisted.pages)
    }

    func testActionShortcutSettingsExposeCanonicalActionsAndPlacement() throws {
        let context = PluginRuntimeContext(pluginID: "web-mask", storage: storage)
        let plugin = WebWallpaperPlugin(context: context, store: store)

        let shortcutProvider: any PluginActionShortcutSettingsProviding = plugin
        let configuration = shortcutProvider.actionShortcutSettingsConfiguration
        XCTAssertFalse(configuration.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertFalse(configuration.systemImage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertEqual(configuration.actionIDs, ["toggle", "set-enabled"])
        XCTAssertEqual(configuration.placementAfterSectionID, "global")

        let definedActionIDs = Set(plugin.actionDefinitions.map(\.key.actionID))
        XCTAssertTrue(configuration.actionIDs.isSubset(of: definedActionIDs))

        let catalogEntries = plugin.actionCatalogEntries
        XCTAssertEqual(catalogEntries.count, 3)
        XCTAssertEqual(Set(catalogEntries.map(\.reference.key.actionID)), configuration.actionIDs)
        XCTAssertEqual(Set(catalogEntries.map(\.title)).count, 3)

        let setEnabledStates = catalogEntries
            .filter { $0.reference.key.actionID == "set-enabled" }
            .compactMap { entry -> Bool? in
                guard case let .boolean(value)? = entry.reference.parameters["enabled"] else { return nil }
                return value
            }
        XCTAssertEqual(Set(setEnabledStates), [true, false])

        let page = try XCTUnwrap(plugin.settingsPage)
        try PluginSettingsValidator.validate(page)
        guard case let .form(sections) = page.body else {
            return XCTFail("expected form settings page")
        }
        XCTAssertTrue(sections.contains { $0.id == configuration.placementAfterSectionID && $0.isVisible })
    }

    func testSettingsSearchEnrichesDeclarativeRowsWithoutDuplicatingThem() throws {
        var sample = WebMaskPage(name: "clock")
        sample.sourceKind = .localFile
        sample.localPath = "/tmp/clock.html"
        sample.sizeMode = .manual
        store.configuration = WebMaskConfiguration(isEnabled: true, pages: [sample])

        let context = PluginRuntimeContext(pluginID: "web-mask", storage: storage)
        let plugin = WebWallpaperPlugin(context: context, store: store)
        let page = try XCTUnwrap(plugin.settingsPage)
        try PluginSettingsValidator.validate(page)

        guard case let .form(sections) = page.body else {
            return XCTFail("expected form settings page")
        }

        let declarativeRows = sections.flatMap { section -> [PluginSettingsRow] in
            guard case let .rows(rows) = section.content else { return [] }
            return rows
        }
        let declarativeRowIDs = Set(declarativeRows.map(\.id))

        for row in declarativeRows {
            XCTAssertFalse(row.keywords.isEmpty, "declarative row \(row.id) should declare search keywords")
            XCTAssertNotNil(row.systemImage, "declarative row \(row.id) should declare a system image")
        }

        let searchProvider: any PluginSettingsSearchProviding = plugin
        let searchEntries = searchProvider.settingsSearchEntries
        XCTAssertEqual(
            searchEntries.map(\.id),
            [PluginActionShortcutSettingsConfiguration.settingsSearchEntryID]
        )
        XCTAssertTrue(
            declarativeRowIDs.isDisjoint(with: Set(searchEntries.map(\.id))),
            "settingsSearchEntries must not duplicate declarative form rows"
        )
    }
}

@MainActor
final class WebMaskPageTests: XCTestCase {
    func testLocalFileResolvesURL() {
        var page = WebMaskPage()
        page.sourceKind = .localFile
        page.localPath = "/tmp/index.html"
        XCTAssertEqual(page.resolvedURL, URL(fileURLWithPath: "/tmp/index.html"))
    }

    func testEmptyLocalPathDoesNotResolve() {
        var page = WebMaskPage()
        page.sourceKind = .localFile
        page.localPath = ""
        XCTAssertNil(page.resolvedURL)
    }

    func testRemoteURLRequiresAllowedSchemeAndHost() {
        var page = WebMaskPage()
        page.sourceKind = .remoteURL

        page.remoteURL = "https://example.com/panel"
        XCTAssertEqual(page.resolvedURL?.absoluteString, "https://example.com/panel")

        // Plain HTTP is limited to localhost, loopback, and private literals; public domains require HTTPS.
        page.remoteURL = "http://example.com/panel"
        XCTAssertNil(page.resolvedURL)

        page.remoteURL = "http://127.0.0.1:8080/panel"
        XCTAssertNotNil(page.resolvedURL)

        page.remoteURL = "javascript:alert(1)"
        XCTAssertNil(page.resolvedURL)

        page.remoteURL = "https://"
        XCTAssertNil(page.resolvedURL)

        page.remoteURL = "not a url"
        XCTAssertNil(page.resolvedURL)
    }

    func testDisplayTitleFallsBackToPath() {
        var page = WebMaskPage()
        page.name = ""
        page.localPath = "/tmp/short.html"
        XCTAssertEqual(page.displayTitle, "/tmp/short.html")

        page.name = "自定义"
        XCTAssertEqual(page.displayTitle, "自定义")
    }

    func testEnabledPagesFiltersDisabled() {
        var configuration = WebMaskConfiguration()
        var enabled = WebMaskPage(name: "on")
        enabled.isEnabled = true
        var disabled = WebMaskPage(name: "off")
        disabled.isEnabled = false
        configuration.pages = [enabled, disabled]

        XCTAssertEqual(configuration.enabledPages.map(\.name), ["on"])
    }
}

final class WebMaskGeometryTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    func testTopRightAnchorRespectsSize() {
        let anchor = WebMaskGeometry.anchorOffset(
            for: .topRight,
            in: screen,
            size: CGSize(width: 400, height: 300)
        )
        XCTAssertEqual(anchor, CGPoint(x: 1520, y: 780))
    }

    func testBottomLeftAnchor() {
        let anchor = WebMaskGeometry.anchorOffset(
            for: .bottomLeft,
            in: screen,
            size: CGSize(width: 200, height: 100)
        )
        XCTAssertEqual(anchor, CGPoint(x: 0, y: 0))
    }

    func testCenterAnchorIsScreenCentre() {
        let size = CGSize(width: 400, height: 400)
        let anchor = WebMaskGeometry.anchorOffset(for: .center, in: screen, size: size)
        XCTAssertEqual(anchor.x + size.width / 2, screen.midX, accuracy: 0.001)
        XCTAssertEqual(anchor.y + size.height / 2, screen.midY, accuracy: 0.001)
    }

    func testAutoModeUsesContentSize() {
        var page = WebMaskPage()
        page.sizeMode = .auto
        page.width = 400
        page.height = 300
        page.positionPreset = .topLeft

        let placement = WebMaskGeometry.frame(
            for: page,
            in: screen,
            contentSize: CGSize(width: 250, height: 180)
        )
        XCTAssertEqual(placement.frame.size, CGSize(width: 250, height: 180))
    }

    func testAutoModeFallsBackWhenContentSizeMissing() {
        var page = WebMaskPage()
        page.sizeMode = .auto
        page.width = 400
        page.height = 300

        let placement = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
        XCTAssertEqual(placement.frame.size, CGSize(width: 400, height: 300))
    }

    func testOversizedWindowIsNarrowedToScreen() {
        var page = WebMaskPage()
        page.sizeMode = .manual
        page.width = 3000
        page.height = 3000

        let placement = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
        XCTAssertEqual(placement.frame.width, 1920)
        XCTAssertEqual(placement.frame.height, 1080)
        XCTAssertEqual(placement.frame.origin, .zero)
    }

    /// A negative offset is clamped to the screen edge, so the mask never
    /// leaves the display.
    func testNegativeOffsetClampsToScreenEdge() {
        var page = WebMaskPage()
        page.sizeMode = .manual
        page.width = 200
        page.height = 100
        page.positionPreset = .custom
        page.offsetX = -500
        page.offsetY = -500

        let placement = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
        XCTAssertEqual(placement.frame.minX, screen.minX, accuracy: 0.001)
        XCTAssertEqual(placement.frame.minY, screen.minY, accuracy: 0.001)
        XCTAssertTrue(placement.isClamped)
    }

    func testAllPresetAnchorsProduceDistinctOrigins() {
        // `custom` is a drag-result state rather than a user-selectable anchor,
        // so only the picker cases are expected to be distinct.
        var origins: Set<String> = []
        let size = CGSize(width: 200, height: 100)
        for preset in WebMaskPositionPreset.pickerCases {
            let anchor = WebMaskGeometry.anchorOffset(for: preset, in: screen, size: size)
            origins.insert("\(Int(anchor.x)),\(Int(anchor.y))")
        }
        XCTAssertEqual(origins.count, WebMaskPositionPreset.pickerCases.count)
    }

    /// `custom` is an absolute placement written by a completed drag, so the
    /// stored offset is used verbatim as the window origin.
    func testCustomPresetUsesStoredOrigin() {
        var page = WebMaskPage()
        page.sizeMode = .manual
        page.width = 400
        page.height = 400
        page.positionPreset = .custom
        page.offsetX = 321
        page.offsetY = 123

        let placement = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
        XCTAssertEqual(placement.frame.origin.x, 321, accuracy: 0.001)
        XCTAssertEqual(placement.frame.origin.y, 123, accuracy: 0.001)
    }

    /// The offset is an absolute bottom-left origin, so a valid value is used
    /// verbatim — no preset anchor is added on top of it.
    func testOffsetIsAnAbsoluteOrigin() {
        var page = WebMaskPage()
        page.sizeMode = .manual
        page.width = 400
        page.height = 400
        page.positionPreset = .topRight
        page.offsetX = 200
        page.offsetY = 150

        let placement = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
        XCTAssertEqual(placement.frame.origin.x, 200, accuracy: 0.001)
        XCTAssertEqual(placement.frame.origin.y, 150, accuracy: 0.001)
    }

    /// Positions are clamped inside the screen, so the sliders never need a
    /// negative range (whose negative half used to do nothing).
    func testOffsetIsClampedInsideTheScreen() {
        var page = WebMaskPage()
        page.sizeMode = .manual
        page.width = 400
        page.height = 400
        page.positionPreset = .custom
        page.offsetX = -500
        page.offsetY = -500

        let placement = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
        XCTAssertEqual(placement.frame.origin.x, screen.minX, accuracy: 0.001)
        XCTAssertEqual(placement.frame.origin.y, screen.minY, accuracy: 0.001)
        XCTAssertTrue(placement.isClamped)
    }

    /// Every preset must land fully inside the screen.
    func testEveryPresetStaysInsideTheScreen() {
        for preset in WebMaskPositionPreset.pickerCases {
            var page = WebMaskPage()
            page.sizeMode = .manual
            page.width = 400
            page.height = 300
            let size = CGSize(width: 400, height: 300)
            let anchor = WebMaskGeometry.anchorOffset(for: preset, in: screen, size: size)
            page.positionPreset = .custom
            page.offsetX = Double(anchor.x)
            page.offsetY = Double(anchor.y)

            let placement = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
            XCTAssertGreaterThanOrEqual(placement.frame.minX, screen.minX, "\(preset) left edge")
            XCTAssertGreaterThanOrEqual(placement.frame.minY, screen.minY, "\(preset) bottom edge")
            XCTAssertLessThanOrEqual(placement.frame.maxX, screen.maxX, "\(preset) right edge")
            XCTAssertLessThanOrEqual(placement.frame.maxY, screen.maxY, "\(preset) top edge")
        }
    }

    /// Every preset, on several window sizes, must satisfy three properties:
    /// the anchor places the window exactly, offset `0` is the screen's
    /// bottom-left corner, and offset `screen − size` is the top-right corner.
    /// Together these guarantee the position sliders cover the entire screen
    /// after any preset has been chosen.
    func testPresetAnchorsAndFullSliderTravel() {
        let screens = [
            CGRect(x: 0, y: 0, width: 1512, height: 982),
            CGRect(x: 0, y: 0, width: 1920, height: 1080),
        ]
        let sizes = [
            CGSize(width: 400, height: 300),
            CGSize(width: 900, height: 600),
            CGSize(width: 120, height: 80),
            CGSize(width: 1512, height: 982),
        ]

        for screen in screens {
            for size in sizes {
                let travel = CGPoint(
                    x: max(screen.width - size.width, 0),
                    y: max(screen.height - size.height, 0)
                )
                for preset in WebMaskPositionPreset.pickerCases {
                    let anchor = WebMaskGeometry.anchorOffset(
                        for: preset,
                        in: screen,
                        size: size
                    )
                    XCTAssertGreaterThanOrEqual(anchor.x, screen.minX, "\(preset) \(size) left")
                    XCTAssertGreaterThanOrEqual(anchor.y, screen.minY, "\(preset) \(size) bottom")
                    XCTAssertLessThanOrEqual(anchor.x, travel.x, "\(preset) \(size) right")
                    XCTAssertLessThanOrEqual(anchor.y, travel.y, "\(preset) \(size) top")

                    var page = WebMaskPage()
                    page.sizeMode = .manual
                    page.width = Double(size.width)
                    page.height = Double(size.height)

                    page.offsetX = Double(anchor.x)
                    page.offsetY = Double(anchor.y)
                    let anchored = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
                    XCTAssertEqual(anchored.frame.origin, anchor, "\(preset) \(size) anchor")
                    XCTAssertFalse(anchored.isClamped, "\(preset) \(size) anchor clamped")

                    page.offsetX = 0
                    page.offsetY = 0
                    let origin = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
                    XCTAssertEqual(origin.frame.origin, CGPoint(x: screen.minX, y: screen.minY))

                    page.offsetX = Double(travel.x)
                    page.offsetY = Double(travel.y)
                    let far = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
                    XCTAssertEqual(far.frame.maxX, screen.maxX, accuracy: 0.001)
                    XCTAssertEqual(far.frame.maxY, screen.maxY, accuracy: 0.001)
                }
            }
        }
    }

    /// An auto-sized page must use its measured content size for both the
    /// anchor and the travel range, so a preset lands where the sliders say.
    func testAutoSizeTravelUsesMeasuredContentSize() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let content = CGSize(width: 600, height: 400)
        var page = WebMaskPage()
        page.sizeMode = .auto
        page.width = 1200
        page.height = 1200

        let size = WebMaskGeometry.resolvedSize(for: page, in: screen, contentSize: content)
        XCTAssertEqual(size, content)

        let anchor = WebMaskGeometry.anchorOffset(for: .topRight, in: screen, size: size)
        XCTAssertEqual(anchor, CGPoint(x: 912, y: 582))
    }

    /// Changing the size must not move the bottom-left corner.
    func testResizingKeepsTheOrigin() {
        var page = WebMaskPage()
        page.sizeMode = .manual
        page.width = 400
        page.height = 300
        page.positionPreset = .custom
        page.offsetX = 120
        page.offsetY = 90

        let before = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
        page.width = 700
        page.height = 500
        let after = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)

        XCTAssertEqual(after.frame.origin.x, before.frame.origin.x, accuracy: 0.001)
        XCTAssertEqual(after.frame.origin.y, before.frame.origin.y, accuracy: 0.001)
    }

    /// A dragged window must not change the page's configured size.
    func testCustomPresetKeepsConfiguredSize() {
        var page = WebMaskPage()
        page.sizeMode = .manual
        page.width = 1200
        page.height = 800
        page.positionPreset = .custom
        page.offsetX = 100
        page.offsetY = 200

        let placement = WebMaskGeometry.frame(for: page, in: screen, contentSize: nil)
        XCTAssertEqual(placement.frame.width, 1200, accuracy: 0.001)
        XCTAssertEqual(placement.frame.height, 800, accuracy: 0.001)
    }
}
