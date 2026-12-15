import CoreGraphics
import Foundation

@MainActor
private final class WindowLayoutExecutionGate {
    struct Reservation: Hashable {
        fileprivate let id = UUID()
    }

    enum Acquisition {
        case acquired
        case cancelled
    }

    private static let maximumReservationCount = 9
    private var reservations: [Reservation] = []
    private var waiters: [Reservation: CheckedContinuation<Bool, Never>] = [:]

    func reserve() -> Reservation? {
        guard reservations.count < Self.maximumReservationCount else { return nil }
        let reservation = Reservation()
        reservations.append(reservation)
        return reservation
    }

    func acquire(_ reservation: Reservation) async -> Acquisition {
        guard !Task.isCancelled,
              reservations.contains(reservation) else { return .cancelled }
        guard reservations.first != reservation else { return .acquired }
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled,
                      reservations.contains(reservation) else {
                    continuation.resume(returning: false)
                    return
                }
                waiters[reservation] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(reservation)
            }
        }
        return acquired ? .acquired : .cancelled
    }

    func finish(_ reservation: Reservation) {
        remove(reservation, acquired: true)
    }

    private func cancel(_ reservation: Reservation) {
        remove(reservation, acquired: false)
    }

    private func remove(_ reservation: Reservation, acquired: Bool) {
        guard let index = reservations.firstIndex(of: reservation) else { return }
        let wasFirst = index == reservations.startIndex
        reservations.remove(at: index)
        waiters.removeValue(forKey: reservation)?.resume(returning: acquired)
        if wasFirst, let next = reservations.first {
            waiters.removeValue(forKey: next)?.resume(returning: true)
        }
    }
}

@MainActor
protocol WindowLayoutExecuting: AnyObject {
    func validationError(for operation: WindowLayoutOperation, options: WindowLayoutExecutionOptions) async -> WindowLayoutError?
    func execute(_ operation: WindowLayoutOperation, options: WindowLayoutExecutionOptions) async -> Result<Void, WindowLayoutError>
    func validationError(for command: WindowCustomCommand, options: WindowLayoutExecutionOptions) async -> WindowLayoutError?
    func execute(_ command: WindowCustomCommand, options: WindowLayoutExecutionOptions) async -> Result<Void, WindowLayoutError>
}

@MainActor
final class WindowLayoutService: WindowLayoutExecuting {
    private enum PreparedAction {
        case placement(PreparedPlacement)
        case fullScreen(AccessibilityWindowHandle)
    }

    private enum IncrementalResizeAxis {
        case width
        case height

        func length(of frame: CGRect) -> CGFloat {
            switch self {
            case .width:
                return frame.width
            case .height:
                return frame.height
            }
        }
    }

    private struct PreparedPlacement {
        let window: AccessibilityWindowHandle
        let targetFrame: CGRect
        let shouldResize: Bool
        let halfCyclePlan: HalfCyclePlan?
        let incrementalResizeAxis: IncrementalResizeAxis?
        var tileArea: (visible: CGRect, gap: CGFloat)?
    }

    private struct HalfCyclePlan {
        let operation: WindowLayoutOperation
        let screenID: String
        let targetFrame: CGRect
        let targetIndex: Int
    }

    private struct HalfCycleState {
        let plan: HalfCyclePlan
        let observedFrame: CGRect
    }

    private struct CycledFrame {
        let frame: CGRect
        let plan: HalfCyclePlan?
    }

    private let focusedWindowResolver: FocusedWindowResolving
    private let frameReader: WindowFrameReading
    private let frameWriter: WindowFrameWriting
    private let screenProvider: WindowScreenProviding
    private let screenResolver: WindowScreenResolver
    private let calculator: WindowLayoutCalculator
    private let history: WindowFrameHistory
    private let fullScreenWriter: WindowFullScreenWriting
    private let stageManagerSafeAreaProvider: StageManagerSafeAreaProviding
    private let waitForFrameSettlement: @MainActor @Sendable (Duration) async throws -> Void
    private let executionGate = WindowLayoutExecutionGate()
    private var halfCycleStates: [WindowIdentity: HalfCycleState] = [:]
    private static let gridCellLimit = CGSize(width: 20, height: 48)
    private static let frameSettlementDelays: [Duration] = [
        .milliseconds(16),
        .milliseconds(34),
        .milliseconds(75),
        .milliseconds(125),
    ]

