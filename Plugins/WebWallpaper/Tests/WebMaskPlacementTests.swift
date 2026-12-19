import XCTest
@testable import WebWallpaperPlugin

/// Placement rules: which surface hosts a page, and which display it belongs to.
final class WebMaskPlacementTests: XCTestCase {

    private func page(
        preset: WebMaskPositionPreset = .custom,
        offsetX: Double = 0,
        offsetY: Double = 0,
        interactive: Bool = false,
        screenID: String? = nil
    ) -> WebMaskPage {
        var page = WebMaskPage(name: "p")
        page.positionPreset = preset
        page.offsetX = offsetX
        page.offsetY = offsetY
        page.isInteractive = interactive
        page.screenID = screenID
        return page
    }

    func testInteractivePagesGetTheirOwnWindow() {
        XCTAssertEqual(WebMaskPlacement.hostKind(for: page(interactive: true)), .interactiveWindow)
        XCTAssertEqual(WebMaskPlacement.hostKind(for: page(interactive: false)), .passiveContainer)
    }

    /// A remembered display wins, even when the stored origin moved elsewhere.
    func testRememberedDisplayWins() {
        let main = WebMaskDisplay(id: "main", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let second = WebMaskDisplay(id: "second", frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080))

        let picked = WebMaskPlacement.display(
            for: page(offsetX: 10, offsetY: 10, screenID: "second"),
            in: [main, second]
        )
        XCTAssertEqual(picked, second)
    }

    func testDisplayInferredFromOriginWhenNotRemembered() {
        let main = WebMaskDisplay(id: "main", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let second = WebMaskDisplay(id: "second", frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080))

        let onSecond = WebMaskPlacement.display(
            for: page(offsetX: 1600, offsetY: 100),
            in: [main, second]
        )
        XCTAssertEqual(onSecond, second)
    }

    func testDisplayFallsBackToFirstWhenOriginIsOffscreen() {
        let main = WebMaskDisplay(id: "main", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let second = WebMaskDisplay(id: "second", frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080))

        XCTAssertEqual(
            WebMaskPlacement.display(for: page(offsetX: -5000, offsetY: -5000), in: [main, second]),
            main
        )
        XCTAssertNil(WebMaskPlacement.display(for: page(), in: []))
    }

    /// The travel maximum is derived from the page's own display, not the primary.
    func testTravelRangeUsesThePageSizeOfThatDisplay() {
        let main = WebMaskDisplay(id: "main", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let second = WebMaskDisplay(id: "second", frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080))
        let size = CGSize(width: 900, height: 700)

        let mainOrigin = WebMaskPlacement.origin(for: page(screenID: "main"), display: main, size: size)
        XCTAssertEqual(mainOrigin.origin.x, 0)
        XCTAssertFalse(mainOrigin.isClamped)

        // The second display starts at x = 1512 and is 1920 wide, so the far
        // edge for a 900-wide page is 1512 + (1920 - 900) = 2532.
        let secondOrigin = WebMaskPlacement.origin(
            for: page(offsetX: 1600, screenID: "second"),
            display: second,
            size: size
        )
        XCTAssertEqual(secondOrigin.origin.x, 1600)
        XCTAssertFalse(secondOrigin.isClamped)

        let clampedOnSecond = WebMaskPlacement.origin(
            for: page(offsetX: 4000, screenID: "second"),
            display: second,
            size: size
        )
        XCTAssertEqual(clampedOnSecond.origin.x, 2532)
        XCTAssertTrue(clampedOnSecond.isClamped)
    }

    func testScreenIDSurvivesCoding() throws {
        let page = page(screenID: "main")
        let data = try JSONEncoder().encode(page)
        let decoded = try JSONDecoder().decode(WebMaskPage.self, from: data)
        XCTAssertEqual(decoded.screenID, "main")
    }

    /// Legacy configurations have no screen id and must still decode.
    func testLegacyConfigWithoutScreenIDDecodes() throws {
        let json = """
        {"id":"11111111-2222-3333-4444-555555555555","name":"legacy","isEnabled":true,
        "sourceKind":"localFile","localPath":"/tmp/a.html","remoteURL":"","sizeMode":"auto",
        "width":480,"height":320,"positionPreset":"topRight","offsetX":10,"offsetY":20,
        "opacity":1,"isInteractive":true,"refreshInterval":0,"invertColors":false}
        """
        let decoded = try JSONDecoder().decode(WebMaskPage.self, from: Data(json.utf8))
        XCTAssertNil(decoded.screenID)
    }

    /// Regression: the normalized minimum size and the view builder's minimum
    /// must agree, so a persisted manual size (20–59 previously) renders.
    @MainActor
    func testPageBuilderMatchesNormalizedMinimumSize() throws {
        let builder = WebMaskPageViewBuilder()
        let page = page()

        XCTAssertThrowsError(try builder.makePageView(
            frame: CGRect(x: 0, y: 0, width: 59, height: 60),
            page: page
        ))
        XCTAssertThrowsError(try builder.makePageView(
            frame: CGRect(x: 0, y: 0, width: 60, height: 59),
            page: page
        ))

        let view = try builder.makePageView(
            frame: CGRect(x: 0, y: 0, width: 60, height: 60),
            page: page
        )
        XCTAssertEqual(view.frame.size, CGSize(width: 60, height: 60))
        view.tearDown()
    }

    /// The mask never plays media: playback is neutralised at document start.
    func testMediaSuppressionScriptBlocksPlayback() {
        let script = WebMaskPageView.mediaSuppressScript
        XCTAssertTrue(script.contains("HTMLMediaElement.prototype.play"))
        XCTAssertTrue(script.contains("pause()"))
        XCTAssertTrue(script.contains("MutationObserver"))
    }
}
