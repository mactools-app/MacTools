import Foundation
import Combine
import SwiftUI
import MacToolsPluginKit

@MainActor
public final class HomebrewController: ObservableObject {
    @Published public var isBrewAvailable = false
    @Published public var brewPath = ""
    
    @Published public var installedPackages: [BrewPackage] = []
    @Published public var outdatedPackages: [BrewPackage] = []
    @Published public var taps: [BrewTap] = []
    
    // Search states
    @Published public var searchQuery = ""
    @Published public var searchResults: [BrewPackage] = []
    @Published public var isSearching = false
    
    // Command & console states
    @Published public var logs: [BrewCommandLog] = []
    @Published public var isBusy = false
    @Published public var currentOperationName = ""
    
    public var onStateChange: (() -> Void)?
    
    let runner: any HomebrewCommandRunning
    private let localization: PluginLocalization
    private var scanTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var commandTask: Task<Void, Never>?
    private var busyOperationID: UUID?
    private var searchOperationID: UUID?
    private var pendingSearchCancellationTask: Task<Void, Never>?
    private var pendingSearchCancellationID: UUID?
    private var pathDiscoveryTask: Task<Void, Never>?

    public init(
        runner: any HomebrewCommandRunning = HomebrewCommandRunner(),
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.runner = runner
        self.localization = localization

        let storedCustomPath = UserDefaults.standard.string(forKey: "mactools.homebrew.customPath")
        pathDiscoveryTask = Task { [weak self] in
            let resolved = await Task.detached(priority: .utility) { () -> (path: String?, clearInvalidCustom: Bool) in
                if let customPath = storedCustomPath, !customPath.isEmpty {
                    if let validated = HomebrewExecutableValidator.validatedPath(for: customPath) {
                        return (validated, false)
                    }
                    return (Self.discoverBrewPath(), true)
                }
                return (Self.discoverBrewPath(), false)
            }.value
            guard !Task.isCancelled else { return }
            guard let self, self.brewPath.isEmpty, !self.isBrewAvailable else { return }
            if resolved.clearInvalidCustom {
                UserDefaults.standard.removeObject(forKey: "mactools.homebrew.customPath")
            }
            if let path = resolved.path {
                self.brewPath = path
                self.isBrewAvailable = true
                self.onStateChange?()
            }
        }
    }

    public func updateCustomPath(_ path: String) {
        pathDiscoveryTask?.cancel()
        pathDiscoveryTask = nil

        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            UserDefaults.standard.removeObject(forKey: "mactools.homebrew.customPath")
            pathDiscoveryTask = Task { [weak self] in
                let discovered = await Task.detached(priority: .utility) {
                    Self.discoverBrewPath()
                }.value
                guard let self, !Task.isCancelled else { return }
                if let discovered {
                    self.brewPath = discovered
                    self.isBrewAvailable = true
                } else {
                    self.brewPath = ""
                    self.isBrewAvailable = false
                }
                self.onStateChange?()
            }
            return
        }

        guard let validatedPath = HomebrewExecutableValidator.validatedPath(for: trimmed) else {
            appendLog(localization.string(
                "log.path.invalid",
                defaultValue: "[System] Homebrew 路径无效，请选择可执行的 brew 文件。"
            ), isError: true)
            onStateChange?()
            return
        }

