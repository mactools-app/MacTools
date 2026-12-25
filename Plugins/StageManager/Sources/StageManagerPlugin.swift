import AppKit
import CoreFoundation
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

enum StageManagerDefaults {
    static let windowManagerDomain = "com.apple.WindowManager"
    static let globallyEnabledKey = "GloballyEnabled"
}

protocol StageManagerCommandRunning {
    func setStageManagerEnabled(_ isEnabled: Bool) throws
}

struct DefaultsStageManagerCommandRunner: StageManagerCommandRunning {
    private let localization: PluginLocalization
    private let domain: String
    private let postNotification: () -> Void

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        domain: String = StageManagerDefaults.windowManagerDomain,
        postNotification: @escaping () -> Void = DefaultsStageManagerCommandRunner.postWindowManagerNotification
    ) {
        self.localization = localization
        self.domain = domain
        self.postNotification = postNotification
    }

    func setStageManagerEnabled(_ isEnabled: Bool) throws {
        let cfDomain = domain as CFString
        let cfKey = StageManagerDefaults.globallyEnabledKey as CFString

        guard !CFPreferencesAppValueIsForced(cfKey, cfDomain),
              let defaults = UserDefaults(suiteName: domain)
        else {
            throw preferencesUnavailableError()
        }

        defaults.set(isEnabled, forKey: StageManagerDefaults.globallyEnabledKey)

        guard CFPreferencesAppSynchronize(cfDomain),
              let persistedValue = (CFPreferencesCopyAppValue(cfKey, cfDomain) as? NSNumber)?.boolValue,
              persistedValue == isEnabled
        else {
            throw preferencesUnavailableError()
        }

        postNotification()
    }

    private func preferencesUnavailableError() -> NSError {
        NSError(
            domain: "StageManagerPlugin",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: localization.string(
                    "error.preferencesUnavailable",
                    defaultValue: "无法访问台前调度偏好设置"
                )
            ]
        )
    }

    private static func postWindowManagerNotification() {
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.apple.WindowManager.GloballyEnabled.changed"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

public final class StageManagerPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        StageManagerPluginProvider(context: context)
    }
}

