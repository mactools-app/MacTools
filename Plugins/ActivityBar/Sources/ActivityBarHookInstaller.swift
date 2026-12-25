import Darwin
import Foundation
import MacToolsPluginKit

struct ActivityBarHookInstallSummary: Equatable, Sendable {
    let scriptDirectory: URL
    let installedTools: [String]
}

struct ActivityBarHookUninstallSummary: Equatable, Sendable {
    let scriptDirectory: URL
    let removedTools: [String]
}

struct ActivityBarHookInstallerPaths: Equatable, Sendable {
    let hookScriptsDirectory: URL
    let claudeSettingsPath: URL
    let cursorHooksPath: URL
    let codexConfigPath: URL
    let codexHooksPath: URL

    init(homeDirectory: URL, hookScriptsDirectory: URL? = nil, namespace: ActivityBarNamespace = .init()) {
        self.hookScriptsDirectory = hookScriptsDirectory
            ?? homeDirectory.appendingPathComponent(namespace.fallbackHooksDirectory)
        self.claudeSettingsPath = homeDirectory.appendingPathComponent(".claude/settings.json")
        self.cursorHooksPath = homeDirectory.appendingPathComponent(".cursor/hooks.json")
        self.codexConfigPath = homeDirectory.appendingPathComponent(".codex/config.toml")
        self.codexHooksPath = homeDirectory.appendingPathComponent(".codex/hooks.json")
    }

    static func defaults(
        supportDirectory: URL?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        namespace: ActivityBarNamespace = .init()
    ) -> ActivityBarHookInstallerPaths {
        ActivityBarHookInstallerPaths(
            homeDirectory: homeDirectory,
            hookScriptsDirectory: supportDirectory?.appendingPathComponent("hooks"),
            namespace: namespace
        )
    }
}

enum ActivityBarHookInstallerError: LocalizedError, Equatable, Sendable {
    case invalidJSON(URL)
    case invalidConfig(URL)
    case unsafePath(URL)
    case invalidSocketPath(String)
    case atomicWriteFailed(URL, errno: Int32)

    var errorDescription: String? {
        localizedDescription(localization: PluginLocalization(bundle: .main))
    }

    func localizedDescription(localization: PluginLocalization) -> String {
        switch self {
        case let .invalidJSON(url), let .invalidConfig(url):
            return localization.format("error.hook.invalidJSON", defaultValue: "无法解析配置文件：%@", url.path)
        case let .unsafePath(url):
            return NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteInvalidFileNameError,
                userInfo: [NSFilePathErrorKey: url.path]
            ).localizedDescription
        case let .invalidSocketPath(path):
            return NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteInvalidFileNameError,
                userInfo: [NSFilePathErrorKey: path]
            ).localizedDescription
        case let .atomicWriteFailed(url, code):
            return NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSFilePathErrorKey: url.path]
            ).localizedDescription
        }
    }
}

struct ActivityBarHookInstaller {
    private struct FileNames {
        let claude: String
        let cursor: String
        let codex: String

        init(namespace: ActivityBarNamespace) {
            claude = namespace.hookFileName(tool: "claude")
            cursor = namespace.hookFileName(tool: "cursor")
            codex = namespace.hookFileName(tool: "codex")
        }
    }

    private struct ExistingFile {
        let data: Data
        let mode: mode_t
    }

    private struct ExistingJSONObject {
        let object: [String: Any]
        let existingFile: ExistingFile?
    }

    private struct PlannedWrite {
        let url: URL
        let data: Data
        let permissions: mode_t?
        let previousFile: ExistingFile?
    }

    private static let claudeEvents = [
        "PreToolUse", "PostToolUse", "UserPromptSubmit",
        "Stop", "SubagentStop", "PreCompact",
        "SessionStart", "SessionEnd", "PermissionRequest",
    ]

    private static let cursorEvents = [
        "beforeSubmitPrompt", "stop", "afterFileEdit",
        "beforeReadFile", "beforeShellExecution", "beforeMCPExecution",
    ]

    private static let codexEvents = [
        "PreToolUse", "PostToolUse", "UserPromptSubmit",
        "Stop", "SessionStart", "SessionEnd",
    ]

    private let fileNames: FileNames
    private let paths: ActivityBarHookInstallerPaths
    private let socketPath: String

    init(
        paths: ActivityBarHookInstallerPaths,
        socketPath: String? = nil,
        namespace: ActivityBarNamespace = .init(),
        fileManager: FileManager = .default
    ) {
        _ = fileManager
        self.paths = paths
        self.socketPath = socketPath ?? namespace.socketPath
        self.fileNames = FileNames(namespace: namespace)
    }

    func install() throws -> ActivityBarHookInstallSummary {
        let plannedWrites = try planInstallWrites()
        try commit(plannedWrites)
        return ActivityBarHookInstallSummary(
            scriptDirectory: paths.hookScriptsDirectory,
            installedTools: ["Claude Code", "Cursor", "Codex"]
        )
    }

    func uninstall() throws -> ActivityBarHookUninstallSummary {
        let plannedWrites = try planUninstallWrites()
        try commit(plannedWrites)
        try removeInstalledScripts()
        return ActivityBarHookUninstallSummary(
            scriptDirectory: paths.hookScriptsDirectory,
            removedTools: ["Claude Code", "Cursor", "Codex"]
        )
    }

    private var claudeScriptURL: URL {
        paths.hookScriptsDirectory.appendingPathComponent(fileNames.claude)
    }

    private var cursorScriptURL: URL {
        paths.hookScriptsDirectory.appendingPathComponent(fileNames.cursor)
    }

    private var codexScriptURL: URL {
        paths.hookScriptsDirectory.appendingPathComponent(fileNames.codex)
    }

    private func planInstallWrites() throws -> [PlannedWrite] {
        try validateSocketPath()
        try validateDirectoryPath(paths.hookScriptsDirectory)

        var plannedWrites: [PlannedWrite] = []
        if let write = try planScriptWrite(url: claudeScriptURL, content: claudeHookScript) {
            plannedWrites.append(write)
        }
        if let write = try planScriptWrite(url: cursorScriptURL, content: cursorHookScript) {
            plannedWrites.append(write)
        }
        if let write = try planScriptWrite(url: codexScriptURL, content: codexHookScript) {
            plannedWrites.append(write)
        }
        if let write = try planRegisterGroupedHooks(
            at: paths.claudeSettingsPath,
            events: Self.claudeEvents,
            scriptURL: claudeScriptURL,
            scriptFileName: fileNames.claude
        ) {
            plannedWrites.append(write)
        }
        if let write = try planRegisterCursorHooks() {
            plannedWrites.append(write)
        }
        if let write = try planEnableCodexHooksFeature() {
            plannedWrites.append(write)
        }
        if let write = try planRegisterGroupedHooks(
            at: paths.codexHooksPath,
            events: Self.codexEvents,
            scriptURL: codexScriptURL,
            scriptFileName: fileNames.codex
        ) {
            plannedWrites.append(write)
        }

        try preflightWritability(for: plannedWrites)
        return plannedWrites
    }

