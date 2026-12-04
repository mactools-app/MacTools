import MacToolsPluginKit

enum NotchHoverPanelStyle: String, Sendable {
    case morph
    case classic

    static let pluginID = "notch-hover-panel"
    static let storageKey = "notch-hover.panel-style"
    static let hostSupportKey = "MTSupportsNotchHoverPanelStyles"

    @MainActor
    static func stored(in storage: any PluginStorage) -> Self {
        storage.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .morph
    }
}

/// Speed multiplier for the notch morph. The host reads the stored value while
/// creating the panel; the plugin owns the setting and its persistence.
enum NotchHoverPanelAnimationSpeed {
    static let storageKey = "notch-hover.animation-speed"
    static let hostSupportKey = "MTSupportsNotchHoverPanelAnimationSpeed"
    static let defaultValue = 1.0
    static let allowedRange = 0.5...2.0
    static let step = 0.1

    static func clamped(_ speed: Double) -> Double {
        guard speed.isFinite else { return defaultValue }
        return min(max(speed, allowedRange.lowerBound), allowedRange.upperBound)
    }

    @MainActor
    static func stored(in storage: any PluginStorage) -> Double {
        guard let speed = storage.object(forKey: storageKey) as? Double else {
            return defaultValue
        }
        return clamped(speed)
    }
}
