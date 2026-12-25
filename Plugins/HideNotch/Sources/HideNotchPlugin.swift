import Foundation
import SwiftUI
import MacToolsPluginKit

public final class HideNotchPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        HideNotchPluginProvider(context: context)
    }
}

@MainActor
private struct HideNotchPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [HideNotchPlugin(context: context)]
    }
}

@MainActor
final class HideNotchPlugin: MacToolsPlugin, PluginActionProviding {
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

    private enum ParameterID {
        static let enabled = "enabled"
    }

    private enum ResolvedAction: Equatable {
        case toggle
        case setEnabled(Bool)
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "hide-notch",
            title: localization.string("metadata.title", defaultValue: "隐藏刘海"),
            iconName: "rectangle.topthird.inset.filled",
            iconTint: Color(nsColor: .labelColor),
            order: 40,
            defaultDescription: localization.string("metadata.description", defaultValue: "自动遮挡刘海屏顶部区域")
        )
    }

    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .switch,
        menuActionBehavior: .keepPresented
    )

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let controller: HideNotchWallpaperControlling
    private let localization: PluginLocalization
    private var isActive = true

    init(
        context: PluginRuntimeContext = PluginRuntimeContext(pluginID: "hide-notch"),
        controller: HideNotchWallpaperControlling? = nil,
        localization: PluginLocalization? = nil
    ) {
        let localization = localization ?? PluginLocalization(bundle: context.resourceBundle)
        self.localization = localization
        self.controller = controller ?? HideNotchController(
            maskManager: HideNotchDesktopMaskManager(localization: localization),
            context: context,
            localization: localization
        )
        self.controller.onStateChange = { [weak self] in
            self?.onStateChange?()
        }
    }

    var rowState: PluginPanelRowState {
        let snapshot = controller.snapshot()

        if !snapshot.hasSupportedDisplay {
            let subtitle = snapshot.isEnabled
                ? localization.string("panel.subtitle.enabled", defaultValue: "已开启")
                : noSupportedDisplayMessage

            return PluginPanelRowState(
                subtitle: subtitle,
                isOn: snapshot.isEnabled,
                isEnabled: false,
                isAvailable: true,
                detail: nil,
                errorMessage: snapshot.errorMessage
            )
        }

        let subtitle: String
        if snapshot.isEnabled {
            subtitle = localization.string("panel.subtitle.enabled", defaultValue: "已开启")
        } else if snapshot.isProcessing {
            subtitle = localization.string("panel.subtitle.closing", defaultValue: "正在关闭")
        } else {
            subtitle = metadata.defaultDescription
        }

        return PluginPanelRowState(
            subtitle: subtitle,
            isOn: snapshot.isEnabled,
            isEnabled: isActive && !snapshot.isProcessing,
            isAvailable: true,
            detail: nil,
            errorMessage: snapshot.errorMessage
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
                keywords: actionKeywords(extra: ["toggle", "切换"]),
                systemImage: metadata.iconName,
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: actionKeywords(extra: ["enable", "disable", "on", "off", "开启", "关闭"]),
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(id: ParameterID.enabled, title: metadata.title, kind: .boolean),
                ],
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
        ]
    }

    var actionCatalogEntries: [ActionCatalogEntry] {
        let isEnabled = controller.snapshot().isEnabled
        return [
            ActionCatalogEntry(
                reference: toggleActionReference,
                title: isEnabled
                    ? localization.string("action.disable.title", defaultValue: "显示刘海")
                    : localization.string("action.enable.title", defaultValue: "隐藏刘海"),
                subtitle: isEnabled
                    ? localization.string("panel.subtitle.enabled", defaultValue: "已开启")
                    : metadata.defaultDescription,
                presentationState: isEnabled ? .active : .inactive
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: true),
                title: "\(metadata.title) · \(localization.string("panel.subtitle.enabled", defaultValue: "已开启"))"
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: false),
                title: "\(metadata.title) · \(localization.string("panel.subtitle.closing", defaultValue: "正在关闭"))"
            ),
        ]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard let action = resolveAction(for: reference) else {
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
        if let reason = unavailabilityReason(for: action, snapshot: controller.snapshot()) {
            return .unavailable(reason)
        }
        return .available
    }

    func activate(context: PluginRuntimeContext) {
        isActive = true
        if let concreteController = controller as? HideNotchController {
            concreteController.activate()
        } else {
            controller.refresh()
        }
        onStateChange?()
    }

    func deactivate(reason: PluginDeactivationReason) {
        isActive = false
        (controller as? HideNotchController)?.deactivate(reason: reason)
    }

    func refresh() {
        guard isActive else {
            return
        }
        controller.refresh()
    }

    func handleAction(_ action: PluginPanelAction) {
        guard isActive, case let .setSwitch(isEnabled) = action else {
            return
        }

        Task { @MainActor [weak self] in
            guard let self, self.isActive else { return }
            _ = await controller.setEnabledAndWait(isEnabled)
            onStateChange?()
        }
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        guard let action = resolveAction(for: invocation.reference) else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
        }
        if let reason = unavailabilityReason(for: action, snapshot: controller.snapshot()) {
            return ActionExecutionHandle { .failed(message: reason) }
        }
        return ActionExecutionHandle { [weak self] in
            guard let self else {
                return .cancelled
            }
            let snapshot = self.controller.snapshot()
            if let reason = self.unavailabilityReason(for: action, snapshot: snapshot) {
                return .failed(message: reason)
            }
            let targetEnabled = self.targetEnabled(for: action, snapshot: snapshot)
            let result = await self.controller.setEnabledAndWait(targetEnabled)
            self.onStateChange?()
            switch result {
            case .succeeded:
                return .succeeded()
            case let .failed(message):
                return .failed(message: message)
            }
        }
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(isGranted: true, footnote: nil)
    }

    func handlePermissionAction(id: String) {}
    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    private var noSupportedDisplayMessage: String {
        localization.string(
            "panel.subtitle.noSupportedDisplay",
            defaultValue: "未检测到刘海屏"
        )
    }

    private func resolveAction(for reference: ActionReference) -> ResolvedAction? {
        guard reference.key.providerID == metadata.id,
              reference.schemaVersion == 1
        else {
            return nil
        }

        switch reference.key.actionID {
        case ActionID.toggle:
            guard reference.parameters == .empty else {
                return nil
            }
            return .toggle
        case ActionID.setEnabled:
            guard reference.parameters.entries.count == 1,
                  case let .boolean(value)? = reference.parameters[ParameterID.enabled]
            else {
                return nil
            }
            return .setEnabled(value)
        default:
            return nil
        }
    }

    private func targetEnabled(for action: ResolvedAction, snapshot: HideNotchSnapshot) -> Bool {
        switch action {
        case .toggle:
            return !snapshot.isEnabled
        case let .setEnabled(value):
            return value
        }
    }

    private func unavailabilityReason(
        for action: ResolvedAction,
        snapshot: HideNotchSnapshot
    ) -> String? {
        guard isActive else {
            return PluginKitLocalization.actionUnavailable
        }
        let targetEnabled = targetEnabled(for: action, snapshot: snapshot)
        if !snapshot.hasSupportedDisplay && (targetEnabled || !snapshot.isEnabled) {
            return noSupportedDisplayMessage
        }
        if snapshot.isProcessing {
            return localization.string("panel.subtitle.closing", defaultValue: "正在关闭")
        }
        return nil
    }

    private func actionKeywords(extra: [String]) -> [String] {
        let candidates = [
            metadata.title,
            metadata.defaultDescription,
            localization.string("action.enable.title", defaultValue: "隐藏刘海"),
            localization.string("action.disable.title", defaultValue: "显示刘海"),
            "Hide Notch",
            "Show Notch",
            "notch",
            "menu bar",
            "display",
            "刘海",
            "刘海屏",
            "遮挡刘海",
            "菜单栏",
        ] + extra
        var seen: Set<String> = []
        return candidates.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func actionReference(enabled: Bool) -> ActionReference {
        ActionReference(
            key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
            parameters: try! ActionParameterSet([ParameterID.enabled: .boolean(enabled)])
        )
    }

    private var toggleActionReference: ActionReference {
        ActionReference(key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle))
    }
}

extension HideNotchPlugin: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    var onPersistentPreferencesChange: (() -> Void)? {
        get { (controller as? any PluginPersistentPreferencesChangeSignaling)?.onPersistentPreferencesChange }
        set { (controller as? any PluginPersistentPreferencesChangeSignaling)?.onPersistentPreferencesChange = newValue }
    }
    func makePortablePreferencesBackup() -> Data? {
        (controller as? any PluginPortablePreferencesProviding)?.makePortablePreferencesBackup()
    }
    func restorePortablePreferences(from data: Data) { _ = restorePortablePreferencesReportingResult(from: data) }
    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        (controller as? any PluginPortablePreferencesRestorationReporting)?.restorePortablePreferencesReportingResult(from: data) ?? false
    }
}
