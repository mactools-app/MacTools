import AppKit
import Combine
import Darwin
import DiskArbitration
import FinderSync
import OSLog

final class RightClickVolumeMonitor {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools.right-click.finder-sync",
        category: "RightClickVolumeMonitor"
    )
    private static let root = URL(fileURLWithPath: "/", isDirectory: true)
    private let queue = DispatchQueue(label: "RightClickVolumeMonitor", qos: .utility)
    private var subscription: AnyCancellable?

    func start() {
        let controller = FIFinderSyncController.default()
        if controller.directoryURLs.isEmpty {
            controller.directoryURLs = [Self.root]
        }
        let center = NSWorkspace.shared.notificationCenter
        let events = [
            NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification
        ]
        subscription = Publishers.MergeMany(events.map { center.publisher(for: $0) })
            .map { _ in DispatchQueue.SchedulerTimeType.Stride.milliseconds(200) }
            .prepend(.zero)
            .map { [queue] delay in
                Self.refresh(on: queue, after: delay)
                    .receive(on: DispatchQueue.main)
            }
            // A new event cancels both the debounce and any pending retry.
            .switchToLatest()
            .sink { directories in
                guard controller.directoryURLs != directories else { return }
                controller.directoryURLs = directories
                Self.logger.info("Monitoring \(directories.count - 1) external volumes")
            }
    }

    struct Scan {
        let directories: Set<URL>?
        let needsRetry: Bool
    }

    static func refresh(
        on queue: DispatchQueue,
        after delay: DispatchQueue.SchedulerTimeType.Stride,
        retries: ArraySlice<DispatchQueue.SchedulerTimeType.Stride> = [
            .milliseconds(500), .seconds(1), .seconds(2)
        ],
        scan: @escaping () -> Scan = monitoredDirectories
    ) -> AnyPublisher<Set<URL>, Never> {
        Just(())
            .delay(for: delay, scheduler: queue)
            .flatMap { _ -> AnyPublisher<Set<URL>, Never> in
                let result = scan()
                let current = result.directories.publisher
                guard result.needsRetry, let next = retries.first else {
                    return current.eraseToAnyPublisher()
                }
                // Publish available drives immediately while the remaining metadata settles.
                return current.append(refresh(
                    on: queue, after: next, retries: retries.dropFirst(), scan: scan
                )).eraseToAnyPublisher()
            }
            .eraseToAnyPublisher()
    }

    private static func monitoredDirectories() -> Scan {
        guard let mounts = mountedFilesystems(), let session = DASessionCreate(nil) else {
            logger.error("Unable to enumerate mounted volumes or open Disk Arbitration")
            return Scan(directories: nil, needsRetry: false)
        }

        var directories: Set<URL> = [root]
        var unavailable = 0
        for mount in mounts {
            let path = mountString(mount.f_mntonname)
            let source = mountString(mount.f_mntfromname)
            guard RightClickVolumePolicy.isCandidate(flags: mount.f_flags, path: path, source: source) else {
                continue
            }

            // Look up the BSD device without resolving the mount path through the filesystem.
            guard let disk = DADiskCreateFromBSDName(nil, session, source),
                  let info = DADiskCopyDescription(disk) as? [String: Any] else {
                unavailable += 1
                continue
            }
            switch RightClickVolumePolicy.decision(
                deviceProtocol: info[kDADiskDescriptionDeviceProtocolKey as String] as? String,
                internalDevice: info[kDADiskDescriptionDeviceInternalKey as String] as? Bool,
                removable: info[kDADiskDescriptionMediaRemovableKey as String] as? Bool
            ) {
            case .include:
                directories.insert(URL(fileURLWithPath: path, isDirectory: true))
            case .exclude:
                continue
            case .retry:
                unavailable += 1
            }
        }
        if unavailable > 0 {
            logger.warning("Unable to inspect \(unavailable) mounted volumes")
        }
        return Scan(directories: directories, needsRetry: unavailable > 0)
    }

    private static func mountString<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    // Read cached kernel mount records only. Prefetching URL properties can block on offline shares.
    private static func mountedFilesystems() -> ArraySlice<statfs>? {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count >= 0 else { return nil }
        // Leave room for mounts arriving between the count and snapshot calls.
        var rows = Array(repeating: statfs(), count: Int(count) + 8)
        let size = rows.count * MemoryLayout<statfs>.stride
        guard let bytes = Int32(exactly: size) else { return nil }
        let written = getfsstat(&rows, bytes, MNT_NOWAIT)
        guard written >= 0 else { return nil }
        return rows.prefix(Int(written))
    }
}