    init(
        focusedWindowResolver: FocusedWindowResolving = SystemFocusedWindowResolver(),
        frameReader: WindowFrameReading = AccessibilityWindowFrameAdapter(),
        frameWriter: WindowFrameWriting? = nil,
        screenProvider: WindowScreenProviding = SystemWindowScreenProvider(),
        screenResolver: WindowScreenResolver = WindowScreenResolver(),
        calculator: WindowLayoutCalculator = WindowLayoutCalculator(),
        history: WindowFrameHistory = InMemoryWindowFrameHistory(),
        fullScreenWriter: WindowFullScreenWriting? = nil,
        stageManagerSafeAreaProvider: StageManagerSafeAreaProviding = SystemStageManagerSafeAreaProvider(),
        waitForFrameSettlement: @escaping @MainActor @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.focusedWindowResolver = focusedWindowResolver
        self.frameReader = frameReader
        self.frameWriter = frameWriter ?? (frameReader as? WindowFrameWriting)
            ?? AccessibilityWindowFrameAdapter()
        self.screenProvider = screenProvider
        self.screenResolver = screenResolver
        self.calculator = calculator
        self.history = history
        self.fullScreenWriter = fullScreenWriter ?? (frameReader as? WindowFullScreenWriting)
            ?? AccessibilityWindowFrameAdapter()
        self.stageManagerSafeAreaProvider = stageManagerSafeAreaProvider
        self.waitForFrameSettlement = waitForFrameSettlement
    }

    func validationError(
        for operation: WindowLayoutOperation,
        options: WindowLayoutExecutionOptions
    ) async -> WindowLayoutError? {
        do {
            let window = try await focusedWindowResolver.resolveFocusedWindow()
            _ = try await prepare(operation, for: window, options: options)
            return nil
        } catch is CancellationError {
            return .executionCancelled
        } catch let error as WindowLayoutError {
            return error
        } catch {
            return .windowUnavailable
        }
    }

    func execute(
        _ operation: WindowLayoutOperation,
        options: WindowLayoutExecutionOptions
    ) async -> Result<Void, WindowLayoutError> {
        guard let reservation = executionGate.reserve() else {
            return .failure(.executionQueueFull)
        }
        defer { executionGate.finish(reservation) }
        do {
            let intendedWindow = try await focusedWindowResolver.resolveFocusedWindow()
            switch await executionGate.acquire(reservation) {
            case .acquired:
                break
            case .cancelled:
                return .failure(.executionCancelled)
            }
            try Task.checkCancellation()
            let currentWindow = try await revalidatedWindow(matching: intendedWindow.identity)
            let action = try await prepare(operation, for: currentWindow, options: options)
            switch action {
            case let .placement(placement):
                try await apply(
                    placement,
                    to: try await revalidatedWindow(matching: placement.window.identity)
                )
            case let .fullScreen(window):
                let currentWindow = try await revalidatedWindow(matching: window.identity)
                guard currentWindow.canToggleFullScreen else {
                    throw WindowLayoutError.fullScreenUnsupported
                }
                try Task.checkCancellation()
                try await fullScreenWriter.setFullScreen(!currentWindow.isFullScreen, for: currentWindow)
                halfCycleStates.removeValue(forKey: currentWindow.identity)
            }
            return .success(())
        } catch is CancellationError {
            return .failure(.executionCancelled)
        } catch let error as WindowLayoutError {
            return .failure(error)
        } catch {
            return .failure(.frameWriteFailed)
        }
    }

    func validationError(
        for command: WindowCustomCommand,
        options: WindowLayoutExecutionOptions
    ) async -> WindowLayoutError? {
        do {
            let window = try await focusedWindowResolver.resolveFocusedWindow()
            _ = try await prepare(command, for: window, options: options)
            return nil
        } catch is CancellationError {
            return .executionCancelled
        } catch let error as WindowLayoutError {
            return error
        } catch {
            return .windowUnavailable
        }
    }