    private func planUninstallWrites() throws -> [PlannedWrite] {
        try preflightInstalledScriptsForRemoval()

        var plannedWrites: [PlannedWrite] = []
        if let write = try planUnregisterGroupedHooks(
            at: paths.claudeSettingsPath,
            scriptFileName: fileNames.claude
        ) {
            plannedWrites.append(write)
        }
        if let write = try planUnregisterCursorHooks() {
            plannedWrites.append(write)
        }
        if let write = try planUnregisterGroupedHooks(
            at: paths.codexHooksPath,
            scriptFileName: fileNames.codex
        ) {
            plannedWrites.append(write)
        }

        try preflightWritability(for: plannedWrites)
        return plannedWrites
    }

    private func commit(_ writes: [PlannedWrite]) throws {
        var committed: [PlannedWrite] = []
        do {
            for write in writes {
                try atomicWrite(write.data, to: write.url, permissions: write.permissions)
                committed.append(write)
            }
        } catch {
            for write in committed.reversed() {
                rollback(write)
            }
            throw error
        }
    }

    private func rollback(_ write: PlannedWrite) {
        if let previous = write.previousFile {
            try? atomicWrite(previous.data, to: write.url, permissions: previous.mode)
            return
        }
        guard let physicalPath = try? physicalPathForValidation(of: write.url) else {
            return
        }
        _ = unlink(physicalPath)
        if let parentPath = parentDirectoryPath(of: physicalPath) {
            _ = rmdir(parentPath)
        }
    }

    private func planScriptWrite(url: URL, content: String) throws -> PlannedWrite? {
        let expectedData = Data(content.utf8)
        let existing = try readRegularFileIfPresent(at: url)
        if let existing, existing.data == expectedData, existing.mode == 0o755 {
            return nil
        }
        return PlannedWrite(
            url: url,
            data: expectedData,
            permissions: 0o755,
            previousFile: existing
        )
    }

    private func planRegisterGroupedHooks(
        at url: URL,
        events: [String],
        scriptURL: URL,
        scriptFileName: String
    ) throws -> PlannedWrite? {
        let existing = try readJSONObject(at: url)
        var settings = existing.object
        var hooks = try extractHooksObject(from: settings, url: url)
        let command: [String: Any] = [
            "type": "command",
            "command": shellQuoted(scriptURL.path),
            "timeout": 5000,
        ]
        var needsWrite = false

        for event in events {
            let groups = try extractHookArray(from: hooks, event: event, url: url)
            var seenOwnedHook = false
            var updatedGroups: [[String: Any]] = []
            var eventModified = false

            for group in groups {
                guard let groupHooks = try extractGroupHooks(from: group, url: url) else {
                    updatedGroups.append(group)
                    continue
                }

                var deduplicatedHooks: [[String: Any]] = []
                var groupModified = false

                for hook in groupHooks {
                    if containsHookCommand(hook["command"], scriptFileName: scriptFileName) {
                        if seenOwnedHook {
                            groupModified = true
                            continue
                        }
                        seenOwnedHook = true
                        deduplicatedHooks.append(hook)
                    } else {
                        deduplicatedHooks.append(hook)
                    }
                }

                if groupModified {
                    eventModified = true
                    if !deduplicatedHooks.isEmpty {
                        var updatedGroup = group
                        updatedGroup["hooks"] = deduplicatedHooks
                        updatedGroups.append(updatedGroup)
                    }
                } else {
                    updatedGroups.append(group)
                }
            }

            if !seenOwnedHook {
                updatedGroups.append([
                    "matcher": "",
                    "hooks": [command],
                ])
                eventModified = true
            }

            if eventModified {
                hooks[event] = updatedGroups
                needsWrite = true
            }
        }

        guard needsWrite else {
            return nil
        }

        settings["hooks"] = hooks
        let data = try serializeJSONObject(settings, for: url)
        return PlannedWrite(
            url: url,
            data: data,
            permissions: existing.existingFile?.mode,
            previousFile: existing.existingFile
        )
    }

    private func planRegisterCursorHooks() throws -> PlannedWrite? {
        let url = paths.cursorHooksPath
        let existing = try readJSONObject(at: url)
        var root = existing.object
        var needsWrite = false

        if root["version"] == nil {
            root["version"] = 1
            needsWrite = true
        }

        var hooks = try extractHooksObject(from: root, url: url)

        for event in Self.cursorEvents {
            let entries = try extractHookArray(from: hooks, event: event, url: url)
            var seenOwnedEntry = false
            var updatedEntries: [[String: Any]] = []
            var eventModified = false

            for entry in entries {
                if containsHookCommand(entry["command"], scriptFileName: fileNames.cursor) {
                    if seenOwnedEntry {
                        eventModified = true
                        continue
                    }
                    seenOwnedEntry = true
                    updatedEntries.append(entry)
                } else {
                    updatedEntries.append(entry)
                }
            }

            if !seenOwnedEntry {
                updatedEntries.append([
                    "command": "\(shellQuoted(cursorScriptURL.path)) \(event)",
                ])
                eventModified = true
            }

            if eventModified {
                hooks[event] = updatedEntries
                needsWrite = true
            }
        }

        guard needsWrite else {
            return nil
        }

        root["hooks"] = hooks
        let data = try serializeJSONObject(root, for: url)
        return PlannedWrite(
            url: url,
            data: data,
            permissions: existing.existingFile?.mode,
            previousFile: existing.existingFile
        )
    }

