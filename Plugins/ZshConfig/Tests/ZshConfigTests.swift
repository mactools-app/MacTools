import SwiftUI
import XCTest
import MacToolsPluginKit
@testable import ZshConfigPlugin

final class ZshConfigTests: XCTestCase {
    @MainActor
    func testPanelEntryRequestsSettingsWithoutHostSpecificRouting() throws {
        let plugin = ZshConfigPlugin()
        var requests = 0
        plugin.requestSettingsPresentation = { requests += 1 }
        let items = plugin.panelItems
        guard case let .row(row) = items.first?.content else { return XCTFail("Missing row") }
        row.action(.invokeAction(controlID: "execute"))
        XCTAssertEqual(requests, 1)
        plugin.handleAction(.invokeAction(controlID: "execute"))
        XCTAssertEqual(requests, 2, "The shared widget action must open the same settings page")
        plugin.handleAction(.invokeAction(controlID: "unknown"))
        plugin.handleAction(.setSwitch(true))
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(items.map(\.id), ["control", "quick-control"])
        XCTAssertNil(items.last?.initialPlacement)
    }

    @MainActor
    func testPublishesOptionalAutomationRequirement() {
        let plugin = ZshConfigPlugin()

        XCTAssertEqual(plugin.permissionRequirements.map(\.id), ["automation"])
        let state = plugin.permissionState(for: "automation")
        XCTAssertFalse(state.isGranted)
        XCTAssertEqual(state.statusText, "按需确认")
        XCTAssertEqual(state.statusTone, .neutral)
    }

    func testSnippetsGenerateRepresentativeContent() {
        let snippets = Dictionary(uniqueKeysWithValues: ZshSnippet.all.map { ($0.id, $0) })

        XCTAssertEqual(snippets["alias"]?.buildContent("gs=git status"), "alias gs='git status'")
        XCTAssertEqual(snippets["export"]?.buildContent("EDITOR=nvim"), "export EDITOR=nvim")
        XCTAssertEqual(snippets["source"]?.buildContent("~/.config/secrets.sh"), "source ~/.config/secrets.sh")
        XCTAssertTrue(snippets["path"]?.buildContent("/opt/homebrew/bin").contains("$PATH") == true)
        XCTAssertTrue(snippets["function"]?.buildContent("mkcd").hasPrefix("mkcd()") == true)
        XCTAssertTrue(snippets["eval"]?.buildContent("rbenv init -").contains("rbenv init -") == true)
    }

    @MainActor
    func testSettingsSearchEntriesCoverAllFileTypesAndEditorControls() {
        let plugin = ZshConfigPlugin()
        let entries = plugin.settingsSearchEntries
        let ids = entries.map(\.id)

        XCTAssertEqual(Set(ids).count, ids.count, "Search entry IDs must be unique")

        for type in ZshConfigFileType.allCases {
            let entryID = ZshConfigSettingsSearchEntryID.file(type)
            let entry = entries.first { $0.id == entryID }
            XCTAssertNotNil(entry, "Missing settings search entry for \(type.filename)")
            XCTAssertEqual(entry?.title, type.filename)
            XCTAssertFalse(entry?.description.isEmpty ?? true)
            XCTAssertEqual(ZshConfigSettingsSearchEntryID.fileType(for: entryID), type)
        }

        for controlID in [
            ZshConfigSettingsSearchEntryID.editor,
            ZshConfigSettingsSearchEntryID.quickInsert,
            ZshConfigSettingsSearchEntryID.fileInfo,
            ZshConfigSettingsSearchEntryID.save,
            ZshConfigSettingsSearchEntryID.openExternal,
        ] {
            let entry = entries.first { $0.id == controlID }
            XCTAssertNotNil(entry, "Missing settings search entry for control \(controlID)")
            XCTAssertFalse(entry?.title.isEmpty ?? true)
            XCTAssertFalse(entry?.description.isEmpty ?? true)
        }
    }

