import Foundation
import MacToolsPluginKit

struct AIAssistantPromptStoreValidationError: Error, Equatable, Sendable, LocalizedError {
    enum Reason: Equatable, Sendable {
        case blankPromptID
        case duplicatePromptID(String)
        case blankPromptName
        case blankPromptTemplate
        case nonFiniteTemperature
    }

    let reason: Reason
    let errorDescription: String?

    init(
        reason: Reason,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.reason = reason
        self.errorDescription = Self.localizedMessage(for: reason, localization: localization)
    }

    private static func localizedMessage(
        for reason: Reason,
        localization: PluginLocalization
    ) -> String {
        switch reason {
        case .blankPromptName:
            return localization.string("settings.prompt.error.emptyName", defaultValue: "模板名称不能为空")
        case .blankPromptTemplate:
            return localization.string("prompt.error.missingTextPlaceholder", defaultValue: "提示词必须包含 {{text}}。")
        case .blankPromptID, .duplicatePromptID, .nonFiniteTemperature:
            return CocoaError(.fileWriteUnknown).localizedDescription
        }
    }
}

@MainActor
struct AIAssistantPromptStore {
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    let storage: PluginStorage
    let localization: PluginLocalization

    init(
        storage: PluginStorage,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.storage = storage
        self.localization = localization
    }

    func loadPrompts() -> [AIAssistantPrompt] {
        if let data = storage.data(forKey: AIAssistantConstants.StorageKey.prompts),
           let decoded = try? Self.decoder.decode([AIAssistantPrompt].self, from: data),
           let prompts = Self.sanitizeLoadedPrompts(decoded) {
            return prompts
        }

        return Self.defaultPrompts(localization: localization)
    }

    func savePrompts(_ prompts: [AIAssistantPrompt]) throws {
        try validatePrompts(prompts)

        let data = try Self.encoder.encode(prompts)
        let key = AIAssistantConstants.StorageKey.prompts
        let previous = storage.object(forKey: key)
        storage.set(data, forKey: key)
        guard storage.data(forKey: key) == data else {
            if let previous {
                storage.set(previous, forKey: key)
            } else {
                storage.removeObject(forKey: key)
            }
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func validatePrompts(_ prompts: [AIAssistantPrompt]) throws {
        var seenIDs = Set<String>()
        seenIDs.reserveCapacity(prompts.count)

        for prompt in prompts {
            if let reason = Self.validationFailure(for: prompt, seenIDs: &seenIDs) {
                throw AIAssistantPromptStoreValidationError(reason: reason, localization: localization)
            }
        }
    }

    func makeNewPrompt(existing: [AIAssistantPrompt]) -> AIAssistantPrompt {
        let existingNames = Set(existing.map(\.normalizedName))
        var index = existing.count + 1

        // The localized pattern contains a numeric placeholder (%d);
        // format it, otherwise every candidate would share one constant name
        // and the dedup loop below could never terminate.
        var name = localization.format("prompt.newDefaultName", defaultValue: "新模板 %d", index)
        var attempts = 0
        while existingNames.contains(name) {
            index += 1
            name = localization.format("prompt.newDefaultName", defaultValue: "新模板 %d", index)
            attempts += 1
            if attempts >= 1000 {
                // Defensive bound: guarantee termination even if a
                // localization table ever drops the numeric placeholder.
                name = localization.format(
                    "prompt.newDefaultName",
                    defaultValue: "新模板 %d",
                    index
                ) + " (\(UUID().uuidString.prefix(4)))"
                break
            }
        }

        return AIAssistantPrompt(
            id: UUID().uuidString,
            name: name,
            template: "{{text}}",
            systemPrompt: nil,
            isEnabled: true
        )
    }

    private static func validationFailure(
        for prompt: AIAssistantPrompt,
        seenIDs: inout Set<String>
    ) -> AIAssistantPromptStoreValidationError.Reason? {
        let normalizedID = prompt.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedID.isEmpty else {
            return .blankPromptID
        }
        guard !prompt.normalizedName.isEmpty else {
            return .blankPromptName
        }
        if prompt.isEnabled,
           prompt.template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .blankPromptTemplate
        }
        guard prompt.temperature.isFinite else {
            return .nonFiniteTemperature
        }
        guard seenIDs.insert(normalizedID).inserted else {
            return .duplicatePromptID(normalizedID)
        }
        return nil
    }

    private static func sanitizeLoadedPrompts(_ prompts: [AIAssistantPrompt]) -> [AIAssistantPrompt]? {
        if prompts.isEmpty {
            return []
        }

        var seenIDs = Set<String>()
        seenIDs.reserveCapacity(prompts.count)
        var valid: [AIAssistantPrompt] = []
        valid.reserveCapacity(prompts.count)

        for prompt in prompts where validationFailure(for: prompt, seenIDs: &seenIDs) == nil {
            valid.append(prompt)
        }

        return valid.isEmpty ? nil : valid
    }

    static func defaultPrompts(localization: PluginLocalization = PluginLocalization(bundle: .main)) -> [AIAssistantPrompt] {
        [
            AIAssistantPrompt(
                id: "translate",
                name: localization.string("prompt.default.translate.name", defaultValue: "翻译"),
                template: localization.string(
                    "prompt.default.translate.template",
                    defaultValue: "请将下面的文本翻译为另一种语言：若原文是中文则译为英文，否则译为简体中文，只返回译文。\n\n{{text}}"
                ),
                systemPrompt: localization.string(
                    "prompt.default.translate.systemPrompt",
                    defaultValue: "你是一名专业的翻译助手。"
                ),
                isEnabled: true
            ),
            AIAssistantPrompt(
                id: "summarize",
                name: localization.string("prompt.default.summarize.name", defaultValue: "总结"),
                template: localization.string(
                    "prompt.default.summarize.template",
                    defaultValue: "请用简洁的语言总结下面的文本要点。\n\n{{text}}"
                ),
                systemPrompt: localization.string(
                    "prompt.default.summarize.systemPrompt",
                    defaultValue: "你是一名擅长提炼要点的助手。"
                ),
                isEnabled: true
            ),
            AIAssistantPrompt(
                id: "polish",
                name: localization.string("prompt.default.polish.name", defaultValue: "润色"),
                template: localization.string(
                    "prompt.default.polish.template",
                    defaultValue: "请润色下面的文本，使其表达更清晰、更自然，保持原意不变。\n\n{{text}}"
                ),
                systemPrompt: localization.string(
                    "prompt.default.polish.systemPrompt",
                    defaultValue: "你是一名专业的文字编辑。"
                ),
                isEnabled: true
            ),
        ]
    }
}
