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
                failureReason: localization.string("capture.error.permissionRequired", defaultValue: "需要辅助功能授权"),
                failureKind: .permissionRequired
            )
        }

        guard let focus = await Self.readFocus(context, includingSelection: true) else {
            // Stop on a focus change, an unverified owner or a timeout.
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

    private static let readQueue = DispatchQueue(
        label: "MacTools.Translator.Accessibility", qos: .userInitiated, attributes: .concurrent
    )

    struct FocusResult: Sendable {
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

        @Sendable func read() -> FocusResult? {
            try? Reader(deadline: deadline).read(pid: pid, includingSelection: includingSelection)
        }

        let result: FocusResult?
        if pid == getpid() {
            // Same-process AX requests can invoke AppKit getters inline.
            result = read()
        } else {
            // A system-wide AX call can outlive our deadline. Keep blocking IPC off
            // Swift's cooperative pool and let other apps proceed independently.
            let (results, continuation) = AsyncStream<FocusResult>.makeStream()
            readQueue.async {
                defer { continuation.finish() }
                if let focus = read() { continuation.yield(focus) }
            }
            let timeout = Task {
                try await Task.sleep(until: deadline, clock: .continuous)
                continuation.finish()
            }
            var iterator = results.makeAsyncIterator()
            result = await iterator.next()
            timeout.cancel()
        }
        guard !Task.isCancelled, ContinuousClock.now < deadline, context.isStillFrontmost else { return nil }
        return result
    }

    struct Reader {
        private enum ReadFailure: Error { case unresponsive, selectionChanged }

        let deadline: ContinuousClock.Instant
        var copyAttribute: (AXUIElement, String) -> (AXError, CFTypeRef?) = { element, key in
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
            return (status, value)
        }

        func read(pid: pid_t, includingSelection: Bool) throws -> FocusResult {
            guard let element = try focusedElement(pid: pid) else {
                // Some apps only support Copy. The final focus check must also find
                // no field, never a different field or a different app.
                return FocusResult(identity: .unavailable, text: nil)
            }
            let text = includingSelection ? try selectedText(from: element) : nil
            if includingSelection {
                guard let current = try focusedElement(pid: pid), CFEqual(element, current) else {
                    throw ReadFailure.selectionChanged
                }
            }
            return FocusResult(identity: .element(element), text: text)
        }

        private func focusedElement(pid: pid_t) throws -> AXUIElement? {
            guard let field = try element(kAXFocusedUIElementAttribute) else {
                if let app = try element(kAXFocusedApplicationAttribute), owner(of: app) != pid {
                    throw ReadFailure.selectionChanged
                }
                return nil
            }
            guard let fieldPID = owner(of: field) else { throw ReadFailure.selectionChanged }
            if fieldPID == pid { return field }

            // WebKit may host the editor in another process. Its window must be
            // the foreground app's own focused window.
            guard let window = try element(kAXWindowAttribute, from: field),
                  owner(of: window) == pid,
                  let focused = try element(kAXFocusedWindowAttribute, from: AXUIElementCreateApplication(pid)),
                  owner(of: focused) == pid, CFEqual(window, focused) else {
                throw ReadFailure.selectionChanged
            }
            return field
        }

        private func owner(of element: AXUIElement) -> pid_t? {
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }
            return pid
        }

        private func element(_ key: String, from source: AXUIElement? = nil) throws -> AXUIElement? {
            guard let value = try attribute(key, from: source) else { return nil }
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { throw ReadFailure.selectionChanged }
            return (value as! AXUIElement)
        }

        private func attribute(_ key: String, from source: AXUIElement?) throws -> CFTypeRef? {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw ReadFailure.unresponsive }
            if let source {
                // Setting a timeout on the system-wide element would affect every plugin.
                let parts = remaining.components
                let seconds = Float(parts.seconds) + Float(parts.attoseconds) / 1e18
                guard AXUIElementSetMessagingTimeout(source, seconds) == .success else { return nil }
            }
            let (status, value) = copyAttribute(source ?? AXUIElementCreateSystemWide(), key)
            guard ContinuousClock.now < deadline else { throw ReadFailure.unresponsive }
            // An immediate cannotComplete can mean just this attribute is unavailable.
            switch status {
            case .success: return value
            case .failure where source != nil: return nil
            case .noValue, .attributeUnsupported, .notImplemented, .apiDisabled, .cannotComplete: return nil
            default: throw ReadFailure.selectionChanged
            }
        }

        private func selectedText(from element: AXUIElement) throws -> String? {
            if let selected = try attribute(kAXSelectedTextAttribute, from: element) as? String, !selected.isEmpty {
                return selected
            }
            guard let range = selectedTextRange(try attribute(kAXSelectedTextRangeAttribute, from: element)),
                  range.location >= 0, range.length > 0,
                  let value = try attribute(kAXValueAttribute, from: element) as? String else { return nil }
            guard let current = selectedTextRange(try attribute(kAXSelectedTextRangeAttribute, from: element)),
                  range.location == current.location, range.length == current.length else {
                throw ReadFailure.selectionChanged
            }
            return substring(in: value, utf16Range: range)
        }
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
