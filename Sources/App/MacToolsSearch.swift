import Foundation
import MacToolsPluginKit

enum MacToolsSearchResultKind: CaseIterable, Hashable {
    case navigation
    case setting
    case command

    var title: String {
        switch self {
        case .navigation:
            return AppL10n.search("search.group.navigation", defaultValue: "导航")
        case .setting:
            return AppL10n.search("search.group.settings", defaultValue: "设置")
        case .command:
            return AppL10n.search("search.group.commands", defaultValue: "命令")
        }
    }

    var actionTitle: String {
        switch self {
        case .navigation:
            return AppL10n.search("search.action.open", defaultValue: "打开")
        case .setting:
            return AppL10n.search("search.action.goTo", defaultValue: "前往")
        case .command:
            return AppL10n.search("search.action.run", defaultValue: "执行")
        }
    }
}

enum MacToolsSearchAction: Hashable {
    case navigate(
        destination: SettingsNavigationDestination,
        target: SettingsSearchRevealTarget?
    )
    case executeAction(ActionReference)
    case collectActionInput(ActionInputItem)
    case pluginCommand(
        pluginID: String,
        expectedDefinition: PluginCommandDefinition
    )
    case appHostCommand(expectedDefinition: AppHostCommandDefinition)
}

enum MacToolsSearchResultRole: Hashable {
    case standard
    case marketplaceCapability
}

struct MacToolsSearchResult: Identifiable, Hashable {
    let id: String
    let kind: MacToolsSearchResultKind
    let title: String
    let subtitle: String
    let detail: String
    let keywords: [String]
    let systemImage: String
    let action: MacToolsSearchAction
    let confirmation: MacToolsCommandConfirmation?
    let suggestionPriority: Int?
    var role: MacToolsSearchResultRole = .standard

    // The public ID of a parameterized action contains its position in the catalog.
    // Keep the selection and recorder attached to the action when that order changes.
    enum RowIdentity: Hashable {
        case action(ActionReference)
        case item(String)
    }

    var rowIdentity: RowIdentity {
        if case let .executeAction(reference) = action { return .action(reference) }
        return .item(id)
    }

    // Catalog positions, shortcut keywords and availability hints can change while
    // the same command is visible. The executor checks availability at invocation.
    func hasSameActivationTarget(as other: Self) -> Bool {
        guard case .executeAction = action else { return self == other }
        return action == other.action && title == other.title && subtitle == other.subtitle
            && confirmation == other.confirmation
    }

