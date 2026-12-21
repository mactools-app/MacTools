import Foundation
import OSLog

/// Debug-only diagnostics. Enabled with `MACTOOLS_WEB_MASK_DEBUG=1`; entries go
/// to the unified system log so they never touch the user's library, a
/// preferences backup, or a predictable temporary file.
enum WebMaskDiagnostics {
    static let isEnabled =
        ProcessInfo.processInfo.environment["MACTOOLS_WEB_MASK_DEBUG"] == "1"
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "WebMask"
    )

    /// Writes one entry to OSLog. No-op without the environment switch.
    static func log(_ message: String) {
        guard isEnabled else { return }
        logger.debug("\(message, privacy: .public)")
    }
}
