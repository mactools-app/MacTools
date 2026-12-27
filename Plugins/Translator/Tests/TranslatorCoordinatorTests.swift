import AppKit
import Foundation
import XCTest
@testable import TranslatorPlugin

@MainActor
final class TranslatorCoordinatorTests: XCTestCase {
    func testFastFailureAndSlowSuccessUpdateIndependentlyInConfiguredOrder() async throws {
        let fast = ControllableTranslationProvider(title: "Fast")
        let slow = ControllableTranslationProvider(title: "Slow")
        let panel = SpyTranslatorPanelController()
        let coordinator = makeCoordinator(
            panel: panel,
            providers: [
                ResolvedTranslationProvider(id: "fast", title: "Fast", provider: fast),
                ResolvedTranslationProvider(id: "slow", title: "Slow", provider: slow),
            ]
        )

        coordinator.startInputTranslation()
        XCTAssertEqual(panel.showCalls.count, 1)
        XCTAssertEqual(panel.showCalls.last?.focusSource, true)

        coordinator.handle(.sourceChanged("  Hello world  "))
        XCTAssertEqual(coordinator.snapshot.sourceRevision, 1)
        coordinator.handle(.submit)

        let fastRequest = await fast.waitForRequest(index: 0)
        let slowRequest = await slow.waitForRequest(index: 0)
        XCTAssertEqual(fastRequest.text, "Hello world")
        XCTAssertEqual(slowRequest.text, "Hello world")
        XCTAssertEqual(coordinator.snapshot.sourceText, "  Hello world  ")
        XCTAssertEqual(coordinator.snapshot.results.map(\.id), ["fast", "slow"])
        XCTAssertEqual(coordinator.snapshot.results.map(\.phase), [.translating, .translating])

        await fast.fail(index: 0, with: OpenAICompatibleClientError.timedOut)
        await waitUntil { coordinator.snapshot.results[0].phase == .error }

        XCTAssertEqual(coordinator.snapshot.results.map(\.id), ["fast", "slow"])
        XCTAssertEqual(coordinator.snapshot.results[0].errorMessage, OpenAICompatibleClientError.timedOut.errorDescription())
        XCTAssertEqual(coordinator.snapshot.results[1].phase, .translating)
        XCTAssertFalse(coordinator.snapshot.canSwap)

        let showCountBeforeReplies = panel.showCalls.count
        await slow.succeed(index: 0, text: "你好，世界")
        await waitUntil { coordinator.snapshot.results[1].phase == .success }

        XCTAssertEqual(coordinator.snapshot.results.map(\.id), ["fast", "slow"])
        XCTAssertEqual(coordinator.snapshot.results[0].phase, .error)
        XCTAssertEqual(coordinator.snapshot.results[1].translation?.text, "你好，世界")
        XCTAssertTrue(coordinator.snapshot.canSwap)
        XCTAssertEqual(panel.showCalls.count, showCountBeforeReplies)
    }

    func testRowRetryCallsOnlyThatEngineWhileSiblingRemainsInFlightAndLands() async {
        let first = ControllableTranslationProvider(title: "First")
        let second = ControllableTranslationProvider(title: "Second")
        let panel = SpyTranslatorPanelController()
        let coordinator = makeCoordinator(
            panel: panel,
            providers: [
                ResolvedTranslationProvider(id: "first", title: "First", provider: first),
                ResolvedTranslationProvider(id: "second", title: "Second", provider: second),
            ]
        )

        coordinator.startInputTranslation()
        coordinator.handle(.sourceChanged("Hello"))
        coordinator.handle(.submit)

        _ = await first.waitForRequest(index: 0)
        _ = await second.waitForRequest(index: 0)

        await first.fail(index: 0, with: OpenAICompatibleClientError.requestFailed)
        await waitUntil { coordinator.snapshot.results[0].phase == .error }
        XCTAssertEqual(coordinator.snapshot.results[1].phase, .translating)

        coordinator.handle(.retryProvider("first"))
        _ = await first.waitForRequest(index: 1)

        let firstCallCount = await first.requestCount
        let secondCallCount = await second.requestCount
        XCTAssertEqual(firstCallCount, 2)
        XCTAssertEqual(secondCallCount, 1)
        XCTAssertEqual(coordinator.snapshot.results.map(\.phase), [.translating, .translating])

        await second.succeed(index: 0, text: "来自第二个引擎")
        await waitUntil { coordinator.snapshot.results[1].phase == .success }
        XCTAssertEqual(coordinator.snapshot.results[1].translation?.text, "来自第二个引擎")
        XCTAssertEqual(coordinator.snapshot.results[0].phase, .translating)

        await first.succeed(index: 1, text: "重试成功")
        await waitUntil { coordinator.snapshot.results[0].phase == .success }
        XCTAssertEqual(coordinator.snapshot.results[0].translation?.text, "重试成功")
        XCTAssertEqual(coordinator.snapshot.results[1].translation?.text, "来自第二个引擎")
    }

