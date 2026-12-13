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
            return SelectedTextCaptureResult(
                text: nil,
                strategyID: strategyID,
                sourceApplicationBundleID: context.frontmostApplicationBundleID,
                failureReason: localization.string("capture.error.permissionRequired", defaultValue: "需要辅助功能授权")
            )
        }

        guard let focus = await Self.readFocus(context, includingSelection: true) else {
            // Never send Command-C when focus is uncertain or the target is unresponsive.
            var interrupted = SelectedTextCaptureResult.missing(localization: localization)
            interrupted.allowsFallback = false
            return interrupted
        }
        return SelectedTextCaptureResult(
            text: focus.text,
            strategyID: strategyID,
            sourceApplicationBundleID: context.frontmostApplicationBundleID,
            failureReason: focus.text == nil
                ? localization.string("capture.error.missingSelection", defaultValue: "未找到选中文本")
                : nil,
            fallbackFocus: focus.identity
        )
    }

    private enum ReadFailure: Error { case unresponsive, selectionChanged }

    private struct FocusResult: Sendable {
        let identity: SelectionFocus
        let text: String?
    }

    static func hasKeyboardFocus(_ context: SelectedTextCaptureContext) async -> Bool {
        guard let original = context.fallbackFocus else { return false }
        return await readFocus(context, includingSelection: false)?.identity == original
    }

    private static func readFocus(_ context: SelectedTextCaptureContext, includingSelection: Bool) async -> FocusResult? {
        guard let pid = context.frontmostApplicationProcessIdentifier, pid > 0,
              !Task.isCancelled, context.isStillFrontmost else { return nil }
        let deadline = ContinuousClock.now + .seconds(1)

        @Sendable func read() throws -> FocusResult {
            let element = try focusedElement(pid: pid)
            var selection: String?
            if includingSelection {
                selection = try readSelection(from: element, deadline: deadline)
                guard try CFEqual(element, focusedElement(pid: pid)) else { throw ReadFailure.selectionChanged }
            }
            return FocusResult(identity: SelectionFocus(element), text: selection)
        }

        let result: FocusResult?
        if pid == getpid() {
            // Same-process AX requests can invoke AppKit getters inline.
            result = try? read()
        } else {
            // Bound the wait for remote focus without changing the process-wide AX timeout.
            let (results, continuation) = AsyncStream<FocusResult>.makeStream()
            let worker = Task.detached(priority: .userInitiated) {
                defer { continuation.finish() }
                continuation.yield(try read())
            }
            let timeout = Task {
                try await Task.sleep(until: deadline, clock: .continuous)
                continuation.finish()
            }
            var iterator = results.makeAsyncIterator()
            result = await iterator.next()
            worker.cancel()
            timeout.cancel()
        }
        guard !Task.isCancelled, ContinuousClock.now < deadline, context.isStillFrontmost else { return nil }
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
