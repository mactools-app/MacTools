import AppKit
import CoreGraphics
import SwiftUI
import XCTest
@testable import MacTools

@MainActor
final class NotchMenuBarPanelTests: XCTestCase {
    func testSystemDefaultPanelBackgroundStaysTheSharedWindowColor() {
        let style = MenuBarPanelThemeResolver.resolve(
            definition: nil,
            colorScheme: .dark,
            contrast: .standard
        )

        XCTAssertEqual(
            NSColor(style.surfaces.panel).usingColorSpace(.sRGB),
            NSColor.windowBackgroundColor.usingColorSpace(.sRGB),
            "Shared system-default surfaces must keep the native window background."
        )
    }

    func testNotchMorphSurfaceOnlyDarkensTheSystemDefaultBackplate() {
        let system = MenuBarPanelThemeResolver.resolve(
            definition: nil,
            colorScheme: .dark,
            contrast: .standard
        )

        XCTAssertEqual(MenuBarPanelPresenter.notchSurfaceColor(for: system, isDark: true), .black)
        XCTAssertEqual(
            MenuBarPanelPresenter.notchSurfaceColor(for: system, isDark: false).usingColorSpace(.sRGB),
            NSColor.windowBackgroundColor.usingColorSpace(.sRGB)
        )
    }

    func testWideNotchNeedsRoomForActionsEvenWithOneTab() {
        XCTAssertFalse(NotchMenuBarPanel.headerFitsBesideIsland(tabCount: 1, panelWidth: 316, notchWidth: 180))
        XCTAssertTrue(NotchMenuBarPanel.headerFitsBesideIsland(tabCount: 1, panelWidth: 350, notchWidth: 180))
    }

    func testHeaderWidthFitsGroupsBesideOlderMacBookProNotch() {
        let width = NotchMenuBarPanel.minimumWidthForHeaderBesideIsland(tabCount: 2, notchWidth: 185)

        XCTAssertGreaterThan(width, MenuBarPanelLayout.baseWidth)
        XCTAssertTrue(NotchMenuBarPanel.headerFitsBesideIsland(tabCount: 2, panelWidth: width, notchWidth: 185))
    }

    func testWideCameraCutoutPanelReachesDisplayTop() {
        let anchor = CGRect(x: 663.5, y: 950, width: 185, height: 32)
        let metrics = NotchMorphMetrics(anchor: anchor, contentSize: CGSize(width: 349, height: 114.5))
        let expandedSurface = metrics.screenRect(fromSurfaceRect: metrics.surfaceRect(expandedFraction: 1))

        XCTAssertEqual(expandedSurface.maxY, anchor.maxY)
    }

    func testWideCameraCutoutSurfaceHasSquareTopCornersAtEveryStage() {
        let anchor = CGRect(x: 663.5, y: 950, width: 185, height: 32)
        let metrics = NotchMorphMetrics(anchor: anchor, contentSize: CGSize(width: 349, height: 114.5))

        for fraction in [0.0, 0.3, 1.0] {
            let rect = metrics.surfaceRect(expandedFraction: fraction)
            let path = NotchSurfacePath.make(
                in: rect,
                radius: metrics.cornerRadius(for: rect, heightFraction: fraction),
                topRadius: metrics.topCornerRadius(for: rect, heightFraction: fraction)
            )

            XCTAssertEqual(rect.maxY, metrics.windowSize.height, "The surface stays pinned to the display edge.")
            XCTAssertTrue(path.contains(CGPoint(x: rect.minX + 0.5, y: rect.maxY - 0.5)))
            XCTAssertTrue(path.contains(CGPoint(x: rect.maxX - 0.5, y: rect.maxY - 0.5)))
            XCTAssertFalse(path.contains(CGPoint(x: rect.minX + 0.5, y: rect.minY + 0.5)),
                           "Bottom corners stay rounded.")
        }
    }

