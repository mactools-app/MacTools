import AppKit
import CoreGraphics
import MacToolsPluginKit
import XCTest
@testable import MacTools
@testable import WindowLayoutsPlugin

final class WindowFrameWriteTransactionTests: XCTestCase {
    private enum TestError: Error {
        case rejectedPosition
    }

    func testRollsBackSizeAndPositionWhenFinalPositionWriteFails() {
        let original = CGRect(x: 10, y: 20, width: 300, height: 200)
        let target = CGRect(x: 100, y: 120, width: 800, height: 600)
        var position = original.origin
        var size = original.size
        var rejectsTargetPosition = true

        XCTAssertThrowsError(try WindowFrameWriteTransaction.apply(
            originalFrame: original,
            targetFrame: target,
            setPosition: { value in
                if value == target.origin && rejectsTargetPosition {
                    rejectsTargetPosition = false
                    throw TestError.rejectedPosition
                }
                position = value
            },
            setSize: {
                size = $0
                return .success
            }
        ))

        XCTAssertEqual(position, original.origin)
        XCTAssertEqual(size, original.size)
    }

    func testReappliesSizeAfterPositionBeforeFinishingAtTargetPosition() throws {
        let original = CGRect(x: 10, y: 20, width: 300, height: 200)
        let target = CGRect(x: 100, y: 120, width: 800, height: 600)
        var writes: [String] = []

        try WindowFrameWriteTransaction.apply(
            originalFrame: original,
            targetFrame: target,
            setPosition: { _ in writes.append("position") },
            setSize: { _ in
                writes.append("size")
                return .success
            }
        )

        XCTAssertEqual(writes, ["size", "position", "size", "position"])
    }

    func testExpandingWindowCanAcceptSizeAfterMovingToTargetOrigin() throws {
        let original = CGRect(x: 10, y: 20, width: 300, height: 200)
        let target = CGRect(x: 100, y: 120, width: 800, height: 600)
        var observed = original
        var writes: [String] = []

        try WindowFrameWriteTransaction.apply(
            originalFrame: original,
            targetFrame: target,
            setPosition: {
                writes.append("position")
                observed.origin = $0
            },
            setSize: {
                writes.append("size")
                if observed.origin == target.origin {
                    observed.size = $0
                }
                return .success
            },
            readFrame: { observed }
        )

        XCTAssertEqual(observed, target)
        XCTAssertEqual(writes, ["size", "position", "size", "position"])
    }

    func testUnsupportedSizeKeepsTheAppliedFrameAcrossRepeatedWrites() throws {
        let target = CGRect(x: 1284, y: 39, width: 1268, height: 506)
        for size in [CGSize(width: 995, height: 321), CGSize(width: 1559, height: 937)] {
            var observed = CGRect(origin: .zero, size: size)
            let result = try WindowFrameWriteTransaction.apply(
                originalFrame: observed,
                targetFrame: target,
                setPosition: { observed.origin = $0 },
                setSize: { size in
                    if observed.origin != target.origin {
                        observed.size = CGSize(width: 1271, height: 497)
                        return .unsupported(observed: observed.size)
                    }
                    observed.size = size == target.size ? CGSize(width: 1271, height: 525) : size
                    return .success
                },
                readFrame: { observed }
            )
            XCTAssertEqual(result, .resizedDespiteUnsupported(CGSize(width: 1271, height: 525)))
            XCTAssertEqual(observed.size, CGSize(width: 1271, height: 525))
        }
    }

    func testUnsupportedExpansionAtDisplayEdgeCanMoveBeforeResizing() throws {
        let target = CGRect(x: 0, y: 24, width: 1440, height: 876)
        var observed = CGRect(x: 720, y: 24, width: 720, height: 876)
        try WindowFrameWriteTransaction.apply(
            originalFrame: observed,
            targetFrame: target,
            setPosition: { observed.origin = $0 },
            setSize: { size in
                observed.size.width = min(size.width, target.maxX - observed.minX)
                return .unsupported(observed: observed.size)
            },
            readFrame: { observed }
        )
        XCTAssertEqual(observed, target)
    }

    func testUnsupportedResizeWithoutEffectLeavesWindowAlone() {
        let original = CGRect(x: 10, y: 20, width: 300, height: 200)
        let target = CGRect(x: 100, y: 120, width: 800, height: 600)

        XCTAssertThrowsError(try WindowFrameWriteTransaction.apply(
            originalFrame: original,
            targetFrame: target,
            setPosition: { _ in XCTFail("A rejected resize should leave the position alone") },
            setSize: { _ in .unsupported(observed: original.size) },
            readFrame: { original }
        )) { error in
            XCTAssertEqual(error as? WindowLayoutError, .windowCannotResize)
        }
    }

