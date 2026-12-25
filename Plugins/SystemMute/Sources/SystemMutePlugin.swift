import AudioToolbox
import CoreAudio
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class SystemMutePluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        SystemMutePluginProvider(context: context)
    }
}

@MainActor
private struct SystemMutePluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [SystemMutePlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

private func volumeMatches(_ observed: Double, requested: Double) -> Bool {
    // Compare at Core Audio's scalar precision so a half-point difference stays outside the limit.
    let tolerance = 0.5
    let lower = Float32((requested - tolerance) / 100)
    let upper = Float32((requested + tolerance) / 100)
    let scalar = Float32(observed / 100)
    return lower < scalar && scalar < upper
}

enum SystemOutputVolumeError: Error {
    case unavailable
    case writeFailed
    case unverified
}

protocol SystemAudioControlling {
    func readMuteState() -> Bool
    func observedOutputState() -> (muted: Bool?, volumePercent: Double?)
    func setMuteState(_ muted: Bool) -> Bool
    @MainActor func setVolumePercent(_ percent: Double) async throws -> Double
}

struct CoreAudioSystemOutputController: SystemAudioControlling {
    func observedOutputState() -> (muted: Bool?, volumePercent: Double?) {
        guard let device = Self.defaultOutputDeviceID() else { return (nil, nil) }
        let muted = Self.getMuteState(deviceID: device)
        var percent: Double?
        if var address = Self.volumeAddress(deviceID: device, requireWritable: false) {
            percent = Self.readVolumePercent(deviceID: device, address: &address)
        }
        guard Self.defaultOutputDeviceID() == device else { return (nil, nil) }
        return (muted, percent)
    }

    func readMuteState() -> Bool {
        guard let deviceID = Self.defaultOutputDeviceID() else { return false }
        return Self.getMuteState(deviceID: deviceID) ?? false
    }

    func setMuteState(_ muted: Bool) -> Bool {
        guard let deviceID = Self.defaultOutputDeviceID() else { return false }
        return Self.applyMuteState(deviceID: deviceID, muted: muted)
    }

    @MainActor func setVolumePercent(_ percent: Double) async throws -> Double {
        try Task.checkCancellation()
        guard let deviceID = Self.defaultOutputDeviceID(),
              var address = Self.volumeAddress(deviceID: deviceID, requireWritable: true) else {
            throw SystemOutputVolumeError.unavailable
        }
        guard Self.defaultOutputDeviceID() == deviceID else {
            throw SystemOutputVolumeError.unverified
        }

        var scalar = Float32(percent / 100)
        let size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &scalar) == noErr else {
            throw SystemOutputVolumeError.writeFailed
        }

        // Some devices apply writes asynchronously. Read the same device without repeating the write.
        var observed: Double?
        for delay: Int64 in [0, 50, 150] {
            if delay > 0 {
                try await Task.sleep(for: .milliseconds(delay))
            }
            try Task.checkCancellation()
            guard Self.defaultOutputDeviceID() == deviceID else {
                throw SystemOutputVolumeError.unverified
            }
            observed = Self.readVolumePercent(deviceID: deviceID, address: &address)
            guard Self.defaultOutputDeviceID() == deviceID else {
                throw SystemOutputVolumeError.unverified
            }
            if let observed, volumeMatches(observed, requested: percent) {
                return observed
            }
        }
        guard let observed else { throw SystemOutputVolumeError.unverified }
        return observed
    }

    private static func volumeAddress(deviceID: AudioDeviceID, requireWritable: Bool) -> AudioObjectPropertyAddress? {
        // Virtual main volume preserves balance on devices with separate channel controls.
        for selector in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var settable = DarwinBoolean(false)
            if requireWritable && (AudioObjectIsPropertySettable(deviceID, &address, &settable) != noErr
                || !settable.boolValue) { continue }
            if readVolumePercent(deviceID: deviceID, address: &address) != nil {
                return address
            }
        }
        return nil
    }

    private static func readVolumePercent(
        deviceID: AudioDeviceID,
        address: inout AudioObjectPropertyAddress
    ) -> Double? {
        var scalar: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &scalar) == noErr,
              size == MemoryLayout<Float32>.size, (0...1).contains(scalar) else { return nil }
        return Double(scalar) * 100
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func getMuteState(deviceID: AudioDeviceID) -> Bool? {
        var mute: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &mute)
        guard status == noErr else { return nil }
        return mute != 0
    }

    private static func applyMuteState(deviceID: AudioDeviceID, muted: Bool) -> Bool {
        var mute: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr,
              settable.boolValue else {
            return false
        }
        let status = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &mute)
        return status == noErr
    }
}