    var accessibilityLabel: String {
        [title, subtitle, kind.title].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    static func normalize(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum MacToolsSearchResultID {
    static func action(
        reference: ActionReference,
        catalogIndex: Int
    ) -> String {
        if reference.parameters.entries.isEmpty {
            return "action.parameterless.\(reference.key.id)"
        }
        return "action.parameterized.\(reference.key.id).\(catalogIndex)"
    }
}

enum MacToolsSearchSupportingText {
    static func actionSubtitle(
        ownerTitle: String,
        catalogSubtitle: String?
    ) -> String {
        guard let catalogSubtitle else { return ownerTitle }
        let trimmedSubtitle = catalogSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSubtitle.isEmpty,
            MacToolsSearchResult.normalize(trimmedSubtitle)
                != MacToolsSearchResult.normalize(ownerTitle) else {
            return ownerTitle
        }
        return "\(ownerTitle) · \(trimmedSubtitle)"
    }
}

struct MacToolsSearchIndex {
    let items: [MacToolsSearchResult]
    private let indexedItems: [IndexedItem]
    private let suggestions: [MacToolsSearchResult]

    init(items: [MacToolsSearchResult]) {
        self.items = items
        self.indexedItems = items.map { IndexedItem(SearchText($0)) }
        self.suggestions = items
            .filter { $0.suggestionPriority != nil }
            .sorted(by: Self.suggestionOrder)
    }

    @MainActor
    init(preparing items: [MacToolsSearchResult]) async throws {
        // Only immutable strings leave the main actor. Actions and plugin definitions stay here.
        try Task.checkCancellation()
        let text = items.map(SearchText.init)
        self.items = items
        let worker = Task.detached(priority: .utility) {
            try text.map { item in
                try Task.checkCancellation()
                return IndexedItem(item)
            }
        }
        self.indexedItems = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        self.suggestions = items
            .filter { $0.suggestionPriority != nil }
            .sorted(by: Self.suggestionOrder)
    }

    func results(
        matching query: String,
        recentReferences: [ActionReference] = []
    ) -> [MacToolsSearchResult] {
        let normalizedQuery = MacToolsSearchResult.normalize(query)
        guard !normalizedQuery.isEmpty else {
            return suggestions
        }

        let tokens = normalizedQuery
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        let isSingleToken = tokens.count == 1

        let recencyByReference = Dictionary(
            recentReferences.enumerated().map { index, reference in
                (reference, recentReferences.count - index)
            },
            uniquingKeysWith: max
        )

        return indexedItems.indices
            .compactMap { position -> RankedItem? in
                let item = indexedItems[position]
                if isSingleToken {
                    guard item.haystack.contains(normalizedQuery) else {
                        return nil
                    }
                } else {
                    guard tokens.allSatisfy(item.haystack.contains) else {
                        return nil
                    }
                }

                let result = items[position]
                let recency: Int
                if case let .executeAction(reference) = result.action {
                    recency = recencyByReference[reference] ?? 0
                } else {
                    recency = 0
                }
                let (tier, score) = rankAndScore(
                    item,
                    role: result.role,
                    query: normalizedQuery,
                    tokens: tokens,
                    isSingleToken: isSingleToken
                )
                return RankedItem(
                    result: result,
                    tier: tier,
                    score: score,
                    recency: recency
                )
            }
            .sorted { lhs, rhs in
                if lhs.tier != rhs.tier {
                    return lhs.tier.rawValue > rhs.tier.rawValue
                }
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                if lhs.recency != rhs.recency {
                    return lhs.recency > rhs.recency
                }

                if lhs.result.kind != rhs.result.kind {
                    return kindOrder(lhs.result.kind) < kindOrder(rhs.result.kind)
                }

                if lhs.result.title != rhs.result.title {
                    let titleOrder = lhs.result.title.localizedStandardCompare(rhs.result.title)
                    if titleOrder != .orderedSame {
                        return titleOrder == .orderedAscending
                    }
                }
                return lhs.result.id < rhs.result.id
            }
            .map(\.result)
    }

    private func rankAndScore(
        _ item: IndexedItem,
        role: MacToolsSearchResultRole,
        query: String,
        tokens: [String],
        isSingleToken: Bool
    ) -> (MatchTier, Int) {
        let titleEquals = item.normalizedTitle == query
        let titleHasPrefix = titleEquals || item.normalizedTitle.hasPrefix(query)
        let titleContains = titleHasPrefix || item.normalizedTitle.contains(query)

        var score = 0
        if titleEquals {
            score += 1_000
        } else if titleHasPrefix {
            score += 700
        } else if titleContains {
            score += 500
        }

        let matchesKeywords: Bool
        let allTokensInTitle: Bool

        if isSingleToken {
            if titleContains {
                score += 180
            }
            if !item.normalizedSubtitle.isEmpty, item.normalizedSubtitle.contains(query) {
                score += 90
            }
            if !item.normalizedDetail.isEmpty, item.normalizedDetail.contains(query) {
                score += 50
            }
            matchesKeywords = !item.normalizedKeywords.isEmpty
                && item.normalizedKeywords.contains(query)
            if matchesKeywords {
                score += 30
            }
            allTokensInTitle = titleContains
        } else {
            var titleHits = 0
            var keywordHits = 0
            let hasTitle = !item.normalizedTitle.isEmpty
            let hasSubtitle = !item.normalizedSubtitle.isEmpty
            let hasDetail = !item.normalizedDetail.isEmpty
            let hasKeywords = !item.normalizedKeywords.isEmpty
            for token in tokens {
                if hasTitle, item.normalizedTitle.contains(token) {
                    score += 180
                    titleHits += 1
                }
                if hasSubtitle, item.normalizedSubtitle.contains(token) {
                    score += 90
                }
                if hasDetail, item.normalizedDetail.contains(token) {
                    score += 50
                }
                if hasKeywords, item.normalizedKeywords.contains(token) {
                    score += 30
                    keywordHits += 1
                }
            }
            allTokensInTitle = titleContains || titleHits == tokens.count
            matchesKeywords = keywordHits == tokens.count
                || (hasKeywords && item.normalizedKeywords.contains(query))
        }

        let tier: MatchTier
        if role == .marketplaceCapability, allTokensInTitle {
            tier = .keyword
        } else if titleEquals {
            tier = .exactTitle
        } else if titleHasPrefix {
            tier = .titlePrefix
        } else if allTokensInTitle {
            tier = .title
        } else if matchesKeywords {
            tier = .keyword
        } else {
            tier = .supportingText
        }

        return (tier, score)
    }

    fileprivate static func suggestionOrder(
        _ lhs: MacToolsSearchResult,
        _ rhs: MacToolsSearchResult
    ) -> Bool {
        let lhsPriority = lhs.suggestionPriority ?? .max
        let rhsPriority = rhs.suggestionPriority ?? .max
        if lhsPriority != rhsPriority {
            return lhsPriority < rhsPriority
        }

        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    private func kindOrder(_ kind: MacToolsSearchResultKind) -> Int {
        switch kind {
        case .navigation: 0
        case .setting: 1
        case .command: 2
        }
    }

    private struct SearchText: Sendable {
        let title: String
        let subtitle: String
        let detail: String
        let keywords: [String]

        init(_ result: MacToolsSearchResult) {
            title = result.title
            subtitle = result.subtitle
            detail = result.detail
            keywords = result.keywords
        }
    }

    private struct IndexedItem: Sendable {
        let normalizedTitle: String
        let normalizedSubtitle: String
        let normalizedDetail: String
        let normalizedKeywords: String
        let haystack: String

        init(_ text: SearchText) {
            normalizedTitle = MacToolsSearchResult.normalize(text.title)
            normalizedSubtitle = MacToolsSearchResult.normalize(text.subtitle)
            normalizedDetail = MacToolsSearchResult.normalize(text.detail)
            normalizedKeywords = MacToolsSearchResult.normalize(text.keywords.joined(separator: " "))
            haystack = [
                normalizedTitle,
                normalizedSubtitle,
                normalizedDetail,
                normalizedKeywords
            ].joined(separator: " ")
        }
    }

    private enum MatchTier: Int {
        case supportingText = 1
        case keyword = 2
        case title = 3
        case titlePrefix = 4
        case exactTitle = 5
    }

    private struct RankedItem {
        let result: MacToolsSearchResult
        let tier: MatchTier
        let score: Int
        let recency: Int
    }
}

enum MacToolsSearchSectionKind: Hashable {
    case recent
    case suggested
    case results

    var title: String? {
        switch self {
        case .recent:
            AppL10n.search("search.group.recent", defaultValue: "最近操作")
        case .suggested:
            AppL10n.search("search.group.suggested", defaultValue: "建议")
        case .results:
            nil
        }
    }
}

struct MacToolsSearchSection: Identifiable, Hashable {
    var id: MacToolsSearchSectionKind { kind }

    let kind: MacToolsSearchSectionKind
    let results: [MacToolsSearchResult]
}

struct MacToolsSearchPresentation {
    struct Row: Identifiable {
        // A recent command can reappear in the results with a different number and selection.
        // LazyVStack must not reuse its previous section's rendered row.
        struct ID: Hashable {
            let section: MacToolsSearchSectionKind
            let resultID: MacToolsSearchResult.RowIdentity
        }

        let id: ID
        let result: MacToolsSearchResult
        let isSelected: Bool
        let quickSelectionNumber: Int?
    }

    let sections: [MacToolsSearchSection]
    let results: [MacToolsSearchResult]
    private(set) var selectedIndex: Int?

    init(sections: [MacToolsSearchSection], preserving previous: Self? = nil) {
        self.sections = sections
        let results = sections.count == 1 ? sections[0].results : sections.flatMap(\.results)
        self.results = results
        let selectedID = previous?.selectedResult?.rowIdentity
        selectedIndex = selectedID.flatMap { id in
            results.firstIndex { $0.rowIdentity == id }
        } ?? results.indices.first
    }

    var selectedResult: MacToolsSearchResult? {
        selectedIndex.map { results[$0] }
    }

    var selectedRowID: Row.ID? {
        guard let selectedIndex,
              let section = sections.last(where: { offset(of: $0) <= selectedIndex }) else {
            return nil
        }
        return Row.ID(section: section.kind, resultID: results[selectedIndex].rowIdentity)
    }

    private func offset(of section: MacToolsSearchSection) -> Int {
        sections.prefix { $0.kind != section.kind }.reduce(0) { $0 + $1.results.count }
    }

    mutating func select(at index: Int) {
        guard results.indices.contains(index) else { return }
        selectedIndex = index
    }

    mutating func moveSelection(by offset: Int, displayed: inout Self) -> MacToolsSearchResult? {
        guard let start = displayed.selectedIndex else { return nil }
        let count = displayed.results.count
        let next = (start + offset + count) % count
        // Keep successive keys in the displayed order. If the target vanished,
        // Return must still refer to it so the previous row cannot run instead.
        displayed.selectedIndex = next
        let target = displayed.results[next]
        if results.indices.contains(next), results[next].hasSameActivationTarget(as: target) {
            selectedIndex = next
        } else {
            guard let index = results.firstIndex(where: { $0.hasSameActivationTarget(as: target) }) else {
                return nil
            }
            selectedIndex = index
        }
        return selectedResult
    }

    func selectionForSubmission(displayed: MacToolsSearchResult?) -> MacToolsSearchResult? {
        guard let displayed, let selectedResult, displayed.hasSameActivationTarget(as: selectedResult) else {
            return nil
        }
        return selectedResult
    }

    // Give lazy rows the selection and position from the same result ordering.
    func rows(in section: MacToolsSearchSection) -> some RandomAccessCollection<Row> {
        let offset = offset(of: section)
        return section.results.indices.lazy.map { index in
            let position = offset + index
            return Row(
                id: Row.ID(section: section.kind, resultID: section.results[index].rowIdentity),
                result: section.results[index],
                isSelected: position == selectedIndex,
                quickSelectionNumber: position < Self.quickSelectionLimit ? position + 1 : nil
            )
        }
    }

    static let quickSelectionLimit = 9

    static func openingSections(
        suggestions: [MacToolsSearchResult],
        recentResults: [MacToolsSearchResult]
    ) -> [MacToolsSearchSection] {
        let recent = Array(recentResults.prefix(CommandPaletteRecentStore.maximumVisibleReferenceCount))
        let recentIDs = Set(recent.map(\.id))
        let suggested = suggestions.filter { !recentIDs.contains($0.id) }
        return [
            recent.isEmpty ? nil : MacToolsSearchSection(kind: .recent, results: recent),
            suggested.isEmpty ? nil : MacToolsSearchSection(kind: .suggested, results: suggested)
        ].compactMap { $0 }
    }
}

enum MacToolsSearchActivationDecision: Equatable {
    case execute
    case confirm(MacToolsCommandConfirmation)

    static func resolve(for result: MacToolsSearchResult) -> MacToolsSearchActivationDecision {
        guard let confirmation = result.confirmation else {
            return .execute
        }
        return .confirm(confirmation)
    }
}

@MainActor
enum MacToolsSearchIndexBuilder {
    static func openingSections(
        pluginHost: PluginHost,
        recentReferences: [ActionReference]
    ) -> [MacToolsSearchSection] {
        let ownerTitles = recentReferences.isEmpty ? [:] : Dictionary(
            pluginHost.pluginManagementItems.map { ($0.id, $0.title) },
            uniquingKeysWith: { first, _ in first }
        )
        var recent: [MacToolsSearchResult] = []
        for reference in recentReferences {
            // Recent actions are parameterless, so their IDs do not use the catalog position.
            guard let result = actionResult(
                reference: reference,
                id: MacToolsSearchResultID.action(reference: reference, catalogIndex: 0),
                presentation: pluginHost.actionCatalogPresentations[reference],
                ownerTitle: ownerTitles[reference.key.providerID]
            ) else { continue }
            recent.append(result)
            if recent.count == CommandPaletteRecentStore.maximumVisibleReferenceCount { break }
        }
        return MacToolsSearchPresentation.openingSections(
            suggestions: navigationResults().sorted(by: MacToolsSearchIndex.suggestionOrder),
            recentResults: recent
        )
    }

    private static func navigationResults() -> [MacToolsSearchResult] {
        [
            navigationResult(
                id: "navigation.actions-and-shortcuts",
                title: FeatureL10n.string("操作与快捷键"),
                subtitle: AppL10n.search("search.subtitle.macTools", defaultValue: "MacTools"),
                detail: FeatureL10n.string("查找 MacTools 与插件操作，并在同一个冲突空间中管理全局快捷键。"),
                systemImage: "command",
                destination: .plugins(.actionsAndShortcuts),
                suggestionPriority: 2
            ),
            navigationResult(
                id: "navigation.automation",
                title: FeatureL10n.string("自动化"),
                subtitle: AppL10n.search("search.subtitle.macTools", defaultValue: "MacTools"),
                detail: FeatureL10n.string("创建工作流后，可组合多个 MacTools 操作。"),
                systemImage: "bolt.horizontal.circle",
                destination: .plugins(.automation),
                suggestionPriority: 3
            ),
            navigationResult(
                id: "navigation.general",
                title: AppL10n.settings("tab.general", defaultValue: "通用"),
                subtitle: AppL10n.search("search.subtitle.appSettings", defaultValue: "应用设置"),
                detail: AppL10n.search(
                    "search.detail.general",
                    defaultValue: "外观、语言、菜单栏图标、登录启动和偏好备份。"
                ),
                systemImage: "gearshape",
                destination: .general,
                suggestionPriority: 6
            ),
            navigationResult(
                id: "navigation.permissions",
                title: AppL10n.settings("tab.permissions", defaultValue: "权限"),
                subtitle: AppL10n.search("search.subtitle.appSettings", defaultValue: "应用设置"),
                detail: AppL10n.settings(
                    "permissions.description",
                    defaultValue: "集中查看已安装功能使用的 macOS 权限。"
                ),
                systemImage: "lock.shield",
                destination: .permissions,
                suggestionPriority: 5
            ),
            navigationResult(
                id: "navigation.marketplace",
                title: AppL10n.settings("plugins.sidebar.marketplace", defaultValue: "插件市场"),
                subtitle: AppL10n.search("search.subtitle.plugins", defaultValue: "插件"),
                detail: AppL10n.plugins(
                    "plugin.marketplace.description",
                    defaultValue: "安装、更新和管理 MacTools 插件。"
                ),
                systemImage: "shippingbox",
                destination: .plugins(.marketplace),
                suggestionPriority: 4
            ),
            navigationResult(
                id: "navigation.starter-packs",
                title: FeatureL10n.string("工具组合"),
                subtitle: AppL10n.search("search.subtitle.plugins", defaultValue: "插件"),
                detail: FeatureL10n.string("选择常用工具组合，安装前检查设置，之后可随时自定。"),
                systemImage: "sparkles",
                destination: .starterPacks(.choose),
                suggestionPriority: 0
            ),
            navigationResult(
                id: "navigation.about",
                title: AppL10n.settings("tab.about", defaultValue: "关于"),
                subtitle: AppL10n.search("search.subtitle.appSettings", defaultValue: "应用设置"),
                detail: AppL10n.search(
                    "search.detail.about",
                    defaultValue: "版本、更新和项目链接。"
                ),
                systemImage: "info.circle",
                destination: .about,
                suggestionPriority: 7
            )
        ]
    }

    // Capture just the data used by search. Panel state, live controls and view
    // factories can change without invalidating a completed or in-flight index.
    struct PluginSources: Equatable {
        let localizationRevision: Int
        let managementItems: [PluginManagementItem]
        let inputItems: [ActionInputItem]
        let commands: [PluginCommandItem]
        let settings: [MacToolsSearchResult]
        let references: [ActionReference]
        let presentations: [ActionReference: PluginHost.ActionCatalogPresentation]

        @MainActor
        init(pluginHost: PluginHost) {
            localizationRevision = pluginHost.localizationRevision
            managementItems = pluginHost.pluginManagementItems
            inputItems = pluginHost.actionInputRegistry.items
            commands = pluginHost.pluginCommandItems
            settings = pluginSettingResults(pluginHost: pluginHost)
            references = pluginHost.actionCatalogEntries.map(\.reference)
            presentations = pluginHost.actionCatalogPresentations
        }
    }

    private static func pluginSettingResults(pluginHost: PluginHost) -> [MacToolsSearchResult] {
        let managementItemsByID = Dictionary(
            uniqueKeysWithValues: pluginHost.pluginManagementItems.map { ($0.id, $0) }
        )
        let configurationItemsByID = Dictionary(
            uniqueKeysWithValues: pluginHost.pluginSettingsItems.map { ($0.pluginID, $0) }
        )
        let providedEntryKeys = Set(
            pluginHost.pluginSettingsSearchItems.compactMap { providedItem in
                configurationItemsByID[providedItem.pluginID]?.hasPluginContent == true
                    ? "\(providedItem.pluginID):\(providedItem.entry.id)"
                    : nil
            }
        )
        let actionShortcutsByPluginID = Dictionary(
            grouping: pluginHost.actionShortcutCatalogItems,
            by: \.reference.key.providerID
        )

        var items = pluginHost.pluginSettingsItems.map { item in
            let managementItem = managementItemsByID[item.pluginID]
            return MacToolsSearchResult(
                id: "plugin.configuration.\(item.pluginID)",
                kind: .navigation,
                title: item.title,
                subtitle: AppL10n.settings(
                    "plugins.sidebar.configurationSection",
                    defaultValue: "插件设置"
                ),
                detail: item.description,
                keywords: pluginMetadataKeywords(
                    pluginID: item.pluginID,
                    category: managementItem?.category,
                    releaseChannel: managementItem?.releaseChannel
                ),
                systemImage: item.iconName,
                action: .navigate(
                    destination: .plugins(.configuration(item.pluginID)),
                    target: nil
                ),
                confirmation: nil,
                suggestionPriority: nil
            )
        }

        items += pluginHost.pluginSettingsItems.flatMap { item in
            settingResults(
                for: item,
                providedEntryKeys: providedEntryKeys,
                actionShortcuts: actionShortcutsByPluginID[item.pluginID] ?? []
            )
        }

        items += pluginHost.pluginSettingsSearchItems.compactMap { providedItem in
            guard
                let configuration = configurationItemsByID[providedItem.pluginID],
                configuration.hasPluginContent
            else {
                return nil
            }

            let entry = providedItem.entry
            return MacToolsSearchResult(
                id: providedItem.id,
                kind: .setting,
                title: entry.title,
                subtitle: "\(configuration.title) › \(AppL10n.search("search.subtitle.customSetting", defaultValue: "设置"))",
                detail: entry.description,
                keywords: entry.keywords,
                systemImage: entry.systemImage,
                action: .navigate(
                    destination: .plugins(.configuration(providedItem.pluginID)),
                    target: .plugin(
                        PluginSettingsSearchTarget(
                            pluginID: providedItem.pluginID,
                            entryID: entry.id
                        )
                    )
                ),
                confirmation: nil,
                suggestionPriority: nil
            )
        }
        return items
    }

    static func build(
        pluginHost: PluginHost,
        appHostCommandDefinitions: [AppHostCommandDefinition] = []
    ) async throws -> MacToolsSearchIndex {
        try Task.checkCancellation()
        return try await build(
            sources: PluginSources(pluginHost: pluginHost),
            appHostCommandDefinitions: appHostCommandDefinitions
        )
    }

    static func build(
        sources: PluginSources,
        appHostCommandDefinitions: [AppHostCommandDefinition]
    ) async throws -> MacToolsSearchIndex {
        var items = navigationResults()
        items += generalSettingsResults()
        items += sources.settings

        let ownerTitles = Dictionary(uniqueKeysWithValues: sources.managementItems.map { ($0.id, $0.title) })
        items += sources.inputItems.map { item in
            MacToolsSearchResult(
                id: "action.input.\(item.id.id)", kind: .command,
                title: item.definition.title, subtitle: item.descriptor.destination,
                detail: item.definition.description,
                keywords: item.definition.keywords + item.descriptor.aliases,
                systemImage: item.definition.systemImage, action: .collectActionInput(item),
                confirmation: nil, suggestionPriority: nil
            )
        }
        // Yield between batches so large catalogs do not block typing.
        var actionKeys = Set<ActionKey>()
        var executableActionKeys = Set(sources.inputItems.map(\.id))
        for (position, reference) in sources.references.enumerated() {
            if position.isMultiple(of: 64) {
                await Task.yield()
                try Task.checkCancellation()
            }
            actionKeys.insert(reference.key)
            guard let result = actionResult(
                reference: reference,
                id: MacToolsSearchResultID.action(reference: reference, catalogIndex: position),
                presentation: sources.presentations[reference],
                ownerTitle: ownerTitles[reference.key.providerID]
            ) else { continue }
            items.append(result)
            executableActionKeys.insert(reference.key)
        }

        items += sources.commands.compactMap { item in
            let key = ActionKey(providerID: item.pluginID, actionID: item.definition.id)
            guard !actionKeys.contains(key) else { return nil }
            executableActionKeys.insert(key)

            return MacToolsSearchResult(
                id: item.id,
                kind: .command,
                title: item.definition.title,
                subtitle: item.pluginTitle,
                detail: item.definition.description,
                keywords: item.definition.keywords,
                systemImage: item.definition.systemImage,
                action: .pluginCommand(
                    pluginID: item.pluginID,
                    expectedDefinition: item.definition
                ),
                confirmation: item.definition.confirmation.map(MacToolsCommandConfirmation.init),
                suggestionPriority: nil
            )
        }

        items += appHostCommandDefinitions.compactMap { definition in
            if case let .appShortcut(action) = definition.action,
               action.isCommandPaletteSearchEligible {
                return nil
            }

            return MacToolsSearchResult(
                id: definition.id,
                kind: .command,
                title: definition.title,
                subtitle: AppL10n.search("search.subtitle.macTools", defaultValue: "MacTools"),
                detail: definition.description,
                keywords: definition.keywords,
                systemImage: definition.systemImage,
                action: .appHostCommand(expectedDefinition: definition),
                confirmation: definition.confirmation,
                suggestionPriority: nil
            )
        }

        // Discovery must not displace commands that Search can already execute.
        items += sources.managementItems.flatMap { item in
            marketplaceDiscoveryResults(for: item, excludingActionKeys: executableActionKeys)
        }

        return try await MacToolsSearchIndex(preparing: deduplicated(items))
    }

    // A row can still be displayed while the next catalog is being indexed. Check
    // that its reference still describes the same command, regardless of position.
    static func isCurrentAction(_ result: MacToolsSearchResult, pluginHost: PluginHost) -> Bool {
        guard case let .executeAction(reference) = result.action else { return false }
        guard let current = actionResult(
            reference: reference,
            id: result.id,
            presentation: pluginHost.actionPresentationForSubmission(reference),
            ownerTitle: pluginHost.pluginManagementItems.first { $0.id == reference.key.providerID }?.title
        ) else { return false }
        return result.hasSameActivationTarget(as: current)
    }

    private static func actionResult(
        reference: ActionReference,
        id: String,
        presentation: PluginHost.ActionCatalogPresentation?,
        ownerTitle: String?
    ) -> MacToolsSearchResult? {
        let providerID = reference.key.providerID
        if providerID == "mactools",
           let appAction = AppShortcutAction(rawValue: reference.key.actionID),
           !appAction.isCommandPaletteSearchEligible {
            return nil
        }
        guard let presentation else { return nil }

        let subtitle = MacToolsSearchSupportingText.actionSubtitle(
            ownerTitle: providerID == "mactools"
                ? AppL10n.search("search.subtitle.macTools", defaultValue: "MacTools")
                : ownerTitle ?? providerID,
            catalogSubtitle: presentation.subtitle
        )
        let detail = [presentation.description, presentation.permissionSummary, presentation.availabilityReason]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")

        return MacToolsSearchResult(
            id: id,
            kind: .command,
            title: presentation.title,
            subtitle: subtitle,
            detail: detail,
            keywords: presentation.keywords + [presentation.bindingText].compactMap { $0 },
            systemImage: presentation.systemImage,
            action: .executeAction(reference),
            confirmation: presentation.confirmation.map(MacToolsCommandConfirmation.init),
            suggestionPriority: nil
        )
    }

    static func marketplaceDiscoveryResults(
        for item: PluginManagementItem,
        excludingActionKeys: Set<ActionKey> = []
    ) -> [MacToolsSearchResult] {
        let marketplaceTitle = AppL10n.settings(
            "plugins.sidebar.marketplace",
            defaultValue: "插件市场"
        )
        let detailDestination = SettingsNavigationDestination.marketplaceDetail(
            MarketplacePluginDetailTarget(pluginID: item.id)
        )
        var results = [MacToolsSearchResult(
            id: "plugin.marketplace.\(item.id)",
            kind: .navigation,
            title: item.title,
            subtitle: marketplaceTitle,
            detail: item.detailText,
            keywords: pluginMetadataKeywords(
                pluginID: item.id,
                category: item.category,
                releaseChannel: item.releaseChannel,
                additionalKeywords: item.productSearchKeywords
            ) + [item.statusText, item.version] + [item.summary].compactMap { $0 },
            systemImage: "shippingbox",
            action: .navigate(destination: detailDestination, target: nil),
            confirmation: nil,
            suggestionPriority: nil
        )]

        for provider in item.productMetadata?.actions?.providers ?? [] {
            for action in provider.staticActions {
                guard !excludingActionKeys.contains(ActionKey(providerID: provider.id, actionID: action.id)) else {
                    continue
                }
                results.append(MacToolsSearchResult(
                    id: "plugin.marketplace-action.\(item.id).\(provider.id).\(action.id)",
                    kind: .navigation,
                    title: action.title.localizedValue() ?? action.id,
                    subtitle: "\(item.title) › \(marketplaceTitle)",
                    detail: action.description.localizedValue() ?? "",
                    keywords: action.keywords + [item.id, provider.id, action.id]
                        + [action.parameterSummary?.localizedValue()].compactMap { $0 },
                    systemImage: action.systemImage,
                    action: .navigate(
                        destination: .marketplaceDetail(MarketplacePluginDetailTarget(
                            pluginID: item.id,
                            providerID: provider.id,
                            actionID: action.id
                        )),
                        target: nil
                    ),
                    confirmation: nil,
                    suggestionPriority: nil,
                    role: .marketplaceCapability
                ))
            }
            for template in provider.dynamicTemplates {
                guard !excludingActionKeys.contains(ActionKey(providerID: provider.id, actionID: template.id)) else {
                    continue
                }
                results.append(MacToolsSearchResult(
                    id: "plugin.marketplace-template.\(item.id).\(provider.id).\(template.id)",
                    kind: .navigation,
                    title: template.title.localizedValue() ?? template.id,
                    subtitle: "\(item.title) › \(marketplaceTitle)",
                    detail: template.description.localizedValue() ?? "",
                    keywords: template.keywords + [item.id, provider.id, template.id, template.entrySource]
                        + [template.parameterSummary.localizedValue()].compactMap { $0 },
                    systemImage: "sparkles",
                    action: .navigate(destination: detailDestination, target: nil),
                    confirmation: nil,
                    suggestionPriority: nil,
                    role: .marketplaceCapability
                ))
            }
        }
        return results
    }

    private static func navigationResult(
        id: String,
        title: String,
        subtitle: String,
        detail: String,
        systemImage: String,
        destination: SettingsNavigationDestination,
        suggestionPriority: Int
    ) -> MacToolsSearchResult {
        MacToolsSearchResult(
            id: id,
            kind: .navigation,
            title: title,
            subtitle: subtitle,
            detail: detail,
            keywords: [],
            systemImage: systemImage,
            action: .navigate(destination: destination, target: nil),
            confirmation: nil,
            suggestionPriority: suggestionPriority
        )
    }

    private static func generalSettingsResults() -> [MacToolsSearchResult] {
        return [
            generalSettingResult(
                target: .launchAtLogin,
                title: AppL10n.settings("launchAtLogin.title", defaultValue: "开机时启动"),
                detail: AppL10n.settings(
                    "launchAtLogin.description",
                    defaultValue: "登录系统时自动启动 MacTools 并显示在菜单栏。"
                ),
                keywords: [
                    AppL10n.settings("general.section.startup", defaultValue: "启动")
                ],
                systemImage: "power"
            ),
            generalSettingResult(
                target: .appearance,
                title: AppL10n.settings("appearance.title", defaultValue: "应用外观"),
                detail: AppL10n.settings(
                    "appearance.description",
                    defaultValue: "自动跟随系统，也可以固定为深色或浅色。"
                ),
                keywords: AppAppearancePreference.allCases.map(\.title),
                systemImage: "circle.lefthalf.filled"
            ),
            generalSettingResult(
                target: .floatingPanels,
                title: AppL10n.settings(
                    "floatingPanelAppearance.title",
                    defaultValue: "浮动面板外观"
                ),
                detail: AppL10n.settings(
                    "floatingPanelAppearance.description",
                    defaultValue: "跟随 macOS 的透明效果，或使用不透明的实色背景。"
                ),
                keywords: PluginFloatingPanelAppearance.allCases.map(\.title),
                systemImage: "rectangle.on.rectangle"
            ),
            generalSettingResult(
                target: .language,
                title: AppL10n.settings("language.title", defaultValue: "语言"),
                detail: AppL10n.settings(
                    "language.description",
                    defaultValue: "默认跟随系统语言，也可以固定为指定语言。"
                ),
                keywords: AppLanguagePreference.allCases.map(\.pickerTitle),
                systemImage: "globe"
            ),
            generalSettingResult(
                target: .menuBarIcon,
                title: AppL10n.settings("menuBarIcon.title", defaultValue: "菜单栏图标"),
                detail: AppL10n.settings(
                    "menuBarIcon.description",
                    defaultValue: "统一设置浅色和深色菜单栏图标，导入时会保留原图。"
                ),
                keywords: [
                    AppL10n.settings("menuBarIcon.restoreDefault", defaultValue: "恢复默认")
                ],
                systemImage: "menubar.rectangle"
            ),
            generalSettingResult(
                target: .appShortcuts,
                title: AppL10n.settings("shortcuts.title", defaultValue: "键盘快捷键"),
                detail: AppL10n.settings(
                    "shortcuts.description",
                    defaultValue: "为常用动作配置全局快捷键。编辑后立即生效，必要项不可删除。"
                ),
                keywords: [],
                systemImage: "command"
            ),
            generalSettingResult(
                target: .preferencesBackup,
                title: AppL10n.preferencesBackup(
                    "preferencesBackup.title",
                    defaultValue: "导出与导入偏好设置"
                ),
                detail: AppL10n.preferencesBackup(
                    "preferencesBackup.description",
                    defaultValue: "包含应用偏好、插件布局、快捷键、工作流、自动化规则、已保存的运行链接和支持导出的插件设置；不包含权限、缓存、凭证或运行历史。"
                ),
                keywords: [
                    AppL10n.preferencesBackup(
                        "preferencesBackup.export",
                        defaultValue: "导出偏好设置…"
                    ),
                    AppL10n.preferencesBackup(
                        "preferencesBackup.import",
                        defaultValue: "导入偏好设置…"
                    )
                ],
                systemImage: "externaldrive.badge.checkmark"
            )
        ]
    }

    private static func generalSettingResult(
        target: GeneralSettingsSearchTarget,
        title: String,
        detail: String,
        keywords: [String],
        systemImage: String
    ) -> MacToolsSearchResult {
        MacToolsSearchResult(
            id: "general-setting.\(target.rawValue)",
            kind: .setting,
            title: title,
            subtitle: AppL10n.settings("tab.general", defaultValue: "通用"),
            detail: detail,
            keywords: keywords,
            systemImage: systemImage,
            action: .navigate(destination: .general, target: .general(target)),
            confirmation: nil,
            suggestionPriority: nil
        )
    }

    private static func settingResults(
        for item: PluginSettingsPageItem,
        providedEntryKeys: Set<String>,
        actionShortcuts: [ActionShortcutCatalogItem]
    ) -> [MacToolsSearchResult] {
        let settings = item.sections.flatMap { section -> [MacToolsSearchResult] in
            guard section.isVisible, case let .rows(rows) = section.content else {
                return []
            }

            return rows.filter(\.isVisible).map { row in
                let helpText = row.help ?? row.helpItems.joined(separator: " ")
                let optionKeywords: [String]
                switch row.control {
                case let .picker(_, options, _), let .choiceGroup(_, options):
                    optionKeywords = options.flatMap { option in
                        [option.title, option.description].compactMap { $0 }
                    }
                default:
                    optionKeywords = []
                }

                return settingResult(
                    id: "setting-row.\(item.pluginID).\(row.id)",
                    item: item,
                    title: row.title,
                    detail: row.description ?? helpText,
                    keywords: row.keywords
                        + optionKeywords
                        + [section.title, helpText, row.error].compactMap { $0 },
                    systemImage: row.systemImage ?? section.systemImage ?? "slider.horizontal.3",
                    entryID: row.id
                )
            }
        }

        let permissions = item.missingPermissionCards.map { card in
            settingResult(
                id: "permission.\(card.id)",
                item: item,
                title: card.title,
                detail: card.description,
                keywords: [
                    AppL10n.settings(
                        "plugins.configuration.section.permissions",
                        defaultValue: "权限"
                    ),
                    card.statusText,
                    card.footnote
                ].compactMap { $0 },
                systemImage: card.iconSystemImage,
                entryID: card.id
            )
        }

        let shortcuts = shortcutSettingResults(for: item)
        let actionShortcutSections = actionShortcutSettingResults(
            for: item,
            providedEntryKeys: providedEntryKeys,
            actionShortcuts: actionShortcuts
        )

        return settings + permissions + shortcuts + actionShortcutSections
    }

    private static func shortcutSettingResults(
        for item: PluginSettingsPageItem
    ) -> [MacToolsSearchResult] {
        guard item.shortcutItems.allSatisfy({ $0.settingsGroupID != nil }) else {
            return item.shortcutItems.map { shortcut in
                settingResult(
                    id: "shortcut.\(shortcut.id)",
                    item: item,
                    title: shortcut.settingsControlTitle ?? shortcut.title,
                    detail: shortcut.description,
                    keywords: [
                        AppL10n.settings(
                            "plugins.configuration.section.shortcuts",
                            defaultValue: "快捷键"
                        ),
                        shortcut.bindingText
                    ],
                    systemImage: shortcut.settingsControlSystemImage ?? "command",
                    entryID: shortcut.id
                )
            }
        }

        var groupOrder: [String] = []
        var groups: [String: [ShortcutSettingsItem]] = [:]
        for shortcut in item.shortcutItems {
            guard let groupID = shortcut.settingsGroupID else {
                continue
            }

            if groups[groupID] == nil {
                groupOrder.append(groupID)
            }
            groups[groupID, default: []].append(shortcut)
        }

        return groupOrder.compactMap { groupID in
            guard let shortcuts = groups[groupID], let first = shortcuts.first else {
                return nil
            }

            return settingResult(
                id: "shortcut-group.\(item.pluginID).\(groupID)",
                item: item,
                title: first.settingsGroupTitle ?? first.title,
                detail: first.settingsGroupDescription ?? first.description,
                keywords: [
                    AppL10n.settings(
                        "plugins.configuration.section.shortcuts",
                        defaultValue: "快捷键"
                    )
                ] + shortcuts.flatMap {
                    [$0.settingsControlTitle, $0.title, $0.bindingText].compactMap { $0 }
                },
                systemImage: first.settingsControlSystemImage ?? "command",
                entryID: groupID
            )
        }
    }

    private static func actionShortcutSettingResults(
        for item: PluginSettingsPageItem,
        providedEntryKeys: Set<String>,
        actionShortcuts: [ActionShortcutCatalogItem]
    ) -> [MacToolsSearchResult] {
        guard
            item.layout != .workspace,
            let configuration = item.actionShortcutSettingsConfiguration,
            !providedEntryKeys.contains(
                "\(item.pluginID):\(PluginActionShortcutSettingsConfiguration.settingsSearchEntryID)"
            )
        else {
            return []
        }

        let matchingShortcuts = actionShortcuts.filter {
            configuration.actionIDs.contains($0.reference.key.actionID)
        }
        let shortcutKeywords = [
            AppL10n.settings(
                "plugins.configuration.section.shortcuts",
                defaultValue: "快捷键"
            )
        ] + matchingShortcuts.flatMap { shortcut in
            [shortcut.title, shortcut.bindingText].filter { !$0.isEmpty }
        }
        let systemImage = configuration.systemImage.trimmingCharacters(in: .whitespacesAndNewlines)

        return [
            settingResult(
                id: "action-shortcuts.\(item.pluginID)",
                item: item,
                title: configuration.title,
                detail: configuration.description ?? "",
                keywords: shortcutKeywords,
                systemImage: systemImage.isEmpty ? "command" : systemImage,
                entryID: PluginActionShortcutSettingsConfiguration.settingsSearchEntryID
            )
        ]
    }

    private static func settingResult(
        id: String,
        item: PluginSettingsPageItem,
        title: String,
        detail: String,
        keywords: [String],
        systemImage: String,
        entryID: String
    ) -> MacToolsSearchResult {
        MacToolsSearchResult(
            id: id,
            kind: .setting,
            title: title,
            subtitle: item.title,
            detail: detail,
            keywords: keywords,
            systemImage: systemImage,
            action: .navigate(
                destination: .plugins(.configuration(item.pluginID)),
                target: .plugin(
                    PluginSettingsSearchTarget(
                        pluginID: item.pluginID,
                        entryID: entryID
                    )
                )
            ),
            confirmation: nil,
            suggestionPriority: nil
        )
    }

    static func pluginMetadataKeywords(
        pluginID: String,
        category: String?,
        releaseChannel: String?,
        additionalKeywords: [String] = []
    ) -> [String] {
        var keywords = [pluginID] + additionalKeywords

        if let category = nonEmptyMetadataValue(category) {
            keywords.append(category)
            keywords.append(PluginCategory(rawString: category).displayName)
        }

        if let releaseChannel = nonEmptyMetadataValue(releaseChannel) {
            keywords.append(releaseChannel)
            if let channel = PluginReleaseChannel(rawString: releaseChannel) {
                keywords.append(channel.displayName)
            }
        }

        return keywords
    }

    private static func nonEmptyMetadataValue(_ value: String?) -> String? {
        guard let value else {
            return nil
        }

        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func deduplicated(
        _ items: [MacToolsSearchResult]
    ) -> [MacToolsSearchResult] {
        var seenIDs: Set<String> = []
        return items.filter { seenIDs.insert($0.id).inserted }
    }
}
