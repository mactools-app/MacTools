import AppKit
import CryptoKit
import Foundation
import MacToolsPluginKit
import SQLite3
import XCTest
@testable import ClipboardHistoryPlugin

final class IncrementalEncryptedClipboardHistoryStoreTests: XCTestCase {
    private enum TestError: Error {
        case maintenanceFailed
        case invalidMetadata
        case sqlite(Int32)
    }

    func testRoundTripKeepsMetadataAndPayloadEncryptedAndLoadsPayloadLazily() throws {
        let fixture = try makeFixture()
        let secret = "multi-gigabyte-ready-secret"
        let item = ClipboardHistoryItem(
            id: UUID(),
            text: secret,
            capturedAt: Date(timeIntervalSince1970: 12_345),
            sourceApplication: ClipboardSourceApplication(
                bundleIdentifier: "com.example.Editor",
                name: "Secret Editor"
            ),
            isPinned: true,
            lastUsedAt: nil
        )

        try fixture.store.save([item])
        XCTAssertNil(item.payload)
        XCTAssertEqual(try item.loadPayload().plainText, secret)
        let rawDatabase = try Data(contentsOf: fixture.databaseURL)
        XCTAssertNil(rawDatabase.range(of: Data(secret.utf8)))
        XCTAssertNil(rawDatabase.range(of: Data("Secret Editor".utf8)))

        let reopened = IncrementalEncryptedClipboardHistoryStore(
            databaseURL: fixture.databaseURL,
            keyStore: fixture.keyStore
        )
        let loaded = try reopened.load()
        let loadedItem = try XCTUnwrap(loaded.first)
        XCTAssertNil(loadedItem.payload)
        XCTAssertEqual(loadedItem.text, secret)
        XCTAssertEqual(try loadedItem.loadPayload().plainText, secret)
        XCTAssertNotNil(loadedItem.payload)
    }

    func testRichTextColorRemainsFilterableAfterReloadWithLazyPayload() throws {
        let fixture = try makeFixture()
        let payload = ClipboardHistoryPayload(pasteboardItems: [.init(representations: [
            .init(typeIdentifier: ClipboardRepresentationType.rtf, data: Data("{\\rtf1\\b #f608}".utf8)),
            .init(typeIdentifier: ClipboardRepresentationType.plainText, data: Data("Design token coral".utf8)),
        ])])
        let item = ClipboardHistoryItem(
            id: UUID(), payload: payload, capturedAt: Date(), sourceApplication: nil,
            isPinned: false, lastUsedAt: nil, richTextColorLiteral: "#f608", richTextColorVerificationState: .verified
        )
        try fixture.store.save([item])

        let reopened = IncrementalEncryptedClipboardHistoryStore(databaseURL: fixture.databaseURL, keyStore: fixture.keyStore)
        let loaded = try XCTUnwrap(reopened.load().first)
        XCTAssertNil(loaded.payload)
        XCTAssertTrue(ClipboardHistoryContentFilter.color.matches(loaded))
        XCTAssertTrue(loaded.hasCheckedRichTextColor)
        XCTAssertEqual(loaded.previewFallbackText, "Design token coral")
        XCTAssertTrue(ClipboardHistorySearch.matches(index: loaded.searchIndex, query: "design token coral"))
        XCTAssertTrue(ClipboardHistorySearch.matches(index: loaded.searchIndex, query: "#f608"))
        let swatchHex = try XCTUnwrap(ClipboardColorValue.literal(for: loaded)?.hex)
        XCTAssertEqual(swatchHex, "#FF660088")
        XCTAssertTrue(ClipboardHistorySearch.matches(index: loaded.searchIndex, query: swatchHex))
        XCTAssertEqual(try loaded.loadPayload(), payload)
    }

