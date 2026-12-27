import CoreGraphics
import Foundation

struct WindowLayoutCalculator {
    static let geometryTolerance: CGFloat = 2
    static let incrementalResizeStep: CGFloat = 50
    static let incrementalResizeFloor: CGFloat = 100

    func halfCycleFrames(
        for operation: WindowLayoutOperation,
        windowFrame: CGRect,
        visibleFrame: CGRect,
        gap: CGFloat
    ) -> [CGRect] {
        let visible = visibleFrame.standardized
        switch operation {
        case .leftHalf:
            return horizontalCycleFrames(
                pinnedToLeadingEdge: true,
                visibleFrame: visible,
                gap: gap
            )
        case .rightHalf:
            return horizontalCycleFrames(
                pinnedToLeadingEdge: false,
                visibleFrame: visible,
                gap: gap
            )
        case .topHalf:
            return verticalCycleFrames(
                pinnedToLeadingEdge: true,
                visibleFrame: visible,
                gap: gap
            )
        case .bottomHalf:
            return verticalCycleFrames(
                pinnedToLeadingEdge: false,
                visibleFrame: visible,
                gap: gap
            )
        default:
            return []
        }
    }

    func placementFrame(
        for operation: WindowLayoutOperation,
        windowFrame: CGRect,
        visibleFrame: CGRect,
        gap: CGFloat
    ) -> CGRect? {
        let visible = visibleFrame.standardized
        switch operation {
        case .toggleFullScreen, .moveToNextDisplay, .moveToPreviousDisplay, .restorePreviousFrame:
            return nil
        case .leftHalf:
            return gridFrame(column: 0, columnSpan: 1, columns: 2, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .rightHalf:
            return gridFrame(column: 1, columnSpan: 1, columns: 2, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .topHalf:
            return gridFrame(column: 0, columnSpan: 1, columns: 1, row: 0, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .bottomHalf:
            return gridFrame(column: 0, columnSpan: 1, columns: 1, row: 1, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .topLeftQuarter:
            return gridFrame(column: 0, columnSpan: 1, columns: 2, row: 0, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .topRightQuarter:
            return gridFrame(column: 1, columnSpan: 1, columns: 2, row: 0, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .bottomLeftQuarter:
            return gridFrame(column: 0, columnSpan: 1, columns: 2, row: 1, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .bottomRightQuarter:
            return gridFrame(column: 1, columnSpan: 1, columns: 2, row: 1, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .maximize:
            return insetFrame(visible, by: gap)
        case .maximizeHeight:
            let bounds = insetFrame(visible, by: gap)
            return CGRect(x: windowFrame.minX, y: bounds.origin.y, width: windowFrame.width, height: bounds.size.height)
        case .maximizeWidth:
            let bounds = insetFrame(visible, by: gap)
            return CGRect(x: bounds.origin.x, y: windowFrame.minY, width: bounds.size.width, height: windowFrame.height)
        case .center:
            return CGRect(
                x: visible.origin.x + (visible.size.width - windowFrame.width) / 2,
                y: visible.origin.y + (visible.size.height - windowFrame.height) / 2,
                width: windowFrame.width,
                height: windowFrame.height
            )
        case .reasonableSize:
            let bounds = insetFrame(visible, by: gap)
            let size = CGSize(width: min(bounds.size.width * 0.6, 1025), height: min(bounds.size.height * 0.6, 900))
            return CGRect(
                x: bounds.origin.x + (bounds.size.width - size.width) / 2,
                y: bounds.origin.y + (bounds.size.height - size.height) / 2,
                width: size.width,
                height: size.height
            )
        case .moveToTopEdge:
            return movePreservingSize(windowFrame, to: .top, inside: insetFrame(visible, by: gap))
        case .moveToBottomEdge:
            return movePreservingSize(windowFrame, to: .bottom, inside: insetFrame(visible, by: gap))
        case .moveToLeftEdge:
            return movePreservingSize(windowFrame, to: .left, inside: insetFrame(visible, by: gap))
        case .moveToRightEdge:
            return movePreservingSize(windowFrame, to: .right, inside: insetFrame(visible, by: gap))
        case .firstThird:
            return gridFrame(column: 0, columnSpan: 1, columns: 3, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .firstTwoThirds:
            return gridFrame(column: 0, columnSpan: 2, columns: 3, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .centerThird:
            return gridFrame(column: 1, columnSpan: 1, columns: 3, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .lastTwoThirds:
            return gridFrame(column: 1, columnSpan: 2, columns: 3, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .lastThird:
            return gridFrame(column: 2, columnSpan: 1, columns: 3, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .firstFourth:
            return gridFrame(column: 0, columnSpan: 1, columns: 4, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .secondFourth:
            return gridFrame(column: 1, columnSpan: 1, columns: 4, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .thirdFourth:
            return gridFrame(column: 2, columnSpan: 1, columns: 4, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .lastFourth:
            return gridFrame(column: 3, columnSpan: 1, columns: 4, row: 0, rowSpan: 1, rows: 1, in: visible, gap: gap)
        case .topLeftSixth:
            return gridFrame(column: 0, columnSpan: 1, columns: 3, row: 0, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .topCenterSixth:
            return gridFrame(column: 1, columnSpan: 1, columns: 3, row: 0, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .topRightSixth:
            return gridFrame(column: 2, columnSpan: 1, columns: 3, row: 0, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .bottomLeftSixth:
            return gridFrame(column: 0, columnSpan: 1, columns: 3, row: 1, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .bottomCenterSixth:
            return gridFrame(column: 1, columnSpan: 1, columns: 3, row: 1, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .bottomRightSixth:
            return gridFrame(column: 2, columnSpan: 1, columns: 3, row: 1, rowSpan: 1, rows: 2, in: visible, gap: gap)
        case .increaseWidth, .decreaseWidth, .increaseHeight, .decreaseHeight:
            return try? incrementalFrame(for: operation, windowFrame: windowFrame, visibleFrame: visible, gap: gap)
        }
    }

    func incrementalFrame(
        for operation: WindowLayoutOperation,
        windowFrame: CGRect,
        visibleFrame: CGRect,
        gap: CGFloat
    ) throws -> CGRect {
        let bounds = insetFrame(visibleFrame.standardized, by: gap)
        let window = windowFrame.standardized
        switch operation {
        case .increaseWidth:
            let span = try resizedSpan(
                start: window.origin.x,
                length: window.size.width,
                boundsStart: bounds.origin.x,
                boundsLength: bounds.size.width,
                increasing: true
            )
            return CGRect(x: span.start, y: window.origin.y, width: span.length, height: window.size.height)
        case .decreaseWidth:
            let span = try resizedSpan(
                start: window.origin.x,
                length: window.size.width,
                boundsStart: bounds.origin.x,
                boundsLength: bounds.size.width,
                increasing: false
            )
            return CGRect(x: span.start, y: window.origin.y, width: span.length, height: window.size.height)
        case .increaseHeight:
            let span = try resizedSpan(
                start: window.origin.y,
                length: window.size.height,
                boundsStart: bounds.origin.y,
                boundsLength: bounds.size.height,
                increasing: true
            )
            return CGRect(x: window.origin.x, y: span.start, width: window.size.width, height: span.length)
        case .decreaseHeight:
            let span = try resizedSpan(
                start: window.origin.y,
                length: window.size.height,
                boundsStart: bounds.origin.y,
                boundsLength: bounds.size.height,
                increasing: false
            )
            return CGRect(x: window.origin.x, y: span.start, width: window.size.width, height: span.length)
        default:
            throw WindowLayoutError.frameWriteFailed
        }
    }

    func customFrame(
        for command: WindowCustomCommand,
        windowFrame: CGRect,
        visibleFrame: CGRect,
        gap: CGFloat
    ) -> CGRect {
        let bounds = insetFrame(visibleFrame.standardized, by: gap)
        let width = resolved(command.width, current: windowFrame.width, available: bounds.size.width)
        let height = resolved(command.height, current: windowFrame.height, available: bounds.size.height)
        let size = CGSize(width: width, height: height)
        let origin = anchoredOrigin(command.anchor, size: size, in: bounds)
        return clampPosition(
            CGRect(x: origin.x + command.offsetX, y: origin.y + command.offsetY, width: size.width, height: size.height),
            inside: bounds
        )
    }

    func movedFrame(
        _ windowFrame: CGRect,
        from sourceVisibleFrame: CGRect,
        to destinationVisibleFrame: CGRect,
        preservingSize: Bool = false
    ) -> CGRect {
        let source = sourceVisibleFrame.standardized
        let destination = destinationVisibleFrame.standardized
        let window = windowFrame.standardized
        guard source.size.width > 0, source.size.height > 0,
              destination.size.width > 0, destination.size.height > 0
        else {
            return destination
        }

        let destinationSize = preservingSize
            ? window.size
            : CGSize(
                width: scaledLength(window.size.width, from: source.size.width, to: destination.size.width),
                height: scaledLength(window.size.height, from: source.size.height, to: destination.size.height)
            )
        let sourceTravelX = source.size.width - window.size.width
        let sourceTravelY = source.size.height - window.size.height
        let destinationTravelX = destination.size.width - destinationSize.width
        let destinationTravelY = destination.size.height - destinationSize.height
        let proposed = CGRect(
            x: destination.origin.x + scaledTravel(
                value: window.origin.x - source.origin.x,
                sourceDistance: sourceTravelX,
                destinationDistance: destinationTravelX
            ),
            y: destination.origin.y + scaledTravel(
                value: window.origin.y - source.origin.y,
                sourceDistance: sourceTravelY,
                destinationDistance: destinationTravelY
            ),
            width: destinationSize.width,
            height: destinationSize.height
        )
        return preservingSize
            ? restoreReachableFrame(proposed, inside: destination)
            : clamp(proposed, inside: destination)
    }

    func clamp(_ frame: CGRect, inside bounds: CGRect) -> CGRect {
        let bounds = bounds.standardized
        let frame = frame.standardized
        let width = min(frame.size.width, bounds.size.width)
        let height = min(frame.size.height, bounds.size.height)
        let maximumX = bounds.origin.x + (bounds.size.width - width)
        let maximumY = bounds.origin.y + (bounds.size.height - height)
        return CGRect(
            x: min(max(frame.origin.x, bounds.origin.x), maximumX),
            y: min(max(frame.origin.y, bounds.origin.y), maximumY),
            width: width,
            height: height
        )
    }

    /// Keeps the original size while ensuring the window's top edge remains reachable.
    func restoreReachableFrame(_ frame: CGRect, inside bounds: CGRect) -> CGRect {
        let bounds = bounds.standardized
        let frame = frame.standardized
        let x = clampedCoordinate(
            frame.origin.x,
            length: frame.size.width,
            boundsStart: bounds.origin.x,
            boundsLength: bounds.size.width
        )
        let maximumY = max(bounds.origin.y, bounds.origin.y + (bounds.size.height - frame.size.height))
        return CGRect(
            x: x,
            y: min(max(frame.origin.y, bounds.origin.y), maximumY),
            width: frame.size.width,
            height: frame.size.height
        )
    }

    private func resizedSpan(
        start: CGFloat,
        length: CGFloat,
        boundsStart: CGFloat,
        boundsLength: CGFloat,
        increasing: Bool
    ) throws -> (start: CGFloat, length: CGFloat) {
        let tolerance = Self.geometryTolerance
        let step = Self.incrementalResizeStep
        let floor = Self.incrementalResizeFloor

        let targetLength: CGFloat
        if increasing {
            let maxLength = boundsLength
            if length >= maxLength - tolerance {
                throw WindowLayoutError.windowCannotResizeFurther
            }
            targetLength = min(maxLength, length + step)
            if targetLength - length <= tolerance {
                throw WindowLayoutError.windowCannotResizeFurther
            }
        } else {
            let minLength = min(floor, boundsLength)
            if length <= minLength + tolerance {
                throw WindowLayoutError.windowCannotResizeFurther
            }
            targetLength = max(minLength, length - step)
            if length - targetLength <= tolerance {
                throw WindowLayoutError.windowCannotResizeFurther
            }
        }

        let leadingAligned = abs(start - boundsStart) <= tolerance
        let trailingAligned = abs((start + length) - (boundsStart + boundsLength)) <= tolerance

        let targetStart: CGFloat
        if leadingAligned && !trailingAligned {
            targetStart = boundsStart
        } else if !leadingAligned && trailingAligned {
            targetStart = boundsStart + (boundsLength - targetLength)
        } else {
            var centeredStart = start + (length - targetLength) / 2
            if increasing {
                let maxStart = boundsStart + (boundsLength - targetLength)
                centeredStart = min(max(centeredStart, boundsStart), maxStart)
            }
            targetStart = centeredStart
        }

        return (targetStart, targetLength)
    }

    private func insetFrame(_ frame: CGRect, by requestedGap: CGFloat) -> CGRect {
        guard requestedGap > 0 else { return frame }
        let maximumGap = max(0, min(frame.size.width, frame.size.height) / 2 - 0.5)
        let gap = min(requestedGap, maximumGap)
        guard gap > 0 else { return frame }
        return CGRect(
            x: frame.origin.x + gap,
            y: frame.origin.y + gap,
            width: frame.size.width - 2 * gap,
            height: frame.size.height - 2 * gap
        )
    }

    private enum Edge { case top, bottom, left, right }

    private func movePreservingSize(_ frame: CGRect, to edge: Edge, inside bounds: CGRect) -> CGRect {
        let boundsMinX = bounds.origin.x
        let boundsMinY = bounds.origin.y
        switch edge {
        case .top:
            let x = clampedCoordinate(frame.minX, length: frame.width, boundsStart: boundsMinX, boundsLength: bounds.size.width)
            return CGRect(x: x, y: boundsMinY, width: frame.width, height: frame.height)
        case .bottom:
            let x = clampedCoordinate(frame.minX, length: frame.width, boundsStart: boundsMinX, boundsLength: bounds.size.width)
            let y = boundsMinY + (bounds.size.height - frame.height)
            return CGRect(x: x, y: y, width: frame.width, height: frame.height)
        case .left:
            let y = clampedCoordinate(frame.minY, length: frame.height, boundsStart: boundsMinY, boundsLength: bounds.size.height)
            return CGRect(x: boundsMinX, y: y, width: frame.width, height: frame.height)
        case .right:
            let y = clampedCoordinate(frame.minY, length: frame.height, boundsStart: boundsMinY, boundsLength: bounds.size.height)
            let x = boundsMinX + (bounds.size.width - frame.width)
            return CGRect(x: x, y: y, width: frame.width, height: frame.height)
        }
    }

    private func clampPosition(_ frame: CGRect, inside bounds: CGRect) -> CGRect {
        let bounds = bounds.standardized
        return CGRect(
            x: clampedCoordinate(frame.minX, length: frame.width, boundsStart: bounds.origin.x, boundsLength: bounds.size.width),
            y: clampedCoordinate(frame.minY, length: frame.height, boundsStart: bounds.origin.y, boundsLength: bounds.size.height),
            width: frame.width,
            height: frame.height
        )
    }

    private func clampedCoordinate(
        _ value: CGFloat,
        length: CGFloat,
        boundsStart: CGFloat,
        boundsLength: CGFloat
    ) -> CGFloat {
        let trailingOrigin = boundsStart + (boundsLength - length)
        let minimum = min(boundsStart, trailingOrigin)
        let maximum = max(boundsStart, trailingOrigin)
        return min(max(value, minimum), maximum)
    }

    private func gridFrame(
        column: Int,
        columnSpan: Int,
        columns: Int,
        row: Int,
        rowSpan: Int,
        rows: Int,
        in visibleFrame: CGRect,
        gap requestedGap: CGFloat
    ) -> CGRect {
        let frame = visibleFrame.standardized
        let frameMinX = frame.origin.x
        let frameMinY = frame.origin.y
        let frameWidth = frame.size.width
        let frameHeight = frame.size.height
        let gap: CGFloat
        if requestedGap > 0 {
            let minColumnWidth = columns == 1 ? frameWidth : floor(frameWidth / CGFloat(columns))
            let minRowHeight = rows == 1 ? frameHeight : floor(frameHeight / CGFloat(rows))
            let maxHorizontalFactor: CGFloat = columns == 1 ? 2 : 1.5
            let maxVerticalFactor: CGFloat = rows == 1 ? 2 : 1.5
            let maxHorizontalGap = max(0, (minColumnWidth - 1) / maxHorizontalFactor)
            let maxVerticalGap = max(0, (minRowHeight - 1) / maxVerticalFactor)
            gap = min(requestedGap, min(maxHorizontalGap, maxVerticalGap))
        } else {
            gap = 0
        }
        let rawMinX = column == 0
            ? frameMinX
            : frameMinX + floor(frameWidth * CGFloat(column) / CGFloat(columns))
        let rawMaxX = column + columnSpan == columns
            ? frameMinX + frameWidth
            : frameMinX + floor(frameWidth * CGFloat(column + columnSpan) / CGFloat(columns))
        let rawMinY = row == 0
            ? frameMinY
            : frameMinY + floor(frameHeight * CGFloat(row) / CGFloat(rows))
        let rawMaxY = row + rowSpan == rows
            ? frameMinY + frameHeight
            : frameMinY + floor(frameHeight * CGFloat(row + rowSpan) / CGFloat(rows))
        let halfGap = gap / 2
        let leftInset = column == 0 ? gap : halfGap
        let rightInset = column + columnSpan == columns ? gap : halfGap
        let topInset = row == 0 ? gap : halfGap
        let bottomInset = row + rowSpan == rows ? gap : halfGap
        let x = rawMinX + leftInset
        let y = rawMinY + topInset
        return CGRect(
            x: x,
            y: y,
            width: max(0, (rawMaxX - rightInset) - x),
            height: max(0, (rawMaxY - bottomInset) - y)
        )
    }

    private func horizontalCycleFrames(
        pinnedToLeadingEdge: Bool,
        visibleFrame: CGRect,
        gap: CGFloat
    ) -> [CGRect] {
        let halfColumn = pinnedToLeadingEdge ? 0 : 1
        let twoThirdsColumn = pinnedToLeadingEdge ? 0 : 1
        let oneThirdColumn = pinnedToLeadingEdge ? 0 : 2
        return [
            gridFrame(
                column: halfColumn,
                columnSpan: 1,
                columns: 2,
                row: 0,
                rowSpan: 1,
                rows: 1,
                in: visibleFrame,
                gap: gap
            ),
            gridFrame(
                column: twoThirdsColumn,
                columnSpan: 2,
                columns: 3,
                row: 0,
                rowSpan: 1,
                rows: 1,
                in: visibleFrame,
                gap: gap
            ),
            gridFrame(
                column: oneThirdColumn,
                columnSpan: 1,
                columns: 3,
                row: 0,
                rowSpan: 1,
                rows: 1,
                in: visibleFrame,
                gap: gap
            ),
        ]
    }

    private func verticalCycleFrames(
        pinnedToLeadingEdge: Bool,
        visibleFrame: CGRect,
        gap: CGFloat
    ) -> [CGRect] {
        let halfRow = pinnedToLeadingEdge ? 0 : 1
        let twoThirdsRow = pinnedToLeadingEdge ? 0 : 1
        let oneThirdRow = pinnedToLeadingEdge ? 0 : 2
        return [
            gridFrame(
                column: 0,
                columnSpan: 1,
                columns: 1,
                row: halfRow,
                rowSpan: 1,
                rows: 2,
                in: visibleFrame,
                gap: gap
            ),
            gridFrame(
                column: 0,
                columnSpan: 1,
                columns: 1,
                row: twoThirdsRow,
                rowSpan: 2,
                rows: 3,
                in: visibleFrame,
                gap: gap
            ),
            gridFrame(
                column: 0,
                columnSpan: 1,
                columns: 1,
                row: oneThirdRow,
                rowSpan: 1,
                rows: 3,
                in: visibleFrame,
                gap: gap
            ),
        ]
    }

    private func resolved(_ dimension: WindowLayoutDimension, current: CGFloat, available: CGFloat) -> CGFloat {
        switch dimension {
        case .current:
            max(1, current)
        case let .points(value):
            min(max(1, value), available)
        case let .fraction(value):
            min(max(1, available * min(max(value, 0.05), 1)), available)
        }
    }

    private func anchoredOrigin(_ anchor: WindowLayoutAnchor, size: CGSize, in bounds: CGRect) -> CGPoint {
        let boundsMinX = bounds.origin.x
        let boundsMinY = bounds.origin.y
        let boundsWidth = bounds.size.width
        let boundsHeight = bounds.size.height
        let x: CGFloat = switch anchor {
        case .topLeft, .left, .bottomLeft:
            boundsMinX
        case .top, .center, .bottom:
            boundsMinX + (boundsWidth - size.width) / 2
        case .topRight, .right, .bottomRight:
            boundsMinX + (boundsWidth - size.width)
        }
        let y: CGFloat = switch anchor {
        case .topLeft, .top, .topRight:
            boundsMinY
        case .left, .center, .right:
            boundsMinY + (boundsHeight - size.height) / 2
        case .bottomLeft, .bottom, .bottomRight:
            boundsMinY + (boundsHeight - size.height)
        }
        return CGPoint(x: x, y: y)
    }

    private func scaledLength(_ length: CGFloat, from sourceLength: CGFloat, to destinationLength: CGFloat) -> CGFloat {
        if sourceLength == destinationLength {
            return min(destinationLength, max(0, length))
        }
        if length >= sourceLength {
            return destinationLength
        }
        return min(destinationLength, max(0, (destinationLength * length) / sourceLength))
    }

    private func scaledTravel(
        value: CGFloat,
        sourceDistance: CGFloat,
        destinationDistance: CGFloat
    ) -> CGFloat {
        guard sourceDistance > 0 else {
            return destinationDistance * 0.5
        }
        if value <= 0 {
            return 0
        }
        if value >= sourceDistance {
            return destinationDistance
        }
        return (destinationDistance * value) / sourceDistance
    }
}
