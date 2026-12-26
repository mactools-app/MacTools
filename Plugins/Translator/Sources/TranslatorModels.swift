import Foundation
import MacToolsPluginKit

enum TranslatorPanelMode: Equatable, Sendable {
    case translation
    case extraction
}

enum TranslatorPanelActivity: Equatable, Sendable {
    case ready        // source is editable
    case capturing    // selection or region capture; the panel is not on screen
    case recognizing  // local OCR is running
}

enum TranslatorPanelRecovery: Equatable, Sendable {
    case openPluginSettings
    case openAccessibilitySettings
    case openScreenRecordingSettings
    case recaptureRegion
}

enum TranslatorPanelError: Equatable, Sendable {
    case missingSelection
    case missingOCRText
    case missingConfiguration
    case permissionRequired
    case screenRecordingPermissionRequired
    case screenshotCancelled
    case screenshotRegionTooSmall
    case screenshotFailed
    case requestFailed(String)

    var message: String {
        message()
    }

    func message(localization: PluginLocalization = PluginLocalization(bundle: .main)) -> String {
        switch self {
        case .missingSelection:
            return localization.string("panelError.missingSelection", defaultValue: "未找到选中文本")
        case .missingOCRText:
            return localization.string("panelError.missingOCRText", defaultValue: "截图中没有识别到文字")
        case .missingConfiguration:
            return localization.string("panelError.missingProvider", defaultValue: "请先启用翻译服务")
        case .permissionRequired:
            return localization.string("panelError.permissionRequired", defaultValue: "需要辅助功能授权")
        case .screenRecordingPermissionRequired:
            return localization.string("panelError.screenRecordingPermissionRequired", defaultValue: "需要屏幕录制授权")
        case .screenshotCancelled:
            return localization.string("panelError.screenshotCancelled", defaultValue: "已取消截图")
        case .screenshotRegionTooSmall:
            return localization.string("panelError.screenshotRegionTooSmall", defaultValue: "截图区域太小")
        case .screenshotFailed:
            return localization.string("panelError.screenshotFailed", defaultValue: "截图失败")
        case let .requestFailed(message):
            return message
        }
    }
}

struct TranslatorPanelNotice: Equatable, Sendable {
    var error: TranslatorPanelError
    var message: String              // localized
    var recovery: TranslatorPanelRecovery?
}

enum TranslatorProviderResultPhase: Equatable, Sendable {
    case idle
    case translating
    case success
    case error
}

struct TranslatorProviderResult: Equatable, Identifiable, Sendable {
    var id: String
    var providerTitle: String
    var phase: TranslatorProviderResultPhase
    var translation: TranslationResult?
    var errorMessage: String?

    var text: String? {
        translation?.text
    }
}

struct TranslatorEngineOption: Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var isSelected: Bool
    var isConfigured: Bool
}

struct TranslatorPanelSnapshot: Equatable, Sendable {
    var mode: TranslatorPanelMode
    var activity: TranslatorPanelActivity
    var sourceText: String
    var sourceRevision: Int          // see "Source editing"
    var sourceLanguage: TranslatorLanguage?
    var targetLanguage: TranslatorLanguage
    var results: [TranslatorProviderResult]      // enabled engines, configured order; empty in extraction mode
    var configuredServiceIDs: [String] = []      // all configured services in configured order (for consistent engine colors)
    var notice: TranslatorPanelNotice?
    var engineOptions: [TranslatorEngineOption]? // non-nil while the engine checklist is open
    var engineSelectionError: String?
    var isPinned: Bool

    var canSwap: Bool {
        results.contains {
            $0.phase == .success
                && $0.translation?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    var canSubmit: Bool {
        activity == .ready && !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isTranslating: Bool {
        results.contains { $0.phase == .translating }
    }

    static let idle = TranslatorPanelSnapshot(
        mode: .translation,
        activity: .ready,
        sourceText: "",
        sourceRevision: 0,
        sourceLanguage: nil,
        targetLanguage: .simplifiedChinese,
        results: [],
        notice: nil,
        engineOptions: nil,
        engineSelectionError: nil,
        isPinned: false
    )
}

enum TranslatorPanelAction: Equatable, Sendable {
    case sourceChanged(String)
    case submit                       // Translate, Retranslate All, and Translate in extraction mode
    case retryProvider(String)
    case swap
    case selectTarget(TranslatorLanguage)
    case copySource
    case copyProviderTranslation(String)
    case speakSource
    case speakProviderTranslation(String)
    case togglePin
    case openEngineSelection
    case cancelEngineSelection
    case applyEngineSelection(ids: Set<String>, translate: Bool)
    case recover(TranslatorPanelRecovery)
    case openSettings
    case close
}

enum TranslatorPanelPlacement: Equatable, Sendable {
    case standard
    case nearPointer(CGPoint)
    case preserveCurrent
}

@MainActor
protocol TranslatorPanelControlling: AnyObject {
    var onAction: ((TranslatorPanelAction) -> Void)? { get set }
    var isVisible: Bool { get }
    func show(snapshot: TranslatorPanelSnapshot, focusSource: Bool, placement: TranslatorPanelPlacement)
    func update(snapshot: TranslatorPanelSnapshot)   // never orders the window or takes focus
    func close()
}

extension TranslatorPanelControlling {
    func show(snapshot: TranslatorPanelSnapshot, focusSource: Bool) {
        show(snapshot: snapshot, focusSource: focusSource, placement: .standard)
    }
}

@MainActor
protocol TranslatorEngineSelecting: AnyObject {
    func configuredServiceIDs() -> [String]
    func enabledEngines() -> [(id: String, title: String)]
    func engineOptions() -> [TranslatorEngineOption]
    func applyEngineSelection(ids: Set<String>) -> String?   // localized error, nil on success
}

extension TranslatorEngineSelecting {
    func enabledEngines() -> [(id: String, title: String)] {
        engineOptions()
            .filter(\.isSelected)
            .map { ($0.id, $0.title) }
    }
}

struct ResolvedTranslationProvider: Sendable {
    var id: String
    var title: String
    var provider: (any TranslationProviding)?
    var errorMessage: String?

    init(
        id: String,
        title: String,
        provider: any TranslationProviding
    ) {
        self.id = id
        self.title = title
        self.provider = provider
        self.errorMessage = nil
    }

    init(
        id: String,
        title: String,
        errorMessage: String
    ) {
        self.id = id
        self.title = title
        self.provider = nil
        self.errorMessage = errorMessage
    }
}

enum TranslatorErrorFormatting {
    nonisolated static func userFacingMessage(
        for error: Error,
        localization: PluginLocalization
    ) -> String {
        if let error = error as? OpenAICompatibleClientError {
            return error.errorDescription(localization: localization)
        }
        if let error = error as? OpenAICompatibleConfigurationError {
            return error.errorDescription(localization: localization)
        }
        if let error = error as? TranslationPromptRendererError {
            return error.errorDescription(localization: localization)
        }
        if let error = error as? OpenAICompatibleSecretStoreError {
            return error.errorDescription(localization: localization)
        }
        if let error = error as? TranslatorProviderProfileValidationError {
            return error.errorDescription(localization: localization)
        }
        if let cocoaError = error as? CocoaError, cocoaError.code == .fileWriteUnknown {
            return localization.string(
                "settings.error.saveFailed",
                defaultValue: "保存设置失败，请重试。"
            )
        }
        return error.localizedDescription
    }
}
