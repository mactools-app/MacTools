import Foundation
import MacToolsPluginKit

@MainActor
protocol WebMaskConfigurationStoring: AnyObject {
    var configuration: WebMaskConfiguration { get set }
    /// Mutates the stored configuration inside one read-modify-write cycle.
    func update(_ transform: (inout WebMaskConfiguration) -> Void)
    func reset()
}

/// Persists the plugin configuration. Every write goes through `normalize()` so
/// a partially edited value can never be stored out of range.
@MainActor
final class WebMaskConfigurationStore: WebMaskConfigurationStoring {
    private enum StorageKey {
        static let configuration = "web-mask.configuration"
    }

    private let storage: PluginStorage
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        context: PluginRuntimeContext = PluginRuntimeContext(pluginID: "web-mask"),
        storage: PluginStorage? = nil
    ) {
        self.storage = storage ?? context.storage
    }

    var configuration: WebMaskConfiguration {
        get {
            WebMaskConfiguration.decode(from: storage.data(forKey: StorageKey.configuration))
        }
        set {
            var normalized = newValue
            normalized.normalize()
            guard let data = try? encoder.encode(normalized) else {
                storage.removeObject(forKey: StorageKey.configuration)
                return
            }
            storage.set(data, forKey: StorageKey.configuration)
        }
    }

    /// Mutates the stored configuration inside one read-modify-write cycle.
    func update(_ transform: (inout WebMaskConfiguration) -> Void) {
        var configuration = self.configuration
        transform(&configuration)
        self.configuration = configuration
    }

    func reset() {
        storage.removeObject(forKey: StorageKey.configuration)
    }
}
