import AppKit
import AVFoundation
import Foundation
import MacToolsPluginKit

protocol TranslationProviding: Sendable {
    func translate(
        text: String,
        languageSelection: TranslatorLanguageSelection
    ) async throws -> TranslationResult

    func translate(
        text: String,
        languageSelection: TranslatorLanguageSelection,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> TranslationResult
}

extension TranslationProviding {
    func translate(
        text: String,
        languageSelection: TranslatorLanguageSelection,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> TranslationResult {
        try await translate(text: text, languageSelection: languageSelection)
    }
}

typealias TranslatorProviderFactory = @MainActor () -> [ResolvedTranslationProvider]

struct OpenAITranslationProviderAdapter: TranslationProviding {
    let client: OpenAICompatibleClient
    let configuration: OpenAICompatibleConfiguration
    let apiKey: String
    let providerTitle: String

    func translate(
        text: String,
        languageSelection: TranslatorLanguageSelection
    ) async throws -> TranslationResult {
        try await translate(text: text, languageSelection: languageSelection, onPartial: nil)
    }

    func translate(
        text: String,
        languageSelection: TranslatorLanguageSelection,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> TranslationResult {
        var result = try await client.translate(
            text: text,
            languageSelection: languageSelection,
            configuration: configuration,
            apiKey: apiKey,
            onPartial: onPartial
        )
        result.providerTitle = providerTitle
        return result
    }
}

@MainActor
final class TranslatorCoordinator {
    private let selectedTextCapturePipeline: SelectedTextCapturePipeline
    private let screenshotRegionCapturer: (any ScreenshotRegionCapturing)?
    private let ocrTextRecognizer: (any OCRTextRecognizing)?
    private let languagePreferenceStore: LanguagePreferenceStore
    private let languageDetector: any LanguageDetecting
    private let providerFactory: TranslatorProviderFactory
    private weak var engineSelector: (any TranslatorEngineSelecting)?
    private weak var panelController: (any TranslatorPanelControlling)?
    private let onOpenSettings: (() -> Void)?
    private let onOpenAccessibilitySettings: (() -> Void)?
    private let onOpenScreenRecordingSettings: (() -> Void)?
    private let pointerLocationProvider: @MainActor () -> CGPoint
    private let localization: PluginLocalization
    private lazy var speechSynthesizer = AVSpeechSynthesizer()

    private var captureToken = UUID()
    private var batchToken = UUID()
    private var rowTokens: [String: UUID] = [:]
    private var captureTask: Task<Void, Never>?
    private var rowTasks: [String: Task<Void, Never>] = [:]
    private var resolvedProvidersByID: [String: ResolvedTranslationProvider] = [:]
    private var targetOverride: TranslatorLanguage?
    private var pinnedRestoreState: (snapshot: TranslatorPanelSnapshot, targetOverride: TranslatorLanguage?)?

    private(set) var snapshot: TranslatorPanelSnapshot

    init(
        selectedTextCapturePipeline: SelectedTextCapturePipeline,
        screenshotRegionCapturer: (any ScreenshotRegionCapturing)? = nil,
        ocrTextRecognizer: (any OCRTextRecognizing)? = nil,
        languagePreferenceStore: LanguagePreferenceStore,
        languageDetector: any LanguageDetecting = LanguageDetector(),
        providerFactory: @escaping TranslatorProviderFactory,
        engineSelector: (any TranslatorEngineSelecting)? = nil,
        panelController: (any TranslatorPanelControlling)?,
        onOpenSettings: (() -> Void)? = nil,
        onOpenAccessibilitySettings: (() -> Void)? = nil,
        onOpenScreenRecordingSettings: (() -> Void)? = nil,
        pointerLocationProvider: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation },
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.selectedTextCapturePipeline = selectedTextCapturePipeline
        self.screenshotRegionCapturer = screenshotRegionCapturer
        self.ocrTextRecognizer = ocrTextRecognizer
        self.languagePreferenceStore = languagePreferenceStore
        self.languageDetector = languageDetector
        self.providerFactory = providerFactory
        self.engineSelector = engineSelector
        self.panelController = panelController
        self.onOpenSettings = onOpenSettings
        self.onOpenAccessibilitySettings = onOpenAccessibilitySettings
        self.onOpenScreenRecordingSettings = onOpenScreenRecordingSettings
        self.pointerLocationProvider = pointerLocationProvider
        self.localization = localization
        let defaultTarget = languagePreferenceStore.loadPair().first
        self.snapshot = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .ready,
            sourceText: "",
            sourceRevision: 0,
            sourceLanguage: nil,
            targetLanguage: defaultTarget,
            results: [],
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: false
        )
    }

