import Combine
import Carbon
import SwiftUI
import XCTest
@testable import MacToolsPluginKit
@testable import MacTools

@MainActor
final class MacToolsSearchTests: XCTestCase {

    func testIndexPreservesInstalledSettingsAndCommandsWithoutCatalog() async throws {
        let plugin = SearchableTestPlugin()
        let host = makePluginHostForTests(plugins: [plugin, SurfaceOnlySearchTestPlugin()])
        let appCommand = appHostCommandDefinition(
            id: "app-command.toggle-dashboard",
            action: .appShortcut(.toggleDashboard)
        )
        let index = try await MacToolsSearchIndexBuilder.build(
            pluginHost: host,
            appHostCommandDefinitions: [appCommand]
        )

        XCTAssertTrue(host.pluginManagementItems.isEmpty)
        let configuration = try XCTUnwrap(index.items.first {
            $0.id == "plugin.configuration.\(plugin.metadata.id)"
        })
        XCTAssertEqual(
            configuration.action,
            .navigate(destination: .plugins(.configuration(plugin.metadata.id)), target: nil)
        )
        XCTAssertTrue(index.items.contains {
            $0.kind == .setting && $0.title == "自动切换"
        })
        XCTAssertFalse(index.items.contains {
            $0.kind == .setting && $0.title == "暂不可用设置"
        })
        XCTAssertTrue(index.items.contains {
            $0.kind == .setting && $0.title == "辅助功能授权"
        })
        XCTAssertTrue(index.items.contains {
            $0.kind == .setting && $0.title == "降低亮度"
        })
        XCTAssertTrue(index.items.contains {
            $0.kind == .setting && $0.title == "快捷键目标"
        })
        XCTAssertTrue(index.items.contains {
            $0.kind == .command && $0.title == "让显示器休眠"
        })
        XCTAssertTrue(index.items.contains {
            $0.kind == .command && $0.title == host.menuBarPanels[0].title
        })
        XCTAssertFalse(index.items.contains {
            $0.kind == .command && $0.title == AppShortcutAction.openCommandPalette.title
        })
        XCTAssertFalse(index.items.contains {
            $0.kind == .command && $0.title == AppShortcutAction.openSettings.title
        })
        XCTAssertFalse(index.items.contains {
            $0.id == "app-command.open-command-palette"
        })
        XCTAssertFalse(index.items.contains {
            $0.id == "app-command.open-settings"
        })
        XCTAssertTrue(index.items.contains {
            $0.id == "general-setting.appearance" && $0.kind == .setting
        })
        XCTAssertTrue(index.items.contains {
            $0.id == "general-setting.floatingPanels" && $0.kind == .setting
        })
        XCTAssertTrue(index.items.contains {
            $0.id == "general-setting.preferencesBackup" && $0.kind == .setting
        })
    }

    func testMarketplaceDiscoveryOpensDetailAndHighlightsOnlyStaticActions() throws {
        let item = marketplaceDiscoveryItem()
        let results = MacToolsSearchIndexBuilder.marketplaceDiscoveryResults(for: item)
        let index = MacToolsSearchIndex(items: results)
        let detail = SettingsNavigationDestination.marketplaceDetail(
            MarketplacePluginDetailTarget(pluginID: item.id)
        )

        XCTAssertEqual(
            results.first(where: { $0.id == "plugin.marketplace.\(item.id)" })?.action,
            .navigate(destination: detail, target: nil)
        )
        let staticAction = try XCTUnwrap(index.results(matching: "temporary cleanup").first)
        XCTAssertEqual(
            staticAction.action,
            .navigate(
                destination: .marketplaceDetail(MarketplacePluginDetailTarget(
                    pluginID: item.id, providerID: "catalog-provider", actionID: "cleanup"
                )),
                target: nil
            )
        )
        let dynamicTemplate = try XCTUnwrap(index.results(matching: "saved profiles").first)
        XCTAssertEqual(dynamicTemplate.action, .navigate(destination: detail, target: nil))
        XCTAssertTrue(results.allSatisfy { result in
            guard case .navigate = result.action else { return false }
            return result.kind == .navigation && result.confirmation == nil
        })
    }

    func testExecutableActionsSuppressOnlyMatchingCapabilityDiscovery() {
        let item = marketplaceDiscoveryItem()
        let reference = ActionReference(key: ActionKey(providerID: "catalog-provider", actionID: "cleanup"))
        let command = MacToolsSearchResult(
            id: "cleanup-command", kind: .command, title: "Temporary cleanup", subtitle: item.title,
            detail: "", keywords: [], systemImage: "trash", action: .executeAction(reference),
            confirmation: nil, suggestionPriority: nil
        )
        let discovery = MacToolsSearchIndexBuilder.marketplaceDiscoveryResults(
            for: item, excludingActionKeys: [reference.key]
        )
        let index = MacToolsSearchIndex(items: [command] + discovery)

        XCTAssertEqual(index.results(matching: "temporary cleanup").first?.action, .executeAction(reference))
        XCTAssertFalse(discovery.contains {
            guard case let .navigate(.marketplaceDetail(target), _) = $0.action else { return false }
            return target.actionHighlight != nil
        })
        XCTAssertEqual(
            index.results(matching: "saved profiles").first?.action,
            .navigate(destination: .marketplaceDetail(.init(pluginID: item.id)), target: nil)
        )
        XCTAssertTrue(discovery.contains { $0.id == "plugin.marketplace.\(item.id)" })
    }

