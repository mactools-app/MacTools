import Foundation
import MacToolsPluginKit

struct TranslatorPanelPresentation: Equatable, Sendable {
    enum ContentKind: Equatable, Sendable {
        case main
        case recognizing
        case engineChecklist
    }

    enum ResultsDisplay: Equatable, Sendable {
        case hidden
        case single(SingleResult)
        case comparison([ComparisonRow])
    }

    struct SingleResult: Equatable, Sendable {
        var id: String
        var providerTitle: String
        var phase: TranslatorProviderResultPhase
        var text: String?
        var errorMessage: String?

        var showsProgress: Bool { phase == .translating }
        var showsRetry: Bool { phase == .error }
        var canSpeak: Bool { phase == .success && text?.isEmpty == false }
    }

    struct ComparisonRow: Equatable, Identifiable, Sendable {
        var id: String
        var providerTitle: String
        var colorIndex: Int
        var phase: TranslatorProviderResultPhase
        var text: String?
        var errorMessage: String?

        var showsProgress: Bool { phase == .translating }
        var showsTranslateButton: Bool { phase == .idle }
        var showsRetryButton: Bool { phase == .success || phase == .error }
        var showsCopyButton: Bool { phase == .success && text?.isEmpty == false }
        var canSpeak: Bool { phase == .success && text?.isEmpty == false }
        var isError: Bool { phase == .error }
    }

    enum FooterLeading: Equatable, Sendable {
        case localRecognition
        case setupService
        case singleEngine(title: String)
        case multipleEngines(count: Int)
    }

    enum FooterTrailing: Equatable, Sendable {
        case extraction(canTranslate: Bool, canCopy: Bool)
        case translate(isEnabled: Bool)
        case copyTranslation(providerID: String)
        case retranslateAll(isEnabled: Bool)
    }

    enum RecoveryButtonKind: Equatable, Sendable {
        case openPluginSettings
        case openSystemSettings
        case recaptureRegion
    }

    struct NoticePresentation: Equatable, Sendable {
        var message: String
        var recovery: TranslatorPanelRecovery?
        var recoveryButton: RecoveryButtonKind?
    }

    var contentKind: ContentKind
    var isExtractionMode: Bool
    var sourceLanguage: TranslatorLanguage?
    var targetLanguage: TranslatorLanguage
    var disabledTargetLanguage: TranslatorLanguage?
    var canSwap: Bool
    var isPinned: Bool
    var isSourceEditable: Bool
    var canSubmitWithShortcut: Bool
    var showsSourceCopyButton: Bool
    var canSpeakSource: Bool
    var resultsDisplay: ResultsDisplay
    var notice: NoticePresentation?
    var footerLeading: FooterLeading
    var footerTrailing: FooterTrailing