    func startSelectTranslation() {
        let wasPinned = snapshot.isPinned
        let shouldPreservePinnedPlacement = wasPinned
            && (panelController?.isVisible == true || snapshot.activity == .capturing)
        let placement: TranslatorPanelPlacement = shouldPreservePinnedPlacement
            ? .preserveCurrent
            : .nearPointer(pointerLocationProvider())
        cancelCaptureAndTranslations()
        targetOverride = nil
        let currentCaptureToken = captureToken
        let frontmostApplication = NSWorkspace.shared.frontmostApplication
        panelController?.close()

        let emptyLanguages = resolveLanguages(for: "")
        snapshot = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .capturing,
            sourceText: "",
            sourceRevision: snapshot.sourceRevision + 1,
            sourceLanguage: emptyLanguages.source,
            targetLanguage: emptyLanguages.target,
            results: [],
            configuredServiceIDs: currentConfiguredServiceIDs(),
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: wasPinned
        )

        captureTask = Task { [weak self] in
            await self?.runSelectTranslation(
                frontmostApplication: frontmostApplication,
                captureToken: currentCaptureToken,
                wasPinned: wasPinned,
                placement: placement
            )
        }
    }

    func startScreenshotTranslation() {
        startScreenshotCapture(mode: .translation)
    }

    func startExtractText() {
        startScreenshotCapture(mode: .extraction)
    }