    func testExecutableTitleMatchesOutrankMarketplaceCapabilitiesAcrossProviders() {
        let fixtures = [
            (query: "Increase", prefix: "Increase volume", contains: "Display brightness increase"),
            (query: "增加", prefix: "增加音量", contains: "显示器亮度增加")
        ]

        for fixture in fixtures {
            let item = marketplaceDiscoveryItem(
                staticActionTitle: fixture.query,
                dynamicTemplateTitle: fixture.query
            )
            let commands = [fixture.prefix, fixture.contains].enumerated().map { index, title in
                searchResult(
                    id: "installed-command-\(index)", kind: .command, title: title,
                    action: .executeAction(ActionReference(key: ActionKey(
                        providerID: "installed-provider", actionID: "increase-\(index)"
                    )))
                )
            }
            let executableKeys = Set(commands.compactMap { result -> ActionKey? in
                guard case let .executeAction(reference) = result.action else { return nil }
                return reference.key
            })
            let discovery = MacToolsSearchIndexBuilder.marketplaceDiscoveryResults(
                for: item, excludingActionKeys: executableKeys
            )
            let discoveryOnlyResults = MacToolsSearchIndex(items: discovery).results(matching: fixture.query)
            let results = MacToolsSearchIndex(items: discovery + commands).results(matching: fixture.query)

            XCTAssertTrue(discoveryOnlyResults.contains {
                $0.id == "plugin.marketplace-action.\(item.id).catalog-provider.cleanup"
            }, fixture.query)
            XCTAssertTrue(discoveryOnlyResults.contains {
                $0.id == "plugin.marketplace-template.\(item.id).catalog-provider.profiles"
            }, fixture.query)
            XCTAssertEqual(Array(results.prefix(2)).map(\.action), commands.map(\.action), fixture.query)
            XCTAssertEqual(
                Set(results.map(\.id)),
                Set((commands + discoveryOnlyResults).map(\.id)),
                fixture.query
            )
        }
    }

    func testExactNavigationAndMarketplacePluginNamesRetainTitleRanking() {
        let query = "Increase"
        let item = marketplaceDiscoveryItem(
            title: query, staticActionTitle: query, dynamicTemplateTitle: query
        )
        let navigation = searchResult(id: "ordinary-navigation", kind: .navigation, title: query)
        let command = searchResult(
            id: "installed-command", kind: .command, title: "Increase volume",
            action: .executeAction(ActionReference(key: ActionKey(
                providerID: "installed-provider", actionID: "increase-volume"
            )))
        )
        let discovery = MacToolsSearchIndexBuilder.marketplaceDiscoveryResults(for: item)
        let results = MacToolsSearchIndex(items: discovery + [command, navigation]).results(matching: query)

        XCTAssertEqual(
            Set(results.prefix(2).map(\.id)),
            [navigation.id, "plugin.marketplace.\(item.id)"]
        )
        XCTAssertEqual(results.dropFirst(2).first?.action, command.action)
        XCTAssertEqual(Set(results.map(\.id)), Set((discovery + [command, navigation]).map(\.id)))
    }

    func testSearchRankingPreservesIDTieBreakerForEquivalentTitles() {
        let items = [
            searchResult(id: "z-item", kind: .navigation, title: "Alpha"),
            searchResult(id: "a-item", kind: .navigation, title: "alpha"),
            searchResult(id: "m-item", kind: .navigation, title: "Alpha 2"),
            searchResult(id: "b-item", kind: .navigation, title: "Alpha 10")
        ]
        let index = MacToolsSearchIndex(items: items)

        let exact = index.results(matching: "alpha")
        XCTAssertEqual(Array(exact.prefix(2)).map(\.id), ["a-item", "z-item"])
        XCTAssertEqual(Array(exact.dropFirst(2)).map(\.id), ["m-item", "b-item"])
    }

