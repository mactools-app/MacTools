import AppKit
import CoreServices
import MacToolsPluginKit

/// Automation grants are scoped to a sender and a target. A grant for another
/// application (or a plugin that controls multiple apps) cannot stand in here.
@MainActor
final class SystemEventsPermission {
    nonisolated static let pluginID = "auto-hide-menu-bar"

    enum Status: Sendable {
        case onDemand, granted, denied, unavailable

        init(result: OSStatus) {
            switch result {
            case OSStatus(noErr): self = .granted
            case OSStatus(errAEEventWouldRequireUserConsent): self = .onDemand
            case OSStatus(errAEEventNotPermitted): self = .denied
            default: self = .unavailable
            }
        }

        var canRequest: Bool { self == .onDemand || self == .unavailable }

        func presentation(fallback: PluginPermissionState) -> PluginPermissionState {
            switch self {
            case .onDemand: return fallback
            case .granted: return PluginPermissionState(isGranted: true, footnote: nil)
            case .denied: return PluginPermissionState(isGranted: false, footnote: nil)
            case .unavailable:
                return PluginPermissionState(
                    isGranted: false,
                    footnote: AppL10n.plugins("plugin.permission.systemEventsUnavailable", defaultValue: "无法检查“系统事件”权限。请重试，或在功能面板中切换菜单栏自动隐藏。"),
                    statusText: fallback.statusText,
                    statusSystemImage: fallback.statusSystemImage,
                    statusTone: .neutral
                )
            }
        }
    }

    private(set) var status = Status.onDemand
    private enum Operation { case idle, checking, queued, requesting }
    private var operation = Operation.idle

    nonisolated static func matches(pluginID: String, permissionID: String) -> Bool {
        pluginID == self.pluginID && permissionID == "automation"
    }

    func update(
        request: Bool,
        determine: @MainActor (Bool) async -> Status = SystemEventsPermission.determine,
        onChange: () -> Void
    ) async {
        guard operation == .idle else {
            if request && operation == .checking { operation = .queued }
            return
        }
        operation = request ? .requesting : .checking
        var result = await determine(request)
        // A click during a passive check must not be lost or race its result.
        if operation == .queued {
            operation = .requesting
            result = await determine(true)
        }
        operation = .idle
        guard status != result else { return }
        status = result
        onChange()
    }

    private static func determine(request: Bool) async -> Status {
        // AEDeterminePermissionToAutomateTarget requires a running target.
        // Never launch it as a side effect of displaying a settings page.
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systemevents").isEmpty {
            guard request else { return .onDemand }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            do {
                _ = try await NSWorkspace.shared.openApplication(
                    at: URL(fileURLWithPath: "/System/Library/CoreServices/System Events.app"),
                    configuration: configuration
                )
            } catch {
                return .unavailable
            }
        }
        return await Task.detached(priority: .userInitiated) {
            let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.systemevents")
            guard let address = target.aeDesc else { return Status.unavailable }
            return withExtendedLifetime(target) {
                Status(result: AEDeterminePermissionToAutomateTarget(
                    address, AEEventClass(typeWildCard), AEEventID(typeWildCard), request
                ))
            }
        }.value
    }
}
