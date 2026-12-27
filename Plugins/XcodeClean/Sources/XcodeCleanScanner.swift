import Darwin
import Foundation
import MacToolsFileSystem
import MacToolsPluginKit

typealias XcodeCleanScanProgressHandler = @Sendable (XcodeCleanScanLogMessage) async -> Void

protocol XcodeCleanScanning: Sendable {
    func scan(
        categories: Set<XcodeCleanCategory>,
        progress: XcodeCleanScanProgressHandler
    ) async throws -> XcodeCleanScanResult
}

extension XcodeCleanScanning {
    func scan(categories: Set<XcodeCleanCategory>) async throws -> XcodeCleanScanResult {
        try await scan(categories: categories, progress: { _ in })
    }
}

protocol XcodeCleanFileSystemProviding: Sendable {
    func expandPathPattern(_ pattern: String) throws -> [String]
    func sizeOfItem(at path: String) throws -> Int64
    func sizeOfItem(at path: String, isCancelled: @Sendable () -> Bool) throws -> Int64
    func itemExists(at path: String) -> Bool
    func removeItem(at path: String) throws
}

extension XcodeCleanFileSystemProviding {
    func sizeOfItem(at path: String, isCancelled: @Sendable () -> Bool) throws -> Int64 {
        if isCancelled() { throw CancellationError() }
        return try sizeOfItem(at: path)
    }
}

struct LocalXcodeCleanFileSystem: XcodeCleanFileSystemProviding, @unchecked Sendable {
    private let fileManager: FileManager
    private let homeDirectory: String

    init(
        fileManager: FileManager = .default,
        homeDirectory: String = NSHomeDirectory()
    ) {
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory
    }

    func expandPathPattern(_ pattern: String) throws -> [String] {
        let expanded = expandHome(in: pattern)
        guard Self.containsGlob(expanded) else {
            return itemExists(at: expanded) ? [expanded] : []
        }
        return try Self.globPaths(matching: expanded).sorted()
    }

    func sizeOfItem(at path: String) throws -> Int64 {
        try sizeOfItem(at: path, isCancelled: { Task.isCancelled })
    }

    func sizeOfItem(at path: String, isCancelled: @Sendable () -> Bool) throws -> Int64 {
        if isCancelled() || Task.isCancelled { throw CancellationError() }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attributes = try fileManager.attributesOfItem(atPath: path)
            return Int64((attributes[.size] as? NSNumber)?.int64Value ?? 0)
        }

