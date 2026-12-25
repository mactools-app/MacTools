import AppKit
import CoreAudio
import Foundation
import SwiftUI
import MacToolsPluginKit

public final class AppVolumePluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        AppVolumePluginProvider(context: context)
    }
}

@MainActor
private struct AppVolumePluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [
            AppVolumePlugin(
                storage: context.storage,
                localization: PluginLocalization(bundle: context.resourceBundle)
            ),
        ]
    }
}

@MainActor
final class AppVolumePlugin: MacToolsPlugin, PluginActionProviding, PluginActionPermissionProviding {
    var panelItems: [PluginPanelItem] {
        return [
            .row(id: "control", initialPlacement: .featurePanel,
                 descriptor: rowDescriptor, state: rowState,
                 action: { [weak self] in self?.handleAction($0) }),
        ]
    }

    private enum ActionID {
        static let setVolume = "set-volume"
    }

    private enum ActionParameterID {
        static let application = "application"
        static let volume = "volume"
    }

    private enum ControlID {
        static let volumePrefix = "application-volume."
        static let openPermission = "open-system-audio-permission"
    }

    private enum SettingsID {
        static let applicationsSection = "active-applications"
        static let playbackStatus = "playback-status"
    }

    private enum PermissionID {
        static let systemAudio = "system-audio-recording"
    }

