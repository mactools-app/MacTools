import AppKit
import ApplicationServices
import XCTest
@testable import WindowSwitcherPlugin

private final class CatalogAXAccess: WindowSwitcherAXAccess, @unchecked Sendable {
    struct State {
        var number: CGWindowID?
        var focused = false
        var replacesWindow = false
        var hasUnreadableSecondary = false
        var secondWindowNumber: CGWindowID?
        var windowListUnavailable = false
        var windowMetadataUnavailable = false
        var beforeRead: (() -> Void)?
        var afterReadingFocus: (() -> Void)?
        var reads = 0
        var actions: [String] = []
    }
    private let lock = NSLock()
    private var state: State
    private let window: AXUIElement
    private let secondWindow: AXUIElement
    let observesSystemNotifications = false

    init(number: CGWindowID?, elementPID: pid_t) {
        state = State(number: number)
        window = AXUIElementCreateApplication(elementPID)
        secondWindow = AXUIElementCreateApplication(elementPID + 100)
    }
    func update(_ body: (inout State) -> Void) { lock.lock(); defer { lock.unlock() }; body(&state) }
    func read<T>(_ body: (State) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(state) }
    func windows(of application: AXUIElement) -> [AXUIElement]? {
        update { $0.reads += 1 }
        read { $0.beforeRead }?()
        return read { state in
            guard !state.windowListUnavailable else { return nil }
            let windows = state.number == nil ? [] : [state.replacesWindow ? secondWindow : window]
            return state.hasUnreadableSecondary || state.secondWindowNumber != nil ? windows + [secondWindow] : windows
        }
    }
    func element(_ owner: AXUIElement, attribute: String) -> AXUIElement? {
        if attribute == kAXFocusedWindowAttribute {
            let focused = read { state -> AXUIElement? in
                guard state.focused else { return nil }
                return state.replacesWindow ? secondWindow : window
            }
            read { $0.afterReadingFocus }?()
            return focused
        }
        return attribute == kAXCloseButtonAttribute ? owner : nil
    }
    func windowAttributes(_ window: AXUIElement) -> [Any]? {
        guard !read({ $0.windowMetadataUnavailable || ($0.hasUnreadableSecondary && CFEqual(window, secondWindow)) }) else {
            return nil
        }
        var point = CGPoint(x: 20, y: 20)
        var size = CGSize(width: 800, height: 600)
        return [kAXWindowRole, kAXStandardWindowSubrole, "Fixture", false,
                AXValueCreate(.cgPoint, &point)!, AXValueCreate(.cgSize, &size)!]
    }
    func windowNumber(_ window: AXUIElement) -> CGWindowID? {
        read { CFEqual(window, secondWindow) && !$0.replacesWindow ? $0.secondWindowNumber : $0.number }
    }
    func minimized(_ window: AXUIElement) -> Bool? { false }
    func set(_ element: AXUIElement, attribute: String, value: Bool) -> AXError { .success }
    func perform(_ element: AXUIElement, action: String) -> AXError {
        update { $0.actions.append(action) }
        return .success
    }
}

@MainActor
final class WindowSwitcherAppCatalogTests: XCTestCase {
    func testPublishedWindowCarriesOnlyCatalogVerifiedPreviewProcesses() {
        let entry = WindowSwitcherAppEntry(id: "window", processIdentifier: 42,
            bundleIdentifier: "fixture", appName: "Fixture", windowTitle: "Window", icon: nil,
            windowElement: AXUIElementCreateApplication(42), isMinimized: false,
            windowNumber: 7, shortcutToken: nil)
        var publication = WindowSwitcherPublishedWindows()
        publication.update(snapshots: [42: [entry]], records: [], recordsAreFresh: true,
            helperProcessIdentifiers: [42: [43, 44]])

        XCTAssertEqual(publication.entries.first?.previewProcessIdentifiers, [42, 43, 44])
    }

    func testTitlelessAXSurfaceWithoutSpaceIsNotPublished() {
        func entry(_ number: CGWindowID, title: String) -> WindowSwitcherAppEntry {
            WindowSwitcherAppEntry(id: "window-\(number)", processIdentifier: 42,
                bundleIdentifier: "fixture", appName: "Fixture", windowTitle: title, icon: nil,
                windowElement: AXUIElementCreateApplication(42), isMinimized: false,
                windowNumber: number, shortcutToken: nil)
        }
        var ghost = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
            title: "", isOnScreen: nil, bounds: CGRect(x: 0, y: 0, width: 500, height: 500))
        ghost.hasSpace = false
        var real = WindowSwitcherWindowRecord(windowNumber: 8, processIdentifier: 42,
            title: "", isOnScreen: true, bounds: CGRect(x: 20, y: 20, width: 800, height: 600))
        real.hasSpace = true

