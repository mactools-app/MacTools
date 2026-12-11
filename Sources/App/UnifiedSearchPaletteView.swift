import AppKit
import Combine
import MacToolsPluginKit
import SwiftUI

private var unifiedSearchSelectedRowTextColor: Color {
    // This is the list/table foreground paired with selectedContentBackgroundColor.
    PluginPaletteColors.selectedText
}

enum UnifiedSearchPaletteLayout {
    static let maximumWidth: CGFloat = 672
    static let minimumWidth: CGFloat = 560
    static let outerHorizontalPadding: CGFloat = 48
    static let maximumResultListHeight: CGFloat = 468
    static let minimumResultListHeight: CGFloat = 260
    static let verticalChromeHeight: CGFloat = 202

    static func width(for availableWidth: CGFloat) -> CGFloat {
        let screenSafeWidth = max(0, availableWidth - outerHorizontalPadding)
        return min(maximumWidth, screenSafeWidth)
    }

    static func resultListHeight(for availableHeight: CGFloat) -> CGFloat {
        min(
            max(0, availableHeight - verticalChromeHeight),
            min(
                maximumResultListHeight,
                max(minimumResultListHeight, availableHeight - verticalChromeHeight)
            )
        )
    }
}

enum UnifiedSearchResultRowLayout {
    static let quickSelectionColumnWidth: CGFloat = 32
    static let primaryActionColumnWidth: CGFloat = 56
    static let selectedAccessorySpacing: CGFloat = 5
    static let minimumShortcutRecorderWidth: CGFloat = 60

    static var subtitleFont: Font {
        .caption
    }

    static func shortcutRecorderDisplayText(for binding: ShortcutBinding?) -> String {
        ShortcutFormatter.compactDisplayString(for: binding)
    }

    static func showsInlineActions(
        for action: MacToolsSearchAction,
        isSelected: Bool
    ) -> Bool {
        guard isSelected else { return false }
        if case .executeAction = action { return true }
        return false
    }
}

@MainActor
final class UnifiedSearchPaletteModel: ObservableObject {
    @Published private(set) var presentation = MacToolsSearchPresentation(sections: [])
    private(set) var query = ""
    var results: [MacToolsSearchResult] { presentation.results }
    var sections: [MacToolsSearchSection] { presentation.sections }

    let commandContext: AppHostCommandContext
    private(set) var isPresented: Bool
    private var resultsNeedRefresh = false
    private let recentStore: CommandPaletteRecentStore
    private var index: MacToolsSearchIndex?
    private var stateCancellables: Set<AnyCancellable> = []
    private var rebuildTask: Task<Void, Never>?

    init(
        commandContext: AppHostCommandContext,
        recentStore: CommandPaletteRecentStore,
        isPresented: Bool = true
    ) {
        self.commandContext = commandContext
        self.recentStore = recentStore
        self.isPresented = isPresented
        updateResults()
        observeStateChanges()
    }

    private var searchSuppressed = false

    func updateQuery(_ query: String, suppressSearch: Bool = false) {
        guard self.query != query || searchSuppressed != suppressSearch else {
            return
        }

        let resetSelection = MacToolsSearchResult.normalize(self.query) != MacToolsSearchResult.normalize(query)
        self.query = query
        searchSuppressed = suppressSearch
        updateResults(resetSelection: resetSelection)
    }

    func queryBinding(
        onChange: @escaping (_ oldQuery: String, _ newQuery: String) -> Void = { _, _ in }
    ) -> Binding<String> {
        Binding(
            get: { [weak self] in
                self?.query ?? ""
            },
            set: { [weak self] newQuery in
                guard let self, query != newQuery else { return }
                let oldQuery = query
                updateQuery(newQuery)
                onChange(oldQuery, newQuery)
            }
        )
    }

    func refresh() {
        rebuildTask?.cancel()
        commandContext.launchAtLoginController.refreshStatus()
        index = nil
        updateResults()
    }

