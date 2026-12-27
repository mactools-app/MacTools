import Foundation
import XCTest
@testable import AIAssistantPlugin

@MainActor
final class AIAssistantCoordinatorTests: XCTestCase {
    private var panelController: RecordingPanelController!
    private var capturePipeline: StubCapturePipeline!

    override func setUp() async throws {
        panelController = RecordingPanelController()
        capturePipeline = StubCapturePipeline(result: .success("你好世界"))
    }

    func testCapturesTextAndCompletesSuccessfully() async {
        let client = StubProcessingClient(result: .success(
            AIProcessResult(
                providerTitle: "AI 服务",
                text: "处理结果",
                reasoningText: nil,
                sourceText: "",
                promptName: ""
            )
        ))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())

        await waitForPhase(coordinator) { $0 == .success }

        XCTAssertEqual(coordinator.snapshot.phase, .success)
        XCTAssertEqual(coordinator.snapshot.sourceText, "你好世界")
        XCTAssertEqual(coordinator.snapshot.result?.text, "处理结果")
        XCTAssertEqual(coordinator.snapshot.result?.promptName, "翻译")
        XCTAssertEqual(coordinator.snapshot.result?.sourceText, "你好世界")
    }

    func testCapturesTextAndPreservesReasoning() async {
        let client = StubProcessingClient(result: .success(
            AIProcessResult(
                providerTitle: "AI 服务",
                text: "处理结果",
                reasoningText: "这是思考过程",
                sourceText: "",
                promptName: ""
            )
        ))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())

        await waitForPhase(coordinator) { $0 == .success }

        XCTAssertEqual(coordinator.snapshot.result?.reasoningText, "这是思考过程")
    }

    func testMissingSelectionShowsError() async {
        capturePipeline = StubCapturePipeline(result: .missing)
        let coordinator = makeCoordinator(client: StubProcessingClient(result: .success(Self.makeResult())))

        coordinator.startProcessing(prompt: Self.makePrompt())

        await waitForPhase(coordinator) { $0 == .error(.missingSelection) }

        XCTAssertEqual(coordinator.snapshot.phase, .error(.missingSelection))
    }

    func testClientErrorShowsRequestFailed() async {
        let client = StubProcessingClient(result: .failure(OpenAICompatibleClientError.unauthorized))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())

        await waitForPhase(coordinator) { phase in
            if case .error = phase { return true }
            return false
        }

        guard case let .error(error) = coordinator.snapshot.phase else {
            return XCTFail("Expected error phase")
        }
        XCTAssertEqual(error, .requestFailed("API Key 无效或无权限"))
    }

    func testCopyResultWritesToPasteboard() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }

        coordinator.handle(.copyResult)

        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "处理结果")
    }

    func testReprocessActionUpdatesSourceTextAndRecompletes() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }
        XCTAssertEqual(coordinator.snapshot.sourceText, "你好世界")

        coordinator.handle(.reprocess(sourceText: "修改后的文本"))
        await waitForCondition(coordinator) { $0.phase == .success && $0.sourceText == "修改后的文本" }

        XCTAssertEqual(coordinator.snapshot.sourceText, "修改后的文本")
        XCTAssertEqual(coordinator.snapshot.result?.sourceText, "修改后的文本")
    }

    func testCapturesTextBeforeShowingPanel() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }

        // 验证没有在 capturing 阶段提前弹出面板抢夺焦点
        XCTAssertFalse(panelController.shownSnapshots.contains { $0.phase == .capturing })
        // 验证首次展示的面板已经具备完整的 sourceText
        guard let firstShown = panelController.shownSnapshots.first else {
            return XCTFail("Expected at least one shown snapshot")
        }
        XCTAssertEqual(firstShown.sourceText, "你好世界")
        XCTAssertEqual(firstShown.phase, .processing)
    }

    // MARK: - Non-destructive session controls

    func testHideKeepsSessionAndReopenShowsItWithoutRecapture() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }

        coordinator.handle(.hide)
        XCTAssertFalse(panelController.isVisible)
        XCTAssertTrue(coordinator.hasSession(forPromptID: "translate"))

        coordinator.reopenSession()
        XCTAssertTrue(panelController.isVisible)
        XCTAssertEqual(panelController.shownSnapshots.last?.phase, .success)
        XCTAssertEqual(panelController.shownSnapshots.last?.result?.text, "处理结果")
        // Reopening must not recapture or re-request.
        XCTAssertEqual(capturePipeline.captureCount, 1)
        XCTAssertEqual(client.callCount, 1)
    }

    func testStopDuringProcessingRestoresFinishedResult() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }

        // Start a rerun that hangs until cancelled.
        client.hangsUntilCancelled = true
        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForCondition(coordinator) { $0.phase == .processing }

        coordinator.handle(.stop)

        // Stop restores the previous finished view and keeps the session.
        XCTAssertEqual(coordinator.snapshot.phase, .success)
        XCTAssertEqual(coordinator.snapshot.result?.text, "处理结果")
        XCTAssertEqual(panelController.shownSnapshots.last?.phase, .success)
        XCTAssertTrue(coordinator.hasSession(forPromptID: "translate"))
    }

    func testDiscardAndCloseResetSession() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }
        XCTAssertTrue(coordinator.hasSession(forPromptID: "translate"))

        coordinator.handle(.discard)
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))
        XCTAssertEqual(coordinator.snapshot.phase, .idle)
        XCTAssertTrue(panelController.closedCount > 0)

        // close() shares discard semantics for teardown paths.
        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }
        coordinator.handle(.close)
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))
        XCTAssertEqual(coordinator.snapshot.phase, .idle)
    }

    // MARK: - Retry semantics

    func testRetryAfterCaptureFailureRecapturesText() async {
        capturePipeline = StubCapturePipeline(result: .missing)
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .error(.missingSelection) }
        XCTAssertEqual(capturePipeline.captureCount, 1)

        // The failed run never captured text, so retry must capture again.
        capturePipeline.outcome = .success("你好世界")
        coordinator.handle(.retry)
        await waitForPhase(coordinator) { $0 == .success }

        XCTAssertEqual(capturePipeline.captureCount, 2)
        XCTAssertEqual(client.callCount, 1)
        XCTAssertEqual(coordinator.snapshot.sourceText, "你好世界")
    }

    func testRetryWithCapturedTextReprocessesWithoutRecapture() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }
        XCTAssertEqual(capturePipeline.captureCount, 1)

        // Make any recapture fail: retry must reuse the captured text instead.
        capturePipeline.outcome = .missing
        coordinator.handle(.retry)
        // The retried run must report success via a second client call, not the stale pre-retry snapshot.
        await waitForCondition(coordinator) {
            $0.phase == .success
                && $0.result?.text == "处理结果"
                && $0.sourceText == "你好世界"
                && client.callCount == 2
        }

        XCTAssertEqual(capturePipeline.captureCount, 1)
        XCTAssertEqual(client.callCount, 2)
    }

    func testRetainedResultSurvivesRerunAndStop() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }

        client.hangsUntilCancelled = true
        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForCondition(coordinator) { $0.phase == .processing }

        // The previous successful result stays visible while reprocessing.
        XCTAssertEqual(coordinator.snapshot.retainedResult?.text, "处理结果")

        coordinator.handle(.stop)
        XCTAssertEqual(coordinator.snapshot.phase, .success)
        XCTAssertEqual(coordinator.snapshot.result?.text, "处理结果")
        XCTAssertNil(coordinator.snapshot.retainedResult)
    }

    // MARK: - Confirmation for simulated-copy captures

    func testSimulatedCopyCaptureRequiresConfirmationBeforeRequest() async {
        capturePipeline = StubCapturePipeline(result: .unverified("剪贴板文本"))
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())

        await waitForPhase(coordinator) { $0 == .awaitingConfirmation }
        XCTAssertEqual(coordinator.snapshot.sourceText, "剪贴板文本")
        XCTAssertEqual(coordinator.snapshot.phase, .awaitingConfirmation)
        XCTAssertTrue(panelController.isVisible)
        XCTAssertEqual(client.callCount, 0)

        coordinator.handle(.retry)
        XCTAssertEqual(coordinator.snapshot.phase, .awaitingConfirmation)
        XCTAssertEqual(client.callCount, 0)

        coordinator.handle(.confirmSource)
        await waitForPhase(coordinator) { $0 == .success }
        XCTAssertEqual(client.callCount, 1)
        XCTAssertEqual(coordinator.snapshot.result?.text, "处理结果")
    }

    func testDiscardingUnconfirmedCaptureDoesNotSendText() async {
        capturePipeline = StubCapturePipeline(result: .unverified("unrelated clipboard text"))
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .awaitingConfirmation }
        coordinator.handle(.discard)
        coordinator.handle(.confirmSource)

        XCTAssertEqual(coordinator.snapshot.phase, .idle)
        XCTAssertEqual(client.callCount, 0)
    }

    func testUnchangedClipboardIsUsedWhenSelectionIsMissing() async {
        capturePipeline = StubCapturePipeline(result: .missing)
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(
            client: client,
            clipboardTextProvider: { "Chrome copied text" },
            clipboardChangeCountProvider: { 10 }
        )

        coordinator.startProcessing(prompt: Self.makePrompt(), useClipboardWhenNoSelection: true)
        await waitForPhase(coordinator) { $0 == .success }

        XCTAssertEqual(capturePipeline.captureCount, 1)
        XCTAssertEqual(client.callCount, 1)
        XCTAssertEqual(coordinator.snapshot.sourceText, "Chrome copied text")
        XCTAssertFalse(panelController.shownSnapshots.contains { $0.phase == .awaitingConfirmation })
    }

    func testChangedClipboardDuringCaptureDoesNotSendEarlierOrUnrelatedText() async {
        capturePipeline = StubCapturePipeline(result: .missing)
        var changeCount = 10
        capturePipeline.onCapture = { changeCount = 11 }
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(
            client: client,
            clipboardTextProvider: { "earlier copy" },
            clipboardChangeCountProvider: { changeCount }
        )

        coordinator.startProcessing(prompt: Self.makePrompt(), useClipboardWhenNoSelection: true)
        await waitForPhase(coordinator) { $0 == .error(.missingSelection) }

        XCTAssertEqual(client.callCount, 0)
        XCTAssertNil(coordinator.snapshot.sourceText)
    }

    func testSimulatedCopyStillRequiresConfirmationWithClipboardFallbackEnabled() async {
        capturePipeline = StubCapturePipeline(result: .unverified("new copy"))
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(
            client: client,
            clipboardTextProvider: { "earlier copy" },
            clipboardChangeCountProvider: { 10 }
        )

        coordinator.startProcessing(prompt: Self.makePrompt(), useClipboardWhenNoSelection: true)
        await waitForPhase(coordinator) { $0 == .awaitingConfirmation }

        XCTAssertEqual(coordinator.snapshot.sourceText, "new copy")
        XCTAssertEqual(client.callCount, 0)
    }

    func testCaptureUsesContextResolvedBeforeAsyncTaskAndRetainsItOnRetry() async {
        capturePipeline = StubCapturePipeline(result: .missing)
        let coordinator = makeCoordinator(client: StubProcessingClient(result: .success(Self.makeResult())))
        let context = SelectedTextCaptureContext(
            frontmostApplicationBundleID: "com.example.editor",
            frontmostApplicationProcessIdentifier: 4242
        )

        coordinator.startProcessing(prompt: Self.makePrompt(), context: context)
        await waitForPhase(coordinator) { $0 == .error(.missingSelection) }
        XCTAssertEqual(capturePipeline.contexts.last?.frontmostApplicationProcessIdentifier, 4242)
        XCTAssertEqual(capturePipeline.contexts.last?.frontmostApplicationBundleID, "com.example.editor")

        coordinator.handle(.retry)
        await waitForCondition(coordinator) { _ in self.capturePipeline.captureCount == 2 }
        XCTAssertEqual(capturePipeline.contexts.last?.frontmostApplicationProcessIdentifier, 4242)
    }

    func testEmptyClipboardRetryReadsClipboardAgain() async {
        capturePipeline = StubCapturePipeline(result: .missing)
        var copiedText: String?
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client, clipboardTextProvider: { copiedText })

        coordinator.startProcessing(prompt: Self.makePrompt(), useClipboardWhenNoSelection: true)
        await waitForPhase(coordinator) { $0 == .error(.missingClipboardText) }
        XCTAssertEqual(client.callCount, 0)

        copiedText = "new copy"
        coordinator.handle(.retry)
        await waitForPhase(coordinator) { $0 == .success }

        XCTAssertEqual(capturePipeline.captureCount, 2)
        XCTAssertEqual(coordinator.snapshot.sourceText, "new copy")
        XCTAssertEqual(client.callCount, 1)
    }

    // MARK: - Hidden panel completions

    func testCompletionWhileHiddenKeepsPanelHiddenUntilReopen() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        // The result lands well after the hide so the completion genuinely
        // happens for a hidden panel.
        client.resultDelay = 0.3
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .processing }

        coordinator.handle(.hide)
        XCTAssertFalse(panelController.isVisible)

        await waitForPhase(coordinator) { $0 == .success }

        // The snapshot is retained for the session, but the panel must not
        // reopen on its own.
        XCTAssertEqual(coordinator.snapshot.phase, .success)
        XCTAssertEqual(coordinator.snapshot.result?.text, "处理结果")
        XCTAssertFalse(panelController.isVisible)
        XCTAssertFalse(panelController.shownSnapshots.contains { $0.phase == .success })

        coordinator.reopenSession()
        XCTAssertTrue(panelController.isVisible)
        XCTAssertEqual(panelController.shownSnapshots.last?.phase, .success)
        XCTAssertEqual(panelController.shownSnapshots.last?.result?.text, "处理结果")
    }

    func testStaleSlowCompletionAndErrorDoNotOverwriteNewerReprocess() async {
        let client = ScriptedProcessingClient()
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForAsyncCondition { await client.pendingCount() == 1 }

        coordinator.handle(.reprocess(sourceText: "更新文本"))
        await waitForAsyncCondition { await client.pendingCount() == 2 }

        await client.resumeLast(with: .success(Self.makeResult(text: "最新结果", sourceText: "更新文本")))
        await waitForCondition(coordinator) { $0.phase == .success && $0.result?.text == "最新结果" }

        await client.resumeFirst(with: .success(Self.makeResult(text: "过期结果", sourceText: "你好世界")))
        await Task.yield()

        XCTAssertEqual(coordinator.snapshot.phase, .success)
        XCTAssertEqual(coordinator.snapshot.sourceText, "更新文本")
        XCTAssertEqual(coordinator.snapshot.result?.text, "最新结果")

        coordinator.handle(.reprocess(sourceText: "第三版"))
        await waitForAsyncCondition { await client.pendingCount() == 1 }

        coordinator.handle(.reprocess(sourceText: "第四版"))
        await waitForAsyncCondition { await client.pendingCount() == 2 }

        await client.resumeLast(with: .success(Self.makeResult(text: "第四版结果", sourceText: "第四版")))
        await waitForCondition(coordinator) { $0.phase == .success && $0.result?.text == "第四版结果" }

        await client.resumeFirst(with: .failure(OpenAICompatibleClientError.unauthorized))
        await Task.yield()

        XCTAssertEqual(coordinator.snapshot.phase, .success)
        XCTAssertEqual(coordinator.snapshot.sourceText, "第四版")
        XCTAssertEqual(coordinator.snapshot.result?.text, "第四版结果")
    }

    func testRapidSupersededStartProcessingAndDiscardSkipStaleCapture() async {
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        coordinator.handle(.discard)
        await Task.yield()

        XCTAssertEqual(capturePipeline.captureCount, 0)
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(coordinator.snapshot, .idle)
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))

        coordinator.handle(.reprocess(sourceText: "不应触发"))
        XCTAssertEqual(client.callCount, 0)

        let summarizePrompt = Self.makePrompt(id: "summarize", name: "总结", template: "请总结：{{text}}")
        coordinator.startProcessing(prompt: Self.makePrompt())
        coordinator.startProcessing(prompt: summarizePrompt)

        await waitForPhase(coordinator) { $0 == .success }

        XCTAssertEqual(capturePipeline.captureCount, 1)
        XCTAssertEqual(client.callCount, 1)
        XCTAssertEqual(coordinator.snapshot.result?.promptName, "总结")
        XCTAssertTrue(coordinator.hasSession(forPromptID: "summarize"))
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))
    }

    func testStopDuringReprocessIgnoresLateCompletionAndRestoresSourceTextForRetry() async {
        let client = ScriptedProcessingClient(autoResults: [.success(Self.makeResult(text: "初次结果"))])
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }

        coordinator.handle(.reprocess(sourceText: "编辑文本"))
        await waitForAsyncCondition { await client.pendingCount() == 1 }

        coordinator.handle(.stop)
        XCTAssertEqual(coordinator.snapshot.phase, .success)
        XCTAssertEqual(coordinator.snapshot.sourceText, "你好世界")
        XCTAssertEqual(coordinator.snapshot.result?.text, "初次结果")

        await client.resumeFirst(with: .success(Self.makeResult(text: "过期编辑结果", sourceText: "编辑文本")))
        await Task.yield()

        XCTAssertEqual(coordinator.snapshot.phase, .success)
        XCTAssertEqual(coordinator.snapshot.sourceText, "你好世界")
        XCTAssertEqual(coordinator.snapshot.result?.text, "初次结果")

        coordinator.handle(.retry)
        await waitForAsyncCondition { await client.pendingCount() == 1 }
        let prompts = await client.receivedPrompts
        XCTAssertEqual(prompts.last, "请翻译：你好世界")
        await client.cancelAllPending()
    }

    func testStopWithoutFinishedSnapshotDiscardsSessionAndClosesPanel() async {
        let client = ScriptedProcessingClient()
        let coordinator = makeCoordinator(client: client)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForAsyncCondition { await client.pendingCount() == 1 }
        XCTAssertTrue(panelController.isVisible)

        coordinator.handle(.stop)

        XCTAssertEqual(coordinator.snapshot, .idle)
        XCTAssertFalse(panelController.isVisible)
        XCTAssertGreaterThan(panelController.closedCount, 0)
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))

        await client.resumeFirst(with: .success(Self.makeResult(text: "迟到结果")))
        await Task.yield()

        XCTAssertEqual(coordinator.snapshot, .idle)
        XCTAssertFalse(panelController.isVisible)
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))
    }

    func testWhitespaceOnlyInputsAndInvalidTemplateDoNotInvokeProvider() async {
        capturePipeline = StubCapturePipeline(result: .success("   \n\t  "))
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = makeCoordinator(client: client, clipboardTextProvider: { " \n\t " })

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .error(.missingSelection) }
        XCTAssertEqual(client.callCount, 0)

        coordinator.startProcessing(prompt: Self.makePrompt(), useClipboardWhenNoSelection: true)
        await waitForPhase(coordinator) { $0 == .error(.missingClipboardText) }
        XCTAssertEqual(client.callCount, 0)

        capturePipeline.outcome = .success("你好世界")
        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }
        XCTAssertEqual(client.callCount, 1)

        coordinator.handle(.reprocess(sourceText: "   \n\t  "))
        XCTAssertEqual(coordinator.snapshot.phase, .success)
        XCTAssertEqual(coordinator.snapshot.sourceText, "你好世界")
        XCTAssertEqual(client.callCount, 1)

        let invalidPrompt = Self.makePrompt(id: "broken", name: "损坏模板", template: "缺少占位符")
        coordinator.startProcessing(prompt: invalidPrompt)
        await waitForPhase(coordinator) { phase in
            if case .error(.requestFailed) = phase { return true }
            return false
        }
        XCTAssertEqual(client.callCount, 1)
    }

    func testSwitchingPromptClearsPreviousSessionAndRetainedResult() async {
        let client = ScriptedProcessingClient(autoResults: [
            .success(Self.makeResult(text: "译文结果")),
            .success(Self.makeResult(text: "第二次译文")),
        ])
        let coordinator = makeCoordinator(client: client)
        let summarizePrompt = Self.makePrompt(id: "summarize", name: "总结", template: "请总结：{{text}}")

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }

        capturePipeline.outcome = .missing
        coordinator.startProcessing(prompt: summarizePrompt)
        await waitForPhase(coordinator) { $0 == .error(.missingSelection) }

        XCTAssertNil(coordinator.snapshot.retainedResult)
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))
        XCTAssertTrue(coordinator.hasSession(forPromptID: "summarize"))

        capturePipeline.outcome = .success("你好世界")
        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .success }

        coordinator.startProcessing(prompt: summarizePrompt)
        await waitForAsyncCondition { await client.pendingCount() == 1 }
        XCTAssertEqual(coordinator.snapshot.phase, .processing)
        XCTAssertNil(coordinator.snapshot.retainedResult)

        coordinator.handle(.stop)
        XCTAssertEqual(coordinator.snapshot, .idle)
        XCTAssertFalse(panelController.isVisible)
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))
        XCTAssertFalse(coordinator.hasSession(forPromptID: "summarize"))
        await client.cancelAllPending()
    }

    func testMissingConfigurationIsRestorableAndReopenWhenIdleIsNoOp() async {
        let client = ScriptedProcessingClient()
        var failProvider = true
        let coordinator = AIAssistantCoordinator(
            selectedTextCapturePipeline: capturePipeline,
            providerFactory: {
                if failProvider {
                    return .failure(AIAssistantProviderError(message: "   "))
                }
                return .success(
                    ResolvedAIProvider(
                        title: "AI 服务",
                        client: client,
                        configuration: OpenAICompatibleConfiguration(),
                        apiKey: "test-key"
                    )
                )
            },
            panelController: panelController
        )

        coordinator.reopenSession()
        XCTAssertFalse(panelController.isVisible)
        XCTAssertTrue(panelController.shownSnapshots.isEmpty)

        coordinator.startProcessing(prompt: Self.makePrompt())
        await waitForPhase(coordinator) { $0 == .error(.missingConfiguration) }
        XCTAssertEqual(
            coordinator.snapshot.errorMessage,
            AIAssistantPanelError.missingConfiguration.message()
        )

        failProvider = false
        coordinator.handle(.retry)
        await waitForAsyncCondition { await client.pendingCount() == 1 }

        coordinator.handle(.stop)
        XCTAssertEqual(coordinator.snapshot.phase, .error(.missingConfiguration))
        XCTAssertTrue(panelController.isVisible)
        await client.cancelAllPending()
    }

    func testReopenSessionAndHasSessionIgnoreUnpresentedCapture() async {
        let suspendingCapture = SuspendingCapturePipeline()
        let client = StubProcessingClient(result: .success(Self.makeResult()))
        let coordinator = AIAssistantCoordinator(
            selectedTextCapturePipeline: suspendingCapture,
            providerFactory: {
                .success(
                    ResolvedAIProvider(
                        title: "AI 服务",
                        client: client,
                        configuration: OpenAICompatibleConfiguration(),
                        apiKey: "test-key"
                    )
                )
            },
            panelController: panelController
        )

        coordinator.startProcessing(prompt: Self.makePrompt())
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))
        coordinator.reopenSession()
        XCTAssertFalse(panelController.isVisible)
        XCTAssertTrue(panelController.shownSnapshots.isEmpty)

        await waitForAsyncCondition { suspendingCapture.pendingCount == 1 }
        XCTAssertFalse(coordinator.hasSession(forPromptID: "translate"))
        coordinator.reopenSession()
        XCTAssertFalse(panelController.isVisible)
        XCTAssertTrue(panelController.shownSnapshots.isEmpty)

        suspendingCapture.resumeFirst(with: .init(
            text: "你好世界",
            strategyID: .accessibility,
            isEditable: false,
            sourceApplicationBundleID: nil,
            failureReason: nil
        ))
        await waitForPhase(coordinator) { $0 == .success }

        let summarizePrompt = Self.makePrompt(id: "summarize", name: "总结", template: "请总结：{{text}}")
        coordinator.startProcessing(prompt: summarizePrompt)
        await waitForAsyncCondition { suspendingCapture.pendingCount == 1 }
        XCTAssertFalse(coordinator.hasSession(forPromptID: "summarize"))
        coordinator.reopenSession()
        XCTAssertFalse(panelController.isVisible)
        XCTAssertFalse(panelController.shownSnapshots.contains { $0.phase == .idle })

        suspendingCapture.resumeFirst(with: .init(
            text: "第二段文本",
            strategyID: .accessibility,
            isEditable: false,
            sourceApplicationBundleID: nil,
            failureReason: nil
        ))
        await waitForPhase(coordinator) { $0 == .success }
    }

    // MARK: - Helpers

    private func makeCoordinator(
        client: any AIProcessing,
        clipboardTextProvider: @escaping () -> String? = { nil },
        clipboardChangeCountProvider: @escaping () -> Int = { 10 }
    ) -> AIAssistantCoordinator {
        AIAssistantCoordinator(
            selectedTextCapturePipeline: capturePipeline,
            providerFactory: {
                .success(
                    ResolvedAIProvider(
                        title: "AI 服务",
                        client: client,
                        configuration: OpenAICompatibleConfiguration(),
                        apiKey: "test-key"
                    )
                )
            },
            panelController: panelController,
            clipboardTextProvider: clipboardTextProvider,
            clipboardChangeCountProvider: clipboardChangeCountProvider
        )
    }

    private static func makePrompt(
        id: String = "translate",
        name: String = "翻译",
        template: String = "请翻译：{{text}}"
    ) -> AIAssistantPrompt {
        AIAssistantPrompt(
            id: id,
            name: name,
            template: template,
            systemPrompt: nil,
            isEnabled: true
        )
    }

    private static func makeResult(
        text: String = "处理结果",
        sourceText: String = "你好世界",
        promptName: String = "翻译"
    ) -> AIProcessResult {
        AIProcessResult(
            providerTitle: "AI 服务",
            text: text,
            reasoningText: nil,
            sourceText: sourceText,
            promptName: promptName
        )
    }

    private func waitForPhase(
        _ coordinator: AIAssistantCoordinator,
        _ condition: @escaping (AIAssistantPanelPhase) -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition(coordinator.snapshot.phase) {
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func waitForCondition(
        _ coordinator: AIAssistantCoordinator,
        _ condition: @escaping (AIAssistantPanelSnapshot) -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition(coordinator.snapshot) {
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func waitForAsyncCondition(
        _ condition: @escaping @MainActor () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await condition() {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

@MainActor
private final class SuspendingCapturePipeline: SelectedTextCaptureProviding {
    private var pendingContinuations: [CheckedContinuation<SelectedTextCaptureResult, Never>] = []

    var pendingCount: Int {
        pendingContinuations.count
    }

    func capture(context: SelectedTextCaptureContext) async -> SelectedTextCaptureResult {
        await withCheckedContinuation { continuation in
            pendingContinuations.append(continuation)
        }
    }

    func resumeFirst(with result: SelectedTextCaptureResult) {
        guard !pendingContinuations.isEmpty else { return }
        pendingContinuations.removeFirst().resume(returning: result)
    }
}

private actor ScriptedProcessingClient: AIProcessing {
    private var pendingContinuations: [CheckedContinuation<AIProcessResult, Error>] = []
    private var receivedPromptsStorage: [String] = []
    private var autoResults: [Result<AIProcessResult, Error>]

    init(autoResults: [Result<AIProcessResult, Error>] = []) {
        self.autoResults = autoResults
    }

    var receivedPrompts: [String] {
        receivedPromptsStorage
    }

    func complete(
        prompt: String,
        systemPrompt: String?,
        configuration: OpenAICompatibleConfiguration,
        apiKey: String,
        onPartial: (@Sendable (_ text: String, _ reasoningText: String?) -> Void)?
    ) async throws -> AIProcessResult {
        receivedPromptsStorage.append(prompt)
        if !autoResults.isEmpty {
            return try autoResults.removeFirst().get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            pendingContinuations.append(continuation)
        }
    }

    func pendingCount() -> Int {
        pendingContinuations.count
    }

    func resumeFirst(with result: Result<AIProcessResult, Error>) {
        guard !pendingContinuations.isEmpty else { return }
        let continuation = pendingContinuations.removeFirst()
        continuation.resume(with: result)
    }

    func resumeLast(with result: Result<AIProcessResult, Error>) {
        guard !pendingContinuations.isEmpty else { return }
        let continuation = pendingContinuations.removeLast()
        continuation.resume(with: result)
    }

    func cancelAllPending() {
        let pending = pendingContinuations
        pendingContinuations.removeAll()
        for continuation in pending {
            continuation.resume(throwing: CancellationError())
        }
    }
}

// MARK: - Stubs

@MainActor
private final class RecordingPanelController: AIAssistantPanelControlling {
    var onAction: ((AIAssistantPanelAction) -> Void)?
    private(set) var shownSnapshots: [AIAssistantPanelSnapshot] = []
    private(set) var closedCount = 0
    private(set) var hiddenCount = 0

    var isVisible = false

    func show(snapshot: AIAssistantPanelSnapshot) {
        shownSnapshots.append(snapshot)
        isVisible = true
    }
    func update(snapshot: AIAssistantPanelSnapshot) {}
    func hide() {
        hiddenCount += 1
        isVisible = false
    }
    func close() {
        closedCount += 1
        isVisible = false
    }
}

@MainActor
private final class StubCapturePipeline: SelectedTextCaptureProviding {
    enum Outcome {
        case success(String)
        case missing
        /// Simulates the simulated-copy fallback: text exists but its
        /// pasteboard origin cannot be attributed, so it needs confirmation.
        case unverified(String)
    }

    var outcome: Outcome
    private(set) var captureCount = 0
    private(set) var contexts: [SelectedTextCaptureContext] = []
    var onCapture: (() -> Void)?

    init(result: Outcome) {
        self.outcome = result
    }

    func capture(context: SelectedTextCaptureContext) async -> SelectedTextCaptureResult {
        captureCount += 1
        contexts.append(context)
        onCapture?()
        switch outcome {
        case let .success(text):
            return SelectedTextCaptureResult(
                text: text,
                strategyID: .accessibility,
                isEditable: false,
                sourceApplicationBundleID: nil,
                failureReason: nil
            )
        case let .unverified(text):
            return SelectedTextCaptureResult(
                text: text,
                strategyID: .simulatedCopy,
                isEditable: false,
                sourceApplicationBundleID: nil,
                failureReason: nil
            )
        case .missing:
            return SelectedTextCaptureResult(
                text: nil,
                strategyID: nil,
                isEditable: false,
                sourceApplicationBundleID: nil,
                failureReason: "未找到选中文本"
            )
        }
    }
}

private final class StubProcessingClient: AIProcessing, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    var hangsUntilCancelled = false
    /// Artificial latency before the configured result is returned, used to
    /// observe panel state while a run is still in flight.
    var resultDelay: TimeInterval = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    let result: Result<AIProcessResult, Error>

    init(result: Result<AIProcessResult, Error>) {
        self.result = result
    }

    func complete(
        prompt: String,
        systemPrompt: String?,
        configuration: OpenAICompatibleConfiguration,
        apiKey: String,
        onPartial: (@Sendable (_ text: String, _ reasoningText: String?) -> Void)?
    ) async throws -> AIProcessResult {
        lock.withLock {
            _callCount += 1
        }

        if resultDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(resultDelay * 1_000_000_000))
        }
        if hangsUntilCancelled {
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw CancellationError()
        }
        return try result.get()
    }
}
