import AppKit
import ApplicationServices
import MacToolsPluginKit
import SwiftUI

public final class MenuBarMirrorPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        MirrorProvider(context: context)
    }
}

@MainActor
private struct MirrorProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] { [MenuBarMirrorPlugin(context: context)] }
}

@MainActor
final class MenuBarMirrorPlugin: MacToolsPlugin, PluginActionProviding, PluginActionPermissionProviding,
    PluginActionShortcutSettingsProviding, PluginSettingsPresenting, PluginSettingsSearchProviding,
    DisplayTopologyRefreshing, AccessibilityPermissionRefreshing {
    private enum ID {
        static let plugin = "menu-bar-mirror"
        static let toggle = "toggle-panel"
        static let accessibility = "accessibility"
        static let recording = "screen-recording"
    }

    private let panel: MirrorPanelController
    private let localization: PluginLocalization
    private let granted: (String) -> Bool
    private var active = false
    var onStateChange: (() -> Void)?
    var requestSettingsPresentation: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    init(context: PluginRuntimeContext, granted: @escaping (String) -> Bool = {
        $0 == ID.accessibility ? AXIsProcessTrusted() : CGPreflightScreenCaptureAccess()
    }) {
        panel = MirrorPanelController(context: context)
        localization = panel.localization
        self.granted = granted
        panel.permissionsLost = { [weak self] in self?.onStateChange?() }
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: ID.plugin,
            title: localization.string("metadata.title", defaultValue: "菜单栏镜像"),
            iconName: "menubar.rectangle",
            iconTint: .blue,
            order: 13,
            defaultDescription: localization.string("metadata.description", defaultValue: "在浮动面板中查看和操作菜单栏项目。")
        )
    }

    private var toggleTitle: String { localization.string("toggle", defaultValue: "显示或隐藏菜单栏镜像") }
    private var openTitle: String { localization.string("open", defaultValue: "打开") }
    private var shortcutsTitle: String { localization.string("shortcuts", defaultValue: "快捷键") }
    private var searchKeywords: [String] {
        [metadata.title, "Menu Bar Mirror", "menu bar", "status icons", "菜单栏镜像"]
    }
    private var actionKey: ActionKey { ActionKey(providerID: ID.plugin, actionID: ID.toggle) }

    private var missingPermission: String? {
        [ID.accessibility, ID.recording].first { !granted($0) }
    }

    private func permissionMessage(_ id: String) -> String {
        id == ID.accessibility
            ? localization.string("needsAccessibility", defaultValue: "请在设置中允许辅助功能访问。")
            : localization.string("needsRecording", defaultValue: "请在设置中允许屏幕录制。")
    }

    var panelItems: [PluginPanelItem] {
        let message = missingPermission.map(permissionMessage)
        let title = message == nil ? openTitle : localization.string("setup", defaultValue: "设置…")
        let state = PluginPanelRowState(subtitle: message ?? metadata.defaultDescription, isOn: false, isEnabled: true,
                                        isAvailable: true, detail: nil, errorMessage: nil)
        let action: (PluginPanelAction) -> Void = { [weak self] value in
            if case .invokeAction("execute") = value { _ = self?.toggle(showSettings: true) }
        }
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: PluginPanelRowDescriptor(controlStyle: .button,
                     menuActionBehavior: .dismissBeforeHandling, buttonTitle: title),
                 state: state, action: action),
            .iconWidget(id: "quick-control", title: metadata.title, systemImage: metadata.iconName,
                        control: .button, state: state, menuActionBehavior: .dismissBeforeHandling, action: action),
        ]
    }

    var settingsPage: PluginSettingsPage? {
        .form(description: metadata.defaultDescription, sections: [
            PluginSettingsSection(id: "panel", rows: [
                PluginSettingsRow(
                    id: ID.toggle,
                    title: toggleTitle,
                    systemImage: metadata.iconName,
                    keywords: searchKeywords + [metadata.defaultDescription, openTitle, "floating panel"],
                    control: .action(title: openTitle, role: .normal)
                )
            ])
        ])
    }

    var settingsSearchEntries: [PluginSettingsSearchEntry] {
        [
            PluginSettingsSearchEntry(
                id: PluginActionShortcutSettingsConfiguration.settingsSearchEntryID,
                title: shortcutsTitle,
                description: toggleTitle,
                keywords: searchKeywords + ["shortcut", "hotkey"],
                systemImage: actionShortcutSettingsConfiguration.systemImage
            ),
        ]
    }

    func handleSettingsAction(_ action: PluginSettingsAction) {
        if case .invoke(ID.toggle) = action { _ = toggle() }
    }

    var actionShortcutSettingsConfiguration: PluginActionShortcutSettingsConfiguration {
        PluginActionShortcutSettingsConfiguration(
            title: shortcutsTitle, actionIDs: [ID.toggle]
        )
    }

    var actionDefinitions: [ActionDefinition] {
        [ActionDefinition(key: actionKey, title: toggleTitle, description: metadata.defaultDescription,
                          keywords: searchKeywords,
                          systemImage: metadata.iconName, externalInvocationPolicy: .unavailable,
                          capabilities: [.foregroundInteractive, .opensInterface])]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard reference.key == actionKey, reference.schemaVersion == 1 else {
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
        if let missingPermission { return .unavailable(permissionMessage(missingPermission)) }
        return .available
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        guard invocation.reference.key == actionKey, invocation.reference.schemaVersion == 1 else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
        }
        return ActionExecutionHandle { [weak self] in
            guard let self else { return .failed(message: PluginKitLocalization.actionUnavailable) }
            guard self.toggle() else {
                return .failed(message: self.missingPermission.map(self.permissionMessage)
                    ?? PluginKitLocalization.actionUnavailable)
            }
            return .succeeded()
        }
    }

    private func toggle(showSettings: Bool = false) -> Bool {
        guard active else { return false }
        if let missing = missingPermission {
            panel.invalidate()
            requestPermissionGuidance?(missing)
            if showSettings { requestSettingsPresentation?() }
            return false
        }
        return panel.toggle()
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        [
            PluginPermissionRequirement(id: ID.accessibility, kind: .accessibility,
                title: localization.string("accessibility", defaultValue: "辅助功能"),
                description: localization.string("accessibility.help", defaultValue: "用于识别菜单栏项目并转发点击。")),
            PluginPermissionRequirement(id: ID.recording, kind: .screenRecording,
                title: localization.string("screen", defaultValue: "屏幕录制"),
                description: localization.string("screen.help", defaultValue: "仅在面板打开时读取菜单栏图像，图像不会保存。")),
        ]
    }

    func permissionRequirementIDs(for actionKey: ActionKey) -> [String] {
        actionKey == self.actionKey ? [ID.accessibility, ID.recording] : []
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(isGranted: granted(permissionID), footnote: nil)
    }

    func handlePermissionAction(id: String) {
        let pane: String
        switch id {
        case ID.accessibility: pane = "Privacy_Accessibility"
        case ID.recording:
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
            pane = "Privacy_ScreenCapture"
        default: return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
        refresh()
    }

    func refreshDisplayTopology() { panel.refreshTopology() }
    func refreshAccessibilityPermission() { refresh() }
    func refresh() {
        if !granted(ID.accessibility) || !granted(ID.recording) { panel.invalidate() }
        onStateChange?()
    }

    func activate(context: PluginRuntimeContext) { active = true }
    func deactivate(reason: PluginDeactivationReason) {
        active = false
        panel.invalidate()
    }
}
