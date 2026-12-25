import Foundation
import AppKit
import SwiftUI
import OSLog
import MacToolsPluginKit

public final class ClipboardClearPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        ClipboardClearPluginProvider(context: context)
    }
}

@MainActor
private struct ClipboardClearPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [ClipboardClearPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class ClipboardClearPlugin: MacToolsPlugin, PluginActionProviding {
    var panelItems: [PluginPanelItem] {
        let state = rowState
        let descriptor = rowDescriptor
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: descriptor, state: state,
                 action: { [weak self] in self?.handleAction($0) }),
            .iconWidget(
                id: "quick-control",
                title: localization.string("metadata.title", defaultValue: metadata.title),
                systemImage: metadata.iconName,
                control: .button,
                state: state,
                menuActionBehavior: descriptor.menuActionBehavior,
                action: { [weak self] in self?.handleAction($0) }
            ),
        ]
    }

    static let pluginID = "clipboard-clear"
    static let pluginOrder: Int = 120

    private enum ActionID {
        static let clear = "clear"
    }

    private let localization: PluginLocalization
    private let hasContentsProvider: () -> Bool
    private let clearContentsHandler: () -> Void
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "ClipboardClearPlugin"
    )
    private var isActive = true
    private var activationGeneration: UInt64 = 0
    private var canClearClipboard = false
    private var didFailLastClear = false

    var metadata: PluginMetadata {
        PluginMetadata(
            id: ClipboardClearPlugin.pluginID,
            title: localization.string("metadata.title", defaultValue: "清空剪贴板"),
            iconName: "trash",
            iconTint: .accentColor,
            order: ClipboardClearPlugin.pluginOrder,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "一键清空当前剪贴板内容"
            )
        )
    }

    let rowDescriptor: PluginPanelRowDescriptor

    init(
        pasteboard: NSPasteboard = .general,
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        hasContentsProvider: (() -> Bool)? = nil,
        clearContentsHandler: (() -> Void)? = nil
    ) {
        self.localization = localization
        self.hasContentsProvider = hasContentsProvider ?? {
            Self.hasClipboardContents(in: pasteboard)
        }
        self.clearContentsHandler = clearContentsHandler ?? {
            pasteboard.clearContents()
        }
        self.rowDescriptor = PluginPanelRowDescriptor(
            controlStyle: .button,
            menuActionBehavior: .dismissBeforeHandling,
            buttonTitleProvider: { localization.string("panel.button.clear", defaultValue: "清空") }
        )
        canClearClipboard = self.hasContentsProvider()
    }

    var permissionRequirements: [PluginPermissionRequirement] { [] }
    var shortcutDefinitions: [PluginShortcutDefinition] { [] }
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.clear),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: clearActionKeywords,
                systemImage: metadata.iconName,
                risk: .confirmationRequired,
                confirmation: ActionConfirmation(
                    title: metadata.title,
                    message: metadata.defaultDescription,
                    confirmButtonTitle: localization.string("panel.button.clear", defaultValue: "清空")
                ),
                externalInvocationPolicy: .confirmAlways,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
        ]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        if let validationFailure = validationFailureMessage(for: reference) {
            return .unavailable(validationFailure)
        }
        guard isActive else {
            return .unavailable(PluginKitLocalization.actionUnavailable)
        }
        return hasContentsProvider()
            ? .available
            : .unavailable(emptyClipboardMessage)
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: metadata.defaultDescription,
            isOn: false,
            isEnabled: isActive && canClearClipboard,
            isAvailable: true,
            detail: nil,
            errorMessage: lastErrorMessage
        )
    }

    func handleAction(_ action: PluginPanelAction) {
        guard isActive else { return }
        if case .invokeAction(let controlID) = action, controlID == "execute" {
            guard hasContentsProvider() else {
                updateEmptyPasteboardState()
                return
            }
            _ = clearClipboard()
        }
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        if let validationFailure = validationFailureMessage(for: invocation.reference) {
            return ActionExecutionHandle { .failed(message: validationFailure) }
        }
        guard isActive else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionUnavailable) }
        }
        let expectedGeneration = activationGeneration
        return ActionExecutionHandle { [weak self] in
            guard let self, !Task.isCancelled else {
                return .cancelled
            }
            guard self.isActive, self.activationGeneration == expectedGeneration else {
                return .failed(message: PluginKitLocalization.actionUnavailable)
            }
            return self.performCanonicalClear()
        }
    }

    func activate(context _: PluginRuntimeContext) {
        let wasActive = isActive
        let hadError = didFailLastClear
        isActive = true
        didFailLastClear = false
        syncPasteboardState(forceNotify: !wasActive || hadError)
    }

    func deactivate(reason _: PluginDeactivationReason) {
        guard isActive else { return }
        isActive = false
        activationGeneration &+= 1
        didFailLastClear = false
        onStateChange?()
    }

    func refresh() {
        guard isActive else { return }
        syncPasteboardState(forceNotify: false)
    }

    func permissionState(for permissionID: String) -> PluginPermissionState { PluginPermissionState(isGranted: false, footnote: nil) }
    func handlePermissionAction(id: String) {}
    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    private var lastErrorMessage: String? {
        didFailLastClear ? clearFailedMessage : nil
    }

    private var clearActionKeywords: [String] {
        var seen = Set<String>()
        let candidates = [
            metadata.title,
            metadata.defaultDescription,
            "clipboard",
            "pasteboard",
            "clear",
            "clear clipboard",
            "empty",
            "wipe",
            "剪贴板",
            "剪貼板",
            "剪貼簿",
            "清空剪贴板",
            "清除剪贴板",
        ]
        return candidates.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    private var emptyClipboardMessage: String {
        localization.string("action.unavailable.empty", defaultValue: "剪贴板为空。")
    }

    private var clearFailedMessage: String {
        localization.string("error.clearFailed", defaultValue: "无法清空剪贴板。")
    }

    private func validationFailureMessage(for reference: ActionReference) -> String? {
        guard reference.key.providerID == metadata.id,
              reference.key.actionID == ActionID.clear
        else {
            return PluginKitLocalization.actionUnavailable
        }
        guard reference.schemaVersion == 1,
              reference.parameters == .empty
        else {
            return PluginKitLocalization.actionInvalidParameters
        }
        return nil
    }

    private func performCanonicalClear() -> ActionExecutionResult {
        guard hasContentsProvider() else {
            updateEmptyPasteboardState()
            return .failed(message: emptyClipboardMessage)
        }
        return clearClipboard()
    }

    private func updateEmptyPasteboardState() {
        let didChange = canClearClipboard || didFailLastClear
        canClearClipboard = false
        didFailLastClear = false
        if didChange {
            onStateChange?()
        }
    }

    private func syncPasteboardState(forceNotify: Bool) {
        let hasContents = hasContentsProvider()
        let didChange = canClearClipboard != hasContents
        canClearClipboard = hasContents
        let clearedError = !hasContents && didFailLastClear
        if clearedError {
            didFailLastClear = false
        }

        if forceNotify || didChange || clearedError {
            onStateChange?()
        }
    }

    @discardableResult
    private func clearClipboard() -> ActionExecutionResult {
        clearContentsHandler()
        let hasContents = hasContentsProvider()
        canClearClipboard = hasContents
        didFailLastClear = hasContents
        onStateChange?()
        if hasContents {
            logger.error("Clipboard still contains items after clear request")
            return .failed(message: clearFailedMessage)
        }
        logger.info("Clipboard cleared")
        return .succeeded()
    }

    nonisolated private static func hasClipboardContents(in pasteboard: NSPasteboard) -> Bool {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else {
            return false
        }

        return items.contains { !$0.types.isEmpty }
    }
}