        let published = WindowSwitcherAppCatalog.mergeAllSpacesEntries(
            [entry(7, title: ""), entry(8, title: "")], records: [ghost, real])
        XCTAssertEqual(published.compactMap(\.windowNumber), [8])
    }

    func testSoleTitlelessAXSurfaceWithoutSpaceIsNotPublished() {
        let entry = WindowSwitcherAppEntry(id: "ghost", processIdentifier: 42,
            bundleIdentifier: "fixture", appName: "Fixture", windowTitle: "", icon: nil,
            windowElement: AXUIElementCreateApplication(42), isMinimized: false,
            windowNumber: 7, shortcutToken: nil)
        var ghost = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
            title: "", isOnScreen: false, bounds: CGRect(x: 0, y: 0, width: 500, height: 500))
        ghost.hasSpace = false
        var publication = WindowSwitcherPublishedWindows()

        publication.update(snapshots: [42: [entry]], records: [ghost], recordsAreFresh: true)

        XCTAssertTrue(publication.entries.isEmpty)
    }

    func testMinimizedWindowUsesRestorePathUnlessExplicitlyOnAnotherSpace() {
        var minimized = WindowSwitcherAppEntry(id: "minimized", processIdentifier: 42,
            bundleIdentifier: "fixture", appName: "Fixture", windowTitle: "Window", icon: nil,
            windowElement: AXUIElementCreateApplication(42), isMinimized: true,
            windowNumber: 7, shortcutToken: nil)
        minimized.windowOwnerPID = 43
        var record = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 43,
            title: "Window", isOnScreen: false, bounds: CGRect(x: 20, y: 20, width: 800, height: 600))
        record.hasSpace = true
        record.isOnActiveSpace = true
        XCTAssertFalse(WindowSwitcherAppCatalog.needsExactSpaceReveal(minimized, records: [record]))

        record.isOnActiveSpace = nil
        XCTAssertFalse(WindowSwitcherAppCatalog.needsExactSpaceReveal(minimized, records: [record]))

        record.isOnActiveSpace = false
        XCTAssertTrue(WindowSwitcherAppCatalog.needsExactSpaceReveal(minimized, records: [record]))

        var visibleEntry = WindowSwitcherAppEntry(id: "other-space", processIdentifier: 42,
            bundleIdentifier: "fixture", appName: "Fixture", windowTitle: "Window", icon: nil,
            windowElement: AXUIElementCreateApplication(42), isMinimized: false,
            windowNumber: 7, shortcutToken: nil)
        visibleEntry.windowOwnerPID = 43
        XCTAssertTrue(WindowSwitcherAppCatalog.needsExactSpaceReveal(visibleEntry, records: [record]))
    }

    func testOpenChooserKeepsSelectionWhileWindowMovesToAnotherSpace() throws {
        func entry(_ number: CGWindowID?, owner: pid_t) -> WindowSwitcherAppEntry {
            WindowSwitcherAppEntry(id: number.map { "window:\($0)" } ?? "app:\(owner)", processIdentifier: owner,
                bundleIdentifier: "fixture.\(owner)", appName: "Fixture", windowTitle: number.map { "Window \($0)" }, icon: nil,
                windowElement: number.map { _ in AXUIElementCreateApplication(owner) }, isMinimized: false,
                windowNumber: number, shortcutToken: nil)
        }

        let moving = entry(7, owner: 42)
        let otherWindows = [entry(6, owner: 43), entry(8, owner: 43)]
        let otherRecords = [visibleRecord(6, owner: 43), visibleRecord(8, owner: 43)]
        let previousRecords = otherRecords + [visibleRecord(7, owner: 42)]
        let previousCapture = ContinuousClock.now
        let newerAXList = previousCapture.advanced(by: .milliseconds(10))
        let completeWindowLists: [pid_t: WindowSwitcherPublishedWindows.CompleteWindowList] = [
            42: .init(startedAt: newerAXList, windowNumbers: [], windowServerNumbersAtEmptyRead: [7])
        ]
        let nextCapture = newerAXList.advanced(by: .milliseconds(10))
        var publication = WindowSwitcherPublishedWindows()
        publication.update(snapshots: [42: [moving], 43: otherWindows], records: previousRecords,
                           recordsAreFresh: true, recordsStartedAt: previousCapture)
        let initialRows = publication.entries.sorted { ($0.windowNumber ?? 0) < ($1.windowNumber ?? 0) }
        var session = WindowSwitcherSession(entries: initialRows, selectedID: moving.id,
                                            isPersistent: true, originalWindowID: moving.id)
        session.query = "Window 7"

        let snapshots: [pid_t: [WindowSwitcherAppEntry]] = [42: [entry(nil, owner: 42)], 43: otherWindows]
        publication.update(snapshots: snapshots, records: previousRecords, recordsAreFresh: true,
                           completeWindowLists: completeWindowLists, recordsStartedAt: previousCapture)
        let unconfirmed = try XCTUnwrap(publication.entries.first { $0.id == moving.id })
        XCTAssertTrue(unconfirmed.isAwaitingWindowConfirmation)
        XCTAssertNil(unconfirmed.windowElement)
        session.reconcile(publication.entries)
        XCTAssertEqual(session.entries.compactMap(\.windowNumber), [6, 7, 8])
        XCTAssertEqual(session.selectedID, moving.id)

        var laterSession = WindowSwitcherSession(entries: otherWindows, selectedID: nil,
                                                 isPersistent: true, originalWindowID: nil)
        laterSession.reconcile(publication.entries)
        XCTAssertEqual(laterSession.entries.compactMap(\.windowNumber), [6, 8])

        let unknownPlacement = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42, title: "Window 7",
            isOnScreen: nil, bounds: unconfirmed.bounds)
        publication.update(snapshots: snapshots, records: otherRecords + [unknownPlacement], recordsAreFresh: true,
                           completeWindowLists: completeWindowLists, recordsStartedAt: nextCapture)
        XCTAssertEqual(publication.entries.first { $0.id == moving.id }?.isAwaitingWindowConfirmation, true)
        session.reconcile(publication.entries)
        laterSession.reconcile(publication.entries)
        XCTAssertEqual(session.selectedID, moving.id)
        XCTAssertEqual(laterSession.entries.compactMap(\.windowNumber), [6, 8])

        let moved = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42, title: "Window 7",
            isOnScreen: false, bounds: unconfirmed.bounds, hasSpace: true, isOnActiveSpace: false)
        publication.update(snapshots: snapshots, records: otherRecords + [moved], recordsAreFresh: true,
                           completeWindowLists: completeWindowLists, recordsStartedAt: nextCapture.advanced(by: .milliseconds(10)))
        session.reconcile(publication.entries)
        XCTAssertEqual(session.entries.compactMap(\.windowNumber), [6, 7, 8])
        XCTAssertEqual(session.selectedID, moving.id)
        XCTAssertEqual(session.selected?.isOnOtherDesktop, true)
        XCTAssertEqual(session.selected?.isAwaitingWindowConfirmation, false)
        laterSession.reconcile(publication.entries)
        XCTAssertEqual(laterSession.entries.compactMap(\.windowNumber), [6, 8, 7])

        publication.update(snapshots: snapshots, records: otherRecords, recordsAreFresh: true,
                           completeWindowLists: completeWindowLists, recordsStartedAt: nextCapture.advanced(by: .milliseconds(20)))
        session.reconcile(publication.entries)
        XCTAssertEqual(session.entries.compactMap(\.windowNumber), [6, 8])
    }

    func testRepeatedAXOmissionDoesNotHideAConfirmedFallbackAgain() throws {
        let original = catalogRow("original", owner: 42, number: 7, elementPID: 201)
        let sibling = catalogRow("sibling", owner: 42, number: 8, elementPID: 202)
        let records = [visibleRecord(7, owner: 42), visibleRecord(8, owner: 42)]
        let start = ContinuousClock.now
        var publication = WindowSwitcherPublishedWindows()
        publication.update(snapshots: [42: [original, sibling]], records: records,
                           recordsAreFresh: true, recordsStartedAt: start)

        func publish(capture: Int, omission: Int) throws -> WindowSwitcherAppEntry {
            publication.update(snapshots: [42: [sibling]], records: records, recordsAreFresh: true,
                completeWindowLists: [42: .init(startedAt: start + .milliseconds(omission), windowNumbers: [8])],
                recordsStartedAt: start + .milliseconds(capture))
            return try XCTUnwrap(publication.entries.first { $0.id == original.id })
        }

        XCTAssertTrue(try publish(capture: 0, omission: 10).isAwaitingWindowConfirmation)
        XCTAssertFalse(try publish(capture: 20, omission: 30).isAwaitingWindowConfirmation)
        XCTAssertFalse(try publish(capture: 20, omission: 30).isAwaitingWindowConfirmation)
        XCTAssertFalse(try publish(capture: 40, omission: 50).isAwaitingWindowConfirmation)

        // The same observations can be coalesced before the chooser refreshes.
        publication.update(snapshots: [42: [original, sibling]], records: records,
                           recordsAreFresh: true, recordsStartedAt: start + .milliseconds(60))
        let first = WindowSwitcherPublishedWindows.CompleteWindowList(startedAt: start + .milliseconds(70),
            windowNumbers: [8], previous: .init(startedAt: start + .milliseconds(60), windowNumbers: [7, 8]))
        let latest = WindowSwitcherPublishedWindows.CompleteWindowList(startedAt: start + .milliseconds(90),
            windowNumbers: [8], previous: first)
        publication.update(snapshots: [42: [sibling]], records: records, recordsAreFresh: true,
                           completeWindowLists: [42: latest], recordsStartedAt: start + .milliseconds(80))
        XCTAssertEqual(publication.entries.first { $0.id == original.id }?.isAwaitingWindowConfirmation, false)
    }

    func testFullScreenTransitionKeepsSelectionUntilTheSameWindowReturns() {
        let original = catalogRow("original", owner: 42, number: 7, elementPID: 201)
        let sibling = catalogRow("sibling", owner: 42, number: 8, elementPID: 202)
        let visible = [visibleRecord(7, owner: 42), visibleRecord(8, owner: 42)]
        let inTransit = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42, title: "Fixture",
            isOnScreen: nil, bounds: visible[0].bounds, hasSpace: false)
        let start = ContinuousClock.now
        var publication = WindowSwitcherPublishedWindows()
        publication.update(snapshots: [42: [original, sibling]], records: visible,
                           recordsAreFresh: true, recordsStartedAt: start)
        var session = WindowSwitcherSession(entries: publication.entries, selectedID: original.id,
                                            isPersistent: true, originalWindowID: original.id)

        // AppKit temporarily omits the window from AXWindows while WindowServer
        // still lists its number without a Space. Both changes can arrive together.
        publication.update(snapshots: [42: [sibling]], records: [inTransit, visible[1]], recordsAreFresh: true,
                           completeWindowLists: [42: .init(startedAt: start + .milliseconds(1), windowNumbers: [8])],
                           recordsStartedAt: start + .milliseconds(2))
        session.reconcile(publication.entries)
        XCTAssertEqual(session.selectedID, original.id)
        XCTAssertEqual(publication.entries.filter { !$0.isAwaitingWindowConfirmation }.map(\.id), [sibling.id])

        var navigated = session
        navigated.advance(1)

        // AX omits the window again while the capture confirming its new Space is in flight.
        let repeatedList = WindowSwitcherPublishedWindows.CompleteWindowList(
            startedAt: start + .milliseconds(4), windowNumbers: [8])
        publication.update(snapshots: [42: [sibling]], records: [inTransit, visible[1]], recordsAreFresh: true,
                           completeWindowLists: [42: repeatedList], recordsStartedAt: start + .milliseconds(2))
        var moved = inTransit
        moved.hasSpace = true
        moved.isOnActiveSpace = false
        publication.update(snapshots: [42: [sibling]], records: [moved, visible[1]], recordsAreFresh: true,
                           completeWindowLists: [42: repeatedList], recordsStartedAt: start + .milliseconds(3))
        XCTAssertEqual(publication.entries.first { $0.id == original.id }?.isAwaitingWindowConfirmation, false)

        let returned = catalogRow("new-worker-id", owner: 42, number: 7, elementPID: 201)
        publication.update(snapshots: [42: [returned, sibling]], records: visible, recordsAreFresh: true)
        session.reconcile(publication.entries)
        navigated.reconcile(publication.entries)
        XCTAssertEqual(session.selected?.workerWindowID, returned.id)
        XCTAssertEqual(navigated.selectedID, sibling.id)
    }

    func testReplacementWindowCannotInheritPendingSelection() throws {
        let original = catalogRow("original", owner: 42, number: 7, elementPID: 201)
        let replacement = catalogRow("replacement", owner: 42, number: 7, elementPID: 202)
        let other = catalogRow("other", owner: 43, number: 8, elementPID: 203)
        let application = catalogRow("app", owner: 42)
        let oldCapture = ContinuousClock.now
        let records = [visibleRecord(7, owner: 42), visibleRecord(8, owner: 43)]
        var publication = WindowSwitcherPublishedWindows()
        publication.update(snapshots: [42: [original], 43: [other]], records: records,
                           recordsAreFresh: true, recordsStartedAt: oldCapture)
        var session = WindowSwitcherSession(entries: publication.entries, selectedID: original.id,
                                            isPersistent: true, originalWindowID: original.id)

        publication.update(snapshots: [42: [application], 43: [other]], records: records, recordsAreFresh: true,
                           completeWindowLists: [42: .init(startedAt: oldCapture + .milliseconds(10),
                                                           windowNumbers: [], windowServerNumbersAtEmptyRead: [7])],
                           recordsStartedAt: oldCapture)
        session.reconcile(publication.entries)
        XCTAssertEqual(session.selectedID, original.id)

        publication.update(snapshots: [42: [replacement], 43: [other]], records: records, recordsAreFresh: true,
                           completeWindowLists: [42: .init(startedAt: oldCapture + .milliseconds(20), windowNumbers: [7])],
                           recordsStartedAt: oldCapture)
        session.reconcile(publication.entries)
        XCTAssertEqual(session.entries.map(\.id), [other.id, replacement.id])
        XCTAssertEqual(session.selectedID, other.id)
    }

    func testUnavailableMetadataDoesNotTransferSelectionToReplacement() throws {
        let first = catalogRow("first", owner: 42, number: 7, elementPID: 201)
        var replacement = catalogRow("replacement", owner: 42, number: 7, elementPID: 202)
        replacement.metadataUnavailable = true
        let other = catalogRow("other", owner: 43, number: 8, elementPID: 203)
        let records = [visibleRecord(7, owner: 42), visibleRecord(8, owner: 43)]
        let capturedAt = ContinuousClock.now
        let completeWindowLists: [pid_t: WindowSwitcherPublishedWindows.CompleteWindowList] = [
            42: .init(startedAt: capturedAt + .milliseconds(10), windowNumbers: [7])
        ]

        var publication = WindowSwitcherPublishedWindows()
        publication.update(snapshots: [42: [first], 43: [other]], records: records, recordsAreFresh: true,
            completeWindowLists: completeWindowLists, recordsStartedAt: capturedAt)
        var session = WindowSwitcherSession(entries: publication.entries, selectedID: first.id,
            isPersistent: true, originalWindowID: first.id)

        publication.update(snapshots: [42: [replacement], 43: [other]], records: records, recordsAreFresh: true,
            completeWindowLists: completeWindowLists, recordsStartedAt: capturedAt)
        session.reconcile(publication.entries)
        XCTAssertEqual(session.selectedID, other.id)
        XCTAssertEqual(publication.entries.first(where: { $0.windowNumber == 7 })?.id, replacement.id)
        XCTAssertNil(publication.retainedAXElement(for: replacement))

        // Only the replacement's handle may identify the fallback on another Space.
        let moved = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42, title: "Window 7",
            isOnScreen: false, bounds: records[0].bounds, hasSpace: true, isOnActiveSpace: false)
        publication.update(snapshots: [42: [catalogRow("app", owner: 42)], 43: [other]],
            records: [moved, records[1]], recordsAreFresh: true)
        let fallback = try XCTUnwrap(publication.entries.first { $0.id == replacement.id })
        XCTAssertNil(fallback.windowElement)
        XCTAssertEqual(publication.retainedAXElement(for: fallback), replacement.windowElement)
    }

    func testReturningAXWindowWithIncompleteMetadataClearsPendingConfirmation() throws {
        var window = catalogRow("original", owner: 42, number: 7, elementPID: 201)
        let records = [visibleRecord(7, owner: 42)]
        let capture = ContinuousClock.now
        let omitted: [pid_t: WindowSwitcherPublishedWindows.CompleteWindowList] = [
            42: .init(startedAt: capture + .milliseconds(10), windowNumbers: [], windowServerNumbersAtEmptyRead: [7])
        ]
        var publication = WindowSwitcherPublishedWindows()
        publication.update(snapshots: [42: [window]], records: records, recordsAreFresh: true)
        publication.update(snapshots: [42: [catalogRow("app", owner: 42)]], records: records,
            recordsAreFresh: true, completeWindowLists: omitted, recordsStartedAt: capture)
        XCTAssertTrue(try XCTUnwrap(publication.entries.first).isAwaitingWindowConfirmation)

        window.metadataUnavailable = true
        publication.update(snapshots: [42: [window]], records: records,
            recordsAreFresh: true, completeWindowLists: omitted, recordsStartedAt: capture)
        let returned = try XCTUnwrap(publication.entries.first { $0.id == window.id })
        XCTAssertEqual(returned.windowElement, window.windowElement)
        XCTAssertFalse(returned.isAwaitingWindowConfirmation)
        XCTAssertNil(publication.retainedAXElement(for: returned))
    }

    func testReplacementCannotInheritSelectionAfterOtherSpaceConfirmation() throws {
        let original = catalogRow("original", owner: 42, number: 7, elementPID: 201)
        let replacement = catalogRow("replacement", owner: 42, number: 7, elementPID: 202)
        let other = catalogRow("other", owner: 43, number: 8, elementPID: 203)
        let application = catalogRow("app", owner: 42)
        let records = [visibleRecord(7, owner: 42), visibleRecord(8, owner: 43)]
        let oldCapture = ContinuousClock.now
        let omission = oldCapture + .milliseconds(10)
        let movedCapture = omission + .milliseconds(10)
        let omitted: [pid_t: WindowSwitcherPublishedWindows.CompleteWindowList] = [
            42: .init(startedAt: omission, windowNumbers: [], windowServerNumbersAtEmptyRead: [7])
        ]
        var publication = WindowSwitcherPublishedWindows()
        publication.update(snapshots: [42: [original], 43: [other]], records: records,
                           recordsAreFresh: true, recordsStartedAt: oldCapture)
        var session = WindowSwitcherSession(entries: publication.entries, selectedID: original.id,
                                            isPersistent: true, originalWindowID: original.id)
        publication.update(snapshots: [42: [application], 43: [other]], records: records,
                           recordsAreFresh: true, completeWindowLists: omitted, recordsStartedAt: oldCapture)
        session.reconcile(publication.entries)

        let moved = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42, title: "Window 7",
            isOnScreen: false, bounds: original.bounds, hasSpace: true, isOnActiveSpace: false)
        publication.update(snapshots: [42: [application], 43: [other]], records: [moved, records[1]],
                           recordsAreFresh: true, completeWindowLists: omitted, recordsStartedAt: movedCapture)
        session.reconcile(publication.entries)
        let retained = try XCTUnwrap(session.selected)
        XCTAssertEqual(retained.id, original.id)
        XCTAssertTrue(retained.isOnOtherDesktop)
        XCTAssertFalse(retained.isAwaitingWindowConfirmation)
        XCTAssertNil(retained.windowElement)

        publication.update(snapshots: [42: [replacement], 43: [other]], records: records, recordsAreFresh: true,
                           completeWindowLists: [42: .init(startedAt: movedCapture + .milliseconds(10), windowNumbers: [7])],
                           recordsStartedAt: movedCapture + .milliseconds(20))
        session.reconcile(publication.entries)
        XCTAssertEqual(session.entries.map(\.id), [other.id, replacement.id])
        XCTAssertEqual(session.selectedID, other.id)
    }

    func testFallbackActivationRejectsReplacementForKnownAXWindow() throws {
        let fallback = catalogRow("original", owner: 42, number: 7)
        let original = AXUIElementCreateApplication(201)
        let replacement = WindowSwitcherWindowSnapshot(id: "replacement", element: AXUIElementCreateApplication(202),
            title: fallback.displayName, minimized: false, bounds: fallback.bounds, windowNumber: 7)
        let confirmed = WindowSwitcherWindowSnapshot(id: "confirmed", element: original,
            title: fallback.displayName, minimized: false, bounds: fallback.bounds, windowNumber: 7)

        XCTAssertNil(WindowSwitcherAppCatalog.matchingFallbackWindowID(fallback, windows: [replacement], expectedElement: original))
        XCTAssertEqual(WindowSwitcherAppCatalog.matchingFallbackWindowID(fallback, windows: [confirmed], expectedElement: original), confirmed.id)
    }

    func testCompleteWindowMembershipSurvivesAnIncompleteRead() throws {
        let first = catalogRow("first", owner: 42, number: 7, elementPID: 201)
        let second = catalogRow("second", owner: 42, number: 8, elementPID: 202)
        let records = [visibleRecord(7, owner: 42), visibleRecord(8, owner: 42)]
        let oldCapture = ContinuousClock.now
        let completeWindowLists: [pid_t: WindowSwitcherPublishedWindows.CompleteWindowList] = [
            42: .init(startedAt: oldCapture + .milliseconds(10), windowNumbers: [7, 8])
        ]
        var publication = WindowSwitcherPublishedWindows()
        publication.update(snapshots: [42: [first, second]], records: records, recordsAreFresh: true,
                           completeWindowLists: completeWindowLists, recordsStartedAt: oldCapture)
        publication.update(snapshots: [42: [first]], records: records, recordsAreFresh: false,
                           completeWindowLists: completeWindowLists, recordsStartedAt: oldCapture)

        let retained = try XCTUnwrap(publication.entries.first { $0.id == second.id })
        XCTAssertFalse(retained.isAwaitingWindowConfirmation)
    }

    func testPendingSelectedWindowSurvivesIncompleteMetadataRead() async throws {
        let moving = CatalogAXAccess(number: 7, elementPID: 201)
        let captures = CatalogAXAccess(number: nil, elementPID: 203)
        let catalog = catalogWithLingeringWindow(moving, captures: captures)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let initial = fixtureEntries(catalog)
        let selected = try XCTUnwrap(initial.first { $0.windowNumber == 7 })
        var session = WindowSwitcherSession(entries: initial, selectedID: selected.id,
                                            isPersistent: true, originalWindowID: selected.id)
        moving.update { $0.number = nil }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil {
            self.fixtureEntries(catalog).contains { $0.id == selected.id && $0.isAwaitingWindowConfirmation }
        }
        session.reconcile(fixtureEntries(catalog))

        moving.update { $0.number = 9; $0.windowMetadataUnavailable = true }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { catalog.unavailableApplicationCount == 1 }
        // Opening drains any completed publication without asking WindowServer for another capture.
        let opening = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        XCTAssertEqual(fixtureEntries(opening).compactMap(\.windowNumber), [8])
        XCTAssertEqual(captures.read { $0.reads }, 1)
        session.reconcile(fixtureEntries(catalog))
        XCTAssertEqual(session.entries.compactMap(\.windowNumber), [7, 8])
        XCTAssertEqual(session.selectedID, selected.id)
    }

    func testPendingSelectionCannotActivateUntilWindowIsConfirmed() async throws {
        let moving = CatalogAXAccess(number: 7, elementPID: 201)
        let catalog = catalogWithLingeringWindow(moving)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let rows = fixtureEntries(catalog)
        let original = try XCTUnwrap(rows.first { $0.windowNumber == 7 })
        var session = WindowSwitcherSession(entries: rows, selectedID: original.id,
                                            isPersistent: true, originalWindowID: original.id)
        XCTAssertTrue(catalog.canActivate(original))

        moving.update { $0.number = nil }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil {
            self.fixtureEntries(catalog).contains { $0.id == original.id && $0.isAwaitingWindowConfirmation }
        }
        session.reconcile(fixtureEntries(catalog))
        let retainedSelection = try XCTUnwrap(session.selected)
        XCTAssertEqual(retainedSelection.id, original.id)
        XCTAssertFalse(catalog.canActivate(retainedSelection))

        moving.update { $0.number = 7 }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil {
            self.fixtureEntries(catalog).contains { $0.id == original.id && !$0.isAwaitingWindowConfirmation }
        }
        XCTAssertTrue(catalog.canActivate(retainedSelection))
    }

    func testCloseFromStaleFallbackDoesNotCloseReplacementWhilePending() async throws {
        let host = CatalogAXAccess(number: 6, elementPID: 201)
        let catalog = catalogWithLingeringWindow(host)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let fallback = try XCTUnwrap(fixtureEntries(catalog).first { $0.windowNumber == 7 })
        XCTAssertNil(fallback.windowElement)

        host.update { $0.secondWindowNumber = 7 }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil {
            self.fixtureEntries(catalog).contains { $0.id == fallback.id && $0.windowElement != nil }
        }

        host.update { $0.number = nil; $0.secondWindowNumber = nil }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil {
            self.fixtureEntries(catalog).contains { $0.id == fallback.id && $0.isAwaitingWindowConfirmation }
        }
        // The context menu still holds the fallback row when a different AX
        // element appears with the original WindowServer number.
        host.update { $0.number = 7 }
        let result = await catalog.closeWindow(fallback)
        XCTAssertEqual(result, .unavailable)
        XCTAssertTrue(host.read { $0.actions }.isEmpty)
    }

    func testCloseValidatesOriginalWindowServerRowAfterAccessibilityDiscovery() async throws {
        for replacesWindow in [false, true] {
            let host = CatalogAXAccess(number: 6, elementPID: 201)
            let captures = CatalogAXAccess(number: nil, elementPID: 203)
            let catalog = catalogWithLingeringWindow(host) {
                let replaced = captures.read { $0.number != nil }
                let record = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
                    title: replaced ? "Replacement" : "Original", isOnScreen: true,
                    bounds: CGRect(x: replaced ? 20 : 100, y: 20, width: 800, height: 600),
                    hasSpace: true, isOnActiveSpace: true)
                return [record, visibleRecord(8, owner: 43)]
            }
            defer { catalog.stop() }
            catalog.start()
            try await waitUntil { catalog.isInvocationReady }
            let original = try XCTUnwrap(fixtureEntries(catalog).first { $0.windowNumber == 7 })
            XCTAssertNil(original.windowElement)

            if replacesWindow { captures.update { $0.number = 7 } }
            host.update { $0.secondWindowNumber = 7 }
            catalog.prepareForInvocation(sortMode: .fixed)
            try await waitUntil {
                catalog.isInvocationReady && self.fixtureEntries(catalog).contains {
                    $0.id == original.id && $0.windowElement != nil
                }
            }

            if !replacesWindow {
                // A menu from the helper's window can have the same ID, title and bounds.
                var oldHelperWindow = original
                oldHelperWindow.windowOwnerPID = 43
                let staleResult = await catalog.closeWindow(oldHelperWindow)
                XCTAssertEqual(staleResult, .unavailable)
                XCTAssertTrue(host.read { $0.actions.isEmpty })
            }

            let result = await catalog.closeWindow(original)
            XCTAssertEqual(result, replacesWindow ? .unavailable : .requested)
            XCTAssertEqual(host.read { $0.actions }, replacesWindow ? [] : [kAXPressAction])
        }
    }

    func testCloseValidatesLiveAXWindowWithIncompleteMetadata() async throws {
        let host = CatalogAXAccess(number: 7, elementPID: 201)
        let catalog = catalogWithLingeringWindow(host)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let exact = try XCTUnwrap(fixtureEntries(catalog).first { $0.windowNumber == 7 })
        host.update { $0.windowMetadataUnavailable = true }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil {
            self.fixtureEntries(catalog).contains { $0.id == exact.id && $0.metadataUnavailable }
        }
        let current = try XCTUnwrap(fixtureEntries(catalog).first { $0.id == exact.id })
        XCTAssertFalse(current.isAwaitingWindowConfirmation)
        XCTAssertEqual(current.windowElement, exact.windowElement)
        let result = await catalog.closeWindow(current)
        XCTAssertEqual(result, .requested)
        XCTAssertEqual(host.read { $0.actions }, [kAXPressAction])
    }

    func testIdenticalCaptureResolvesPendingRowAfterRepeatedAXOmission() async throws {
        let host = CatalogAXAccess(number: 7, elementPID: 201)
        let captures = CatalogAXAccess(number: nil, elementPID: 203)
        let releaseCapture = DispatchSemaphore(value: 0)
        let releaseAX = DispatchSemaphore(value: 0)
        let records = [visibleRecord(7, owner: 42), visibleRecord(8, owner: 43)]
        let catalog = catalogWithLingeringWindow(host, captures: captures) {
            if captures.read({ $0.reads }) == 2 { _ = releaseCapture.wait(timeout: .now() + 1) }
            return records
        }
        defer { releaseAX.signal(); releaseCapture.signal(); catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let rows = fixtureEntries(catalog)
        let original = try XCTUnwrap(rows.first { $0.windowNumber == 7 })
        var session = WindowSwitcherSession(entries: rows, selectedID: original.id,
                                            isPersistent: true, originalWindowID: original.id)
        host.update { $0.number = nil }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil {
            self.fixtureEntries(catalog).contains { $0.id == original.id && $0.isAwaitingWindowConfirmation }
        }
        session.reconcile(fixtureEntries(catalog))
        XCTAssertEqual(session.selectedID, original.id)

        // Leave a failed AX read in flight while the invocation starts capturing
        // WindowServer again. The invocation's AX read is complete and empty.
        host.update { $0.windowListUnavailable = true }
        let priorReads = host.read { $0.reads }
        host.update { $0.beforeRead = {
            switch host.read({ $0.reads }) {
            case priorReads + 1: _ = releaseAX.wait(timeout: .now() + 0.2)
            case priorReads + 2: host.update { $0.windowListUnavailable = false }
            default: break
            }
        } }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { host.read { $0.reads } == priorReads + 1 }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { captures.read { $0.reads } == 2 }
        releaseAX.signal()
        try await waitUntil { host.read { $0.reads } == priorReads + 2 && catalog.unavailableApplicationCount == 0 }
        XCTAssertNil(catalog.opening(sortMode: .fixed))

        releaseCapture.signal()
        try await waitUntil { catalog.isInvocationReady }
        session.reconcile(fixtureEntries(catalog))
        XCTAssertEqual(session.entries.compactMap(\.windowNumber), [8])
        XCTAssertEqual(session.selected?.windowNumber, 8)
    }

    func testIncompleteMetadataReadCannotRepublishSuppressedWindow() async throws {
        let closed = CatalogAXAccess(number: nil, elementPID: 201)
        let captures = CatalogAXAccess(number: nil, elementPID: 203)
        let catalog = catalogWithLingeringWindow(closed, captures: captures)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let initial = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        XCTAssertEqual(fixtureEntries(initial).compactMap(\.windowNumber), [8])

        closed.update { $0.number = 9; $0.windowMetadataUnavailable = true }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { catalog.unavailableApplicationCount == 1 }
        let afterPartialRead = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        XCTAssertEqual(fixtureEntries(afterPartialRead).compactMap(\.windowNumber), [8])
        XCTAssertEqual(captures.read { $0.reads }, 1)

        // A partial read can still positively identify a window. A later
        // incomplete read must not revive the older empty-list exclusion.
        closed.update { $0.number = 7; $0.windowMetadataUnavailable = false; $0.hasUnreadableSecondary = true }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady }
        let verified = try XCTUnwrap(fixtureEntries(catalog).first { $0.windowNumber == 7 })
        XCTAssertNotNil(verified.windowElement)
        closed.update { $0.number = nil }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady }
        XCTAssertTrue(fixtureEntries(catalog).contains { $0.id == verified.id && $0.windowNumber == 7 })
    }

    func testFailedAXReadKeepsKnownWindowWhenItsSpaceBecomesActive() async throws {
        let host = CatalogAXAccess(number: nil, elementPID: 201)
        let space = CatalogAXAccess(number: nil, elementPID: 203)
        let catalog = catalogWithLingeringWindow(host) {
            let isActive = space.read { $0.number != nil }
            let window = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
                title: "Fixture", isOnScreen: isActive, bounds: CGRect(x: 20, y: 20, width: 800, height: 600),
                hasSpace: true, isOnActiveSpace: isActive)
            return [window, visibleRecord(8, owner: 43)]
        }
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let initial = fixtureEntries(catalog)
        let original = try XCTUnwrap(initial.first { $0.windowNumber == 7 })
        XCTAssertTrue(original.isOnOtherDesktop)
        XCTAssertNil(original.windowElement)
        var chooser = WindowSwitcherSession(entries: initial, selectedID: original.id, isPersistent: true,
                                            originalWindowID: original.id)

        host.update { $0.windowListUnavailable = true }
        space.update { $0.number = 7 }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady && catalog.unavailableApplicationCount == 1 }
        let opened = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        chooser.reconcile(fixtureEntries(opened))
        XCTAssertEqual(chooser.selectedID, original.id)
        XCTAssertEqual(chooser.selected?.isOnOtherDesktop, false)
    }

    func testOnlyWindowMovingToAnotherSpaceIsRecheckedAfterOverlappingEmptyList() async throws {
        try await checkOverlappingSpaceMove(inTransit: true, hasSibling: false)
    }

    func testDirectSpaceMoveIsRecheckedAfterOverlappingOmission() async throws {
        try await checkOverlappingSpaceMove(inTransit: false, hasSibling: false)
        try await checkOverlappingSpaceMove(inTransit: false, hasSibling: true)
    }

    private func checkOverlappingSpaceMove(inTransit: Bool, hasSibling: Bool) async throws {
        let host = CatalogAXAccess(number: 7, elementPID: 201)
        if hasSibling { host.update { $0.secondWindowNumber = 9 } }
        let captures = CatalogAXAccess(number: nil, elementPID: 203)
        let releaseCapture = DispatchSemaphore(value: 0)
        let landingRead = inTransit ? 3 : 2
        let catalog = catalogWithLingeringWindow(host, captures: captures) {
            let read = captures.read { $0.reads }
            if read == landingRead { _ = releaseCapture.wait(timeout: .now() + 1) }
            var records = [visibleRecord(8, owner: 43)]
            if hasSibling { records.append(visibleRecord(9, owner: 42)) }
            let original = visibleRecord(7, owner: 42)
            if read == 1 { return records + [original] }
            let landed = read >= landingRead
            records.append(WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
                title: original.title, isOnScreen: nil, bounds: original.bounds,
                hasSpace: landed, isOnActiveSpace: landed ? false : nil))
            return records
        }
        defer { releaseCapture.signal(); catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let original = try XCTUnwrap(fixtureEntries(catalog).first { $0.windowNumber == 7 })
        if inTransit {
            host.update { $0.number = nil }
            catalog.refresh()
            try await waitUntil { !catalog.canActivate(original) }
        }

        // Publish the AX omission while the destination capture is in flight.
        host.update { $0.windowListUnavailable = true }
        catalog.refresh()
        try await waitUntil { captures.read { $0.reads } == landingRead && catalog.unavailableApplicationCount == 1 }
        host.update { $0.number = nil; $0.windowListUnavailable = false }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { catalog.unavailableApplicationCount == 0 }
        _ = catalog.opening(sortMode: .fixed)
        XCTAssertFalse(catalog.canActivate(original))
        releaseCapture.signal()

        try await waitUntil { catalog.canActivate(original) }
        let opening = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        XCTAssertEqual(opening.entries.first { $0.id == original.id }?.isOnOtherDesktop, true)
    }

    func testOtherSpaceConfirmationRetiresEarlierEmptyAXExclusion() async throws {
        let host = CatalogAXAccess(number: nil, elementPID: 201)
        let captures = CatalogAXAccess(number: nil, elementPID: 203)
        let placement = CatalogAXAccess(number: nil, elementPID: 204)
        let catalog = catalogWithLingeringWindow(host, captures: captures) {
            let isCurrent = placement.read { $0.number == nil }
            let changing = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42,
                title: "Fixture", isOnScreen: isCurrent, bounds: CGRect(x: 20, y: 20, width: 800, height: 600),
                hasSpace: true, isOnActiveSpace: isCurrent)
            return [changing, visibleRecord(8, owner: 43)]
        }
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        XCTAssertEqual(fixtureEntries(catalog).compactMap(\.windowNumber).sorted(), [8])

        host.update { $0.windowListUnavailable = true }
        placement.update { $0.number = 7 }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady && catalog.unavailableApplicationCount == 1 }
        let offSpace = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        let prior = try XCTUnwrap(fixtureEntries(offSpace).first { $0.windowNumber == 7 })
        XCTAssertTrue(prior.isOnOtherDesktop)
        var session = WindowSwitcherSession(entries: fixtureEntries(offSpace), selectedID: prior.id,
            isPersistent: true, originalWindowID: prior.id)

        placement.update { $0.number = nil }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady && captures.read { $0.reads } >= 3 }
        let back = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        session.reconcile(fixtureEntries(back))
        XCTAssertEqual(session.selectedID, prior.id)
        XCTAssertEqual(fixtureEntries(back).compactMap(\.windowNumber).sorted(), [7, 8])
    }

    func testNewerCaptureDoesNotInheritEarlierEmptyAXExclusions() async throws {
        let host = CatalogAXAccess(number: 6, elementPID: 201)
        let captures = CatalogAXAccess(number: nil, elementPID: 203)
        let phase = CatalogAXAccess(number: nil, elementPID: 204)
        let releaseEmpty = DispatchSemaphore(value: 0)
        let catalog = catalogWithLingeringWindow(host, captures: captures) {
            var records = [visibleRecord(8, owner: 43)]
            if phase.read({ $0.reads }) > 0 { records.append(visibleRecord(9, owner: 42)) }
            return records
        }
        defer { releaseEmpty.signal(); catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        XCTAssertEqual(fixtureEntries(catalog).compactMap(\.windowNumber).sorted(), [6, 8])

        host.update {
            $0.number = nil
            $0.afterReadingFocus = {
                phase.update { $0.reads += 1 }
                _ = releaseEmpty.wait(timeout: .now() + 1.5)
            }
        }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { phase.read { $0.reads } == 1 }
        // A new capture starts only after AX has already read an empty list.
        // The earlier result is held until the newer capture is published.
        catalog.refresh()
        try await waitUntil {
            captures.read { $0.reads } == 2 && self.fixtureEntries(catalog).contains { $0.windowNumber == 9 }
        }
        host.update {
            $0.windowListUnavailable = true
            $0.afterReadingFocus = nil
        }
        releaseEmpty.signal()
        try await waitUntil { catalog.unavailableApplicationCount == 1 }
        let afterFailure = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        XCTAssertEqual(fixtureEntries(afterFailure).compactMap(\.windowNumber).sorted(), [8, 9])
    }

    func testFirstSuccessfulCaptureAfterEmptyAXReadAdmitsNewWindow() async throws {
        let host = CatalogAXAccess(number: nil, elementPID: 201)
        let other = CatalogAXAccess(number: 8, elementPID: 202)
        let captures = CatalogAXAccess(number: nil, elementPID: 203)
        let catalog = WindowSwitcherAppCatalog(notificationCenter: NotificationCenter(),
            accessFactory: { $0 == 42 ? host : other },
            allSpacesCatalog: .init(windowRecordProvider: {
                captures.update { $0.reads += 1 }
                guard captures.read({ $0.number != nil }) else { return nil }
                return [visibleRecord(7, owner: 42), visibleRecord(8, owner: 43)]
            }), discovery: .init(applications: {
                [.init(processIdentifier: 42, localizedName: "First"),
                 .init(processIdentifier: 43, localizedName: "Other")]
            },
               isAccessibilityTrusted: { true }, isDragging: { false }))
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        XCTAssertEqual(fixtureEntries(catalog).compactMap(\.windowNumber), [8])

        host.update { $0.windowListUnavailable = true }
        captures.update { $0.number = 7 }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady && catalog.unavailableApplicationCount == 1 }
        XCTAssertEqual(fixtureEntries(catalog).compactMap(\.windowNumber).sorted(), [7, 8])
    }

    func testFailedAXReadAdmitsWindowFirstSeenAfterCompleteEmptyList() async throws {
        let closed = CatalogAXAccess(number: nil, elementPID: 201)
        let captures = CatalogAXAccess(number: 7, elementPID: 203)
        let catalog = catalogWithLingeringWindow(closed, captures: captures) {
            var records = [visibleRecord(8, owner: 43)]
            if let number = captures.read({ $0.number }) { records.append(visibleRecord(number, owner: 42)) }
            if closed.read({ $0.windowListUnavailable }) { records.append(visibleRecord(9, owner: 42)) }
            return records
        }
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let initial = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        XCTAssertEqual(fixtureEntries(initial).compactMap(\.windowNumber), [8])

        closed.update { $0.windowListUnavailable = true }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady && catalog.unavailableApplicationCount == 1 }
        let afterNewCapture = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        XCTAssertEqual(fixtureEntries(afterNewCapture).compactMap(\.windowNumber).sorted(), [8, 9])
        XCTAssertGreaterThan(captures.read { $0.reads }, 1)

        captures.update { $0.number = nil }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady }
        let afterRemoval = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        XCTAssertEqual(fixtureEntries(afterRemoval).compactMap(\.windowNumber).sorted(), [8, 9])

        captures.update { $0.number = 7 }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady }
        let afterReuse = try XCTUnwrap(catalog.opening(sortMode: .fixed))
        XCTAssertEqual(fixtureEntries(afterReuse).compactMap(\.windowNumber).sorted(), [7, 8, 9])
    }

    private func catalogWithLingeringWindow(_ first: CatalogAXAccess, captures: CatalogAXAccess? = nil,
                                            records: @escaping @Sendable () -> [WindowSwitcherWindowRecord] = {
                                                [visibleRecord(7, owner: 42), visibleRecord(8, owner: 43)]
                                            })
        -> WindowSwitcherAppCatalog {
        let other = CatalogAXAccess(number: 8, elementPID: 202)
        return WindowSwitcherAppCatalog(notificationCenter: NotificationCenter(),
            accessFactory: { $0 == 42 ? first : other },
            allSpacesCatalog: .init(windowRecordProvider: {
                captures?.update { $0.reads += 1 }
                return records()
            }), discovery: .init(applications: {
                [.init(processIdentifier: 42, localizedName: "First"),
                 .init(processIdentifier: 43, localizedName: "Other")]
            },
               isAccessibilityTrusted: { true }, isDragging: { false }))
    }

    private func catalogRow(_ id: String, owner: pid_t, number: CGWindowID? = nil, elementPID: pid_t? = nil)
        -> WindowSwitcherAppEntry {
        WindowSwitcherAppEntry(id: id, processIdentifier: owner, bundleIdentifier: "fixture.\(owner)",
            appName: "Fixture", windowTitle: number.map { "Window \($0)" }, icon: nil,
            windowElement: elementPID.map { AXUIElementCreateApplication($0) },
            isMinimized: false, windowNumber: number, shortcutToken: nil)
    }

    func testInvalidationRefreshesChangedWindowsWithoutScanningOtherHosts() async throws {
        let first = CatalogAXAccess(number: 7, elementPID: 201)
        let second = CatalogAXAccess(number: 8, elementPID: 202)
        let cgReads = CatalogAXAccess(number: nil, elementPID: 203)
        let catalog = twoHostCatalog(first, second, cgReads: cgReads)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        let secondReads = second.read { $0.reads }
        let recordReads = cgReads.read { $0.reads }
        first.update { $0.number = 9 }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { self.numbers(catalog) == [9] }
        XCTAssertEqual(second.read { $0.reads }, secondReads)
        XCTAssertEqual(cgReads.read { $0.reads }, recordReads)
    }

    func testInvocationReconcilesANonemptyCacheBeforeBecomingReady() async throws {
        let first = CatalogAXAccess(number: 7, elementPID: 201)
        let second = CatalogAXAccess(number: 8, elementPID: 202)
        let catalog = twoHostCatalog(first, second)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        first.update { $0.number = 9 }
        catalog.prepareForInvocation(sortMode: .fixed)
        XCTAssertFalse(catalog.isInvocationReady)
        XCTAssertEqual(numbers(catalog), [7])
        try await waitUntil { catalog.isInvocationReady }
        XCTAssertEqual(numbers(catalog), [9])
    }

    func testSlowLaunchRanksFirstAfterOneForegroundRetry() async throws {
        let previous = CatalogAXAccess(number: 6, elementPID: 201)
        previous.update { $0.focused = true }
        let launched = CatalogAXAccess(number: nil, elementPID: 202)
        let launchDate = Date().addingTimeInterval(-30)
        var isRunning = false
        var foreground: pid_t = 42
        let catalog = WindowSwitcherAppCatalog(notificationCenter: NotificationCenter(),
            accessFactory: { $0 == 42 ? previous : launched },
            allSpacesCatalog: .init(windowRecordProvider: { [] }),
            discovery: .init(applications: {
                let prior = WindowSwitcherAppCatalog.Application(processIdentifier: 42, localizedName: "Previous",
                    isActive: foreground == 42)
                guard isRunning else { return [prior] }
                // The inventory can still report inactive after the foreground handoff.
                return [prior, .init(processIdentifier: 43, localizedName: "Launched", launchDate: launchDate)]
            }, isAccessibilityTrusted: { true }, isDragging: { false }, foregroundPID: { foreground }))
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        XCTAssertEqual(fixtureWindowNumbers(in: catalog.entries(sortMode: .recentUse)), [6])

        isRunning = true
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady }
        let reads = launched.read { $0.reads }
        let otherReads = previous.read { $0.reads }
        launched.update { $0.beforeRead = {
            if launched.read({ $0.reads }) == reads + 2 {
                launched.update { $0.number = 7; $0.focused = true }
            }
        } }
        defer { launched.update { $0.beforeRead = nil } }
        foreground = 43
        catalog.prepareForInvocation(sortMode: .recentUse)
        try await waitUntil { catalog.isInvocationReady }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))
        var opening: WindowSwitcherOpening?
        try await waitUntil {
            if opening == nil { opening = catalog.opening(sortMode: .recentUse) }
            return opening != nil
        }
        let rows = try XCTUnwrap(opening)
        XCTAssertEqual(fixtureWindowNumbers(in: rows.entries), [7, 6])
        XCTAssertEqual(rows.entries.first?.windowNumber, 7)
        XCTAssertEqual(rows.focusedWindowID, rows.entries.first?.id)
        XCTAssertEqual(launched.read { $0.reads }, reads + 2)
        XCTAssertEqual(previous.read { $0.reads }, otherReads + 1)
    }

    func testIncompleteLaunchRetryKeepsClosedWindowOutOfOpening() async throws {
        let previous = CatalogAXAccess(number: 6, elementPID: 201)
        let closing = CatalogAXAccess(number: nil, elementPID: 202)
        var foreground: pid_t = 42
        var running = false
        let catalog = WindowSwitcherAppCatalog(notificationCenter: NotificationCenter(),
            accessFactory: { $0 == 42 ? previous : closing },
            allSpacesCatalog: .init(windowRecordProvider: {
                [.init(windowNumber: 7, processIdentifier: 43, title: "Closed", isOnScreen: true,
                       bounds: CGRect(x: 20, y: 20, width: 800, height: 600))]
            }), discovery: .init(applications: {
                let prior = WindowSwitcherAppCatalog.Application(processIdentifier: 42, localizedName: "Previous")
                return running ? [prior, .init(processIdentifier: 43, localizedName: "Launched")] : [prior]
            }, isAccessibilityTrusted: { true }, isDragging: { false }, foregroundPID: { foreground }))
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        closing.update { $0.beforeRead = {
            if closing.read({ $0.reads }) == 2 { closing.update { $0.windowListUnavailable = true } }
        } }
        defer { closing.update { $0.beforeRead = nil } }
        running = true
        foreground = 43
        catalog.prepareForInvocation(sortMode: .recentUse)
        try await waitUntil { catalog.isInvocationReady }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))
        try await waitUntil { catalog.unavailableApplicationCount == 1 }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))
        let rows = try XCTUnwrap(catalog.opening(sortMode: .recentUse, deadlineReached: true))
        XCTAssertEqual(fixtureWindowNumbers(in: rows.entries), [6])
        XCTAssertEqual(closing.read { $0.reads }, 2)
    }

    func testPartialLaunchRetryPromotesVerifiedFocusAndKeepsEarlierExclusions() async throws {
        let launched = CatalogAXAccess(number: nil, elementPID: 202)
        let catalog = try await startLaunchInvocation(launched, records: [launchRecord(9)])
        defer { catalog.stop() }
        launched.update { $0.beforeRead = {
            launched.update { $0.number = 7; $0.focused = true; $0.hasUnreadableSecondary = true }
        } }
        defer { launched.update { $0.beforeRead = nil } }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))

        let opening = try await waitForOpening(catalog)
        XCTAssertEqual(fixtureWindowNumbers(in: opening.entries), [7, 6])
        XCTAssertEqual(opening.entries.first?.windowNumber, 7)
        XCTAssertEqual(opening.focusedWindowID, opening.entries.first?.id)
        XCTAssertEqual(launched.read { $0.reads }, 2)
    }

    func testPartialLaunchRetryRemovesClosedWindowDespiteLingeringServerRecord() async throws {
        let launched = CatalogAXAccess(number: 7, elementPID: 202)
        var offSpace = launchRecord(9, isOnScreen: false)
        offSpace.hasSpace = true
        offSpace.isOnActiveSpace = false
        let records = [launchRecord(7), launchRecord(8, title: ""), offSpace]
        let catalog = try await startLaunchInvocation(launched, records: records)
        defer { catalog.stop() }
        XCTAssertTrue(catalog.entries(sortMode: .recentUse).contains { $0.windowNumber == 7 && $0.windowElement != nil })
        launched.update { $0.beforeRead = {
            launched.update { $0.replacesWindow = true; $0.number = 8; $0.windowMetadataUnavailable = true }
        } }
        defer { launched.update { $0.beforeRead = nil } }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))

        try await waitUntil { catalog.unavailableApplicationCount == 1 }
        let opening = try XCTUnwrap(catalog.opening(sortMode: .recentUse, deadlineReached: true))
        XCTAssertEqual(Set(fixtureWindowNumbers(in: opening.entries)), [6, 9])
        XCTAssertEqual(launched.read { $0.reads }, 2)
    }

    func testQueuedLaunchRefreshKeepsClosedWindowOutOfTheOpening() async throws {
        let launched = CatalogAXAccess(number: 7, elementPID: 202)
        let catalog = try await startLaunchInvocation(launched, records: [launchRecord(7), launchRecord(8, title: "")])
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); catalog.stop() }
        launched.update { $0.beforeRead = {
            switch launched.read({ $0.reads }) {
            case 2:
                _ = release.wait(timeout: .now() + 2)
                launched.update { $0.replacesWindow = true; $0.number = 8; $0.windowMetadataUnavailable = true }
            case 3:
                launched.update { $0.focused = true; $0.windowMetadataUnavailable = false }
            default: break
            }
        } }
        defer { launched.update { $0.beforeRead = nil } }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))
        try await waitUntil { launched.read { $0.reads } == 2 }
        catalog.invalidate(processIdentifiers: [43], windowRecords: true, eventKind: .windows)
        release.signal()

        let opening = try await waitForOpening(catalog)
        XCTAssertEqual(opening.entries.first?.windowNumber, 8)
        XCTAssertEqual(fixtureWindowNumbers(in: opening.entries), [8, 6])
        XCTAssertEqual(launched.read { $0.reads }, 3)
    }

    func testVisibleLaunchWindowWaitsForAccessibilityAfterEmptyRetry() async throws {
        try await checkLateLaunchOpening()
    }

    func testVisibleLaunchWindowWaitsAfterUnavailableWindowList() async throws {
        try await checkLateLaunchOpening { $0.windowListUnavailable = true }
    }

    func testVisibleLaunchWindowWaitsAfterUnreadableWindowMetadata() async throws {
        try await checkLateLaunchOpening { $0.number = 7; $0.windowMetadataUnavailable = true }
    }

    func testVisibleLaunchWindowWaitsAfterUnmatchedFocusedElement() async throws {
        try await checkLateLaunchOpening { $0.focused = true }
    }

    func testTitleChangeDuringRetryPreservesVerifiedFocus() async throws {
        try await checkFocusAfterLaunchInvalidation(.metadata, expectedReads: 2)
    }

    func testWindowCreationDuringRetryWaitsForQueuedFocusRefresh() async throws {
        try await checkFocusAfterLaunchInvalidation(.windows, expectedReads: 3)
    }

    func testCanceledOpeningLeavesLaunchRetryForReplacementInvocation() async throws {
        let launched = CatalogAXAccess(number: nil, elementPID: 202)
        let catalog = try await startLaunchInvocation(launched)
        defer { catalog.stop() }
        launched.update { $0.beforeRead = {
            if launched.read({ $0.reads }) == 3 { launched.update { $0.number = 7; $0.focused = true } }
        } }
        defer { launched.update { $0.beforeRead = nil } }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))
        catalog.cancelInvocation()
        catalog.prepareForInvocation(sortMode: .recentUse)

        let opening = try await waitForOpening(catalog)
        XCTAssertEqual(fixtureWindowNumbers(in: opening.entries), [7, 6])
        XCTAssertEqual(opening.entries.first?.windowNumber, 7)
        XCTAssertEqual(opening.focusedWindowID, opening.entries.first?.id)
        XCTAssertEqual(launched.read { $0.reads }, 3)
    }

    func testReplacementOpeningDoesNotRepeatAnInFlightLaunchRetry() async throws {
        let launched = CatalogAXAccess(number: nil, elementPID: 202)
        let catalog = try await startLaunchInvocation(launched)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); catalog.stop() }
        launched.update { $0.beforeRead = {
            if launched.read({ $0.reads }) == 2 { _ = release.wait(timeout: .now() + 2) }
        } }
        defer { launched.update { $0.beforeRead = nil } }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))
        try await waitUntil { launched.read { $0.reads } == 2 }
        catalog.cancelInvocation()
        catalog.prepareForInvocation(sortMode: .recentUse)
        release.signal()

        let opening = try await waitForOpening(catalog)
        XCTAssertEqual(fixtureWindowNumbers(in: opening.entries), [6])
        XCTAssertEqual(launched.read { $0.reads }, 3)
    }

    func testLateFirstCaptureDoesNotPublishClosedAXWindow() async throws {
        let closing = CatalogAXAccess(number: 7, elementPID: 201)
        let other = CatalogAXAccess(number: 8, elementPID: 202)
        let captures = CatalogAXAccess(number: nil, elementPID: 203)
        let releaseAX = DispatchSemaphore(value: 0)
        let catalog = WindowSwitcherAppCatalog(notificationCenter: NotificationCenter(),
            accessFactory: { $0 == 42 ? closing : other },
            allSpacesCatalog: .init(windowRecordProvider: {
                guard captures.read({ $0.number != nil }) else { return nil }
                var marker = visibleRecord(8, owner: 43)
                marker.isOnFullscreenSpace = true
                return [visibleRecord(7, owner: 42), marker]
            }), discovery: .init(applications: {
                [.init(processIdentifier: 42, localizedName: "First"),
                 .init(processIdentifier: 43, localizedName: "Other")]
            },
               isAccessibilityTrusted: { true }, isDragging: { false }))
        defer { releaseAX.signal(); catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        XCTAssertEqual(fixtureEntries(catalog).compactMap(\.windowNumber).sorted(), [7, 8])

        closing.update { $0.number = nil }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { self.fixtureEntries(catalog).compactMap(\.windowNumber) == [8] }

        closing.update { $0.beforeRead = { _ = releaseAX.wait(timeout: .now() + 2) } }
        captures.update { $0.number = 7 }
        catalog.invalidate(processIdentifiers: [], windowRecords: true)
        try await waitUntil { self.fixtureEntries(catalog).contains { $0.windowNumber == 8 && $0.isOnFullscreenSpace } }
        XCTAssertEqual(fixtureEntries(catalog).compactMap(\.windowNumber), [8])
    }

    func testStaleAXCloseRejectsWindowThatReusedItsWindowServerNumber() async throws {
        let host = CatalogAXAccess(number: 7, elementPID: 201)
        let other = CatalogAXAccess(number: 8, elementPID: 202)
        let placement = CatalogAXAccess(number: nil, elementPID: 203)
        let catalog = WindowSwitcherAppCatalog(notificationCenter: NotificationCenter(),
            accessFactory: { $0 == 42 ? host : other },
            allSpacesCatalog: .init(windowRecordProvider: {
                let onScreen = placement.read { $0.number == nil }
                return [.init(windowNumber: 7, processIdentifier: 42, title: "Fixture", isOnScreen: onScreen,
                    bounds: CGRect(x: 20, y: 20, width: 800, height: 600), hasSpace: true, isOnActiveSpace: onScreen)]
            }), discovery: .init(applications: {
                [.init(processIdentifier: 42, localizedName: "First"),
                 .init(processIdentifier: 43, localizedName: "Other")]
            }, isAccessibilityTrusted: { true }, isDragging: { false }))
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        func row() -> WindowSwitcherAppEntry? { catalog.entries(sortMode: .fixed).first { $0.windowNumber == 7 } }
        let original = try XCTUnwrap(row())
        let originalAX = try XCTUnwrap(original.windowElement)

        placement.update { $0.number = 7 }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady && row()?.isOnOtherDesktop == true }
        host.update { $0.number = nil }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { row()?.id == original.id && row()?.windowElement == nil }

        host.update { $0.secondWindowNumber = 7 }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { row()?.windowElement.map { !CFEqual($0, originalAX) } == true }
        XCTAssertNotEqual(row()?.id, original.id)

        placement.update { $0.number = nil }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady && row()?.isOnOtherDesktop == false }
        host.update { $0.secondWindowNumber = nil }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil { row()?.isAwaitingWindowConfirmation == true }
        placement.update { $0.number = 7 }
        catalog.prepareForInvocation(sortMode: .fixed)
        try await waitUntil { catalog.isInvocationReady && row()?.isOnOtherDesktop == true && row()?.windowElement == nil }
        host.update { $0.secondWindowNumber = 7 }

        let result = await catalog.closeWindow(original)
        XCTAssertEqual(result, .unavailable)
        XCTAssertTrue(host.read { $0.actions.isEmpty })
    }

    func testFreshOrdinaryOpeningsExcludePendingWindows() async throws {
        for sortMode in [WindowSwitcherSortMode.fixed, .recentUse] {
            let closing = CatalogAXAccess(number: 7, elementPID: 201)
            let remaining = CatalogAXAccess(number: 8, elementPID: 202)
            let captures = CatalogAXAccess(number: nil, elementPID: 203)
            let releaseAX = DispatchSemaphore(value: 0)
            let catalog = WindowSwitcherAppCatalog(notificationCenter: NotificationCenter(),
                accessFactory: { $0 == 42 ? closing : remaining },
                allSpacesCatalog: .init(windowRecordProvider: {
                    captures.update { $0.reads += 1 }
                    return [visibleRecord(7, owner: 42), visibleRecord(8, owner: 43)]
                }), discovery: .init(applications: {
                    [.init(processIdentifier: 42, localizedName: "Closing"),
                     .init(processIdentifier: 43, localizedName: "Remaining")]
                },
                    isAccessibilityTrusted: { true }, isDragging: { false }))
            defer { releaseAX.signal(); catalog.stop() }
            catalog.start()
            try await waitUntil { catalog.isInvocationReady }
            XCTAssertEqual(fixtureEntries(catalog).compactMap(\.windowNumber), [7, 8])

            let nextRead = closing.read { $0.reads } + 1
            closing.update {
                $0.number = nil
                $0.beforeRead = { [weak closing] in
                    if closing?.read({ $0.reads }) == nextRead {
                        _ = releaseAX.wait(timeout: .now() + 0.2)
                    }
                }
            }
            catalog.invalidate(processIdentifiers: [42], windowRecords: false)
            try await waitUntil { closing.read { $0.reads } == nextRead }
            catalog.prepareForInvocation(sortMode: sortMode)
            try await waitUntil { captures.read { $0.reads } == 2 }
            releaseAX.signal()
            try await waitUntil { catalog.isInvocationReady }

            let opening = try XCTUnwrap(catalog.opening(sortMode: sortMode))
            XCTAssertEqual(fixtureEntries(opening).compactMap(\.windowNumber), [8])
            XCTAssertEqual(fixtureEntries(catalog).filter(\.isAwaitingWindowConfirmation).compactMap(\.windowNumber), [7])
        }
    }

    func testWakeAndSpaceChangesDoNotResumeAnInactiveSession() async throws {
        let first = CatalogAXAccess(number: 7, elementPID: 201)
        let second = CatalogAXAccess(number: 8, elementPID: 202)
        let center = NotificationCenter()
        let catalog = twoHostCatalog(first, second, notificationCenter: center)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(20))
        let reads = first.read { $0.reads }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        catalog.refresh()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(first.read { $0.reads }, reads)
        center.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        try await waitUntil { first.read { $0.reads } > reads }
    }

    private func twoHostCatalog(_ first: CatalogAXAccess, _ second: CatalogAXAccess,
                                cgReads: CatalogAXAccess? = nil,
                                notificationCenter: NotificationCenter = NotificationCenter(),
                                isDragging: @escaping () -> Bool = { false }) -> WindowSwitcherAppCatalog {
        WindowSwitcherAppCatalog(notificationCenter: notificationCenter, accessFactory: { $0 == 42 ? first : second },
            allSpacesCatalog: .init(windowRecordProvider: { cgReads?.update { $0.reads += 1 }; return [] }),
            discovery: .init(applications: {
                [.init(processIdentifier: 42, bundleIdentifier: "first", bundlePath: "/First.app", localizedName: "First"),
                 .init(processIdentifier: 43, bundleIdentifier: "second", bundlePath: "/Second.app", localizedName: "Second")]
            }, isAccessibilityTrusted: { true }, isDragging: isDragging))
    }

    private func fixtureEntries(_ opening: WindowSwitcherOpening) -> [WindowSwitcherAppEntry] {
        opening.entries.filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    }

    private func fixtureEntries(_ catalog: WindowSwitcherAppCatalog, sortMode: WindowSwitcherSortMode = .recentUse)
        -> [WindowSwitcherAppEntry] {
        let hostPID = ProcessInfo.processInfo.processIdentifier
        return catalog.entries(sortMode: sortMode).filter { $0.processIdentifier != hostPID }
    }

    private func makeCatalog(host: CatalogAXAccess, helper: CatalogAXAccess,
                             helperIsActive: Bool = false,
                             accessFactory: (@Sendable (pid_t) -> any WindowSwitcherAXAccess)? = nil) -> WindowSwitcherAppCatalog {
        let records = WindowSwitcherWindowRecords(windowRecordProvider: {
            guard let number = helper.read({ $0.number }) else { return [] }
            return [.init(windowNumber: number, processIdentifier: 43, title: "Fixture", isOnScreen: true,
                          bounds: CGRect(x: 20, y: 20, width: 800, height: 600))]
        })
        return WindowSwitcherAppCatalog(notificationCenter: NotificationCenter(),
            accessFactory: accessFactory ?? { $0 == 42 ? host : helper }, allSpacesCatalog: records,
            discovery: .init(applications: {
                [.init(processIdentifier: 42, bundleIdentifier: "fixture.host", bundlePath: "/Fixture.app", localizedName: "Fixture"),
                 .init(processIdentifier: 43, bundleIdentifier: "fixture.host.helper", bundlePath: "/Fixture.app/Helper.app",
                       localizedName: "Helper", isRegular: false, isActive: helperIsActive)]
            }, isAccessibilityTrusted: { true }, isDragging: { false }))
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func startLaunchInvocation(_ launched: CatalogAXAccess, records: [WindowSwitcherWindowRecord] = []) async throws
        -> WindowSwitcherAppCatalog {
        let previous = CatalogAXAccess(number: 6, elementPID: 201)
        previous.update { $0.focused = true }
        var foreground: pid_t = 42
        let catalog = WindowSwitcherAppCatalog(notificationCenter: NotificationCenter(),
            accessFactory: { $0 == 42 ? previous : launched },
            allSpacesCatalog: .init(windowRecordProvider: { records }),
            discovery: .init(applications: {
                let prior = WindowSwitcherAppCatalog.Application(processIdentifier: 42, localizedName: "Previous",
                    isActive: foreground == 42)
                guard foreground == 43 else { return [prior] }
                return [prior, .init(processIdentifier: 43, localizedName: "Launched")]
            }, isAccessibilityTrusted: { true }, isDragging: { false }, foregroundPID: { foreground }))
        catalog.start()
        do {
            try await waitUntil { catalog.isInvocationReady }
            foreground = 43
            catalog.prepareForInvocation(sortMode: .recentUse)
            try await waitUntil { catalog.isInvocationReady }
            return catalog
        } catch {
            catalog.stop()
            throw error
        }
    }

    private func launchRecord(_ number: CGWindowID, title: String = "Fixture",
                              isOnScreen: Bool = true) -> WindowSwitcherWindowRecord {
        .init(windowNumber: number, processIdentifier: 43, title: title, isOnScreen: isOnScreen,
              bounds: CGRect(x: 20, y: 20, width: 800, height: 600))
    }

    private func checkLateLaunchOpening(retryReply: @escaping (inout CatalogAXAccess.State) -> Void = { _ in }) async throws {
        let launched = CatalogAXAccess(number: nil, elementPID: 202)
        let catalog = try await startLaunchInvocation(launched, records: [launchRecord(7)])
        defer { catalog.onChange = nil; launched.update { $0.beforeRead = nil }; catalog.stop() }
        launched.update { $0.beforeRead = {
            if launched.read({ $0.reads }) == 2 { launched.update(retryReply) }
        } }
        var firstOpening: WindowSwitcherOpening?
        var deliveredEvent = false
        catalog.onChange = {
            guard launched.read({ $0.reads }) >= 2 else { return }
            if firstOpening == nil { firstOpening = catalog.opening(sortMode: .recentUse) }
            if !deliveredEvent {
                deliveredEvent = true
                launched.update {
                    $0.number = 7
                    $0.focused = true
                    $0.windowListUnavailable = false
                    $0.windowMetadataUnavailable = false
                }
                catalog.invalidate(processIdentifiers: [43], windowRecords: true, eventKind: .windows)
            }
        }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))
        try await waitUntil {
            firstOpening != nil && catalog.entries(sortMode: .recentUse).contains { $0.windowNumber == 7 }
        }
        let opening = try XCTUnwrap(firstOpening)
        XCTAssertEqual(fixtureWindowNumbers(in: opening.entries), [7, 6])
        XCTAssertEqual(opening.entries.first?.windowNumber, 7)
        XCTAssertEqual(opening.focusedWindowID, opening.entries.first?.id)
        XCTAssertEqual(launched.read { $0.reads }, 3)
    }

    private func checkFocusAfterLaunchInvalidation(_ kind: WindowSwitcherProcessEvent.Kind, expectedReads: Int) async throws {
        let launched = CatalogAXAccess(number: nil, elementPID: 202)
        let catalog = try await startLaunchInvocation(launched)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); catalog.stop() }
        launched.update { $0.beforeRead = {
            if launched.read({ $0.reads }) == 2 { _ = release.wait(timeout: .now() + 2) }
        } }
        defer { launched.update { $0.beforeRead = nil } }
        XCTAssertNil(catalog.opening(sortMode: .recentUse))
        try await waitUntil { launched.read { $0.reads } == 2 }
        catalog.invalidate(processIdentifiers: [43], windowRecords: kind.requiresWindowRecords, eventKind: kind)
        launched.update { $0.number = 7; $0.focused = true }
        release.signal()

        let opening = try await waitForOpening(catalog)
        XCTAssertEqual(fixtureWindowNumbers(in: opening.entries), [7, 6])
        XCTAssertEqual(opening.entries.first?.windowNumber, 7)
        XCTAssertEqual(opening.focusedWindowID, opening.entries.first?.id)
        XCTAssertEqual(launched.read { $0.reads }, expectedReads)
    }

    private func waitForOpening(_ catalog: WindowSwitcherAppCatalog) async throws -> WindowSwitcherOpening {
        var opening: WindowSwitcherOpening?
        try await waitUntil {
            if opening == nil { opening = catalog.opening(sortMode: .recentUse) }
            return opening != nil
        }
        return try XCTUnwrap(opening)
    }

    private func numbers(_ catalog: WindowSwitcherAppCatalog) -> Set<CGWindowID> {
        Set(catalog.entries(sortMode: .fixed).filter { $0.processIdentifier == 42 }.compactMap(\.windowNumber))
    }

    private func fixtureWindowNumbers(in entries: [WindowSwitcherAppEntry]) -> [CGWindowID] {
        let hostPID = ProcessInfo.processInfo.processIdentifier
        return entries.filter { $0.processIdentifier != hostPID }.compactMap(\.windowNumber)
    }

    func testStopDuringHelperScanDoesNotRepublishWindows() async throws {
        let host = CatalogAXAccess(number: 7, elementPID: 201)
        let helper = CatalogAXAccess(number: 8, elementPID: 202)
        let release = DispatchSemaphore(value: 0)
        helper.update { $0.beforeRead = { _ = release.wait(timeout: .now() + 5) } }
        let catalog = makeCatalog(host: host, helper: helper)
        defer { release.signal(); catalog.stop() }
        var callbacks = 0
        catalog.onChange = { callbacks += 1 }
        catalog.start()
        try await waitUntil { catalog.refresh(); return helper.read { $0.reads > 0 } }
        catalog.stop()
        let callbacksAtStop = callbacks
        XCTAssertTrue(catalog.entries(sortMode: .fixed).isEmpty)
        release.signal()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(catalog.entries(sortMode: .fixed).isEmpty)
        XCTAssertEqual(callbacks, callbacksAtStop)
    }

    func testHostAXRecordKeepsItsWorkerWhenCompositorOwnerIsHelper() async throws {
        let host = CatalogAXAccess(number: 7, elementPID: 201)
        let helper = CatalogAXAccess(number: 7, elementPID: 202)
        let catalog = makeCatalog(host: host, helper: helper)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil {
            catalog.entries(sortMode: .fixed).contains { $0.processIdentifier == 42 && $0.owningProcessIdentifier == 43 }
        }
        let entry = try XCTUnwrap(catalog.entries(sortMode: .fixed).first { $0.processIdentifier == 42 })
        XCTAssertEqual(entry.owningProcessIdentifier, 43)
        XCTAssertEqual(entry.axWorkerPID, 42)
        let result = await catalog.closeWindow(entry)
        XCTAssertEqual(result, .requested)
        XCTAssertEqual(host.read { $0.actions }, [kAXPressAction])
        XCTAssertTrue(helper.read { $0.actions.isEmpty })
    }

    func testHelperAXRecordUsesHelperWorkerForClose() async throws {
        let host = CatalogAXAccess(number: nil, elementPID: 201)
        let helper = CatalogAXAccess(number: 8, elementPID: 202)
        let catalog = makeCatalog(host: host, helper: helper)
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil {
            catalog.refresh()
            return catalog.entries(sortMode: .fixed).contains { $0.axWorkerPID == 43 }
        }
        let entry = try XCTUnwrap(catalog.entries(sortMode: .fixed).first { $0.axWorkerPID == 43 })
        let result = await catalog.closeWindow(entry)
        XCTAssertEqual(result, .requested)
        XCTAssertEqual(helper.read { $0.actions }, [kAXPressAction])
        XCTAssertTrue(host.read { $0.actions.isEmpty })
    }

    func testActiveVerifiedHelperRecordsItsFocusedWindowAsRecentUse() async throws {
        let host = CatalogAXAccess(number: nil, elementPID: 201)
        let helper = CatalogAXAccess(number: 8, elementPID: 202)
        helper.update { $0.focused = true }
        let catalog = makeCatalog(host: host, helper: helper, helperIsActive: true)
        defer { catalog.stop() }
        catalog.start()

        try await waitUntil {
            catalog.refresh()
            return self.fixtureEntries(catalog).contains { $0.id == catalog.focusedWindowID }
        }
        let focused = try XCTUnwrap(catalog.focusedWindowID)
        XCTAssertEqual(fixtureEntries(catalog).first?.id, focused)
        XCTAssertEqual(fixtureEntries(catalog).first?.axWorkerPID, 43)
    }

    func testEndedLaunchCheckPublishesExistingVerifiedHelperFocus() async throws {
        let prior = CatalogAXAccess(number: 6, elementPID: 201)
        prior.update { $0.focused = true }
        let host = CatalogAXAccess(number: nil, elementPID: 202)
        let helper = CatalogAXAccess(number: 8, elementPID: 203)
        let release = DispatchSemaphore(value: 0)
        helper.update { $0.focused = true; $0.beforeRead = { _ = release.wait(timeout: .now() + 2) } }
        let center = NotificationCenter()
        var foreground: pid_t = 42
        var helperActivityLoaded = false
        let record = WindowSwitcherWindowRecord(windowNumber: 8, processIdentifier: 44, title: "Helper",
            isOnScreen: true, bounds: CGRect(x: 20, y: 20, width: 800, height: 600))
        let catalog = WindowSwitcherAppCatalog(notificationCenter: center, accessFactory: {
            switch $0 {
            case 42: return prior
            case 43: return host
            default: return helper
            }
        }, allSpacesCatalog: .init(windowRecordProvider: { [record] }), discovery: .init(applications: {
            let previous = WindowSwitcherAppCatalog.Application(processIdentifier: 42, localizedName: "Previous",
                isActive: foreground == 42)
            guard foreground != 42 else { return [previous] }
            if foreground == 44 { helperActivityLoaded = true }
            return [previous, .init(processIdentifier: 43, bundleIdentifier: "fixture.host", bundlePath: "/Fixture.app",
                localizedName: "Host", isActive: foreground == 43),
                .init(processIdentifier: 44, bundleIdentifier: "fixture.host.helper", bundlePath: "/Fixture.app/Helper.app",
                    localizedName: "Helper", isRegular: false, isActive: foreground == 44)]
        }, isAccessibilityTrusted: { true }, isDragging: { false }, foregroundPID: { foreground }))
        defer { release.signal(); helper.update { $0.beforeRead = nil }; catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }
        foreground = 43
        catalog.prepareForInvocation(sortMode: .recentUse)
        try await waitUntil { helper.read { $0.reads } == 1 }
        foreground = 44
        // The activation callback reloads the inventory supplied by the fixture.
        center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current])
        try await waitUntil { helperActivityLoaded }
        release.signal()

        let opening = try await waitForOpening(catalog)
        let helperRow = try XCTUnwrap(opening.entries.first { $0.windowNumber == 8 && $0.axWorkerPID == 44 })
        XCTAssertEqual(fixtureWindowNumbers(in: opening.entries), [8, 6])
        XCTAssertEqual(opening.entries.first?.id, helperRow.id)
        XCTAssertEqual(opening.focusedWindowID, helperRow.id)
    }

    func testFixedAndRecentEntryCachesInvalidateOnPolicyAndSnapshotChanges() async throws {
        let terminal = CatalogAXAccess(number: 10, elementPID: 301)
        let safari = CatalogAXAccess(number: 11, elementPID: 302)
        safari.update { $0.focused = true }
        let offSpace = WindowSwitcherWindowRecord(
            windowNumber: 12,
            processIdentifier: 42,
            title: "  Zeta Window  ",
            isOnScreen: false,
            bounds: CGRect(x: 20, y: 20, width: 800, height: 600),
            hasSpace: true,
            isOnActiveSpace: false
        )
        let catalog = WindowSwitcherAppCatalog(
            notificationCenter: NotificationCenter(),
            accessFactory: { $0 == 42 ? terminal : safari },
            allSpacesCatalog: .init(windowRecordProvider: {
                [visibleRecord(10, owner: 42), visibleRecord(11, owner: 43), offSpace]
            }),
            discovery: .init(
                applications: {
                    [.init(processIdentifier: 42, bundleIdentifier: "bench.terminal",
                           bundlePath: "/Terminal.app", localizedName: "Terminal"),
                     .init(processIdentifier: 43, bundleIdentifier: "bench.safari",
                           bundlePath: "/Safari.app", localizedName: "safari", isActive: true)]
                },
                isAccessibilityTrusted: { true },
                isDragging: { false },
                foregroundPID: { 43 }
            )
        )
        defer { catalog.stop() }
        catalog.start()
        try await waitUntil { catalog.isInvocationReady }

        let fixedFirst = fixtureEntries(catalog, sortMode: .fixed)
        let fixedCached = fixtureEntries(catalog, sortMode: .fixed)
        XCTAssertEqual(fixedFirst, fixedCached)
        XCTAssertEqual(fixedFirst.compactMap(\.windowNumber), [11, 10, 12])

        let recentFirst = fixtureEntries(catalog, sortMode: .recentUse)
        XCTAssertEqual(recentFirst.first?.windowNumber, 11)

        catalog.listingPolicy = WindowSwitcherListingPolicy(
            includesMinimizedWindows: true,
            includesOtherDesktopWindows: false,
            includesFullscreenSpaceWindows: true
        )
        XCTAssertEqual(fixtureEntries(catalog, sortMode: .fixed).compactMap(\.windowNumber), [11, 10])
        XCTAssertEqual(fixtureEntries(catalog, sortMode: .recentUse).compactMap(\.windowNumber), [11, 10])

        terminal.update { $0.number = 15 }
        catalog.invalidate(processIdentifiers: [42], windowRecords: false)
        try await waitUntil {
            self.fixtureEntries(catalog, sortMode: .fixed).compactMap(\.windowNumber) == [11, 15]
        }
        XCTAssertEqual(fixtureEntries(catalog, sortMode: .recentUse).compactMap(\.windowNumber), [11, 15])
    }

    func testMergeAllSpacesEntriesSkipsUnnumberedDuplicatesAndWhitespaceOnlyTitles() {
        let el1 = AXUIElementCreateApplication(401)
        let el2 = AXUIElementCreateApplication(402)
        let el3 = AXUIElementCreateApplication(403)
        let launchDate = Date(timeIntervalSince1970: 1_700_000_000)
        let entries: [WindowSwitcherAppEntry] = [
            WindowSwitcherAppEntry(id: "ax-1", processIdentifier: 42, bundleIdentifier: "fixture",
                appName: "Fixture", windowTitle: "Alpha", icon: nil, windowElement: el1,
                isMinimized: false, windowNumber: 1, applicationLaunchDate: launchDate, shortcutToken: nil,
                bounds: CGRect(x: 10, y: 10, width: 600, height: 400)),
            WindowSwitcherAppEntry(id: "ax-1-dup", processIdentifier: 42, bundleIdentifier: "fixture",
                appName: "Fixture", windowTitle: "Duplicate", icon: nil, windowElement: el2,
                isMinimized: false, windowNumber: 1, applicationLaunchDate: launchDate, shortcutToken: nil,
                bounds: CGRect(x: 10, y: 10, width: 600, height: 400)),
            WindowSwitcherAppEntry(id: "ax-unnumbered", processIdentifier: 42, bundleIdentifier: "fixture",
                appName: "Fixture", windowTitle: "Unnumbered", icon: nil, windowElement: el3,
                isMinimized: false, windowNumber: nil, applicationLaunchDate: launchDate, shortcutToken: nil,
                bounds: CGRect(x: 80, y: 80, width: 500, height: 300)),
        ]
        let records: [WindowSwitcherWindowRecord] = [
            visibleRecord(1, owner: 42),
            WindowSwitcherWindowRecord(windowNumber: 2, processIdentifier: 42, title: "Ambiguous",
                isOnScreen: true, bounds: CGRect(x: 81, y: 80, width: 500, height: 300), hasSpace: true, isOnActiveSpace: true),
            WindowSwitcherWindowRecord(windowNumber: 3, processIdentifier: 42, title: " \t\n\u{00A0} ",
                isOnScreen: true, bounds: CGRect(x: 200, y: 200, width: 500, height: 300), hasSpace: true, isOnActiveSpace: true),
            WindowSwitcherWindowRecord(windowNumber: 4, processIdentifier: 43, title: "Helper OffSpace",
                isOnScreen: false, bounds: CGRect(x: 300, y: 200, width: 500, height: 300), hasSpace: true, isOnActiveSpace: false),
        ]

        let merged = WindowSwitcherAppCatalog.mergeAllSpacesEntries(
            entries,
            records: records,
            knownWindowIDs: [1: "known-1"],
            helperProcessIdentifiers: [43]
        )
        XCTAssertEqual(merged.map(\.id), ["known-1", "ax-unnumbered", "window:cg:42:1700000000.0:4"])
        XCTAssertEqual(merged.last?.windowOwnerPID, 43)
        XCTAssertEqual(merged.last?.isOnOtherDesktop, true)
    }

    func testMatchingFallbackWindowIDRejectsGhostAliasAndDisambiguatesByTitle() {
        let el1 = AXUIElementCreateApplication(501)
        let el2 = AXUIElementCreateApplication(502)
        let bounds = CGRect(x: 20, y: 20, width: 800, height: 600)
        let numberedTarget = catalogRow("target", owner: 42, number: 7)
        let ghostRecord = WindowSwitcherWindowRecord(windowNumber: 7, processIdentifier: 42, title: "",
            isOnScreen: false, bounds: bounds, hasSpace: false, isOnActiveSpace: false)
        let ghostSnap = WindowSwitcherWindowSnapshot(id: "ghost", element: el1, title: "  \n ", minimized: false,
            bounds: bounds, windowNumber: 7)
        let realSnap = WindowSwitcherWindowSnapshot(id: "real", element: el2, title: "Real", minimized: false,
            bounds: bounds, windowNumber: 7)

        XCTAssertNil(WindowSwitcherAppCatalog.matchingFallbackWindowID(
            numberedTarget, windows: [ghostSnap, realSnap], records: [ghostRecord]
        ))
        XCTAssertEqual(WindowSwitcherAppCatalog.matchingFallbackWindowID(
            numberedTarget, windows: [realSnap, ghostSnap], records: [ghostRecord]
        ), "real")

        let unnumberedTarget = WindowSwitcherAppEntry(id: "unnumbered", processIdentifier: 42,
            bundleIdentifier: "fixture.42", appName: "Fixture", windowTitle: "Real", icon: nil,
            windowElement: nil, isMinimized: false, windowNumber: nil, shortcutToken: nil, bounds: bounds)
        XCTAssertEqual(WindowSwitcherAppCatalog.matchingFallbackWindowID(
            unnumberedTarget, windows: [ghostSnap, realSnap]
        ), "real")
    }
}

private func visibleRecord(_ number: CGWindowID, owner: pid_t, titleIsAvailable: Bool = true) -> WindowSwitcherWindowRecord {
    .init(windowNumber: number, processIdentifier: owner, title: titleIsAvailable ? "Fixture" : "",
          isOnScreen: true, bounds: CGRect(x: 20, y: 20, width: 800, height: 600),
          hasSpace: true, titleIsAvailable: titleIsAvailable, isOnActiveSpace: true)
}
