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
    
    public init(
        runner: any HomebrewCommandRunning = HomebrewCommandRunner(),
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.runner = runner
        self.localization = localization

        if let customPath = UserDefaults.standard.string(forKey: "mactools.homebrew.customPath"),
           !customPath.isEmpty {
            if let validatedPath = HomebrewExecutableValidator.validatedPath(for: customPath) {
                self.brewPath = validatedPath
                self.isBrewAvailable = true
                return
            }
            UserDefaults.standard.removeObject(forKey: "mactools.homebrew.customPath")
        }

        if let path = discoverBrewPath() {
            self.brewPath = path
            self.isBrewAvailable = true
        }
    }
    
    public func updateCustomPath(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            UserDefaults.standard.removeObject(forKey: "mactools.homebrew.customPath")
            if let path = discoverBrewPath() {
                self.brewPath = path
                self.isBrewAvailable = true
            } else {
                self.brewPath = ""
                self.isBrewAvailable = false
            }
            onStateChange?()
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
    
    private func discoverBrewPath() -> String? {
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
                // 1. Load active Taps
                try await loadTaps()
                try Task.checkCancellation()

                // 2. Load installed packages (fast list first)
                try await loadInstalledPackagesFast()
                try Task.checkCancellation()

                // 3. Load outdated packages
                try await loadOutdatedPackages()
                try Task.checkCancellation()

                // 4. Load full package details in background (desc, homepage, etc.)
                try await loadPackageDetails()
                try Task.checkCancellation()

                appendLog(localization.string("log.scan.completed", defaultValue: "[System] 扫描完成。"))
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
    
    private func loadTaps() async throws {
        appendLog(localization.string("log.taps.loading", defaultValue: "[System] 正在获取已启用的软件源..."))
        let tempRunner = self.runner
        var outputLines: [String] = []
        
        _ = try await tempRunner.run(
            executable: brewPath,
            arguments: ["tap"],
            onOutput: { text in
                outputLines.append(text)
            },
            onError: { _ in }
        )
        try Task.checkCancellation()
        
        let rawOutput = outputLines.joined()
        let tapNames = rawOutput.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        
        taps = tapNames.map { BrewTap(name: $0) }
        appendLog(localization.format("log.taps.loaded", defaultValue: "[System] 获取到 %d 个软件源", taps.count))
    }
    
    private func loadInstalledPackagesFast() async throws {
        appendLog(localization.string("log.installed.loading", defaultValue: "[System] 正在获取已安装包列表..."))
        let tempRunner = self.runner
        
        var formulaChunks: [String] = []
        _ = try await tempRunner.run(
            executable: brewPath,
            arguments: ["list", "--formula", "--versions"],
            onOutput: { formulaChunks.append($0) },
            onError: { _ in }
        )
        try Task.checkCancellation()
        let formulaOutput = formulaChunks.joined()

        var caskChunks: [String] = []
        _ = try await tempRunner.run(
            executable: brewPath,
            arguments: ["list", "--cask", "--versions"],
            onOutput: { caskChunks.append($0) },
            onError: { _ in }
        )
        try Task.checkCancellation()
        let caskOutput = caskChunks.joined()
        
        var tempPackages: [BrewPackage] = []
        
        // Parse Formulae
        for line in formulaOutput.components(separatedBy: .newlines) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count >= 2 else { continue }
            let name = parts[0]
            let version = parts[1]
            tempPackages.append(BrewPackage(
                name: name,
                version: version,
                latestVersion: version,
                isCask: false,
                desc: "",
                homepage: "",
                isOutdated: false,
                isPinned: false
            ))
        }
        
        // Parse Casks
        for line in caskOutput.components(separatedBy: .newlines) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count >= 2 else { continue }
            let name = parts[0]
            let version = parts[1]
            tempPackages.append(BrewPackage(
                name: name,
                version: version,
                latestVersion: version,
                isCask: true,
                desc: "",
                homepage: "",
                isOutdated: false,
                isPinned: false
            ))
        }
        
        self.installedPackages = tempPackages.sorted { $0.name.lowercased() < $1.name.lowercased() }
        appendLog(localization.format("log.installed.loaded", defaultValue: "[System] 已加载 %d 个已安装包", installedPackages.count))
    }
    
    private func loadOutdatedPackages() async throws {
        appendLog(localization.string("log.outdated.loading", defaultValue: "[System] 正在获取待更新包列表..."))
        let tempRunner = self.runner
        var jsonChunks: [String] = []
        
        _ = try await tempRunner.run(
            executable: brewPath,
            arguments: ["outdated", "--json=v2"],
            onOutput: { jsonChunks.append($0) },
            onError: { _ in }
        )
        try Task.checkCancellation()
        let jsonOutput = jsonChunks.joined()
        
        guard let data = jsonOutput.data(using: .utf8) else { return }
        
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
        
        do {
            let response = try JSONDecoder().decode(OutdatedResponse.self, from: data)
            
            var tempOutdated: [BrewPackage] = []
            var outdatedIDs = Set<String>()
            var latestVersions: [String: String] = [:]
            var pinnedStatus: [String: Bool] = [:]
            
            for item in response.formulae {
                let package = BrewPackage(
                    name: item.name,
                    version: item.installed_versions.first ?? "",
                    latestVersion: item.current_version,
                    isCask: false,
                    desc: "",
                    homepage: "",
                    isOutdated: true,
                    isPinned: item.pinned
                )
                outdatedIDs.insert(package.id)
                latestVersions[package.id] = item.current_version
                pinnedStatus[package.id] = item.pinned
                tempOutdated.append(package)
            }
            
            for item in response.casks {
                let package = BrewPackage(
                    name: item.name,
                    version: item.installed_versions.first ?? "",
                    latestVersion: item.current_version,
                    isCask: true,
                    desc: "",
                    homepage: "",
                    isOutdated: true,
                    isPinned: false
                )
                outdatedIDs.insert(package.id)
                latestVersions[package.id] = item.current_version
                tempOutdated.append(package)
            }
            
            self.outdatedPackages = tempOutdated.sorted { $0.name.lowercased() < $1.name.lowercased() }
            
            self.installedPackages = self.installedPackages.map { pkg in
                let isOutdated = outdatedIDs.contains(pkg.id)
                let latestVer = latestVersions[pkg.id] ?? pkg.version
                let isPinned = pinnedStatus[pkg.id] ?? pkg.isPinned
                return BrewPackage(
                    name: pkg.name,
                    version: pkg.version,
                    latestVersion: latestVer,
                    isCask: pkg.isCask,
                    desc: pkg.desc,
                    homepage: pkg.homepage,
                    isOutdated: isOutdated,
                    isPinned: isPinned,
                    dependencies: pkg.dependencies
                )
            }
            
            appendLog(localization.format("log.outdated.loaded", defaultValue: "[System] 获取到 %d 个待更新包", outdatedPackages.count))
        } catch {
            appendLog(localization.format(
                "log.outdated.parseFailed",
                defaultValue: "[System] 解析待更新包失败：%@",
                error.localizedDescription
            ), isError: true)
        }
    }
    
    private func loadPackageDetails() async throws {
        appendLog(localization.string("log.details.loading", defaultValue: "[System] 正在加载包详细元数据..."))
        let tempRunner = self.runner
        var jsonChunks: [String] = []
        
        _ = try await tempRunner.run(
            executable: brewPath,
            arguments: ["info", "--json=v2", "--installed"],
            onOutput: { jsonChunks.append($0) },
            onError: { _ in }
        )
        let jsonOutput = jsonChunks.joined()
        
        guard let data = jsonOutput.data(using: .utf8) else { return }
        
        struct BrewInfoResponse: Codable {
            let formulae: [FormulaInfo]
            let casks: [CaskInfo]
        }
        struct FormulaInfo: Codable {
            let name: String
            let desc: String?
            let homepage: String?
            let dependencies: [String]?
        }
        struct CaskInfo: Codable {
            let token: String
            let name: [String]?
            let desc: String?
            let homepage: String?
        }
        
        do {
            let response = try JSONDecoder().decode(BrewInfoResponse.self, from: data)
            
            var details: [String: (desc: String, homepage: String, deps: [String])] = [:]
            for item in response.formulae {
                details["formula:\(item.name)"] = (
                    desc: item.desc ?? "",
                    homepage: item.homepage ?? "",
                    deps: item.dependencies ?? []
                )
            }
            for item in response.casks {
                details["cask:\(item.token)"] = (
                    desc: item.desc ?? (item.name?.first ?? ""),
                    homepage: item.homepage ?? "",
                    deps: []
                )
            }
            
            self.installedPackages = self.installedPackages.map { pkg in
                if let detail = details[pkg.id] {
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
                }
                return pkg
            }
            
            self.outdatedPackages = self.outdatedPackages.map { pkg in
                if let detail = details[pkg.id] {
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
                }
                return pkg
            }
            
            appendLog(localization.string("log.details.loaded", defaultValue: "[System] 包详细元数据加载完成"))
        } catch {
            appendLog(localization.format(
                "log.details.parseFailed",
                defaultValue: "[System] 解析详细元数据失败：%@",
                error.localizedDescription
            ), isError: true)
        }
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
        let previousTask = searchTask
        previousTask?.cancel()
        searchQuery = trimmed
        isSearching = true
        searchResults.removeAll()
        let operationID = UUID()
        searchOperationID = operationID
        let tempRunner = self.runner
        let shouldCancelRunner = hadInFlightSearch && !isBusy
        let priorCancel = pendingSearchCancellationTask
        pendingSearchCancellationTask = nil
        pendingSearchCancellationID = nil
        searchTask = Task { [weak self] in
            await priorCancel?.value
            guard let self, !Task.isCancelled, self.searchOperationID == operationID else { return }
            if shouldCancelRunner, !self.isBusy {
                await tempRunner.cancel()
            }
            guard !Task.isCancelled, self.searchOperationID == operationID else { return }
            defer {
                self.finishSearchOperation(id: operationID)
            }
            do {
                var formulaChunks: [String] = []
                _ = try await tempRunner.run(
                    executable: self.brewPath,
                    arguments: ["search", "--formula", trimmed],
                    onOutput: { formulaChunks.append($0) },
                    onError: { _ in }
                )
                try Task.checkCancellation()
                guard self.searchOperationID == operationID else { return }
                let formulaOutput = formulaChunks.joined()

                var caskChunks: [String] = []
                _ = try await tempRunner.run(
                    executable: self.brewPath,
                    arguments: ["search", "--cask", trimmed],
                    onOutput: { caskChunks.append($0) },
                    onError: { _ in }
                )
                try Task.checkCancellation()
                guard self.searchOperationID == operationID else { return }
                let caskOutput = caskChunks.joined()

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
