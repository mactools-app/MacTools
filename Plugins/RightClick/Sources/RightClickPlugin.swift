import AppKit
import FinderSync
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class RightClickPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        RightClickPluginProvider(context: context)
    }
}

@MainActor
private struct RightClickPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [RightClickPlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

private enum RightClickPermissionID {
    static let finderExtension = "finder-extension"
}

enum RightClickSettingsSearchEntryID {
    static let directoryActions = "directory-actions"
    static let copyActions = "copy-actions"
    static let openWith = "open-with"

    static func openWithApp(_ id: UUID) -> String {
        "open-with-app.\(id.uuidString.lowercased())"
    }
}

@MainActor
final class RightClickPlugin: MacToolsPlugin, PluginSettingsSearchProviding {
    static let pluginID = "right-click"

    var metadata: PluginMetadata {
        PluginMetadata(
            id: Self.pluginID,
            title: localization.string("metadata.title", defaultValue: "右键工具"),
            iconName: "contextualmenu.and.cursorarrow",
            iconTint: Color(nsColor: .systemTeal),
            order: 74,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "在 Finder 右键菜单中快速新建文件/文件夹、复制路径、在终端打开、用应用打开"
            )
        )
    }

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let configurationFileURL: URL
    let settingsSession: RightClickSettingsSession
    var onPersistentPreferencesChange: (() -> Void)?
    private let localization: PluginLocalization
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "RightClickPlugin"
    )
    private var activationObserver: NSObjectProtocol?

    init(localization: PluginLocalization = PluginLocalization(bundle: .main), configurationFileURL: URL = RightClickConfigurationStore.configFileURL) {
        self.localization = localization
        self.configurationFileURL = configurationFileURL
        self.settingsSession = RightClickSettingsSession(fileURL: configurationFileURL)
        self.settingsSession.onCommit = { [weak self] in
            self?.onPersistentPreferencesChange?()
        }
        self.settingsSession.onOpenWithAppsChange = { [weak self] in
            self?.onStateChange?()
        }
    }

    func activate(context _: PluginRuntimeContext) {
        RightClickConfigurationStore.setMenuEnabled(true, fileURL: configurationFileURL)

        guard activationObserver == nil else {
            return
        }

        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onStateChange?()
            }
        }
    }

    func deactivate(reason: PluginDeactivationReason) {
        if reason.requiresStateCleanup {
            RightClickConfigurationStore.setMenuEnabled(false, fileURL: configurationFileURL)
        }

        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        [
            PluginPermissionRequirement(
                id: RightClickPermissionID.finderExtension,
                kind: .finderExtension,
                title: localization.string("permission.finderExtension.title", defaultValue: "Finder 扩展"),
                description: localization.string(
                    "permission.finderExtension.description",
                    defaultValue: "在系统设置中打开 MacTools 右键工具。"
                )
            )
        ]
    }

    var settingsSearchEntries: [PluginSettingsSearchEntry] {
        let newFolderTitle = localization.string("settings.newFolder.title", defaultValue: "新建文件夹")
        let newFileTitle = localization.string("settings.newFile.title", defaultValue: "新建文件")
        let newFileDescription = localization.string(
            "settings.newFile.description",
            defaultValue: "支持 .txt、.md、.json、.html 等常见扩展名"
        )
        let openTerminalTitle = localization.string("settings.openTerminal.title", defaultValue: "在终端打开")

        let copyFileNameTitle = localization.string("settings.copyFileName.title", defaultValue: "复制文件名")
        let copyAbsolutePathTitle = localization.string("settings.copyAbsolutePath.title", defaultValue: "复制绝对路径")
        let copyRelativePathTitle = localization.string("settings.copyRelativePath.title", defaultValue: "复制相对路径")
        let copyShellEscapedPathTitle = localization.string("settings.copyShellEscapedPath.title", defaultValue: "复制转义路径")
        let copyShellEscapedPathDescription = localization.string(
            "settings.copyShellEscapedPath.description",
            defaultValue: "适合终端命令"
        )
        let copyFileURLTitle = localization.string("settings.copyFileURL.title", defaultValue: "复制 file:// 链接")

        let openWithTitle = localization.string("settings.openWith.title", defaultValue: "用应用打开")
        let openWithFootnote = localization.string(
            "settings.openWith.footnote",
            defaultValue: "扩展名留空表示对所有文件显示，多个扩展名用逗号分隔。"
        )
        let addAppTitle = localization.string("settings.addApp.button", defaultValue: "添加")
        let extensionsPlaceholder = localization.string("settings.extensions.placeholder", defaultValue: "扩展名")
        let deleteAppHelp = localization.string("settings.deleteApp.help", defaultValue: "删除应用")
        let applicationUnavailable = localization.string(
            "settings.applicationUnavailable",
            defaultValue: "此 Mac 上找不到应用"
        )

        var entries: [PluginSettingsSearchEntry] = [
            PluginSettingsSearchEntry(
                id: RightClickSettingsSearchEntryID.directoryActions,
                title: localization.string("settings.directory.title", defaultValue: "目录操作"),
                description: [newFolderTitle, newFileTitle, openTerminalTitle].joined(separator: " · "),
                keywords: [
                    newFolderTitle,
                    newFileTitle,
                    newFileDescription,
                    openTerminalTitle,
                ],
                systemImage: "folder"
            ),
            PluginSettingsSearchEntry(
                id: RightClickSettingsSearchEntryID.copyActions,
                title: localization.string("settings.copy.title", defaultValue: "复制菜单项"),
                description: [
                    copyFileNameTitle,
                    copyAbsolutePathTitle,
                    copyRelativePathTitle,
                    copyShellEscapedPathTitle,
                    copyFileURLTitle,
                ].joined(separator: " · "),
                keywords: [
                    copyFileNameTitle,
                    copyAbsolutePathTitle,
                    copyRelativePathTitle,
                    copyShellEscapedPathTitle,
                    copyShellEscapedPathDescription,
                    copyFileURLTitle,
                ],
                systemImage: "doc.on.doc"
            ),
            PluginSettingsSearchEntry(
                id: RightClickSettingsSearchEntryID.openWith,
                title: openWithTitle,
                description: openWithFootnote,
                keywords: [
                    addAppTitle,
                    extensionsPlaceholder,
                ],
                systemImage: "app.badge"
            ),
        ]

        for app in settingsSession.configuration.openWithApps {
            let description = app.isUnresolved ? applicationUnavailable : app.appPath
            entries.append(
                PluginSettingsSearchEntry(
                    id: RightClickSettingsSearchEntryID.openWithApp(app.id),
                    title: app.name,
                    description: description,
                    keywords: [
                        openWithTitle,
                        extensionsPlaceholder,
                        deleteAppHelp,
                    ] + app.fileExtensions,
                    systemImage: app.isUnresolved ? "exclamationmark.triangle" : "app.badge"
                )
            )
        }

        return entries
    }

    var settingsPage: PluginSettingsPage? {
        let session = settingsSession
        return .form(
            description: localization.string(
                "configuration.description",
                defaultValue: "选择 Finder 右键菜单显示哪些项，并管理「用应用打开」的应用列表。"
            ),
            sections: [
                PluginSettingsSection(
                    id: RightClickSettingsSearchEntryID.directoryActions,
                    title: localization.string("settings.directory.title", defaultValue: "目录操作"),
                    systemImage: "folder",
                    presentation: .edgeToEdge
                ) { [localization, session] _ in
                    RightClickMenuSettingsView(
                        session: session,
                        localization: localization,
                        section: .directory
                    )
                },
                PluginSettingsSection(
                    id: RightClickSettingsSearchEntryID.copyActions,
                    title: localization.string("settings.copy.title", defaultValue: "复制菜单项"),
                    systemImage: "doc.on.doc",
                    presentation: .edgeToEdge
                ) { [localization, session] _ in
                    RightClickMenuSettingsView(
                        session: session,
                        localization: localization,
                        section: .copy
                    )
                },
                PluginSettingsSection(
                    id: RightClickSettingsSearchEntryID.openWith,
                    title: localization.string("settings.openWith.title", defaultValue: "用应用打开"),
                    systemImage: "app.badge",
                    footer: localization.string(
                        "settings.openWith.footnote",
                        defaultValue: "扩展名留空表示对所有文件显示，多个扩展名用逗号分隔。"
                    ),
                    presentation: .edgeToEdge
                ) { [localization, session] _ in
                    RightClickMenuSettingsView(
                        session: session,
                        localization: localization,
                        section: .openWith
                    )
                }
                .headerAccessory { [localization, session] _ in
                    Button {
                        RightClickMenuSettingsView.addApp(
                            to: session,
                            localization: localization
                        )
                    } label: {
                        Label(
                            localization.string("settings.addApp.button", defaultValue: "添加"),
                            systemImage: "plus"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            ]
        )
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        guard permissionID == RightClickPermissionID.finderExtension else {
            return PluginPermissionState(isGranted: true, footnote: nil)
        }

        let enabled = FIFinderSyncController.isExtensionEnabled
        return PluginPermissionState(
            isGranted: enabled,
            footnote: localization.string(
                "permission.finderExtension.footnote",
                defaultValue: "入口：登录项与扩展 > Finder 扩展。"
            ),
            statusText: enabled
                ? localization.string("permission.finderExtension.status.enabled", defaultValue: "已启用")
                : localization.string("permission.finderExtension.status.disabled", defaultValue: "未启用"),
            statusSystemImage: enabled ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            statusTone: enabled ? .positive : .caution
        )
    }

    func handlePermissionAction(id permissionID: String) {
        guard permissionID == RightClickPermissionID.finderExtension else {
            return
        }

        openExtensionManagementInterface()
    }

    private func openExtensionManagementInterface() {
        logger.info("Opening Finder extension management interface")
        FIFinderSyncController.showExtensionManagementInterface()
        onStateChange?()
    }
}

extension RightClickPlugin: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    private struct PortableApp: Codable {
        let id: UUID
        let name: String
        let application: PortableApplicationReference
        let fileExtensions: [String]
    }
    private struct PortablePreferences: Codable {
        let formatVersion: Int
        let newFolder: Bool
        let copyFileName: Bool
        let copyAbsolutePath: Bool
        let copyRelativePath: Bool
        let copyShellEscapedPath: Bool
        let copyFileURL: Bool
        let newFile: Bool
        let openInTerminal: Bool
        let applications: [PortableApp]
    }
    private func decodedPortable(_ data: Data) -> PortablePreferences? {
        guard data.count <= 1_024 * 1_024,
              let payload = try? JSONDecoder().decode(PortablePreferences.self, from: data), payload.formatVersion == 1,
              payload.applications.count <= 512, Set(payload.applications.map(\.id)).count == payload.applications.count,
              payload.applications.allSatisfy({ entry in
                  entry.application.isValid && !entry.name.isEmpty && entry.name.utf8.count <= 256
                      && !entry.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                      && entry.fileExtensions.count <= 64 && Set(entry.fileExtensions).count == entry.fileExtensions.count
                      && entry.fileExtensions.allSatisfy { ext in
                          !ext.isEmpty && ext.utf8.count <= 64 && ext == ext.lowercased()
                              && ext.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_")).contains($0) }
                      }
              }) else { return nil }
        return payload
    }
    func makePortablePreferencesBackup() -> Data? {
        guard let current = RightClickConfigurationStore.loadForPreferencesBackup(from: configurationFileURL),
              current.openWithApps.count <= 512 else { return nil }
        var applications: [PortableApp] = []
        for entry in current.openWithApps {
            let application: PortableApplicationReference
            if let retainedData = entry.portableApplicationReference {
                guard let retained = try? JSONDecoder().decode(PortableApplicationReference.self, from: retainedData) else { return nil }
                application = retained
            } else {
                let url = entry.appPath.hasPrefix("/") ? URL(fileURLWithPath: entry.appPath) : nil
                application = PortableApplicationReference(url: url)
            }
            applications.append(PortableApp(id: entry.id, name: entry.name, application: application, fileExtensions: entry.fileExtensions))
        }
        let payload = PortablePreferences(formatVersion: 1, newFolder: current.newFolder, copyFileName: current.copyFileName,
            copyAbsolutePath: current.copyAbsolutePath, copyRelativePath: current.copyRelativePath,
            copyShellEscapedPath: current.copyShellEscapedPath, copyFileURL: current.copyFileURL,
            newFile: current.newFile, openInTerminal: current.openInTerminal, applications: applications)
        guard let data = try? JSONEncoder().encode(payload), decodedPortable(data) != nil else { return nil }
        return data
    }
    func restorePortablePreferences(from data: Data) { _ = restorePortablePreferencesReportingResult(from: data) }
    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        guard let payload = decodedPortable(data),
              var candidate = RightClickConfigurationStore.loadForPreferencesBackup(from: configurationFileURL) else { return false }
        let previous = candidate
        candidate.newFolder = payload.newFolder
        candidate.copyFileName = payload.copyFileName
        candidate.copyAbsolutePath = payload.copyAbsolutePath
        candidate.copyRelativePath = payload.copyRelativePath
        candidate.copyShellEscapedPath = payload.copyShellEscapedPath
        candidate.copyFileURL = payload.copyFileURL
        candidate.newFile = payload.newFile
        candidate.openInTerminal = payload.openInTerminal
        var resolved = Set<String>()
        candidate.openWithApps = payload.applications.map { incoming in
            var url = incoming.application.resolvedURL()
            if let candidateURL = url, !resolved.insert(candidateURL.path).inserted { url = nil }
            var entry = RightClickOpenWithApp(id: incoming.id, name: incoming.name, appPath: url?.path ?? "", fileExtensions: incoming.fileExtensions)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            entry.portableApplicationReference = try? encoder.encode(incoming.application)
            return entry
        }
        guard candidate == previous || RightClickConfigurationStore.save(candidate, to: configurationFileURL) else { return false }
        settingsSession.reload()
        if candidate != previous { onPersistentPreferencesChange?() }
        onStateChange?()
        return true
    }
}