        var directoryPath = path
        while directoryPath.count > 1 && directoryPath.hasSuffix("/") { directoryPath.removeLast() }
        var rootStatus = stat()
        guard lstat(directoryPath, &rootStatus) == 0,
              rootStatus.st_mode & S_IFMT == S_IFDIR,
              rootStatus.st_flags & UInt32(SF_DATALESS) == 0 else { return 0 }
        // Resolve system path aliases once, after rejecting a symlink at the scan root.
        // The reader also refuses symlinks during traversal.
        guard let resolved = realpath(directoryPath, nil) else { return 0 }
        let root = String(cString: resolved)
        free(resolved)
        var status = stat()
        guard lstat(root, &status) == 0, status.st_flags & UInt32(SF_DATALESS) == 0 else { return 0 }
        var total: Int64 = 0
        var countedHardLinks: Set<HardLinkKey> = []
        var directories = [root]
        while let directory = directories.popLast() {
            if isCancelled() || Task.isCancelled { throw CancellationError() }
            do {
                try FileSystemDirectoryReader.readBatches(
                    path: directory,
                    cancelled: { isCancelled() || Task.isCancelled }
                ) { batch in
                    for entry in batch.entries {
                        if entry.fileType == .symlink { continue }
                        if entry.fileType == .directory {
                            guard (entry.flags ?? 0) & UInt32(SF_DATALESS) == 0,
                                  let bytes = entry.nameBytes,
                                  let name = bytes.withUnsafeBytes({ String(bytes: $0.dropLast(), encoding: .utf8) }),
                                  name != ".", name != "..", !name.contains("/") else { continue }
                            let child = directory == "/" ? "/" + name : directory + "/" + name
                            directories.append(child)
                        } else {
                            // Hard links are deduped by (devid, fileID) matching DiskCleanDirectoryTreeWalker.
                            if (entry.linkCount ?? 0) > 1,
                               let devid = entry.devid,
                               let fileID = entry.fileID {
                                guard countedHardLinks.insert(HardLinkKey(devid: devid, fileID: fileID)).inserted else {
                                    continue
                                }
                            }
                            total += max(entry.dataLength ?? 0, 0)
                        }
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Like FileManager's enumerator, retain readable content when a child fails.
                continue
            }
        }
        return total
    }

    private struct HardLinkKey: Hashable {
        let devid: UInt64
        let fileID: UInt64
    }

    func itemExists(at path: String) -> Bool {
        if fileManager.fileExists(atPath: path) {
            return true
        }
        let attributes = try? fileManager.attributesOfItem(atPath: path)
        return (attributes?[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    func removeItem(at path: String) throws {
        guard itemExists(at: path) else { return }
        try fileManager.removeItem(atPath: path)
    }

    private func expandHome(in pattern: String) -> String {
        if pattern == "~" {
            return homeDirectory
        }
        if pattern.hasPrefix("~/") {
            return homeDirectory + String(pattern.dropFirst())
        }
        return pattern
    }

    private static func containsGlob(_ pattern: String) -> Bool {
        pattern.contains { "*?[".contains($0) }
    }

    private static func globPaths(matching pattern: String) throws -> [String] {
        var result = glob_t()
        defer { globfree(&result) }

        let status = pattern.withCString { glob($0, 0, nil, &result) }
        if status == GLOB_NOMATCH {
            return []
        }
        guard status == 0 else {
            throw XcodeCleanFileSystemError.globFailed(pattern: pattern, status: status)
        }
        guard let pathv = result.gl_pathv else { return [] }

        return (0..<Int(result.gl_pathc)).compactMap { index in
            guard let cString = pathv[index] else { return nil }
            return String(cString: cString)
        }
    }
}

enum XcodeCleanFileSystemError: LocalizedError {
    case globFailed(pattern: String, status: Int32)

    var errorDescription: String? {
        errorDescription()
    }

    func errorDescription(localization: PluginLocalization = PluginLocalization(bundle: .main)) -> String {
        switch self {
        case let .globFailed(pattern, status):
            return localization.format(
                "fileSystemError.globFailed",
                defaultValue: "无法展开路径 %@（glob 状态 %d）",
                pattern,
                status
            )
        }
    }
}

struct XcodeCleanScanner: XcodeCleanScanning {
    private static let maxConcurrentSizing = 4
    let ruleCatalog: XcodeCleanRuleCatalog
    let fileSystem: XcodeCleanFileSystemProviding
    let allowedRoots: [String]
    let now: @Sendable () -> Date
    let localization: PluginLocalization

    init(
        ruleCatalog: XcodeCleanRuleCatalog = .defaultCatalog,
        fileSystem: XcodeCleanFileSystemProviding = LocalXcodeCleanFileSystem(),
        allowedRoots: [String]? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.ruleCatalog = ruleCatalog
        self.fileSystem = fileSystem
        self.allowedRoots = (allowedRoots ?? Self.defaultAllowedRoots()).map { Self.ensureTrailingSlash($0) }
        self.now = now
        self.localization = localization
    }

    func scan(
        categories: Set<XcodeCleanCategory>,
        progress: XcodeCleanScanProgressHandler
    ) async throws -> XcodeCleanScanResult {
        var candidates: [XcodeCleanCandidate] = []

        for category in XcodeCleanCategory.allCases where categories.contains(category) {
            try Task.checkCancellation()

            await progress(
                XcodeCleanScanLogMessage(
                    text: localization.format(
                        "scanLog.category",
                        defaultValue: "扫描分类：%@",
                        category.title(localization: localization)
                    ),
                    tone: .info
                )
            )

            for rule in ruleCatalog.rules(for: category) {
                try Task.checkCancellation()

                for pattern in rule.pathPatterns {
                    try Task.checkCancellation()
                    let matches = (try? fileSystem.expandPathPattern(pattern)) ?? []
                    await progress(
                        XcodeCleanScanLogMessage(
                            text: localization.format(
                                "scanLog.expanded",
                                defaultValue: "展开 %@ → %d 项",
                                pattern,
                                matches.count
                            ),
                            tone: matches.isEmpty ? .info : .success
                        )
                    )

                    let statuses = matches.map { safetyStatus(for: $0) }
                    let patternCandidates = try await collectCandidates(
                        matches: matches,
                        statuses: statuses,
                        ruleID: rule.id,
                        category: category,
                        progress: progress
                    )
                    candidates.append(contentsOf: patternCandidates)
                }
            }
        }

        let cleanable = candidates.filter { $0.safety.isCleanable }
        await progress(
            XcodeCleanScanLogMessage(
                text: localization.format(
                    "scanLog.completed",
                    defaultValue: "扫描完成：%d 项，%d 项可清理",
                    candidates.count,
                    cleanable.count
                ),
                tone: .success
            )
        )

        return XcodeCleanScanResult(
            categories: categories,
            candidates: candidates,
            scannedAt: now()
        )
    }

    private func collectCandidates(
        matches: [String],
        statuses: [XcodeCleanSafetyStatus],
        ruleID: String,
        category: XcodeCleanCategory,
        progress: XcodeCleanScanProgressHandler
    ) async throws -> [XcodeCleanCandidate] {
        var readySizes: [Int64?] = Array(repeating: nil, count: matches.count)
        var cleanableIndices: [Int] = []
        for index in matches.indices {
            if statuses[index].isCleanable {
                cleanableIndices.append(index)
            } else {
                readySizes[index] = 0
            }
        }

        var candidates: [XcodeCleanCandidate] = []
        candidates.reserveCapacity(matches.count)
        var nextEmitIndex = 0

        try await emitReadyCandidates(
            from: &nextEmitIndex,
            matches: matches,
            statuses: statuses,
            readySizes: readySizes,
            ruleID: ruleID,
            category: category,
            into: &candidates,
            progress: progress
        )
        guard !cleanableIndices.isEmpty else { return candidates }

        try Task.checkCancellation()
        let fs = fileSystem
        try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
            var nextCursor = 0
            let initialCount = min(Self.maxConcurrentSizing, cleanableIndices.count)
            while nextCursor < initialCount {
                try Task.checkCancellation()
                let idx = cleanableIndices[nextCursor]
                nextCursor += 1
                Self.addSizingTask(to: &group, index: idx, path: matches[idx], fileSystem: fs)
            }

            while let (idx, size) = try await group.next() {
                readySizes[idx] = size
                if nextCursor < cleanableIndices.count {
                    try Task.checkCancellation()
                    let nextIdx = cleanableIndices[nextCursor]
                    nextCursor += 1
                    Self.addSizingTask(to: &group, index: nextIdx, path: matches[nextIdx], fileSystem: fs)
                }
                try await emitReadyCandidates(
                    from: &nextEmitIndex,
                    matches: matches,
                    statuses: statuses,
                    readySizes: readySizes,
                    ruleID: ruleID,
                    category: category,
                    into: &candidates,
                    progress: progress
                )
            }
        }
        try Task.checkCancellation()
        return candidates
    }

    private func emitReadyCandidates(
        from nextEmitIndex: inout Int,
        matches: [String],
        statuses: [XcodeCleanSafetyStatus],
        readySizes: [Int64?],
        ruleID: String,
        category: XcodeCleanCategory,
        into candidates: inout [XcodeCleanCandidate],
        progress: XcodeCleanScanProgressHandler
    ) async throws {
        while nextEmitIndex < matches.count, let size = readySizes[nextEmitIndex] {
            try Task.checkCancellation()
            let candidate = XcodeCleanCandidate(
                id: "\(ruleID)::\(matches[nextEmitIndex])",
                category: category,
                path: matches[nextEmitIndex],
                sizeBytes: size,
                safety: statuses[nextEmitIndex]
            )
            candidates.append(candidate)
            await progress(logMessage(for: candidate))
            nextEmitIndex += 1
        }
    }

    private static func addSizingTask(
        to group: inout ThrowingTaskGroup<(Int, Int64), Error>,
        index: Int,
        path: String,
        fileSystem: XcodeCleanFileSystemProviding
    ) {
        group.addTask {
            if Task.isCancelled { throw CancellationError() }
            let cancellation = SizingCancellationFlag()
            let size = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int64, Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        if cancellation.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        do {
                            let measured = try fileSystem.sizeOfItem(at: path, isCancelled: { cancellation.isCancelled })
                            continuation.resume(returning: measured)
                        } catch is CancellationError {
                            continuation.resume(throwing: CancellationError())
                        } catch {
                            if cancellation.isCancelled {
                                continuation.resume(throwing: CancellationError())
                            } else {
                                continuation.resume(returning: 0)
                            }
                        }
                    }
                }
            } onCancel: {
                cancellation.cancel()
            }
            if Task.isCancelled { throw CancellationError() }
            return (index, size)
        }
    }

