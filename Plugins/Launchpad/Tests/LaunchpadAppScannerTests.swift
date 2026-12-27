import AppKit
import XCTest
@testable import MacTools
@testable import LaunchpadPlugin

final class LaunchpadAppScannerTests: XCTestCase {

    // MARK: - strippedAppSuffix (only trailing ".app", never mid-string)

    func testStrippedAppSuffixRemovesOnlyTrailingDotApp() {
        XCTAssertEqual(LaunchpadAppScanner.strippedAppSuffix("Safari.app"), "Safari")
        XCTAssertEqual(LaunchpadAppScanner.strippedAppSuffix("Safari"), "Safari")
        XCTAssertEqual(LaunchpadAppScanner.strippedAppSuffix("App Store"), "App Store")
        // ".app" in the middle must NOT be removed (the bug Codex flagged).
        XCTAssertEqual(LaunchpadAppScanner.strippedAppSuffix("My.app Helper"), "My.app Helper")
        // Only ONE trailing suffix removed.
        XCTAssertEqual(LaunchpadAppScanner.strippedAppSuffix("Weird.app.app"), "Weird.app")
        XCTAssertEqual(LaunchpadAppScanner.strippedAppSuffix(""), "")
    }

    // MARK: - nested-helper guard (path-level)

    func testIsNestedInsideAnotherApp() {
        XCTAssertFalse(LaunchpadAppScanner.isNestedInsideAnotherApp(URL(fileURLWithPath: "/Applications/Foo.app")))
        XCTAssertFalse(LaunchpadAppScanner.isNestedInsideAnotherApp(URL(fileURLWithPath: "/Applications/Utilities/Terminal.app")))
        XCTAssertTrue(LaunchpadAppScanner.isNestedInsideAnotherApp(
            URL(fileURLWithPath: "/Applications/Foo.app/Contents/Helpers/Bar.app")
        ))
    }

    // MARK: - isValidAppBundle (directory + Contents/Info.plist)

    func testIsValidAppBundleRequiresDirectoryAndInfoPlist() throws {
        let tmp = try makeTempDir()
        let validApp = try makeAppBundle(in: tmp, named: "Real.app")
        let emptyDirApp = tmp.appendingPathComponent("Empty.app")
        try FileManager.default.createDirectory(at: emptyDirApp, withIntermediateDirectories: true)
        let fileApp = tmp.appendingPathComponent("File.app")
        try Data().write(to: fileApp)

        XCTAssertTrue(LaunchpadAppScanner.isValidAppBundle(at: validApp.path))
        XCTAssertFalse(LaunchpadAppScanner.isValidAppBundle(at: emptyDirApp.path)) // no Info.plist
        XCTAssertFalse(LaunchpadAppScanner.isValidAppBundle(at: fileApp.path))     // not a directory
        XCTAssertFalse(LaunchpadAppScanner.isValidAppBundle(at: tmp.appendingPathComponent("Missing.app").path))
    }

    // MARK: - scan over a fixture tree

    func testScanFindsAppsRecursivelyAndSorts() throws {
        let tmp = try makeTempDir()
        _ = try makeAppBundle(in: tmp, named: "Zebra.app")
        // Recursion: an app inside a subfolder (like /Applications/Utilities).
        let utilities = tmp.appendingPathComponent("Utilities", isDirectory: true)
        try FileManager.default.createDirectory(at: utilities, withIntermediateDirectories: true)
        _ = try makeAppBundle(in: utilities, named: "Alpha.app")

        let items = LaunchpadAppScanner.scan(roots: [tmp.path])
        XCTAssertEqual(items.map(\.name), ["Alpha", "Zebra"]) // sorted
        XCTAssertEqual(Set(items.map(\.id)).count, 2)
    }

