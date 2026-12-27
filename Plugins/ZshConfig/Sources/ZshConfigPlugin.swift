import AppKit
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

// MARK: - Bundle Factory

public final class ZshConfigPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        ZshConfigPluginProvider(context: context)
    }
}

@MainActor
private struct ZshConfigPluginProvider: PluginProvider {
    let context: PluginRuntimeContext
    func makePlugins() -> [any MacToolsPlugin] {
        [ZshConfigPlugin(context: context)]
    }
}

enum ZshConfigSettingsSearchEntryID {
    static let editor = "editor"
    static let quickInsert = "quick-insert"
    static let fileInfo = "file-info"
    static let save = "save"
    static let openExternal = "open-external"

    static func file(_ type: ZshConfigFileType) -> String {
        "file.\(type.rawValue.dropFirst())"
    }

    static func fileType(for entryID: String) -> ZshConfigFileType? {
        ZshConfigFileType.allCases.first { file($0) == entryID }
    }
}

enum ZshConfigEditorTab: CaseIterable, Equatable {
    case editor
    case quickInsert

    var icon: String {
        switch self {
        case .editor:      return "square.and.pencil"
        case .quickInsert: return "bolt.fill"
        }
    }

    func title(localization: PluginLocalization) -> String {
        switch self {
        case .editor:
            return localization.string("editor.tab.editor", defaultValue: "编辑")
        case .quickInsert:
            return localization.string("editor.tab.quickInsert", defaultValue: "快速插入")
        }
    }
}

struct ZshConfigSearchFocusResult: Equatable {
    let preferredTab: ZshConfigEditorTab?
    let revealsFileInfo: Bool
}

@MainActor
final class ZshConfigSettingsSearchFocusController: ObservableObject {
    @Published private(set) var requestID: UInt = 0
    private var consumedTabRequestID: UInt = 0
    private var consumedFindBarRequestID: UInt = 0

    func requestFocus() {
        requestID &+= 1
    }

    func consumePendingTabSwitch() -> Bool {
        guard consumedTabRequestID != requestID else { return false }
        consumedTabRequestID = requestID
        return true
    }

    var hasPendingFindBarPresentation: Bool {
        consumedFindBarRequestID != requestID
    }

    func consumePendingFindBarPresentation() -> Bool {
        guard consumedFindBarRequestID != requestID else { return false }
        consumedFindBarRequestID = requestID
        return true
    }

    @discardableResult
    static func focusSearchTarget(
        _ target: PluginSettingsSearchTarget?,
        pluginID: String,
        store: ZshConfigStore
    ) -> ZshConfigSearchFocusResult? {
        guard let target, target.pluginID == pluginID else {
            return nil
        }

        if let fileType = ZshConfigSettingsSearchEntryID.fileType(for: target.entryID) {
            guard !store.hasUnsavedChanges else {
                return ZshConfigSearchFocusResult(
                    preferredTab: fileType == store.selectedType ? .editor : nil,
                    revealsFileInfo: false
                )
            }
            store.select(fileType)
            return ZshConfigSearchFocusResult(
                preferredTab: .editor,
                revealsFileInfo: false
            )
        }

        switch target.entryID {
        case ZshConfigSettingsSearchEntryID.editor,
             ZshConfigSettingsSearchEntryID.save,
             ZshConfigSettingsSearchEntryID.openExternal:
            return ZshConfigSearchFocusResult(
                preferredTab: .editor,
                revealsFileInfo: false
            )
        case ZshConfigSettingsSearchEntryID.quickInsert:
            return ZshConfigSearchFocusResult(
                preferredTab: .quickInsert,
                revealsFileInfo: false
            )
        case ZshConfigSettingsSearchEntryID.fileInfo:
            return ZshConfigSearchFocusResult(
                preferredTab: .editor,
                revealsFileInfo: true
            )
        default:
            return nil
        }
    }
}

// MARK: - Control IDs

private enum ControlID {
    static let openSettings = "zsh-open-config"
}

// MARK: - Plugin

