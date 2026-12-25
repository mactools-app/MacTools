import Foundation
import MacToolsPluginKit
import XCTest
@testable import AIAssistantPlugin

@MainActor
final class AIAssistantPromptEditorTests: XCTestCase {
    private let first = AIAssistantPrompt(id: "first", name: "First", template: "{{text}}", isEnabled: true)
    private let second = AIAssistantPrompt(id: "second", name: "Second", template: "{{text}}", isEnabled: true)

    func testOtherActionsAndCancelNeverPersistDrafts() {
        var saved: [AIAssistantPrompt] = []
        let editor = AIAssistantPromptEditor(prompts: [first, second], persist: { saved = $0; return nil },
            makePrompt: { _ in AIAssistantPrompt(id: "new", name: "New", template: "{{text}}", isEnabled: true) })
        editor.beginEditing(first.id)
        editor.updateDraft(first.id, keyPath: \.template, value: "Unsaved")
        editor.addPrompt()
        XCTAssertTrue(saved.isEmpty)
        editor.movePrompt(second.id, offset: -1)
        editor.setEnabled(second.id, false)
        XCTAssertEqual(saved.map(\.id), [second.id, first.id])
        XCTAssertFalse(saved[0].isEnabled)
        XCTAssertEqual(saved[1].template, first.template)
        editor.cancel(first.id)
        editor.cancel("new")
        // A late control callback after cancellation must not edit another row.
        editor.updateDraft("new", keyPath: \.name, value: "Late callback")
        XCTAssertEqual(editor.prompts, saved)
        XCTAssertTrue(editor.promptEditDrafts.isEmpty)
    }

    func testRejectedSavePreservesDraftAndSuccessfulRetryCommitsOnlyThatDraft() {
        var saved: [AIAssistantPrompt] = []
        let editor = AIAssistantPromptEditor(prompts: [first, second], persist: { prompts in
            guard prompts.allSatisfy({ !$0.isEnabled || $0.template.contains("{{text}}") }) else { return "Invalid template" }
            saved = prompts
            return nil
        }, makePrompt: { _ in self.first })
        editor.beginEditing(first.id)
        editor.beginEditing(second.id)
        editor.updateDraft(first.id, keyPath: \.template, value: "Invalid")
        editor.updateDraft(second.id, keyPath: \.name, value: "Other draft")
        editor.save(first.id)
        XCTAssertTrue(editor.isEditing(first.id))
        XCTAssertEqual(editor.promptEditDrafts[first.id]?.template, "Invalid")
        XCTAssertNotNil(editor.message)
        XCTAssertEqual(editor.prompts, [first, second])
        XCTAssertTrue(saved.isEmpty)
        editor.updateDraft(first.id, keyPath: \.template, value: "Fixed {{text}}")
        editor.save(first.id)
        XCTAssertFalse(editor.isEditing(first.id))
        XCTAssertTrue(editor.isEditing(second.id))
        XCTAssertNil(editor.message)
        XCTAssertEqual(saved[0].template, "Fixed {{text}}")
        XCTAssertEqual(saved[1], second)
    }

    func testRejectedToggleDoesNotLeakIntoLaterSaves() {
        var invalid = first
        invalid.isEnabled = false
        invalid.template = "No placeholder"
        let editor = AIAssistantPromptEditor(prompts: [invalid], persist: { prompts in
            prompts.contains { $0.isEnabled && !$0.template.contains("{{text}}") } ? "Invalid" : nil
        }, makePrompt: { _ in self.second })
        editor.setEnabled(invalid.id, true)
        XCTAssertFalse(editor.prompts[0].isEnabled)
        XCTAssertNotNil(editor.message)
        editor.addPrompt()
        editor.save(second.id)
        XCTAssertFalse(editor.isEditing(second.id))
        XCTAssertEqual(editor.prompts.count, 2)
        XCTAssertFalse(editor.prompts[0].isEnabled)
    }

