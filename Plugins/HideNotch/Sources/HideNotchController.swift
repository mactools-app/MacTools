import AppKit
import Foundation
import MacToolsPluginKit

@MainActor
final class HideNotchController: HideNotchWallpaperControlling {
    private struct NotificationObservation: @unchecked Sendable {
        let center: NotificationCenter
        let token: NSObjectProtocol
    }

    var onStateChange: (() -> Void)?

    private let displayCatalog: HideNotchDisplayCatalogProviding
    private let maskManager: HideNotchDesktopMaskManaging
    private let localization: PluginLocalization
    private let stateStore: HideNotchStateStoring
    private let notificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter
    private let logger = HideNotchLog.controller

    private var isActive = true
    private var isProcessing = false
    private var pendingRefresh = false
    private var errorMessage: String?
    private var observationTokens: [NotificationObservation] = []
    private var debouncedRefreshTask: Task<Void, Never>?
    private var syncWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        displayCatalog: HideNotchDisplayCatalogProviding = SystemHideNotchDisplayCatalog(),
        maskManager: HideNotchDesktopMaskManaging = HideNotchDesktopMaskManager(),
        stateStore: HideNotchStateStoring? = nil,
        context: PluginRuntimeContext = PluginRuntimeContext(pluginID: "hide-notch"),
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        notificationCenter: NotificationCenter = .default,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.localization = localization
        self.displayCatalog = displayCatalog
        self.maskManager = maskManager
        self.stateStore = stateStore ?? HideNotchStateStore(context: context)
        self.notificationCenter = notificationCenter
        self.workspaceNotificationCenter = workspaceNotificationCenter