    @MainActor
    func testSettingsSearchFocusSelectsFileTypeOnlyWhenNoUnsavedChanges() throws {
        let tempDir = try makeTempHomeDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try "# zshrc\n".write(
            to: ZshConfigFileType.zshrc.fileURL(in: tempDir),
            atomically: true,
            encoding: .utf8
        )
        try "# zprofile\n".write(
            to: ZshConfigFileType.zprofile.fileURL(in: tempDir),
            atomically: true,
            encoding: .utf8
        )

        let store = ZshConfigStore(homeDirectory: tempDir)
        let plugin = ZshConfigPlugin(store: store)

        XCTAssertEqual(store.selectedType, .zshrc)
        XCTAssertFalse(store.hasUnsavedChanges)

        let switchResult = ZshConfigSettingsSearchFocusController.focusSearchTarget(
            PluginSettingsSearchTarget(
                pluginID: plugin.metadata.id,
                entryID: ZshConfigSettingsSearchEntryID.file(.zprofile)
            ),
            pluginID: plugin.metadata.id,
            store: store
        )
        XCTAssertEqual(switchResult?.preferredTab, .editor)
        XCTAssertEqual(store.selectedType, .zprofile)
        XCTAssertEqual(store.editingContent, "# zprofile\n")

        let unsavedContent = "# zprofile\nexport FOO=bar\n"
        store.editingContent = unsavedContent
        store.markEdited()
        XCTAssertTrue(store.hasUnsavedChanges)

        let preservedResult = ZshConfigSettingsSearchFocusController.focusSearchTarget(
            PluginSettingsSearchTarget(
                pluginID: plugin.metadata.id,
                entryID: ZshConfigSettingsSearchEntryID.file(.zshenv)
            ),
            pluginID: plugin.metadata.id,
            store: store
        )
        XCTAssertNil(preservedResult?.preferredTab)
        XCTAssertEqual(store.selectedType, .zprofile)
        XCTAssertEqual(store.editingContent, unsavedContent)
        XCTAssertTrue(store.hasUnsavedChanges)
    }

    @MainActor
    func testSettingsSearchFocusMetadataAndCommandFReflectFileAvailability() throws {
        let tempDir = try makeTempHomeDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ZshConfigStore(homeDirectory: tempDir)
        let plugin = ZshConfigPlugin(store: store)
        var stateChanges = 0
        plugin.onStateChange = { stateChanges += 1 }

        XCTAssertFalse(plugin.isSettingsSearchAvailable)
        XCTAssertNil(plugin.settingsSearchFocusTarget)

        plugin.focusSettingsSearch()
        XCTAssertEqual(plugin.settingsSearchFocusController.requestID, 0)
        XCTAssertFalse(plugin.settingsSearchFocusController.consumePendingTabSwitch())
        XCTAssertFalse(plugin.settingsSearchFocusController.consumePendingFindBarPresentation())

        store.createCurrentFile()
        XCTAssertEqual(stateChanges, 1)
        XCTAssertTrue(plugin.isSettingsSearchAvailable)
        XCTAssertNil(plugin.settingsSearchFocusTarget)

        store.select(.zprofile)
        XCTAssertEqual(stateChanges, 2)
        XCTAssertFalse(plugin.isSettingsSearchAvailable)
        store.select(.zshrc)
        XCTAssertEqual(stateChanges, 3)
        XCTAssertTrue(plugin.isSettingsSearchAvailable)

        plugin.focusSettingsSearch()
        XCTAssertEqual(plugin.settingsSearchFocusController.requestID, 1)
        XCTAssertTrue(plugin.settingsSearchFocusController.consumePendingTabSwitch())
        XCTAssertFalse(plugin.settingsSearchFocusController.consumePendingTabSwitch())
        XCTAssertTrue(plugin.settingsSearchFocusController.hasPendingFindBarPresentation)

        let editor = ZshSyntaxHighlightingEditor(
            text: .constant(store.editingContent),
            searchFocusController: plugin.settingsSearchFocusController
        )
        let coordinator = editor.makeCoordinator()
        let detachedTextView = ZshSyntaxHighlightingEditor.ZshEditorTextView()
        coordinator.presentPendingFindBarIfPossible(for: detachedTextView)
        XCTAssertTrue(
            plugin.settingsSearchFocusController.hasPendingFindBarPresentation,
            "Pending Find Bar request must remain unconsumed while textView.window is nil"
        )

        XCTAssertTrue(plugin.settingsSearchFocusController.consumePendingFindBarPresentation())
        XCTAssertFalse(plugin.settingsSearchFocusController.hasPendingFindBarPresentation)
        XCTAssertFalse(plugin.settingsSearchFocusController.consumePendingFindBarPresentation())
    }

    @MainActor
    func testSettingsSearchTargetRoutesEditorControlsAndIgnoresForeignTargets() throws {
        let tempDir = try makeTempHomeDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ZshConfigStore(homeDirectory: tempDir)
        let plugin = ZshConfigPlugin(store: store)

        let quickInsertResult = ZshConfigSettingsSearchFocusController.focusSearchTarget(
            PluginSettingsSearchTarget(
                pluginID: plugin.metadata.id,
                entryID: ZshConfigSettingsSearchEntryID.quickInsert
            ),
            pluginID: plugin.metadata.id,
            store: store
        )
        XCTAssertEqual(quickInsertResult?.preferredTab, .quickInsert)
        XCTAssertEqual(quickInsertResult?.revealsFileInfo, false)

        let fileInfoResult = ZshConfigSettingsSearchFocusController.focusSearchTarget(
            PluginSettingsSearchTarget(
                pluginID: plugin.metadata.id,
                entryID: ZshConfigSettingsSearchEntryID.fileInfo
            ),
            pluginID: plugin.metadata.id,
            store: store
        )
        XCTAssertEqual(fileInfoResult?.preferredTab, .editor)
        XCTAssertEqual(fileInfoResult?.revealsFileInfo, true)

        XCTAssertNil(
            ZshConfigSettingsSearchFocusController.focusSearchTarget(
                PluginSettingsSearchTarget(
                    pluginID: "other-plugin",
                    entryID: ZshConfigSettingsSearchEntryID.file(.zlogin)
                ),
                pluginID: plugin.metadata.id,
                store: store
            )
        )
        XCTAssertEqual(store.selectedType, .zshrc)
    }

