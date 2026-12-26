import AppKit
import Foundation
import MacToolsPluginKit
import SwiftUI
import XCTest
@testable import TranslatorPlugin

final class TranslatorPanelPresentationTests: XCTestCase {
    func testSingleEngineResultsAndFooterTransitions() {
        let idle = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .ready,
            sourceText: "Hello",
            sourceRevision: 1,
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            results: [
                TranslatorProviderResult(id: "openai", providerTitle: "OpenAI", phase: .idle, translation: nil, errorMessage: nil),
            ],
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: false
        )
        let idlePresentation = TranslatorPanelPresentation(snapshot: idle)
        XCTAssertEqual(idlePresentation.contentKind, .main)
        XCTAssertEqual(idlePresentation.resultsDisplay, .hidden)
        XCTAssertEqual(idlePresentation.footerLeading, .singleEngine(title: "OpenAI"))
        XCTAssertEqual(idlePresentation.footerTrailing, .translate(isEnabled: true))
        XCTAssertEqual(idlePresentation.disabledTargetLanguage, .english)
        XCTAssertFalse(idlePresentation.canSwap)

        var translating = idle
        translating.results[0].phase = .translating
        let translatingPresentation = TranslatorPanelPresentation(snapshot: translating)
        guard case let .single(translatingRow) = translatingPresentation.resultsDisplay else {
            return XCTFail("Expected single result display while translating")
        }
        XCTAssertTrue(translatingRow.showsProgress)
        XCTAssertEqual(translatingPresentation.footerTrailing, .translate(isEnabled: false))

        var errored = idle
        errored.results[0].phase = .error
        errored.results[0].errorMessage = "Timed out"
        let errorPresentation = TranslatorPanelPresentation(snapshot: errored)
        guard case let .single(errorRow) = errorPresentation.resultsDisplay else {
            return XCTFail("Expected single result display on error")
        }
        XCTAssertTrue(errorRow.showsRetry)
        XCTAssertEqual(errorPresentation.footerTrailing, .translate(isEnabled: true))