        installObservers()
    }

    deinit {
        debouncedRefreshTask?.cancel()

        for observation in observationTokens {
            observation.center.removeObserver(observation.token)
        }
    }

    func snapshot() -> HideNotchSnapshot {
        let supportedRecords = displayCatalog.listDisplayRecords().filter { $0.context.isSupported }
        let managedDisplayCount: Int

        if stateStore.desiredEnabled {
            managedDisplayCount = supportedRecords.reduce(into: 0) { count, record in
                if maskManager.managedDisplayIdentifiers.contains(record.context.displayIdentifier) {
                    count += 1
                }
            }
        } else {
            managedDisplayCount = 0
        }

        return HideNotchSnapshot(
            hasSupportedDisplay: !supportedRecords.isEmpty,
            supportedDisplayCount: supportedRecords.count,
            managedDisplayCount: managedDisplayCount,
            unsupportedVisibleDisplayCount: 0,
            pendingRestoreCount: 0,
            isEnabled: stateStore.desiredEnabled,
            isProcessing: isProcessing,
            isAwaitingDisplay: stateStore.desiredEnabled && supportedRecords.isEmpty,
            errorMessage: errorMessage
        )
    }

    func activate() {
        isActive = true
        refresh()
    }

    func deactivate(reason: PluginDeactivationReason) {
        isActive = false
        debouncedRefreshTask?.cancel()
        debouncedRefreshTask = nil
        if reason.requiresStateCleanup {
            maskManager.hideAllMasks()
        }
    }

    func refresh() {
        scheduleSync()
    }

    func setEnabled(_ isEnabled: Bool) {
        stateStore.desiredEnabled = isEnabled
        errorMessage = nil
        scheduleSync(forceNotify: true)
    }

    func setEnabledAndWait(_ isEnabled: Bool) async -> HideNotchSyncResult {
        guard isActive, !Task.isCancelled else {
            return .failed(message: PluginKitLocalization.actionUnavailable)
        }
        let previousValue = stateStore.desiredEnabled
        let currentSnapshot = snapshot()
        if !currentSnapshot.hasSupportedDisplay && (isEnabled || !previousValue) {
            return .failed(message: noSupportedDisplayMessage)
        }

        setEnabled(isEnabled)
        await waitForSynchronization()

        if !isActive {
            if stateStore.desiredEnabled != previousValue {
                stateStore.desiredEnabled = previousValue
            }
            return .failed(message: PluginKitLocalization.actionUnavailable)
        }

        if let targetError = errorMessage {
            return await rollbackAfterFailure(
                targetError: targetError,
                previousValue: previousValue
            )
        }

        if Task.isCancelled {
            if stateStore.desiredEnabled != previousValue {
                await rollbackAfterCancellation(previousValue: previousValue)
            }
            return .failed(message: PluginKitLocalization.actionUnavailable)
        }

        if isEnabled && !snapshot().hasSupportedDisplay {
            if !previousValue {
                stateStore.desiredEnabled = false
                onStateChange?()
            }
            return .failed(message: noSupportedDisplayMessage)
        }

        return stateStore.desiredEnabled == isEnabled
            ? .succeeded
            : .failed(message: PluginKitLocalization.actionUnavailable)
    }

    private var noSupportedDisplayMessage: String {
        localization.string(
            "panel.subtitle.noSupportedDisplay",
            defaultValue: "未检测到刘海屏"
        )
    }

    private func rollbackAfterFailure(
        targetError: String,
        previousValue: Bool
    ) async -> HideNotchSyncResult {
        stateStore.desiredEnabled = previousValue
        if !previousValue {
            maskManager.hideAllMasks()
        }
        errorMessage = nil
        scheduleSync(forceNotify: true)
        await waitForSynchronization()
        if let rollbackError = errorMessage {
            let combinedError = localizationFailure(
                target: targetError,
                rollback: rollbackError
            )
            errorMessage = combinedError
            onStateChange?()
            return .failed(message: combinedError)
        }
        errorMessage = targetError
        onStateChange?()
        return .failed(message: targetError)
    }

    private func rollbackAfterCancellation(previousValue: Bool) async {
        stateStore.desiredEnabled = previousValue
        if !previousValue {
            maskManager.hideAllMasks()
        }
        errorMessage = nil
        scheduleSync(forceNotify: true)
        await waitForSynchronization()
    }

    private func waitForSynchronization() async {
        while isProcessing || pendingRefresh {
            await withCheckedContinuation { continuation in
                syncWaiters.append(continuation)
            }
        }
    }

    private func resumeSyncWaiters() {
        guard !isProcessing, !pendingRefresh, !syncWaiters.isEmpty else {
            return
        }
        let waiters = syncWaiters
        syncWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func localizationFailure(target: String, rollback: String) -> String {
        localization.format("error.rollbackFailed.format", defaultValue: "%@；恢复先前状态失败：%@", target, rollback)
    }

    private func scheduleSync(forceNotify: Bool = false) {
        guard isActive else {
            resumeSyncWaiters()
            return
        }
        if isProcessing {
            pendingRefresh = true
            if forceNotify {
                onStateChange?()
            }
            return
        }

        if !forceNotify,
           !stateStore.desiredEnabled,
           maskManager.managedDisplayIdentifiers.isEmpty {
            onStateChange?()
            resumeSyncWaiters()
            return
        }

        isProcessing = true
        onStateChange?()

        Task { @MainActor [weak self] in
            self?.performSync()
        }
    }

    private func performSync() {
        guard isActive else {
            isProcessing = false
            pendingRefresh = false
            resumeSyncWaiters()
            return
        }
        let supportedRecords = displayCatalog.listDisplayRecords().filter { $0.context.isSupported }

        do {
            if stateStore.desiredEnabled {
                if supportedRecords.isEmpty {
                    maskManager.hideAllMasks()
                    logger.notice(
                        "hide-notch refresh skipped because no supported builtin notched display was found"
                    )
                } else {
                    try maskManager.synchronizeMasks(for: supportedRecords.map(\.context))
                    logger.info(
                        "hide-notch synchronized desktop masks count=\(supportedRecords.count, privacy: .public)"
                    )
                }
            } else {
                maskManager.hideAllMasks()
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            logger.error(
                "hide-notch sync failed error=\(error.localizedDescription, privacy: .public)"
            )
        }

        isProcessing = false
        onStateChange?()

        if pendingRefresh {
            pendingRefresh = false
            scheduleSync()
        } else {
            resumeSyncWaiters()
        }
    }

    private func installObservers() {
        let activeSpaceToken = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedRefresh()
            }
        }
        observationTokens.append(
            NotificationObservation(center: workspaceNotificationCenter, token: activeSpaceToken)
        )

        let screensDidWakeToken = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedRefresh()
            }
        }
        observationTokens.append(
            NotificationObservation(center: workspaceNotificationCenter, token: screensDidWakeToken)
        )

        let screenParametersToken = notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedRefresh()
            }
        }
        observationTokens.append(
            NotificationObservation(center: notificationCenter, token: screenParametersToken)
        )
    }

    private func scheduleDebouncedRefresh() {
        guard isActive else {
            return
        }
        debouncedRefreshTask?.cancel()
        debouncedRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else {
                return
            }

            await MainActor.run { [weak self] in
                guard let self, self.isActive else {
                    return
                }
                self.refresh()
            }
        }
    }
}

extension HideNotchController: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    var onPersistentPreferencesChange: (() -> Void)? {
        get { (stateStore as? HideNotchStateStore)?.onPersistentPreferencesChange }
        set { (stateStore as? HideNotchStateStore)?.onPersistentPreferencesChange = newValue }
    }
    func makePortablePreferencesBackup() -> Data? { (stateStore as? HideNotchStateStore)?.portableBackup() }
    func restorePortablePreferences(from data: Data) { _ = restorePortablePreferencesReportingResult(from: data) }
    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        guard (stateStore as? HideNotchStateStore)?.restorePortableBackup(data) == true else { return false }
        errorMessage = nil
        scheduleSync(forceNotify: true)
        return true
    }
}
