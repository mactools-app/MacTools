import CoreGraphics
import XCTest
@testable import WindowLayoutsPlugin

@MainActor
final class WindowLayoutServiceTests: XCTestCase {
    func testPlacementWritesCalculatedFrameAndRestoreTogglesPreviousFrame() async throws {
        let window = makeWindow()
        let originalFrame = CGRect(x: 100, y: 100, width: 600, height: 400)
        let frameAdapter = MockWindowFrameAdapter(window: window, frame: originalFrame)
        let history = InMemoryWindowFrameHistory()
        let service = makeService(
            window: window,
            frameAdapter: frameAdapter,
            history: history
        )

        assertSuccess(await service.execute(.leftHalf, options: options(gap: 10)))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 10, y: 34, width: 705, height: 856)
        )

        assertSuccess(await service.execute(.restorePreviousFrame, options: options(gap: 10)))
        XCTAssertEqual(frameAdapter.frames[window.identity], originalFrame)

        assertSuccess(await service.execute(.restorePreviousFrame, options: options(gap: 10)))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 10, y: 34, width: 705, height: 856)
        )
    }

    func testMoveToDisplayUsesCurrentVisibleFramesAndClampsDestination() async {
        let window = makeWindow()
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 720, y: 462, width: 720, height: 438)
        )
        let screens = [
            WindowScreen(
                id: "main",
                frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: 0, y: 24, width: 1440, height: 876)
            ),
            WindowScreen(
                id: "right",
                frame: CGRect(x: 1440, y: -300, width: 2560, height: 1440),
                visibleFrame: CGRect(x: 1440, y: -276, width: 2560, height: 1416)
            )
        ]
        let service = makeService(
            window: window,
            frameAdapter: frameAdapter,
            screens: screens
        )

        assertSuccess(await service.execute(.moveToNextDisplay, options: options()))

        let moved = frameAdapter.frames[window.identity]
        XCTAssertEqual(moved?.minX, 2720)
        XCTAssertEqual(moved?.maxX, 4000)
        XCTAssertEqual(moved?.minY, 432)
        XCTAssertEqual(moved?.maxY, 1140)
    }

    func testNonResizableWindowCanCenterButCannotTile() async {
        let window = makeWindow(canResize: false)
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 100, y: 100, width: 600, height: 400)
        )
        let service = makeService(window: window, frameAdapter: frameAdapter)

        let centerError = await service.validationError(for: .center, options: options())
        let maximizeError = await service.validationError(for: .maximize, options: options())
        XCTAssertNil(centerError)
        XCTAssertEqual(maximizeError, .windowCannotResize)
    }

    func testSingleDisplayMoveReturnsSpecificError() async {
        let window = makeWindow()
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 100, y: 100, width: 600, height: 400)
        )
        let service = makeService(window: window, frameAdapter: frameAdapter)

        let error = await service.validationError(
            for: .moveToNextDisplay,
            options: options()
        )
        XCTAssertEqual(error, .noOtherDisplay)
    }

    func testRestoreClampsFrameFromDisconnectedDisplayIntoCurrentVisibleFrame() async {
        let window = makeWindow()
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 100, y: 100, width: 600, height: 400)
        )
        let history = InMemoryWindowFrameHistory()
        history.record(
            CGRect(x: -3000, y: -1000, width: 1800, height: 1200),
            for: window
        )
        let service = makeService(
            window: window,
            frameAdapter: frameAdapter,
            history: history
        )

        assertSuccess(await service.execute(.restorePreviousFrame, options: options()))

        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: -360, y: 24, width: 1800, height: 1200)
        )
    }

    func testHalfCyclingAdvancesThroughSizesAndWrapsOnCurrentDisplay() async {
        let window = makeWindow()
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 0, y: 24, width: 720, height: 876)
        )
        let service = makeService(
            window: window,
            frameAdapter: frameAdapter,
            screens: [
                WindowScreen(
                    id: "main",
                    frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                    visibleFrame: CGRect(x: 0, y: 24, width: 1440, height: 876)
                ),
                WindowScreen(
                    id: "right",
                    frame: CGRect(x: 1440, y: 0, width: 1440, height: 900),
                    visibleFrame: CGRect(x: 1440, y: 24, width: 1440, height: 876)
                ),
            ]
        )
        let cycling = WindowLayoutExecutionOptions(
            gap: 0,
            cyclesHalves: true,
            respectsStageManager: false
        )

        assertSuccess(await service.execute(.leftHalf, options: cycling))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 0, y: 24, width: 960, height: 876)
        )
        assertSuccess(await service.execute(.leftHalf, options: cycling))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 0, y: 24, width: 480, height: 876)
        )
        assertSuccess(await service.execute(.leftHalf, options: cycling))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 0, y: 24, width: 720, height: 876)
        )
    }

    func testCancelledQueuedExecutionNeverWritesAfterGateBecomesAvailable() async {
        let window = makeFullScreenWindow()
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 100, y: 100, width: 600, height: 400)
        )
        let fullScreenWriter = BlockingFullScreenWriter()
        let service = makeService(
            window: window,
            frameAdapter: frameAdapter,
            fullScreenWriter: fullScreenWriter
        )

        let active = Task { @MainActor in
            await service.execute(.toggleFullScreen, options: options())
        }
        while !fullScreenWriter.isBlocked { await Task.yield() }

        let queued = Task { @MainActor in
            await service.execute(.leftHalf, options: options())
        }
        for _ in 0 ..< 10 { await Task.yield() }
        queued.cancel()

        assertFailure(await queued.value, equals: .executionCancelled)
        XCTAssertTrue(frameAdapter.writtenFrames.isEmpty)

        fullScreenWriter.resume()
        assertSuccess(await active.value)
        XCTAssertTrue(frameAdapter.writtenFrames.isEmpty)
    }

    func testQueuedExecutionRejectsFocusDriftInsteadOfUsingNewFrontmostWindow() async {
        let originalWindow = makeFullScreenWindow(token: "original")
        let replacementWindow = makeWindow(token: "replacement")
        let resolver = MutableFocusedWindowResolver(window: originalWindow)
        let frameAdapter = MockWindowFrameAdapter(
            window: replacementWindow,
            frame: CGRect(x: 100, y: 100, width: 600, height: 400)
        )
        let fullScreenWriter = BlockingFullScreenWriter()
        let service = makeService(
            window: originalWindow,
            frameAdapter: frameAdapter,
            fullScreenWriter: fullScreenWriter,
            focusedWindowResolver: resolver
        )

        let active = Task { @MainActor in
            await service.execute(.toggleFullScreen, options: options())
        }
        while !fullScreenWriter.isBlocked { await Task.yield() }

        let queued = Task { @MainActor in
            await service.execute(.leftHalf, options: options())
        }
        while resolver.resolveCount < 4 { await Task.yield() }
        resolver.window = replacementWindow
        fullScreenWriter.resume()

        assertSuccess(await active.value)
        assertFailure(await queued.value, equals: .windowUnavailable)
        XCTAssertTrue(frameAdapter.writtenFrames.isEmpty)
    }

    func testGridRoundedTileKeepsItsOuterGapAndRestoresTheOriginalFrame() async {
        let window = makeWindow()
        let original = CGRect(x: 100, y: 100, width: 900, height: 700)
        let adapter = MockWindowFrameAdapter(window: window, frame: original)
        let service = makeService(window: window, frameAdapter: adapter, waitForFrameSettlement: { _ in
            XCTFail("A confirmed tile should settle without a delay")
        })
        adapter.acceptedSize = CGSize(width: 712, height: 852)
        adapter.reportsUnsupportedResize = true

        assertSuccess(await service.execute(.rightHalf, options: options(gap: 8)))
        XCTAssertEqual(adapter.frames[window.identity], CGRect(x: 720, y: 32, width: 712, height: 852))
        adapter.acceptedSize = nil
        adapter.reportsUnsupportedResize = false
        assertSuccess(await service.execute(.restorePreviousFrame, options: options()))
        XCTAssertEqual(adapter.frames[window.identity], original)
    }

    func testSwitchingSidesKeepsTheExistingGridHeightWithoutWaiting() async {
        let window = makeWindow()
        let left = CGRect(x: 2, y: 26, width: 719, height: 845)
        let adapter = MockWindowFrameAdapter(window: window, frame: left)
        adapter.acceptedSize = left.size
        let service = makeService(window: window, frameAdapter: adapter, waitForFrameSettlement: { _ in
            XCTFail("The move already succeeded at the accepted size")
        })

        assertSuccess(await service.execute(.rightHalf, options: options(gap: 2)))
        XCTAssertEqual(adapter.frames[window.identity], CGRect(x: 721, y: 26, width: 719, height: 845))
        assertSuccess(await service.execute(.leftHalf, options: options(gap: 2)))
        XCTAssertEqual(adapter.frames[window.identity], left)
        assertSuccess(await service.execute(.leftHalf, options: options(gap: 0)))
        XCTAssertEqual(adapter.frames[window.identity], CGRect(x: 0, y: 24, width: 719, height: 845))
    }

    func testSwitchingRoundedHalvesAfterRestoreOnlyNeedsOneRecheck() async {
        let window = makeWindow()
        let adapter = MockWindowFrameAdapter(window: window, frame: CGRect(x: 100, y: 100, width: 900, height: 700))
        var rechecks = 0
        let service = makeService(window: window, frameAdapter: adapter, waitForFrameSettlement: { _ in
            rechecks += 1
        })
        adapter.reportsUnsupportedResize = true
        adapter.acceptedSize = CGSize(width: 1423, height: 447)
        assertSuccess(await service.execute(.topHalf, options: options(gap: 8)))
        adapter.acceptedSize = CGSize(width: 712, height: 852)
        assertSuccess(await service.execute(.leftHalf, options: options(gap: 8)))
        adapter.acceptedSize = nil
        adapter.reportsUnsupportedResize = false
        assertSuccess(await service.execute(.restorePreviousFrame, options: options()))
        adapter.acceptedSize = CGSize(width: 1423, height: 447)
        assertSuccess(await service.execute(.bottomHalf, options: options(gap: 8)))
        XCTAssertEqual(adapter.frames[window.identity], CGRect(x: 8, y: 445, width: 1423, height: 447))
        XCTAssertEqual(rechecks, 1)
        adapter.acceptedSize = CGSize(width: 1423, height: 842)
        assertSuccess(await service.execute(.maximize, options: options(gap: 8)))
        XCTAssertEqual(adapter.frames[window.identity], CGRect(x: 8, y: 32, width: 1423, height: 842))
    }

    func testChangingGapUsesTheCurrentGridSizeAndKeepsTheWindowReachable() async {
        let window = makeWindow()
        let adapter = MockWindowFrameAdapter(window: window, frame: CGRect(x: 100, y: 100, width: 900, height: 700))
        let service = makeService(window: window, frameAdapter: adapter)
        adapter.acceptedSize = CGSize(width: 707, height: 872)
        assertSuccess(await service.execute(.leftHalf, options: options(gap: 8)))
        assertSuccess(await service.execute(.rightHalf, options: options(gap: 12)))
        XCTAssertEqual(adapter.frames[window.identity], CGRect(x: 721, y: 28, width: 707, height: 872))
    }

    func testMatchingHeightDoesNotHideAWidthConstraintOrPreventTheNextResize() async {
        let window = makeWindow()
        let adapter = MockWindowFrameAdapter(window: window, frame: CGRect(x: 100, y: 100, width: 900, height: 700))
        let service = makeService(window: window, frameAdapter: adapter)
        adapter.acceptedSize = CGSize(width: 1424, height: 852)
        adapter.reportsUnsupportedResize = true
        assertSuccess(await service.execute(.maximize, options: options(gap: 8)))
        adapter.reportsUnsupportedResize = false
        adapter.acceptedSize = CGSize(width: 1000, height: 852)
        assertFailure(await service.execute(.rightHalf, options: options(gap: 8)), equals: .windowSizeConstrained)
        adapter.acceptedSize = nil
        assertSuccess(await service.execute(.rightHalf, options: options(gap: 8)))
        XCTAssertEqual(adapter.frames[window.identity], CGRect(x: 724, y: 32, width: 708, height: 860))
    }

    func testOrdinaryMinimumWidthGetsARetryBeforeReportingAConstraint() async {
        let window = makeWindow()
        let adapter = MockWindowFrameAdapter(window: window, frame: CGRect(x: 100, y: 100, width: 900, height: 700))
        // Even a small minimum can push the right tile over the left tile.
        let minimum = CGSize(width: 718, height: 860)
        adapter.acceptedSize = minimum
        let service = makeService(window: window, frameAdapter: adapter, waitForFrameSettlement: { _ in
            adapter.acceptedSize = nil
        })
        assertSuccess(await service.execute(.rightHalf, options: options(gap: 8)))
        XCTAssertEqual(adapter.frames[window.identity], CGRect(x: 724, y: 32, width: 708, height: 860))

        adapter.frames[window.identity] = CGRect(x: 100, y: 100, width: 900, height: 700)
        adapter.acceptedSize = minimum
        let constrained = makeService(window: window, frameAdapter: adapter)
        assertFailure(await constrained.execute(.rightHalf, options: options(gap: 8)), equals: .windowSizeConstrained)
    }

    func testBottomHalfRetriesPositionWhenTheMoveWasClampedBeforeResizing() async {
        let window = makeWindow()
        let original = CGRect(x: 100, y: 100, width: 900, height: 700)
        let adapter = MockWindowFrameAdapter(window: window, frame: original, ignoredWrites: 1)
        let service = makeService(window: window, frameAdapter: adapter, waitForFrameSettlement: { _ in
            adapter.frames[window.identity] = CGRect(x: 0, y: 200, width: 1440, height: 438)
        })

        assertSuccess(await service.execute(.bottomHalf, options: options()))
        XCTAssertEqual(adapter.frames[window.identity], CGRect(x: 0, y: 462, width: 1440, height: 438))
    }

    func testPlacementReportsWhenApplicationPermanentlyConstrainsSize() async {
        let window = makeWindow()
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 100, y: 100, width: 900, height: 700),
            appliesWrites: false
        )
        let service = makeService(window: window, frameAdapter: frameAdapter)

        assertFailure(
            await service.execute(.topRightQuarter, options: options()),
            equals: .windowSizeConstrained
        )
        XCTAssertEqual(frameAdapter.writtenFrames.count, 2)
    }

    func testToggleFullScreenUsesSettableAXFullScreenAttribute() async {
        let window = AccessibilityWindowHandle(
            identity: WindowIdentity(processIdentifier: 42, token: "fullscreen"),
            canMove: false,
            canResize: false,
            canToggleFullScreen: true,
            isFullScreen: false
        )
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 100, y: 100, width: 600, height: 400)
        )
        let fullScreenWriter = MockFullScreenWriter()
        let service = makeService(
            window: window,
            frameAdapter: frameAdapter,
            fullScreenWriter: fullScreenWriter
        )

        assertSuccess(await service.execute(.toggleFullScreen, options: options()))
        XCTAssertEqual(fullScreenWriter.values, [true])
    }

    func testPlacementRejectsFocusChangeImmediatelyBeforeFrameWrite() async {
        let originalWindow = makeWindow()
        let replacementWindow = makeWindow(token: "replacement")
        let frameAdapter = MockWindowFrameAdapter(
            window: originalWindow,
            frame: CGRect(x: 100, y: 100, width: 600, height: 400)
        )
        let service = makeService(
            window: originalWindow,
            frameAdapter: frameAdapter,
            focusedWindowResolver: MockFocusedWindowResolver(
                windows: [originalWindow, replacementWindow]
            )
        )

        assertFailure(
            await service.execute(.leftHalf, options: options()),
            equals: .windowUnavailable
        )
        XCTAssertEqual(
            frameAdapter.frames[originalWindow.identity],
            CGRect(x: 100, y: 100, width: 600, height: 400)
        )
    }

    func testIncrementalResizeExecutesAndUpdatesFrameSequentially() async {
        let window = makeWindow()
        let initialFrame = CGRect(x: 300, y: 200, width: 400, height: 300)
        let frameAdapter = MockWindowFrameAdapter(window: window, frame: initialFrame)
        let history = InMemoryWindowFrameHistory()
        let service = makeService(window: window, frameAdapter: frameAdapter, history: history)

        assertSuccess(await service.execute(.increaseWidth, options: options()))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 275, y: 200, width: 450, height: 300)
        )

        assertSuccess(await service.execute(.increaseHeight, options: options()))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 275, y: 175, width: 450, height: 350)
        )

        assertSuccess(await service.execute(.decreaseWidth, options: options()))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 300, y: 175, width: 400, height: 350)
        )

        assertSuccess(await service.execute(.decreaseHeight, options: options()))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 300, y: 200, width: 400, height: 300)
        )
    }

    func testIncrementalResizeReportsAtLimitFailure() async {
        let window = makeWindow()
        let fullWidthFrame = CGRect(x: 0, y: 24, width: 1440, height: 400)
        let frameAdapter = MockWindowFrameAdapter(window: window, frame: fullWidthFrame)
        let service = makeService(window: window, frameAdapter: frameAdapter)

        let validationError = await service.validationError(for: .increaseWidth, options: options())
        XCTAssertEqual(validationError, .windowCannotResizeFurther)

        assertFailure(
            await service.execute(.increaseWidth, options: options()),
            equals: .windowCannotResizeFurther
        )
        XCTAssertEqual(frameAdapter.frames[window.identity], fullWidthFrame)

        frameAdapter.frames[window.identity] = CGRect(x: 200, y: 200, width: 100, height: 400)
        let shrinkValidationError = await service.validationError(for: .decreaseWidth, options: options())
        XCTAssertEqual(shrinkValidationError, .windowCannotResizeFurther)

        assertFailure(
            await service.execute(.decreaseWidth, options: options()),
            equals: .windowCannotResizeFurther
        )
    }

    func testIgnoredIncrementalResizeRestoresPositionAcrossActions() async {
        let scenarios: [(WindowLayoutOperation, CGRect, SizeClamp)] = [
            (.increaseWidth, CGRect(x: 300, y: 200, width: 400, height: 300), SizeClamp(maxWidth: 400)),
            (.increaseHeight, CGRect(x: 300, y: 200, width: 400, height: 300), SizeClamp(maxHeight: 300)),
            (.decreaseWidth, CGRect(x: 320, y: 260, width: 150, height: 180), SizeClamp(minWidth: 150)),
            (.decreaseHeight, CGRect(x: 320, y: 260, width: 150, height: 180), SizeClamp(minHeight: 180)),
        ]

        for (operation, frame, clamp) in scenarios {
            let window = makeWindow(token: operation.rawValue)
            let frameAdapter = MockWindowFrameAdapter(
                window: window,
                frame: frame,
                sizeClamp: clamp
            )
            let service = makeService(window: window, frameAdapter: frameAdapter)

            assertFailure(
                await service.execute(operation, options: options()),
                equals: .windowSizeConstrained
            )
            assertFailure(
                await service.execute(operation, options: options()),
                equals: .windowSizeConstrained
            )

            XCTAssertEqual(frameAdapter.frames[window.identity], frame)
            XCTAssertEqual(frameAdapter.writtenResizes.filter { !$0 }.count, 2)
            XCTAssertEqual(frameAdapter.writtenResizes.last, false)
        }
    }

    func testIgnoredIncrementalResizePreservesExistingUndoHistory() async {
        let window = makeWindow()
        let original = CGRect(x: 300, y: 200, width: 400, height: 300)
        let seededUndo = CGRect(x: 20, y: 40, width: 500, height: 320)
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: original,
            sizeClamp: SizeClamp(maxWidth: original.width, maxHeight: original.height)
        )
        let history = InMemoryWindowFrameHistory()
        history.record(seededUndo, for: window)
        let service = makeService(window: window, frameAdapter: frameAdapter, history: history)

        assertFailure(
            await service.execute(.increaseWidth, options: options()),
            equals: .windowSizeConstrained
        )
        assertFailure(
            await service.execute(.increaseWidth, options: options()),
            equals: .windowSizeConstrained
        )

        XCTAssertEqual(frameAdapter.frames[window.identity], original)
        XCTAssertEqual(history.previousFrame(for: window), seededUndo)
    }

    func testIncrementalResizeAnchorsRightAndBottomEdges() async {
        let window = makeWindow()
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 1040, y: 600, width: 400, height: 300)
        )
        let service = makeService(window: window, frameAdapter: frameAdapter)

        assertSuccess(await service.execute(.increaseWidth, options: options()))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 990, y: 600, width: 450, height: 300)
        )

        assertSuccess(await service.execute(.increaseHeight, options: options()))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 990, y: 550, width: 450, height: 350)
        )
        XCTAssertFalse(frameAdapter.writtenResizes.contains(false))
    }

    func testDeferredIncrementalResizeSettlesBeforeRecovery() async {
        let window = makeWindow()
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: CGRect(x: 300, y: 200, width: 400, height: 300),
            defersWritesUntilSettlement: true
        )
        let service = makeService(
            window: window,
            frameAdapter: frameAdapter,
            waitForFrameSettlement: { _ in
                frameAdapter.settlePendingWrite()
            }
        )

        assertSuccess(await service.execute(.increaseWidth, options: options()))
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 275, y: 200, width: 450, height: 300)
        )
        XCTAssertEqual(frameAdapter.writtenResizes, [true])
    }

    func testRestoreAfterFocusChangesDuringResizeVerification() async {
        let window = makeWindow()
        let other = makeWindow(token: "other")
        let original = CGRect(x: 300, y: 200, width: 400, height: 300)
        let adapter = MockWindowFrameAdapter(window: window, frame: original)
        adapter.acceptedSize = CGSize(width: 447, height: 300)
        adapter.reportsUnsupportedResize = true
        let resolver = MutableFocusedWindowResolver(window: window)
        let service = makeService(
            window: window,
            frameAdapter: adapter,
            focusedWindowResolver: resolver,
            waitForFrameSettlement: { _ in resolver.window = other }
        )

        assertFailure(await service.execute(.increaseWidth, options: options()), equals: .windowUnavailable)
        XCTAssertEqual(adapter.frames[window.identity]?.width, 447)
        XCTAssertNil(adapter.frames[other.identity])

        resolver.window = window
        adapter.acceptedSize = nil
        adapter.reportsUnsupportedResize = false
        assertSuccess(await service.execute(.restorePreviousFrame, options: options()))
        XCTAssertEqual(adapter.frames[window.identity], original)
    }

    func testPartiallyAcceptedIncrementalResizeKeepsMovement() async {
        let window = makeWindow()
        let original = CGRect(x: 300, y: 200, width: 400, height: 300)
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: original,
            sizeClamp: SizeClamp(maxWidth: 420)
        )
        let history = InMemoryWindowFrameHistory()
        let service = makeService(window: window, frameAdapter: frameAdapter, history: history)

        assertFailure(
            await service.execute(.increaseWidth, options: options()),
            equals: .windowSizeConstrained
        )

        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 275, y: 200, width: 420, height: 300)
        )
        XCTAssertEqual(history.previousFrame(for: window), original)
        XCTAssertFalse(frameAdapter.writtenResizes.contains(false))
    }

    func testIncrementalResizeRejectsWindowsThatCannotResizeWithoutWriting() async {
        let window = makeWindow(canResize: false)
        let frame = CGRect(x: 300, y: 200, width: 400, height: 300)
        let frameAdapter = MockWindowFrameAdapter(window: window, frame: frame)
        let service = makeService(window: window, frameAdapter: frameAdapter)
        let operations: [WindowLayoutOperation] = [
            .increaseWidth, .decreaseWidth, .increaseHeight, .decreaseHeight,
        ]

        for operation in operations {
            assertFailure(
                await service.execute(operation, options: options()),
                equals: .windowCannotResize
            )
        }
        XCTAssertTrue(frameAdapter.writtenFrames.isEmpty)
        XCTAssertEqual(frameAdapter.frames[window.identity], frame)
    }

    func testConstrainedTileKeepsAcceptedPositionWhenSizeIsIgnored() async {
        let window = makeWindow()
        let original = CGRect(x: 100, y: 100, width: 600, height: 400)
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: original,
            sizeClamp: SizeClamp(maxWidth: original.width, maxHeight: original.height)
        )
        let history = InMemoryWindowFrameHistory()
        let service = makeService(window: window, frameAdapter: frameAdapter, history: history)

        assertFailure(
            await service.execute(.topRightQuarter, options: options()),
            equals: .windowSizeConstrained
        )

        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 720, y: 24, width: 600, height: 400)
        )
        XCTAssertEqual(history.previousFrame(for: window), original)
        XCTAssertFalse(frameAdapter.writtenResizes.contains(false))
    }

    func testFailedPositionRestorationReportsWriteFailureAndKeepsUndo() async {
        let window = makeWindow()
        let original = CGRect(x: 300, y: 200, width: 400, height: 300)
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: original,
            sizeClamp: SizeClamp(maxWidth: original.width),
            positionOnlyWriteFailuresRemaining: 1
        )
        let history = InMemoryWindowFrameHistory()
        let service = makeService(window: window, frameAdapter: frameAdapter, history: history)

        assertFailure(
            await service.execute(.increaseWidth, options: options()),
            equals: .frameWriteFailed
        )
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 275, y: 200, width: 400, height: 300)
        )
        XCTAssertEqual(history.previousFrame(for: window), original)

        assertSuccess(await service.execute(.restorePreviousFrame, options: options()))
        XCTAssertEqual(frameAdapter.frames[window.identity], original)
    }

    func testIgnoredPositionRestorationReportsWriteFailureAndKeepsUndo() async {
        let window = makeWindow()
        let original = CGRect(x: 300, y: 200, width: 400, height: 300)
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: original,
            sizeClamp: SizeClamp(maxWidth: original.width),
            positionOnlyWritesIgnoredRemaining: 1
        )
        let history = InMemoryWindowFrameHistory()
        let service = makeService(window: window, frameAdapter: frameAdapter, history: history)

        assertFailure(
            await service.execute(.increaseWidth, options: options()),
            equals: .frameWriteFailed
        )
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 275, y: 200, width: 400, height: 300)
        )
        XCTAssertEqual(history.previousFrame(for: window), original)

        assertSuccess(await service.execute(.restorePreviousFrame, options: options()))
        XCTAssertEqual(frameAdapter.frames[window.identity], original)
    }

    func testIncrementalResizeRecoveryDoesNotWriteToReplacementWindow() async {
        let originalWindow = makeWindow(token: "original")
        let replacementWindow = makeWindow(token: "replacement")
        let original = CGRect(x: 300, y: 200, width: 400, height: 300)
        let resolver = MutableFocusedWindowResolver(window: originalWindow)
        let frameAdapter = MockWindowFrameAdapter(
            window: originalWindow,
            frame: original,
            sizeClamp: SizeClamp(maxWidth: original.width)
        )
        let history = InMemoryWindowFrameHistory()
        let service = makeService(
            window: originalWindow,
            frameAdapter: frameAdapter,
            history: history,
            focusedWindowResolver: resolver,
            waitForFrameSettlement: { _ in
                frameAdapter.settlementCount += 1
                // Arm the focus change for the frame read after this pass's identity check.
                // Recovery then performs the next check and must not write to the new window.
                if frameAdapter.settlementCount == 4 {
                    frameAdapter.beforeRead = {
                        frameAdapter.beforeRead = nil
                        resolver.window = replacementWindow
                    }
                }
            }
        )

        assertFailure(
            await service.execute(.increaseWidth, options: options()),
            equals: .windowUnavailable
        )
        XCTAssertEqual(frameAdapter.writtenResizes, [true, true])
        XCTAssertEqual(frameAdapter.writtenIdentities, [originalWindow.identity, originalWindow.identity])
        XCTAssertNil(frameAdapter.frames[replacementWindow.identity])
        XCTAssertEqual(
            frameAdapter.frames[originalWindow.identity],
            CGRect(x: 275, y: 200, width: 400, height: 300)
        )
        XCTAssertEqual(history.previousFrame(for: originalWindow), original)
    }

    func testIncrementalResizeRecoverySkipsInvalidWindow() async {
        let window = makeWindow()
        let original = CGRect(x: 300, y: 200, width: 400, height: 300)
        let frameAdapter = MockWindowFrameAdapter(
            window: window,
            frame: original,
            sizeClamp: SizeClamp(maxWidth: original.width)
        )
        frameAdapter.invalidateWhenWriteCountReaches = 2
        let history = InMemoryWindowFrameHistory()
        let service = makeService(window: window, frameAdapter: frameAdapter, history: history)

        assertFailure(
            await service.execute(.increaseWidth, options: options()),
            equals: .windowUnavailable
        )
        XCTAssertEqual(frameAdapter.writtenResizes, [true, true])
        XCTAssertEqual(frameAdapter.writtenIdentities, [window.identity, window.identity])
        XCTAssertEqual(
            frameAdapter.frames[window.identity],
            CGRect(x: 275, y: 200, width: 400, height: 300)
        )
        XCTAssertEqual(history.previousFrame(for: window), original)
    }

    func testSecondaryDimensionChangeRestoresOriginalFrame() async {
        let window = makeWindow()
        let original = CGRect(x: 300, y: 200, width: 400, height: 300)
        let frameAdapter = MockWindowFrameAdapter(window: window, frame: original)
        frameAdapter.resizeFrameOverride = { requested, current in
            if requested == original {
                return requested
            }
            let height = current.height == original.height ? current.height + 40 : current.height
            return CGRect(x: requested.minX, y: requested.minY, width: current.width, height: height)
        }
        let service = makeService(window: window, frameAdapter: frameAdapter)

        assertFailure(
            await service.execute(.increaseWidth, options: options()),
            equals: .windowSizeConstrained
        )
        XCTAssertEqual(frameAdapter.frames[window.identity], original)
        XCTAssertEqual(frameAdapter.writtenResizes, [true, true, true])
        XCTAssertEqual(frameAdapter.writtenFrames.last, original)
    }

    private func makeWindow(
        token: String = "window",
        windowNumber: UInt32? = nil,
        canResize: Bool = true,
        canMove: Bool = true
    ) -> AccessibilityWindowHandle {
        AccessibilityWindowHandle(
            identity: WindowIdentity(processIdentifier: 42, token: token),
            windowNumber: windowNumber,
            canMove: canMove,
            canResize: canResize
        )
    }

    private func makeFullScreenWindow(token: String = "fullscreen") -> AccessibilityWindowHandle {
        AccessibilityWindowHandle(
            identity: WindowIdentity(processIdentifier: 42, token: token),
            canMove: true,
            canResize: true,
            canToggleFullScreen: true
        )
    }

    private func makeService(
        window: AccessibilityWindowHandle,
        frameAdapter: MockWindowFrameAdapter,
        screens: [WindowScreen] = [
            WindowScreen(
                id: "main",
                frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: 0, y: 24, width: 1440, height: 876)
            )
        ],
        history: WindowFrameHistory = InMemoryWindowFrameHistory(),
        fullScreenWriter: WindowFullScreenWriting? = nil,
        focusedWindowResolver: FocusedWindowResolving? = nil,
        stageManagerSafeAreaProvider: StageManagerSafeAreaProviding? = nil,
        waitForFrameSettlement: @escaping @MainActor @Sendable (Duration) async throws -> Void = { _ in }
    ) -> WindowLayoutService {
        WindowLayoutService(
            focusedWindowResolver: focusedWindowResolver ?? MockFocusedWindowResolver(window: window),
            frameReader: frameAdapter,
            screenProvider: MockWindowScreenProvider(screens: screens),
            history: history,
            fullScreenWriter: fullScreenWriter,
            stageManagerSafeAreaProvider: stageManagerSafeAreaProvider
                ?? SystemStageManagerSafeAreaProvider(),
            waitForFrameSettlement: waitForFrameSettlement
        )
    }

    private func assertSuccess(
        _ result: Result<Void, WindowLayoutError>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if case let .failure(error) = result {
            XCTFail("Expected success, got \(error)", file: file, line: line)
        }
    }

    private func assertFailure(
        _ result: Result<Void, WindowLayoutError>,
        equals expectedError: WindowLayoutError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .failure(error) = result else {
            return XCTFail("Expected failure", file: file, line: line)
        }
        XCTAssertEqual(error, expectedError, file: file, line: line)
    }

    private func options(
        gap: CGFloat = 0,
        respectsStageManager: Bool = false
    ) -> WindowLayoutExecutionOptions {
        WindowLayoutExecutionOptions(
            gap: gap,
            cyclesHalves: false,
            respectsStageManager: respectsStageManager
        )
    }
}