    func testLateRepliesAreIgnoredAfterEditNewCaptureEngineChangeAndClose() async {
        // 1. After source edit
        do {
            let provider = ControllableTranslationProvider(title: "OpenAI", ignoresCancellation: true)
            let panel = SpyTranslatorPanelController()
            let coordinator = makeCoordinator(
                panel: panel,
                providers: [ResolvedTranslationProvider(id: "openai", title: "OpenAI", provider: provider)]
            )

            coordinator.startInputTranslation()
            coordinator.handle(.sourceChanged("Hello"))
            coordinator.handle(.submit)
            _ = await provider.waitForRequest(index: 0)

            let showCount = panel.showCalls.count
            coordinator.handle(.sourceChanged("Hello again"))
            XCTAssertEqual(coordinator.snapshot.results[0].phase, .idle)

            await provider.succeedAndWait(index: 0, text: "陈旧结果")
            await drainMainActor()

            XCTAssertEqual(coordinator.snapshot.sourceText, "Hello again")
            XCTAssertEqual(coordinator.snapshot.results[0].phase, .idle)
            XCTAssertNil(coordinator.snapshot.results[0].translation)
            XCTAssertEqual(panel.showCalls.count, showCount)
        }

        // 2. After new capture
        do {
            let provider = ControllableTranslationProvider(title: "OpenAI", ignoresCancellation: true)
            let capture = ControllableSelectedTextCapture()
            let panel = SpyTranslatorPanelController()
            let coordinator = makeCoordinator(
                panel: panel,
                selectedTextCapture: capture,
                providers: [ResolvedTranslationProvider(id: "openai", title: "OpenAI", provider: provider)]
            )

            coordinator.startInputTranslation()
            coordinator.handle(.sourceChanged("First"))
            coordinator.handle(.submit)
            _ = await provider.waitForRequest(index: 0)

            let showCount = panel.showCalls.count
            coordinator.startSelectTranslation()
            await capture.waitForStart()
            XCTAssertFalse(panel.isVisible)

            await provider.succeedAndWait(index: 0, text: "陈旧结果")
            await drainMainActor()

            XCTAssertFalse(panel.isVisible)
            XCTAssertEqual(panel.showCalls.count, showCount)
            capture.finish(with: .missing)
            await waitUntil { panel.isVisible }
            XCTAssertEqual(coordinator.snapshot.sourceText, "")
            XCTAssertNil(coordinator.snapshot.results.first?.translation)
        }

        // 3. After engine change
        do {
            let first = ControllableTranslationProvider(title: "First", ignoresCancellation: true)
            let second = ControllableTranslationProvider(title: "Second", ignoresCancellation: true)
            let selector = FakeEngineSelector(options: [
                .init(id: "first", title: "First", isSelected: true, isConfigured: true),
                .init(id: "second", title: "Second", isSelected: false, isConfigured: true),
            ])
            let panel = SpyTranslatorPanelController()
            let coordinator = makeCoordinator(
                panel: panel,
                engineSelector: selector,
                providerFactory: {
                    selector.options.filter(\.isSelected).map { option in
                        ResolvedTranslationProvider(
                            id: option.id,
                            title: option.title,
                            provider: option.id == "first" ? first : second
                        )
                    }
                }
            )

            coordinator.startInputTranslation()
            coordinator.handle(.sourceChanged("Hello"))
            coordinator.handle(.submit)
            _ = await first.waitForRequest(index: 0)

            let showCount = panel.showCalls.count
            coordinator.handle(.openEngineSelection)
            coordinator.handle(.applyEngineSelection(ids: ["first", "second"], translate: false))

            await first.succeedAndWait(index: 0, text: "陈旧结果")
            await drainMainActor()

            XCTAssertEqual(coordinator.snapshot.results.map(\.phase), [.idle, .idle])
            XCTAssertNil(coordinator.snapshot.results[0].translation)
            XCTAssertEqual(panel.showCalls.count, showCount)
        }

        // 4. After close
        do {
            let provider = ControllableTranslationProvider(title: "OpenAI", ignoresCancellation: true)
            let panel = SpyTranslatorPanelController()
            let coordinator = makeCoordinator(
                panel: panel,
                providers: [ResolvedTranslationProvider(id: "openai", title: "OpenAI", provider: provider)]
            )

            coordinator.startInputTranslation()
            coordinator.handle(.sourceChanged("Hello"))
            coordinator.handle(.submit)
            _ = await provider.waitForRequest(index: 0)

            coordinator.handle(.close)
            XCTAssertFalse(panel.isVisible)
            let showCountAfterClose = panel.showCalls.count
            let updateCountAfterClose = panel.updateSnapshots.count

            await provider.succeedAndWait(index: 0, text: "关闭后的陈旧结果")
            await drainMainActor()

            XCTAssertFalse(panel.isVisible)
            XCTAssertEqual(panel.showCalls.count, showCountAfterClose)
            XCTAssertEqual(panel.updateSnapshots.count, updateCountAfterClose)
        }
    }

    func testExtractionNeverCallsProvidersUntilSubmitAndSendsEditedTextWithoutSecondCapture() async {
        let first = ControllableTranslationProvider(title: "First")
        let second = ControllableTranslationProvider(title: "Second")
        let capturer = StubScreenshotCapturer(results: [.success(image: makeTestImage(), selectedRect: .zero, screenFrame: .zero)])
        let ocr = StubOCRRecognizer(results: [.success(OCRTextRecognitionResult(text: "Original OCR", lines: []))])
        let panel = SpyTranslatorPanelController()
        var factoryCalls = 0
        var secretReads = 0
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            screenshotRegionCapturer: capturer,
            ocrTextRecognizer: ocr,
            languagePreferenceStore: LanguagePreferenceStore(storage: TranslatorInMemoryPluginStorage()),
            providerFactory: {
                factoryCalls += 1
                secretReads += 1
                return [
                    ResolvedTranslationProvider(id: "first", title: "First", provider: first),
                    ResolvedTranslationProvider(id: "second", title: "Second", provider: second),
                ]
            },
            panelController: panel
        )

        coordinator.startExtractText()
        await waitUntil {
            coordinator.snapshot.activity == .ready && coordinator.snapshot.sourceText == "Original OCR"
        }

        XCTAssertEqual(coordinator.snapshot.mode, .extraction)
        XCTAssertEqual(coordinator.snapshot.results, [])
        XCTAssertEqual(factoryCalls, 0)
        XCTAssertEqual(secretReads, 0)
        XCTAssertEqual(capturer.callCount, 1)
        XCTAssertEqual(ocr.callCount, 1)

        let revisionBeforeEdit = coordinator.snapshot.sourceRevision
        coordinator.handle(.sourceChanged("Edited OCR text"))
        XCTAssertEqual(coordinator.snapshot.sourceRevision, revisionBeforeEdit)
        XCTAssertEqual(coordinator.snapshot.mode, .extraction)
        XCTAssertEqual(factoryCalls, 0)
        XCTAssertEqual(secretReads, 0)

        coordinator.handle(.submit)
        let firstRequest = await first.waitForRequest(index: 0)
        let secondRequest = await second.waitForRequest(index: 0)

