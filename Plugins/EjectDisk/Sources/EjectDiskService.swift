import AppKit
import DiskArbitration
import Foundation

struct EjectableVolume: Equatable, Sendable {
    let mountURLs: [URL]
    let name: String
    let deviceIdentifier: String?
    let isLocal: Bool?

    init(
        mountURL: URL,
        name: String,
        deviceIdentifier: String? = nil,
        isLocal: Bool? = true
    ) {
        self.mountURLs = [mountURL]
        self.name = name
        self.deviceIdentifier = deviceIdentifier
        self.isLocal = isLocal
    }

    init(
        mountURLs: [URL],
        name: String,
        deviceIdentifier: String?,
        isLocal: Bool?
    ) {
        self.mountURLs = mountURLs
        self.name = name
        self.deviceIdentifier = deviceIdentifier
        self.isLocal = isLocal
    }

    var id: String {
        deviceIdentifier ?? mountURLs.first?.standardizedFileURL.path ?? name
    }
}

enum EjectDiskService {
    private static let volumeResourceKeys: Set<URLResourceKey> = [
        .volumeLocalizedNameKey,
        .volumeNameKey,
        .volumeIsInternalKey,
        .volumeIsRemovableKey,
        .volumeIsEjectableKey,
        .volumeIsLocalKey,
        .volumeIsBrowsableKey
    ]

    static func discoverMountedEjectableVolumes() async throws -> [EjectableVolume] {
        let worker = Task.detached(priority: .userInitiated) { () throws -> [EjectableVolume] in
            guard let mountedURLs = FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: Array(volumeResourceKeys),
                options: [.skipHiddenVolumes]
            ) else {
                throw EjectDiskServiceError.volumeEnumerationFailed
            }

            let diskArbitrationSession = DASessionCreate(kCFAllocatorDefault)
            var volumes: [EjectableVolume] = []
            for url in mountedURLs {
                try Task.checkCancellation()
                guard let values = try? url.resourceValues(forKeys: volumeResourceKeys) else {
                    continue
                }

                var isRemovable = ObjCBool(false)
                var isWritable = ObjCBool(false)
                var isUnmountable = ObjCBool(false)
                let hasFileSystemInfo = NSWorkspace.shared.getFileSystemInfo(
                    forPath: url.path,
                    isRemovable: &isRemovable,
                    isWritable: &isWritable,
                    isUnmountable: &isUnmountable,
                    description: nil,
                    type: nil
                )
                guard shouldOfferEject(
                    mountPath: url.path,
                    isInternal: values.volumeIsInternal,
                    isRemovable: values.volumeIsRemovable == true || isRemovable.boolValue,
                    isEjectable: values.volumeIsEjectable,
                    isLocal: values.volumeIsLocal,
                    isUnmountable: hasFileSystemInfo && isUnmountable.boolValue,
                    isBrowsable: values.volumeIsBrowsable
                ) else {
                    continue
                }

                let name = values.volumeLocalizedName
                    ?? values.volumeName
                    ?? FileManager.default.displayName(atPath: url.path)
                volumes.append(EjectableVolume(
                    mountURL: url,
                    name: name,
                    deviceIdentifier: wholeDiskIdentifier(
                        for: url,
                        session: diskArbitrationSession
                    ),
                    isLocal: values.volumeIsLocal
                ))
            }
            return deduplicate(volumes)
        }

        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    static func shouldOfferEject(
        mountPath: String,
        isInternal: Bool?,
        isRemovable: Bool?,
        isEjectable: Bool?,
        isLocal: Bool?,
        isUnmountable: Bool,
        isBrowsable: Bool? = true
    ) -> Bool {
        guard mountPath != "/", isBrowsable != false else {
            return false
        }

        // Fixed external drives are often neither removable nor mechanically
        // ejectable. Finder still offers eject when the filesystem is unmountable.
        if isRemovable == true || isEjectable == true {
            return true
        }
        if isLocal == false {
            return isUnmountable
        }
        if isInternal == false {
            return true
        }
        return isInternal == nil && isUnmountable
    }

