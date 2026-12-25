import XCTest
@testable import LaunchpadPlugin

@MainActor
final class LaunchpadLayoutStoreTests: XCTestCase {
    private let a = "/Applications/Alpha.app"
    private let b = "/Applications/Bravo.app"
    private let c = "/Applications/Charlie.app"
    private let d = "/Applications/Delta.app"
    private let e = "/Applications/Echo.app"

    func testEmptyStorageYieldsNilLayout() {
        let store = LaunchpadLayoutStore(storage: FakePluginStorage())

        XCTAssertNil(store.layout)
    }

    func testCorruptOrUnsupportedLayoutFallsBackToNil() throws {
        let corruptStorage = FakePluginStorage()
        corruptStorage.values["customLayout"] = Data("not json".utf8)
        XCTAssertNil(LaunchpadLayoutStore(storage: corruptStorage).layout)

        let futureStorage = FakePluginStorage()
        let futureLayout = LaunchpadLayout(
            version: LaunchpadLayout.currentVersion + 1,
            nodes: [.app(LaunchpadAppRef(id: a, name: "Alpha"))]
        )
        futureStorage.values["customLayout"] = try JSONEncoder().encode(futureLayout)
        XCTAssertNil(LaunchpadLayoutStore(storage: futureStorage).layout)
    }

    func testWrongTypeOversizedAndCollidingLayoutsFallBackAndAllowRecovery() throws {
        let wrongTypeStorage = FakePluginStorage()
        wrongTypeStorage.values["customLayout"] = "unexpected-string"
        XCTAssertNil(LaunchpadLayoutStore(storage: wrongTypeStorage).layout)

        let oversizedStorage = FakePluginStorage()
        oversizedStorage.values["customLayout"] = Data(repeating: 0x20, count: 1_024 * 1_024 + 1)
        XCTAssertNil(LaunchpadLayoutStore(storage: oversizedStorage).layout)

        let emptyIDLayout = LaunchpadLayout(nodes: [.app(LaunchpadAppRef(id: "", name: "Empty"))])
        XCTAssertFalse(LaunchpadLayoutStore.isSemanticallyValid(emptyIDLayout))

        let collidingLayout = LaunchpadLayout(nodes: [
            .folder(id: a, name: "F1", children: [LaunchpadAppRef(id: b, name: "Bravo")]),
            .folder(id: "F2", name: "F2", children: [LaunchpadAppRef(id: a, name: "Alpha")]),
        ])
        XCTAssertFalse(LaunchpadLayoutStore.isSemanticallyValid(collidingLayout))

        let collidingStorage = FakePluginStorage()
        collidingStorage.values["customLayout"] = try JSONEncoder().encode(collidingLayout)
        let store = LaunchpadLayoutStore(storage: collidingStorage)
        XCTAssertNil(store.layout)

        store.materializeIfNeeded(from: sampleApps())
        XCTAssertEqual(ids(store.layout), [a, b, c])
        XCTAssertEqual(LaunchpadLayoutStore(storage: collidingStorage).layout, store.layout)
    }

    func testMaterializePersistsAlphabeticalSnapshot() {
        let storage = FakePluginStorage()
        let store = LaunchpadLayoutStore(storage: storage)

        store.materializeIfNeeded(from: sampleApps())

        XCTAssertEqual(ids(store.layout), [a, b, c])
        XCTAssertNotNil(storage.values["customLayout"] as? Data)
    }

    func testMoveBeforeUpdatesLayout() {
        let store = LaunchpadLayoutStore(storage: FakePluginStorage())
        store.materializeIfNeeded(from: sampleApps())

        store.move(id: c, before: a)

        XCTAssertEqual(ids(store.layout), [c, a, b])
    }

    func testNoOpCaptureMoveRenameAndChildReorderDoNotWriteStorage() {
        let storage = FakePluginStorage()
        let store = LaunchpadLayoutStore(storage: storage)
        store.captureVisibleOrder(sampleApps())
        store.makeFolder(target: a, dragged: b, name: "Tools", id: "F1")

        let writesAfterSetup = storage.writeCount
        store.captureVisibleOrder(sampleApps())
        store.move(id: "F1", before: c)
        store.move(id: c, after: "F1")
        store.move(id: c, before: "/Applications/Missing.app")
        store.renameFolder("F1", name: "  Tools  ", fallback: "Untitled")
        store.moveChildWithinFolder("F1", child: a, before: b)
        store.moveChildWithinFolder("F1", child: b, after: a)
        store.moveChildWithinFolder("F1", child: a, before: "/Applications/Missing.app")
        store.ejectIntoNewFolder(source: "F1", app: b, target: a, name: "Tools", id: "F1")

        XCTAssertEqual(storage.writeCount, writesAfterSetup)
    }