    func testActionShortcutCatalogFilterEvaluationCountsAndGroupsInSinglePass() {
        let items: [ActionShortcutCatalogItem] = [
            .init(
                reference: ActionReference(key: ActionKey(providerID: "alpha", actionID: "a1")),
                assignmentID: UUID(),
                title: "Toggle Dark Mode",
                ownerTitle: "Appearance",
                description: "Switch theme",
                permissionSummary: nil,
                systemImage: "circle",
                bindingText: "⌘⇧D",
                status: .assigned,
                canAssign: true
            ),
            .init(
                reference: ActionReference(key: ActionKey(providerID: "beta", actionID: "b1")),
                assignmentID: nil,
                title: "Dark Overlay",
                ownerTitle: "Display",
                description: "Dim screen",
                permissionSummary: nil,
                systemImage: "sun.min",
                bindingText: "",
                status: .unassigned,
                canAssign: true
            ),
            .init(
                reference: ActionReference(key: ActionKey(providerID: "alpha", actionID: "a2")),
                assignmentID: UUID(),
                title: "Dark Conflict",
                ownerTitle: "Appearance",
                description: "Conflict item",
                permissionSummary: nil,
                systemImage: "exclamationmark.triangle",
                bindingText: "⌘⇧D",
                status: .conflicted("Other"),
                canAssign: true
            ),
            .init(
                reference: ActionReference(key: ActionKey(providerID: "gamma", actionID: "g1")),
                assignmentID: nil,
                title: "Unavailable Action",
                ownerTitle: "Other",
                description: "Hidden",
                permissionSummary: nil,
                systemImage: "slash.circle",
                bindingText: "",
                status: .unavailable("Missing"),
                canAssign: false
            )
        ]

        let evaluation = ActionShortcutCatalogFilterEvaluation.evaluate(
            items: items,
            query: "dark",
            filter: .all
        )
        XCTAssertEqual(
            evaluation.countsByFilter,
            [.all: 3, .assigned: 1, .unassigned: 1, .conflicted: 1, .unavailable: 0]
        )
        XCTAssertEqual(evaluation.groups.map(\.providerID), ["alpha", "beta"])
        XCTAssertEqual(evaluation.groups[0].items.map(\.reference.key.actionID), ["a1", "a2"])

        let filtered = ActionShortcutCatalogFilterEvaluation.evaluate(
            items: items,
            query: "dark",
            filter: .conflicted
        )
        XCTAssertEqual(filtered.countsByFilter, evaluation.countsByFilter)
        XCTAssertEqual(filtered.groups.map(\.providerID), ["alpha"])
        XCTAssertEqual(filtered.groups[0].items.map(\.reference.key.actionID), ["a2"])
    }

    func testCommandResultsCarryCanonicalActionReferences() async throws {
        let plugin = SearchableTestPlugin()
        let host = makePluginHostForTests(plugins: [plugin])
        let index = try await MacToolsSearchIndexBuilder.build(pluginHost: host)
        let result = try XCTUnwrap(
            index.items.first {
                $0.title == "让显示器休眠"
            }
        )

        guard case let .executeAction(reference) = result.action else {
            return XCTFail("Expected the shared action executor route")
        }
        XCTAssertEqual(reference.key, ActionKey(providerID: "searchable", actionID: "sleep"))
        let opening = MacToolsSearchIndexBuilder.openingSections(
            pluginHost: host,
            recentReferences: [
                ActionReference(key: ActionKey(providerID: "missing", actionID: "unused")),
                reference
            ]
        )
        XCTAssertEqual(opening.first?.kind, .recent)
        XCTAssertEqual(opening.first?.results, [result])
        XCTAssertNotNil(try? host.actionRegistry.registeredAction(for: reference).get())
        XCTAssertEqual(
            host.actionShortcutCatalogItems.first(where: { $0.reference == reference })?.status,
            .unassigned
        )
    }

    func testMacToolsSearchActionExecutesThroughPresentationRouting() async throws {
        let host = makePluginHostForTests(plugins: [])
        var requests: [AppPresentationRequest] = []
        host.appPresentationHandler = { requests.append($0) }
        let index = try await MacToolsSearchIndexBuilder.build(pluginHost: host)
        let result = try XCTUnwrap(
            index.items.first {
                $0.title == host.menuBarPanels[0].title
            }
        )
        guard case let .executeAction(reference) = result.action else {
            return XCTFail("Expected a canonical action")
        }

        let outcome = await host.actionExecutor.execute(
            ActionInvocation(reference: reference, source: .unifiedSearch, mode: .foreground)
        )

        XCTAssertEqual(outcome, .completed(.succeeded()))
        XCTAssertEqual(requests, [.toggleDashboard])
    }

    func testModelQueryBindingKeepsCanonicalQueryAndResultsInSync() async throws {
        let model = try makeSearchModel(plugins: [SearchableTestPlugin()])
        var transitions: [(String, String)] = []
        let binding = model.queryBinding { oldQuery, newQuery in
            transitions.append((oldQuery, newQuery))
        }

        model.beginPresentation()
        binding.wrappedValue = "显示器"
        binding.wrappedValue = "快捷键目标"

        XCTAssertEqual(model.query, "快捷键目标")
        XCTAssertNil(model.presentation.selectedResult)
        XCTAssertTrue(model.results.isEmpty)
        await waitForMatches(model)
        XCTAssertEqual(model.sections.map(\.kind), [.results])
        XCTAssertEqual(model.results.map(\.title), ["快捷键目标"])
        XCTAssertEqual(transitions.count, 2)
        XCTAssertEqual(transitions.last?.0, "显示器")
        XCTAssertEqual(transitions.last?.1, "快捷键目标")

        binding.wrappedValue = "快捷键目标"
        XCTAssertEqual(transitions.count, 2)

        binding.wrappedValue = ""
        XCTAssertEqual(model.query, "")
        XCTAssertFalse(model.sections.contains { $0.kind == .results })
        XCTAssertEqual(transitions.count, 3)
    }