@MainActor
final class SystemMutePlugin: MacToolsPlugin, PluginPanelCompactSwitchProviding, PluginActionProviding {
    private static let pluginID = "system-mute"
    private static let controlItemID = "control"

    var compactSwitchItemIDs: Set<String> { [Self.controlItemID] }

    var panelItems: [PluginPanelItem] {
        let state = rowState
        return [
            .row(id: Self.controlItemID, initialPlacement: .featurePanel,
                 descriptor: rowDescriptor, state: state,
                 action: { [weak self] in self?.handleAction($0) }),
            .iconWidget(
                id: "quick-control",
                title: localization.string("metadata.title", defaultValue: metadata.title),
                systemImage: metadata.iconName,
                control: .toggle,
                state: state,
                menuActionBehavior: rowDescriptor.menuActionBehavior,
                action: { [weak self] in self?.handleAction($0) }
            ),
        ]
    }

    private enum ActionID {
        static let setEnabled = "set-enabled"
        static let toggle = "toggle"
        static let setVolume = "set-output-volume"
    }

    private enum ParameterID {
        static let enabled = "enabled"
        static let percent = "percent"
    }

    private enum ResolvedAction {
        case toggle
        case setEnabled(Bool)
        case setVolume(Double)
    }

    private enum ErrorState {
        case muteFailed
        case unmuteFailed
    }
    var metadata: PluginMetadata {
        PluginMetadata(
            id: Self.pluginID,
            title: localization.string("metadata.title", defaultValue: "系统静音"),
            iconName: "speaker.slash",
            iconTint: Color(nsColor: .systemOrange),
            order: 48,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "快速静音或恢复系统音频输出"
            )
        )
    }

    let rowDescriptor = PluginPanelRowDescriptor(
        controlStyle: .switch,
        menuActionBehavior: .keepPresented
    )

    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "cc.ggbond.mactools",
        category: "SystemMutePlugin"
    )
    private let localization: PluginLocalization
    private let controller: any SystemAudioControlling
    private var isMuted: Bool = false
    private var lastErrorState: ErrorState?

    private var lastErrorMessage: String? {
        switch lastErrorState {
        case .muteFailed:
            localization.string("error.muteFailed", defaultValue: "静音操作失败")
        case .unmuteFailed:
            localization.string("error.unmuteFailed", defaultValue: "取消静音失败")
        case nil:
            nil
        }
    }

    init(
        controller: any SystemAudioControlling = CoreAudioSystemOutputController(),
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.localization = localization
        self.controller = controller
        self.isMuted = controller.readMuteState()
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: isMuted
                ? localization.string("panel.subtitle.muted", defaultValue: "已静音")
                : localization.string("panel.subtitle.unmuted", defaultValue: "未静音"),
            isOn: isMuted,
            isEnabled: true,
            isAvailable: true,
            detail: nil,
            errorMessage: lastErrorMessage
        )
    }

    var permissionRequirements: [PluginPermissionRequirement] { [] }
    var shortcutDefinitions: [PluginShortcutDefinition] { [] }

    var actionDefinitions: [ActionDefinition] {
        [
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle),
                title: localization.string("metadata.title", defaultValue: "系统静音"),
                description: localization.string("metadata.description", defaultValue: "快速静音或恢复系统音频输出"),
                keywords: [
                    localization.string("metadata.title", defaultValue: "系统静音"),
                    localization.string("metadata.description", defaultValue: "快速静音或恢复系统音频输出"),
                ],
                systemImage: metadata.iconName,
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
                title: localization.string("action.setMute.title", defaultValue: "设置系统静音"),
                description: localization.string(
                    "metadata.description",
                    defaultValue: "快速静音或恢复系统音频输出"
                ),
                keywords: [
                    localization.string("metadata.title", defaultValue: "系统静音"),
                    localization.string("metadata.description", defaultValue: "快速静音或恢复系统音频输出"),
                ],
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(
                        id: ParameterID.enabled,
                        title: localization.string("action.setMute.title", defaultValue: "设置系统静音"),
                        kind: .boolean
                    ),
                ],
                externalInvocationPolicy: .allowed,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setVolume),
                title: localization.string("action.setVolume.title", defaultValue: "设置系统输出音量"),
                description: localization.string(
                    "action.setVolume.description",
                    defaultValue: "将当前音频输出的音量设为 0 到 100 之间的百分比。"
                ),
                keywords: [
                    "system volume", "output volume", "speakers", "percent",
                    "系统音量", "系統音量", "设置系统音量", "設定系統音量",
                    "设置系统输出音量", "設定系統輸出音量",
                ],
                systemImage: "speaker.wave.2",
                parameters: [
                    .init(
                        id: ParameterID.percent,
                        title: localization.string("action.setVolume.percent", defaultValue: "音量百分比"),
                        kind: .double
                    ),
                ],
                externalInvocationPolicy: .unavailable,
                capabilities: [.foregroundInteractive, .background, .cancellable]
            ),
        ]
    }

    var actionCatalogEntries: [ActionCatalogEntry] {
        [
            ActionCatalogEntry(
                reference: toggleActionReference,
                title: isMuted
                    ? localization.string("action.unmute.title", defaultValue: "恢复系统音频")
                    : localization.string("action.mute.title", defaultValue: "静音系统音频"),
                subtitle: isMuted
                    ? localization.string("panel.subtitle.muted", defaultValue: "已静音")
                    : localization.string("panel.subtitle.unmuted", defaultValue: "未静音"),
                presentationState: isMuted ? .active : .inactive
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: true),
                title: localization.string("action.mute.title", defaultValue: "静音系统音频")
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: false),
                title: localization.string("action.unmute.title", defaultValue: "恢复系统音频")
            ),
        ]
    }

    func refresh() {
        let current = controller.readMuteState()
        if current != isMuted {
            isMuted = current
            onStateChange?()
        }
    }

    func deactivate(reason: PluginDeactivationReason) {
        guard reason.requiresStateCleanup, isMuted else { return }
        _ = controller.setMuteState(false)
        isMuted = false
        onStateChange?()
    }

    func handleAction(_ action: PluginPanelAction) {
        guard case let .setSwitch(enable) = action else { return }
        applyMute(enable)
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(isGranted: true, footnote: nil)
    }

    func handlePermissionAction(id: String) {}
    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard resolvedAction(for: reference) != nil else {
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
        return .available
    }

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        guard let action = resolvedAction(for: invocation.reference) else {
            return ActionExecutionHandle { .failed(message: PluginKitLocalization.actionInvalidParameters) }
        }
        switch action {
        case .toggle:
            return ActionExecutionHandle { [weak self] in
                guard let self, !Task.isCancelled else { return .cancelled }
                return self.executeMute(!self.controller.readMuteState())
            }
        case let .setEnabled(enabled):
            return ActionExecutionHandle { [weak self] in
                guard let self, !Task.isCancelled else { return .cancelled }
                return self.executeMute(enabled)
            }
        case let .setVolume(percent):
            return ActionExecutionHandle { [weak self] in
                guard let self, !Task.isCancelled else { return .cancelled }
                return await self.applyVolume(percent)
            }
        }
    }

    private func resolvedAction(for reference: ActionReference) -> ResolvedAction? {
        guard reference.key.providerID == Self.pluginID,
              reference.schemaVersion == 1 else {
            return nil
        }
        switch reference.key.actionID {
        case ActionID.toggle:
            guard reference.parameters == .empty else {
                return nil
            }
            return .toggle
        case ActionID.setEnabled:
            guard reference.parameters.entries.count == 1,
                  case let .boolean(value)? = reference.parameters[ParameterID.enabled] else {
                return nil
            }
            return .setEnabled(value)
        case ActionID.setVolume:
            guard reference.parameters.entries.count == 1,
                  case let .double(percent)? = reference.parameters[ParameterID.percent],
                  (0...100).contains(percent) else {
                return nil
            }
            return .setVolume(percent)
        default:
            return nil
        }
    }

    private func executeMute(_ enabled: Bool) -> ActionExecutionResult {
        if applyMute(enabled) {
            return .succeeded()
        }
        let failureMessage = lastErrorMessage
            ?? localization.string("error.muteFailed", defaultValue: "静音操作失败")
        return .failed(message: failureMessage)
    }

    private func actionReference(enabled: Bool) -> ActionReference {
        ActionReference(
            key: ActionKey(providerID: Self.pluginID, actionID: ActionID.setEnabled),
            parameters: try! ActionParameterSet([ParameterID.enabled: .boolean(enabled)])
        )
    }

    private var toggleActionReference: ActionReference {
        ActionReference(key: ActionKey(providerID: Self.pluginID, actionID: ActionID.toggle))
    }

    private func applyVolume(_ percent: Double) async -> ActionExecutionResult {
        do {
            let observed = try await controller.setVolumePercent(percent)
            let actual = observed.formatted(.number.precision(.fractionLength(0...4)).locale(
                PluginRuntimeLocalization.locale
            ))
            if volumeMatches(observed, requested: percent) {
                return .succeeded(message: localization.format(
                    "action.setVolume.verified", defaultValue: "系统输出音量已设为 %@%%。", actual
                ))
            }
            return .failed(message: localization.format(
                "error.volumeRounded", defaultValue: "此设备无法精确设定所请求的音量，当前为 %@%%。", actual
            ))
        } catch is CancellationError {
            return .cancelled
        } catch SystemOutputVolumeError.unavailable {
            return .failed(message: localization.string(
                "error.volumeUnavailable", defaultValue: "当前无法调节系统音量。"
            ))
        } catch SystemOutputVolumeError.unverified {
            return .failed(message: localization.string(
                "error.volumeUnverified", defaultValue: "无法确认当前音频输出的音量。"
            ))
        } catch {
            return .failed(message: localization.string(
                "error.volumeWriteFailed", defaultValue: "无法设置当前音频输出的音量。"
            ))
        }
    }

    @discardableResult
    private func applyMute(_ muted: Bool) -> Bool {
        let success = controller.setMuteState(muted)
        if success {
            isMuted = muted
            lastErrorState = nil
        } else {
            logger.error("Failed to set system mute to \(muted, privacy: .public)")
            lastErrorState = muted ? .muteFailed : .unmuteFailed
        }
        onStateChange?()
        return success
    }
}


@MainActor
extension SystemMutePlugin: PluginVoiceQueryProviding, PluginVoiceParameterizedActionProviding {
    var voiceParameterizedActionIDs: Set<String> { [ActionID.setVolume] }

    var voiceQueries: [PluginVoiceQuery] {
        [.init(id: "system-output-state", title: metadata.title, description: "Fresh speaker mute and volume percent for the default output. Missing fields are unavailable, never infer zero.")]
    }
    func readVoiceQuery(id: String) async throws -> String {
        guard id == "system-output-state" else { throw CocoaError(.featureUnsupported) }
        let (muted, volume) = controller.observedOutputState()
        guard muted != nil || volume != nil else { throw CocoaError(.featureUnsupported) }
        var value: [String: Any] = ["sampledAt": Date.now.ISO8601Format()]
        value["muted"] = muted
        value["volumePercent"] = volume
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }
}
