import AppKit
import MacToolsPluginKit
import SwiftUI

@MainActor
final class TranslatorPanelModel: ObservableObject {
    @Published var snapshot: TranslatorPanelSnapshot = .idle
    @Published var sourceFocusRequestID: UInt = 0
    @Published var maxPanelHeight: CGFloat = 720
}

/// Keeps the SwiftUI view tree alive and lets SwiftUI diff updates when `model.snapshot` changes.
struct TranslatorPanelHostView: View {
    @ObservedObject private var runtimeLocale = PluginRuntimeLocalization.source
    @ObservedObject var model: TranslatorPanelModel
    let localization: PluginLocalization
    let onContentHeightChange: (CGFloat) -> Void
    let onCopyFeedback: () -> Void
    let onAction: (TranslatorPanelAction) -> Void

    var body: some View {
        let _ = runtimeLocale.revision
        let locale = runtimeLocale.locale
        TranslatorPanelView(
            snapshot: model.snapshot,
            sourceFocusRequestID: model.sourceFocusRequestID,
            currentFocusRequestID: { [model] in model.sourceFocusRequestID },
            maxPanelHeight: model.maxPanelHeight,
            localization: localization,
            onCopyFeedback: onCopyFeedback,
            onAction: onAction
        )
        .environment(\.locale, locale)
        .environment(\.layoutDirection, locale.language.characterDirection == .rightToLeft ? .rightToLeft : .leftToRight)
        .frame(width: TranslatorPanelGeometry.panelWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background { PluginPaletteSurface(reducesTransparency: false) }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            onContentHeightChange(height)
        }
    }
}

struct TranslatorPanelView: View {
    private enum CopyTarget: Equatable {
        case source
        case singleResult
        case provider(String)
        case extractionFooter
    }

    private enum SpeakFocusTarget: Hashable {
        case source
        case singleResult
        case provider(String)
    }

    private enum Layout {
        static let outerGutter: CGFloat = PluginPaletteMetrics.contentSpacing
        static let groupCornerRadius: CGFloat = PluginSettingsTheme.Radius.hostCard
        static let groupInnerPadding: CGFloat = 12
        static let groupInnerTrailingForControls: CGFloat = 8
        static let sourceVerticalPadding: CGFloat = 12
        static let focusOutlineInset: CGFloat = 4
        static let focusOutlineCornerRadius: CGFloat = 8
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var focusedSpeakTarget: SpeakFocusTarget?

    let snapshot: TranslatorPanelSnapshot
    let presentation: TranslatorPanelPresentation
    let sourceFocusRequestID: UInt
    let currentFocusRequestID: (() -> UInt)?
    let maxPanelHeight: CGFloat
    let localization: PluginLocalization
    let onCopyFeedback: () -> Void
    let onAction: (TranslatorPanelAction) -> Void

    init(
        snapshot: TranslatorPanelSnapshot,
        sourceFocusRequestID: UInt,
        currentFocusRequestID: (() -> UInt)? = nil,
        maxPanelHeight: CGFloat,
        localization: PluginLocalization,
        onCopyFeedback: @escaping () -> Void,
        onAction: @escaping (TranslatorPanelAction) -> Void
    ) {
        self.snapshot = snapshot
        self.presentation = TranslatorPanelPresentation(snapshot: snapshot)
        self.sourceFocusRequestID = sourceFocusRequestID
        self.currentFocusRequestID = currentFocusRequestID
        self.maxPanelHeight = maxPanelHeight
        self.localization = localization
        self.onCopyFeedback = onCopyFeedback
        self.onAction = onAction
    }

    @State private var sourceHeight: CGFloat = 24
    @State private var headerHeight: CGFloat = 44
    @State private var footerHeight: CGFloat = 46
    @State private var noticeHeight: CGFloat = 44
    @State private var singleNonTextResultHeight: CGFloat = 46
    @State private var checklistHeaderHeight: CGFloat = 44
    @State private var checklistExplanationHeight: CGFloat = 56
    @State private var checklistFooterHeight: CGFloat = 46
    @State private var isSourceFocused = false
    @State private var isSourceHovered = false
    @State private var isSingleOutputHovered = false
    @State private var hoveredRowID: String?
    @State private var singleOutputContentHeight: CGFloat = 0
    @State private var comparisonContentHeight: CGFloat = 0
    @State private var checklistContentHeight: CGFloat = 0
    @State private var checklistDraft = TranslatorEngineChecklistState(options: [])
    @State private var activeCopyFeedback: CopyTarget?
    @State private var copyFeedbackTask: Task<Void, Never>?

