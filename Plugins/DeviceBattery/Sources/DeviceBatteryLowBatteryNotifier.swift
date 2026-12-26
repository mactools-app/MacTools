import Foundation
import MacToolsPluginKit
@preconcurrency import UserNotifications

struct DeviceBatteryLowBatteryNotification: Equatable {
    let title: String
    let body: String
    let deviceIDs: Set<String>
}

@MainActor
protocol DeviceBatteryLowBatteryNotifying {
    func requestAuthorization(completion: @escaping @MainActor (_ newlyGranted: Bool) -> Void)
    func notifyLowBatteryDevices(
        _ items: [DeviceBatteryItem],
        threshold: Int,
        localization: PluginLocalization
    )
}

extension DeviceBatteryLowBatteryNotifying {
    func requestAuthorization(completion: @escaping @MainActor (Bool) -> Void) { completion(false) }
}

@MainActor
final class DeviceBatteryLowBatteryNotificationController {
    private static let recoveryHysteresis = 5
    private static let disconnectResetInterval: TimeInterval = 30 * 60
    private static let staleEntryInterval: TimeInterval = 24 * 60 * 60

    private struct TrackedDeviceGroup {
        private static let vendorHIDKeyPrefix = "\(DeviceBatteryDeviceIdentity.Namespace.vendorHID.rawValue):"

        var keys: Set<String>
        var lastSeenConnectedAt: Date
        var disconnectedSince: Date?

        var isVendorHIDGroup: Bool {
            keys.contains { $0.hasPrefix(Self.vendorHIDKeyPrefix) }
        }
    }

    private struct PendingNotificationGroup {
        var keys: Set<String>
        var wasNotified: Bool
        var representativeItem: DeviceBatteryItem?
        var lastSeenConnectedAt: Date
        var disconnectedSince: Date?
    }

    private let notifier: any DeviceBatteryLowBatteryNotifying
    private let now: () -> Date
    private var trackedGroups: [TrackedDeviceGroup] = []
    private var isRequestingAuthorization = false

    init(
        notifier: any DeviceBatteryLowBatteryNotifying,
        now: @escaping () -> Date = Date.init
    ) {
        self.notifier = notifier
        self.now = now
    }

    func requestAuthorization(reevaluate: @escaping @MainActor () -> Void = {}) {
        guard !isRequestingAuthorization else { return }
        isRequestingAuthorization = true
        notifier.requestAuthorization { [weak self] newlyGranted in
            guard let self else { return }
            self.isRequestingAuthorization = false
            if newlyGranted { self.trackedGroups.removeAll() }
            reevaluate()
        }
    }

