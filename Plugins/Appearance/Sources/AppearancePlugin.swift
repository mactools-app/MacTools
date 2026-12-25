import AppKit
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class AppearancePluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        AppearancePluginProvider(context: context)
    }
}

@MainActor
private struct AppearancePluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [AppearancePlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class AppearancePlugin: MacToolsPlugin, PluginPanelCompactSwitchProviding, PluginActionProviding, PluginActionPermissionProviding {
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
        static let setMode = "set-mode"
    }
    private enum PermissionID {
        static let automation = "automation"
    }
    private enum ValidatedAction {
        case toggle
        case setEnabled(Bool)
        case setMode(SystemAppearanceMode)
    }
    private enum ActionValidationResult {
        case valid(ValidatedAction)
        case invalid(String)
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "appearance",
            title: localization.string("metadata.title", defaultValue: "深色模式"),
            iconName: "circle.lefthalf.filled",
            iconTint: Color(nsColor: .systemIndigo),
            order: 30,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "切换系统亮色与深色外观"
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

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools", category: "AppearancePlugin")
    private let localization: PluginLocalization
    private var isDarkMode: Bool = false
    private let appearanceController: any SystemAppearanceControlling
    private let readSystemDarkMode: @MainActor () -> Bool
    private let applyDarkMode: @MainActor (Bool) -> Bool
    private var appearanceSnapshot: SystemAppearanceSnapshot?
    private var isActive = true
    private var lastErrorMessage: String?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        appearanceController: (any SystemAppearanceControlling)? = nil,
        readSystemDarkMode: @escaping @MainActor () -> Bool = AppearancePlugin.readSystemDarkMode,
        applyDarkMode: (@MainActor (Bool) -> Bool)? = nil
    ) {
        self.localization = localization
        self.appearanceController = appearanceController ?? SystemAppearanceController()
        self.readSystemDarkMode = readSystemDarkMode
        let logger = self.logger
        self.applyDarkMode = applyDarkMode ?? { enable in
            Self.executeDarkModeScript(enable, logger: logger)
        }
        appearanceSnapshot = try? self.appearanceController.read()
        isDarkMode = appearanceSnapshot?.isDark ?? readSystemDarkMode()
        observeSystemAppearanceChanges()
    }

    deinit {
        if let observer = themeObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: isDarkMode
                ? localization.string("panel.subtitle.enabled", defaultValue: "已开启")
                : localization.string("panel.subtitle.disabled", defaultValue: "已关闭"),
            isOn: isDarkMode,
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
                    defaultValue: "切换系统外观时需要控制系统事件。"
                )
            ),
        ]
    }
    var shortcutDefinitions: [PluginShortcutDefinition] { [] }

    var actionDefinitions: [ActionDefinition] {
        let title = localization.string("metadata.title", defaultValue: "深色模式")
        let description = localization.string(
            "metadata.description",
            defaultValue: "切换系统亮色与深色外观"
        )
        let enableDarkTitle = localization.string("action.enableDark.title", defaultValue: "启用深色模式")
        let enableLightTitle = localization.string("action.enableLight.title", defaultValue: "启用浅色模式")
        let setModeTitle = localization.string("action.setMode.title", defaultValue: "设置系统外观")
        let setModeDescription = localization.string("action.setMode.description", defaultValue: "选择自动、浅色或深色系统外观。")
        let modeParameterTitle = localization.string("parameter.mode.title", defaultValue: "Appearance")

        return [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle),
                title: title,
                description: description,
                keywords: Self.deduplicatedKeywords([
                    title,
                    description,
                    enableDarkTitle,
                    enableLightTitle,
                    modeParameterTitle,
                    "appearance",
                    "dark mode",
                    "light mode",
                    "theme",
                    "toggle",
                    "深色模式",
                    "浅色模式",
                    "暗黑模式",
                    "系统外观",
                ]),
                systemImage: metadata.iconName,
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
                title: title,
                description: description,
                keywords: Self.deduplicatedKeywords([
                    title,
                    description,
                    enableDarkTitle,
                    enableLightTitle,
                    modeParameterTitle,
                    "appearance",
                    "dark mode",
                    "light mode",
                    "theme",
                    "set",
                    "深色模式",
                    "浅色模式",
                    "暗黑模式",
                    "系统外观",
                ]),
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
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setMode),
                title: setModeTitle,
                description: setModeDescription,
                keywords: Self.deduplicatedKeywords([
                    setModeTitle,
                    setModeDescription,
                    title,
                    modeParameterTitle,
                    localization.string("action.mode.auto", defaultValue: "System Appearance: Auto"),
                    localization.string("action.mode.light", defaultValue: "System Appearance: Light"),
                    localization.string("action.mode.dark", defaultValue: "System Appearance: Dark"),
                    "appearance",
                    "automatic",
                    "auto",
                    "light",
                    "dark",
                    "dark mode",
                    "light mode",
                    "theme",
                    "系统外观",
                    "深色模式",
                    "浅色模式",
                    "自动外观",
                ]),
                systemImage: metadata.iconName,
                parameters: [.init(id: "mode", title: modeParameterTitle, kind: .string)],
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
        ]
    }

    var actionCatalogEntries: [ActionCatalogEntry] {
        [
            ActionCatalogEntry(
                reference: toggleActionReference,
                title: isDarkMode
                    ? localization.string("action.enableLight.title", defaultValue: "启用浅色模式")
                    : localization.string("action.enableDark.title", defaultValue: "启用深色模式"),
                subtitle: isDarkMode
                    ? localization.string("panel.subtitle.enabled", defaultValue: "已开启")
                    : localization.string("panel.subtitle.disabled", defaultValue: "已关闭"),
                presentationState: isDarkMode ? .active : .inactive
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: true),
                title: localization.string("action.enableDark.title", defaultValue: "启用深色模式")
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: false),
                title: localization.string("action.enableLight.title", defaultValue: "启用浅色模式")
            ),
        ] + SystemAppearanceMode.allCases.map { mode in
            ActionCatalogEntry(
                reference: modeReference(mode),
                title: localization.string("action.mode.\(mode.rawValue)", defaultValue: "System Appearance: \(mode.title)"),
                presentationState: appearanceSnapshot?.mode == mode ? .active : .inactive
            )
        }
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
        guard id == PermissionID.automation else { return }
        requestPermissionGuidance?(PermissionID.automation)
    }
    func permissionRequirementIDs(for actionKey: ActionKey) -> [String] {
        guard actionKey.providerID == metadata.id else { return [] }
        switch actionKey.actionID {
        case ActionID.toggle, ActionID.setEnabled:
            return [PermissionID.automation]
        default:
            return []
        }
    }
    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    func activate(context: PluginRuntimeContext) {
        let wasInactive = !isActive
        isActive = true
        observeSystemAppearanceChanges()
        let snapshot = try? appearanceController.read()
        let current = snapshot?.isDark ?? readSystemDarkMode()
        let stateChanged = current != isDarkMode || snapshot != appearanceSnapshot
        isDarkMode = current
        appearanceSnapshot = snapshot
        if stateChanged {
            lastErrorMessage = nil
        }
        if wasInactive || stateChanged {
            onStateChange?()
        }
    }

    func deactivate(reason: PluginDeactivationReason) {
        isActive = false
        if let observer = themeObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            themeObserver = nil
        }
        lastErrorMessage = nil
        onStateChange?()
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        switch validateAction(reference) {
        case let .invalid(message):
            return .unavailable(message)
        case .valid(.toggle), .valid(.setEnabled):
            return .available
        case .valid(.setMode):
            return appearanceSnapshot == nil
                ? .unavailable(SystemAppearanceError.unavailable.localizedDescription)
                : .available
        }
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        ActionExecutionHandle { [weak self] in
            guard let self, !Task.isCancelled else { return .cancelled }
            let targetEnabled: Bool
            switch self.validateAction(invocation.reference) {
            case let .invalid(message):
                return .failed(message: message)
            case .valid(.toggle):
                targetEnabled = !self.currentSystemDarkMode()
            case let .valid(.setEnabled(enabled)):
                targetEnabled = enabled
            case let .valid(.setMode(mode)):
                return self.applyAppearanceMode(mode)
            }
            return self.setDarkMode(targetEnabled)
                ? .succeeded()
                : .failed(message: self.toggleFailureMessage)
        }
    }

    func refresh() {
        guard isActive else { return }
        let snapshot = try? appearanceController.read()
        let current = snapshot?.isDark ?? readSystemDarkMode()
        if current != isDarkMode || snapshot != appearanceSnapshot {
            isDarkMode = current
            appearanceSnapshot = snapshot
            lastErrorMessage = nil
            onStateChange?()
        }
    }

    func handleAction(_ action: PluginPanelAction) {
        guard isActive, case let .setSwitch(enable) = action else { return }
        setDarkMode(enable)
    }

    // MARK: - Private

    private var toggleFailureMessage: String {
        localization.string(
            "error.toggleFailed",
            defaultValue: "切换系统外观失败。"
        )
    }

    private func validateAction(_ reference: ActionReference) -> ActionValidationResult {
        guard isActive,
              reference.key.providerID == metadata.id,
              reference.schemaVersion == 1 else {
            return .invalid(PluginKitLocalization.actionUnavailable)
        }
        switch reference.key.actionID {
        case ActionID.toggle:
            guard reference.parameters.entries.isEmpty else {
                return .invalid(PluginKitLocalization.actionInvalidParameters)
            }
            return .valid(.toggle)
        case ActionID.setEnabled:
            guard reference.parameters.entries.count == 1,
                  case let .boolean(enabled)? = reference.parameters["enabled"] else {
                return .invalid(PluginKitLocalization.actionInvalidParameters)
            }
            return .valid(.setEnabled(enabled))
        case ActionID.setMode:
            guard reference.parameters.entries.count == 1,
                  case let .string(rawMode)? = reference.parameters["mode"],
                  let mode = SystemAppearanceMode(rawValue: rawMode) else {
                return .invalid(PluginKitLocalization.actionInvalidParameters)
            }
            return .valid(.setMode(mode))
        default:
            return .invalid(PluginKitLocalization.actionUnavailable)
        }
    }

    private func currentSystemDarkMode() -> Bool {
        if let snapshot = try? appearanceController.read() {
            return snapshot.isDark
        }
        return readSystemDarkMode()
    }

    private static func readSystemDarkMode() -> Bool {
        CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        let style = CFPreferencesCopyValue(
            "AppleInterfaceStyle" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? String
        return style == "Dark"
    }

    private static func deduplicatedKeywords(_ candidates: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private static func executeDarkModeScript(_ enable: Bool, logger: Logger) -> Bool {
        let script = """
        tell application "System Events"
            tell appearance preferences
                set dark mode to \(enable ? "true" : "false")
            end tell
        end tell
        """
        guard let appleScript = NSAppleScript(source: script) else {
            logger.error("Failed to create dark mode AppleScript")
            return false
        }
        var error: NSDictionary?
        _ = appleScript.executeAndReturnError(&error)
        if let error {
            logger.error("Failed to set dark mode: \(error)")
            return false
        }
        return true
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

    private func modeReference(_ mode: SystemAppearanceMode) -> ActionReference {
        ActionReference(key: .init(providerID: metadata.id, actionID: ActionID.setMode),
                        parameters: try! .init(["mode": .string(mode.rawValue)]))
    }

    private func applyAppearanceMode(_ mode: SystemAppearanceMode) -> ActionExecutionResult {
        let setError: Error?
        do {
            try appearanceController.setMode(mode)
            setError = nil
        } catch {
            setError = error
        }
        let snapshot = try? appearanceController.read()
        let current = snapshot?.isDark ?? readSystemDarkMode()
        appearanceSnapshot = snapshot
        isDarkMode = current
        if let failure = setError ?? (appearanceSnapshot?.mode == mode ? nil : SystemAppearanceError.verificationFailed(restored: false)) {
            let message = failure.localizedDescription
            lastErrorMessage = message
            onStateChange?()
            return .failed(message: message)
        }
        lastErrorMessage = nil
        onStateChange?()
        return .succeeded()
    }

    @discardableResult
    private func setDarkMode(_ enable: Bool) -> Bool {
        let applied = applyDarkMode(enable)
        let snapshot = try? appearanceController.read()
        let current = snapshot?.isDark ?? readSystemDarkMode()
        let verified = applied && current == enable
        isDarkMode = current
        appearanceSnapshot = snapshot
        if verified {
            lastErrorMessage = nil
            onStateChange?()
            return true
        } else {
            if applied {
                logger.error("System dark mode did not reach requested state: \(enable)")
            }
            lastErrorMessage = toggleFailureMessage
            onStateChange?()
            return false
        }
    }

    private func observeSystemAppearanceChanges() {
        guard themeObserver == nil else { return }
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refresh()
            }
        }
    }
}


@MainActor
extension AppearancePlugin: PluginVoiceQueryProviding {
    var voiceQueries: [PluginVoiceQuery] {
        [.init(id: "appearance-state", title: metadata.title, description: "Fresh system appearance policy (automatic, light or dark) and the currently rendered theme.")]
    }
    func readVoiceQuery(id: String) async throws -> String {
        guard id == "appearance-state" else { throw CocoaError(.featureUnsupported) }
        let snapshot = try appearanceController.read()
        let value: [String: Any] = ["sampledAt": Date.now.ISO8601Format(), "mode": snapshot.mode.rawValue, "isDark": snapshot.isDark]
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }
}