    func testNumberedShortcutOnlyActivatesTheDisplayedResult() async throws {
        let model = try makeSearchModel(plugins: [SearchableTestPlugin()])
        let navigation = SettingsNavigationCoordinator()
        let shortcuts = navigation.unifiedSearchQuickSelection
        var requests: [UnifiedSearchQuickSelection.Request] = []
        let subscription = shortcuts.requests.sink { requests.append($0) }
        defer { subscription.cancel() }

        navigation.presentUnifiedSearch(origin: .keyboard)
        model.beginPresentation()
        shortcuts.displayedResults = model.results
        XCTAssertTrue(navigation.requestUnifiedSearchQuickSelection(number: 2))
        let opening = try XCTUnwrap(requests.first)
        XCTAssertTrue(model.selectQuickResult(opening))
        XCTAssertEqual(model.presentation.selectedResult, model.results[1])

        model.updateQuery("快捷键目标")
        shortcuts.displayedResults = model.results
        XCTAssertTrue(navigation.requestUnifiedSearchQuickSelection(number: 1))
        await waitForMatches(model)
        XCTAssertEqual(requests.count, 1)
        shortcuts.displayedResults = model.results
        XCTAssertTrue(navigation.requestUnifiedSearchQuickSelection(number: 1))
        XCTAssertEqual(requests.count, 2)
        let match = try XCTUnwrap(requests.last)
        model.updateQuery("")
        XCTAssertFalse(model.selectQuickResult(match))
        XCTAssertEqual(model.presentation.selectedIndex, 0)
        model.endPresentation()
        navigation.dismissUnifiedSearch()
        XCTAssertFalse(navigation.requestUnifiedSearchQuickSelection(number: 1))
        XCTAssertFalse(model.selectQuickResult(opening))
    }

    func testSearchUsesUpdatedPluginCommandsAfterOpeningRowsAreShown() async throws {
        let plugin = SearchableTestPlugin()
        let model = try makeSearchModel(plugins: [plugin])
        model.beginPresentation()
        model.updateQuery(plugin.commandTitle)
        await waitForMatches(model)
        model.updateQuery("")
        plugin.commandTitle = "Dim the external monitor"
        model.commandContext.pluginHost.refreshActionPresentations(providerIDs: [plugin.metadata.id])
        model.updateQuery("external monitor")
        XCTAssertTrue(model.results.isEmpty)
        await waitForMatches(model)
        XCTAssertEqual(model.presentation.selectedResult?.title, plugin.commandTitle)
    }

    func testCatalogRefreshKeepsTheSelectedCommandVisibleAndRejectsItsOldTitle() async throws {
        let plugin = SearchableTestPlugin()
        let model = try makeSearchModel(plugins: [plugin])
        model.beginPresentation()
        model.updateQuery("显示器")
        await waitForMatches(model)
        let index = try XCTUnwrap(model.results.firstIndex { $0.title == plugin.commandTitle })
        model.select(at: index)
        let selected = try XCTUnwrap(model.presentation.selectedResult)
        let refreshed = expectation(description: "Updated command displayed")
        let newTitle = "显示器休眠"
        let subscription = model.$presentation.sink { presentation in
            XCTAssertEqual(presentation.selectedResult?.action, selected.action)
            if presentation.selectedResult?.title == newTitle { refreshed.fulfill() }
        }
        defer { subscription.cancel() }

        plugin.commandTitle = newTitle
        plugin.onStateChange?()
        XCTAssertFalse(model.selectQuickResult(.init(index: index, result: selected)))
        XCTAssertNil(model.resultForSubmission(displayed: selected))
        await fulfillment(of: [refreshed], timeout: 5)
        XCTAssertEqual(model.presentation.selectedResult?.title, newTitle)
        XCTAssertNil(model.resultForSubmission(displayed: selected))
    }

    func testChangingShortcutKeepsTheDisplayedCommandActionable() async throws {
        let plugin = SearchableTestPlugin()
        let model = try makeSearchModel(plugins: [plugin])
        let host = model.commandContext.pluginHost
        model.beginPresentation()
        model.updateQuery(plugin.commandTitle)
        await waitForMatches(model)
        let displayed = try XCTUnwrap(model.presentation.selectedResult)
        guard case let .executeAction(reference) = displayed.action else {
            return XCTFail("Expected a runnable command")
        }
        let request = UnifiedSearchQuickSelection.Request(index: 0, result: displayed)
        let updated = expectation(description: "Shortcut indexed")
        let subscription = model.$presentation.first {
            $0.selectedResult?.action == displayed.action && $0.selectedResult?.keywords != displayed.keywords
        }.sink { _ in updated.fulfill() }
        defer { subscription.cancel() }

        let binding = ShortcutBinding(keyCode: UInt16(kVK_ANSI_R), modifiers: [.command, .option])
        XCTAssertEqual(host.setActionShortcutBinding(binding, to: reference), .success)
        XCTAssertEqual(model.resultForSubmission(displayed: displayed)?.action, displayed.action)
        XCTAssertTrue(model.selectQuickResult(request))
        await fulfillment(of: [updated], timeout: 5)
        XCTAssertEqual(model.resultForSubmission(displayed: displayed)?.action, displayed.action)
        XCTAssertTrue(model.selectQuickResult(request))
    }

