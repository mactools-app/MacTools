import AppKit
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

// MARK: - Factory

public final class QuitAppsPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        QuitAppsPluginProvider(context: context)
    }
}

@MainActor
private struct QuitAppsPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [QuitAppsPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

// MARK: - Plugin

@MainActor
final class QuitAppsPlugin: MacToolsPlugin, DropZoneAnchorProviding, PluginActionProviding {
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
                control: .button,
                state: state,
                menuActionBehavior: descriptor.menuActionBehavior,
                action: { [weak self] in self?.handleAction($0) }
            ),
        ]
    }

    private enum ActionID {
        static let chooseApps = "choose-apps"
    }

    // MARK: Metadata

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "quit-apps",
            title: localization.string("metadata.title", defaultValue: "退出应用"),
            iconName: "power",
            iconTint: Color(nsColor: .systemRed),
            order: 96,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "选择并退出正在运行的应用"
            )
        )
    }

    private var chooseAppsActionKey: ActionKey {
        ActionKey(providerID: metadata.id, actionID: ActionID.chooseApps)
    }

    private var noRunningAppsMessage: String {
        localization.string("panel.subtitle.none", defaultValue: "无正在运行的应用")
    }

    let rowDescriptor: PluginPanelRowDescriptor

    // MARK: DropZoneAnchorProviding

    var anchorRectProvider: (() -> NSRect?)?

    // MARK: Callbacks

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    // MARK: Private State

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "QuitAppsPlugin"
    )
    private let localization: PluginLocalization
    private let runningAppCountProvider: () -> Int
    private let selectionPresenter: (() -> Bool)?
    private var selectionWindow: QuitAppsSelectionWindow?
    private var runningAppCount: Int = 0
    private var isDeactivated = false
    private var lastErrorMessage: String?
    private var appObservers: [NSObjectProtocol] = []

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        runningAppCountProvider: @escaping () -> Int = {
            QuitAppsApplicationCatalog.currentApplicationCount()
        },
        selectionPresenter: (() -> Bool)? = nil
    ) {
        self.localization = localization
        self.runningAppCountProvider = runningAppCountProvider
        self.selectionPresenter = selectionPresenter
        self.rowDescriptor = PluginPanelRowDescriptor(
            controlStyle: .button,
            menuActionBehavior: .dismissBeforeHandling,
            buttonTitleProvider: { localization.string("panel.button.choose", defaultValue: "选择") }
        )
    }

    // MARK: - Panel row

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: runningAppCount > 0
                ? localization.format(
                    "panel.subtitle.runningCountFormat",
                    defaultValue: "正在运行 %d 个应用",
                    runningAppCount
                )
                : noRunningAppsMessage,
            isOn: false,
            isEnabled: !isDeactivated && runningAppCount > 0,
            isAvailable: !isDeactivated,
            detail: nil,
            errorMessage: lastErrorMessage
        )
    }

    var permissionRequirements: [PluginPermissionRequirement] { [] }
    var shortcutDefinitions: [PluginShortcutDefinition] { [] }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: chooseAppsActionKey,
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: [metadata.title, metadata.defaultDescription, "quit", "apps"],
                systemImage: metadata.iconName,
                externalInvocationPolicy: .unavailable,
                capabilities: [.foregroundInteractive, .opensInterface]
            ),
        ]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard !isDeactivated, reference.key == chooseAppsActionKey else {
            return .unavailable(PluginKitLocalization.actionUnavailable)
        }
        guard reference.schemaVersion == 1, reference.parameters == .empty else {
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
        return runningAppCount > 0
            ? .available
            : .unavailable(noRunningAppsMessage)
    }

    // MARK: Lifecycle

    func activate(context: PluginRuntimeContext) {
        isDeactivated = false
        refreshRunningAppCount()
        setupAppObservers()
    }

    func deactivate(reason: PluginDeactivationReason) {
        isDeactivated = true
        lastErrorMessage = nil
        removeAppObservers()
        closeSelectionWindow()
        onStateChange?()
    }

    func refresh() {
        refreshRunningAppCount()
    }

    // MARK: Action

    func handleAction(_ action: PluginPanelAction) {
        guard !isDeactivated else { return }
        switch action {
        case .invokeAction(let controlID):
            if controlID == "execute" {
                _ = presentSelectionWindow()
            }
        default:
            break
        }
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(isGranted: true, footnote: nil)
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        guard invocation.reference.key == chooseAppsActionKey else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionUnavailable) }
        }
        guard invocation.reference.schemaVersion == 1, invocation.reference.parameters == .empty else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
        }
        guard invocation.mode == .foreground,
              ![.automaticRule, .runLink, .appIntent, .cli].contains(invocation.source)
        else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionUnavailable) }
        }
        return ActionExecutionHandle { [weak self] in
            guard let self, !Task.isCancelled else { return .cancelled }
            guard !self.isDeactivated else {
                return .failed(message: PluginKitLocalization.actionUnavailable)
            }
            return self.presentSelectionWindow()
        }
    }

    func handleQuitOutcome(_ outcome: QuitAppsQuitOutcome) {
        if let errorMessage = outcome.errorMessage {
            logger.error("Quit apps completed with error: \(errorMessage, privacy: .public)")
        }
        let nextCount = runningAppCountProvider()
        let nextError = nextCount == 0 ? nil : outcome.errorMessage
        let changed = runningAppCount != nextCount || lastErrorMessage != nextError
        runningAppCount = nextCount
        lastErrorMessage = nextError
        if changed {
            onStateChange?()
        }
    }

    // MARK: Private – App Count

    private func refreshRunningAppCount() {
        let count = runningAppCountProvider()
        let clearedError = count == 0 && lastErrorMessage != nil
        guard runningAppCount != count || clearedError else { return }
        runningAppCount = count
        if count == 0 {
            lastErrorMessage = nil
        }
        onStateChange?()
    }

    private func setErrorMessage(_ message: String?) {
        guard lastErrorMessage != message else { return }
        lastErrorMessage = message
        onStateChange?()
    }

    private func setupAppObservers() {
        guard appObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let launched = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshRunningAppCount() }
        }
        let terminated = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshRunningAppCount() }
        }
        appObservers = [launched, terminated]
    }

    private func removeAppObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in appObservers { nc.removeObserver(obs) }
        appObservers.removeAll()
    }

    // MARK: Private – Window

    @discardableResult
    private func presentSelectionWindow() -> ActionExecutionResult {
        refreshRunningAppCount()
        guard runningAppCount > 0 else {
            return .failed(message: noRunningAppsMessage)
        }
        setErrorMessage(nil)

        if let selectionPresenter {
            guard selectionPresenter() else {
                setErrorMessage(PluginKitLocalization.actionFailed)
                return .failed(message: PluginKitLocalization.actionFailed)
            }
            return .succeeded()
        }
        if let existing = selectionWindow, existing.isVisible {
            PluginPresentationSafety.prepareForWindowOrdering(existing)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return .succeeded()
        }

        let window = QuitAppsSelectionWindow(
            localization: localization,
            onQuitOutcome: { [weak self] outcome in
                self?.handleQuitOutcome(outcome)
            },
            onErrorMessageChange: { [weak self] message in
                self?.setErrorMessage(message)
            },
            onDismiss: { [weak self] in
                self?.closeSelectionWindow()
            }
        )
        guard !window.isEmpty else {
            window.dismiss(notifyingOwner: false)
            refreshRunningAppCount()
            return .failed(message: noRunningAppsMessage)
        }
        positionWindow(window)
        PluginPresentationSafety.prepareForWindowOrdering(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        selectionWindow = window
        return .succeeded()
    }

    private func closeSelectionWindow() {
        guard let window = selectionWindow else { return }
        selectionWindow = nil
        window.dismiss(notifyingOwner: false)
    }

    private func positionWindow(_ window: NSWindow) {
        let windowSize = window.frame.size

        if let anchorRect = anchorRectProvider?() {
            let screenMaxX = NSScreen.main?.frame.maxX ?? 1440
            let rawX = anchorRect.midX - windowSize.width / 2
            let x = max(8, min(rawX, screenMaxX - windowSize.width - 8))
            let y = anchorRect.minY - windowSize.height - 4
            window.setFrameOrigin(NSPoint(x: x, y: y))
            return
        }

        guard let screen = NSScreen.main else { return }
        let menuBarThickness = NSStatusBar.system.thickness
        let x = screen.frame.midX - windowSize.width / 2
        let y = screen.frame.maxY - menuBarThickness - windowSize.height - 12
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