    func testPromptStoreRejectsDuplicateIDsAndWhitespaceOnlyFieldsWithoutMutatingStorage() throws {
        let storage = AIAssistantInMemoryPluginStorage()
        let store = AIAssistantPromptStore(storage: storage)
        try store.savePrompts([first])

        let duplicateExact = AIAssistantPrompt(id: first.id, name: "Duplicate", template: "{{text}}", isEnabled: true)
        XCTAssertThrowsError(try store.savePrompts([first, duplicateExact])) { error in
            XCTAssertEqual((error as? AIAssistantPromptStoreValidationError)?.reason, .duplicatePromptID(first.id))
        }

        let duplicatePadded = AIAssistantPrompt(id: " \(first.id)\n", name: "Padded", template: "{{text}}", isEnabled: true)
        XCTAssertThrowsError(try store.savePrompts([first, duplicatePadded])) { error in
            XCTAssertEqual((error as? AIAssistantPromptStoreValidationError)?.reason, .duplicatePromptID(first.id))
        }

        let blankID = AIAssistantPrompt(id: " \t\n ", name: "Valid", template: "{{text}}", isEnabled: true)
        XCTAssertThrowsError(try store.savePrompts([blankID])) { error in
            XCTAssertEqual((error as? AIAssistantPromptStoreValidationError)?.reason, .blankPromptID)
        }

        let blankName = AIAssistantPrompt(id: "valid-id", name: " \n\t ", template: "{{text}}", isEnabled: true)
        XCTAssertThrowsError(try store.savePrompts([blankName])) { error in
            XCTAssertEqual((error as? AIAssistantPromptStoreValidationError)?.reason, .blankPromptName)
        }

        let enabledBlankTemplate = AIAssistantPrompt(id: "valid-id", name: "Valid", template: " \t\n ", isEnabled: true)
        XCTAssertThrowsError(try store.savePrompts([enabledBlankTemplate])) { error in
            XCTAssertEqual((error as? AIAssistantPromptStoreValidationError)?.reason, .blankPromptTemplate)
        }

        let nanTemperature = AIAssistantPrompt(id: "valid-id", name: "Valid", template: "{{text}}", isEnabled: true, temperature: .nan)
        XCTAssertThrowsError(try store.savePrompts([nanTemperature])) { error in
            XCTAssertEqual((error as? AIAssistantPromptStoreValidationError)?.reason, .nonFiniteTemperature)
        }

        XCTAssertEqual(store.loadPrompts(), [first])
    }

    func testPromptStorePreservesDisabledDraftWithBlankTemplate() throws {
        let storage = AIAssistantInMemoryPluginStorage()
        let store = AIAssistantPromptStore(storage: storage)
        let disabledDraft = AIAssistantPrompt(id: "disabled-draft", name: "Draft", template: "", isEnabled: false)

        try store.savePrompts([disabledDraft])
        XCTAssertEqual(store.loadPrompts(), [disabledDraft])

        try store.savePrompts([first, disabledDraft])
        XCTAssertEqual(store.loadPrompts(), [first, disabledDraft])
    }

    func testPromptStoreLoadSanitizesCorruptedDuplicateAndWhitespaceEntries() throws {
        let storage = AIAssistantInMemoryPluginStorage()
        let store = AIAssistantPromptStore(storage: storage)
        let disabledDraft = AIAssistantPrompt(id: "disabled-blank", name: "Draft", template: " \n ", isEnabled: false)

        let dirtyPayload: [AIAssistantPrompt] = [
            AIAssistantPrompt(id: first.id, name: "   ", template: "{{text}}", isEnabled: true),
            first,
            AIAssistantPrompt(id: first.id, name: "Duplicate Exact", template: "{{text}}", isEnabled: true),
            AIAssistantPrompt(id: " \(first.id) ", name: "Duplicate Padded", template: "{{text}}", isEnabled: true),
            AIAssistantPrompt(id: "   ", name: "Blank ID", template: "{{text}}", isEnabled: true),
            AIAssistantPrompt(id: "blank-template", name: "Blank Template", template: " \n ", isEnabled: true),
            disabledDraft,
            second,
        ]
        storage.set(try JSONEncoder().encode(dirtyPayload), forKey: AIAssistantConstants.StorageKey.prompts)
        XCTAssertEqual(store.loadPrompts(), [first, disabledDraft, second])

        let allInvalidPayload: [AIAssistantPrompt] = [
            AIAssistantPrompt(id: " ", name: "Bad", template: "{{text}}", isEnabled: true),
            AIAssistantPrompt(id: "x", name: "Bad", template: " \n ", isEnabled: true),
        ]
        storage.set(try JSONEncoder().encode(allInvalidPayload), forKey: AIAssistantConstants.StorageKey.prompts)
        XCTAssertEqual(store.loadPrompts().map(\.id), ["translate", "summarize", "polish"])

        try store.savePrompts([])
        XCTAssertTrue(store.loadPrompts().isEmpty)
    }

    func testPromptStoreRollsBackOnBlockedWrite() throws {
        let storage = AIAssistantInMemoryPluginStorage()
        let store = AIAssistantPromptStore(storage: storage)
        try store.savePrompts([first])
        storage.blockedSetKeys = [AIAssistantConstants.StorageKey.prompts]

        XCTAssertThrowsError(try store.savePrompts([second]))
        storage.blockedSetKeys = []
        XCTAssertEqual(store.loadPrompts(), [first])
    }