    func evaluate(
        snapshot: DeviceBatterySnapshot,
        isEnabled: Bool,
        threshold: Int,
        localization: PluginLocalization
    ) {
        let normalizedThreshold = DeviceBatteryLowBatteryThresholds.normalized(threshold)
        guard isEnabled else {
            trackedGroups.removeAll()
            return
        }
        guard !isRequestingAuthorization else { return }

        let currentDate = now()
        let recoveryThreshold = min(100, normalizedThreshold + Self.recoveryHysteresis)
        pruneExpiredGroups(asOf: currentDate)

        let visibleItems = snapshot.visibleItems
        let connectedItems = visibleItems.filter(\.isConnected)
        let disconnectedItems = visibleItems.filter { !$0.isConnected }
        let disconnectedKeys = disconnectedItems.reduce(into: Set<String>()) {
            $0.formUnion($1.lowBatteryNotificationKeys)
        }
        let notifiableLowBatteryItems = connectedItems.filter {
            $0.isNotifiableLowBattery(threshold: normalizedThreshold)
        }
        let isAuthoritativeSnapshot = snapshot.accessState.isAuthoritativeForPresence
        let isVendorHIDUnavailable = snapshot.vendorHIDState.isTransientFailureOrPending

        coalesceTrackedGroups(
            connectedItems: connectedItems,
            disconnectedItems: disconnectedItems,
            at: currentDate
        )

        var activeGroups: [TrackedDeviceGroup] = []
        activeGroups.reserveCapacity(trackedGroups.count)
        for var group in trackedGroups {
            let matchingConnectedItems = connectedItems.filter {
                !group.keys.isDisjoint(with: $0.lowBatteryNotificationKeys)
            }

            if !matchingConnectedItems.isEmpty {
                let hasLowConnectedItem = matchingConnectedItems.contains {
                    $0.isNotifiableLowBattery(threshold: normalizedThreshold)
                }
                let hasRecoveredConnectedItem = matchingConnectedItems.contains {
                    $0.shouldResetLowBatteryNotification(
                        threshold: normalizedThreshold,
                        recoveryThreshold: recoveryThreshold
                    )
                }
                if hasRecoveredConnectedItem && !hasLowConnectedItem {
                    continue
                }
                activeGroups.append(group)
                continue
            }

            if currentDate.timeIntervalSince(group.lastSeenConnectedAt) >= Self.staleEntryInterval {
                continue
            }

            let isExplicitlyDisconnected = !group.keys.isDisjoint(with: disconnectedKeys)
            let isAuthoritativeForGroup = isAuthoritativeSnapshot
                && !(group.isVendorHIDGroup && isVendorHIDUnavailable)
            if isExplicitlyDisconnected || isAuthoritativeForGroup {
                if group.disconnectedSince == nil {
                    group.disconnectedSince = currentDate
                }
            }

            activeGroups.append(group)
        }

        var pendingGroups = activeGroups.map {
            PendingNotificationGroup(
                keys: $0.keys,
                wasNotified: true,
                representativeItem: nil,
                lastSeenConnectedAt: $0.lastSeenConnectedAt,
                disconnectedSince: $0.disconnectedSince
            )
        }
        for item in notifiableLowBatteryItems {
            let itemKeys = item.lowBatteryNotificationKeys
            let matchingIndices = pendingGroups.indices.filter {
                !pendingGroups[$0].keys.isDisjoint(with: itemKeys)
            }
            var mergedGroup = PendingNotificationGroup(
                keys: itemKeys,
                wasNotified: false,
                representativeItem: item,
                lastSeenConnectedAt: currentDate,
                disconnectedSince: nil
            )
            for index in matchingIndices.reversed() {
                let matchingGroup = pendingGroups.remove(at: index)
                mergedGroup.keys.formUnion(matchingGroup.keys)
                mergedGroup.wasNotified = mergedGroup.wasNotified
                    || matchingGroup.wasNotified
                if let representativeItem = matchingGroup.representativeItem {
                    mergedGroup.representativeItem = representativeItem
                }
            }
            if mergedGroup.wasNotified {
                mergedGroup.representativeItem = nil
            }
            pendingGroups.append(mergedGroup)
        }

        let newLowBatteryItems = pendingGroups.compactMap { group in
            group.wasNotified ? nil : group.representativeItem
        }
        trackedGroups = pendingGroups.map {
            TrackedDeviceGroup(
                keys: $0.keys,
                lastSeenConnectedAt: $0.lastSeenConnectedAt,
                disconnectedSince: $0.disconnectedSince
            )
        }
        guard !newLowBatteryItems.isEmpty else {
            return
        }

        notifier.notifyLowBatteryDevices(
            newLowBatteryItems,
            threshold: normalizedThreshold,
            localization: localization
        )
    }

    private func pruneExpiredGroups(asOf currentDate: Date) {
        trackedGroups = trackedGroups.compactMap { group in
            var normalized = group
            if currentDate < normalized.lastSeenConnectedAt {
                normalized.lastSeenConnectedAt = currentDate
            }
            if let disconnectedSince = normalized.disconnectedSince {
                if currentDate < disconnectedSince {
                    normalized.disconnectedSince = currentDate
                } else if currentDate.timeIntervalSince(disconnectedSince) >= Self.disconnectResetInterval
                    || currentDate.timeIntervalSince(normalized.lastSeenConnectedAt) >= Self.staleEntryInterval {
                    return nil
                }
            }
            return normalized
        }
    }

    private func coalesceTrackedGroups(
        connectedItems: [DeviceBatteryItem],
        disconnectedItems: [DeviceBatteryItem],
        at currentDate: Date
    ) {
        for item in connectedItems {
            let itemKeys = item.lowBatteryNotificationKeys
            let matchingIndices = trackedGroups.indices.filter {
                !trackedGroups[$0].keys.isDisjoint(with: itemKeys)
            }
            guard !matchingIndices.isEmpty else { continue }

            var mergedKeys = itemKeys
            for index in matchingIndices.reversed() {
                mergedKeys.formUnion(trackedGroups.remove(at: index).keys)
            }
            trackedGroups.append(
                TrackedDeviceGroup(
                    keys: mergedKeys,
                    lastSeenConnectedAt: currentDate,
                    disconnectedSince: nil
                )
            )
        }

        for item in disconnectedItems {
            let itemKeys = item.lowBatteryNotificationKeys
            let matchingIndices = trackedGroups.indices.filter {
                !trackedGroups[$0].keys.isDisjoint(with: itemKeys)
            }
            guard !matchingIndices.isEmpty else { continue }

            var mergedKeys = itemKeys
            var latestConnectedAt = Date.distantPast
            var latestDisconnectedSince: Date?
            var allDisconnected = true
            for index in matchingIndices.reversed() {
                let group = trackedGroups.remove(at: index)
                mergedKeys.formUnion(group.keys)
                if group.lastSeenConnectedAt > latestConnectedAt {
                    latestConnectedAt = group.lastSeenConnectedAt
                }
                if let groupDisconnected = group.disconnectedSince {
                    if let currentLatest = latestDisconnectedSince {
                        latestDisconnectedSince = max(currentLatest, groupDisconnected)
                    } else {
                        latestDisconnectedSince = groupDisconnected
                    }
                } else {
                    allDisconnected = false
                }
            }
            trackedGroups.append(
                TrackedDeviceGroup(
                    keys: mergedKeys,
                    lastSeenConnectedAt: latestConnectedAt,
                    disconnectedSince: allDisconnected ? latestDisconnectedSince : nil
                )
            )
        }
    }
}

