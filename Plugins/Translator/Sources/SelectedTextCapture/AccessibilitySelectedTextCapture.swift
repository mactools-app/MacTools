import ApplicationServices
import Foundation
import MacToolsPluginKit

struct AccessibilitySelectedTextCapture: SelectedTextCapturing {
    let strategyID: SelectedTextCaptureStrategyID = .accessibility
    private let localization: PluginLocalization

    init(localization: PluginLocalization = PluginLocalization(bundle: .main)) {
        self.localization = localization
    }

    func capture(context: SelectedTextCaptureContext) async -> SelectedTextCaptureResult {
        guard AccessibilityCheck.isTrusted() else {
            return failure(
                context: context,
                reason: localization.string("capture.error.permissionRequired", defaultValue: "需要辅助功能授权")
            )
        }

        guard case .focused(let selection) = await Self.readFocus(context, includingSelection: true) else {
            // Never send Command-C when focus is uncertain or the target is unresponsive.
            var interrupted = SelectedTextCaptureResult.missing(localization: localization)
            interrupted.allowsFallback = false
            return interrupted
        }
        if let selection {
            return SelectedTextCaptureResult(
                text: selection,
                strategyID: strategyID,
                sourceApplicationBundleID: context.frontmostApplicationBundleID,
                failureReason: nil
            )
        }

        return failure(
            context: context,
            reason: localization.string("capture.error.missingSelection", defaultValue: "未找到选中文本")
        )
    }

    private func failure(context: SelectedTextCaptureContext, reason: String) -> SelectedTextCaptureResult {
        SelectedTextCaptureResult(
            text: nil,
            strategyID: strategyID,
            sourceApplicationBundleID: context.frontmostApplicationBundleID,
            failureReason: reason
        )
    }

    private enum ReadFailure: Error { case unresponsive, selectionChanged }
    private enum FocusResult: Sendable {
        case focused(String?)
        case interrupted
    }

    static func hasKeyboardFocus(_ context: SelectedTextCaptureContext) async -> Bool {
        if case .focused = await readFocus(context, includingSelection: false) { return true }
        return false
    }

    // The system-wide element's messaging timeout affects every plugin. Bound our
    // wait instead, and discard a late reply without letting it trigger a fallback.
    private static func readFocus(_ context: SelectedTextCaptureContext, includingSelection: Bool) async -> FocusResult {
        guard let pid = context.frontmostApplicationProcessIdentifier, pid > 0,
              !Task.isCancelled, context.isStillFrontmost else { return .interrupted }
        let deadline = ContinuousClock.now + .seconds(1)
        let (results, continuation) = AsyncStream<FocusResult>.makeStream()
        let worker = Task.detached(priority: .userInitiated) {
            defer { continuation.finish() }
            let element = try focusedElement(pid: pid)
            var selection: String?
            if includingSelection {
                selection = try readSelection(from: element, deadline: deadline)
                guard try CFEqual(element, focusedElement(pid: pid)) else { return }
            }
            continuation.yield(.focused(selection))
        }
        let timeout = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            continuation.finish()
        }
        defer {
            worker.cancel()
            timeout.cancel()
        }
        var iterator = results.makeAsyncIterator()
        guard let result = await iterator.next(), !Task.isCancelled, ContinuousClock.now < deadline,
              context.isStillFrontmost else { return .interrupted }
        return result
    }

    private nonisolated static func focusedElement(pid: pid_t) throws -> AXUIElement {
        // A nonactivating panel can own keyboard focus while the editor stays frontmost.
        try Task.checkCancellation()
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &value
        ) == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw ReadFailure.selectionChanged
        }
        let element = value as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else {
            throw ReadFailure.selectionChanged
        }
        return element
    }

    private nonisolated static func readSelection(
        from element: AXUIElement,
        deadline: ContinuousClock.Instant
    ) throws -> String? {
        func read(_ attribute: String) throws -> CFTypeRef? {
            let remaining = ContinuousClock.now.duration(to: deadline)
            try Task.checkCancellation()
            guard remaining > .zero else { throw ReadFailure.unresponsive }
            let parts = remaining.components
            let seconds = Float(parts.seconds) + Float(parts.attoseconds) / 1e18
            guard AXUIElementSetMessagingTimeout(element, seconds) == .success else { return nil }
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            guard status != .cannotComplete, ContinuousClock.now < deadline else { throw ReadFailure.unresponsive }
            return status == .success ? value : nil
        }

        if let selected = try read(kAXSelectedTextAttribute) as? String, !selected.isEmpty {
            return selected
        }

        guard let range = selectedTextRange(try read(kAXSelectedTextRangeAttribute)),
              range.location >= 0, range.length > 0,
              let value = try read(kAXValueAttribute) as? String else { return nil }
        guard let current = selectedTextRange(try read(kAXSelectedTextRangeAttribute)),
              range.location == current.location, range.length == current.length else {
            throw ReadFailure.selectionChanged
        }
        // A stable AX range can still be unusable with the field's reported value.
        return substring(in: value, utf16Range: range)
    }

    nonisolated static func substring(in value: String, utf16Range selectedRange: CFRange) -> String? {
        let utf16View = value.utf16
        let location = selectedRange.location
        let length = selectedRange.length

        guard location >= 0,
              length > 0,
              location <= utf16View.count,
              length <= utf16View.count - location else {
            return nil
        }

        let upperOffset = location + length
        let utf16Lower = utf16View.index(utf16View.startIndex, offsetBy: location)
        let utf16Upper = utf16View.index(utf16View.startIndex, offsetBy: upperOffset)

        guard let lower = String.Index(utf16Lower, within: value),
              let upper = String.Index(utf16Upper, within: value) else {
            return nil
        }

        return String(value[lower..<upper])
    }

    private nonisolated static func selectedTextRange(_ value: CFTypeRef?) -> CFRange? {
        guard let axValue = value,
              CFGetTypeID(axValue) == AXValueGetTypeID() else {
            return nil
        }

        let typedValue = axValue as! AXValue
        guard AXValueGetType(typedValue) == .cfRange else {
            return nil
        }

        var range = CFRange()
        guard AXValueGetValue(typedValue, .cfRange, &range) else {
            return nil
        }

        return range
    }
}
