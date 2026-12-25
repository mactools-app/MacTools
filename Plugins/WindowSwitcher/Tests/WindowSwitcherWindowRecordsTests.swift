import AppKit
import os
import XCTest
@testable import WindowSwitcherPlugin

private final class WindowRecordResponse: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [WindowSwitcherWindowRecord]?
    init(_ value: [WindowSwitcherWindowRecord]?) { self.value = value }
    func set(_ value: [WindowSwitcherWindowRecord]?) { lock.lock(); defer { lock.unlock() }; self.value = value }
    func get() -> [WindowSwitcherWindowRecord]? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class BlockingWindowRecords: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var completions = 0
    private var blocked = true
    let release = DispatchSemaphore(value: 0)

    var counts: (started: Int, completed: Int) {
        lock.lock(); defer { lock.unlock() }
        return (calls, completions)
    }

    func unblock() { lock.lock(); blocked = false; lock.unlock() }

    func read() -> [WindowSwitcherWindowRecord]? {
        lock.lock()
        calls += 1
        let number = calls
        let shouldWait = blocked
        lock.unlock()
        if shouldWait { _ = release.wait(timeout: .now() + 3) }
        lock.lock(); completions += 1; lock.unlock()
        return [.init(windowNumber: UInt32(number), processIdentifier: 42, title: "Fixture", isOnScreen: true,
                      bounds: CGRect(x: 0, y: 30, width: 800, height: 600))]
    }
}

@MainActor
final class WindowSwitcherWindowRecordsTests: XCTestCase {
    func testCancellingOneWaiterDoesNotCancelOtherWaiters() async throws {
        let provider = BlockingWindowRecords()
        let reader = WindowSwitcherWindowRecords(windowRecordRefreshTimeout: 2, windowRecordProvider: { provider.read() })
        defer { provider.release.signal(); reader.stop() }
        let first = Task { await reader.freshWindowRecordSnapshot() }
        let second = Task { await reader.freshWindowRecordSnapshot() }
        try await waitUntil { provider.counts.started == 1 }
        first.cancel()
        let cancelled = await first.value
        XCTAssertFalse(cancelled.isFresh)
        provider.release.signal()
        let snapshot = await second.value
        XCTAssertTrue(snapshot.isFresh)
        XCTAssertEqual(provider.counts.started, 1)
        XCTAssertEqual(snapshot.records.map(\.windowNumber), [1])
    }

    func testTimeoutKeepsPhysicalQueriesBoundedAndIgnoresTheirLateResults() async throws {
        let provider = BlockingWindowRecords()
        let reader = WindowSwitcherWindowRecords(windowRecordRefreshTimeout: 0.03, windowRecordProvider: { provider.read() })
        defer { provider.release.signal(); provider.release.signal(); reader.stop() }
        let first = await reader.freshWindowRecordSnapshot()
        let second = await reader.freshWindowRecordSnapshot()
        let blocked = await reader.freshWindowRecordSnapshot()
        XCTAssertFalse(first.isFresh)
        XCTAssertFalse(second.isFresh)
        XCTAssertFalse(blocked.isFresh)
        XCTAssertEqual(provider.counts.started, 2)
        provider.unblock()
        provider.release.signal()
        provider.release.signal()
        try await waitUntil { provider.counts.completed == 2 }
        // Allow the completion messages, not just the provider calls, to return.
        await Task.yield()
        let current = await reader.freshWindowRecordSnapshot()
        XCTAssertTrue(current.isFresh)
        XCTAssertEqual(current.records.map(\.windowNumber), [3])
    }