@MainActor
final class ZshConfigPlugin:
    MacToolsPlugin,
    PluginSettingsPresenting,
    PluginSettingsSearchProviding,
    PluginSettingsSearchFocusing,
    PluginSettingsSearchFocusMetadataProviding {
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


    private enum PermissionID {
        static let automation = "automation"
    }

    // MARK: Metadata

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "zsh-config",
            title: localization.string("metadata.title", defaultValue: "zsh 配置"),
            iconName: "curlybraces",
            iconTint: Color(nsColor: .systemGreen),
            order: 72,
            defaultDescription: localization.string("metadata.description", defaultValue: "快速编辑 zsh 配置文件")
        )
    }

    let rowDescriptor: PluginPanelRowDescriptor

    // MARK: Callbacks

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?
    var requestSettingsPresentation: (() -> Void)?

    let store: ZshConfigStore
    let settingsSearchFocusController = ZshConfigSettingsSearchFocusController()
    private let localization: PluginLocalization
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "ZshConfigPlugin"
    )

    // MARK: Init

    init(
        context: PluginRuntimeContext = PluginRuntimeContext(pluginID: "zsh-config"),
        store: ZshConfigStore? = nil
    ) {
        let localization = PluginLocalization(bundle: context.resourceBundle)
        self.localization = localization
        let resolvedStore = store ?? ZshConfigStore(localization: localization)
        self.store = resolvedStore
        self.rowDescriptor = PluginPanelRowDescriptor(
            controlStyle: .button,
            menuActionBehavior: .dismissBeforeHandling,
            buttonTitleProvider: { localization.string("panel.button.edit", defaultValue: "编辑") }
        )
        resolvedStore.onStateChange = { [weak self] in
            self?.onStateChange?()
        }
    }

    // MARK: - MacToolsPlugin

    func activate(context: PluginRuntimeContext) {
        store.refreshStatusMap()
    }

    func refresh() {
        store.refreshStatusMap()
        onStateChange?()
    }

    // MARK: - Panel row

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: panelSubtitle,
            isOn: false,
            isEnabled: true,
            isAvailable: true,
            detail: nil,
            errorMessage: nil
        )
    }

    func handleAction(_ action: PluginPanelAction) {
        guard case .invokeAction(controlID: "execute") = action else { return }
        requestSettingsPresentation?()
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        [
            PluginPermissionRequirement(
                id: PermissionID.automation,
                kind: .automation,
                title: localization.string("permission.automation.title", defaultValue: "自动化"),
                description: localization.string(
                    "permission.automation.description",
                    defaultValue: "从终端载入配置时需要控制“终端”。"
                )
            ),
        ]
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(
            isGranted: false,
            footnote: permissionID == PermissionID.automation
                ? localization.string(
                    "permission.automation.footnote",
                    defaultValue: "macOS 会在首次从终端载入配置时请求自动化授权。"
                )
                : nil,
            statusText: permissionID == PermissionID.automation
                ? localization.string("permission.automation.status", defaultValue: "按需确认")
                : nil,
            statusSystemImage: permissionID == PermissionID.automation ? "cursorarrow.click.2" : nil,
            statusTone: permissionID == PermissionID.automation ? .neutral : nil
        )
    }

    func handlePermissionAction(id: String) {
        guard id == PermissionID.automation else { return }
        requestPermissionGuidance?(PermissionID.automation)
    }

    var settingsSearchEntries: [PluginSettingsSearchEntry] {
        let fileSelectorTitle = localization.string("editor.fileSelector.title", defaultValue: "配置文件")
        let fileEntries = ZshConfigFileType.allCases.map { type in
            PluginSettingsSearchEntry(
                id: ZshConfigSettingsSearchEntryID.file(type),
                title: type.filename,
                description: type.role(localization: localization),
                keywords: [
                    fileSelectorTitle,
                    type.filename,
                    "~/\(type.filename)",
                    type.whenLoaded(localization: localization),
                    type.recommendedUse(localization: localization),
                    "zsh",
                ],
                systemImage: "doc.text"
            )
        }

        let snippets = ZshSnippet.localizedSnippets(localization: localization)
        let editorControls: [PluginSettingsSearchEntry] = [
            PluginSettingsSearchEntry(
                id: ZshConfigSettingsSearchEntryID.editor,
                title: localization.string("editor.tab.editor", defaultValue: "编辑"),
                description: localization.string(
                    "configuration.description",
                    defaultValue: "在应用内直接查看和编辑 zsh 配置文件，支持常用片段快速插入。"
                ),
                keywords: [
                    fileSelectorTitle,
                    localization.string("editor.action.createFile", defaultValue: "创建文件"),
                    "zsh",
                ],
                systemImage: "square.and.pencil"
            ),
            PluginSettingsSearchEntry(
                id: ZshConfigSettingsSearchEntryID.quickInsert,
                title: localization.string("editor.tab.quickInsert", defaultValue: "快速插入"),
                description: snippets.map(\.title).joined(separator: " · "),
                keywords: snippets.flatMap { [$0.title, $0.description] }
                    + ["alias", "export", "PATH", "source", "function", "eval"],
                systemImage: "bolt.fill"
            ),
            PluginSettingsSearchEntry(
                id: ZshConfigSettingsSearchEntryID.fileInfo,
                title: localization.string("editor.fileInfo.help", defaultValue: "查看加载时机与推荐用途"),
                description: "\(localization.string("editor.fileInfo.whenLoaded", defaultValue: "加载时机")) · \(localization.string("editor.fileInfo.recommendedUse", defaultValue: "推荐用途"))",
                keywords: [
                    localization.string("editor.fileInfo.whenLoaded", defaultValue: "加载时机"),
                    localization.string("editor.fileInfo.recommendedUse", defaultValue: "推荐用途"),
                    fileSelectorTitle,
                ],
                systemImage: "info.circle"
            ),
            PluginSettingsSearchEntry(
                id: ZshConfigSettingsSearchEntryID.save,
                title: localization.string("editor.action.save", defaultValue: "保存"),
                description: localization.format(
                    "editor.action.save.help",
                    defaultValue: "保存前会自动备份为 %@.bak",
                    store.selectedType.filename
                ),
                keywords: [
                    localization.string("editor.action.save", defaultValue: "保存"),
                    localization.string("editor.action.createFile", defaultValue: "创建文件"),
                    ".bak",
                ],
                systemImage: "square.and.arrow.down"
            ),
            PluginSettingsSearchEntry(
                id: ZshConfigSettingsSearchEntryID.openExternal,
                title: localization.string("editor.action.openExternal", defaultValue: "在系统编辑器中打开"),
                description: localization.string(
                    "editor.action.openExternal.help",
                    defaultValue: "在系统默认文本编辑器中打开此文件"
                ),
                keywords: [
                    localization.string("editor.action.openExternal", defaultValue: "在系统编辑器中打开"),
                    "zsh",
                ],
                systemImage: "arrow.up.forward.app"
            ),
        ]

        return fileEntries + editorControls
    }

    var isSettingsSearchAvailable: Bool {
        store.statusMap[store.selectedType]?.exists == true
    }

    func focusSettingsSearch() {
        guard isSettingsSearchAvailable else { return }
        settingsSearchFocusController.requestFocus()
    }

    // MARK: - Configuration

    var settingsPage: PluginSettingsPage? {
        let pluginID = metadata.id
        return .workspace(
            description: localization.string(
                "configuration.description",
                defaultValue: "在应用内直接查看和编辑 zsh 配置文件，支持常用片段快速插入。"
            ),
            scrolling: .selfManaged
        ) { [self] _ in
            ZshConfigEditorView(
                store: self.store,
                pluginID: pluginID,
                localization: self.localization,
                searchFocusController: self.settingsSearchFocusController
            )
        }
    }

    // MARK: - Private Helpers

    private var panelSubtitle: String {
        let existing = ZshConfigFileType.allCases.filter {
            store.statusMap[$0]?.exists == true
        }
        if existing.isEmpty {
            return localization.string("panel.subtitle.noFiles", defaultValue: "未找到配置文件，点击设置创建")
        }
        return metadata.defaultDescription
    }
}
