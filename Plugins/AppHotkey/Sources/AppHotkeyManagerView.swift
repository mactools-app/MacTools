import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MacToolsPluginKit

@MainActor
final class AppHotkeySettingsSearchFocusController: ObservableObject {
    @Published private(set) var requestID: UInt = 0
    private var consumedRequestID: UInt = 0

    func requestFocus() {
        requestID &+= 1
    }

    func consumePendingFocusRequest() -> Bool {
        guard consumedRequestID != requestID else { return false }
        consumedRequestID = requestID
        return true
    }

    func clearPendingFocusRequest() {
        consumedRequestID = requestID
    }
}

enum AppHotkeySearchFilter {
    static func filter(_ entries: [AppShortcutEntry], query: String) -> [AppShortcutEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        return entries.filter { entry in
            let candidates: [String] = [
                entry.displayName,
                entry.bundleURL?.path(percentEncoded: false),
            ].compactMap { $0 }
            return candidates.contains { $0.localizedCaseInsensitiveContains(trimmed) }
        }
    }
}

// MARK: - Manager View

struct AppHotkeyManagerView: View {
    let pluginID: String
    @ObservedObject var store: AppHotkeyStore
    let localization: PluginLocalization
    @ObservedObject var searchFocusController: AppHotkeySettingsSearchFocusController
    let onUpdate: () -> Void

    @Environment(\.pluginSettingsSearchTarget) private var activeSearchTarget
    @State private var searchQuery = ""
    @State private var isShowingSearchField = false
    @FocusState private var isSearchFieldFocused: Bool

    private var filteredEntries: [AppShortcutEntry] {
        AppHotkeySearchFilter.filter(store.entries, query: searchQuery)
    }

    var body: some View {
        VStack(spacing: 0) {
            if store.entries.isEmpty {
                emptyView
            } else {
                populatedView
            }
        }
        .overlay(alignment: .top) {
            ZStack(alignment: .top) {
                Color.clear
                    .frame(height: 44)
                    .pluginSettingsSearchAnchor(
                        pluginID: pluginID,
                        entryID: AppHotkeySettingsSearchEntryID.bindings
                    )
                Color.clear
                    .frame(height: 44)
                    .pluginSettingsSearchAnchor(
                        pluginID: pluginID,
                        entryID: AppHotkeySettingsSearchEntryID.addApp
                    )
                Color.clear
                    .frame(height: 44)
                    .pluginSettingsSearchAnchor(
                        pluginID: pluginID,
                        entryID: AppHotkeySettingsSearchEntryID.launchBehavior
                    )
            }
            .allowsHitTesting(false)
        }
        .onAppear {
            focusSearchIfRequested()
        }
        .onChange(of: searchFocusController.requestID) {
            focusSearchIfRequested()
        }
        .onChange(of: activeSearchTarget) { _, target in
            revealSearchTargetIfNeeded(target)
        }
        .onChange(of: store.entries.isEmpty) { _, isEmpty in
            guard isEmpty else { return }
            searchQuery = ""
            isShowingSearchField = false
            isSearchFieldFocused = false
            searchFocusController.clearPendingFocusRequest()
        }
    }

