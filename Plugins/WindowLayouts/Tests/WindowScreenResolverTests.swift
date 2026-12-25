import CoreGraphics
import XCTest
@testable import WindowLayoutsPlugin

final class WindowScreenResolverTests: XCTestCase {
    private let resolver = WindowScreenResolver()

    func testChoosesLargestIntersectionAcrossNegativeOrigins() {
        let left = WindowScreen(
            id: "left",
            frame: CGRect(x: -1600, y: -200, width: 1600, height: 1000),
            visibleFrame: CGRect(x: -1600, y: -176, width: 1600, height: 976)
        )
        let main = WindowScreen(
            id: "main",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 24, width: 1440, height: 876)
        )
        let window = CGRect(x: -300, y: 100, width: 500, height: 500)

        XCTAssertEqual(resolver.screen(for: window, among: [main, left])?.id, "left")
    }

    func testWindowOutsideEveryDisplayUsesNearestDisplay() {
        let left = WindowScreen(
            id: "left",
            frame: CGRect(x: -1600, y: 0, width: 1600, height: 1000),
            visibleFrame: CGRect(x: -1600, y: 24, width: 1600, height: 976)
        )
        let right = WindowScreen(
            id: "right",
            frame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
            visibleFrame: CGRect(x: 0, y: 24, width: 1600, height: 976)
        )

        XCTAssertEqual(
            resolver.screen(
                for: CGRect(x: 1800, y: 100, width: 200, height: 200),
                among: [left, right]
            )?.id,
            "right"
        )
    }

    func testAdjacentScreenOrderIsDeterministicForVerticalAndHorizontalDisplays() {
        let top = WindowScreen(
            id: "top",
            frame: CGRect(x: 0, y: -900, width: 1200, height: 900),
            visibleFrame: CGRect(x: 0, y: -876, width: 1200, height: 876)
        )
        let main = WindowScreen(
            id: "main",
            frame: CGRect(x: 0, y: 0, width: 1200, height: 900),
            visibleFrame: CGRect(x: 0, y: 24, width: 1200, height: 876)
        )
        let right = WindowScreen(
            id: "right",
            frame: CGRect(x: 1200, y: 100, width: 1600, height: 1000),
            visibleFrame: CGRect(x: 1200, y: 124, width: 1600, height: 976)
        )
        let screens = [right, main, top]

        XCTAssertEqual(
            resolver.adjacentScreen(to: top, direction: .moveToNextDisplay, among: screens)?.id,
            "main"
        )
        XCTAssertEqual(
            resolver.adjacentScreen(to: top, direction: .moveToPreviousDisplay, among: screens)?.id,
            "right"
        )
    }

    func testEmptyAndInvalidScreenListsReturnNil() {
        let valid = WindowScreen(
            id: "main",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 24, width: 1440, height: 876)
        )
        let invalidNull = WindowScreen(id: "null", frame: .null, visibleFrame: .null)
        let invalidZero = WindowScreen(id: "zero", frame: .zero, visibleFrame: .zero)
        let window = CGRect(x: 100, y: 100, width: 400, height: 300)

        XCTAssertNil(resolver.screen(for: window, among: []))
        XCTAssertNil(resolver.screen(for: window, among: [invalidNull, invalidZero]))
        XCTAssertEqual(
            resolver.screen(for: window, among: [invalidNull, invalidZero, valid])?.id,
            "main"
        )
        XCTAssertNil(resolver.adjacentScreen(to: valid, direction: .moveToNextDisplay, among: []))
        XCTAssertNil(resolver.adjacentScreen(to: valid, direction: .moveToNextDisplay, among: [valid]))
        XCTAssertNil(
            resolver.adjacentScreen(to: valid, direction: .moveToNextDisplay, among: [valid, valid])
        )
    }

    func testDisplayTieBreakingIsOrderIndependentAndPrefersCloserCenter() {
        let left = WindowScreen(
            id: "left",
            frame: CGRect(x: -1600, y: 0, width: 1600, height: 1000),
            visibleFrame: CGRect(x: -1600, y: 24, width: 1600, height: 976)
        )
        let right = WindowScreen(
            id: "right",
            frame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
            visibleFrame: CGRect(x: 0, y: 24, width: 1600, height: 976)
        )

        let seamWindow = CGRect(x: -200, y: 100, width: 400, height: 400)
        XCTAssertEqual(resolver.screen(for: seamWindow, among: [left, right])?.id, "left")
        XCTAssertEqual(resolver.screen(for: seamWindow, among: [right, left])?.id, "left")

        let equidistantOffScreen = CGRect(x: -200, y: -500, width: 400, height: 400)
        XCTAssertEqual(resolver.screen(for: equidistantOffScreen, among: [left, right])?.id, "left")
        XCTAssertEqual(resolver.screen(for: equidistantOffScreen, among: [right, left])?.id, "left")

        let mirrorB = WindowScreen(
            id: "display-b",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 24, width: 1440, height: 876)
        )
        let mirrorA = WindowScreen(
            id: "display-a",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 24, width: 1440, height: 876)
        )
        XCTAssertEqual(
            resolver.screen(for: CGRect(x: 100, y: 100, width: 400, height: 400), among: [mirrorB, mirrorA])?.id,
            "display-a"
        )

        let tallLeft = WindowScreen(
            id: "left",
            frame: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            visibleFrame: CGRect(x: 0, y: 24, width: 1000, height: 976)
        )
        let shortRight = WindowScreen(
            id: "right",
            frame: CGRect(x: 1000, y: 0, width: 1000, height: 500),
            visibleFrame: CGRect(x: 1000, y: 24, width: 1000, height: 476)
        )
        let equalAreaStaggered = CGRect(x: 900, y: 0, width: 300, height: 1000)
        XCTAssertEqual(
            resolver.screen(for: equalAreaStaggered, among: [tallLeft, shortRight])?.id,
            "right"
        )
        XCTAssertEqual(
            resolver.screen(for: equalAreaStaggered, among: [shortRight, tallLeft])?.id,
            "right"
        )
    }

    func testZeroAreaAndNonFiniteWindowFallbacks() {
        let tallLeft = WindowScreen(
            id: "left",
            frame: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            visibleFrame: CGRect(x: 0, y: 24, width: 1000, height: 976)
        )
        let loweredRight = WindowScreen(
            id: "right",
            frame: CGRect(x: 1000, y: 300, width: 1000, height: 700),
            visibleFrame: CGRect(x: 1000, y: 324, width: 1000, height: 676)
        )

        XCTAssertEqual(
            resolver.screen(
                for: CGRect(x: 1200, y: 500, width: 0, height: 0),
                among: [tallLeft, loweredRight]
            )?.id,
            "right"
        )
        XCTAssertEqual(
            resolver.screen(
                for: CGRect(x: 900, y: 200, width: 500, height: 0),
                among: [loweredRight, tallLeft]
            )?.id,
            "left"
        )
        XCTAssertEqual(
            resolver.screen(
                for: CGRect(x: 1000, y: 100, width: 0, height: 400),
                among: [loweredRight, tallLeft]
            )?.id,
            "left"
        )
        XCTAssertEqual(
            resolver.screen(for: .null, among: [loweredRight, tallLeft])?.id,
            "left"
        )
        XCTAssertEqual(
            resolver.screen(
                for: CGRect(x: CGFloat.nan, y: 100, width: 400, height: 400),
                among: [loweredRight, tallLeft]
            )?.id,
            "left"
        )
    }

    func testExtremeOffScreenCoordinatesAvoidDistanceOverflow() {
        let farLeft = WindowScreen(
            id: "far-left",
            frame: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            visibleFrame: CGRect(x: 0, y: 24, width: 1000, height: 976)
        )
        let farRight = WindowScreen(
            id: "far-right",
            frame: CGRect(x: 1e150, y: 0, width: 1000, height: 1000),
            visibleFrame: CGRect(x: 1e150, y: 24, width: 1000, height: 976)
        )

        XCTAssertEqual(
            resolver.screen(
                for: CGRect(x: 1e155, y: 100, width: 200, height: 200),
                among: [farLeft, farRight]
            )?.id,
            "far-right"
        )

        let hugeOverlap = WindowScreen(
            id: "huge",
            frame: CGRect(x: 0, y: 0, width: 1e160, height: 1e160),
            visibleFrame: CGRect(x: 0, y: 0, width: 1e160, height: 1e160)
        )
        let smallOverlap = WindowScreen(
            id: "small",
            frame: CGRect(x: 1e160, y: 0, width: 1e145, height: 1e145),
            visibleFrame: CGRect(x: 1e160, y: 0, width: 1e145, height: 1e145)
        )
        let spanning = CGRect(x: 0, y: 0, width: 1e160 + 1e145, height: 1e160)
        XCTAssertEqual(
            resolver.screen(for: spanning, among: [smallOverlap, hugeOverlap])?.id,
            "huge"
        )
    }

    func testAdjacentScreenDeduplicatesDuplicateScreenIDs() {
        let dupLeft = WindowScreen(
            id: "dup",
            frame: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            visibleFrame: CGRect(x: 0, y: 24, width: 1000, height: 976)
        )
        let dupRight = WindowScreen(
            id: "dup",
            frame: CGRect(x: 2000, y: 0, width: 1000, height: 1000),
            visibleFrame: CGRect(x: 2000, y: 24, width: 1000, height: 976)
        )
        let mid = WindowScreen(
            id: "mid",
            frame: CGRect(x: 1000, y: 0, width: 1000, height: 1000),
            visibleFrame: CGRect(x: 1000, y: 24, width: 1000, height: 976)
        )
        let far = WindowScreen(
            id: "far",
            frame: CGRect(x: 3000, y: 0, width: 1000, height: 1000),
            visibleFrame: CGRect(x: 3000, y: 24, width: 1000, height: 976)
        )

        XCTAssertEqual(
            resolver.adjacentScreen(
                to: dupLeft,
                direction: .moveToNextDisplay,
                among: [dupLeft, dupLeft, mid]
            )?.id,
            "mid"
        )
        XCTAssertEqual(
            resolver.adjacentScreen(
                to: mid,
                direction: .moveToNextDisplay,
                among: [dupLeft, dupRight, mid, far]
            )?.id,
            "far"
        )
        XCTAssertEqual(
            resolver.adjacentScreen(
                to: mid,
                direction: .moveToNextDisplay,
                among: [dupRight, dupLeft, mid, far]
            )?.id,
            "far"
        )
    }
}
