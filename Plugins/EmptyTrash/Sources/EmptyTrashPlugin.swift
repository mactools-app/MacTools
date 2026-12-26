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

enum EmptyTrashScriptOperation: Equatable, Sendable {
    case count
    case empty
}

struct EmptyTrashScriptExecutionResult: Equatable, Sendable {
    let terminationStatus: Int32
    let terminationReason: Process.TerminationReason
    let standardOutput: String
    let standardError: String

    init(
        terminationStatus: Int32,
        terminationReason: Process.TerminationReason = .exit,
        standardOutput: String = "",
        standardError: String = ""
    ) {
        self.terminationStatus = terminationStatus
        self.terminationReason = terminationReason
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

enum TrashOperationError: Error, Equatable, Sendable {
    case cancelled
    case automationPermissionDenied(operation: EmptyTrashScriptOperation)
    case countUnavailable
    case emptyFailed(detail: String?)
}

@MainActor
final class EmptyTrashPlugin: MacToolsPlugin, PluginActionProviding, PluginActionPermissionProviding {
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
        static let schemaVersion = 1
    }
    private enum ActionValidationResult {
        case valid
        case unknownAction
        case invalidParameters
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
    private var isActive = true
    private var itemCount: Int = 0
    private var isCheckingForEmpty = false
    private var isEmptying = false
    private var isOperationInProgress: Bool { isCheckingForEmpty || isEmptying }
    private var lastError: Error?
    private var isAutomationPermissionDenied = false
    private var lastErrorMessage: String? {
        guard let lastError else { return nil }
        switch lastError {
        case let TrashOperationError.automationPermissionDenied(operation):
            switch operation {
            case .count:
                return localization.string("error.countFailed", defaultValue: "无法读取废纸篓，请检查“自动化”权限。")
            case .empty:
                return localization.string("error.emptyFailed", defaultValue: "清空废纸篓失败，请检查“自动操作”权限")
            }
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
    private var panelEmptyTask: Task<Void, Never>?
    private var canonicalEmptyTask: Task<ActionExecutionResult, Never>?
    private var activeOperationGeneration: UInt64 = 0

    private var emptyActionKey: ActionKey {
        ActionKey(providerID: metadata.id, actionID: ActionID.empty)
    }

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
            isEnabled: isActive && !isOperationInProgress && itemCount > 0,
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
                key: emptyActionKey,
                parameterSchemaVersion: ActionID.schemaVersion,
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
        guard actionKey == emptyActionKey else {
            return []
        }
        return [PermissionID.automation]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        switch validateActionReference(reference) {
        case .unknownAction:
            return .unavailable(PluginKitLocalization.actionUnavailable)
        case .invalidParameters:
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        case .valid:
            break
        }
        guard isActive else {
            return .unavailable(PluginKitLocalization.actionUnavailable)
        }
        return isOperationInProgress ? .unavailable(emptyingSubtitle) : .available
    }

    func activate(context _: PluginRuntimeContext) {
        isActive = true
    }

    func refresh() {
        scheduleCountRefreshIfVisible()
    }

    func deactivate(reason _: PluginDeactivationReason) {
        isActive = false
        activeOperationGeneration &+= 1
        countRefreshToken &+= 1
        countRefreshTask?.cancel()
        countRefreshTask = nil
        panelEmptyTask?.cancel()
        panelEmptyTask = nil
        canonicalEmptyTask?.cancel()
        canonicalEmptyTask = nil
        isCheckingForEmpty = false
        isEmptying = false
        visiblePanelItems.removeAll()
    }

    func panelItemDidBecomeVisible(_ surface: String) {
        guard isActive else { return }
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
        guard permissionID == PermissionID.automation else {
            return PluginPermissionState(isGranted: true, footnote: nil)
        }
        guard isAutomationPermissionDenied else {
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
        switch validateActionReference(invocation.reference) {
        case .unknownAction, .invalidParameters:
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
        case .valid:
            break
        }
        guard isActive else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionUnavailable) }
        }
        let creationGeneration = activeOperationGeneration
        return ActionExecutionHandle { [weak self] in
            guard let self else { return .cancelled }
            guard !Task.isCancelled else { return .cancelled }
            guard self.isActive else {
                return .failed(message: PluginKitLocalization.actionUnavailable)
            }
            guard self.activeOperationGeneration == creationGeneration else {
                return .cancelled
            }
            return await self.performCanonicalEmpty()
        }
    }

    static func fetchTrashItemCount(
        runScript: @escaping @Sendable (String) async throws -> EmptyTrashScriptExecutionResult = EmptyTrashPlugin.runOsascript
    ) async throws -> Int {
        let script = "tell application \"Finder\" to count items of trash"
        let result = try await runScript(script)
        return try parseTrashCountResult(result)
    }

    static func emptyTrashViaAppleScript(
        runScript: @escaping @Sendable (String) async throws -> EmptyTrashScriptExecutionResult = EmptyTrashPlugin.runOsascript
    ) async throws {
        let script = "tell application \"Finder\" to empty trash"
        let result = try await runScript(script)
        try validateEmptyTrashResult(result)
    }

    static func parseTrashCountResult(_ result: EmptyTrashScriptExecutionResult) throws -> Int {
        guard result.terminationReason == .exit, result.terminationStatus == 0 else {
            throw classifyAppleScriptFailure(stderr: result.standardError, operation: .count)
        }
        guard let count = Int(result.standardOutput), count >= 0 else {
            throw TrashOperationError.countUnavailable
        }
        return count
    }

    static func validateEmptyTrashResult(_ result: EmptyTrashScriptExecutionResult) throws {
        guard result.terminationReason == .exit, result.terminationStatus == 0 else {
            throw classifyAppleScriptFailure(stderr: result.standardError, operation: .empty)
        }
    }

    static func classifyAppleScriptFailure(
        stderr: String,
        operation: EmptyTrashScriptOperation
    ) -> TrashOperationError {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if let errorCode = appleScriptErrorCode(in: trimmed) {
            if errorCode == -128 {
                return .cancelled
            }
            if errorCode == -1743 {
                return .automationPermissionDenied(operation: operation)
            }
        } else {
            if trimmed.localizedCaseInsensitiveContains("user canceled")
                || trimmed.localizedCaseInsensitiveContains("user cancelled") {
                return .cancelled
            }
            if trimmed.localizedCaseInsensitiveContains("not authorized to send apple events") {
                return .automationPermissionDenied(operation: operation)
            }
        }

        switch operation {
        case .count:
            return .countUnavailable
        case .empty:
            return .emptyFailed(detail: cleanedAppleScriptErrorMessage(trimmed))
        }
    }

    // MARK: - Private

    private func validateActionReference(_ reference: ActionReference) -> ActionValidationResult {
        guard reference.key == emptyActionKey else {
            return .unknownAction
        }
        guard reference.schemaVersion == ActionID.schemaVersion,
              reference.parameters.entries.isEmpty else {
            return .invalidParameters
        }
        return .valid
    }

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

    private var emptyingSubtitle: String {
        localization.string("panel.subtitle.emptying", defaultValue: "清空中...")
    }

    private var subtitle: String {
        if isOperationInProgress {
            return emptyingSubtitle
        }
        if itemCount == 0 {
            return localization.string("panel.subtitle.empty", defaultValue: "废纸篓为空")
        }
        return localization.format("panel.subtitle.countFormat", defaultValue: "%d 个项目", itemCount)
    }

    @MainActor
    private func emptyTrash() {
        guard isActive, !isOperationInProgress, itemCount > 0 else { return }
        isEmptying = true
        lastError = nil
        isAutomationPermissionDenied = false
        let generation = activeOperationGeneration
        onStateChange?()

        panelEmptyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.finishEmptying(generation: generation)
            if self.activeOperationGeneration == generation {
                self.panelEmptyTask = nil
            }
        }
    }

