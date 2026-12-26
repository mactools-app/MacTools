import AppKit
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class AutoHideMenuBarPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        AutoHideMenuBarPluginProvider(context: context)
    }
}

@MainActor
private struct AutoHideMenuBarPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [AutoHideMenuBarPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class AutoHideMenuBarPlugin: MacToolsPlugin, PluginActionProviding, PluginActionPermissionProviding {
    var panelItems: [PluginPanelItem] {
        let state = rowState
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: rowDescriptor, state: state,
                 action: { [weak self] in self?.handleAction($0) }),
            .iconWidget(
                id: "quick-control",
                title: localization.string("action.hide.title", defaultValue: "隐藏菜单栏"),
                systemImage: metadata.iconName,
                control: .toggle,
                state: state,
                menuActionBehavior: rowDescriptor.menuActionBehavior,
                action: { [weak self] in self?.handleAction($0) }
            ),
        ]
    }

    private enum ActionID: String {
        case setEnabled = "set-enabled"
        case setMode = "set-mode"
        case toggle = "toggle"
    }

    private enum ValidatedAction {
        case toggle
        case setMode(MenuBarAutoHideMode)
    }

    private enum ActionValidationResult {
        case valid(ValidatedAction)
        case unknownAction
        case invalidParameters
    }

    private enum PermissionID {
        static let automation = "automation"
    }
    var metadata: PluginMetadata {
        PluginMetadata(
            id: "auto-hide-menu-bar",
            title: localization.string("metadata.title", defaultValue: "自动隐藏菜单栏"),
            iconName: "menubar.rectangle",
            iconTint: Color(nsColor: .systemIndigo),
            order: 42,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "自动隐藏菜单栏，提供更完整的屏幕显示空间"
            )
        )
    }

    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .switch,
        menuActionBehavior: .keepPresented
    )

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools", category: "AutoHideMenuBarPlugin")
    private let controller: any MenuBarAutoHideControlling
    private let localization: PluginLocalization

    private var mode: MenuBarAutoHideMode
    private var isActive = true
    private var lastErrorMessage: String?

    init(
        controller: (any MenuBarAutoHideControlling)? = nil,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.localization = localization
        self.controller = controller ?? MenuBarAutoHideController(localization: localization)
        self.mode = (try? self.controller.read()) ?? .never
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: modeTitle(mode),
            isOn: mode.hidesAnywhere,
            isEnabled: isActive,
            isAvailable: true,
            detail: nil,
            errorMessage: lastErrorMessage
        )
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        [
            PluginPermissionRequirement(
                id: PermissionID.automation,
                kind: .automation,
                title: localization.string("permission.automation.title", defaultValue: "自动化"),
                description: localization.string(
                    "permission.automation.description",
                    defaultValue: "切换菜单栏自动隐藏时需要控制系统事件。"
                )
            ),
        ]
    }
    var shortcutDefinitions: [PluginShortcutDefinition] { [] }

    private var sharedActionKeywords: [String] {
        [
            metadata.title,
            metadata.defaultDescription,
            localization.string("action.hide.title", defaultValue: "隐藏菜单栏"),
            localization.string("action.show.title", defaultValue: "显示菜单栏"),
            "menu bar",
            "menubar",
            "auto-hide",
            "autohide",
            "hide menu bar",
            "show menu bar",
            "菜单栏",
        ]
    }

    var actionDefinitions: [ActionDefinition] {
        let baseKeywords = sharedActionKeywords
        return [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle.rawValue),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: baseKeywords + ["toggle", "切换"],
                systemImage: metadata.iconName,
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled.rawValue),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: baseKeywords + ["enable", "disable", "开启", "关闭"],
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(
                        id: "enabled",
                        title: metadata.title,
                        kind: .boolean
                    ),
                ],
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setMode.rawValue),
                title: localization.string("action.setMode.title", defaultValue: "Set Menu Bar Visibility"),
                description: localization.string(
                    "action.setMode.description",
                    defaultValue: "Choose when macOS automatically hides the menu bar."
                ),
                keywords: baseKeywords + [
                    localization.string("action.setMode.title", defaultValue: "Set Menu Bar Visibility"),
                    localization.string(
                        "action.setMode.description",
                        defaultValue: "Choose when macOS automatically hides the menu bar."
                    ),
                    "visibility",
                    "always",
                    "desktop",
                    "full screen",
                    "never",
                    "显示方式",
                ] + MenuBarAutoHideMode.allCases.map(modeTitle),
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(
                        id: "mode",
                        title: localization.string("parameter.mode.title", defaultValue: "Visibility"),
                        kind: .string
                    ),
                ],
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
        ]
    }

    var actionCatalogEntries: [ActionCatalogEntry] {
        [
            ActionCatalogEntry(
                reference: toggleActionReference,
                title: mode.hidesAnywhere
                    ? localization.string("action.show.title", defaultValue: "显示菜单栏")
                    : localization.string("action.hide.title", defaultValue: "隐藏菜单栏"),
                subtitle: modeTitle(mode),
                presentationState: mode.hidesAnywhere ? .active : .inactive
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: true),
                title: localization.string("action.hide.title", defaultValue: "隐藏菜单栏")
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: false),
                title: localization.string("action.show.title", defaultValue: "显示菜单栏")
            ),
        ] + MenuBarAutoHideMode.allCases.map { candidate in
            ActionCatalogEntry(
                reference: modeReference(candidate),
                title: modeTitle(candidate),
                presentationState: mode == candidate ? .active : .inactive
            )
        }
    }

    func activate(context: PluginRuntimeContext) {
        let wasActive = isActive
        isActive = true
        let modeChanged = syncModeFromController()
        if !wasActive || modeChanged {
            onStateChange?()
        }
    }

    func deactivate(reason: PluginDeactivationReason) {
        guard isActive else { return }
        isActive = false
        lastErrorMessage = nil
    }

    func refresh() {
        guard isActive else { return }
        if syncModeFromController() {
            onStateChange?()
        }
    }

    func handleAction(_ action: PluginPanelAction) {
        guard isActive, case let .setSwitch(isEnabled) = action else {
            return
        }

        _ = setMode(isEnabled ? .always : .never)
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(
            isGranted: false,
            footnote: permissionID == PermissionID.automation
                ? localization.string(
                    "permission.automation.footnote",
                    defaultValue: "macOS 会在首次使用时请求自动化授权。"
                )
                : nil,
            statusText: permissionID == PermissionID.automation
                ? localization.string("permission.automation.status", defaultValue: "按需确认")
                : nil,
            statusSystemImage: permissionID == PermissionID.automation ? "cursorarrow.click.2" : nil,
            statusTone: permissionID == PermissionID.automation ? .neutral : nil
        )
    }

    func handlePermissionAction(id: String) {
        guard id == PermissionID.automation else { return }
        requestPermissionGuidance?(PermissionID.automation)
    }
    func permissionRequirementIDs(for actionKey: ActionKey) -> [String] {
        actionID(for: actionKey) == nil ? [] : [PermissionID.automation]
    }
    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        switch validateAction(for: reference) {
        case .valid:
            guard isActive else {
                return .unavailable(PluginKitLocalization.actionUnavailable)
            }
            return .available
        case .unknownAction:
            return .unavailable(PluginKitLocalization.actionUnavailable)
        case .invalidParameters:
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        let action: ValidatedAction
        switch validateAction(for: invocation.reference) {
        case let .valid(validated):
            action = validated
        case .unknownAction:
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionUnavailable) }
        case .invalidParameters:
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
        }
        guard isActive else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionUnavailable) }
        }
        return ActionExecutionHandle { [weak self] in
            guard let self, !Task.isCancelled else { return .cancelled }
            guard self.isActive else {
                return .failed(message: PluginKitLocalization.actionUnavailable)
            }
            let requestedMode: MenuBarAutoHideMode
            switch action {
            case .toggle:
                do {
                    requestedMode = try self.controller.read().hidesAnywhere ? .never : .always
                } catch {
                    let message = self.recordFailure(error, syncMode: false)
                    return .failed(message: message)
                }
            case let .setMode(mode):
                requestedMode = mode
            }
            if let errorMessage = self.setMode(requestedMode) {
                return .failed(message: errorMessage)
            }
            return .succeeded()
        }
    }

    private func actionID(for key: ActionKey) -> ActionID? {
        guard key.providerID == metadata.id else { return nil }
        return ActionID(rawValue: key.actionID)
    }

    private func validateAction(for reference: ActionReference) -> ActionValidationResult {
        guard let actionID = actionID(for: reference.key) else {
            return .unknownAction
        }
        guard reference.schemaVersion == 1 else {
            return .invalidParameters
        }
        switch actionID {
        case .toggle:
            guard reference.parameters.entries.isEmpty else {
                return .invalidParameters
            }
            return .valid(.toggle)
        case .setEnabled:
            guard reference.parameters.entries.count == 1,
                  case let .boolean(value)? = reference.parameters["enabled"] else {
                return .invalidParameters
            }
            return .valid(.setMode(value ? .always : .never))
        case .setMode:
            guard reference.parameters.entries.count == 1,
                  case let .string(rawMode)? = reference.parameters["mode"],
                  let parsedMode = MenuBarAutoHideMode(rawValue: rawMode) else {
                return .invalidParameters
            }
            return .valid(.setMode(parsedMode))
        }
    }

    private func actionReference(enabled: Bool) -> ActionReference {
        ActionReference(
            key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled.rawValue),
            parameters: try! ActionParameterSet(["enabled": .boolean(enabled)])
        )
    }

    private var toggleActionReference: ActionReference {
        ActionReference(key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle.rawValue))
    }

    private func modeReference(_ mode: MenuBarAutoHideMode) -> ActionReference {
        ActionReference(
            key: ActionKey(providerID: metadata.id, actionID: ActionID.setMode.rawValue),
            parameters: try! ActionParameterSet(["mode": .string(mode.rawValue)])
        )
    }

    private func modeTitle(_ mode: MenuBarAutoHideMode) -> String {
        switch mode {
        case .always: localization.string("mode.always", defaultValue: "Always")
        case .desktopOnly: localization.string("mode.desktopOnly", defaultValue: "On Desktop Only")
        case .fullScreenOnly: localization.string("mode.fullScreenOnly", defaultValue: "In Full Screen Only")
        case .never: localization.string("mode.never", defaultValue: "Never")
        }
    }

    private var toggleFailedMessage: String {
        localization.string("error.toggleFailed", defaultValue: "切换菜单栏自动隐藏失败")
    }

    private func errorMessage(for error: Error) -> String {
        let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? toggleFailedMessage : description
    }

    private func syncModeFromController() -> Bool {
        guard let latestMode = try? controller.read(), latestMode != mode else {
            return false
        }
        mode = latestMode
        return true
    }

    @discardableResult
    private func recordFailure(_ error: Error, syncMode: Bool) -> String {
        let message = errorMessage(for: error)
        logger.error("Failed to update menu bar auto-hide: \(message, privacy: .public)")
        lastErrorMessage = message
        if syncMode {
            _ = syncModeFromController()
        }
        onStateChange?()
        return message
    }

    @discardableResult
    private func setMode(_ requestedMode: MenuBarAutoHideMode) -> String? {
        do {
            try controller.setMode(requestedMode)
        } catch {
            return recordFailure(error, syncMode: true)
        }
        do {
            let observedMode = try controller.read()
            mode = observedMode
            guard observedMode == requestedMode else {
                return recordFailure(MenuBarAutoHideError.updateFailed(restored: false), syncMode: false)
            }
            lastErrorMessage = nil
            onStateChange?()
            return nil
        } catch {
            return recordFailure(error, syncMode: false)
        }
    }

}
