import CoreAudio
import Foundation
import OSLog
import SwiftUI
import MacToolsPluginKit

public final class MicrophoneMutePluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        MicrophoneMutePluginProvider(context: context)
    }
}

@MainActor
private struct MicrophoneMutePluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [MicrophoneMutePlugin(localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

enum MicrophoneInputState {
    case unavailable
    case available(isMuted: Bool?)
}

enum MicrophoneMuteWriteResult {
    case succeeded(observedMuted: Bool)
    case unavailable
    case failed(observedMuted: Bool?)
}

protocol MicrophoneControlling {
    func readInputState() -> MicrophoneInputState
    func setMuteState(_ muted: Bool) -> MicrophoneMuteWriteResult
}

struct CoreAudioMicrophoneController: MicrophoneControlling {
    func readInputState() -> MicrophoneInputState {
        guard let deviceID = Self.defaultInputDeviceID() else {
            return .unavailable
        }
        return .available(isMuted: Self.getMuteState(deviceID: deviceID))
    }

    func setMuteState(_ muted: Bool) -> MicrophoneMuteWriteResult {
        guard let deviceID = Self.defaultInputDeviceID() else {
            return .unavailable
        }
        return Self.applyMuteState(deviceID: deviceID, muted: muted)
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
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
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &mute)
        guard status == noErr else { return nil }
        return mute != 0
    }

    private static func applyMuteState(deviceID: AudioDeviceID, muted: Bool) -> MicrophoneMuteWriteResult {
        var mute: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr,
              settable.boolValue else {
            return defaultInputDeviceID() == nil
                ? .unavailable
                : .failed(observedMuted: getMuteState(deviceID: deviceID))
        }
        let status = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &mute)
        guard status == noErr else {
            return defaultInputDeviceID() == nil
                ? .unavailable
                : .failed(observedMuted: getMuteState(deviceID: deviceID))
        }
        if let observed = getMuteState(deviceID: deviceID) {
            return observed == muted
                ? .succeeded(observedMuted: observed)
                : .failed(observedMuted: observed)
        }
        return defaultInputDeviceID() == nil
            ? .unavailable
            : .succeeded(observedMuted: muted)
    }
}

@MainActor
final class MicrophoneMutePlugin: MacToolsPlugin, PluginPanelCompactSwitchProviding, PluginActionProviding {
    var compactSwitchItemIDs: Set<String> { ["control"] }

