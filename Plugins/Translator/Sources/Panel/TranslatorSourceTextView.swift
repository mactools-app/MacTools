import AppKit
import SwiftUI

struct TranslatorSourceTextView: NSViewRepresentable {
    let text: String
    let sourceRevision: Int
    let placeholder: String
    let accessibilityLabel: String
    let isEditable: Bool
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let focusRequestID: UInt
    var currentFocusRequestID: (() -> UInt)? = nil
    @Binding var measuredHeight: CGFloat
    @Binding var isFocused: Bool
    let onTextChange: (String) -> Void
    let onSubmit: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let textView = TranslatorSourceNSTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.font = Self.editorFont
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0, height: minHeight)
        textView.autoresizingMask = [.width]

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 4
        textView.defaultParagraphStyle = paragraphStyle
        textView.typingAttributes = [
            .font: Self.editorFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraphStyle,
        ]

        textView.placeholderString = placeholder
        textView.setAccessibilityLabel(accessibilityLabel)
        textView.setAccessibilityIdentifier("mactools.translator.source")
        textView.isEditable = isEditable
        textView.isSelectable = true

        textView.onSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSubmit()
        }
        textView.onEscape = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onEscape()
        }
        textView.onFocusChange = { [weak coordinator = context.coordinator] focused in
            coordinator?.updateFocus(focused)
        }
        textView.onLayoutChange = { [weak coordinator = context.coordinator, weak textView] in
            guard let coordinator, let textView else { return }
            coordinator.reportHeight(for: textView)
        }

        scrollView.documentView = textView

        context.coordinator.applyInitialText(text, revision: sourceRevision, to: textView)
        context.coordinator.requestFocusIfNeeded(textView, requestID: focusRequestID)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? TranslatorSourceNSTextView else { return }

        if textView.placeholderString != placeholder {
            textView.placeholderString = placeholder
            textView.needsDisplay = true
        }
        textView.setAccessibilityLabel(accessibilityLabel)
        textView.isEditable = isEditable
        textView.minSize = NSSize(width: 0, height: minHeight)

        context.coordinator.applyExternalTextIfNeeded(text, revision: sourceRevision, to: textView)
        context.coordinator.reportHeight(for: textView)
        context.coordinator.requestFocusIfNeeded(textView, requestID: focusRequestID)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelPendingFocus()
    }

    static let editorFont: NSFont = .systemFont(ofSize: 15, weight: .regular)

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private static let maxFocusAttempts = 20
        private static let focusRetryDelay = Duration.milliseconds(20)

        var parent: TranslatorSourceTextView
        private var lastAppliedRevision: Int?
        private var isApplyingExternalText = false
        private var completedFocusRequestID: UInt = 0
        private var pendingFocusRequestID: UInt = 0
        private var focusTask: Task<Void, Never>?

        init(parent: TranslatorSourceTextView) {
            self.parent = parent
        }

        func applyInitialText(_ text: String, revision: Int, to textView: TranslatorSourceNSTextView) {
            isApplyingExternalText = true
            textView.string = text
            textView.scroll(.zero)
            textView.needsDisplay = true
            lastAppliedRevision = revision
            isApplyingExternalText = false
            reportHeight(for: textView)
        }

        func applyExternalTextIfNeeded(_ text: String, revision: Int, to textView: TranslatorSourceNSTextView) {
            guard revision != lastAppliedRevision else { return }

            isApplyingExternalText = true
            if textView.hasMarkedText() {
                textView.inputContext?.discardMarkedText()
                textView.unmarkText()
            }
            textView.string = text
            let length = (text as NSString).length
            textView.setSelectedRange(NSRange(location: length, length: 0))
            textView.scroll(.zero)
            textView.undoManager?.removeAllActions()
            textView.needsDisplay = true
            lastAppliedRevision = revision
            isApplyingExternalText = false
            reportHeight(for: textView)
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingExternalText,
                  let textView = notification.object as? TranslatorSourceNSTextView else {
                return
            }
            textView.needsDisplay = true
            reportHeight(for: textView)
            parent.onTextChange(textView.string)
        }

        func updateFocus(_ focused: Bool) {
            if parent.isFocused != focused {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.isFocused = focused
                }
            }
        }

        func reportHeight(for textView: TranslatorSourceNSTextView) {
            guard let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer else {
                return
            }
            if textView.bounds.width > 0 {
                textContainer.containerSize = NSSize(
                    width: textView.bounds.width,
                    height: CGFloat.greatestFiniteMagnitude
                )
            }
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let insets = textView.textContainerInset.height * 2
            let rawHeight = ceil(usedRect.height + insets)
            let clamped = min(max(rawHeight, parent.minHeight), parent.maxHeight)
            if abs(parent.measuredHeight - clamped) > 0.5 {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.measuredHeight = clamped
                }
            }
        }

        func requestFocusIfNeeded(_ textView: TranslatorSourceNSTextView, requestID: UInt) {
            guard requestID != 0 else {
                cancelPendingFocus()
                return
            }
            guard requestID != completedFocusRequestID,
                  requestID != pendingFocusRequestID else {
                return
            }
            focusTask?.cancel()
            pendingFocusRequestID = requestID
            focusTask = Task { @MainActor [weak self, weak textView] in
                guard let self, let textView else { return }
                for attempt in 0 ..< Self.maxFocusAttempts {
                    guard !Task.isCancelled,
                          pendingFocusRequestID == requestID,
                          (parent.currentFocusRequestID?() ?? requestID) == requestID else {
                        if pendingFocusRequestID == requestID {
                            pendingFocusRequestID = 0
                            focusTask = nil
                        }
                        return
                    }
                    if let window = textView.window, window.isVisible, window.isKeyWindow,
                       window.makeFirstResponder(textView) {
                        completedFocusRequestID = requestID
                        pendingFocusRequestID = 0
                        focusTask = nil
                        return
                    }
                    guard attempt + 1 < Self.maxFocusAttempts else { break }
                    if attempt == 0 {
                        await Task.yield()
                    } else {
                        try? await Task.sleep(for: Self.focusRetryDelay)
                    }
                }
                if pendingFocusRequestID == requestID {
                    pendingFocusRequestID = 0
                    focusTask = nil
                }
            }
        }

        func cancelPendingFocus() {
            focusTask?.cancel()
            focusTask = nil
            pendingFocusRequestID = 0
        }
    }
}

