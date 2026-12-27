import Carbon
import MacToolsPluginKit
import XCTest
@testable import TranslatorPlugin

@MainActor
final class TranslatorPluginTests: XCTestCase {
    func testFreshSetupStartsEmptyAutoEnablesFirstKeyedPresetAndKeepsSecondDisabled() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let profileStore = TranslatorProviderProfileStore(storage: storage)

        XCTAssertEqual(profileStore.loadProfiles(), [])
        XCTAssertEqual(plugin.engineOptions(), [])
        XCTAssertEqual(plugin.rowState.subtitle, "需要配置翻译服务")

        let openAI = profileStore.makeProfile(preset: .openAI, existingProfiles: [])
        XCTAssertFalse(openAI.isEnabled)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [openAI],
            apiKeys: [openAI.id: "sk-openai"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let reloaded = makePlugin(storage: storage, secretStore: secrets)
        let savedFirst = profileStore.loadProfiles()
        XCTAssertEqual(savedFirst.count, 1)
        XCTAssertTrue(savedFirst[0].isEnabled)
        XCTAssertEqual(try secrets.loadAPIKey(forProfileID: openAI.id), "sk-openai")
        XCTAssertEqual(reloaded.engineOptions(), [
            TranslatorEngineOption(id: openAI.id, title: "OpenAI", isSelected: true, isConfigured: true),
        ])
        XCTAssertEqual(reloaded.rowState.subtitle, "按 ⌥D 划词，⌥S 截图")

        let deepSeek = profileStore.makeProfile(preset: .deepSeek, existingProfiles: savedFirst)
        XCTAssertFalse(deepSeek.isEnabled)
        XCTAssertNil(reloaded.saveConfiguration(
            profiles: [savedFirst[0], deepSeek],
            apiKeys: [deepSeek.id: "sk-deepseek"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let savedBoth = profileStore.loadProfiles()
        XCTAssertEqual(savedBoth.map(\.isEnabled), [true, false])
        XCTAssertEqual(try secrets.loadAPIKey(forProfileID: deepSeek.id), "sk-deepseek")
        let loadsBeforeEngineOptions = secrets.loadCount
        XCTAssertEqual(reloaded.engineOptions(), [
            TranslatorEngineOption(id: openAI.id, title: "OpenAI", isSelected: true, isConfigured: true),
            TranslatorEngineOption(id: deepSeek.id, title: "DeepSeek", isSelected: false, isConfigured: true),
        ])
        XCTAssertEqual(secrets.loadCount, loadsBeforeEngineOptions)
    }

    func testDisabledValidProfileStoresTypedKeyAndChangedEndpointWithoutNewKeyIsUnauthorized() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let openAI = makeOpenAIProfile(id: "openai", isEnabled: true)
        var deepSeek = makeDeepSeekProfile(id: "deepseek", isEnabled: false)

        // Initial save stores keys for both enabled and disabled valid profiles.
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [openAI, deepSeek],
            apiKeys: [openAI.id: "sk-openai", deepSeek.id: "sk-deepseek"],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        XCTAssertEqual(secrets.saveCount, 2)
        XCTAssertTrue(PortableCredentialAuthorization(storage: storage).allows(profileID: deepSeek.id, baseURL: deepSeek.baseURL))

        // Invalid disabled profile with a typed key fails validation and writes nothing.
        let invalidDisabled = TranslatorProviderProfile(
            id: "broken",
            name: "Broken",
            isEnabled: false,
            baseURL: "",
            model: "test"
        )
        let beforeData = storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles)
        XCTAssertNotNil(plugin.saveConfiguration(
            profiles: [openAI, deepSeek, invalidDisabled],
            apiKeys: [invalidDisabled.id: "sk-broken"],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        XCTAssertEqual(secrets.saveCount, 2)
        XCTAssertEqual(storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles), beforeData)

        // Changing endpoint without typing a new key revokes usability for the new endpoint.
        deepSeek.baseURL = "https://changed.example/v1/chat/completions"
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [openAI, deepSeek],
            apiKeys: [:],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        XCTAssertFalse(PortableCredentialAuthorization(storage: storage).allows(profileID: deepSeek.id, baseURL: deepSeek.baseURL))
        XCTAssertEqual(plugin.engineOptions().first { $0.id == deepSeek.id }?.isConfigured, false)

        let reopened = makePlugin(storage: storage, secretStore: secrets)
        deepSeek.isEnabled = true
        XCTAssertNotNil(reopened.saveConfiguration(
            profiles: [openAI, deepSeek],
            apiKeys: [:],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        XCTAssertFalse(PortableCredentialAuthorization(storage: storage).allows(profileID: deepSeek.id, baseURL: deepSeek.baseURL))

        // Providing a new key authorizes the changed endpoint.
        XCTAssertNil(reopened.saveConfiguration(
            profiles: [openAI, deepSeek],
            apiKeys: [deepSeek.id: "sk-deepseek-new"],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        XCTAssertTrue(PortableCredentialAuthorization(storage: storage).allows(profileID: deepSeek.id, baseURL: deepSeek.baseURL))
    }

    func testSavingBlankAPIKeyPreservesExistingKeyAndAllowsEmptyOrAllDisabledList() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        var profile = makeOpenAIProfile(id: "openai", isEnabled: true)

        XCTAssertNil(plugin.saveConfiguration(
            profiles: [profile],
            apiKeys: [profile.id: "sk-existing"],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        let savesAfterInitial = secrets.saveCount

        profile.model = "gpt-test"
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [profile],
            apiKeys: [profile.id: ""],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        XCTAssertEqual(secrets.saveCount, savesAfterInitial)
        XCTAssertEqual(try secrets.loadAPIKey(forProfileID: profile.id), "sk-existing")

        profile.isEnabled = false
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [profile],
            apiKeys: [:],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles().map(\.isEnabled), [false])

        XCTAssertNil(plugin.saveConfiguration(
            profiles: [],
            apiKeys: [:],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles(), [])
        XCTAssertNil(try secrets.loadAPIKey(forProfileID: profile.id))
        let emptyBackup = try XCTUnwrap(plugin.makePortablePreferencesBackup())
        XCTAssertTrue(makePlugin(storage: TranslatorInMemoryPluginStorage(), secretStore: InMemoryTranslatorSecretStore())
            .restorePortablePreferencesReportingResult(from: emptyBackup))
    }

    func testOmittedTextPreservesDestinationOnlyTemplateRegardlessOfExportOptIn() throws {
        let sourceStorage = TranslatorInMemoryPluginStorage()
        let sourceSecrets = InMemoryTranslatorSecretStore()
        let source = makePlugin(storage: sourceStorage, secretStore: sourceSecrets)
        let original = makeOpenAIProfile(id: "openai", isEnabled: true)
        XCTAssertNil(source.saveConfiguration(
            profiles: [original],
            apiKeys: [original.id: "sk-src"],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        let payload = try XCTUnwrap(source.makePortablePreferencesBackup())

        for optedIn in [false, true] {
            let storage = TranslatorInMemoryPluginStorage()
            let secrets = InMemoryTranslatorSecretStore()
            let destination = makePlugin(storage: storage, secretStore: secrets)
            let draft = TranslatorProviderProfile(
                id: "private-draft",
                name: "Private draft",
                isEnabled: false,
                baseURL: "",
                model: "",
                promptTemplate: "Destination-only private {{text}}"
            )
            XCTAssertNil(destination.saveConfiguration(
                profiles: [original, draft],
                apiKeys: [original.id: "sk-dst"],
                languagePair: .init(first: .english, second: .simplifiedChinese)
            ))
            destination.handleSettingsAction(.setBoolean(controlID: "preferences-backup.include-prompt-text", value: optedIn))

            XCTAssertTrue(destination.restorePortablePreferencesReportingResult(from: payload))
            XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles(), [original, draft])
            XCTAssertEqual(storage.bool(forKey: "preferences-backup.include-prompt-text"), optedIn)
        }
    }

    func testPortableRestoreRejectsInvalidEnabledMergedTemplateWithoutMutation() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secret = InMemoryTranslatorSecretStore()
        let destination = makePlugin(storage: storage, secretStore: secret)
        let active = makeOpenAIProfile(id: "openai", isEnabled: true)
        let draft = TranslatorProviderProfile(
            id: "draft",
            name: "Draft",
            isEnabled: false,
            promptTemplate: "Unfinished private template"
        )
        XCTAssertNil(destination.saveConfiguration(
            profiles: [active, draft],
            apiKeys: [active.id: "local-key"],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        let loadsBefore = secret.loadCount
        let savesBefore = secret.saveCount
        let before = storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles)

        var enabled = draft
        enabled.isEnabled = true
        enabled.promptTemplate = "Translate {{text}}"
        let sourceStorage = TranslatorInMemoryPluginStorage()
        try TranslatorProviderProfileStore(storage: sourceStorage).saveProfiles([active, enabled])
        let source = makePlugin(storage: sourceStorage)
        let payload = try XCTUnwrap(source.makePortablePreferencesBackup())

        XCTAssertFalse(destination.restorePortablePreferencesReportingResult(from: payload))
        XCTAssertEqual(storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles), before)
        XCTAssertEqual(secret.loadCount, loadsBefore)
        XCTAssertEqual(secret.saveCount, savesBefore)

        enabled.isEnabled = false
        try TranslatorProviderProfileStore(storage: sourceStorage).saveProfiles([active, enabled])
        let disabledPayload = try XCTUnwrap(makePlugin(storage: sourceStorage).makePortablePreferencesBackup())
        XCTAssertTrue(destination.restorePortablePreferencesReportingResult(from: disabledPayload))
        XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles().first { $0.id == draft.id }, draft)
    }

    func testExcludedPromptSizeDoesNotBlockPortableExport() throws {
        let storage = TranslatorInMemoryPluginStorage()
        var profile = makeOpenAIProfile(id: "openai", isEnabled: true)
        profile.promptTemplate = String(repeating: "x", count: 1_048_577) + " {{text}}"
        try TranslatorProviderProfileStore(storage: storage).saveProfiles([profile])
        let raw = storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles)
        let plugin = makePlugin(storage: storage)

        let backup = try XCTUnwrap(plugin.makePortablePreferencesBackup())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: backup) as? [String: Any])
        let profiles = try XCTUnwrap(object["profiles"] as? [[String: Any]])
        XCTAssertTrue(profiles.allSatisfy { $0["promptTemplate"] == nil })
        XCTAssertEqual(storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles), raw)
        plugin.handleSettingsAction(.setBoolean(controlID: "preferences-backup.include-prompt-text", value: true))
        XCTAssertNil(plugin.makePortablePreferencesBackup())
        plugin.handleSettingsAction(.setBoolean(controlID: "preferences-backup.include-prompt-text", value: false))

        storage.set(Data(), forKey: "preferences-backup.restore.v2")
        XCTAssertNil(plugin.makePortablePreferencesBackup())
        storage.removeObject(forKey: "preferences-backup.restore.v2")
        XCTAssertNotNil(plugin.makePortablePreferencesBackup())
        XCTAssertEqual(storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles), raw)
    }

    func testCredentialUpgradePreservesActiveServiceBesideIncompleteDisabledDraft() throws {
        for endpoint in ["https://gateway.example/v1", "HTTPS://gateway.example/v1?api-version=2026-01-01"] {
            let storage = TranslatorInMemoryPluginStorage()
            let secret = InMemoryTranslatorSecretStore(keys: ["openai": "existing-local-key"])
            var active = makeOpenAIProfile(id: "openai", isEnabled: true)
            active.baseURL = endpoint
            let draft = TranslatorProviderProfile(id: "draft", name: "Draft", isEnabled: false, baseURL: "")
            let profiles = [active, draft]
            storage.set(try JSONEncoder().encode(profiles), forKey: TranslatorConstants.StorageKey.providerProfiles)
            let plugin = makePlugin(storage: storage, secretStore: secret)

            let grants = PortableCredentialAuthorization(storage: storage)
            XCTAssertTrue(grants.isInitialized)
            XCTAssertTrue(grants.allows(profileID: active.id, baseURL: endpoint))
            XCTAssertFalse(grants.allows(profileID: draft.id, baseURL: draft.baseURL))
            XCTAssertNil(plugin.saveConfiguration(
                profiles: profiles,
                apiKeys: [:],
                languagePair: .init(first: .english, second: .simplifiedChinese)
            ))
            XCTAssertEqual(
                try JSONDecoder().decode([TranslatorProviderProfile].self,
                    from: XCTUnwrap(storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles))),
                profiles
            )
            XCTAssertEqual(secret.loadCount, 0)
            XCTAssertEqual(secret.saveCount, 0)
        }
    }

