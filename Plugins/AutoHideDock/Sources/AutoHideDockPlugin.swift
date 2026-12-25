import AppKit
import CoreFoundation
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

protocol DockCommandRunning {
    func setDockAutohide(_ isEnabled: Bool) throws
}

struct ProcessDockCommandRunner: DockCommandRunning {
    private let localization: PluginLocalization

    init(localization: PluginLocalization = PluginLocalization(bundle: .main)) {
        self.localization = localization
    }

    private var toggleFailedMessage: String {
        localization.string(
            "error.toggleFailed",
            defaultValue: "切换 Dock 自动隐藏失败"
        )
    }

    func setDockAutohide(_ isEnabled: Bool) throws {
        let script = """
        tell application "System Events"
            tell dock preferences
                set autohide to \(isEnabled ? "true" : "false")
            end tell
        end tell
        """

        guard let appleScript = NSAppleScript(source: script) else {
            throw NSError(
                domain: "AutoHideDockPlugin",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: toggleFailedMessage]
            )
        }

        var error: NSDictionary?
        _ = appleScript.executeAndReturnError(&error)

        if let error {
            let message = (error[NSAppleScript.errorMessage] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(
                domain: "AutoHideDockPlugin",
                code: (error[NSAppleScript.errorNumber] as? Int) ?? 1,
                userInfo: [
                    NSLocalizedDescriptionKey: message?.isEmpty == false
                        ? message!
                        : toggleFailedMessage,
                ]
            )
        }
    }
}

public final class AutoHideDockPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        AutoHideDockPluginProvider(context: context)
    }
}