    private func makeTempHomeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zsh-config-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

@MainActor
final class ZshConfigStoreTests: XCTestCase {

    func testSelectResetsUnsavedChangesAndSwitchesType() {
        let store = ZshConfigStore()
        store.editingContent += "\n# test change"
        store.markEdited()

        store.select(.zshenv)

        XCTAssertEqual(store.selectedType, .zshenv)
        XCTAssertFalse(store.hasUnsavedChanges)
        XCTAssertNil(store.saveError)
    }

    func testAppendSnippetAddsReadableSpacingAndMarksEdited() {
        let store = ZshConfigStore()
        store.editingContent = "# existing"

        store.appendSnippet("alias gs='git status'")

        XCTAssertTrue(store.editingContent.contains("\n\nalias gs='git status'"))
        XCTAssertTrue(store.hasUnsavedChanges)
    }

    func testCreateCurrentFileWritesISO8601HeaderTimestamp() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zsh-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ZshConfigStore(homeDirectory: tempDir)
        store.createCurrentFile()

        let createdURL = ZshConfigFileType.zshrc.fileURL(in: tempDir)
        let content = try String(contentsOf: createdURL, encoding: .utf8)
        let timestampPattern = try NSRegularExpression(
            pattern: #"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"#
        )
        let range = NSRange(location: 0, length: (content as NSString).length)
        XCTAssertNotNil(
            timestampPattern.firstMatch(in: content, options: [], range: range),
            "Expected ISO8601 UTC timestamp in generated file header: \(content)"
        )
    }

    func testSavingLinkedFileUpdatesTargetAndReplacesOldLinkedBackup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("zsh-store-tests-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let target = root.appendingPathComponent("dotfiles/zshrc")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try "export A=1\n".write(to: target, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        let linkURL = ZshConfigFileType.zshrc.fileURL(in: home)
        let backupURL = home.appendingPathComponent(".zshrc.bak")
        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "../dotfiles/zshrc")
        // Earlier versions left a link as the backup; its target may be gone by now.
        try fm.createSymbolicLink(atPath: backupURL.path, withDestinationPath: "../dotfiles/moved")

        let store = ZshConfigStore(homeDirectory: home)
        for content in ["export A=2\n", "export A=3\n"] {
            let previous = store.editingContent
            store.editingContent = content
            store.saveCurrentFile()

            XCTAssertNil(store.saveError)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: linkURL.path), "../dotfiles/zshrc")
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), content)
            XCTAssertEqual(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o600)
            XCTAssertThrowsError(try fm.destinationOfSymbolicLink(atPath: backupURL.path))
            XCTAssertEqual(try String(contentsOf: backupURL, encoding: .utf8), previous)
        }
        XCTAssertEqual(store.statusMap[.zshrc]?.byteSize, 11)
    }

    func testCreatingFileBehindDanglingLinkKeepsLink() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory
            .appendingPathComponent("zsh-store-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let linkURL = ZshConfigFileType.zshrc.fileURL(in: home)
        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "dotfiles-zshrc")

        let store = ZshConfigStore(homeDirectory: home)
        store.createCurrentFile()

        XCTAssertNil(store.saveError)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: linkURL.path), "dotfiles-zshrc")
        XCTAssertEqual(
            try String(contentsOf: home.appendingPathComponent("dotfiles-zshrc"), encoding: .utf8),
            store.editingContent
        )
    }

    func testFormatHeaderTimestampIsThreadSafe() async {
        let sampleDate = Date(timeIntervalSince1970: 1_700_000_000)
        let expected = ZshConfigStore.formatHeaderTimestamp(sampleDate)
        XCTAssertEqual(expected, "2023-11-14T22:13:20Z")

        await withTaskGroup(of: String.self) { group in
            for _ in 0..<32 {
                group.addTask {
                    ZshConfigStore.formatHeaderTimestamp(sampleDate)
                }
            }
            for await value in group {
                XCTAssertEqual(value, expected)
            }
        }
    }
}