    func testSavedIncompleteDisabledDraftTransfersWithoutCredentialAccess() throws {
        let sourceStorage = TranslatorInMemoryPluginStorage()
        let sourceSecrets = InMemoryTranslatorSecretStore()
        let source = makePlugin(storage: sourceStorage, secretStore: sourceSecrets)
        let active = makeOpenAIProfile(id: "openai", isEnabled: true)
        let draft = TranslatorProviderProfile(id: "draft", name: "", isEnabled: false, baseURL: "https://", model: "")
        XCTAssertNil(source.saveConfiguration(
            profiles: [active, draft],
            apiKeys: [active.id: "sk-src"],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))
        let data = try XCTUnwrap(source.makePortablePreferencesBackup())

        let storage = TranslatorInMemoryPluginStorage()
        let secret = InMemoryTranslatorSecretStore(keys: ["openai": "local-secret"])
        let destination = makePlugin(storage: storage, secretStore: secret)
        XCTAssertTrue(destination.restorePortablePreferencesReportingResult(from: data))
        let saved = try XCTUnwrap(storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles))
        let profiles = try JSONDecoder().decode([TranslatorProviderProfile].self, from: saved)
        XCTAssertEqual(profiles.first { $0.id == draft.id }, draft)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var incoming = try XCTUnwrap(object["profiles"] as? [[String: Any]])
        incoming[1]["isEnabled"] = true
        object["profiles"] = incoming
        XCTAssertFalse(destination.restorePortablePreferencesReportingResult(from: try JSONSerialization.data(withJSONObject: object)))
        incoming[1]["isEnabled"] = false
        incoming[1]["baseURL"] = "https://user:secret@gateway.example/v1"
        object["profiles"] = incoming
        XCTAssertFalse(destination.restorePortablePreferencesReportingResult(from: try JSONSerialization.data(withJSONObject: object)))
        XCTAssertEqual(storage.data(forKey: TranslatorConstants.StorageKey.providerProfiles), saved)
        XCTAssertEqual(secret.loadCount, 0)
        XCTAssertEqual(secret.saveCount, 0)
    }

    func testImportedEndpointRemainsQuarantinedWithoutChangingLocalConsentOrKeys() throws {
        for endpoint in ["https://imported.example/v1", "http://10.0.0.10:8000/gateway/v1", "http://[fd12::1]:8000/v1"] {
            let storage = TranslatorInMemoryPluginStorage()
            let secret = InMemoryTranslatorSecretStore(keys: ["openai": "local-secret"])
            let active = makeOpenAIProfile(id: "openai", isEnabled: true)
            storage.set(try JSONEncoder().encode([active]), forKey: TranslatorConstants.StorageKey.providerProfiles)
            let plugin = makePlugin(storage: storage, secretStore: secret)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(plugin.makePortablePreferencesBackup())) as? [String: Any])
            var profiles = try XCTUnwrap(object["profiles"] as? [[String: Any]])
            profiles[0]["baseURL"] = endpoint
            object["profiles"] = profiles
            let incoming = try JSONSerialization.data(withJSONObject: object)
            XCTAssertTrue(plugin.restorePortablePreferencesReportingResult(from: incoming))
            XCTAssertTrue(plugin.restorePortablePreferencesReportingResult(from: incoming))
            XCTAssertNotNil(plugin.makePortablePreferencesBackup())
            let reloaded = makePlugin(storage: storage, secretStore: secret)
            let id = try XCTUnwrap(profiles[0]["id"] as? String)
            XCTAssertFalse(PortableCredentialAuthorization(storage: storage).allows(profileID: id, baseURL: endpoint))
            XCTAssertEqual(secret.loadCount, 0)
            XCTAssertEqual(secret.saveCount, 0)
            XCTAssertFalse(storage.bool(forKey: "preferences-backup.include-prompt-text"))
            var edited = active
            edited.baseURL = endpoint
            XCTAssertNotNil(reloaded.saveConfiguration(
                profiles: [edited],
                apiKeys: [:],
                languagePair: .init(first: .english, second: .simplifiedChinese)
            ))
        }
    }

    func testFailedCredentialReplacementPreservesOnlyVerifiedUnchangedAccess() throws {
        for (changesKey, readFails) in [(false, false), (true, false), (false, true)] {
            let storage = TranslatorInMemoryPluginStorage()
            let secret = InMemoryTranslatorSecretStore(keys: ["openai": "original-local-key"])
            let profile = makeOpenAIProfile(id: "openai", isEnabled: true)
            storage.set(try JSONEncoder().encode([profile]), forKey: TranslatorConstants.StorageKey.providerProfiles)
            let plugin = makePlugin(storage: storage, secretStore: secret)
            var edited = profile
            edited.baseURL = "https://changed.example/v1"
            secret.saveFailure = (changesKey, readFails)
            XCTAssertNotNil(plugin.saveConfiguration(
                profiles: [edited],
                apiKeys: [edited.id: "replacement-local-key"],
                languagePair: .init(first: .english, second: .simplifiedChinese)
            ))
            let authorization = PortableCredentialAuthorization(storage: storage)
            let preservesAccess = !changesKey && !readFails
            XCTAssertEqual(authorization.allows(profileID: profile.id, baseURL: profile.baseURL), preservesAccess)
            XCTAssertFalse(authorization.allows(profileID: edited.id, baseURL: edited.baseURL))
            secret.saveFailure = nil
            let reloaded = makePlugin(storage: storage, secretStore: secret)
            XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles(), [profile])
            XCTAssertEqual(reloaded.saveConfiguration(
                profiles: [profile],
                apiKeys: [:],
                languagePair: .init(first: .english, second: .simplifiedChinese)
            ) == nil, preservesAccess)
        }
    }

    func testCredentialValidationPrecedesAllProviderWrites() throws {
        for scenario in ["A-first-B-blank", "B-first-B-blank", "both-keys-present", "B-write-fails"] {
            let storage = TranslatorInMemoryPluginStorage()
            let profile = makeOpenAIProfile(id: "openai", isEnabled: true)
            let other = TranslatorProviderProfile(id: "other", name: "Other", isEnabled: true, baseURL: "https://other.example/v1")
            let secret = InMemoryTranslatorSecretStore(keys: [profile.id: "original-local-key"])
            storage.set(try JSONEncoder().encode([profile]), forKey: TranslatorConstants.StorageKey.providerProfiles)
            let plugin = makePlugin(storage: storage, secretStore: secret)
            XCTAssertNil(plugin.saveConfiguration(
                profiles: [profile],
                apiKeys: [:],
                languagePair: .init(first: .english, second: .simplifiedChinese)
            ))

            let profiles = scenario == "B-first-B-blank" ? [other, profile] : [profile, other]
            var keys = [profile.id: "original-local-key"]
            if scenario == "both-keys-present" || scenario == "B-write-fails" { keys[other.id] = "other-key" }
            if scenario == "B-write-fails" { secret.rejectedProfileID = other.id }

            let error = plugin.saveConfiguration(
                profiles: profiles,
                apiKeys: keys,
                languagePair: .init(first: .english, second: .simplifiedChinese)
            )
            let authorization = PortableCredentialAuthorization(storage: storage)
            XCTAssertEqual(error != nil, scenario != "both-keys-present")
            XCTAssertTrue(authorization.allows(profileID: profile.id, baseURL: profile.baseURL))
            XCTAssertEqual(try secret.loadAPIKey(forProfileID: profile.id), "original-local-key")
            if error != nil {
                XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles(), [profile])
            }
            let reloaded = makePlugin(storage: storage, secretStore: secret)
            XCTAssertNil(reloaded.saveConfiguration(
                profiles: [profile],
                apiKeys: [:],
                languagePair: .init(first: .english, second: .simplifiedChinese)
            ))
        }
    }

    func testActionsShortcutsPermissionsPauseAndLegacyAssignments() async throws {
        var selectStarts = 0
        var screenshotStarts = 0
        var inputStarts = 0
        var extractStarts = 0
        let plugin = makePlugin(
            accessibilityTrustProvider: { false },
            screenRecordingPermissionProvider: { false },
            selectTranslationStarter: { selectStarts += 1 },
            screenshotTranslationStarter: { screenshotStarts += 1 },
            inputTranslationStarter: { inputStarts += 1 },
            extractTextStarter: { extractStarts += 1 }
        )

        XCTAssertEqual(plugin.actionDefinitions.map(\.key.actionID), [
            "select-translation",
            "screenshot-translation",
            "input-translation",
            "extract-text",
        ])
        XCTAssertEqual(plugin.shortcutDefinitions.map(\.defaultBinding), [
            TranslatorConstants.Defaults.selectTranslationShortcut,
            TranslatorConstants.Defaults.screenshotTranslationShortcut,
            nil,
            nil,
        ])

        // Simulate host default resolver: returns defaultBinding for each shortcut definition.
        let defaultsByID = Dictionary(uniqueKeysWithValues: plugin.shortcutDefinitions.map { ($0.id, $0.defaultBinding) })
        plugin.shortcutBindingResolver = { defaultsByID[$0] ?? nil }
        let legacyAssignments = plugin.legacyActionShortcutAssignments
        XCTAssertEqual(legacyAssignments.map(\.reference.key.actionID), [
            "select-translation",
            "screenshot-translation",
        ])
        XCTAssertEqual(legacyAssignments.map(\.binding), [
            ShortcutBinding(keyCode: UInt16(kVK_ANSI_D), modifiers: [.option]),
            ShortcutBinding(keyCode: UInt16(kVK_ANSI_S), modifiers: [.option]),
        ])

        // Permission requirements and availability when permissions are denied.
        XCTAssertEqual(
            plugin.permissionRequirementIDs(for: ActionKey(providerID: "translator", actionID: "input-translation")),
            []
        )
        XCTAssertEqual(
            plugin.permissionRequirementIDs(for: ActionKey(providerID: "translator", actionID: "extract-text")),
            ["screen-recording"]
        )
        XCTAssertFalse(plugin.actionAvailability(for: ActionReference(key: ActionKey(providerID: "translator", actionID: "select-translation"))).isAvailable)
        XCTAssertFalse(plugin.actionAvailability(for: ActionReference(key: ActionKey(providerID: "translator", actionID: "screenshot-translation"))).isAvailable)
        XCTAssertTrue(plugin.actionAvailability(for: ActionReference(key: ActionKey(providerID: "translator", actionID: "input-translation"))).isAvailable)
        XCTAssertFalse(plugin.actionAvailability(for: ActionReference(key: ActionKey(providerID: "translator", actionID: "extract-text"))).isAvailable)

        // Dispatch all four actions.
        for definition in plugin.actionDefinitions {
            let result = try await plugin.beginAction(
                ActionInvocation(reference: ActionReference(key: definition.key), source: .test, mode: .foreground)
            ).result()
            XCTAssertEqual(result, .succeeded())
        }
        XCTAssertEqual(selectStarts, 1)
        XCTAssertEqual(screenshotStarts, 1)
        XCTAssertEqual(inputStarts, 1)
        XCTAssertEqual(extractStarts, 1)

        // Pause switch makes all four actions unavailable and blocks shortcut execution.
        plugin.handleAction(.setSwitch(false))
        for definition in plugin.actionDefinitions {
            XCTAssertFalse(plugin.actionAvailability(for: ActionReference(key: definition.key)).isAvailable)
        }
        plugin.handleShortcutAction(id: "input-translation")
        XCTAssertEqual(inputStarts, 1)
    }

    func testEngineSelectionPersistsEnabledFlagsWithoutMutatingOrderOrSecrets() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        var second = makeDeepSeekProfile(id: "second", isEnabled: false)
        second.promptTemplate = "Custom prompt {{text}}"
        let unconfigured = TranslatorProviderProfile(
            id: "third",
            name: "Third",
            isEnabled: false,
            baseURL: "https://third.example/v1",
            model: "m3"
        )
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first, second, unconfigured],
            apiKeys: [first.id: "sk-1", second.id: "sk-2"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))
        let loadsBefore = secrets.loadCount
        let savesBefore = secrets.saveCount

        let options = plugin.engineOptions()
        XCTAssertEqual(secrets.loadCount, loadsBefore) // Non-interactive containsAPIKey only
        XCTAssertEqual(options, [
            TranslatorEngineOption(id: "first", title: "OpenAI", isSelected: true, isConfigured: true),
            TranslatorEngineOption(id: "second", title: "DeepSeek", isSelected: false, isConfigured: true),
            TranslatorEngineOption(id: "third", title: "Third", isSelected: false, isConfigured: false),
        ])

        // Rejects empty selection and newly enabling an unconfigured profile.
        XCTAssertNotNil(plugin.applyEngineSelection(ids: []))
        XCTAssertNotNil(plugin.applyEngineSelection(ids: ["first", "third"]))

        // Switches to second only; preserves order, prompt, endpoints, and stored keys.
        XCTAssertNil(plugin.applyEngineSelection(ids: ["second"]))
        XCTAssertEqual(secrets.loadCount, loadsBefore)
        XCTAssertEqual(secrets.saveCount, savesBefore)

        let reloaded = TranslatorProviderProfileStore(storage: storage).loadProfiles()
        XCTAssertEqual(reloaded.map(\.id), ["first", "second", "third"])
        XCTAssertEqual(reloaded.map(\.isEnabled), [false, true, false])
        XCTAssertEqual(reloaded[1].promptTemplate, "Custom prompt {{text}}")
        XCTAssertEqual(try secrets.loadAPIKey(forProfileID: "first"), "sk-1")
        XCTAssertEqual(try secrets.loadAPIKey(forProfileID: "second"), "sk-2")
    }

    func testSavingSettingsKeepsPanelOpenWhileBackupRestoreAndDeactivateCloseIt() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let panel = RecordingTranslatorPanelController()
        let plugin = makePlugin(storage: storage, secretStore: secrets, panelController: panel)
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first],
            apiKeys: [first.id: "sk-1"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        plugin.handleShortcutAction(id: TranslatorConstants.ActionID.inputTranslation)
        XCTAssertTrue(panel.isVisible)
        let closeCountAfterOpen = panel.closeCount
        let showCountAfterOpen = panel.showCount

        let second = makeDeepSeekProfile(id: "second", isEnabled: true)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first, second],
            apiKeys: [second.id: "sk-2"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.closeCount, closeCountAfterOpen)
        XCTAssertEqual(panel.showCount, showCountAfterOpen)
        XCTAssertEqual(panel.latestSnapshot?.results.map(\.id), ["first", "second"])

        // Backup restore closes the panel.
        let backup = try XCTUnwrap(plugin.makePortablePreferencesBackup())
        XCTAssertTrue(plugin.restorePortablePreferencesReportingResult(from: backup))
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.closeCount, closeCountAfterOpen + 1)

        // Deactivate closes the panel.
        plugin.handleShortcutAction(id: TranslatorConstants.ActionID.inputTranslation)
        XCTAssertTrue(panel.isVisible)
        plugin.deactivate(reason: .hostShutdown)
        XCTAssertFalse(panel.isVisible)
    }

    func testPluginExtractTextMakesZeroSecretReadsUntilSubmit() async {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let panel = RecordingTranslatorPanelController()
        let capturer = StubPluginScreenshotCapturer(
            result: .success(image: NSImage(size: NSSize(width: 10, height: 10)), selectedRect: .zero, screenFrame: .zero)
        )
        let ocr = StubPluginOCRRecognizer(text: "Extracted line")
        let plugin = TranslatorPlugin(
            context: PluginRuntimeContext(pluginID: "translator", storage: storage),
            accessibilityTrustProvider: { true },
            accessibilityTrustRequester: { _ in true },
            screenRecordingPermissionProvider: { true },
            secretStore: secrets,
            panelController: panel,
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            screenshotRegionCapturer: capturer,
            ocrTextRecognizer: ocr
        )
        let enabled = makeOpenAIProfile(id: "enabled", isEnabled: true)
        let disabled = makeDeepSeekProfile(id: "disabled", isEnabled: false)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [enabled, disabled],
            apiKeys: [enabled.id: "sk-enabled", disabled.id: "sk-disabled"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))
        let containsBeforeExtract = secrets.containsCount
        let loadsBeforeExtract = secrets.loadCount
        let savesBeforeExtract = secrets.saveCount
        let deletesBeforeExtract = secrets.deleteCount

        plugin.handleShortcutAction(id: TranslatorConstants.ActionID.extractText)
        for _ in 0 ..< 100 {
            if panel.latestSnapshot?.activity == .ready && panel.latestSnapshot?.sourceText == "Extracted line" {
                break
            }
            await Task.yield()
        }

        XCTAssertEqual(panel.latestSnapshot?.mode, .extraction)
        XCTAssertEqual(panel.latestSnapshot?.sourceText, "Extracted line")
        XCTAssertEqual(panel.latestSnapshot?.results, [])
        XCTAssertEqual(secrets.containsCount, containsBeforeExtract)
        XCTAssertEqual(secrets.loadCount, loadsBeforeExtract)
        XCTAssertEqual(secrets.saveCount, savesBeforeExtract)
        XCTAssertEqual(secrets.deleteCount, deletesBeforeExtract)
    }

    func testPrimaryPanelTogglePersistsDisabledStateAndNotifies() {
        let storage = TranslatorInMemoryPluginStorage()
        let plugin = makePlugin(storage: storage)
        var didNotify = false
        plugin.onStateChange = { didNotify = true }

        plugin.handleAction(.setSwitch(false))

        XCTAssertEqual(storage.bool(forKey: "translator.shortcut.enabled"), false)
        XCTAssertTrue(didNotify)
        XCTAssertFalse(plugin.rowState.isOn)
    }

    func testSettingsModelSyncsStoredAutoEnabledNormalizedStateAndClearsTypedKeysAfterSave() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let model = plugin.settingsModel

        XCTAssertTrue(model.profiles.isEmpty)

        model.addProfile(preset: .openAI)
        let firstID = try XCTUnwrap(model.selectedProfileID)
        XCTAssertEqual(model.profiles.count, 1)
        XCTAssertFalse(model.profiles[0].isEnabled)
        XCTAssertEqual(model.credentialStatus(for: model.profiles[0]), .missing)

        model.updateProfile(at: 0, keyPath: \.name, value: "  OpenAI Primary  ")
        model.updateProfile(at: 0, keyPath: \.model, value: "  gpt-6-luna  ")
        model.setAPIKey("sk-openai-first", for: firstID)
        model.save()

        // View model syncs the stored (auto-enabled and normalized) profile while keeping
        // the current selection and saved status.
        XCTAssertEqual(model.profiles.count, 1)
        XCTAssertTrue(model.profiles[0].isEnabled)
        XCTAssertEqual(model.profiles[0].name, "OpenAI Primary")
        XCTAssertEqual(model.profiles[0].model, "gpt-6-luna")
        XCTAssertEqual(model.selectedProfileID, firstID)
        XCTAssertNotNil(model.message)
        XCTAssertFalse(model.messageIsError)
        XCTAssertEqual(model.credentialStatus(for: model.profiles[0]), .stored)
        // Typed API keys are cleared after a successful save so later toggles or moves
        // do not rewrite the Keychain.
        XCTAssertTrue(model.apiKeys.isEmpty)
        XCTAssertEqual(secrets.saveCount, 1)
        let loadsAfterFirstSave = secrets.loadCount

        // Follow-up unrelated change (editing model + language change + adding & moving a second service)
        // must leave the first service enabled and must not rewrite or read its key again.
        model.updateProfile(at: 0, keyPath: \.model, value: "gpt-6-luna-updated")
        model.save()
        XCTAssertTrue(TranslatorProviderProfileStore(storage: storage).loadProfiles()[0].isEnabled)
        XCTAssertEqual(secrets.saveCount, 1)
        XCTAssertEqual(secrets.loadCount, loadsAfterFirstSave)

        model.setSecondLanguage(.japanese)
        XCTAssertEqual(model.savedLanguagePair, TranslatorLanguagePair(first: .simplifiedChinese, second: .japanese))
        XCTAssertTrue(TranslatorProviderProfileStore(storage: storage).loadProfiles()[0].isEnabled)
        XCTAssertEqual(secrets.saveCount, 1)
        XCTAssertEqual(secrets.loadCount, loadsAfterFirstSave)

        model.addProfile(preset: .deepSeek)
        let secondID = try XCTUnwrap(model.selectedProfileID)
        model.moveProfile(from: 1, offset: -1)
        // Moving an unsaved service updates list order in the form without storing it prematurely.
        XCTAssertEqual(model.profiles.map(\.id), [secondID, firstID])
        let storedAfterMove = TranslatorProviderProfileStore(storage: storage).loadProfiles()
        XCTAssertEqual(storedAfterMove.map(\.id), [firstID])
        XCTAssertEqual(storedAfterMove.map(\.isEnabled), [true])

        model.save()
        let storedAfterSecondSave = TranslatorProviderProfileStore(storage: storage).loadProfiles()
        XCTAssertEqual(storedAfterSecondSave.map(\.id), [secondID, firstID])
        XCTAssertEqual(storedAfterSecondSave.map(\.isEnabled), [false, true])
        XCTAssertEqual(secrets.saveCount, 1)
        XCTAssertEqual(secrets.loadCount, loadsAfterFirstSave)
    }

    func testPanelEngineSelectionUpdatesOpenSettingsModelWithoutReadingSecrets() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        let second = makeDeepSeekProfile(id: "second", isEnabled: false)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first, second],
            apiKeys: [first.id: "sk-1", second.id: "sk-2"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let model = plugin.settingsModel
        model.selectProfile(id: first.id)
        // Unsaved draft edits (changed endpoint + new typed key + newly added service) must stay intact.
        let newEndpoint = "https://new.example.com"
        model.updateProfile(at: 0, keyPath: \.baseURL, value: newEndpoint)
        model.setAPIKey("sk-new-endpoint", for: first.id)
        model.addProfile(preset: .gemini)
        let addedID = try XCTUnwrap(model.profiles.last?.id)
        let loadsBefore = secrets.loadCount

        XCTAssertNil(plugin.applyEngineSelection(ids: [second.id]))

        XCTAssertEqual(model.profiles.map(\.isEnabled), [false, true, false])
        XCTAssertEqual(model.profiles[0].baseURL, newEndpoint)
        XCTAssertEqual(model.apiKeys[first.id], "sk-new-endpoint")
        XCTAssertEqual(model.profiles.last?.id, addedID)
        XCTAssertEqual(secrets.loadCount, loadsBefore)

        // Saving binds the typed key only to the new endpoint, never to the old endpoint.
        model.save()
        XCTAssertFalse(model.messageIsError, model.message ?? "")
        let auth = PortableCredentialAuthorization(storage: storage)
        XCTAssertTrue(auth.allows(profileID: first.id, baseURL: newEndpoint))
        XCTAssertFalse(auth.allows(profileID: first.id, baseURL: first.baseURL))
    }

    func testReadingSettingsPageMakesNoSecretStoreCallsUntilVisibilityRefresh() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let setupPlugin = makePlugin(storage: storage, secretStore: secrets)
        let openAI = makeOpenAIProfile(id: "openai", isEnabled: true)
        XCTAssertNil(setupPlugin.saveConfiguration(
            profiles: [openAI],
            apiKeys: [openAI.id: "sk-openai"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let containsBefore = secrets.containsCount
        let loadsBefore = secrets.loadCount
        let savesBefore = secrets.saveCount

        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let page = try XCTUnwrap(plugin.settingsPage)
        XCTAssertEqual(secrets.containsCount, containsBefore)
        XCTAssertEqual(secrets.loadCount, loadsBefore)
        XCTAssertEqual(secrets.saveCount, savesBefore)

        // Before visibility refresh, the model does not falsely claim the stored key is missing.
        XCTAssertEqual(plugin.settingsModel.credentialStatus(for: openAI), .unknown)
        XCTAssertEqual(secrets.containsCount, containsBefore)

        // When the settings page becomes visible, non-interactive key existence is refreshed.
        page.visibilityHandler?(true)
        XCTAssertEqual(secrets.containsCount, containsBefore + 1)
        XCTAssertEqual(secrets.loadCount, loadsBefore)
        XCTAssertEqual(secrets.saveCount, savesBefore)
        XCTAssertEqual(plugin.settingsModel.credentialStatus(for: openAI), .stored)
    }

    func testSettingsModelCredentialStatusTracksEndpointReauthorizationWithoutReadingSecrets() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let model = plugin.settingsModel

        model.addProfile(preset: .openAI)
        let profileID = try XCTUnwrap(model.selectedProfileID)
        XCTAssertEqual(secrets.loadCount, 0)
        model.setAPIKey("sk-initial", for: profileID)
        model.save()
        let loadsAfterInitialSave = secrets.loadCount

        // Opening settings on a fresh plugin instance refreshes key existence on visibility without calling loadAPIKey.
        let reopened = makePlugin(storage: storage, secretStore: secrets)
        let reopenedPage = try XCTUnwrap(reopened.settingsPage)
        reopenedPage.visibilityHandler?(true)
        let reopenedModel = reopened.settingsModel
        XCTAssertEqual(reopenedModel.credentialStatus(for: reopenedModel.profiles[0]), .stored)
        XCTAssertEqual(secrets.loadCount, loadsAfterInitialSave)

        // Changing endpoint immediately flags reauthorization needed without reading Keychain.
        reopenedModel.updateProfile(at: 0, keyPath: \.baseURL, value: "https://gateway.example/v1")
        XCTAssertEqual(reopenedModel.credentialStatus(for: reopenedModel.profiles[0]), .needsReauthorization)
        XCTAssertEqual(secrets.loadCount, loadsAfterInitialSave)

        // Reverting endpoint restores stored status.
        reopenedModel.updateProfile(at: 0, keyPath: \.baseURL, value: TranslatorServicePreset.openAI.baseURL)
        XCTAssertEqual(reopenedModel.credentialStatus(for: reopenedModel.profiles[0]), .stored)
        XCTAssertEqual(secrets.loadCount, loadsAfterInitialSave)

        // Changing endpoint and saving with a replacement key re-authorizes it.
        reopenedModel.updateProfile(at: 0, keyPath: \.baseURL, value: "https://gateway.example/v1")
        reopenedModel.setAPIKey("sk-reauth", for: profileID)
        reopenedModel.save()
        XCTAssertEqual(reopenedModel.credentialStatus(for: reopenedModel.profiles[0]), .stored)
        XCTAssertTrue(reopenedModel.apiKeys.isEmpty)
    }

    func testSettingsModelAdvancedAutoExpansionAndDeleteConfirmation() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let model = plugin.settingsModel

        model.addProfile(preset: .openAI)
        let openAIID = try XCTUnwrap(model.selectedProfileID)
        XCTAssertFalse(model.isAdvancedExpanded)

        // Custom preset with no endpoint auto-opens Advanced.
        model.addProfile(preset: .custom)
        let customID = try XCTUnwrap(model.selectedProfileID)
        XCTAssertTrue(model.isAdvancedExpanded)

        // Switching back to OpenAI collapses Advanced; switching to Custom reopens it.
        model.selectProfile(id: openAIID)
        XCTAssertFalse(model.isAdvancedExpanded)
        model.selectProfile(id: customID)
        XCTAssertTrue(model.isAdvancedExpanded)

        // Validation error on prompt template opens Advanced even if collapsed.
        model.selectProfile(id: openAIID)
        model.setAPIKey("sk-openai", for: openAIID)
        model.updateProfile(at: 0, keyPath: \.promptTemplate, value: "No placeholder here")
        XCTAssertFalse(model.isAdvancedExpanded)
        model.save()
        XCTAssertTrue(model.messageIsError)
        XCTAssertTrue(model.isAdvancedExpanded)

        // Fix prompt template, save OpenAI, then confirm deleting both profiles down to empty.
        model.updateProfile(
            at: 0,
            keyPath: \.promptTemplate,
            value: OpenAICompatibleConfiguration.defaultPromptTemplate
        )
        model.save()
        XCTAssertFalse(model.messageIsError)

        // Requesting delete does not delete until confirmed.
        model.requestDeleteProfile(id: customID)
        XCTAssertEqual(model.pendingDeletionProfile?.id, customID)
        model.cancelDelete()
        XCTAssertNil(model.pendingDeletionProfile)
        XCTAssertEqual(model.profiles.count, 2)

        model.requestDeleteProfile(id: customID)
        model.confirmDeletePendingProfile()
        XCTAssertEqual(model.profiles.map(\.id), [openAIID])

        // Deleting the last remaining service is allowed and removes its stored key.
        model.requestDeleteProfile(id: openAIID)
        model.confirmDeletePendingProfile()
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles(), [])
        XCTAssertFalse(try secrets.containsAPIKey(forProfileID: openAIID))
    }

    func testSettingsModelRejectsIdenticalPreferredLanguagesWithoutOverwritingStoredPair() {
        let storage = TranslatorInMemoryPluginStorage()
        let plugin = makePlugin(storage: storage)
        let model = plugin.settingsModel

        model.setFirstLanguage(.english)
        XCTAssertNotNil(model.languageErrorMessage)
        XCTAssertEqual(model.savedLanguagePair, TranslatorLanguagePair(first: .simplifiedChinese, second: .english))

        model.setSecondLanguage(.japanese)
        XCTAssertNil(model.languageErrorMessage)
        XCTAssertEqual(model.savedLanguagePair, TranslatorLanguagePair(first: .english, second: .japanese))

        // Language pair persists across reopening the plugin.
        let reopened = makePlugin(storage: storage)
        XCTAssertEqual(
            reopened.settingsModel.savedLanguagePair,
            TranslatorLanguagePair(first: .english, second: .japanese)
        )
    }

    func testResolvedTranslationProvidersExcludesDisabledAndBlocksUnauthorizedEndpoints() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let enabledAuthorized = makeOpenAIProfile(id: "enabled-auth", isEnabled: true)
        let disabledAuthorized = makeDeepSeekProfile(id: "disabled-auth", isEnabled: false)
        let importedUnauthorized = TranslatorProviderProfile(
            id: "imported-unauth",
            name: "Imported",
            isEnabled: true,
            baseURL: "https://imported.example/v1",
            model: "test-model"
        )

        // Save the two local profiles first so their keys are stored and authorized.
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [enabledAuthorized, disabledAuthorized],
            apiKeys: [enabledAuthorized.id: "sk-enabled", disabledAuthorized.id: "sk-disabled"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        // Restore a backup containing an additional enabled profile whose endpoint is NOT authorized,
        // even though a pre-existing key happens to sit in the secret store under the same ID.
        try secrets.saveAPIKey("sk-victim-local-key", forProfileID: importedUnauthorized.id)
        let sourcePlugin = makePlugin(storage: TranslatorInMemoryPluginStorage(), secretStore: InMemoryTranslatorSecretStore())
        XCTAssertNil(sourcePlugin.saveConfiguration(
            profiles: [enabledAuthorized, disabledAuthorized, importedUnauthorized],
            apiKeys: [
                enabledAuthorized.id: "sk-src-1",
                disabledAuthorized.id: "sk-src-2",
                importedUnauthorized.id: "sk-src-3",
            ],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))
        let backup = try XCTUnwrap(sourcePlugin.makePortablePreferencesBackup())
        XCTAssertTrue(plugin.restorePortablePreferencesReportingResult(from: backup))

        let resolved = plugin.resolvedTranslationProviders()
        // Disabled profile is excluded completely.
        XCTAssertEqual(resolved.map(\.id), [enabledAuthorized.id, importedUnauthorized.id])
        // Local authorized endpoint resolves to a live provider.
        XCTAssertNotNil(resolved[0].provider)
        // Imported unauthorized endpoint MUST NOT receive the local Keychain secret.
        XCTAssertNil(resolved[1].provider)
        XCTAssertNotNil(resolved[1].errorMessage)
    }

    func testRestoredBackupWithMultipleEnabledServicesDoesNotDeadlockSettingsAndLanguageChanges() throws {
        let sourceStorage = TranslatorInMemoryPluginStorage()
        let sourcePlugin = makePlugin(storage: sourceStorage, secretStore: InMemoryTranslatorSecretStore())
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        let second = makeDeepSeekProfile(id: "second", isEnabled: true)
        XCTAssertNil(sourcePlugin.saveConfiguration(
            profiles: [first, second],
            apiKeys: [first.id: "sk-1", second.id: "sk-2"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))
        let backup = try XCTUnwrap(sourcePlugin.makePortablePreferencesBackup())

        let restoredStorage = TranslatorInMemoryPluginStorage()
        let restoredSecrets = InMemoryTranslatorSecretStore()
        let restoredPlugin = makePlugin(storage: restoredStorage, secretStore: restoredSecrets)
        XCTAssertTrue(restoredPlugin.restorePortablePreferencesReportingResult(from: backup))

        let model = restoredPlugin.settingsModel
        // Changing preferred languages succeeds even when enabled profiles lack keys.
        model.setSecondLanguage(.japanese)
        XCTAssertNil(model.languageErrorMessage)
        XCTAssertEqual(model.savedLanguagePair, TranslatorLanguagePair(first: .simplifiedChinese, second: .japanese))

        // Reordering succeeds without requiring keys for restored profiles.
        model.moveProfile(from: 1, offset: -1)
        XCTAssertNil(model.listErrorMessage)
        XCTAssertEqual(model.profiles.map(\.id), [second.id, first.id])

        // Entering a key for one restored service and saving succeeds while leaving the sibling unauthorized.
        model.setAPIKey("sk-restored-first", for: first.id)
        model.save()
        XCTAssertFalse(model.messageIsError, model.message ?? "")
        XCTAssertTrue(PortableCredentialAuthorization(storage: restoredStorage).allows(profileID: first.id, baseURL: first.baseURL))
        XCTAssertFalse(PortableCredentialAuthorization(storage: restoredStorage).allows(profileID: second.id, baseURL: second.baseURL))

        // Disabling and deleting the remaining unconfigured service both succeed.
        model.setProfileEnabled(id: second.id, isEnabled: false)
        XCTAssertNil(model.listErrorMessage)
        XCTAssertFalse(model.profiles[0].isEnabled)

        model.requestDeleteProfile(id: second.id)
        model.confirmDeletePendingProfile()
        XCTAssertNil(model.listErrorMessage)
        XCTAssertEqual(model.profiles.map(\.id), [first.id])
    }

    func testDisablingSiblingPreservesUnrelatedDraftEditsAndTypedKey() {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        let second = makeDeepSeekProfile(id: "second", isEnabled: true)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first, second],
            apiKeys: [first.id: "sk-1", second.id: "sk-2"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let model = plugin.settingsModel
        model.updateProfile(id: first.id, keyPath: \.model, value: "unsaved-model-draft")
        model.setAPIKey("sk-partial-draft", for: first.id)
        let savesBeforeToggle = secrets.saveCount

        model.setProfileEnabled(id: second.id, isEnabled: false)
        XCTAssertNil(model.listErrorMessage)
        XCTAssertEqual(secrets.saveCount, savesBeforeToggle)
        XCTAssertEqual(model.profiles[0].model, "unsaved-model-draft")
        XCTAssertEqual(model.apiKeys[first.id], "sk-partial-draft")
        XCTAssertEqual(
            TranslatorProviderProfileStore(storage: storage).loadProfiles().first { $0.id == first.id }?.model,
            first.model
        )
    }

    func testFailedSaveDoesNotCorruptLiveMenuBarSubtitle() {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first],
            apiKeys: [first.id: "sk-1"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))
        let readySubtitle = plugin.rowState.subtitle

        let unconfigured = TranslatorProviderProfile(
            id: "unconfigured",
            name: "Unconfigured",
            isEnabled: true,
            baseURL: "https://unconfigured.example/v1",
            model: "test-model"
        )
        XCTAssertNotNil(plugin.saveConfiguration(
            profiles: [first, unconfigured],
            apiKeys: [:],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))
        XCTAssertEqual(plugin.rowState.subtitle, readySubtitle)
    }

    func testLeavingSettingsDiscardsUnsavedDraftsAndTypedKeys() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first],
            apiKeys: [first.id: "sk-1"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let model = plugin.settingsModel
        model.updateProfile(id: first.id, keyPath: \.model, value: "unsaved-model-draft")
        model.setAPIKey("sk-partial-draft", for: first.id)

        let page = try XCTUnwrap(plugin.settingsPage)
        page.visibilityHandler?(false)
        XCTAssertEqual(model.profiles.first { $0.id == first.id }?.model, first.model)
        XCTAssertTrue(model.apiKeys.isEmpty)
        XCTAssertNil(model.message)
    }

    func testCocoaFileWriteUnknownFormatsWithPluginLocalization() {
        let localization = PluginLocalization(bundle: Bundle(for: TranslatorPlugin.self))
        let formatted = TranslatorErrorFormatting.userFacingMessage(
            for: CocoaError(.fileWriteUnknown),
            localization: localization
        )
        XCTAssertEqual(
            formatted,
            localization.string("settings.error.saveFailed", defaultValue: "保存设置失败，请重试。")
        )
        XCTAssertNotEqual(formatted, CocoaError(.fileWriteUnknown).localizedDescription)
    }

    func testTypedKeyClearedWhenAddressChangesPreventingUnauthorizedEnableOrSave() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let endpointA = "https://endpoint-a.example/v1"
        let endpointB = "https://endpoint-b.example/v1"
        let service = TranslatorProviderProfile(
            id: "svc-a",
            name: "Service A",
            isEnabled: false,
            baseURL: endpointA,
            model: "test-model"
        )
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [service],
            apiKeys: [service.id: "sk-old-a"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let page = try XCTUnwrap(plugin.settingsPage)
        page.visibilityHandler?(true)
        let model = plugin.settingsModel
        // First-use save auto-enables the sole keyed service; switch it off so it starts disabled.
        model.setProfileEnabled(id: service.id, isEnabled: false)
        XCTAssertFalse(model.profiles[0].isEnabled)
        let savesBefore = secrets.saveCount
        let deletesBefore = secrets.deleteCount

        // Type a new key while address is A, then change address to B.
        model.setAPIKey("sk-typed-for-a", for: service.id)
        model.updateProfile(id: service.id, keyPath: \.baseURL, value: endpointB)

        XCTAssertTrue((model.apiKeys[service.id] ?? "").isEmpty, "Changing address must clear typed key")
        XCTAssertEqual(model.credentialStatus(for: model.profiles[0]), .needsReauthorization)

        // Switching the service on must not store or authorize the cleared key for B.
        model.setProfileEnabled(id: service.id, isEnabled: true)
        XCTAssertFalse(model.profiles[0].isEnabled)
        XCTAssertNotNil(model.listErrorMessage)

        // Saving must not store or authorize the cleared key for B.
        model.save()
        let auth = PortableCredentialAuthorization(storage: storage)
        XCTAssertFalse(auth.allows(profileID: service.id, baseURL: endpointB))
        XCTAssertTrue(auth.allows(profileID: service.id, baseURL: endpointA))
        XCTAssertEqual(try secrets.loadAPIKey(forProfileID: service.id), "sk-old-a")
        XCTAssertEqual(secrets.saveCount, savesBefore)
        XCTAssertEqual(secrets.deleteCount, deletesBefore)
    }

    func testAddressUnchangedOrChangedOnlyBySpacesKeepsTypedKeyOnSave() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let endpointA = "https://endpoint-a.example/v1"
        let service = TranslatorProviderProfile(
            id: "svc-a",
            name: "Service A",
            isEnabled: false,
            baseURL: endpointA,
            model: "test-model"
        )
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [service],
            apiKeys: [service.id: "sk-old-a"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let model = plugin.settingsModel
        model.setAPIKey("sk-new-a", for: service.id)
        model.updateProfile(id: service.id, keyPath: \.baseURL, value: "  \(endpointA)  ")
        XCTAssertEqual(model.apiKeys[service.id], "sk-new-a")

        model.save()
        XCTAssertFalse(model.messageIsError, model.message ?? "")
        XCTAssertEqual(try secrets.loadAPIKey(forProfileID: service.id), "sk-new-a")
        XCTAssertTrue(PortableCredentialAuthorization(storage: storage).allows(profileID: service.id, baseURL: endpointA))
    }

    func testKeyTypedBeforeCustomAddressSurvivesTypingAndClearsOnLaterAddressChange() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let model = plugin.settingsModel

        // 1. Custom service: type key first while address is empty, then type address char by char, then Save.
        model.addProfile(preset: .custom)
        let firstCustomID = try XCTUnwrap(model.selectedProfileID)
        model.setAPIKey("sk-custom-1", for: firstCustomID)
        let firstAddress = "https://custom-one.example/v1"
        var typed = ""
        for ch in firstAddress {
            typed.append(ch)
            model.updateProfile(id: firstCustomID, keyPath: \.baseURL, value: typed)
            XCTAssertEqual(model.apiKeys[firstCustomID], "sk-custom-1")
        }
        model.updateProfile(id: firstCustomID, keyPath: \.model, value: "custom-model")
        model.save()
        XCTAssertFalse(model.messageIsError, model.message ?? "")
        XCTAssertTrue(PortableCredentialAuthorization(storage: storage).allows(profileID: firstCustomID, baseURL: firstAddress))
        XCTAssertEqual(try secrets.loadAPIKey(forProfileID: firstCustomID), "sk-custom-1")

        // 2. Second custom service: type key first, type address char by char, finish editing (switch selection away and back),
        //    then change address again -> key must be cleared and never authorized for the second address.
        model.addProfile(preset: .custom)
        let secondCustomID = try XCTUnwrap(model.selectedProfileID)
        model.setAPIKey("sk-custom-2", for: secondCustomID)
        let initialSecondAddress = "https://first-custom.example/v1"
        typed = ""
        for ch in initialSecondAddress {
            typed.append(ch)
            model.updateProfile(id: secondCustomID, keyPath: \.baseURL, value: typed)
        }
        XCTAssertEqual(model.apiKeys[secondCustomID], "sk-custom-2")

        // Finish editing by leaving the field (switching selection to another service and back).
        model.selectProfile(id: firstCustomID)
        model.selectProfile(id: secondCustomID)
        XCTAssertEqual(model.apiKeys[secondCustomID], "sk-custom-2")

        let replacedAddress = "https://second-custom.example/v1"
        model.updateProfile(id: secondCustomID, keyPath: \.baseURL, value: replacedAddress)
        XCTAssertTrue((model.apiKeys[secondCustomID] ?? "").isEmpty, "Changing address after finishing initial address edit must clear typed key")

        model.updateProfile(id: secondCustomID, keyPath: \.model, value: "custom-model-2")
        model.save()
        XCTAssertFalse(PortableCredentialAuthorization(storage: storage).allows(profileID: secondCustomID, baseURL: replacedAddress))
        XCTAssertNil(try secrets.loadAPIKey(forProfileID: secondCustomID))
    }

    func testReorderingSavedServicesKeepsUnsavedServiceInFormWithoutPersistingIt() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        let second = makeDeepSeekProfile(id: "second", isEnabled: true)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first, second],
            apiKeys: [first.id: "sk-1", second.id: "sk-2"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let model = plugin.settingsModel
        model.addProfile(preset: .gemini)
        let unsavedID = try XCTUnwrap(model.profiles.last?.id)
        XCTAssertEqual(model.profiles.map(\.id), [first.id, second.id, unsavedID])

        // Swapping saved A and B stores only [B, A]; unsaved C keeps its place in the form and stays unsaved.
        model.moveProfile(from: 1, offset: -1)
        XCTAssertNil(model.listErrorMessage)
        XCTAssertEqual(model.profiles.map(\.id), [second.id, first.id, unsavedID])
        XCTAssertEqual(
            TranslatorProviderProfileStore(storage: storage).loadProfiles().map(\.id),
            [second.id, first.id]
        )

        // Saving C persists it in its list order.
        model.setAPIKey("sk-3", for: unsavedID)
        model.save()
        XCTAssertFalse(model.messageIsError, model.message ?? "")
        XCTAssertEqual(
            TranslatorProviderProfileStore(storage: storage).loadProfiles().map(\.id),
            [second.id, first.id, unsavedID]
        )
    }

    func testSwitchingOnUnsavedOrEditedServiceRefusesAndSelectsIt() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let savedDisabled = makeOpenAIProfile(id: "saved-a", isEnabled: false)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [savedDisabled],
            apiKeys: [savedDisabled.id: "sk-a"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let model = plugin.settingsModel
        // First-use save auto-enables the sole keyed service; switch it off so it starts disabled.
        model.setProfileEnabled(id: savedDisabled.id, isEnabled: false)
        XCTAssertFalse(model.profiles[0].isEnabled)
        model.addProfile(preset: .deepSeek)
        let unsavedID = try XCTUnwrap(model.profiles.last?.id)

        // Unsaved service cannot be switched on before Save.
        model.selectProfile(id: savedDisabled.id)
        model.setProfileEnabled(id: unsavedID, isEnabled: true)
        XCTAssertFalse(model.profiles.first { $0.id == unsavedID }?.isEnabled ?? true)
        XCTAssertEqual(model.selectedProfileID, unsavedID)
        XCTAssertNotNil(model.listErrorMessage)
        XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles().map(\.id), [savedDisabled.id])

        // Saved service with unsaved draft edit of its own cannot be switched on before Save.
        model.selectProfile(id: savedDisabled.id)
        model.updateProfile(id: savedDisabled.id, keyPath: \.model, value: "edited-model")
        model.selectProfile(id: unsavedID)
        model.setProfileEnabled(id: savedDisabled.id, isEnabled: true)
        XCTAssertFalse(model.profiles.first { $0.id == savedDisabled.id }?.isEnabled ?? true)
        XCTAssertEqual(model.selectedProfileID, savedDisabled.id)
        XCTAssertNotNil(model.listErrorMessage)
        let stored = TranslatorProviderProfileStore(storage: storage).loadProfiles()
        XCTAssertEqual(stored.first?.isEnabled, false)
        XCTAssertEqual(stored.first?.model, savedDisabled.model)
    }

    func testListMutationsNeverClaimSavedWhileDraftExistsAndLeavingResetsToStoredValues() throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let plugin = makePlugin(storage: storage, secretStore: secrets)
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        let second = makeDeepSeekProfile(id: "second", isEnabled: true)
        let third = TranslatorProviderProfile(
            id: "third",
            name: "Gemini",
            isEnabled: true,
            baseURL: TranslatorServicePreset.gemini.baseURL,
            model: TranslatorServicePreset.gemini.model
        )
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first, second, third],
            apiKeys: [first.id: "sk-1", second.id: "sk-2", third.id: "sk-3"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let savedText = plugin.settingsModel.localization.string("settings.message.saved", defaultValue: "已保存")
        let model = plugin.settingsModel
        model.updateProfile(id: first.id, keyPath: \.model, value: "draft-model")
        XCTAssertNotEqual(model.message, savedText)
        XCTAssertNotNil(model.message)

        // Switch B off -> must not show "已保存"; A's draft stays, stored A unchanged.
        model.setProfileEnabled(id: second.id, isEnabled: false)
        XCTAssertNotEqual(model.message, savedText)
        XCTAssertEqual(model.profiles.first { $0.id == first.id }?.model, "draft-model")
        XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles().first { $0.id == first.id }?.model, first.model)

        // Reorder B and C -> must not show "已保存"; A's draft stays, stored A unchanged.
        model.moveProfile(from: 2, offset: -1)
        XCTAssertNotEqual(model.message, savedText)
        XCTAssertEqual(model.profiles.first { $0.id == first.id }?.model, "draft-model")
        XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles().first { $0.id == first.id }?.model, first.model)

        // Delete B -> must not show "已保存"; A's draft stays, stored A unchanged.
        model.requestDeleteProfile(id: second.id)
        model.confirmDeletePendingProfile()
        XCTAssertNotEqual(model.message, savedText)
        XCTAssertEqual(model.profiles.first { $0.id == first.id }?.model, "draft-model")
        XCTAssertEqual(TranslatorProviderProfileStore(storage: storage).loadProfiles().first { $0.id == first.id }?.model, first.model)

        // Typing A's old model back counts as unchanged (no unsaved-changes or saved label).
        model.updateProfile(id: first.id, keyPath: \.model, value: first.model)
        XCTAssertNil(model.message)

        // Edit again, then leave and return -> form shows stored values and no label.
        model.updateProfile(id: first.id, keyPath: \.model, value: "abandoned-model")
        XCTAssertNotNil(model.message)
        let page = try XCTUnwrap(plugin.settingsPage)
        page.visibilityHandler?(false)
        page.visibilityHandler?(true)
        XCTAssertEqual(model.profiles.first { $0.id == first.id }?.model, first.model)
        XCTAssertNil(model.message)
    }

    func testServiceTestUsesTypedKeyOnDisabledServiceWithoutPersistingAnything() async throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let httpClient = ControllableTranslatorHTTPClient()
        let plugin = makePlugin(storage: storage, secretStore: secrets, httpClient: httpClient)
        let endpointA = "https://endpoint-a.example/v1"
        let endpointB = "https://endpoint-b.example/v1"
        let first = TranslatorProviderProfile(
            id: "svc-a",
            name: "Service A",
            isEnabled: false,
            baseURL: endpointA,
            model: "saved-model"
        )
        let second = makeDeepSeekProfile(id: "svc-b", isEnabled: true)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first, second],
            apiKeys: [first.id: "sk-stored-a", second.id: "sk-stored-b"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let model = plugin.settingsModel
        model.selectProfile(id: first.id)
        XCTAssertFalse(model.profiles[0].isEnabled)
        model.updateProfile(id: first.id, keyPath: \.name, value: "   ")
        model.updateProfile(id: first.id, keyPath: \.baseURL, value: endpointB)
        model.updateProfile(id: first.id, keyPath: \.model, value: "draft-model")
        model.setAPIKey("sk-typed-b", for: first.id)

        let savesBefore = secrets.saveCount
        let loadsBefore = secrets.loadCount
        await httpClient.enqueueResponse(statusCode: 200, content: "你好")

        model.testSelectedProfile()
        await model.waitForServiceTest()

        XCTAssertEqual(model.testStatus, .succeeded)
        let requests = await httpClient.recordedRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].url?.absoluteString, "\(endpointB)/chat/completions")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer sk-typed-b")
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "api-key"))
        let body = try XCTUnwrap(requests[0].httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "draft-model")

        // Nothing is saved, authorized, enabled, or modified in the draft.
        let storedFirst = try XCTUnwrap(TranslatorProviderProfileStore(storage: storage).loadProfiles().first { $0.id == first.id })
        XCTAssertEqual(storedFirst.baseURL, endpointA)
        XCTAssertEqual(storedFirst.model, "saved-model")
        XCTAssertFalse(storedFirst.isEnabled)
        XCTAssertEqual(try secrets.loadAPIKey(forProfileID: first.id), "sk-stored-a")
        XCTAssertEqual(secrets.saveCount, savesBefore)
        XCTAssertEqual(secrets.loadCount, loadsBefore + 1) // only the assertion load above
        let auth = PortableCredentialAuthorization(storage: storage)
        XCTAssertTrue(auth.allows(profileID: first.id, baseURL: endpointA))
        XCTAssertFalse(auth.allows(profileID: first.id, baseURL: endpointB))
        XCTAssertFalse(model.profiles[0].isEnabled)
        XCTAssertEqual(model.profiles[0].baseURL, endpointB)
        XCTAssertEqual(model.apiKeys[first.id], "sk-typed-b")
        XCTAssertEqual(model.saveStatus, .unsavedChanges)
    }

    func testServiceTestWorksForNeverSavedServiceWithTypedKeyAndLeavesItUnsaved() async throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let httpClient = ControllableTranslatorHTTPClient()
        let plugin = makePlugin(storage: storage, secretStore: secrets, httpClient: httpClient)
        await httpClient.enqueueResponse(statusCode: 200, content: "你好")

        let model = plugin.settingsModel
        model.addProfile(preset: .openAI)
        let unsavedID = try XCTUnwrap(model.selectedProfileID)
        model.setAPIKey("sk-unsaved", for: unsavedID)

        model.testSelectedProfile()
        await model.waitForServiceTest()

        XCTAssertEqual(model.testStatus, .succeeded)
        let requests = await httpClient.recordedRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer sk-unsaved")
        XCTAssertTrue(TranslatorProviderProfileStore(storage: storage).loadProfiles().isEmpty)
        XCTAssertEqual(secrets.saveCount, 0)
        XCTAssertEqual(model.saveStatus, .unsavedChanges)
    }

    func testServiceTestUsesStoredKeyForAuthorizedAddressAndBlocksAfterAddressChange() async throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let httpClient = ControllableTranslatorHTTPClient()
        let plugin = makePlugin(storage: storage, secretStore: secrets, httpClient: httpClient)
        let endpointA = "https://endpoint-a.example/v1"
        let endpointB = "https://endpoint-b.example/v1"
        let service = TranslatorProviderProfile(
            id: "svc-a",
            name: "Service A",
            isEnabled: false,
            baseURL: endpointA,
            model: "test-model"
        )
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [service],
            apiKeys: [service.id: "sk-stored-a"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let model = plugin.settingsModel
        model.setProfileEnabled(id: service.id, isEnabled: false)
        await httpClient.enqueueResponse(statusCode: 200, content: "你好")

        model.testSelectedProfile()
        await model.waitForServiceTest()

        XCTAssertEqual(model.testStatus, .succeeded)
        var requests = await httpClient.recordedRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer sk-stored-a")

        // Changing address without entering a key again sends nothing and asks for the key again.
        model.updateProfile(id: service.id, keyPath: \.baseURL, value: endpointB)
        XCTAssertEqual(model.testStatus, .idle)
        model.testSelectedProfile()
        await model.waitForServiceTest()

        requests = await httpClient.recordedRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(
            model.testStatus,
            .failed(model.localization.string(
                "settings.provider.baseURL.reauthHint",
                defaultValue: "更改服务地址后，需要重新输入 API 密钥。"
            ))
        )
    }

    func testServiceTestLocksCustomAddressTypedAfterKeySoSubsequentAddressChangeClearsKey() async throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let httpClient = ControllableTranslatorHTTPClient()
        let plugin = makePlugin(storage: storage, secretStore: secrets, httpClient: httpClient)
        await httpClient.enqueueResponse(statusCode: 200, content: "你好")

        let model = plugin.settingsModel
        model.addProfile(preset: .custom)
        let customID = try XCTUnwrap(model.selectedProfileID)
        model.setAPIKey("sk-custom", for: customID)
        model.updateProfile(id: customID, keyPath: \.baseURL, value: "https://first-custom.example/v1")
        model.updateProfile(id: customID, keyPath: \.model, value: "custom-model")

        model.testSelectedProfile()
        await model.waitForServiceTest()
        XCTAssertEqual(model.testStatus, .succeeded)
        XCTAssertEqual(model.apiKeys[customID], "sk-custom")

        // Changing address after clicking Test must clear the typed key and clear the test outcome.
        model.updateProfile(id: customID, keyPath: \.baseURL, value: "https://second-custom.example/v1")
        XCTAssertTrue((model.apiKeys[customID] ?? "").isEmpty)
        XCTAssertEqual(model.testStatus, .idle)
    }

    func testServiceTestRejectsMissingKeyAndInvalidConfigurationWithoutSendingRequests() async throws {
        let httpClient = ControllableTranslatorHTTPClient()
        let plugin = makePlugin(httpClient: httpClient)
        let model = plugin.settingsModel

        model.addProfile(preset: .openAI)
        let id = try XCTUnwrap(model.selectedProfileID)

        // Missing key sends nothing.
        model.testSelectedProfile()
        await model.waitForServiceTest()
        XCTAssertEqual(
            model.testStatus,
            .failed(model.localization.string("settings.error.blankAPIKey", defaultValue: "API Key 不能为空。"))
        )

        // Invalid Base URL while Advanced is collapsed expands Advanced and sends nothing.
        model.setAPIKey("sk-valid", for: id)
        model.isAdvancedExpanded = false
        model.updateProfile(id: id, keyPath: \.baseURL, value: "not a url")
        model.testSelectedProfile()
        await model.waitForServiceTest()
        XCTAssertTrue(model.isAdvancedExpanded)
        XCTAssertEqual(
            model.testStatus,
            .failed(OpenAICompatibleConfigurationError.invalidBaseURL.errorDescription(localization: model.localization))
        )

        // Blank model sends nothing.
        model.updateProfile(id: id, keyPath: \.baseURL, value: TranslatorServicePreset.openAI.baseURL)
        model.setAPIKey("sk-valid", for: id)
        model.updateProfile(id: id, keyPath: \.model, value: "   ")
        model.testSelectedProfile()
        await model.waitForServiceTest()
        XCTAssertEqual(
            model.testStatus,
            .failed(OpenAICompatibleConfigurationError.blankModel.errorDescription(localization: model.localization))
        )

        let requests = await httpClient.recordedRequests
        XCTAssertTrue(requests.isEmpty)
    }

    func testServiceTestIgnoresDuplicateClickWhileRunningAndSurvivesSave() async throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let httpClient = ControllableTranslatorHTTPClient()
        let plugin = makePlugin(storage: storage, secretStore: secrets, httpClient: httpClient)
        let model = plugin.settingsModel
        model.addProfile(preset: .openAI)
        let id = try XCTUnwrap(model.selectedProfileID)
        model.setAPIKey("sk-first", for: id)

        await httpClient.suspendNextRequest()
        model.testSelectedProfile()
        await httpClient.waitForSuspendedRequest(index: 0)
        XCTAssertTrue(model.isTestingSelectedProfile)

        // Second click while running does nothing.
        model.testSelectedProfile()
        let requests = await httpClient.recordedRequests
        XCTAssertEqual(requests.count, 1)

        // Save leaves the running test alone.
        model.save()
        XCTAssertEqual(model.saveStatus, .saved)
        XCTAssertTrue(model.isTestingSelectedProfile)

        await httpClient.resumeSuspendedRequest(index: 0, statusCode: 200, content: "你好")
        await model.waitForServiceTest()
        XCTAssertEqual(model.testStatus, .succeeded)
        XCTAssertEqual(model.saveStatus, .saved)
    }

    func testServiceTestCancelsAndIgnoresLateReplyOnEditSwitchLeaveAndDisable() async throws {
        let storage = TranslatorInMemoryPluginStorage()
        let secrets = InMemoryTranslatorSecretStore()
        let httpClient = ControllableTranslatorHTTPClient()
        let plugin = makePlugin(storage: storage, secretStore: secrets, httpClient: httpClient)
        let first = makeOpenAIProfile(id: "first", isEnabled: true)
        let second = makeDeepSeekProfile(id: "second", isEnabled: true)
        XCTAssertNil(plugin.saveConfiguration(
            profiles: [first, second],
            apiKeys: [first.id: "sk-1", second.id: "sk-2"],
            languagePair: .init(first: .simplifiedChinese, second: .english)
        ))

        let page = try XCTUnwrap(plugin.settingsPage)
        let model = plugin.settingsModel

        // 1. Edit selected service while test is running -> cancelled, late reply ignored.
        await httpClient.suspendNextRequest()
        model.testSelectedProfile()
        await httpClient.waitForSuspendedRequest(index: 0)
        model.updateProfile(id: first.id, keyPath: \.model, value: "edited-model")
        XCTAssertEqual(model.testStatus, .idle)
        await httpClient.resumeSuspendedRequest(index: 0, statusCode: 200, content: "你好")
        await Task.yield()
        XCTAssertEqual(model.testStatus, .idle)

        // 2. Switch to another service while test is running -> cancelled, late reply ignored.
        await httpClient.suspendNextRequest()
        model.testSelectedProfile()
        await httpClient.waitForSuspendedRequest(index: 1)
        model.selectProfile(id: second.id)
        XCTAssertEqual(model.testStatus, .idle)
        await httpClient.resumeSuspendedRequest(index: 1, statusCode: 200, content: "你好")
        await Task.yield()
        XCTAssertEqual(model.testStatus, .idle)

        // 3. Leave settings page while test is running -> cancelled, late reply ignored.
        await httpClient.suspendNextRequest()
        model.testSelectedProfile()
        await httpClient.waitForSuspendedRequest(index: 2)
        page.visibilityHandler?(false)
        XCTAssertEqual(model.testStatus, .idle)
        await httpClient.resumeSuspendedRequest(index: 2, statusCode: 200, content: "你好")
        await Task.yield()
        XCTAssertEqual(model.testStatus, .idle)

        // 4. Turn plugin off while test is running -> cancelled, late reply ignored.
        await httpClient.suspendNextRequest()
        model.testSelectedProfile()
        await httpClient.waitForSuspendedRequest(index: 3)
        plugin.handleAction(.setSwitch(false))
        XCTAssertEqual(model.testStatus, .idle)
        await httpClient.resumeSuspendedRequest(index: 3, statusCode: 200, content: "你好")
        await Task.yield()
        XCTAssertEqual(model.testStatus, .idle)
    }

    func testServiceTestMapsUnauthorizedServerErrorAndEmptyReplyWithoutLeakingBody() async throws {
        let httpClient = ControllableTranslatorHTTPClient()
        let plugin = makePlugin(httpClient: httpClient)
        let model = plugin.settingsModel
        model.addProfile(preset: .openAI)
        let id = try XCTUnwrap(model.selectedProfileID)
        model.setAPIKey("sk-test", for: id)

        // 1. Refused key (401)
        await httpClient.enqueueRawResponse(statusCode: 401, body: Data("SECRET_401_BODY".utf8))
        model.testSelectedProfile()
        await model.waitForServiceTest()
        let unauthorizedExpected = OpenAICompatibleClientError.unauthorized.errorDescription(localization: model.localization)
        XCTAssertEqual(model.testStatus, .failed(unauthorizedExpected))
        if case let .failed(message) = model.testStatus {
            XCTAssertFalse(message.contains("SECRET_401_BODY"))
        }

        // 2. Server / bad-model error (400) uses test-specific message distinct from panel's generic error.
        await httpClient.enqueueRawResponse(statusCode: 400, body: Data("SECRET_400_MODEL_BODY".utf8))
        model.testSelectedProfile()
        await model.waitForServiceTest()
        let requestFailedExpected = model.localization.string(
            "settings.test.error.requestFailed",
            defaultValue: "测试失败，请检查服务地址、模型名称和账户额度。"
        )
        XCTAssertEqual(model.testStatus, .failed(requestFailedExpected))
        XCTAssertNotEqual(
            requestFailedExpected,
            OpenAICompatibleClientError.requestFailed.errorDescription(localization: model.localization)
        )
        if case let .failed(message) = model.testStatus {
            XCTAssertFalse(message.contains("SECRET_400_MODEL_BODY"))
        }

        let structuredCases: [(Int, String, OpenAICompatibleClientError)] = [
            (429, #"{"error":{"message":"SECRET_429_RATE_LIMIT"}}"#, .rateLimited),
            (404, #"{"error":{"message":"SECRET_404_MODEL","code":"model_not_found"}}"#, .modelNotFound),
            (400, #"{"error":{"message":"SECRET_RESPONSES only supported in v1/responses"}}"#, .unsupportedEndpoint),
        ]
        for (statusCode, body, expectedError) in structuredCases {
            await httpClient.enqueueRawResponse(statusCode: statusCode, body: Data(body.utf8))
            model.testSelectedProfile()
            await model.waitForServiceTest()
            let expected = expectedError.errorDescription(localization: model.localization)
            XCTAssertEqual(model.testStatus, .failed(expected))
            if case let .failed(message) = model.testStatus {
                XCTAssertFalse(message.contains("SECRET_"))
            }
        }

        // 4. Empty reply (200 with blank content)
        await httpClient.enqueueResponse(statusCode: 200, content: "   ")
        model.testSelectedProfile()
        await model.waitForServiceTest()
        let emptyExpected = OpenAICompatibleClientError.emptyResponse.errorDescription(localization: model.localization)
        XCTAssertEqual(model.testStatus, .failed(emptyExpected))

        let requests = await httpClient.recordedRequests
        XCTAssertEqual(requests.count, 6)
    }

    func testReasoningEffortRoundTripsThroughPortableBackupAndMarksDraftUnsaved() throws {
        let sourceStorage = TranslatorInMemoryPluginStorage()
        let sourceSecrets = InMemoryTranslatorSecretStore()
        let source = makePlugin(storage: sourceStorage, secretStore: sourceSecrets)
        var profile = makeOpenAIProfile(id: "openai", isEnabled: true)
        profile.reasoningEffort = .low
        XCTAssertNil(source.saveConfiguration(
            profiles: [profile],
            apiKeys: [profile.id: "sk-src"],
            languagePair: .init(first: .english, second: .simplifiedChinese)
        ))

        let model = source.settingsModel
        XCTAssertFalse(model.hasUnsavedDraftChanges(for: model.profiles[0]))
        model.updateProfile(id: profile.id, keyPath: \.reasoningEffort, value: .high)
        XCTAssertTrue(model.hasUnsavedDraftChanges(for: model.profiles[0]))
        XCTAssertEqual(model.saveStatus, .unsavedChanges)
        model.updateProfile(id: profile.id, keyPath: \.reasoningEffort, value: .low)
        XCTAssertFalse(model.hasUnsavedDraftChanges(for: model.profiles[0]))

        let backup = try XCTUnwrap(source.makePortablePreferencesBackup())
        let destinationStorage = TranslatorInMemoryPluginStorage()
        let destination = makePlugin(storage: destinationStorage, secretStore: InMemoryTranslatorSecretStore())
        XCTAssertTrue(destination.restorePortablePreferencesReportingResult(from: backup))
        XCTAssertEqual(
            TranslatorProviderProfileStore(storage: destinationStorage).loadProfiles().first?.reasoningEffort,
            .low
        )

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: backup) as? [String: Any])
        var profiles = try XCTUnwrap(object["profiles"] as? [[String: Any]])
        profiles[0].removeValue(forKey: "reasoningEffort")
        object["profiles"] = profiles
        let legacyBackup = try JSONSerialization.data(withJSONObject: object)
        let legacyDestStorage = TranslatorInMemoryPluginStorage()
        let legacyDest = makePlugin(storage: legacyDestStorage, secretStore: InMemoryTranslatorSecretStore())
        XCTAssertTrue(legacyDest.restorePortablePreferencesReportingResult(from: legacyBackup))
        XCTAssertEqual(
            TranslatorProviderProfileStore(storage: legacyDestStorage).loadProfiles().first?.reasoningEffort,
            .automatic
        )
    }

    private func makeOpenAIProfile(id: String, isEnabled: Bool) -> TranslatorProviderProfile {
        TranslatorProviderProfile(
            id: id,
            name: "OpenAI",
            isEnabled: isEnabled,
            baseURL: TranslatorServicePreset.openAI.baseURL,
            model: TranslatorServicePreset.openAI.model
        )
    }

    private func makeDeepSeekProfile(id: String, isEnabled: Bool) -> TranslatorProviderProfile {
        TranslatorProviderProfile(
            id: id,
            name: "DeepSeek",
            isEnabled: isEnabled,
            baseURL: TranslatorServicePreset.deepSeek.baseURL,
            model: TranslatorServicePreset.deepSeek.model
        )
    }

    private func makePlugin(
        storage: TranslatorInMemoryPluginStorage? = nil,
        accessibilityTrustProvider: @escaping () -> Bool = { true },
        screenRecordingPermissionProvider: @escaping () -> Bool = { true },
        secretStore: (any TranslatorSecretStoring)? = nil,
        panelController: (any TranslatorPanelControlling)? = nil,
        httpClient: any TranslatorHTTPClient = URLSession.shared,
        selectTranslationStarter: (() -> Void)? = nil,
        screenshotTranslationStarter: (() -> Void)? = nil,
        inputTranslationStarter: (() -> Void)? = nil,
        extractTextStarter: (() -> Void)? = nil
    ) -> TranslatorPlugin {
        let storage = storage ?? TranslatorInMemoryPluginStorage()
        return TranslatorPlugin(
            context: PluginRuntimeContext(pluginID: "translator", storage: storage),
            accessibilityTrustProvider: accessibilityTrustProvider,
            accessibilityTrustRequester: { _ in true },
            screenRecordingPermissionProvider: screenRecordingPermissionProvider,
            selectTranslationStarter: selectTranslationStarter,
            screenshotTranslationStarter: screenshotTranslationStarter,
            inputTranslationStarter: inputTranslationStarter,
            extractTextStarter: extractTextStarter,
            secretStore: secretStore ?? InMemoryTranslatorSecretStore(),
            panelController: panelController ?? RecordingTranslatorPanelController(),
            selectedTextCapturePipeline: SelectedTextCapturePipeline(strategies: []),
            httpClient: httpClient
        )
    }
}