    func testSearchRefreshesLoginStatusAcrossNormalAndDirectInputPresentations() async throws {
        let service = SearchTestLaunchAtLoginService()
        let model = try makeSearchModel(plugins: [], loginService: service)

        func checkLoginCommand() async {
            model.updateQuery("launch at login")
            await waitForMatches(model)
            let commands = model.results.compactMap { result -> AppHostCommandAction? in
                guard case let .appHostCommand(definition) = result.action else { return nil }
                return definition.action
            }
            XCTAssertEqual(commands, [.setLaunchAtLogin(!service.isRegistered)])
            model.endPresentation()
        }

        service.isRegistered = true
        model.beginPresentation()
        await checkLoginCommand()

        // Wait for the direct presentation's initial check, then simulate a system
        // change while composing a Siri message and return to the search field.
        service.isRegistered = false
        let checked = expectation(description: "Initial login status read")
        let subscription = model.commandContext.launchAtLoginController.$isEnabled
            .first { !$0 }.sink { _ in checked.fulfill() }
        defer { subscription.cancel() }
        model.beginPresentation(prepareIndex: false)
        await fulfillment(of: [checked], timeout: 5)
        service.isRegistered = true
        model.prepareForSearch()
        await checkLoginCommand()
    }

    func testReopeningClearsTheQueryAndSelectsTheLatestRecentCommand() throws {
        let suiteName = "MacToolsSearchReopenTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CommandPaletteRecentStore(userDefaults: defaults)
        let model = UnifiedSearchPaletteModel(
            commandContext: AppHostCommandContext(
                pluginHost: makePluginHostForTests(plugins: [SearchableTestPlugin()]),
                launchAtLoginController: LaunchAtLoginController(service: SearchTestLaunchAtLoginService()),
                appearanceUserDefaults: defaults
            ),
            recentStore: store
        )

        model.updateQuery("快捷键目标")
        model.endPresentation()
        let reference = ActionReference(key: ActionKey(providerID: "searchable", actionID: "sleep"))
        XCTAssertTrue(store.recordSuccessful(reference))
        model.beginPresentation()
        XCTAssertEqual(model.query, "")
        XCTAssertEqual(model.presentation.selectedResult?.action, .executeAction(reference))

        model.endPresentation()
        XCTAssertTrue(store.clear())
        model.beginPresentation()
        XCTAssertEqual(model.sections.map(\.kind), [.suggested])
        XCTAssertEqual(model.presentation.selectedIndex, 0)
        model.endPresentation()
    }

    func testSearchUsesTitleDescriptionAndKeywordsWithAllTokenMatching() async throws {
        let plugin = SearchableTestPlugin()
        let host = makePluginHostForTests(plugins: [plugin])
        let index = try await MacToolsSearchIndexBuilder.build(pluginHost: host)

        XCTAssertEqual(
            index.results(matching: "快捷键 目标").first?.title,
            "快捷键目标"
        )
        XCTAssertTrue(
            index.results(matching: "外接 屏幕").contains {
                $0.title == "快捷键目标"
            }
        )
        XCTAssertTrue(index.results(matching: "不存在 屏幕").isEmpty)
    }

    func testRecencyOnlyBreaksEquivalentLexicalMatches() {
        let exact = MacToolsSearchResult(
            id: "exact",
            kind: .command,
            title: "Display",
            subtitle: "",
            detail: "",
            keywords: [],
            systemImage: "display",
            action: .executeAction(
                ActionReference(key: ActionKey(providerID: "plugin", actionID: "exact"))
            ),
            confirmation: nil,
            suggestionPriority: nil
        )
        let recentPrefixReference = ActionReference(
            key: ActionKey(providerID: "plugin", actionID: "prefix")
        )
        let recentPrefix = MacToolsSearchResult(
            id: "prefix",
            kind: .command,
            title: "Display Settings",
            subtitle: "",
            detail: "",
            keywords: [],
            systemImage: "display",
            action: .executeAction(recentPrefixReference),
            confirmation: nil,
            suggestionPriority: nil
        )
        let index = MacToolsSearchIndex(items: [recentPrefix, exact])

        XCTAssertEqual(
            index.results(
                matching: "display",
                recentReferences: [recentPrefixReference]
            ).map(\.id),
            ["exact", "prefix"]
        )
    }

    func testZeroQuerySectionsDeduplicateRecentFromSuggested() {
        let recent = searchResult(id: "recent", kind: .command)
        let suggested = searchResult(id: "suggested", kind: .navigation)

        let sections = MacToolsSearchPresentation.openingSections(
            suggestions: [recent, suggested],
            recentResults: [recent]
        )

        XCTAssertEqual(sections.map(\.kind), [.recent, .suggested])
        XCTAssertEqual(sections[0].results.map(\.id), ["recent"])
        XCTAssertEqual(sections[1].results.map(\.id), ["suggested"])
        let presentation = MacToolsSearchPresentation(sections: sections)
        let rows = sections.flatMap { presentation.rows(in: $0) }
        XCTAssertEqual(rows.compactMap(\.quickSelectionNumber), [1, 2])
        XCTAssertEqual(rows.filter(\.isSelected).map(\.result.id), [recent.id])
    }

