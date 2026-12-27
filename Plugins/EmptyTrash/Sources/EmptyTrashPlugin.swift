import AppKit
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class EmptyTrashPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        EmptyTrashPluginProvider(context: context)
    }
}

@MainActor
private struct EmptyTrashPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [EmptyTrashPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

enum TrashOperationError: Error, Equatable, Sendable {
    case cancelled
    case automationPermissionDenied(isCountOperation: Bool)
    case countUnavailable
    case emptyFailed(detail: String?)
}

@MainActor
final class EmptyTrashPlugin: MacToolsPlugin, PluginActionProviding, PluginActionPermissionProviding {
    typealias AppleScriptResult = (output: String?, errorNumber: Int?, errorMessage: String?)
    typealias AppleScriptRunner = @Sendable (String) async throws -> AppleScriptResult

    var panelItems: [PluginPanelItem] {
        let state = rowState
        let descriptor = rowDescriptor
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: descriptor, state: state,
                 action: { [weak self] in self?.handleAction($0) })
                .onVisibilityChange { [weak self] visible in
                    if visible { self?.panelItemDidBecomeVisible("control") }
                    else { self?.panelItemDidBecomeHidden("control") }
                },
            .iconWidget(
                id: "quick-control",
                title: localization.string("metadata.title", defaultValue: metadata.title),
                systemImage: metadata.iconName,
                control: .button,
                state: state,
                menuActionBehavior: descriptor.menuActionBehavior,
                action: { [weak self] in self?.handleAction($0) }
            )
                .onVisibilityChange { [weak self] visible in
                    if visible { self?.panelItemDidBecomeVisible("quick-control") }
                    else { self?.panelItemDidBecomeHidden("quick-control") }
                },
        ]
    }

    private enum PermissionID {
        static let automation = "automation"
    }
    private enum ActionID {
        static let empty = "empty"
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "empty-trash",
            title: localization.string("metadata.title", defaultValue: "清空废纸篓"),
            iconName: "trash",
            iconTint: Color(nsColor: .systemGray),
            order: 93,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "清空废纸篓中的所有项目"
            )
        )
    }

    let rowDescriptor: PluginPanelRowDescriptor

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let localization: PluginLocalization
    private let countItems: @Sendable () async throws -> Int
    private let emptyItems: () async throws -> Void
    private let countRefreshDelay: Duration
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools", category: "EmptyTrashPlugin")
    private var itemCount: Int = 0
    private var isEmptying = false
    private var lastError: Error?
    private var isAutomationPermissionDenied = false
    private var lastErrorMessage: String? {
        guard let lastError else { return nil }
        switch lastError {
        case let TrashOperationError.automationPermissionDenied(isCountOperation):
            if isCountOperation {
                return localization.string("error.countFailed", defaultValue: "无法读取废纸篓，请检查“自动化”权限。")
            }
            return localization.string("error.emptyFailed", defaultValue: "清空废纸篓失败，请检查“自动操作”权限")
        case TrashOperationError.countUnavailable:
            return localization.string("error.countFailed", defaultValue: "无法读取废纸篓，请检查“自动化”权限。")
        case let TrashOperationError.emptyFailed(detail):
            if let detail, !detail.isEmpty {
                return detail
            }
            return localization.string("error.emptyFailed", defaultValue: "清空废纸篓失败，请检查“自动操作”权限")
        default:
            return lastError.localizedDescription
        }
    }
    private var visiblePanelItems: Set<String> = []
    private var countRefreshTask: Task<Void, Never>?
    private var countRefreshToken: UInt64 = 0

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        countItems: @escaping @Sendable () async throws -> Int = {
            try await EmptyTrashPlugin.fetchTrashItemCount()
        },
        emptyItems: (() async throws -> Void)? = nil,
        countRefreshDelay: Duration = .milliseconds(150)
    ) {
        self.localization = localization
        self.countItems = countItems
        self.emptyItems = emptyItems ?? {
            try await EmptyTrashPlugin.emptyTrashViaAppleScript()
        }
        self.countRefreshDelay = countRefreshDelay
        self.rowDescriptor = PluginPanelRowDescriptor(
            controlStyle: .button,
            menuActionBehavior: .keepPresented,
            buttonTitleProvider: { localization.string("panel.button.empty", defaultValue: "清空") }
        )
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: subtitle,
            isOn: false,
            isEnabled: !isEmptying && itemCount > 0,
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
                title: localization.string("permission.automation.title", defaultValue: "Finder 自动化"),
                description: localization.string(
                    "permission.automation.description",
                    defaultValue: "用于读取并清空废纸篓。"
                )
            )
        ]
    }
    var shortcutDefinitions: [PluginShortcutDefinition] { [] }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.empty),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: [metadata.title, metadata.defaultDescription, "trash", "delete"],
                systemImage: metadata.iconName,
                risk: .confirmationRequired,
                confirmation: ActionConfirmation(
                    title: metadata.title,
                    message: metadata.defaultDescription,
                    confirmButtonTitle: localization.string("panel.button.empty", defaultValue: "清空")
                ),
                externalInvocationPolicy: .confirmAlways,
                capabilities: [.automatic, .background, .foregroundInteractive],
                executionTimeoutSeconds: 600
            ),
        ]
    }

    func permissionRequirementIDs(for actionKey: ActionKey) -> [String] {
        guard actionKey.providerID == metadata.id, actionKey.actionID == ActionID.empty else {
            return []
        }
        return [PermissionID.automation]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard reference.key.actionID == ActionID.empty else {
            return .unavailable(PluginKitLocalization.actionUnavailable)
        }
        return isEmptying ? .unavailable(subtitle) : .available
    }

    func refresh() {
        scheduleCountRefreshIfVisible()
    }

    func deactivate(reason _: PluginDeactivationReason) {
        countRefreshToken &+= 1
        countRefreshTask?.cancel()
        countRefreshTask = nil
        visiblePanelItems.removeAll()
    }

    func panelItemDidBecomeVisible(_ surface: String) {
        guard surface == "control" || surface == "quick-control" else {
            return
        }
        let wasHidden = visiblePanelItems.isEmpty
        visiblePanelItems.insert(surface)
        if wasHidden { scheduleCountRefresh() }
    }

    func panelItemDidBecomeHidden(_ surface: String) {
        guard visiblePanelItems.remove(surface) != nil, visiblePanelItems.isEmpty else {
            return
        }
        countRefreshToken &+= 1
        countRefreshTask?.cancel()
        countRefreshTask = nil
    }

    func handleAction(_ action: PluginPanelAction) {
        switch action {
        case let .invokeAction(controlID):
            if controlID == "execute" {
                emptyTrash()
            }
        default:
            break
        }
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        guard permissionID == PermissionID.automation, isAutomationPermissionDenied else {
            return PluginPermissionState(isGranted: true, footnote: nil)
        }
        return PluginPermissionState(
            isGranted: false,
            footnote: lastErrorMessage
        )
    }

    func handlePermissionAction(id: String) {
        guard id == PermissionID.automation,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        guard invocation.reference.key.actionID == ActionID.empty else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
        }
        return ActionExecutionHandle { [weak self] in
            guard let self else { return .cancelled }
            return await self.performCanonicalEmpty()
        }
    }

    // MARK: - AppleScript helpers

    nonisolated static func fetchTrashItemCount(
        runScript: @escaping AppleScriptRunner = EmptyTrashPlugin.runAppleScript
    ) async throws -> Int {
        let result = try await runScript("tell application \"Finder\" to count items of trash")
        if result.errorNumber != nil || result.errorMessage != nil {
            throw classifyAppleScriptError(
                errorNumber: result.errorNumber,
                errorMessage: result.errorMessage,
                isCountOperation: true
            )
        }
        guard let output = result.output?.trimmingCharacters(in: .whitespacesAndNewlines),
              let count = Int(output),
              count >= 0 else {
            throw TrashOperationError.countUnavailable
        }
        return count
    }

    nonisolated static func emptyTrashViaAppleScript(
        runScript: @escaping AppleScriptRunner = EmptyTrashPlugin.runAppleScript
    ) async throws {
        let result = try await runScript("tell application \"Finder\" to empty trash")
        if result.errorNumber != nil || result.errorMessage != nil {
            throw classifyAppleScriptError(
                errorNumber: result.errorNumber,
                errorMessage: result.errorMessage,
                isCountOperation: false
            )
        }
        guard result.output != nil else {
            throw TrashOperationError.emptyFailed(detail: nil)
        }
    }

    nonisolated private static func classifyAppleScriptError(
        errorNumber: Int?,
        errorMessage: String?,
        isCountOperation: Bool
    ) -> TrashOperationError {
        if errorNumber == -128 {
            return .cancelled
        }
        if errorNumber == -1743 {
            return .automationPermissionDenied(isCountOperation: isCountOperation)
        }
        if isCountOperation {
            return .countUnavailable
        }
        let detail = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .emptyFailed(detail: detail?.isEmpty == false ? detail : nil)
    }

    nonisolated private static let appleScriptQueue = DispatchQueue(
        label: "cc.ggbond.mactools.empty-trash.applescript",
        qos: .userInitiated
    )

    nonisolated private static func runAppleScript(_ script: String) async throws -> AppleScriptResult {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            appleScriptQueue.async {
                guard let appleScript = NSAppleScript(source: script) else {
                    continuation.resume(returning: (output: nil, errorNumber: nil, errorMessage: nil))
                    return
                }
                var errorInfo: NSDictionary?
                let descriptor = appleScript.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let errorNumber = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue
                    let rawMessage = (errorInfo[NSAppleScript.errorMessage] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let errorMessage = rawMessage?.isEmpty == false ? rawMessage : nil
                    continuation.resume(returning: (output: nil, errorNumber: errorNumber, errorMessage: errorMessage))
                    return
                }
                let output = descriptor.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: (output: output, errorNumber: nil, errorMessage: nil))
            }
        }
    }

    // MARK: - Private

    private func scheduleCountRefresh() {
        countRefreshTask?.cancel()
        countRefreshToken &+= 1
        let delay = countRefreshDelay
        let token = countRefreshToken
        countRefreshTask = Task { @MainActor [weak self, delay, token] in
            defer {
                if let self, self.countRefreshToken == token {
                    self.countRefreshTask = nil
                }
            }
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }

            guard let self,
                  !Task.isCancelled,
                  self.countRefreshToken == token else {
                return
            }

            do {
                let count = try await self.countItems()
                guard !Task.isCancelled,
                      self.countRefreshToken == token else {
                    return
                }
                let hadError = self.lastError != nil || self.isAutomationPermissionDenied
                self.lastError = nil
                self.isAutomationPermissionDenied = false
                if hadError || self.itemCount != count {
                    self.itemCount = count
                    self.onStateChange?()
                }
            } catch {
                guard !Task.isCancelled,
                      !Self.isCancellationError(error),
                      self.countRefreshToken == token else {
                    return
                }
                self.itemCount = 0
                self.recordFailure(
                    error,
                    isCountOperation: true,
                    requestGuidanceOnPermissionDenied: false
                )
                self.onStateChange?()
            }
        }
    }

    private func scheduleCountRefreshIfVisible() {
        guard !visiblePanelItems.isEmpty else {
            return
        }

        scheduleCountRefresh()
    }

    private var subtitle: String {
        if isEmptying {
            return localization.string("panel.subtitle.emptying", defaultValue: "清空中...")
        }
        if itemCount == 0 {
            return localization.string("panel.subtitle.empty", defaultValue: "废纸篓为空")
        }
        return localization.format("panel.subtitle.countFormat", defaultValue: "%d 个项目", itemCount)
    }

    @MainActor
    private func emptyTrash() {
        guard !isEmptying, itemCount > 0 else { return }
        isEmptying = true
        lastError = nil
        isAutomationPermissionDenied = false
        onStateChange?()

        Task { @MainActor [weak self] in
            _ = await self?.finishEmptying()
        }
    }

    private func performCanonicalEmpty() async -> ActionExecutionResult {
        guard !isEmptying else {
            return .failed(message: subtitle)
        }

        let count: Int
        do {
            count = try await countItems()
        } catch {
            if Self.isCancellationError(error) || Task.isCancelled {
                return .cancelled
            }
            itemCount = 0
            recordFailure(error, isCountOperation: true, requestGuidanceOnPermissionDenied: true)
            onStateChange?()
            return .failed(message: lastErrorMessage ?? error.localizedDescription)
        }
        guard !Task.isCancelled else {
            return .cancelled
        }
        guard !isEmptying else {
            return .failed(message: subtitle)
        }
        itemCount = count
        lastError = nil
        isAutomationPermissionDenied = false
        guard count > 0 else {
            onStateChange?()
            return .succeeded(message: localization.string(
                "panel.subtitle.empty",
                defaultValue: "废纸篓为空"
            ))
        }

        isEmptying = true
        lastError = nil
        isAutomationPermissionDenied = false
        onStateChange?()
        return await finishEmptying()
    }

    private func finishEmptying() async -> ActionExecutionResult {
        do {
            try await emptyItems()
            isEmptying = false
            guard !Task.isCancelled else {
                onStateChange?()
                scheduleCountRefreshIfVisible()
                return .cancelled
            }
            itemCount = 0
            lastError = nil
            isAutomationPermissionDenied = false
            onStateChange?()
            scheduleCountRefreshIfVisible()
            return .succeeded()
        } catch {
            isEmptying = false
            if Self.isCancellationError(error) || Task.isCancelled {
                lastError = nil
                isAutomationPermissionDenied = false
                onStateChange?()
                scheduleCountRefreshIfVisible()
                return .cancelled
            }
            recordFailure(error, isCountOperation: false, requestGuidanceOnPermissionDenied: true)
            onStateChange?()
            logger.error("Empty trash failed: \(error)")
            return .failed(message: lastErrorMessage ?? error.localizedDescription)
        }
    }

    private func recordFailure(
        _ error: Error,
        isCountOperation: Bool,
        requestGuidanceOnPermissionDenied: Bool
    ) {
        if case TrashOperationError.automationPermissionDenied = error {
            lastError = TrashOperationError.automationPermissionDenied(isCountOperation: isCountOperation)
            isAutomationPermissionDenied = true
            if requestGuidanceOnPermissionDenied {
                requestPermissionGuidance?(PermissionID.automation)
            }
            return
        }
        lastError = error
        isAutomationPermissionDenied = false
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if case TrashOperationError.cancelled = error {
            return true
        }
        return false
    }
}
