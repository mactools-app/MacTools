import AppKit
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class SystemPowerPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        SystemPowerPluginProvider(context: context)
    }
}

@MainActor
private struct SystemPowerPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [SystemPowerPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class SystemPowerPlugin:
    MacToolsPlugin, PluginActionProviding, PluginActionPermissionProviding {
    var panelItems: [PluginPanelItem] {
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: rowDescriptor, state: rowState,
                 action: { [weak self] in self?.handleAction($0) }),
        ]
    }

    static let pluginID = "system-power"
    private static let actionSchemaVersion = 1

    private enum PermissionID {
        static let automation = "automation"
    }

    private enum ActionReferenceValidation {
        case valid(SystemPowerOperation)
        case unknownAction
        case invalidParameters
    }

    private enum LastError: Equatable {
        case automationDenied
        case operationFailed(SystemPowerOperation)
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: Self.pluginID,
            title: localization.string("metadata.title", defaultValue: "电源操作"),
            iconName: "power",
            iconTint: Color(nsColor: .systemRed),
            order: 99,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "让 Mac 睡眠、退出登录、重新启动或关机"
            )
        )
    }
    let rowDescriptor: PluginPanelRowDescriptor

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let localization: PluginLocalization
    private let presentationPreparation: @MainActor @Sendable () -> Void
    private let performOperation: @MainActor @Sendable (SystemPowerOperation) async -> SystemPowerOperationResult
    private let automationPermissionStatus: @MainActor @Sendable () -> SystemPowerAutomationPermissionStatus?
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "SystemPowerPlugin"
    )
    private var isActive = true
    private var isExpanded = false
    private var activeOperation: SystemPowerOperation?
    private var lifecycleGeneration: UInt64 = 0
    private var lastError: LastError?
    private var automationPermissionState: SystemPowerAutomationPermissionStatus = .needsConsent

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        presentationPreparation: @escaping @MainActor @Sendable () -> Void = {
            PluginPresentationSafety.prepareForWindowOrdering()
        },
        performOperation: @escaping @MainActor @Sendable (SystemPowerOperation) async -> SystemPowerOperationResult = {
            await SystemPowerController.perform($0)
        },
        automationPermissionStatus: @escaping @MainActor @Sendable () -> SystemPowerAutomationPermissionStatus? = {
            SystemPowerController.automationPermissionStatus()
        }
    ) {
        self.localization = localization
        self.presentationPreparation = presentationPreparation
        self.performOperation = performOperation
        self.automationPermissionStatus = automationPermissionStatus
        self.rowDescriptor = PluginPanelRowDescriptor(
            controlStyle: .disclosure,
            menuActionBehavior: .keepPresented
        )
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: metadata.defaultDescription,
            isOn: false,
            isEnabled: isActive && activeOperation == nil,
            isAvailable: true,
            detail: panelDetail,
            errorMessage: lastErrorMessage
        )
    }

    var actionDefinitions: [ActionDefinition] {
        SystemPowerOperation.allCases.map(actionDefinition)
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        [
            PluginPermissionRequirement(
                id: PermissionID.automation,
                kind: .automation,
                title: localization.string(
                    "permission.automation.title",
                    defaultValue: "自动化授权"
                ),
                description: localization.string(
                    "permission.automation.description",
                    defaultValue: "用于显示 macOS 退出登录、重新启动和关机确认。"
                )
            )
        ]
    }

    func activate(context _: PluginRuntimeContext) {
        let wasInactive = !isActive
        isActive = true
        let permissionChanged = syncAutomationPermissionState()
        if wasInactive || permissionChanged {
            onStateChange?()
        }
    }

    func deactivate(reason _: PluginDeactivationReason) {
        isActive = false
        activeOperation = nil
        lifecycleGeneration &+= 1
        lastError = nil
    }

    func refresh() {
        guard isActive else { return }
        if syncAutomationPermissionState() {
            onStateChange?()
        }
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        guard permissionID == PermissionID.automation else {
            return PluginPermissionState(isGranted: true, footnote: nil)
        }

        switch automationPermissionState {
        case .denied:
            return PluginPermissionState(
                isGranted: false,
                footnote: localization.string(
                    "permission.automation.deniedFootnote",
                    defaultValue: "前往系统设置 → 隐私与安全性 → 自动化，允许 MacTools 控制系统事件。"
                )
            )
        case .granted:
            return PluginPermissionState(
                isGranted: true,
                footnote: nil
            )
        case .needsConsent:
            return PluginPermissionState(
                isGranted: true,
                footnote: localization.string(
                    "permission.automation.footnote",
                    defaultValue: "macOS 会在首次执行相关操作时请求自动化授权。"
                ),
                statusText: localization.string(
                    "permission.automation.status",
                    defaultValue: "按需确认"
                ),
                statusSystemImage: "sparkles",
                statusTone: .neutral
            )
        }
    }

    func handlePermissionAction(id: String) {
        guard isActive,
              id == PermissionID.automation,
              let url = URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
              )
        else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    func permissionRequirementIDs(for actionKey: ActionKey) -> [String] {
        guard actionKey.providerID == metadata.id,
              let operation = SystemPowerOperation(rawValue: actionKey.actionID),
              operation.requiresAutomationPermission
        else {
            return []
        }
        return [PermissionID.automation]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        switch validate(reference) {
        case .unknownAction:
            return .unavailable(PluginKitLocalization.actionUnavailable)
        case .invalidParameters:
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        case let .valid(operation):
            guard isActive, activeOperation == nil else {
                return .unavailable(PluginKitLocalization.actionUnavailable)
            }
            if operation.requiresAutomationPermission, automationPermissionState == .denied {
                if automationPermissionStatus() == .granted {
                    automationPermissionState = .granted
                    if lastError == .automationDenied {
                        lastError = nil
                    }
                    onStateChange?()
                    return .available
                }
                return .unavailable(automationDeniedMessage)
            }
            return .available
        }
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        let operation: SystemPowerOperation
        switch validate(invocation.reference) {
        case let .valid(validOperation):
            operation = validOperation
        case .unknownAction:
            return ActionExecutionHandle {
                .failed(message: PluginKitLocalization.actionUnavailable)
            }
        case .invalidParameters:
            return ActionExecutionHandle {
                .failed(message: PluginKitLocalization.actionInvalidParameters)
            }
        }

        guard isActive, isSupportedInvocation(invocation) else {
            return ActionExecutionHandle {
                .failed(message: PluginKitLocalization.actionUnavailable)
            }
        }

        let capturedGeneration = lifecycleGeneration
        return ActionExecutionHandle { [weak self] in
            guard let self, !Task.isCancelled else { return .cancelled }
            return await self.execute(
                operation,
                expectedLifecycleGeneration: capturedGeneration
            )
        }
    }

    func handleAction(_ action: PluginPanelAction) {
        switch action {
        case let .setDisclosureExpanded(expanded):
            guard isActive else { return }
            isExpanded = expanded
            onStateChange?()
        case let .invokeAction(controlID):
            guard isActive,
                  activeOperation == nil,
                  let operation = SystemPowerOperation(rawValue: controlID)
            else {
                return
            }
            let capturedGeneration = lifecycleGeneration
            Task { @MainActor [weak self] in
                _ = await self?.execute(
                    operation,
                    expectedLifecycleGeneration: capturedGeneration
                )
            }
        case .setSwitch,
             .setSelection,
             .setNavigationSelection,
             .clearNavigationSelection,
             .setDate,
             .setSlider:
            break
        }
    }

    private var panelDetail: PluginPanelDetail {
        let controlsEnabled = isActive && activeOperation == nil
        return PluginPanelDetail(
            primaryControls: SystemPowerOperation.allCases.map { operation in
                PluginPanelControl(
                    id: operation.rawValue,
                    kind: .actionRow,
                    options: [],
                    selectedOptionID: nil,
                    dateValue: nil,
                    minimumDate: nil,
                    displayedComponents: nil,
                    datePickerStyle: nil,
                    sectionTitle: nil,
                    actionTitle: title(for: operation),
                    actionIconSystemName: iconName(for: operation),
                    actionBehavior: .dismissBeforeHandling,
                    showsLeadingDivider: operation == .logOut,
                    isEnabled: controlsEnabled
                )
            },
            secondaryPanel: nil
        )
    }

    private func actionDefinition(for operation: SystemPowerOperation) -> ActionDefinition {
        let title = title(for: operation)
        let description = description(for: operation)
        return ActionDefinition(
            key: ActionKey(providerID: metadata.id, actionID: operation.rawValue),
            title: title,
            description: description,
            keywords: [title, description, operation.rawValue, "power", "电源"],
            systemImage: iconName(for: operation),
            externalInvocationPolicy: .unavailable,
            capabilities: [.foregroundInteractive],
            concurrencyPolicy: .rejectWhileRunning
        )
    }

    private func validate(_ reference: ActionReference) -> ActionReferenceValidation {
        guard reference.key.providerID == metadata.id,
              let operation = SystemPowerOperation(rawValue: reference.key.actionID)
        else {
            return .unknownAction
        }
        guard reference.schemaVersion == Self.actionSchemaVersion,
              reference.parameters.entries.isEmpty
        else {
            return .invalidParameters
        }
        return .valid(operation)
    }

    private func isSupportedInvocation(_ invocation: ActionInvocation) -> Bool {
        guard invocation.mode == .foreground else {
            return false
        }
        switch invocation.source {
        case .unifiedSearch,
             .globalShortcut,
             .workflow,
             .actionGrid,
             .trackpadGesture,
             .manual,
             .test:
            return true
        case .runLink,
             .automaticRule,
             .appIntent,
             .cli:
            return false
        }
    }

    @discardableResult
    private func syncAutomationPermissionState() -> Bool {
        guard let status = automationPermissionStatus() else {
            return false
        }

        let permissionChanged = automationPermissionState != status
        automationPermissionState = status

        let clearedDeniedError: Bool
        if status != .denied, lastError == .automationDenied {
            lastError = nil
            clearedDeniedError = true
        } else {
            clearedDeniedError = false
        }

        return permissionChanged || clearedDeniedError
    }

    private var lastErrorMessage: String? {
        switch lastError {
        case nil:
            nil
        case .automationDenied:
            automationDeniedMessage
        case let .operationFailed(operation):
            failureMessage(for: operation)
        }
    }

    private var automationDeniedMessage: String {
        localization.string(
            "error.automationDenied",
            defaultValue: "需要自动化授权，请前往系统设置允许 MacTools 控制系统事件。"
        )
    }

    private func execute(
        _ operation: SystemPowerOperation,
        expectedLifecycleGeneration: UInt64
    ) async -> ActionExecutionResult {
        guard isActive,
              lifecycleGeneration == expectedLifecycleGeneration,
              activeOperation == nil
        else {
            return .failed(message: PluginKitLocalization.actionUnavailable)
        }

        lastError = nil
        activeOperation = operation
        onStateChange?()

        presentationPreparation()
        let result = await performOperation(operation)
        guard isActive, lifecycleGeneration == expectedLifecycleGeneration else {
            return .cancelled
        }

        activeOperation = nil

        guard !Task.isCancelled else {
            onStateChange?()
            return .cancelled
        }

        switch result {
        case .succeeded:
            if operation.requiresAutomationPermission {
                automationPermissionState = .granted
            }
            onStateChange?()
            logger.info("Requested system power operation=\(operation.rawValue, privacy: .public)")
            return .succeeded()
        case .automationPermissionDenied:
            automationPermissionState = .denied
            let message = automationDeniedMessage
            lastError = .automationDenied
            onStateChange?()
            requestPermissionGuidance?(PermissionID.automation)
            logger.error(
                "System power operation denied by Automation permission operation=\(operation.rawValue, privacy: .public)"
            )
            return .failed(message: message)
        case .failed:
            let message = failureMessage(for: operation)
            lastError = .operationFailed(operation)
            onStateChange?()
            logger.error("System power operation failed operation=\(operation.rawValue, privacy: .public)")
            return .failed(message: message)
        }
    }

    private func title(for operation: SystemPowerOperation) -> String {
        switch operation {
        case .sleep:
            localization.string("action.sleep.title", defaultValue: "Mac 睡眠")
        case .logOut:
            localization.string("action.logOut.title", defaultValue: "退出登录…")
        case .restart:
            localization.string("action.restart.title", defaultValue: "重新启动 Mac…")
        case .shutDown:
            localization.string("action.shutDown.title", defaultValue: "将 Mac 关机…")
        }
    }

    private func description(for operation: SystemPowerOperation) -> String {
        switch operation {
        case .sleep:
            localization.string("action.sleep.description", defaultValue: "立即让 Mac 进入睡眠")
        case .logOut:
            localization.string("action.logOut.description", defaultValue: "显示 macOS 退出登录确认")
        case .restart:
            localization.string("action.restart.description", defaultValue: "显示 macOS 重新启动确认")
        case .shutDown:
            localization.string("action.shutDown.description", defaultValue: "显示 macOS 关机确认")
        }
    }

    private func failureMessage(for operation: SystemPowerOperation) -> String {
        switch operation {
        case .sleep:
            localization.string("error.sleep", defaultValue: "无法让 Mac 进入睡眠。")
        case .logOut:
            localization.string("error.logOut", defaultValue: "无法显示退出登录确认。")
        case .restart:
            localization.string("error.restart", defaultValue: "无法显示重新启动确认。")
        case .shutDown:
            localization.string("error.shutDown", defaultValue: "无法显示关机确认。")
        }
    }

    private func iconName(for operation: SystemPowerOperation) -> String {
        switch operation {
        case .sleep:
            "moon.zzz"
        case .logOut:
            "rectangle.portrait.and.arrow.right"
        case .restart:
            "arrow.clockwise"
        case .shutDown:
            "power"
        }
    }
}