    func testSelectionAndQuickNumbersFollowReorderedResults() {
        let command = searchResult(id: "increase-volume", kind: .command)
        let setting = searchResult(id: "volume-shortcuts", kind: .setting)
        let recent = MacToolsSearchSection(kind: .recent, results: [command])
        let opening = MacToolsSearchPresentation(sections: [recent])
        let section = MacToolsSearchSection(kind: .results, results: [setting, command])
        var presentation = MacToolsSearchPresentation(sections: [section])
        let rows = Array(presentation.rows(in: section))
        XCTAssertEqual(rows.filter(\.isSelected).map(\.result.id), [setting.id])
        XCTAssertEqual(rows.compactMap(\.quickSelectionNumber), [1, 2])
        XCTAssertNotEqual(opening.selectedRowID, rows[1].id)

        var displayed = presentation
        XCTAssertEqual(presentation.moveSelection(by: 1, displayed: &displayed), command)
        XCTAssertEqual(presentation.selectedResult, command)
        XCTAssertEqual(presentation.selectionForSubmission(displayed: displayed.selectedResult), command)
        XCTAssertEqual(presentation.selectedRowID, rows[1].id)
        XCTAssertEqual(presentation.rows(in: section).filter(\.isSelected).map(\.result.id), [command.id])

        // A refresh can reorder the rows between Down and Return, before the field redraws.
        let reordered = MacToolsSearchPresentation(
            sections: [.init(kind: .results, results: [command, setting])],
            preserving: presentation
        )
        XCTAssertEqual(reordered.selectionForSubmission(displayed: displayed.selectedResult), command)

        let refreshed = MacToolsSearchPresentation(
            sections: [.init(kind: .results, results: [setting])],
            preserving: reordered
        )
        XCTAssertNil(refreshed.selectionForSubmission(displayed: displayed.selectedResult))
        XCTAssertEqual(refreshed.selectionForSubmission(displayed: setting), setting)
    }

    func testArrowKeysFollowDisplayedOrderUntilRedraw() {
        let first = searchResult(id: "first", kind: .command)
        let second = searchResult(id: "second", kind: .command)
        let inserted = searchResult(id: "new", kind: .command)
        var displayed = MacToolsSearchPresentation(sections: [.init(kind: .results, results: [first, second])])
        var current = MacToolsSearchPresentation(
            sections: [.init(kind: .results, results: [first, inserted, second])],
            preserving: displayed
        )

        XCTAssertEqual(current.moveSelection(by: 1, displayed: &displayed), second)
        XCTAssertEqual(current.selectionForSubmission(displayed: displayed.selectedResult), second)
        XCTAssertEqual(current.moveSelection(by: 1, displayed: &displayed), first)
        XCTAssertEqual(current.moveSelection(by: -1, displayed: &displayed), second)

        var removed = MacToolsSearchPresentation(sections: [.init(kind: .results, results: [second, inserted])])
        XCTAssertNil(removed.moveSelection(by: -1, displayed: &displayed))
        XCTAssertNil(removed.selectionForSubmission(displayed: displayed.selectedResult))

        var loading = MacToolsSearchPresentation(sections: [])
        XCTAssertNil(current.moveSelection(by: 1, displayed: &loading))
        XCTAssertNil(current.selectionForSubmission(displayed: loading.selectedResult))
    }

    func testCatalogInsertionKeepsTheSelectedShortcutTarget() throws {
        func shortcut(_ name: String, position: Int) throws -> MacToolsSearchResult {
            let reference = ActionReference(
                key: ActionKey(providerID: "shortcuts", actionID: "run"),
                parameters: try ActionParameterSet(["target": .string(name)])
            )
            return searchResult(
                id: MacToolsSearchResultID.action(reference: reference, catalogIndex: position),
                kind: .command, title: name, action: .executeAction(reference)
            )
        }

        let original = try shortcut("Music", position: 0)
        let before = MacToolsSearchPresentation(sections: [.init(kind: .results, results: [original])])
        let after = MacToolsSearchPresentation(
            sections: [.init(kind: .results, results: [
                try shortcut("Lights", position: 0), try shortcut("Music", position: 1)
            ])],
            preserving: before
        )
        XCTAssertEqual(after.selectedResult?.action, original.action)
        XCTAssertEqual(after.selectedRowID, before.selectedRowID)
    }

    func testSearchIndexUsesUniqueStableIdentifiers() async throws {
        let index = try await MacToolsSearchIndexBuilder.build(
            pluginHost: makePluginHostForTests(plugins: [SearchableTestPlugin()])
        )

        XCTAssertEqual(Set(index.items.map(\.id)).count, index.items.count)
    }

    func testPluginHostPerformsOnlyDeclaredCommands() {
        let plugin = SearchableTestPlugin()
        let host = makePluginHostForTests(plugins: [plugin])
        let definition = plugin.commandDefinitions[0]

        XCTAssertTrue(
            host.performCommand(
                pluginID: plugin.metadata.id,
                expectedDefinition: definition
            )
        )
        XCTAssertFalse(
            host.performCommand(
                pluginID: "missing",
                expectedDefinition: definition
            )
        )

        XCTAssertEqual(plugin.performedCommandIDs, ["sleep"])
    }