    func testRetriesMoveOnlyPositionWhenFirstWriteHasNotSettled() throws {
        let original = CGPoint(x: 10, y: 20)
        let target = CGPoint(x: 700, y: 20)
        var observed = original
        var writeCount = 0

        try WindowFrameWriteTransaction.applyPosition(
            originalPosition: original,
            targetPosition: target,
            setPosition: {
                writeCount += 1
                if writeCount > 1 {
                    observed = $0
                }
            },
            readPosition: { observed }
        )

        XCTAssertEqual(observed, target)
        XCTAssertEqual(writeCount, 2)
    }
}

@MainActor
final class WindowCenteredGuideControllerTests: XCTestCase {
    private final class SpyEnvironment: WindowCenteredGuideEnvironment {
        var isTrusted = true
        var stubCandidate: WindowCenteredGuideCandidate?
        var stubScreens: [WindowScreen] = []
        var stubUsableFrame: CGRect = .zero
        var onSnapshot: (() async throws -> WindowCenteredGuideSnapshot)?
        var onTrackingSnapshot: (() async throws -> WindowCenteredGuideSnapshot)?
        var onShow: ((WindowSnapResult) -> Void)?
        private(set) var candidateLookups: [CGPoint] = []
        private(set) var shownResults: [WindowSnapResult] = []

        func candidate(at pointer: CGPoint) -> WindowCenteredGuideCandidate? {
            candidateLookups.append(pointer)
            return stubCandidate
        }

        func resolve(_ candidate: WindowCenteredGuideCandidate) async throws -> AccessibilityWindowHandle {
            if stubCandidate != nil {
                return AccessibilityWindowHandle(
                    identity: WindowIdentity(processIdentifier: candidate.processIdentifier, token: "window:\(candidate.windowNumber)"),
                    windowNumber: UInt32(exactly: candidate.windowNumber),
                    canMove: true,
                    canResize: true
                )
            }
            throw WindowLayoutError.windowUnavailable
        }

        func snapshot(_ window: AccessibilityWindowHandle) async throws -> WindowCenteredGuideSnapshot {
            if let onSnapshot { return try await onSnapshot() }
            throw WindowLayoutError.windowUnavailable
        }

        func trackingSnapshot(_ window: AccessibilityWindowHandle) async throws -> WindowCenteredGuideSnapshot {
            if let onTrackingSnapshot { return try await onTrackingSnapshot() }
            return try await snapshot(window)
        }

        func screens() -> [WindowScreen] { stubScreens }
        func usableFrame(for screen: WindowScreen) -> CGRect { stubUsableFrame }
        func show(_ result: WindowSnapResult, on screen: WindowScreen) {
            shownResults.append(result)
            onShow?(result)
        }
        func hide() {}
        func snap(_ window: AccessibilityWindowHandle, expected: CGRect, target: CGRect, usableFrame: CGRect) async throws {}
    }