    init(snapshot: TranslatorPanelSnapshot) {
        if snapshot.engineOptions != nil {
            contentKind = .engineChecklist
        } else if snapshot.activity == .recognizing {
            contentKind = .recognizing
        } else {
            contentKind = .main
        }

        let isExtraction = snapshot.mode == .extraction
        isExtractionMode = isExtraction
        sourceLanguage = snapshot.sourceLanguage
        targetLanguage = snapshot.targetLanguage
        disabledTargetLanguage = snapshot.sourceLanguage
        canSwap = snapshot.canSwap
        isPinned = snapshot.isPinned
        isSourceEditable = snapshot.activity == .ready
        canSubmitWithShortcut = Self.canSubmitWithShortcut(snapshot)

        let trimmedSource = snapshot.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        showsSourceCopyButton = !snapshot.sourceText.isEmpty
        canSpeakSource = !trimmedSource.isEmpty

        if isExtraction || snapshot.results.isEmpty {
            resultsDisplay = .hidden
        } else if snapshot.results.count == 1 {
            let only = snapshot.results[0]
            if only.phase == .idle {
                resultsDisplay = .hidden
            } else {
                resultsDisplay = .single(SingleResult(
                    id: only.id,
                    providerTitle: only.providerTitle,
                    phase: only.phase,
                    text: only.translation?.text,
                    errorMessage: only.errorMessage
                ))
            }
        } else if snapshot.results.allSatisfy({ $0.phase == .idle }) {
            resultsDisplay = .hidden
        } else {
            resultsDisplay = .comparison(snapshot.results.enumerated().map { index, row in
                ComparisonRow(
                    id: row.id,
                    providerTitle: row.providerTitle,
                    colorIndex: Self.dotColorIndex(
                        for: row.id,
                        fallbackIndex: index,
                        configuredServiceIDs: snapshot.configuredServiceIDs
                    ),
                    phase: row.phase,
                    text: row.translation?.text,
                    errorMessage: row.errorMessage
                )
            })
        }

        if let snapshotNotice = snapshot.notice {
            let buttonKind: RecoveryButtonKind?
            switch snapshotNotice.recovery {
            case .openPluginSettings:
                buttonKind = .openPluginSettings
            case .openAccessibilitySettings, .openScreenRecordingSettings:
                buttonKind = .openSystemSettings
            case .recaptureRegion:
                buttonKind = .recaptureRegion
            case nil:
                buttonKind = nil
            }
            notice = NoticePresentation(
                message: snapshotNotice.message,
                recovery: snapshotNotice.recovery,
                recoveryButton: buttonKind
            )
        } else {
            notice = nil
        }

        if isExtraction {
            footerLeading = .localRecognition
            footerTrailing = .extraction(
                canTranslate: snapshot.canSubmit,
                canCopy: !trimmedSource.isEmpty
            )
        } else {
            if snapshot.results.isEmpty {
                footerLeading = .setupService
                footerTrailing = .translate(isEnabled: snapshot.canSubmit)
            } else if snapshot.results.count == 1 {
                let only = snapshot.results[0]
                footerLeading = .singleEngine(title: only.providerTitle)
                if only.phase == .success, only.translation?.text.isEmpty == false {
                    footerTrailing = .copyTranslation(providerID: only.id)
                } else {
                    footerTrailing = .translate(isEnabled: snapshot.canSubmit && !snapshot.isTranslating)
                }
            } else {
                footerLeading = .multipleEngines(count: snapshot.results.count)
                if snapshot.results.allSatisfy({ $0.phase == .idle }) {
                    footerTrailing = .translate(isEnabled: snapshot.canSubmit)
                } else {
                    footerTrailing = .retranslateAll(isEnabled: snapshot.canSubmit && !snapshot.isTranslating)
                }
            }
        }
    }

    static func canSubmitWithShortcut(_ snapshot: TranslatorPanelSnapshot) -> Bool {
        snapshot.engineOptions == nil && snapshot.canSubmit && !snapshot.isTranslating
    }

    static func dotColorIndex(
        for providerID: String,
        fallbackIndex: Int,
        configuredServiceIDs: [String]
    ) -> Int {
        configuredServiceIDs.firstIndex(of: providerID) ?? fallbackIndex
    }
}

struct TranslatorEngineChecklistState: Equatable, Sendable {
    var selectedIDs: Set<String>

    init(options: [TranslatorEngineOption]) {
        selectedIDs = Set(options.filter(\.isSelected).map(\.id))
    }

    func isChecked(_ optionID: String) -> Bool {
        selectedIDs.contains(optionID)
    }

    func showsNeedsSetup(_ option: TranslatorEngineOption) -> Bool {
        !option.isSelected && !option.isConfigured
    }

    func isDisabled(_ option: TranslatorEngineOption) -> Bool {
        if showsNeedsSetup(option) {
            return true
        }
        if selectedIDs.contains(option.id) && selectedIDs.count == 1 {
            return true
        }
        return false
    }

    mutating func toggle(_ option: TranslatorEngineOption) {
        guard !isDisabled(option) else { return }
        if selectedIDs.contains(option.id) {
            selectedIDs.remove(option.id)
        } else {
            selectedIDs.insert(option.id)
        }
    }

