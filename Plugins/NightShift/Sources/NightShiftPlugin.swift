import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class NightShiftPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        NightShiftPluginProvider(context: context)
    }
}

@MainActor
private struct NightShiftPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [NightShiftPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class NightShiftPlugin: MacToolsPlugin, PluginPanelCompactSwitchProviding, PluginActionProviding {
    var compactSwitchItemIDs: Set<String> { ["control"] }

    var panelItems: [PluginPanelItem] {
        let state = rowState
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: rowDescriptor, state: state,
                 action: { [weak self] in self?.handleAction($0) }),
            .iconWidget(
                id: "quick-control",
                title: localization.string("metadata.title", defaultValue: metadata.title),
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

    private enum ResolvedAction {
        case toggle
        case setEnabled(Bool)
    }

    private enum ErrorState {
        case toggleFailed
    }
    var metadata: PluginMetadata {
        PluginMetadata(
            id: "night-shift",
            title: localization.string("metadata.title", defaultValue: "夜览"),
            iconName: "lamp.floor",
            iconTint: Color(nsColor: .systemOrange),
            order: 35,
            defaultDescription: localization.string("metadata.description", defaultValue: "降低蓝光，使屏幕颜色更暖")
        )
    }

    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .switch,
        menuActionBehavior: .keepPresented
    )

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools", category: "NightShiftPlugin")
    private let localization: PluginLocalization
    private let controller: any NightShiftControlling
    private var observedEnabled: Bool?
    private var lastErrorState: ErrorState?

    private var isSupported: Bool {
        observedEnabled != nil
    }

    private var isEnabled: Bool {
        observedEnabled ?? false
    }

    private var unsupportedSubtitle: String {
        localization.string("panel.subtitle.unsupported", defaultValue: "不支持")
    }

    private var statusSubtitle: String {
        guard isSupported else {
            return unsupportedSubtitle
        }
        return isEnabled
            ? localization.string("panel.subtitle.enabled", defaultValue: "已开启")
            : localization.string("panel.subtitle.disabled", defaultValue: "已关闭")
    }

    private var toggleFailedMessage: String {
        localization.string("error.toggleFailed", defaultValue: "切换夜览失败")
    }

    private var lastErrorMessage: String? {
        switch lastErrorState {
        case .toggleFailed:
            toggleFailedMessage
        case nil:
            nil
        }
    }

    init(
        controller: any NightShiftControlling = CBNightShiftController(),
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.localization = localization
        self.controller = controller
        self.observedEnabled = controller.observedStatus()
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: statusSubtitle,
            isOn: isEnabled,
            isEnabled: isSupported,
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
                title: localization.string("metadata.title", defaultValue: "夜览"),
                description: localization.string("metadata.description", defaultValue: "降低蓝光，使屏幕颜色更暖"),
                keywords: actionKeywords(extra: ["toggle", "切换"]),
                systemImage: metadata.iconName,
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
                title: localization.string("metadata.title", defaultValue: "夜览"),
                description: localization.string(
                    "metadata.description",
                    defaultValue: "降低蓝光，使屏幕颜色更暖"
                ),
                keywords: actionKeywords(extra: ["enable", "disable", "on", "off", "开启", "关闭"]),
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(
                        id: "enabled",
                        title: localization.string("metadata.title", defaultValue: "夜览"),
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
                title: isEnabled
                    ? localization.string("action.disable.title", defaultValue: "停用夜览")
                    : localization.string("action.enable.title", defaultValue: "启用夜览"),
                subtitle: statusSubtitle,
                presentationState: isEnabled ? .active : .inactive
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: true),
                title: localization.string("action.enable.title", defaultValue: "启用夜览")
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: false),
                title: localization.string("action.disable.title", defaultValue: "停用夜览")
            ),
        ]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard resolvedAction(for: reference) != nil else {
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
        guard controller.observedStatus() != nil else {
            return .unavailable(unsupportedSubtitle)
        }
        return .available
    }

    func refresh() {
        updateObservedStatus(controller.observedStatus())
    }

    func handleAction(_ action: PluginPanelAction) {
        guard case let .setSwitch(enable) = action else { return }
        _ = setNightShift(enable)
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(isGranted: true, footnote: nil)
    }

    func handlePermissionAction(id: String) {}
    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        guard let resolvedAction = resolvedAction(for: invocation.reference) else {
            return ActionExecutionHandle {
                .failed(message: PluginKitLocalization.actionInvalidParameters)
            }
        }
        return ActionExecutionHandle { [weak self] in
            guard let self else {
                return .cancelled
            }
            switch resolvedAction {
            case .toggle:
                guard let currentStatus = self.controller.observedStatus() else {
                    self.updateObservedStatus(nil)
                    return .failed(message: self.unsupportedSubtitle)
                }
                return self.applyNightShift(!currentStatus)
            case let .setEnabled(value):
                return self.setNightShift(value)
            }
        }
    }

    // MARK: - Private

    private func resolvedAction(for reference: ActionReference) -> ResolvedAction? {
        guard reference.key.providerID == metadata.id,
              reference.schemaVersion == 1 else {
            return nil
        }
        switch reference.key.actionID {
        case ActionID.toggle:
            guard reference.parameters.entries.isEmpty else {
                return nil
            }
            return .toggle
        case ActionID.setEnabled:
            guard reference.parameters.entries.count == 1,
                  case let .boolean(value)? = reference.parameters["enabled"] else {
                return nil
            }
            return .setEnabled(value)
        default:
            return nil
        }
    }

    private func actionKeywords(extra: [String]) -> [String] {
        let candidates = [
            metadata.title,
            metadata.defaultDescription,
            localization.string("action.enable.title", defaultValue: "启用夜览"),
            localization.string("action.disable.title", defaultValue: "停用夜览"),
            "Night Shift",
            "blue light",
            "warm",
            "color temperature",
            "display",
            "夜览",
            "护眼",
            "蓝光",
            "暖色",
            "色温",
        ] + extra

        var seen: Set<String> = []
        var result: [String] = []
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else {
                continue
            }
            result.append(trimmed)
        }
        return result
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

    private func updateObservedStatus(_ status: Bool?) {
        let clearError = status == nil
        let shouldClearError = clearError && lastErrorState != nil
        guard status != observedEnabled || shouldClearError else {
            return
        }
        observedEnabled = status
        if clearError {
            lastErrorState = nil
        }
        onStateChange?()
    }

    @discardableResult
    private func setNightShift(_ enable: Bool) -> ActionExecutionResult {
        guard controller.observedStatus() != nil else {
            updateObservedStatus(nil)
            return .failed(message: unsupportedSubtitle)
        }
        return applyNightShift(enable)
    }

    private func applyNightShift(_ enable: Bool) -> ActionExecutionResult {
        let writeSucceeded = controller.setEnabled(enable)
        let currentStatus = controller.observedStatus()
        if writeSucceeded, currentStatus == enable {
            observedEnabled = enable
            lastErrorState = nil
            onStateChange?()
            return .succeeded()
        }

        logger.error("Failed to \(enable ? "enable" : "disable", privacy: .public) Night Shift")
        observedEnabled = currentStatus
        lastErrorState = currentStatus == nil ? nil : .toggleFailed
        onStateChange?()
        return .failed(message: currentStatus == nil ? unsupportedSubtitle : toggleFailedMessage)
    }
}


@MainActor
extension NightShiftPlugin: PluginVoiceQueryProviding {
    var voiceQueries: [PluginVoiceQuery] {
        [.init(id: "night-shift-state", title: metadata.title, description: "Fresh Night Shift enabled state. Unavailable hardware is reported as unavailable, never disabled.")]
    }
    func readVoiceQuery(id: String) async throws -> String {
        guard id == "night-shift-state" else { throw CocoaError(.featureUnsupported) }
        guard let enabled = controller.observedStatus() else { throw CocoaError(.featureUnsupported) }
        let value: [String: Any] = ["sampledAt": Date.now.ISO8601Format(), "enabled": enabled]
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }
}
