import XCTest
@testable import AutoHideMenuBarPlugin

@MainActor
final class MenuBarAutoHideControllerTests: XCTestCase {
    func testControllerWritesBothComponentsForEveryMode() throws {
        for mode in MenuBarAutoHideMode.allCases {
            var desktop = false
            var fullScreenVisible = false
            let controller = MenuBarAutoHideController(access: .init(
                readDesktopAutoHide: { desktop },
                readVisibleInFullScreen: { fullScreenVisible },
                writeDesktopAutoHide: { desktop = $0 },
                writeVisibleInFullScreen: { fullScreenVisible = $0 }
            ))
            try controller.setMode(mode)
            XCTAssertEqual(try controller.read(), mode)
        }
    }

    func testControllerRestoresBothComponentsAfterPartialFailure() {
        var desktop = true
        var fullScreenVisible = true
        var shouldFailDesktopWrite = true
        let controller = MenuBarAutoHideController(access: .init(
            readDesktopAutoHide: { desktop },
            readVisibleInFullScreen: { fullScreenVisible },
            writeDesktopAutoHide: {
                if shouldFailDesktopWrite {
                    shouldFailDesktopWrite = false
                    throw NSError(domain: "test", code: 1)
                }
                desktop = $0
            },
            writeVisibleInFullScreen: { fullScreenVisible = $0 }
        ))
        XCTAssertThrowsError(try controller.setMode(.always))
        XCTAssertEqual(try controller.read(), .desktopOnly)
    }

    func testControllerSurfacesUnderlyingWriteErrorWhenRollbackSucceeds() throws {
        let desktop = false
        var fullScreenVisible = true
        var desktopWrites = 0
        let denied = NSError(
            domain: "AutoHideMenuBarPlugin",
            code: -1743,
            userInfo: [NSLocalizedDescriptionKey: "Not authorized to send Apple events to System Events."]
        )
        let controller = MenuBarAutoHideController(access: .init(
            readDesktopAutoHide: { desktop },
            readVisibleInFullScreen: { fullScreenVisible },
            writeDesktopAutoHide: { _ in
                desktopWrites += 1
                throw denied
            },
            writeVisibleInFullScreen: { fullScreenVisible = $0 }
        ))

        XCTAssertThrowsError(try controller.setMode(.always)) { error in
            XCTAssertEqual(error.localizedDescription, "Not authorized to send Apple events to System Events.")
        }
        XCTAssertEqual(try controller.read(), .never)
        XCTAssertEqual(desktopWrites, 1)
    }

    func testControllerReportsUnrestoredErrorWhenRollbackAlsoFails() {
        let desktop = false
        var fullScreenVisible = true
        var fullScreenWrites = 0
        let controller = MenuBarAutoHideController(access: .init(
            readDesktopAutoHide: { desktop },
            readVisibleInFullScreen: { fullScreenVisible },
            writeDesktopAutoHide: { _ in
                throw NSError(domain: "AutoHideMenuBarPlugin", code: -1743)
            },
            writeVisibleInFullScreen: { value in
                fullScreenWrites += 1
                if fullScreenWrites == 1 {
                    fullScreenVisible = value
                } else {
                    throw NSError(domain: "AutoHideMenuBarPlugin", code: 2)
                }
            }
        ))

        XCTAssertThrowsError(try controller.setMode(.always)) { error in
            guard case MenuBarAutoHideError.updateFailed(restored: false) = error else {
                return XCTFail("Expected MenuBarAutoHideError.updateFailed(restored: false), got \(error)")
            }
        }
    }
}