    func execute(
        _ command: WindowCustomCommand,
        options: WindowLayoutExecutionOptions
    ) async -> Result<Void, WindowLayoutError> {
        guard let reservation = executionGate.reserve() else {
            return .failure(.executionQueueFull)
        }
        defer { executionGate.finish(reservation) }
        do {
            let intendedWindow = try await focusedWindowResolver.resolveFocusedWindow()
            switch await executionGate.acquire(reservation) {
            case .acquired:
                break
            case .cancelled:
                return .failure(.executionCancelled)
            }
            try Task.checkCancellation()
            let currentWindow = try await revalidatedWindow(matching: intendedWindow.identity)
            let placement = try await prepare(command, for: currentWindow, options: options)
            try await apply(
                placement,
                to: try await revalidatedWindow(matching: placement.window.identity)
            )
            return .success(())
        } catch is CancellationError {
            return .failure(.executionCancelled)
        } catch let error as WindowLayoutError {
            return .failure(error)
        } catch {
            return .failure(.frameWriteFailed)
        }
    }

    private func prepare(
        _ operation: WindowLayoutOperation,
        for window: AccessibilityWindowHandle,
        options: WindowLayoutExecutionOptions
    ) async throws -> PreparedAction {
        try Task.checkCancellation()
        if operation == .toggleFullScreen {
            guard window.canToggleFullScreen else {
                throw WindowLayoutError.fullScreenUnsupported
            }
            return .fullScreen(window)
        }
        let currentFrame = try await frameReader.frame(of: window)
        guard window.canMove else {
            throw WindowLayoutError.windowCannotMove
        }

        let screens = screenProvider.currentScreens()
        guard let currentScreen = screenResolver.screen(for: currentFrame, among: screens) else {
            throw WindowLayoutError.noDisplay
        }

        let effectiveCurrentScreen = screen(
            currentScreen,
            respectingStageManager: options.respectsStageManager
        )
        let targetFrame: CGRect
        var halfCyclePlan: HalfCyclePlan? = nil
        var incrementalResizeAxis: IncrementalResizeAxis?
        var tileArea: (visible: CGRect, gap: CGFloat)?
        switch operation {
        case .moveToNextDisplay, .moveToPreviousDisplay:
            guard let destination = screenResolver.adjacentScreen(
                to: currentScreen,
                direction: operation,
                among: screens
            ) else {
                throw WindowLayoutError.noOtherDisplay
            }
            targetFrame = calculator.movedFrame(
                currentFrame,
                from: effectiveCurrentScreen.visibleFrame,
                to: screen(destination, respectingStageManager: options.respectsStageManager).visibleFrame,
                preservingSize: !window.canResize
            )
        case .restorePreviousFrame:
            guard await frameReader.isValid(window) else {
                history.removeFrame(for: window)
                throw WindowLayoutError.noPreviousFrame
            }
            guard let previousFrame = history.previousFrame(for: window) else {
                throw WindowLayoutError.noPreviousFrame
            }
            guard let nearestScreen = screenResolver.screen(
                for: previousFrame,
                among: screens
            ) else {
                throw WindowLayoutError.noDisplay
            }
            let safeVisibleFrame = screen(
                nearestScreen,
                respectingStageManager: options.respectsStageManager
            ).visibleFrame
            let safePreviousFrame = calculator.restoreReachableFrame(
                previousFrame,
                inside: safeVisibleFrame
            )
            if safePreviousFrame.size != currentFrame.size, !window.canResize {
                throw WindowLayoutError.windowCannotResize
            }
            targetFrame = safePreviousFrame
        case .increaseWidth, .decreaseWidth, .increaseHeight, .decreaseHeight:
            guard window.canResize else {
                throw WindowLayoutError.windowCannotResize
            }
            targetFrame = try calculator.incrementalFrame(
                for: operation,
                windowFrame: currentFrame,
                visibleFrame: effectiveCurrentScreen.visibleFrame,
                gap: options.gap
            )
            incrementalResizeAxis = operation == .increaseHeight || operation == .decreaseHeight
                ? .height
                : .width
        default:
            if operation.requiresResize, !window.canResize {
                throw WindowLayoutError.windowCannotResize
            }
            guard let cycledFrame = cycledFrame(
                for: operation,
                window: window,
                currentFrame: currentFrame,
                currentScreen: effectiveCurrentScreen,
                options: options
            ) else {
                throw WindowLayoutError.frameWriteFailed
            }
            targetFrame = cycledFrame.frame
            halfCyclePlan = cycledFrame.plan
            if operation.requiresResize, operation != .reasonableSize,
               operation != .maximizeWidth, operation != .maximizeHeight {
                tileArea = (effectiveCurrentScreen.visibleFrame, options.gap)
            }
        }

        if targetFrame.size != currentFrame.size, !window.canResize {
            throw WindowLayoutError.windowCannotResize
        }

        return .placement(PreparedPlacement(
            window: window,
            targetFrame: targetFrame,
            shouldResize: targetFrame.size != currentFrame.size,
            halfCyclePlan: halfCyclePlan,
            incrementalResizeAxis: incrementalResizeAxis,
            tileArea: tileArea
        ))
    }

