import AppKit
import MacToolsPluginKit
import SwiftUI

enum AppleShortcutsSettingsSearchEntryID {
    static let library = "library"
    static let folders = "folders"
    static let runSettings = "run-settings"
    static let globalShortcut = "global-shortcut"
}

enum AppleShortcutsSource: Hashable {
    case all
    case folder(UUID)
}

struct AppleShortcutsDisplayRow: Identifiable, Equatable {
    let item: AppleShortcutItem
    let folderNames: [String]
    let formattedFolderNames: String?
    fileprivate let foldedNameUTF8: [UInt8]
    fileprivate let foldedIDUTF8: [UInt8]
    fileprivate let foldedFolderNamesUTF8: [[UInt8]]

    var id: UUID { item.id }
    var name: String { item.name }

    init(
        item: AppleShortcutItem,
        folderNames: [String] = [],
        locale: Locale = PluginRuntimeLocalization.locale
    ) {
        self.item = item
        self.folderNames = folderNames
        self.formattedFolderNames = folderNames.isEmpty
            ? nil
            : AppleShortcutsSettingsFormatting.joinedFolderNames(folderNames, locale: locale)
        self.foldedNameUTF8 = Array(
            AppleShortcutsSettingsFiltering.searchKey(for: item.name, locale: locale).utf8
        )
        self.foldedIDUTF8 = Array(item.id.uuidString.lowercased().utf8)
        self.foldedFolderNamesUTF8 = folderNames.map {
            Array(AppleShortcutsSettingsFiltering.searchKey(for: $0, locale: locale).utf8)
        }
    }
}

enum AppleShortcutsSettingsFiltering {
    static func searchKey(
        for text: String,
        locale: Locale = PluginRuntimeLocalization.locale
    ) -> String {
        text
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
            .precomposedStringWithCanonicalMapping
    }

    static func visibleRows(
        from rows: [AppleShortcutsDisplayRow],
        source: AppleShortcutsSource,
        searchText: String,
        folderIDsByShortcut: [UUID: Set<UUID>]? = nil,
        locale: Locale = PluginRuntimeLocalization.locale
    ) -> [AppleShortcutsDisplayRow] {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return switch source {
            case .all:
                rows
            case let .folder(id):
                rows.filter { row in
                    let folderIDs = folderIDsByShortcut.map { $0[row.id, default: []] } ?? row.item.folderIDs
                    return folderIDs.contains(id)
                }
            }
        }

        let foldedQueryUTF8 = Array(searchKey(for: trimmedQuery, locale: locale).utf8)
        let foldedIDQueryUTF8 = Array(trimmedQuery.lowercased().utf8)

        return rows.filter { row in
            if case let .folder(id) = source {
                let folderIDs = folderIDsByShortcut.map { $0[row.id, default: []] } ?? row.item.folderIDs
                guard folderIDs.contains(id) else { return false }
            }
            return containsUTF8(row.foldedNameUTF8, needle: foldedQueryUTF8)
                || containsUTF8(row.foldedIDUTF8, needle: foldedIDQueryUTF8)
                || row.foldedFolderNamesUTF8.contains(where: {
                    containsUTF8($0, needle: foldedQueryUTF8)
                })
        }
    }

    private static func containsUTF8(_ haystack: [UInt8], needle: [UInt8]) -> Bool {
        let needleCount = needle.count
        guard needleCount > 0, haystack.count >= needleCount else { return false }
        let firstByte = needle[0]
        let lastStartIndex = haystack.count - needleCount
        var index = 0
        while index <= lastStartIndex {
            if haystack[index] == firstByte {
                var offset = 1
                while offset < needleCount && haystack[index + offset] == needle[offset] {
                    offset += 1
                }
                if offset == needleCount {
                    return true
                }
            }
            index += 1
        }
        return false
    }
}

struct AppleShortcutsSettingsIndex: Equatable {
    let rows: [AppleShortcutsDisplayRow]
    let rowsByID: [UUID: AppleShortcutsDisplayRow]
    let locale: Locale