    func testAnchorsPolicyToPreAwaitPointerWhenPointerAdvancesDuringInitialSnapshot() async {
        let environment = SpyEnvironment()
        let screenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        environment.stubScreens = [WindowScreen(id: "main", frame: screenFrame, visibleFrame: screenFrame)]
        environment.stubUsableFrame = screenFrame
        // Lagging window-server frame when the >2pt drag event triggers candidate lookup.
        environment.stubCandidate = WindowCenteredGuideCandidate(
            processIdentifier: 42,
            windowNumber: 7,
            frame: CGRect(x: 100, y: 200, width: 400, height: 300)
        )
        let firstSnapshotEntered = expectation(description: "first fresh snapshot entered")
        let guideShown = expectation(description: "guide shown")
        var snapshotContinuation: CheckedContinuation<WindowCenteredGuideSnapshot, Error>?
        var didFulfillGuide = false
        let controller = WindowCenteredGuideController(environment: environment, cadence: .milliseconds(5))
        environment.onSnapshot = {
            try await withCheckedThrowingContinuation { continuation in
                snapshotContinuation = continuation
                firstSnapshotEntered.fulfill()
            }
        }
        environment.onTrackingSnapshot = {
            WindowCenteredGuideSnapshot(frame: CGRect(x: 160, y: 200, width: 400, height: 300))
        }
        environment.onShow = { _ in
            if !didFulfillGuide {
                didFulfillGuide = true
                guideShown.fulfill()
            }
        }
        controller.configure(enabled: true, respectsStageManager: true)
        defer {
            snapshotContinuation?.resume(throwing: CancellationError())
            controller.cancel()
        }

        controller.handle(.init(type: .leftMouseDown, location: CGPoint(x: 100, y: 100), flags: []))
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 120, y: 100), flags: []))
        await fulfillment(of: [firstSnapshotEntered], timeout: 2)

        // Advance pointer 20pt while initial IPC is in flight, then return the frame sampled at (120, 100).
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 140, y: 100), flags: []))
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 160, y: 100), flags: []))
        snapshotContinuation?.resume(returning: WindowCenteredGuideSnapshot(
            frame: CGRect(x: 120, y: 200, width: 400, height: 300)
        ))
        snapshotContinuation = nil

        await fulfillment(of: [guideShown], timeout: 2)
        XCTAssertFalse(environment.shownResults.isEmpty)
    }

    func testReanchorsOnceWhenInitialSnapshotStallsUntilPointerAdvances() async {
        let environment = SpyEnvironment()
        let screenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        environment.stubScreens = [WindowScreen(id: "main", frame: screenFrame, visibleFrame: screenFrame)]
        environment.stubUsableFrame = screenFrame
        environment.stubCandidate = WindowCenteredGuideCandidate(
            processIdentifier: 42,
            windowNumber: 7,
            frame: CGRect(x: 100, y: 200, width: 400, height: 300)
        )
        let firstSnapshotEntered = expectation(description: "first snapshot entered")
        let firstTrackingReturned = expectation(description: "first tracking snapshot returned")
        let guideShown = expectation(description: "guide shown")
        var snapshotContinuation: CheckedContinuation<WindowCenteredGuideSnapshot, Error>?
        var trackingCount = 0
        var didFulfillGuide = false
        let controller = WindowCenteredGuideController(environment: environment, cadence: .milliseconds(5))
        environment.onSnapshot = {
            try await withCheckedThrowingContinuation { continuation in
                snapshotContinuation = continuation
                firstSnapshotEntered.fulfill()
            }
        }
        environment.onTrackingSnapshot = {
            trackingCount += 1
            if trackingCount == 1 {
                firstTrackingReturned.fulfill()
                return WindowCenteredGuideSnapshot(frame: CGRect(x: 160, y: 200, width: 400, height: 300))
            }
            return WindowCenteredGuideSnapshot(frame: CGRect(x: 180, y: 200, width: 400, height: 300))
        }
        environment.onShow = { _ in
            if !didFulfillGuide {
                didFulfillGuide = true
                guideShown.fulfill()
            }
        }
        controller.configure(enabled: true, respectsStageManager: true)
        defer {
            snapshotContinuation?.resume(throwing: CancellationError())
            controller.cancel()
        }

        controller.handle(.init(type: .leftMouseDown, location: CGPoint(x: 100, y: 100), flags: []))
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 120, y: 100), flags: []))
        await fulfillment(of: [firstSnapshotEntered], timeout: 2)

        // Target app stalls until pointer reaches (140, 100), skewing the initial pre-await anchor by 20pt.
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 140, y: 100), flags: []))
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 160, y: 100), flags: []))
        snapshotContinuation?.resume(returning: WindowCenteredGuideSnapshot(
            frame: CGRect(x: 140, y: 200, width: 400, height: 300)
        ))
        snapshotContinuation = nil

        await fulfillment(of: [firstTrackingReturned], timeout: 2)
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 180, y: 100), flags: []))

        await fulfillment(of: [guideShown], timeout: 2)
        XCTAssertFalse(environment.shownResults.isEmpty)
    }

    func testCandidateLookupStartsOnlyAfterDragExceedsTwoPoints() {
        let environment = SpyEnvironment()
        let controller = WindowCenteredGuideController(environment: environment)
        controller.configure(enabled: true, respectsStageManager: true)

        let press = CGPoint(x: 100, y: 100)
        controller.handle(.init(type: .leftMouseDown, location: press, flags: []))
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 102, y: 100), flags: []))
        XCTAssertTrue(environment.candidateLookups.isEmpty)

        controller.handle(.init(type: .leftMouseUp, location: CGPoint(x: 102, y: 100), flags: []))
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 120, y: 120), flags: []))
        XCTAssertTrue(environment.candidateLookups.isEmpty)

        controller.handle(.init(type: .leftMouseDown, location: press, flags: []))
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 120, y: 100), flags: []))
        controller.handle(.init(type: .leftMouseDragged, location: CGPoint(x: 130, y: 100), flags: []))
        XCTAssertEqual(environment.candidateLookups, [CGPoint(x: 120, y: 100)])
    }
}