    private func prepare(
        _ command: WindowCustomCommand,
        for window: AccessibilityWindowHandle,
        options: WindowLayoutExecutionOptions
    ) async throws -> PreparedPlacement {
        try Task.checkCancellation()
        guard window.canMove else { throw WindowLayoutError.windowCannotMove }
        let currentFrame = try await frameReader.frame(of: window)
        let screens = screenProvider.currentScreens()
        guard let rawScreen = screenResolver.screen(for: currentFrame, among: screens) else {
            throw WindowLayoutError.noDisplay
        }
        let currentScreen = screen(rawScreen, respectingStageManager: options.respectsStageManager)
        let targetFrame = calculator.customFrame(
            for: command,
            windowFrame: currentFrame,
            visibleFrame: currentScreen.visibleFrame,
            gap: options.gap
        )
        if targetFrame.size != currentFrame.size, !window.canResize {
            throw WindowLayoutError.windowCannotResize
        }
        return PreparedPlacement(
            window: window,
            targetFrame: targetFrame,
            shouldResize: targetFrame.size != currentFrame.size,
            halfCyclePlan: nil,
            incrementalResizeAxis: nil
        )
    }

    private func revalidatedWindow(
        matching expectedIdentity: WindowIdentity
    ) async throws -> AccessibilityWindowHandle {
        try Task.checkCancellation()
        let currentWindow = try await focusedWindowResolver.resolveFocusedWindow()
        guard currentWindow.identity == expectedIdentity else {
            throw WindowLayoutError.windowUnavailable
        }
        return currentWindow
    }

