import AppKit
import MacToolsPluginKit
import SwiftUI

public final class AIUsagePluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        AIUsagePluginProvider(context: context)
    }
}

@MainActor
private struct AIUsagePluginProvider: PluginProvider {
    let context: PluginRuntimeContext
    func makePlugins() -> [any MacToolsPlugin] {
        [AIUsagePlugin(context: context)]
    }
}

@MainActor
final class AIUsagePlugin: MacToolsPlugin, PluginActionProviding, PluginSettingsPresenting, PluginDashboardPresenting, PluginApplicationActivityStateHandling, PluginRuntimeLocalizationRefreshing {
    var panelItems: [PluginPanelItem] {
        return [
            .widget(id: "widget", initialPlacement: .dashboard,
                    descriptor: descriptor, state: widgetState,
                    content: { [weak self] context in
                        self?.makeView(context: context) ?? AnyView(EmptyView())
                    })
                .onVisibilityChange { [weak self] visible in
                    if visible { self?.panelItemDidBecomeVisible("widget") }
                    else { self?.panelItemDidBecomeHidden("widget") }
                },
        ]
    }

    enum ControlID {
        static let access = "credential-access"
        static let keychain = "authorize-claude-keychain"
        static let menuBar = "menu-bar"
        static let interval = "refresh-interval"
        static let refresh = "refresh"
        static func provider(_ provider: AIUsageProvider) -> String { "enable-\(provider.rawValue)" }
        static func web(_ provider: AIUsageProvider) -> String { "web-\(provider.rawValue)" }
    }

    private enum ActionID {
        static let refresh = "refresh"
        static let toggleMenuBar = "toggle-menu-bar"
    }

    let model: AIUsageViewModel
    let strings: AIUsageStrings
    let assets: AIUsageProviderAssets
    private let menuBar = AIUsageMenuBarController()
    private var active = false
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?
    var requestSettingsPresentation: (() -> Void)?
    var requestDashboardPresentation: (() -> Void)?

    init(context: PluginRuntimeContext, model: AIUsageViewModel? = nil) {
        self.model = model ?? AIUsageViewModel(storage: context.storage)
        assets = AIUsageProviderAssets(bundle: context.resourceBundle)
        strings = AIUsageStrings(localization: PluginLocalization(bundle: context.resourceBundle))
        self.model.onChange = { [weak self] in
            self?.updateMenuBar()
            self?.onStateChange?()
        }
        self.model.onPresentationTick = { [weak self] in self?.updateMenuBar() }
        menuBar.openDashboard = { [weak self] in self?.requestDashboardPresentation?() }
        menuBar.openSettings = { [weak self] in self?.requestSettingsPresentation?() }
    }

    var metadata: PluginMetadata {
        PluginMetadata(id: "ai-usage", title: strings.text("metadata.title", "AI 用量"),
                       iconName: "gauge.with.dots.needle.33percent", iconTint: .blue, order: 23,
                       defaultDescription: strings.text("metadata.description", "查看 Codex 与 Claude Code 订阅额度和重置时间"))
    }

    var descriptor: PluginPanelWidgetDescriptor {
        let providers = model.preferences.enabledProviders
        let height: Int
        if providers.isEmpty {
            height = 16
        } else {
            let content = providers.reduce(0) { total, provider in
                total + (model.states[provider]?.snapshot.map { 94 + max(0, $0.windows.count - 1) * 45 + (model.states[provider]?.failure == nil ? 0 : 32) } ?? 84)
            }
            height = Int(ceil(Double(28 + content + max(0, providers.count - 1) * 25) / 8))
        }
        return PluginPanelWidgetDescriptor(span: PluginPanelWidgetSpan(width: 4, height: height)!)
    }

    var widgetState: PluginPanelWidgetState {
        PluginPanelWidgetState(subtitle: metadata.defaultDescription,
                             isActive: model.states.values.contains { $0.snapshot != nil },
                             isEnabled: true, isAvailable: true, errorMessage: nil)
    }

