import Foundation
import MacToolsPluginKit

private final class MacSettingsResourceToken {}

/// The static plugin core is linked into its resource-bearing dynamic bundle.
/// Resolve each lookup against the host's current language, with English fallback.
enum MacSettingsStrings {
    static let resourceBundle = Bundle(for: MacSettingsResourceToken.self)
    private static let defaultChineseBundle: Bundle? = {
        guard let path = resourceBundle.path(forResource: "zh-Hans", ofType: "lproj") else {
            return nil
        }
        return Bundle(path: path)
    }()
    @TaskLocal static var bundleOverride: Bundle?

    static var activeBundle: Bundle {
        bundleOverride ?? resourceBundle
    }

    static func text(_ english: String) -> String {
        PluginRuntimeLocalization.string(english, defaultValue: english, table: "MacSettings",
                                         bundle: activeBundle)
    }

    static func format(_ english: String, _ arguments: CVarArg...) -> String {
        String(format: text(english), locale: PluginRuntimeLocalization.locale, arguments: arguments)
    }

    static func searchAliases(for english: String) -> [String] {
        guard let chinese = chineseAliasBundle() else { return [english] }
        return [english, chinese.localizedString(forKey: english, value: english, table: "MacSettings")]
    }

    private static func chineseAliasBundle() -> Bundle? {
        if let override = bundleOverride {
            guard let path = override.path(forResource: "zh-Hans", ofType: "lproj") else { return nil }
            return Bundle(path: path)
        }
        return defaultChineseBundle
    }
}

/// Store the source key, not the translated value, in long-lived catalog models.
/// User-entered names, paths, setting IDs, and stored values never use this wrapper.
@propertyWrapper
struct MacSettingsLocalized: Codable, Equatable, Hashable, Sendable {
    private let source: String
    init(wrappedValue: String) { source = wrappedValue }
    var wrappedValue: String { MacSettingsStrings.text(source) }
    var projectedValue: String { source }

    init(from decoder: Decoder) throws {
        source = try decoder.singleValueContainer().decode(String.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(source)
    }
}