        UserDefaults.standard.set(validatedPath, forKey: "mactools.homebrew.customPath")
        self.brewPath = validatedPath
        self.isBrewAvailable = true
        appendLog(localization.string("log.path.updated", defaultValue: "[System] 已更新 Homebrew 路径。"))
        onStateChange?()
    }

    // MARK: - Path Discovery

    private nonisolated static func discoverBrewPath() -> String? {
        for path in HomebrewExecutableValidator.standardPaths {
            if let validatedPath = HomebrewExecutableValidator.validatedPath(for: path) {
                return validatedPath
            }
        }

        // Check current ProcessInfo PATH
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            let dirs = envPath.components(separatedBy: ":")
            for dir in dirs {
                let path = (dir as NSString).appendingPathComponent("brew")
                if let validatedPath = HomebrewExecutableValidator.validatedPath(for: path) {
                    return validatedPath
                }
            }
        }
        return nil
    }
    
    // MARK: - Logs Management
    
    public func clearLogs() {
        logs.removeAll()
    }
    
    private func appendLog(_ text: String, isError: Bool = false) {
        let lines = text.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .newlines)
            if !trimmed.isEmpty {
                logs.append(BrewCommandLog(text: trimmed, isError: isError))
            }
        }
        if logs.count > 1000 {
            logs.removeFirst(logs.count - 1000)
        }
    }
    
    // MARK: - Scanning Packages
    
    public func scanAll() {
        guard isBrewAvailable, !isBusy else { return }
        let priorCancel = cancelInFlightSearchForBusyOperation()
        isBusy = true
        currentOperationName = localization.string("operation.scanAll", defaultValue: "正在扫描包与更新...")
        clearLogs()
        appendLog(localization.string("log.scan.started", defaultValue: "[System] 开始扫描 Homebrew 状态..."))
        let operationID = UUID()
        busyOperationID = operationID
        scanTask = Task { [weak self] in
            await priorCancel?.value
            guard let self else { return }
            defer {
                finishBusyOperation(id: operationID)
            }
            do {
                try Task.checkCancellation()
                try await loadTaps()
                try Task.checkCancellation()

                appendLog(localization.string("log.installed.loading", defaultValue: "[System] 正在获取已安装包列表..."))
                appendLog(localization.string("log.outdated.loading", defaultValue: "[System] 正在获取待更新包列表..."))
                appendLog(localization.string("log.details.loading", defaultValue: "[System] 正在加载包详细元数据..."))
                async let infoResultTask = runCollectingOutput(arguments: ["info", "--json=v2", "--installed"])
                async let outdatedResultTask = runCollectingOutput(arguments: ["outdated", "--json=v2"])
                let (infoResult, outdatedResult) = try await (infoResultTask, outdatedResultTask)
                try Task.checkCancellation()

                if applyScanOutputs(infoResult: infoResult, outdatedResult: outdatedResult) {
                    appendLog(localization.string("log.scan.completed", defaultValue: "[System] 扫描完成。"))
                }
            } catch is CancellationError {
            } catch {
                appendLog(localization.format(
                    "log.scan.failed",
                    defaultValue: "[System] 扫描发生错误：%@",
                    error.localizedDescription
                ), isError: true)
            }
        }
    }

    private func runCollectingOutput(arguments: [String]) async throws -> (output: String, status: Int32) {
        var chunks: [String] = []
        let status = try await runner.run(
            executable: brewPath,
            arguments: arguments,
            onOutput: { chunks.append($0) },
            onError: { _ in }
        )
        return (chunks.joined(), status)
    }

    nonisolated static func enumerateTaps(forBrewPath brewPath: String) -> [String]? {
        let prefix = URL(fileURLWithPath: brewPath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let tapsDirectory = prefix.appendingPathComponent("Library/Taps", isDirectory: true)
        guard let owners = try? FileManager.default.contentsOfDirectory(
            at: tapsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var tapNames: [String] = []
        for owner in owners {
            guard (try? owner.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let repos = try? FileManager.default.contentsOfDirectory(
                      at: owner,
                      includingPropertiesForKeys: [.isDirectoryKey],
                      options: [.skipsHiddenFiles]
                  ) else {
                continue
            }
            for repo in repos {
                guard (try? repo.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    continue
                }
                let repoName = repo.lastPathComponent
                let shortName = repoName.hasPrefix("homebrew-") ? String(repoName.dropFirst(9)) : repoName
                tapNames.append("\(owner.lastPathComponent)/\(shortName)")
            }
        }
        return tapNames.sorted()
    }

    private func loadTaps() async throws {
        appendLog(localization.string("log.taps.loading", defaultValue: "[System] 正在获取已启用的软件源..."))
        let currentBrewPath = brewPath
        if let enumerated = await Task.detached(priority: .utility, operation: {
            Self.enumerateTaps(forBrewPath: currentBrewPath)
        }).value {
            try Task.checkCancellation()
            taps = enumerated.map { BrewTap(name: $0) }
            appendLog(localization.format("log.taps.loaded", defaultValue: "[System] 获取到 %d 个软件源", taps.count))
            return
        }

        let (rawOutput, _) = try await runCollectingOutput(arguments: ["tap"])
        try Task.checkCancellation()

        let tapNames = rawOutput.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        taps = tapNames.map { BrewTap(name: $0) }
        appendLog(localization.format("log.taps.loaded", defaultValue: "[System] 获取到 %d 个软件源", taps.count))
    }

    private func applyScanOutputs(
        infoResult: (output: String, status: Int32),
        outdatedResult: (output: String, status: Int32)
    ) -> Bool {
        struct OutdatedResponse: Codable {
            let formulae: [OutdatedFormulaInfo]
            let casks: [OutdatedCaskInfo]
        }
        struct OutdatedFormulaInfo: Codable {
            let name: String
            let installed_versions: [String]
            let current_version: String
            let pinned: Bool
        }
        struct OutdatedCaskInfo: Codable {
            let name: String
            let installed_versions: [String]
            let current_version: String
        }
        struct BrewInfoResponse: Codable {
            let formulae: [FormulaInfo]
            let casks: [CaskInfo]
        }
        struct FormulaInstalledEntry: Codable {
            let version: String?
        }
        struct FormulaVersions: Codable {
            let stable: String?
        }
        struct FormulaInfo: Codable {
            let name: String
            let desc: String?
            let homepage: String?
            let dependencies: [String]?
            let installed: [FormulaInstalledEntry]?
            let versions: FormulaVersions?
            let pinned: Bool?
        }
        struct CaskInfo: Codable {
            let token: String
            let name: [String]?
            let desc: String?
            let homepage: String?
            let installed: String?
            let version: String?
        }

        var outdatedByID: [String: (installedVersion: String, latestVersion: String, isPinned: Bool)] = [:]
        var tempOutdated: [BrewPackage] = []
        var didDecodeOutdated = false
        if outdatedResult.status != 0 {
            appendLog(localization.format(
                "log.command.failedStatus",
                defaultValue: "[System] 操作失败，错误码：%d",
                outdatedResult.status
            ), isError: true)
        } else if let outdatedData = outdatedResult.output.data(using: .utf8) {
            do {
                let response = try JSONDecoder().decode(OutdatedResponse.self, from: outdatedData)
                didDecodeOutdated = true
                for item in response.formulae {
                    let installedVer = item.installed_versions.first ?? ""
                    let pkg = BrewPackage(
                        name: item.name,
                        version: installedVer,
                        latestVersion: item.current_version,
                        isCask: false,
                        desc: "",
                        homepage: "",
                        isOutdated: true,
                        isPinned: item.pinned
                    )
                    outdatedByID[pkg.id] = (installedVer, item.current_version, item.pinned)
                    tempOutdated.append(pkg)
                }
                for item in response.casks {
                    let installedVer = item.installed_versions.first ?? ""
                    let pkg = BrewPackage(
                        name: item.name,
                        version: installedVer,
                        latestVersion: item.current_version,
                        isCask: true,
                        desc: "",
                        homepage: "",
                        isOutdated: true,
                        isPinned: false
                    )
                    outdatedByID[pkg.id] = (installedVer, item.current_version, false)
                    tempOutdated.append(pkg)
                }
                appendLog(localization.format("log.outdated.loaded", defaultValue: "[System] 获取到 %d 个待更新包", tempOutdated.count))
            } catch {
                appendLog(localization.format(
                    "log.outdated.parseFailed",
                    defaultValue: "[System] 解析待更新包失败：%@",
                    error.localizedDescription
                ), isError: true)
            }
        }

        if !didDecodeOutdated {
            for pkg in self.outdatedPackages {
                outdatedByID[pkg.id] = (pkg.version, pkg.latestVersion, pkg.isPinned)
            }
        }

        var detailsByID: [String: (desc: String, homepage: String, deps: [String])] = [:]
        var tempInstalled: [BrewPackage] = []
        var didDecodeInfo = false
        if infoResult.status != 0 {
            appendLog(localization.format(
                "log.command.failedStatus",
                defaultValue: "[System] 操作失败，错误码：%d",
                infoResult.status
            ), isError: true)
        } else if let infoData = infoResult.output.data(using: .utf8) {
            do {
                let response = try JSONDecoder().decode(BrewInfoResponse.self, from: infoData)
                didDecodeInfo = true
                for item in response.formulae {
                    let id = "formula:\(item.name)"
                    let outdated = outdatedByID[id]
                    let version = item.installed?.first?.version
                        ?? item.versions?.stable
                        ?? outdated?.installedVersion
                        ?? ""
                    let desc = item.desc ?? ""
                    let homepage = item.homepage ?? ""
                    let deps = item.dependencies ?? []
                    detailsByID[id] = (desc, homepage, deps)
                    tempInstalled.append(BrewPackage(
                        name: item.name,
                        version: version,
                        latestVersion: outdated?.latestVersion ?? version,
                        isCask: false,
                        desc: desc,
                        homepage: homepage,
                        isOutdated: outdated != nil,
                        isPinned: item.pinned ?? outdated?.isPinned ?? false,
                        dependencies: deps
                    ))
                }
                for item in response.casks {
                    let id = "cask:\(item.token)"
                    let outdated = outdatedByID[id]
                    let version = item.installed
                        ?? item.version
                        ?? outdated?.installedVersion
                        ?? ""
                    let desc = item.desc ?? (item.name?.first ?? "")
                    let homepage = item.homepage ?? ""
                    detailsByID[id] = (desc, homepage, [])
                    tempInstalled.append(BrewPackage(
                        name: item.token,
                        version: version,
                        latestVersion: outdated?.latestVersion ?? version,
                        isCask: true,
                        desc: desc,
                        homepage: homepage,
                        isOutdated: outdated != nil,
                        isPinned: false
                    ))
                }
                self.installedPackages = tempInstalled.sorted { $0.name.lowercased() < $1.name.lowercased() }
                appendLog(localization.format("log.installed.loaded", defaultValue: "[System] 已加载 %d 个已安装包", installedPackages.count))
                appendLog(localization.string("log.details.loaded", defaultValue: "[System] 包详细元数据加载完成"))
            } catch {
                appendLog(localization.format(
                    "log.details.parseFailed",
                    defaultValue: "[System] 解析详细元数据失败：%@",
                    error.localizedDescription
                ), isError: true)
            }
        }

        if didDecodeOutdated {
            self.outdatedPackages = tempOutdated.map { pkg in
                guard let detail = detailsByID[pkg.id] else { return pkg }
                return BrewPackage(
                    name: pkg.name,
                    version: pkg.version,
                    latestVersion: pkg.latestVersion,
                    isCask: pkg.isCask,
                    desc: detail.desc,
                    homepage: detail.homepage,
                    isOutdated: pkg.isOutdated,
                    isPinned: pkg.isPinned,
                    dependencies: detail.deps
                )
            }.sorted { $0.name.lowercased() < $1.name.lowercased() }
        }

        return didDecodeOutdated && didDecodeInfo
    }
    
    // MARK: - Search
    
    public func search(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let hadInFlightSearch = searchTask != nil || searchOperationID != nil
            searchTask?.cancel()
            searchTask = nil
            searchOperationID = nil
            searchQuery = ""
            searchResults.removeAll()
            isSearching = false
            if hadInFlightSearch, !isBusy {
                let tempRunner = self.runner
                let priorCancel = pendingSearchCancellationTask
                let cancelID = UUID()
                pendingSearchCancellationID = cancelID
                pendingSearchCancellationTask = Task { [weak self] in
                    await priorCancel?.value
                    await tempRunner.cancel()
                    if let self, self.pendingSearchCancellationID == cancelID {
                        self.pendingSearchCancellationTask = nil
                        self.pendingSearchCancellationID = nil
                    }
                }
            }
            onStateChange?()
            return
        }
        guard !isBusy else { return }
        if isSearching && searchQuery == trimmed { return }
        guard searchQuery != trimmed || searchResults.isEmpty else { return }

        let hadInFlightSearch = searchTask != nil || searchOperationID != nil
        searchTask?.cancel()
        searchQuery = trimmed
        isSearching = true
        searchResults.removeAll()
        let operationID = UUID()
        searchOperationID = operationID
        let tempRunner = self.runner
        let priorCancel = pendingSearchCancellationTask
        pendingSearchCancellationTask = nil
        pendingSearchCancellationID = nil
        searchTask = Task { [weak self] in
            await priorCancel?.value
            guard let self, !Task.isCancelled, self.searchOperationID == operationID else { return }
            if hadInFlightSearch, !self.isBusy {
                await tempRunner.cancel()
            }
            guard !Task.isCancelled, self.searchOperationID == operationID else { return }
            defer {
                self.finishSearchOperation(id: operationID)
            }
            do {
                async let formulaResultTask = self.runCollectingOutput(arguments: ["search", "--formula", trimmed])
                async let caskResultTask = self.runCollectingOutput(arguments: ["search", "--cask", trimmed])
                let (formulaResult, caskResult) = try await (formulaResultTask, caskResultTask)
                let formulaOutput = formulaResult.output
                let caskOutput = caskResult.output
                try Task.checkCancellation()
                guard self.searchOperationID == operationID else { return }

                var results: [BrewPackage] = []

                let formulae = formulaOutput.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }

                let casks = caskOutput.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }

                for f in formulae {
                    results.append(BrewPackage(
                        name: f,
                        version: "",
                        latestVersion: "",
                        isCask: false,
                        desc: "",
                        homepage: "",
                        isOutdated: false,
                        isPinned: false
                    ))
                }

                for c in casks {
                    results.append(BrewPackage(
                        name: c,
                        version: "",
                        latestVersion: "",
                        isCask: true,
                        desc: "",
                        homepage: "",
                        isOutdated: false,
                        isPinned: false
                    ))
                }

                self.searchResults = results.sorted { $0.name.lowercased() < $1.name.lowercased() }
            } catch {}
        }
    }
    
    // MARK: - Package Actions
    
    public func install(package: BrewPackage) {
        runAsyncCommand(
            name: localization.format("operation.install", defaultValue: "正在安装 %@...", package.name),
            args: ["install"] + (package.isCask ? ["--cask"] : []) + [package.name]
        ) { [weak self] success in
            if success {
                self?.scanAll()
            }
        }
    }
    
    public func uninstall(package: BrewPackage) {
        runAsyncCommand(
            name: localization.format("operation.uninstall", defaultValue: "正在卸载 %@...", package.name),
            args: ["uninstall"] + (package.isCask ? ["--cask"] : []) + [package.name]
        ) { [weak self] success in
            if success {
                self?.scanAll()
            }
        }
    }
    
    public func upgrade(package: BrewPackage) {
        runAsyncCommand(
            name: localization.format("operation.upgrade", defaultValue: "正在更新 %@...", package.name),
            args: ["upgrade"] + (package.isCask ? ["--cask"] : []) + [package.name]
        ) { [weak self] success in
            if success {
                self?.scanAll()
            }
        }
    }
    
    public func pin(package: BrewPackage) {
        runAsyncCommand(
            name: localization.format("operation.pin", defaultValue: "正在锁定 %@...", package.name),
            args: ["pin", package.name]
        ) { [weak self] success in
            if success {
                self?.scanAll()
            }
        }
    }
    
    public func unpin(package: BrewPackage) {
        runAsyncCommand(
            name: localization.format("operation.unpin", defaultValue: "正在解锁 %@...", package.name),
            args: ["unpin", package.name]
        ) { [weak self] success in
            if success {
                self?.scanAll()
            }
        }
    }
    
    // MARK: - Global Operations
    
    public func upgradeAll() {
        runAsyncCommand(name: localization.string("operation.upgradeAll", defaultValue: "正在更新所有包..."), args: ["upgrade"]) { [weak self] success in
            if success {
                self?.scanAll()
            }
        }
    }
    
    public func updateBrew() {
        runAsyncCommand(name: localization.string("operation.updateBrew", defaultValue: "正在更新 Homebrew 源..."), args: ["update"]) { [weak self] success in
            if success {
                self?.scanAll()
            }
        }
    }
    
    public func runDoctor() {
        runAsyncCommand(name: localization.string("operation.doctor", defaultValue: "正在运行 Homebrew 诊断..."), args: ["doctor"]) { _ in }
    }
    
    public func runCleanup() {
        runAsyncCommand(name: localization.string("operation.cleanup", defaultValue: "正在清理 Homebrew 缓存..."), args: ["cleanup"]) { _ in }
    }
    
    // MARK: - Tap Actions
    
    public func tapRepository(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        runAsyncCommand(name: localization.format("operation.tap", defaultValue: "正在启用软件源 %@...", trimmed), args: ["tap", trimmed]) { [weak self] success in
            if success {
                self?.scanAll()
            }
        }
    }
    
    public func untapRepository(tap: BrewTap) {
        runAsyncCommand(name: localization.format("operation.untap", defaultValue: "正在移除软件源 %@...", tap.name), args: ["untap", tap.name]) { [weak self] success in
            if success {
                self?.scanAll()
            }
        }
    }
    
    // MARK: - Process Execution
    
    private func runAsyncCommand(
        name: String,
        args: [String],
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard isBrewAvailable, !isBusy else { return }
        let priorCancel = cancelInFlightSearchForBusyOperation()
        let operationID = prepareCommand(name: name, args: args)

        commandTask = Task { [weak self] in
            guard let self else { return }
            let success = await executePreparedCommand(args: args, priorCancel: priorCancel)
            let wasCancelled = Task.isCancelled
            finishBusyOperation(id: operationID)
            guard !wasCancelled else { return }
            completion(success)
        }
    }

    func runMaintenanceAction(name: String, args: [String]) async -> Bool {
        guard isBrewAvailable, !isBusy else { return false }
        let priorCancel = cancelInFlightSearchForBusyOperation()
        let operationID = prepareCommand(name: name, args: args)
        let success = await executePreparedCommand(args: args, priorCancel: priorCancel)
        finishBusyOperation(id: operationID)
        return success
    }

    private func cancelInFlightSearchForBusyOperation() -> Task<Void, Never>? {
        let hadSearch = searchTask != nil || searchOperationID != nil
        searchTask?.cancel()
        searchTask = nil
        searchOperationID = nil
        isSearching = false
        let priorCancel = pendingSearchCancellationTask
        pendingSearchCancellationTask = nil
        pendingSearchCancellationID = nil
        guard hadSearch else { return priorCancel }
        let tempRunner = self.runner
        return Task {
            await priorCancel?.value
            await tempRunner.cancel()
        }
    }

    private func prepareCommand(name: String, args: [String]) -> UUID {
        let operationID = UUID()
        busyOperationID = operationID
        isBusy = true
        currentOperationName = name
        clearLogs()
        appendLog("[Command] brew \(args.joined(separator: " "))")
        onStateChange?()
        return operationID
    }

    private func executePreparedCommand(
        args: [String],
        priorCancel: Task<Void, Never>?
    ) async -> Bool {
        await priorCancel?.value
        guard !Task.isCancelled else { return false }
        do {
            try Task.checkCancellation()
            let status = try await runner.run(
                executable: brewPath,
                arguments: args,
                onOutput: { [weak self] text in
                    self?.appendLog(text)
                },
                onError: { [weak self] text in
                    self?.appendLog(text, isError: true)
                }
            )
            try Task.checkCancellation()

            let success = status == 0
            appendLog(
                success
                    ? localization.string("log.command.completed", defaultValue: "[System] 操作成功完成")
                    : localization.format("log.command.failedStatus", defaultValue: "[System] 操作失败，错误码：%d", status),
                isError: !success
            )
            return success
        } catch is CancellationError {
            return false
        } catch {
            appendLog(localization.format(
                "log.command.failed",
                defaultValue: "[System] 执行命令出错：%@",
                error.localizedDescription
            ), isError: true)
            return false
        }
    }

    private func finishBusyOperation(id: UUID) {
        guard busyOperationID == id else { return }
        busyOperationID = nil
        scanTask = nil
        commandTask = nil
        isBusy = false
        currentOperationName = ""
        onStateChange?()
    }

    private func finishSearchOperation(id: UUID) {
        guard searchOperationID == id else { return }
        searchOperationID = nil
        searchTask = nil
        isSearching = false
        onStateChange?()
    }
    
    public func cancelCurrentOperation() {
        let hasTrackedOperation = scanTask != nil
            || searchTask != nil
            || commandTask != nil
        guard isBusy || isSearching || hasTrackedOperation else { return }
        let cancelledBusyOperationID = busyOperationID
        let cancelledSearchOperationID = searchOperationID
        let priorCancel = pendingSearchCancellationTask
        pendingSearchCancellationTask = nil
        pendingSearchCancellationID = nil
        scanTask?.cancel()
        searchTask?.cancel()
        commandTask?.cancel()
        Task { [weak self] in
            await priorCancel?.value
            guard let self else { return }
            await runner.cancel()
            if let cancelledBusyOperationID,
               busyOperationID == cancelledBusyOperationID {
                appendLog(localization.string("log.command.cancelled", defaultValue: "[System] 操作已被用户取消"), isError: true)
                finishBusyOperation(id: cancelledBusyOperationID)
            } else if cancelledBusyOperationID == nil,
                      busyOperationID == nil,
                      isBusy {
                isBusy = false
                currentOperationName = ""
                onStateChange?()
            }
            if let cancelledSearchOperationID,
               searchOperationID == cancelledSearchOperationID {
                finishSearchOperation(id: cancelledSearchOperationID)
            } else if cancelledSearchOperationID == nil,
                      searchOperationID == nil,
                      isSearching {
                isSearching = false
                onStateChange?()
            }
        }
    }
}
