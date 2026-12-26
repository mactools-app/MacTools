import AppKit
import SwiftUI
import MacToolsPluginKit

public final class AppleMusicLyricsPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        AppleMusicLyricsPluginProvider(context: context)
    }
}

@MainActor
private struct AppleMusicLyricsPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [
            AppleMusicLyricsPlugin(
                storage: context.storage,
                localization: PluginLocalization(bundle: context.resourceBundle)
            ),
        ]
    }
}

@MainActor
final class AppleMusicLyricsPlugin: MacToolsPlugin {
    private enum SettingsID {
        static let section = "apple-music-lyrics"
        static let enabled = "enabled"
        static let fontSize = "font-size"
        static let backgroundOpacity = "background-opacity"
        static let textOpacity = "text-opacity"
        static let cornerRadius = "corner-radius"
        static let showsNextLine = "shows-next-line"
        static let textColor = "text-color"
        static let allowsDragging = "allows-dragging"
        static let karaokeEnabled = "karaoke-enabled"
        static let reset = "reset"
        static let status = "status"
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "apple-music-lyrics",
            title: localization.string("metadata.title", defaultValue: "Apple Music 歌词"),
            iconName: "music.note.list",
            iconTint: Color(nsColor: .systemPink),
            order: 47,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "在屏幕右上角显示毛玻璃效果的 Apple Music 桌面歌词"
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
                    defaultValue: "启用桌面歌词"
                ),
                description: localization.string(
                    "settings.enabled.description",
                    defaultValue: "Apple Music 播放且有歌词时，在屏幕右上角显示毛玻璃效果的桌面歌词。"
                ),
                systemImage: "music.note.list",
                keywords: searchKeywords(
                    localization.string(
                        "settings.enabled.keywords",
                        defaultValue: "桌面歌词, 悬浮歌词, 歌词窗口, 音乐, Apple Music"
                    )
                ),
                control: .toggle(isOn: snapshot.isEnabled)
            ),
            PluginSettingsRow(
                id: SettingsID.fontSize,
                title: localization.string(
                    "settings.fontSize.title",
                    defaultValue: "歌词字号"
                ),
                description: localization.string(
                    "settings.fontSize.description",
                    defaultValue: "当前歌词行的字体大小。"
                ),
                systemImage: "textformat.size",
                keywords: searchKeywords(
                    localization.string(
                        "settings.fontSize.keywords",
                        defaultValue: "字体大小, 字号, 歌词大小, 缩放"
                    )
                ),
                isEnabled: snapshot.isEnabled,
                control: .slider(
                    value: controller.fontSize,
                    range: 14...48,
                    step: 1,
                    valueFormat: PluginSettingsSliderValueFormat(suffix: " pt")
                )
            ),
            PluginSettingsRow(
                id: SettingsID.backgroundOpacity,
                title: localization.string(
                    "settings.backgroundOpacity.title",
                    defaultValue: "背景透明度"
                ),
                description: localization.string(
                    "settings.backgroundOpacity.description",
                    defaultValue: "毛玻璃背景的不透明度，越低越通透。"
                ),
                systemImage: "circle.lefthalf.filled",
                keywords: searchKeywords(
                    localization.string(
                        "settings.backgroundOpacity.keywords",
                        defaultValue: "背景透明度, 不透明度, 毛玻璃, 模糊, 透明"
                    )
                ),
                isEnabled: snapshot.isEnabled,
                control: .slider(
                    value: controller.backgroundOpacity,
                    range: 0.1...1.0,
                    step: 0.05,
                    valueFormat: PluginSettingsSliderValueFormat(fractionDigits: 2)
                )
            ),
            PluginSettingsRow(
                id: SettingsID.textOpacity,
                title: localization.string(
                    "settings.textOpacity.title",
                    defaultValue: "字体透明度"
                ),
                description: localization.string(
                    "settings.textOpacity.description",
                    defaultValue: "歌词文字的不透明度，可独立于背景调节。"
                ),
                systemImage: "textformat",
                keywords: searchKeywords(
                    localization.string(
                        "settings.textOpacity.keywords",
                        defaultValue: "文字透明度, 字体透明度, 不透明度, 歌词亮度"
                    )
                ),
                isEnabled: snapshot.isEnabled,
                control: .slider(
                    value: controller.textOpacity,
                    range: 0.1...1.0,
                    step: 0.05,
                    valueFormat: PluginSettingsSliderValueFormat(fractionDigits: 2)
                )
            ),
            PluginSettingsRow(
                id: SettingsID.cornerRadius,
                title: localization.string(
                    "settings.cornerRadius.title",
                    defaultValue: "圆角半径"
                ),
                description: localization.string(
                    "settings.cornerRadius.description",
                    defaultValue: "歌词窗口的圆角大小。"
                ),
                systemImage: "rectangle.roundedtopright",
                keywords: searchKeywords(
                    localization.string(
                        "settings.cornerRadius.keywords",
                        defaultValue: "圆角, 圆角半径, 窗口形状, 边框"
                    )
                ),
                isEnabled: snapshot.isEnabled,
                control: .slider(
                    value: controller.cornerRadius,
                    range: 0...28,
                    step: 1,
                    valueFormat: PluginSettingsSliderValueFormat(suffix: " pt")
                )
            ),
            PluginSettingsRow(
                id: SettingsID.showsNextLine,
                title: localization.string(
                    "settings.showsNextLine.title",
                    defaultValue: "显示下一句歌词"
                ),
                description: localization.string(
                    "settings.showsNextLine.description",
                    defaultValue: "在当前歌词下方同时显示下一句，便于提前准备。"
                ),
                systemImage: "text.line.last.and.arrowtriangle.forward",
                keywords: searchKeywords(
                    localization.string(
                        "settings.showsNextLine.keywords",
                        defaultValue: "下一句, 下一行, 预告歌词, 双行显示"
                    )
                ),
                isEnabled: snapshot.isEnabled,
                control: .toggle(isOn: controller.showsNextLine)
            ),
            PluginSettingsRow(
                id: SettingsID.textColor,
                title: localization.string(
                    "settings.textColor.title",
                    defaultValue: "文字颜色"
                ),
                description: localization.string(
                    "settings.textColor.description",
                    defaultValue: "歌词文字的颜色。"
                ),
                systemImage: "textformat",
                keywords: searchKeywords(
                    localization.string(
                        "settings.textColor.keywords",
                        defaultValue: "文字颜色, 字体颜色, 歌词颜色, 配色, 外观"
                    )
                ),
                isEnabled: snapshot.isEnabled,
                control: .picker(
                    selectionID: controller.textColor.rawValue,
                    options: [
                        PluginSettingsOption(
                            id: LyricsTextColorOption.system.rawValue,
                            title: localization.string(
                                "settings.textColor.system",
                                defaultValue: "跟随系统"
                            )
                        ),
                        PluginSettingsOption(
                            id: LyricsTextColorOption.white.rawValue,
                            title: localization.string(
                                "settings.textColor.white",
                                defaultValue: "白色"
                            )
                        ),
                        PluginSettingsOption(
                            id: LyricsTextColorOption.black.rawValue,
                            title: localization.string(
                                "settings.textColor.black",
                                defaultValue: "黑色"
                            )
                        ),
                    ],
                    style: .segmented
                )
            ),
            PluginSettingsRow(
                id: SettingsID.allowsDragging,
                title: localization.string(
                    "settings.allowsDragging.title",
                    defaultValue: "允许拖动位置"
                ),
                description: localization.string(
                    "settings.allowsDragging.description",
                    defaultValue: "打开后可在屏幕上自由拖动歌词窗口的位置，并记住该位置。"
                ),
                systemImage: "hand.draw",
                keywords: searchKeywords(
                    localization.string(
                        "settings.allowsDragging.keywords",
                        defaultValue: "拖动, 拖拽, 移动窗口, 歌词位置, 锁定位置"
                    )
                ),
                isEnabled: snapshot.isEnabled,
                control: .toggle(isOn: controller.allowsDragging)
            ),
            PluginSettingsRow(
                id: SettingsID.karaokeEnabled,
                title: localization.string(
                    "settings.karaokeEnabled.title",
                    defaultValue: "逐字渲染"
                ),
                description: localization.string(
                    "settings.karaokeEnabled.description",
                    defaultValue: "逐字高亮已唱和未唱的部分。歌词的时间数据并不完全精确，逐字效果可能与实际演唱存在偏差。"
                ),
                systemImage: "text.word.spacing",
                keywords: searchKeywords(
                    localization.string(
                        "settings.karaokeEnabled.keywords",
                        defaultValue: "卡拉OK, 逐字渲染, 逐字高亮, 逐字歌词, 同步"
                    )
                ),
                isEnabled: snapshot.isEnabled,
                control: .toggle(isOn: controller.karaokeEnabled)
            ),
            PluginSettingsRow(
                id: SettingsID.reset,
                title: localization.string(
                    "settings.reset.title",
                    defaultValue: "恢复默认设置"
                ),
                description: localization.string(
                    "settings.reset.description",
                    defaultValue: "将字体、背景透明度和显示选项恢复为初始状态。"
                ),
                systemImage: "arrow.counterclockwise",
                keywords: searchKeywords(
                    localization.string(
                        "settings.reset.keywords",
                        defaultValue: "重置, 恢复默认, 默认设置, 还原"
                    )
                ),
                control: .action(
                    title: localization.string(
                        "settings.reset.action",
                        defaultValue: "恢复默认"
                    ),
                    role: .normal
                )
            ),
        ]

        if snapshot.isEnabled {
            rows.append(statusRow(snapshot: snapshot))
        }

        return .form(
            description: localization.string(
                "settings.description",
                defaultValue: "在 Apple Music 播放且有歌词时，屏幕右上角会显示毛玻璃效果的桌面歌词。"
            ),
            sections: [
                PluginSettingsSection(
                    id: SettingsID.section,
                    title: localization.string(
                        "settings.section",
                        defaultValue: "歌词显示"
                    ),
                    systemImage: "music.note.list",
                    rows: rows
                ),
            ]
        )
    }

    var onStateChange: (() -> Void)? {
        get { controller.onStateChange }
        set { controller.onStateChange = newValue }
    }

    var onPersistentPreferencesChange: (() -> Void)?

    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let controller: any AppleMusicLyricsControlling
    private let localization: PluginLocalization
    private let storage: any PluginStorage

    init(
        storage: PluginStorage? = nil,
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        controller: (any AppleMusicLyricsControlling)? = nil
    ) {
        self.localization = localization
        self.storage = storage ?? UserDefaultsPluginStorage(pluginID: "apple-music-lyrics")
        self.controller = controller ?? AppleMusicLyricsController(
            storage: self.storage,
            localization: localization
        )
        self.controller.onPersistentPreferencesChange = { [weak self] in
            self?.onPersistentPreferencesChange?()
        }
    }

    var rowState: PluginPanelRowState {
        let snapshot = controller.snapshot
        let subtitle: String

        if !snapshot.isEnabled {
            subtitle = localization.string("panel.subtitle.disabled", defaultValue: "已关闭")
        } else if !snapshot.isMusicRunning {
            subtitle = localization.string(
                "panel.subtitle.noMusic",
                defaultValue: "等待 Apple Music"
            )
        } else if snapshot.isTrackPlaying, snapshot.hasLyrics {
            subtitle = snapshot.currentLine.isEmpty
                ? snapshot.currentTrackTitle
                : snapshot.currentLine
        } else if snapshot.isTrackPlaying {
            subtitle = localization.string(
                "panel.subtitle.noLyrics",
                defaultValue: "当前歌曲无歌词"
            )
        } else {
            subtitle = localization.string(
                "panel.subtitle.paused",
                defaultValue: "已开启，等待播放"
            )
        }

        return PluginPanelRowState(
            subtitle: subtitle,
            isOn: snapshot.isEnabled,
            isEnabled: true,
            isAvailable: true,
            detail: nil,
            errorMessage: snapshot.errorMessage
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
        case let .setBoolean(controlID, value) where controlID == SettingsID.showsNextLine:
            controller.setShowsNextLine(value)
        case let .setBoolean(controlID, value) where controlID == SettingsID.allowsDragging:
            controller.setAllowsDragging(value)
        case let .setBoolean(controlID, value) where controlID == SettingsID.karaokeEnabled:
            controller.setKaraokeEnabled(value)
        case let .invoke(controlID) where controlID == SettingsID.reset:
            controller.resetToDefaults()
        case let .setSelection(controlID, optionID) where controlID == SettingsID.textColor:
            if let option = LyricsTextColorOption(rawValue: optionID) {
                controller.setTextColor(option)
            }
        case let .setNumber(controlID, value, phase) where phase == .committed:
            switch controlID {
            case SettingsID.fontSize:
                controller.setFontSize(value)
            case SettingsID.backgroundOpacity:
                controller.setBackgroundOpacity(value)
            case SettingsID.textOpacity:
                controller.setTextOpacity(value)
            case SettingsID.cornerRadius:
                controller.setCornerRadius(value)
            default:
                break
            }
        default:
            break
        }
    }

    private func statusRow(snapshot: AppleMusicLyricsSnapshot) -> PluginSettingsRow {
        let statusText: String
        let statusImage: String

        if snapshot.isTrackPlaying, snapshot.hasLyrics {
            statusText = localization.string(
                "settings.status.playing",
                defaultValue: "正在显示歌词"
            )
            statusImage = "play.circle.fill"
        } else if snapshot.isTrackPlaying {
            statusText = localization.string(
                "settings.status.noLyrics",
                defaultValue: "当前歌曲没有可用歌词"
            )
            statusImage = "music.note"
        } else {
            statusText = localization.string(
                "settings.status.idle",
                defaultValue: "等待 Apple Music 播放"
            )
            statusImage = "pause.circle"
        }

        return PluginSettingsRow(
            id: SettingsID.status,
            title: localization.string(
                "settings.status.title",
                defaultValue: "当前状态"
            ),
            description: snapshot.isTrackPlaying
                ? "\(snapshot.currentTrackTitle) — \(snapshot.currentTrackArtist)"
                : nil,
            systemImage: statusImage,
            keywords: searchKeywords(
                localization.string(
                    "settings.status.keywords",
                    defaultValue: "当前状态, 播放状态, 正在播放, 当前歌曲"
                )
            ),
            control: .status(
                text: statusText,
                systemImage: statusImage,
                tone: .positive,
                actionTitle: nil
            )
        )
    }

    private func searchKeywords(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func handleRowAction(_ action: PluginPanelAction) {
        guard case let .setSwitch(isEnabled) = action else { return }
        controller.setEnabled(isEnabled)
    }
}