    func testPromptStoreRollsBackOnCorruptedWrite() throws {
        let existingStorage = CorruptingPromptStorage()
        let existingStore = AIAssistantPromptStore(storage: existingStorage)
        try existingStore.savePrompts([first])
        let baselineData = existingStorage.data(forKey: AIAssistantConstants.StorageKey.prompts)
        existingStorage.corruptNextWriteForKey = AIAssistantConstants.StorageKey.prompts

        XCTAssertThrowsError(try existingStore.savePrompts([second]))
        XCTAssertEqual(existingStorage.data(forKey: AIAssistantConstants.StorageKey.prompts), baselineData)
        XCTAssertEqual(existingStore.loadPrompts(), [first])

        let emptyStorage = CorruptingPromptStorage()
        let emptyStore = AIAssistantPromptStore(storage: emptyStorage)
        emptyStorage.corruptNextWriteForKey = AIAssistantConstants.StorageKey.prompts

        XCTAssertThrowsError(try emptyStore.savePrompts([first]))
        XCTAssertNil(emptyStorage.object(forKey: AIAssistantConstants.StorageKey.prompts))
        XCTAssertEqual(emptyStore.loadPrompts().map(\.id), ["translate", "summarize", "polish"])
    }

    func testPromptStoreRollsBackNonNSObjectPreviousValueOnWriteFailure() {
        struct NonNSObjectMarker: Equatable { let tag: String }

        let storage = CorruptingPromptStorage()
        let marker = NonNSObjectMarker(tag: "original")
        storage.set(marker, forKey: AIAssistantConstants.StorageKey.prompts)
        storage.clearOnNextWriteForKey = AIAssistantConstants.StorageKey.prompts
        let store = AIAssistantPromptStore(storage: storage)

        XCTAssertThrowsError(try store.savePrompts([first]))
        XCTAssertEqual(storage.object(forKey: AIAssistantConstants.StorageKey.prompts) as? NonNSObjectMarker, marker)
    }

    func testPromptStoreValidationErrorsUseStoreLocalization() throws {
        let bundleURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AIAssistantPromptStoreLoc-\(UUID().uuidString).bundle", isDirectory: true)
        let lprojURL = bundleURL.appendingPathComponent("en.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: lprojURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundleURL) }

        let strings = """
        "settings.prompt.error.emptyName" = "Prompt name cannot be empty.";
        "prompt.error.missingTextPlaceholder" = "Prompt must contain {{text}}.";
        """
        try strings.write(
            to: lprojURL.appendingPathComponent("Localizable.strings"),
            atomically: true,
            encoding: .utf8
        )
        let bundle = try XCTUnwrap(Bundle(url: bundleURL))
        let store = AIAssistantPromptStore(
            storage: AIAssistantInMemoryPluginStorage(),
            localization: PluginLocalization(bundle: bundle)
        )

        let blankName = AIAssistantPrompt(id: "blank-name", name: "   ", template: "{{text}}", isEnabled: true)
        XCTAssertThrowsError(try store.savePrompts([blankName])) { error in
            XCTAssertEqual(error.localizedDescription, "Prompt name cannot be empty.")
        }

        let blankTemplate = AIAssistantPrompt(id: "blank-tpl", name: "Valid", template: "   ", isEnabled: true)
        XCTAssertThrowsError(try store.savePrompts([blankTemplate])) { error in
            XCTAssertEqual(error.localizedDescription, "Prompt must contain {{text}}.")
        }
    }
}

@MainActor
private final class CorruptingPromptStorage: PluginStorage {
    private var values: [String: Any] = [:]
    var corruptNextWriteForKey: String?
    var clearOnNextWriteForKey: String?

    func object(forKey key: String) -> Any? { values[key] }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func string(forKey key: String) -> String? { values[key] as? String }
    func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }

    func set(_ value: Any?, forKey key: String) {
        if clearOnNextWriteForKey == key {
            clearOnNextWriteForKey = nil
            values.removeValue(forKey: key)
            return
        }
        if corruptNextWriteForKey == key {
            corruptNextWriteForKey = nil
            values[key] = Data("corrupted-partial-write".utf8)
            return
        }
        guard let value else {
            removeObject(forKey: key)
            return
        }
        values[key] = value
    }

    func removeObject(forKey key: String) {
        values.removeValue(forKey: key)
    }

    func migrateValueIfNeeded(fromLegacyKey legacyKey: String, to key: String) {
        guard values[key] == nil, let value = values[legacyKey] else { return }
        values[key] = value
        values.removeValue(forKey: legacyKey)
    }
}
