import ApplicationServices
import XCTest
@testable import WindowSwitcherPlugin

private struct ResolverAccess: WindowSwitcherAXAccess, @unchecked Sendable {
    let observesSystemNotifications = false
    let root = AXUIElementCreateApplication(42)
    let descendant = AXUIElementCreateApplication(43)
    func windows(of app: AXUIElement) -> [AXUIElement]? { [] }
    func element(_ owner: AXUIElement, attribute: String) -> AXUIElement? { nil }
    func windowNumber(_ element: AXUIElement) -> CGWindowID? { 7 }
    func windowAttributes(_ element: AXUIElement) -> [Any]? {
        [CFEqual(element, root) ? kAXWindowRole : kAXButtonRole]
    }
    func minimized(_ element: AXUIElement) -> Bool? { false }
    func set(_ element: AXUIElement, attribute: String, value: Bool) -> AXError { .failure }
    func perform(_ element: AXUIElement, action: String) -> AXError { .failure }
}

private final class ConfigurableResolverAccess: WindowSwitcherAXAccess, @unchecked Sendable {
    let observesSystemNotifications = false
    var windowNumbers: [WindowSwitcherAXIdentity: CGWindowID] = [:]
    var roles: [WindowSwitcherAXIdentity: String] = [:]
    var windowNumberReads: [WindowSwitcherAXIdentity: Int] = [:]

    func register(_ element: AXUIElement, number: CGWindowID, role: String = kAXWindowRole) {
        let identity = WindowSwitcherAXIdentity(element: element)
        windowNumbers[identity] = number
        roles[identity] = role
    }

    func windows(of app: AXUIElement) -> [AXUIElement]? { [] }
    func element(_ owner: AXUIElement, attribute: String) -> AXUIElement? { nil }
    func windowNumber(_ element: AXUIElement) -> CGWindowID? {
        let identity = WindowSwitcherAXIdentity(element: element)
        windowNumberReads[identity, default: 0] += 1
        return windowNumbers[identity]
    }
    func windowAttributes(_ element: AXUIElement) -> [Any]? {
        roles[WindowSwitcherAXIdentity(element: element)].map { [$0] }
    }
    func minimized(_ element: AXUIElement) -> Bool? { false }
    func set(_ element: AXUIElement, attribute: String, value: Bool) -> AXError { .failure }
    func perform(_ element: AXUIElement, action: String) -> AXError { .failure }
}