    func testHeaderRowIsCenteredOnTheCameraHousing() {
        let anchors = [
            CGRect(x: 838.5, y: 1093, width: 59, height: 40),  // compact island
            CGRect(x: 663.5, y: 950, width: 185, height: 32),  // wide camera cutout
        ]
        for anchor in anchors {
            let metrics = NotchMorphMetrics(anchor: anchor, contentSize: CGSize(width: 349, height: 114))
            let headerCenter = metrics.contentTopInset
                + MenuBarPanelLayout.panelTopPadding + MenuBarPanelLayout.headerHeight / 2
            let housingCenter = metrics.housingOffset + metrics.housingSize.height / 2

            XCTAssertEqual(headerCenter, housingCenter, accuracy: 0.5, "\(anchor.size)")
            XCTAssertGreaterThanOrEqual(headerCenter - MenuBarPanelLayout.headerHeight / 2, 0,
                                        "The header stays inside the surface.")
        }
    }

    func testCompactIslandKeepsAnInsetFromDisplayTop() {
        let anchor = CGRect(x: 838.5, y: 1093, width: 59, height: 40)
        let metrics = NotchMorphMetrics(anchor: anchor, contentSize: CGSize(width: 316, height: 114))
        let expandedSurface = metrics.screenRect(fromSurfaceRect: metrics.surfaceRect(expandedFraction: 1))

        XCTAssertLessThan(expandedSurface.maxY, anchor.maxY)
    }

    func testAnimationSpeedScalesTheMorphTiming() {
        func height(after elapsed: Double, speed: Double) -> Double {
            var model = NotchMorphModel(animationSpeed: speed)
            model.target = 1
            model.advance(by: elapsed)
            return model.height.value
        }

        let slow = height(after: 0.12, speed: 0.5)
        let normal = height(after: 0.12, speed: 1)
        let fast = height(after: 0.12, speed: 2)

        XCTAssertLessThan(slow, normal)
        XCTAssertLessThan(normal, fast)

        var settled = NotchMorphModel(animationSpeed: 2)
        settled.target = 1
        settled.advance(by: 3)
        XCTAssertTrue(settled.isSettled, "Speed changes the duration, not the final shape.")
        XCTAssertEqual(settled.height.value, 1, accuracy: 0.001)
    }

    private func makePanel() -> NotchMenuBarPanel {
        let content = NSViewController()
        content.view = NSView(frame: CGRect(x: 0, y: 0, width: 349, height: 120))
        return NotchMenuBarPanel(anchor: CGRect(x: 663.5, y: 950, width: 185, height: 32), content: content)
    }

    func testOnlyAPointerLeftCloseCanBeReversedByHover() {
        let left = makePanel()
        left.present(size: CGSize(width: 349, height: 120))
        left.dismiss(animated: true, reason: .pointerLeft) {}
        XCTAssertTrue(left.canReopenOnHover)

        let dismissed = makePanel()
        dismissed.present(size: CGSize(width: 349, height: 120))
        dismissed.dismiss(animated: true, reason: .dismissed) {}
        XCTAssertFalse(dismissed.canReopenOnHover, "Escape or a click elsewhere is not undone by hovering.")

        left.dismiss(animated: true, reason: .dismissed) {}
        XCTAssertFalse(left.canReopenOnHover)
        left.detachContent(); dismissed.detachContent()
    }

    func testSizeChangedWhileClosingIsUsedWhenThePanelReopens() {
        let panel = makePanel()
        panel.present(size: CGSize(width: 349, height: 120))
        panel.dismiss(animated: true, reason: .pointerLeft) {}
        panel.resize(to: CGSize(width: 349, height: 260))
        XCTAssertEqual(panel.contentSize.height, 120, "The closing shape keeps the size it folds from.")
        panel.reopen()
        XCTAssertEqual(panel.contentSize.height, 260)
        panel.detachContent()
    }
}