        XCTAssertEqual(coordinator.snapshot.mode, .translation)
        XCTAssertEqual(factoryCalls, 1)
        XCTAssertEqual(secretReads, 1)
        XCTAssertEqual(capturer.callCount, 1)
        XCTAssertEqual(ocr.callCount, 1)
        XCTAssertEqual(firstRequest.text, "Edited OCR text")
        XCTAssertEqual(secondRequest.text, "Edited OCR text")
    }

    func testEngineSelectionCancelAndApplyKeepOrderKeysAndAvoidSilentTranslation() async {
        let enabled = ControllableTranslationProvider(title: "Enabled")
        let disabled = ControllableTranslationProvider(title: "Disabled")
        let selector = FakeEngineSelector(options: [
            .init(id: "enabled", title: "Enabled", isSelected: true, isConfigured: true),
            .init(id: "disabled", title: "Disabled", isSelected: false, isConfigured: true),
        ])
        let panel = SpyTranslatorPanelController()
        let coordinator = makeCoordinator(
            panel: panel,
            engineSelector: selector,
            providerFactory: {
                selector.options.filter(\.isSelected).map { option in
                    ResolvedTranslationProvider(
                        id: option.id,
                        title: option.title,
                        provider: option.id == "enabled" ? enabled : disabled
                    )
                }
            }
        )

        coordinator.startInputTranslation()
        coordinator.handle(.sourceChanged("Hello"))
        coordinator.handle(.submit)
        _ = await enabled.waitForRequest(index: 0)
        await enabled.succeed(index: 0, text: "你好")
        await waitUntil { coordinator.snapshot.results[0].phase == .success }

        let disabledCallsInitial = await disabled.requestCount
        XCTAssertEqual(disabledCallsInitial, 0)

        // Cancel changes nothing.
        coordinator.handle(.openEngineSelection)
        XCTAssertEqual(coordinator.snapshot.engineOptions?.map(\.id), ["enabled", "disabled"])
        coordinator.handle(.cancelEngineSelection)
        XCTAssertNil(coordinator.snapshot.engineOptions)
        XCTAssertEqual(selector.applyCalls.count, 0)

        // Persistence error keeps checklist open and reports error.
        coordinator.handle(.openEngineSelection)
        selector.nextError = "至少启用一个翻译服务。"
        coordinator.handle(.applyEngineSelection(ids: [], translate: false))
        XCTAssertNotNil(coordinator.snapshot.engineOptions)
        XCTAssertEqual(coordinator.snapshot.engineSelectionError, "至少启用一个翻译服务。")

        // Apply with translate: false keeps existing success and adds new engine as .idle without sending.
        selector.nextError = nil
        coordinator.handle(.applyEngineSelection(ids: ["enabled", "disabled"], translate: false))
        XCTAssertNil(coordinator.snapshot.engineOptions)
        XCTAssertNil(coordinator.snapshot.engineSelectionError)
        XCTAssertEqual(coordinator.snapshot.results.map(\.id), ["enabled", "disabled"])
        XCTAssertEqual(coordinator.snapshot.results[0].phase, .success)
        XCTAssertEqual(coordinator.snapshot.results[0].translation?.text, "你好")
        XCTAssertEqual(coordinator.snapshot.results[1].phase, .idle)
        let disabledCallsAfterApply = await disabled.requestCount
        XCTAssertEqual(disabledCallsAfterApply, 0)

        // Unchanged set with translate: true submits.
        coordinator.handle(.openEngineSelection)
        coordinator.handle(.applyEngineSelection(ids: ["enabled", "disabled"], translate: true))
        _ = await enabled.waitForRequest(index: 1)
        _ = await disabled.waitForRequest(index: 0)
        let disabledCallsAfterExplicitTranslate = await disabled.requestCount
        XCTAssertEqual(disabledCallsAfterExplicitTranslate, 1)
    }

    func testSwapAndTargetChangeSendNothingAndFollowLanguageOverrideRules() async {
        let failed = ControllableTranslationProvider(title: "Failed")
        let succeeded = ControllableTranslationProvider(title: "Succeeded")
        let panel = SpyTranslatorPanelController()
        let storage = TranslatorInMemoryPluginStorage()
        LanguagePreferenceStore(storage: storage).savePair(.init(first: .simplifiedChinese, second: .english))
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            languagePreferenceStore: LanguagePreferenceStore(storage: storage),
            languageDetector: MapLanguageDetector([
                "Hello world": .english,
                "你好世界": .simplifiedChinese,
            ]),
            providerFactory: {
                [
                    ResolvedTranslationProvider(id: "failed", title: "Failed", provider: failed),
                    ResolvedTranslationProvider(id: "succeeded", title: "Succeeded", provider: succeeded),
                ]
            },
            panelController: panel
        )

        coordinator.startInputTranslation()
        coordinator.handle(.sourceChanged("Hello world"))
        coordinator.handle(.submit)
        _ = await failed.waitForRequest(index: 0)
        _ = await succeeded.waitForRequest(index: 0)
        await failed.fail(index: 0, with: OpenAICompatibleClientError.requestFailed)
        await succeeded.succeed(index: 0, text: "你好世界")
        await waitUntil {
            coordinator.snapshot.results[0].phase == .error && coordinator.snapshot.results[1].phase == .success
        }

        let revisionBeforeSwap = coordinator.snapshot.sourceRevision
        coordinator.handle(.swap)
        XCTAssertEqual(coordinator.snapshot.sourceText, "你好世界")
        XCTAssertEqual(coordinator.snapshot.sourceRevision, revisionBeforeSwap + 1)
        XCTAssertEqual(coordinator.snapshot.sourceLanguage, .simplifiedChinese)
        XCTAssertEqual(coordinator.snapshot.targetLanguage, .english)
        XCTAssertEqual(coordinator.snapshot.results.map(\.phase), [.idle, .idle])
        XCTAssertFalse(coordinator.snapshot.canSwap)

        // Target change invalidates output and sends nothing; selecting detected source falls back automatically.
        coordinator.handle(.selectTarget(.japanese))
        XCTAssertEqual(coordinator.snapshot.targetLanguage, .japanese)
        coordinator.handle(.selectTarget(.simplifiedChinese))
        XCTAssertEqual(coordinator.snapshot.targetLanguage, .english)

        let failedCount = await failed.requestCount
        let succeededCount = await succeeded.requestCount
        XCTAssertEqual(failedCount, 1)
        XCTAssertEqual(succeededCount, 1)
    }

    func testEmptySelectionMissingPermissionAndQuietScreenshotCancelWithPinnedRestoration() async {
        let storage = TranslatorInMemoryPluginStorage()
        let panel = SpyTranslatorPanelController()
        var openedAccessibilitySettings = 0
        var openedScreenRecordingSettings = 0

        // 1. Empty selection -> empty focused source, no notice.
        let emptyCapture = ControllableSelectedTextCapture()
        let emptyCoordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: [emptyCapture]),
            languagePreferenceStore: LanguagePreferenceStore(storage: storage),
            providerFactory: { [] },
            panelController: panel
        )
        emptyCoordinator.startSelectTranslation()
        await emptyCapture.waitForStart()
        emptyCapture.finish(with: .missing)
        await waitUntil { panel.isVisible }
        XCTAssertEqual(emptyCoordinator.snapshot.sourceText, "")
        XCTAssertNil(emptyCoordinator.snapshot.notice)
        XCTAssertEqual(panel.showCalls.last?.focusSource, true)

        // 2. Missing accessibility permission -> editable empty focused source + notice with recovery.
        let permissionCapture = ControllableSelectedTextCapture()
        let permissionCoordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: [permissionCapture]),
            languagePreferenceStore: LanguagePreferenceStore(storage: storage),
            providerFactory: { [] },
            panelController: panel,
            onOpenAccessibilitySettings: { openedAccessibilitySettings += 1 }
        )
        permissionCoordinator.startSelectTranslation()
        await permissionCapture.waitForStart()
        permissionCapture.finish(with: SelectedTextCaptureResult(
            text: nil,
            strategyID: .accessibility,
            sourceApplicationBundleID: nil,
            failureReason: TranslatorPanelError.permissionRequired.message()
        ))
        await waitUntil { permissionCoordinator.snapshot.notice?.error == .permissionRequired }
        XCTAssertEqual(permissionCoordinator.snapshot.sourceText, "")
        XCTAssertEqual(permissionCoordinator.snapshot.notice?.recovery, .openAccessibilitySettings)
        XCTAssertEqual(panel.showCalls.last?.focusSource, true)
        permissionCoordinator.handle(.recover(.openAccessibilitySettings))
        XCTAssertEqual(openedAccessibilitySettings, 1)

        // 3. Screenshot cancel when closed stays quiet & closed; when visible & pinned restores content with in-flight rows set to .idle.
        let fast = ControllableTranslationProvider(title: "Fast")
        let slow = ControllableTranslationProvider(title: "Slow")
        let capturer = StubScreenshotCapturer(results: [
            .failure(.cancelled),
            .failure(.cancelled),
            .failure(.screenRecordingPermissionRequired),
            .success(image: makeTestImage(), selectedRect: .zero, screenFrame: .zero),
            .success(image: makeTestImage(), selectedRect: .zero, screenFrame: .zero),
        ])
        let ocr = StubOCRRecognizer(results: [
            .success(OCRTextRecognitionResult(text: "Pinned OCR", lines: [])),
            .success(OCRTextRecognitionResult(text: "Unpinned OCR", lines: [])),
        ])
        let pinPanel = SpyTranslatorPanelController()
        let screenshotCoordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            screenshotRegionCapturer: capturer,
            ocrTextRecognizer: ocr,
            languagePreferenceStore: LanguagePreferenceStore(storage: storage),
            providerFactory: {
                [
                    ResolvedTranslationProvider(id: "fast", title: "Fast", provider: fast),
                    ResolvedTranslationProvider(id: "slow", title: "Slow", provider: slow),
                ]
            },
            panelController: pinPanel,
            onOpenScreenRecordingSettings: { openedScreenRecordingSettings += 1 }
        )

        // Unopened screenshot cancel stays closed with no notice.
        screenshotCoordinator.startScreenshotTranslation()
        await waitUntil { capturer.callCount == 1 }
        await drainMainActor()
        XCTAssertFalse(pinPanel.isVisible)
        XCTAssertNil(screenshotCoordinator.snapshot.notice)

        // Open, pin, run batch (fast succeeds, slow still in flight), then cancel screenshot -> restores pinned panel with slow set to .idle.
        screenshotCoordinator.startInputTranslation()
        screenshotCoordinator.handle(.togglePin)
        XCTAssertTrue(screenshotCoordinator.snapshot.isPinned)
        screenshotCoordinator.handle(.sourceChanged("Pinned source"))
        screenshotCoordinator.handle(.submit)
        _ = await fast.waitForRequest(index: 0)
        _ = await slow.waitForRequest(index: 0)
        await fast.succeed(index: 0, text: "已置顶译文")
        await waitUntil { screenshotCoordinator.snapshot.results[0].phase == .success }
        XCTAssertEqual(screenshotCoordinator.snapshot.results[1].phase, .translating)

        screenshotCoordinator.startScreenshotTranslation()
        await waitUntil { capturer.callCount == 2 }
        await waitUntil { pinPanel.isVisible && screenshotCoordinator.snapshot.sourceText == "Pinned source" }

        XCTAssertTrue(screenshotCoordinator.snapshot.isPinned)
        XCTAssertNil(screenshotCoordinator.snapshot.notice)
        XCTAssertEqual(screenshotCoordinator.snapshot.results[0].phase, .success)
        XCTAssertEqual(screenshotCoordinator.snapshot.results[0].translation?.text, "已置顶译文")
        XCTAssertEqual(screenshotCoordinator.snapshot.results[1].phase, .idle)

        // Screen recording permission failure while pinned surfaces recovery and keeps pinned placement.
        screenshotCoordinator.startScreenshotTranslation()
        await waitUntil { screenshotCoordinator.snapshot.notice?.error == .screenRecordingPermissionRequired }
        XCTAssertEqual(screenshotCoordinator.snapshot.notice?.recovery, .openScreenRecordingSettings)
        XCTAssertEqual(pinPanel.showCalls.last?.placement, .preserveCurrent)
        screenshotCoordinator.handle(.recover(.openScreenRecordingSettings))
        XCTAssertEqual(openedScreenRecordingSettings, 1)

        // Successful screenshot extraction while pinned keeps pinned placement through recognizing and result.
        screenshotCoordinator.startExtractText()
        await waitUntil {
            screenshotCoordinator.snapshot.activity == .ready && screenshotCoordinator.snapshot.sourceText == "Pinned OCR"
        }
        XCTAssertTrue(screenshotCoordinator.snapshot.isPinned)
        XCTAssertEqual(pinPanel.showCalls.last?.placement, .preserveCurrent)

        // Close resets pin; unpinned screenshot capture uses standard placement.
        screenshotCoordinator.handle(.close)
        XCTAssertFalse(screenshotCoordinator.snapshot.isPinned)

        screenshotCoordinator.startExtractText()
        await waitUntil {
            screenshotCoordinator.snapshot.activity == .ready && screenshotCoordinator.snapshot.sourceText == "Unpinned OCR"
        }
        XCTAssertEqual(pinPanel.showCalls.last?.placement, .standard)
    }

    func testNoUsableEngineKeepsSourceAndShowsMissingConfigurationNotice() {
        let panel = SpyTranslatorPanelController()
        let coordinator = makeCoordinator(
            panel: panel,
            providers: [
                ResolvedTranslationProvider(id: "broken", title: "Broken", errorMessage: "请配置 API Key"),
            ]
        )

        coordinator.startInputTranslation()
        coordinator.handle(.sourceChanged("Keep me"))
        coordinator.handle(.submit)

        XCTAssertEqual(coordinator.snapshot.sourceText, "Keep me")
        XCTAssertEqual(coordinator.snapshot.notice?.error, .missingConfiguration)
        XCTAssertEqual(coordinator.snapshot.notice?.recovery, .openPluginSettings)
        XCTAssertEqual(coordinator.snapshot.results.count, 1)
        XCTAssertEqual(coordinator.snapshot.results[0].phase, .error)
        XCTAssertEqual(coordinator.snapshot.results[0].errorMessage, "请配置 API Key")
    }

    func testSelectionReadsPointerAtTriggerTimeTracksSeparateSelectionsRespectsPinAndLeavesInputStandard() async {
        @MainActor
        final class PointerState {
            var location = CGPoint(x: 240, y: 620)
            var reads = 0
        }

        let pointer = PointerState()
        let firstCapture = ControllableSelectedTextCapture()
        let secondCapture = ControllableSelectedTextCapture()
        let thirdCapture = ControllableSelectedTextCapture()
        let switchingCapture = SwitchingSelectedTextCapture(captures: [firstCapture, secondCapture, thirdCapture])
        let panel = SpyTranslatorPanelController()
        let provider = ControllableTranslationProvider(title: "OpenAI")
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: [switchingCapture]),
            languagePreferenceStore: LanguagePreferenceStore(storage: TranslatorInMemoryPluginStorage()),
            providerFactory: { [ResolvedTranslationProvider(id: "openai", title: "OpenAI", provider: provider)] },
            panelController: panel,
            pointerLocationProvider: {
                pointer.reads += 1
                return pointer.location
            }
        )

        // 1. Trigger selection #1 -> pointer is read synchronously before async capture finishes,
        //    even if the mouse moves during capture and even when capture fails with a notice.
        coordinator.startSelectTranslation()
        XCTAssertEqual(pointer.reads, 1)
        await firstCapture.waitForStart()
        pointer.location = CGPoint(x: 980, y: 120)
        firstCapture.finish(with: SelectedTextCaptureResult(
            text: nil,
            strategyID: .accessibility,
            sourceApplicationBundleID: nil,
            failureReason: TranslatorPanelError.permissionRequired.message()
        ))
        await waitUntil { panel.showCalls.count == 1 }
        XCTAssertEqual(panel.showCalls.last?.placement, .nearPointer(CGPoint(x: 240, y: 620)))
        XCTAssertEqual(coordinator.snapshot.notice?.error, .permissionRequired)

        // 2. Trigger selection #2 at the new pointer -> uses its own trigger-time position.
        coordinator.startSelectTranslation()
        XCTAssertEqual(pointer.reads, 2)
        await secondCapture.waitForStart()
        pointer.location = CGPoint(x: 100, y: 100)
        secondCapture.finish(with: SelectedTextCaptureResult(
            text: "Hello",
            strategyID: .accessibility,
            sourceApplicationBundleID: nil,
            failureReason: nil
        ))
        await waitUntil { panel.showCalls.count == 2 }
        XCTAssertEqual(panel.showCalls.last?.placement, .nearPointer(CGPoint(x: 980, y: 120)))

        // Provider reply updates without re-reading pointer or calling show().
        _ = await provider.waitForRequest(index: 0)
        await provider.succeed(index: 0, text: "你好")
        await waitUntil { coordinator.snapshot.results.first?.phase == .success }
        XCTAssertEqual(panel.showCalls.count, 2)
        XCTAssertEqual(pointer.reads, 2)

        // 3. Pin the visible panel, then trigger selection #3 -> preserves current place without reading pointer.
        coordinator.handle(.togglePin)
        XCTAssertTrue(coordinator.snapshot.isPinned)
        coordinator.startSelectTranslation()
        XCTAssertEqual(pointer.reads, 2)
        await thirdCapture.waitForStart()
        thirdCapture.finish(with: SelectedTextCaptureResult(
            text: "World",
            strategyID: .accessibility,
            sourceApplicationBundleID: nil,
            failureReason: nil
        ))
        await waitUntil { panel.showCalls.count == 3 }
        XCTAssertEqual(panel.showCalls.last?.placement, .preserveCurrent)
        XCTAssertTrue(coordinator.snapshot.isPinned)

        // 4. Input translation from an unpinned open selection panel uses standard placement (never near-pointer),
        //    while input translation from a pinned open panel preserves its current place.
        coordinator.handle(.close)
        let fourthCapture = ControllableSelectedTextCapture()
        switchingCapture.append(fourthCapture)
        coordinator.startSelectTranslation()
        await fourthCapture.waitForStart()
        fourthCapture.finish(with: SelectedTextCaptureResult(
            text: "Open selection",
            strategyID: .accessibility,
            sourceApplicationBundleID: nil,
            failureReason: nil
        ))
        await waitUntil { panel.showCalls.count == 4 }
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(coordinator.snapshot.isPinned)

        coordinator.startInputTranslation()
        XCTAssertEqual(panel.showCalls.last?.placement, .standard)
        XCTAssertEqual(pointer.reads, 3)

        coordinator.handle(.togglePin)
        coordinator.startInputTranslation()
        XCTAssertEqual(panel.showCalls.last?.placement, .preserveCurrent)
        XCTAssertEqual(pointer.reads, 3)
    }

    func testTargetChangeAndSettingsSaveDuringRecognitionDoNotDiscardOCR() async {
        // 1. Screenshot translation: target language change + settings save during OCR still finishes and sends once.
        do {
            let provider = ControllableTranslationProvider(title: "OpenAI")
            let ocr = ControllableOCRRecognizer()
            let capturer = StubScreenshotCapturer(results: [
                .success(image: makeTestImage(), selectedRect: .zero, screenFrame: .zero),
            ])
            let panel = SpyTranslatorPanelController()
            let coordinator = TranslatorCoordinator(
                selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
                screenshotRegionCapturer: capturer,
                ocrTextRecognizer: ocr,
                languagePreferenceStore: LanguagePreferenceStore(storage: TranslatorInMemoryPluginStorage()),
                languageDetector: MapLanguageDetector(["Recognized sentence": .english]),
                providerFactory: { [ResolvedTranslationProvider(id: "openai", title: "OpenAI", provider: provider)] },
                panelController: panel
            )

            coordinator.startScreenshotTranslation()
            await ocr.waitForStart()
            XCTAssertEqual(coordinator.snapshot.activity, .recognizing)

            coordinator.handle(.selectTarget(.japanese))
            coordinator.providersDidChange()
            ocr.finish(with: .success(OCRTextRecognitionResult(text: "Recognized sentence", lines: [])))

            let request = await provider.waitForRequest(index: 0)
            XCTAssertEqual(coordinator.snapshot.activity, .ready)
            XCTAssertEqual(coordinator.snapshot.sourceText, "Recognized sentence")
            XCTAssertEqual(request.text, "Recognized sentence")
            XCTAssertEqual(request.languageSelection.target, .japanese)
            let count = await provider.requestCount
            XCTAssertEqual(count, 1)
        }

        // 2. Extraction: settings save during OCR finishes with recognized text and sends nothing.
        do {
            let provider = ControllableTranslationProvider(title: "OpenAI")
            let ocr = ControllableOCRRecognizer()
            let capturer = StubScreenshotCapturer(results: [
                .success(image: makeTestImage(), selectedRect: .zero, screenFrame: .zero),
            ])
            let panel = SpyTranslatorPanelController()
            let coordinator = TranslatorCoordinator(
                selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
                screenshotRegionCapturer: capturer,
                ocrTextRecognizer: ocr,
                languagePreferenceStore: LanguagePreferenceStore(storage: TranslatorInMemoryPluginStorage()),
                providerFactory: { [ResolvedTranslationProvider(id: "openai", title: "OpenAI", provider: provider)] },
                panelController: panel
            )

            coordinator.startExtractText()
            await ocr.waitForStart()
            coordinator.providersDidChange()
            ocr.finish(with: .success(OCRTextRecognitionResult(text: "Extracted only", lines: [])))
            await waitUntil { coordinator.snapshot.activity == .ready && coordinator.snapshot.sourceText == "Extracted only" }
            let count = await provider.requestCount
            XCTAssertEqual(count, 0)
        }
    }

    func testRepeatedScreenshotAndRecaptureDuringRecognitionRestoreSettledPinnedPanel() async {
        let capturer = ControllableScreenshotCapturer()
        let ocr = ControllableOCRRecognizer()
        let panel = SpyTranslatorPanelController()
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            screenshotRegionCapturer: capturer,
            ocrTextRecognizer: ocr,
            languagePreferenceStore: LanguagePreferenceStore(storage: TranslatorInMemoryPluginStorage()),
            providerFactory: { [] },
            panelController: panel
        )

        // Pin a settled panel.
        coordinator.startInputTranslation()
        coordinator.handle(.sourceChanged("Pinned source"))
        coordinator.handle(.togglePin)
        XCTAssertTrue(coordinator.snapshot.isPinned)

        // 1. Trigger screenshot twice while overlay is open, then cancel the second -> restores "Pinned source".
        coordinator.startScreenshotTranslation()
        await capturer.waitForCall(index: 0)
        coordinator.startScreenshotTranslation()
        await capturer.waitForCall(index: 1)
        capturer.finish(index: 1, with: .failure(.cancelled))
        await waitUntil { panel.isVisible && coordinator.snapshot.sourceText == "Pinned source" }
        XCTAssertEqual(coordinator.snapshot.activity, .ready)
        XCTAssertTrue(coordinator.snapshot.isPinned)

        // 2. Start screenshot -> enters .recognizing -> trigger screenshot again during OCR -> cancel -> restores settled .ready panel (not dead spinner).
        coordinator.startScreenshotTranslation()
        await capturer.waitForCall(index: 2)
        capturer.finish(index: 2, with: .success(image: makeTestImage(), selectedRect: .zero, screenFrame: .zero))
        await ocr.waitForStart()
        XCTAssertEqual(coordinator.snapshot.activity, .recognizing)

        coordinator.startScreenshotTranslation()
        await capturer.waitForCall(index: 3)
        capturer.finish(index: 3, with: .failure(.cancelled))
        await waitUntil { panel.isVisible && coordinator.snapshot.activity == .ready }
        XCTAssertEqual(coordinator.snapshot.sourceText, "Pinned source")
        XCTAssertTrue(coordinator.snapshot.isPinned)

        // 3. After closing the panel, a cancelled screenshot leaves no window.
        coordinator.handle(.close)
        XCTAssertFalse(panel.isVisible)
        coordinator.startScreenshotTranslation()
        await capturer.waitForCall(index: 4)
        capturer.finish(index: 4, with: .failure(.cancelled))
        await drainMainActor()
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(coordinator.snapshot.isPinned)
    }

    func testRowTokenIgnoresStaleReplyFromEarlierAttemptOnSameRow() async {
        let first = ControllableTranslationProvider(title: "First", ignoresCancellation: true)
        let second = ControllableTranslationProvider(title: "Second", ignoresCancellation: true)
        let panel = SpyTranslatorPanelController()
        let coordinator = makeCoordinator(
            panel: panel,
            providers: [
                ResolvedTranslationProvider(id: "first", title: "First", provider: first),
                ResolvedTranslationProvider(id: "second", title: "Second", provider: second),
            ]
        )

        coordinator.startInputTranslation()
        coordinator.handle(.sourceChanged("Hello"))
        coordinator.handle(.submit)
        _ = await first.waitForRequest(index: 0)
        _ = await second.waitForRequest(index: 0)

        // Retry row 0 while attempt 0 is still in flight; sibling row 1 stays untouched.
        coordinator.handle(.retryProvider("first"))
        _ = await first.waitForRequest(index: 1)

        await first.succeedAndWait(index: 0, text: "旧尝试结果")
        await drainMainActor()
        XCTAssertEqual(coordinator.snapshot.results[0].phase, .translating)
        XCTAssertNil(coordinator.snapshot.results[0].translation)

        await first.succeed(index: 1, text: "新尝试结果")
        await waitUntil { coordinator.snapshot.results[0].phase == .success }
        XCTAssertEqual(coordinator.snapshot.results[0].translation?.text, "新尝试结果")
        XCTAssertEqual(coordinator.snapshot.results[1].phase, .translating)
    }

    func testPinToggleDuringRecognizingSurvivesOCR() async {
        let capturer = ControllableScreenshotCapturer()
        let ocr = ControllableOCRRecognizer()
        let panel = SpyTranslatorPanelController()
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            screenshotRegionCapturer: capturer,
            ocrTextRecognizer: ocr,
            languagePreferenceStore: LanguagePreferenceStore(storage: TranslatorInMemoryPluginStorage()),
            providerFactory: { [] },
            panelController: panel
        )

        coordinator.startExtractText()
        await capturer.waitForCall(index: 0)
        capturer.finish(index: 0, with: .success(image: makeTestImage(), selectedRect: .zero, screenFrame: .zero))
        await ocr.waitForStart()
        XCTAssertFalse(coordinator.snapshot.isPinned)
        coordinator.handle(.togglePin)
        XCTAssertTrue(coordinator.snapshot.isPinned)

        ocr.finish(with: .success(OCRTextRecognitionResult(text: "Recognized", lines: [])))
        await waitUntil { coordinator.snapshot.activity == .ready && coordinator.snapshot.sourceText == "Recognized" }
        XCTAssertTrue(coordinator.snapshot.isPinned)
    }

    func testTypedPermissionFailureWorksAcrossLocales() async {
        let panel = SpyTranslatorPanelController()
        let captureStub = ControllableSelectedTextCapture()
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: [captureStub]),
            languagePreferenceStore: LanguagePreferenceStore(storage: TranslatorInMemoryPluginStorage()),
            providerFactory: { [] },
            panelController: panel
        )

        coordinator.startSelectTranslation()
        await captureStub.waitForStart()
        captureStub.finish(with: SelectedTextCaptureResult(
            text: nil,
            strategyID: .accessibility,
            sourceApplicationBundleID: nil,
            failureReason: "É necessária permissão de acessibilidade",
            failureKind: .permissionRequired
        ))
        await waitUntil { coordinator.snapshot.notice?.error == .permissionRequired }
        XCTAssertEqual(coordinator.snapshot.notice?.recovery, .openAccessibilitySettings)
    }

    func testSelectingSameTargetAsSourceDoesNotLeakOverride() {
        let storage = TranslatorInMemoryPluginStorage()
        LanguagePreferenceStore(storage: storage).savePair(.init(first: .simplifiedChinese, second: .english))
        let panel = SpyTranslatorPanelController()
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            languagePreferenceStore: LanguagePreferenceStore(storage: storage),
            languageDetector: MapLanguageDetector([
                "Hello": .english,
                "Bonjour": .french,
            ]),
            providerFactory: { [] },
            panelController: panel
        )

        coordinator.startInputTranslation()
        coordinator.handle(.sourceChanged("Hello"))
        XCTAssertEqual(coordinator.snapshot.targetLanguage, .simplifiedChinese)
        coordinator.handle(.selectTarget(.english))
        XCTAssertEqual(coordinator.snapshot.targetLanguage, .simplifiedChinese)
        coordinator.handle(.sourceChanged("Bonjour"))
        XCTAssertEqual(coordinator.snapshot.targetLanguage, .simplifiedChinese)
    }

    func testScreenshotTranslationRecapturePreservesTranslationMode() async {
        let storage = TranslatorInMemoryPluginStorage()
        LanguagePreferenceStore(storage: storage).savePair(.init(first: .simplifiedChinese, second: .english))
        let capturer = StubScreenshotCapturer(results: [
            .failure(.regionTooSmall),
            .success(image: makeTestImage(), selectedRect: .zero, screenFrame: .zero),
        ])
        let ocr = StubOCRRecognizer(results: [
            .success(OCRTextRecognitionResult(text: "Hello", lines: [])),
        ])
        let provider = ControllableTranslationProvider(title: "OpenAI")
        let panel = SpyTranslatorPanelController()
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            screenshotRegionCapturer: capturer,
            ocrTextRecognizer: ocr,
            languagePreferenceStore: LanguagePreferenceStore(storage: storage),
            languageDetector: MapLanguageDetector(["Hello": .english]),
            providerFactory: { [ResolvedTranslationProvider(id: "openai", title: "OpenAI", provider: provider)] },
            panelController: panel
        )

        coordinator.startScreenshotTranslation()
        await waitUntil { coordinator.snapshot.notice?.error == .screenshotRegionTooSmall }
        coordinator.handle(.recover(.recaptureRegion))
        _ = await provider.waitForRequest(index: 0)
        await provider.succeed(index: 0, text: "你好")
        await waitUntil { coordinator.snapshot.results.first?.phase == .success }
        XCTAssertEqual(coordinator.snapshot.mode, .translation)
        XCTAssertEqual(coordinator.snapshot.results.first?.translation?.text, "你好")
    }

    func testExtractionRecapturePreservesExtractionModeWithoutTranslating() async {
        let storage = TranslatorInMemoryPluginStorage()
        LanguagePreferenceStore(storage: storage).savePair(.init(first: .simplifiedChinese, second: .english))
        let capturer = StubScreenshotCapturer(results: [
            .failure(.regionTooSmall),
            .success(image: makeTestImage(), selectedRect: .zero, screenFrame: .zero),
        ])
        let ocr = StubOCRRecognizer(results: [
            .success(OCRTextRecognitionResult(text: "Only OCR", lines: [])),
        ])
        let provider = ControllableTranslationProvider(title: "OpenAI")
        let panel = SpyTranslatorPanelController()
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            screenshotRegionCapturer: capturer,
            ocrTextRecognizer: ocr,
            languagePreferenceStore: LanguagePreferenceStore(storage: storage),
            providerFactory: { [ResolvedTranslationProvider(id: "openai", title: "OpenAI", provider: provider)] },
            panelController: panel
        )

        coordinator.startExtractText()
        await waitUntil { coordinator.snapshot.notice?.error == .screenshotRegionTooSmall }
        coordinator.handle(.recover(.recaptureRegion))
        await waitUntil { coordinator.snapshot.activity == .ready && coordinator.snapshot.sourceText == "Only OCR" }
        XCTAssertEqual(coordinator.snapshot.mode, .extraction)
        let totalCalls = await provider.requestCount
        XCTAssertEqual(totalCalls, 0)
    }

    func testProvidersDidChangeCancelsInFlightPreservesStillEnabledSuccessAndNoOpsWhenClosed() async {
        let storage = TranslatorInMemoryPluginStorage()
        let prefStore = LanguagePreferenceStore(storage: storage)
        prefStore.savePair(.init(first: .simplifiedChinese, second: .english))
        let first = ControllableTranslationProvider(title: "First", ignoresCancellation: true)
        let second = ControllableTranslationProvider(title: "Second", ignoresCancellation: true)
        let selector = FakeEngineSelector(options: [
            .init(id: "first", title: "First", isSelected: true, isConfigured: true),
            .init(id: "second", title: "Second", isSelected: true, isConfigured: true),
        ])
        let panel = SpyTranslatorPanelController()
        let coordinator = TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            languagePreferenceStore: prefStore,
            languageDetector: MapLanguageDetector(["Hello": .english]),
            providerFactory: {
                selector.options.filter(\.isSelected).map {
                    ResolvedTranslationProvider(id: $0.id, title: $0.title, provider: $0.id == "first" ? first : second)
                }
            },
            engineSelector: selector,
            panelController: panel
        )

        // No-op when closed.
        coordinator.providersDidChange()
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.updateSnapshots.isEmpty)

        coordinator.startInputTranslation()
        coordinator.handle(.sourceChanged("Hello"))
        coordinator.handle(.submit)
        _ = await first.waitForRequest(index: 0)
        _ = await second.waitForRequest(index: 0)
        await first.succeed(index: 0, text: "你好")
        await waitUntil { coordinator.snapshot.results[0].phase == .success }
        XCTAssertEqual(coordinator.snapshot.results[1].phase, .translating)

        // Same target language: preserves first's success and resets in-flight second to .idle.
        coordinator.providersDidChange()
        XCTAssertEqual(coordinator.snapshot.results[0].phase, .success)
        XCTAssertEqual(coordinator.snapshot.results[0].translation?.text, "你好")
        XCTAssertEqual(coordinator.snapshot.results[1].phase, .idle)

        // Late reply from cancelled second must be ignored.
        await second.succeedAndWait(index: 0, text: "过期结果")
        await drainMainActor()
        XCTAssertEqual(coordinator.snapshot.results[1].phase, .idle)

        // Preferred target language changed: clears previous success too.
        prefStore.savePair(.init(first: .japanese, second: .english))
        coordinator.providersDidChange()
        XCTAssertEqual(coordinator.snapshot.targetLanguage, .japanese)
        XCTAssertEqual(coordinator.snapshot.results.map(\.phase), [.idle, .idle])
    }

    // MARK: - Helpers

    private func makeCoordinator(
        panel: SpyTranslatorPanelController,
        selectedTextCapture: (any SelectedTextCapturing)? = nil,
        engineSelector: (any TranslatorEngineSelecting)? = nil,
        providers: [ResolvedTranslationProvider]? = nil,
        providerFactory: TranslatorProviderFactory? = nil
    ) -> TranslatorCoordinator {
        let strategies = selectedTextCapture.map { [$0] } ?? []
        return TranslatorCoordinator(
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: strategies),
            languagePreferenceStore: LanguagePreferenceStore(storage: TranslatorInMemoryPluginStorage()),
            providerFactory: providerFactory ?? { providers ?? [] },
            engineSelector: engineSelector,
            panelController: panel
        )
    }

    private func waitUntil(
        maxTicks: Int = 200,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: () -> Bool
    ) async {
        for tick in 0 ..< maxTicks {
            if condition() { return }
            if tick < 20 {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        XCTFail("Condition was not satisfied", file: file, line: line)
    }

    private func drainMainActor() async {
        for _ in 0 ..< 10 {
            await Task.yield()
        }
    }

    private func makeTestImage() -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10))
    }
}

