import AppKit
import ApplicationServices
import Carbon
import Foundation
import SwiftUI
import MacToolsPluginKit

public final class TranslatorPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        TranslatorPluginProvider(context: context)
    }
}

@MainActor
private struct TranslatorPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [TranslatorPlugin(context: context)]
    }
}

typealias ScreenshotRegionCapturerFactory = @MainActor (@escaping () -> Bool) -> any ScreenshotRegionCapturing

@MainActor
final class TranslatorPlugin:
    MacToolsPlugin,
    PluginSettingsPresenting,
    PluginActionProviding,
    PluginActionPermissionProviding,
    PluginLegacyActionShortcutProviding,
    TranslatorEngineSelecting
{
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

    private enum APIKeyState: Equatable {
        case unknown
        case present
        case missing
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: TranslatorConstants.pluginID,
            title: localization.string("metadata.title", defaultValue: "翻译"),
            iconName: "text.bubble",
            iconTint: Color(nsColor: .systemBlue),
            order: 57,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "划词、截图与输入翻译，支持多引擎对比和本机文字提取"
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
    var requestSettingsPresentation: (() -> Void)?

    var onPersistentPreferencesChange: (() -> Void)?
    private let storage: PluginStorage
    private var _settingsModel: TranslatorSettingsModel?
    private var isSettingsPageVisible = false
    private var credentialAuthorization: PortableCredentialAuthorization { .init(storage: storage) }
    private let accessibilityTrustProvider: () -> Bool
    private let accessibilityTrustRequester: (Bool) -> Bool
    private let screenRecordingPermissionProvider: () -> Bool
    private let selectTranslationStarter: (() -> Void)?
    private let screenshotTranslationStarter: (() -> Void)?
    private let inputTranslationStarter: (() -> Void)?
    private let extractTextStarter: (() -> Void)?
    private let secretStore: any TranslatorSecretStoring
    private let languagePreferenceStore: LanguagePreferenceStore
    private let panelController: any TranslatorPanelControlling
    private let selectedTextCapturePipeline: SelectedTextCapturePipeline
    private let screenshotRegionCapturer: (any ScreenshotRegionCapturing)?
    private let screenshotRegionCapturerFactory: ScreenshotRegionCapturerFactory
    private let ocrTextRecognizer: (any OCRTextRecognizing)?
    private let translationProviderFactoryOverride: TranslatorProviderFactory?
    private let httpClient: any TranslatorHTTPClient
    private let providerProfileStore: TranslatorProviderProfileStore
    private let localization: PluginLocalization
    private var providerProfiles: [TranslatorProviderProfile]
    private var languagePair: TranslatorLanguagePair
    private var cachedAPIKeys: [String: String]
    private var didLoadProfileAPIKeys: Set<String>
    private var apiKeyState: APIKeyState
    private var coordinator: TranslatorCoordinator?

    init(
        context: PluginRuntimeContext = PluginRuntimeContext(pluginID: TranslatorConstants.pluginID),
        accessibilityTrustProvider: @escaping () -> Bool = AccessibilityCheck.isTrusted,
        accessibilityTrustRequester: @escaping (Bool) -> Bool = AccessibilityCheck.requestTrust,
        screenRecordingPermissionProvider: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
        selectTranslationStarter: (() -> Void)? = nil,
        screenshotTranslationStarter: (() -> Void)? = nil,
        inputTranslationStarter: (() -> Void)? = nil,
        extractTextStarter: (() -> Void)? = nil,
        secretStore: any TranslatorSecretStoring = OpenAICompatibleSecretStore(),
        panelController: (any TranslatorPanelControlling)? = nil,
        selectedTextCapturePipeline: SelectedTextCapturePipeline? = nil,
        screenshotRegionCapturer: (any ScreenshotRegionCapturing)? = nil,
        screenshotRegionCapturerFactory: ScreenshotRegionCapturerFactory? = nil,
        ocrTextRecognizer: (any OCRTextRecognizing)? = nil,
        translationProviderFactoryOverride: TranslatorProviderFactory? = nil,
        httpClient: any TranslatorHTTPClient = URLSession.shared,
        localization: PluginLocalization? = nil
    ) {
        let localization = localization ?? PluginLocalization(bundle: context.resourceBundle)
        self.localization = localization
        self.storage = context.storage
        _ = Self.portableStore(storage: context.storage).recover()
        self.accessibilityTrustProvider = accessibilityTrustProvider
        self.accessibilityTrustRequester = accessibilityTrustRequester
        self.screenRecordingPermissionProvider = screenRecordingPermissionProvider
        self.selectTranslationStarter = selectTranslationStarter
        self.screenshotTranslationStarter = screenshotTranslationStarter
        self.inputTranslationStarter = inputTranslationStarter
        self.extractTextStarter = extractTextStarter
        self.secretStore = secretStore
        self.panelController = panelController ?? TranslatorPanelController(localization: localization)
        self.selectedTextCapturePipeline = selectedTextCapturePipeline ?? .live(localization: localization)
        self.screenshotRegionCapturer = screenshotRegionCapturer
        self.screenshotRegionCapturerFactory = screenshotRegionCapturerFactory ?? { permissionProvider in
            ScreenshotRegionCapturer(screenRecordingPermissionProvider: permissionProvider)
        }
        self.ocrTextRecognizer = ocrTextRecognizer
        self.translationProviderFactoryOverride = translationProviderFactoryOverride
        self.httpClient = httpClient
        let providerProfileStore = TranslatorProviderProfileStore(storage: context.storage, localization: localization)
        let providerProfiles = providerProfileStore.loadProfiles()
        self.providerProfileStore = providerProfileStore
        self.providerProfiles = providerProfiles
        if !PortableCredentialAuthorization(storage: context.storage).seedIfNeeded(
            profiles: Dictionary(providerProfiles.map { ($0.id, $0.baseURL) }, uniquingKeysWith: { first, _ in first }),
            store: Self.portableStore(storage: context.storage)) {
            TranslatorLog.provider.error("Could not initialize local credential authorization.")
        }
        let languagePreferenceStore = LanguagePreferenceStore(storage: context.storage)
        self.languagePreferenceStore = languagePreferenceStore
        self.languagePair = languagePreferenceStore.loadPair()
        self.cachedAPIKeys = [:]
        self.didLoadProfileAPIKeys = []
        self.apiKeyState = .unknown
        self.panelController.onAction = { [weak self] action in
            self?.handlePanelAction(action)
        }
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: panelSubtitle,
            isOn: isShortcutEnabled,
            isEnabled: true,
            isAvailable: true,
            detail: nil,
            errorMessage: nil
        )
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        [
            PluginPermissionRequirement(
                id: TranslatorConstants.PermissionID.accessibility,
                kind: .accessibility,
                title: localization.string("permission.accessibility.title", defaultValue: "辅助功能授权"),
                description: localization.string("permission.accessibility.description", defaultValue: "划词翻译需要读取当前选中文本。")
            ),
            PluginPermissionRequirement(
                id: TranslatorConstants.PermissionID.automation,
                kind: .automation,
                title: localization.string("permission.automation.title", defaultValue: "自动化授权"),
                description: localization.string("permission.automation.description", defaultValue: "浏览器划词可能需要允许 MacTools 控制当前浏览器。")
            ),
            PluginPermissionRequirement(
                id: TranslatorConstants.PermissionID.screenRecording,
                kind: .screenRecording,
                title: localization.string("permission.screenRecording.title", defaultValue: "屏幕录制授权"),
                description: localization.string("permission.screenRecording.description", defaultValue: "截图翻译需要读取框选区域的屏幕内容。")
            ),
        ]
    }

    var shortcutDefinitions: [PluginShortcutDefinition] {
        [
            PluginShortcutDefinition(
                id: TranslatorConstants.ShortcutID.selectTranslation,
                title: localization.string("shortcut.selectTranslation.title", defaultValue: "划词翻译"),
                description: localization.string("shortcut.selectTranslation.description", defaultValue: "翻译当前选中的文本。"),
                actionID: TranslatorConstants.ActionID.selectTranslation,
                scope: .global,
                defaultBinding: TranslatorConstants.Defaults.selectTranslationShortcut,
                isRequired: false
            ),
            PluginShortcutDefinition(
                id: TranslatorConstants.ShortcutID.screenshotTranslation,
                title: localization.string("shortcut.screenshotTranslation.title", defaultValue: "截图翻译"),
                description: localization.string("shortcut.screenshotTranslation.description", defaultValue: "框选截图区域并翻译识别出的文字。"),
                actionID: TranslatorConstants.ActionID.screenshotTranslation,
                scope: .global,
                defaultBinding: TranslatorConstants.Defaults.screenshotTranslationShortcut,
                isRequired: false
            ),
            PluginShortcutDefinition(
                id: TranslatorConstants.ShortcutID.inputTranslation,
                title: localization.string("shortcut.inputTranslation.title", defaultValue: "输入翻译"),
                description: localization.string("shortcut.inputTranslation.description", defaultValue: "打开翻译面板并输入或粘贴要翻译的文本。"),
                actionID: TranslatorConstants.ActionID.inputTranslation,
                scope: .global,
                defaultBinding: nil,
                isRequired: false
            ),
            PluginShortcutDefinition(
                id: TranslatorConstants.ShortcutID.extractText,
                title: localization.string("shortcut.extractText.title", defaultValue: "提取文字"),
                description: localization.string("shortcut.extractText.description", defaultValue: "框选屏幕区域并在本地识别文字，不自动发送翻译请求。"),
                actionID: TranslatorConstants.ActionID.extractText,
                scope: .global,
                defaultBinding: nil,
                isRequired: false
            ),
        ]
    }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(
                    providerID: metadata.id,
                    actionID: TranslatorConstants.ActionID.selectTranslation
                ),
                title: localization.string("shortcut.selectTranslation.title", defaultValue: "划词翻译"),
                description: localization.string(
                    "shortcut.selectTranslation.description",
                    defaultValue: "翻译当前选中的文本。"
                ),
                keywords: [
                    localization.string("metadata.title", defaultValue: "翻译"),
                    localization.string("shortcut.selectTranslation.title", defaultValue: "划词翻译"),
                ],
                systemImage: "text.cursor",
                externalInvocationPolicy: .allowed,
                capabilities: [.foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(
                    providerID: metadata.id,
                    actionID: TranslatorConstants.ActionID.screenshotTranslation
                ),
                title: localization.string("shortcut.screenshotTranslation.title", defaultValue: "截图翻译"),
                description: localization.string(
                    "shortcut.screenshotTranslation.description",
                    defaultValue: "框选截图区域并翻译识别出的文字。"
                ),
                keywords: [
                    localization.string("metadata.title", defaultValue: "翻译"),
                    localization.string("shortcut.screenshotTranslation.title", defaultValue: "截图翻译"),
                    "OCR",
                ],
                systemImage: "viewfinder",
                externalInvocationPolicy: .allowed,
                capabilities: [.foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(
                    providerID: metadata.id,
                    actionID: TranslatorConstants.ActionID.inputTranslation
                ),
                title: localization.string("shortcut.inputTranslation.title", defaultValue: "输入翻译"),
                description: localization.string(
                    "shortcut.inputTranslation.description",
                    defaultValue: "打开翻译面板并输入或粘贴要翻译的文本。"
                ),
                keywords: [
                    localization.string("metadata.title", defaultValue: "翻译"),
                    localization.string("shortcut.inputTranslation.title", defaultValue: "输入翻译"),
                ],
                systemImage: "character.cursor.ibeam",
                externalInvocationPolicy: .allowed,
                capabilities: [.foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(
                    providerID: metadata.id,
                    actionID: TranslatorConstants.ActionID.extractText
                ),
                title: localization.string("shortcut.extractText.title", defaultValue: "提取文字"),
                description: localization.string(
                    "shortcut.extractText.description",
                    defaultValue: "框选屏幕区域并在本地识别文字，不自动发送翻译请求。"
                ),
                keywords: [
                    localization.string("metadata.title", defaultValue: "翻译"),
                    localization.string("shortcut.extractText.title", defaultValue: "提取文字"),
                    "OCR",
                ],
                systemImage: "text.viewfinder",
                externalInvocationPolicy: .allowed,
                capabilities: [.foregroundInteractive]
            ),
        ]
    }

    var legacyActionShortcutAssignments: [LegacyActionShortcutAssignment] {
        shortcutDefinitions.compactMap { definition in
            guard let binding = shortcutBindingResolver?(definition.id) else {
                return nil
            }
            return LegacyActionShortcutAssignment(
                reference: ActionReference(
                    key: ActionKey(
                        providerID: metadata.id,
                        actionID: definition.actionID
                    )
                ),
                binding: binding,
                legacyShortcutDefinitionID: definition.id
            )
        }
    }

    func legacyActionShortcutsDidMigrate() {}

    func permissionRequirementIDs(for actionKey: ActionKey) -> [String] {
        guard actionKey.providerID == metadata.id else { return [] }
        return switch actionKey.actionID {
        case TranslatorConstants.ActionID.selectTranslation:
            [
                TranslatorConstants.PermissionID.accessibility,
                TranslatorConstants.PermissionID.automation,
            ]
        case TranslatorConstants.ActionID.screenshotTranslation,
             TranslatorConstants.ActionID.extractText:
            [TranslatorConstants.PermissionID.screenRecording]
        case TranslatorConstants.ActionID.inputTranslation:
            []
        default:
            []
        }
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard isShortcutEnabled else {
            return .unavailable(
                localization.string(
                    "action.unavailable.paused",
                    defaultValue: "翻译快捷键已暂停。"
                )
            )
        }
        switch reference.key.actionID {
        case TranslatorConstants.ActionID.selectTranslation:
            return accessibilityTrustProvider()
                ? .available
                : .unavailable(
                    localization.string(
                        "action.unavailable.accessibility",
                        defaultValue: "需要辅助功能授权。"
                    )
                )
        case TranslatorConstants.ActionID.screenshotTranslation,
             TranslatorConstants.ActionID.extractText:
            return screenRecordingPermissionProvider()
                ? .available
                : .unavailable(
                    localization.string(
                        "action.unavailable.screenRecording",
                        defaultValue: "需要屏幕录制授权。"
                    )
                )
        case TranslatorConstants.ActionID.inputTranslation:
            return .available
        default:
            return .unavailable(PluginKitLocalization.actionUnavailable)
        }
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        handleShortcutAction(id: invocation.reference.key.actionID)
        return ActionExecutionHandle { .succeeded() }
    }

    var settingsModel: TranslatorSettingsModel {
        activeSettingsModel()
    }

    var settingsPage: PluginSettingsPage? {
        let hasProfiles = !(_settingsModel?.profiles ?? providerProfiles).isEmpty
        return .form(description: metadata.defaultDescription, sections: [
            PluginSettingsSection(
                id: "translator-services",
                title: localization.string("settings.providerList.title", defaultValue: "翻译服务"),
                systemImage: "network",
                footer: hasProfiles
                    ? localization.string(
                        "settings.providerList.billingFooter",
                        defaultValue: "所有已启用的服务都会收到待翻译文本，并可能分别计费。"
                    )
                    : nil,
                presentation: .edgeToEdge
            ) { [weak self] _ in
                if let self {
                    TranslatorSettingsView(
                        model: self.activeSettingsModel(),
                        section: .services
                    )
                }
            }
            .headerAccessory { [weak self] _ in
                if let self {
                    TranslatorAddServiceMenu(
                        model: self.activeSettingsModel(),
                        showsOnlyWhenNonEmpty: true
                    )
                }
            },
            PluginSettingsSection(
                id: "translator-service-detail",
                title: localization.string("settings.providerDetail.title", defaultValue: "服务详情"),
                systemImage: "slider.horizontal.3",
                presentation: .edgeToEdge,
                isVisible: hasProfiles
            ) { [weak self] _ in
                if let self {
                    TranslatorSettingsView(
                        model: self.activeSettingsModel(),
                        section: .serviceDetail
                    )
                }
            },
            PluginSettingsSection(
                id: "translator-languages",
                title: localization.string("settings.language.title", defaultValue: "偏好语言"),
                systemImage: "character.book.closed",
                presentation: .edgeToEdge
            ) { [weak self] _ in
                if let self {
                    TranslatorSettingsView(
                        model: self.activeSettingsModel(),
                        section: .languages
                    )
                }
            },
            promptBackupSection,
        ])
        .onVisibilityChange { [weak self] isVisible in
            self?.handleSettingsPageVisibilityChange(isVisible)
        }
    }

    func handleAction(_ action: PluginPanelAction) {
        guard case let .setSwitch(isEnabled) = action else {
            return
        }

        guard isEnabled != isShortcutEnabled,
              portableStore.commit([TranslatorConstants.StorageKey.shortcutEnabled: .boolean(isEnabled)]) else { return }
        if !isEnabled {
            _settingsModel?.cancelServiceTest()
        }
        onPersistentPreferencesChange?()
        onStateChange?()
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        switch permissionID {
        case TranslatorConstants.PermissionID.accessibility:
            let isGranted = accessibilityTrustProvider()
            return PluginPermissionState(
                isGranted: isGranted,
                footnote: isGranted
                    ? nil
                    : localization.string(
                        "permission.accessibility.footnote",
                        defaultValue: "前往系统设置 → 隐私与安全性 → 辅助功能，授权 MacTools。"
                    )
            )
        case TranslatorConstants.PermissionID.automation:
            return PluginPermissionState(
                isGranted: true,
                footnote: localization.string(
                    "permission.automation.footnote",
                    defaultValue: "macOS 会在首次控制浏览器时请求自动化授权。"
                ),
                statusText: localization.string("permission.automation.status", defaultValue: "按需确认"),
                statusSystemImage: "sparkles",
                statusTone: .neutral
            )
        case TranslatorConstants.PermissionID.screenRecording:
            let isGranted = screenRecordingPermissionProvider()
            return PluginPermissionState(
                isGranted: isGranted,
                footnote: isGranted
                    ? nil
                    : localization.string(
                        "permission.screenRecording.footnote",
                        defaultValue: "请在系统设置 → 隐私与安全性 → 录屏与系统录音（或录屏）中授权 MacTools。"
                    )
            )
        default:
            return PluginPermissionState(isGranted: true, footnote: nil)
        }
    }

    func handlePermissionAction(id: String) {
        switch id {
        case TranslatorConstants.PermissionID.accessibility:
            _ = accessibilityTrustRequester(true)
            onStateChange?()
        case TranslatorConstants.PermissionID.automation:
            requestPermissionGuidance?(TranslatorConstants.PermissionID.automation)
            onStateChange?()
        case TranslatorConstants.PermissionID.screenRecording:
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
            )
            onStateChange?()
        default:
            return
        }
    }

    func handleSettingsAction(_ action: PluginSettingsAction) {
        guard case let .setBoolean(controlID, value) = action, controlID == Self.promptBackupKey else { return }
        setIncludesPromptText(value)
    }

    func deactivate(reason: PluginDeactivationReason) {
        guard reason.requiresStateCleanup else {
            return
        }

        _settingsModel?.cancelServiceTest()
        if let coordinator {
            coordinator.close()
        } else {
            panelController.close()
        }
        coordinator = nil
    }

    func handleShortcutAction(id: String) {
        guard isShortcutEnabled else {
            return
        }

        switch id {
        case TranslatorConstants.ActionID.selectTranslation:
            if let selectTranslationStarter {
                selectTranslationStarter()
                return
            }

            let coordinator = activeCoordinator()
            coordinator.startSelectTranslation()
        case TranslatorConstants.ActionID.screenshotTranslation:
            if let screenshotTranslationStarter {
                screenshotTranslationStarter()
                return
            }

            let coordinator = activeCoordinator()
            coordinator.startScreenshotTranslation()
        case TranslatorConstants.ActionID.inputTranslation:
            if let inputTranslationStarter {
                inputTranslationStarter()
                return
            }

            let coordinator = activeCoordinator()
            coordinator.startInputTranslation()
        case TranslatorConstants.ActionID.extractText:
            if let extractTextStarter {
                extractTextStarter()
                return
            }

            let coordinator = activeCoordinator()
            coordinator.startExtractText()
        default:
            return
        }
    }

    // MARK: - TranslatorEngineSelecting

    func configuredServiceIDs() -> [String] {
        providerProfiles.map(\.id)
    }

    func enabledEngines() -> [(id: String, title: String)] {
        providerProfiles.filter(\.isEnabled).map { profile in
            let title = profile.normalizedName.isEmpty
                ? localization.string("settings.provider.fallbackName", defaultValue: "翻译服务")
                : profile.normalizedName
            return (profile.id, title)
        }
    }

    func engineOptions() -> [TranslatorEngineOption] {
        providerProfiles.map { profile in
            let title = profile.normalizedName.isEmpty
                ? localization.string("settings.provider.fallbackName", defaultValue: "翻译服务")
                : profile.normalizedName
            return TranslatorEngineOption(
                id: profile.id,
                title: title,
                isSelected: profile.isEnabled,
                isConfigured: isProfileConfigured(profile)
            )
        }
    }

    func applyEngineSelection(ids: Set<String>) -> String? {
        let knownIDs = Set(providerProfiles.map(\.id))
        let selectedIDs = ids.intersection(knownIDs)
        guard !selectedIDs.isEmpty else {
            return localization.string("settings.error.noEnabledProvider", defaultValue: "至少启用一个翻译服务。")
        }

        for profile in providerProfiles where !profile.isEnabled && selectedIDs.contains(profile.id) {
            if let validationError = profile.validationError {
                let title = profile.normalizedName.isEmpty
                    ? localization.string("settings.provider.fallbackName", defaultValue: "翻译服务")
                    : profile.normalizedName
                return localization.format(
                    "settings.error.providerValidationFormat",
                    defaultValue: "%@：%@",
                    title,
                    validationError.errorDescription(localization: localization)
                )
            }
            guard isProfileConfigured(profile) else {
                return localization.string("settings.error.blankAPIKey", defaultValue: "API Key 不能为空。")
            }
        }

        let updatedProfiles = providerProfiles.map { profile -> TranslatorProviderProfile in
            var copy = profile
            copy.isEnabled = selectedIDs.contains(profile.id)
            return copy
        }

        do {
            let previousBackup = makePortablePreferencesBackup()
            let profilesData = try JSONEncoder().encode(updatedProfiles)
            guard portableStore.commit([TranslatorConstants.StorageKey.providerProfiles: .data(profilesData)]) else {
                return TranslatorErrorFormatting.userFacingMessage(
                    for: CocoaError(.fileWriteUnknown),
                    localization: localization
                )
            }

            providerProfiles = providerProfileStore.loadProfiles()
            let enabledIDs = Set(providerProfiles.filter(\.isEnabled).map(\.id))
            let persistedIDs = Set(providerProfiles.map(\.id))
            _settingsModel?.syncExternalEngineSelection(
                enabledIDs: enabledIDs,
                persistedIDs: persistedIDs
            )
            apiKeyState = providerProfiles.contains(where: { $0.isEnabled && isProfileConfigured($0) })
                ? .present
                : .missing
            if previousBackup != makePortablePreferencesBackup() { onPersistentPreferencesChange?() }
            onStateChange?()
            return nil
        } catch {
            return TranslatorErrorFormatting.userFacingMessage(for: error, localization: localization)
        }
    }

    // MARK: - Configuration Persistence

    func saveLanguagePair(_ languagePair: TranslatorLanguagePair) -> String? {
        guard languagePair.first != languagePair.second else {
            return localization.string("settings.error.sameLanguages", defaultValue: "两种偏好语言不能相同。")
        }

        let previousBackup = makePortablePreferencesBackup()
        guard portableStore.commit([
            TranslatorConstants.StorageKey.firstPreferredLanguage: .string(languagePair.first.rawValue),
            TranslatorConstants.StorageKey.secondPreferredLanguage: .string(languagePair.second.rawValue),
        ]) else {
            return TranslatorErrorFormatting.userFacingMessage(
                for: CocoaError(.fileWriteUnknown),
                localization: localization
            )
        }

        self.languagePair = languagePair
        coordinator?.providersDidChange()
        if previousBackup != makePortablePreferencesBackup() { onPersistentPreferencesChange?() }
        onStateChange?()
        return nil
    }

    func setProfileEnabled(id: String, isEnabled: Bool) -> String? {
        guard let index = providerProfiles.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        if !isEnabled {
            var updatedProfiles = providerProfiles
            updatedProfiles[index].isEnabled = false
            return commitPersistedProfiles(updatedProfiles, replacements: [], endpoints: [:])
        }

        let profile = providerProfiles[index]
        if let validationError = profile.validationError {
            return formattedValidationError(for: profile, error: validationError)
        }

        do {
            guard credentialAuthorization.allows(profileID: profile.id, baseURL: profile.baseURL),
                  try secretStore.containsAPIKey(forProfileID: profile.id) else {
                return formattedBlankAPIKeyError(for: profile)
            }

            var updatedProfiles = providerProfiles
            updatedProfiles[index].isEnabled = true
            return commitPersistedProfiles(updatedProfiles, replacements: [], endpoints: [:])
        } catch {
            return TranslatorErrorFormatting.userFacingMessage(for: error, localization: localization)
        }
    }

    func reorderProfiles(_ orderedIDs: [String]) -> String? {
        let persistedByID = Dictionary(
            providerProfiles.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var seenIDs = Set<String>()
        var updatedProfiles: [TranslatorProviderProfile] = []
        for id in orderedIDs where seenIDs.insert(id).inserted {
            if let persisted = persistedByID[id] {
                updatedProfiles.append(persisted)
            }
        }
        for profile in providerProfiles where seenIDs.insert(profile.id).inserted {
            updatedProfiles.append(profile)
        }
        guard updatedProfiles.map(\.id) != providerProfiles.map(\.id) else {
            return nil
        }
        return commitPersistedProfiles(updatedProfiles, replacements: [], endpoints: [:])
    }

    func deleteProfile(id: String) -> String? {
        guard providerProfiles.contains(where: { $0.id == id }) else {
            return nil
        }

        let updatedProfiles = providerProfiles.filter { $0.id != id }
        let replacement = PortableCredentialAuthorization.Replacement(
            profileIDs: [id],
            load: { try self.secretStore.loadAPIKey(forProfileID: id) },
            save: { try self.secretStore.deleteAPIKey(forProfileID: id) }
        )
        return commitPersistedProfiles(
            updatedProfiles,
            replacements: [replacement],
            endpoints: [:],
            invalidatingCachedKeyIDs: [id]
        )
    }

    func saveConfiguration(
        profiles: [TranslatorProviderProfile],
        apiKeys: [String: String],
        languagePair: TranslatorLanguagePair
    ) -> String? {
        guard languagePair.first != languagePair.second else {
            return localization.string("settings.error.sameLanguages", defaultValue: "两种偏好语言不能相同。")
        }

        var effectiveProfiles = profiles
        let keyedIndices = effectiveProfiles.indices.filter {
            Self.normalizedAPIKey(apiKeys[effectiveProfiles[$0].id]) != nil
        }

        // Validate every enabled profile and every profile that carries a typed key before writing.
        for profile in effectiveProfiles where profile.isEnabled || Self.normalizedAPIKey(apiKeys[profile.id]) != nil {
            if let validationError = profile.validationError {
                return formattedValidationError(for: profile, error: validationError)
            }
        }

        // First-use convenience: saving a key when no profile is enabled enables that one profile.
        if !effectiveProfiles.contains(where: \.isEnabled), keyedIndices.count == 1 {
            effectiveProfiles[keyedIndices[0]].isEnabled = true
        }

        do {
            let previousByID = Dictionary(
                providerProfiles.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let keyedIDs = Set(keyedIndices.map { effectiveProfiles[$0].id })

            // Complete credential validation before the first Keychain or preferences write.
            for profile in effectiveProfiles where profile.isEnabled && !keyedIDs.contains(profile.id) {
                let previous = previousByID[profile.id]
                let isPreexistingUnchangedEnabled = previous?.isEnabled == true
                    && previous?.configuration.normalizedBaseURL == profile.configuration.normalizedBaseURL
                if isPreexistingUnchangedEnabled && !keyedIDs.isEmpty {
                    continue
                }
                guard credentialAuthorization.allows(profileID: profile.id, baseURL: profile.baseURL),
                      try secretStore.containsAPIKey(forProfileID: profile.id) else {
                    return formattedBlankAPIKeyError(for: profile)
                }
            }

            let normalizedProfiles = effectiveProfiles.map { $0.normalized() }
            let profilesData = try JSONEncoder().encode(normalizedProfiles)
            let retainedIDs = Set(normalizedProfiles.map(\.id))
            let removedIDs = providerProfiles.map(\.id).filter { !retainedIDs.contains($0) }
            var replacements: [PortableCredentialAuthorization.Replacement] = []
            var endpoints: [String: String] = [:]

            for profile in normalizedProfiles {
                guard let key = Self.normalizedAPIKey(apiKeys[profile.id]) else { continue }
                endpoints[profile.id] = profile.baseURL
                replacements.append(.init(
                    profileIDs: [profile.id],
                    load: { try self.secretStore.loadAPIKey(forProfileID: profile.id) },
                    save: { try self.secretStore.saveAPIKey(key, forProfileID: profile.id) }
                ))
            }

            for id in removedIDs {
                replacements.append(.init(
                    profileIDs: [id],
                    load: { try self.secretStore.loadAPIKey(forProfileID: id) },
                    save: { try self.secretStore.deleteAPIKey(forProfileID: id) }
                ))
            }

            let previousBackup = makePortablePreferencesBackup()
            cachedAPIKeys.removeAll()
            didLoadProfileAPIKeys.removeAll()

            try credentialAuthorization.replaceCredentials(replacements, authorizing: endpoints, values: [
                TranslatorConstants.StorageKey.providerProfiles: .data(profilesData),
                TranslatorConstants.StorageKey.firstPreferredLanguage: .string(languagePair.first.rawValue),
                TranslatorConstants.StorageKey.secondPreferredLanguage: .string(languagePair.second.rawValue)
            ], store: portableStore)

            providerProfiles = providerProfileStore.loadProfiles()
            self.languagePair = languagePair
            apiKeyState = providerProfiles.contains(where: { $0.isEnabled && isProfileConfigured($0) })
                ? .present
                : .missing
            coordinator?.providersDidChange()
            if previousBackup != makePortablePreferencesBackup() { onPersistentPreferencesChange?() }
            onStateChange?()
            return nil
        } catch {
            return TranslatorErrorFormatting.userFacingMessage(for: error, localization: localization)
        }
    }

    private func commitPersistedProfiles(
        _ updatedProfiles: [TranslatorProviderProfile],
        replacements: [PortableCredentialAuthorization.Replacement],
        endpoints: [String: String],
        invalidatingCachedKeyIDs: Set<String> = []
    ) -> String? {
        do {
            let profilesData = try JSONEncoder().encode(updatedProfiles)
            let previousBackup = makePortablePreferencesBackup()
            for id in invalidatingCachedKeyIDs {
                cachedAPIKeys.removeValue(forKey: id)
                didLoadProfileAPIKeys.remove(id)
            }
            if replacements.isEmpty && endpoints.isEmpty {
                guard portableStore.commit([TranslatorConstants.StorageKey.providerProfiles: .data(profilesData)]) else {
                    return TranslatorErrorFormatting.userFacingMessage(
                        for: CocoaError(.fileWriteUnknown),
                        localization: localization
                    )
                }
            } else {
                try credentialAuthorization.replaceCredentials(
                    replacements,
                    authorizing: endpoints,
                    values: [TranslatorConstants.StorageKey.providerProfiles: .data(profilesData)],
                    store: portableStore
                )
            }

            providerProfiles = providerProfileStore.loadProfiles()
            apiKeyState = providerProfiles.contains(where: { $0.isEnabled && isProfileConfigured($0) })
                ? .present
                : .missing
            coordinator?.providersDidChange()
            if previousBackup != makePortablePreferencesBackup() { onPersistentPreferencesChange?() }
            onStateChange?()
            return nil
        } catch {
            return TranslatorErrorFormatting.userFacingMessage(for: error, localization: localization)
        }
    }

    private func formattedValidationError(
        for profile: TranslatorProviderProfile,
        error: TranslatorProviderProfileValidationError
    ) -> String {
        let title = profile.normalizedName.isEmpty
            ? localization.string("settings.provider.fallbackName", defaultValue: "翻译服务")
            : profile.normalizedName
        return localization.format(
            "settings.error.providerValidationFormat",
            defaultValue: "%@：%@",
            title,
            error.errorDescription(localization: localization)
        )
    }

    private func formattedBlankAPIKeyError(for profile: TranslatorProviderProfile) -> String {
        let title = profile.normalizedName.isEmpty
            ? localization.string("settings.provider.fallbackName", defaultValue: "翻译服务")
            : profile.normalizedName
        return localization.format(
            "settings.error.providerBlankAPIKeyFormat",
            defaultValue: "%@：请先输入 API Key。",
            title
        )
    }

    // MARK: - Private State & Helpers

    private var isShortcutEnabled: Bool {
        guard storage.object(forKey: TranslatorConstants.StorageKey.shortcutEnabled) != nil else {
            return TranslatorConstants.Defaults.shortcutEnabled
        }

        return storage.bool(forKey: TranslatorConstants.StorageKey.shortcutEnabled)
    }

    private var panelSubtitle: String {
        if !isShortcutEnabled {
            return localization.string("panel.subtitle.shortcutPaused", defaultValue: "快捷键已暂停")
        }
        if !accessibilityTrustProvider() {
            return localization.string("panel.subtitle.permissionRequired", defaultValue: "启用前需要辅助功能授权")
        }
        if enabledValidProfiles.isEmpty {
            return localization.string("panel.subtitle.needsProvider", defaultValue: "需要配置翻译服务")
        }

        switch apiKeyState {
        case .missing:
            return localization.string("panel.subtitle.needsProvider", defaultValue: "需要配置翻译服务")
        case .unknown, .present:
            return localization.string("panel.subtitle.ready", defaultValue: "按 ⌥D 划词，⌥S 截图")
        }
    }

    private var enabledValidProfiles: [TranslatorProviderProfile] {
        providerProfiles.filter { $0.isEnabled && $0.validationError == nil }
    }

    private func isProfileConfigured(_ profile: TranslatorProviderProfile) -> Bool {
        profile.validationError == nil
            && credentialAuthorization.allows(profileID: profile.id, baseURL: profile.baseURL)
            && (try? secretStore.containsAPIKey(forProfileID: profile.id)) == true
    }

    private func storedKeyProfileIDs(for profiles: [TranslatorProviderProfile]) -> Set<String> {
        var ids = Set<String>()
        for profile in profiles {
            if (try? secretStore.containsAPIKey(forProfileID: profile.id)) == true {
                ids.insert(profile.id)
            }
        }
        return ids
    }

    private func activeSettingsModel() -> TranslatorSettingsModel {
        if let existing = _settingsModel {
            return existing
        }
        let created = TranslatorSettingsModel(
            profiles: providerProfiles,
            languagePair: languagePair,
            storedKeyProfileIDs: nil,
            localization: localization,
            isEndpointAuthorized: { [weak self] profileID, baseURL in
                self?.credentialAuthorization.allows(profileID: profileID, baseURL: baseURL) ?? false
            },
            onSave: { [weak self] profiles, apiKeys, languagePair in
                guard let self else {
                    return .failed(PluginKitLocalization.actionUnavailable)
                }
                if let errorMessage = self.saveConfiguration(
                    profiles: profiles,
                    apiKeys: apiKeys,
                    languagePair: languagePair
                ) {
                    return .failed(errorMessage)
                }
                return .saved(
                    profiles: self.providerProfiles,
                    languagePair: self.languagePair,
                    storedKeyProfileIDs: self.storedKeyProfileIDs(for: self.providerProfiles)
                )
            },
            onSaveLanguagePair: { [weak self] languagePair in
                guard let self else {
                    return .failed(PluginKitLocalization.actionUnavailable)
                }
                if let errorMessage = self.saveLanguagePair(languagePair) {
                    return .failed(errorMessage)
                }
                return .saved(
                    profiles: self.providerProfiles,
                    languagePair: self.languagePair,
                    storedKeyProfileIDs: self.isSettingsPageVisible
                        ? self.storedKeyProfileIDs(for: self.providerProfiles)
                        : []
                )
            },
            onSetProfileEnabled: { [weak self] id, isEnabled in
                guard let self else {
                    return .failed(PluginKitLocalization.actionUnavailable)
                }
                if let errorMessage = self.setProfileEnabled(id: id, isEnabled: isEnabled) {
                    return .failed(errorMessage)
                }
                return .saved(
                    profiles: self.providerProfiles,
                    languagePair: self.languagePair,
                    storedKeyProfileIDs: self.storedKeyProfileIDs(for: self.providerProfiles)
                )
            },
            onReorderProfiles: { [weak self] orderedIDs in
                guard let self else {
                    return .failed(PluginKitLocalization.actionUnavailable)
                }
                if let errorMessage = self.reorderProfiles(orderedIDs) {
                    return .failed(errorMessage)
                }
                return .saved(
                    profiles: self.providerProfiles,
                    languagePair: self.languagePair,
                    storedKeyProfileIDs: self.storedKeyProfileIDs(for: self.providerProfiles)
                )
            },
            onDeleteProfile: { [weak self] id in
                guard let self else {
                    return .failed(PluginKitLocalization.actionUnavailable)
                }
                if let errorMessage = self.deleteProfile(id: id) {
                    return .failed(errorMessage)
                }
                return .saved(
                    profiles: self.providerProfiles,
                    languagePair: self.languagePair,
                    storedKeyProfileIDs: self.storedKeyProfileIDs(for: self.providerProfiles)
                )
            },
            onTestProfile: { [weak self] profile, typedKey in
                guard let self else {
                    return .failed(PluginKitLocalization.actionUnavailable)
                }
                return await self.testProfile(profile, typedKey: typedKey)
            },
            onMakeProfile: { [weak self] preset, existingProfiles in
                self?.providerProfileStore.makeProfile(
                    preset: preset,
                    existingProfiles: existingProfiles
                ) ?? TranslatorProviderProfile(
                    name: preset.displayName(),
                    isEnabled: false,
                    baseURL: preset.baseURL,
                    model: preset.model,
                    reasoningEffort: preset.reasoningEffort
                )
            },
            onStructureChange: { [weak self] in
                self?.onStateChange?()
            }
        )
        _settingsModel = created
        return created
    }

    private func handleSettingsPageVisibilityChange(_ isVisible: Bool) {
        isSettingsPageVisible = isVisible
        if isVisible {
            activeSettingsModel().refreshCredentialStatuses(storedKeyProfileIDs(for: providerProfiles))
        } else {
            _settingsModel?.syncExternalChanges(
                profiles: providerProfiles,
                languagePair: languagePair,
                storedKeyProfileIDs: nil
            )
        }
    }

    private func handlePanelAction(_ action: TranslatorPanelAction) {
        if action == .openSettings {
            requestSettingsPresentation?()
            return
        }

        if action == .close {
            if let coordinator {
                coordinator.close()
            } else {
                panelController.close()
            }
            return
        }

        guard let coordinator else { return }
        coordinator.handle(action)
    }

    private func activeCoordinator() -> TranslatorCoordinator {
        if let coordinator {
            return coordinator
        }
        let created = makeCoordinator()
        coordinator = created
        return created
    }

    private func makeCoordinator() -> TranslatorCoordinator {
        TranslatorCoordinator(
            selectedTextCapturePipeline: selectedTextCapturePipeline,
            screenshotRegionCapturer: screenshotRegionCapturer
                ?? screenshotRegionCapturerFactory(screenRecordingPermissionProvider),
            ocrTextRecognizer: ocrTextRecognizer ?? VisionOCRTextRecognizer(),
            languagePreferenceStore: languagePreferenceStore,
            providerFactory: translationProviderFactoryOverride ?? { [weak self] in
                self?.resolvedTranslationProviders() ?? []
            },
            engineSelector: self,
            panelController: panelController,
            onOpenSettings: { [weak self] in
                self?.requestSettingsPresentation?()
            },
            onOpenAccessibilitySettings: { [weak self] in
                self?.handlePermissionAction(id: TranslatorConstants.PermissionID.accessibility)
            },
            onOpenScreenRecordingSettings: { [weak self] in
                self?.handlePermissionAction(id: TranslatorConstants.PermissionID.screenRecording)
            },
            localization: localization
        )
    }

    func resolvedTranslationProviders() -> [ResolvedTranslationProvider] {
        let previousState = apiKeyState
        let resolved = providerProfiles.filter(\.isEnabled).map { profile -> ResolvedTranslationProvider in
            if let validationError = profile.validationError {
                return ResolvedTranslationProvider(
                    id: profile.id,
                    title: profile.normalizedName.isEmpty
                        ? localization.string("settings.provider.fallbackName", defaultValue: "翻译服务")
                        : profile.normalizedName,
                    errorMessage: validationError.errorDescription(localization: localization)
                )
            }

            do {
                let apiKey = try loadAPIKey(for: profile)
                guard let trimmedKey = Self.normalizedAPIKey(apiKey) else {
                    return ResolvedTranslationProvider(
                        id: profile.id,
                        title: profile.normalizedName,
                        errorMessage: localization.string("panelError.missingAPIKey", defaultValue: "请配置 API Key")
                    )
                }

                return ResolvedTranslationProvider(
                    id: profile.id,
                    title: profile.normalizedName,
                    provider: OpenAITranslationProviderAdapter(
                        client: OpenAICompatibleClient(httpClient: httpClient, localization: localization),
                        configuration: profile.configuration,
                        apiKey: trimmedKey,
                        providerTitle: profile.normalizedName
                    )
                )
            } catch {
                return ResolvedTranslationProvider(
                    id: profile.id,
                    title: profile.normalizedName,
                    errorMessage: TranslatorErrorFormatting.userFacingMessage(for: error, localization: localization)
                )
            }
        }

        updateAPIKeyState(forResolvedProviders: resolved, previousState: previousState)
        return resolved
    }

    /// Aggregates the overall API-key state after resolving all enabled profiles.
    /// A single usable provider counts as present so one profile with a missing key does not make
    /// the whole plugin look missing.
    private func updateAPIKeyState(
        forResolvedProviders resolved: [ResolvedTranslationProvider],
        previousState: APIKeyState
    ) {
        guard !resolved.isEmpty else { return }
        apiKeyState = resolved.contains { $0.provider != nil } ? .present : .missing
        if apiKeyState != previousState {
            onStateChange?()
        }
    }

    func testProfile(
        _ profile: TranslatorProviderProfile,
        typedKey: String?
    ) async -> TranslatorServiceTestOutcome {
        if let configError = profile.configuration.validationError {
            return .failed(configError.errorDescription(localization: localization))
        }

        let resolvedKey: String
        if let normalizedTypedKey = Self.normalizedAPIKey(typedKey) {
            resolvedKey = normalizedTypedKey
        } else {
            do {
                if let storedKey = try loadAPIKey(for: profile),
                   let normalizedStoredKey = Self.normalizedAPIKey(storedKey) {
                    resolvedKey = normalizedStoredKey
                } else {
                    return .failed(missingAPIKeyTestMessage(for: profile))
                }
            } catch {
                return .failed(
                    TranslatorErrorFormatting.userFacingMessage(for: error, localization: localization)
                )
            }
        }

        let client = OpenAICompatibleClient(httpClient: httpClient, localization: localization)
        do {
            _ = try await client.translate(
                text: "Hello",
                languageSelection: TranslatorLanguageSelection(source: .english, target: .simplifiedChinese),
                configuration: profile.configuration,
                apiKey: resolvedKey
            )
            return .succeeded
        } catch is CancellationError {
            return .cancelled
        } catch let error as OpenAICompatibleClientError {
            switch error {
            case .unauthorized, .timedOut, .emptyResponse, .parseFailed,
                 .rateLimited, .modelNotFound, .unsupportedEndpoint,
                 .endpointNotFound, .unsupportedParameter, .refused, .truncated:
                return .failed(error.errorDescription(localization: localization))
            case .requestFailed, .invalidResponse:
                return .failed(testRequestFailedMessage)
            }
        } catch let error as OpenAICompatibleConfigurationError {
            return .failed(error.errorDescription(localization: localization))
        } catch let error as TranslationPromptRendererError {
            return .failed(error.errorDescription(localization: localization))
        } catch {
            return .failed(testRequestFailedMessage)
        }
    }

    private var testRequestFailedMessage: String {
        localization.string(
            "settings.test.error.requestFailed",
            defaultValue: "测试失败，请检查服务地址、模型名称和账户额度。"
        )
    }

    private func missingAPIKeyTestMessage(for profile: TranslatorProviderProfile) -> String {
        if !credentialAuthorization.allows(profileID: profile.id, baseURL: profile.baseURL) {
            let persistedHasAuthorizedKey = providerProfiles
                .first { $0.id == profile.id }
                .map { credentialAuthorization.allows(profileID: $0.id, baseURL: $0.baseURL) }
                ?? false
            if persistedHasAuthorizedKey
                || (try? secretStore.containsAPIKey(forProfileID: profile.id)) == true {
                return localization.string(
                    "settings.provider.baseURL.reauthHint",
                    defaultValue: "更改服务地址后，需要重新输入 API 密钥。"
                )
            }
        }
        return localization.string(
            "settings.error.blankAPIKey",
            defaultValue: "API Key 不能为空。"
        )
    }

    private static func normalizedAPIKey(_ apiKey: String?) -> String? {
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmedKey.isEmpty ? nil : trimmedKey
    }

    private func loadAPIKey(for profile: TranslatorProviderProfile) throws -> String? {
        guard credentialAuthorization.allows(profileID: profile.id, baseURL: profile.baseURL) else { return nil }
        let profileID = profile.id
        if didLoadProfileAPIKeys.contains(profileID) {
            return cachedAPIKeys[profileID]
        }

        if let key = try secretStore.loadAPIKey(forProfileID: profileID), Self.normalizedAPIKey(key) != nil {
            cachedAPIKeys[profileID] = key
            didLoadProfileAPIKeys.insert(profileID)
            return key
        }

        cachedAPIKeys.removeValue(forKey: profileID)
        didLoadProfileAPIKeys.insert(profileID)
        return nil
    }
}

extension TranslatorPlugin {
    private static let promptBackupKey = "preferences-backup.include-prompt-text"
    private var includesPromptText: Bool { storage.bool(forKey: Self.promptBackupKey) }
    private var promptBackupSection: PluginSettingsSection {
        PluginSettingsSection(
            id: "preferences-backup", title: localization.string("settings.backup.title", defaultValue: "偏好设置备份"),
            systemImage: "externaldrive", rows: [PluginSettingsRow(
                id: Self.promptBackupKey,
                title: localization.string("settings.backup.includePromptText", defaultValue: "将自定义提示词包含在备份中"),
                description: localization.string("settings.backup.scope", defaultValue: "同时用于手动备份、自动备份和云同步。不包含 API 密钥。"),
                control: .toggle(isOn: includesPromptText)
            )]
        )
    }
    private func setIncludesPromptText(_ value: Bool) {
        guard value != includesPromptText,
              portableStore.commit([Self.promptBackupKey: .boolean(value)]) else { return }
        onPersistentPreferencesChange?()
        onStateChange?()
    }
}

extension TranslatorPlugin: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    private struct PortableProfile: Codable {
        let id: String
        let name: String
        let isEnabled: Bool
        let baseURL: String
        let model: String
        let promptTemplate: String?
        let reasoningEffort: TranslatorReasoningEffort?
    }
    private struct PortablePreferences: Codable {
        let formatVersion: Int
        let profiles: [PortableProfile]
        let languagePair: TranslatorLanguagePair
        let shortcutEnabled: Bool
    }
    private static func portableStore(storage: any PluginStorage) -> PortablePreferencesStore {
        PortablePreferencesStore(storage: storage, fields: [
            TranslatorConstants.StorageKey.providerProfiles: .data(Data("[]".utf8), maximumBytes: 1_024 * 1_024) {
                (try? JSONDecoder().decode([TranslatorProviderProfile].self, from: $0)).map { $0.count <= 64 } == true
            },
            TranslatorConstants.StorageKey.shortcutEnabled: .boolean(true),
            TranslatorConstants.StorageKey.firstPreferredLanguage: .choice("zh-Hans", allowed: TranslatorLanguage.allCases.map(\.rawValue)),
            TranslatorConstants.StorageKey.secondPreferredLanguage: .choice("en", allowed: TranslatorLanguage.allCases.map(\.rawValue)),
            Self.promptBackupKey: .boolean(false),
            PortableCredentialAuthorization.key: PortableCredentialAuthorization.field
        ])
    }
    private var portableStore: PortablePreferencesStore { Self.portableStore(storage: storage) }
    private func decodedPortable(_ data: Data) -> PortablePreferences? {
        guard data.count <= 2 * 1_024 * 1_024, let payload = try? JSONDecoder().decode(PortablePreferences.self, from: data), payload.formatVersion == 1,
              payload.languagePair.first != payload.languagePair.second,
              (0...64).contains(payload.profiles.count), Set(payload.profiles.map(\.id)).count == payload.profiles.count,
              payload.profiles.allSatisfy({ profile in
                  let template = profile.promptTemplate ?? OpenAICompatibleConfiguration.defaultPromptTemplate(localization: localization)
                  let configuration = OpenAICompatibleConfiguration(
                      baseURL: profile.baseURL,
                      model: profile.model,
                      promptTemplate: template,
                      reasoningEffort: profile.reasoningEffort ?? .automatic
                  )
                  return PortablePreferencesValidation.identifier(profile.id)
                      && PortablePreferencesValidation.text(profile.name, maximumBytes: 256, allowsEmpty: !profile.isEnabled)
                      && PortablePreferencesValidation.endpoint(profile.baseURL, allowsIncomplete: !profile.isEnabled)
                      && PortablePreferencesValidation.text(profile.model, maximumBytes: 256, allowsEmpty: !profile.isEnabled)
                      && template.utf8.count <= 65_536 && (!profile.isEnabled || configuration.validationError == nil)
              }) else { return nil }
        return payload
    }
    func makePortablePreferencesBackup() -> Data? {
        // Local profile records contain private prompt text; validate the portable projection below.
        guard portableStore.backup(including: [TranslatorConstants.StorageKey.shortcutEnabled,
            TranslatorConstants.StorageKey.firstPreferredLanguage,
            TranslatorConstants.StorageKey.secondPreferredLanguage]) != nil else { return nil }
        let payload = PortablePreferences(formatVersion: 1, profiles: providerProfiles.map {
            PortableProfile(id: $0.id, name: $0.name, isEnabled: $0.isEnabled, baseURL: $0.baseURL,
                model: $0.model, promptTemplate: includesPromptText ? $0.promptTemplate : nil,
                reasoningEffort: $0.reasoningEffort)
        }, languagePair: languagePair, shortcutEnabled: isShortcutEnabled)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload), decodedPortable(data) != nil else { return nil }
        return data
    }
    func restorePortablePreferences(from data: Data) { _ = restorePortablePreferencesReportingResult(from: data) }
    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        guard credentialAuthorization.isInitialized, let payload = decodedPortable(data) else { return false }
        let before = makePortablePreferencesBackup()
        let defaultTemplate = OpenAICompatibleConfiguration.defaultPromptTemplate(localization: localization)
        let privateProfiles = providerProfiles.filter { $0.promptTemplate != defaultTemplate }
        let protected = includesPromptText ? [] : privateProfiles
        // An archive without prompt text must preserve destination-only text, regardless of export opt-in.
        let retained = payload.profiles.allSatisfy { $0.promptTemplate == nil } ? privateProfiles : protected
        guard !payload.profiles.contains(where: { incoming in
            guard let template = incoming.promptTemplate else { return false }
            return protected.contains { $0.id == incoming.id && $0.promptTemplate != template }
        }) else { return false }
        let restored = payload.profiles.map { incoming in
            TranslatorProviderProfile(id: incoming.id, name: incoming.name, isEnabled: incoming.isEnabled, baseURL: incoming.baseURL,
                model: incoming.model, promptTemplate: incoming.promptTemplate ?? providerProfiles.first { $0.id == incoming.id }?.promptTemplate ?? defaultTemplate,
                reasoningEffort: incoming.reasoningEffort ?? .automatic)
        } + retained.filter { local in !payload.profiles.contains { $0.id == local.id } }
        guard restored.count <= 64, restored.allSatisfy({ !$0.isEnabled || $0.validationError == nil }),
              let profileData = try? JSONEncoder().encode(restored), portableStore.commit([
            TranslatorConstants.StorageKey.providerProfiles: .data(profileData),
            TranslatorConstants.StorageKey.shortcutEnabled: .boolean(payload.shortcutEnabled),
            TranslatorConstants.StorageKey.firstPreferredLanguage: .string(payload.languagePair.first.rawValue),
            TranslatorConstants.StorageKey.secondPreferredLanguage: .string(payload.languagePair.second.rawValue)
        ]) else { return false }
        cachedAPIKeys.removeAll()
        didLoadProfileAPIKeys.removeAll()
        providerProfiles = providerProfileStore.loadProfiles()
        languagePair = payload.languagePair
        if let coordinator { coordinator.close() } else { panelController.close() }
        coordinator = nil
        _settingsModel?.syncExternalChanges(
            profiles: providerProfiles,
            languagePair: languagePair,
            storedKeyProfileIDs: isSettingsPageVisible
                ? storedKeyProfileIDs(for: providerProfiles)
                : nil
        )
        if !providerProfiles.contains(where: { $0.isEnabled && credentialAuthorization.allows(profileID: $0.id, baseURL: $0.baseURL) }) { apiKeyState = .missing }
        if before != makePortablePreferencesBackup() { onPersistentPreferencesChange?() }
        onStateChange?()
        return true
    }
}