    func makeView(context: PluginPanelWidgetContext) -> AnyView {
        AnyView(AIUsageComponentView(model: model, strings: strings, assets: assets) { [weak self] in
            context.dismiss()
            self?.requestSettingsPresentation?()
        })
    }

    func activate(context: PluginRuntimeContext) { active = true; model.start(); updateMenuBar() }
    func deactivate(reason: PluginDeactivationReason) { active = false; model.stop(); menuBar.remove() }
    func refresh() { model.refresh(); updateMenuBar() }
    func refreshLocalization() { updateMenuBar() }
    func applicationActivityStateDidChange(_ state: PluginApplicationActivityState) { model.setActivity(state) }
    func panelItemDidBecomeVisible(_ surface: String) {
        if surface == "widget" { model.panelVisible = true }
        model.refresh()
    }
    func panelItemDidBecomeHidden(_ surface: String) {
        if surface == "widget" { model.panelVisible = false }
    }

    func updateMenuBar() {
        let preferences = model.preferences
        guard active, preferences.showsMenuBar, !preferences.enabledProviders.isEmpty else {
            menuBar.remove(); return
        }
        menuBar.update(.make(providers: preferences.enabledProviders, states: model.states,
                             interval: Double(preferences.refreshInterval), now: Date(), strings: strings), assets: assets)
    }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.refresh),
                title: strings.text("action.refresh.title", "刷新用量"),
                description: strings.text("action.refresh.description", "手动刷新已启用服务的订阅额度。"),
                keywords: [metadata.title, "AI", "quota", "refresh", "Codex", "Claude"],
                systemImage: "arrow.clockwise",
                risk: .safe,
                externalInvocationPolicy: .unavailable,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.toggleMenuBar),
                title: strings.text("action.toggleMenuBar.title", "切换菜单栏用量"),
                description: strings.text("action.toggleMenuBar.description", "显示或隐藏菜单栏中的 AI 用量摘要。"),
                keywords: [metadata.title, "AI", "menu bar", "quota", "toggle"],
                systemImage: "menubar.rectangle",
                risk: .safe,
                externalInvocationPolicy: .unavailable,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
        ]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard reference.key.providerID == metadata.id,
              reference.schemaVersion == 1,
              reference.parameters == .empty else {
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
        guard active else {
            return .unavailable(strings.text("action.refresh.inactive", "AI 用量尚未启动。"))
        }
        switch reference.key.actionID {
        case ActionID.refresh:
            guard !model.preferences.queryableProviders.isEmpty else {
                return .unavailable(strings.text("action.refresh.unavailable", "请先在设置中启用服务并允许读取凭据。"))
            }
            return .available
        case ActionID.toggleMenuBar:
            guard !model.preferences.enabledProviders.isEmpty || model.preferences.showsMenuBar else {
                return .unavailable(strings.text("action.toggleMenuBar.unavailable", "请先在设置中启用至少一个服务。"))
            }
            return .available
        default:
            return .unavailable(PluginKitLocalization.actionUnavailable)
        }
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        let availability = actionAvailability(for: invocation.reference)
        guard availability.isAvailable else {
            return ActionExecutionHandle {
                .failed(message: availability.reason ?? PluginKitLocalization.actionUnavailable)
            }
        }
        switch invocation.reference.key.actionID {
        case ActionID.refresh:
            return ActionExecutionHandle { [weak self] in
                guard let self, !Task.isCancelled else { return .cancelled }
                switch await self.model.refreshAndAwait(manual: true) {
                case .startedSucceeded:
                    return .succeeded()
                case let .startedFailed(failures):
                    return .failed(message: self.refreshFailureMessage(for: failures))
                case .skipped:
                    return .failed(message: self.skippedRefreshMessage())
                case .cancelled:
                    return .cancelled
                }
            }
        case ActionID.toggleMenuBar:
            return ActionExecutionHandle { [weak self] in
                guard let self else { return .cancelled }
                let previous = self.model.preferences.showsMenuBar
                self.model.updatePreferences { $0.showsMenuBar.toggle() }
                guard self.model.preferences.showsMenuBar != previous else {
                    return .failed(message: PluginKitLocalization.actionUnavailable)
                }
                let message = self.model.preferences.showsMenuBar
                    ? self.strings.text("action.toggleMenuBar.shown", "已在菜单栏显示用量。")
                    : self.strings.text("action.toggleMenuBar.hidden", "已隐藏菜单栏用量。")
                return .succeeded(message: message)
            }
        default:
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionUnavailable) }
        }
    }

    private func skippedRefreshMessage() -> String {
        guard active else {
            return strings.text("action.refresh.inactive", "AI 用量尚未启动。")
        }
        guard !model.preferences.queryableProviders.isEmpty else {
            return strings.text("action.refresh.unavailable", "请先在设置中启用服务并允许读取凭据。")
        }
        return PluginKitLocalization.actionUnavailable
    }

    private func refreshFailureMessage(for failures: [AIUsageProviderFailure]) -> String {
        let entries = failures.compactMap { entry -> (AIUsageProvider, String)? in
            let message = strings.failure(entry.failure, provider: entry.provider)
            return message.isEmpty ? nil : (entry.provider, message)
        }
        guard !entries.isEmpty else {
            return PluginKitLocalization.actionFailed
        }
        let uniqueMessages = Set(entries.map(\.1))
        if entries.count == 1 || uniqueMessages.count == 1 {
            return entries[0].1
        }
        return entries.map { "\($0.0.title) · \($0.1)" }.joined(separator: "\n")
    }
}