// MARK: - Test Doubles

private actor ControllableTranslationProvider: TranslationProviding {
    struct Request: Sendable {
        let text: String
        let languageSelection: TranslatorLanguageSelection
    }

    let title: String
    let ignoresCancellation: Bool
    private var requests: [Request] = []
    private var requestWaiters: [Int: CheckedContinuation<Request, Never>] = [:]
    private var responseContinuations: [Int: CheckedContinuation<TranslationResult, Error>] = [:]
    private var queuedResponses: [Int: Result<TranslationResult, Error>] = [:]
    private var completedIndices: Set<Int> = []
    private var completionWaiters: [Int: CheckedContinuation<Void, Never>] = [:]

    init(title: String, ignoresCancellation: Bool = false) {
        self.title = title
        self.ignoresCancellation = ignoresCancellation
    }

    var requestCount: Int { requests.count }

    func translate(
        text: String,
        languageSelection: TranslatorLanguageSelection,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> TranslationResult {
        let index = requests.count
        let request = Request(text: text, languageSelection: languageSelection)
        requests.append(request)
        if let waiter = requestWaiters.removeValue(forKey: index) {
            waiter.resume(returning: request)
        }
        defer {
            completedIndices.insert(index)
            if let waiter = completionWaiters.removeValue(forKey: index) {
                waiter.resume()
            }
        }

        if let queued = queuedResponses.removeValue(forKey: index) {
            return try queued.get()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let queued = queuedResponses.removeValue(forKey: index) {
                    continuation.resume(with: queued)
                } else {
                    responseContinuations[index] = continuation
                }
            }
        } onCancel: {
            if !ignoresCancellation {
                Task { await self.cancelRequest(index: index) }
            }
        }
    }

    func waitForRequest(index: Int) async -> Request {
        if index < requests.count {
            return requests[index]
        }
        return await withCheckedContinuation { continuation in
            requestWaiters[index] = continuation
        }
    }

    func waitForCompletion(index: Int) async {
        if completedIndices.contains(index) {
            return
        }
        await withCheckedContinuation { continuation in
            completionWaiters[index] = continuation
        }
    }

    func succeed(index: Int, text: String) {
        resolve(index: index, text: text)
    }

    func succeedAndWait(index: Int, text: String) async {
        resolve(index: index, text: text)
        await waitForCompletion(index: index)
    }

    func fail(index: Int, with error: Error) {
        reject(index: index, error: error)
    }

    private func resolve(index: Int, text: String) {
        let request = index < requests.count ? requests[index] : Request(
            text: "",
            languageSelection: TranslatorLanguageSelection(source: nil, target: .simplifiedChinese)
        )
        let result = TranslationResult(
            providerTitle: title,
            text: text,
            sourceText: request.text,
            languageSelection: request.languageSelection
        )
        if let continuation = responseContinuations.removeValue(forKey: index) {
            continuation.resume(returning: result)
        } else {
            queuedResponses[index] = .success(result)
        }
    }

    private func reject(index: Int, error: Error) {
        if let continuation = responseContinuations.removeValue(forKey: index) {
            continuation.resume(throwing: error)
        } else {
            queuedResponses[index] = .failure(error)
        }
    }

    private func cancelRequest(index: Int) {
        if let continuation = responseContinuations.removeValue(forKey: index) {
            continuation.resume(throwing: CancellationError())
        }
    }
}

