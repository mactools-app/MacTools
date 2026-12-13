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

        if let pid = context.frontmostApplicationProcessIdentifier, pid > 0, !Task.isCancelled {
            let worker = Task.detached(priority: .userInitiated) {
                Self.readSelection(pid: pid)
            }
            let selection = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            if let selection, !Task.isCancelled, context.isStillFrontmost {
                return SelectedTextCaptureResult(
                    text: selection.text,
                    strategyID: strategyID,
                    isEditable: selection.isEditable,
                    sourceApplicationBundleID: context.frontmostApplicationBundleID,
                    failureReason: nil
                )
            }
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
            isEditable: false,
            sourceApplicationBundleID: context.frontmostApplicationBundleID,
            failureReason: reason
        )
    }

    nonisolated static func readSelection(pid: pid_t) -> (text: String, isEditable: Bool)? {
        // Share a one-second budget across calls. A system-wide AX timeout would affect
        // every other plugin, so only configure the two elements owned by this read.
        let deadline = ContinuousClock.now + .seconds(1)
        func read(_ attribute: String, from element: AXUIElement) -> CFTypeRef? {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard !Task.isCancelled, remaining > .zero else { return nil }
            let parts = remaining.components
            let seconds = Float(parts.seconds) + Float(parts.attoseconds) / 1e18
            guard AXUIElementSetMessagingTimeout(element, seconds) == .success else { return nil }
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
                return nil
            }
            return value
        }

        let application = AXUIElementCreateApplication(pid)
        guard let focused = read(kAXFocusedUIElementAttribute, from: application),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        let text: String
        if let selected = read(kAXSelectedTextAttribute, from: element) as? String, !selected.isEmpty {
            text = selected
        } else {
            guard let range = selectedTextRange(read(kAXSelectedTextRangeAttribute, from: element)),
                  range.location >= 0, range.length > 0,
                  let value = read(kAXValueAttribute, from: element) as? String,
                  let selected = substring(in: value, utf16Range: range) else { return nil }
            text = selected
        }
        let role = read(kAXRoleAttribute, from: element) as? String
        return (text, role == kAXTextFieldRole || role == kAXTextAreaRole)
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