    static func deduplicate(_ volumes: [EjectableVolume]) -> [EjectableVolume] {
        var result: [EjectableVolume] = []
        var indexByID: [String: Int] = [:]

        for volume in volumes {
            guard let existingIndex = indexByID[volume.id] else {
                indexByID[volume.id] = result.count
                result.append(volume)
                continue
            }

            let existing = result[existingIndex]
            let knownPaths = Set(existing.mountURLs.map { $0.standardizedFileURL.path })
            let additionalURLs = volume.mountURLs.filter {
                !knownPaths.contains($0.standardizedFileURL.path)
            }
            result[existingIndex] = EjectableVolume(
                mountURLs: existing.mountURLs + additionalURLs,
                name: existing.name,
                deviceIdentifier: existing.deviceIdentifier,
                isLocal: existing.isLocal
            )
        }

        return result
    }

    static func eject(_ volume: EjectableVolume) async throws {
        try await eject(
            volume,
            mountedVolumePaths: currentMountedVolumePaths,
            unmountAndEject: defaultUnmountAndEject,
            unmountVolume: defaultUnmountVolume,
            runDiskutil: defaultRunDiskutil
        )
    }

    static func eject(
        _ volume: EjectableVolume,
        mountedVolumePaths: @escaping @Sendable () -> Set<String>?,
        unmountAndEject: @escaping @Sendable (URL) async throws -> Void,
        unmountVolume: @escaping @Sendable (URL) async throws -> Void,
        runDiskutil: @escaping @Sendable ([String]) async throws -> DiskutilResult
    ) async throws {
        try Task.checkCancellation()
        guard !volume.mountURLs.isEmpty else {
            throw EjectDiskServiceError.missingMountPoint
        }

        let targetURLs: [URL]
        if let initialMounted = mountedVolumePaths() {
            let currentlyMounted = volume.mountURLs.filter {
                initialMounted.contains($0.standardizedFileURL.path)
            }
            guard !currentlyMounted.isEmpty else {
                return
            }
            targetURLs = currentlyMounted
        } else {
            targetURLs = volume.mountURLs
        }

        for (index, mountURL) in targetURLs.enumerated() {
            try Task.checkCancellation()
            if index > 0,
               let currentMounted = mountedVolumePaths(),
               !currentMounted.contains(mountURL.standardizedFileURL.path) {
                continue
            }

            do {
                try await unmountAndEject(mountURL)
            } catch {
                if error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                }

                if let currentMounted = mountedVolumePaths(),
                   !currentMounted.contains(mountURL.standardizedFileURL.path) {
                    continue
                }

                if volume.isLocal == false {
                    do {
                        try await unmountVolume(mountURL)
                    } catch let fallbackError {
                        if fallbackError is CancellationError || Task.isCancelled {
                            throw CancellationError()
                        }
                        if let currentMounted = mountedVolumePaths(),
                           !currentMounted.contains(mountURL.standardizedFileURL.path) {
                            continue
                        }
                        throw EjectDiskServiceError.ejectFailed(
                            primaryError: error.localizedDescription,
                            fallbackError: fallbackError.localizedDescription
                        )
                    }
                    continue
                }

                let result: DiskutilResult
                do {
                    result = try await runDiskutil(["eject", mountURL.path])
                } catch let fallbackError {
                    if fallbackError is CancellationError || Task.isCancelled {
                        throw CancellationError()
                    }
                    if let currentMounted = mountedVolumePaths(),
                       !currentMounted.contains(mountURL.standardizedFileURL.path) {
                        continue
                    }
                    throw EjectDiskServiceError.ejectFailed(
                        primaryError: error.localizedDescription,
                        fallbackError: fallbackError.localizedDescription
                    )
                }

                guard result.succeeded else {
                    throw EjectDiskServiceError.ejectFailed(
                        primaryError: error.localizedDescription,
                        fallbackError: result.failureDescription(primaryError: error.localizedDescription)
                    )
                }
            }
        }
    }

    static func runProcess(
        executableURL: URL,
        arguments: [String]
    ) async throws -> DiskutilResult {
        try Task.checkCancellation()
        let processBox = LockedProcessBox()

        return try await withTaskCancellationHandler {
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments

            let standardOutput = Pipe()
            let standardError = Pipe()
            process.standardOutput = standardOutput
            process.standardError = standardError

            let exitStream = AsyncStream<Void>.makeStream()
            process.terminationHandler = { _ in
                exitStream.continuation.yield()
                exitStream.continuation.finish()
            }

            do {
                try processBox.launch(process)
            } catch {
                process.terminationHandler = nil
                exitStream.continuation.finish()
                throw error
            }
            defer {
                processBox.clear()
            }

            async let outputData = drainPipe(standardOutput)
            async let errorData = drainPipe(standardError)

            var exitIterator = exitStream.stream.makeAsyncIterator()
            _ = await exitIterator.next()

            let (stdout, stderr) = await (outputData, errorData)
            if processBox.isCancelled || Task.isCancelled {
                throw CancellationError()
            }

            return DiskutilResult(
                terminationStatus: process.terminationStatus,
                terminationReason: process.terminationReason,
                standardOutput: stdout,
                standardError: stderr
            )
        } onCancel: {
            processBox.cancel()
        }
    }

    private static func drainPipe(_ pipe: Pipe) async -> Data {
        let handle = pipe.fileHandleForReading
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: (try? handle.readToEnd()) ?? Data())
            }
        }
    }

    private static func wholeDiskIdentifier(
        for url: URL,
        session: DASession?
    ) -> String? {
        guard
            let session,
            let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL)
        else {
            return nil
        }

        let wholeDisk = DADiskCopyWholeDisk(disk) ?? disk
        guard let bsdName = DADiskGetBSDName(wholeDisk) else {
            return nil
        }
        return String(cString: bsdName)
    }

    private static func currentMountedVolumePaths() -> Set<String>? {
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        ) else {
            return nil
        }
        return Set(urls.map { $0.standardizedFileURL.path })
    }

    private static func defaultUnmountAndEject(at url: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            try NSWorkspace.shared.unmountAndEjectDevice(at: url)
        }.value
    }

    private static func defaultUnmountVolume(at url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            FileManager.default.unmountVolume(at: url, options: []) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    private static func defaultRunDiskutil(arguments: [String]) async throws -> DiskutilResult {
        try await runProcess(
            executableURL: URL(fileURLWithPath: "/usr/sbin/diskutil"),
            arguments: arguments
        )
    }
}