@MainActor
private final class ControllableSelectedTextCapture: SelectedTextCapturing {
    let strategyID: SelectedTextCaptureStrategyID = .accessibility
    private var didStart = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var resultContinuation: CheckedContinuation<SelectedTextCaptureResult, Never>?
    private var queuedResult: SelectedTextCaptureResult?

    func capture(context _: SelectedTextCaptureContext) async -> SelectedTextCaptureResult {
        didStart = true
        if let startWaiter {
            self.startWaiter = nil
            startWaiter.resume()
        }
        if let queuedResult {
            self.queuedResult = nil
            return queuedResult
        }
        return await withCheckedContinuation { continuation in
            resultContinuation = continuation
        }
    }

    func waitForStart() async {
        if didStart { return }
        await withCheckedContinuation { continuation in
            startWaiter = continuation
        }
    }

    func finish(with result: SelectedTextCaptureResult) {
        if let resultContinuation {
            self.resultContinuation = nil
            resultContinuation.resume(returning: result)
        } else {
            queuedResult = result
        }
    }
}

@MainActor
private final class StubScreenshotCapturer: ScreenshotRegionCapturing {
    private var results: [ScreenshotCaptureResult]
    private(set) var callCount = 0

    init(results: [ScreenshotCaptureResult]) {
        self.results = results
    }

