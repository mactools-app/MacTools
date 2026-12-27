import AppKit
import Foundation
import MacToolsPluginKit

/// Abstraction over text capture so the coordinator can be tested with a fake.
@MainActor
protocol SelectedTextCaptureProviding {
    func capture(context: SelectedTextCaptureContext) async -> SelectedTextCaptureResult
}

/// Resolves a configured provider into a concrete completion handler.
struct ResolvedAIProvider: Sendable {
    var title: String
    var client: any AIProcessing
    var configuration: OpenAICompatibleConfiguration
    var apiKey: String
}

struct AIAssistantProviderError: Error, Equatable, Sendable {
    let message: String
}

typealias AIAssistantProviderFactory = () -> Result<ResolvedAIProvider, AIAssistantProviderError>

@MainActor
final class AIAssistantCoordinator {
    private let selectedTextCapturePipeline: any SelectedTextCaptureProviding
    private let providerFactory: AIAssistantProviderFactory
    private let clipboardTextProvider: () -> String?
    private let clipboardChangeCountProvider: () -> Int
    private weak var panelController: AIAssistantPanelControlling?
    private let localization: PluginLocalization

    private var requestGeneration: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private var lastSourceText: String?
    private var lastPrompt: AIAssistantPrompt?
    private var lastCaptureContext: SelectedTextCaptureContext?
    private var lastUsesClipboardFallback = false
    /// The latest terminal snapshot (success or error), used to restore the
    /// session view when the user stops an in-flight run.
    private var finishedSnapshot: AIAssistantPanelSnapshot?
    /// True after the user hid the panel for the current run. While set, run
    /// completions only refresh the retained snapshot and never reopen the
    /// panel; the user brings the session back via `reopenSession`.
    private var isPanelDismissedByUser = false

    private(set) var snapshot: AIAssistantPanelSnapshot = .idle {
        didSet {
            panelController?.update(snapshot: snapshot)
        }
    }

    init(
        selectedTextCapturePipeline: any SelectedTextCaptureProviding,
        providerFactory: @escaping AIAssistantProviderFactory,
        panelController: AIAssistantPanelControlling?,
        clipboardTextProvider: @escaping () -> String? = { NSPasteboard.general.string(forType: .string) },
        clipboardChangeCountProvider: @escaping () -> Int = { NSPasteboard.general.changeCount },
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.selectedTextCapturePipeline = selectedTextCapturePipeline
        self.providerFactory = providerFactory
        self.clipboardTextProvider = clipboardTextProvider
        self.clipboardChangeCountProvider = clipboardChangeCountProvider
        self.panelController = panelController
        self.localization = localization
    }

    // MARK: - Session state

    /// Whether a session for this prompt currently has a presentable snapshot
    /// that can be reopened without recapturing.
    func hasSession(forPromptID promptID: String) -> Bool {
        guard lastPrompt?.id == promptID else { return false }
        return hasPresentableSession
    }

    private var hasPresentableSession: Bool {
        snapshot.phase != .idle
    }

    var isPanelVisible: Bool {
        panelController?.isVisible ?? false
    }

    /// Shows the retained session again without recapturing text or issuing a
    /// new provider request.
    func reopenSession() {
        guard hasPresentableSession else { return }
        isPanelDismissedByUser = false
        panelController?.show(snapshot: snapshot)
    }

    // MARK: - Actions

    private var completedResult: AIProcessResult? {
        snapshot.phase == .success ? snapshot.result : snapshot.retainedResult
    }

