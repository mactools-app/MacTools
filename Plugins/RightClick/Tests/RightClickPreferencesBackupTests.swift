import XCTest
@testable import RightClickPlugin

@MainActor
final class RightClickPreferencesBackupTests: XCTestCase {
    func testMenuAndMissingApplicationRoundTripPreservesDestinationLifecycleAndLanguage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("source.json")
        let destinationURL = directory.appendingPathComponent("destination.json")
        var source = RightClickConfiguration()
        source.copyFileURL = false
        let app = RightClickOpenWithApp(name: "Missing", appPath: "/missing/Example.app", fileExtensions: ["txt"])
        source.openWithApps = [app]
        XCTAssertTrue(RightClickConfigurationStore.save(source, to: sourceURL))
        var local = RightClickConfiguration()
        local.menuEnabled = false
        local.preferredLanguages = ["ja"]
        XCTAssertTrue(RightClickConfigurationStore.save(local, to: destinationURL))
        let exporter = RightClickPlugin(configurationFileURL: sourceURL)
        let importer = RightClickPlugin(configurationFileURL: destinationURL)
        let data = try XCTUnwrap(exporter.makePortablePreferencesBackup())
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("/missing/"))
        var signals = 0
        importer.onPersistentPreferencesChange = { signals += 1 }
        XCTAssertTrue(importer.restorePortablePreferencesReportingResult(from: data))
        XCTAssertEqual(signals, 1)
        XCTAssertTrue(importer.restorePortablePreferencesReportingResult(from: data))
        XCTAssertEqual(signals, 1)
        let restored = RightClickConfigurationStore.load(from: destinationURL)
        XCTAssertFalse(restored.menuEnabled)
        XCTAssertEqual(restored.preferredLanguages, ["ja"])
        XCTAssertFalse(restored.copyFileURL)
        XCTAssertEqual(restored.openWithApps.first?.id, app.id)
        XCTAssertEqual(restored.openWithApps.first?.appPath, "")
        XCTAssertNotNil(restored.openWithApps.first?.portableApplicationReference)
        XCTAssertTrue(restored.openWithApplications(matching: [directory.appendingPathComponent("example.txt")]).isEmpty)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(importer.makePortablePreferencesBackup())) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    func testInvalidSourceCannotExportDefaultsOrBeOverwrittenByImport() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("configuration.json")
        let plugin = RightClickPlugin(configurationFileURL: fileURL)
        XCTAssertNotNil(plugin.makePortablePreferencesBackup(), "A new installation has default portable preferences")
        try Data(#"{"copyFileURL":false}"#.utf8).write(to: fileURL)
        let backup = try XCTUnwrap(plugin.makePortablePreferencesBackup(), "Missing legacy fields retain their defaults")
        for text in ["{", #"{"copyFileURL":"invalid"}"#, #"{"openWithApps":[{"name":"incomplete"}]}"#] {
            let corrupt = Data(text.utf8)
            try corrupt.write(to: fileURL)
            XCTAssertNil(plugin.makePortablePreferencesBackup())
            XCTAssertFalse(plugin.restorePortablePreferencesReportingResult(from: backup))
            XCTAssertEqual(try Data(contentsOf: fileURL), corrupt)
        }
        var unresolved = RightClickOpenWithApp(name: "Missing", appPath: "")
        unresolved.portableApplicationReference = Data("invalid identity".utf8)
        XCTAssertTrue(RightClickConfigurationStore.save(.init(openWithApps: [unresolved]), to: fileURL))
        XCTAssertNil(plugin.makePortablePreferencesBackup(), "An unreadable retained identity must not become a new default identity")
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false)
        XCTAssertNil(plugin.makePortablePreferencesBackup(), "An existing unreadable source is not an absent configuration")
    }

    func testSettingsSearchEntriesCoverCustomSectionsWithoutDuplicatingPermissions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("configuration.json")

        let plugin = RightClickPlugin(configurationFileURL: fileURL)
        let entries = plugin.settingsSearchEntries

        XCTAssertEqual(
            entries.map(\.id),
            [
                RightClickSettingsSearchEntryID.directoryActions,
                RightClickSettingsSearchEntryID.copyActions,
                RightClickSettingsSearchEntryID.openWith,
            ]
        )

        if case let .form(sections) = plugin.settingsPage?.body {
            XCTAssertEqual(sections.map(\.id), entries.map(\.id))
        } else {
            XCTFail("Expected form settings page")
        }

        XCTAssertFalse(entries.contains { $0.id.contains("finder-extension") })
        XCTAssertFalse(entries.contains { $0.id.hasPrefix("open-with-app.") })

        let directoryEntry = try XCTUnwrap(entries.first { $0.id == RightClickSettingsSearchEntryID.directoryActions })
        XCTAssertEqual(directoryEntry.systemImage, "folder")
        XCTAssertTrue(directoryEntry.keywords.contains("新建文件夹"))
        XCTAssertTrue(directoryEntry.keywords.contains("新建文件"))
        XCTAssertTrue(directoryEntry.keywords.contains("在终端打开"))

        let copyEntry = try XCTUnwrap(entries.first { $0.id == RightClickSettingsSearchEntryID.copyActions })
        XCTAssertEqual(copyEntry.systemImage, "doc.on.doc")
        XCTAssertTrue(copyEntry.keywords.contains("复制文件名"))
        XCTAssertTrue(copyEntry.keywords.contains("复制绝对路径"))
        XCTAssertTrue(copyEntry.keywords.contains("复制相对路径"))
        XCTAssertTrue(copyEntry.keywords.contains("复制转义路径"))
        XCTAssertTrue(copyEntry.keywords.contains("复制 file:// 链接"))

        let openWithEntry = try XCTUnwrap(entries.first { $0.id == RightClickSettingsSearchEntryID.openWith })
        XCTAssertEqual(openWithEntry.systemImage, "app.badge")
        XCTAssertTrue(openWithEntry.keywords.contains("添加"))
        XCTAssertTrue(openWithEntry.keywords.contains("扩展名"))
    }

    func testSettingsSearchEntriesGateCustomAppsAndNotifyOnOpenWithChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("configuration.json")

        let resolvedApp = RightClickOpenWithApp(
            name: "Visual Studio Code",
            appPath: "/Applications/Visual Studio Code.app",
            fileExtensions: ["swift", "md"]
        )
        let unresolvedApp = RightClickOpenWithApp(
            name: "Missing Editor",
            appPath: "",
            fileExtensions: ["txt"]
        )

        var initial = RightClickConfiguration()
        initial.openWithApps = [resolvedApp, unresolvedApp]
        XCTAssertTrue(RightClickConfigurationStore.save(initial, to: fileURL))

        let plugin = RightClickPlugin(configurationFileURL: fileURL)
        let entries = plugin.settingsSearchEntries

        XCTAssertEqual(
            entries.map(\.id),
            [
                RightClickSettingsSearchEntryID.directoryActions,
                RightClickSettingsSearchEntryID.copyActions,
                RightClickSettingsSearchEntryID.openWith,
                RightClickSettingsSearchEntryID.openWithApp(resolvedApp.id),
                RightClickSettingsSearchEntryID.openWithApp(unresolvedApp.id),
            ]
        )

        let resolvedEntry = try XCTUnwrap(entries.first { $0.id == RightClickSettingsSearchEntryID.openWithApp(resolvedApp.id) })
        XCTAssertEqual(resolvedEntry.title, "Visual Studio Code")
        XCTAssertEqual(resolvedEntry.description, "/Applications/Visual Studio Code.app")
        XCTAssertEqual(resolvedEntry.systemImage, "app.badge")
        XCTAssertTrue(resolvedEntry.keywords.contains("swift"))
        XCTAssertTrue(resolvedEntry.keywords.contains("md"))

        let unresolvedEntry = try XCTUnwrap(entries.first { $0.id == RightClickSettingsSearchEntryID.openWithApp(unresolvedApp.id) })
        XCTAssertEqual(unresolvedEntry.title, "Missing Editor")
        XCTAssertEqual(unresolvedEntry.description, "此 Mac 上找不到应用")
        XCTAssertEqual(unresolvedEntry.systemImage, "exclamationmark.triangle")
        XCTAssertTrue(unresolvedEntry.keywords.contains("txt"))

        var stateChanges = 0
        plugin.onStateChange = { stateChanges += 1 }

        plugin.settingsSession.configuration.copyFileURL.toggle()
        XCTAssertEqual(stateChanges, 0, "Toggling menu flags should not trigger unnecessary host rebuilds")

        plugin.settingsSession.configuration.openWithApps.removeAll()
        XCTAssertEqual(stateChanges, 1, "Removing configured apps should refresh host settings search entries")
        XCTAssertFalse(plugin.settingsSearchEntries.contains { $0.id.hasPrefix("open-with-app.") })
    }
}