    func captureRegion() async -> ScreenshotCaptureResult {
        callCount += 1
        return results.isEmpty ? .failure(.screenshotFailed) : results.removeFirst()
    }
}

@MainActor
private final class StubOCRRecognizer: OCRTextRecognizing {
    private var results: [Result<OCRTextRecognitionResult, Error>]
    private(set) var callCount = 0

    init(results: [Result<OCRTextRecognitionResult, Error>]) {
        self.results = results
    }

    func recognizeText(in _: NSImage) async throws -> OCRTextRecognitionResult {
        callCount += 1
        guard !results.isEmpty else {
            throw OCRTextRecognitionError.emptyResult
        }
        return try results.removeFirst().get()
    }
}

@MainActor
private final class FakeEngineSelector: TranslatorEngineSelecting {
    var options: [TranslatorEngineOption]
    var nextError: String?
    private(set) var applyCalls: [Set<String>] = []

    init(options: [TranslatorEngineOption]) {
        self.options = options
    }

    func configuredServiceIDs() -> [String] {
        options.map(\.id)
    }

    func engineOptions() -> [TranslatorEngineOption] {
        options
    }

    func applyEngineSelection(ids: Set<String>) -> String? {
        applyCalls.append(ids)
        if let nextError {
            return nextError
        }
        options = options.map { option in
            var copy = option
            copy.isSelected = ids.contains(option.id)
            return copy
        }
        return nil
    }
}