    private var populatedView: some View {
        let visibleEntries = filteredEntries
        return VStack(spacing: 0) {
            if isShowingSearchField {
                searchField
                PluginSettingsListDivider()
            }

            if visibleEntries.isEmpty {
                noMatchesView
            } else {
                entryList(visibleEntries)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(
                localization.string(
                    "settings.search.placeholder",
                    defaultValue: "搜索已配置应用"
                ),
                text: $searchQuery
            )
            .textFieldStyle(.plain)
            .focused($isSearchFieldFocused)
            .accessibilityIdentifier("mactools.app-hotkey.bindings-search")
            .onExitCommand {
                dismissSearch()
            }

            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                    isSearchFieldFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(localization.string(
                    "settings.search.clear",
                    defaultValue: "清除搜索"
                ))
                .accessibilityLabel(Text(localization.string(
                    "settings.search.clear",
                    defaultValue: "清除搜索"
                )))
            }
        }
        .pluginSettingsListRowPadding(interactive: true)
        .background(
            PluginSettingsTheme.Palette.fieldBackground,
            in: RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.control, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.control, style: .continuous)
                .strokeBorder(
                    PluginSettingsTheme.Palette.separator,
                    lineWidth: PluginSettingsTheme.Stroke.hairline
                )
                .allowsHitTesting(false)
        }
        .padding(.horizontal, PluginSettingsTheme.Spacing.rowHorizontal)
        .padding(.vertical, PluginSettingsTheme.Spacing.rowVertical)
        .onAppear {
            isSearchFieldFocused = true
        }
    }

    private var noMatchesView: some View {
        HStack {
            Spacer()
            VStack(spacing: PluginSettingsTheme.Spacing.rowContentControl) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: PluginSettingsTheme.Size.emptyStateIcon))
                    .foregroundStyle(.secondary)
                Text(localization.string("settings.search.noMatches", defaultValue: "没有匹配的应用"))
                    .font(PluginSettingsTheme.Typography.pageDescription)
                    .foregroundStyle(.secondary)
                Button {
                    searchQuery = ""
                    isSearchFieldFocused = true
                } label: {
                    Text(localization.string("settings.search.clear", defaultValue: "清除搜索"))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.vertical, PluginSettingsTheme.Spacing.pagePadding)
            Spacer()
        }
    }

    private var emptyView: some View {
        HStack {
            Spacer()
            VStack(spacing: 8) {
                Image(systemName: "keyboard")
                    .font(.system(size: PluginSettingsTheme.Size.emptyStateIcon))
                    .foregroundStyle(.secondary)
                Text(localization.string("settings.empty", defaultValue: "点击「添加」选择应用并绑定快捷键"))
                    .font(PluginSettingsTheme.Typography.pageDescription)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, PluginSettingsTheme.Spacing.pagePadding)
            Spacer()
        }
    }

    private func entryList(_ entries: [AppShortcutEntry]) -> some View {
        VStack(spacing: 0) {
            ForEach(entries) { entry in
                AppShortcutEntryRow(
                    entry: entry,
                    localization: localization,
                    onDelete: {
                        store.deleteEntry(id: entry.id)
                        onUpdate()
                    }
                )
                .pluginSettingsSearchAnchor(
                    pluginID: pluginID,
                    entryID: AppHotkeySettingsSearchEntryID.entry(entry.id)
                )
                if entry.id != entries.last?.id {
                    PluginSettingsListDivider()
                }
            }
        }
    }

    private func focusSearchIfRequested() {
        guard searchFocusController.consumePendingFocusRequest() else {
            return
        }
        guard !store.entries.isEmpty else {
            return
        }
        isShowingSearchField = true
        isSearchFieldFocused = true
    }

    private func dismissSearch() {
        searchQuery = ""
        isShowingSearchField = false
        isSearchFieldFocused = false
    }

    private func revealSearchTargetIfNeeded(_ target: PluginSettingsSearchTarget?) {
        guard let target, target.pluginID == pluginID, !searchQuery.isEmpty else {
            return
        }
        let targetIsConfiguredEntry = store.entries.contains {
            AppHotkeySettingsSearchEntryID.entry($0.id) == target.entryID
        }
        let targetIsCurrentlyVisible = filteredEntries.contains {
            AppHotkeySettingsSearchEntryID.entry($0.id) == target.entryID
        }
        if targetIsConfiguredEntry && !targetIsCurrentlyVisible {
            searchQuery = ""
        }
    }

    // MARK: Actions

    static func addApp(
        store: AppHotkeyStore,
        localization: PluginLocalization,
        onUpdate: () -> Void
    ) {
        let panel = NSOpenPanel()
        panel.title = localization.string("openPanel.title", defaultValue: "选择应用")
        panel.message = localization.string("openPanel.message", defaultValue: "选择要绑定快捷键的应用")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        PluginPresentationSafety.prepareForWindowOrdering()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Bundle(url: url) != nil else { return }

        let displayName = url.deletingPathExtension().lastPathComponent
        let entry = AppShortcutEntry(bundleURL: url, displayName: displayName)
        store.addEntry(entry)
        onUpdate()
    }
}

// MARK: - Entry Row

private struct AppShortcutEntryRow: View {
    private enum Layout {
        static let summaryMinWidth: CGFloat = 220
    }

    let entry: AppShortcutEntry
    let localization: PluginLocalization
    let onDelete: () -> Void

    private var appIcon: NSImage {
        guard let url = entry.bundleURL else {
            return NSWorkspace.shared.icon(forFile: "/Applications")
        }
        return NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
    }

    private var subtitle: String {
        guard let url = entry.bundleURL else {
            return localization.string("settings.pathUnavailable", defaultValue: "应用路径不可用")
        }

        return url.path(percentEncoded: false)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
                appSummary
                    .frame(minWidth: Layout.summaryMinWidth)
                rowActions
            }

            VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
                appSummary
                rowActions
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .pluginSettingsListRowPadding()
    }

    private var appSummary: some View {
        HStack(alignment: .center, spacing: PluginSettingsTheme.Spacing.controlCluster) {
            Image(nsImage: appIcon)
                .resizable()
                .frame(width: PluginSettingsTheme.Size.rowIcon, height: PluginSettingsTheme.Size.rowIcon)

            VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                Text(entry.displayName)
                    .font(PluginSettingsTheme.Typography.emphasizedRowTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(subtitle)
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rowActions: some View {
        HStack(alignment: .center, spacing: PluginSettingsTheme.Spacing.controlCluster) {
            Text(localization.string("settings.configureInActions", defaultValue: "前往“操作与快捷键”设置"))
                .font(PluginSettingsTheme.Typography.rowDescription)
                .foregroundStyle(.secondary)

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .pluginSettingsRowIconStyle(.red.opacity(0.8))
            }
            .buttonStyle(.plain)
            .help(localization.string("settings.deleteBinding", defaultValue: "删除此绑定"))
        }
    }
}