    private enum StorageKey {
        static let volumes = "applicationVolumes"
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "app-volume",
            title: localization.string("metadata.title", defaultValue: "应用音量"),
            iconName: "speaker.wave.2.bubble",
            iconTint: Color(nsColor: .systemBlue),
            order: 46,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "分别调节正在播放音频的应用音量"
            )
        )
    }

    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .disclosure,
        menuActionBehavior: .keepPresented
    )

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let monitor: any AudioApplicationMonitoring
    private let router: any ApplicationVolumeRouting
    private let storage: PluginStorage
    private let localization: PluginLocalization
    private let openSystemAudioPrivacySettings: () -> Void

    private var snapshot = AudioApplicationSnapshot.empty
    var onPersistentPreferencesChange: (() -> Void)?
    private struct PlaybackVolume {
        let processObjectIDs: Set<AudioObjectID>
        let gain: Double
    }
    private var preservedPlaybackVolumes: [String: PlaybackVolume] = [:]
    private var volumes: [String: Double]
    private var applicationsByID: [String: AudioApplication] = [:]
    private var controlApplicationIDs: [String: String] = [:]
    private var controlIDByApplicationID: [String: String] = [:]
    private var isExpanded = false
    private var accessState = AppVolumeAccessState.unknown
    private var accessTask: Task<Void, Never>?
    private var shouldRecheckSystemAudioAccessOnRefresh = false
    private var pendingPanelVolumes: [String: Double] = [:]
    private var lastRouteErrorMessage: String?
    private var canonicalRoutingVolumes: [String: Double]?
    private var canonicalRouteToken: UUID?
    private var pendingPlayback: (id: String, processes: Set<AudioObjectID>)?
    private var lifecycleGeneration: UInt64 = 0
    private var isActive = false

    private var isCanonicalRouteInProgress: Bool {
        canonicalRouteToken != nil
    }

    init(
        storage: PluginStorage? = nil,
        monitor: (any AudioApplicationMonitoring)? = nil,
        router: (any ApplicationVolumeRouting)? = nil,
        localization: PluginLocalization? = nil,
        openSystemAudioPrivacySettings: @escaping () -> Void = {
            AppVolumePlugin.openSystemAudioPrivacySettings()
        }
    ) {
        let storage = storage ?? UserDefaultsPluginStorage(pluginID: "app-volume")
        let monitor = monitor ?? CoreAudioApplicationMonitor()
        let router = router ?? CoreAudioApplicationVolumeRouter()
        let localization = localization ?? PluginLocalization(bundle: .main)

        self.storage = storage
        self.monitor = monitor
        self.router = router
        self.localization = localization
        self.openSystemAudioPrivacySettings = openSystemAudioPrivacySettings
        self.volumes = Self.loadVolumes(storage: storage)

        monitor.onUpdate = { [weak self] snapshot in
            self?.receive(snapshot)
        }
    }

    var rowState: PluginPanelRowState {
        let applications = snapshot.applications

        return PluginPanelRowState(
            subtitle: panelSubtitle,
            isOn: applications.contains { !Self.isUnity(volume(for: $0.id)) },
            isEnabled: router.isSupported,
            isAvailable: true,
            detail: panelDetail(applications: applications),
            errorMessage: panelErrorMessage
        )
    }

    var settingsPage: PluginSettingsPage? {
        .form(
            description: metadata.defaultDescription,
            sections: [
                PluginSettingsSection(
                    id: SettingsID.applicationsSection,
                    title: metadata.title,
                    systemImage: metadata.iconName,
                    rows: settingsApplicationRows
                ),
            ]
        )
        .onVisibilityChange { [weak self] isVisible in
            guard isVisible else { return }
            self?.monitor.refresh()
        }
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        guard router.isSupported else {
            return []
        }

        return [
            PluginPermissionRequirement(
                id: PermissionID.systemAudio,
                kind: .screenRecording,
                title: localization.string(
                    "permission.systemAudio.title",
                    defaultValue: "系统音频录制"
                ),
                description: localization.string(
                    "permission.systemAudio.description",
                    defaultValue: "仅在本机实时处理应用音频，不会录制、保存或上传声音。"
                )
            ),
        ]
    }

    var shortcutDefinitions: [PluginShortcutDefinition] { [] }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setVolume),
                title: metadata.title,
                description: metadata.defaultDescription,
                keywords: [metadata.title, metadata.defaultDescription, "volume", "audio", "mute", "Use the active application identifier and volume from 0 to 1 (30% = 0.3)."],
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(
                        id: ActionParameterID.application,
                        title: metadata.title,
                        kind: .string,
                        portability: .localOnly
                    ),
                    ActionParameterDefinition(
                        id: ActionParameterID.volume,
                        title: metadata.title,
                        kind: .double
                    ),
                ],
                externalInvocationPolicy: .unavailable,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
        ]
    }

    var actionCatalogEntries: [ActionCatalogEntry] {
        snapshot.applications.flatMap { application in
            [0.0, 0.5, 1.0].map { gain in
                ActionCatalogEntry(
                    reference: volumeActionReference(applicationID: application.id, gain: gain),
                    title: "\(application.displayName) · \(Int(gain * 100))%",
                    subtitle: metadata.title
                )
            }
        }
    }

    func permissionRequirementIDs(for actionKey: ActionKey) -> [String] {
        actionKey == ActionKey(providerID: metadata.id, actionID: ActionID.setVolume)
            ? [PermissionID.systemAudio]
            : []
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard router.isSupported else {
            return .unavailable(localization.string(
                "panel.subtitle.unsupported",
                defaultValue: "需要 macOS 15 或更高版本"
            ))
        }
        guard actionTarget(for: reference) != nil else {
            return .unavailable(localization.string(
                "panel.subtitle.empty",
                defaultValue: "暂无正在播放音频的应用"
            ))
        }
        guard accessState != .requesting else {
            return .unavailable(localization.string(
                "permission.status.requesting",
                defaultValue: "正在请求"
            ))
        }
        guard !isCanonicalRouteInProgress else {
            return .unavailable(PluginKitLocalization.actionUnavailable)
        }
        return .available
    }

    func activate(context: PluginRuntimeContext) {
        preservedPlaybackVolumes.removeAll()
        lifecycleGeneration &+= 1
        isActive = true
        monitor.start()
    }

    func deactivate(reason: PluginDeactivationReason) {
        lifecycleGeneration &+= 1
        isActive = false
        canonicalRouteToken = nil
        pendingPlayback = nil
        canonicalRoutingVolumes = nil
        preservedPlaybackVolumes.removeAll()
        pendingPanelVolumes.removeAll()
        lastRouteErrorMessage = nil
        accessTask?.cancel()
        accessTask = nil
        shouldRecheckSystemAudioAccessOnRefresh = false
        if accessState == .requesting {
            accessState = .unknown
        }
        monitor.stop()
        router.stop()
        snapshot = .empty
        applicationsByID.removeAll()
        controlApplicationIDs.removeAll()
        controlIDByApplicationID.removeAll()
        onStateChange?()
    }

    func refresh() {
        monitor.refresh()
        guard shouldRecheckSystemAudioAccessOnRefresh else { return }
        shouldRecheckSystemAudioAccessOnRefresh = false
        requestAccess(force: true, openSettingsOnFailure: false)
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        guard permissionID == PermissionID.systemAudio else {
            return PluginPermissionState(isGranted: true, footnote: nil)
        }

        switch accessState {
        case .unknown:
            return PluginPermissionState(
                isGranted: false,
                footnote: localization.string(
                    "permission.systemAudio.footnote.unknown",
                    defaultValue: "首次调节应用音量时，macOS 会请求系统音频录制权限。"
                ),
                statusText: localization.string("permission.status.onDemand", defaultValue: "按需授权"),
                statusSystemImage: "waveform",
                statusTone: .neutral
            )
        case .requesting:
            return PluginPermissionState(
                isGranted: false,
                footnote: localization.string(
                    "permission.systemAudio.footnote.requesting",
                    defaultValue: "请在 macOS 权限提示中允许 MacTools。"
                ),
                statusText: localization.string("permission.status.requesting", defaultValue: "正在请求"),
                statusSystemImage: "ellipsis.circle",
                statusTone: .neutral
            )
        case .granted:
            return PluginPermissionState(isGranted: true, footnote: nil)
        case .denied:
            return PluginPermissionState(
                isGranted: false,
                footnote: localization.string(
                    "permission.systemAudio.footnote.denied",
                    defaultValue: "前往系统设置 → 隐私与安全性 → 屏幕与系统音频录制，授权 MacTools。"
                )
            )
        }
    }

    func handlePermissionAction(id: String) {
        guard id == PermissionID.systemAudio else {
            return
        }

        requestAccess(
            force: true,
            openSettingsOnFailure: accessState != .granted,
            recheckGrantedAccess: accessState == .granted
        )
    }

    func handleAction(_ action: PluginPanelAction) {
        switch action {
        case let .setDisclosureExpanded(expanded):
            isExpanded = expanded
            if expanded {
                monitor.refresh()
            }
            onStateChange?()
        case let .setSlider(controlID, value, phase):
            handleVolumeSlider(controlID: controlID, value: value, phase: phase)
        case let .invokeAction(controlID) where controlID == ControlID.openPermission:
            requestAccess(force: true, openSettingsOnFailure: true)
        default:
            break
        }
    }

    func handleSettingsAction(_ action: PluginSettingsAction) {
        switch action {
        case let .setNumber(controlID, value, phase):
            let sliderPhase: PluginPanelAction.SliderPhase = switch phase {
            case .changed: .changed
            case .committed: .ended
            }
            handleVolumeSlider(controlID: controlID, value: value / 100, phase: sliderPhase)
        default:
            break
        }
    }

    func handleShortcutAction(id: String) {}

    private func handleVolumeSlider(
        controlID: String,
        value: Double,
        phase: PluginPanelAction.SliderPhase
    ) {
        guard !isCanonicalRouteInProgress,
              let applicationID = controlApplicationIDs[controlID] else {
            return
        }

        let gain = max(0, min(1, value))
        pendingPanelVolumes[applicationID] = gain
        onStateChange?()
        switch phase {
        case .changed:
            if !Self.isUnity(gain), accessState == .unknown {
                requestAccess(force: false, openSettingsOnFailure: false)
            }
            applyCurrentTargets()
        case .ended:
            Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await setVolume(gain, for: applicationID)
                if pendingPanelVolumes[applicationID] == gain {
                    pendingPanelVolumes.removeValue(forKey: applicationID)
                }
                if case let .failed(message) = result {
                    lastRouteErrorMessage = message
                }
                onStateChange?()
            }
        }
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        guard let target = actionTarget(for: invocation.reference) else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
        }

        return ActionExecutionHandle { [weak self] in
            guard let self else { return .cancelled }
            return await self.setVolume(target.gain, for: target.applicationID)
        }
    }

    // MARK: - Snapshot and routing

    private func receive(_ snapshot: AudioApplicationSnapshot) {
        guard isActive else { return }
        let nextApplicationsByID = Self.indexApplicationsByID(snapshot.applications)
        preservedPlaybackVolumes = preservedPlaybackVolumes.filter { id, playback in
            guard let application = nextApplicationsByID[id] else { return false }
            return Set(application.processObjectIDs) == playback.processObjectIDs
        }
        // Once playback ends, even a restart with the same bundle ID is a new target.
        if let target = pendingPlayback {
            let matchesPending = nextApplicationsByID[target.id].map {
                Set($0.processObjectIDs) == target.processes
            } ?? false
            if !matchesPending {
                pendingPlayback = nil
                canonicalRoutingVolumes = nil
            }
        }
        self.snapshot = snapshot
        updateSnapshotIndices(indexedByID: nextApplicationsByID)
        applyCurrentTargets()
        onStateChange?()
    }

    private var playbackVolumes: [String: Double] {
        volumes.merging(preservedPlaybackVolumes.mapValues(\.gain), uniquingKeysWith: { _, gain in gain })
    }

    private func applyCurrentTargets() {
        var effectiveVolumes = playbackVolumes
        if let canonicalRoutingVolumes {
            // Only the edited app is overridden while an asynchronous route operation is pending.
            for (id, gain) in canonicalRoutingVolumes { effectiveVolumes[id] = gain }
        }
        for (applicationID, gain) in pendingPanelVolumes {
            effectiveVolumes[applicationID] = gain
        }
        let targets = routingTargets(volumes: effectiveVolumes)
        let needsProcessing = targets.contains { !Self.isUnity($0.gain) }

        guard needsProcessing else {
            router.update(targets: [], outputDeviceUID: snapshot.outputDeviceUID)
            return
        }

        switch accessState {
        case .granted:
            router.update(targets: targets, outputDeviceUID: snapshot.outputDeviceUID)
        case .unknown, .requesting, .denied:
            break
        }
    }

    private func volumeActionReference(applicationID: String, gain: Double) -> ActionReference {
        ActionReference(
            key: ActionKey(providerID: metadata.id, actionID: ActionID.setVolume),
            parameters: try! ActionParameterSet([
                ActionParameterID.application: .string(applicationID),
                ActionParameterID.volume: .double(gain),
            ])
        )
    }

    private func actionTarget(
        for reference: ActionReference
    ) -> (applicationID: String, gain: Double)? {
        guard reference.key.actionID == ActionID.setVolume,
              case let .string(applicationID)? = reference.parameters[ActionParameterID.application],
              case let .double(gain)? = reference.parameters[ActionParameterID.volume],
              gain >= 0,
              gain <= 1,
              applicationsByID[applicationID] != nil else {
            return nil
        }
        return (applicationID, gain)
    }

    private func setVolume(_ gain: Double, for applicationID: String) async -> ActionExecutionResult {
        guard isActive,
              let application = applicationsByID[applicationID],
              !application.processObjectIDs.isEmpty else {
            return .failed(message: localization.string(
                "panel.subtitle.empty",
                defaultValue: "暂无正在播放音频的应用"
            ))
        }

        guard canonicalRouteToken == nil else {
            return .failed(message: PluginKitLocalization.actionUnavailable)
        }
        let operationToken = UUID()
        let operationGeneration = lifecycleGeneration
        canonicalRouteToken = operationToken
        pendingPlayback = (applicationID, Set(application.processObjectIDs))
        lastRouteErrorMessage = nil
        onStateChange?()
        defer {
            if canonicalRouteToken == operationToken {
                canonicalRoutingVolumes = nil
                canonicalRouteToken = nil
                pendingPlayback = nil
                onStateChange?()
            }
        }

        if !Self.isUnity(gain), accessState != .granted {
            if let accessTask {
                await accessTask.value
                guard isCurrentCanonicalOperation(
                    token: operationToken,
                    generation: operationGeneration
                ) else {
                    return .cancelled
                }
                guard !Task.isCancelled else {
                    return .cancelled
                }
                guard accessState == .granted else {
                    return .failed(message: localization.string(
                        "permission.systemAudio.footnote.denied",
                        defaultValue: "前往系统设置 → 隐私与安全性 → 屏幕与系统音频录制，授权 MacTools。"
                    ))
                }
            } else {
                accessState = .requesting
                onStateChange?()
                let granted = await router.requestSystemAudioAccess()
                guard isCurrentCanonicalOperation(
                    token: operationToken,
                    generation: operationGeneration
                ) else {
                    return .cancelled
                }
                guard !Task.isCancelled else {
                    accessState = .unknown
                    onStateChange?()
                    return .cancelled
                }
                accessState = granted ? .granted : .denied
                guard granted else {
                    onStateChange?()
                    return .failed(message: localization.string(
                        "permission.systemAudio.footnote.denied",
                        defaultValue: "前往系统设置 → 隐私与安全性 → 屏幕与系统音频录制，授权 MacTools。"
                    ))
                }
            }
        }

        guard pendingPlayback != nil, !Task.isCancelled else { return .cancelled }
        let previousVolumes = volumes
        var candidateVolumes = volumes
        candidateVolumes[applicationID] = gain
        var candidateRoutingVolumes = playbackVolumes
        candidateRoutingVolumes[applicationID] = gain
        canonicalRoutingVolumes = [applicationID: gain]
        let targets = routingTargets(volumes: candidateRoutingVolumes)
        let applyResult = await router.applyAndWait(
            targets: targets,
            outputDeviceUID: snapshot.outputDeviceUID
        )
        guard isCurrentCanonicalOperation(
            token: operationToken,
            generation: operationGeneration
        ) else {
            return .cancelled
        }
        guard pendingPlayback != nil, !Task.isCancelled else {
            canonicalRoutingVolumes = nil
            applyCurrentTargets()
            return .cancelled
        }
        switch applyResult {
        case .succeeded:
            switch persistVolumes(candidateVolumes) {
            case .committed:
                volumes = candidateVolumes
                preservedPlaybackVolumes.removeValue(forKey: applicationID)
                if candidateVolumes != previousVolumes { onPersistentPreferencesChange?() }
                lastRouteErrorMessage = nil
                onStateChange?()
                return .succeeded()
            case let .rejected(rollbackSucceeded):
                canonicalRoutingVolumes = nil
                let rollbackResult = await router.applyAndWait(
                    targets: routingTargets(volumes: playbackVolumes),
                    outputDeviceUID: snapshot.outputDeviceUID
                )
                guard isCurrentCanonicalOperation(
                    token: operationToken,
                    generation: operationGeneration
                ) else {
                    return .cancelled
                }
                let message: String
                if !rollbackSucceeded {
                    message = localization.string(
                        "action.persistenceStorageRollbackFailed",
                        defaultValue: "无法保存应用音量设置，且恢复先前存储值失败。"
                    )
                } else if rollbackResult == .failed {
                    message = localization.string(
                        "action.persistenceRouteRollbackFailed",
                        defaultValue: "无法保存应用音量设置，且恢复先前路由失败。"
                    )
                } else {
                    message = localization.string(
                        "action.persistenceFailed",
                        defaultValue: "无法保存应用音量设置。"
                    )
                }
                lastRouteErrorMessage = message
                return .failed(message: message)
            }
        case .failed:
            canonicalRoutingVolumes = nil
            let rollbackResult = await router.applyAndWait(
                targets: routingTargets(volumes: playbackVolumes),
                outputDeviceUID: snapshot.outputDeviceUID
            )
            guard isCurrentCanonicalOperation(
                token: operationToken,
                generation: operationGeneration
            ) else {
                return .cancelled
            }
            let message = switch rollbackResult {
            case .succeeded:
                localization.string(
                    "action.routeFailed",
                    defaultValue: "无法应用应用音量设置。"
                )
            case .failed:
                localization.string(
                    "action.routeRollbackFailed",
                    defaultValue: "无法应用应用音量设置，且恢复先前路由失败。"
                )
            }
            lastRouteErrorMessage = message
            return .failed(message: message)
        }
    }

    private func isCurrentCanonicalOperation(
        token: UUID,
        generation: UInt64
    ) -> Bool {
        isActive
            && lifecycleGeneration == generation
            && canonicalRouteToken == token
    }

    private func routingTargets(
        volumes: [String: Double]
    ) -> [ApplicationVolumeTarget] {
        snapshot.applications.map { application in
            ApplicationVolumeTarget(
                id: application.id,
                processObjectIDs: application.processObjectIDs,
                gain: volumes[application.id] ?? 1
            )
        }
    }

    private func requestAccess(
        force: Bool,
        openSettingsOnFailure: Bool,
        recheckGrantedAccess: Bool = false
    ) {
        if accessState == .granted, !recheckGrantedAccess {
            shouldRecheckSystemAudioAccessOnRefresh = false
            applyCurrentTargets()
            return
        }
        guard accessTask == nil, force || accessState == .unknown else {
            if openSettingsOnFailure, accessState == .denied {
                shouldRecheckSystemAudioAccessOnRefresh = true
                openSystemAudioPrivacySettings()
            }
            return
        }

        accessState = .requesting
        onStateChange?()
        accessTask = Task { [weak self] in
            guard let self else {
                return
            }

            let granted = await router.requestSystemAudioAccess()
            guard !Task.isCancelled else {
                return
            }

            accessState = granted ? .granted : .denied
            accessTask = nil
            if granted {
                applyCurrentTargets()
            } else {
                router.update(targets: [], outputDeviceUID: snapshot.outputDeviceUID)
                if openSettingsOnFailure {
                    shouldRecheckSystemAudioAccessOnRefresh = true
                    openSystemAudioPrivacySettings()
                }
            }
            onStateChange?()
        }
    }

    // MARK: - Panel presentation

    private var panelSubtitle: String {
        guard router.isSupported else {
            return localization.string("panel.subtitle.unsupported", defaultValue: "需要 macOS 15 或更高版本")
        }

        let count = snapshot.applications.count
        guard count > 0 else {
            return localization.string("panel.subtitle.empty", defaultValue: "暂无正在播放音频的应用")
        }

        return localization.format(
            "panel.subtitle.countFormat",
            defaultValue: "%d 个应用正在播放",
            count
        )
    }

    private var panelErrorMessage: String? {
        guard router.isSupported else {
            return localization.string(
                "error.unsupported",
                defaultValue: "应用独立音量需要 macOS 15 或更高版本"
            )
        }

        if let lastRouteErrorMessage {
            return lastRouteErrorMessage
        }
        return accessState == .denied
            ? localization.string("error.permissionDenied", defaultValue: "需要系统音频录制权限")
            : nil
    }

    private func panelDetail(applications: [AudioApplication]) -> PluginPanelDetail? {
        guard router.isSupported, isExpanded else {
            return nil
        }

        var controls = applications.map { application in
            let value = volume(for: application.id)
            return PluginPanelControl(
                id: controlID(for: application.id),
                kind: .slider,
                options: [],
                selectedOptionID: nil,
                dateValue: nil,
                minimumDate: nil,
                displayedComponents: nil,
                datePickerStyle: nil,
                sectionTitle: application.displayName,
                sliderValue: value,
                sliderBounds: 0...1,
                sliderStep: 0.01,
                valueLabel: Self.percentLabel(value),
                isEnabled: accessState != .requesting && !isCanonicalRouteInProgress
            )
        }

        if accessState == .denied {
            controls.append(
                PluginPanelControl(
                    id: ControlID.openPermission,
                    kind: .actionRow,
                    options: [],
                    selectedOptionID: nil,
                    dateValue: nil,
                    minimumDate: nil,
                    displayedComponents: nil,
                    datePickerStyle: nil,
                    sectionTitle: localization.string(
                        "panel.permission.description",
                        defaultValue: "允许后才能实时处理其他应用的音频。"
                    ),
                    actionTitle: localization.string(
                        "panel.permission.openSettings",
                        defaultValue: "打开隐私设置"
                    ),
                    actionIconSystemName: "lock.open",
                    showsLeadingDivider: !controls.isEmpty,
                    isEnabled: true
                )
            )
        }

        return PluginPanelDetail(controls: controls)
    }

    private var settingsSearchKeywords: [String] {
        [
            metadata.title,
            metadata.defaultDescription,
            localization.string("permission.systemAudio.title", defaultValue: "系统音频录制"),
            "app volume",
            "application volume",
            "per-app volume",
            "audio",
            "volume",
            "mute",
            "mixer",
            "应用音量",
            "音频",
            "音量",
            "静音",
            "混音",
        ]
    }

    private var settingsApplicationRows: [PluginSettingsRow] {
        let statusVisuals: (systemImage: String, tone: PluginStatusTone) = if !router.isSupported {
            ("exclamationmark.triangle", .caution)
        } else if snapshot.applications.isEmpty {
            ("speaker.slash", .neutral)
        } else {
            ("speaker.wave.2", .positive)
        }

        var rows: [PluginSettingsRow] = [
            PluginSettingsRow(
                id: SettingsID.playbackStatus,
                title: metadata.title,
                description: metadata.defaultDescription,
                systemImage: metadata.iconName,
                keywords: settingsSearchKeywords,
                error: panelErrorMessage,
                control: .status(
                    text: panelSubtitle,
                    systemImage: statusVisuals.systemImage,
                    tone: statusVisuals.tone,
                    actionTitle: nil
                )
            ),
        ]

        guard router.isSupported else {
            return rows
        }

        for application in snapshot.applications {
            let value = volume(for: application.id)
            let percent = (value * 100).rounded()
            rows.append(
                PluginSettingsRow(
                    id: controlID(for: application.id),
                    title: application.displayName,
                    systemImage: value < 0.005 ? "speaker.slash" : "speaker.wave.2",
                    keywords: [
                        application.displayName,
                        application.id,
                        metadata.title,
                        "volume",
                        "audio",
                        "mute",
                        "音量",
                        "静音",
                    ],
                    isEnabled: accessState != .requesting && !isCanonicalRouteInProgress,
                    control: .slider(
                        value: percent,
                        range: 0...100,
                        step: 1,
                        valueFormat: .percentage
                    )
                )
            )
        }

        return rows
    }

    private static func indexApplicationsByID(
        _ applications: [AudioApplication]
    ) -> [String: AudioApplication] {
        var indexed: [String: AudioApplication] = Dictionary(
            minimumCapacity: applications.count
        )
        for application in applications where indexed[application.id] == nil {
            indexed[application.id] = application
        }
        return indexed
    }

    private func updateSnapshotIndices(
        indexedByID: [String: AudioApplication]
    ) {
        var nextControlApplicationIDs: [String: String] = Dictionary(
            minimumCapacity: indexedByID.count
        )
        var nextControlIDByApplicationID: [String: String] = Dictionary(
            minimumCapacity: indexedByID.count
        )
        for applicationID in indexedByID.keys {
            let controlID = controlIDByApplicationID[applicationID]
                ?? Self.makeControlID(applicationID: applicationID)
            nextControlApplicationIDs[controlID] = applicationID
            nextControlIDByApplicationID[applicationID] = controlID
        }
        applicationsByID = indexedByID
        controlApplicationIDs = nextControlApplicationIDs
        controlIDByApplicationID = nextControlIDByApplicationID
    }

    private func controlID(for applicationID: String) -> String {
        controlIDByApplicationID[applicationID] ?? Self.makeControlID(applicationID: applicationID)
    }

    private static func makeControlID(applicationID: String) -> String {
        ControlID.volumePrefix + Data(applicationID.utf8).base64EncodedString()
    }

    private func volume(for applicationID: String) -> Double {
        max(0, min(1, pendingPanelVolumes[applicationID] ?? volumes[applicationID] ?? 1))
    }

    // MARK: - Persistence

    private static func loadVolumes(storage: PluginStorage) -> [String: Double] {
        guard let data = storage.data(forKey: StorageKey.volumes),
              let decoded = try? JSONDecoder().decode([String: Double].self, from: data) else {
            return [:]
        }

        return decoded.mapValues { max(0, min(1, $0)) }
    }

    private enum VolumePersistenceResult {
        case committed
        case rejected(rollbackSucceeded: Bool)
    }

    private func persistVolumes(_ candidate: [String: Double]) -> VolumePersistenceResult {
        guard let data = try? JSONEncoder().encode(candidate) else {
            return .rejected(rollbackSucceeded: true)
        }
        let previousRawValue = storage.object(forKey: StorageKey.volumes)
        storage.set(data, forKey: StorageKey.volumes)
        guard storage.data(forKey: StorageKey.volumes) == data else {
            restore(previousRawValue, forKey: StorageKey.volumes)
            return .rejected(
                rollbackSucceeded: rawValuesMatch(
                    storage.object(forKey: StorageKey.volumes),
                    previousRawValue
                )
            )
        }
        return .committed
    }

    private func restore(_ value: Any?, forKey key: String) {
        if let value {
            storage.set(value, forKey: key)
        } else {
            storage.removeObject(forKey: key)
        }
    }

    private func rawValuesMatch(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            true
        case let (lhs as NSObject, rhs as NSObject):
            lhs.isEqual(rhs)
        default:
            false
        }
    }

    private static func percentLabel(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    private static func isUnity(_ gain: Double) -> Bool {
        abs(gain - 1) < 0.005
    }

    private static func openSystemAudioPrivacySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy",
        ]

        for candidate in candidates {
            guard let url = URL(string: candidate), NSWorkspace.shared.open(url) else {
                continue
            }
            return
        }
    }
}