    var canComplete: Bool {
        !selectedIDs.isEmpty
    }

    func canCompleteAndTranslate(canSubmit: Bool) -> Bool {
        canComplete && canSubmit
    }
}

enum TranslatorPanelAnchorEdge: Equatable, Sendable {
    case top
    case bottom
}

struct TranslatorPanelAnchor: Equatable, Sendable {
    var x: CGFloat
    var edgeY: CGFloat
    var edge: TranslatorPanelAnchorEdge
    var maxHeight: CGFloat
    var visibleFrame: CGRect
}

enum TranslatorPanelGeometry {
    static let panelWidth: CGFloat = 484
    static let screenPadding: CGFloat = 16
    static let minimumPanelHeight: CGFloat = 140
    static let pointerGap: CGFloat = 20
    static let preferredBelowRoom: CGFloat = 340
    static let minimumUsableSideRoom: CGFloat = 240

    static func displayVisibleFrame(
        containing point: CGPoint,
        displays: [(frame: CGRect, visibleFrame: CGRect)]
    ) -> CGRect? {
        guard !displays.isEmpty else { return nil }
        if let exact = displays.first(where: { $0.frame.contains(point) }) {
            return exact.visibleFrame
        }
        if let inclusive = displays.first(where: {
            point.x >= $0.frame.minX && point.x <= $0.frame.maxX
                && point.y >= $0.frame.minY && point.y <= $0.frame.maxY
        }) {
            return inclusive.visibleFrame
        }
        return displays.min { lhs, rhs in
            squaredDistance(from: point, to: lhs.frame) < squaredDistance(from: point, to: rhs.frame)
        }?.visibleFrame
    }

    static func pointerAnchor(
        for pointer: CGPoint,
        width: CGFloat = panelWidth,
        visibleFrame: CGRect
    ) -> TranslatorPanelAnchor {
        let clampedWidth = min(width, max(320, visibleFrame.width - screenPadding * 2))
        let minX = visibleFrame.minX + screenPadding
        let maxX = visibleFrame.maxX - clampedWidth - screenPadding
        let rawX = pointer.x - clampedWidth / 2
        let x = maxX >= minX ? min(max(rawX, minX), maxX) : visibleFrame.midX - clampedWidth / 2

        let bottomLimit = visibleFrame.minY + screenPadding
        let topLimit = visibleFrame.maxY - screenPadding
        let fullUsableHeight = max(minimumPanelHeight, topLimit - bottomLimit)

        let belowEdgeTop = min(pointer.y - pointerGap, topLimit)
        let roomBelow = max(0, belowEdgeTop - bottomLimit)

        let aboveEdgeBottom = max(pointer.y + pointerGap, bottomLimit)
        let roomAbove = max(0, topLimit - aboveEdgeBottom)

        let edge: TranslatorPanelAnchorEdge
        let edgeY: CGFloat
        let chosenSideRoom: CGFloat
        if roomBelow >= preferredBelowRoom || roomBelow >= roomAbove {
            edge = .top
            edgeY = belowEdgeTop
            chosenSideRoom = roomBelow
        } else {
            edge = .bottom
            edgeY = aboveEdgeBottom
            chosenSideRoom = roomAbove
        }

        let maxHeight = chosenSideRoom >= minimumUsableSideRoom ? chosenSideRoom : fullUsableHeight

        return TranslatorPanelAnchor(
            x: x,
            edgeY: edgeY,
            edge: edge,
            maxHeight: maxHeight,
            visibleFrame: visibleFrame
        )
    }