    var panelItems: [PluginPanelItem] {
        let state = rowState
        return [
            .row(id: "control", initialPlacement: .featurePanel,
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
    }

    private enum ValidatedAction {
        case toggle
        case setEnabled(Bool)
    }

    private enum MuteOutcome {
        case succeeded
        case noInputDevice
        case failed(targetMuted: Bool)
    }

    private enum ErrorState {
        case muteFailed
        case unmuteFailed
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "microphone-mute",
            title: localization.string("metadata.title", defaultValue: "麦克风静音"),
            iconName: "mic.slash",
            iconTint: Color(nsColor: .systemRed),
            order: 47,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "快速静音或恢复默认麦克风输入"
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
        category: "MicrophoneMutePlugin"
    )
    private let localization: PluginLocalization
    private let controller: any MicrophoneControlling
    private var hasInputDevice: Bool
    private var isMuted: Bool
    private var lastErrorState: ErrorState?

    private var noInputDeviceMessage: String {
        localization.string("error.noInputDevice", defaultValue: "未检测到可用的麦克风输入设备")
    }

    private var lastErrorMessage: String? {
        switch lastErrorState {
        case .muteFailed:
            failureMessage(for: true)
        case .unmuteFailed:
            failureMessage(for: false)
        case nil:
            nil
        }
    }

    private var statusSubtitle: String {
        guard hasInputDevice else {
            return noInputDeviceMessage
        }
        return isMuted
            ? localization.string("panel.subtitle.muted", defaultValue: "已静音")
            : localization.string("panel.subtitle.unmuted", defaultValue: "未静音")
    }

    init(
        controller: any MicrophoneControlling = CoreAudioMicrophoneController(),
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.localization = localization
        self.controller = controller
        switch controller.readInputState() {
        case .unavailable:
            self.hasInputDevice = false
            self.isMuted = false
        case let .available(observedMuted):
            self.hasInputDevice = true
            self.isMuted = observedMuted ?? false
        }
    }

    var rowState: PluginPanelRowState {
        PluginPanelRowState(
            subtitle: statusSubtitle,
            isOn: isMuted,
            isEnabled: hasInputDevice,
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
                title: localization.string("metadata.title", defaultValue: "麦克风静音"),
                description: localization.string("metadata.description", defaultValue: "快速静音或恢复默认麦克风输入"),
                keywords: toggleActionKeywords,
                systemImage: metadata.iconName,
                confirmation: toggleConfirmation,
                externalInvocationPolicy: .confirmAlways,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
            ActionDefinition(
                key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
                title: localization.string(
                    "action.setMute.title",
                    defaultValue: "设置麦克风静音"
                ),
                description: localization.string(
                    "metadata.description",
                    defaultValue: "快速静音或恢复默认麦克风输入"
                ),
                keywords: setEnabledActionKeywords,
                systemImage: metadata.iconName,
                parameters: [
                    ActionParameterDefinition(
                        id: "enabled",
                        title: localization.string(
                            "action.setMute.title",
                            defaultValue: "设置麦克风静音"
                        ),
                        kind: .boolean
                    ),
                ],
                confirmation: toggleConfirmation,
                externalInvocationPolicy: .confirmAlways,
                capabilities: [.automatic, .background, .foregroundInteractive]
            ),
        ]
    }

    var actionCatalogEntries: [ActionCatalogEntry] {
        [
            ActionCatalogEntry(
                reference: toggleActionReference,
                title: isMuted
                    ? localization.string("action.unmute.title", defaultValue: "恢复麦克风")
                    : localization.string("action.mute.title", defaultValue: "麦克风静音"),
                subtitle: statusSubtitle,
                presentationState: hasInputDevice ? (isMuted ? .active : .inactive) : nil
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: true),
                title: localization.string("action.mute.title", defaultValue: "麦克风静音")
            ),
            ActionCatalogEntry(
                reference: actionReference(enabled: false),
                title: localization.string("action.unmute.title", defaultValue: "恢复麦克风")
            ),
        ]
    }

    func actionAvailability(for reference: ActionReference) -> ActionAvailability {
        guard validatedAction(for: reference) != nil else {
            return .unavailable(PluginKitLocalization.actionInvalidParameters)
        }
        switch controller.readInputState() {
        case .unavailable:
            return .unavailable(noInputDeviceMessage)
        case .available:
            return .available
        }
    }

    func refresh() {
        switch controller.readInputState() {
        case .unavailable:
            syncUnavailableState()
        case let .available(observedMuted):
            let nextMuted = observedMuted ?? isMuted
            if !hasInputDevice || nextMuted != isMuted {
                hasInputDevice = true
                isMuted = nextMuted
                onStateChange?()
            }
        }
    }

    func handleAction(_ action: PluginPanelAction) {
        guard case let .setSwitch(enable) = action else { return }
        _ = applyMute(enable)
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        PluginPermissionState(isGranted: true, footnote: nil)
    }

    func handlePermissionAction(id: String) {}
    func handleSettingsAction(_ action: PluginSettingsAction) {}
    func handleShortcutAction(id: String) {}

    func beginAction(_ invocation: ActionInvocation) throws -> ActionExecutionHandle {
        guard let action = validatedAction(for: invocation.reference) else {
            return ActionExecutionHandle {
                .failed(message: PluginKitLocalization.actionInvalidParameters)
            }
        }

        return ActionExecutionHandle { [weak self] in
            guard let self, !Task.isCancelled else {
                return .cancelled
            }

            let targetMuted: Bool
            switch action {
            case .toggle:
                switch self.controller.readInputState() {
                case .unavailable:
                    self.syncUnavailableState()
                    return .failed(message: self.noInputDeviceMessage)
                case let .available(observedMuted):
                    targetMuted = !(observedMuted ?? self.isMuted)
                }
            case let .setEnabled(enabled):
                targetMuted = enabled
            }

            switch self.applyMute(targetMuted) {
            case .succeeded:
                return .succeeded()
            case .noInputDevice:
                return .failed(message: self.noInputDeviceMessage)
            case let .failed(targetMuted):
                return .failed(message: self.failureMessage(for: targetMuted))
            }
        }
    }

    private var baseActionKeywords: [String] {
        [
            localization.string("metadata.title", defaultValue: "麦克风静音"),
            localization.string("metadata.description", defaultValue: "快速静音或恢复默认麦克风输入"),
            localization.string("action.mute.title", defaultValue: "麦克风静音"),
            localization.string("action.unmute.title", defaultValue: "恢复麦克风"),
            "microphone",
            "mic",
            "mute",
            "unmute",
            "audio",
            "audio input",
            "麦克风",
            "静音",
            "取消静音",
            "恢复麦克风",
            "话筒",
        ]
    }

    private var toggleActionKeywords: [String] {
        Self.deduplicatedKeywords(baseActionKeywords + ["toggle", "切换麦克风"])
    }

    private var setEnabledActionKeywords: [String] {
        Self.deduplicatedKeywords(
            baseActionKeywords + [
                localization.string("action.setMute.title", defaultValue: "设置麦克风静音"),
                "set",
                "enabled",
                "设置麦克风静音",
            ]
        )
    }

    private static func deduplicatedKeywords(_ keywords: [String]) -> [String] {
        var seen: Set<String> = []
        return keywords.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func validatedAction(for reference: ActionReference) -> ValidatedAction? {
        guard reference.key.providerID == metadata.id,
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
                  case let .boolean(enabled)? = reference.parameters["enabled"] else {
                return nil
            }
            return .setEnabled(enabled)
        default:
            return nil
        }
    }

    private func failureMessage(for targetMuted: Bool) -> String {
        targetMuted
            ? localization.string("error.muteFailed", defaultValue: "静音操作失败")
            : localization.string("error.unmuteFailed", defaultValue: "取消静音失败")
    }

    private func syncUnavailableState() {
        guard hasInputDevice else { return }
        hasInputDevice = false
        isMuted = false
        lastErrorState = nil
        onStateChange?()
    }

    private func actionReference(enabled: Bool) -> ActionReference {
        ActionReference(
            key: ActionKey(providerID: metadata.id, actionID: ActionID.setEnabled),
            parameters: try! ActionParameterSet(["enabled": .boolean(enabled)])
        )
    }

    private var toggleActionReference: ActionReference {
        ActionReference(key: ActionKey(providerID: metadata.id, actionID: ActionID.toggle))
    }

    private var toggleConfirmation: ActionConfirmation {
        ActionConfirmation(
            title: localization.string(
                "action.confirmation.title",
                defaultValue: "确认更改麦克风状态"
            ),
            message: localization.string(
                "action.confirmation.message",
                defaultValue: "外部运行链接将更改默认麦克风的静音状态。"
            ),
            confirmButtonTitle: localization.string(
                "action.confirmation.confirm",
                defaultValue: "继续"
            )
        )
    }

    @discardableResult
    private func applyMute(_ muted: Bool) -> MuteOutcome {
        switch controller.setMuteState(muted) {
        case let .succeeded(observedMuted):
            hasInputDevice = true
            isMuted = observedMuted
            lastErrorState = nil
            onStateChange?()
            return .succeeded
        case .unavailable:
            syncUnavailableState()
            return .noInputDevice
        case let .failed(observedMuted):
            hasInputDevice = true
            if let observedMuted {
                isMuted = observedMuted
            }
            logger.error("Failed to set mute to \(muted, privacy: .public)")
            lastErrorState = muted ? .muteFailed : .unmuteFailed
            onStateChange?()
            return .failed(targetMuted: muted)
        }
    }
}
