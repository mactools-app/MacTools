import Darwin
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class LockScreenPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        LockScreenPluginProvider(context: context)
    }
}

@MainActor
private struct LockScreenPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [LockScreenPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class LockScreenPlugin:
    MacToolsPlugin, PluginCommandProviding, PluginActionProviding {
    static let pluginID = "lock-screen"

    private enum ActionID {
        static let execute = "execute"
    }

    private enum ControlID {
        static let execute = "execute"
    }

    private enum LockState: Equatable {
        case idle
        case queued(id: UInt64)
        case running(id: UInt64)
    }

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
                control: .button,
                state: state,
                menuActionBehavior: rowDescriptor.menuActionBehavior,
                action: { [weak self] in self?.handleAction($0) }
            ),
        ]
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: Self.pluginID,
            title: localization.string("metadata.title", defaultValue: "锁定屏幕"),
            iconName: "lock",
            iconTint: Color(nsColor: .systemGray),
            order: 96,
            defaultDescription: localization.string("metadata.description", defaultValue: "立即锁定屏幕")
        )
    }

    let rowDescriptor: PluginPanelRowDescriptor

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "LockScreenPlugin"
    )
    private let localization: PluginLocalization
    private let lockRequest: @MainActor @Sendable () async -> Bool
    private var isActive = true
    private var activationGeneration: UInt64 = 0
    private var nextLockID: UInt64 = 0
    private var lockState: LockState = .idle
    private var lastErrorMessage: String?
    private var panelLockTask: Task<Void, Never>?
    private var activeActionHandle: ActionExecutionHandle?

    private var isLocking: Bool {
        lockState != .idle
    }

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        lockRequest: @escaping @MainActor @Sendable () async -> Bool = {
            await LockScreenPlugin.requestImmediateLock()
        }
    ) {
        self.localization = localization
        self.lockRequest = lockRequest
        self.rowDescriptor = PluginPanelRowDescriptor(
            controlStyle: .button,
            menuActionBehavior: .dismissBeforeHandling,
            buttonTitleProvider: { localization.string("panel.button.lock", defaultValue: "锁定") }
        )
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: metadata.defaultDescription,
            isOn: false,
            isEnabled: isActive && !isLocking,
            isAvailable: true,
            detail: nil,
            errorMessage: lastErrorMessage
        )
    }

    var commandDefinitions: [PluginCommandDefinition] {
        [
            PluginCommandDefinition(
                id: ActionID.execute,
                title: localization.string(
                    "metadata.title",
                    defaultValue: "锁定屏幕"
                ),
                description: localization.string(
                    "metadata.description",
                    defaultValue: "立即锁定屏幕"
                ),
                keywords: actionSearchKeywords,
                systemImage: metadata.iconName
            )
        ]
    }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.execute),
                title: localization.string("metadata.title", defaultValue: "锁定屏幕"),
                description: localization.string(
                    "metadata.description",
                    defaultValue: "立即锁定屏幕"
                ),
                keywords: actionSearchKeywords,
                systemImage: metadata.iconName,
                confirmation: ActionConfirmation(
                    title: localization.string(
                        "action.confirmation.title",
                        defaultValue: "锁定屏幕？"
                    ),
                    message: localization.string(
                        "action.confirmation.message",
                        defaultValue: "此运行链接将立即锁定屏幕。"
                    ),
                    confirmButtonTitle: localization.string(
                        "action.confirmation.confirm",
                        defaultValue: "锁定"
                    )
                ),
                externalInvocationPolicy: .confirmAlways,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
        ]
    }

    func activate(context _: PluginRuntimeContext) {
        updateState {
            isActive = true
            lastErrorMessage = nil
        }
    }

    func deactivate(reason _: PluginDeactivationReason) {
        activationGeneration &+= 1
        let taskToCancel = panelLockTask
        panelLockTask = nil
        let handleToCancel = activeActionHandle
        activeActionHandle = nil
        updateState {
            isActive = false
            if case .queued = lockState {
                lockState = .idle
            }
            lastErrorMessage = nil
        }
        taskToCancel?.cancel()
        handleToCancel?.cancel()
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard isValidActionReference(reference) else {
            return .unavailable(
                reference.parameters == .empty
                    ? PluginKitLocalization.actionUnavailable
                    : PluginKitLocalization.actionInvalidParameters
            )
        }
        guard isActive, !isLocking else {
            return .unavailable(PluginKitLocalization.actionUnavailable)
        }
        return .available
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        guard isValidActionReference(invocation.reference) else {
            return ActionExecutionHandle {
                .failed(message: PluginKitLocalization.actionInvalidParameters)
            }
        }
        guard isActive, !isLocking else {
            return ActionExecutionHandle {
                .failed(message: PluginKitLocalization.actionUnavailable)
            }
        }

        let expectedGeneration = activationGeneration
        var createdHandle: ActionExecutionHandle?
        let handle = ActionExecutionHandle { [weak self] in
            guard let self, !Task.isCancelled else { return .cancelled }
            guard self.isActive,
                  self.activationGeneration == expectedGeneration,
                  !self.isLocking
            else {
                return .failed(message: PluginKitLocalization.actionUnavailable)
            }
            let lockID = self.allocateLockID()
            self.activeActionHandle = createdHandle
            defer {
                if let createdHandle, self.activeActionHandle === createdHandle {
                    self.activeActionHandle = nil
                }
            }
            return await self.runLockRequest(lockID: lockID, expectedGeneration: expectedGeneration)
        }
        createdHandle = handle
        return handle
    }

    func handleCommand(id: String) {
        guard id == ActionID.execute else {
            return
        }

        handleAction(.invokeAction(controlID: ControlID.execute))
    }

    func handleAction(_ action: PluginPanelAction) {
        guard isActive,
              !isLocking,
              case let .invokeAction(controlID) = action,
              controlID == ControlID.execute
        else {
            return
        }

        let generation = activationGeneration
        let lockID = allocateLockID()
        updateState {
            lockState = .queued(id: lockID)
            lastErrorMessage = nil
        }

        panelLockTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activationGeneration == generation {
                    self.panelLockTask = nil
                }
            }
            guard !Task.isCancelled,
                  self.isActive,
                  self.activationGeneration == generation,
                  self.lockState == .queued(id: lockID)
            else {
                return
            }
            _ = await self.runLockRequest(lockID: lockID, expectedGeneration: generation)
        }
    }

    private var actionSearchKeywords: [String] {
        var seen: Set<String> = []
        let candidates = [
            localization.string("metadata.title", defaultValue: "锁定屏幕"),
            localization.string("metadata.description", defaultValue: "立即锁定屏幕"),
            "lock",
            "screen",
            "lock screen",
            "lockscreen",
            "锁屏",
            "锁定屏幕",
            "鎖屏",
        ]
        return candidates.filter { seen.insert($0).inserted }
    }

    private var lockFailureMessage: String {
        localization.string(
            "error.lockFailed",
            defaultValue: "无法立即锁定屏幕。"
        )
    }

    private func allocateLockID() -> UInt64 {
        nextLockID &+= 1
        return nextLockID
    }

    private func updateState(_ mutation: () -> Void) {
        let previousEnabled = rowState.isEnabled
        let previousError = lastErrorMessage
        mutation()
        if rowState.isEnabled != previousEnabled || lastErrorMessage != previousError {
            onStateChange?()
        }
    }

    private func isValidActionReference(_ reference: ActionReference) -> Bool {
        reference.key.providerID == metadata.id
            && reference.key.actionID == ActionID.execute
            && reference.schemaVersion == 1
            && reference.parameters == .empty
    }

    private func runLockRequest(
        lockID: UInt64,
        expectedGeneration: UInt64
    ) async -> ActionExecutionResult {
        updateState {
            lockState = .running(id: lockID)
            lastErrorMessage = nil
        }

        let succeeded = await lockRequest()

        guard !Task.isCancelled,
              isActive,
              activationGeneration == expectedGeneration
        else {
            updateState {
                if lockState == .running(id: lockID) {
                    lockState = .idle
                }
            }
            return .cancelled
        }

        if succeeded {
            logger.info("Screen locked successfully")
            updateState {
                if lockState == .running(id: lockID) {
                    lockState = .idle
                }
            }
            return .succeeded()
        }

        let failureMessage = lockFailureMessage
        logger.error("Immediate screen lock failed")
        updateState {
            if lockState == .running(id: lockID) {
                lockState = .idle
            }
            lastErrorMessage = failureMessage
        }
        return .failed(message: failureMessage)
    }

    nonisolated private static func requestImmediateLock() async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let frameworkPath = "/System/Library/PrivateFrameworks/login.framework/login"
            guard let handle = dlopen(frameworkPath, RTLD_LAZY) else {
                _ = startScreenSaverFallback()
                return false
            }
            defer { dlclose(handle) }

            guard let symbol = dlsym(handle, "SACLockScreenImmediate") else {
                _ = startScreenSaverFallback()
                return false
            }

            typealias LockScreenFunction = @convention(c) () -> Int32
            let lockScreenImmediately = unsafeBitCast(symbol, to: LockScreenFunction.self)
            let result = lockScreenImmediately()
            guard result == 0 else {
                _ = startScreenSaverFallback()
                return false
            }
            return true
        }.value
    }

    nonisolated private static func startScreenSaverFallback() -> Bool {
        let task = Process()
        task.executableURL = URL(
            fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app/Contents/MacOS/ScreenSaverEngine"
        )

        do {
            try task.run()
            return true
        } catch {
            return false
        }
    }
}