@MainActor
private struct AutoHideDockPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [AutoHideDockPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class AutoHideDockPlugin: MacToolsPlugin, PluginPanelCompactSwitchProviding, PluginActionProviding, PluginActionPermissionProviding {
    var compactSwitchItemIDs: Set<String> { ["control"] }

    var panelItems: [PluginPanelItem] {
        let state = rowState
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: rowDescriptor, state: state,
                 action: { [weak self] in self?.handleAction($0) }),
            .iconWidget(
                id: "quick-control",
                title: localization.string("action.hide.title", defaultValue: "隐藏程序坞"),
                systemImage: metadata.iconName,
                control: .toggle,
                state: state,
                menuActionBehavior: rowDescriptor.menuActionBehavior,
                action: { [weak self] in self?.handleAction($0) }
            ),
        ]
    }

    private enum ActionID {
        static let setEnabled = "set-enabled"
        static let toggle = "toggle"
    }
    private enum PermissionID {
        static let automation = "automation"
    }
    var metadata: PluginMetadata {
        PluginMetadata(
            id: "auto-hide-dock",
            title: localization.string("metadata.title", defaultValue: "自动隐藏程序坞"),
            iconName: "rectangle.bottomthird.inset.filled",
            iconTint: Color(nsColor: .systemBlue),
            order: 45,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "自动隐藏程序坞，提供更干净的桌面环境"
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

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools", category: "AutoHideDockPlugin")
    private let commandRunner: any DockCommandRunning
    private let stateReader: () -> Bool
    private let localization: PluginLocalization

    private var isActive = true
    private var isDockHidden: Bool
    private var lastErrorMessage: String?

    init(
        commandRunner: (any DockCommandRunning)? = nil,
        stateReader: @escaping () -> Bool = { AutoHideDockPlugin.readDockAutohideState() },
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.localization = localization
        self.commandRunner = commandRunner ?? ProcessDockCommandRunner(localization: localization)
        self.stateReader = stateReader
        self.isDockHidden = stateReader()
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: isDockHidden
                ? localization.string("panel.subtitle.enabled", defaultValue: "已开启")
                : localization.string("panel.subtitle.disabled", defaultValue: "已关闭"),
            isOn: isDockHidden,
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
                    defaultValue: "切换程序坞自动隐藏时需要控制系统事件。"
                )
            ),
        ]
    }
    var shortcutDefinitions: [PluginShortcutDefinition] { [] }

    var actionDefinitions: [ActionDefinition] {
        let title = localization.string("metadata.title", defaultValue: "自动隐藏程序坞")
        let description = localization.string(
            "metadata.description",
            defaultValue: "自动隐藏程序坞，提供更干净的桌面环境"
        )
        let hideTitle = localization.string("action.hide.title", defaultValue: "隐藏程序坞")
        let showTitle = localization.string("action.show.title", defaultValue: "显示程序坞")
        let baseKeywords = [
            title,
            description,
            hideTitle,
            showTitle,
            "Dock",
            "auto-hide",
            "autohide",
            "hide dock",
            "show dock",
            "程序坞",
            "隐藏",
            "显示",
        ]
        return [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle),
                title: title,
                description: description,
                keywords: baseKeywords + ["toggle", "切换"],
                systemImage: metadata.iconName,
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
                title: title,
                description: description,
                keywords: baseKeywords + ["set", "enabled", "enable", "disable", "开启", "关闭"],
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(
                        id: "enabled",
                        title: title,
                        kind: .boolean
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
                title: isDockHidden
                    ? localization.string("action.show.title", defaultValue: "显示程序坞")
                    : localization.string("action.hide.title", defaultValue: "隐藏程序坞"),
                subtitle: isDockHidden
                    ? localization.string("panel.subtitle.enabled", defaultValue: "已开启")
                    : localization.string("panel.subtitle.disabled", defaultValue: "已关闭"),
                presentationState: isDockHidden ? .active : .inactive
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: true),
                title: localization.string("action.hide.title", defaultValue: "隐藏程序坞")
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: false),
                title: localization.string("action.show.title", defaultValue: "显示程序坞")
            ),
        ]
    }

    func activate(context: PluginRuntimeContext) {
        isActive = true
        isDockHidden = stateReader()
    }

    func deactivate(reason: PluginDeactivationReason) {
        isActive = false
        lastErrorMessage = nil
    }

    func refresh() {
        guard isActive else { return }
        let latestState = stateReader()
        if latestState != isDockHidden {
            isDockHidden = latestState
            onStateChange?()
        }
    }

    func handleAction(_ action: PluginPanelAction) {
        guard isActive, case let .setSwitch(isEnabled) = action else {
            return
        }

        _ = setDockHidden(isEnabled)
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
        guard isActive, id == PermissionID.automation else { return }
        requestPermissionGuidance?(PermissionID.automation)
    }

    func permissionRequirementIDs(for actionKey: ActionKey) -> [String] {
        guard actionKey.providerID == metadata.id,
              actionKey.actionID == ActionID.toggle || actionKey.actionID == ActionID.setEnabled
        else {
            return []
        }
        return [PermissionID.automation]
    }

    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard isActive else {
            return .unavailable(PluginKitLocalization.actionUnavailable)
        }
        guard parseAction(for: reference) != nil else {
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
        return .available
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        ActionExecutionHandle { [weak self] in
            guard let self, !Task.isCancelled else { return .cancelled }
            guard self.isActive else {
                return .failed(message: PluginKitLocalization.actionUnavailable)
            }
            guard let action = self.parseAction(for: invocation.reference) else {
                return .failed(message: PluginKitLocalization.actionInvalidParameters)
            }
            let enabled: Bool
            switch action {
            case .toggle:
                enabled = !self.stateReader()
            case let .setEnabled(value):
                enabled = value
            }
            return self.setDockHidden(enabled)
        }
    }

    private enum ParsedAction: Equatable {
        case toggle
        case setEnabled(Bool)
    }

    private func parseAction(for reference: ActionReference) -> ParsedAction? {
        guard reference.key.providerID == metadata.id, reference.schemaVersion == 1 else {
            return nil
        }

        switch reference.key.actionID {
        case ActionID.toggle:
            guard reference.parameters == .empty else { return nil }
            return .toggle
        case ActionID.setEnabled:
            guard reference.parameters.entries.count == 1,
                  case let .boolean(value)? = reference.parameters["enabled"]
            else {
                return nil
            }
            return .setEnabled(value)
        default:
            return nil
        }
    }

    private func actionReference(enabled: Bool) -> ActionReference {
        ActionReference(
            key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
            parameters: try! ActionParameterSet(["enabled": .boolean(enabled)])
        )
    }

    private var toggleActionReference: ActionReference {
        ActionReference(key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle))
    }

    @discardableResult
    private func setDockHidden(_ isEnabled: Bool) -> ActionExecutionResult {
        do {
            try commandRunner.setDockAutohide(isEnabled)
            isDockHidden = isEnabled
            lastErrorMessage = nil
            onStateChange?()
            return .succeeded()
        } catch {
            let failureMessage = error.localizedDescription
            logger.error("Failed to update Dock auto-hide: \(failureMessage, privacy: .public)")
            lastErrorMessage = failureMessage
            isDockHidden = stateReader()
            onStateChange?()
            return .failed(message: failureMessage)
        }
    }

    private nonisolated static func readDockAutohideState() -> Bool {
        let domain = "com.apple.dock" as CFString
        _ = CFPreferencesAppSynchronize(domain)
        return (CFPreferencesCopyAppValue("autohide" as CFString, domain) as? NSNumber)?
            .boolValue ?? false
    }
}