        var succeeded = idle
        succeeded.results[0].phase = .success
        succeeded.results[0].translation = TranslationResult(
            providerTitle: "OpenAI",
            text: "你好",
            sourceText: "Hello",
            languageSelection: .init(source: .english, target: .simplifiedChinese)
        )
        let successPresentation = TranslatorPanelPresentation(snapshot: succeeded)
        guard case let .single(successRow) = successPresentation.resultsDisplay else {
            return XCTFail("Expected single result display on success")
        }
        XCTAssertTrue(successRow.canSpeak)
        XCTAssertTrue(successPresentation.canSwap)
        XCTAssertEqual(successPresentation.footerTrailing, .copyTranslation(providerID: "openai"))
    }

    func testMultiEngineComparisonVisibilityRowActionsAndRetranslateAllState() {
        let base = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .ready,
            sourceText: "Hello",
            sourceRevision: 1,
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            results: [
                TranslatorProviderResult(id: "openai", providerTitle: "OpenAI", phase: .idle, translation: nil, errorMessage: nil),
                TranslatorProviderResult(id: "deepseek", providerTitle: "DeepSeek", phase: .idle, translation: nil, errorMessage: nil),
            ],
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: false
        )

        // All rows idle -> no list, primary translate button.
        let allIdle = TranslatorPanelPresentation(snapshot: base)
        XCTAssertEqual(allIdle.resultsDisplay, .hidden)
        XCTAssertEqual(allIdle.footerLeading, .multipleEngines(count: 2))
        XCTAssertEqual(allIdle.footerTrailing, .translate(isEnabled: true))

        // Mixed states: one succeeded, one still idle, one translating, one failed.
        // Configured list includes an earlier disabled service so colorIndex follows configured order.
        var mixed = base
        mixed.configuredServiceIDs = ["disabled-first", "openai", "deepseek", "gemini", "custom"]
        mixed.results = [
            TranslatorProviderResult(
                id: "openai",
                providerTitle: "OpenAI",
                phase: .success,
                translation: TranslationResult(
                    providerTitle: "OpenAI",
                    text: "你好",
                    sourceText: "Hello",
                    languageSelection: .init(source: .english, target: .simplifiedChinese)
                ),
                errorMessage: nil
            ),
            TranslatorProviderResult(id: "deepseek", providerTitle: "DeepSeek", phase: .idle, translation: nil, errorMessage: nil),
            TranslatorProviderResult(id: "gemini", providerTitle: "Gemini", phase: .translating, translation: nil, errorMessage: nil),
            TranslatorProviderResult(id: "custom", providerTitle: "Custom", phase: .error, translation: nil, errorMessage: "Failed"),
        ]
        let mixedPresentation = TranslatorPanelPresentation(snapshot: mixed)
        guard case let .comparison(rows) = mixedPresentation.resultsDisplay else {
            return XCTFail("Expected comparison list")
        }
        XCTAssertEqual(rows.map(\.id), ["openai", "deepseek", "gemini", "custom"])
        XCTAssertEqual(rows.map(\.colorIndex), [1, 2, 3, 4])
        XCTAssertTrue(rows[0].showsCopyButton)
        XCTAssertTrue(rows[0].showsRetryButton)
        XCTAssertTrue(rows[0].canSpeak)
        XCTAssertTrue(rows[1].showsTranslateButton)
        XCTAssertFalse(rows[1].showsRetryButton)
        XCTAssertTrue(rows[2].showsProgress)
        XCTAssertTrue(rows[3].isError)
        XCTAssertTrue(rows[3].showsRetryButton)
        XCTAssertFalse(rows[3].showsCopyButton)
        // Disabled while any row is translating.
        XCTAssertEqual(mixedPresentation.footerTrailing, .retranslateAll(isEnabled: false))

        // Once none are translating, Retranslate All becomes enabled.
        mixed.results[2].phase = .idle
        let settledPresentation = TranslatorPanelPresentation(snapshot: mixed)
        XCTAssertEqual(settledPresentation.footerTrailing, .retranslateAll(isEnabled: true))
    }

    func testExtractionEmptyAndMissingConfigurationStates() {
        let extraction = TranslatorPanelSnapshot(
            mode: .extraction,
            activity: .ready,
            sourceText: "OCR text",
            sourceRevision: 1,
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            results: [],
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: false
        )
        let extractionPresentation = TranslatorPanelPresentation(snapshot: extraction)
        XCTAssertTrue(extractionPresentation.isExtractionMode)
        XCTAssertEqual(extractionPresentation.resultsDisplay, .hidden)
        XCTAssertEqual(extractionPresentation.footerLeading, .localRecognition)
        XCTAssertEqual(extractionPresentation.footerTrailing, .extraction(canTranslate: true, canCopy: true))

        var blankExtraction = extraction
        blankExtraction.sourceText = "   "
        let blankExtractionPresentation = TranslatorPanelPresentation(snapshot: blankExtraction)
        XCTAssertEqual(blankExtractionPresentation.footerTrailing, .extraction(canTranslate: false, canCopy: false))

        let recognizing = TranslatorPanelSnapshot(
            mode: .extraction,
            activity: .recognizing,
            sourceText: "",
            sourceRevision: 1,
            sourceLanguage: nil,
            targetLanguage: .simplifiedChinese,
            results: [],
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: false
        )
        let recognizingPresentation = TranslatorPanelPresentation(snapshot: recognizing)
        XCTAssertEqual(recognizingPresentation.contentKind, .recognizing)
        XCTAssertFalse(recognizingPresentation.isSourceEditable)

        let missingConfig = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .ready,
            sourceText: "Hello",
            sourceRevision: 1,
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            results: [],
            notice: TranslatorPanelNotice(
                error: .missingConfiguration,
                message: "No service",
                recovery: .openPluginSettings
            ),
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: false
        )
        let missingConfigPresentation = TranslatorPanelPresentation(snapshot: missingConfig)
        XCTAssertEqual(missingConfigPresentation.footerLeading, .setupService)
        XCTAssertEqual(missingConfigPresentation.notice?.recoveryButton, .openPluginSettings)
        XCTAssertEqual(missingConfigPresentation.resultsDisplay, .hidden)
    }

    func testEngineChecklistRulesEnforceAtLeastOneAndUnconfiguredGuards() {
        let options = [
            TranslatorEngineOption(id: "openai", title: "OpenAI", isSelected: true, isConfigured: true),
            TranslatorEngineOption(id: "deepseek", title: "DeepSeek", isSelected: false, isConfigured: true),
            TranslatorEngineOption(id: "gemini", title: "Gemini", isSelected: false, isConfigured: false),
            TranslatorEngineOption(id: "legacy", title: "Broken", isSelected: true, isConfigured: false),
        ]

        var state = TranslatorEngineChecklistState(options: options)
        XCTAssertEqual(state.selectedIDs, ["openai", "legacy"])
        XCTAssertTrue(state.showsNeedsSetup(options[2]))
        XCTAssertTrue(state.isDisabled(options[2]))
        XCTAssertFalse(state.showsNeedsSetup(options[3])) // Already selected unconfigured can be unchecked
        XCTAssertFalse(state.isDisabled(options[3]))

        // Toggling unconfigured unselected option is a no-op.
        state.toggle(options[2])
        XCTAssertFalse(state.isChecked("gemini"))

        // Unchecking legacy leaves only openai, which then becomes locked so at least one stays checked.
        state.toggle(options[3])
        XCTAssertEqual(state.selectedIDs, ["openai"])
        XCTAssertTrue(state.isDisabled(options[0]))
        state.toggle(options[0])
        XCTAssertEqual(state.selectedIDs, ["openai"])

        // Adding deepseek unlocks openai.
        state.toggle(options[1])
        XCTAssertEqual(state.selectedIDs, ["openai", "deepseek"])
        XCTAssertFalse(state.isDisabled(options[0]))
        XCTAssertTrue(state.canCompleteAndTranslate(canSubmit: true))
        XCTAssertFalse(state.canCompleteAndTranslate(canSubmit: false))
    }

    func testPanelGeometryPreservesTopEdgeAndDismissalSuspensionRules() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let initialAnchor = TranslatorPanelGeometry.topEdgeAnchor(topLeft: nil, visibleFrame: screen)
        let initial = TranslatorPanelGeometry.frame(for: initialAnchor, size: CGSize(width: 484, height: 220))
        XCTAssertEqual(initial.width, 484)
        XCTAssertEqual(initial.maxX, screen.maxX - 16)
        XCTAssertEqual(initial.maxY, screen.maxY - 16)

        let grownAnchor = TranslatorPanelGeometry.topEdgeAnchor(
            topLeft: CGPoint(x: initial.minX, y: initial.maxY),
            visibleFrame: screen
        )
        let grown = TranslatorPanelGeometry.frame(for: grownAnchor, size: CGSize(width: 484, height: 420))
        XCTAssertEqual(grown.maxY, initial.maxY)
        XCTAssertEqual(grown.minX, initial.minX)
        XCTAssertEqual(grown.height, 420)

        XCTAssertTrue(TranslatorPanelGeometry.shouldSuspendDismissal(for: .openSettings))
        XCTAssertTrue(TranslatorPanelGeometry.shouldSuspendDismissal(for: .recover(.openPluginSettings)))
        XCTAssertTrue(TranslatorPanelGeometry.shouldSuspendDismissal(for: .recover(.openAccessibilitySettings)))
        XCTAssertTrue(TranslatorPanelGeometry.shouldSuspendDismissal(for: .recover(.openScreenRecordingSettings)))
        XCTAssertFalse(TranslatorPanelGeometry.shouldSuspendDismissal(for: .recover(.recaptureRegion)))
        XCTAssertFalse(TranslatorPanelGeometry.shouldSuspendDismissal(for: .togglePin))

        var checklistSnapshot = TranslatorPanelSnapshot.idle
        checklistSnapshot.engineOptions = []
        XCTAssertEqual(TranslatorPanelGeometry.escapeAction(for: checklistSnapshot), .cancelEngineSelection)
        XCTAssertEqual(TranslatorPanelGeometry.escapeAction(for: .idle), .close)
    }

    @MainActor
    func testSourceTextViewEscapeAndCompletionDoNotFireOrRecurseDuringMarkedText() throws {
        let textView = TranslatorSourceNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 80))
        var escapeCount = 0
        textView.onEscape = { escapeCount += 1 }

        textView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: 0, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())

        let plainEscape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        textView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        textView.cancelOperation(nil)
        textView.keyDown(with: plainEscape)
        XCTAssertEqual(escapeCount, 0)

        textView.unmarkText()
        XCTAssertFalse(textView.hasMarkedText())

        // Word completion keys (F5, Option-Escape) and complete(_:) must not close the panel.
        let f5 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .function, timestamp: 0, windowNumber: 0,
            context: nil, characters: String(UnicodeScalar(NSF5FunctionKey)!),
            charactersIgnoringModifiers: String(UnicodeScalar(NSF5FunctionKey)!), isARepeat: false, keyCode: 96
        ))
        let optionEscape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 0, windowNumber: 0,
            context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        textView.keyDown(with: f5)
        textView.keyDown(with: optionEscape)
        textView.doCommand(by: #selector(NSResponder.complete(_:)))
        XCTAssertEqual(escapeCount, 0)

        // Plain Escape closes when not composing.
        textView.keyDown(with: plainEscape)
        XCTAssertEqual(escapeCount, 1)
    }

    func testCommandReturnSubmissionRuleBlocksWhileTranslatingAndAllowsAfterCompletionOrEdit() {
        var snapshot = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .ready,
            sourceText: "Hello",
            sourceRevision: 1,
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            results: [
                TranslatorProviderResult(id: "openai", providerTitle: "OpenAI", phase: .idle, translation: nil, errorMessage: nil),
                TranslatorProviderResult(id: "deepseek", providerTitle: "DeepSeek", phase: .idle, translation: nil, errorMessage: nil),
            ],
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: false
        )

        // Ready with idle rows -> allowed.
        XCTAssertTrue(TranslatorPanelPresentation.canSubmitWithShortcut(snapshot))
        XCTAssertTrue(TranslatorPanelPresentation(snapshot: snapshot).canSubmitWithShortcut)

        // Any row translating -> blocked so Command-Return does not cancel and resend paid requests.
        snapshot.results[0].phase = .translating
        XCTAssertFalse(TranslatorPanelPresentation.canSubmitWithShortcut(snapshot))
        XCTAssertFalse(TranslatorPanelPresentation(snapshot: snapshot).canSubmitWithShortcut)

        // One finished, sibling still translating -> still blocked.
        snapshot.results[0].phase = .success
        snapshot.results[0].translation = TranslationResult(
            providerTitle: "OpenAI",
            text: "你好",
            sourceText: "Hello",
            languageSelection: .init(source: .english, target: .simplifiedChinese)
        )
        snapshot.results[1].phase = .translating
        XCTAssertFalse(TranslatorPanelPresentation.canSubmitWithShortcut(snapshot))

        // Finished results (success + error) -> allowed to translate again.
        snapshot.results[1].phase = .error
        snapshot.results[1].errorMessage = "Timed out"
        XCTAssertTrue(TranslatorPanelPresentation.canSubmitWithShortcut(snapshot))

        // Open checklist -> blocked.
        snapshot.engineOptions = [
            TranslatorEngineOption(id: "openai", title: "OpenAI", isSelected: true, isConfigured: true),
        ]
        XCTAssertFalse(TranslatorPanelPresentation.canSubmitWithShortcut(snapshot))
        snapshot.engineOptions = nil

        // Blank source or non-ready activity -> blocked.
        snapshot.sourceText = "   "
        XCTAssertFalse(TranslatorPanelPresentation.canSubmitWithShortcut(snapshot))
        snapshot.sourceText = "Edited"
        snapshot.activity = .recognizing
        XCTAssertFalse(TranslatorPanelPresentation.canSubmitWithShortcut(snapshot))
    }

    func testPointerPlacementGeometryBelowAboveEdgesNegativeDisplayAndGrowth() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let negativeDisplay = CGRect(x: -1920, y: -300, width: 1920, height: 1080)
        let displays = [
            (frame: primary, visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875)),
            (frame: negativeDisplay, visibleFrame: CGRect(x: -1920, y: -300, width: 1920, height: 1055)),
        ]
        let primaryVisible = displays[0].visibleFrame
        let negativeVisible = displays[1].visibleFrame

        // 1. Below pointer with plenty of room: top edge stays fixed as height grows and caps to roomBelow.
        let belowPointer = CGPoint(x: 720, y: 540)
        let belowAnchor = TranslatorPanelGeometry.pointerAnchor(for: belowPointer, visibleFrame: primaryVisible)
        XCTAssertEqual(belowAnchor.edge, .top)
        XCTAssertEqual(belowAnchor.edgeY, belowPointer.y - TranslatorPanelGeometry.pointerGap)
        XCTAssertEqual(belowAnchor.maxHeight, belowAnchor.edgeY - (primaryVisible.minY + TranslatorPanelGeometry.screenPadding))

        let belowInitial = TranslatorPanelGeometry.frame(for: belowAnchor, size: CGSize(width: 484, height: 220))
        let belowGrown = TranslatorPanelGeometry.frame(for: belowAnchor, size: CGSize(width: 484, height: 420))
        let belowCapped = TranslatorPanelGeometry.frame(for: belowAnchor, size: CGSize(width: 484, height: 900))
        XCTAssertEqual(belowInitial.maxY, belowAnchor.edgeY)
        XCTAssertEqual(belowGrown.maxY, belowAnchor.edgeY)
        XCTAssertLessThan(belowGrown.minY, belowInitial.minY)
        XCTAssertEqual(belowCapped.maxY, belowAnchor.edgeY)
        XCTAssertEqual(belowCapped.height, belowAnchor.maxHeight)

        // 2. Near bottom: flips above pointer, bottom edge stays fixed as height grows upward.
        let lowPointer = CGPoint(x: 720, y: 180)
        let aboveAnchor = TranslatorPanelGeometry.pointerAnchor(for: lowPointer, visibleFrame: primaryVisible)
        XCTAssertEqual(aboveAnchor.edge, .bottom)
        XCTAssertEqual(aboveAnchor.edgeY, lowPointer.y + TranslatorPanelGeometry.pointerGap)
        XCTAssertEqual(aboveAnchor.maxHeight, (primaryVisible.maxY - TranslatorPanelGeometry.screenPadding) - aboveAnchor.edgeY)

        let aboveInitial = TranslatorPanelGeometry.frame(for: aboveAnchor, size: CGSize(width: 484, height: 220))
        let aboveGrown = TranslatorPanelGeometry.frame(for: aboveAnchor, size: CGSize(width: 484, height: 460))
        let aboveCapped = TranslatorPanelGeometry.frame(for: aboveAnchor, size: CGSize(width: 484, height: 900))
        XCTAssertEqual(aboveInitial.minY, aboveAnchor.edgeY)
        XCTAssertEqual(aboveGrown.minY, aboveAnchor.edgeY)
        XCTAssertGreaterThan(aboveGrown.maxY, aboveInitial.maxY)
        XCTAssertEqual(aboveCapped.minY, aboveAnchor.edgeY)
        XCTAssertEqual(aboveCapped.height, aboveAnchor.maxHeight)

        // 3. Left and right edges clamp horizontally inside visibleFrame.
        let leftAnchor = TranslatorPanelGeometry.pointerAnchor(for: CGPoint(x: 20, y: 600), visibleFrame: primaryVisible)
        let leftFrame = TranslatorPanelGeometry.frame(for: leftAnchor, size: CGSize(width: 484, height: 220))
        XCTAssertEqual(leftFrame.minX, primaryVisible.minX + TranslatorPanelGeometry.screenPadding)

        let rightAnchor = TranslatorPanelGeometry.pointerAnchor(for: CGPoint(x: 1430, y: 600), visibleFrame: primaryVisible)
        let rightFrame = TranslatorPanelGeometry.frame(for: rightAnchor, size: CGSize(width: 484, height: 220))
        XCTAssertEqual(rightFrame.maxX, primaryVisible.maxX - TranslatorPanelGeometry.screenPadding)

        // 4. Display with negative origin resolves correctly and clamps within that display.
        let negPointer = CGPoint(x: -1880, y: -150)
        XCTAssertEqual(
            TranslatorPanelGeometry.displayVisibleFrame(containing: negPointer, displays: displays),
            negativeVisible
        )
        let negAnchor = TranslatorPanelGeometry.pointerAnchor(for: negPointer, visibleFrame: negativeVisible)
        XCTAssertEqual(negAnchor.edge, .bottom)
        XCTAssertEqual(negAnchor.edgeY, negPointer.y + TranslatorPanelGeometry.pointerGap)
        let negFrame = TranslatorPanelGeometry.frame(for: negAnchor, size: CGSize(width: 484, height: 240))
        XCTAssertEqual(negFrame.minX, negativeVisible.minX + TranslatorPanelGeometry.screenPadding)
        XCTAssertEqual(negFrame.minY, negPointer.y + TranslatorPanelGeometry.pointerGap)

        // 5. Top-edge anchor (dragged/pinned) bounds maxHeight to room below when >= minimumUsableSideRoom,
        //    and moves up only as far as needed for minimumUsableSideRoom when less room remains below.
        let midTopAnchor = TranslatorPanelGeometry.topEdgeAnchor(topLeft: CGPoint(x: 300, y: 380), visibleFrame: primaryVisible)
        XCTAssertEqual(midTopAnchor.maxHeight, 380 - TranslatorPanelGeometry.screenPadding)
        let midTopLong = TranslatorPanelGeometry.frame(for: midTopAnchor, size: CGSize(width: 484, height: 600))
        XCTAssertEqual(midTopLong.maxY, 380)
        XCTAssertEqual(midTopLong.height, 364)

        let lowTopAnchor = TranslatorPanelGeometry.topEdgeAnchor(topLeft: CGPoint(x: 300, y: 180), visibleFrame: primaryVisible)
        XCTAssertEqual(lowTopAnchor.maxHeight, TranslatorPanelGeometry.minimumUsableSideRoom)
        let lowTopLong = TranslatorPanelGeometry.frame(for: lowTopAnchor, size: CGSize(width: 484, height: 600))
        XCTAssertEqual(lowTopLong.height, TranslatorPanelGeometry.minimumUsableSideRoom)
        XCTAssertEqual(lowTopLong.maxY, TranslatorPanelGeometry.screenPadding + TranslatorPanelGeometry.minimumUsableSideRoom)
    }

    @MainActor
    func testPanelControllerPointerGrowthStaleHeightUserDragAndStandardIsolation() throws {
        let primaryVisible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let secondaryVisible = CGRect(x: -1920, y: -300, width: 1920, height: 1055)
        let displays = [
            (frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visibleFrame: primaryVisible),
            (frame: CGRect(x: -1920, y: -300, width: 1920, height: 1080), visibleFrame: secondaryVisible),
        ]
        let controller = TranslatorPanelController(
            displaysProvider: { displays },
            presentPanel: { _ in }
        )

        // 1. Open standard tall panel, close it -> stale height must not affect next pointer placement.
        controller.show(snapshot: .idle, focusSource: true, placement: .standard)
        controller.fitContentHeight(620)
        let standardInitialFrame = try XCTUnwrap(controller.window?.frame)
        XCTAssertEqual(standardInitialFrame.maxX, primaryVisible.maxX - TranslatorPanelGeometry.screenPadding)
        controller.close()

        // 2. Open above pointer near bottom of secondary (negative-origin) display.
        //    Even with a previous 620pt measured height, the anchor locks bottom edge and caps to roomAbove.
        let lowPointer = CGPoint(x: -960, y: -150)
        controller.show(snapshot: .idle, focusSource: false, placement: .nearPointer(lowPointer))
        let panel = try XCTUnwrap(controller.window)
        let expectedBottom = lowPointer.y + TranslatorPanelGeometry.pointerGap
        XCTAssertEqual(panel.frame.minY, expectedBottom, accuracy: 0.5)
        XCTAssertEqual(
            controller.currentMaxPanelHeight,
            (secondaryVisible.maxY - TranslatorPanelGeometry.screenPadding) - expectedBottom,
            accuracy: 0.5
        )

        // Late resize keeps bottom edge fixed and grows/shrinks upward from the anchor.
        controller.fitContentHeight(410)
        XCTAssertEqual(panel.frame.minY, expectedBottom, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, 410, accuracy: 0.5)

        // Closing without a user drag must NOT overwrite the saved standard position.
        controller.close()
        controller.show(snapshot: .idle, focusSource: true, placement: .standard)
        XCTAssertEqual(panel.frame.maxX, primaryVisible.maxX - TranslatorPanelGeometry.screenPadding, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, primaryVisible.maxY - TranslatorPanelGeometry.screenPadding, accuracy: 0.5)
        controller.close()

        // 3. Open near pointer below, then simulate a user drag -> keeps dragged top-edge on later growth AND saves for standard.
        let upperPointer = CGPoint(x: 600, y: 680)
        controller.show(snapshot: .idle, focusSource: false, placement: .nearPointer(upperPointer))
        XCTAssertEqual(panel.frame.maxY, upperPointer.y - TranslatorPanelGeometry.pointerGap, accuracy: 0.5)

        // Standard placement while an unpinned near-pointer panel is open moves back to usual top-right position.
        controller.show(snapshot: .idle, focusSource: true, placement: .standard)
        XCTAssertEqual(panel.frame.maxX, primaryVisible.maxX - TranslatorPanelGeometry.screenPadding, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, primaryVisible.maxY - TranslatorPanelGeometry.screenPadding, accuracy: 0.5)

        controller.show(snapshot: .idle, focusSource: false, placement: .nearPointer(upperPointer))
        let draggedOrigin = CGPoint(x: 320, y: 160)
        panel.setFrameOrigin(draggedOrigin)
        let draggedTop = panel.frame.maxY
        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: panel))

        // Long content scrolls inside room below draggedTop instead of pushing the panel upward.
        controller.fitContentHeight(600)
        XCTAssertEqual(panel.frame.minX, draggedOrigin.x, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, draggedTop, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, draggedTop - TranslatorPanelGeometry.screenPadding, accuracy: 0.5)

        // User drag is reused by subsequent standard opening.
        controller.close()
        controller.show(snapshot: .idle, focusSource: true, placement: .standard)
        XCTAssertEqual(panel.frame.minX, draggedOrigin.x, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, draggedTop, accuracy: 0.5)

        // 4. Pinned preserveCurrent keeps an un-dragged pointer position across hide/show without overwriting standard.
        controller.close()
        let pinnedPointer = CGPoint(x: 820, y: 640)
        controller.show(snapshot: .idle, focusSource: false, placement: .nearPointer(pinnedPointer))
        let pinnedTopLeft = CGPoint(x: panel.frame.minX, y: panel.frame.maxY)
        controller.close()
        controller.show(snapshot: .idle, focusSource: false, placement: .preserveCurrent)
        XCTAssertEqual(panel.frame.minX, pinnedTopLeft.x, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, pinnedTopLeft.y, accuracy: 0.5)
        controller.close()
        controller.show(snapshot: .idle, focusSource: true, placement: .standard)
        XCTAssertEqual(panel.frame.minX, draggedOrigin.x, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, draggedTop, accuracy: 0.5)
    }

    @MainActor
    func testReopeningSameContentHeightPreservesMeasuredHeightBelowAndAbovePointer() throws {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let controller = TranslatorPanelController(
            displaysProvider: { [(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visibleFrame: visibleFrame)] },
            presentPanel: { _ in }
        )
        defer { controller.close() }

        let snapshot = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .ready,
            sourceText: "",
            sourceRevision: 1,
            sourceLanguage: nil,
            targetLanguage: .simplifiedChinese,
            results: [],
            notice: nil,
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: false
        )

        let belowPlacement = TranslatorPanelPlacement.nearPointer(CGPoint(x: 600, y: 700))
        controller.show(snapshot: snapshot, focusSource: false, placement: belowPlacement)
        let panel = try XCTUnwrap(controller.window)
        panel.contentView?.layoutSubtreeIfNeeded()
        controller.fitContentHeight(170)
        let measuredHeight = panel.frame.height
        XCTAssertNotEqual(measuredHeight, 220, accuracy: 1)
        XCTAssertEqual(panel.frame.maxY, 700 - TranslatorPanelGeometry.pointerGap, accuracy: 0.5)

        // Close and reopen below pointer with the exact same content height.
        controller.close()
        controller.show(snapshot: snapshot, focusSource: false, placement: belowPlacement)
        XCTAssertEqual(panel.frame.height, measuredHeight, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, 700 - TranslatorPanelGeometry.pointerGap, accuracy: 0.5)

        // Re-trigger above pointer while visible with the same content height.
        let abovePlacement = TranslatorPanelPlacement.nearPointer(CGPoint(x: 600, y: 160))
        controller.show(snapshot: snapshot, focusSource: false, placement: abovePlacement)
        XCTAssertEqual(panel.frame.height, measuredHeight, accuracy: 0.5)
        XCTAssertEqual(panel.frame.minY, 160 + TranslatorPanelGeometry.pointerGap, accuracy: 0.5)
    }

    @MainActor
    func testSourceFocusRequestIDResetsOnNonFocusingShowAndCloseAndAdvancesMonotonically() {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let controller = TranslatorPanelController(
            displaysProvider: { [(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visibleFrame: visibleFrame)] },
            presentPanel: { _ in }
        )
        defer { controller.close() }

        controller.show(snapshot: .idle, focusSource: true, placement: .standard)
        let firstID = controller.currentSourceFocusRequestID
        XCTAssertGreaterThan(firstID, 0)

        controller.close()
        XCTAssertEqual(controller.currentSourceFocusRequestID, 0)

        controller.show(snapshot: .idle, focusSource: false, placement: .standard)
        XCTAssertEqual(controller.currentSourceFocusRequestID, 0)

        controller.show(snapshot: .idle, focusSource: true, placement: .standard)
        XCTAssertGreaterThan(controller.currentSourceFocusRequestID, firstID)
    }

    @MainActor
    func testExternalTextReplacementDiscardsIMEMarkedText() {
        var measuredHeight: CGFloat = 24
        var isFocused = false
        let view = TranslatorSourceTextView(
            text: "old",
            sourceRevision: 1,
            placeholder: "",
            accessibilityLabel: "Source",
            isEditable: true,
            minHeight: 24,
            maxHeight: 114,
            focusRequestID: 0,
            measuredHeight: Binding(get: { measuredHeight }, set: { measuredHeight = $0 }),
            isFocused: Binding(get: { isFocused }, set: { isFocused = $0 }),
            onTextChange: { _ in },
            onSubmit: {},
            onEscape: {}
        )
        let coordinator = view.makeCoordinator()
        let textView = TranslatorSourceNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        coordinator.applyInitialText("old", revision: 1, to: textView)

        textView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 3, length: 0))
        XCTAssertTrue(textView.hasMarkedText())

        coordinator.applyExternalTextIfNeeded("", revision: 2, to: textView)
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertEqual(textView.string, "")
    }

    @MainActor
    func testNoticeWithLongTextFitsWithinCompactPanelHeight() throws {
        let longText = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 40)
        let snapshot = TranslatorPanelSnapshot(
            mode: .translation,
            activity: .ready,
            sourceText: longText,
            sourceRevision: 1,
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            results: (0 ..< 3).map {
                TranslatorProviderResult(
                    id: "e\($0)",
                    providerTitle: "Engine \($0)",
                    phase: .error,
                    translation: nil,
                    errorMessage: "请配置 API Key"
                )
            },
            notice: TranslatorPanelNotice(
                error: .missingConfiguration,
                message: TranslatorPanelError.missingConfiguration.message(),
                recovery: .openPluginSettings
            ),
            engineOptions: nil,
            engineSelectionError: nil,
            isPinned: false
        )

        for allowed in [240, 345] as [CGFloat] {
            let model = TranslatorPanelModel()
            model.snapshot = snapshot
            model.maxPanelHeight = allowed
            var measured: CGFloat = 0
            let host = NSHostingView(rootView: TranslatorPanelHostView(
                model: model,
                localization: PluginLocalization(bundle: .main),
                onContentHeightChange: { measured = $0 },
                onCopyFeedback: {},
                onAction: { _ in }
            ))
            host.safeAreaRegions = []
            host.sizingOptions = []
            let window = NSPanel(
                contentRect: CGRect(x: 0, y: 0, width: TranslatorPanelGeometry.panelWidth, height: allowed),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            for _ in 0 ..< 25 {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertGreaterThan(measured, 100)
            XCTAssertLessThanOrEqual(measured, allowed + 1, "allowed=\(allowed)")
        }
    }

    @MainActor
    func testCancelledFocusRequestStopsPendingRetryAndDoesNotStealFocusBeforeSwiftUIDeliversZero() async throws {
        final class ControlledFocusPanel: NSPanel {
            var fakeVisible = false
            var fakeKey = false
            var madeFirstResponder: [NSResponder?] = []

            override var isVisible: Bool { fakeVisible }
            override var isKeyWindow: Bool { fakeKey }

            override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
                madeFirstResponder.append(responder)
                return true
            }
        }

        func findTextView(in view: NSView?) -> TranslatorSourceNSTextView? {
            guard let view else { return nil }
            if let tv = view as? TranslatorSourceNSTextView { return tv }
            for sub in view.subviews {
                if let tv = findTextView(in: sub) { return tv }
            }
            return nil
        }

        // 1. Direct cancel on requestID == 0 stops an in-flight retry started by request 1.
        do {
            let panel = ControlledFocusPanel(
                contentRect: CGRect(x: 0, y: 0, width: 320, height: 120),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isReleasedWhenClosed = false
            let textView = TranslatorSourceNSTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 80))
            panel.contentView?.addSubview(textView)

            let representable = TranslatorSourceTextView(
                text: "",
                sourceRevision: 1,
                placeholder: "",
                accessibilityLabel: "source",
                isEditable: true,
                minHeight: 46,
                maxHeight: 114,
                focusRequestID: 1,
                measuredHeight: .constant(46),
                isFocused: .constant(false),
                onTextChange: { _ in },
                onSubmit: {},
                onEscape: {}
            )
            let coordinator = representable.makeCoordinator()

            panel.fakeVisible = true
            panel.fakeKey = false
            coordinator.requestFocusIfNeeded(textView, requestID: 1)
            await Task.yield() // attempt 0 sees fakeKey == false and enters retry sleep
            XCTAssertTrue(panel.madeFirstResponder.isEmpty)

            // Cancel with request 0, then allow panel to become key (unfocused reopen).
            coordinator.requestFocusIfNeeded(textView, requestID: 0)
            panel.fakeKey = true
            try await Task.sleep(for: .milliseconds(70))
            XCTAssertFalse(
                panel.madeFirstResponder.contains { $0 === textView },
                "Cancelled focus request 1 must not take focus after request 0"
            )

            // A subsequent focused request (request 2) still takes focus normally.
            coordinator.requestFocusIfNeeded(textView, requestID: 2)
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertTrue(panel.madeFirstResponder.contains { $0 === textView })
            coordinator.cancelPendingFocus()
        }

        // 2. Gap between close()/unfocused reopen setting model.sourceFocusRequestID = 0 and SwiftUI delivering 0.
        do {
            let panel = ControlledFocusPanel(
                contentRect: CGRect(x: 0, y: 0, width: TranslatorPanelGeometry.panelWidth, height: 220),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isReleasedWhenClosed = false
            let model = TranslatorPanelModel()
            model.snapshot = .idle
            model.sourceFocusRequestID = 1

            let host = NSHostingView(rootView: TranslatorPanelHostView(
                model: model,
                localization: PluginLocalization(bundle: .main),
                onContentHeightChange: { _ in },
                onCopyFeedback: {},
                onAction: { _ in }
            ))
            host.frame = CGRect(x: 0, y: 0, width: TranslatorPanelGeometry.panelWidth, height: 220)
            panel.contentView = host
            panel.fakeVisible = true
            panel.fakeKey = false
            host.layoutSubtreeIfNeeded()
            let textView = try XCTUnwrap(findTextView(in: host))

            // Let attempt 0 run and enter the retry sleep while fakeKey == false.
            await Task.yield()
            await Task.yield()
            XCTAssertFalse(panel.madeFirstResponder.contains { $0 === textView })

            // Simulate close() + unfocused reopen setting sourceFocusRequestID = 0 BEFORE SwiftUI runs updateNSView.
            model.sourceFocusRequestID = 0
            panel.fakeKey = true
            try await Task.sleep(for: .milliseconds(70))
            XCTAssertFalse(
                panel.madeFirstResponder.contains { $0 === textView },
                "Retry from request 1 must not take focus after model.sourceFocusRequestID became 0 even before SwiftUI delivers 0"
            )
        }
    }
}
