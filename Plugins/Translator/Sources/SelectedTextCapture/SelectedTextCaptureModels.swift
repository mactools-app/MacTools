import AppKit
import ApplicationServices
import Foundation
import MacToolsPluginKit

enum SelectedTextCaptureStrategyID: String, Equatable, Sendable {
    case accessibility
    case browserAppleScript
    case simulatedCopy
}

// Only the identity crosses tasks. Never use the retained AX reference for attribute reads.
struct SelectionFocus: Equatable, @unchecked Sendable {
    private let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

struct SelectedTextCaptureContext: Sendable {
    let frontmostApplicationBundleID: String?
    let frontmostApplicationLocalizedName: String?
    let frontmostApplicationProcessIdentifier: pid_t?
    var fallbackFocus: SelectionFocus?

    @MainActor var isStillFrontmost: Bool {
        guard let pid = frontmostApplicationProcessIdentifier else { return false }
        // AX can still report the external editor while a MacTools panel owns the keyboard.
        if pid != getpid(), let window = NSApp?.keyWindow, window.isKeyWindow,
           window.isVisible, window.styleMask.contains(.nonactivatingPanel) { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    init(
        frontmostApplicationBundleID: String? = nil,
        frontmostApplicationLocalizedName: String? = nil
    ) {
        self.frontmostApplicationBundleID = frontmostApplicationBundleID
        self.frontmostApplicationLocalizedName = frontmostApplicationLocalizedName
        frontmostApplicationProcessIdentifier = nil
    }

    init(frontmostApplication: NSRunningApplication?) {
        frontmostApplicationBundleID = frontmostApplication?.bundleIdentifier
        frontmostApplicationLocalizedName = frontmostApplication?.localizedName
        frontmostApplicationProcessIdentifier = frontmostApplication?.processIdentifier
    }
}

struct SelectedTextCaptureResult: Equatable, Sendable {
    let text: String?
    let strategyID: SelectedTextCaptureStrategyID?
    let sourceApplicationBundleID: String?
    let failureReason: String?
    var allowsFallback = true
    var fallbackFocus: SelectionFocus?

    static let missing = missing()

    static func missing(
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) -> SelectedTextCaptureResult {
        SelectedTextCaptureResult(
            text: nil,
            strategyID: nil,
            sourceApplicationBundleID: nil,
            failureReason: localization.string("capture.error.missingSelection", defaultValue: "未找到选中文本")
        )
    }
}

@MainActor
protocol SelectedTextCapturing {
    var strategyID: SelectedTextCaptureStrategyID { get }

    func capture(context: SelectedTextCaptureContext) async -> SelectedTextCaptureResult
}