    private func apply(
        _ placement: PreparedPlacement,
        to currentWindow: AccessibilityWindowHandle
    ) async throws {
        guard currentWindow.canMove else {
            throw WindowLayoutError.windowCannotMove
        }
        if placement.shouldResize, !currentWindow.canResize {
            throw WindowLayoutError.windowCannotResize
        }
        try Task.checkCancellation()
        let currentFrame = try await frameReader.frame(of: currentWindow)
        let target = placement.targetFrame
        var observedFrame = currentFrame
        var expectedFrame = target

        func writeTarget(to window: AccessibilityWindowHandle) async throws -> WindowFrameWriteResult {
            let result = try await frameWriter.setFrame(target, of: window, resize: placement.shouldResize)
            // The AX transaction may already have confirmed a resize even if the next read fails.
            if case let .resizedDespiteUnsupported(size) = result { observedFrame.size = size }
            observedFrame = try await frameReader.frame(of: window)
            return result
        }

        do {
            var result = try await writeTarget(to: currentWindow)
            var didRetryWrite = false
            for delay in Self.frameSettlementDelays {
                if approximatelyEqual(observedFrame, target) { break }
                if isFullHeightTileMove(placement, from: currentFrame, to: observedFrame) {
                    expectedFrame = observedFrame
                    break
                }
                if result == .resizedDespiteUnsupported(observedFrame.size),
                   let tile = roundedTile(for: placement, size: observedFrame.size) {
                    expectedFrame = tile
                    break
                }
                let previous = observedFrame
                try await waitForFrameSettlement(delay)
                let settledWindow = try await revalidatedWindow(matching: currentWindow.identity)
                observedFrame = try await frameReader.frame(of: settledWindow)
                if approximatelyEqual(observedFrame, target) { break }
                if previous == observedFrame,
                   let tile = settledTile(for: placement, observed: observedFrame) {
                    expectedFrame = tile
                    break
                }
                if !didRetryWrite {
                    try Task.checkCancellation()
                    result = try await writeTarget(to: settledWindow)
                    didRetryWrite = true
                }
            }
            if expectedFrame != target, !approximatelyEqual(observedFrame.origin, expectedFrame.origin) {
                let focused = try await revalidatedWindow(matching: currentWindow.identity)
                guard try await frameReader.frame(of: focused) == observedFrame else {
                    throw WindowLayoutError.frameWriteFailed
                }
                try Task.checkCancellation()
                try await frameWriter.setFrame(expectedFrame, of: focused, resize: false)
                observedFrame = try await frameReader.frame(of: focused)
            }
        } catch WindowEnhancedUIFrameGuard.Failure.restorationFailedAfterWrite {
            // Cleanup failed after the AX frame transaction committed, including
            // on a settlement retry. Keep the invocation's original frame so the
            // user can undo the visible change even though this command failed.
            history.record(currentFrame, for: currentWindow)
            halfCycleStates.removeValue(forKey: currentWindow.identity)
            throw WindowLayoutError.frameWriteFailed
        } catch {
            if observedFrame != currentFrame {
                history.record(currentFrame, for: currentWindow)
                halfCycleStates.removeValue(forKey: currentWindow.identity)
            }
            throw error
        }
        // An ignored incremental resize can move the window temporarily. Its recovery
        // preserves the previous undo entry when it puts the window back successfully.
        if let axis = placement.incrementalResizeAxis {
            try await restorePositionIfIncrementalResizeWasIgnored(
                axis: axis,
                targetFrame: target,
                originalFrame: currentFrame,
                observedFrame: observedFrame,
                window: currentWindow
            )
        }
        if observedFrame != currentFrame { history.record(currentFrame, for: currentWindow) }
        if let plan = placement.halfCyclePlan {
            halfCycleStates[currentWindow.identity] = HalfCycleState(
                plan: plan,
                observedFrame: observedFrame
            )
        } else {
            halfCycleStates.removeValue(forKey: currentWindow.identity)
        }
        if !approximatelyEqual(observedFrame.size, expectedFrame.size) {
            throw WindowLayoutError.windowSizeConstrained
        }
        if !approximatelyEqual(observedFrame.origin, expectedFrame.origin) {
            throw WindowLayoutError.frameWriteFailed
        }
    }

    private func isFullHeightTileMove(_ placement: PreparedPlacement, from start: CGRect, to end: CGRect) -> Bool {
        // A grid window can keep its existing rows when moved between sides
        // or when the gap changes slightly. Require an actual move at the requested width.
        guard let area = placement.tileArea, start.size == end.size, start.origin != end.origin else { return false }
        let target = placement.targetFrame
        let bounds = area.visible.insetBy(dx: area.gap, dy: area.gap)
        return target.width < bounds.width && target.height == bounds.height
            && approximatelyEqual(start.minY, target.minY)
            && approximatelyEqual(end.origin, target.origin)
            && approximatelyEqual(end.width, target.width)
            && (0...Self.gridCellLimit.height).contains(target.height - end.height)
    }