    @MainActor
    func testOlderRichTextRowsResolvePlainTextEligibilityOnDemandAndPersistIt() async throws {
        let fixture = try makeFixture()
        let limit = ClipboardRichTextInterpretation.maximumFormattedByteCount
        let html = "<b>#123ABC</b><!--" + String(repeating: "h", count: limit * 3 / 4) + "-->"
        let items = [limit * 3 / 4, limit, limit].map { alternateSize in
            let rtf = "{\\rtf1{\\*\\comment " + String(repeating: "r", count: alternateSize) + "}#123ABC}"
            let payload = ClipboardHistoryPayload(pasteboardItems: [.init(representations: [
                .init(typeIdentifier: ClipboardRepresentationType.html, data: Data(html.utf8)),
                .init(typeIdentifier: ClipboardRepresentationType.rtf, data: Data(rtf.utf8)),
            ])])
            return ClipboardHistoryItem(id: UUID(), payload: payload, capturedAt: .now, sourceApplication: nil,
                isPinned: false, lastUsedAt: nil, richTextColorLiteral: "#123ABC", richTextColorVerificationState: .verified)
        }
        try fixture.store.save(items)
        let expectedAvailability = [true, false, false]
        XCTAssertEqual(items.map(ClipboardPlainTextConversion.isAvailable(for:)), expectedAvailability)

        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(fixture.databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        let connection = try XCTUnwrap(database)
        defer { sqlite3_close(connection) }
        let key = SymmetricKey(data: try XCTUnwrap(fixture.keyStore.loadKey()))
        for (index, item) in items.enumerated() {
            try editMetadata(for: item.id, key: key, database: connection) { metadata in
                XCTAssertEqual(metadata.allowsRichTextImport, expectedAvailability[index])
                XCTAssertEqual(metadata.allowsPreferredRichTextImport, true)
                // Simulate an earlier draft that wrote the preferred-format flag under the old key.
                metadata.allowsRichTextImport = true
                metadata.allowsPreferredRichTextImport = nil
                metadata.allowsPlainTextRichImport = nil
                if index == 2 { metadata.colorVerificationState = nil }
            }
        }

        let reopened = IncrementalEncryptedClipboardHistoryStore(databaseURL: fixture.databaseURL, keyStore: fixture.keyStore)
        let suite = "ClipboardEligibilityTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ClipboardHistorySettingsStore(storage: UserDefaultsPluginStorage(pluginID: "test", userDefaults: defaults))
        let privateBoard = NSPasteboard.withUniqueName()
        defer { privateBoard.releaseGlobally() }
        let controller = ClipboardHistoryController(settings: settings,
            pasteboard: GeneralClipboardPasteboard(pasteboard: privateBoard), persistence: reopened, monitoringInterval: 60)
        controller.start()
        defer { if controller.isLoaded { controller.stop() } }
        for _ in 0..<100 where !controller.isLoaded { try await Task.sleep(for: .milliseconds(10)) }
        await controller.waitForRichTextColorVerificationForTesting()
        let loaded = Dictionary(uniqueKeysWithValues: controller.items.map { ($0.id, $0) })
        for (item, expectedAvailability) in zip(items, expectedAvailability) {
            let restored = try XCTUnwrap(loaded[item.id])
            XCTAssertNil(restored.payload)
            XCTAssertTrue(restored.mayHaveImportableRichText)
            XCTAssertNil(restored.allowsPlainTextRichImport)
            XCTAssertFalse(ClipboardPlainTextConversion.isAvailable(for: restored))
            await controller.resolvePlainTextRichImportEligibility(for: restored)
            let resolved = try XCTUnwrap(controller.items.first { $0.id == restored.id })
            XCTAssertEqual(ClipboardPlainTextConversion.isAvailable(for: resolved), expectedAvailability)
            XCTAssertNil(resolved.payload)
        }
        controller.stop() // Flush the metadata writes before opening a new store.
        let persisted = try IncrementalEncryptedClipboardHistoryStore(databaseURL: fixture.databaseURL, keyStore: fixture.keyStore).load()
        let byID = Dictionary(uniqueKeysWithValues: persisted.map { ($0.id, $0) })
        for (item, expectedAvailability) in zip(items, expectedAvailability) {
            let resolved = try XCTUnwrap(byID[item.id])
            XCTAssertEqual(resolved.allowsPlainTextRichImport, expectedAvailability)
            XCTAssertNil(resolved.payload)
        }
    }

    func testTargetedChangesPreserveUnchangedEncryptedRowsAndLazyPayloads() throws {
        let fixture = try makeFixture()
        let originals = (0..<3).map(sampleItem)
        try fixture.store.save(originals)
        var loaded = try fixture.store.load()
        let editedID = loaded[0].id
        let untouchedID = loaded[1].id
        let previous = loaded
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(fixture.databaseURL.path, &database, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        let connection = try XCTUnwrap(database)
        defer { sqlite3_close(connection) }
        let untouchedMetadata = try metadata(for: untouchedID, database: connection)
        loaded[0].setSavedMetadata(ClipboardHistorySavedMetadata(title: "Keep", savedAt: Date()))
        loaded.removeLast()
        try fixture.store.saveChanges(
            loaded,
            applying: ClipboardHistoryMutation.between(previous, loaded)
        )
        XCTAssertEqual(try metadata(for: untouchedID, database: connection), untouchedMetadata)
        XCTAssertTrue(loaded.allSatisfy { $0.payload == nil })
        let reopened = IncrementalEncryptedClipboardHistoryStore(databaseURL: fixture.databaseURL, keyStore: fixture.keyStore)
        let verified = try reopened.load()
        XCTAssertEqual(Set(verified.map(\.id)), [editedID, untouchedID])
        XCTAssertTrue(try XCTUnwrap(verified.first { $0.id == editedID }).isSaved)
        XCTAssertTrue(verified.allSatisfy { $0.payload == nil })
    }

    func testTargetedSaveDoesNotRecreateDeletedItemFromStaleMetadata() throws {
        let fixture = try makeFixture()
        let original = sampleItem(index: 1)
        try fixture.store.save([original])
        let loaded = try XCTUnwrap(fixture.store.load().first)
        var staleUsage = loaded
        staleUsage.lastUsedAt = Date(timeIntervalSince1970: 500)
        let mutation = ClipboardHistoryMutation(changes: [
            .init(id: loaded.id, before: loaded, after: nil),
            .init(id: loaded.id, before: loaded, after: staleUsage),
        ])
        let expected = mutation.applying(to: [loaded])

        try fixture.store.saveChanges(expected, applying: mutation)

        XCTAssertTrue(try fixture.store.load().isEmpty)
    }

    func testMixedHistoryAndSnippetDeletionCommitsInOneSharedTransaction() throws {
        let fixture = try makeFixture()
        let coordinator = ClipboardDatabaseAccessCoordinator()
        let historyStore = IncrementalEncryptedClipboardHistoryStore(
            databaseURL: fixture.databaseURL,
            keyStore: fixture.keyStore,
            databaseAccess: coordinator
        )
        let savedStore = IncrementalEncryptedClipboardSavedLibraryStore(
            databaseURL: fixture.databaseURL,
            keyStore: fixture.keyStore,
            databaseAccess: coordinator
        )
        let historyItem = sampleItem(index: 1)
        let snippet = ClipboardSavedItem(
            title: "Reusable",
            keyword: ";reuse",
            savedKind: .snippet,
            payload: .plainText("Reusable text"),
            templateText: "Reusable text"
        )
        try historyStore.save([historyItem])
        try savedStore.save(snippet, payloadChanged: true)
        let mutation = ClipboardHistoryMutation.between([historyItem], [])

        try historyStore.saveChanges(
            [],
            applying: mutation,
            deletingSavedItemIDs: [snippet.id]
        )

        XCTAssertTrue(try historyStore.load().isEmpty)
        XCTAssertTrue(try savedStore.load().isEmpty)
    }

    func testRoundTripPreservesUnifiedHistoryAndSavedRolesOnOneItem() throws {
        let fixture = try makeFixture()
        var item = sampleItem(index: 1)
        item.setHistoryMembership(false)
        item.setSavedMetadata(ClipboardHistorySavedMetadata(
            title: "Reusable value",
            tags: ["project", "email"],
            savedAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 200)
        ))

        try fixture.store.save([item])

        let reopened = IncrementalEncryptedClipboardHistoryStore(
            databaseURL: fixture.databaseURL,
            keyStore: fixture.keyStore
        )
        let loaded = try XCTUnwrap(reopened.load().first)
        XCTAssertEqual(loaded.id, item.id)
        XCTAssertFalse(loaded.isInHistory)
        XCTAssertTrue(loaded.isSaved)
        XCTAssertEqual(loaded.savedMetadata, item.savedMetadata)
        XCTAssertEqual(try loaded.loadPayload().plainText, item.text)
        XCTAssertEqual(ClipboardHistorySearch.filter([loaded], query: "project"), [loaded])
    }

    func testResetRemovesEverySQLiteSidecarLegacyFileAndKey() throws {
        let fixture = try makeFixture()
        let legacyURL = fixture.directoryURL.appendingPathComponent("history.mth")
        let store = IncrementalEncryptedClipboardHistoryStore(
            databaseURL: fixture.databaseURL,
            legacyFileURL: legacyURL,
            keyStore: fixture.keyStore
        )
        try store.save([sampleItem(index: 1)])
        try Data("legacy".utf8).write(to: legacyURL)
        let sidecars = ["-journal", "-wal", "-shm"].map {
            URL(fileURLWithPath: fixture.databaseURL.path + $0)
        }
        for sidecar in sidecars {
            FileManager.default.createFile(atPath: sidecar.path, contents: Data("sidecar".utf8))
        }

        try store.reset()

        for url in [fixture.databaseURL, legacyURL] + sidecars {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), url.path)
        }
        XCTAssertTrue(fixture.keyStore.didDelete)
        XCTAssertNil(fixture.keyStore.currentKey)
    }

    func testResetRotatesEncryptionKeyBeforeNewHistoryIsWritten() throws {
        let fixture = try makeFixture()
        try fixture.store.save([sampleItem(index: 1)])
        let previousKey = try XCTUnwrap(fixture.keyStore.currentKey)

        try fixture.store.reset()
        try fixture.store.prepare()

        let replacementKey = try XCTUnwrap(fixture.keyStore.currentKey)
        XCTAssertNotEqual(replacementKey, previousKey)
        XCTAssertTrue(try fixture.store.load().isEmpty)
    }

    func testResetKeyDeletionFailurePreservesHistoryUntilRotationCanSucceed() throws {
        let fixture = try makeFixture()
        try fixture.store.save([sampleItem(index: 1)])
        let previousKey = try XCTUnwrap(fixture.keyStore.currentKey)
        fixture.keyStore.failNextDelete()

        XCTAssertThrowsError(try fixture.store.reset())
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.databaseURL.path))
        XCTAssertEqual(fixture.keyStore.currentKey, previousKey)
        XCTAssertEqual(try fixture.store.load().map(\.text), ["clipboard item 1"])

        try fixture.store.reset()
        try fixture.store.prepare()
        XCTAssertNotEqual(fixture.keyStore.currentKey, previousKey)
        XCTAssertTrue(try fixture.store.load().isEmpty)
    }

    func testLegacyEncryptedFileMigratesOnceWithoutLosingPayload() throws {
        let fixture = try makeFixture()
        let legacyURL = fixture.directoryURL.appendingPathComponent("history.mth")
        let legacyStore = EncryptedClipboardHistoryStore(
            fileURL: legacyURL,
            keyStore: fixture.keyStore
        )
        let item = sampleItem(index: 2)
        try legacyStore.save([item])

        let migratingStore = IncrementalEncryptedClipboardHistoryStore(
            databaseURL: fixture.databaseURL,
            legacyFileURL: legacyURL,
            keyStore: fixture.keyStore
        )
        let loaded = try migratingStore.load()

        XCTAssertEqual(loaded, [item])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.databaseURL.path))
        XCTAssertEqual(try loaded[0].loadPayload().plainText, item.text)
    }

    private func makeFixture(
        postCommitMaintenance: (@Sendable () throws -> Void)? = nil
    ) throws -> (
        store: IncrementalEncryptedClipboardHistoryStore,
        directoryURL: URL,
        databaseURL: URL,
        keyStore: InMemoryClipboardHistoryKeyStore
    ) {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("IncrementalClipboardHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directoryURL)
        }
        let databaseURL = directoryURL.appendingPathComponent("history.sqlite3")
        let keyStore = InMemoryClipboardHistoryKeyStore()
        return (
            IncrementalEncryptedClipboardHistoryStore(
                databaseURL: databaseURL,
                keyStore: keyStore,
                postCommitMaintenance: postCommitMaintenance
            ),
            directoryURL,
            databaseURL,
            keyStore
        )
    }

    private func sampleItem(index: Int) -> ClipboardHistoryItem {
        ClipboardHistoryItem(
            id: UUID(),
            text: "clipboard item \(index)",
            capturedAt: Date(timeIntervalSince1970: TimeInterval(index)),
            sourceApplication: nil,
            isPinned: false,
            lastUsedAt: nil
        )
    }

    private func metadata(for id: UUID, database: OpaquePointer) throws -> Data {
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(
            database,
            "SELECT metadata FROM items WHERE id = ?",
            -1,
            &statement,
            nil
        )
        guard prepareResult == SQLITE_OK, let statement else {
            throw TestError.sqlite(prepareResult)
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, id.uuidString, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW,
              let bytes = sqlite3_column_blob(statement, 0) else {
            throw TestError.invalidMetadata
        }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
    }

    private func editMetadata(
        for id: UUID,
        key: SymmetricKey,
        database: OpaquePointer,
        edit: (inout IncrementalEncryptedClipboardHistoryStore.StoredMetadata) -> Void
    ) throws {
        let envelope = try metadata(for: id, database: database)
        let header = Data("MTHM1".utf8)
        let authenticatedID = Data(id.uuidString.utf8)
        let box = try AES.GCM.SealedBox(combined: envelope.dropFirst(header.count))
        let plaintext = try AES.GCM.open(box, using: key, authenticating: authenticatedID)
        var metadata = try JSONDecoder().decode(IncrementalEncryptedClipboardHistoryStore.StoredMetadata.self, from: plaintext)
        edit(&metadata)
        let sealed = try AES.GCM.seal(JSONEncoder().encode(metadata), using: key, authenticating: authenticatedID)
        let updated = header + (try XCTUnwrap(sealed.combined))
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, "UPDATE items SET metadata = ? WHERE id = ?", -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw TestError.sqlite(result) }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let binding = updated.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), transient)
        }
        XCTAssertEqual(binding, SQLITE_OK)
        XCTAssertEqual(sqlite3_bind_text(statement, 2, id.uuidString, -1, transient), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

}