struct DiskutilResult: Equatable, Sendable {
    let terminationStatus: Int32
    let terminationReason: Process.TerminationReason
    let standardOutput: Data
    let standardError: Data

    init(
        terminationStatus: Int32,
        terminationReason: Process.TerminationReason = .exit,
        standardOutput: Data = Data(),
        standardError: Data = Data()
    ) {
        self.terminationStatus = terminationStatus
        self.terminationReason = terminationReason
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    var succeeded: Bool {
        terminationReason == .exit && terminationStatus == 0
    }

    var errorOutput: String {
        let error = String(data: standardError, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !error.isEmpty {
            return error
        }
        return String(data: standardOutput, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var processFailureSummary: String {
        switch terminationReason {
        case .exit:
            return "diskutil exited with status \(terminationStatus)"
        case .uncaughtSignal:
            return "diskutil terminated by signal \(terminationStatus)"
        @unknown default:
            return "diskutil failed with status \(terminationStatus)"
        }
    }

    func failureDescription(primaryError: String) -> String {
        let output = errorOutput
        if !output.isEmpty {
            return output
        }
        let trimmedPrimary = primaryError.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrimary.isEmpty {
            return processFailureSummary
        }
        return "\(trimmedPrimary) (\(processFailureSummary))"
    }
}

enum EjectDiskServiceError: LocalizedError, Equatable {
    case volumeEnumerationFailed
    case missingMountPoint
    case ejectFailed(primaryError: String, fallbackError: String)

    var errorDescription: String? {
        switch self {
        case .volumeEnumerationFailed:
            return "Unable to enumerate mounted volumes"
        case .missingMountPoint:
            return "No mount point available for volume"
        case let .ejectFailed(primaryError, fallbackError):
            let trimmedFallback = fallbackError.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFallback.isEmpty {
                return trimmedFallback
            }
            let trimmedPrimary = primaryError.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPrimary.isEmpty {
                return trimmedPrimary
            }
            return "Eject failed"
        }
    }
}

private final class LockedProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func launch(_ process: Process) throws {
        try lock.withLock {
            guard !cancelled else {
                throw CancellationError()
            }
            try process.run()
            self.process = process
        }
    }

    func clear() {
        lock.withLock {
            self.process = nil
        }
    }

    func cancel() {
        let runningProcess: Process? = lock.withLock {
            cancelled = true
            return process
        }
        if let runningProcess, runningProcess.isRunning {
            runningProcess.terminate()
        }
    }
}