    func beginPresentation(prepareIndex: Bool = true) {
        isPresented = true
        rebuildTask?.cancel()
        resetForPresentation()
        guard prepareIndex else { return }
        rebuildTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, isPresented else { return }
            commandContext.launchAtLoginController.refreshStatus()
            guard !Task.isCancelled, index == nil else { return }
            let prepared = await MacToolsSearchIndex(preparing: searchItems())
            // The user may have typed, dismissed, or received newer plugin data in the meantime.
            guard !Task.isCancelled, index == nil else { return }
            index = prepared
        }
    }

    func endPresentation() {
        isPresented = false
        rebuildTask?.cancel()
        resetForPresentation()
    }

    private func resetForPresentation() {
        // Reuse the rendered opening rows until the query, selection, or source data changes.
        guard resultsNeedRefresh || !query.isEmpty || searchSuppressed || presentation.selectedIndex != 0 else {
            return
        }
        query = ""
        searchSuppressed = false
        updateResults(resetSelection: true)
    }

    func select(at index: Int) {
        presentation.select(at: index)
    }

    var recentActionsEnabled: Bool {
        recentStore.isEnabled
    }

    var hasRecentActions: Bool {
        !recentStore.references.isEmpty
    }

    var recentActionsNeedRepair: Bool {
        recentStore.loadError != nil
    }

    @discardableResult
    func clearRecentActions() -> Bool {
        guard recentStore.clear() else { return false }
        updateResults()
        return true
    }

    @discardableResult
    func setRecentActionsEnabled(_ enabled: Bool) -> Bool {
        guard recentStore.setEnabled(enabled) else { return false }
        updateResults()
        return true
    }

    func actionCompletionObserver(
        for reference: ActionReference
    ) -> (@MainActor (ActionExecutionOutcome) -> Void) {
        let recentStore = recentStore
        return { outcome in
            recentStore.recordCompletion(of: reference, outcome: outcome)
        }
    }

    private func observeStateChanges() {
        commandContext.pluginHost.objectWillChange
            .sink { [weak self] in self?.scheduleResultsRefresh() }
            .store(in: &stateCancellables)

        commandContext.launchAtLoginController.objectWillChange
            .sink { [weak self] in self?.scheduleResultsRefresh() }
            .store(in: &stateCancellables)

        NotificationCenter.default.publisher(for: AppAppearancePreference.didChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleResultsRefresh()
                }
            }
            .store(in: &stateCancellables)

        recentStore.objectWillChange
            .sink { [weak self] in self?.scheduleResultsRefresh(invalidateIndex: false) }
            .store(in: &stateCancellables)
    }

    private func scheduleResultsRefresh(invalidateIndex: Bool = true) {
        if invalidateIndex { index = nil }
        resultsNeedRefresh = true
        guard isPresented else { return }
        rebuildTask?.cancel()
        rebuildTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, resultsNeedRefresh else { return }
            updateResults()
        }
    }

    private func searchItems() -> [MacToolsSearchResult] {
        MacToolsSearchIndexBuilder.searchItems(
            pluginHost: commandContext.pluginHost,
            appHostCommandDefinitions: AppHostCommandCatalog.applicableDefinitions(in: commandContext)
        )
    }

    private func searchIndex() -> MacToolsSearchIndex {
        if let index { return index }
        let index = MacToolsSearchIndex(items: searchItems())
        self.index = index
        return index
    }

    private func updateResults(resetSelection: Bool = false) {
        let recentReferences = Self.resolvedRecentReferences(
            from: recentStore,
            registry: commandContext.pluginHost.actionRegistry
        )
        let sections: [MacToolsSearchSection]
        if searchSuppressed || MacToolsSearchResult.normalize(query).isEmpty {
            sections = MacToolsSearchIndexBuilder.openingSections(
                pluginHost: commandContext.pluginHost,
                recentReferences: recentReferences
            )
        } else {
            let matches = searchIndex().results(matching: query, recentReferences: recentReferences)
            sections = matches.isEmpty ? [] : [MacToolsSearchSection(kind: .results, results: matches)]
        }
        resultsNeedRefresh = false
        presentation = MacToolsSearchPresentation(
            sections: sections,
            preserving: resetSelection ? nil : presentation.selectedResult?.id
        )
    }

    private static func resolvedRecentReferences(
        from store: CommandPaletteRecentStore,
        registry: ActionRegistry
    ) -> [ActionReference] {
        store.resolvedReferences { reference in
            guard case let .success(migrated) = registry.migrate(reference) else {
                return nil
            }
            return migrated
        }
    }
}

struct UnifiedSearchPresentationView: View {
    @Environment(\.accessibilityReduceTransparency) private var accessibilityReduceTransparency
    @StateObject private var model: UnifiedSearchPaletteModel
    @ObservedObject var navigationCoordinator: SettingsNavigationCoordinator

    init(
        pluginHost: PluginHost,
        launchAtLoginController: LaunchAtLoginController,
        appearanceUserDefaults: UserDefaults,
        recentStore: CommandPaletteRecentStore,
        navigationCoordinator: SettingsNavigationCoordinator
    ) {
        self.navigationCoordinator = navigationCoordinator
        _model = StateObject(wrappedValue: UnifiedSearchPaletteModel(
            commandContext: AppHostCommandContext(
                pluginHost: pluginHost,
                launchAtLoginController: launchAtLoginController,
                appearanceUserDefaults: appearanceUserDefaults,
                resetCommandPalettePosition: {
                    WindowPositionStore.shared.resetPosition(for: .commandPalette)
                }
            ),
            recentStore: recentStore
        ))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.opacity(accessibilityReduceTransparency ? 0.30 : 0.24)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        navigationCoordinator.dismissUnifiedSearch()
                    }
                    .accessibilityHidden(true)

                UnifiedSearchPaletteView(
                    model: model,
                    availableSize: geometry.size,
                    presentationOrigin: navigationCoordinator.unifiedSearchPresentationOrigin,
                    focusRequestID: navigationCoordinator.unifiedSearchFocusRequestID,
                    resetRequestID: nil,
                    quickSelectionRequest: navigationCoordinator.unifiedSearchQuickSelectionRequest,
                    showsCustomShadow: true,
                    actions: UnifiedSearchPaletteActions(
                        dismiss: navigationCoordinator.dismissUnifiedSearch,
                        dismissAfterSuccessfulExecution: navigationCoordinator.dismissUnifiedSearch,
                        navigate: navigationCoordinator.navigateFromSearch,
                        consumeQuickSelection: navigationCoordinator.consumeUnifiedSearchQuickSelectionRequest,
                        setPendingExecutionCancellation: { _ in }
                    )
                )
                .padding(24)
            }
        }
        .onAppear { model.beginPresentation() }
        .onDisappear { model.endPresentation() }
    }
}

struct UnifiedSearchPaletteActions {
    let dismiss: () -> Void
    let dismissAfterSuccessfulExecution: () -> Void
    let navigate: (SettingsNavigationDestination, SettingsSearchRevealTarget?) -> Bool
    let consumeQuickSelection: (UnifiedSearchQuickSelectionRequest) -> Bool
    let setPendingExecutionCancellation: ((() -> Void)?) -> Void
    var setDismissalSuspended: (Bool) -> Void = { _ in }
}

private struct UnifiedSearchPaletteShadowModifier: ViewModifier {
    let isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.background {
                Canvas { context, size in
                    guard size.width > 48, size.height > 48 else { return }
                    let canvasBounds = CGRect(origin: .zero, size: size)
                    let surface = Path(roundedRect: canvasBounds.insetBy(dx: 24, dy: 24),
                                       cornerRadius: PluginPaletteMetrics.surfaceCornerRadius)
                    var exterior = Path(canvasBounds)
                    exterior.addPath(surface)
                    // Keep the interior transparent: native glass must continue
                    // sampling the real backdrop, not a painted shadow backing.
                    context.clip(to: exterior, style: FillStyle(eoFill: true))
                    context.drawLayer { layer in
                        layer.addFilter(.shadow(color: .black.opacity(0.22), radius: 12, y: 4))
                        layer.fill(surface, with: .color(.black))
                    }
                }
                .padding(-24)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        } else {
            content
        }
    }
}