    func testStopResumesWaitersWithoutWaitingForSystemQuery() async throws {
        let provider = BlockingWindowRecords()
        let reader = WindowSwitcherWindowRecords(windowRecordRefreshTimeout: 2, windowRecordProvider: { provider.read() })
        defer { provider.release.signal(); reader.stop() }
        let task = Task { await reader.freshWindowRecordSnapshot() }
        try await waitUntil { provider.counts.started == 1 }
        reader.stop()
        let stopped = await task.value
        XCTAssertFalse(stopped.isFresh)
        XCTAssertTrue(stopped.records.isEmpty)
        XCTAssertEqual(provider.counts.completed, 0)
        provider.unblock()
        let current = await reader.freshWindowRecordSnapshot()
        XCTAssertTrue(current.isFresh)
        XCTAssertEqual(current.records.map(\.windowNumber), [2])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    func testInventorySharesTopologyAndRefreshesItOnNextScan() {
        let records = (1...3).map {
            WindowSwitcherWindowRecord(windowNumber: UInt32($0), processIdentifier: 42, title: "Fixture",
                isOnScreen: false, bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        var displayReads = 0
        var membershipReads: [CGWindowID] = []
        var currentSpace = 1
        let displays: () -> [[String: Any]]? = {
            displayReads += 1
            return [["Current Space": ["ManagedSpaceID": currentSpace],
                     "Spaces": [["id64": 2, "type": 4]]]]
        }
        let memberships: (CGWindowID) -> [UInt64]? = {
            membershipReads.append($0)
            return [UInt64($0)]
        }
        let first = WindowSwitcherSpaceMembership.classify(records: records, loadDisplays: displays, loadMemberships: memberships)
        XCTAssertEqual(displayReads, 1)
        XCTAssertEqual(membershipReads, [1, 2, 3])
        XCTAssertEqual(first.map(\.isOnActiveSpace), [true, false, false])
        XCTAssertEqual(first.map(\.isOnFullscreenSpace), [false, true, false])
        currentSpace = 2
        let second = WindowSwitcherSpaceMembership.classify(records: records, loadDisplays: displays, loadMemberships: memberships)
        XCTAssertEqual(displayReads, 2)
        XCTAssertEqual(second.map(\.isOnActiveSpace), [false, true, false])
    }

    func testInventoryPreservesUnknownAndEmptySpaceMembership() {
        let records = (1...3).map {
            WindowSwitcherWindowRecord(windowNumber: UInt32($0), processIdentifier: 42, title: "Fixture",
                isOnScreen: false, bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        var displayReads = 0
        let classified = WindowSwitcherSpaceMembership.classify(records: records, loadDisplays: {
            displayReads += 1
            return nil
        }, loadMemberships: { $0 == 1 ? [1] : ($0 == 2 ? [] : nil) })
        XCTAssertEqual(displayReads, 1)
        XCTAssertEqual(classified.map(\.hasSpace), [true, false, nil])
        XCTAssertTrue(classified.allSatisfy { $0.isOnActiveSpace == nil && $0.isOnFullscreenSpace == nil })

        let partial = WindowSwitcherSpaceMembership.classify(records: records, loadDisplays: {
            [["Current Space": ["ManagedSpaceID": 1]], [:]]
        }, loadMemberships: { [UInt64($0)] })
        XCTAssertEqual(partial.map(\.isOnActiveSpace), [true, nil, nil])
    }

    func testActiveSpaceMembershipCoversSeparateDisplaysAndFullscreen() {
        let displays: [[String: Any]] = [
            ["Current Space": ["ManagedSpaceID": NSNumber(value: 1)]],
            ["Current Space": ["ManagedSpaceID": NSNumber(value: 223)]]
        ]
        XCTAssertEqual(WindowSwitcherSpaceMembership.intersectsActiveSpaces([223], displays: displays), true)
        XCTAssertEqual(WindowSwitcherSpaceMembership.intersectsActiveSpaces([219], displays: displays), false)
        XCTAssertEqual(WindowSwitcherSpaceMembership.intersectsActiveSpaces([219, 1], displays: displays), true)
        XCTAssertNil(WindowSwitcherSpaceMembership.intersectsActiveSpaces([], displays: displays))
        XCTAssertNil(WindowSwitcherSpaceMembership.intersectsActiveSpaces([219], displays: [[:]]))
        XCTAssertNil(WindowSwitcherSpaceMembership.intersectsActiveSpaces([219], displays: displays + [[:]]))
        XCTAssertEqual(WindowSwitcherSpaceMembership.intersectsActiveSpaces([223], displays: displays + [[:]]), true)
    }

    func testFocusEventsRemainBalancedWhenPostingFailsOrCancellationArrives() {
        let cancellation = WindowSwitcherActionCancellation()
        var packets: [[UInt8]] = []
        WindowSwitcherWindowServer.sendFocusEvents(3133) { bytes in
            packets.append(bytes)
            cancellation.cancel()
            return -1
        }
        XCTAssertEqual(packets.map { $0[8] }, [1, 2])
        for packet in packets {
            XCTAssertEqual(packet.count, 256)
            XCTAssertEqual(packet[4], 248)
            XCTAssertEqual(packet[58], 16)
            packet.withUnsafeBytes {
                XCTAssertEqual($0.loadUnaligned(fromByteOffset: 60, as: CGWindowID.self), 3133)
                let point = $0.loadUnaligned(fromByteOffset: 32, as: CGPoint.self)
                XCTAssertEqual(point, CGPoint(x: 300_000, y: 300_000))
            }
        }
    }

    func testRetainedAXWindowCanRevalidateUsingItsSystemIDAndBounds() async {
        let bounds = CGRect(x: 0, y: 30, width: 800, height: 600)
        let record = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
            title: "Other Space", isOnScreen: nil, bounds: bounds, hasSpace: true)
        let response = WindowRecordResponse([record])
        let reader = WindowSwitcherWindowRecords(windowRecordProvider: { response.get() })
        defer { reader.stop() }
        var entry = WindowSwitcherAppEntry(id: "retained", processIdentifier: 42,
            bundleIdentifier: "fixture", appName: "Fixture", windowTitle: "Other Space", icon: nil,
            windowElement: AXUIElementCreateApplication(42), isMinimized: false, windowNumber: 7, shortcutToken: nil)
        entry.bounds = bounds
        XCTAssertNil(entry.windowBounds)
        let valid = await reader.isCurrentFallback(entry)
        XCTAssertTrue(valid)
        let differentlyNamed = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
            title: "WindowServer title", isOnScreen: nil, bounds: bounds, hasSpace: true)
        response.set([differentlyNamed])
        let differentTitle = await reader.isCurrentFallback(entry)
        XCTAssertTrue(differentTitle)
        response.set([WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
            title: "Other Space", isOnScreen: nil, bounds: bounds, hasSpace: false)])
        let orderedOut = await reader.isCurrentFallback(entry)
        XCTAssertFalse(orderedOut)
        response.set([])
        let closed = await reader.isCurrentFallback(entry)
        XCTAssertFalse(closed)
    }

    func testFallbackAcceptsHelperOwnerAndNearbyBounds() async {
        let bounds = CGRect(x: 0, y: 30, width: 800, height: 600)
        let record = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 200,
            title: "Inbox", isOnScreen: false, bounds: bounds, hasSpace: true)
        let response = WindowRecordResponse([record])
        let reader = WindowSwitcherWindowRecords(windowRecordProvider: { response.get() })
        defer { reader.stop() }
        var entry = WindowSwitcherAppEntry(id: "chrome", processIdentifier: 100,
            bundleIdentifier: "com.google.Chrome", appName: "Chrome", windowTitle: "Inbox", icon: nil,
            windowElement: nil, isMinimized: false, windowNumber: 7, shortcutToken: nil)
        entry.windowOwnerPID = 200
        entry.bounds = bounds.offsetBy(dx: 1, dy: -1)
        let valid = await reader.isCurrentFallback(entry)
        XCTAssertTrue(valid)
    }

    func testFullscreenSpaceIDsUseManagedDisplayType() {
        let displays: [[String: Any]] = [[
            "Spaces": [
                ["id64": NSNumber(value: 10), "type": NSNumber(value: 0)],
                ["id64": NSNumber(value: 44), "type": NSNumber(value: 4)]
            ]
        ]]
        XCTAssertEqual(WindowSwitcherSpaceMembership.fullscreenSpaceIDs(in: displays), [44])
    }

    func testNativeBridgeRequiresExactWindowOwner() {
        let record = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
            title: "Fixture", isOnScreen: nil, bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertTrue(WindowSwitcherWindowServer.matches(7, pid: 42, records: [record]))
        XCTAssertFalse(WindowSwitcherWindowServer.matches(7, pid: 43, records: [record]))
        XCTAssertFalse(WindowSwitcherWindowServer.matches(8, pid: 42, records: [record]))
        XCTAssertFalse(WindowSwitcherWindowServer.matches(0, pid: 42, records: [record]))
    }

    func testFailedReadKeepsSnapshotButCannotAuthorizeActionAndEmptyReadClearsIt() async {
        let record = WindowSwitcherWindowRecord(windowNumber: 1, processIdentifier: 42, title: "Fixture", isOnScreen: true,
            bounds: CGRect(x: 0, y: 30, width: 800, height: 600))
        let response = WindowRecordResponse([record])
        let reader = WindowSwitcherWindowRecords(windowRecordProvider: { response.get() })
        defer { reader.stop() }
        let first = await reader.freshWindowRecordSnapshot()
        XCTAssertTrue(first.isFresh)
        XCTAssertEqual(first.records, [record])
        response.set(nil)
        let failed = await reader.freshWindowRecordSnapshot()
        XCTAssertFalse(failed.isFresh)
        XCTAssertEqual(failed.records, [record])
        let actionRecords = await reader.freshRecordsForActivation()
        XCTAssertTrue(actionRecords.isEmpty)
        response.set([])
        let empty = await reader.freshWindowRecordSnapshot()
        XCTAssertTrue(empty.isFresh)
        XCTAssertTrue(empty.records.isEmpty)
    }

    func testParseCFArrayMatchesDictionaryParsingAndDeduplicatesValidRecordsOnly() {
        let validBounds = CGRect(x: 10, y: 20, width: 800, height: 600).dictionaryRepresentation
        let rawItems: [[String: Any]] = [
            [
                kCGWindowNumber as String: 10,
                kCGWindowOwnerPID as String: 100,
                kCGWindowLayer as String: 1,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: validBounds,
            ],
            [
                kCGWindowNumber as String: 10,
                kCGWindowOwnerPID as String: 100,
                kCGWindowLayer as String: 0,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: ["X": 10, "Y": 20, "Width": 800, "Height": 600],
                kCGWindowName as String: "Primary",
                kCGWindowIsOnscreen as String: true,
            ],
            [
                kCGWindowNumber as String: 10,
                kCGWindowOwnerPID as String: 200,
                kCGWindowLayer as String: 0,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: validBounds,
                kCGWindowName as String: "Duplicate",
                kCGWindowIsOnscreen as String: false,
            ],
            [
                kCGWindowNumber as String: NSNumber(value: 11),
                kCGWindowOwnerPID as String: NSNumber(value: 101),
                kCGWindowLayer as String: NSNumber(value: 0),
                kCGWindowAlpha as String: NSNumber(value: 0.75),
                kCGWindowBounds as String: validBounds,
                kCGWindowIsOnscreen as String: NSNumber(value: 1),
            ],
            [
                kCGWindowNumber as String: 12,
                kCGWindowOwnerPID as String: 101,
                kCGWindowLayer as String: 0,
                kCGWindowAlpha as String: NSNumber(value: true),
                kCGWindowBounds as String: validBounds,
            ],
            [
                kCGWindowNumber as String: 13.0,
                kCGWindowOwnerPID as String: Int32(102),
                kCGWindowLayer as String: -0.0,
                kCGWindowAlpha as String: 1,
                kCGWindowBounds as String: validBounds,
                kCGWindowName as String: 999,
                kCGWindowIsOnscreen as String: NSNumber(value: false),
            ],
        ]

        let parsedFromDicts = WindowSwitcherWindowRecord.parse(rawItems)
        let parsedFromCF = WindowSwitcherWindowRecord.parse(rawItems as CFArray)
        XCTAssertEqual(parsedFromDicts, parsedFromCF)
        XCTAssertEqual(parsedFromDicts.map(\.windowNumber), [10, 11, 13])
        XCTAssertEqual(parsedFromDicts[0].title, "Primary")
        XCTAssertEqual(parsedFromDicts[0].isOnScreen, true)
        XCTAssertTrue(parsedFromDicts[0].titleIsAvailable)
        XCTAssertEqual(parsedFromDicts[1].title, "")
        XCTAssertNil(parsedFromDicts[1].isOnScreen)
        XCTAssertFalse(parsedFromDicts[1].titleIsAvailable)
        XCTAssertEqual(parsedFromDicts[2].title, "")
        XCTAssertEqual(parsedFromDicts[2].isOnScreen, false)
        XCTAssertTrue(parsedFromDicts[2].titleIsAvailable)
    }

    func testClassifyAndIntersectsActiveSpacesSupportMultiDisplayAndManyMemberships() {
        let displays: [[String: Any]] = [
            ["Current Space": ["ManagedSpaceID": 10], "Spaces": [["id64": 100, "type": 4], ["id64": 10, "type": 0]]],
            ["Current Space": ["id64": NSNumber(value: 20)], "Spaces": [["id64": NSNumber(value: 200), "type": NSNumber(value: 4)]]],
            ["Current Space": ["ManagedSpaceID": 30], "Spaces": [["id64": 300, "type": 4]]],
            ["Current Space": ["ManagedSpaceID": 40], "Spaces": [["id64": 400, "type": 4]]],
        ]
        let records = (1...5).map {
            WindowSwitcherWindowRecord(windowNumber: UInt32($0), processIdentifier: 42, title: "Window \($0)",
                                       isOnScreen: false, bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        let membershipsByWindow: [CGWindowID: [UInt64]?] = [
            1: [10],
            2: [30, 300],
            3: [999],
            4: [],
            5: nil,
        ]

        let classified = WindowSwitcherSpaceMembership.classify(
            records: records,
            loadDisplays: { displays },
            loadMemberships: { membershipsByWindow[$0] ?? nil }
        )
        XCTAssertEqual(classified.map(\.hasSpace), [true, true, true, false, nil])
        XCTAssertEqual(classified.map(\.isOnActiveSpace), [true, true, false, nil, nil])
        XCTAssertEqual(classified.map(\.isOnFullscreenSpace), [false, true, false, false, nil])

        let manyMatching = (1...16).map { UInt64($0 * 5) }
        let manyNonMatching = (1...16).map { UInt64($0 * 7) }
        XCTAssertEqual(WindowSwitcherSpaceMembership.intersectsActiveSpaces(manyMatching, displays: displays), true)
        XCTAssertEqual(WindowSwitcherSpaceMembership.intersectsActiveSpaces(manyNonMatching, displays: displays), false)
        XCTAssertNil(WindowSwitcherSpaceMembership.intersectsActiveSpaces(manyNonMatching, displays: displays + [[:]]))
    }

    func testCoalescedFallbackValidationHandlesDuplicateWindowNumbersAndInvalidEntries() async {
        let bounds = CGRect(x: 0, y: 30, width: 800, height: 600)
        var records = (1...32).map { index in
            WindowSwitcherWindowRecord(windowNumber: UInt32(index), processIdentifier: 100 + pid_t(index),
                                       title: "Window \(index)", isOnScreen: true, bounds: bounds, hasSpace: true)
        }
        records.append(
            WindowSwitcherWindowRecord(windowNumber: 20, processIdentifier: 999,
                                       title: "Duplicate Owner", isOnScreen: true, bounds: bounds, hasSpace: true)
        )
        let response = WindowRecordResponse(records)
        let providerCalls = OSAllocatedUnfairLock(initialState: 0)
        let reader = WindowSwitcherWindowRecords(windowRecordProvider: {
            providerCalls.withLock { $0 += 1 }
            return response.get()
        })
        defer { reader.stop() }

        let invalidEntry = WindowSwitcherAppEntry(id: "invalid", processIdentifier: 120, bundleIdentifier: "fixture",
                                                  appName: "Fixture", windowTitle: "Window 20", icon: nil,
                                                  windowElement: nil, isMinimized: false, windowNumber: nil, shortcutToken: nil)
        let invalidResult = await reader.isCurrentFallback(invalidEntry)
        XCTAssertFalse(invalidResult)
        XCTAssertEqual(providerCalls.withLock { $0 }, 0)

        var firstEntry = WindowSwitcherAppEntry(id: "e1", processIdentifier: 120, bundleIdentifier: "fixture",
                                                appName: "Fixture", windowTitle: "Window 20", icon: nil,
                                                windowElement: nil, isMinimized: false, windowNumber: 20, shortcutToken: nil)
        firstEntry.bounds = bounds
        var duplicateEntry = WindowSwitcherAppEntry(id: "e2", processIdentifier: 999, bundleIdentifier: "fixture",
                                                    appName: "Fixture", windowTitle: "Duplicate Owner", icon: nil,
                                                    windowElement: nil, isMinimized: false, windowNumber: 20, shortcutToken: nil)
        duplicateEntry.bounds = bounds
        var tailEntry = WindowSwitcherAppEntry(id: "e3", processIdentifier: 132, bundleIdentifier: "fixture",
                                               appName: "Fixture", windowTitle: "Window 32", icon: nil,
                                               windowElement: nil, isMinimized: false, windowNumber: 32, shortcutToken: nil)
        tailEntry.bounds = bounds
        var missingEntry = WindowSwitcherAppEntry(id: "e4", processIdentifier: 132, bundleIdentifier: "fixture",
                                                  appName: "Fixture", windowTitle: "Missing", icon: nil,
                                                  windowElement: nil, isMinimized: false, windowNumber: 999, shortcutToken: nil)
        missingEntry.bounds = bounds

        let t1 = Task { @MainActor in await reader.isCurrentFallback(firstEntry) }
        let t2 = Task { @MainActor in await reader.isCurrentFallback(duplicateEntry) }
        let t3 = Task { @MainActor in await reader.isCurrentFallback(tailEntry) }
        let t4 = Task { @MainActor in await reader.isCurrentFallback(missingEntry) }
        let results = await [t1.value, t2.value, t3.value, t4.value]
        XCTAssertEqual(results, [true, true, true, false])
    }
}
