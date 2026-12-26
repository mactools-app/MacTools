import Foundation
import XCTest
@testable import TranslatorPlugin

@MainActor
final class TranslatorProviderProfileStoreTests: XCTestCase {
    func testFreshStorageReturnsEmptyProfilesAndIgnoresOldSingleServiceKeys() {
        let storage = TranslatorInMemoryPluginStorage()
        storage.set("https://gateway.example.com/v1", forKey: "translator.openai.base-url")
        storage.set("gpt-test", forKey: "translator.openai.model")
        storage.set("翻译：{{text}}", forKey: "translator.openai.prompt-template")
        let store = TranslatorProviderProfileStore(storage: storage)

        XCTAssertEqual(store.loadProfiles(), [])
    }

    func testSaveProfilesPersistsNormalizedJSONAndAllowsEmptyList() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let store = TranslatorProviderProfileStore(storage: storage)
        let profile = TranslatorProviderProfile(
            id: "deepseek",
            name: "  DeepSeek  ",
            isEnabled: true,
            baseURL: "  https://api.deepseek.com/chat/completions  ",
            model: "  deepseek-flash  ",
            promptTemplate: "{{text}}"
        )

        try store.saveProfiles([profile])

        let reloaded = store.loadProfiles()
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded[0].name, "DeepSeek")
        XCTAssertEqual(reloaded[0].baseURL, "https://api.deepseek.com/chat/completions")
        XCTAssertEqual(reloaded[0].model, "deepseek-flash")

        try store.saveProfiles([])
        XCTAssertEqual(store.loadProfiles(), [])
    }

    func testSaveProfilesPreservesUserOrder() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let store = TranslatorProviderProfileStore(storage: storage)
        let deepSeek = TranslatorProviderProfile(id: "deepseek", name: "DeepSeek")
        let openAI = TranslatorProviderProfile(id: "openai", name: "OpenAI")

        try store.saveProfiles([deepSeek, openAI])

        XCTAssertEqual(store.loadProfiles().map(\.id), ["deepseek", "openai"])
    }

    func testDisabledDraftProfileCanHaveInvalidConfiguration() {
        let profile = TranslatorProviderProfile(
            name: "草稿",
            isEnabled: false,
            baseURL: "",
            model: "",
            promptTemplate: ""
        )

        XCTAssertNotNil(profile.validationError)
    }

    func testMakeProfileFromPresetsUsesContractValuesStartsDisabledAndDeduplicatesNames() {
        let storage = TranslatorInMemoryPluginStorage()
        let store = TranslatorProviderProfileStore(storage: storage)

        let openAI = store.makeProfile(preset: .openAI, existingProfiles: [])
        XCTAssertEqual(openAI.name, "OpenAI")
        XCTAssertEqual(openAI.baseURL, "https://api.openai.com")
        XCTAssertEqual(openAI.model, "gpt-6-luna")
        XCTAssertEqual(openAI.reasoningEffort, .none)
        XCTAssertFalse(openAI.isEnabled)

        let deepSeek = store.makeProfile(preset: .deepSeek, existingProfiles: [openAI])
        XCTAssertEqual(deepSeek.name, "DeepSeek")
        XCTAssertEqual(deepSeek.baseURL, "https://api.deepseek.com/chat/completions")
        XCTAssertEqual(deepSeek.model, "deepseek-flash")
        XCTAssertEqual(deepSeek.reasoningEffort, .none)
        XCTAssertFalse(deepSeek.isEnabled)

        let gemini = store.makeProfile(preset: .gemini, existingProfiles: [openAI, deepSeek])
        XCTAssertEqual(gemini.name, "Gemini")
        XCTAssertEqual(gemini.baseURL, "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")
        XCTAssertEqual(gemini.model, "gemini-helium")
        XCTAssertEqual(gemini.reasoningEffort, .automatic)
        XCTAssertFalse(gemini.isEnabled)

        let custom = store.makeProfile(preset: .custom, existingProfiles: [openAI, deepSeek, gemini])
        XCTAssertEqual(custom.name, "自定义服务")
        XCTAssertEqual(custom.baseURL, "")
        XCTAssertEqual(custom.model, "")
        XCTAssertEqual(custom.reasoningEffort, .automatic)
        XCTAssertFalse(custom.isEnabled)

        let secondOpenAI = store.makeProfile(preset: .openAI, existingProfiles: [openAI])
        XCTAssertEqual(secondOpenAI.name, "OpenAI 2")
        let thirdOpenAI = store.makeProfile(preset: .openAI, existingProfiles: [openAI, secondOpenAI])
        XCTAssertEqual(thirdOpenAI.name, "OpenAI 3")
    }

    func testLegacyProfileJSONWithoutReasoningEffortDecodesAsAutomatic() {
        let storage = TranslatorInMemoryPluginStorage()
        let legacyJSON = Data(
            """
            [
              {
                "id": "legacy-openai",
                "name": "OpenAI",
                "isEnabled": true,
                "baseURL": "https://api.openai.com",
                "model": "gpt-4o",
                "promptTemplate": "{{text}}"
              }
            ]
            """.utf8
        )
        storage.set(legacyJSON, forKey: TranslatorConstants.StorageKey.providerProfiles)
        let store = TranslatorProviderProfileStore(storage: storage)

        let profiles = store.loadProfiles()
        XCTAssertEqual(profiles.count, 1)
        XCTAssertEqual(profiles[0].id, "legacy-openai")
        XCTAssertEqual(profiles[0].reasoningEffort, .automatic)
    }

    func testProfileScopedSecretAccountNameIsStable() {
        XCTAssertEqual(
            OpenAICompatibleSecretStore.account(profileID: "deepseek"),
            "translator.provider.deepseek.api-key"
        )
    }
}