    func startProcessing(
        prompt: AIAssistantPrompt,
        context: SelectedTextCaptureContext = SelectedTextCaptureContext(),
        useClipboardWhenNoSelection: Bool = false
    ) {
        let isSamePrompt = lastPrompt?.id == prompt.id
        let retainedResult: AIProcessResult?
        if isSamePrompt {
            retainedResult = completedResult
        } else {
            finishedSnapshot = nil
            if snapshot != .idle {
                snapshot = .idle
            }
            retainedResult = nil
        }

        lastPrompt = prompt
        lastSourceText = nil
        lastCaptureContext = context
        lastUsesClipboardFallback = useClipboardWhenNoSelection

        let clipboardChangeCount: Int?
        let stableClipboardText: String?
        if useClipboardWhenNoSelection {
            let changeCount = clipboardChangeCountProvider()
            let clipboardText = clipboardTextProvider()
            stableClipboardText = clipboardChangeCountProvider() == changeCount ? clipboardText : nil
            clipboardChangeCount = changeCount
        } else {
            clipboardChangeCount = nil
            stableClipboardText = nil
        }

        launchTask { coordinator, generation in
            await coordinator.runProcessing(
                prompt: prompt,
                context: context,
                clipboardText: stableClipboardText,
                clipboardChangeCount: clipboardChangeCount,
                retainedResult: retainedResult,
                generation: generation
            )
        }
    }

    func handle(_ action: AIAssistantPanelAction) {
        switch action {
        case .retry:
            retry()
        case let .reprocess(sourceText):
            reprocess(with: sourceText)
        case .confirmSource:
            confirmSource()
        case .stop:
            stop()
        case .hide:
            hide()
        case .discard:
            discard()
        case .close:
            close()
        case .copyResult:
            copy(completedResult?.text)
        case .openSettings:
            break
        }
    }

    /// Hides the panel but keeps the session and any running task alive.
    /// Completion updates stay hidden until the user reopens the session.
    func hide() {
        isPanelDismissedByUser = true
        panelController?.hide()
    }

    /// Cancels the in-flight task and restores the last finished view without
    /// discarding the session.
    func stop() {
        if let finishedSnapshot {
            cancelActiveRequest()
            lastSourceText = finishedSnapshot.sourceText
            isPanelDismissedByUser = false
            snapshot = finishedSnapshot
            panelController?.show(snapshot: snapshot)
        } else {
            discard()
        }
    }

    /// Cancels the task and discards the session, closing the panel.
    func discard() {
        cancelActiveRequest()
        lastSourceText = nil
        lastPrompt = nil
        lastCaptureContext = nil
        lastUsesClipboardFallback = false
        finishedSnapshot = nil
        isPanelDismissedByUser = false
        snapshot = .idle
        panelController?.close()
    }

    /// Fully closes the panel and resets the session. Kept for teardown paths
    /// (deactivation, saving configuration).
    func close() {
        discard()
    }

    // MARK: - Processing

    private func cancelActiveRequest() {
        requestGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
    }

    private func isActiveGeneration(_ generation: UInt64) -> Bool {
        !Task.isCancelled && requestGeneration == generation
    }

