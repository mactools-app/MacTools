import Foundation
import MacToolsPluginKit

enum TranslatorServicePreset: String, CaseIterable, Identifiable, Equatable, Sendable {
    case openAI
    case deepSeek
    case gemini
    case custom

    var id: String { rawValue }

    var baseURL: String {
        switch self {
        case .openAI:
            return "https://api.openai.com"
        case .deepSeek:
            return "https://api.deepseek.com/chat/completions"
        case .gemini:
            return "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
        case .custom:
            return ""
        }
    }

    var model: String {
        switch self {
        case .openAI:
            return "gpt-6-luna"
        case .deepSeek:
            return "deepseek-flash"
        case .gemini:
            return "gemini-helium"
        case .custom:
            return ""
        }
    }

    func displayName(localization: PluginLocalization = PluginLocalization(bundle: .main)) -> String {
        switch self {
        case .openAI:
            return "OpenAI"
        case .deepSeek:
            return "DeepSeek"
        case .gemini:
            return "Gemini"
        case .custom:
            return localization.string("settings.preset.custom", defaultValue: "自定义服务")
        }
    }
}

struct TranslatorProviderProfile: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var isEnabled: Bool
    var baseURL: String
    var model: String
    var promptTemplate: String

    init(
        id: String = UUID().uuidString,
        name: String,
        isEnabled: Bool = true,
        baseURL: String = TranslatorServicePreset.openAI.baseURL,
        model: String = TranslatorServicePreset.openAI.model,
        promptTemplate: String = OpenAICompatibleConfiguration.defaultPromptTemplate
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.baseURL = baseURL
        self.model = model
        self.promptTemplate = promptTemplate
    }

    var normalizedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var configuration: OpenAICompatibleConfiguration {
        OpenAICompatibleConfiguration(
            baseURL: baseURL,
            model: model,
            promptTemplate: promptTemplate
        )
    }

    var validationError: TranslatorProviderProfileValidationError? {
        if normalizedName.isEmpty {
            return .blankName
        }

        if let configurationError = configuration.validationError {
            return .configuration(configurationError)
        }

        return nil
    }

    func normalized() -> TranslatorProviderProfile {
        var copy = self
        copy.name = normalizedName
        copy.baseURL = configuration.normalizedBaseURL
        copy.model = configuration.normalizedModel
        return copy
    }
}

enum TranslatorProviderProfileValidationError: Error, Equatable, Sendable {
    case blankName
    case configuration(OpenAICompatibleConfigurationError)
}

extension TranslatorProviderProfileValidationError: LocalizedError {
    var errorDescription: String? {
        errorDescription()
    }

    func errorDescription(localization: PluginLocalization = PluginLocalization(bundle: .main)) -> String {
        switch self {
        case .blankName:
            return localization.string("providerProfile.error.blankName", defaultValue: "服务名称不能为空。")
        case let .configuration(error):
            return error.errorDescription(localization: localization)
        }
    }
}

@MainActor
struct TranslatorProviderProfileStore {
    let storage: PluginStorage
    let localization: PluginLocalization

    init(
        storage: PluginStorage,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.storage = storage
        self.localization = localization
    }

    func loadProfiles() -> [TranslatorProviderProfile] {
        guard let data = storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles),
              let profiles = try? JSONDecoder().decode([TranslatorProviderProfile].self, from: data)
        else {
            return []
        }

        var seenIDs = Set<String>()
        return profiles.filter { seenIDs.insert($0.id).inserted }
    }

    func saveProfiles(_ profiles: [TranslatorProviderProfile]) throws {
        let normalizedProfiles = profiles.map { $0.normalized() }
        let data = try JSONEncoder().encode(normalizedProfiles)
        let previous = storage.object(forKey: TranslatorConstants.StorageKey.providerProfiles)
        storage.set(data, forKey: TranslatorConstants.StorageKey.providerProfiles)
        guard storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles) == data else {
            if let previous { storage.set(previous, forKey: TranslatorConstants.StorageKey.providerProfiles) }
            else { storage.removeObject(forKey: TranslatorConstants.StorageKey.providerProfiles) }
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func makeProfile(
        preset: TranslatorServicePreset,
        existingProfiles: [TranslatorProviderProfile]
    ) -> TranslatorProviderProfile {
        let baseName = preset.displayName(localization: localization)
        let existingNames = Set(existingProfiles.map(\.normalizedName))
        var candidate = baseName
        var suffix = 2

        while existingNames.contains(candidate) {
            candidate = "\(baseName) \(suffix)"
            suffix += 1
        }

        return TranslatorProviderProfile(
            name: candidate,
            isEnabled: false,
            baseURL: preset.baseURL,
            model: preset.model,
            promptTemplate: OpenAICompatibleConfiguration.defaultPromptTemplate(localization: localization)
        )
    }
}