    func testPluginHostValidatesLiveExactSettingsTargets() async throws {
        let plugin = SearchableTestPlugin()
        let host = makePluginHostForTests(plugins: [plugin])
        let index = try await MacToolsSearchIndexBuilder.build(pluginHost: host)
        let targets = index.items.compactMap { item -> PluginSettingsSearchTarget? in
            guard
                case let .navigate(_, .plugin(target)) = item.action,
                target.pluginID == plugin.metadata.id
            else {
                return nil
            }
            return target
        }

        XCTAssertFalse(targets.isEmpty)
        XCTAssertTrue(targets.allSatisfy(host.hasPluginSettingsSearchTarget))
        XCTAssertFalse(
            host.hasPluginSettingsSearchTarget(
                PluginSettingsSearchTarget(
                    pluginID: plugin.metadata.id,
                    entryID: "removed-entry"
                )
            )
        )
        XCTAssertFalse(
            host.hasPluginSettingsSearchTarget(
                PluginSettingsSearchTarget(
                    pluginID: plugin.metadata.id,
                    entryID: "hidden-row"
                )
            )
        )
    }

    func testAppCommandFailsWithoutPresentationRouting() {
        let host = makePluginHostForTests(plugins: [])

        XCTAssertFalse(host.performAppCommand(.toggleDashboard))
    }

    private func makeSearchModel(
        plugins: [any MacToolsPlugin],
        loginService: SearchTestLaunchAtLoginService? = nil
    ) throws -> UnifiedSearchPaletteModel {
        let suiteName = "MacToolsSearchTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return UnifiedSearchPaletteModel(
            commandContext: AppHostCommandContext(
                pluginHost: makePluginHostForTests(
                    plugins: plugins, suiteName: suiteName,
                    globalShortcutManager: GlobalShortcutManager(registrar: FakeCarbonHotKeyRegistrar())
                ),
                launchAtLoginController: LaunchAtLoginController(
                    service: loginService ?? SearchTestLaunchAtLoginService()
                ),
                appearanceUserDefaults: defaults
            ),
            recentStore: CommandPaletteRecentStore(userDefaults: defaults)
        )
    }

    private func waitForMatches(_ model: UnifiedSearchPaletteModel) async {
        let ready = expectation(description: "Search results ready")
        let subscription = model.$presentation
            .first { $0.sections.first?.kind == .results }
            .sink { _ in ready.fulfill() }
        await fulfillment(of: [ready], timeout: 5)
        withExtendedLifetime(subscription) {}
    }

    private func marketplaceDiscoveryItem(
        title: String = "Catalog Tool",
        staticActionTitle: String = "Temporary cleanup",
        dynamicTemplateTitle: String = "Saved profiles"
    ) -> PluginManagementItem {
        PluginManagementItem(
            id: "catalog-tool", title: title, summary: "Available capabilities",
            version: "1.0.0", state: .available, packageURL: nil,
            requiresRestartToFullyUnload: false, releaseNotesURL: nil,
            productMetadata: PluginProductMetadata(
                presentation: nil, discovery: nil, requirements: nil, privacy: nil,
                actions: .init(providers: [.init(
                    id: "catalog-provider", kind: "native",
                    staticActions: [.init(
                        id: "cleanup", title: .init(["en": staticActionTitle]),
                        description: .init(["en": "Remove temporary files"]),
                        keywords: ["cache"], systemImage: "trash", parameters: [],
                        parameterSummary: nil, permissionIDs: [], risk: "confirmation-required",
                        surfaces: ["unified-search"], automaticEligible: false,
                        externalInvocation: "disabled"
                    )],
                    dynamicTemplates: [.init(
                        id: "profiles", title: .init(["en": dynamicTemplateTitle]),
                        description: .init(["en": "Choose a saved profile"]),
                        entrySource: "local-profiles", keywords: ["preset"], parameters: [],
                        parameterSummary: .init(["en": "Profile name"]),
                        localOnlyIdentity: true, riskVariesByEntry: nil,
                        automaticEligibilityVariesByEntry: nil, permissionIDs: [],
                        risk: "normal", surfaces: ["unified-search"], automaticEligible: false,
                        externalInvocation: "disabled"
                    )]
                )]),
                setup: nil, relationships: nil
            )
        )
    }

    private func searchResult(
        id: String,
        kind: MacToolsSearchResultKind,
        title: String? = nil,
        action: MacToolsSearchAction = .navigate(destination: .general, target: nil)
    ) -> MacToolsSearchResult {
        MacToolsSearchResult(
            id: id,
            kind: kind,
            title: title ?? id,
            subtitle: "",
            detail: "",
            keywords: [],
            systemImage: "magnifyingglass",
            action: action,
            confirmation: nil,
            suggestionPriority: nil
        )
    }

    private func appHostCommandDefinition(
        id: String,
        action: AppHostCommandAction
    ) -> AppHostCommandDefinition {
        AppHostCommandDefinition(
            id: id,
            title: AppShortcutAction.toggleDashboard.title,
            description: AppShortcutAction.toggleDashboard.description,
            keywords: [],
            systemImage: AppShortcutAction.toggleDashboard.systemImage,
            confirmation: nil,
            action: action
        )
    }
}