    private func planUnregisterCursorHooks() throws -> PlannedWrite? {
        let url = paths.cursorHooksPath
        let existing = try readJSONObject(at: url)
        guard existing.existingFile != nil else {
            return nil
        }

        var root = existing.object
        var hooks = try extractHooksObject(from: root, url: url)
        var needsWrite = false

        for event in Array(hooks.keys) {
            let entries = try extractHookArray(from: hooks, event: event, url: url)
            let filteredEntries = entries.filter { entry in
                !containsHookCommand(entry["command"], scriptFileName: fileNames.cursor)
            }

            guard filteredEntries.count != entries.count else {
                continue
            }

            if filteredEntries.isEmpty {
                hooks.removeValue(forKey: event)
            } else {
                hooks[event] = filteredEntries
            }
            needsWrite = true
        }

        guard needsWrite else {
            return nil
        }

        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }
        let data = try serializeJSONObject(root, for: url)
        return PlannedWrite(
            url: url,
            data: data,
            permissions: existing.existingFile?.mode,
            previousFile: existing.existingFile
        )
    }

    private func planEnableCodexHooksFeature() throws -> PlannedWrite? {
        let existing = try readRegularFileIfPresent(at: paths.codexConfigPath)
        let config: String
        if let existing {
            guard let decoded = String(data: existing.data, encoding: .utf8) else {
                throw ActivityBarHookInstallerError.invalidConfig(paths.codexConfigPath)
            }
            config = decoded
        } else {
            config = ""
        }

        guard let updated = try CodexTOMLUpdater.enablingCodexHooks(in: config, url: paths.codexConfigPath) else {
            return nil
        }
        return PlannedWrite(
            url: paths.codexConfigPath,
            data: Data(updated.utf8),
            permissions: existing?.mode,
            previousFile: existing
        )
    }

    private func planUnregisterGroupedHooks(at url: URL, scriptFileName: String) throws -> PlannedWrite? {
        let existing = try readJSONObject(at: url)
        guard existing.existingFile != nil else {
            return nil
        }

        var root = existing.object
        var hooks = try extractHooksObject(from: root, url: url)
        var needsWrite = false

        for event in Array(hooks.keys) {
            let groups = try extractHookArray(from: hooks, event: event, url: url)
            var updatedGroups: [[String: Any]] = []
            var eventChanged = false

            for group in groups {
                guard let groupHooks = try extractGroupHooks(from: group, url: url) else {
                    updatedGroups.append(group)
                    continue
                }

                let filteredHooks = groupHooks.filter { hook in
                    !containsHookCommand(hook["command"], scriptFileName: scriptFileName)
                }

                guard filteredHooks.count != groupHooks.count else {
                    updatedGroups.append(group)
                    continue
                }

                eventChanged = true
                if !filteredHooks.isEmpty {
                    var updatedGroup = group
                    updatedGroup["hooks"] = filteredHooks
                    updatedGroups.append(updatedGroup)
                }
            }

            guard eventChanged else {
                continue
            }

            needsWrite = true
            if updatedGroups.isEmpty {
                hooks.removeValue(forKey: event)
            } else {
                hooks[event] = updatedGroups
            }
        }

        guard needsWrite else {
            return nil
        }

        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }
        let data = try serializeJSONObject(root, for: url)
        return PlannedWrite(
            url: url,
            data: data,
            permissions: existing.existingFile?.mode,
            previousFile: existing.existingFile
        )
    }

    private func preflightInstalledScriptsForRemoval() throws {
        let physicalDirPath = try physicalPathForValidation(of: paths.hookScriptsDirectory)
        let dirFD = open(physicalDirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if dirFD < 0 {
            let code = errno
            if code == ENOENT {
                try validatePathComponents(
                    physicalPath: physicalDirPath,
                    originalURL: paths.hookScriptsDirectory,
                    expectDirectory: true
                )
                return
            }
            if code == ELOOP || code == ENOTDIR {
                throw ActivityBarHookInstallerError.unsafePath(paths.hookScriptsDirectory)
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { _ = close(dirFD) }

        var hasAnyScript = false
        for fileName in [fileNames.claude, fileNames.cursor, fileNames.codex] {
            let scriptURL = paths.hookScriptsDirectory.appendingPathComponent(fileName)
            var status = stat()
            if fstatat(dirFD, fileName, &status, AT_SYMLINK_NOFOLLOW) != 0 {
                let code = errno
                if code == ENOENT {
                    continue
                }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            guard (status.st_mode & S_IFMT) == S_IFREG else {
                throw ActivityBarHookInstallerError.unsafePath(scriptURL)
            }
            hasAnyScript = true
        }

        if hasAnyScript, access(physicalDirPath, W_OK | X_OK) != 0 {
            throw ActivityBarHookInstallerError.atomicWriteFailed(paths.hookScriptsDirectory, errno: errno)
        }
    }

    private func removeInstalledScripts() throws {
        let physicalDirPath = try physicalPathForValidation(of: paths.hookScriptsDirectory)
        let dirFD = open(physicalDirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if dirFD < 0 {
            let code = errno
            if code == ENOENT {
                return
            }
            if code == ELOOP || code == ENOTDIR {
                throw ActivityBarHookInstallerError.unsafePath(paths.hookScriptsDirectory)
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }

        do {
            defer { _ = close(dirFD) }
            for fileName in [fileNames.claude, fileNames.cursor, fileNames.codex] {
                let scriptURL = paths.hookScriptsDirectory.appendingPathComponent(fileName)
                var status = stat()
                if fstatat(dirFD, fileName, &status, AT_SYMLINK_NOFOLLOW) != 0 {
                    let code = errno
                    if code == ENOENT {
                        continue
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }

                guard (status.st_mode & S_IFMT) == S_IFREG else {
                    throw ActivityBarHookInstallerError.unsafePath(scriptURL)
                }

                if unlinkat(dirFD, fileName, 0) != 0 {
                    let code = errno
                    if code != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                    }
                }
            }
        }

        _ = rmdir(physicalDirPath)
    }

    private func extractHooksObject(from root: [String: Any], url: URL) throws -> [String: Any] {
        guard let rawHooks = root["hooks"] else {
            return [:]
        }
        guard let hooks = rawHooks as? [String: Any] else {
            throw ActivityBarHookInstallerError.invalidJSON(url)
        }
        return hooks
    }

    private func extractHookArray(
        from hooks: [String: Any],
        event: String,
        url: URL
    ) throws -> [[String: Any]] {
        guard let rawEntries = hooks[event] else {
            return []
        }
        guard let entries = rawEntries as? [[String: Any]] else {
            throw ActivityBarHookInstallerError.invalidJSON(url)
        }
        return entries
    }

    private func extractGroupHooks(
        from group: [String: Any],
        url: URL
    ) throws -> [[String: Any]]? {
        guard let rawGroupHooks = group["hooks"] else {
            return nil
        }
        guard let groupHooks = rawGroupHooks as? [[String: Any]] else {
            throw ActivityBarHookInstallerError.invalidJSON(url)
        }
        return groupHooks
    }

    private func readJSONObject(at url: URL) throws -> ExistingJSONObject {
        guard let existing = try readRegularFileIfPresent(at: url) else {
            return ExistingJSONObject(object: [:], existingFile: nil)
        }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: existing.data)
        } catch {
            throw ActivityBarHookInstallerError.invalidJSON(url)
        }

        guard let object = parsed as? [String: Any] else {
            throw ActivityBarHookInstallerError.invalidJSON(url)
        }

        return ExistingJSONObject(object: object, existingFile: existing)
    }

    private func serializeJSONObject(_ object: [String: Any], for url: URL) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw ActivityBarHookInstallerError.invalidJSON(url)
        }
        do {
            return try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys]
            )
        } catch {
            throw ActivityBarHookInstallerError.invalidJSON(url)
        }
    }

    private func validateSocketPath() throws {
        guard !socketPath.isEmpty,
              socketPath.hasPrefix("/"),
              !socketPath.contains("\0"),
              !socketPath.contains("\n"),
              !socketPath.contains("\r")
        else {
            throw ActivityBarHookInstallerError.invalidSocketPath(socketPath)
        }

        let components = socketPath.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains("..") else {
            throw ActivityBarHookInstallerError.invalidSocketPath(socketPath)
        }
    }

    private func validateDirectoryPath(_ url: URL) throws {
        let physicalPath = try physicalPathForValidation(of: url)
        try validatePathComponents(physicalPath: physicalPath, originalURL: url, expectDirectory: true)
    }

    private func preflightWritability(for writes: [PlannedWrite]) throws {
        for write in writes {
            let physicalPath = try physicalPathForValidation(of: write.url)
            guard let parentPath = parentDirectoryPath(of: physicalPath) else {
                throw ActivityBarHookInstallerError.unsafePath(write.url)
            }
            guard let nearestDir = try nearestExistingDirectory(for: parentPath, originalURL: write.url) else {
                throw ActivityBarHookInstallerError.unsafePath(write.url)
            }
            guard access(nearestDir, W_OK | X_OK) == 0 else {
                throw ActivityBarHookInstallerError.atomicWriteFailed(write.url, errno: errno)
            }
        }
    }

    private func nearestExistingDirectory(for physicalDirectoryPath: String, originalURL: URL) throws -> String? {
        let components = physicalDirectoryPath.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else {
            return "/"
        }

        var current = ""
        var lastExisting: String?
        for component in components {
            current += "/\(component)"
            var status = stat()
            if lstat(current, &status) != 0 {
                let code = errno
                if code == ENOENT {
                    return lastExisting ?? "/"
                }
                if code == ELOOP || code == ENOTDIR {
                    throw ActivityBarHookInstallerError.unsafePath(originalURL)
                }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            guard (status.st_mode & S_IFMT) == S_IFDIR else {
                throw ActivityBarHookInstallerError.unsafePath(originalURL)
            }
            lastExisting = current
        }
        return lastExisting
    }

    private func physicalPathForValidation(of url: URL) throws -> String {
        guard url.isFileURL else {
            throw ActivityBarHookInstallerError.unsafePath(url)
        }

        let rawPath = url.path
        guard !rawPath.isEmpty,
              rawPath.hasPrefix("/"),
              !rawPath.contains("\0"),
              !rawPath.contains("\n"),
              !rawPath.contains("\r")
        else {
            throw ActivityBarHookInstallerError.unsafePath(url)
        }

        let rawComponents = rawPath.split(separator: "/", omittingEmptySubsequences: true)
        if rawComponents.contains("..") {
            throw ActivityBarHookInstallerError.unsafePath(url)
        }

        let cleanedComponents = rawComponents.filter { $0 != "." }
        if cleanedComponents.isEmpty {
            return "/"
        }

        // Normalize only macOS's standard top-level /var, /tmp, /etc -> /private/... aliases so
        // temporary/system directories pass O_NOFOLLOW_ANY while user-space symlinks are rejected.
        if let first = cleanedComponents.first,
           first == "var" || first == "tmp" || first == "etc",
           let linkTarget = readSymbolicLinkTarget(at: "/\(first)"),
           linkTarget == "private/\(first)" || linkTarget == "/private/\(first)"
        {
            let tail = cleanedComponents.dropFirst().joined(separator: "/")
            return tail.isEmpty ? "/private/\(first)" : "/private/\(first)/\(tail)"
        }

        return "/" + cleanedComponents.joined(separator: "/")
    }

    private func readSymbolicLinkTarget(at path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = readlink(path, &buffer, buffer.count - 1)
        guard count > 0 else {
            return nil
        }
        let bytes = buffer.prefix(count).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func parentDirectoryPath(of physicalPath: String) -> String? {
        guard let lastSlash = physicalPath.lastIndex(of: "/"), lastSlash != physicalPath.startIndex else {
            return nil
        }
        return String(physicalPath[..<lastSlash])
    }

    private func fileName(of physicalPath: String) -> String? {
        guard let lastSlash = physicalPath.lastIndex(of: "/") else {
            return nil
        }
        let name = String(physicalPath[physicalPath.index(after: lastSlash)...])
        return name.isEmpty ? nil : name
    }

    private func validatePathComponents(
        physicalPath: String,
        originalURL: URL,
        expectDirectory: Bool
    ) throws {
        let components = physicalPath.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else {
            throw ActivityBarHookInstallerError.unsafePath(originalURL)
        }

        var current = ""
        for (index, component) in components.enumerated() {
            current += "/\(component)"
            let isLast = index == components.count - 1

            var status = stat()
            if lstat(current, &status) != 0 {
                let code = errno
                if code == ENOENT {
                    return
                }
                if code == ELOOP || code == ENOTDIR {
                    throw ActivityBarHookInstallerError.unsafePath(originalURL)
                }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }

            let fileType = status.st_mode & S_IFMT
            if isLast {
                let expectedType = expectDirectory ? S_IFDIR : S_IFREG
                if fileType != expectedType {
                    throw ActivityBarHookInstallerError.unsafePath(originalURL)
                }
            } else if fileType != S_IFDIR {
                throw ActivityBarHookInstallerError.unsafePath(originalURL)
            }
        }
    }

    private func readRegularFileIfPresent(at url: URL) throws -> ExistingFile? {
        let physicalPath = try physicalPathForValidation(of: url)
        guard physicalPath != "/" else {
            throw ActivityBarHookInstallerError.unsafePath(url)
        }

        let fd = open(physicalPath, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT {
                return nil
            }
            if code == ELOOP || code == ENOTDIR || code == EISDIR {
                throw ActivityBarHookInstallerError.unsafePath(url)
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { _ = close(fd) }

        var status = stat()
        guard fstat(fd, &status) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            throw ActivityBarHookInstallerError.unsafePath(url)
        }

        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(fd, rawBuffer.baseAddress, rawBuffer.count)
            }
            if count > 0 {
                result.append(buffer, count: count)
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        return ExistingFile(data: result, mode: status.st_mode & 0o777)
    }

    private func ensureDirectoryAndOpenFD(
        physicalPath: String,
        originalURL: URL
    ) throws -> Int32 {
        let components = physicalPath.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else {
            throw ActivityBarHookInstallerError.unsafePath(originalURL)
        }

        var current = ""
        for component in components {
            current += "/\(component)"
            var status = stat()
            if lstat(current, &status) == 0 {
                guard (status.st_mode & S_IFMT) == S_IFDIR else {
                    throw ActivityBarHookInstallerError.unsafePath(originalURL)
                }
                continue
            }

            let code = errno
            guard code == ENOENT else {
                if code == ELOOP || code == ENOTDIR {
                    throw ActivityBarHookInstallerError.unsafePath(originalURL)
                }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }

            if mkdir(current, 0o755) != 0 {
                let mkdirCode = errno
                if mkdirCode == EEXIST {
                    var recheck = stat()
                    guard lstat(current, &recheck) == 0, (recheck.st_mode & S_IFMT) == S_IFDIR else {
                        throw ActivityBarHookInstallerError.unsafePath(originalURL)
                    }
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: mkdirCode) ?? .EIO)
                }
            }
        }

        let dirFD = open(physicalPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dirFD >= 0 else {
            let code = errno
            if code == ELOOP || code == ENOTDIR {
                throw ActivityBarHookInstallerError.unsafePath(originalURL)
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return dirFD
    }

    private func atomicWrite(_ data: Data, to url: URL, permissions: mode_t?) throws {
        let physicalFilePath = try physicalPathForValidation(of: url)
        guard let physicalParentPath = parentDirectoryPath(of: physicalFilePath),
              let targetFileName = fileName(of: physicalFilePath)
        else {
            throw ActivityBarHookInstallerError.unsafePath(url)
        }

        let dirFD = try ensureDirectoryAndOpenFD(
            physicalPath: physicalParentPath,
            originalURL: url.deletingLastPathComponent()
        )
        defer { _ = close(dirFD) }

        let createMode: mode_t = permissions ?? 0o644
        let tempName = ".\(targetFileName).mactools-tmp-\(UUID().uuidString)"
        let tempFD = openat(
            dirFD,
            tempName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            createMode
        )
        guard tempFD >= 0 else {
            throw ActivityBarHookInstallerError.atomicWriteFailed(url, errno: errno)
        }

        var shouldUnlinkTemp = true
        defer {
            if shouldUnlinkTemp {
                _ = unlinkat(dirFD, tempName, 0)
            }
        }

        var tempFDClosed = false
        defer {
            if !tempFDClosed {
                _ = close(tempFD)
            }
        }

        try writeAll(data, to: tempFD, url: url)

        if let permissions {
            guard fchmod(tempFD, permissions) == 0 else {
                throw ActivityBarHookInstallerError.atomicWriteFailed(url, errno: errno)
            }
        }

        guard fsync(tempFD) == 0 else {
            throw ActivityBarHookInstallerError.atomicWriteFailed(url, errno: errno)
        }

        tempFDClosed = true
        guard close(tempFD) == 0 else {
            throw ActivityBarHookInstallerError.atomicWriteFailed(url, errno: errno)
        }

        var destStatus = stat()
        if fstatat(dirFD, targetFileName, &destStatus, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (destStatus.st_mode & S_IFMT) == S_IFREG else {
                throw ActivityBarHookInstallerError.unsafePath(url)
            }
        } else if errno != ENOENT {
            throw ActivityBarHookInstallerError.atomicWriteFailed(url, errno: errno)
        }

        guard renameat(dirFD, tempName, dirFD, targetFileName) == 0 else {
            throw ActivityBarHookInstallerError.atomicWriteFailed(url, errno: errno)
        }
        shouldUnlinkTemp = false

        _ = fsync(dirFD)
    }

    private func writeAll(_ data: Data, to fd: Int32, url: URL) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return
            }
            var bytesWritten = 0
            while bytesWritten < rawBuffer.count {
                let written = Darwin.write(
                    fd,
                    baseAddress.advanced(by: bytesWritten),
                    rawBuffer.count - bytesWritten
                )
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw ActivityBarHookInstallerError.atomicWriteFailed(url, errno: errno)
                }
                if written == 0 {
                    throw ActivityBarHookInstallerError.atomicWriteFailed(url, errno: EIO)
                }
                bytesWritten += written
            }
        }
    }

    private func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func containsHookCommand(_ value: Any?, scriptFileName: String) -> Bool {
        guard let command = value as? String else { return false }
        let ownedCommand = shellQuoted(paths.hookScriptsDirectory.appendingPathComponent(scriptFileName).path)
        return command == ownedCommand || command.hasPrefix(ownedCommand + " ")
    }
}

