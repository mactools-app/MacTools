import Foundation
import SwiftUI
import MacToolsPluginKit

public final class WebWallpaperPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        WebWallpaperPluginProvider(context: context)
    }
}

@MainActor
private struct WebWallpaperPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [WebWallpaperPlugin(context: context)]
    }
}

@MainActor
final class WebWallpaperPlugin: MacToolsPlugin, PluginActionProviding, PluginActionShortcutSettingsProviding, PluginSettingsSearchProviding, TrackpadInputServiceConsuming, DisplayTopologyRefreshing, PluginSettingsPresenting, PluginRuntimeLocalizationRefreshing, ObservableObject {
    private enum ActionID {
        static let setEnabled = "set-enabled"
        static let toggle = "toggle"
    }

    private enum ControlID {
        static let globalEnabled = "global-enabled"
        static let recoveryInterval = "recovery-interval"
        static let suspendOnBattery = "suspend-on-battery"
        static let powerSavingMode = "power-saving-mode"
        static let pageList = "page-list"
        static let addLocal = "add-local-file"
        static let addRemote = "add-remote-url"
        static let resetAll = "reset-all"

        // Per-page appearance. Each id is prefixed with the page id so the
        // action handler can attribute the change to the right page.
        static let pagePicker = "page-picker"
        static func opacity(_ page: UUID) -> String { "page-opacity.\(page.uuidString)" }
        static func invert(_ page: UUID) -> String { "page-invert.\(page.uuidString)" }
        static func interactive(_ page: UUID) -> String { "page-interactive.\(page.uuidString)" }
        static func preset(_ page: UUID) -> String { "page-preset.\(page.uuidString)" }
        static func offsetX(_ page: UUID) -> String { "page-offset-x.\(page.uuidString)" }
        static func offsetY(_ page: UUID) -> String { "page-offset-y.\(page.uuidString)" }
        static func sizeMode(_ page: UUID) -> String { "page-size-mode.\(page.uuidString)" }
        static func width(_ page: UUID) -> String { "page-width.\(page.uuidString)" }
        static func height(_ page: UUID) -> String { "page-height.\(page.uuidString)" }
        static func reload(_ page: UUID) -> String { "page-reload.\(page.uuidString)" }
        static func refresh(_ page: UUID) -> String { "page-refresh.\(page.uuidString)" }
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "web-mask",
            title: localization.string("metadata.title", defaultValue: "网页遮罩"),
            iconName: "rectangle.on.rectangle",
            iconTint: Color(nsColor: .labelColor),
            order: 60,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "在桌面层显示本地或远程网页内容，可拖动、可排序"
            )
        )
    }

    var onStateChange: (() -> Void)?
    var requestSettingsPresentation: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .switch,
        menuActionBehavior: .keepPresented
    )

    let controller: WebMaskControlling
    let store: WebMaskConfigurationStoring
    let localization: PluginLocalization
    private let fileSelecting: WebMaskFileSelecting
    private var editingPageID: UUID?
    /// Turns three-finger drags over a mask into opacity or position changes.
    private let trackpadController: WebMaskTrackpadController
    /// Presents the page-management UI in a plugin-owned window (the settings
    /// form has no push navigation).
    private let pageManagementPresenter = WebMaskPageManagementPresenter()

    init(
        context: PluginRuntimeContext = PluginRuntimeContext(pluginID: "web-mask"),
        controller: WebMaskControlling? = nil,
        store: WebMaskConfigurationStoring? = nil,
        fileSelecting: WebMaskFileSelecting? = nil,
        localization: PluginLocalization? = nil
    ) {
        let localization = localization ?? PluginLocalization(bundle: context.resourceBundle)
        self.localization = localization
        self.store = store ?? WebMaskConfigurationStore(context: context)
        self.fileSelecting = fileSelecting ?? WebMaskFileSelector(localization: localization)
        let resolvedController = controller ?? WebMaskController(
            store: self.store,
            pageBuilder: WebMaskPageViewBuilder(),
            localization: localization
        )
        self.controller = resolvedController
        // Built after the controller so it can observe live page views.
        self.trackpadController = WebMaskTrackpadController(
            controller: resolvedController,
            store: self.store
        )
        self.controller.onStateChange = { [weak self] in
            guard let self else { return }
            self.trackpadController.start()
            self.onStateChange?()
        }
    }

    // MARK: - Display topology

    func refreshDisplayTopology() {
        controller.refreshDisplayTopology()
    }

    // MARK: - Runtime localization

    func refreshLocalization() {
        onStateChange?()
    }

    // MARK: - Trackpad

    func setTrackpadInputService(_ service: any TrackpadInputService) {
        trackpadController.setTrackpadInputService(service)
    }

    func trackpadInputPauseDidChange(_ isPaused: Bool) {
        trackpadController.trackpadInputPauseDidChange(isPaused)
    }

    // MARK: - Panel

    var panelItems: [PluginPanelItem] {
        [
            .widget(
                id: "mask-control",
                title: nil,
                systemImage: metadata.iconName,
                initialPlacement: .featurePanel,
                descriptor: PluginPanelWidgetDescriptor(span: PluginPanelWidgetSpan(width: 4, height: 2)!),
                state: PluginPanelWidgetState(
                    subtitle: rowState.subtitle,
                    isActive: rowState.isOn,
                    isEnabled: rowState.isEnabled,
                    isAvailable: rowState.isAvailable,
                    errorMessage: nil
                )
            ) { [weak self] context in
                self?.maskControlView(
                    dismiss: context.dismiss,
                    reportHeight: context.reportContentHeight,
                    isPreview: context.isPreview
                ) ?? AnyView(EmptyView())
            },
        ]
    }

    /// Compact control: enable switch, temporary hide button, and settings.
    private func maskControlView(
        dismiss: @escaping () -> Void,
        reportHeight: @escaping (CGFloat) -> Void,
        isPreview: Bool
    ) -> AnyView {
        let strings = MaskPanelStrings(localization: localization)
        let recoveryRemaining = controller.isGloballyHidden ? controller.recoveryRemaining : nil
        let recoveryDeadline = recoveryRemaining.map { Date().addingTimeInterval($0) }
        let countdownTemplate = localization.string(
            "panel.subtitle.hiddenCountdown",
            defaultValue: "隐藏中 · %@"
        )
        return AnyView(
            WebMaskPanelControlView(
                reportHeight: reportHeight,
                isPreview: isPreview,
                pluginName: localization.string("metadata.title", defaultValue: "网页遮罩"),
                isHidden: controller.isGloballyHidden,
                recoveryDeadline: recoveryDeadline,
                countdownTemplate: countdownTemplate,
                hideTitle: strings.hideAll,
                showTitle: strings.showAll,
                hideShort: strings.hideShort,
                showShort: strings.showShort,
                settingsShort: strings.settingsShort,
                settingsTitle: strings.settings,
                onHideAll: { [weak self] in
                    guard let self else { return }
                    dismiss()
                    if self.controller.isGloballyHidden {
                        self.controller.showAll()
                    } else {
                        self.controller.hideAll()
                    }
                    self.onStateChange?()
                },
                onOpenSettings: { [weak self] in
                    guard let self else { return }
                    dismiss()
                    self.requestSettingsPresentation?()
                }
            )
        )
    }

    var rowState: PluginPanelRowState {
        let configuration = store.configuration

        if !configuration.isEnabled {
            return PluginPanelRowState(
                subtitle: localization.string("panel.subtitle.disabled", defaultValue: "已关闭"),
                isOn: false,
                isEnabled: true,
                isAvailable: true,
                detail: nil,
                errorMessage: nil
            )
        }

        if configuration.pages.isEmpty {
            return PluginPanelRowState(
                subtitle: localization.string("panel.subtitle.empty", defaultValue: "未配置页面"),
                isOn: true,
                isEnabled: true,
                isAvailable: true,
                detail: nil,
                errorMessage: nil
            )
        }

        var subtitle = localization.string(
            "panel.subtitle.pageCount",
            defaultValue: "%lld 个页面"
        )
        subtitle = String(format: subtitle, configuration.pages.count)

        if controller.isGloballyHidden, let remaining = controller.recoveryRemaining {
            let countdown = WebMaskCountdown.format(remaining)
            let template = localization.string(
                "panel.subtitle.hiddenCountdown",
                defaultValue: "隐藏中 · %@"
            )
            subtitle = String(format: template, countdown)
        }

        return PluginPanelRowState(
            subtitle: subtitle,
            isOn: true,
            isEnabled: true,
            isAvailable: true,
            detail: nil,
            errorMessage: nil
        )
    }

    var permissionRequirements: [PluginPermissionRequirement] { [] }
    var shortcutDefinitions: [PluginShortcutDefinition] { [] }

    // MARK: - Actions

    private var shortcutSettingsTitle: String {
        localization.string("settings.shortcuts.title", defaultValue: "快捷键")
    }

    private var shortcutSettingsDescription: String {
        localization.string(
            "settings.shortcuts.description",
            defaultValue: "为网页遮罩的切换、开启和关闭操作分配全局快捷键。"
        )
    }

    var actionShortcutSettingsConfiguration: PluginActionShortcutSettingsConfiguration {
        PluginActionShortcutSettingsConfiguration(
            title: shortcutSettingsTitle,
            description: shortcutSettingsDescription,
            systemImage: "command",
            actionIDs: [ActionID.toggle, ActionID.setEnabled],
            placementAfterSectionID: "global"
        )
    }

    var settingsSearchEntries: [PluginSettingsSearchEntry] {
        [
            PluginSettingsSearchEntry(
                id: PluginActionShortcutSettingsConfiguration.settingsSearchEntryID,
                title: shortcutSettingsTitle,
                description: shortcutSettingsDescription,
                keywords: [
                    metadata.title,
                    localization.string("action.toggle.title", defaultValue: "切换网页遮罩"),
                    localization.string("action.enable.title", defaultValue: "开启网页遮罩"),
                    localization.string("action.disable.title", defaultValue: "关闭网页遮罩"),
                    "shortcut",
                    "hotkey",
                    "keyboard",
                    "web",
                    "mask",
                    "wallpaper",
                    "toggle",
                    "快捷键",
                ],
                systemImage: "command"
            ),
        ]
    }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: [metadata.title, metadata.defaultDescription, "web", "mask", "wallpaper", "overlay"],
                systemImage: metadata.iconName,
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: [metadata.title, metadata.defaultDescription, "web", "mask", "wallpaper", "overlay"],
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(id: "enabled", title: metadata.title, kind: .boolean)
                ],
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
        ]
    }

    var actionCatalogEntries: [ActionCatalogEntry] {
        let isEnabled = store.configuration.isEnabled
        return [
            ActionCatalogEntry(
                reference: toggleActionReference,
                title: localization.string("action.toggle.title", defaultValue: "切换网页遮罩"),
                subtitle: metadata.defaultDescription,
                presentationState: isEnabled ? .active : .inactive
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: true),
                title: localization.string("action.enable.title", defaultValue: "开启网页遮罩"),
                subtitle: metadata.defaultDescription
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: false),
                title: localization.string("action.disable.title", defaultValue: "关闭网页遮罩"),
                subtitle: metadata.defaultDescription
            ),
        ]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        .available
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        let enabled: Bool
        switch invocation.reference.key.actionID {
        case ActionID.toggle:
            enabled = !store.configuration.isEnabled
        case ActionID.setEnabled:
            guard case let .boolean(value)? = invocation.reference.parameters["enabled"] else {
                return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
            }
            enabled = value
        default:
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
        }

        let controller = controller
        return ActionExecutionHandle { [weak self] in
            controller.setEnabled(enabled)
            self?.onStateChange?()
            return .succeeded()
        }
    }

    // MARK: - Settings page

    var settingsPage: PluginSettingsPage? {
        PluginSettingsPage.form(
            description: metadata.defaultDescription,
            sections: [
                globalSection,
                pagesSection,
                appearanceSection,
                behaviorSection,
            ]
        )
    }

    private var globalSection: PluginSettingsSection {
        let configuration = store.configuration
        return PluginSettingsSection(
            id: "global",
            title: localization.string("settings.section.global", defaultValue: "总览"),
            systemImage: "switch.2",
            footer: localization.string(
                "settings.global.footer",
                defaultValue: "开启后，每个启用的页面都会显示在桌面层；网页音视频默认不播放。\n面板说明：月亮 = 暂时隐藏全部（按「隐藏后自动恢复」的时间回来，变成太阳后点一下可立即恢复）；齿轮 = 打开本设置页。远程页面仅接受 HTTPS（或本机/私网明文地址），使用非持久化存储并默认拒绝权限请求。"
            ),
            rows: [
                PluginSettingsRow(
                    id: ControlID.globalEnabled,
                    title: localization.string("settings.global.enabled", defaultValue: "启用网页遮罩"),
                    description: localization.string(
                        "settings.global.enabled.help",
                        defaultValue: "关闭后所有遮罩窗口隐藏，配置保留。"
                    ),
                    systemImage: "power",
                    keywords: [
                        metadata.title,
                        localization.string("action.toggle.title", defaultValue: "切换网页遮罩"),
                        localization.string("action.enable.title", defaultValue: "开启网页遮罩"),
                        localization.string("action.disable.title", defaultValue: "关闭网页遮罩"),
                        "web",
                        "mask",
                        "wallpaper",
                        "overlay",
                        "desktop",
                        "enable",
                        "toggle",
                        "网页壁纸",
                        "桌面悬浮窗",
                    ],
                    control: .toggle(isOn: configuration.isEnabled)
                ),
                PluginSettingsRow(
                    id: ControlID.recoveryInterval,
                    title: localization.string("settings.global.recovery", defaultValue: "隐藏后自动恢复"),
                    description: recoveryIntervalDescription(configuration.recoveryInterval),
                    systemImage: "clock.arrow.circlepath",
                    keywords: [
                        metadata.title,
                        localization.string("panel.control.hideAll", defaultValue: "全部隐藏"),
                        localization.string("panel.control.showAll", defaultValue: "恢复显示"),
                        "hide",
                        "recover",
                        "recovery",
                        "timer",
                        "countdown",
                        "隐藏",
                        "恢复",
                    ],
                    help: localization.string(
                        "settings.global.recovery.help",
                        defaultValue: "面板上的「全部隐藏」会在选定时间后自动恢复显示。"
                    ),
                    control: .picker(
                        selectionID: Self.recoveryOptionID(for: configuration.recoveryInterval),
                        options: Self.recoveryOptions(localization: localization),
                        style: .menu
                    )
                ),
            ]
        )
    }

    private var pagesSection: PluginSettingsSection {
        let configuration = store.configuration
        var rows: [PluginSettingsRow] = []

        rows.append(
            PluginSettingsRow(
                id: ControlID.pageList,
                title: localization.string("settings.pages.title", defaultValue: "页面列表"),
                description: String(
                    format: localization.string(
                        "settings.pages.count",
                        defaultValue: "%lld / %lld"
                    ),
                    configuration.pages.count,
                    WebMaskConfiguration.maximumPageCount
                ),
                systemImage: "list.bullet.rectangle",
                keywords: [
                    metadata.title,
                    localization.string("settings.pages.manage", defaultValue: "管理页面"),
                    "pages",
                    "list",
                    "manage",
                    "reorder",
                    "sort",
                    "layer",
                    "order",
                    "页面",
                    "排序",
                    "列表",
                ],
                help: localization.string(
                    "settings.pages.manage.help",
                    defaultValue: "点按「管理页面」新增、删除或调整遮罩页面的显示顺序。"
                ),
                control: .action(
                    title: localization.string("settings.pages.manage", defaultValue: "管理页面"),
                    role: .normal
                )
            )
        )

        rows.append(PluginSettingsRow(
            id: ControlID.addLocal,
            title: localization.string("settings.pages.addLocal", defaultValue: "添加本地 HTML 文件…"),
            description: localization.string(
                "settings.pages.addLocal.help",
                defaultValue: "选择一个 HTML 文件作为遮罩内容。"
            ),
            systemImage: "doc.badge.plus",
            keywords: [
                metadata.title,
                "local",
                "html",
                "file",
                "add",
                "import",
                "wallpaper",
                "本地",
                "网页",
            ],
            control: .action(
                title: localization.string("settings.pages.addLocal", defaultValue: "添加本地 HTML 文件…"),
                role: .normal
            )
        ))

        rows.append(PluginSettingsRow(
            id: ControlID.addRemote,
            title: localization.string("settings.pages.addRemote", defaultValue: "添加远程网页…"),
            description: localization.string(
                "settings.pages.addRemote.help",
                defaultValue: "输入 https:// 地址作为遮罩内容（明文 http:// 仅支持 localhost 或私网 IP 地址）。"
            ),
            systemImage: "link.badge.plus",
            keywords: [
                metadata.title,
                "remote",
                "url",
                "https",
                "http",
                "localhost",
                "link",
                "web",
                "add",
                "远程",
                "网址",
            ],
            control: .action(
                title: localization.string("settings.pages.addRemote", defaultValue: "添加远程网页…"),
                role: .normal
            )
        ))

        for page in configuration.pages {
            rows.append(pageRow(for: page))
        }

        return PluginSettingsSection(
            id: "pages",
            title: localization.string("settings.section.pages", defaultValue: "页面"),
            systemImage: "rectangle.stack",
            footer: localization.string(
                "settings.pages.footer",
                defaultValue: "开关控制该页面是否显示；列表中靠后的页面显示在上层。"
            ),
            rows: rows
        )
    }

    private func pageRow(for page: WebMaskPage) -> PluginSettingsRow {
        let statusText: String
        if let url = page.resolvedURL {
            statusText = url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
        } else {
            statusText = localization.string("settings.page.invalidSource", defaultValue: "来源无效")
        }

        return PluginSettingsRow(
            id: "page.\(page.id.uuidString)",
            title: page.displayTitle,
            description: statusText,
            systemImage: page.sourceKind == .localFile ? "doc.text" : "link",
            keywords: [
                metadata.title,
                page.sourceKind == .localFile ? "html" : "url",
            ],
            help: nil,
            helpItems: [page.localPath, page.remoteURL].filter { !$0.isEmpty },
            error: page.resolvedURL == nil
                ? localization.string("settings.page.invalidSource", defaultValue: "来源无效")
                : nil,
            isEnabled: true,
            isVisible: true,
            control: .toggle(isOn: page.isEnabled)
        )
    }

    /// The appearance section is built from host rows rather than custom
    /// content, so its typography, icons and alignment match the rest of the
    /// settings page exactly.
    ///
    /// Every row must be renderable on its own: a picker whose `selectionID`
    /// matches none of its options leaves the host with nothing to show, so the
    /// "no page yet" case gets a plain explanatory row instead of a dangling
    /// picker.
    private var appearanceSection: PluginSettingsSection {
        guard let page = selectedPageForEditing else {
            return PluginSettingsSection(
                id: "appearance",
                title: localization.string("settings.section.appearance", defaultValue: "外观"),
                systemImage: "paintbrush",
                footer: nil,
                rows: [
                    PluginSettingsRow(
                        id: "appearance-empty",
                        title: localization.string(
                            "settings.appearance.empty",
                            defaultValue: "还没有遮罩页面"
                        ),
                        description: localization.string(
                            "settings.appearance.empty.help",
                            defaultValue: "先在「页面」中添加一个本地 HTML 文件或远程网页。"
                        ),
                        systemImage: "rectangle.on.rectangle.slash",
                        keywords: [
                            metadata.title,
                            "appearance",
                            "opacity",
                            "position",
                            "size",
                            "wallpaper",
                            "mask",
                            "外观",
                            "透明度",
                            "位置",
                            "尺寸",
                        ],
                        control: .status(
                            text: localization.string(
                                "settings.appearance.empty.status",
                                defaultValue: "无页面"
                            ),
                            systemImage: "exclamationmark.circle",
                            tone: .neutral,
                            actionTitle: nil
                        )
                    )
                ]
            )
        }

        var rows: [PluginSettingsRow] = []
        rows.append(pagePickerRow)
        rows.append(opacityRow(for: page))
        rows.append(invertRow(for: page))
        rows.append(interactiveRow(for: page))
        rows.append(presetRow(for: page))
        rows.append(offsetXRow(for: page))
        rows.append(offsetYRow(for: page))
        rows.append(sizeModeRow(for: page))

        if page.sizeMode == .manual {
            rows.append(widthRow(for: page))
            rows.append(heightRow(for: page))
        }
        rows.append(refreshRow(for: page))
        rows.append(reloadRow(for: page))

        return PluginSettingsSection(
            id: "appearance",
            title: localization.string("settings.section.appearance", defaultValue: "外观"),
            systemImage: "paintbrush",
            footer: nil,
            rows: rows
        )
    }

    private var pagePickerRow: PluginSettingsRow {
        let pages = store.configuration.pages
        return PluginSettingsRow(
            id: ControlID.pagePicker,
            title: localization.string("settings.appearance.pagePicker", defaultValue: "当前页面"),
            description: localization.string(
                "settings.appearance.pagePicker.help",
                defaultValue: "以下设置只作用于这里选中的页面。"
            ),
            systemImage: "square.on.square.dashed",
            keywords: [
                metadata.title,
                "page",
                "select",
                "current",
                "appearance",
                "页面",
                "切换",
            ],
            control: .picker(
                selectionID: selectedPageForEditing?.id.uuidString ?? "",
                options: pages.map { page in
                    PluginSettingsOption(
                        id: page.id.uuidString,
                        title: page.displayTitle.isEmpty
                            ? localization.string("settings.page.untitled", defaultValue: "未命名页面")
                            : page.displayTitle
                    )
                },
                style: .menu
            )
        )
    }

    private func opacityRow(for page: WebMaskPage) -> PluginSettingsRow {
        // `PluginSettingsSliderValueFormat.percentage` only appends a "%" to the
        // raw value, so 0.86 would read "1%". Presenting the slider as 5–100
        // gives an honest integer percentage.
        PluginSettingsRow(
            id: ControlID.opacity(page.id),
            title: localization.string("settings.appearance.opacity", defaultValue: "透明度"),
            systemImage: "circle.lefthalf.filled",
            keywords: [
                metadata.title,
                "opacity",
                "alpha",
                "transparency",
                "translucent",
                "透明度",
                "不透明度",
            ],
            control: .slider(
                value: (page.opacity * 100).rounded(),
                range: 5 ... 100,
                step: 1,
                valueFormat: .percentage
            )
        )
    }

    private func invertRow(for page: WebMaskPage) -> PluginSettingsRow {
        PluginSettingsRow(
            id: ControlID.invert(page.id),
            title: localization.string("settings.appearance.invert", defaultValue: "颜色反转"),
            description: localization.string(
                "settings.appearance.invert.help",
                defaultValue: "反色显示页面内容。"
            ),
            systemImage: "circle.righthalf.filled",
            keywords: [
                metadata.title,
                "invert",
                "color",
                "dark",
                "filter",
                "反色",
                "颜色反转",
            ],
            control: .toggle(isOn: page.invertColors)
        )
    }

    private func interactiveRow(for page: WebMaskPage) -> PluginSettingsRow {
        PluginSettingsRow(
            id: ControlID.interactive(page.id),
            title: localization.string("settings.appearance.interactive", defaultValue: "允许拖动"),
            description: localization.string(
                "settings.appearance.interactive.help",
                defaultValue: "开启后，在桌面（无其他窗口遮挡）时可拖动此页面。"
            ),
            systemImage: "hand.draw",
            keywords: [
                metadata.title,
                "drag",
                "move",
                "interactive",
                "trackpad",
                "mouse",
                "拖动",
                "拖拽",
                "交互",
            ],
            control: .toggle(isOn: page.isInteractive)
        )
    }

    private func presetRow(for page: WebMaskPage) -> PluginSettingsRow {
        // `custom` is a real state (the page was dragged), and the picker can
        // show it because it is part of `allCases`. Falling back to `.topRight`
        // used to display "top right" for a page sitting in the middle.
        PluginSettingsRow(
            id: ControlID.preset(page.id),
            title: localization.string("settings.appearance.preset", defaultValue: "预设位置"),
            description: page.positionPreset == .custom
                ? localization.string(
                    "settings.appearance.preset.custom",
                    defaultValue: "此页面已被手动拖动，位置以当前实际位置为准。"
                )
                : localization.string(
                    "settings.appearance.preset.help",
                    defaultValue: "选择遮罩的初始锚点。"
                ),
            systemImage: "arrow.up.left.and.arrow.down.right",
            keywords: [
                metadata.title,
                "position",
                "preset",
                "anchor",
                "corner",
                "center",
                "layout",
                "位置",
                "预设",
                "锚点",
            ],
            control: .picker(
                selectionID: page.positionPreset.rawValue,
                options: WebMaskPositionPreset.allCases.map { preset in
                    PluginSettingsOption(
                        id: preset.rawValue,
                        title: localization.string(
                            "settings.preset.\(preset.rawValue)",
                            defaultValue: Self.presetTitle(for: preset)
                        )
                    )
                },
                style: .menu
            )
        )
    }

    private func offsetXRow(for page: WebMaskPage) -> PluginSettingsRow {
        let screen = controller.screenFrame(for: page)
        let available = availableExtent(for: page)
        return PluginSettingsRow(
            id: ControlID.offsetX(page.id),
            title: localization.string("settings.appearance.offsetX", defaultValue: "水平位置"),
            description: positionHelp(
                key: "settings.appearance.offsetX.helpFormat",
                fallback: "遮罩左边缘距离屏幕左边的距离。最大值 = 屏幕宽度 %1$d − 遮罩宽度 %2$d = %3$d px。",
                screenValue: screen.width,
                sizeValue: controller.resolvedSize(for: page.id).width,
                available: available.width
            ),
            systemImage: "arrow.left.and.right",
            keywords: [
                metadata.title,
                "offset",
                "horizontal",
                "x",
                "position",
                "left",
                "right",
                "水平",
                "位置",
                "坐标",
            ],
            control: .slider(
                // Sliders are display-relative; stored offsets include the
                // display's screen origin on multi-display setups.
                value: displayRelativeOffset(
                    screenCoordinate: page.offsetX,
                    displayOrigin: screen.minX,
                    travel: available.width
                ),
                range: 0 ... Double(available.width),
                step: 1,
                valueFormat: .init(prefix: "", suffix: " px")
            )
        )
    }

    private func offsetYRow(for page: WebMaskPage) -> PluginSettingsRow {
        let screen = controller.screenFrame(for: page)
        let available = availableExtent(for: page)
        return PluginSettingsRow(
            id: ControlID.offsetY(page.id),
            title: localization.string("settings.appearance.offsetY", defaultValue: "垂直位置"),
            description: positionHelp(
                key: "settings.appearance.offsetY.helpFormat",
                fallback: "遮罩底边缘距离屏幕底部的距离。最大值 = 屏幕高度 %1$d − 遮罩高度 %2$d = %3$d px。",
                screenValue: screen.height,
                sizeValue: controller.resolvedSize(for: page.id).height,
                available: available.height
            ),
            systemImage: "arrow.up.and.down",
            keywords: [
                metadata.title,
                "offset",
                "vertical",
                "y",
                "position",
                "top",
                "bottom",
                "垂直",
                "位置",
                "坐标",
            ],
            control: .slider(
                value: displayRelativeOffset(
                    screenCoordinate: page.offsetY,
                    displayOrigin: screen.minY,
                    travel: available.height
                ),
                range: 0 ... Double(available.height),
                step: 1,
                valueFormat: .init(prefix: "", suffix: " px")
            )
        )
    }

    /// Converts a stored screen-space coordinate into a `0...travel` slider
    /// value relative to the page's own display.
    private func displayRelativeOffset(
        screenCoordinate: Double,
        displayOrigin: CGFloat,
        travel: Double
    ) -> Double {
        let relative = Double(CGFloat(screenCoordinate) - displayOrigin)
        return min(max(relative, 0), travel)
    }

    /// Converts a display-relative slider value back to a screen-space offset.
    private func screenOffset(
        displayRelative value: Double,
        displayOrigin: CGFloat,
        travel: Double
    ) -> Double {
        let clamped = min(max(value, 0), travel)
        return Double(CGFloat(displayOrigin) + CGFloat(clamped))
    }

    /// Explains the slider range with the actual numbers, so a changing maximum
    /// (because the mask was resized) reads as intentional.
    private func positionHelp(
        key: String,
        fallback: String,
        screenValue: Double,
        sizeValue: Double,
        available: Double
    ) -> String {
        let template = localization.string(key, defaultValue: fallback)
        return String(
            format: template,
            Int(screenValue.rounded()),
            Int(sizeValue.rounded()),
            Int(available.rounded())
        )
    }

    /// How far the mask can travel in each direction.
    ///
    /// The slider must stop where the mask touches the far edge; a range of
    /// `0…screenWidth` would let the user keep dragging after the window has
    /// already stopped, which reads as "the origin is in the wrong place".
    ///
    /// The size comes from the controller (which knows the measured content
    /// size for auto-sized pages) rather than from the live window frame, so
    /// this range always matches the frames `WebMaskGeometry` produces — even
    /// before the window has been created.
    private func availableExtent(for page: WebMaskPage) -> CGSize {
        let screen = controller.screenFrame(for: page)
        let size = controller.resolvedSize(for: page.id)
        return CGSize(
            width: max(screen.width - size.width, 1),
            height: max(screen.height - size.height, 1)
        )
    }

    private func sizeModeRow(for page: WebMaskPage) -> PluginSettingsRow {
        PluginSettingsRow(
            id: ControlID.sizeMode(page.id),
            title: localization.string("settings.appearance.sizeMode", defaultValue: "尺寸方式"),
            description: sizeModeDescription(for: page),
            systemImage: "ruler",
            keywords: [
                metadata.title,
                "size",
                "resize",
                "auto",
                "manual",
                "dimensions",
                "尺寸",
                "大小",
            ],
            control: .picker(
                selectionID: page.sizeMode.rawValue,
                options: [
                    PluginSettingsOption(
                        id: WebMaskSizeMode.auto.rawValue,
                        title: localization.string("settings.appearance.auto", defaultValue: "自动")
                    ),
                    PluginSettingsOption(
                        id: WebMaskSizeMode.manual.rawValue,
                        title: localization.string("settings.appearance.manual", defaultValue: "手动")
                    ),
                ],
                style: .segmented
            )
        )
    }

    /// Explains what the current sizing mode actually does, including the size
    /// the page currently has. Without the measured size, "auto" looks like the
    /// width/height fields are being ignored.
    private func sizeModeDescription(for page: WebMaskPage) -> String {
        guard page.sizeMode == .auto else {
            return localization.string(
                "settings.appearance.sizeMode.manualHelp",
                defaultValue: "使用下方指定的宽高。"
            )
        }
        guard let size = controller.resolvedSizeIfLoaded(for: page.id) else {
            return localization.string(
                "settings.appearance.sizeMode.help",
                defaultValue: "自动按网页内容适配，手动则使用指定宽高。"
            )
        }
        let template = localization.string(
            "settings.appearance.sizeMode.autoHelp",
            defaultValue: "自动跟随网页内容，当前为 %1$d × %2$d 像素。"
        )
        return String(format: template, Int(size.width), Int(size.height))
    }

    /// Automatic refresh interval for the page content (forced to pause in power-saving mode).
    private func refreshRow(for page: WebMaskPage) -> PluginSettingsRow {
        PluginSettingsRow(
            id: ControlID.refresh(page.id),
            title: localization.string("settings.appearance.refresh", defaultValue: "自动刷新"),
            description: localization.string(
                "settings.appearance.refresh.help",
                defaultValue: "按间隔重新加载此页面的内容；省电模式开启时暂停。"
            ),
            systemImage: "arrow.clockwise.circle",
            keywords: [
                metadata.title,
                "refresh",
                "auto refresh",
                "interval",
                "timer",
                "reload",
                "自动刷新",
                "间隔",
            ],
            control: .picker(
                selectionID: Self.refreshOptionID(for: page.refreshInterval),
                options: Self.refreshOptions(localization: localization),
                style: .menu
            )
        )
    }

    /// Reloading is the manual escape hatch for a page whose web content got
    /// stuck (a lingering text selection, a blank frame, a stale render).
    private func reloadRow(for page: WebMaskPage) -> PluginSettingsRow {
        PluginSettingsRow(
            id: ControlID.reload(page.id),
            title: localization.string("settings.appearance.reload", defaultValue: "重新加载页面"),
            description: localization.string(
                "settings.appearance.reload.help",
                defaultValue: "刷新此页面的内容，并清除残留的选中高亮。"
            ),
            systemImage: "arrow.clockwise",
            keywords: [
                metadata.title,
                "reload",
                "refresh",
                "clear",
                "重新加载",
                "刷新",
            ],
            error: controller.loadErrorMessage(for: page.id),
            control: .action(
                title: localization.string("settings.appearance.reload", defaultValue: "重新加载页面"),
                role: .normal
            )
        )
    }

    private func widthRow(for page: WebMaskPage) -> PluginSettingsRow {
        PluginSettingsRow(
            id: ControlID.width(page.id),
            title: localization.string("settings.appearance.width", defaultValue: "宽度"),
            description: localization.string(
                "settings.appearance.size.help",
                defaultValue: "单位：像素。"
            ),
            systemImage: "arrow.left.and.right",
            keywords: [
                metadata.title,
                "width",
                "size",
                "pixels",
                "px",
                "宽度",
                "尺寸",
            ],
            control: .textField(
                value: Self.pointsText(page.width),
                prompt: localization.string("settings.appearance.width", defaultValue: "宽度"),
                isRequired: false
            )
        )
    }

    private func heightRow(for page: WebMaskPage) -> PluginSettingsRow {
        PluginSettingsRow(
            id: ControlID.height(page.id),
            title: localization.string("settings.appearance.height", defaultValue: "高度"),
            description: localization.string(
                "settings.appearance.size.help",
                defaultValue: "单位：像素。"
            ),
            systemImage: "arrow.up.and.down",
            keywords: [
                metadata.title,
                "height",
                "size",
                "pixels",
                "px",
                "高度",
                "尺寸",
            ],
            control: .textField(
                value: Self.pointsText(page.height),
                prompt: localization.string("settings.appearance.height", defaultValue: "高度"),
                isRequired: false
            )
        )
    }

    private static func pointsText(_ value: Double) -> String {
        value.rounded(.towardZero).description
    }

    static func presetTitle(for preset: WebMaskPositionPreset) -> String {
        switch preset {
        case .topLeft: return "左上"
        case .topCenter: return "顶部居中"
        case .topRight: return "右上"
        case .center: return "居中"
        case .bottomLeft: return "左下"
        case .bottomCenter: return "底部居中"
        case .bottomRight: return "右下"
        case .custom: return "自定义"
        }
    }

    private var behaviorSection: PluginSettingsSection {
        let configuration = store.configuration
        return PluginSettingsSection(
            id: "behavior",
            title: localization.string("settings.section.behavior", defaultValue: "行为"),
            systemImage: "gearshape",
            footer: nil,
            rows: [
                PluginSettingsRow(
                    id: ControlID.suspendOnBattery,
                    title: localization.string("settings.behavior.battery", defaultValue: "电池供电时停用"),
                    description: localization.string(
                        "settings.behavior.battery.help",
                        defaultValue: "使用电池时自动隐藏遮罩以节省电量。"
                    ),
                    systemImage: "battery.25",
                    keywords: [
                        metadata.title,
                        "battery",
                        "power",
                        "suspend",
                        "pause",
                        "laptop",
                        "energy",
                        "电池",
                        "省电",
                    ],
                    control: .toggle(isOn: configuration.suspendOnBattery)
                ),
                PluginSettingsRow(
                    id: ControlID.powerSavingMode,
                    title: localization.string("settings.behavior.powerSaving", defaultValue: "省电模式"),
                    description: localization.string(
                        "settings.behavior.powerSaving.help",
                        defaultValue: "暂停所有页面的自动刷新以减少能耗；页面内容保持现状"
                    ),
                    systemImage: "leaf",
                    keywords: [
                        metadata.title,
                        "power saving",
                        "eco",
                        "energy",
                        "battery",
                        "low power",
                        "refresh",
                        "省电",
                        "节能",
                    ],
                    control: .toggle(isOn: configuration.powerSavingMode)
                ),
                PluginSettingsRow(
                    id: ControlID.resetAll,
                    title: localization.string("settings.behavior.reset", defaultValue: "重置所有设置"),
                    systemImage: "arrow.counterclockwise",
                    keywords: [
                        metadata.title,
                        "reset",
                        "clear",
                        "default",
                        "restore",
                        "delete",
                        "重置",
                        "恢复默认",
                    ],
                    control: .confirmationAction(
                        title: localization.string("settings.behavior.reset", defaultValue: "重置所有设置"),
                        role: .destructive,
                        confirmation: PluginSettingsConfirmation(
                            title: localization.string("settings.behavior.reset.confirm", defaultValue: "确认重置"),
                            message: localization.string(
                                "settings.behavior.reset.message",
                                defaultValue: "这将删除所有页面配置，且无法撤销。"
                            ),
                            confirmButtonTitle: localization.string("common.confirm", defaultValue: "重置"),
                            cancelButtonTitle: localization.string("common.cancel", defaultValue: "取消")
                        )
                    )
                ),
            ]
        )
    }

    // MARK: - Action handling

    func handleSettingsAction(_ action: PluginSettingsAction) {
        switch action {
        case let .setBoolean(controlID, value):
            handleBoolean(controlID: controlID, value: value)
        case let .setSelection(controlID, optionID):
            handleSelection(controlID: controlID, optionID: optionID)
        case let .setNumber(controlID, value, _):
            // Sliders emit only `.changed`, but applying a committed value too
            // costs nothing and keeps a value delivered once (keyboard nudge,
            // host replay) from being dropped.
            handleNumber(controlID: controlID, value: value)
        case let .setText(controlID, value, phase):
            handleText(controlID: controlID, value: value, commit: phase == .committed)
        case let .invoke(controlID):
            handleInvoke(controlID: controlID)
        }
    }

    /// Routes a per-page control change to the right field.
    ///
    /// Every appearance control id is `<name>.<pageUUID>`, so the page is
    /// recovered from the suffix and the value applied to a copy of that page.
    private func handleNumber(controlID: String, value: Double) {
        guard let (pageID, field) = Self.splitPageControl(controlID) else { return }

        switch field {
        case "opacity":
            updatePage(pageID) { $0.opacity = min(max(value / 100, 0.05), 1) }
        case "offset-x":
            let current = page(for: pageID)
            let screen = controller.screenFrame(for: current)
            let available = availableExtent(for: current)
            let originX = screenOffset(
                displayRelative: value,
                displayOrigin: screen.minX,
                travel: Double(available.width)
            )
            updatePage(pageID) { page in
                page.offsetX = originX
                // The position is no longer the preset's anchor, so saying
                // "top right" while the mask sits on the left edge would be a
                // lie — and re-picking the same preset would not fire a change.
                page.positionPreset = .custom
            }
        case "offset-y":
            let current = page(for: pageID)
            let screen = controller.screenFrame(for: current)
            let available = availableExtent(for: current)
            let originY = screenOffset(
                displayRelative: value,
                displayOrigin: screen.minY,
                travel: Double(available.height)
            )
            updatePage(pageID) { page in
                page.offsetY = originY
                page.positionPreset = .custom
            }
        default:
            break
        }
    }

    /// The page being edited, falling back to a blank page so the slider rows
    /// can still be built when the snapshot is stale.
    private func page(for pageID: UUID) -> WebMaskPage {
        store.configuration.pages.first { $0.id == pageID } ?? WebMaskPage()
    }

    private func handleBoolean(controlID: String, value: Bool) {
        if controlID == ControlID.globalEnabled {
            controller.setEnabled(value)
            onStateChange?()
            return
        }
        if controlID == ControlID.suspendOnBattery {
            store.update { $0.suspendOnBattery = value }
            controller.refreshBatteryState()
        } else if controlID == ControlID.powerSavingMode {
            store.update { $0.powerSavingMode = value }
        } else if controlID.hasPrefix("page-toggle.") {
            let id = String(controlID.dropFirst("page-toggle.".count))
            guard let uuid = UUID(uuidString: id) else { return }
            controller.setPageEnabled(id: uuid, isEnabled: value)
        } else if controlID.hasPrefix("page.") {
            // Rows in the page list use `page.<uuid>`; enable/disable the page.
            let id = String(controlID.dropFirst("page.".count))
            guard let uuid = UUID(uuidString: id) else { return }
            controller.setPageEnabled(id: uuid, isEnabled: value)
        } else if let (pageID, field) = Self.splitPageControl(controlID) {
            switch field {
            case "invert":
                updatePage(pageID) { $0.invertColors = value }
            case "interactive":
                updatePage(pageID) { $0.isInteractive = value }
            default:
                break
            }
        }
        controller.reload()
        onStateChange?()
    }

    private func handleSelection(controlID: String, optionID: String) {
        if controlID == ControlID.recoveryInterval,
           let match = WebMaskConfiguration.recoveryIntervals.first(where: { $0.id == optionID }) {
            store.update { $0.recoveryInterval = match.seconds }
            controller.reload()
            onStateChange?()
            return
        }

        // The page picker is the control that *chooses* the page, so its id has
        // no page suffix. Handle it before the "<field>.<uuid>" split, which
        // would otherwise reject it and silently do nothing.
        if controlID == ControlID.pagePicker {
            guard let uuid = UUID(uuidString: optionID),
                  store.configuration.pages.contains(where: { $0.id == uuid })
            else { return }
            editingPageID = uuid
            onStateChange?()
            return
        }

        guard let (pageID, field) = Self.splitPageControl(controlID) else { return }

        switch field {
        case "preset":
            guard let preset = WebMaskPositionPreset(rawValue: optionID) else { return }
            if preset == .custom {
                // "Custom" describes a dragged position; selecting it must not
                // move the window.
                updatePage(pageID) { $0.positionPreset = .custom }
                return
            }
            // The preset writes the offsets once; they stay authoritative so a
            // later drag, nudge or resize does not snap back to the anchor.
            let target = store.configuration.pages.first { $0.id == pageID } ?? WebMaskPage()
            let screen = controller.screenFrame(for: target)
            // The controller resolves the size the same way the layout does,
            // so the anchor and the slider range agree.
            let size = controller.resolvedSize(for: pageID)
            let anchor = WebMaskGeometry.anchorOffset(for: preset, in: screen, size: size)
            updatePage(pageID) { page in
                page.positionPreset = preset
                page.offsetX = Double(anchor.x)
                page.offsetY = Double(anchor.y)
            }
        case "size-mode":
            guard let mode = WebMaskSizeMode(rawValue: optionID) else { return }
            updatePage(pageID) { $0.sizeMode = mode }
        case "refresh":
            guard let seconds = Self.refreshSeconds(forOption: optionID) else { return }
            updatePage(pageID) { $0.refreshInterval = seconds }
        default:
            break
        }
        controller.reload()
        onStateChange?()
    }

    /// Handles a text field change.
    ///
    /// `commit == false` only records the value, so typing "1200" does not
    /// re-lay the window out on every keystroke. `commit == true` (Return or
    /// focus loss) applies it. Values are written for both phases so a field
    /// left without an explicit submit still takes effect.
    private func handleText(controlID: String, value: String, commit: Bool) {
        if controlID == ControlID.addRemote {
            guard commit else { return }
            let page = makePage(
                name: Self.displayName(forRemoteURL: value, localization: localization),
                sourceKind: .remoteURL,
                remoteURL: value
            )
            _ = controller.addPage(page)
            onStateChange?()
            return
        }

        guard let (pageID, field) = Self.splitPageControl(controlID) else { return }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let parsed = Double(trimmed), parsed > 0 else { return }
        guard field == "width" || field == "height" else { return }

        // Write straight to the store so an in-progress value is never lost,
        // then re-layout only once the field is committed.
        store.update { configuration in
            guard let index = configuration.pages.firstIndex(where: { $0.id == pageID }) else { return }
            switch field {
            case "width":
                configuration.pages[index].width = parsed
            case "height":
                configuration.pages[index].height = parsed
            default:
                break
            }
        }

        guard commit else { return }
        editingPageID = pageID
        controller.reload()
        onStateChange?()
    }

    // MARK: - Page mutation helpers

    /// Builds a new page with a centred, fully on-screen position.
    ///
    /// A fresh `WebMaskPage` defaults to offsets `(0, 0)` while claiming the
    /// `.topRight` preset, so without this the picker said "top right" while the
    /// window sat in the bottom-left corner.
    private func makePage(
        name: String,
        sourceKind: WebMaskSourceKind,
        localPath: String = "",
        remoteURL: String = ""
    ) -> WebMaskPage {
        var page = WebMaskPage(
            name: name,
            sourceKind: sourceKind,
            localPath: localPath,
            remoteURL: remoteURL
        )
        let screen = controller.screenFrame(for: page)
        let size = WebMaskGeometry.resolvedSize(
            for: page,
            in: screen,
            contentSize: nil
        )
        let anchor = WebMaskGeometry.anchorOffset(for: .center, in: screen, size: size)
        page.positionPreset = .center
        page.offsetX = Double(anchor.x)
        page.offsetY = Double(anchor.y)
        return page
    }

    /// Splits a per-page control id into its page UUID and field name.
    ///
    /// Format: `<field>.<uuid>`, e.g. `page-opacity.11111111-2222-3333-4444-555555555555`.
    static func splitPageControl(_ controlID: String) -> (UUID, String)? {
        guard let separator = controlID.lastIndex(of: ".") else { return nil }
        let field = String(controlID[controlID.startIndex..<separator])
            .replacingOccurrences(of: "page-", with: "")
        let uuidString = String(controlID[controlID.index(after: separator)...])
        guard let uuid = UUID(uuidString: uuidString) else { return nil }
        return (uuid, field)
    }

    /// Applies a change to one page and asks the controller to re-lay out.
    ///
    /// The store is written here rather than relying on the controller, so a
    /// change is durable even if the controller is a test double or the layout
    /// pass is deferred.
    private func updatePage(_ pageID: UUID, _ transform: (inout WebMaskPage) -> Void) {
        store.update { configuration in
            guard let index = configuration.pages.firstIndex(where: { $0.id == pageID }) else { return }
            transform(&configuration.pages[index])
        }
        editingPageID = pageID
        if let page = store.configuration.pages.first(where: { $0.id == pageID }) {
            controller.updatePage(page)
        }
        onStateChange?()
    }

    private func handleInvoke(controlID: String) {
        if let (pageID, field) = Self.splitPageControl(controlID), field == "reload" {
            controller.reloadPage(id: pageID)
            onStateChange?()
            return
        }
        switch controlID {
        case ControlID.pageList:
            pageManagementPresenter.present(plugin: self)
            onStateChange?()
        case ControlID.addLocal:
            guard let url = fileSelecting.selectLocalFile() else { return }
            let page = makePage(
                name: url.lastPathComponent,
                sourceKind: .localFile,
                localPath: url.path
            )
            _ = controller.addPage(page)
            onStateChange?()
        case ControlID.addRemote:
            let prompt = localization.string("settings.pages.addRemote", defaultValue: "输入远程 URL")
            guard let value = fileSelecting.promptForText(prompt) else { return }
            handleText(controlID: ControlID.addRemote, value: value, commit: true)
        case ControlID.resetAll:
            store.reset()
            controller.reload()
            onStateChange?()
        default:
            break
        }
    }

    func handlePanelAction(_ action: PluginPanelAction) {
        guard case let .setSwitch(isEnabled) = action else { return }
        controller.setEnabled(isEnabled)
        onStateChange?()
    }

    /// The page currently being edited in the appearance section. The settings
    /// page is a snapshot, so the plugin keeps a small editing selection.
    var selectedPageForEditing: WebMaskPage? {
        editingPageID.flatMap { id in store.configuration.pages.first { $0.id == id } }
            ?? store.configuration.pages.first
    }

    /// All configured pages, in display order.
    var pages: [WebMaskPage] {
        store.configuration.pages
    }

    func updatePageForEditing(_ page: WebMaskPage) {
        editingPageID = page.id
        controller.updatePage(page)
        onStateChange?()
    }

    func addPage(_ page: WebMaskPage) {
        _ = controller.addPage(page)
        onStateChange?()
    }

    func removePage(id: UUID) {
        controller.removePage(id: id)
        onStateChange?()
    }

    func setPageEnabled(id: UUID, isEnabled: Bool) {
        controller.setPageEnabled(id: id, isEnabled: isEnabled)
        onStateChange?()
    }

    func movePage(from source: IndexSet, to destination: Int) {
        controller.movePage(from: source, to: destination)
        onStateChange?()
    }

    func reorderPage(id: UUID, to destination: MoveDestination) {
        controller.reorder(id: id, to: destination)
        onStateChange?()
    }

    func beginEditing(pageID: UUID) {
        editingPageID = pageID
        onStateChange?()
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(isGranted: true, footnote: nil)
    }

    func handlePermissionAction(id: String) {}
    func handleShortcutAction(id: String) {}

    // MARK: - Helpers

    func activate(context: PluginRuntimeContext) {
        controller.activate()
        trackpadController.start()
    }

    func deactivate(reason: PluginDeactivationReason) {
        trackpadController.stop()
        pageManagementPresenter.dismiss()
        controller.deactivate(reason: reason)
    }

    func refresh() {
        controller.reload()
        onStateChange?()
    }

    private static func displayName(forRemoteURL urlString: String, localization: PluginLocalization) -> String {
        guard let host = URL(string: urlString)?.host else {
            return localization.string("settings.page.untitled", defaultValue: "未命名页面")
        }
        return host
    }

    private static let refreshIntervals: [(id: String, seconds: Double)] = [
        ("off", 0),
        ("10s", 10),
        ("30s", 30),
        ("1m", 60),
        ("5m", 300),
        ("30m", 1800),
    ]

    private static func refreshOptionID(for seconds: Double) -> String {
        refreshIntervals.first { $0.seconds == seconds }?.id ?? "off"
    }

    private static func refreshSeconds(forOption id: String) -> Double? {
        refreshIntervals.first { $0.id == id }?.seconds
    }

    private static func refreshOptions(localization: PluginLocalization) -> [PluginSettingsOption] {
        refreshIntervals.map { entry in
            PluginSettingsOption(
                id: entry.id,
                title: localization.string("settings.refresh.\(entry.id)", defaultValue: entry.id)
            )
        }
    }

    private static func recoveryOptionID(for seconds: Double) -> String {
        WebMaskConfiguration.recoveryIntervals.first { $0.seconds == seconds }?.id ?? "never"
    }

    private func recoveryIntervalDescription(_ seconds: Double) -> String {
        let key = Self.recoveryOptionID(for: seconds)
        let template = localization.string("settings.global.recovery.\(key)", defaultValue: "%@")
        return String(format: template, recoveryOptionTitle(for: key))
    }

    private func recoveryOptionTitle(for id: String) -> String {
        localization.string("settings.recovery.\(id)", defaultValue: id)
    }

    static func recoveryOptions(localization: PluginLocalization) -> [PluginSettingsOption] {
        WebMaskConfiguration.recoveryIntervals.map { entry in
            PluginSettingsOption(
                id: entry.id,
                title: localization.string("settings.recovery.\(entry.id)", defaultValue: entry.id)
            )
        }
    }

    private func actionReference(enabled: Bool) -> ActionReference {
        ActionReference(
            key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
            parameters: try! ActionParameterSet(["enabled": .boolean(enabled)])
        )
    }

    private var toggleActionReference: ActionReference {
        ActionReference(key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle))
    }
}
