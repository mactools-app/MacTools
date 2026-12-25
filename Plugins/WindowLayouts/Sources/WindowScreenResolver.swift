import CoreGraphics
import Foundation

struct WindowScreenResolver {
    func screen(for windowFrame: CGRect, among screens: [WindowScreen]) -> WindowScreen? {
        let candidates = screens.filter { isValidScreenFrame($0.frame) }
        guard !candidates.isEmpty else {
            return nil
        }

        let normalizedWindow = windowFrame.standardized
        let windowCenter = CGPoint(
            x: normalizedWindow.minX + normalizedWindow.width / 2,
            y: normalizedWindow.minY + normalizedWindow.height / 2
        )
        guard isFiniteRect(normalizedWindow),
              windowCenter.x.isFinite,
              windowCenter.y.isFinite
        else {
            return candidates.min(by: isOrderedBefore)
        }

        let isZeroAreaWindow = normalizedWindow.width == 0 || normalizedWindow.height == 0
        let ranked = candidates.map { screen -> RankedScreen in
            let screenFrame = screen.frame.standardized
            let intersection = normalizedWindow.intersection(screenFrame)
            let area = intersection.isEmpty ? 0 : intersection.width * intersection.height
            let linearOverlap = (isZeroAreaWindow && !intersection.isNull)
                ? intersection.width + intersection.height
                : 0

            return RankedScreen(
                screen: screen,
                intersectionArea: area,
                linearOverlap: linearOverlap,
                centerDistance: distance(from: windowCenter, to: screenFrame)
            )
        }

        return ranked.min(by: isBetterMatch)?.screen
    }

    func adjacentScreen(
        to currentScreen: WindowScreen,
        direction: WindowLayoutOperation,
        among screens: [WindowScreen]
    ) -> WindowScreen? {
        let step: Int
        switch direction {
        case .moveToNextDisplay:
            step = 1
        case .moveToPreviousDisplay:
            step = -1
        default:
            return nil
        }

        var seenIDs = Set<String>()
        let ordered = screens
            .filter { isValidScreenFrame($0.frame) }
            .sorted(by: isOrderedBefore)
            .filter { seenIDs.insert($0.id).inserted }
        guard ordered.count > 1,
              let currentIndex = ordered.firstIndex(where: { $0.id == currentScreen.id })
        else {
            return nil
        }

        return ordered[(currentIndex + step + ordered.count) % ordered.count]
    }

    private struct RankedScreen {
        let screen: WindowScreen
        let intersectionArea: CGFloat
        let linearOverlap: CGFloat
        let centerDistance: CGFloat
    }

    private func isBetterMatch(_ lhs: RankedScreen, _ rhs: RankedScreen) -> Bool {
        if lhs.intersectionArea != rhs.intersectionArea {
            return lhs.intersectionArea > rhs.intersectionArea
        }
        if lhs.linearOverlap != rhs.linearOverlap {
            return lhs.linearOverlap > rhs.linearOverlap
        }
        if lhs.centerDistance != rhs.centerDistance {
            return lhs.centerDistance < rhs.centerDistance
        }
        return isOrderedBefore(lhs.screen, rhs.screen)
    }

    private func isOrderedBefore(_ lhs: WindowScreen, _ rhs: WindowScreen) -> Bool {
        let lhsFrame = lhs.frame.standardized
        let rhsFrame = rhs.frame.standardized
        if lhsFrame.minX != rhsFrame.minX {
            return lhsFrame.minX < rhsFrame.minX
        }
        if lhsFrame.minY != rhsFrame.minY {
            return lhsFrame.minY < rhsFrame.minY
        }
        return lhs.id < rhs.id
    }

    private func isFiniteRect(_ rect: CGRect) -> Bool {
        !rect.isInfinite
            && rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.size.width.isFinite
            && rect.size.height.isFinite
    }

    private func isValidScreenFrame(_ rect: CGRect) -> Bool {
        let standardized = rect.standardized
        return isFiniteRect(standardized)
            && standardized.maxX.isFinite
            && standardized.maxY.isFinite
            && standardized.width > 0
            && standardized.height > 0
    }

    private func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}