private actor ControllableTranslatorHTTPClient: TranslatorHTTPClient {
    private enum QueuedBehavior {
        case immediate(statusCode: Int, body: Data)
        case suspend
    }

    private(set) var recordedRequests: [URLRequest] = []
    private var behaviors: [QueuedBehavior] = []
    private var continuations: [Int: CheckedContinuation<(Data, HTTPURLResponse), Error>] = [:]
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]

    func enqueueResponse(statusCode: Int, content: String) {
        let payload: [String: Any] = ["choices": [["message": ["content": content]]]]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        behaviors.append(.immediate(statusCode: statusCode, body: data))
    }

    func enqueueRawResponse(statusCode: Int, body: Data) {
        behaviors.append(.immediate(statusCode: statusCode, body: body))
    }

    func suspendNextRequest() {
        behaviors.append(.suspend)
    }

    func waitForSuspendedRequest(index: Int) async {
        if continuations[index] != nil { return }
        await withCheckedContinuation { continuation in
            waiters[index] = continuation
        }
    }

    func resumeSuspendedRequest(index: Int, statusCode: Int, content: String) {
        guard let continuation = continuations.removeValue(forKey: index) else { return }
        let payload: [String: Any] = ["choices": [["message": ["content": content]]]]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        let url = recordedRequests[index].url ?? URL(string: "https://example.com")!
        let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        continuation.resume(returning: (data, response))
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let index = recordedRequests.count
        recordedRequests.append(request)
        let behavior = behaviors.isEmpty ? .suspend : behaviors.removeFirst()
        switch behavior {
        case let .immediate(statusCode, body):
            let url = request.url ?? URL(string: "https://example.com")!
            let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (body, response)
        case .suspend:
            return try await withCheckedThrowingContinuation { continuation in
                continuations[index] = continuation
                if let waiter = waiters.removeValue(forKey: index) {
                    waiter.resume()
                }
            }
        }
    }

    func bytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        return try await TranslatorStubURLProtocol.stream(data: data, response: response, for: request)
    }
}