    private func performCanonicalEmpty() async -> ActionExecutionResult {
        guard !isOperationInProgress else {
            return .failed(message: emptyingSubtitle)
        }

        let generation = activeOperationGeneration
        isCheckingForEmpty = true
        onStateChange?()

        let operationTask = Task { @MainActor () -> ActionExecutionResult in
            await self.executeCanonicalEmpty(generation: generation)
        }
        canonicalEmptyTask = operationTask
        defer {
            if activeOperationGeneration == generation {
                canonicalEmptyTask = nil
            }
        }

        return await withTaskCancellationHandler {
            await operationTask.value
        } onCancel: {
            operationTask.cancel()
        }
    }

    private func executeCanonicalEmpty(generation: UInt64) async -> ActionExecutionResult {
        let count: Int
        do {
            count = try await countItems()
        } catch {
            let isCurrent = activeOperationGeneration == generation
            if isCurrent {
                isCheckingForEmpty = false
            }
            if Self.isCancellationError(error) || Task.isCancelled {
                if isCurrent {
                    onStateChange?()
                }
                return .cancelled
            }
            guard isCurrent else {
                return .cancelled
            }
            itemCount = 0
            recordFailure(error, isCountOperation: true, requestGuidanceOnPermissionDenied: true)
            onStateChange?()
            return .failed(message: lastErrorMessage ?? error.localizedDescription)
        }

        let isCurrent = activeOperationGeneration == generation
        if isCurrent {
            isCheckingForEmpty = false
        }

        guard !Task.isCancelled, isCurrent else {
            if isCurrent {
                onStateChange?()
            }
            return .cancelled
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
        onStateChange?()
        return await finishEmptying(generation: generation)
    }

    private func finishEmptying(generation: UInt64) async -> ActionExecutionResult {
        do {
            try await emptyItems()
            let isCurrent = activeOperationGeneration == generation
            if isCurrent {
                isEmptying = false
            }
            guard !Task.isCancelled, isCurrent else {
                if isCurrent {
                    onStateChange?()
                    scheduleCountRefreshIfVisible()
                }
                return .cancelled
            }
            itemCount = 0
            lastError = nil
            isAutomationPermissionDenied = false
            onStateChange?()
            scheduleCountRefreshIfVisible()
            return .succeeded()
        } catch {
            let isCurrent = activeOperationGeneration == generation
            if isCurrent {
                isEmptying = false
            }
            if Self.isCancellationError(error) || Task.isCancelled {
                if isCurrent {
                    lastError = nil
                    onStateChange?()
                    scheduleCountRefreshIfVisible()
                }
                return .cancelled
            }
            guard isCurrent else {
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
            lastError = TrashOperationError.automationPermissionDenied(
                operation: isCountOperation ? .count : .empty
            )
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

    private static func appleScriptErrorCode(in trimmedStderr: String) -> Int? {
        guard trimmedStderr.hasSuffix(")"),
              let openParen = trimmedStderr.lastIndex(of: "(") else {
            return nil
        }
        let numberStart = trimmedStderr.index(after: openParen)
        let numberEnd = trimmedStderr.index(before: trimmedStderr.endIndex)
        guard numberStart < numberEnd else { return nil }
        let token = trimmedStderr[numberStart..<numberEnd].trimmingCharacters(in: .whitespaces)
        return Int(token)
    }

    private static func cleanedAppleScriptErrorMessage(_ trimmedStderr: String) -> String? {
        guard !trimmedStderr.isEmpty else { return nil }
        if let markerRange = trimmedStderr.range(of: "execution error:", options: [.caseInsensitive]) {
            let message = trimmedStderr[markerRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !message.isEmpty {
                return message
            }
        }
        return trimmedStderr
    }

    private static func runOsascript(_ script: String) async throws -> EmptyTrashScriptExecutionResult {
        try Task.checkCancellation()
        let processBox = OsascriptProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    process.arguments = ["-e", script]
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    process.standardOutput = outPipe
                    process.standardError = errPipe

                    guard processBox.register(process) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    defer { processBox.clear() }

                    do {
                        try process.run()
                    } catch {
                        if processBox.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                        return
                    }

                    if processBox.isCancelled, process.isRunning {
                        process.terminate()
                    }

                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()

                    let ioGroup = DispatchGroup()
                    let outputBox = LockedDataBox()
                    let errorBox = LockedDataBox()

                    ioGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        outputBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
                        try? outPipe.fileHandleForReading.close()
                        ioGroup.leave()
                    }

                    ioGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        errorBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
                        try? errPipe.fileHandleForReading.close()
                        ioGroup.leave()
                    }

                    process.waitUntilExit()
                    ioGroup.wait()

                    if processBox.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    let stdout = String(data: outputBox.get(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let stderr = String(data: errorBox.get(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                    continuation.resume(returning: EmptyTrashScriptExecutionResult(
                        terminationStatus: process.terminationStatus,
                        terminationReason: process.terminationReason,
                        standardOutput: stdout,
                        standardError: stderr
                    ))
                }
            }
        } onCancel: {
            processBox.cancel()
        }
    }
}

private final class OsascriptProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func register(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {
            return false
        }
        self.process = process
        return true
    }

    func cancel() {
        let runningProcess: Process? = lock.withLock {
            cancelled = true
            return process
        }
        if let runningProcess, runningProcess.isRunning {
            runningProcess.terminate()
        }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func clear() {
        lock.withLock { process = nil }
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ data: Data) {
        lock.withLock { self.data = data }
    }

    func get() -> Data {
        lock.withLock { data }
    }
}