    private func launchTask(
        _ operation: @escaping @MainActor (AIAssistantCoordinator, UInt64) async -> Void
    ) {
        cancelActiveRequest()
        let generation = requestGeneration
        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.requestGeneration == generation {
                    self.activeTask = nil
                }
            }
            guard self.isActiveGeneration(generation) else { return }
            await operation(self, generation)
        }
    }

    private func runProcessing(
        prompt: AIAssistantPrompt,
        context: SelectedTextCaptureContext,
        clipboardText: String?,
        clipboardChangeCount: Int?,
        retainedResult: AIProcessResult?,
        generation: UInt64
    ) async {
        panelController?.close()

        // Metadata only: never log the prompt name or captured user text.
        AIAssistantLog.capture.notice("Starting capture, targetApp: \(context.frontmostApplicationLocalizedName ?? "nil", privacy: .public) (pid: \(context.frontmostApplicationProcessIdentifier ?? -1, privacy: .public))")

        // Capture before showing the panel, using the target resolved when the action began.
        let result = await selectedTextCapturePipeline.capture(context: context)

        guard isActiveGeneration(generation) else { return }

        guard let sourceText = result.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sourceText.isEmpty
        else {
            if let clipboardChangeCount,
               clipboardChangeCount == clipboardChangeCountProvider() {
                if let text = clipboardText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    lastSourceText = text
                    await process(
                        sourceText: text,
                        prompt: prompt,
                        retainedResult: retainedResult,
                        generation: generation
                    )
                } else {
                    presentFinishedError(
                        .missingClipboardText,
                        sourceText: nil,
                        retainedResult: retainedResult
                    )
                }
                return
            }
            AIAssistantLog.capture.error("Capture failed, reason: \(result.failureReason ?? "missingSelection", privacy: .public)")
            if result.failureReason == AIAssistantPanelError.permissionRequired.message(localization: localization) {
                presentFinishedError(
                    .permissionRequired,
                    sourceText: nil,
                    retainedResult: retainedResult
                )
            } else {
                presentFinishedError(
                    .missingSelection,
                    sourceText: nil,
                    retainedResult: retainedResult
                )
            }
            return
        }

        // Log only the strategy and length, never the captured text.
        AIAssistantLog.capture.notice("Capture succeeded via \(result.strategyID?.rawValue ?? "unknown", privacy: .public), \(sourceText.count, privacy: .public) chars")

        lastSourceText = sourceText
        if result.strategyID == .simulatedCopy {
            present(AIAssistantPanelSnapshot(
                phase: .awaitingConfirmation,
                sourceText: sourceText,
                result: nil,
                errorMessage: nil,
                retainedResult: retainedResult
            ))
            return
        }
        await process(
            sourceText: sourceText,
            prompt: prompt,
            retainedResult: retainedResult,
            generation: generation
        )
    }

    private func process(
        sourceText: String,
        prompt: AIAssistantPrompt,
        retainedResult: AIProcessResult?,
        generation: UInt64
    ) async {
        let providerResult = providerFactory()
        let provider: ResolvedAIProvider
        switch providerResult {
        case let .success(resolved):
            provider = resolved
        case let .failure(error):
            let trimmedMessage = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = trimmedMessage.isEmpty
                ? AIAssistantPanelError.missingConfiguration.message(localization: localization)
                : trimmedMessage
            presentFinished(AIAssistantPanelSnapshot(
                phase: .error(.missingConfiguration),
                sourceText: sourceText,
                result: nil,
                errorMessage: message,
                retainedResult: retainedResult
            ))
            return
        }

        let renderedPrompt: String
        do {
            renderedPrompt = try PromptRenderer(template: prompt.template).render(text: sourceText)
        } catch {
            let message = Self.userFacingMessage(for: error, localization: localization)
            presentFinished(AIAssistantPanelSnapshot(
                phase: .error(.requestFailed(message)),
                sourceText: sourceText,
                result: nil,
                errorMessage: message,
                retainedResult: retainedResult
            ))
            return
        }

        present(AIAssistantPanelSnapshot(
            phase: .processing,
            sourceText: sourceText,
            result: nil,
            errorMessage: nil,
            retainedResult: retainedResult
        ))

        do {
            var configuration = provider.configuration
            configuration.temperature = prompt.temperature
            let providerTitle = provider.title
            let promptName = prompt.normalizedName
            var result = try await provider.client.complete(
                prompt: renderedPrompt,
                systemPrompt: prompt.systemPrompt,
                configuration: configuration,
                apiKey: provider.apiKey,
                onPartial: { [weak self] partialText, partialReasoning in
                    Task { @MainActor [weak self] in
                        guard let self, self.isActiveGeneration(generation), self.snapshot.phase == .processing else { return }
                        self.snapshot = AIAssistantPanelSnapshot(
                            phase: .processing,
                            sourceText: sourceText,
                            result: AIProcessResult(
                                providerTitle: providerTitle,
                                text: partialText,
                                reasoningText: partialReasoning,
                                sourceText: sourceText,
                                promptName: promptName
                            ),
                            errorMessage: nil,
                            retainedResult: retainedResult
                        )
                    }
                }
            )
            result.providerTitle = providerTitle
            result.sourceText = sourceText
            result.promptName = promptName

            guard isActiveGeneration(generation) else { return }

            finish(AIAssistantPanelSnapshot(
                phase: .success,
                sourceText: sourceText,
                result: result,
                errorMessage: nil,
                retainedResult: nil
            ))
        } catch is CancellationError {
            return
        } catch {
            guard isActiveGeneration(generation) else { return }

            let message = Self.userFacingMessage(for: error, localization: localization)
            finish(AIAssistantPanelSnapshot(
                phase: .error(.requestFailed(message)),
                sourceText: sourceText,
                result: nil,
                errorMessage: message,
                retainedResult: retainedResult
            ))
        }
    }

    /// Presents a brand-new run state (fresh capture, failure, or
    /// configuration problem). This always shows the panel and clears any
    /// stale dismissal marker from a previous run.
    private func present(_ newSnapshot: AIAssistantPanelSnapshot) {
        isPanelDismissedByUser = false
        snapshot = newSnapshot
        panelController?.show(snapshot: snapshot)
    }

    private func presentFinished(_ newSnapshot: AIAssistantPanelSnapshot) {
        finishedSnapshot = newSnapshot
        present(newSnapshot)
    }

    private func presentFinishedError(
        _ error: AIAssistantPanelError,
        sourceText: String?,
        retainedResult: AIProcessResult?
    ) {
        presentFinished(AIAssistantPanelSnapshot(
            phase: .error(error),
            sourceText: sourceText,
            result: nil,
            errorMessage: error.message(localization: localization),
            retainedResult: retainedResult
        ))
    }

    /// Applies a run completion (success or failure). When the user hid the
    /// panel for this run the snapshot is retained but the panel is not
    /// reopened; `reopenSession` shows it on request.
    private func finish(_ newSnapshot: AIAssistantPanelSnapshot) {
        snapshot = newSnapshot
        finishedSnapshot = newSnapshot
        if !isPanelDismissedByUser {
            panelController?.show(snapshot: snapshot)
        }
    }

    private func confirmSource() {
        guard snapshot.phase == .awaitingConfirmation,
              let sourceText = lastSourceText, !sourceText.isEmpty,
              let prompt = lastPrompt else { return }

        let retainedResult = completedResult
        launchTask { coordinator, generation in
            await coordinator.process(
                sourceText: sourceText,
                prompt: prompt,
                retainedResult: retainedResult,
                generation: generation
            )
        }
    }

    private func retry() {
        guard snapshot.phase != .awaitingConfirmation else { return }
        guard let prompt = lastPrompt else { return }

        if let sourceText = lastSourceText, !sourceText.isEmpty {
            let retainedResult = completedResult
            launchTask { coordinator, generation in
                await coordinator.process(
                    sourceText: sourceText,
                    prompt: prompt,
                    retainedResult: retainedResult,
                    generation: generation
                )
            }
        } else {
            // The previous run failed before any text was captured.
            startProcessing(
                prompt: prompt,
                context: lastCaptureContext ?? SelectedTextCaptureContext(),
                useClipboardWhenNoSelection: lastUsesClipboardFallback
            )
        }
    }

    private func reprocess(with sourceText: String) {
        let trimmed = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let prompt = lastPrompt else { return }

        let retainedResult = completedResult
        lastSourceText = trimmed
        launchTask { coordinator, generation in
            await coordinator.process(
                sourceText: trimmed,
                prompt: prompt,
                retainedResult: retainedResult,
                generation: generation
            )
        }
    }

    private func copy(_ text: String?) {
        guard let text, !text.isEmpty else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    nonisolated private static func userFacingMessage(
        for error: Error,
        localization: PluginLocalization
    ) -> String {
        AIAssistantUserFacingMessage.message(for: error, localization: localization)
    }
}