@MainActor
final class TranslatorSourceNSTextView: NSTextView {
    var placeholderString: String = ""
    var onSubmit: (() -> Void)?
    var onEscape: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    var onLayoutChange: (() -> Void)?
    private var suppressEscapeDuringKeyDown = false

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusChange?(true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onFocusChange?(false)
        }
        return resigned
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(frame.width - newSize.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged {
            onLayoutChange?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholderString.isEmpty else { return }
        let paragraphStyle = defaultParagraphStyle ?? NSParagraphStyle.default
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? TranslatorSourceTextView.editorFont,
            .foregroundColor: NSColor.placeholderTextColor,
            .paragraphStyle: paragraphStyle,
        ]
        let origin = NSPoint(
            x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0),
            y: textContainerOrigin.y
        )
        let drawRect = NSRect(
            x: origin.x,
            y: origin.y,
            width: max(0, bounds.width - origin.x),
            height: max(0, bounds.height - origin.y)
        )
        (placeholderString as NSString).draw(in: drawRect, withAttributes: attributes)
    }

    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            suppressEscapeDuringKeyDown = true
            defer { suppressEscapeDuringKeyDown = false }
            super.keyDown(with: event)
            return
        }
        if TranslatorPanelWindow.isPlainEscape(event) {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        guard !hasMarkedText(), !suppressEscapeDuringKeyDown else { return }
        onEscape?()
    }

    override func doCommand(by selector: Selector) {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            guard !hasMarkedText(), !suppressEscapeDuringKeyDown else { return }
            onEscape?()
            return
        }
        super.doCommand(by: selector)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }

        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])

        if !hasMarkedText(), TranslatorPanelWindow.isCommandReturn(event) {
            onSubmit?()
            return true
        }

        if modifiers == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v":
                guard isEditable else { return false }
                pasteAsPlainText(nil)
                return true
            case "c":
                copy(nil)
                return true
            case "x":
                guard isEditable else { return false }
                cut(nil)
                return true
            case "a":
                selectAll(nil)
                return true
            case "z":
                guard isEditable, undoManager?.canUndo == true else { return false }
                undoManager?.undo()
                return true
            default:
                break
            }
        } else if modifiers == [.command, .shift],
                  event.charactersIgnoringModifiers?.lowercased() == "z" {
            guard isEditable, undoManager?.canRedo == true else { return false }
            undoManager?.redo()
            return true
        }

        return super.performKeyEquivalent(with: event)
    }
}