private enum CodexTOMLUpdater {
    private enum ValueKind {
        case scalar(raw: String)
        case inlineTable(InlineTableInfo)
        case other
    }

    private struct InlineTableEntry {
        let keyPath: [String]
        let valueRange: Range<Int>
        let valueKind: ValueKind
    }

    private struct InlineTableInfo {
        let openBraceIndex: Int
        let closeBraceIndex: Int
        let entries: [InlineTableEntry]
    }

    private struct Scanner {
        let scalars: [UnicodeScalar]
        var index: Int = 0
        let url: URL

        var isAtEnd: Bool { index >= scalars.count }

        func peek(offset: Int = 0) -> UnicodeScalar? {
            let target = index + offset
            guard target < scalars.count else { return nil }
            return scalars[target]
        }

        mutating func skipInlineWhitespace() {
            while let scalar = peek(), scalar == " " || scalar == "\t" {
                index += 1
            }
        }

        mutating func skipCommentToLineEnd() {
            guard peek() == "#" else { return }
            while let scalar = peek(), scalar != "\n" {
                index += 1
            }
        }

        mutating func skipWhitespaceAndComments() {
            while let scalar = peek() {
                if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" {
                    index += 1
                } else if scalar == "#" {
                    skipCommentToLineEnd()
                } else {
                    break
                }
            }
        }