@MainActor
private final class MockFullScreenWriter: WindowFullScreenWriting {
    private(set) var values: [Bool] = []

    func setFullScreen(_ isFullScreen: Bool, for window: AccessibilityWindowHandle) async throws {
        values.append(isFullScreen)
    }
}

@MainActor
private final class BlockingFullScreenWriter: WindowFullScreenWriting {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var values: [Bool] = []
    var isBlocked: Bool { continuation != nil }

    func setFullScreen(_ isFullScreen: Bool, for window: AccessibilityWindowHandle) async throws {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
        values.append(isFullScreen)
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class MockFocusedWindowResolver: FocusedWindowResolving {
    private let windows: [AccessibilityWindowHandle]
    private var nextIndex = 0

    init(window: AccessibilityWindowHandle) {
        self.windows = [window]
    }

    init(windows: [AccessibilityWindowHandle]) {
        self.windows = windows
    }

    func resolveFocusedWindow() async throws -> AccessibilityWindowHandle {
        guard let window = windows.indices.contains(nextIndex)
            ? windows[nextIndex]
            : windows.last
        else {
            throw WindowLayoutError.noFocusedWindow
        }
        nextIndex += 1
        return window
    }
}

@MainActor
private final class MutableFocusedWindowResolver: FocusedWindowResolving {
    var window: AccessibilityWindowHandle
    private(set) var resolveCount = 0

    init(window: AccessibilityWindowHandle) {
        self.window = window
    }

    func resolveFocusedWindow() async throws -> AccessibilityWindowHandle {
        resolveCount += 1
        return window
    }
}

private struct SizeClamp {
    var minWidth: CGFloat?
    var maxWidth: CGFloat?
    var minHeight: CGFloat?
    var maxHeight: CGFloat?

    func applying(to size: CGSize) -> CGSize {
        CGSize(
            width: clamp(size.width, min: minWidth, max: maxWidth),
            height: clamp(size.height, min: minHeight, max: maxHeight)
        )
    }

    private func clamp(_ value: CGFloat, min lower: CGFloat?, max upper: CGFloat?) -> CGFloat {
        var value = value
        if let lower { value = Swift.max(value, lower) }
        if let upper { value = Swift.min(value, upper) }
        return value
    }
}

@MainActor
private final class MockWindowFrameAdapter: WindowFrameReading, WindowFrameWriting {
    var frames: [WindowIdentity: CGRect]
    var validIdentities: Set<WindowIdentity>
    private(set) var writtenFrames: [CGRect] = []
    private(set) var writtenResizes: [Bool] = []
    private(set) var writtenIdentities: [WindowIdentity] = []
    var failsEnhancedUIRestoration = false
    var beforeRead: (@MainActor () -> Void)?
    var invalidateWhenWriteCountReaches: Int?
    var settlementCount = 0
    var resizeFrameOverride: (@MainActor (CGRect, CGRect) -> CGRect)?
    var acceptedSize: CGSize?
    var reportsUnsupportedResize = false
    private let appliesWrites: Bool
    private var ignoredWritesRemaining: Int
    private let defersWritesUntilSettlement: Bool
    private let sizeClamp: SizeClamp?
    private var positionOnlyWriteFailuresRemaining: Int
    private var positionOnlyWritesIgnoredRemaining: Int
    private var pendingWrite: (identity: WindowIdentity, frame: CGRect)?

    init(
        window: AccessibilityWindowHandle,
        frame: CGRect,
        appliesWrites: Bool = true,
        ignoredWrites: Int = 0,
        defersWritesUntilSettlement: Bool = false,
        sizeClamp: SizeClamp? = nil,
        positionOnlyWriteFailuresRemaining: Int = 0,
        positionOnlyWritesIgnoredRemaining: Int = 0
    ) {
        self.frames = [window.identity: frame]
        self.validIdentities = [window.identity]
        self.appliesWrites = appliesWrites
        self.ignoredWritesRemaining = ignoredWrites
        self.defersWritesUntilSettlement = defersWritesUntilSettlement
        self.sizeClamp = sizeClamp
        self.positionOnlyWriteFailuresRemaining = positionOnlyWriteFailuresRemaining
        self.positionOnlyWritesIgnoredRemaining = positionOnlyWritesIgnoredRemaining
    }

    func frame(of window: AccessibilityWindowHandle) async throws -> CGRect {
        beforeRead?()
        guard let frame = frames[window.identity] else {
            throw WindowLayoutError.windowUnavailable
        }
        return frame
    }

    func isValid(_ window: AccessibilityWindowHandle) async -> Bool {
        validIdentities.contains(window.identity)
    }

    func setFrame(
        _ frame: CGRect,
        of window: AccessibilityWindowHandle,
        resize: Bool
    ) async throws -> WindowFrameWriteResult {
        writtenFrames.append(frame)
        writtenResizes.append(resize)
        writtenIdentities.append(window.identity)
        if let invalidateWhenWriteCountReaches,
           writtenFrames.count >= invalidateWhenWriteCountReaches {
            validIdentities.remove(window.identity)
        }
        guard appliesWrites else { return .success }
        if ignoredWritesRemaining > 0 {
            ignoredWritesRemaining -= 1
            return .success
        }
        if !resize {
            try applyPositionOnly(frame, to: window.identity)
            return .success
        }
        let resolved = resolvedResizeFrame(frame, for: window.identity)
        if defersWritesUntilSettlement {
            pendingWrite = (window.identity, resolved)
            return .success
        }
        try commit(resolved, to: window.identity)
        return reportsUnsupportedResize ? .resizedDespiteUnsupported(resolved.size) : .success
    }

    func settlePendingWrite() {
        guard let pendingWrite else { return }
        frames[pendingWrite.identity] = pendingWrite.frame
        self.pendingWrite = nil
    }

    private func applyPositionOnly(_ frame: CGRect, to identity: WindowIdentity) throws {
        if positionOnlyWriteFailuresRemaining > 0 {
            positionOnlyWriteFailuresRemaining -= 1
            throw WindowLayoutError.frameWriteFailed
        }
        if positionOnlyWritesIgnoredRemaining > 0 {
            positionOnlyWritesIgnoredRemaining -= 1
            return
        }
        var existing = frames[identity] ?? frame
        existing.origin = frame.origin
        frames[identity] = existing
    }

    private func resolvedResizeFrame(_ requested: CGRect, for identity: WindowIdentity) -> CGRect {
        let current = frames[identity] ?? requested
        if let resizeFrameOverride {
            return resizeFrameOverride(requested, current)
        }
        let size = acceptedSize ?? sizeClamp?.applying(to: requested.size) ?? requested.size
        return CGRect(origin: requested.origin, size: size)
    }

    private func commit(_ frame: CGRect, to identity: WindowIdentity) throws {
        if failsEnhancedUIRestoration {
            var enabled = true
            try WindowEnhancedUIFrameGuard.perform(
                preserveEnhancedUI: false,
                readEnabled: { enabled },
                setEnabled: { value in
                    if value { return false }
                    enabled = false
                    return true
                }
            ) { frames[identity] = frame }
        } else {
            frames[identity] = frame
        }
    }
}

@MainActor
private struct MockWindowScreenProvider: WindowScreenProviding {
    let screens: [WindowScreen]

    func currentScreens() -> [WindowScreen] {
        screens
    }
}