private final class InMemoryTranslatorSecretStore: TranslatorSecretStoring, @unchecked Sendable {
    private var keys: [String: String]
    private(set) var containsCount = 0
    private(set) var saveCount = 0
    private(set) var loadCount = 0
    private(set) var deleteCount = 0
    var saveFailure: (changesKey: Bool, readFails: Bool)?
    var rejectedProfileID: String?

    init(keys: [String: String] = [:]) {
        self.keys = keys
    }

    func containsAPIKey(forProfileID profileID: String) throws -> Bool {
        containsCount += 1
        return keys[profileID]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    func loadAPIKey(forProfileID profileID: String) throws -> String? {
        loadCount += 1
        if saveCount > 0, saveFailure?.readFails == true {
            throw CocoaError(.fileReadUnknown)
        }
        return keys[profileID]
    }

    func saveAPIKey(_ apiKey: String, forProfileID profileID: String) throws {
        saveCount += 1
        if profileID == rejectedProfileID {
            throw CocoaError(.fileWriteUnknown)
        }
        if let saveFailure {
            if saveFailure.changesKey { keys[profileID] = apiKey }
            throw CocoaError(.fileWriteUnknown)
        }
        keys[profileID] = apiKey
    }

    func deleteAPIKey(forProfileID profileID: String) throws {
        deleteCount += 1
        keys.removeValue(forKey: profileID)
    }
}

@MainActor
private final class RecordingTranslatorPanelController: TranslatorPanelControlling {
    var onAction: ((TranslatorPanelAction) -> Void)?
    private(set) var isVisible = false
    private(set) var showCount = 0
    private(set) var updateCount = 0
    private(set) var closeCount = 0
    private(set) var latestSnapshot: TranslatorPanelSnapshot?

    func show(snapshot: TranslatorPanelSnapshot, focusSource _: Bool, placement _: TranslatorPanelPlacement) {
        isVisible = true
        showCount += 1
        latestSnapshot = snapshot
    }

    func update(snapshot: TranslatorPanelSnapshot) {
        updateCount += 1
        latestSnapshot = snapshot
    }

    func close() {
        isVisible = false
        closeCount += 1
    }
}

@MainActor
private final class StubPluginScreenshotCapturer: ScreenshotRegionCapturing {
    let result: ScreenshotCaptureResult
    init(result: ScreenshotCaptureResult) { self.result = result }
    func captureRegion() async -> ScreenshotCaptureResult { result }
}

@MainActor
private final class StubPluginOCRRecognizer: OCRTextRecognizing {
    let text: String
    init(text: String) { self.text = text }
    func recognizeText(in _: NSImage) async throws -> OCRTextRecognitionResult {
        OCRTextRecognitionResult(text: text, lines: [])
    }
}
