import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MacTools

@MainActor
final class MenuBarIconPreparationTests: XCTestCase {
    func testRestoredAnimationBecomesReadyWithoutChangingSavedSelection() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let stored = fixture.defaults.data(forKey: "menubar.icon.settings")
        let settings = MenuBarIconSettings(userDefaults: fixture.defaults, rootDirectory: fixture.directory)
        let ready = expectation(description: "Animation prepared")
        let observation = settings.$settingsRevision.dropFirst().sink { _ in ready.fulfill() }

        XCTAssertTrue(settings.hasCustomIcon)
        XCTAssertNil(settings.selectedSymbolName)
        XCTAssertFalse(settings.imagePayload().isAnimated)
        await fulfillment(of: [ready], timeout: 5)
        let payload = settings.imagePayload()
        XCTAssertTrue(payload.isAnimated)
        XCTAssertEqual(payload.animationFrames.count, 2)
        XCTAssertTrue(payload.isTemplate)
        XCTAssertEqual(fixture.defaults.data(forKey: "menubar.icon.settings"), stored)
        withExtendedLifetime(observation) {}
    }

    func testRestoreDefaultsCannotBeOverriddenByPendingAnimationPreparation() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let settings = MenuBarIconSettings(userDefaults: fixture.defaults, rootDirectory: fixture.directory)
        _ = settings.imagePayload()
        settings.resetToDefault()
        let expected = settings.imagePayload()
        await settings.waitForFramePreparationForTests()

        XCTAssertFalse(settings.hasCustomIcon)
        XCTAssertEqual(settings.imagePayload(), expected)
    }

    func testSymbolCatalogSearchMatchesKeywordsHandlesCaseWhitespaceAndExcludesUnavailable() {
        let unavailableName = "star.unavailable.test"
        let catalog = MenuBarIconSymbolCatalog(
            symbolNames: [
                "star",
                "star.fill",
                "moon.stars",
                "cloud.sun",
                unavailableName
            ],
            isSymbolAvailable: { name in
                ["star", "star.fill", "moon.stars", "cloud.sun"].contains(name)
            }
        )

        XCTAssertEqual(catalog.availableSymbols, ["star", "star.fill", "moon.stars", "cloud.sun"])
        XCTAssertEqual(catalog.search("   "), ["star", "star.fill", "moon.stars", "cloud.sun"])
        XCTAssertEqual(catalog.search("  STAR  "), ["star", "star.fill", "moon.stars"])
        XCTAssertEqual(catalog.search("  STARS   Moon "), ["moon.stars"])
        XCTAssertEqual(catalog.search("unavailable"), [])

        let liveResults = MenuBarIconSymbolCatalog.shared.search("  STAR  ")
        XCTAssertTrue(liveResults.contains("star"))
        XCTAssertEqual(liveResults.first, "star")
        XCTAssertEqual(MenuBarIconSymbolCatalog.shared.search("mactools.nonexistent.symbol.name"), [])
    }

    func testSymbolCatalogSupportsExactNameLookupOutsideCuratedCollection() {
        let exactOutsideCurated = "rectangle.portrait.and.arrow.right"
        XCTAssertFalse(MenuBarIconSymbolCatalog.curatedSymbolNames.contains(exactOutsideCurated))
        XCTAssertNotNil(NSImage(systemSymbolName: exactOutsideCurated, accessibilityDescription: nil))

        let liveExactResults = MenuBarIconSymbolCatalog.shared.search("  RECTANGLE.PORTRAIT.AND.ARROW.RIGHT  ")
        XCTAssertEqual(liveExactResults.first, exactOutsideCurated)

        let allowedExact: Set<String> = ["star", "custom.exact.symbol"]
        let catalog = MenuBarIconSymbolCatalog(
            symbolNames: ["star"],
            isSymbolAvailable: { allowedExact.contains($0) }
        )
        XCTAssertEqual(catalog.search("  CUSTOM.EXACT.SYMBOL  "), ["custom.exact.symbol"])
        XCTAssertEqual(catalog.search("custom.missing.symbol"), [])
    }

    func testSelectSymbolPersistsStaticTemplatePayloadAcrossRecreation() throws {
        let fixture = try makeEmptyFixture()
        defer { fixture.cleanup() }
        let settings = MenuBarIconSettings(userDefaults: fixture.defaults, rootDirectory: fixture.directory)

        XCTAssertFalse(settings.hasCustomIcon)
        XCTAssertNil(settings.selectedSymbolName)
        XCTAssertTrue(settings.useSymbol("  star.fill  "))
        XCTAssertTrue(settings.hasCustomIcon)
        XCTAssertEqual(settings.selectedSymbolName, "star.fill")
        XCTAssertNil(settings.lastErrorMessage)

        let payload = settings.imagePayload()
        XCTAssertFalse(payload.isAnimated)
        XCTAssertEqual(payload.animationFrames.count, 1)
        XCTAssertTrue(payload.isTemplate)
        XCTAssertTrue(payload.image.isTemplate)
        XCTAssertEqual(payload.image.accessibilityDescription, "star fill")
        XCTAssertEqual(payload.image.size.height, MenuBarIconProcessing.standardIconPointSize)
        XCTAssertGreaterThanOrEqual(payload.image.size.width, MenuBarIconProcessing.standardIconPointSize)

        let reloaded = MenuBarIconSettings(userDefaults: fixture.defaults, rootDirectory: fixture.directory)
        XCTAssertTrue(reloaded.hasCustomIcon)
        XCTAssertEqual(reloaded.selectedSymbolName, "star.fill")
        let reloadedPayload = reloaded.imagePayload()
        XCTAssertFalse(reloadedPayload.isAnimated)
        XCTAssertEqual(reloadedPayload.animationFrames.count, 1)
        XCTAssertTrue(reloadedPayload.isTemplate)
        XCTAssertTrue(reloadedPayload.image.isTemplate)
        XCTAssertEqual(reloadedPayload.image.accessibilityDescription, "star fill")
    }

    func testInvalidSymbolPreservesCurrentIconAndResetClearsSymbol() throws {
        let fixture = try makeEmptyFixture()
        defer { fixture.cleanup() }
        let settings = MenuBarIconSettings(userDefaults: fixture.defaults, rootDirectory: fixture.directory)

        XCTAssertTrue(settings.useSymbol("star.fill"))
        let expectedPayload = settings.imagePayload()
        let expectedData = fixture.defaults.data(forKey: "menubar.icon.settings")
        let expectedRevision = settings.settingsRevision

        XCTAssertFalse(settings.useSymbol("mactools.nonexistent.symbol.name"))
        XCTAssertEqual(settings.selectedSymbolName, "star.fill")
        XCTAssertTrue(settings.hasCustomIcon)
        XCTAssertEqual(settings.imagePayload(), expectedPayload)
        XCTAssertEqual(fixture.defaults.data(forKey: "menubar.icon.settings"), expectedData)
        XCTAssertEqual(settings.settingsRevision, expectedRevision)
        XCTAssertNotNil(settings.lastErrorMessage)

        XCTAssertFalse(settings.useSymbol("   "))
        XCTAssertEqual(settings.selectedSymbolName, "star.fill")
        XCTAssertEqual(settings.imagePayload(), expectedPayload)

        settings.resetToDefault()
        XCTAssertFalse(settings.hasCustomIcon)
        XCTAssertNil(settings.selectedSymbolName)
        XCTAssertNil(settings.lastErrorMessage)
        let defaultPayload = settings.imagePayload()
        XCTAssertFalse(defaultPayload.isAnimated)
        XCTAssertTrue(defaultPayload.isTemplate)

        struct StoredSymbolState: Encodable {
            let symbolName: String
        }
        fixture.defaults.set(
            try JSONEncoder().encode(StoredSymbolState(symbolName: "mactools.unavailable.stored.symbol")),
            forKey: "menubar.icon.settings"
        )
        let fallbackSettings = MenuBarIconSettings(userDefaults: fixture.defaults, rootDirectory: fixture.directory)
        XCTAssertTrue(fallbackSettings.hasCustomIcon)
        XCTAssertEqual(fallbackSettings.selectedSymbolName, "mactools.unavailable.stored.symbol")
        let fallbackPayload = fallbackSettings.imagePayload()
        XCTAssertFalse(fallbackPayload.isAnimated)
        XCTAssertEqual(fallbackPayload.animationFrames.count, 1)
        XCTAssertTrue(fallbackPayload.isTemplate)
        XCTAssertEqual(
            fallbackPayload.image.size,
            NSSize(
                width: MenuBarIconProcessing.standardIconPointSize,
                height: MenuBarIconProcessing.standardIconPointSize
            )
        )
    }

    func testSelectingSymbolCannotBeOverriddenByPendingAnimationPreparation() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let settings = MenuBarIconSettings(userDefaults: fixture.defaults, rootDirectory: fixture.directory)

        _ = settings.imagePayload()
        XCTAssertTrue(settings.useSymbol("bolt.fill"))
        let expectedPayload = settings.imagePayload()
        let expectedRevision = settings.settingsRevision

        await settings.waitForFramePreparationForTests()

        XCTAssertTrue(settings.hasCustomIcon)
        XCTAssertEqual(settings.selectedSymbolName, "bolt.fill")
        XCTAssertEqual(settings.imagePayload(), expectedPayload)
        XCTAssertFalse(settings.imagePayload().isAnimated)
        XCTAssertEqual(settings.imagePayload().animationFrames.count, 1)
        XCTAssertTrue(settings.imagePayload().isTemplate)
        XCTAssertEqual(settings.settingsRevision, expectedRevision)

        let remainingFiles = try FileManager.default.contentsOfDirectory(
            at: fixture.directory.appendingPathComponent("MenuBarIcons/Recents"),
            includingPropertiesForKeys: nil
        )
        XCTAssertTrue(remainingFiles.isEmpty)
    }

    func testImportingLocalImageClearsSymbolSelection() throws {
        let fixture = try makeEmptyFixture()
        defer { fixture.cleanup() }
        let settings = MenuBarIconSettings(userDefaults: fixture.defaults, rootDirectory: fixture.directory)

        XCTAssertTrue(settings.useSymbol("star.fill"))
        XCTAssertEqual(settings.selectedSymbolName, "star.fill")

        let pngURL = fixture.directory.appendingPathComponent("custom-icon.png")
        try writeTransparentTestPNG(to: pngURL, xOffset: 3)

        settings.importIcon(from: pngURL)
        XCTAssertTrue(settings.hasCustomIcon)
        XCTAssertNil(settings.selectedSymbolName)
        XCTAssertNil(settings.lastErrorMessage)
        XCTAssertTrue(settings.imagePayload().isTemplate)
    }

    private struct Fixture {
        let directory: URL
        let defaults: UserDefaults
        let suite: String
        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeEmptyFixture() throws -> Fixture {
        let suite = "MenuBarIconPreparationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return Fixture(directory: directory, defaults: defaults, suite: suite)
    }

    private func makeFixture() throws -> Fixture {
        let fixture = try makeEmptyFixture()
        let framesDirectory = fixture.directory.appendingPathComponent("MenuBarIcons/Recents")
        try FileManager.default.createDirectory(at: framesDirectory, withIntermediateDirectories: true)
        let names = ["frame-0.png", "frame-1.png"]
        for (index, name) in names.enumerated() {
            let url = framesDirectory.appendingPathComponent(name)
            try writeTransparentTestPNG(to: url, xOffset: 3 + index)
        }
        let selection = MenuBarIconLocalSelection(fileName: names[0], frameFileNames: names, frameDuration: 0.2)
        struct State: Encodable { let localIconSelection: MenuBarIconLocalSelection }
        fixture.defaults.set(try JSONEncoder().encode(State(localIconSelection: selection)), forKey: "menubar.icon.settings")
        return fixture
    }

    private func writeTransparentTestPNG(to url: URL, xOffset: Int) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: 16,
            height: 16,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: xOffset, y: 3, width: 8, height: 8))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}