@MainActor
private struct StageManagerPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [StageManagerPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class StageManagerPlugin: MacToolsPlugin, PluginActionProviding {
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
                control: .toggle,
                state: state,
                menuActionBehavior: descriptor.menuActionBehavior,
                action: { [weak self] in self?.handleAction($0) }
            ),
        ]
    }

    private enum ActionID {
        static let setEnabled = "set-enabled"
        static let toggle = "toggle"
    }

    private enum ResolvedAction {
        case toggle
        case setEnabled(Bool)
    }

    private enum ActionValidationResult {
        case valid(ResolvedAction)
        case rejected(String)
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "stage-manager",
            title: localization.string("metadata.title", defaultValue: "台前调度"),
            iconName: "sidebar.squares.leading",
            iconTint: Color(nsColor: .systemTeal),
            order: 48,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "开启台前调度，集中显示当前窗口并把其他窗口收纳到侧边"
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

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools", category: "StageManagerPlugin")
    private let commandRunner: any StageManagerCommandRunning
    private let stateReader: () -> Bool
    private let localization: PluginLocalization

    private var isActive = true
    private var isStageManagerEnabled: Bool
    private var lastErrorMessage: String?

    init(
        commandRunner: (any StageManagerCommandRunning)? = nil,
        stateReader: @escaping () -> Bool = { StageManagerPlugin.readStageManagerState() },
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.localization = localization
        self.commandRunner = commandRunner ?? DefaultsStageManagerCommandRunner(localization: localization)
        self.stateReader = stateReader
        self.isStageManagerEnabled = stateReader()
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: isStageManagerEnabled
                ? localization.string("panel.subtitle.enabled", defaultValue: "已开启")
                : localization.string("panel.subtitle.disabled", defaultValue: "已关闭"),
            isOn: isStageManagerEnabled,
            isEnabled: isActive,
            isAvailable: true,
            detail: nil,
            errorMessage: lastErrorMessage
        )
    }

    var permissionRequirements: [PluginPermissionRequirement] { [] }
    var shortcutDefinitions: [PluginShortcutDefinition] { [] }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: actionKeywords(extra: ["toggle", "switch"]),
                systemImage: metadata.iconName,
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: actionKeywords(extra: ["set", "enabled"]),
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(id: "enabled", title: metadata.title, kind: .boolean),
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
                title: isStageManagerEnabled
                    ? localization.string("action.disable.title", defaultValue: "关闭台前调度")
                    : localization.string("action.enable.title", defaultValue: "开启台前调度"),
                subtitle: isStageManagerEnabled
                    ? localization.string("panel.subtitle.enabled", defaultValue: "已开启")
                    : localization.string("panel.subtitle.disabled", defaultValue: "已关闭"),
                presentationState: isStageManagerEnabled ? .active : .inactive
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: true),
                title: "\(metadata.title) · \(localization.string("panel.subtitle.enabled", defaultValue: "已开启"))"
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: false),
                title: "\(metadata.title) · \(localization.string("panel.subtitle.disabled", defaultValue: "已关闭"))"
            ),
        ]
    }

    func activate(context: PluginRuntimeContext) {
        isActive = true
        isStageManagerEnabled = stateReader()
        lastErrorMessage = nil
        onStateChange?()
    }

    func deactivate(reason: PluginDeactivationReason) {
        isActive = false
        lastErrorMessage = nil
        onStateChange?()
    }

    func refresh() {
        guard isActive else {
            return
        }
        let latestState = stateReader()
        if latestState != isStageManagerEnabled {
            isStageManagerEnabled = latestState
            onStateChange?()
        }
    }

    func handleAction(_ action: PluginPanelAction) {
        guard isActive, case let .setSwitch(isEnabled) = action else {
            return
        }

        _ = setStageManagerEnabled(isEnabled)
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(isGranted: true, footnote: nil)
    }

    func handlePermissionAction(id: String) {}
    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        switch validateAction(for: reference) {
        case .valid:
            return .available
        case let .rejected(reason):
            return .unavailable(reason)
        }
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        switch validateAction(for: invocation.reference) {
        case let .rejected(reason):
            return ActionExecutionHandle { .failed(message: reason) }
        case let .valid(resolvedAction):
            return ActionExecutionHandle { [weak self] in
                guard let self, !Task.isCancelled else {
                    return .cancelled
                }
                guard self.isActive else {
                    return .failed(message: PluginKitLocalization.actionUnavailable)
                }
                let enabled: Bool
                switch resolvedAction {
                case .toggle:
                    enabled = !self.stateReader()
                case let .setEnabled(value):
                    enabled = value
                }
                if let errorMessage = self.setStageManagerEnabled(enabled) {
                    return .failed(message: errorMessage)
                }
                return .succeeded()
            }
        }
    }

    private func validateAction(for reference: ActionReference) -> ActionValidationResult {
        guard isActive else {
            return .rejected(PluginKitLocalization.actionUnavailable)
        }
        guard reference.key.providerID == metadata.id else {
            return .rejected(PluginKitLocalization.actionUnavailable)
        }
        guard reference.schemaVersion == 1 else {
            return .rejected(PluginKitLocalization.actionInvalidParameters)
        }
        switch reference.key.actionID {
        case ActionID.toggle:
            guard reference.parameters.entries.isEmpty else {
                return .rejected(PluginKitLocalization.actionInvalidParameters)
            }
            return .valid(.toggle)
        case ActionID.setEnabled:
            guard reference.parameters.entries.count == 1,
                  case let .boolean(value)? = reference.parameters["enabled"]
            else {
                return .rejected(PluginKitLocalization.actionInvalidParameters)
            }
            return .valid(.setEnabled(value))
        default:
            return .rejected(PluginKitLocalization.actionUnavailable)
        }
    }

    private func actionKeywords(extra: [String]) -> [String] {
        var seen = Set<String>()
        let candidates = [
            metadata.title,
            metadata.defaultDescription,
            localization.string("action.enable.title", defaultValue: "开启台前调度"),
            localization.string("action.disable.title", defaultValue: "关闭台前调度"),
            "Stage Manager",
            "stage",
            "manager",
            "window",
        ] + extra
        return candidates.filter { seen.insert($0).inserted }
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
    private func setStageManagerEnabled(_ isEnabled: Bool) -> String? {
        do {
            try commandRunner.setStageManagerEnabled(isEnabled)
            isStageManagerEnabled = isEnabled
            lastErrorMessage = nil
            onStateChange?()
            return nil
        } catch {
            let message = error.localizedDescription
            logger.error("Failed to update Stage Manager state: \(message, privacy: .public)")
            lastErrorMessage = message
            isStageManagerEnabled = stateReader()
            onStateChange?()
            return message
        }
    }

    private nonisolated static func readStageManagerState() -> Bool {
        let domain = StageManagerDefaults.windowManagerDomain as CFString
        _ = CFPreferencesAppSynchronize(domain)
        return (CFPreferencesCopyAppValue(
            StageManagerDefaults.globallyEnabledKey as CFString,
            domain
        ) as? NSNumber)?.boolValue ?? false
    }
}