    private func text(_ key: String, _ defaultValue: String) -> String {
        localization.string(key, defaultValue: defaultValue)
    }

    var body: some View {
        Group {
            switch presentation.contentKind {
            case .engineChecklist:
                engineChecklistContent
            case .recognizing:
                recognizingContent
            case .main:
                mainContent
            }
        }
        .onChange(of: snapshot.engineOptions) { _, options in
            if let options {
                checklistDraft = TranslatorEngineChecklistState(options: options)
            }
        }
        .onAppear {
            if let options = snapshot.engineOptions {
                checklistDraft = TranslatorEngineChecklistState(options: options)
            }
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    // MARK: - Main Panel

    private var mainContent: some View {
        let layoutHeights = allocatedMainHeights()

        return VStack(spacing: 0) {
            headerBar

            insetContentGroup {
                sourceSection(allocatedHeight: layoutHeights.source)
                if let notice = presentation.notice {
                    insetGroupDivider
                    noticeBar(notice)
                }
                switch presentation.resultsDisplay {
                case .hidden:
                    EmptyView()
                case let .single(result):
                    insetGroupDivider
                    singleResultSection(result, allocatedHeight: layoutHeights.results)
                case let .comparison(rows):
                    insetGroupDivider
                    comparisonListSection(rows, allocatedHeight: layoutHeights.results)
                }
            }

            footerBar
        }
    }

    private func allocatedMainHeights() -> (source: CGFloat, results: CGFloat) {
        let isEmptySource = snapshot.sourceText.isEmpty
        let hasTrailingControls = presentation.showsSourceCopyButton || presentation.canSpeakSource
        let minimumSource: CGFloat = hasTrailingControls ? 26 : 24
        let minEditorHeight: CGFloat = presentation.isExtractionMode
            ? (isEmptySource ? 76 : 26)
            : (isEmptySource ? 46 : minimumSource)
        let naturalMaxEditorHeight: CGFloat = presentation.isExtractionMode ? 272 : 114
        let desiredSource = min(max(sourceHeight, minEditorHeight), naturalMaxEditorHeight)

        let hasNotice = presentation.notice != nil
        let hasResults: Bool
        let hasNonTextSingleResult: Bool
        let desiredResults: CGFloat
        switch presentation.resultsDisplay {
        case .hidden:
            hasResults = false
            hasNonTextSingleResult = false
            desiredResults = 0
        case let .single(result):
            hasResults = true
            if (result.showsProgress && result.text?.isEmpty != false) || result.showsRetry {
                hasNonTextSingleResult = true
                desiredResults = 0
            } else if result.text?.isEmpty == false {
                hasNonTextSingleResult = false
                desiredResults = min(max(singleOutputContentHeight, 24), 280)
            } else {
                hasNonTextSingleResult = false
                desiredResults = 0
            }
        case .comparison:
            hasResults = true
            hasNonTextSingleResult = false
            desiredResults = min(max(comparisonContentHeight, 48), 340)
        }

        let dividerCount = (hasNotice ? 1 : 0) + (hasResults ? 1 : 0)
        let fixedChrome = headerHeight
            + footerHeight
            + (hasNotice ? noticeHeight : 0)
            + (hasNonTextSingleResult ? singleNonTextResultHeight : 0)
            + Layout.sourceVerticalPadding * 2
            + CGFloat(dividerCount) * dividerHeight
            + 2
        let available = max(0, floor(maxPanelHeight - fixedChrome))

        return TranslatorPanelGeometry.allocateTextHeights(
            available: available,
            desiredSource: desiredSource,
            desiredResults: desiredResults,
            minimumSource: minimumSource
        )
    }

    // MARK: - Recognizing State

    private var recognizingContent: some View {
        VStack(spacing: 0) {
            headerBar

            insetContentGroup {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(text("panel.sourcePlaceholder.ocr", "正在识别文字..."))
                        .font(PluginTypography.detail.font)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 84)
                .padding(.horizontal, Layout.groupInnerPadding)
            }
            .padding(.bottom, Layout.outerGutter)
        }
    }

    // MARK: - Inset Content Group

    private func insetContentGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Layout.groupCornerRadius, style: .continuous)
        return VStack(spacing: 0) {
            content()
        }
        .background(insetGroupFill, in: shape)
        .clipShape(shape)
        .overlay {
            shape
                .strokeBorder(insetGroupBorderColor, lineWidth: contrast == .increased ? 1 : 0.75)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, Layout.outerGutter)
    }