    func testScanExcludesCorruptBundleWithoutInfoPlist() throws {
        let tmp = try makeTempDir()
        _ = try makeAppBundle(in: tmp, named: "Good.app")
        // A directory named like an app but with no Info.plist (corrupt/placeholder).
        try FileManager.default.createDirectory(
            at: tmp.appendingPathComponent("Broken.app"), withIntermediateDirectories: true
        )
        // A FILE named like an app.
        try Data().write(to: tmp.appendingPathComponent("NotReal.app"))

        let items = LaunchpadAppScanner.scan(roots: [tmp.path])
        XCTAssertEqual(items.map(\.name), ["Good"])
    }

    func testScanExcludesNestedHelperApp() throws {
        let tmp = try makeTempDir()
        let host = try makeAppBundle(in: tmp, named: "Host.app")
        // A real helper app embedded inside the host bundle. `.skipsPackageDescendants`
        // should prevent it from ever being yielded; the nested guard is the backstop.
        let helpersDir = host.appendingPathComponent("Contents/Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helpersDir, withIntermediateDirectories: true)
        _ = try makeAppBundle(in: helpersDir, named: "Helper.app")

        let items = LaunchpadAppScanner.scan(roots: [tmp.path])
        XCTAssertEqual(items.map(\.name), ["Host"]) // Helper.app excluded
    }

    func testScanSkipsNonexistentRoots() {
        let items = LaunchpadAppScanner.scan(roots: ["/no/such/path/\(UUID().uuidString)"])
        XCTAssertTrue(items.isEmpty)
    }

    func testScanDedupesSymlinkedDuplicate() throws {
        let tmp = try makeTempDir()
        let real = try makeAppBundle(in: tmp, named: "Real.app")
        let link = tmp.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let items = LaunchpadAppScanner.scan(roots: [tmp.path])
        // Real.app and Link.app resolve to the same path → a single deduped entry.
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.id, real.resolvingSymlinksInPath().path)
    }

    @MainActor
    func testCatalogDownsamplesIconsAndEvictsCache() throws {
        let large = NSImage(size: NSSize(width: 512, height: 512))
        large.lockFocus()
        NSColor.blue.setFill()
        NSRect(x: 0, y: 0, width: 512, height: 512).fill()
        large.unlockFocus()

        let downsampled = LaunchpadAppCatalog.downsample(large)
        let rep = try XCTUnwrap(downsampled.representations.first)
        XCTAssertLessThanOrEqual(rep.pixelsWide, LaunchpadAppCatalog.maximumIconPixelSize)
        XCTAssertLessThanOrEqual(rep.pixelsHigh, LaunchpadAppCatalog.maximumIconPixelSize)

        let multiRep = NSImage(size: NSSize(width: 256, height: 256))
        for pixels in [32, 256, 1024] {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: pixels * 4, bitsPerPixel: 32
            ))
            bitmap.size = NSSize(width: 256, height: 256)
            multiRep.addRepresentation(bitmap)
        }
        let flattened = LaunchpadAppCatalog.downsample(multiRep)
        XCTAssertEqual(flattened.representations.count, 1)
        let flattenedRep = try XCTUnwrap(flattened.representations.first)
        XCTAssertLessThanOrEqual(flattenedRep.pixelsWide, LaunchpadAppCatalog.maximumIconPixelSize)
        XCTAssertLessThanOrEqual(flattenedRep.pixelsHigh, LaunchpadAppCatalog.maximumIconPixelSize)

        let catalog = LaunchpadAppCatalog()
        let app = LaunchpadAppItem(
            id: "/System/Applications/Calculator.app",
            name: "Calculator",
            url: URL(fileURLWithPath: "/System/Applications/Calculator.app")
        )
        _ = catalog.icon(for: app)
        XCTAssertNotNil(catalog.cachedIcon(for: app.id))
        catalog.evictIcons()
        XCTAssertNil(catalog.cachedIcon(for: app.id))
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchpadAppScannerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// Creates a minimal valid `.app` bundle (a directory with `Contents/Info.plist`).
    @discardableResult
    private func makeAppBundle(in parent: URL, named name: String) throws -> URL {
        let app = parent.appendingPathComponent(name, isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data("<plist></plist>".utf8).write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }
}