struct UnifiedSearchPaletteView: View {
    private enum PendingAlert: Identifiable {
        case execute(MacToolsSearchResult)
        case replaceShortcut(
            reference: ActionReference,
            assignmentID: UUID?,
            binding: ShortcutBinding,
            ownerDescription: String
        )

        var id: String {
            switch self {
            case let .execute(result):
                "execute.\(result.id)"
            case let .replaceShortcut(reference, assignmentID, _, _):
                "shortcut.\(assignmentID?.uuidString ?? reference.key.id)"
            }
        }
    }

    @ObservedObject var model: UnifiedSearchPaletteModel
    private var pluginHost: PluginHost { model.commandContext.pluginHost }
    let availableSize: CGSize
    let presentationOrigin: UnifiedSearchPresentationOrigin?
    let focusRequestID: UInt
    let resetRequestID: UInt?
    let quickSelectionRequest: UnifiedSearchQuickSelectionRequest?
    let showsCustomShadow: Bool
    let actions: UnifiedSearchPaletteActions
    var initialInputItem: ActionInputItem? = nil
    var dragCoordinator: WindowSnapCoordinator? = nil
    @Environment(\.accessibilityReduceTransparency) private var accessibilityReduceTransparency
    @Environment(\.colorSchemeContrast) private var searchContrast
    @StateObject private var inputModel = CommandPaletteInputModel()
    @State private var inlineMatch: CommandPaletteAliasMatch?
    @State private var isComposingInput = false
    @State private var inputDraft: (item: ActionInputItem, message: String)?
    @State private var searchHasMarkedText = false
    @StateObject private var searchInputState = CommandPaletteSearchInputState()
    @State private var pendingAlert: PendingAlert?
    @State private var isRecordingShortcut = false
    @State private var executionFeedback: String?
    @State private var executionTask: Task<Void, Never>?
    @State private var executionGeneration: UInt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: PluginPaletteMetrics.contentSpacing) {
            if isComposingInput {
                inputComposer
            } else {
                searchField
            }

            if !isComposingInput { metadataRow }

            if let executionFeedback {
                Label(executionFeedback, systemImage: "exclamationmark.triangle.fill")
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("mactools.unified-search.execution-feedback")
            }

            if !isComposingInput {
                if let match = inlineMatch { inlineInput(match) } else { resultList }
                if inlineMatch == nil { footer }
            }
        }
        .padding(PluginPaletteMetrics.contentPadding)
        .frame(width: UnifiedSearchPaletteLayout.width(for: availableSize.width))
        .background {
            PluginPaletteSurface(
                reducesTransparency: accessibilityReduceTransparency,
                backgroundColor: SettingsStyle.contentBackground
            )
            // Glass can extend its optical edge beyond its layout bounds. Keep
            // that edge inside the same silhouette in Settings and the panel;
            // only the outer, shared shadow may extend into the padding.
            .clipShape(RoundedRectangle(
                cornerRadius: PluginPaletteMetrics.surfaceCornerRadius,
                style: .continuous
            ))
        }
        .overlay(alignment: .top) {
            if dragCoordinator != nil {
                WindowDragHandleBar(coordinator: dragCoordinator)
                    .frame(width: 72, height: 15)
            }
        }
        .modifier(UnifiedSearchPaletteShadowModifier(isEnabled: showsCustomShadow))
        .onAppear {
            presentRequestedInput()
            handleQuickSelectionRequest(quickSelectionRequest)
        }
        .onChange(of: pluginHost.actionInputAliases.overrides) {
            guard !isComposingInput else { return }
            updateInputQuery(model.query)
        }
        .onChange(of: pluginHost.actionInputRegistry.items) {
            guard !isComposingInput, let previous = inlineMatch else { return }
            // Preserve the displayed target when another provider takes or conflicts with its alias.
            if let refreshed = pluginHost.commandPaletteAliasResolver.resolve(model.query), refreshed.item == previous.item {
                inlineMatch = refreshed
            } else {
                inlineMatch = CommandPaletteAliasMatch(item: previous.item, message: previous.message, isAmbiguous: true)
            }
        }
        .onChange(of: quickSelectionRequest) { _, request in
            handleQuickSelectionRequest(request)
        }
        .onChange(of: resetRequestID) {
            resetTransientState()
            presentRequestedInput()
        }
        .onDisappear {
            invalidateExecution()
            inputModel.reset()
            inputDraft = nil
            updateInputQuery("")
            inlineMatch = nil
        }
        .onChange(of: isRecordingShortcut || pendingAlert != nil || inputModel.confirmationRequested) { _, suspended in
            actions.setDismissalSuspended(suspended)
        }
        .onExitCommand { leaveInputOrDismiss() }
        .alert(inputModel.item?.definition.confirmation?.title ?? "", isPresented: $inputModel.confirmationRequested) {
            Button(FeatureL10n.string("取消"), role: .cancel) {}
            Button(inputModel.item?.definition.confirmation?.confirmButtonTitle ?? FeatureL10n.string("执行")) {
                guard let item = inputModel.item else { return }
                inputModel.submit(item, message: inputModel.message, host: pluginHost, approved: true,
                                  onStarted: { actions.dismissAfterSuccessfulExecution() })
            }
        } message: {
            Text(inputModel.item?.definition.confirmation?.message ?? "")
        }
        .alert(item: $pendingAlert) { pendingAlert in
            switch pendingAlert {
            case let .execute(result):
                let confirmation = result.confirmation
                return Alert(
                    title: Text(confirmation?.title ?? result.title),
                    message: Text(confirmation?.message ?? result.detail),
                    primaryButton: .destructive(
                        Text(
                            confirmation?.confirmButtonTitle
                                ?? AppL10n.search("search.action.run", defaultValue: "执行")
                        )
                    ) {
                        execute(result)
                    },
                    secondaryButton: .cancel()
                )
            case let .replaceShortcut(reference, assignmentID, binding, ownerDescription):
                return Alert(
                    title: Text(FeatureL10n.string("替换快捷键？")),
                    message: Text(
                        FeatureL10n.format(
                            "此快捷键已分配给“%@”。替换后，原操作将不再使用它。",
                            ownerDescription
                        )
                    ),
                    primaryButton: .destructive(Text(FeatureL10n.string("替换"))) {
                        _ = pluginHost.setActionShortcutBinding(
                            binding,
                            to: reference,
                            assignmentID: assignmentID,
                            replacingConflictingActionAssignments: true
                        )
                    },
                    secondaryButton: .cancel()
                )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            AppL10n.search("search.title", defaultValue: "搜索 MacTools")
        )
        .accessibilityIdentifier("mactools.unified-search.palette")
    }

    private func presentRequestedInput() {
        guard let item = initialInputItem, pluginHost.actionInputRegistry.contains(item), !isComposingInput else { return }
        composeInput(item, message: "")
    }

    private func composeInput(_ item: ActionInputItem, message: String) {
        isComposingInput = true
        let draft = message.isEmpty && inputDraft?.item == item ? inputDraft?.message ?? message : message
        inputModel.compose(item, message: draft, registry: pluginHost.actionInputRegistry)
    }

    private func leaveInputOrDismiss() {
        if isComposingInput {
            if let item = inputModel.item { inputDraft = (item, inputModel.message) }
            var query = model.query
            if let match = inlineMatch, let suffix = match.message {
                query = String(model.query.dropLast(suffix.count)) + inputModel.message
            }
            isComposingInput = false
            updateInputQuery(query)
        } else if inlineMatch != nil {
            inlineMatch = nil
            inputModel.reset()
            model.updateQuery(model.query)
        } else { actions.dismiss() }
    }

    private func isCurrentInlineMatch(_ match: CommandPaletteAliasMatch) -> Bool {
        guard !match.isAmbiguous, let current = pluginHost.commandPaletteAliasResolver.resolve(model.query) else { return false }
        return !current.isAmbiguous && current.item == match.item && current.message == match.message
    }

    private func submitInline(_ match: CommandPaletteAliasMatch) {
        guard !searchHasMarkedText, !searchInputState.hasMarkedText, isCurrentInlineMatch(match),
              pluginHost.actionInputRegistry.contains(match.item), let message = match.message else { return }
        inputModel.submit(match.item, message: message, host: pluginHost, validate: {
            guard let current = pluginHost.commandPaletteAliasResolver.resolve(model.query) else { return false }
            return !current.isAmbiguous && current.item == match.item && current.message == match.message
        },
                          onStarted: { actions.dismissAfterSuccessfulExecution() })
    }

    private func inlineInput(_ match: CommandPaletteAliasMatch) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(match.item.definition.title, systemImage: match.item.definition.systemImage)
                .font(PluginSettingsTheme.Typography.emphasizedRowTitle)
            Text(match.item.descriptor.destination).foregroundStyle(.secondary)
            Text(match.message ?? match.item.descriptor.placeholder)
                .lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("mactools.action-input.preview")
            if (match.message?.utf8.count ?? 0) > match.item.descriptor.maximumUTF8Bytes {
                Text(FeatureL10n.string("消息过长，请缩短后重试。")).foregroundStyle(.orange)
            }
            if match.isAmbiguous || !pluginHost.actionInputRegistry.contains(match.item) {
                Text(FeatureL10n.string("操作不可用，请返回后重试。")).foregroundStyle(.orange)
            }
            inputFeedback
            HStack {
                Button(FeatureL10n.string("编辑消息")) {
                    guard isCurrentInlineMatch(match) else { return }
                    composeInput(match.item, message: match.message ?? "")
                }
                    .disabled(!isCurrentInlineMatch(match) || inputModel.isBusy)
                Spacer()
                Button(match.item.descriptor.submitTitle) { submitInline(match) }
                    .accessibilityIdentifier("mactools.action-input.inline-send")
                    .buttonStyle(.borderedProminent)
                    .disabled(!isCurrentInlineMatch(match) || inputModel.isBusy || searchHasMarkedText
                              || !pluginHost.actionInputRegistry.contains(match.item)
                              || !ActionInputRegistry.accepts(match.message ?? "", descriptor: match.item.descriptor))
            }.controlSize(.small)
        }.padding(12)
        .accessibilityIdentifier("mactools.action-input.inline")
    }

    private var inputComposer: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button(FeatureL10n.string("返回")) { leaveInputOrDismiss() }
                Text(inputModel.item?.definition.title ?? "").font(PluginSettingsTheme.Typography.emphasizedRowTitle)
            }.controlSize(.small)
            Text(inputModel.destination).foregroundStyle(.secondary)
            CommandPaletteMessageEditor(
                text: $inputModel.message, onSubmit: submitComposedInput, onBack: leaveInputOrDismiss,
                onCompositionChange: { inputModel.isComposingText = $0 }
            )
                .frame(height: 160)
                .disabled(inputModel.isBusy)
            inputFeedback
            HStack {
                Text(FeatureL10n.string("Shift-Return 换行")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(inputModel.item?.descriptor.submitTitle ?? FeatureL10n.string("发送"), action: submitComposedInput)
                    .buttonStyle(.borderedProminent).controlSize(.small).disabled(!inputModel.canSubmit)
                    .accessibilityIdentifier("mactools.action-input.send")
            }
        }
    }

    @ViewBuilder private var inputFeedback: some View {
        if inputModel.isBusy { ProgressView().controlSize(.small) }
        if let feedback = inputModel.feedback { Text(feedback).foregroundStyle(.orange) }
        if let item = inputModel.item, inputModel.message.utf8.count > item.descriptor.maximumUTF8Bytes {
            Text(FeatureL10n.string("消息过长，请缩短后重试。")).foregroundStyle(.orange)
        }
    }

    private func submitComposedInput() {
        guard let item = inputModel.item else { return }
        inputModel.submit(item, message: inputModel.message, host: pluginHost,
                          onStarted: { actions.dismissAfterSuccessfulExecution() })
    }

    private func updateInputQuery(_ newQuery: String) {
        executionFeedback = nil
        inputModel.reset()
        inlineMatch = searchHasMarkedText ? nil
            : pluginHost.commandPaletteAliasResolver.resolve(newQuery)
        model.updateQuery(newQuery, suppressSearch: inlineMatch != nil)
    }

    private var searchField: some View {
        HStack(spacing: PluginPaletteMetrics.searchToolbarSpacing) {
            HStack(spacing: PluginPaletteMetrics.searchContentSpacing) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                CommandPaletteSearchField(
                    text: Binding(get: { model.query }, set: { updateInputQuery($0) }),
                    placeholder: AppL10n.search("search.prompt", defaultValue: "搜索插件、设置和命令"),
                    accessibilityLabel: AppL10n.search("search.title", defaultValue: "搜索 MacTools"),
                    accessibilityIdentifier: "mactools.unified-search.field", focusRequestID: focusRequestID,
                    alternateSubmitModifier: .command, onCommand: handleSearchFieldCommand,
                    preservesText: { pluginHost.commandPaletteAliasResolver.resolve($0) != nil },
                    onMarkedTextChange: { marked in
                        searchHasMarkedText = marked
                        if !marked { updateInputQuery(model.query) }
                    },
                    completion: { selectedInputCompletion }, inputState: searchInputState
                ).frame(maxWidth: .infinity)
                if !model.query.isEmpty {
                    Button { updateInputQuery("") } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 24, height: 24)))
                        .help(AppL10n.search("search.clear", defaultValue: "清除搜索"))
                        .accessibilityLabel(AppL10n.search("search.clear", defaultValue: "清除搜索"))
                }
            }
            .modifier(PluginPaletteSearchChrome(
                accessibilityIdentifier: "mactools.unified-search.field",
                increasedContrast: searchContrast == .increased
            ))
            Button { actions.dismiss() } label: { Image(systemName: "xmark") }
                .buttonStyle(PluginPaletteToolbarControlStyle())
                .help(AppL10n.search("search.close", defaultValue: "关闭搜索"))
                .accessibilityLabel(AppL10n.search("search.close", defaultValue: "关闭搜索"))
        }
    }

    private var metadataRow: some View {
        HStack {
            HStack {
                Text(originText)
                Spacer()
                Text(resultCountText)
            }
            .accessibilityElement(children: .combine)

            if model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                recentActionsMenu
            }
        }
        .font(PluginSettingsTheme.Typography.secondaryLabel)
        .foregroundStyle(.secondary)
    }

    private var recentActionsMenu: some View {
        Menu {
            if model.recentActionsEnabled {
                if model.recentActionsNeedRepair {
                    Label(
                        AppL10n.search(
                            "search.recent.loadFailed",
                            defaultValue: "无法加载最近操作"
                        ),
                        systemImage: "exclamationmark.triangle"
                    )
                    .disabled(true)

                    Button {
                        performRecentActionsUpdate {
                            model.clearRecentActions()
                        }
                    } label: {
                        Label(
                            AppL10n.search(
                                "search.recent.reset",
                                defaultValue: "重置最近操作"
                            ),
                            systemImage: "arrow.counterclockwise"
                        )
                    }
                } else {
                    Button {
                        performRecentActionsUpdate {
                            model.clearRecentActions()
                        }
                    } label: {
                        Label(
                            AppL10n.search(
                                "search.recent.clear",
                                defaultValue: "清除最近操作"
                            ),
                            systemImage: "trash"
                        )
                    }
                    .disabled(!model.hasRecentActions)
                }

                Divider()

                Button(role: .destructive) {
                    performRecentActionsUpdate {
                        model.setRecentActionsEnabled(false)
                    }
                } label: {
                    Label(
                        AppL10n.search(
                            "search.recent.disable",
                            defaultValue: "停止记录并清除最近操作"
                        ),
                        systemImage: "clock.badge.xmark"
                    )
                }
            } else {
                Button {
                    performRecentActionsUpdate {
                        model.setRecentActionsEnabled(true)
                    }
                } label: {
                    Label(
                        AppL10n.search(
                            "search.recent.enable",
                            defaultValue: "启用最近操作"
                        ),
                        systemImage: "clock.arrow.circlepath"
                    )
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(
            AppL10n.search(
                "search.recent.manage",
                defaultValue: "管理最近操作"
            )
        )
        .accessibilityLabel(
            AppL10n.search(
                "search.recent.manage",
                defaultValue: "管理最近操作"
            )
        )
    }

    private func performRecentActionsUpdate(_ update: () -> Bool) {
        guard !update() else {
            executionFeedback = nil
            return
        }
        executionFeedback = AppL10n.search(
            "search.recent.updateFailed",
            defaultValue: "无法更新最近操作。"
        )
    }

    private var resultList: some View {
        let presentation = model.presentation
        return ScrollViewReader { proxy in
            ScrollView {
                if presentation.results.isEmpty {
                    ContentUnavailableView(
                        AppL10n.search("search.empty.title", defaultValue: "未找到结果"),
                        systemImage: "magnifyingglass",
                        description: Text(
                            AppL10n.search(
                                "search.empty.description",
                                defaultValue: "尝试插件名称、设置、功能或命令。"
                            )
                        )
                    )
                    .frame(maxWidth: .infinity, minHeight: 220)
                } else {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(presentation.sections) { section in
                            if let title = section.kind.title {
                                Text(title)
                                    .font(PluginSettingsTheme.Typography.secondaryLabel)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.top, 6)
                                    .accessibilityAddTraits(.isHeader)
                            }

                            ForEach(presentation.rows(in: section)) { row in
                                resultRow(row)
                            }
                        }
                    }
                    .padding(.trailing, 6)
                    .padding(.bottom, 8)
                }
            }
            .frame(
                height: UnifiedSearchPaletteLayout.resultListHeight(
                    for: availableSize.height
                )
            )
            .onChange(of: presentation.selectedRowID) { _, resultID in
                guard let resultID else {
                    return
                }

                withAnimation(model.isPresented ? .easeOut(duration: 0.12) : nil) {
                    proxy.scrollTo(resultID, anchor: .center)
                }
            }
        }
    }

    private func resultRow(_ row: MacToolsSearchPresentation.Row) -> some View {
        let result = row.result
        let quickSelectionNumber = row.quickSelectionNumber
        let isSelected = row.isSelected
        let showsInlineActions = UnifiedSearchResultRowLayout.showsInlineActions(
            for: result.action,
            isSelected: isSelected
        )

        return VStack(
            alignment: .leading,
            spacing: showsInlineActions
                ? UnifiedSearchResultRowLayout.selectedAccessorySpacing
                : 0
        ) {
            Button {
                guard let index = model.results.firstIndex(of: result) else { return }
                model.select(at: index)
                activate(result)
            } label: {
                HStack(spacing: PluginPaletteMetrics.rowContentSpacing) {
                    Image(systemName: PluginSystemImage.resolvedName(result.systemImage))
                        .frame(width: PluginPaletteMetrics.rowIconWidth)
                        .foregroundStyle(isSelected ? unifiedSearchSelectedRowTextColor : Color.accentColor)

                    VStack(
                        alignment: .leading,
                        spacing: PluginPaletteMetrics.rowTitleDescriptionSpacing
                    ) {
                        Text(result.title)
                            .font(PluginSettingsTheme.Typography.rowTitle)
                            .foregroundStyle(isSelected ? unifiedSearchSelectedRowTextColor : Color.primary)
                            .lineLimit(1)

                        Text(result.subtitle)
                            .font(UnifiedSearchResultRowLayout.subtitleFont)
                            .foregroundStyle(
                                isSelected
                                    ? unifiedSearchSelectedRowTextColor
                                    : Color.secondary
                            )
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text(quickSelectionNumber.map { "⌘\($0)" } ?? "")
                        .font(PluginSettingsTheme.Typography.statusBadge)
                        .foregroundStyle(
                            isSelected ? unifiedSearchSelectedRowTextColor : Color.secondary
                        )
                        .frame(
                            width: UnifiedSearchResultRowLayout.quickSelectionColumnWidth,
                            alignment: .trailing
                        )
                        .accessibilityHidden(true)

                    Text(result.kind.actionTitle)
                        .font(PluginSettingsTheme.Typography.statusBadge)
                        .foregroundStyle(isSelected ? unifiedSearchSelectedRowTextColor : Color.primary)
                        .frame(width: UnifiedSearchResultRowLayout.primaryActionColumnWidth)
                        .padding(.vertical, 3)
                        .background(
                            Capsule(style: .continuous)
                                .fill(
                                    isSelected
                                        ? unifiedSearchSelectedRowTextColor.opacity(0.14)
                                        : Color.primary.opacity(0.07)
                                )
                        )
                }
                .contentShape(Rectangle())
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            // Selection is owned by the presentation. Keeping the primary row button out of
            // the focus ring prevents AppKit from rendering a second, conflicting highlight;
            // keyboard activation continues through the search field's Return handling.
            .focusable(false)

            if showsInlineActions {
                HStack(spacing: 8) {
                    Spacer(minLength: 42)
                    shortcutControls(for: result, isSelected: isSelected)
                }
                .tint(unifiedSearchSelectedRowTextColor)
            }
        }
        .pluginPaletteSelectableRow(isSelected: isSelected)
        .accessibilityLabel(result.accessibilityLabel)
        .accessibilityHint(accessibilityHint(for: result, number: quickSelectionNumber))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("mactools.unified-search.result.\(result.id)")
    }

    @ViewBuilder
    private func shortcutControls(
        for result: MacToolsSearchResult,
        isSelected: Bool
    ) -> some View {
        if case let .executeAction(reference) = result.action {
            let shortcut = pluginHost.actionShortcutSettingsItem(for: reference)
            PluginShortcutRecorder(
                title: FeatureL10n.format("%@ 快捷键", result.title),
                displayText: UnifiedSearchResultRowLayout.shortcutRecorderDisplayText(
                    for: shortcut?.assignment.binding
                ),
                minWidth: UnifiedSearchResultRowLayout.minimumShortcutRecorderWidth,
                onRecord: { binding in
                    switch pluginHost.setActionShortcutBinding(
                        binding,
                        to: reference,
                        assignmentID: shortcut?.assignment.id
                    ) {
                    case .success:
                        return .accepted
                    case let .failure(.conflict(ownerDescription)):
                        pendingAlert = .replaceShortcut(
                            reference: reference,
                            assignmentID: shortcut?.assignment.id,
                            binding: binding,
                            ownerDescription: ownerDescription
                        )
                        return .accepted
                    case let .failure(error):
                        return .rejected(error.localizedDescription)
                    }
                },
                onBeginRecording: {
                    isRecordingShortcut = true
                    actions.setDismissalSuspended(true)
                },
                onEndRecording: { isRecordingShortcut = false }
            )
            .controlSize(.mini)
            .fixedSize(horizontal: true, vertical: false)
            .help(shortcut?.bindingText ?? FeatureL10n.string("设置快捷键"))
            .accessibilityValue(Text(shortcut?.bindingText ?? ""))

            if shortcut != nil {
                Button {
                    pluginHost.clearActionShortcut(
                        for: reference,
                        assignmentID: shortcut?.assignment.id
                    )
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    isSelected ? unifiedSearchSelectedRowTextColor : Color.secondary
                )
                .help(FeatureL10n.string("清除快捷键"))
            }

            ActionRunLinkCopyButton(
                pluginHost: pluginHost,
                reference: reference,
                labelStyle: AnyShapeStyle(
                    isSelected ? unifiedSearchSelectedRowTextColor : Color.accentColor
                )
            )

            if pluginHost.canPresentActionOwner(for: reference) {
                Button {
                    pluginHost.presentActionOwner(for: reference)
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    isSelected ? unifiedSearchSelectedRowTextColor : Color.secondary
                )
                .help(FeatureL10n.string("打开所属功能的设置"))
                .accessibilityLabel(FeatureL10n.string("打开所属功能的设置"))
            }
        }
    }

    private var footer: some View {
        PluginPaletteFooter {
            if let selectedResult {
                Text(
                    AppL10n.searchFormat(
                        "search.footer.actionFormat",
                        defaultValue: "%@“%@”",
                        selectedResult.kind.actionTitle,
                        selectedResult.title
                    )
                )
                    .lineLimit(1)
            } else {
                Text(
                    AppL10n.search(
                        "search.footer.tryAnotherQuery",
                        defaultValue: "尝试其他关键词"
                    )
                )
            }
        } trailing: {
            ViewThatFits(in: .horizontal) {
                paletteKeyboardHints(includeSecondaryActions: true)
                paletteKeyboardHints(includeSecondaryActions: false)
            }
        }
    }

    private func paletteKeyboardHints(includeSecondaryActions: Bool) -> some View {
        HStack(spacing: 12) {
            PluginPaletteKeyboardHint(
                key: "↑↓",
                action: AppL10n.search("search.footer.select", defaultValue: "选择")
            )
            PluginPaletteKeyboardHint(
                key: "Return",
                action: AppL10n.search("search.footer.open", defaultValue: "打开")
            )
            if selectedInputCompletion != nil {
                PluginPaletteKeyboardHint(
                    key: "Tab", action: AppL10n.search("search.footer.complete", defaultValue: "补全")
                )
            }
            if includeSecondaryActions {
                PluginPaletteKeyboardHint(
                    key: "⌘Return",
                    action: AppL10n.search("search.footer.settings", defaultValue: "设置")
                )
                if selectedInputCompletion == nil {
                    PluginPaletteKeyboardHint(
                        key: "Tab", action: AppL10n.search("search.footer.actions", defaultValue: "操作")
                    )
                }
            }
            PluginPaletteKeyboardHint(
                key: "⌘1–9",
                action: AppL10n.search("search.footer.quickOpen", defaultValue: "快速打开")
            )
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var results: [MacToolsSearchResult] {
        model.results
    }

    private var selectedResult: MacToolsSearchResult? {
        model.presentation.selectedResult
    }

    private var resultCountText: String {
        AppL10n.searchPluralFormat(
            "search.resultCountFormat",
            defaultValue: "%d 个结果",
            count: results.count
        )
    }

    private var originText: String {
        switch presentationOrigin {
        case .settingsSidebar:
            return AppL10n.search(
                "search.origin.settingsSidebar",
                defaultValue: "来自设置导航"
            )
        case .keyboard:
            return AppL10n.search(
                "search.origin.keyboard",
                defaultValue: "MacTools 快捷键 ⌘K"
            )
        case let .globalShortcut(label):
            return AppL10n.searchFormat(
                "search.origin.globalShortcutFormat",
                defaultValue: "全局快捷键 %@",
                label
            )
        case nil:
            return AppL10n.search(
                "search.title",
                defaultValue: "搜索 MacTools"
            )
        }
    }

    private func accessibilityHint(
        for result: MacToolsSearchResult,
        number: Int?
    ) -> String {
        guard let number else {
            return result.detail
        }

        return "⌘\(number). \(result.detail)"
    }

    private func moveSelection(by offset: Int) {
        guard let currentIndex = model.presentation.selectedIndex else { return }
        let nextIndex = (currentIndex + offset + results.count) % results.count
        model.select(at: nextIndex)
        announceSelection(results[nextIndex])
    }

    private func announceSelection(_ result: MacToolsSearchResult) {
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: result.accessibilityLabel,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }

    private func activateSelectedResult() {
        guard let selectedResult else {
            return
        }

        activate(selectedResult)
    }

    private var selectedInputCompletion: String? {
        guard !isComposingInput, inlineMatch == nil, !searchHasMarkedText,
              let result = selectedResult, case let .collectActionInput(item) = result.action,
              pluginHost.actionInputRegistry.contains(item) else { return nil }
        for alias in pluginHost.actionInputAliases.aliases(for: item) {
            if let match = pluginHost.commandPaletteAliasResolver.resolve(alias),
               match.item == item, !match.isAmbiguous { return alias + " " }
        }
        return nil
    }

    private func handleSearchFieldCommand(
        _ command: PluginPaletteSearchCommand
    ) {
        switch command {
        case let .moveSelection(offset):
            moveSelection(by: offset)
        case .submit:
            if let match = inlineMatch {
                guard isCurrentInlineMatch(match) else { return }
                if match.message == nil { composeInput(match.item, message: "") }
                else { submitInline(match) }
            } else { activateSelectedResult() }
        case .alternateSubmit:
            if let match = inlineMatch {
                guard isCurrentInlineMatch(match) else { return }
                composeInput(match.item, message: match.message ?? "")
            }
            else { openSelectedResultOwner() }
        case .cancel:
            leaveInputOrDismiss()
        }
    }

    private func openSelectedResultOwner() {
        guard
            let selectedResult,
            case let .executeAction(reference) = selectedResult.action,
            pluginHost.canPresentActionOwner(for: reference)
        else {
            return
        }

        _ = pluginHost.presentActionOwner(for: reference)
    }

    private func handleQuickSelectionRequest(
        _ request: UnifiedSearchQuickSelectionRequest?
    ) {
        guard
            let request,
            actions.consumeQuickSelection(request)
        else {
            return
        }

        guard !isComposingInput, inlineMatch == nil,
              results.indices.contains(request.number - 1) else {
            return
        }

        model.select(at: request.number - 1)
        activateSelectedResult()
    }

    private func activate(_ result: MacToolsSearchResult) {
        guard executionTask == nil else { return }
        switch MacToolsSearchActivationDecision.resolve(for: result) {
        case .confirm:
            pendingAlert = .execute(result)
        case .execute:
            execute(result)
        }
    }

    private func execute(_ result: MacToolsSearchResult) {
        switch result.action {
        case let .collectActionInput(item):
            composeInput(item, message: "")
        case let .navigate(destination, target):
            if !actions.navigate(destination, target) {
                model.refresh()
            }
        case let .executeAction(reference):
            let generation = executionGeneration
            executionTask = Task { @MainActor in
                guard case let .success(action) = pluginHost.actionRegistry.registeredAction(
                    for: reference
                ), let mode = ActionSurfaceExecutionSupport.preferredMode(
                    for: action.definition
                ) else {
                    guard generation == executionGeneration else { return }
                    actions.setPendingExecutionCancellation(nil)
                    executionTask = nil
                    executionFeedback = FeatureL10n.string("找不到对应操作。")
                    model.refresh()
                    return
                }
                let confirmationService: (any ActionConfirmationRequesting)? =
                    result.confirmation.map { confirmation in
                        MatchingApprovedActionConfirmationService(
                            expectedRequest: ActionConfirmationRequest(
                                reference: reference,
                                confirmation: ActionConfirmation(
                                    title: confirmation.title,
                                    message: confirmation.message,
                                    confirmButtonTitle: confirmation.confirmButtonTitle
                                ),
                                source: .unifiedSearch
                            )
                        )
                    }
                let invocation = ActionInvocation(
                    reference: reference,
                    source: .unifiedSearch,
                    mode: mode
                )
                if ActionSurfaceExecutionSupport.continuesAfterSurfaceDismissal(
                    for: action.definition
                ) {
                    let start = await pluginHost.actionExecutor
                        .startSurfaceIndependentTrackingCompletion(
                            invocation,
                            expectedDefinition: action.definition,
                            confirmationService: confirmationService,
                            completionObserver: model.actionCompletionObserver(for: reference)
                        )
                    guard generation == executionGeneration else { return }
                    actions.setPendingExecutionCancellation(nil)
                    executionTask = nil
                    switch start.outcome {
                    case .started:
                        actions.dismissAfterSuccessfulExecution()
                    case .cancelled:
                        executionFeedback = FeatureL10n.string("操作已取消。")
                        model.refresh()
                    case let .rejected(rejection):
                        executionFeedback = ActionSurfaceExecutionSupport.message(for: rejection)
                        model.refresh()
                    }
                    return
                }
                let start = await pluginHost.actionExecutor
                    .startSurfaceIndependentTrackingCompletion(
                        invocation,
                        expectedDefinition: action.definition,
                        confirmationService: confirmationService,
                        completionObserver: model.actionCompletionObserver(for: reference)
                    )
                guard generation == executionGeneration else { return }
                actions.setPendingExecutionCancellation(nil)
                switch start.outcome {
                case .started:
                    guard let completion = start.completion else {
                        executionTask = nil
                        executionFeedback = FeatureL10n.string("操作未能开始。")
                        model.refresh()
                        return
                    }
                    executionTask = Task { @MainActor in
                        var iterator = completion.makeAsyncIterator()
                        guard let outcome = await iterator.next(),
                              !Task.isCancelled,
                              generation == executionGeneration else {
                            return
                        }
                        executionTask = nil
                        if case .completed(.succeeded) = outcome {
                            actions.dismissAfterSuccessfulExecution()
                        } else {
                            executionFeedback = ActionSurfaceExecutionSupport.feedback(for: outcome)
                            model.refresh()
                        }
                    }
                case .cancelled:
                    executionTask = nil
                    executionFeedback = FeatureL10n.string("操作已取消。")
                    model.refresh()
                case let .rejected(rejection):
                    executionTask = nil
                    executionFeedback = ActionSurfaceExecutionSupport.message(for: rejection)
                    model.refresh()
                }
            }
            actions.setPendingExecutionCancellation {
                invalidateExecution()
            }
        case let .pluginCommand(pluginID, expectedDefinition):
            if pluginHost.performCommand(
                pluginID: pluginID,
                expectedDefinition: expectedDefinition
            ) {
                actions.dismissAfterSuccessfulExecution()
            } else {
                model.refresh()
            }
        case let .appHostCommand(expectedDefinition):
            switch AppHostCommandExecutor.perform(
                expectedDefinition: expectedDefinition,
                context: model.commandContext
            ) {
            case .performed(.dismissPalette):
                actions.dismissAfterSuccessfulExecution()
            case .performed(.refreshIndex), .unavailable, .failed:
                model.refresh()
            }
        }
    }

    private func resetTransientState() {
        inputModel.reset()
        inputDraft = nil
        inlineMatch = nil
        isComposingInput = false
        invalidateExecution()
        pendingAlert = nil
        executionFeedback = nil
        searchHasMarkedText = false
    }

    private func invalidateExecution() {
        executionGeneration &+= 1
        actions.setPendingExecutionCancellation(nil)
        executionTask?.cancel()
        executionTask = nil
    }

}
