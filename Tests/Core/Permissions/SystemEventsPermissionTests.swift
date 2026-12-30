import CoreServices
import XCTest
import MacToolsPluginKit
@testable import MacTools

@MainActor
final class SystemEventsPermissionTests: XCTestCase {
    func testOnlyMenuBarAutomationUsesTheSystemEventsGrant() {
        XCTAssertTrue(SystemEventsPermission.matches(pluginID: "auto-hide-menu-bar", permissionID: "automation"))
        XCTAssertFalse(SystemEventsPermission.matches(pluginID: "auto-hide-menu-bar", permissionID: "accessibility"))
        XCTAssertFalse(SystemEventsPermission.matches(pluginID: "appearance", permissionID: "automation"))
    }

    func testDeniedAccessUsesSettingsAndCanRecoverAfterAnExternalChange() async {
        let permission = SystemEventsPermission()
        let fallback = PluginPermissionState(isGranted: false, footnote: nil, statusTone: .neutral)
        XCTAssertTrue(permission.status.canRequest)
        await permission.update(request: true, determine: { _ in
            .init(result: OSStatus(errAEEventNotPermitted))
        }) {}
        XCTAssertFalse(permission.status.canRequest)
        let denied = permission.status.presentation(fallback: fallback)
        XCTAssertFalse(denied.isGranted)
        XCTAssertNil(denied.statusTone)

        await permission.update(request: false, determine: { request in
            XCTAssertFalse(request)
            return .init(result: OSStatus(noErr))
        }) {}
        XCTAssertTrue(permission.status.presentation(fallback: fallback).isGranted)
        XCTAssertFalse(permission.status.canRequest)
    }

    func testClickDuringPassiveCheckRequestsOnceAndKeepsFailuresRetryable() async {
        let permission = SystemEventsPermission()
        var prompts = 0
        await permission.update(request: false, determine: { request in
            if request {
                prompts += 1
                return .unavailable
            }
            for _ in 0..<2 {
                await permission.update(request: true, determine: { _ in
                    XCTFail("The passive check should finish first")
                    return .granted
                }) {}
            }
            return .init(result: OSStatus(errAEEventWouldRequireUserConsent))
        }) {}
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(permission.status, .unavailable)
        XCTAssertTrue(permission.status.canRequest)
    }
}