extension AIUsagePlugin: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    var onPersistentPreferencesChange: (() -> Void)? {
        get { model.onPersistentPreferencesChange }
        set { model.onPersistentPreferencesChange = newValue }
    }
    func makePortablePreferencesBackup() -> Data? { model.portableBackup() }
    func restorePortablePreferences(from data: Data) { _ = restorePortablePreferencesReportingResult(from: data) }
    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        guard model.restorePortableBackup(data) else { return false }
        updateMenuBar()
        onStateChange?()
        return true
    }
}

@MainActor
extension AIUsagePlugin: PluginVoiceQueryProviding {
    var voiceQueries: [PluginVoiceQuery] {
        [.init(id: "quota-summary", title: metadata.title,
               description: "Cached Codex and Claude Code quota windows and reset times. Report stale samples as historical. No credentials or plan details.",
               includesPrivateContent: true,
               confirmation: .init(
                   title: metadata.title,
                   message: strings.localization.string("voice.share.message", defaultValue: "将已缓存的用量和重置时间发送至 OpenAI？"),
                   confirmButtonTitle: strings.localization.string("voice.share.button", defaultValue: "允许")
               ))]
    }

    func readVoiceQuery(id: String) async throws -> String {
        guard id == "quota-summary" else { throw CocoaError(.featureUnsupported) }
        let now = Date()
        let value = model.preferences.queryableProviders.map { provider -> [String: Any] in
            let state = model.states[provider] ?? AIUsageProviderState()
            guard let snapshot = state.snapshot else { return ["provider": provider.title, "available": false] }
            let windows = snapshot.windows.prefix(12).map { window -> [String: Any] in
                var result: [String: Any] = ["id": window.id, "remainingPercent": window.remainingPercent]
                result["resetsAt"] = window.resetsAt?.ISO8601Format()
                result["durationSeconds"] = window.duration
                return result
            }
            return ["provider": provider.title, "windows": windows, "fetchedAt": snapshot.fetchedAt.ISO8601Format(),
                    "stale": state.isStale(at: now, interval: TimeInterval(model.preferences.refreshInterval))]
        }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}
