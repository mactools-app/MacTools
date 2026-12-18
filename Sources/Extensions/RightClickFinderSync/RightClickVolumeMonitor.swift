import AppKit
import Combine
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
        controller.directoryURLs = [Self.root]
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
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsInternalKey, .volumeIsBrowsableKey]
        guard let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes
        ), let session = DASessionCreate(nil) else {
            logger.error("Unable to enumerate mounted volumes or open Disk Arbitration")
            return Scan(directories: nil, needsRetry: true)
        }

        var directories: Set<URL> = [root]
        var unavailable = 0
        for url in volumes where url.path.hasPrefix("/Volumes/") {
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.volumeIsLocal != nil, values.volumeIsInternal != nil,
                      values.volumeIsBrowsable != nil else {
                    unavailable += 1
                    continue
                }
                guard RightClickVolumePolicy.isCandidate(
                    url, local: values.volumeIsLocal, internalVolume: values.volumeIsInternal,
                    browsable: values.volumeIsBrowsable
                ) else { continue }
                guard let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL),
                      let info = DADiskCopyDescription(disk) as? [String: Any],
                      let internalDevice = info[kDADiskDescriptionDeviceInternalKey as String] as? Bool,
                      let deviceProtocol = info[kDADiskDescriptionDeviceProtocolKey as String] as? String else {
                    unavailable += 1
                    continue
                }
                if RightClickVolumePolicy.isExternalDevice(
                    internalDevice: internalDevice, deviceProtocol: deviceProtocol
                ) {
                    directories.insert(url)
                }
            } catch {
                unavailable += 1
            }
        }
        if unavailable > 0 {
            logger.warning("Unable to inspect \(unavailable) mounted volumes")
        }
        return Scan(directories: directories, needsRetry: unavailable > 0)
    }
}