    private var insetGroupFill: Color {
        if colorScheme == .dark {
            if reduceTransparency {
                return Color.white.opacity(contrast == .increased ? 0.12 : 0.08)
            }
            return Color.white.opacity(contrast == .increased ? 0.10 : 0.06)
        } else {
            if reduceTransparency {
                return Color(nsColor: .textBackgroundColor)
            }
            return Color(nsColor: .textBackgroundColor).opacity(contrast == .increased ? 0.86 : 0.68)
        }
    }

    private var insetGroupBorderColor: Color {
        if contrast == .increased {
            return Color.primary.opacity(0.55)
        }
        return Color(nsColor: .separatorColor).opacity(colorScheme == .dark ? 0.75 : 0.85)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            if presentation.isExtractionMode {
                Label(text("shortcut.extractText.title", "提取文字"), systemImage: "text.viewfinder")
                    .font(PluginTypography.sectionTitle.font)
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            } else {
                languageControls
            }

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                let pinLabel = presentation.isPinned
                    ? text("panel.header.unpinHelp", "取消置顶")
                    : text("panel.header.pinHelp", "置顶")
                Button {
                    onAction(.togglePin)
                } label: {
                    Image(systemName: presentation.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(presentation.isPinned ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 28, height: 28)))
                .help(pinLabel)
                .accessibilityLabel(pinLabel)

                let settingsLabel = text("panel.settingsHelp", "设置")
                Button {
                    onAction(.openSettings)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 28, height: 28)))
                .help(settingsLabel)
                .accessibilityLabel(settingsLabel)

                let closeLabel = text("panel.closeHelp", "关闭")
                Button {
                    onAction(.close)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 28, height: 28)))
                .help(closeLabel)
                .accessibilityLabel(closeLabel)
            }
            .fixedSize()
        }
        .padding(.leading, Layout.outerGutter + Layout.groupInnerPadding)
        .padding(.trailing, 10)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .frame(minHeight: 44)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            if height > 0 { headerHeight = height }
        }
    }

    private var languageControls: some View {
        let sourceTitle = presentation.sourceLanguage?.displayName(localization: localization)
            ?? text("language.automatic", "自动检测")
        let targetTitle = presentation.targetLanguage.displayName(localization: localization)
        let swapHelp = text("panel.header.swapHelp", "交换原文和译文")
        let targetHelp = text("panel.header.targetLanguageHelp", "选择目标语言")

        return HStack(spacing: 6) {
            Text(sourceTitle)
                .font(PluginTypography.body.font.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(sourceTitle)

            Button {
                onAction(.swap)
            } label: {
                Image(systemName: presentation.canSwap ? "arrow.left.arrow.right" : "arrow.forward")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(presentation.canSwap ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 28, height: 28)))
            .disabled(!presentation.canSwap)
            .help(swapHelp)
            .accessibilityLabel(swapHelp)

            Menu {
                ForEach(TranslatorLanguage.allCases) { language in
                    Button {
                        onAction(.selectTarget(language))
                    } label: {
                        HStack {
                            Text(language.displayName(localization: localization))
                            if language == presentation.targetLanguage {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .disabled(language == presentation.disabledTargetLanguage)
                }
            } label: {
                (
                    Text(targetTitle)
                        .font(PluginTypography.body.font.weight(.medium))
                        .foregroundStyle(.primary)
                    + Text(" ")
                    + Text(Image(systemName: "chevron.down"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                )
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .help(targetHelp)
            .accessibilityLabel("\(targetHelp): \(targetTitle)")
        }
    }

    // MARK: - Source Section

    private func sourceSection(allocatedHeight: CGFloat) -> some View {
        let isEmptySource = snapshot.sourceText.isEmpty
        let hasTrailingControls = presentation.showsSourceCopyButton || presentation.canSpeakSource
        let minimumSource: CGFloat = hasTrailingControls ? 26 : 24
        let minEditorHeight: CGFloat = presentation.isExtractionMode
            ? (isEmptySource ? 76 : 26)
            : (isEmptySource ? 46 : minimumSource)
        let naturalMaxEditorHeight: CGFloat = presentation.isExtractionMode ? 272 : 114
        let effectiveHeight = max(allocatedHeight, minimumSource)
        let showsSpeak = presentation.canSpeakSource
            && (isSourceHovered || isSourceFocused || focusedSpeakTarget == .source)

        return HStack(alignment: .top, spacing: 6) {
            TranslatorSourceTextView(
                text: snapshot.sourceText,
                sourceRevision: snapshot.sourceRevision,
                placeholder: text("panel.source.placeholder", "输入或粘贴文字…"),
                accessibilityLabel: presentation.isExtractionMode
                    ? text("panel.source.ocrAccessibilityLabel", "识别文字")
                    : text("panel.source.accessibilityLabel", "原文"),
                isEditable: presentation.isSourceEditable,
                minHeight: minEditorHeight,
                maxHeight: naturalMaxEditorHeight,
                focusRequestID: sourceFocusRequestID,
                currentFocusRequestID: currentFocusRequestID,
                measuredHeight: $sourceHeight,
                isFocused: $isSourceFocused,
                onTextChange: { onAction(.sourceChanged($0)) },
                onSubmit: {
                    if TranslatorPanelPresentation.canSubmitWithShortcut(snapshot) {
                        onAction(.submit)
                    }
                },
                onEscape: {
                    onAction(TranslatorPanelGeometry.escapeAction(for: snapshot))
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: effectiveHeight)

            if hasTrailingControls {
                HStack(spacing: 2) {
                    if presentation.canSpeakSource {
                        let speakHelp = text("panel.source.speakHelp", "朗读原文")
                        Button {
                            onAction(.speakSource)
                        } label: {
                            Image(systemName: "speaker.wave.2")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 26, height: 26)))
                        .focused($focusedSpeakTarget, equals: .source)
                        .opacity(showsSpeak ? 1 : 0)
                        .allowsHitTesting(showsSpeak)
                        .help(speakHelp)
                        .accessibilityLabel(speakHelp)
                    }

                    if presentation.showsSourceCopyButton {
                        let copied = activeCopyFeedback == .source
                        let copyHelp = copied
                            ? text("panel.action.copied", "已复制")
                            : text("panel.source.copyHelp", "复制原文")
                        Button {
                            performCopy(.source, action: .copySource)
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(copied ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 26, height: 26)))
                        .help(copyHelp)
                        .accessibilityLabel(copyHelp)
                    }
                }
                .fixedSize()
            }
        }
        .padding(.leading, Layout.groupInnerPadding)
        .padding(.trailing, hasTrailingControls ? Layout.groupInnerTrailingForControls : Layout.groupInnerPadding)
        .padding(.vertical, Layout.sourceVerticalPadding)
        .overlay {
            if isSourceFocused && presentation.isSourceEditable {
                RoundedRectangle(cornerRadius: Layout.focusOutlineCornerRadius, style: .continuous)
                    .strokeBorder(
                        Color.accentColor.opacity(contrast == .increased ? 0.95 : 0.45),
                        lineWidth: contrast == .increased ? 2 : 1.25
                    )
                    .padding(Layout.focusOutlineInset)
                    .allowsHitTesting(false)
            }
        }
        .onHover { isSourceHovered = $0 }
    }

    // MARK: - Notice

    private func noticeBar(_ notice: TranslatorPanelPresentation.NoticePresentation) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text(notice.message)
                .font(PluginTypography.detail.font)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let recovery = notice.recovery, let buttonKind = notice.recoveryButton {
                Button(recoveryButtonTitle(buttonKind)) {
                    onAction(.recover(recovery))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, Layout.groupInnerPadding)
        .padding(.vertical, 10)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            if height > 0 { noticeHeight = height }
        }
    }

    private func recoveryButtonTitle(_ kind: TranslatorPanelPresentation.RecoveryButtonKind) -> String {
        switch kind {
        case .openPluginSettings:
            return text("panel.recovery.openPluginSettings", "去设置")
        case .openSystemSettings:
            return text("panel.recovery.openSystemSettings", "打开系统设置")
        case .recaptureRegion:
            return text("panel.recovery.recaptureRegion", "重新框选")
        }
    }

    // MARK: - Results (Single Engine)

    private func singleResultSection(
        _ result: TranslatorPanelPresentation.SingleResult,
        allocatedHeight: CGFloat
    ) -> some View {
        Group {
            if result.showsProgress {
                if let partialText = result.text, !partialText.isEmpty {
                    let effectiveHeight = max(allocatedHeight, 26)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(partialText)
                                .font(.system(size: 16.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineSpacing(4)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .fixedSize(horizontal: false, vertical: true)
                            ProgressView()
                                .controlSize(.mini)
                        }
                        .padding(.vertical, 14)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                            singleOutputContentHeight = height
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: effectiveHeight)
                    .padding(.horizontal, Layout.groupInnerPadding)
                } else {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(text("panel.resultPlaceholder.translating", "正在翻译..."))
                            .font(PluginTypography.detail.font)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, Layout.groupInnerPadding)
                    .padding(.vertical, 14)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                        if height > 0 { singleNonTextResultHeight = height }
                    }
                }
            } else if result.showsRetry {
                HStack(alignment: .top, spacing: 10) {
                    Text(result.errorMessage ?? text("openAIClient.error.requestFailed", "请求失败，请稍后重试"))
                        .font(PluginTypography.body.font)
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        onAction(.retryProvider(result.id))
                    } label: {
                        Label(text("panel.retryHelp", "重试"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, Layout.groupInnerPadding)
                .padding(.vertical, 12)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    if height > 0 { singleNonTextResultHeight = height }
                }
            } else if let translatedText = result.text, !translatedText.isEmpty {
                let showsSpeak = isSingleOutputHovered || focusedSpeakTarget == .singleResult
                let effectiveHeight = max(allocatedHeight, 26)
                HStack(alignment: .top, spacing: 6) {
                    ScrollView {
                        Text(translatedText)
                            .font(.system(size: 16.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 14)
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                                singleOutputContentHeight = height
                            }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: effectiveHeight)

                    let speakHelp = text("panel.result.speakHelp", "朗读译文")
                    Button {
                        onAction(.speakProviderTranslation(result.id))
                    } label: {
                        Image(systemName: "speaker.wave.2")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 26, height: 26)))
                    .focused($focusedSpeakTarget, equals: .singleResult)
                    .padding(.top, min(12, max(0, (effectiveHeight - 26) / 2)))
                    .opacity(showsSpeak ? 1 : 0)
                    .allowsHitTesting(showsSpeak)
                    .help(speakHelp)
                    .accessibilityLabel(speakHelp)
                }
                .padding(.leading, Layout.groupInnerPadding)
                .padding(.trailing, Layout.groupInnerTrailingForControls)
                .onHover { isSingleOutputHovered = $0 }
            }
        }
    }

    // MARK: - Results (Multiple Engines)

    private func comparisonListSection(
        _ rows: [TranslatorPanelPresentation.ComparisonRow],
        allocatedHeight: CGFloat
    ) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        insetGroupDivider
                    }
                    comparisonRow(row)
                }
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                comparisonContentHeight = height
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: max(allocatedHeight, 0))
    }

    private func comparisonRow(_ row: TranslatorPanelPresentation.ComparisonRow) -> some View {
        let isHovered = hoveredRowID == row.id
        let showsRowSpeak = isHovered || focusedSpeakTarget == .provider(row.id)
        let retryLabel = localization.format("panel.action.retryProviderFormat", defaultValue: "重试%@", row.providerTitle)
        let copyLabel = localization.format("panel.result.copyProviderHelpFormat", defaultValue: "复制%@译文", row.providerTitle)
        let speakLabel = text("panel.result.speakHelp", "朗读译文")

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Self.engineDotColor(forIndex: row.colorIndex))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(row.providerTitle)
                    .font(PluginTypography.caption.font.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                if row.showsProgress {
                    ProgressView()
                        .controlSize(.mini)
                } else if row.showsTranslateButton {
                    Button(text("panel.action.translate", "翻译")) {
                        onAction(.retryProvider(row.id))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize(horizontal: true, vertical: false)
                } else {
                    HStack(spacing: 2) {
                        if row.canSpeak {
                            Button {
                                onAction(.speakProviderTranslation(row.id))
                            } label: {
                                Image(systemName: "speaker.wave.2")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 26, height: 26)))
                            .focused($focusedSpeakTarget, equals: .provider(row.id))
                            .opacity(showsRowSpeak ? 1 : 0)
                            .allowsHitTesting(showsRowSpeak)
                            .help(speakLabel)
                            .accessibilityLabel("\(speakLabel): \(row.providerTitle)")
                        }

                        if row.showsRetryButton {
                            Button {
                                onAction(.retryProvider(row.id))
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 26, height: 26)))
                            .help(retryLabel)
                            .accessibilityLabel(retryLabel)
                        }

                        if row.showsCopyButton {
                            let copied = activeCopyFeedback == .provider(row.id)
                            Button {
                                performCopy(.provider(row.id), action: .copyProviderTranslation(row.id))
                            } label: {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(copied ? Color.accentColor : Color.secondary)
                            }
                            .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 26, height: 26)))
                            .help(copied ? text("panel.action.copied", "已复制") : copyLabel)
                            .accessibilityLabel(copied ? text("panel.action.copied", "已复制") : copyLabel)
                        }
                    }
                    .fixedSize()
                }
            }
            .frame(minHeight: 26)

            if row.isError {
                Text(row.errorMessage ?? text("openAIClient.error.requestFailed", "请求失败，请稍后重试"))
                    .font(PluginTypography.detail.font)
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
            } else if let translatedText = row.text, !translatedText.isEmpty {
                Text(translatedText)
                    .font(.system(size: 15.5, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else if row.showsProgress {
                Text(text("panel.resultPlaceholder.translating", "正在翻译..."))
                    .font(PluginTypography.detail.font)
                    .foregroundStyle(.secondary)
            } else {
                Text(text("panel.resultPlaceholder.idle", "等待翻译"))
                    .font(PluginTypography.detail.font)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, Layout.groupInnerPadding)
        .padding(.trailing, Layout.groupInnerTrailingForControls)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredRowID = row.id
            } else if hoveredRowID == row.id {
                hoveredRowID = nil
            }
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 8) {
            footerLeadingView
            Spacer(minLength: 8)
            footerTrailingView
        }
        .padding(.leading, Layout.outerGutter + Layout.groupInnerPadding - 6)
        .padding(.trailing, Layout.outerGutter)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            if height > 0 { footerHeight = height }
        }
    }

    @ViewBuilder
    private var footerLeadingView: some View {
        switch presentation.footerLeading {
        case .localRecognition:
            let label = text("panel.footer.localRecognition", "本机识别")
            HStack(spacing: 5) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 13, weight: .medium))
                Text(label)
                    .font(PluginTypography.caption.font)
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.leading, 6)
            .help(label)

        case .setupService:
            Button {
                onAction(.openSettings)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12, weight: .medium))
                    Text(text("panel.footer.setupService", "设置翻译服务"))
                        .font(PluginTypography.detail.font)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .help(text("panel.footer.setupService", "设置翻译服务"))

        case let .singleEngine(title):
            enginePickerButton(title: title)

        case let .multipleEngines(count):
            let title = localization.format("panel.footer.engineCompareFormat", defaultValue: "%d 个引擎对比", count)
            enginePickerButton(title: title)
        }
    }

    private func enginePickerButton(title: String) -> some View {
        Button {
            onAction(.openEngineSelection)
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(PluginTypography.detail.font)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("\(text("panel.footer.chooseEngineHelp", "选择翻译引擎")): \(title)")
        .accessibilityLabel("\(text("panel.footer.chooseEngineHelp", "选择翻译引擎")): \(title)")
    }

    @ViewBuilder
    private var footerTrailingView: some View {
        switch presentation.footerTrailing {
        case let .extraction(canTranslate, canCopy):
            HStack(spacing: 8) {
                Button {
                    onAction(.submit)
                } label: {
                    Label(text("panel.action.translate", "翻译"), systemImage: "character.book.closed")
                        .imageScale(.small)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!canTranslate)
                .fixedSize(horizontal: true, vertical: false)

                let copied = activeCopyFeedback == .extractionFooter
                Button {
                    performCopy(.extractionFooter, action: .copySource)
                } label: {
                    Label(
                        copied ? text("panel.action.copied", "已复制") : text("panel.action.copyText", "复制文字"),
                        systemImage: copied ? "checkmark" : "doc.on.doc"
                    )
                    .imageScale(.small)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!canCopy)
                .fixedSize(horizontal: true, vertical: false)
            }

        case let .translate(isEnabled):
            Button {
                onAction(.submit)
            } label: {
                HStack(spacing: 5) {
                    Text(text("panel.action.translate", "翻译"))
                    Text("⌘↵")
                        .font(PluginTypography.caption.font)
                        .opacity(0.85)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(!isEnabled)
            .fixedSize(horizontal: true, vertical: false)

        case let .copyTranslation(providerID):
            let copied = activeCopyFeedback == .singleResult
            Button {
                performCopy(.singleResult, action: .copyProviderTranslation(providerID))
            } label: {
                Label(
                    copied ? text("panel.action.copied", "已复制") : text("panel.action.copyTranslation", "复制译文"),
                    systemImage: copied ? "checkmark" : "doc.on.doc"
                )
                .imageScale(.small)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .fixedSize(horizontal: true, vertical: false)

        case let .retranslateAll(isEnabled):
            Button {
                onAction(.submit)
            } label: {
                Label(text("panel.action.retranslateAll", "全部重译"), systemImage: "arrow.clockwise")
                    .imageScale(.small)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(!isEnabled)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: - Engine Checklist

    private var engineChecklistContent: some View {
        let options = snapshot.engineOptions ?? []
        let checklistChrome = checklistHeaderHeight
            + checklistExplanationHeight
            + dividerHeight
            + checklistFooterHeight
            + 2
        let checklistBudget = max(40, floor(maxPanelHeight - checklistChrome))
        let desiredChecklist = max(checklistContentHeight, CGFloat(max(options.count, 1)) * 40)
        let listHeight = min(desiredChecklist, min(240, checklistBudget))

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                let backLabel = text("panel.checklist.backHelp", "返回")
                Button {
                    onAction(.cancelEngineSelection)
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 28, height: 28)))
                .help(backLabel)
                .accessibilityLabel(backLabel)

                Text(text("panel.checklist.title", "选择翻译引擎"))
                    .font(PluginTypography.sectionTitle.font)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 8)
            }
            .padding(.horizontal, Layout.outerGutter)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .frame(minHeight: 44)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                if height > 0 { checklistHeaderHeight = height }
            }

            insetContentGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Text(text("panel.checklist.explanation", "可多选。原文会分别发送给勾选的引擎，各自计费，不发送截图。"))
                        .font(PluginTypography.detail.font)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let error = snapshot.engineSelectionError, !error.isEmpty {
                        Text(error)
                            .font(PluginTypography.detail.font)
                            .foregroundStyle(Color(nsColor: .systemRed))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Layout.groupInnerPadding)
                .padding(.vertical, 10)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    if height > 0 { checklistExplanationHeight = height }
                }

                insetGroupDivider

                ScrollView {
                    if options.isEmpty {
                        Text(text("settings.empty.title", "尚未添加翻译服务"))
                            .font(PluginTypography.detail.font)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                            .padding(.horizontal, Layout.groupInnerPadding)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                                if index > 0 {
                                    insetGroupDivider
                                }
                                checklistRow(option: option, index: index)
                            }
                        }
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                            checklistContentHeight = height
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: listHeight)
            }

            HStack(spacing: 8) {
                Button {
                    onAction(.openSettings)
                } label: {
                    Label(text("panel.checklist.manageServices", "服务设置"), systemImage: "slider.horizontal.3")
                        .font(PluginTypography.detail.font)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                if snapshot.canSubmit {
                    Button(text("panel.checklist.done", "完成")) {
                        onAction(.applyEngineSelection(ids: checklistDraft.selectedIDs, translate: false))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(!checklistDraft.canComplete)
                    .fixedSize(horizontal: true, vertical: false)

                    Button(text("panel.checklist.doneAndTranslate", "完成并翻译")) {
                        onAction(.applyEngineSelection(ids: checklistDraft.selectedIDs, translate: true))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(!checklistDraft.canCompleteAndTranslate(canSubmit: snapshot.canSubmit))
                    .fixedSize(horizontal: true, vertical: false)
                } else {
                    Button(text("panel.checklist.done", "完成")) {
                        onAction(.applyEngineSelection(ids: checklistDraft.selectedIDs, translate: false))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(!checklistDraft.canComplete)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.leading, Layout.outerGutter + Layout.groupInnerPadding)
            .padding(.trailing, Layout.outerGutter)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                if height > 0 { checklistFooterHeight = height }
            }
        }
    }

    private func checklistRow(option: TranslatorEngineOption, index: Int) -> some View {
        let disabled = checklistDraft.isDisabled(option)
        let needsSetup = checklistDraft.showsNeedsSetup(option)
        let checked = checklistDraft.isChecked(option.id)
        let colorIndex = TranslatorPanelPresentation.dotColorIndex(
            for: option.id,
            fallbackIndex: index,
            configuredServiceIDs: snapshot.configuredServiceIDs
        )

        return Toggle(isOn: Binding(
            get: { checked },
            set: { _ in checklistDraft.toggle(option) }
        )) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Self.engineDotColor(forIndex: colorIndex))
                    .frame(width: 8, height: 8)
                    .opacity(needsSetup ? 0.45 : 1)
                    .accessibilityHidden(true)

                Text(option.title)
                    .font(PluginTypography.body.font.weight(.medium))
                    .foregroundStyle(needsSetup ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                if needsSetup {
                    Text(text("panel.checklist.needsSetup", "需要设置"))
                        .font(PluginTypography.caption.font)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 40)
            .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .disabled(disabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Layout.groupInnerPadding)
    }

    // MARK: - Helpers

    private var dividerHeight: CGFloat {
        contrast == .increased ? 1 : 0.5
    }

    private var insetGroupDivider: some View {
        Rectangle()
            .fill(contrast == .increased ? Color.primary.opacity(0.45) : Color(nsColor: .separatorColor))
            .frame(height: dividerHeight)
            .padding(.horizontal, Layout.groupInnerPadding)
    }

    private func performCopy(_ target: CopyTarget, action: TranslatorPanelAction) {
        onAction(action)
        onCopyFeedback()
        activeCopyFeedback = target
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            if activeCopyFeedback == target {
                activeCopyFeedback = nil
            }
        }
    }

    private static func engineDotColor(forIndex index: Int) -> Color {
        switch index % 4 {
        case 0: Color(red: 0.09, green: 0.66, blue: 0.51)
        case 1: Color(red: 0.29, green: 0.51, blue: 0.95)
        case 2: Color(red: 0.69, green: 0.45, blue: 0.85)
        default: Color(red: 0.74, green: 0.52, blue: 0.22)
        }
    }
}