final class WindowSwitcherOffSpaceResolverTests: XCTestCase {
    func testLookupSkipsDescendantsEvenWhenTheyReportTheRequestedWindowID() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        var visited: [UInt64] = []
        let result = resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { 0 }, candidate: { _, id in
            visited.append(id)
            return id == 0 ? access.descendant : access.root
        })
        XCTAssertEqual(visited, [0, 1])
        XCTAssertTrue(result.map { CFEqual($0, access.root) } ?? false)
    }

    func testWrongWindowIDCannotBeAcceptedFromKnownHandles() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        XCTAssertNil(resolver.resolve(pid: 42, number: 8, access: access, candidates: [access.root], shouldContinue: { true }))
    }

    func testCancellationStopsLookupAndNextAttemptResumes() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        var current = true
        let first = resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { current }, now: { 0 }, candidate: { _, _ in
            current = false
            return nil
        })
        XCTAssertNil(first)
        XCTAssertEqual(resolver.nextElementID, 1)
        current = true
        var visited: [UInt64] = []
        let second = resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { current }, now: { 0 }, candidate: { _, id in
            visited.append(id)
            return access.root
        })
        XCTAssertNotNil(second)
        XCTAssertEqual(visited, [1])
    }

    func testElapsedBudgetStopsBeforeRequestingAnotherRemoteHandle() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        var clock: TimeInterval = 0
        var reads = 0
        XCTAssertNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { clock }, candidate: { _, _ in
            reads += 1
            clock = 0.3
            return access.root
        }))
        XCTAssertEqual(reads, 1)
    }

    func testChangingTargetRestartsTheScanSoEarlierWindowIDsRemainReachable() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        var clock: TimeInterval = 0
        _ = resolver.resolve(pid: 42, number: 8, access: access, candidates: [], shouldContinue: { true }, now: { clock }, candidate: { _, _ in
            clock = 1
            return nil
        })
        XCTAssertEqual(resolver.nextElementID, 1)
        clock = 0
        var visited: [UInt64] = []
        XCTAssertNotNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { clock }, candidate: { _, id in
            visited.append(id)
            return access.root
        }))
        XCTAssertEqual(visited, [0])
    }

    func testStalledClockStillHasAFiniteCandidateLimit() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        var reads = 0
        XCTAssertNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { 0 }, candidate: { _, _ in
            reads += 1
            return nil
        }))
        XCTAssertEqual(reads, 20_000)
    }

    func testCancelledRequestNeverUsesACachedHandle() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        XCTAssertNotNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [access.root], shouldContinue: { true }))
        XCTAssertNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { false }))
    }

    func testDuplicateCandidateHandlesAreInspectedOnceWhileSameWindowIDElementsRemainEligible() {
        let access = ConfigurableResolverAccess()
        let descendant = AXUIElementCreateApplication(100)
        let root = AXUIElementCreateApplication(101)
        let stale = AXUIElementCreateApplication(102)
        access.register(descendant, number: 7, role: kAXButtonRole)
        access.register(root, number: 7, role: kAXWindowRole)
        access.register(stale, number: 7, role: kAXWindowRole)

        var resolver = WindowSwitcherOffSpaceResolver()
        XCTAssertNotNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [stale], shouldContinue: { true }, now: { 0 }))
        access.register(stale, number: 99, role: kAXWindowRole)
        access.windowNumberReads.removeAll()

        let resolved = resolver.resolve(
            pid: 42,
            number: 7,
            access: access,
            candidates: [stale, descendant, descendant, root, root],
            shouldContinue: { true },
            now: { 0 }
        )
        XCTAssertTrue(resolved.map { CFEqual($0, root) } ?? false)
        XCTAssertEqual(access.windowNumberReads[WindowSwitcherAXIdentity(element: stale)], 1)
        XCTAssertEqual(access.windowNumberReads[WindowSwitcherAXIdentity(element: descendant)], 1)
        XCTAssertEqual(access.windowNumberReads[WindowSwitcherAXIdentity(element: root)], 1)
    }

    func testCacheAndScanCursorAreIsolatedPerProcessID() {
        let access = ConfigurableResolverAccess()
        let pid42Window = AXUIElementCreateApplication(42)
        let pid99Window = AXUIElementCreateApplication(99)
        access.register(pid42Window, number: 7)
        access.register(pid99Window, number: 7)

        var resolver = WindowSwitcherOffSpaceResolver()
        let first = resolver.resolve(pid: 42, number: 7, access: access, candidates: [pid42Window], shouldContinue: { true }, now: { 0 })
        XCTAssertTrue(first.map { CFEqual($0, pid42Window) } ?? false)

        XCTAssertNil(resolver.resolve(pid: 99, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { 0 }))

        var clock: TimeInterval = 0
        _ = resolver.resolve(pid: 42, number: 8, access: access, candidates: [], shouldContinue: { true }, now: { clock }, candidate: { _, _ in
            clock = 1
            return nil
        })
        XCTAssertEqual(resolver.nextElementID, 1)

        clock = 0
        var visited: [UInt64] = []
        let resolvedFor99 = resolver.resolve(pid: 99, number: 8, access: access, candidates: [], shouldContinue: { true }, now: { clock }, candidate: { _, id in
            visited.append(id)
            access.register(pid99Window, number: 8)
            return pid99Window
        })
        XCTAssertTrue(resolvedFor99.map { CFEqual($0, pid99Window) } ?? false)
        XCTAssertEqual(visited, [0])
    }

    func testLRUCacheEvictsLeastRecentlyUsedWithoutClearingOtherEntries() {
        let access = ConfigurableResolverAccess()
        let win1 = AXUIElementCreateApplication(201)
        let win2 = AXUIElementCreateApplication(202)
        let win3 = AXUIElementCreateApplication(203)
        access.register(win1, number: 1)
        access.register(win2, number: 2)
        access.register(win3, number: 3)

        var resolver = WindowSwitcherOffSpaceResolver(cacheLimit: 2)
        XCTAssertNotNil(resolver.resolve(pid: 42, number: 1, access: access, candidates: [win1], shouldContinue: { true }, now: { 0 }))
        XCTAssertNotNil(resolver.resolve(pid: 42, number: 2, access: access, candidates: [win2], shouldContinue: { true }, now: { 0 }))

        XCTAssertNotNil(resolver.resolve(pid: 42, number: 1, access: access, candidates: [], shouldContinue: { true }, now: { 0 }))

        XCTAssertNotNil(resolver.resolve(pid: 42, number: 3, access: access, candidates: [win3], shouldContinue: { true }, now: { 0 }))
        XCTAssertTrue(resolver.resolve(pid: 42, number: 1, access: access, candidates: [], shouldContinue: { true }, now: { 0 }).map { CFEqual($0, win1) } ?? false)
        XCTAssertTrue(resolver.resolve(pid: 42, number: 3, access: access, candidates: [], shouldContinue: { true }, now: { 0 }).map { CFEqual($0, win3) } ?? false)
        XCTAssertNil(resolver.resolve(pid: 42, number: 2, access: access, candidates: [], shouldContinue: { true }, now: { 0 }))
    }

    func testCacheEntrySurvivesTimeoutWithoutEviction() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        XCTAssertNotNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [access.root], shouldContinue: { true }, now: { 0 }))

        XCTAssertNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { .nan }))
        var clockCalls = 0
        XCTAssertNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: {
            clockCalls += 1
            return clockCalls == 1 ? 0 : 1
        }))

        let cached = resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { 0 })
        XCTAssertTrue(cached.map { CFEqual($0, access.root) } ?? false)
    }

    func testStaleCachedHandleRestartsRemoteScanFromZero() {
        let access = ConfigurableResolverAccess()
        let oldWindow = AXUIElementCreateApplication(301)
        let newWindow = AXUIElementCreateApplication(302)
        access.register(oldWindow, number: 7)

        var resolver = WindowSwitcherOffSpaceResolver()
        let first = resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { 0 }, candidate: { _, id in
            id == 2 ? oldWindow : nil
        })
        XCTAssertTrue(first.map { CFEqual($0, oldWindow) } ?? false)
        XCTAssertEqual(resolver.nextElementID, 0)

        access.register(oldWindow, number: 99)
        access.register(newWindow, number: 7)
        var visited: [UInt64] = []
        let second = resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { 0 }, candidate: { _, id in
            visited.append(id)
            return id == 1 ? newWindow : nil
        })
        XCTAssertTrue(second.map { CFEqual($0, newWindow) } ?? false)
        XCTAssertEqual(visited, [0, 1])
    }

    func testAbortBeforeInspectingRemoteElementRetriesThatIDOnResume() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        var clock: TimeInterval = 0
        XCTAssertNil(resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { clock }, candidate: { _, _ in
            clock = 0.3
            return access.root
        }))
        XCTAssertEqual(resolver.nextElementID, 0)

        clock = 0
        var visited: [UInt64] = []
        let resumed = resolver.resolve(pid: 42, number: 7, access: access, candidates: [], shouldContinue: { true }, now: { clock }, candidate: { _, id in
            visited.append(id)
            return id == 0 ? access.root : nil
        })
        XCTAssertTrue(resumed.map { CFEqual($0, access.root) } ?? false)
        XCTAssertEqual(visited, [0])
    }

    func testInvalidInputsReturnNilWithoutDisturbingScanState() {
        let access = ResolverAccess()
        var resolver = WindowSwitcherOffSpaceResolver()
        var clock: TimeInterval = 0
        _ = resolver.resolve(pid: 42, number: 8, access: access, candidates: [], shouldContinue: { true }, now: { clock }, candidate: { _, _ in
            clock = 1
            return nil
        })
        XCTAssertEqual(resolver.nextElementID, 1)

        XCTAssertNil(resolver.resolve(pid: 0, number: 7, access: access, candidates: [access.root], shouldContinue: { true }, now: { 0 }))
        XCTAssertNil(resolver.resolve(pid: -1, number: 7, access: access, candidates: [access.root], shouldContinue: { true }, now: { 0 }))
        XCTAssertNil(resolver.resolve(pid: 42, number: 0, access: access, candidates: [access.root], shouldContinue: { true }, now: { 0 }))
        XCTAssertEqual(resolver.nextElementID, 1)
    }
}