// MARK: - Portable preferences backup

extension AppleMusicLyricsPlugin:
    PluginPortablePreferencesProviding,
    PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {

    /// Appearance preferences transfer between Macs. Activation (`enabled`) and
    /// the window position stay local: the latter is a screen coordinate, and
    /// Automation permission is excluded through the manifest exclusion codes.
    private static func portableStore(storage: any PluginStorage) -> PortablePreferencesStore {
        PortablePreferencesStore(storage: storage, fields: [
            AppleMusicLyricsController.StorageKey.fontSize: .number(
                AppleMusicLyricsController.Defaults.fontSize,
                range: 14...48
            ),
            AppleMusicLyricsController.StorageKey.backgroundOpacity: .number(
                AppleMusicLyricsController.Defaults.backgroundOpacity,
                range: 0.1...1.0
            ),
            AppleMusicLyricsController.StorageKey.textOpacity: .number(
                AppleMusicLyricsController.Defaults.textOpacity,
                range: 0.1...1.0
            ),
            AppleMusicLyricsController.StorageKey.cornerRadius: .number(
                AppleMusicLyricsController.Defaults.cornerRadius,
                range: 0...28
            ),
            AppleMusicLyricsController.StorageKey.showsNextLine: .boolean(
                AppleMusicLyricsController.Defaults.showsNextLine
            ),
            AppleMusicLyricsController.StorageKey.textColor: .choice(
                AppleMusicLyricsController.Defaults.textColor.rawValue,
                allowed: LyricsTextColorOption.allCases.map(\.rawValue)
            ),
            AppleMusicLyricsController.StorageKey.allowsDragging: .boolean(
                AppleMusicLyricsController.Defaults.allowsDragging
            ),
            AppleMusicLyricsController.StorageKey.karaokeEnabled: .boolean(
                AppleMusicLyricsController.Defaults.karaokeEnabled
            ),
        ])
    }

    private var portableStore: PortablePreferencesStore {
        Self.portableStore(storage: storage)
    }

    func makePortablePreferencesBackup() -> Data? {
        portableStore.backup()
    }

    func restorePortablePreferences(from data: Data) {
        _ = restorePortablePreferencesReportingResult(from: data)
    }

    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        let before = portableStore.currentValues()
        guard portableStore.restore(data) else { return false }
        controller.reloadPortablePreferences()
        if before != portableStore.currentValues() {
            onPersistentPreferencesChange?()
        }
        onStateChange?()
        return true
    }
}