extension AppVolumePlugin: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    private struct PortableVolumes: Codable {
        let formatVersion: Int
        let applications: [String: Double]
    }
    private static func isPortableApplicationID(_ value: String) -> Bool {
        value.utf8.count <= 255 && value.contains(".") && !value.hasPrefix("pid.")
            && value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_")).contains($0) }
    }
    func makePortablePreferencesBackup() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let entries = volumes.filter { Self.isPortableApplicationID($0.key) }
        guard entries.count <= 1_024, entries.values.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return nil }
        return try? encoder.encode(PortableVolumes(formatVersion: 1, applications: entries))
    }
    func restorePortablePreferences(from data: Data) { _ = restorePortablePreferencesReportingResult(from: data) }
    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        guard !isCanonicalRouteInProgress, pendingPanelVolumes.isEmpty, data.count <= 256 * 1_024,
              let payload = try? JSONDecoder().decode(PortableVolumes.self, from: data), payload.formatVersion == 1,
              payload.applications.count <= 1_024,
              payload.applications.allSatisfy({ Self.isPortableApplicationID($0.key) && $0.value.isFinite && (0...1).contains($0.value) }) else { return false }
        let candidate = volumes.filter { !Self.isPortableApplicationID($0.key) }
            .merging(payload.applications, uniquingKeysWith: { _, incoming in incoming })
        guard case .committed = persistVolumes(candidate) else { return false }
        if candidate != volumes {
            if isActive {
                let currentVolumes = playbackVolumes
                preservedPlaybackVolumes = Dictionary(uniqueKeysWithValues: snapshot.applications.map {
                    ($0.id, PlaybackVolume(processObjectIDs: Set($0.processObjectIDs), gain: currentVolumes[$0.id] ?? 1))
                })
            }
            volumes = candidate
            onPersistentPreferencesChange?()
        }
        onStateChange?()
        return true
    }
}