    static func topEdgeAnchor(
        topLeft: CGPoint?,
        width: CGFloat = panelWidth,
        visibleFrame: CGRect
    ) -> TranslatorPanelAnchor {
        let clampedWidth = min(width, max(320, visibleFrame.width - screenPadding * 2))
        let bottomLimit = visibleFrame.minY + screenPadding
        let topLimit = visibleFrame.maxY - screenPadding
        let fullUsableHeight = max(minimumPanelHeight, topLimit - bottomLimit)
        let minX = visibleFrame.minX + screenPadding
        let maxX = visibleFrame.maxX - clampedWidth - screenPadding

        let rawX = topLeft?.x ?? maxX
        let x = maxX >= minX ? min(max(rawX, minX), maxX) : visibleFrame.midX - clampedWidth / 2
        let edgeY = min(topLeft?.y ?? topLimit, topLimit)
        let roomBelow = max(0, edgeY - bottomLimit)
        let maxHeight = roomBelow >= minimumUsableSideRoom
            ? roomBelow
            : min(minimumUsableSideRoom, fullUsableHeight)

        return TranslatorPanelAnchor(
            x: x,
            edgeY: edgeY,
            edge: .top,
            maxHeight: maxHeight,
            visibleFrame: visibleFrame
        )
    }

    /// Allocates vertical space between the scrollable source editor and scrollable results area
    /// within the remaining text budget after fixed chrome (header, footer, notice, padding, dividers).
    static func allocateTextHeights(
        available: CGFloat,
        desiredSource: CGFloat,
        desiredResults: CGFloat,
        sourceMaxShare: CGFloat = 0.42,
        minimumSource: CGFloat = 24
    ) -> (source: CGFloat, results: CGFloat) {
        let budget = max(0, floor(available))
        guard desiredSource + desiredResults > budget else {
            return (desiredSource, desiredResults)
        }
        let fairSource = min(desiredSource, max(minimumSource, floor(budget * sourceMaxShare)))
        let resultsTarget = min(desiredResults, max(0, budget - fairSource))
        let sourceFinal = min(desiredSource, max(0, budget - resultsTarget))
        let resultsFinal = min(desiredResults, max(0, budget - sourceFinal))
        return (sourceFinal, resultsFinal)
    }

    static func frame(
        for anchor: TranslatorPanelAnchor,
        size: CGSize
    ) -> CGRect {
        let visibleFrame = anchor.visibleFrame
        let clampedWidth = min(size.width, max(320, visibleFrame.width - screenPadding * 2))
        let screenMaxHeight = max(minimumPanelHeight, visibleFrame.height - screenPadding * 2)
        let effectiveMaxHeight = min(max(anchor.maxHeight, minimumPanelHeight), screenMaxHeight)
        let clampedHeight = min(max(size.height, minimumPanelHeight), effectiveMaxHeight)

        let rawY: CGFloat
        switch anchor.edge {
        case .top:
            rawY = anchor.edgeY - clampedHeight
        case .bottom:
            rawY = anchor.edgeY
        }

        return clamp(
            origin: CGPoint(x: anchor.x, y: rawY),
            size: CGSize(width: clampedWidth, height: clampedHeight),
            within: visibleFrame
        )
    }

    static func clamp(origin: CGPoint, size: CGSize, within visibleFrame: CGRect) -> CGRect {
        guard !visibleFrame.isEmpty else {
            return CGRect(origin: origin, size: size)
        }

        let minX = visibleFrame.minX + screenPadding
        let maxX = visibleFrame.maxX - size.width - screenPadding
        let minY = visibleFrame.minY + screenPadding
        let maxY = visibleFrame.maxY - size.height - screenPadding

        let x = maxX >= minX ? min(max(origin.x, minX), maxX) : visibleFrame.midX - size.width / 2
        let y = maxY >= minY ? min(max(origin.y, minY), maxY) : visibleFrame.midY - size.height / 2
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }

    static func shouldSuspendDismissal(for action: TranslatorPanelAction) -> Bool {
        switch action {
        case .openSettings,
             .recover(.openPluginSettings),
             .recover(.openAccessibilitySettings),
             .recover(.openScreenRecordingSettings):
            return true
        default:
            return false
        }
    }

    static func escapeAction(for snapshot: TranslatorPanelSnapshot) -> TranslatorPanelAction {
        snapshot.engineOptions != nil ? .cancelEngineSelection : .close
    }
}