@MainActor
private final class SearchTestLaunchAtLoginService: LaunchAtLoginServicing {
    var isRegistered = false

    func register() throws {
        isRegistered = true
    }

    func unregister() throws {
        isRegistered = false
    }
}

@MainActor
private final class SearchableTestPlugin:
    MacToolsPlugin, PluginGroupedShortcutSettingsProviding, PluginSettingsSearchProviding, PluginCommandProviding {
    var panelItems: [PluginPanelItem] {
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: rowDescriptor, state: rowState,
                 action: { [weak self] in self?.handleAction($0) }),
        ]
    }

    static let customEntryID = "shortcut-target"
    var usesShortcutGroup = false

    let metadata = PluginMetadata(
        id: "searchable",
        title: "显示工具",
        iconName: "display",
        iconTint: Color(nsColor: .systemBlue),
        order: 1,
        defaultDescription: "管理内建和外接显示器亮度"
    )
    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .disclosure,
        menuActionBehavior: .keepPresented
    )
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?
    var performedCommandIDs: [String] = []
    var commandTitle = "让显示器休眠"

    var shortcutSettingsGroups: [PluginShortcutSettingsGroupConfiguration] {
        guard usesShortcutGroup else { return [] }
        return [PluginShortcutSettingsGroupConfiguration(
            id: "primary-shortcuts",
            title: "Primary Shortcuts",
            systemImage: "keyboard",
            shortcutDefinitionIDs: ["decrease"]
        )]
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: metadata.defaultDescription,
            isOn: false,
            isEnabled: true,
            isAvailable: true,
            detail: nil,
            errorMessage: nil
        )
    }

    var settingsPage: PluginSettingsPage? {
        .form(
            description: metadata.defaultDescription,
            sections: [
                PluginSettingsSection(
                    id: "automatic",
                    title: "自动切换",
                    rows: [
                        PluginSettingsRow(
                            id: "automatic-status",
                            title: "自动切换",
                            description: "根据屏幕状态自动切换亮度。",
                            control: .status(
                                text: "已开启",
                                systemImage: "checkmark.circle",
                                tone: .positive,
                                actionTitle: nil
                            )
                        )
                    ]
                ),
                PluginSettingsSection(
                    id: "temporarily-unavailable",
                    title: "暂不可用设置",
                    isVisible: false,
                    rows: [
                        PluginSettingsRow(
                            id: "hidden-row",
                            title: "暂不可用设置",
                            control: .toggle(isOn: false)
                        )
                    ]
                )
            ]
        )
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        [
            PluginPermissionRequirement(
                id: "accessibility",
                kind: .accessibility,
                title: "辅助功能授权",
                description: "允许控制显示器。"
            )
        ]
    }

    var shortcutDefinitions: [PluginShortcutDefinition] {
        [
            PluginShortcutDefinition(
                id: "decrease",
                title: "降低亮度",
                description: "降低目标显示器亮度。",
                actionID: "decrease",
                scope: .global,
                defaultBinding: nil,
                isRequired: false,
                settingsGroupID: usesShortcutGroup ? "primary-shortcuts" : nil,
                settingsGroupTitle: usesShortcutGroup ? "Primary Shortcuts" : nil
            )
        ]
    }

    var settingsSearchEntries: [PluginSettingsSearchEntry] {
        [
            PluginSettingsSearchEntry(
                id: Self.customEntryID,
                title: "快捷键目标",
                description: "选择亮度快捷键控制的外接显示器。",
                keywords: ["屏幕", "作用范围"],
                systemImage: "display.2"
            )
        ]
    }

    var commandDefinitions: [PluginCommandDefinition] {
        [
            PluginCommandDefinition(
                id: "sleep",
                title: commandTitle,
                description: "立即让所有屏幕进入休眠。",
                systemImage: "display"
            )
        ]
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(isGranted: false, footnote: nil)
    }

    func handleAction(_ action: PluginPanelAction) {}

    func handleCommand(id: String) {
        performedCommandIDs.append(id)
    }
}

@MainActor
private final class SurfaceOnlySearchTestPlugin: MacToolsPlugin {
    var panelItems: [PluginPanelItem] {
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: rowDescriptor, state: rowState,
                 action: { [weak self] in self?.handleAction($0) }),
        ]
    }

    let metadata = PluginMetadata(
        id: "surface-only",
        title: "锁定屏幕",
        iconName: "lock",
        iconTint: Color(nsColor: .systemGray),
        order: 2,
        defaultDescription: "立即锁定屏幕"
    )
    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .button,
        menuActionBehavior: .dismissBeforeHandling
    )
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: metadata.defaultDescription,
            isOn: false,
            isEnabled: true,
            isAvailable: true,
            detail: nil,
            errorMessage: nil
        )
    }

    func handleAction(_ action: PluginPanelAction) {}
}