private extension DeviceBatteryAccessState {
    var isAuthoritativeForPresence: Bool {
        switch self {
        case .ready, .noDevices:
            return true
        case .idle, .scanning, .permissionDenied, .failed:
            return false
        }
    }
}

private extension VendorHIDBatteryAccessState {
    var isTransientFailureOrPending: Bool {
        switch self {
        case .scanning, .waitingForReport, .permissionDenied, .failed:
            return true
        case .idle, .connected, .noDevice:
            return false
        }
    }
}

private extension DeviceBatteryItem {
    var lowBatteryNotificationKeys: Set<String> {
        allEquivalentBatteryIdentityKeys
    }

    func isNotifiableLowBattery(threshold: Int) -> Bool {
        chargeState != .invalid && isLowBattery(threshold: threshold)
    }

    func shouldResetLowBatteryNotification(
        threshold: Int,
        recoveryThreshold: Int
    ) -> Bool {
        guard chargeState != .invalid else {
            return false
        }

        if chargeState == .charged {
            guard let level = clampedLevel else {
                return true
            }
            return level >= threshold
        }

        guard let level = clampedLevel else {
            return false
        }

        return level >= recoveryThreshold
    }
}

@MainActor
final class DeviceBatteryUserNotificationCenterNotifier: DeviceBatteryLowBatteryNotifying {
    private let notificationCenter: UNUserNotificationCenter

    init(notificationCenter: UNUserNotificationCenter = .current()) {
        self.notificationCenter = notificationCenter
    }

    func notifyLowBatteryDevices(
        _ items: [DeviceBatteryItem],
        threshold: Int,
        localization: PluginLocalization
    ) {
        let notification = DeviceBatteryLowBatteryNotificationContent.make(
            items: items,
            threshold: threshold,
            localization: localization
        )

        let title = notification.title
        let body = notification.body
        let identifier = "device-battery-low-\(notification.deviceIDs.sorted().joined(separator: "-"))"
        let center = notificationCenter

        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                Self.addNotification(
                    to: center,
                    title: title,
                    body: body,
                    identifier: identifier
                )
            case .notDetermined, .denied:
                break
            @unknown default:
                break
            }
        }
    }

    func requestAuthorization(completion: @escaping @MainActor (Bool) -> Void) {
        let center = notificationCenter
        center.getNotificationSettings { settings in
            let wasAuthorized: Bool
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: wasAuthorized = true
            default: wasAuthorized = false
            }
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                Task { @MainActor in completion(granted && !wasAuthorized) }
            }
        }
    }

    private nonisolated static func addNotification(
        to center: UNUserNotificationCenter,
        title: String,
        body: String,
        identifier: String
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil
        )
        center.add(request)
    }
}

enum DeviceBatteryLowBatteryNotificationContent {
    static func make(
        items: [DeviceBatteryItem],
        threshold: Int,
        localization: PluginLocalization
    ) -> DeviceBatteryLowBatteryNotification {
        let sortedItems = items.sorted { left, right in
            let leftLevel = left.clampedLevel ?? Int.max
            let rightLevel = right.clampedLevel ?? Int.max
            if leftLevel != rightLevel {
                return leftLevel < rightLevel
            }

            return left.name.localizedCompare(right.name) == .orderedAscending
        }

        let title: String
        let body: String
        if sortedItems.count == 1, let item = sortedItems.first {
            title = localization.string(
                "notification.lowBattery.single.title",
                defaultValue: "设备电量偏低"
            )
            body = localization.format(
                "notification.lowBattery.single.body",
                defaultValue: "%@ 当前电量 %@，已低于 %d%%。",
                displayName(for: item),
                DeviceBatteryFormatter.percent(item.clampedLevel),
                threshold
            )
        } else {
            title = localization.format(
                "notification.lowBattery.multiple.title",
                defaultValue: "%d 台设备电量偏低",
                sortedItems.count
            )
            body = sortedItems
                .map { item in
                    localization.format(
                        "notification.lowBattery.multiple.item",
                        defaultValue: "%@ %@",
                        displayName(for: item),
                        DeviceBatteryFormatter.percent(item.clampedLevel)
                    )
                }
                .joined(separator: "\n")
        }

        return DeviceBatteryLowBatteryNotification(
            title: title,
            body: body,
            deviceIDs: Set(sortedItems.map(\.stableBatteryIdentityKey))
        )
    }

    private static func displayName(for item: DeviceBatteryItem) -> String {
        guard let parentName = item.parentName, !parentName.isEmpty else {
            return item.name
        }

        return "\(parentName) \(item.name)"
    }
}