    private func settledTile(for placement: PreparedPlacement, observed: CGRect) -> CGRect? {
        // AX success alone doesn't distinguish a grid adjustment from a constraint.
        // Allow up to half a cell only after a stable, correctly positioned readback.
        let target = placement.targetFrame
        let dx = observed.width - target.width
        let dy = observed.height - target.height
        guard let area = placement.tileArea,
              abs(dx) <= Self.gridCellLimit.width / 2, abs(dy) <= Self.gridCellLimit.height / 2,
              let tile = roundedTile(for: placement, size: observed.size),
              approximatelyEqual(observed.origin, target.origin) || approximatelyEqual(observed.origin, tile.origin)
        else { return nil }

        // A single oversized dimension can be an app minimum. Don't let it
        // consume more than this tile's share of the gap between neighbors.
        let bounds = area.visible.insetBy(dx: area.gap, dy: area.gap)
        if dy == 0, target.width < bounds.width, dx > area.gap / 2 { return nil }
        if dx == 0, target.height < bounds.height, dy > area.gap / 2 { return nil }
        return tile
    }

    private func roundedTile(for placement: PreparedPlacement, size: CGSize) -> CGRect? {
        // Grid-based windows round tile sizes to whole cells. Preserve the pinned
        // edges using the accepted size, without relaxing precision for other actions.
        let target = placement.targetFrame
        guard let area = placement.tileArea, placement.shouldResize, size != target.size,
              size.height <= area.visible.height else { return nil }
        let bounds = area.visible.insetBy(dx: area.gap, dy: area.gap)
        // A full-width tile can round past the screen by a fraction of a column.
        if size.width > area.visible.width {
            guard target.width == bounds.width, size.width - target.width <= Self.gridCellLimit.width / 2,
                  abs(size.height - target.height) <= Self.gridCellLimit.height / 2 else { return nil }
        }
        var frame = CGRect(origin: target.origin, size: size)
        if target.minX > bounds.minX, target.maxX == bounds.maxX { frame.origin.x = bounds.maxX - frame.width }
        if target.minY > bounds.minY, target.maxY == bounds.maxY { frame.origin.y = bounds.maxY - frame.height }
        return calculator.restoreReachableFrame(frame, inside: area.visible)
    }

