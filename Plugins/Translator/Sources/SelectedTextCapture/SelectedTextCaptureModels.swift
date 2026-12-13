import AppKit
import Foundation
import MacToolsPluginKit

enum SelectedTextCaptureStrategyID: String, Equatable, Sendable {
    case accessibility
    case browserAppleScript
    case simulatedCopy
}

struct SelectedTextCaptureContext: Sendable {
    let frontmostApplicationBundleID: String?
    let frontmostApplicationLocalizedName: String?
    let frontmostApplicationProcessIdentifier: pid_t?

    @MainActor var isStillFrontmost: Bool {
        guard let pid = frontmostApplicationProcessIdentifier else { return false }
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
    let isEditable: Bool
    let sourceApplicationBundleID: String?
    let failureReason: String?
    var allowsFallback = true

    static let missing = missing()

    static func missing(
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) -> SelectedTextCaptureResult {
        SelectedTextCaptureResult(
            text: nil,
            strategyID: nil,
            isEditable: false,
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
