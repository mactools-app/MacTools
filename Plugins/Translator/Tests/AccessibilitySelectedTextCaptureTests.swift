import ApplicationServices
import Foundation
import XCTest
@testable import TranslatorPlugin

final class AccessibilitySelectedTextCaptureTests: XCTestCase {
    private typealias Reader = AccessibilitySelectedTextCapture.Reader

    func testRemoteEditorMustBelongToTheFocusedHostWindow() throws {
        let host = AXUIElementCreateApplication(getpid())
        let editor = AXUIElementCreateApplication(getppid())
        var focusedWindow: AXUIElement? = host
        let reader = Reader(deadline: .now + .seconds(1)) { _, key in
            switch key {
            case kAXFocusedUIElementAttribute: return (.success, editor)
            case kAXWindowAttribute: return (.success, host)
            case kAXFocusedWindowAttribute: return (.success, focusedWindow)
            case kAXSelectedTextAttribute: return (.success, "Web selection" as CFString)
            default: return (.noValue, nil)
            }
        }

        let result = try reader.read(pid: getpid(), includingSelection: true)
        XCTAssertEqual(result.text, "Web selection")
        XCTAssertEqual(result.identity, .element(editor))
        focusedWindow = editor
        XCTAssertThrowsError(try reader.read(pid: getpid(), includingSelection: true))
        focusedWindow = nil
        XCTAssertThrowsError(try reader.read(pid: getpid(), includingSelection: false))
    }

    func testImmediateCannotCompleteStillAllowsRangeReadWithinDeadline() throws {
        let field = AXUIElementCreateApplication(getpid())
        var range = CFRange(location: 4, length: 4)
        let value = AXValueCreate(.cfRange, &range)
        let reader = Reader(deadline: .now + .seconds(1)) { _, key in
            switch key {
            case kAXFocusedUIElementAttribute: return (.success, field)
            case kAXSelectedTextAttribute: return (.cannotComplete, nil)
            case kAXSelectedTextRangeAttribute: return (.success, value)
            case kAXValueAttribute: return (.success, "the text" as CFString)
            default: return (.noValue, nil)
            }
        }
        XCTAssertEqual(try reader.read(pid: getpid(), includingSelection: true).text, "text")
        let expired = Reader(deadline: .now, copyAttribute: reader.copyAttribute)
        XCTAssertThrowsError(try expired.read(pid: getpid(), includingSelection: true))
    }

    func testCopyFallbackDistinguishesMissingFieldFromChangedFocus() throws {
        let app = AXUIElementCreateApplication(getpid())
        var field: AXUIElement?
        var focusedApp = app
        let reader = Reader(deadline: .now + .seconds(1)) { _, key in
            switch key {
            case kAXFocusedUIElementAttribute: return field == nil ? (.attributeUnsupported, nil) : (.success, field)
            case kAXFocusedApplicationAttribute: return (.success, focusedApp)
            default: return (.cannotComplete, nil)
            }
        }
        let initial = try reader.read(pid: getpid(), includingSelection: true)
        XCTAssertNil(initial.text)
        XCTAssertEqual(initial.identity, .unavailable)
        XCTAssertEqual(try reader.read(pid: getpid(), includingSelection: false).identity, initial.identity)

        field = app
        let known = try reader.read(pid: getpid(), includingSelection: true)
        XCTAssertNil(known.text)
        XCTAssertNotEqual(known.identity, initial.identity)
        field = nil
        XCTAssertNotEqual(try reader.read(pid: getpid(), includingSelection: false).identity, known.identity)
        focusedApp = AXUIElementCreateApplication(getppid())
        XCTAssertThrowsError(try reader.read(pid: getpid(), includingSelection: false))
    }

    func testSubstringRejectsOverflowingUTF16Range() {
        let text = "selected"
        let range = CFRange(location: Int.max, length: Int.max)

        let result = AccessibilitySelectedTextCapture.substring(in: text, utf16Range: range)

        XCTAssertNil(result)
    }

    func testSubstringUsesUTF16OffsetsSafely() {
        let text = "Hi 👋 world"
        let start = text.utf16.distance(from: text.utf16.startIndex, to: text.firstIndex(of: "w")!.samePosition(in: text.utf16)!)
        let range = CFRange(location: start, length: 5)

        let result = AccessibilitySelectedTextCapture.substring(in: text, utf16Range: range)

        XCTAssertEqual(result, "world")
    }
}
