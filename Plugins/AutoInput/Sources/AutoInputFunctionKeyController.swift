import Foundation
import IOKit.hidsystem

/// Reads the baseline "Use F1, F2, etc. as standard function keys" setting and
/// switches the transient per-application top-row mode via the live HID system.
///
/// The controller intentionally avoids synchronizing or rewriting `.GlobalPreferences`
/// on every application switch. It reads `com.apple.keyboard.fnState` without
/// synchronizing the global domain and updates `HIDFKeyMode` directly so per-app
/// switching never stalls on disk flushes, restoring the baseline HID state when
/// switching away or deactivating.
@MainActor
protocol AutoInputFunctionKeyControlling: AnyObject {
    var isStandardFunctionKeysEnabled: Bool { get }

    @discardableResult
    func setStandardFunctionKeysEnabled(_ isEnabled: Bool) -> Bool
}

@MainActor
final class SystemAutoInputFunctionKeyController: AutoInputFunctionKeyControlling {
    private static let fnStatePreferenceKey = "com.apple.keyboard.fnState" as CFString
    private static let fnModeKey = kIOHIDFKeyModeKey as CFString

    private var hidSystemConnection: io_connect_t = 0

    deinit {
        if hidSystemConnection != 0 {
            IOServiceClose(hidSystemConnection)
        }
    }

    var isStandardFunctionKeysEnabled: Bool {
        let value: Any? = CFPreferencesCopyValue(
            Self.fnStatePreferenceKey,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        switch value {
        case let value as Bool: return value
        case let value as NSNumber: return value.boolValue
        default: return false
        }
    }

    @discardableResult
    func setStandardFunctionKeysEnabled(_ isEnabled: Bool) -> Bool {
        applyToHIDSystem(isEnabled)
    }

    /// Applies the top-row behavior to the running HID system so it takes effect at once.
    private func applyToHIDSystem(_ isEnabled: Bool) -> Bool {
        if writeHIDMode(isEnabled) { return true }
        // A cached connection can go stale after sleep, a driver restart, or a HID system
        // relaunch. Reconnecting once keeps one transient failure from disabling every
        // later write for the rest of the session.
        invalidateHIDConnection()
        return writeHIDMode(isEnabled)
    }

    private func writeHIDMode(_ isEnabled: Bool) -> Bool {
        guard let connection = hidConnection() else { return false }
        let value = (isEnabled ? 1 : 0) as CFNumber
        let result = IOHIDSetCFTypeParameter(connection, Self.fnModeKey, value)
        guard result == KERN_SUCCESS else {
            invalidateHIDConnection()
            return false
        }
        return true
    }

    private func hidConnection() -> io_connect_t? {
        if hidSystemConnection != 0 {
            return hidSystemConnection
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var connection: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection) == kIOReturnSuccess,
              connection != 0 else {
            return nil
        }
        hidSystemConnection = connection
        return connection
    }

    private func invalidateHIDConnection() {
        guard hidSystemConnection != 0 else { return }
        IOServiceClose(hidSystemConnection)
        hidSystemConnection = 0
    }
}
