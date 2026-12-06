import AppKit
import SwiftUI
import MacToolsPluginKit

public final class NotchHoverPanelPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        NotchHoverPanelPluginProvider(context: context)
    }
}

@MainActor
private struct NotchHoverPanelPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [
            NotchHoverPanelPlugin(
                context: context,
                localization: PluginLocalization(bundle: context.resourceBundle)
            ),
        ]
    }
}

@MainActor
final class NotchHoverPanelPlugin: MacToolsPlugin, PluginMenuBarPanelPresenting,
    PluginMenuBarPanelDismissalInProgressProviding, PluginAppMenuBarIconVisibilityControlling {
    private enum SettingsID {
        static let section = "hover"
        static let enabled = "enabled"
        static let showsMenuBarIcon = "show-menu-bar-icon"
        static let panelStyle = "panel-style"
        static let animationSpeed = "animation-speed"
        static let enableBelowTrigger = "enable-below-trigger"
        static let triggerWidth = "trigger-width"
        static let verticalTriggerReach = "vertical-trigger-reach"
        static let showDelay = "show-delay"
        static let hideDelay = "hide-delay"
        static let reset = "reset"
        static let status = "status"
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: NotchHoverPanelStyle.pluginID,
            title: localization.string("metadata.title", defaultValue: "灵动岛悬浮面板"),
            iconName: "rectangle.topthird.inset.filled",
            iconTint: Color(nsColor: .systemTeal),
            order: 41,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "将鼠标悬停在灵动岛上即可打开 MacTools 面板。"
            )
        )
    }

    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .switch,
        menuActionBehavior: .keepPresented
    )

    var panelItems: [PluginPanelItem] {
        [
            .row(
                id: "control",
                initialPlacement: .featurePanel,
                descriptor: rowDescriptor,
                state: rowState,
                action: { [weak self] action in self?.handleRowAction(action) }
            ),
        ]
    }

    var settingsPage: PluginSettingsPage? {
        let snapshot = controller.snapshot
        var rows: [PluginSettingsRow] = [
            PluginSettingsRow(
                id: SettingsID.enabled,
                title: localization.string(
                    "settings.enabled.title",
                    defaultValue: "启用灵动岛悬浮面板"
                ),
                description: localization.string(
                    "settings.enabled.description",
                    defaultValue: "将鼠标悬停在灵动岛上即可打开 MacTools 面板。"
                ),
                systemImage: "rectangle.topthird.inset.filled",
                control: .toggle(isOn: snapshot.isEnabled)
            ),
        ]
        if supportsPanelStyleSelection {
            rows.append(PluginSettingsRow(
                id: SettingsID.panelStyle,
                title: localization.string("settings.style.title", defaultValue: "面板样式"),
                systemImage: "rectangle.inset.filled",
                isEnabled: snapshot.isEnabled,
                control: .picker(
                    selectionID: snapshot.panelStyle.rawValue,
                    options: [
                        PluginSettingsOption(
                            id: NotchHoverPanelStyle.morph.rawValue,
                            title: localization.string("settings.style.morph", defaultValue: "灵动岛")
                        ),
                        PluginSettingsOption(
                            id: NotchHoverPanelStyle.classic.rawValue,
                            title: localization.string("settings.style.classic", defaultValue: "经典")
                        ),
                    ],
                    style: .menu
                )
            ))
        }
        if supportsAnimationSpeedControl {
            rows.append(PluginSettingsRow(
                id: SettingsID.animationSpeed,
                title: localization.string(
                    "settings.animationSpeed.title",
                    defaultValue: "动画速度"
                ),
                description: localization.string(
                    "settings.animationSpeed.description",
                    defaultValue: "调整面板展开与收起的快慢，数值越大动画越快。"
                ),
                systemImage: "speedometer",
                isEnabled: snapshot.isEnabled && snapshot.panelStyle == .morph,
                control: .slider(
                    value: snapshot.animationSpeed,
                    range: NotchHoverPanelAnimationSpeed.allowedRange,
                    step: NotchHoverPanelAnimationSpeed.step,
                    valueFormat: PluginSettingsSliderValueFormat(suffix: "×", fractionDigits: 1)
                )
            ))
        }
        rows.append(PluginSettingsRow(
            id: SettingsID.showsMenuBarIcon,
            title: localization.string(
                "settings.showsMenuBarIcon.title",
                defaultValue: "显示菜单栏图标"
            ),
            description: localization.string(
                "settings.showsMenuBarIcon.description",
                defaultValue: "关闭后隐藏 MacTools 菜单栏图标，可从灵动岛悬浮面板打开面板。"
            ),
            systemImage: "menubar.rectangle",
            isEnabled: snapshot.isEnabled,
            control: .toggle(isOn: snapshot.showsMenuBarIcon)
        ))
        if showsTriggerGeometrySettings(for: snapshot) {
            rows += [
                PluginSettingsRow(
                    id: SettingsID.triggerWidth,
                    title: localization.string(
                        "settings.triggerWidth.title",
                        defaultValue: "触发宽度"
                    ),
                    description: localization.string(
                        "settings.triggerWidth.description",
                        defaultValue: "灵动岛两侧参与触发的宽度。"
                    ),
                    systemImage: "arrow.left.and.right",
                    isEnabled: snapshot.isEnabled,
                    control: .slider(
                        value: snapshot.triggerWidth,
                        range: NotchHoverGeometry.allowedTriggerWidthRange,
                        step: NotchHoverGeometry.triggerWidthStep,
                        valueFormat: PluginSettingsSliderValueFormat(suffix: " pt")
                    )
                ),
                PluginSettingsRow(
                    id: SettingsID.enableBelowTrigger,
                    title: localization.string(
                        "settings.enableBelowTrigger.title",
                        defaultValue: "启用下方触发"
                    ),
                    description: localization.string(
                        "settings.enableBelowTrigger.description",
                        defaultValue: "从灵动岛正下方往上移动时也显示面板。"
                    ),
                    systemImage: "arrow.up.to.line",
                    isEnabled: snapshot.isEnabled,
                    control: .toggle(isOn: snapshot.isBelowTriggerEnabled)
                ),
                PluginSettingsRow(
                    id: SettingsID.verticalTriggerReach,
                    title: localization.string(
                        "settings.verticalTriggerReach.title",
                        defaultValue: "下方触发高度"
                    ),
                    description: localization.string(
                        "settings.verticalTriggerReach.description",
                        defaultValue: "灵动岛正下方参与触发的区域高度，向上滑动接近灵动岛时也会显示面板。"
                    ),
                    systemImage: "arrow.up.to.line",
                    isEnabled: snapshot.isEnabled && snapshot.isBelowTriggerEnabled,
                    control: .slider(
                        value: snapshot.verticalTriggerReach,
                        range: NotchHoverGeometry.allowedVerticalTriggerReachRange,
                        step: NotchHoverGeometry.verticalTriggerReachStep,
                        valueFormat: PluginSettingsSliderValueFormat(suffix: " pt")
                    )
                ),
            ]
        }
        rows += [
            PluginSettingsRow(
                id: SettingsID.showDelay,
                title: localization.string(
                    "settings.showDelay.title",
                    defaultValue: "显示延迟"
                ),
                description: localization.string(
                    "settings.showDelay.description",
                    defaultValue: "停留多久后滑出面板，避免误触。"
                ),
                systemImage: "timer",
                isEnabled: snapshot.isEnabled,
                control: .slider(
                    value: snapshot.showDelay,
                    range: 0...0.8,
                    step: 0.05,
                    valueFormat: PluginSettingsSliderValueFormat(suffix: " s")
                )
            ),
            PluginSettingsRow(
                id: SettingsID.hideDelay,
                title: localization.string(
                    "settings.hideDelay.title",
                    defaultValue: "隐藏延迟"
                ),
                description: localization.string(
                    "settings.hideDelay.description",
                    defaultValue: "鼠标离开后面板自动收起前的等待时间。"
                ),
                systemImage: "arrow.down.forward.and.arrow.up.backward",
                isEnabled: snapshot.isEnabled,
                control: .slider(
                    value: snapshot.hideDelay,
                    range: 0.05...1,
                    step: 0.05,
                    valueFormat: PluginSettingsSliderValueFormat(suffix: " s")
                )
            ),
            PluginSettingsRow(
                id: SettingsID.reset,
                title: localization.string(
                    "settings.reset.title",
                    defaultValue: "恢复默认设置"
                ),
                description: localization.string(
                    "settings.reset.description",
                    defaultValue: "恢复悬浮面板的默认设置。"
                ),
                systemImage: "arrow.counterclockwise",
                control: .action(
                    title: localization.string(
                        "settings.reset.action",
                        defaultValue: "恢复默认"
                    ),
                    role: .normal
                )
            ),
        ]

        if !snapshot.hasSupportedDisplay {
            rows.append(
                PluginSettingsRow(
                    id: SettingsID.status,
                    title: localization.string(
                        "settings.status.title",
                        defaultValue: "灵动岛支持"
                    ),
                    description: localization.string(
                        "settings.status.noDisplay.description",
                        defaultValue: "连接带灵动岛的 Mac 屏幕后即可使用。"
                    ),
                    systemImage: "exclamationmark.triangle",
                    control: .status(
                        text: localization.string(
                            "settings.status.unavailable",
                            defaultValue: "未检测到"
                        ),
                        systemImage: "exclamationmark.triangle",
                        tone: .caution,
                        actionTitle: nil
                    )
                )
            )
        }

        return .form(
            description: localization.string(
                "settings.description",
                defaultValue: "面板沿用最近使用的主面板内容，鼠标离开面板和灵动岛区域后自动收起。"
            ),
            sections: [
                PluginSettingsSection(
                    id: SettingsID.section,
                    title: localization.string("settings.section", defaultValue: "悬浮行为"),
                    systemImage: "rectangle.topthird.inset.filled",
                    footer: localization.string(
                        "settings.footer",
                        defaultValue: "将鼠标悬停在灵动岛上即可打开 MacTools 面板。将鼠标移入面板可使其保持打开。"
                    ),
                    rows: rows
                ),
            ]
        )
    }

    var onStateChange: (() -> Void)? {
        get { controller.onStateChange }
        set { controller.onStateChange = newValue }
    }

    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    var requestMenuBarPanelPresentation:
        ((PluginMenuBarPanelPresentationRequest) -> Bool)? {
        get { controller.requestMenuBarPanelPresentation }
        set { controller.requestMenuBarPanelPresentation = newValue }
    }

    var requestMenuBarPanelDismissal: ((_ animated: Bool) -> Bool)? {
        get { controller.requestMenuBarPanelDismissal }
        set { controller.requestMenuBarPanelDismissal = newValue }
    }

    var presentedMenuBarPanelScreenFrame: (() -> NSRect?)? {
        get { controller.presentedMenuBarPanelScreenFrame }
        set { controller.presentedMenuBarPanelScreenFrame = newValue }
    }

    var isPresentedMenuBarPanelVisible: (() -> Bool)? {
        get { controller.isPresentedMenuBarPanelVisible }
        set { controller.isPresentedMenuBarPanelVisible = newValue }
    }

    var isMenuBarPanelDismissalInProgress: (() -> Bool)? {
        get { controller.isMenuBarPanelDismissalInProgress }
        set { controller.isMenuBarPanelDismissalInProgress = newValue }
    }

    var requestAppMenuBarIconVisibility: ((Bool) -> Void)? {
        get { controller.requestAppMenuBarIconVisibility }
        set { controller.requestAppMenuBarIconVisibility = newValue }
    }

    private let controller: any NotchHoverPanelControlling
    private let localization: PluginLocalization
    private let supportsPanelStyleSelection: Bool
    private let supportsAnimationSpeedControl: Bool

    init(
        context: PluginRuntimeContext = PluginRuntimeContext(pluginID: NotchHoverPanelStyle.pluginID),
        controller: (any NotchHoverPanelControlling)? = nil,
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        supportsPanelStyleSelection: Bool = Bundle.main.object(forInfoDictionaryKey: NotchHoverPanelStyle.hostSupportKey) as? Bool == true,
        supportsAnimationSpeedControl: Bool = Bundle.main.object(forInfoDictionaryKey: NotchHoverPanelAnimationSpeed.hostSupportKey) as? Bool == true
    ) {
        self.localization = localization
        self.controller = controller ?? NotchHoverPanelController(storage: context.storage)
        self.supportsPanelStyleSelection = supportsPanelStyleSelection
        self.supportsAnimationSpeedControl = supportsAnimationSpeedControl
        self.controller.setPanelStyleSelectionSupported(supportsPanelStyleSelection)
    }

    /// Trigger geometry only applies to the Classic presentation. Older hosts
    /// do not expose the style picker and always use Classic, so keep the
    /// settings visible there even though the stored style defaults to morph.
    private func showsTriggerGeometrySettings(for snapshot: NotchHoverPanelSnapshot) -> Bool {
        !supportsPanelStyleSelection || snapshot.panelStyle == .classic
    }

    var rowState: PluginPanelRowState {
        let snapshot = controller.snapshot
        let subtitle: String

        if !snapshot.isEnabled {
            subtitle = localization.string("panel.subtitle.disabled", defaultValue: "已关闭")
        } else if !snapshot.hasSupportedDisplay {
            subtitle = localization.string("panel.subtitle.noDisplay", defaultValue: "未检测到灵动岛")
        } else {
            subtitle = localization.string("panel.subtitle.enabled", defaultValue: "已开启")
        }

        return PluginPanelRowState(
            subtitle: subtitle,
            isOn: snapshot.isEnabled,
            isEnabled: true,
            isAvailable: true,
            detail: nil,
            errorMessage: nil
        )
    }

    func activate(context _: PluginRuntimeContext) {
        controller.activate()
    }

    func deactivate(reason: PluginDeactivationReason) {
        controller.deactivate()
    }

    func refresh() {
        controller.refresh()
    }

    func handleSettingsAction(_ action: PluginSettingsAction) {
        switch action {
        case let .setBoolean(controlID, value) where controlID == SettingsID.enabled:
            controller.setEnabled(value)
        case let .setBoolean(controlID, value) where controlID == SettingsID.showsMenuBarIcon:
            controller.setShowsMenuBarIcon(value)
        case let .setBoolean(controlID, value) where controlID == SettingsID.enableBelowTrigger:
            controller.setEnableBelowTrigger(value)
        case let .setSelection(controlID, optionID) where controlID == SettingsID.panelStyle && supportsPanelStyleSelection:
            guard let style = NotchHoverPanelStyle(rawValue: optionID) else { return }
            controller.setPanelStyle(style)
        case let .invoke(controlID) where controlID == SettingsID.reset:
            controller.resetToDefaults()
        case let .setNumber(controlID, value, phase) where phase == .committed:
            switch controlID {
            case SettingsID.triggerWidth:
                controller.setTriggerWidth(value)
            case SettingsID.verticalTriggerReach:
                controller.setVerticalTriggerReach(value)
            case SettingsID.showDelay:
                controller.setShowDelay(value)
            case SettingsID.hideDelay:
                controller.setHideDelay(value)
            case SettingsID.animationSpeed where supportsAnimationSpeedControl:
                controller.setAnimationSpeed(value)
            default:
                break
            }
        default:
            break
        }
    }

    private func handleRowAction(_ action: PluginPanelAction) {
        guard case let .setSwitch(isEnabled) = action else { return }
        controller.setEnabled(isEnabled)
    }
}