    func startInputTranslation() {
        let wasVisibleAndPinned = (panelController?.isVisible == true) && snapshot.isPinned
        let placement: TranslatorPanelPlacement = wasVisibleAndPinned ? .preserveCurrent : .standard
        pinnedRestoreState = nil
        cancelCaptureAndTranslations()
        targetOverride = nil

        let languages = resolveLanguages(for: "")
        snapshot = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .ready,
            sourceText: "",
            sourceRevision: snapshot.sourceRevision + 1,
            sourceLanguage: languages.source,
            targetLanguage: languages.target,
            results: idleResultsForTranslationMode(),
            configuredServiceIDs: currentConfiguredServiceIDs(),
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: wasVisibleAndPinned
        )
        panelController?.show(snapshot: snapshot, focusSource: true, placement: placement)
    }

    func providersDidChange() {
        guard panelController?.isVisible == true else { return }

        cancelAllTranslationTasks()
        resolvedProvidersByID.removeAll()

        let previousTarget = snapshot.targetLanguage
        let languages = resolveLanguages(for: snapshot.sourceText)
        let targetChanged = languages.target != previousTarget

        snapshot.sourceLanguage = languages.source
        snapshot.targetLanguage = languages.target
        snapshot.configuredServiceIDs = currentConfiguredServiceIDs()
        if snapshot.notice?.error == .missingConfiguration {
            snapshot.notice = nil
        }
        if snapshot.engineOptions != nil {
            snapshot.engineOptions = engineSelector?.engineOptions()
            snapshot.engineSelectionError = nil
        }

        if snapshot.mode == .translation, snapshot.activity == .ready {
            let previousByID = Dictionary(uniqueKeysWithValues: snapshot.results.map { ($0.id, $0) })
            let enabledEngines = currentEnabledEnginesForRebuild()
            snapshot.results = enabledEngines.map { engine in
                if !targetChanged,
                   let existing = previousByID[engine.id],
                   existing.phase == .success {
                    return TranslatorProviderResult(
                        id: engine.id,
                        providerTitle: engine.title,
                        phase: .success,
                        translation: existing.translation,
                        errorMessage: nil
                    )
                }
                return TranslatorProviderResult(
                    id: engine.id,
                    providerTitle: engine.title,
                    phase: .idle,
                    translation: nil,
                    errorMessage: nil
                )
            }
        } else {
            snapshot.results = []
        }

        panelController?.update(snapshot: snapshot)
    }

    func handle(_ action: TranslatorPanelAction) {
        switch action {
        case let .sourceChanged(text):
            handleSourceChanged(text)
        case .submit:
            handleSubmit()
        case let .retryProvider(providerID):
            handleRetryProvider(providerID)
        case .swap:
            handleSwap()
        case let .selectTarget(target):
            handleSelectTarget(target)
        case .copySource:
            copy(snapshot.sourceText)
        case let .copyProviderTranslation(providerID):
            copy(snapshot.results.first { $0.id == providerID }?.translation?.text)
        case .speakSource:
            speak(snapshot.sourceText, language: snapshot.sourceLanguage)
        case let .speakProviderTranslation(providerID):
            let row = snapshot.results.first { $0.id == providerID }
            speak(row?.translation?.text, language: row?.translation?.languageSelection.target ?? snapshot.targetLanguage)
        case .togglePin:
            snapshot.isPinned.toggle()
            if !snapshot.isPinned {
                pinnedRestoreState = nil
            }
            panelController?.update(snapshot: snapshot)
        case .openEngineSelection:
            guard snapshot.mode == .translation, let engineSelector else { return }
            let options = engineSelector.engineOptions()
            snapshot.engineOptions = options
            snapshot.configuredServiceIDs = options.map(\.id)
            snapshot.engineSelectionError = nil
            panelController?.update(snapshot: snapshot)
        case .cancelEngineSelection:
            snapshot.engineOptions = nil
            snapshot.engineSelectionError = nil
            panelController?.update(snapshot: snapshot)
        case let .applyEngineSelection(ids, translate):
            handleApplyEngineSelection(ids: ids, translate: translate)
        case let .recover(recovery):
            handleRecovery(recovery)
        case .openSettings:
            onOpenSettings?()
        case .close:
            close()
        }
    }

    func close() {
        pinnedRestoreState = nil
        cancelCaptureAndTranslations()
        resolvedProvidersByID.removeAll()
        targetOverride = nil
        snapshot.isPinned = false
        snapshot.engineOptions = nil
        snapshot.engineSelectionError = nil
        panelController?.close()
    }

    // MARK: - Capture Flows

    private func runSelectTranslation(
        frontmostApplication: NSRunningApplication?,
        captureToken currentCaptureToken: UUID,
        wasPinned: Bool,
        placement: TranslatorPanelPlacement
    ) async {
        let result = await selectedTextCapturePipeline.capture(
            context: SelectedTextCaptureContext(frontmostApplication: frontmostApplication)
        )

        guard !Task.isCancelled, captureToken == currentCaptureToken else { return }
        captureTask = nil
        pinnedRestoreState = nil

        let capturedText = result.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !capturedText.isEmpty else {
            let permissionMessage = TranslatorPanelError.permissionRequired.message(localization: localization)
            let isPermissionError = result.failureKind == .permissionRequired
                || result.failureReason == permissionMessage
            let notice: TranslatorPanelNotice? = isPermissionError
                ? TranslatorPanelNotice(
                    error: .permissionRequired,
                    message: permissionMessage,
                    recovery: .openAccessibilitySettings
                )
                : nil
            let emptyLanguages = resolveLanguages(for: "")
            snapshot = TranslatorPanelSnapshot(
                mode: .translation,
                activity: .ready,
                sourceText: "",
                sourceRevision: snapshot.sourceRevision + 1,
                sourceLanguage: emptyLanguages.source,
                targetLanguage: emptyLanguages.target,
                results: idleResultsForTranslationMode(),
                configuredServiceIDs: currentConfiguredServiceIDs(),
                notice: notice,
                engineOptions: nil,
                engineSelectionError: nil,
                isPinned: wasPinned
            )
            panelController?.show(snapshot: snapshot, focusSource: true, placement: placement)
            return
        }

        let languages = resolveLanguages(for: capturedText)
        snapshot = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .ready,
            sourceText: capturedText,
            sourceRevision: snapshot.sourceRevision + 1,
            sourceLanguage: languages.source,
            targetLanguage: languages.target,
            results: [],
            configuredServiceIDs: currentConfiguredServiceIDs(),
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: wasPinned
        )
        runSubmit(
            trimmedText: capturedText,
            languages: languages,
            showPanel: true,
            focusSource: false,
            placement: placement
        )
    }

    private func startScreenshotCapture(mode: TranslatorPanelMode) {
        if (panelController?.isVisible == true), snapshot.isPinned, snapshot.activity == .ready {
            pinnedRestoreState = (snapshotWithInFlightIdle(snapshot), targetOverride)
        }
        let wasPinned = snapshot.isPinned
        let shouldPreservePinnedPlacement = wasPinned
            && (panelController?.isVisible == true || snapshot.activity == .capturing || pinnedRestoreState != nil)
        let placement: TranslatorPanelPlacement = shouldPreservePinnedPlacement ? .preserveCurrent : .standard

        cancelCaptureAndTranslations()
        targetOverride = nil
        let currentCaptureToken = captureToken
        panelController?.close()

        let emptyLanguages = resolveLanguages(for: "")
        snapshot = TranslatorPanelSnapshot(
            mode: mode,
            activity: .capturing,
            sourceText: "",
            sourceRevision: snapshot.sourceRevision + 1,
            sourceLanguage: emptyLanguages.source,
            targetLanguage: emptyLanguages.target,
            results: [],
            configuredServiceIDs: currentConfiguredServiceIDs(),
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: wasPinned
        )

        captureTask = Task { [weak self] in
            await self?.runScreenshotCapture(
                mode: mode,
                captureToken: currentCaptureToken,
                wasPinned: wasPinned,
                placement: placement
            )
        }
    }

    private func runScreenshotCapture(
        mode: TranslatorPanelMode,
        captureToken currentCaptureToken: UUID,
        wasPinned: Bool,
        placement: TranslatorPanelPlacement
    ) async {
        guard let screenshotRegionCapturer, let ocrTextRecognizer else {
            guard !Task.isCancelled, captureToken == currentCaptureToken else { return }
            captureTask = nil
            showScreenshotError(
                .screenshotFailed,
                recovery: .recaptureRegion,
                mode: mode,
                wasPinned: wasPinned,
                shouldShowPanel: true,
                placement: placement
            )
            return
        }

        let captureResult = await screenshotRegionCapturer.captureRegion()
        guard !Task.isCancelled, captureToken == currentCaptureToken else { return }

        guard let screenshot = captureResult.image else {
            captureTask = nil
            let captureError = captureResult.error ?? .screenshotFailed
            if captureError == .cancelled {
                if let saved = pinnedRestoreState {
                    var restored = saved.snapshot
                    restored.sourceRevision = snapshot.sourceRevision + 1
                    restored.configuredServiceIDs = currentConfiguredServiceIDs()
                    targetOverride = saved.targetOverride
                    snapshot = restored
                    panelController?.show(snapshot: snapshot, focusSource: false, placement: .preserveCurrent)
                } else {
                    snapshot.activity = .ready
                    snapshot.isPinned = false
                }
                return
            }

            let (panelError, recovery) = Self.panelErrorAndRecovery(for: captureError)
            showScreenshotError(
                panelError,
                recovery: recovery,
                mode: mode,
                wasPinned: wasPinned,
                shouldShowPanel: true,
                placement: placement
            )
            return
        }

        let emptyLanguages = resolveLanguages(for: "")
        snapshot = TranslatorPanelSnapshot(
            mode: mode,
            activity: .recognizing,
            sourceText: "",
            sourceRevision: snapshot.sourceRevision,
            sourceLanguage: emptyLanguages.source,
            targetLanguage: emptyLanguages.target,
            results: [],
            configuredServiceIDs: currentConfiguredServiceIDs(),
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: wasPinned
        )
        panelController?.show(snapshot: snapshot, focusSource: false, placement: placement)

        do {
            let recognitionResult = try await ocrTextRecognizer.recognizeText(in: screenshot)
            guard !Task.isCancelled, captureToken == currentCaptureToken else { return }
            captureTask = nil
            let currentIsPinned = snapshot.isPinned

            let recognizedText = recognitionResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !recognizedText.isEmpty else {
                showScreenshotError(
                    .missingOCRText,
                    recovery: .recaptureRegion,
                    mode: mode,
                    wasPinned: currentIsPinned,
                    shouldShowPanel: false,
                    placement: placement
                )
                return
            }

            pinnedRestoreState = nil
            let languages = resolveLanguages(for: recognizedText)
            snapshot = TranslatorPanelSnapshot(
                mode: mode,
                activity: .ready,
                sourceText: recognizedText,
                sourceRevision: snapshot.sourceRevision + 1,
                sourceLanguage: languages.source,
                targetLanguage: languages.target,
                results: [],
                configuredServiceIDs: currentConfiguredServiceIDs(),
                notice: nil,
                engineOptions: nil,
                engineSelectionError: nil,
                isPinned: currentIsPinned
            )

            switch mode {
            case .extraction:
                panelController?.update(snapshot: snapshot)
            case .translation:
                runSubmit(trimmedText: recognizedText, languages: languages, showPanel: false, focusSource: false)
            }
        } catch {
            guard !Task.isCancelled, captureToken == currentCaptureToken else { return }
            captureTask = nil
            let currentIsPinned = snapshot.isPinned
            let panelError = Self.panelError(forOCR: error, localization: localization)
            showScreenshotError(
                panelError,
                recovery: .recaptureRegion,
                mode: mode,
                wasPinned: currentIsPinned,
                shouldShowPanel: false,
                placement: placement
            )
        }
    }

    private func showScreenshotError(
        _ error: TranslatorPanelError,
        recovery: TranslatorPanelRecovery,
        mode: TranslatorPanelMode,
        wasPinned: Bool,
        shouldShowPanel: Bool,
        placement: TranslatorPanelPlacement
    ) {
        let emptyLanguages = resolveLanguages(for: "")
        snapshot = TranslatorPanelSnapshot(
            mode: mode,
            activity: .ready,
            sourceText: "",
            sourceRevision: snapshot.sourceRevision + 1,
            sourceLanguage: emptyLanguages.source,
            targetLanguage: emptyLanguages.target,
            results: mode == .translation ? idleResultsForTranslationMode() : [],
            configuredServiceIDs: currentConfiguredServiceIDs(),
            notice: TranslatorPanelNotice(
                error: error,
                message: error.message(localization: localization),
                recovery: recovery
            ),
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: wasPinned
        )
        if shouldShowPanel {
            panelController?.show(snapshot: snapshot, focusSource: false, placement: placement)
        } else {
            panelController?.update(snapshot: snapshot)
        }
    }

    // MARK: - Action Handlers

    private func handleSourceChanged(_ newText: String) {
        guard newText != snapshot.sourceText else { return }

        cancelAllTranslationTasks()
        let languages = resolveLanguages(for: newText)
        snapshot.sourceText = newText
        snapshot.sourceLanguage = languages.source
        snapshot.targetLanguage = languages.target
        snapshot.results = snapshot.results.map {
            TranslatorProviderResult(
                id: $0.id,
                providerTitle: $0.providerTitle,
                phase: .idle,
                translation: nil,
                errorMessage: nil
            )
        }
        snapshot.notice = nil
        panelController?.update(snapshot: snapshot)
    }

    private func handleSubmit() {
        guard snapshot.activity == .ready else { return }
        let trimmedText = snapshot.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }

        snapshot.mode = .translation
        snapshot.notice = nil
        snapshot.engineOptions = nil
        snapshot.engineSelectionError = nil

        let languages = resolveLanguages(for: trimmedText)
        snapshot.sourceLanguage = languages.source
        snapshot.targetLanguage = languages.target
        runSubmit(trimmedText: trimmedText, languages: languages, showPanel: false, focusSource: false)
    }

    private func runSubmit(
        trimmedText: String,
        languages: TranslatorLanguageSelection,
        showPanel: Bool,
        focusSource: Bool,
        placement: TranslatorPanelPlacement = .standard
    ) {
        cancelAllTranslationTasks()
        let currentBatchToken = batchToken
        let providers = providerFactory()
        resolvedProvidersByID = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0) })

        let initialResults = providers.map { resolved in
            TranslatorProviderResult(
                id: resolved.id,
                providerTitle: resolved.title,
                phase: resolved.provider == nil ? .error : .translating,
                translation: nil,
                errorMessage: resolved.errorMessage
            )
        }

        let hasUsableProvider = providers.contains { $0.provider != nil }
        snapshot.configuredServiceIDs = currentConfiguredServiceIDs()
        snapshot.results = initialResults
        snapshot.notice = hasUsableProvider
            ? nil
            : TranslatorPanelNotice(
                error: .missingConfiguration,
                message: TranslatorPanelError.missingConfiguration.message(localization: localization),
                recovery: .openPluginSettings
            )

        if showPanel {
            panelController?.show(snapshot: snapshot, focusSource: focusSource, placement: placement)
        } else {
            panelController?.update(snapshot: snapshot)
        }

        guard hasUsableProvider else { return }

        for resolved in providers {
            guard let provider = resolved.provider else { continue }
            startProviderTask(
                providerID: resolved.id,
                provider: provider,
                text: trimmedText,
                languages: languages,
                batchToken: currentBatchToken
            )
        }
    }

    private func handleRetryProvider(_ providerID: String) {
        guard snapshot.activity == .ready, snapshot.mode == .translation else { return }
        let trimmedText = snapshot.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }
        guard let rowIndex = snapshot.results.firstIndex(where: { $0.id == providerID }) else { return }

        rowTasks[providerID]?.cancel()
        rowTasks.removeValue(forKey: providerID)

        let resolved: ResolvedTranslationProvider?
        if let cached = resolvedProvidersByID[providerID], cached.provider != nil {
            resolved = cached
        } else {
            let refreshed = providerFactory()
            resolvedProvidersByID = Dictionary(uniqueKeysWithValues: refreshed.map { ($0.id, $0) })
            resolved = resolvedProvidersByID[providerID]
        }

        guard let resolved, let provider = resolved.provider else {
            snapshot.results[rowIndex].phase = .error
            snapshot.results[rowIndex].translation = nil
            snapshot.results[rowIndex].errorMessage = resolved?.errorMessage
                ?? TranslatorPanelError.missingConfiguration.message(localization: localization)
            panelController?.update(snapshot: snapshot)
            return
        }

        snapshot.results[rowIndex].providerTitle = resolved.title
        snapshot.results[rowIndex].phase = .translating
        snapshot.results[rowIndex].translation = nil
        snapshot.results[rowIndex].errorMessage = nil
        if snapshot.notice?.error == .missingConfiguration {
            snapshot.notice = nil
        }
        panelController?.update(snapshot: snapshot)

        let languages = TranslatorLanguageSelection(
            source: snapshot.sourceLanguage,
            target: snapshot.targetLanguage
        )
        startProviderTask(
            providerID: providerID,
            provider: provider,
            text: trimmedText,
            languages: languages,
            batchToken: batchToken
        )
    }

    private func handleSwap() {
        guard let firstSuccessText = snapshot.results.first(where: {
            $0.phase == .success
                && $0.translation?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        })?.translation?.text else {
            return
        }

        let previousSourceLanguage = snapshot.sourceLanguage
        cancelAllTranslationTasks()
        targetOverride = previousSourceLanguage

        let languages = resolveLanguages(for: firstSuccessText)
        snapshot.sourceText = firstSuccessText
        snapshot.sourceRevision += 1
        snapshot.sourceLanguage = languages.source
        snapshot.targetLanguage = languages.target
        snapshot.results = snapshot.results.map {
            TranslatorProviderResult(
                id: $0.id,
                providerTitle: $0.providerTitle,
                phase: .idle,
                translation: nil,
                errorMessage: nil
            )
        }
        snapshot.notice = nil
        panelController?.update(snapshot: snapshot)
    }

    private func handleSelectTarget(_ target: TranslatorLanguage) {
        let previousTarget = snapshot.targetLanguage
        let languages = resolveLanguages(for: snapshot.sourceText, candidateTargetOverride: target)
        guard languages.target != previousTarget else { return }

        targetOverride = target
        cancelAllTranslationTasks()
        snapshot.sourceLanguage = languages.source
        snapshot.targetLanguage = languages.target
        snapshot.results = snapshot.results.map {
            TranslatorProviderResult(
                id: $0.id,
                providerTitle: $0.providerTitle,
                phase: .idle,
                translation: nil,
                errorMessage: nil
            )
        }
        snapshot.notice = nil
        panelController?.update(snapshot: snapshot)
    }

    private func handleApplyEngineSelection(ids: Set<String>, translate: Bool) {
        guard snapshot.mode == .translation, let engineSelector else { return }

        let currentOptions = engineSelector.engineOptions()
        let currentSelectedIDs = Set(currentOptions.filter(\.isSelected).map(\.id))
        let knownIDs = Set(currentOptions.map(\.id))
        let normalizedSelectedIDs = ids.intersection(knownIDs)

        if !normalizedSelectedIDs.isEmpty && normalizedSelectedIDs == currentSelectedIDs {
            snapshot.engineOptions = nil
            snapshot.engineSelectionError = nil
            panelController?.update(snapshot: snapshot)
            if translate {
                handleSubmit()
            }
            return
        }

        if let error = engineSelector.applyEngineSelection(ids: ids) {
            snapshot.engineSelectionError = error
            panelController?.update(snapshot: snapshot)
            return
        }

        cancelAllTranslationTasks()
        resolvedProvidersByID.removeAll()

        let updatedOptions = engineSelector.engineOptions()
        let updatedEnabled = updatedOptions.filter(\.isSelected)
        let previousByID = Dictionary(uniqueKeysWithValues: snapshot.results.map { ($0.id, $0) })
        snapshot.configuredServiceIDs = updatedOptions.map(\.id)
        snapshot.results = updatedEnabled.map { option in
            if let existing = previousByID[option.id], existing.phase == .success {
                return TranslatorProviderResult(
                    id: option.id,
                    providerTitle: option.title,
                    phase: .success,
                    translation: existing.translation,
                    errorMessage: nil
                )
            }
            return TranslatorProviderResult(
                id: option.id,
                providerTitle: option.title,
                phase: .idle,
                translation: nil,
                errorMessage: nil
            )
        }
        snapshot.engineOptions = nil
        snapshot.engineSelectionError = nil
        if snapshot.notice?.error == .missingConfiguration {
            snapshot.notice = nil
        }
        panelController?.update(snapshot: snapshot)

        if translate {
            handleSubmit()
        }
    }

    private func handleRecovery(_ recovery: TranslatorPanelRecovery) {
        switch recovery {
        case .openPluginSettings:
            onOpenSettings?()
        case .openAccessibilitySettings:
            onOpenAccessibilitySettings?()
        case .openScreenRecordingSettings:
            onOpenScreenRecordingSettings?()
        case .recaptureRegion:
            if snapshot.mode == .extraction {
                startExtractText()
            } else {
                startScreenshotTranslation()
            }
        }
    }

    // MARK: - Provider Task Management

    private func startProviderTask(
        providerID: String,
        provider: any TranslationProviding,
        text: String,
        languages: TranslatorLanguageSelection,
        batchToken currentBatchToken: UUID
    ) {
        let rowToken = UUID()
        rowTokens[providerID] = rowToken
        let localization = self.localization

        rowTasks[providerID] = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let translation = try await provider.translate(
                    text: text,
                    languageSelection: languages,
                    onPartial: { [weak self] partialText in
                        Task { @MainActor [weak self] in
                            self?.updatePartialTranslation(
                                providerID: providerID,
                                batchToken: currentBatchToken,
                                rowToken: rowToken,
                                text: partialText,
                                sourceText: text,
                                languages: languages
                            )
                        }
                    }
                )
                self?.finishProviderTask(
                    providerID: providerID,
                    batchToken: currentBatchToken,
                    rowToken: rowToken,
                    translation: translation,
                    errorMessage: nil
                )
            } catch is CancellationError {
                return
            } catch {
                TranslatorLog.provider.error("translation failed")
                let message = TranslatorErrorFormatting.userFacingMessage(for: error, localization: localization)
                self?.finishProviderTask(
                    providerID: providerID,
                    batchToken: currentBatchToken,
                    rowToken: rowToken,
                    translation: nil,
                    errorMessage: message
                )
            }
        }
    }

    private func updatePartialTranslation(
        providerID: String,
        batchToken currentBatchToken: UUID,
        rowToken currentRowToken: UUID,
        text: String,
        sourceText: String,
        languages: TranslatorLanguageSelection
    ) {
        guard batchToken == currentBatchToken,
              rowTokens[providerID] == currentRowToken,
              let index = snapshot.results.firstIndex(where: { $0.id == providerID }),
              snapshot.results[index].phase == .translating
        else {
            return
        }
        snapshot.results[index].translation = TranslationResult(
            providerTitle: snapshot.results[index].providerTitle,
            text: text,
            sourceText: sourceText,
            languageSelection: languages
        )
        panelController?.update(snapshot: snapshot)
    }

    private func finishProviderTask(
        providerID: String,
        batchToken currentBatchToken: UUID,
        rowToken currentRowToken: UUID,
        translation: TranslationResult?,
        errorMessage: String?
    ) {
        guard !Task.isCancelled,
              batchToken == currentBatchToken,
              rowTokens[providerID] == currentRowToken
        else {
            return
        }

        rowTasks.removeValue(forKey: providerID)
        guard let index = snapshot.results.firstIndex(where: { $0.id == providerID }) else {
            return
        }

        if let translation {
            snapshot.results[index].phase = .success
            snapshot.results[index].translation = translation
            snapshot.results[index].errorMessage = nil
        } else if let errorMessage {
            snapshot.results[index].phase = .error
            snapshot.results[index].translation = nil
            snapshot.results[index].errorMessage = errorMessage
        }

        panelController?.update(snapshot: snapshot)
    }

    private func cancelAllTranslationTasks() {
        batchToken = UUID()
        for task in rowTasks.values {
            task.cancel()
        }
        rowTasks.removeAll()
        rowTokens.removeAll()
    }

    private func cancelCaptureAndTranslations() {
        captureToken = UUID()
        captureTask?.cancel()
        captureTask = nil
        cancelAllTranslationTasks()
    }

    // MARK: - Helpers

    private func currentConfiguredServiceIDs() -> [String] {
        engineSelector?.configuredServiceIDs() ?? []
    }

    private func resolveLanguages(
        for text: String,
        candidateTargetOverride: TranslatorLanguage? = nil
    ) -> TranslatorLanguageSelection {
        let preferredPair = languagePreferenceStore.loadPair()
        let automatic = AutomaticLanguageSelector(
            detector: languageDetector,
            preferredPair: preferredPair
        ).select(text: text)

        let effectiveOverride = candidateTargetOverride ?? targetOverride
        if let effectiveOverride, automatic.source != effectiveOverride {
            return TranslatorLanguageSelection(source: automatic.source, target: effectiveOverride)
        }
        return automatic
    }

    private func idleResultsForTranslationMode() -> [TranslatorProviderResult] {
        guard let engineSelector else { return [] }
        return engineSelector.enabledEngines()
            .map {
                TranslatorProviderResult(
                    id: $0.id,
                    providerTitle: $0.title,
                    phase: .idle,
                    translation: nil,
                    errorMessage: nil
                )
            }
    }

    private func currentEnabledEnginesForRebuild() -> [(id: String, title: String)] {
        if let engineSelector {
            return engineSelector.enabledEngines()
        }
        return providerFactory().map { ($0.id, $0.title) }
    }

    private func snapshotWithInFlightIdle(_ source: TranslatorPanelSnapshot) -> TranslatorPanelSnapshot {
        var copy = source
        copy.results = source.results.map { result in
            guard result.phase == .translating else { return result }
            return TranslatorProviderResult(
                id: result.id,
                providerTitle: result.providerTitle,
                phase: .idle,
                translation: nil,
                errorMessage: nil
            )
        }
        return copy
    }

    private static func panelErrorAndRecovery(
        for error: ScreenshotCaptureError
    ) -> (TranslatorPanelError, TranslatorPanelRecovery) {
        switch error {
        case .screenRecordingPermissionRequired:
            return (.screenRecordingPermissionRequired, .openScreenRecordingSettings)
        case .cancelled:
            return (.screenshotCancelled, .recaptureRegion)
        case .regionTooSmall:
            return (.screenshotRegionTooSmall, .recaptureRegion)
        case .noScreen, .screenshotFailed:
            return (.screenshotFailed, .recaptureRegion)
        }
    }

    private static func panelError(forOCR error: Error, localization: PluginLocalization) -> TranslatorPanelError {
        if let ocrError = error as? OCRTextRecognitionError {
            switch ocrError {
            case .emptyResult:
                return .missingOCRText
            case .invalidImage:
                return .screenshotFailed
            case let .requestFailed(message):
                return .requestFailed(userFacingOCRMessage(message, localization: localization))
            }
        }

        return .requestFailed(userFacingOCRMessage(error.localizedDescription, localization: localization))
    }

    private static func userFacingOCRMessage(_ message: String, localization: PluginLocalization) -> String {
        if message == OCRTextRecognitionError.invalidImage.errorDescription {
            return localization.string("ocr.error.invalidImage", defaultValue: "无法读取截图。")
        }
        if message == OCRTextRecognitionError.emptyResult.errorDescription {
            return localization.string("ocr.error.emptyResult", defaultValue: "截图中没有识别到文字。")
        }
        return message
    }

    private func copy(_ text: String?) {
        guard let text, !text.isEmpty else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func speak(_ text: String?, language: TranslatorLanguage?) {
        guard let text, !text.isEmpty else { return }

        let utterance = AVSpeechUtterance(string: text)
        if let language, let voice = AVSpeechSynthesisVoice(language: language.speechLanguageCode) {
            utterance.voice = voice
        }
        speechSynthesizer.speak(utterance)
    }
}
