import XCTest
import MacToolsPluginKit
@testable import MacTools
@testable import LaunchControlPlugin

@MainActor
final class LaunchControlNotesStoreTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "LaunchControlNotesStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeStore() -> LaunchControlNotesStore {
        LaunchControlNotesStore(userDefaults: defaults)
    }

    func testNotesPersistIndependentlyAndCanBeCleared() {
        let store = makeStore()
        store.setNote("  a-note  ", for: "a")
        store.setNote("b-note", for: "b")
        XCTAssertEqual(makeStore().allNotes(), ["a": "a-note", "b": "b-note"])

        store.setNote("   \n  ", for: "a")
        XCTAssertEqual(makeStore().allNotes(), ["b": "b-note"])
        XCTAssertEqual(makeStore().note(for: "a"), "")

        store.setNote("", for: "b")
        XCTAssertTrue(makeStore().allNotes().isEmpty)
    }

    func testStoresInvalidateCacheAfterExternalStorageOverwrite() throws {
        let context = PluginRuntimeContext(
            pluginID: "launch-control",
            storage: UserDefaultsPluginStorage(pluginID: "launch-control", userDefaults: defaults)
        )
        let favorites = LaunchControlFavoritesStore(context: context)
        let notes = LaunchControlNotesStore(context: context)

        XCTAssertTrue(favorites.favoriteItemIDs().isEmpty)
        XCTAssertTrue(favorites.favoriteItemIDs().isEmpty)
        XCTAssertTrue(favorites.setFavorite(true, for: "item-a"))
        XCTAssertTrue(notes.setNote("initial", for: "item-a"))
        XCTAssertEqual(favorites.favoriteItemIDs(), ["item-a"])
        XCTAssertEqual(notes.note(for: "item-a"), "initial")

        context.storage.set(["item-b"], forKey: LaunchControlPortablePreferences.Key.favorites)
        let overwritten = try JSONEncoder().encode(["item-b": "restored"])
        context.storage.set(overwritten, forKey: LaunchControlPortablePreferences.Key.notes)

        XCTAssertEqual(favorites.favoriteItemIDs(), ["item-b"])
        XCTAssertFalse(favorites.isFavorite("item-a"))
        XCTAssertEqual(notes.note(for: "item-a"), "")
        XCTAssertEqual(notes.note(for: "item-b"), "restored")

        context.storage.removeObject(forKey: LaunchControlPortablePreferences.Key.favorites)
        context.storage.removeObject(forKey: LaunchControlPortablePreferences.Key.notes)
        XCTAssertTrue(favorites.favoriteItemIDs().isEmpty)
        XCTAssertTrue(notes.allNotes().isEmpty)
    }

    func testRefreshPersistedStatePreservesEqualLabelOrder() {
        let context = PluginRuntimeContext(
            pluginID: "launch-control",
            storage: UserDefaultsPluginStorage(pluginID: "launch-control", userDefaults: defaults)
        )
        let first = LaunchControlItem(
            id: "/a.plist",
            label: "com.example.App",
            plistURL: URL(fileURLWithPath: "/a.plist"),
            scope: .user,
            origin: .userCreated,
            state: .loaded,
            pid: nil,
            lastExitStatus: 0,
            programArguments: ["/bin/sh"],
            runAtLoad: false,
            keepAliveDescription: nil,
            startInterval: nil,
            startCalendarDescription: nil,
            rawPlist: "",
            launchctlDomain: "gui/501",
            isDisabled: false,
            isLoaded: true,
            isFavorite: false
        )
        let second = LaunchControlItem(
            id: "/b.plist",
            label: "com.example.app",
            plistURL: URL(fileURLWithPath: "/b.plist"),
            scope: .user,
            origin: .userCreated,
            state: .loaded,
            pid: nil,
            lastExitStatus: 0,
            programArguments: ["/bin/sh"],
            runAtLoad: false,
            keepAliveDescription: nil,
            startInterval: nil,
            startCalendarDescription: nil,
            rawPlist: "",
            launchctlDomain: "gui/501",
            isDisabled: false,
            isLoaded: true,
            isFavorite: false
        )
        let controller = LaunchControlController(
            context: context,
            initialSnapshot: LaunchControlSnapshot(items: [first, second])
        )
        controller.setNote("updated", for: first)
        XCTAssertEqual(controller.snapshot.items.map(\.id), ["/a.plist", "/b.plist"])
    }
}