    func testFolderMutationsAndIndexedLookupsStayConsistentWithPersistence() {
        let storage = FakePluginStorage()
        let store = LaunchpadLayoutStore(storage: storage)
        store.captureVisibleOrder([
            app(a, "Alpha"),
            app(b, "Bravo"),
            app(c, "Charlie"),
            app(d, "Delta"),
        ])
        store.captureVisibleOrder([
            app(a, "Alpha"),
            app(b, "Bravo"),
            app(c, "Charlie"),
            app(d, "Delta"),
            app(e, "Echo"),
        ])
        XCTAssertEqual(ids(store.layout), [a, b, c, d, e])

        store.makeFolder(target: a, dragged: b, name: "One", id: "F1")
        store.addToFolder("F1", app: c)
        store.moveChildWithinFolder("F1", child: c, before: a)
        store.ejectIntoNewFolder(source: "F1", app: c, target: d, name: "Two", id: "F2")
        store.ejectIntoFolder(source: "F1", app: b, destination: "F2")
        XCTAssertEqual(ids(store.layout), [a, "F2", e])

        store.moveOutOfFolder("F2", app: b, to: .before(a))
        store.moveOutOfFolder("F2", app: c, to: .after("F2"))
        XCTAssertEqual(ids(store.layout), [b, a, d, c, e])

        store.makeFolder(target: b, dragged: a, name: "Temp", id: "F3")
        store.dissolveFolder("F3")
        XCTAssertEqual(ids(store.layout), [b, a, d, c, e])
        XCTAssertEqual(LaunchpadLayoutStore(storage: storage).layout, store.layout)
    }

    func testRejectedWriteLeavesLayoutAndIndexIntactAndJournalRecoversOnReload() throws {
        let storage = FakePluginStorage()
        let store = LaunchpadLayoutStore(storage: storage)
        store.materializeIfNeeded(from: sampleApps())

        storage.rejectedKeys.insert("customLayout")
        store.move(id: c, before: a)
        store.makeFolder(target: a, dragged: b, name: "Rejected", id: "F1")
        XCTAssertEqual(ids(store.layout), [a, b, c])

        storage.rejectedKeys.remove("customLayout")
        store.move(id: c, before: a)
        XCTAssertEqual(ids(store.layout), [c, a, b])

        let committedBytes = try XCTUnwrap(storage.data(forKey: "customLayout"))
        let envelope: [String: Any] = [
            "formatVersion": 2,
            "keys": ["customLayout"],
            "previous": ["customLayout": committedBytes],
        ]
        storage.values["preferences-backup.restore.v2"] = try PropertyListSerialization.data(
            fromPropertyList: envelope,
            format: .binary,
            options: 0
        )
        storage.values["customLayout"] = Data("corrupted".utf8)

        store.reloadCommittedSnapshot()

        XCTAssertEqual(ids(store.layout), [c, a, b])
        XCTAssertNil(storage.values["preferences-backup.restore.v2"])
    }

    func testFolderRoundTripSurvivesPersistence() {
        let storage = FakePluginStorage()
        let store = LaunchpadLayoutStore(storage: storage)
        store.materializeIfNeeded(from: sampleApps())

        store.makeFolder(target: a, dragged: b, name: "工具", id: "F1")
        let reloaded = LaunchpadLayoutStore(storage: storage)

        guard case .folder(let id, let name, let children)? = reloaded.layout?.nodes.first else {
            return XCTFail("Expected persisted folder")
        }
        XCTAssertEqual(id, "F1")
        XCTAssertEqual(name, "工具")
        XCTAssertEqual(children.map(\.id), [a, b])
    }

    func testResetToAlphabeticalClearsLayout() {
        let storage = FakePluginStorage()
        let store = LaunchpadLayoutStore(storage: storage)
        store.materializeIfNeeded(from: sampleApps())

        store.resetToAlphabetical()

        XCTAssertNil(store.layout)
        XCTAssertNil(storage.values["customLayout"])
    }

    private func app(_ path: String, _ name: String) -> LaunchpadAppItem {
        LaunchpadAppItem(id: path, name: name, url: URL(fileURLWithPath: path))
    }

    private func sampleApps() -> [LaunchpadAppItem] {
        [app(a, "Alpha"), app(b, "Bravo"), app(c, "Charlie")]
    }

    private func ids(_ layout: LaunchpadLayout?) -> [String] {
        (layout?.nodes ?? []).map(\.rootID)
    }
}
