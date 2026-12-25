import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class DisplaySleepPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        DisplaySleepPluginProvider(context: context)
    }
}

@MainActor
private struct DisplaySleepPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [DisplaySleepPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class DisplaySleepPlugin:
    MacToolsPlugin, PluginCommandProviding, PluginActionProviding {
    private enum ID {
        static let plugin = "display-sleep"
        static let execute = "execute"
        static let actionSchemaVersion = 1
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
            id: ID.plugin,
            title: localization.string("metadata.title", defaultValue: "显示器休眠"),
            iconName: "display",
            iconTint: Color(nsColor: .systemIndigo),
            order: 97,
            defaultDescription: localization.string("metadata.description", defaultValue: "立即让显示器休眠")
        )
    }

    let rowDescriptor: PluginPanelRowDescriptor

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "DisplaySleepPlugin"
    )
    private let localization: PluginLocalization
    private let presentationPreparation: @MainActor @Sendable () -> Void
    private let displaySleepRequest: @MainActor @Sendable () async -> Bool
    private var isActive = true
    private var hasSleepFailure = false
    private var stateGeneration: UInt64 = 0

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        presentationPreparation: @escaping @MainActor @Sendable () -> Void = {
            PluginPresentationSafety.prepareForWindowOrdering()
        },
        displaySleepRequest: @escaping @MainActor @Sendable () async -> Bool = {
            await DisplaySleepPlugin.runDisplaySleepCommand()
        }
    ) {
        self.localization = localization
        self.presentationPreparation = presentationPreparation
        self.displaySleepRequest = displaySleepRequest
        self.rowDescriptor = PluginPanelRowDescriptor(
            controlStyle: .button,
            menuActionBehavior: .dismissBeforeHandling,
            buttonTitleProvider: { localization.string("panel.button.sleep", defaultValue: "休眠") }
        )
    }

    func activate(context _: PluginRuntimeContext) {
        isActive = true
        hasSleepFailure = false
        stateGeneration &+= 1
    }

    func deactivate(reason _: PluginDeactivationReason) {
        isActive = false
        hasSleepFailure = false
        stateGeneration &+= 1
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: metadata.defaultDescription,
            isOn: false,
            isEnabled: isActive,
            isAvailable: true,
            detail: nil,
            errorMessage: hasSleepFailure ? sleepFailedMessage : nil
        )
    }

    var commandDefinitions: [PluginCommandDefinition] {
        [
            PluginCommandDefinition(
                id: ID.execute,
                title: localization.string(
                    "metadata.title",
                    defaultValue: "显示器休眠"
                ),
                description: localization.string(
                    "metadata.description",
                    defaultValue: "立即让显示器休眠"
                ),
                keywords: actionSearchKeywords,
                systemImage: metadata.iconName
            )
        ]
    }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: executeActionKey,
                parameterSchemaVersion: ID.actionSchemaVersion,
                title: localization.string("metadata.title", defaultValue: "显示器休眠"),
                description: localization.string(
                    "metadata.description",
                    defaultValue: "立即让显示器休眠"
                ),
                keywords: actionSearchKeywords,
                systemImage: metadata.iconName,
                confirmation: ActionConfirmation(
                    title: localization.string(
                        "action.confirmation.title",
                        defaultValue: "让显示器休眠？"
                    ),
                    message: localization.string(
                        "action.confirmation.message",
                        defaultValue: "此运行链接将立即关闭显示器。"
                    ),
                    confirmButtonTitle: localization.string(
                        "action.confirmation.confirm",
                        defaultValue: "休眠"
                    )
                ),
                externalInvocationPolicy: .confirmAlways,
                capabilities: [.automatic, .background, .foregroundInteractive, .changesDisplayConfiguration]
            ),
        ]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard isValidActionReference(reference) else {
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
        guard isActive else {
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
        guard isActive else {
            return ActionExecutionHandle {
                .failed(message: PluginKitLocalization.actionUnavailable)
            }
        }

        return ActionExecutionHandle { [weak self] in
            guard let self else { return .cancelled }
            return await self.sleepDisplays()
        }
    }

    func handleCommand(id: String) {
        guard id == ID.execute else {
            return
        }

        handleAction(.invokeAction(controlID: ID.execute))
    }

    func handleAction(_ action: PluginPanelAction) {
        guard isActive, case let .invokeAction(controlID) = action, controlID == ID.execute else {
            return
        }

        Task { @MainActor [weak self] in
            _ = await self?.sleepDisplays()
        }
    }

    private var executeActionKey: ActionKey {
        ActionKey(providerID: ID.plugin, actionID: ID.execute)
    }

    private var sleepFailedMessage: String {
        localization.string(
            "error.sleepFailed",
            defaultValue: "无法让显示器进入休眠。"
        )
    }

    private var actionSearchKeywords: [String] {
        var keywords: [String] = []
        let candidates = [
            metadata.title,
            metadata.defaultDescription,
            "Display Sleep",
            "display",
            "sleep",
            "turn off displays",
            "screen off",
            "monitor",
            "显示器休眠",
            "关闭显示器",
            "息屏",
            "熄屏",
            "顯示器睡眠",
            "關閉顯示器",
        ]
        for candidate in candidates where !candidate.isEmpty && !keywords.contains(candidate) {
            keywords.append(candidate)
        }
        return keywords
    }

    private func isValidActionReference(_ reference: ActionReference) -> Bool {
        reference.key == executeActionKey
            && reference.schemaVersion == ID.actionSchemaVersion
            && reference.parameters == .empty
    }

    @discardableResult
    private func sleepDisplays() async -> ActionExecutionResult {
        guard !Task.isCancelled else {
            return .cancelled
        }
        guard isActive else {
            return .failed(message: PluginKitLocalization.actionUnavailable)
        }

        stateGeneration &+= 1
        let requestGeneration = stateGeneration
        presentationPreparation()
        let succeeded = await displaySleepRequest()
        guard !Task.isCancelled else {
            return .cancelled
        }
        if succeeded {
            logger.info("Requested display sleep via pmset")
            if isActive && stateGeneration == requestGeneration && hasSleepFailure {
                hasSleepFailure = false
                onStateChange?()
            }
            return .succeeded()
        }

        logger.error("pmset displaysleepnow failed")
        if isActive && stateGeneration == requestGeneration {
            let changed = !hasSleepFailure
            hasSleepFailure = true
            if changed {
                onStateChange?()
            }
        }
        return .failed(message: sleepFailedMessage)
    }

    nonisolated static func runDisplaySleepCommand(
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/pmset"),
        arguments: [String] = ["displaysleepnow"]
    ) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let task = Process()
            task.executableURL = executableURL
            task.arguments = arguments
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = FileHandle.nullDevice
            let errorPipe = Pipe()
            task.standardError = errorPipe
            defer {
                try? errorPipe.fileHandleForReading.close()
                try? errorPipe.fileHandleForWriting.close()
            }

            do {
                try task.run()
                try? errorPipe.fileHandleForWriting.close()
                let errorData = (try? errorPipe.fileHandleForReading.readToEnd()) ?? Data()
                task.waitUntilExit()
                let succeeded = task.terminationReason == .exit && task.terminationStatus == 0
                if !succeeded {
                    let stderr = String(data: errorData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    Logger(
                        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
                        category: "DisplaySleepPlugin"
                    ).error(
                        "Display sleep command failed reason=\(task.terminationReason.rawValue, privacy: .public) status=\(task.terminationStatus, privacy: .public) stderr=\(stderr, privacy: .public)"
                    )
                }
                return succeeded
            } catch {
                Logger(
                    subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
                    category: "DisplaySleepPlugin"
                ).error(
                    "Failed to launch display sleep command: \(error.localizedDescription, privacy: .public)"
                )
                return false
            }
        }.value
    }
}