@MainActor
private final class SwitchingSelectedTextCapture: SelectedTextCapturing {
    let strategyID: SelectedTextCaptureStrategyID = .accessibility
    private var captures: [any SelectedTextCapturing]

    init(captures: [any SelectedTextCapturing]) {
        self.captures = captures
    }

    func append(_ capture: any SelectedTextCapturing) {
        captures.append(capture)
    }

    func capture(context: SelectedTextCaptureContext) async -> SelectedTextCaptureResult {
        guard !captures.isEmpty else { return .missing }
        return await captures.removeFirst().capture(context: context)
    }
}

@MainActor
private final class ControllableScreenshotCapturer: ScreenshotRegionCapturing {
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var continuations: [Int: CheckedContinuation<ScreenshotCaptureResult, Never>] = [:]
    private var queued: [Int: ScreenshotCaptureResult] = [:]
    private var nextIndex = 0

    func captureRegion() async -> ScreenshotCaptureResult {
        let index = nextIndex
        nextIndex += 1
        if let waiter = waiters.removeValue(forKey: index) {
            waiter.resume()
        }
        if let result = queued.removeValue(forKey: index) {
            return result
        }
        return await withCheckedContinuation { continuations[index] = $0 }
    }

    func waitForCall(index: Int) async {
        if nextIndex > index { return }
        await withCheckedContinuation { waiters[index] = $0 }
    }

