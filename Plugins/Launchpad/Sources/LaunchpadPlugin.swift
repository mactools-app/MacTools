import Combine
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class LaunchpadPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        LaunchpadPluginProvider(context: context)
    }
}

private struct LaunchpadPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [
            LaunchpadPlugin(
                context: context,
                localization: PluginLocalization(bundle: context.resourceBundle)
            ),
        ]
    }
}

enum LaunchpadSettingsSearchEntryID {
    static let windowMode = "window.mode"
    static let hotCorner = "window.hotCorner"
    static let windowSize = "window.size"
    static let showNames = "appearance.showNames"
    static let iconSize = "appearance.iconSize"
    static let labelSize = "appearance.labelSize"
    static let labelWeight = "appearance.labelWeight"
    static let labelColor = "appearance.labelColor"
    static let backgroundStyle = "background.style"
    static let backgroundMaterial = "background.material"
    static let backgroundDim = "background.dim"
    static let autoColumns = "grid.autoColumns"
    static let columns = "grid.columns"
    static let customOrder = "sorting.customOrder"
    static let hiddenApps = "hiddenApps"
}

@MainActor
final class LaunchpadPlugin:
    MacToolsPlugin,
    PluginActionProviding,
    PluginLegacyActionShortcutProviding,
    PluginSettingsSearchProviding {
    var panelItems: [PluginPanelItem] {
        let state = rowState
        let descriptor = rowDescriptor
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: descriptor, state: state,
                 action: { [weak self] in self?.handleAction($0) }),
            .iconWidget(
                id: "quick-control",
                title: localization.string("metadata.title", defaultValue: metadata.title),
                systemImage: metadata.iconName,
                control: .button,
                state: state,
                menuActionBehavior: descriptor.menuActionBehavior,
                action: { [weak self] in self?.handleAction($0) }
            ),
        ]
    }

    private enum ControlID {
        static let execute = "execute"
    }
    private enum ActionID {
        static let toggle = "toggleLaunchpad"
    }
    private enum ShortcutID {
        static let toggle = "launchpad.toggle"
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "launchpad",
            title: localization.string("metadata.title", defaultValue: "启动台"),
            iconName: "square.grid.3x3.fill",
            iconTint: Color(nsColor: .systemBlue),
            order: 12,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "唤出应用网格，搜索并启动"
            )
        )
    }

    let rowDescriptor: PluginPanelRowDescriptor

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "LaunchpadPlugin"
    )

    let preferences: LaunchpadPreferences
    let layoutStore: LaunchpadLayoutStore
    private var isActive = false
    private let portablePreferences: LaunchpadPortablePreferences
    private let overlay: LaunchpadOverlayController
    private let localization: PluginLocalization
    private let hotCornerMonitor = LaunchpadHotCornerMonitor()
    private var cancellables = Set<AnyCancellable>()

    init(
        context: PluginRuntimeContext,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.localization = localization
        self.rowDescriptor = PluginPanelRowDescriptor(
            controlStyle: .button,
            menuActionBehavior: .dismissBeforeHandling,
            buttonTitleProvider: { localization.string("panel.button.open", defaultValue: "打开") }
        )
        let preferences = LaunchpadPreferences(storage: context.storage)
        // Same scoped storage as preferences; owned here so the layout (and its @Published
        // changes) outlives individual overlay sessions and drives grid re-renders.
        let layoutStore = LaunchpadLayoutStore(storage: context.storage)
        self.preferences = preferences
        self.layoutStore = layoutStore
        let overlay = LaunchpadOverlayController(
            preferences: preferences,
            layoutStore: layoutStore,
            localization: localization
        )
        self.overlay = overlay
        self.portablePreferences = LaunchpadPortablePreferences(storage: context.storage, preferences: preferences, layoutStore: layoutStore,
            beforePublishing: { [weak overlay] in overlay?.close(restoringFocus: false, discardingEdits: true) })
        overlay.onDidClose = { [weak self] in
            guard let self, !self.portablePreferences.isRestoring else { return }
            self.portablePreferences.rebindAvailableApplications()
        }
        overlay.onAppsDidReload = { [weak self] in
            guard let self, !self.overlay.isVisible else { return }
            self.portablePreferences.rebindAvailableApplications()
        }

        hotCornerMonitor.onTrigger = { [weak self] in self?.openLaunchpad() }
        // Apply the saved corner now and whenever the user changes it in settings.
        preferences.$hotCorner
            .sink { [weak self] corner in
                guard let self, self.isActive, !self.portablePreferences.isRestoring else { return }
                self.hotCornerMonitor.update(corner: corner)
            }
            .store(in: &cancellables)
        preferences.$windowMode
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, !self.portablePreferences.isRestoring else { return }
                self.onStateChange?()
            }
            .store(in: &cancellables)
        preferences.$backgroundStyle
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, !self.portablePreferences.isRestoring else { return }
                self.onStateChange?()
            }
            .store(in: &cancellables)
        preferences.$columns
            .map { $0 != LaunchpadPreferences.autoColumns }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, !self.portablePreferences.isRestoring else { return }
                self.onStateChange?()
            }
            .store(in: &cancellables)
        layoutStore.$layout
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, !self.portablePreferences.isRestoring else { return }
                self.onStateChange?()
            }
            .store(in: &cancellables)
        preferences.$hiddenAppIDs
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, !self.portablePreferences.isRestoring else { return }
                self.onStateChange?()
            }
            .store(in: &cancellables)
    }

    var settingsSearchEntries: [PluginSettingsSearchEntry] {
        let windowTitle = localization.string("settings.window.title", defaultValue: "窗口")
        let appearanceTitle = localization.string("settings.appearance.title", defaultValue: "外观")
        let backgroundTitle = localization.string("settings.background.title", defaultValue: "背景")
        let gridTitle = localization.string("settings.grid.title", defaultValue: "网格")

        var entries: [PluginSettingsSearchEntry] = [
            PluginSettingsSearchEntry(
                id: LaunchpadSettingsSearchEntryID.windowMode,
                title: localization.string("settings.window.mode.title", defaultValue: "唤出方式"),
                description: preferences.windowMode.description(localization: localization),
                keywords: [windowTitle]
                    + LaunchpadPreferences.WindowMode.allCases.map { $0.label(localization: localization) },
                systemImage: "macwindow"
            ),
            PluginSettingsSearchEntry(
                id: LaunchpadSettingsSearchEntryID.hotCorner,
                title: localization.string("settings.hotCorner.title", defaultValue: "热区唤起"),
                description: localization.string(
                    "settings.hotCorner.description",
                    defaultValue: "光标停在所选屏幕角落即唤出启动台"
                ),
                keywords: [windowTitle]
                    + LaunchpadPreferences.HotCorner.allCases.map { $0.label(localization: localization) },
                systemImage: "macwindow"
            ),
        ]

        if preferences.windowMode == .compact {
            entries.append(
                PluginSettingsSearchEntry(
                    id: LaunchpadSettingsSearchEntryID.windowSize,
                    title: localization.string("settings.window.size.title", defaultValue: "窗口大小"),
                    description: localization.string(
                        "settings.window.size.description",
                        defaultValue: "紧凑窗口占屏幕的比例"
                    ),
                    keywords: [
                        windowTitle,
                        LaunchpadPreferences.WindowMode.compact.label(localization: localization),
                    ],
                    systemImage: "macwindow"
                )
            )
        }

        entries.append(contentsOf: [
            PluginSettingsSearchEntry(
                id: LaunchpadSettingsSearchEntryID.showNames,
                title: localization.string("settings.appearance.showNames.title", defaultValue: "显示应用名称"),
                description: localization.string(
                    "settings.appearance.showNames.description",
                    defaultValue: "关闭后仅显示图标，排列更紧凑"
                ),
                keywords: [appearanceTitle],
                systemImage: "paintbrush"
            ),
            PluginSettingsSearchEntry(
                id: LaunchpadSettingsSearchEntryID.iconSize,
                title: localization.string("settings.appearance.iconSize.title", defaultValue: "图标大小"),
                description: localization.string(
                    "settings.appearance.iconSize.description",
                    defaultValue: "每页行列数随之变化"
                ),
                keywords: [appearanceTitle],
                systemImage: "paintbrush"
            ),
            PluginSettingsSearchEntry(
                id: LaunchpadSettingsSearchEntryID.labelSize,
                title: localization.string("settings.appearance.labelSize.title", defaultValue: "标签字号"),
                description: localization.string(
                    "settings.appearance.labelSize.description",
                    defaultValue: "与图标大小协调缩放"
                ),
                keywords: [appearanceTitle]
                    + LaunchpadLabelSize.allCases.map { $0.label(localization: localization) },
                systemImage: "paintbrush"
            ),
            PluginSettingsSearchEntry(
                id: LaunchpadSettingsSearchEntryID.labelWeight,
                title: localization.string("settings.appearance.labelWeight.title", defaultValue: "标签字重"),
                description: localization.string(
                    "settings.appearance.labelWeight.description",
                    defaultValue: "应用名称与文件夹标题共用"
                ),
                keywords: [appearanceTitle]
                    + LaunchpadLabelWeight.allCases.map { $0.label(localization: localization) },
                systemImage: "paintbrush"
            ),
            PluginSettingsSearchEntry(
                id: LaunchpadSettingsSearchEntryID.labelColor,
                title: localization.string("settings.appearance.labelColor.title", defaultValue: "标签颜色"),
                description: localization.string(
                    "settings.appearance.labelColor.description",
                    defaultValue: "深色背景下可选浅色更清晰"
                ),
                keywords: [appearanceTitle]
                    + LaunchpadLabelColor.allCases.map { $0.label(localization: localization) },
                systemImage: "paintbrush"
            ),
            PluginSettingsSearchEntry(
                id: LaunchpadSettingsSearchEntryID.backgroundStyle,
                title: localization.string("settings.background.style.title", defaultValue: "玻璃风格"),
                description: preferences.backgroundStyle.description(localization: localization),
                keywords: [backgroundTitle]
                    + LaunchpadBackgroundStyle.allCases.map { $0.label(localization: localization) },
                systemImage: "circle.lefthalf.filled"
            ),
        ])

        if preferences.backgroundStyle == .custom {
            entries.append(contentsOf: [
                PluginSettingsSearchEntry(
                    id: LaunchpadSettingsSearchEntryID.backgroundMaterial,
                    title: localization.string("settings.background.material.title", defaultValue: "玻璃材质"),
                    description: localization.string(
                        "settings.background.material.description",
                        defaultValue: "背景玻璃的取样材质"
                    ),
                    keywords: [backgroundTitle]
                        + LaunchpadGlassMaterial.allCases.map { $0.label(localization: localization) },
                    systemImage: "circle.lefthalf.filled"
                ),
                PluginSettingsSearchEntry(
                    id: LaunchpadSettingsSearchEntryID.backgroundDim,
                    title: localization.string("settings.background.dim.title", defaultValue: "背景暗化"),
                    description: localization.string(
                        "settings.background.dim.description",
                        defaultValue: "数值越大背景越暗"
                    ),
                    keywords: [
                        backgroundTitle,
                        LaunchpadBackgroundStyle.custom.label(localization: localization),
                    ],
                    systemImage: "circle.lefthalf.filled"
                ),
            ])
        }

        entries.append(
            PluginSettingsSearchEntry(
                id: LaunchpadSettingsSearchEntryID.autoColumns,
                title: localization.string("settings.grid.autoColumns.title", defaultValue: "自动列数"),
                description: localization.string(
                    "settings.grid.autoColumns.description",
                    defaultValue: "按窗口宽度自动排布"
                ),
                keywords: [gridTitle],
                systemImage: "square.grid.3x3"
            )
        )

        if preferences.columns != LaunchpadPreferences.autoColumns {
            entries.append(
                PluginSettingsSearchEntry(
                    id: LaunchpadSettingsSearchEntryID.columns,
                    title: localization.string("settings.grid.columns.title", defaultValue: "每行图标"),
                    description: localization.string(
                        "settings.grid.columns.description",
                        defaultValue: "固定每行的应用数量"
                    ),
                    keywords: [gridTitle],
                    systemImage: "square.grid.3x3"
                )
            )
        }

        if layoutStore.layout != nil {
            entries.append(
                PluginSettingsSearchEntry(
                    id: LaunchpadSettingsSearchEntryID.customOrder,
                    title: localization.string("settings.sorting.customOrder.title", defaultValue: "自定义排序"),
                    description: localization.string(
                        "settings.sorting.customOrder.description",
                        defaultValue: "已手动调整过应用顺序"
                    ),
                    keywords: [
                        localization.string("settings.sorting.title", defaultValue: "排序"),
                        localization.string("settings.sorting.restoreAlphabetical", defaultValue: "恢复字母序"),
                    ],
                    systemImage: "arrow.up.arrow.down"
                )
            )
        }

        if !preferences.hiddenAppIDs.isEmpty {
            let hiddenAppNames = preferences.hiddenAppIDs
                .map(hiddenAppName(for:))
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            entries.append(
                PluginSettingsSearchEntry(
                    id: LaunchpadSettingsSearchEntryID.hiddenApps,
                    title: localization.string("settings.hiddenApps.title", defaultValue: "隐藏的应用"),
                    description: localization.string("settings.hiddenApps.restoreAll", defaultValue: "全部恢复"),
                    keywords: [
                        localization.string("settings.hiddenApps.restore", defaultValue: "恢复"),
                        localization.string("settings.hiddenApps.restoreAll", defaultValue: "全部恢复"),
                    ] + hiddenAppNames,
                    systemImage: "eye.slash"
                )
            )
        }

        return entries
    }

    private func hiddenAppName(for id: String) -> String {
        portablePreferences.applicationName(for: id)
            ?? URL(fileURLWithPath: id).deletingPathExtension().lastPathComponent
    }

    var settingsPage: PluginSettingsPage? {
        let pluginID = metadata.id
        return .form(description: metadata.defaultDescription, sections: [
            PluginSettingsSection(
                id: "window",
                title: localization.string("settings.window.title", defaultValue: "窗口"),
                systemImage: "macwindow",
                presentation: .edgeToEdge
            ) { [pluginID, preferences, layoutStore, localization] _ in
                LaunchpadSettingsView(
                    pluginID: pluginID,
                    preferences: preferences,
                    layoutStore: layoutStore,
                    localization: localization,
                    sectionKind: .window
                )
            },
            PluginSettingsSection(
                id: "appearance",
                title: localization.string("settings.appearance.title", defaultValue: "外观"),
                systemImage: "paintbrush",
                presentation: .edgeToEdge
            ) { [pluginID, preferences, layoutStore, localization] _ in
                LaunchpadSettingsView(
                    pluginID: pluginID,
                    preferences: preferences,
                    layoutStore: layoutStore,
                    localization: localization,
                    sectionKind: .appearance
                )
            },
            PluginSettingsSection(
                id: "background",
                title: localization.string("settings.background.title", defaultValue: "背景"),
                systemImage: "circle.lefthalf.filled",
                presentation: .edgeToEdge
            ) { [pluginID, preferences, layoutStore, localization] _ in
                LaunchpadSettingsView(
                    pluginID: pluginID,
                    preferences: preferences,
                    layoutStore: layoutStore,
                    localization: localization,
                    sectionKind: .background
                )
            },
            PluginSettingsSection(
                id: "grid",
                title: localization.string("settings.grid.title", defaultValue: "网格"),
                systemImage: "square.grid.3x3",
                presentation: .edgeToEdge
            ) { [pluginID, preferences, layoutStore, localization] _ in
                LaunchpadSettingsView(
                    pluginID: pluginID,
                    preferences: preferences,
                    layoutStore: layoutStore,
                    localization: localization,
                    sectionKind: .grid
                )
            },
            PluginSettingsSection(
                id: "sorting",
                title: localization.string("settings.sorting.title", defaultValue: "排序"),
                systemImage: "arrow.up.arrow.down",
                presentation: .edgeToEdge,
                isVisible: layoutStore.layout != nil
            ) { [pluginID, preferences, layoutStore, localization] _ in
                LaunchpadSettingsView(
                    pluginID: pluginID,
                    preferences: preferences,
                    layoutStore: layoutStore,
                    localization: localization,
                    sectionKind: .sorting
                )
            },
            PluginSettingsSection(
                id: "hidden-apps",
                title: localization.string("settings.hiddenApps.title", defaultValue: "隐藏的应用"),
                systemImage: "eye.slash",
                presentation: .edgeToEdge,
                isVisible: !preferences.hiddenAppIDs.isEmpty
            ) { [pluginID, preferences, layoutStore, localization] _ in
                LaunchpadSettingsView(
                    pluginID: pluginID,
                    preferences: preferences,
                    layoutStore: layoutStore,
                    localization: localization,
                    sectionKind: .hiddenApps, retainedApplicationName: { self.portablePreferences.applicationName(for: $0) }
                )
            }
        ])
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

    var shortcutDefinitions: [PluginShortcutDefinition] {
        [
            PluginShortcutDefinition(
                id: ShortcutID.toggle,
                title: localization.string("shortcut.toggle.title", defaultValue: "打开启动台"),
                description: localization.string(
                    "shortcut.toggle.description",
                    defaultValue: "全局快捷键唤出或收起应用网格。默认未设置，可在此自定义。"
                ),
                actionID: ActionID.toggle,
                scope: .global,
                defaultBinding: nil,        // v1: do not claim system or user hotkeys by default.
                isRequired: false
            )
        ]
    }

    func handleAction(_ action: PluginPanelAction) {
        guard case let .invokeAction(controlID) = action, controlID == ControlID.execute else {
            return
        }
        openLaunchpad()
    }

    func handleShortcutAction(id: String) {
        guard id == ActionID.toggle else { return }
        openLaunchpad()
    }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle),
                title: localization.string("shortcut.toggle.title", defaultValue: "打开启动台"),
                description: localization.string(
                    "shortcut.toggle.description",
                    defaultValue: "全局快捷键唤出或收起应用网格。默认未设置，可在此自定义。"
                ),
                keywords: [
                    localization.string("metadata.title", defaultValue: "启动台"),
                    localization.string("shortcut.toggle.title", defaultValue: "打开启动台"),
                    "Launchpad",
                ],
                systemImage: metadata.iconName,
                externalInvocationPolicy: .allowed,
                capabilities: [.foregroundInteractive, .opensInterface]
            ),
        ]
    }

    var legacyActionShortcutAssignments: [LegacyActionShortcutAssignment] {
        guard let binding = shortcutBindingResolver?(ShortcutID.toggle) else {
            return []
        }
        return [
            LegacyActionShortcutAssignment(
                reference: ActionReference(
                    key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle)
                ),
                binding: binding,
                legacyShortcutDefinitionID: ShortcutID.toggle
            ),
        ]
    }

    func legacyActionShortcutsDidMigrate() {}

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        openLaunchpad()
        return ActionExecutionHandle { .succeeded() }
    }

    private func openLaunchpad() {
        if !overlay.isVisible { portablePreferences.rebindAvailableApplications() }
        overlay.toggle()
    }

    func activate(context: PluginRuntimeContext) {
        isActive = true
        // Resume after a pause, such as re-enabling the plugin after hiding or disabling it:
        // `deactivate` stopped the cursor poll but
        // the corner preference kept its value, so the `$hotCorner` sink (fires on CHANGE) never
        // re-arms it — re-apply explicitly here.
        hotCornerMonitor.update(corner: preferences.hotCorner)
        // Warm the app catalog in the background now, so the first summon shows
        // icons at once instead of waiting for the disk scan on the hot path.
        overlay.prewarm()
    }

    func deactivate(reason: PluginDeactivationReason) {
        isActive = false
        if reason.requiresStateCleanup {
            hotCornerMonitor.stop()      // stop the cursor poll; no runaway timer
            overlay.close()
        }
    }
}

extension LaunchpadPlugin: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    var onPersistentPreferencesChange: (() -> Void)? {
        get { portablePreferences.onPersistentPreferencesChange }
        set { portablePreferences.onPersistentPreferencesChange = newValue }
    }
    func makePortablePreferencesBackup() -> Data? { portablePreferences.backup() }
    func restorePortablePreferences(from data: Data) { _ = restorePortablePreferencesReportingResult(from: data) }
    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        guard portablePreferences.restore(data) else { return false }
        if isActive { hotCornerMonitor.update(corner: preferences.hotCorner) }
        onStateChange?()
        return true
    }
}
