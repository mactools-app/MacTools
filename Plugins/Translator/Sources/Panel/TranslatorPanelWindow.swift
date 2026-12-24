import AppKit
import MacToolsPluginKit

@MainActor
final class TranslatorPanelWindow: NSPanel {
    var onEscape: (() -> Void)?
    var onCommandReturn: (() -> Void)?

    init(initialSize: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: PluginPanelPresentation.styleMask,
            backing: .buffered,
            defer: false
        )

        PluginPanelPresentation.configure(self)
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovableByWindowBackground = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        guard !hasMarkedTextInFirstResponder else { return }
        onEscape?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, !hasMarkedTextInFirstResponder {
            if Self.isCommandReturn(event) {
                onCommandReturn?()
                return true
            }
            if Self.isPlainEscape(event) {
                onEscape?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private var hasMarkedTextInFirstResponder: Bool {
        (firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    static func isPlainEscape(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53 else { return false }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        return modifiers.isEmpty
    }

    static func isCommandReturn(_ event: NSEvent) -> Bool {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        guard isReturn else { return false }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        return modifiers.contains(.command) && modifiers.isDisjoint(with: [.control, .option])
    }
}