    func finish(index: Int, with result: ScreenshotCaptureResult) {
        if let continuation = continuations.removeValue(forKey: index) {
            continuation.resume(returning: result)
        } else {
            queued[index] = result
        }
    }
}

@MainActor
private final class ControllableOCRRecognizer: OCRTextRecognizing {
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var resultContinuation: CheckedContinuation<OCRTextRecognitionResult, Error>?
    private var isWaiting = false

    func recognizeText(in _: NSImage) async throws -> OCRTextRecognitionResult {
        isWaiting = true
        if let startWaiter {
            self.startWaiter = nil
            startWaiter.resume()
        }
        return try await withCheckedThrowingContinuation { resultContinuation = $0 }
    }

    func waitForStart() async {
        if isWaiting { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func finish(with result: Result<OCRTextRecognitionResult, Error>) {
        isWaiting = false
        resultContinuation?.resume(with: result)
        resultContinuation = nil
    }
}

@MainActor
private final class SpyTranslatorPanelController: TranslatorPanelControlling {
    var onAction: ((TranslatorPanelAction) -> Void)?
    private(set) var isVisible = false
    private(set) var showCalls: [(snapshot: TranslatorPanelSnapshot, focusSource: Bool, placement: TranslatorPanelPlacement)] = []
    private(set) var updateSnapshots: [TranslatorPanelSnapshot] = []
    private(set) var closeCount = 0

    func show(snapshot: TranslatorPanelSnapshot, focusSource: Bool, placement: TranslatorPanelPlacement) {
        isVisible = true
        showCalls.append((snapshot, focusSource, placement))
    }

    func update(snapshot: TranslatorPanelSnapshot) {
        updateSnapshots.append(snapshot)
    }

    func close() {
        isVisible = false
        closeCount += 1
    }
}

private struct MapLanguageDetector: LanguageDetecting {
    let mapping: [String: TranslatorLanguage]

    init(_ mapping: [String: TranslatorLanguage]) {
        self.mapping = mapping
    }

    func detect(_ text: String) -> TranslatorLanguage? {
        mapping[text.trimmingCharacters(in: .whitespacesAndNewlines)]
    }
}