    private func safetyStatus(for path: String) -> XcodeCleanSafetyStatus {
        if !fileSystem.itemExists(at: path) {
            return .missing
        }
        if !isPathAllowed(path) {
            return .outsideAllowedRoot
        }
        return .allowed
    }

    private func isPathAllowed(_ path: String) -> Bool {
        let normalized = path.hasSuffix("/") ? path : path
        return allowedRoots.contains { normalized.hasPrefix($0) }
    }

    private func logMessage(for candidate: XcodeCleanCandidate) -> XcodeCleanScanLogMessage {
        switch candidate.safety {
        case .allowed:
            return XcodeCleanScanLogMessage(
                text: localization.format("scanLog.candidate.allowed", defaultValue: "可清理：%@", candidate.path),
                tone: .success
            )
        case .outsideAllowedRoot:
            return XcodeCleanScanLogMessage(
                text: localization.format(
                    "scanLog.candidate.outsideAllowedRoot",
                    defaultValue: "越界拒绝：%@",
                    candidate.path
                ),
                tone: .warning
            )
        case .xcodeRunning:
            return XcodeCleanScanLogMessage(
                text: localization.format("scanLog.candidate.xcodeRunning", defaultValue: "Xcode 运行中：%@", candidate.path),
                tone: .warning
            )
        case .missing:
            return XcodeCleanScanLogMessage(
                text: localization.format("scanLog.candidate.missing", defaultValue: "已不存在：%@", candidate.path),
                tone: .info
            )
        }
    }

    private static func defaultAllowedRoots() -> [String] {
        let home = NSHomeDirectory()
        return XcodeCleanRuleCatalog.allowedRootPrefixes.map { prefix in
            prefix.hasPrefix("~/") ? home + String(prefix.dropFirst()) : prefix
        }
    }

    private static func ensureTrailingSlash(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }
}

private final class SizingCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}