        mutating func consumeEndOfStatement() throws -> Int {
            skipInlineWhitespace()
            skipCommentToLineEnd()
            if isAtEnd {
                return index
            }
            guard peek() == "\n" else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            index += 1
            return index
        }

        mutating func parseKeyPath() throws -> [String] {
            var segments: [String] = []
            while true {
                skipInlineWhitespace()
                let segment = try parseKeySegment()
                segments.append(segment)
                skipInlineWhitespace()
                if peek() == "." {
                    index += 1
                    continue
                }
                break
            }
            return segments
        }

        mutating func parseKeySegment() throws -> String {
            guard let first = peek() else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            if first == "\"" {
                return try parseBasicString()
            }
            if first == "'" {
                return try parseLiteralString()
            }
            let start = index
            while let scalar = peek(), isBareKeyScalar(scalar) {
                index += 1
            }
            guard index > start else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            return string(from: start..<index)
        }

        mutating func parseBasicString() throws -> String {
            guard peek() == "\"" else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            index += 1
            var output = String.UnicodeScalarView()
            while let scalar = peek() {
                if scalar == "\"" {
                    index += 1
                    return String(output)
                }
                if scalar == "\n" || scalar == "\r" {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                if scalar == "\\" {
                    index += 1
                    try consumeBasicEscape(into: &output, allowLineTrim: false)
                    continue
                }
                output.append(scalar)
                index += 1
            }
            throw ActivityBarHookInstallerError.invalidConfig(url)
        }

        mutating func parseLiteralString() throws -> String {
            guard peek() == "'" else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            index += 1
            let start = index
            while let scalar = peek() {
                if scalar == "'" {
                    let result = string(from: start..<index)
                    index += 1
                    return result
                }
                if scalar == "\n" || scalar == "\r" {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                index += 1
            }
            throw ActivityBarHookInstallerError.invalidConfig(url)
        }

        mutating func skipMultilineBasicString() throws {
            index += 3
            var dummy = String.UnicodeScalarView()
            while let scalar = peek() {
                if scalar == "\\" {
                    index += 1
                    try consumeBasicEscape(into: &dummy, allowLineTrim: true)
                    continue
                }
                if scalar == "\"", peek(offset: 1) == "\"", peek(offset: 2) == "\"" {
                    var quoteCount = 0
                    while peek(offset: quoteCount) == "\"" {
                        quoteCount += 1
                    }
                    if quoteCount > 5 {
                        throw ActivityBarHookInstallerError.invalidConfig(url)
                    }
                    index += quoteCount
                    return
                }
                index += 1
            }
            throw ActivityBarHookInstallerError.invalidConfig(url)
        }

        mutating func skipMultilineLiteralString() throws {
            index += 3
            while let scalar = peek() {
                if scalar == "'", peek(offset: 1) == "'", peek(offset: 2) == "'" {
                    var quoteCount = 0
                    while peek(offset: quoteCount) == "'" {
                        quoteCount += 1
                    }
                    if quoteCount > 5 {
                        throw ActivityBarHookInstallerError.invalidConfig(url)
                    }
                    index += quoteCount
                    return
                }
                index += 1
            }
            throw ActivityBarHookInstallerError.invalidConfig(url)
        }

        mutating func consumeBasicEscape(into output: inout String.UnicodeScalarView, allowLineTrim: Bool) throws {
            guard let escaped = peek() else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            switch escaped {
            case "b":
                output.append("\u{0008}")
                index += 1
            case "t":
                output.append("\t")
                index += 1
            case "n":
                output.append("\n")
                index += 1
            case "f":
                output.append("\u{000C}")
                index += 1
            case "r":
                output.append("\r")
                index += 1
            case "\"":
                output.append("\"")
                index += 1
            case "\\":
                output.append("\\")
                index += 1
            case "u", "U":
                let digits = escaped == "u" ? 4 : 8
                index += 1
                guard index + digits <= scalars.count else {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                let hex = string(from: index..<(index + digits))
                guard let codePoint = UInt32(hex, radix: 16), let unicode = UnicodeScalar(codePoint) else {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                output.append(unicode)
                index += digits
            case " ", "\t", "\n", "\r":
                guard allowLineTrim else {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                var sawNewline = false
                while let ws = peek(), ws == " " || ws == "\t" || ws == "\n" || ws == "\r" {
                    if ws == "\n" { sawNewline = true }
                    index += 1
                }
                guard sawNewline else {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
            default:
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
        }

        mutating func parseValue() throws -> (range: Range<Int>, kind: ValueKind) {
            skipInlineWhitespace()
            let start = index
            guard let first = peek() else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }

            if first == "\"" {
                if peek(offset: 1) == "\"", peek(offset: 2) == "\"" {
                    try skipMultilineBasicString()
                } else {
                    _ = try parseBasicString()
                }
                return (start..<index, .other)
            }

            if first == "'" {
                if peek(offset: 1) == "'", peek(offset: 2) == "'" {
                    try skipMultilineLiteralString()
                } else {
                    _ = try parseLiteralString()
                }
                return (start..<index, .other)
            }

            if first == "[" {
                try skipArray()
                return (start..<index, .other)
            }

            if first == "{" {
                let info = try parseInlineTable()
                return (start..<index, .inlineTable(info))
            }

            while let scalar = peek(),
                  scalar != "\n",
                  scalar != "\r",
                  scalar != "#",
                  scalar != ",",
                  scalar != "]",
                  scalar != "}"
            {
                index += 1
            }

            var end = index
            while end > start, scalars[end - 1] == " " || scalars[end - 1] == "\t" {
                end -= 1
            }
            guard end > start else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            return (start..<end, .scalar(raw: string(from: start..<end)))
        }

        mutating func skipArray() throws {
            guard peek() == "[" else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            index += 1
            while true {
                skipWhitespaceAndComments()
                if peek() == "]" {
                    index += 1
                    return
                }
                _ = try parseValue()
                skipWhitespaceAndComments()
                if peek() == "," {
                    index += 1
                    continue
                }
                if peek() == "]" {
                    index += 1
                    return
                }
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
        }

        mutating func parseInlineTable() throws -> InlineTableInfo {
            let openBraceIndex = index
            guard peek() == "{" else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            index += 1
            var entries: [InlineTableEntry] = []

            skipInlineWhitespace()
            if peek() == "}" {
                let closeBraceIndex = index
                index += 1
                return InlineTableInfo(
                    openBraceIndex: openBraceIndex,
                    closeBraceIndex: closeBraceIndex,
                    entries: entries
                )
            }

            while true {
                skipInlineWhitespace()
                let keyPath = try parseKeyPath()
                skipInlineWhitespace()
                guard peek() == "=" else {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                index += 1
                let (valueRange, valueKind) = try parseValue()
                entries.append(InlineTableEntry(keyPath: keyPath, valueRange: valueRange, valueKind: valueKind))

                skipInlineWhitespace()
                if peek() == "," {
                    index += 1
                    continue
                }
                if peek() == "}" {
                    let closeBraceIndex = index
                    index += 1
                    return InlineTableInfo(
                        openBraceIndex: openBraceIndex,
                        closeBraceIndex: closeBraceIndex,
                        entries: entries
                    )
                }
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
        }

        func string(from range: Range<Int>) -> String {
            String(String.UnicodeScalarView(scalars[range]))
        }

        private func isBareKeyScalar(_ scalar: UnicodeScalar) -> Bool {
            let value = scalar.value
            return (value >= 0x41 && value <= 0x5A)
                || (value >= 0x61 && value <= 0x7A)
                || (value >= 0x30 && value <= 0x39)
                || scalar == "_"
                || scalar == "-"
        }
    }

    static func enablingCodexHooks(in config: String, url: URL) throws -> String? {
        if config.isEmpty {
            return "[features]\ncodex_hooks = true\n"
        }

        let lineEnding = config.contains("\r\n") ? "\r\n" : "\n"
        let normalized = config.replacingOccurrences(of: "\r\n", with: "\n")
        var scanner = Scanner(scalars: Array(normalized.unicodeScalars), url: url)

        var currentSection: [String] = []
        var featuresHeaderLineEnd: Int?
        var featuresInlineTable: InlineTableInfo?
        var lastRootFeaturesDottedEnd: Int?
        var codexHooksValueRange: Range<Int>?
        var codexHooksValueKind: ValueKind?

        while true {
            scanner.skipWhitespaceAndComments()
            if scanner.isAtEnd {
                break
            }

            if scanner.peek() == "[" {
                let isArrayOfTables = scanner.peek(offset: 1) == "["
                scanner.index += isArrayOfTables ? 2 : 1
                let headerPath = try scanner.parseKeyPath()
                scanner.skipInlineWhitespace()
                if isArrayOfTables {
                    guard scanner.peek() == "]", scanner.peek(offset: 1) == "]" else {
                        throw ActivityBarHookInstallerError.invalidConfig(url)
                    }
                    scanner.index += 2
                } else {
                    guard scanner.peek() == "]" else {
                        throw ActivityBarHookInstallerError.invalidConfig(url)
                    }
                    scanner.index += 1
                }
                let lineEnd = try scanner.consumeEndOfStatement()
                currentSection = headerPath

                if headerPath == ["features"] {
                    if isArrayOfTables || featuresHeaderLineEnd != nil || featuresInlineTable != nil || lastRootFeaturesDottedEnd != nil {
                        throw ActivityBarHookInstallerError.invalidConfig(url)
                    }
                    featuresHeaderLineEnd = lineEnd
                } else if headerPath.count >= 2, headerPath[0] == "features", headerPath[1] == "codex_hooks" {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                continue
            }

            let keyPath = try scanner.parseKeyPath()
            scanner.skipInlineWhitespace()
            guard scanner.peek() == "=" else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            scanner.index += 1
            let (valueRange, valueKind) = try scanner.parseValue()
            let statementEnd = try scanner.consumeEndOfStatement()

            let fullPath = currentSection + keyPath
            if fullPath == ["features", "codex_hooks"] {
                if codexHooksValueRange != nil {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                codexHooksValueRange = valueRange
                codexHooksValueKind = valueKind
                if currentSection.isEmpty {
                    lastRootFeaturesDottedEnd = statementEnd
                }
            } else if fullPath == ["features"] {
                guard case let .inlineTable(info) = valueKind,
                      featuresHeaderLineEnd == nil,
                      featuresInlineTable == nil,
                      lastRootFeaturesDottedEnd == nil
                else {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                featuresInlineTable = info
            } else if fullPath.count >= 2, fullPath[0] == "features", fullPath[1] == "codex_hooks" {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            } else if currentSection.isEmpty, keyPath.first == "features", keyPath.count >= 2 {
                lastRootFeaturesDottedEnd = statementEnd
            }
        }

        let updatedNormalized: String?
        if let valueRange = codexHooksValueRange, let valueKind = codexHooksValueKind {
            guard case let .scalar(raw) = valueKind, raw == "true" || raw == "false" else {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
            if raw == "true" {
                updatedNormalized = nil
            } else {
                updatedNormalized = replacing(range: valueRange, in: scanner.scalars, with: "true")
            }
        } else if let inlineTable = featuresInlineTable {
            updatedNormalized = try updatingInlineFeaturesTable(inlineTable, in: scanner.scalars, url: url)
        } else if let headerLineEnd = featuresHeaderLineEnd {
            let needsLeadingNewline = headerLineEnd > 0 && scanner.scalars[headerLineEnd - 1] != "\n"
            let insertion = (needsLeadingNewline ? "\n" : "") + "codex_hooks = true\n"
            updatedNormalized = inserting(insertion, at: headerLineEnd, in: scanner.scalars)
        } else if let dottedEnd = lastRootFeaturesDottedEnd {
            let needsLeadingNewline = dottedEnd > 0 && scanner.scalars[dottedEnd - 1] != "\n"
            let insertion = (needsLeadingNewline ? "\n" : "") + "features.codex_hooks = true\n"
            updatedNormalized = inserting(insertion, at: dottedEnd, in: scanner.scalars)
        } else {
            let trimmedTail = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTail.isEmpty {
                updatedNormalized = normalized + (normalized.hasSuffix("\n") ? "" : "\n") + "[features]\ncodex_hooks = true\n"
            } else {
                let separator: String
                if normalized.hasSuffix("\n\n") {
                    separator = ""
                } else if normalized.hasSuffix("\n") {
                    separator = "\n"
                } else {
                    separator = "\n\n"
                }
                updatedNormalized = normalized + separator + "[features]\ncodex_hooks = true\n"
            }
        }

        guard let updatedNormalized else {
            return nil
        }
        return lineEnding == "\r\n"
            ? updatedNormalized.replacingOccurrences(of: "\n", with: "\r\n")
            : updatedNormalized
    }

    private static func updatingInlineFeaturesTable(
        _ table: InlineTableInfo,
        in scalars: [UnicodeScalar],
        url: URL
    ) throws -> String? {
        for entry in table.entries {
            if entry.keyPath == ["codex_hooks"] {
                guard case let .scalar(raw) = entry.valueKind, raw == "true" || raw == "false" else {
                    throw ActivityBarHookInstallerError.invalidConfig(url)
                }
                if raw == "true" {
                    return nil
                }
                return replacing(range: entry.valueRange, in: scalars, with: "true")
            }
            if entry.keyPath.first == "codex_hooks" {
                throw ActivityBarHookInstallerError.invalidConfig(url)
            }
        }

        if let lastEntry = table.entries.last {
            return inserting(", codex_hooks = true", at: lastEntry.valueRange.upperBound, in: scalars)
        }
        return replacing(
            range: table.openBraceIndex..<(table.closeBraceIndex + 1),
            in: scalars,
            with: "{ codex_hooks = true }"
        )
    }

    private static func replacing(
        range: Range<Int>,
        in scalars: [UnicodeScalar],
        with replacement: String
    ) -> String {
        var result = String.UnicodeScalarView()
        result.append(contentsOf: scalars[..<range.lowerBound])
        result.append(contentsOf: replacement.unicodeScalars)
        result.append(contentsOf: scalars[range.upperBound...])
        return String(result)
    }

    private static func inserting(
        _ insertion: String,
        at index: Int,
        in scalars: [UnicodeScalar]
    ) -> String {
        replacing(range: index..<index, in: scalars, with: insertion)
    }
}

private extension ActivityBarHookInstaller {
    var claudeHookScript: String {
        """
        #!/bin/bash
        # MacTools Activity Bar hook for Claude Code.

        SOCKET_PATH=\(shellQuoted(socketPath))
        [ -S "$SOCKET_PATH" ] || exit 0

        IS_INTERACTIVE=true
        for CHECK_PID in $PPID $(ps -o ppid= -p $PPID 2>/dev/null | tr -d ' '); do
            if ps -o args= -p "$CHECK_PID" 2>/dev/null | grep -qE '(^| )(-p|--print)( |$)'; then
                IS_INTERACTIVE=false
                break
            fi
        done
        export MACTOOLS_ACTIVITY_INTERACTIVE=$IS_INTERACTIVE

        /usr/bin/python3 -c '
        import json
        import os
        import socket
        import sys

        socket_path = sys.argv[1]
        try:
            input_data = json.load(sys.stdin)
        except Exception:
            sys.exit(0)

        hook_event = input_data.get("hook_event_name", "")
        status_map = {
            "UserPromptSubmit": "processing",
            "PreCompact": "compacting",
            "SessionStart": "waiting_for_input",
            "SessionEnd": "ended",
            "PreToolUse": "running_tool",
            "PostToolUse": "processing",
            "PermissionRequest": "waiting_for_input",
            "Stop": "waiting_for_input",
            "SubagentStop": "waiting_for_input",
        }
        output = {
            "session_id": input_data.get("session_id", ""),
            "cwd": input_data.get("cwd", ""),
            "event": hook_event,
            "status": input_data.get("status", status_map.get(hook_event, "unknown")),
            "interactive": os.environ.get("MACTOOLS_ACTIVITY_INTERACTIVE", "true") == "true",
        }
        if hook_event == "UserPromptSubmit" and input_data.get("prompt"):
            output["user_prompt"] = input_data.get("prompt")
        if input_data.get("tool_name"):
            output["tool"] = input_data.get("tool_name")
        try:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.connect(socket_path)
            sock.sendall(json.dumps(output).encode())
            sock.close()
        except Exception:
            pass
        ' "$SOCKET_PATH"
        """
    }

    var cursorHookScript: String {
        """
        #!/bin/bash
        # MacTools Activity Bar hook for Cursor.

        SOCKET_PATH=\(shellQuoted(socketPath))
        [ -S "$SOCKET_PATH" ] || { cat > /dev/null 2>&1; exit 0; }
        EVENT_TYPE="$1"
        SESSION_ID="cursor-$(echo "${PWD}-$(date +%Y-%m-%d)" | shasum | cut -c1-12)"

        /usr/bin/python3 -c '
        import json
        import os
        import socket
        import sys

        socket_path = sys.argv[1]
        event_type = sys.argv[2] if len(sys.argv) > 2 else ""
        session_id = sys.argv[3] if len(sys.argv) > 3 else "cursor"
        event_map = {
            "beforeSubmitPrompt": "UserPromptSubmit",
            "afterFileEdit": "PostToolUse",
            "stop": "Stop",
            "beforeReadFile": "PreToolUse",
            "beforeShellExecution": "PreToolUse",
            "beforeMCPExecution": "PreToolUse",
        }
        mapped_event = event_map.get(event_type)
        if not mapped_event:
            sys.exit(0)
        status_map = {
            "UserPromptSubmit": "processing",
            "PostToolUse": "processing",
            "Stop": "waiting_for_input",
            "PreToolUse": "running_tool",
        }
        output = {
            "session_id": session_id,
            "cwd": os.getcwd(),
            "event": mapped_event,
            "status": status_map.get(mapped_event, "unknown"),
            "interactive": True,
        }
        try:
            input_data = json.load(sys.stdin)
            if isinstance(input_data, dict):
                for key in ("prompt", "message", "content", "text", "query"):
                    if isinstance(input_data.get(key), str):
                        output["user_prompt"] = input_data[key]
                        break
                if input_data.get("filePath"):
                    output["tool"] = "Read"
                if input_data.get("command"):
                    output["tool"] = "Bash"
        except Exception:
            pass
        try:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.connect(socket_path)
            sock.sendall(json.dumps(output).encode())
            sock.close()
        except Exception:
            pass
        ' "$SOCKET_PATH" "$EVENT_TYPE" "$SESSION_ID"
        """
    }

    var codexHookScript: String {
        """
        #!/bin/bash
        # MacTools Activity Bar hook for Codex.

        SOCKET_PATH=\(shellQuoted(socketPath))
        [ -S "$SOCKET_PATH" ] || exit 0

        /usr/bin/python3 -c '
        import json
        import socket
        import sys

        socket_path = sys.argv[1]
        try:
            input_data = json.load(sys.stdin)
        except Exception:
            sys.exit(0)

        hook_event = input_data.get("hook_event_name", "")
        session_id = input_data.get("session_id", "")
        if session_id and not session_id.startswith("codex-"):
            session_id = "codex-" + session_id
        status_map = {
            "UserPromptSubmit": "processing",
            "SessionStart": "waiting_for_input",
            "SessionEnd": "ended",
            "PreToolUse": "running_tool",
            "PostToolUse": "processing",
            "Stop": "waiting_for_input",
        }
        output = {
            "session_id": session_id,
            "cwd": input_data.get("cwd", ""),
            "event": hook_event,
            "status": status_map.get(hook_event, "unknown"),
            "interactive": True,
        }
        if hook_event == "UserPromptSubmit" and input_data.get("prompt"):
            output["user_prompt"] = input_data.get("prompt")
        if input_data.get("tool_name"):
            output["tool"] = input_data.get("tool_name")
        try:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.connect(socket_path)
            sock.sendall(json.dumps(output).encode())
            sock.close()
        except Exception:
            pass
        ' "$SOCKET_PATH"
        """
    }
}