    private func restorePositionIfIncrementalResizeWasIgnored(
        axis: IncrementalResizeAxis,
        targetFrame: CGRect,
        originalFrame: CGRect,
        observedFrame: CGRect,
        window: AccessibilityWindowHandle
    ) async throws {
        let requestedLength = axis.length(of: targetFrame)
        let originalLength = axis.length(of: originalFrame)
        guard !approximatelyEqual(requestedLength, originalLength),
              approximatelyEqual(axis.length(of: observedFrame), originalLength) else {
            return
        }

        try Task.checkCancellation()
        let recoveryWindow: AccessibilityWindowHandle
        do {
            recoveryWindow = try await revalidatedWindow(matching: window.identity)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            preserveUndoAfterFailedRecovery(
                originalFrame: originalFrame,
                observedFrame: observedFrame,
                window: window
            )
            throw error
        }
        guard await frameReader.isValid(recoveryWindow) else {
            preserveUndoAfterFailedRecovery(
                originalFrame: originalFrame,
                observedFrame: observedFrame,
                window: window
            )
            throw WindowLayoutError.windowUnavailable
        }

        let sizeUnchanged = approximatelyEqual(observedFrame.size, originalFrame.size)
        do {
            try Task.checkCancellation()
            try await frameWriter.setFrame(
                originalFrame,
                of: recoveryWindow,
                resize: !sizeUnchanged
            )
            var recoveredFrame = try await frameReader.frame(of: recoveryWindow)
            for delay in Self.frameSettlementDelays where !approximatelyEqual(recoveredFrame, originalFrame) {
                try await waitForFrameSettlement(delay)
                try Task.checkCancellation()
                let settledWindow = try await revalidatedWindow(matching: window.identity)
                guard await frameReader.isValid(settledWindow) else {
                    throw WindowLayoutError.windowUnavailable
                }
                recoveredFrame = try await frameReader.frame(of: settledWindow)
            }
            guard approximatelyEqual(recoveredFrame, originalFrame) else {
                throw WindowLayoutError.frameWriteFailed
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as WindowLayoutError {
            preserveUndoAfterFailedRecovery(
                originalFrame: originalFrame,
                observedFrame: observedFrame,
                window: window
            )
            throw error
        } catch {
            preserveUndoAfterFailedRecovery(
                originalFrame: originalFrame,
                observedFrame: observedFrame,
                window: window
            )
            throw WindowLayoutError.frameWriteFailed
        }
        throw WindowLayoutError.windowSizeConstrained
    }

    private func preserveUndoAfterFailedRecovery(
        originalFrame: CGRect,
        observedFrame: CGRect,
        window: AccessibilityWindowHandle
    ) {
        guard !approximatelyEqual(observedFrame, originalFrame) else { return }
        history.record(originalFrame, for: window)
        halfCycleStates.removeValue(forKey: window.identity)
    }

    private func screen(
        _ screen: WindowScreen,
        respectingStageManager: Bool
    ) -> WindowScreen {
        guard respectingStageManager else { return screen }
        return WindowScreen(
            id: screen.id,
            directDisplayID: screen.directDisplayID,
            frame: screen.frame,
            visibleFrame: stageManagerSafeAreaProvider.safeVisibleFrame(for: screen)
        )
    }

    private func cycledFrame(
        for operation: WindowLayoutOperation,
        window: AccessibilityWindowHandle,
        currentFrame: CGRect,
        currentScreen: WindowScreen,
        options: WindowLayoutExecutionOptions
    ) -> CycledFrame? {
        guard options.cyclesHalves else {
            return calculator.placementFrame(
                for: operation,
                windowFrame: currentFrame,
                visibleFrame: currentScreen.visibleFrame,
                gap: options.gap
            ).map { CycledFrame(frame: $0, plan: nil) }
        }

        let frames = calculator.halfCycleFrames(
            for: operation,
            windowFrame: currentFrame,
            visibleFrame: currentScreen.visibleFrame,
            gap: options.gap
        )
        guard !frames.isEmpty else {
            return calculator.placementFrame(
                for: operation,
                windowFrame: currentFrame,
                visibleFrame: currentScreen.visibleFrame,
                gap: options.gap
            ).map { CycledFrame(frame: $0, plan: nil) }
        }

        var currentIndex = frames.firstIndex(where: {
            approximatelyEqual($0, currentFrame)
        })
        if let previous = halfCycleStates[window.identity],
           previous.plan.operation == operation,
           previous.plan.screenID == currentScreen.id {
            if approximatelyEqual(previous.plan.targetFrame, currentFrame) {
                currentIndex = previous.plan.targetIndex
            } else if approximatelyEqual(previous.observedFrame, currentFrame) {
                // Some windows publish a delayed frame or clamp requested dimensions. Continue
                // from the step we requested while the observed frame remains unchanged.
                currentIndex = previous.plan.targetIndex
            }
        }

        let targetIndex = currentIndex.map { ($0 + 1) % frames.count } ?? 0
        let targetFrame = frames[targetIndex]
        return CycledFrame(
            frame: targetFrame,
            plan: HalfCyclePlan(
                operation: operation,
                screenID: currentScreen.id,
                targetFrame: targetFrame,
                targetIndex: targetIndex
            )
        )
    }

    private func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= WindowLayoutCalculator.geometryTolerance
            && abs(lhs.minY - rhs.minY) <= WindowLayoutCalculator.geometryTolerance
            && abs(lhs.width - rhs.width) <= WindowLayoutCalculator.geometryTolerance
            && abs(lhs.height - rhs.height) <= WindowLayoutCalculator.geometryTolerance
    }

    private func approximatelyEqual(_ lhs: CGSize, _ rhs: CGSize) -> Bool {
        abs(lhs.width - rhs.width) <= WindowLayoutCalculator.geometryTolerance
            && abs(lhs.height - rhs.height) <= WindowLayoutCalculator.geometryTolerance
    }

    private func approximatelyEqual(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool {
        abs(lhs.x - rhs.x) <= WindowLayoutCalculator.geometryTolerance
            && abs(lhs.y - rhs.y) <= WindowLayoutCalculator.geometryTolerance
    }

    private func approximatelyEqual(_ lhs: CGFloat, _ rhs: CGFloat) -> Bool {
        abs(lhs - rhs) <= WindowLayoutCalculator.geometryTolerance
    }
}

private extension CGRect {
    var area: CGFloat {
        isNull ? 0 : width * height
    }
}