    init(
        discovery: AppleShortcutsDiscovery,
        locale: Locale = PluginRuntimeLocalization.locale
    ) {
        self.locale = locale
        let rows = discovery.shortcuts.map { item in
            let folderNames = item.folderIDs
                .compactMap { discovery.foldersByID[$0]?.name }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            return AppleShortcutsDisplayRow(
                item: item,
                folderNames: folderNames,
                locale: locale
            )
        }
        self.rows = rows
        self.rowsByID = Dictionary(
            rows.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    func row(for id: UUID) -> AppleShortcutsDisplayRow? {
        rowsByID[id]
    }

    func visibleRows(
        source: AppleShortcutsSource,
        searchText: String
    ) -> [AppleShortcutsDisplayRow] {
        AppleShortcutsSettingsFiltering.visibleRows(
            from: rows,
            source: source,
            searchText: searchText,
            locale: locale
        )
    }
}

enum AppleShortcutsSettingsFormatting {
    static func joinedFolderNames(
        _ names: [String],
        locale: Locale = PluginRuntimeLocalization.locale
    ) -> String {
        let formatter = ListFormatter()
        formatter.locale = locale
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }
}

enum AppleShortcutsSettingsRunDisposition: Equatable {
    case runImmediately
    case requireConfirmation

    static func resolve(policy: AppleShortcutPolicy) -> Self {
        policy.requiresConfirmation ? .requireConfirmation : .runImmediately
    }

    static func route(
        policy: AppleShortcutPolicy,
        requestConfirmation: () -> Void,
        run: () -> Void
    ) {
        switch resolve(policy: policy) {
        case .runImmediately: run()
        case .requireConfirmation: requestConfirmation()
        }
    }
}

@MainActor
final class AppleShortcutsSettingsSearchFocusController: ObservableObject {
    @Published private(set) var requestID: UInt = 0

    func requestFocus() {
        requestID &+= 1
    }
}

@MainActor
final class AppleShortcutsActionShortcutObserver: ObservableObject {
    @Published private(set) var revision: UInt = 0

    func notifyDidChange() {
        revision &+= 1
    }
}

struct AppleShortcutsSettingsView: View {
    let plugin: AppleShortcutsPlugin
    private let settingsContext: PluginSettingsContext
    @Environment(\.pluginSettingsSearchTarget) private var searchTarget
    @ObservedObject private var controller: AppleShortcutsController
    @ObservedObject private var store: AppleShortcutsStore
    @ObservedObject private var executionStore: AppleShortcutsExecutionStore
    @ObservedObject private var searchFocusController: AppleShortcutsSettingsSearchFocusController
    @ObservedObject private var actionShortcutObserver: AppleShortcutsActionShortcutObserver

    @FocusState private var isSearchFocused: Bool
    @State private var searchText = ""
    @State private var source: AppleShortcutsSource = .all
    @State private var selectedID: UUID?
    @State private var pendingRun: AppleShortcutsDisplayRow?
    @State private var indexedDiscovery: AppleShortcutsDiscovery
    @State private var catalog: AppleShortcutsSettingsIndex
    @State private var visibleRows: [AppleShortcutsDisplayRow]
    @State private var shortcutErrorMessage: String?

    init(
        plugin: AppleShortcutsPlugin,
        settingsContext: PluginSettingsContext = PluginSettingsContext(pluginID: "apple-shortcuts")
    ) {
        self.plugin = plugin
        self.settingsContext = settingsContext
        controller = plugin.controller
        store = plugin.store
        executionStore = plugin.controller.executionStore
        searchFocusController = plugin.settingsSearchFocusController
        actionShortcutObserver = plugin.actionShortcutObserver
        let initialDiscovery = plugin.controller.snapshot.discovery
        let initialCatalog = AppleShortcutsSettingsIndex(discovery: initialDiscovery)
        _indexedDiscovery = State(initialValue: initialDiscovery)
        _catalog = State(initialValue: initialCatalog)
        _visibleRows = State(initialValue: initialCatalog.rows)
    }

    var body: some View {
        let actionShortcutsByActionID = currentActionShortcutsByActionID

        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.section) {
            toolbar
            statusContent
            HSplitView {
                sourceSidebar
                    .frame(minWidth: 155, idealWidth: 190, maxWidth: 230)
                shortcutList(actionShortcutsByActionID: actionShortcutsByActionID)
                    .frame(minWidth: 280, idealWidth: 360)
                detailPane(actionShortcutsByActionID: actionShortcutsByActionID)
                    .frame(minWidth: 300, maxWidth: .infinity)
            }
            .pluginSettingsCardBackground(.standard)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert(item: $pendingRun) { row in
            Alert(
                title: Text(plugin.localizedFormat(
                    "settings.run.confirm.title",
                    defaultValue: "运行“%@”？",
                    row.name
                )),
                message: Text(plugin.localized(
                    "settings.run.confirm.message",
                    defaultValue: "此快捷指令将通过 Apple“快捷指令”运行，并可能访问其他应用或数据。"
                )),
                primaryButton: .default(Text(plugin.localized(
                    "settings.run.confirm.button",
                    defaultValue: "运行"
                ))) {
                    run(row)
                },
                secondaryButton: .cancel(Text(plugin.localized(
                    "common.cancel",
                    defaultValue: "取消"
                )))
            )
        }
        .onAppear {
            if indexedDiscovery != controller.snapshot.discovery {
                rebuildCatalog(from: controller.snapshot.discovery)
            } else {
                selectFirstVisibleIfNeeded()
            }
            handleSearchTarget(searchTarget)
            if searchFocusController.requestID > 0 {
                isSearchFocused = true
            }
        }
        .onChange(of: searchFocusController.requestID) { _, _ in
            isSearchFocused = true
        }
        .onChange(of: controller.snapshot.discovery) { _, newDiscovery in
            rebuildCatalog(from: newDiscovery)
        }
        .onChange(of: source) { _, _ in
            refreshVisibleRows()
        }
        .onChange(of: searchText) { _, _ in
            refreshVisibleRows()
        }
        .onChange(of: selectedID) { _, _ in
            shortcutErrorMessage = nil
        }
        .onChange(of: searchTarget) { _, newTarget in
            handleSearchTarget(newTarget)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            TextField(
                plugin.localized("settings.search", defaultValue: "搜索快捷指令"),
                text: $searchText
            )
            .textFieldStyle(.roundedBorder)
            .focused($isSearchFocused)
            .frame(minWidth: 160, idealWidth: 260, maxWidth: 360)

            Spacer()

            Text(plugin.localizedFormat(
                "settings.discovered.format",
                defaultValue: "%lld 个快捷指令",
                Int64(controller.snapshot.discovery.shortcuts.count)
            ))
            .font(PluginSettingsTheme.Typography.monospacedValue)
            .foregroundStyle(.secondary)

            Button {
                controller.refreshForSettings(force: true)
            } label: {
                Label(
                    controller.snapshot.isRefreshing
                        ? plugin.localized("settings.refreshing", defaultValue: "正在刷新")
                        : plugin.localized("settings.refresh", defaultValue: "刷新"),
                    systemImage: "arrow.clockwise"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(controller.snapshot.isRefreshing)
            .accessibilityIdentifier("apple-shortcuts-refresh")
        }
        .pluginSettingsSearchAnchor(
            pluginID: plugin.metadata.id,
            entryID: AppleShortcutsSettingsSearchEntryID.library
        )
    }

    @ViewBuilder
    private var statusContent: some View {
        if let loadError = store.loadError {
            statusBanner(
                loadError == "invalid-apple-shortcuts-settings"
                    ? plugin.localized("settings.invalid", defaultValue: "无法读取设置；原始数据已保留。")
                    : loadError,
                image: "exclamationmark.triangle.fill",
                color: .red
            )
        } else if let error = controller.snapshot.errorMessage {
            statusBanner(error, image: "exclamationmark.triangle.fill", color: .orange)
        } else if let message = controller.snapshot.operationMessage {
            statusBanner(message, image: "checkmark.circle.fill", color: .green)
        }
    }

    private var sourceSidebar: some View {
        List(selection: $source) {
            Label(plugin.localized("source.all", defaultValue: "全部快捷指令"), systemImage: "square.stack.3d.up")
                .tag(AppleShortcutsSource.all)
                .accessibilityIdentifier("apple-shortcuts-source-all")

            if !controller.snapshot.discovery.folders.isEmpty {
                Section(plugin.localized("source.folders", defaultValue: "文件夹")) {
                    ForEach(controller.snapshot.discovery.folders) { folder in
                        Label(folder.name, systemImage: "folder")
                            .tag(AppleShortcutsSource.folder(folder.id))
                            .accessibilityIdentifier("apple-shortcuts-source-folder-\(folder.id.uuidString)")
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .pluginSettingsSearchAnchor(
            pluginID: plugin.metadata.id,
            entryID: AppleShortcutsSettingsSearchEntryID.folders
        )
    }

    private func shortcutList(
        actionShortcutsByActionID: [String: PluginSettingsActionShortcutItem]
    ) -> some View {
        Group {
            if controller.snapshot.isRefreshing && controller.snapshot.lastSuccessfulRefresh == nil {
                ContentUnavailableView {
                    Label(plugin.localized("settings.loading", defaultValue: "正在读取快捷指令"), systemImage: "arrow.clockwise")
                } description: {
                    ProgressView()
                }
            } else if visibleRows.isEmpty {
                ContentUnavailableView(
                    emptyTitle,
                    systemImage: hasActiveSearchQuery ? "magnifyingglass" : "square.stack.3d.up",
                    description: Text(emptyDescription)
                )
            } else {
                List(visibleRows, selection: $selectedID) { row in
                    shortcutRow(row, actionShortcut: actionShortcutsByActionID[row.item.actionID])
                        .tag(row.id)
                }
                .listStyle(.inset)
            }
        }
    }

    private func shortcutRow(
        _ row: AppleShortcutsDisplayRow,
        actionShortcut: PluginSettingsActionShortcutItem?
    ) -> some View {
        HStack(spacing: 10) {
            AppleShortcutIcon(
                shortcutID: row.id,
                color: row.item.visualMetadata?.color,
                iconData: controller.cachedIconData(for: row.id),
                size: 30,
                requestIcon: controller.requestIcon
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(PluginSettingsTheme.Typography.rowTitle)
                    .lineLimit(1)
                if let formattedFolderNames = row.formattedFolderNames {
                    Text(formattedFolderNames)
                        .font(PluginSettingsTheme.Typography.rowDescription)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if let actionShortcut,
               actionShortcut.canClear,
               !actionShortcut.bindingText.isEmpty {
                Text(actionShortcut.bindingText)
                    .font(PluginSettingsTheme.Typography.monospacedValue)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        PluginSettingsTheme.Palette.keycapBackground,
                        in: RoundedRectangle(
                            cornerRadius: PluginSettingsTheme.Radius.field,
                            style: .continuous
                        )
                    )
                    .overlay {
                        RoundedRectangle(
                            cornerRadius: PluginSettingsTheme.Radius.field,
                            style: .continuous
                        )
                        .strokeBorder(
                            PluginSettingsTheme.Palette.cardBorder,
                            lineWidth: PluginSettingsTheme.Stroke.hairline
                        )
                    }
                    .lineLimit(1)
                    .fixedSize()
            }
            if controller.isRunning(row.id) {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func detailPane(
        actionShortcutsByActionID: [String: PluginSettingsActionShortcutItem]
    ) -> some View {
        if let selectedID,
           let row = catalog.row(for: selectedID) {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.section) {
                        HStack(alignment: .top, spacing: 14) {
                            AppleShortcutIcon(
                                shortcutID: row.id,
                                color: row.item.visualMetadata?.color,
                                iconData: controller.cachedIconData(for: row.id),
                                size: 56,
                                requestIcon: controller.requestIcon
                            )
                            VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                                Text(row.name)
                                    .font(PluginSettingsTheme.Typography.pageTitle)
                                    .textSelection(.enabled)
                                Text(row.id.uuidString.lowercased())
                                    .font(PluginSettingsTheme.Typography.monospacedValue)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                if let formattedFolderNames = row.formattedFolderNames {
                                    Text(plugin.localizedFormat(
                                        "source.folders.format",
                                        defaultValue: "文件夹：%@",
                                        formattedFolderNames
                                    ))
                                    .font(PluginSettingsTheme.Typography.rowDescription)
                                    .foregroundStyle(.secondary)
                                }
                            }
                        }

                        HStack(spacing: PluginSettingsTheme.Spacing.rowContentControl) {
                            Button {
                                requestRun(row)
                            } label: {
                                Label(plugin.localized("run.test", defaultValue: "运行"), systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(controller.isRunning(row.id))

                            Button {
                                controller.openInShortcuts(row.id)
                            } label: {
                                Label(plugin.localized("view.open", defaultValue: "在“快捷指令”中打开"), systemImage: "arrow.up.forward.app")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        policySection(for: row)
                        shortcutSection(
                            for: row,
                            shortcutItem: actionShortcutsByActionID[row.item.actionID]
                        )

                        if let record = executionStore.record(for: row.id) {
                            executionResult(record)
                        }
                    }
                    .padding(PluginSettingsTheme.Spacing.section)
                }
                .onAppear {
                    scrollDetailIfNeeded(searchTarget, using: scrollProxy)
                }
                .onChange(of: searchTarget) { _, newTarget in
                    scrollDetailIfNeeded(newTarget, using: scrollProxy)
                }
            }
        } else {
            ContentUnavailableView(
                plugin.localized("detail.empty", defaultValue: "选择一个快捷指令"),
                systemImage: "cursorarrow.click.2"
            )
        }
    }

    private func policySection(for row: AppleShortcutsDisplayRow) -> some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.sectionHeaderContent) {
            Label(plugin.localized("detail.sources", defaultValue: "运行设置"), systemImage: "slider.horizontal.3")
                .font(PluginSettingsTheme.Typography.sectionTitle)
                .foregroundStyle(.secondary)

            Toggle(isOn: Binding(
                get: { store.policy(for: row.id).requiresConfirmation },
                set: { present(store.setRequiresConfirmation($0, for: row.id)) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(plugin.localized("policy.confirm.title", defaultValue: "运行前确认"))
                    Text(plugin.localized("policy.confirm.description", defaultValue: "运行前显示确认提示。"))
                        .font(PluginSettingsTheme.Typography.rowDescription)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

        }
        .padding(PluginSettingsTheme.Spacing.rowHorizontal)
        .padding(.vertical, PluginSettingsTheme.Spacing.rowVertical)
        .pluginSettingsCardBackground(.recessed)
        .pluginSettingsSearchAnchor(
            pluginID: plugin.metadata.id,
            entryID: AppleShortcutsSettingsSearchEntryID.runSettings
        )
    }

    private func shortcutSection(
        for row: AppleShortcutsDisplayRow,
        shortcutItem: PluginSettingsActionShortcutItem?
    ) -> some View {
        let actionID = row.item.actionID

        return VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.sectionHeaderContent) {
            Label(
                plugin.localized("detail.shortcut.section", defaultValue: "全局快捷键"),
                systemImage: "command"
            )
            .font(PluginSettingsTheme.Typography.sectionTitle)
            .foregroundStyle(.secondary)

            if let shortcutItem {
                PluginSettingsItem(
                    title: plugin.localized("detail.shortcut.title", defaultValue: "运行快捷键"),
                    description: plugin.localized(
                        "detail.shortcut.description",
                        defaultValue: "按下此全局快捷键即可运行所选快捷指令。"
                    ),
                    systemImage: "keyboard"
                ) {
                    PluginSettingsShortcutRecorderControl(
                        title: shortcutItem.title,
                        displayText: shortcutItem.bindingText,
                        canAssign: shortcutItem.canAssign,
                        canClear: shortcutItem.canClear,
                        clearTitle: plugin.localized("detail.shortcut.clear", defaultValue: "清除快捷键"),
                        onRecord: { binding in
                            recordActionShortcut(binding, for: actionID)
                        },
                        onBeginRecording: {
                            shortcutErrorMessage = nil
                        },
                        onClear: {
                            clearActionShortcut(for: actionID)
                        }
                    )
                }

                if let shortcutErrorMessage {
                    Text(shortcutErrorMessage)
                        .font(PluginSettingsTheme.Typography.rowDescription)
                        .foregroundStyle(.red)
                }
            } else {
                Text(plugin.localized(
                    "detail.shortcut.unavailable",
                    defaultValue: "此快捷指令当前无法分配快捷键。"
                ))
                .font(PluginSettingsTheme.Typography.rowDescription)
                .foregroundStyle(.secondary)
            }
        }
        .padding(PluginSettingsTheme.Spacing.rowHorizontal)
        .padding(.vertical, PluginSettingsTheme.Spacing.rowVertical)
        .pluginSettingsCardBackground(.recessed)
        .pluginSettingsSearchAnchor(
            pluginID: plugin.metadata.id,
            entryID: AppleShortcutsSettingsSearchEntryID.globalShortcut
        )
    }

    private func executionResult(_ record: AppleShortcutRunRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(runStatusTitle(record.status), systemImage: runStatusImage(record.status))
                .font(PluginSettingsTheme.Typography.sectionTitle)
            let capturedOutput = record.status == .failed
                ? (record.standardError.appleShortcutsNilIfEmpty
                    ?? record.standardOutput.appleShortcutsNilIfEmpty)
                : (record.standardOutput.appleShortcutsNilIfEmpty
                    ?? record.standardError.appleShortcutsNilIfEmpty)
            if let output = capturedOutput ?? record.message {
                Text(output)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .pluginSettingsCardBackground(.recessed)
            }
        }
    }

    private var hasActiveSearchQuery: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var emptyTitle: String {
        hasActiveSearchQuery
            ? plugin.localized("empty.search", defaultValue: "没有匹配项")
            : plugin.localized("empty.library", defaultValue: "没有快捷指令")
    }

    private var emptyDescription: String {
        hasActiveSearchQuery
            ? plugin.localized("empty.search.description", defaultValue: "请尝试其他搜索内容。")
            : plugin.localized("empty.library.description", defaultValue: "请先在 Apple“快捷指令”中创建快捷指令，然后刷新。")
    }

    private var currentActionShortcutsByActionID: [String: PluginSettingsActionShortcutItem] {
        _ = actionShortcutObserver.revision
        return plugin.actionShortcutItemsByActionID(fallback: settingsContext)
    }

    private func rebuildCatalog(from discovery: AppleShortcutsDiscovery) {
        indexedDiscovery = discovery
        catalog = AppleShortcutsSettingsIndex(discovery: discovery)
        refreshVisibleRows()
    }

    private func refreshVisibleRows() {
        visibleRows = catalog.visibleRows(source: source, searchText: searchText)
        selectFirstVisibleIfNeeded()
    }

    private func recordActionShortcut(
        _ binding: ShortcutBinding,
        for actionID: String
    ) -> PluginShortcutRecordingResult {
        let context = plugin.resolvedActionShortcutContext(fallback: settingsContext)
        let result = context.recordActionShortcut(binding, for: actionID)
        switch result {
        case .accepted:
            shortcutErrorMessage = nil
        case let .rejected(message):
            shortcutErrorMessage = message
        }
        return result
    }

    private func clearActionShortcut(for actionID: String) {
        let context = plugin.resolvedActionShortcutContext(fallback: settingsContext)
        context.clearActionShortcut(for: actionID)
        shortcutErrorMessage = nil
    }

    private func handleSearchTarget(_ target: PluginSettingsSearchTarget?) {
        guard let target, target.pluginID == plugin.metadata.id else { return }
        if target.entryID == AppleShortcutsSettingsSearchEntryID.library {
            isSearchFocused = true
        } else if target.entryID == AppleShortcutsSettingsSearchEntryID.runSettings
            || target.entryID == AppleShortcutsSettingsSearchEntryID.globalShortcut
        {
            if visibleRows.isEmpty && !catalog.rows.isEmpty {
                searchText = ""
                source = .all
                visibleRows = catalog.rows
            }
            selectFirstVisibleIfNeeded()
        }
    }

    private func scrollDetailIfNeeded(
        _ target: PluginSettingsSearchTarget?,
        using proxy: ScrollViewProxy
    ) {
        guard let target,
              target.pluginID == plugin.metadata.id,
              target.entryID == AppleShortcutsSettingsSearchEntryID.runSettings
                || target.entryID == AppleShortcutsSettingsSearchEntryID.globalShortcut
        else { return }
        proxy.scrollTo(target.scrollID, anchor: .center)
    }

    private func requestRun(_ row: AppleShortcutsDisplayRow) {
        AppleShortcutsSettingsRunDisposition.route(
            policy: store.policy(for: row.id),
            requestConfirmation: { pendingRun = row },
            run: { run(row) }
        )
    }

    private func run(_ row: AppleShortcutsDisplayRow) {
        switch controller.startExecution(shortcutID: row.id, name: row.name) {
        case let .success(run):
            Task { @MainActor in
                _ = await controller.waitForExecution(run, shortcutID: row.id)
            }
        case let .failure(error):
            controller.presentExecutionStartError(error)
        }
    }

    private func present(_ result: Result<Void, AppleShortcutsStoreError>) {
        if case let .failure(error) = result {
            controller.presentStoreError(error)
        }
    }

    private func selectFirstVisibleIfNeeded() {
        guard selectedID == nil || !visibleRows.contains(where: { $0.id == selectedID }) else { return }
        selectedID = visibleRows.first?.id
    }

    private func statusBanner(_ text: String, image: String, color: Color) -> some View {
        Label(text, systemImage: image)
            .font(PluginSettingsTheme.Typography.rowDescription)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, PluginSettingsTheme.Spacing.rowHorizontal)
            .padding(.vertical, PluginSettingsTheme.Spacing.rowVertical)
            .pluginSettingsCardBackground(.standard)
    }

    private func runStatusTitle(_ status: AppleShortcutRunStatus) -> String {
        switch status {
        case .running: plugin.localized("run.running", defaultValue: "正在运行")
        case .succeeded: plugin.localized("run.succeeded", defaultValue: "已完成")
        case .failed: plugin.localized("run.failed.status", defaultValue: "失败")
        case .cancelled: plugin.localized("run.cancelled", defaultValue: "已取消")
        }
    }

    private func runStatusImage(_ status: AppleShortcutRunStatus) -> String {
        switch status {
        case .running: "progress.indicator"
        case .succeeded: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle.fill"
        }
    }
}

private struct AppleShortcutIcon: View {
    let shortcutID: UUID
    let color: AppleShortcutVisualMetadata.Color?
    let iconData: Data?
    let size: CGFloat
    let requestIcon: (UUID) -> Void

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                .fill(fillColor)
            if let iconData, let icon = NSImage(data: iconData) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(size * 0.06)
            } else {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: size * 0.48, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: iconData == nil) {
            guard color != nil else { return }
            requestIcon(shortcutID)
        }
    }

    private var fillColor: Color {
        guard let color else { return .purple }
        return Color(
            red: color.red.clamped(to: 0 ... 1),
            green: color.green.clamped(to: 0 ... 1),
            blue: color.blue.clamped(to: 0 ... 1)
        )
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