@MainActor
extension AppVolumePlugin: PluginVoiceQueryProviding, PluginVoiceParameterizedActionProviding {
    var voiceParameterizedActionIDs: Set<String> { [ActionID.setVolume] }

    var voiceQueries: [PluginVoiceQuery] {
        [.init(id: "audio-apps", title: metadata.title,
               description: "audio-apps: Active audio applications and configured playback gain. Use application from this list and volume as a fraction from 0 to 1. Skip pending samples.",
               includesPrivateContent: true,
               confirmation: .init(
                   title: metadata.title,
                   message: localization.string("voice.share.message", defaultValue: "将正在播放音频的应用名称和音量发送至 OpenAI？"),
                   confirmButtonTitle: localization.string("voice.share.button", defaultValue: "允许")
               ))]
    }

    func readVoiceQuery(id: String) async throws -> String {
        guard id == "audio-apps" else { throw CocoaError(.featureUnsupported) }
        guard isActive, router.isSupported else { throw CocoaError(.featureUnsupported) }
        let levels = playbackVolumes
        let apps = snapshot.applications.prefix(50).map { app -> [String: Any] in
            ["application": app.id, "name": String(app.displayName.prefix(100)),
             "percent": (levels[app.id] ?? 1) * 100,
             "pending": pendingPanelVolumes[app.id] != nil || pendingPlayback?.id == app.id]
        }
        let value: [String: Any] = ["applications": apps, "truncated": snapshot.applications.count > apps.count]
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}
