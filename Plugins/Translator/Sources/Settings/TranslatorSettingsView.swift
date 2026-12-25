import SwiftUI
import MacToolsPluginKit

enum TranslatorCredentialStatus: Equatable, Sendable {
    case unknown
    case stored
    case needsReauthorization
    case missing
}

enum TranslatorSettingsSaveOutcome: Equatable {
    case saved(
        profiles: [TranslatorProviderProfile],
        languagePair: TranslatorLanguagePair,
        storedKeyProfileIDs: Set<String>
    )
    case failed(String)
}

enum TranslatorSettingsSaveStatus: Equatable {
    case none
    case unsavedChanges
    case saved
    case error(String)
}

enum TranslatorServiceTestOutcome: Equatable, Sendable {
    case succeeded
    case failed(String)
    case cancelled
}

enum TranslatorServiceTestStatus: Equatable, Sendable {
    case idle
    case testing
    case succeeded
    case failed(String)
}

@MainActor
final class TranslatorSettingsModel: ObservableObject {
    @Published var firstLanguage: TranslatorLanguage
    @Published var secondLanguage: TranslatorLanguage
    @Published var profiles: [TranslatorProviderProfile]
    @Published var apiKeys: [String: String] = [:]
    @Published var selectedProfileID: String? {
        didSet {
            if oldValue != selectedProfileID {
                cancelServiceTest()
            }
        }
    }
    @Published var isAdvancedExpanded: Bool
    @Published private(set) var saveErrorMessage: String?
    @Published private(set) var didJustSave = false
    @Published private(set) var testStatus: TranslatorServiceTestStatus = .idle
    @Published var listErrorMessage: String?
    @Published var languageErrorMessage: String?
    @Published var pendingDeletionProfile: TranslatorProviderProfile?
    @Published private(set) var storedKeyProfileIDs: Set<String>
    @Published private(set) var hasLoadedCredentialStatuses: Bool
    @Published private var persistedProfiles: [TranslatorProviderProfile]

    private var newlyAddedProfileIDs: Set<String> = []
    private var typedKeyBoundEndpoints: [String: String?] = [:]
    private var activeTestToken: UInt = 0
    private var activeTestTask: Task<Void, Never>?
    private(set) var savedLanguagePair: TranslatorLanguagePair
    let localization: PluginLocalization

    private let isEndpointAuthorized: (String, String) -> Bool
    private let onSave: (
        [TranslatorProviderProfile],
        [String: String],
        TranslatorLanguagePair
    ) -> TranslatorSettingsSaveOutcome
    private let onSaveLanguagePair: (TranslatorLanguagePair) -> TranslatorSettingsSaveOutcome
    private let onSetProfileEnabled: (String, Bool) -> TranslatorSettingsSaveOutcome
    private let onReorderProfiles: ([String]) -> TranslatorSettingsSaveOutcome
    private let onDeleteProfile: (String) -> TranslatorSettingsSaveOutcome
    private let onTestProfile: (TranslatorProviderProfile, String?) async -> TranslatorServiceTestOutcome
    private let onMakeProfile: (TranslatorServicePreset, [TranslatorProviderProfile]) -> TranslatorProviderProfile
    private let onStructureChange: () -> Void

    init(
        profiles: [TranslatorProviderProfile],
        languagePair: TranslatorLanguagePair,
        storedKeyProfileIDs: Set<String>? = nil,
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        isEndpointAuthorized: @escaping (String, String) -> Bool = { _, _ in false },
        onSave: @escaping (
            [TranslatorProviderProfile],
            [String: String],
            TranslatorLanguagePair
        ) -> TranslatorSettingsSaveOutcome,
        onSaveLanguagePair: @escaping (TranslatorLanguagePair) -> TranslatorSettingsSaveOutcome,
        onSetProfileEnabled: @escaping (String, Bool) -> TranslatorSettingsSaveOutcome,
        onReorderProfiles: @escaping ([String]) -> TranslatorSettingsSaveOutcome,
        onDeleteProfile: @escaping (String) -> TranslatorSettingsSaveOutcome,
        onTestProfile: @escaping (TranslatorProviderProfile, String?) async -> TranslatorServiceTestOutcome,
        onMakeProfile: @escaping (TranslatorServicePreset, [TranslatorProviderProfile]) -> TranslatorProviderProfile,
        onStructureChange: @escaping () -> Void = {}
    ) {
        self.firstLanguage = languagePair.first
        self.secondLanguage = languagePair.second
        self.savedLanguagePair = languagePair
        self.profiles = profiles
        self.persistedProfiles = profiles
        self.selectedProfileID = profiles.first?.id
        self.storedKeyProfileIDs = storedKeyProfileIDs ?? []
        self.hasLoadedCredentialStatuses = storedKeyProfileIDs != nil
        self.isAdvancedExpanded = profiles.first.map(Self.shouldAutoExpandAdvanced(for:)) ?? false
        self.localization = localization
        self.isEndpointAuthorized = isEndpointAuthorized
        self.onSave = onSave
        self.onSaveLanguagePair = onSaveLanguagePair
        self.onSetProfileEnabled = onSetProfileEnabled
        self.onReorderProfiles = onReorderProfiles
        self.onDeleteProfile = onDeleteProfile
        self.onTestProfile = onTestProfile
        self.onMakeProfile = onMakeProfile
        self.onStructureChange = onStructureChange
    }

    var isTestingSelectedProfile: Bool {
        testStatus == .testing
    }

    var saveStatus: TranslatorSettingsSaveStatus {
        if let saveErrorMessage {
            return .error(saveErrorMessage)
        }
        if hasUnsavedChanges {
            return .unsavedChanges
        }
        if didJustSave && !profiles.isEmpty {
            return .saved
        }
        return .none
    }

    var message: String? {
        switch saveStatus {
        case .none:
            return nil
        case .unsavedChanges:
            return localization.string("settings.message.unsavedChanges", defaultValue: "有未保存的更改")
        case .saved:
            return localization.string("settings.message.saved", defaultValue: "已保存")
        case let .error(errorMessage):
            return errorMessage
        }
    }

    var messageIsError: Bool {
        if case .error = saveStatus {
            return true
        }
        return false
    }

    var hasUnsavedChanges: Bool {
        profiles.contains { hasUnsavedDraftChanges(for: $0) }
    }

    func hasUnsavedDraftChanges(for profile: TranslatorProviderProfile) -> Bool {
        if hasTypedAPIKey(for: profile.id) {
            return true
        }
        guard let saved = persistedProfiles.first(where: { $0.id == profile.id }) else {
            return true
        }
        return profile.normalizedName != saved.normalizedName
            || profile.configuration.normalizedBaseURL != saved.configuration.normalizedBaseURL
            || profile.configuration.normalizedModel != saved.configuration.normalizedModel
            || profile.promptTemplate != saved.promptTemplate
            || profile.reasoningEffort != saved.reasoningEffort
    }

    var selectedProfileIndex: Int? {
        guard let selectedProfileID,
              let index = profiles.firstIndex(where: { $0.id == selectedProfileID })
        else {
            return profiles.indices.first
        }
        return index
    }

    var selectedProfile: TranslatorProviderProfile? {
        selectedProfileIndex.map { profiles[$0] }
    }

    func credentialStatus(for profile: TranslatorProviderProfile) -> TranslatorCredentialStatus {
        if storedKeyProfileIDs.contains(profile.id) {
            return isEndpointAuthorized(profile.id, profile.configuration.normalizedBaseURL)
                ? .stored
                : .needsReauthorization
        }
        guard hasLoadedCredentialStatuses || newlyAddedProfileIDs.contains(profile.id) else {
            return .unknown
        }
        return .missing
    }

    func selectProfile(id: String) {
        guard selectedProfileID != id,
              let profile = profiles.first(where: { $0.id == id })
        else {
            return
        }
        if let previousID = selectedProfileID {
            finishEditingBaseURL(for: previousID)
        }
        selectedProfileID = id
        isAdvancedExpanded = Self.shouldAutoExpandAdvanced(for: profile)
        saveErrorMessage = nil
        listErrorMessage = nil
    }

    func addProfile(preset: TranslatorServicePreset) {
        if let previousID = selectedProfileID {
            finishEditingBaseURL(for: previousID)
        }
        let wasEmpty = profiles.isEmpty
        let profile = onMakeProfile(preset, profiles)
        profiles.append(profile)
        newlyAddedProfileIDs.insert(profile.id)
        selectedProfileID = profile.id
        isAdvancedExpanded = Self.shouldAutoExpandAdvanced(for: profile)
        saveErrorMessage = nil
        didJustSave = false
        listErrorMessage = nil
        if wasEmpty {
            onStructureChange()
        }
    }

    func finishEditingBaseURL(for profileID: String) {
        guard case let .some(boundEndpoint) = typedKeyBoundEndpoints[profileID],
              boundEndpoint == nil,
              let profile = profiles.first(where: { $0.id == profileID })
        else {
            return
        }
        let normalizedBaseURL = profile.configuration.normalizedBaseURL
        if !normalizedBaseURL.isEmpty {
            typedKeyBoundEndpoints[profileID] = .some(normalizedBaseURL)
        }
    }

    func setProfileEnabled(id: String, isEnabled: Bool) {
        guard let index = profiles.firstIndex(where: { $0.id == id }),
              profiles[index].isEnabled != isEnabled
        else {
            return
        }

        if let previousID = selectedProfileID {
            finishEditingBaseURL(for: previousID)
        }
        saveErrorMessage = nil
        didJustSave = false
        listErrorMessage = nil

        if !isEnabled {
            guard persistedProfiles.contains(where: { $0.id == id }) else {
                profiles[index].isEnabled = false
                return
            }
            let previousState = providerListState()
            profiles[index].isEnabled = false
            switch onSetProfileEnabled(id, false) {
            case let .saved(savedProfiles, _, savedStoredKeyIDs):
                persistedProfiles = savedProfiles
                storedKeyProfileIDs = savedStoredKeyIDs
                hasLoadedCredentialStatuses = true
                listErrorMessage = nil
            case let .failed(errorMessage):
                restoreProviderListState(previousState)
                listErrorMessage = errorMessage
            }
            return
        }

        let candidate = profiles[index]
        if hasUnsavedDraftChanges(for: candidate) {
            if selectedProfileID != id {
                selectedProfileID = id
                isAdvancedExpanded = Self.shouldAutoExpandAdvanced(for: candidate)
            }
            let title = candidate.normalizedName.isEmpty
                ? localization.string("settings.provider.fallbackName", defaultValue: "翻译服务")
                : candidate.normalizedName
            listErrorMessage = localization.format(
                "settings.error.saveBeforeEnableFormat",
                defaultValue: "%@：请先保存更改后再启用。",
                title
            )
            return
        }

        let previousState = providerListState()
        profiles[index].isEnabled = true
        switch onSetProfileEnabled(id, true) {
        case let .saved(savedProfiles, _, savedStoredKeyIDs):
            persistedProfiles = savedProfiles
            storedKeyProfileIDs = savedStoredKeyIDs
            hasLoadedCredentialStatuses = true
            listErrorMessage = nil
        case let .failed(errorMessage):
            restoreProviderListState(previousState)
            if candidate.validationError != nil {
                revealValidationFailure(for: candidate)
            } else if profiles.contains(where: { $0.id == id }) {
                selectedProfileID = id
            }
            listErrorMessage = errorMessage
        }
    }

    func moveProfile(from index: Int, offset: Int) {
        let target = index + offset
        guard profiles.indices.contains(index), profiles.indices.contains(target) else {
            return
        }

        let previousState = providerListState()
        let previousSelectedID = selectedProfileID
        profiles.swapAt(index, target)
        let movedProfile = profiles[target]
        let movedID = movedProfile.id
        let selectionChanged = previousSelectedID != movedID
        if selectionChanged, let previousSelectedID {
            finishEditingBaseURL(for: previousSelectedID)
        }
        selectedProfileID = movedID
        if selectionChanged {
            isAdvancedExpanded = Self.shouldAutoExpandAdvanced(for: movedProfile)
        }
        saveErrorMessage = nil
        didJustSave = false
        listErrorMessage = nil

        let persistedIDSet = Set(persistedProfiles.map(\.id))
        let persistedIDsInNewOrder = profiles.map(\.id).filter { persistedIDSet.contains($0) }
        guard persistedIDsInNewOrder != persistedProfiles.map(\.id) else {
            return
        }

        switch onReorderProfiles(persistedIDsInNewOrder) {
        case let .saved(savedProfiles, _, savedStoredKeyIDs):
            persistedProfiles = savedProfiles
            storedKeyProfileIDs = savedStoredKeyIDs
            hasLoadedCredentialStatuses = true
            listErrorMessage = nil
        case let .failed(errorMessage):
            restoreProviderListState(previousState)
            listErrorMessage = errorMessage
        }
    }

    func requestDeleteProfile(id: String) {
        pendingDeletionProfile = profiles.first { $0.id == id }
    }

    func cancelDelete() {
        pendingDeletionProfile = nil
    }

    func confirmDeletePendingProfile() {
        guard let target = pendingDeletionProfile,
              let index = profiles.firstIndex(where: { $0.id == target.id })
        else {
            pendingDeletionProfile = nil
            return
        }

        pendingDeletionProfile = nil
        let previousState = providerListState()
        let previousSelectedID = selectedProfileID
        let wasEmpty = profiles.isEmpty
        let deletedID = profiles[index].id
        let wasPersisted = persistedProfiles.contains { $0.id == deletedID }
        profiles.remove(at: index)
        apiKeys.removeValue(forKey: deletedID)
        typedKeyBoundEndpoints.removeValue(forKey: deletedID)
        newlyAddedProfileIDs.remove(deletedID)
        let nextSelectionID = profiles.indices.contains(index) ? profiles[index].id : profiles.last?.id
        let selectionChanged = previousSelectedID != nextSelectionID
        if selectionChanged, let previousSelectedID, previousSelectedID != deletedID {
            finishEditingBaseURL(for: previousSelectedID)
        }
        selectedProfileID = nextSelectionID
        if selectionChanged {
            if let nextSelected = selectedProfile {
                isAdvancedExpanded = Self.shouldAutoExpandAdvanced(for: nextSelected)
            } else {
                isAdvancedExpanded = false
            }
        }
        saveErrorMessage = nil
        didJustSave = false
        listErrorMessage = nil

        guard wasPersisted else {
            if wasEmpty != profiles.isEmpty {
                onStructureChange()
            }
            return
        }

        switch onDeleteProfile(deletedID) {
        case let .saved(savedProfiles, _, savedStoredKeyIDs):
            persistedProfiles = savedProfiles
            storedKeyProfileIDs = savedStoredKeyIDs
            hasLoadedCredentialStatuses = true
            listErrorMessage = nil
            if wasEmpty != profiles.isEmpty {
                onStructureChange()
            }
        case let .failed(errorMessage):
            restoreProviderListState(previousState)
            listErrorMessage = errorMessage
        }
    }

    func updateProfile<Value>(
        id: String,
        keyPath: WritableKeyPath<TranslatorProviderProfile, Value>,
        value: Value
    ) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let previousProfile = profiles[index]
        let previousNormalizedBaseURL = previousProfile.configuration.normalizedBaseURL
        profiles[index][keyPath: keyPath] = value
        let newNormalizedBaseURL = profiles[index].configuration.normalizedBaseURL
        if newNormalizedBaseURL != previousNormalizedBaseURL,
           case let .some(boundEndpoint) = typedKeyBoundEndpoints[id],
           let boundEndpoint,
           newNormalizedBaseURL != boundEndpoint {
            apiKeys.removeValue(forKey: id)
            typedKeyBoundEndpoints.removeValue(forKey: id)
        }
        if id == selectedProfileID, profiles[index] != previousProfile {
            cancelServiceTest()
        }
        saveErrorMessage = nil
        didJustSave = false
        listErrorMessage = nil
    }

    func updateProfile<Value>(
        at index: Int,
        keyPath: WritableKeyPath<TranslatorProviderProfile, Value>,
        value: Value
    ) {
        guard profiles.indices.contains(index) else { return }
        updateProfile(id: profiles[index].id, keyPath: keyPath, value: value)
    }

    func setAPIKey(_ key: String, for profileID: String) {
        let previousKey = apiKeys[profileID] ?? ""
        apiKeys[profileID] = key
        if key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            typedKeyBoundEndpoints.removeValue(forKey: profileID)
        } else if let profile = profiles.first(where: { $0.id == profileID }) {
            let normalizedBaseURL = profile.configuration.normalizedBaseURL
            typedKeyBoundEndpoints[profileID] = normalizedBaseURL.isEmpty
                ? .some(nil)
                : .some(normalizedBaseURL)
        }
        if profileID == selectedProfileID, key != previousKey {
            cancelServiceTest()
        }
        saveErrorMessage = nil
        didJustSave = false
        listErrorMessage = nil
    }

    func testSelectedProfile() {
        guard !isTestingSelectedProfile,
              let profile = selectedProfile
        else {
            return
        }

        finishEditingBaseURL(for: profile.id)
        listErrorMessage = nil

        if let configError = profile.configuration.validationError {
            if Self.isAdvancedValidationError(.configuration(configError)) {
                isAdvancedExpanded = true
            }
            testStatus = .failed(configError.errorDescription(localization: localization))
            return
        }

        activeTestToken &+= 1
        let token = activeTestToken
        let typedKey = apiKeys[profile.id]
        testStatus = .testing
        activeTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.onTestProfile(profile, typedKey)
            guard !Task.isCancelled, self.activeTestToken == token else { return }
            self.activeTestTask = nil
            switch outcome {
            case .succeeded:
                self.testStatus = .succeeded
            case let .failed(errorMessage):
                self.testStatus = .failed(errorMessage)
            case .cancelled:
                self.testStatus = .idle
            }
        }
    }

    func cancelServiceTest() {
        activeTestToken &+= 1
        activeTestTask?.cancel()
        activeTestTask = nil
        if testStatus != .idle {
            testStatus = .idle
        }
    }

    func waitForServiceTest() async {
        await activeTestTask?.value
    }

    func setFirstLanguage(_ language: TranslatorLanguage) {
        guard firstLanguage != language else { return }
        firstLanguage = language
        persistLanguagePairChange()
    }

    func setSecondLanguage(_ language: TranslatorLanguage) {
        guard secondLanguage != language else { return }
        secondLanguage = language
        persistLanguagePairChange()
    }

    func save() {
        for profile in profiles {
            finishEditingBaseURL(for: profile.id)
        }
        let languagePair = firstLanguage != secondLanguage
            ? TranslatorLanguagePair(first: firstLanguage, second: secondLanguage)
            : savedLanguagePair
        let failingProfile = firstValidationFailingProfile(in: profiles, apiKeys: apiKeys)
            ?? firstCredentialFailingProfile(in: profiles, apiKeys: apiKeys)

        switch onSave(profiles, apiKeys, languagePair) {
        case let .saved(savedProfiles, savedPair, savedStoredKeyIDs):
            applySavedOutcome(
                profiles: savedProfiles,
                languagePair: savedPair,
                storedKeyProfileIDs: savedStoredKeyIDs,
                preferredSelectionID: selectedProfileID
            )
        case let .failed(errorMessage):
            if let failingProfile {
                revealValidationFailure(for: failingProfile)
            }
            saveErrorMessage = errorMessage
            didJustSave = false
            listErrorMessage = nil
        }
    }

    func refreshCredentialStatuses(_ updatedStoredKeyIDs: Set<String>) {
        storedKeyProfileIDs = updatedStoredKeyIDs
        hasLoadedCredentialStatuses = true
        newlyAddedProfileIDs.removeAll()
    }

    /// Applies an engine enabled-state change from the panel checklist without reverting
    /// unsaved draft edits, newly added services, or typed API keys.
    func syncExternalEngineSelection(
        enabledIDs: Set<String>,
        persistedIDs: Set<String>
    ) {
        for index in profiles.indices where persistedIDs.contains(profiles[index].id) {
            profiles[index].isEnabled = enabledIDs.contains(profiles[index].id)
        }
        for index in persistedProfiles.indices where persistedIDs.contains(persistedProfiles[index].id) {
            persistedProfiles[index].isEnabled = enabledIDs.contains(persistedProfiles[index].id)
        }
    }

    func syncExternalChanges(
        profiles updatedProfiles: [TranslatorProviderProfile],
        languagePair updatedPair: TranslatorLanguagePair,
        storedKeyProfileIDs updatedStoredKeyIDs: Set<String>?
    ) {
        cancelServiceTest()
        let wasEmpty = profiles.isEmpty
        profiles = updatedProfiles
        persistedProfiles = updatedProfiles
        firstLanguage = updatedPair.first
        secondLanguage = updatedPair.second
        savedLanguagePair = updatedPair
        let validIDs = Set(updatedProfiles.map(\.id))
        newlyAddedProfileIDs.removeAll()
        if let updatedStoredKeyIDs {
            storedKeyProfileIDs = updatedStoredKeyIDs
            hasLoadedCredentialStatuses = true
        } else {
            storedKeyProfileIDs = storedKeyProfileIDs.intersection(validIDs)
            hasLoadedCredentialStatuses = false
        }
        apiKeys = [:]
        typedKeyBoundEndpoints = [:]
        selectedProfileID = updatedProfiles.first?.id
        if let selected = selectedProfile {
            isAdvancedExpanded = Self.shouldAutoExpandAdvanced(for: selected)
        } else {
            isAdvancedExpanded = false
        }
        saveErrorMessage = nil
        didJustSave = false
        listErrorMessage = nil
        languageErrorMessage = nil
        if let pending = pendingDeletionProfile,
           !updatedProfiles.contains(where: { $0.id == pending.id }) {
            pendingDeletionProfile = nil
        }
        if wasEmpty != updatedProfiles.isEmpty {
            onStructureChange()
        }
    }

    static func shouldAutoExpandAdvanced(for profile: TranslatorProviderProfile) -> Bool {
        profile.configuration.normalizedBaseURL.isEmpty
            || (profile.isEnabled && isAdvancedValidationError(profile.validationError))
    }

    static func isAdvancedValidationError(_ error: TranslatorProviderProfileValidationError?) -> Bool {
        guard case let .configuration(configError) = error else {
            return false
        }
        switch configError {
        case .blankBaseURL, .invalidBaseURL, .missingTextPlaceholder:
            return true
        case .blankModel:
            return false
        }
    }

    // MARK: - Private

    private func hasTypedAPIKey(for profileID: String) -> Bool {
        apiKeys[profileID]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false
    }

    private struct ProviderListState {
        var profiles: [TranslatorProviderProfile]
        var persistedProfiles: [TranslatorProviderProfile]
        var apiKeys: [String: String]
        var typedKeyBoundEndpoints: [String: String?]
        var newlyAddedProfileIDs: Set<String>
        var selectedProfileID: String?
        var isAdvancedExpanded: Bool
    }

    private func providerListState() -> ProviderListState {
        ProviderListState(
            profiles: profiles,
            persistedProfiles: persistedProfiles,
            apiKeys: apiKeys,
            typedKeyBoundEndpoints: typedKeyBoundEndpoints,
            newlyAddedProfileIDs: newlyAddedProfileIDs,
            selectedProfileID: selectedProfileID,
            isAdvancedExpanded: isAdvancedExpanded
        )
    }

    private func restoreProviderListState(_ state: ProviderListState) {
        profiles = state.profiles
        persistedProfiles = state.persistedProfiles
        apiKeys = state.apiKeys
        typedKeyBoundEndpoints = state.typedKeyBoundEndpoints
        newlyAddedProfileIDs = state.newlyAddedProfileIDs
        selectedProfileID = state.selectedProfileID
        isAdvancedExpanded = state.isAdvancedExpanded
    }

    private func persistLanguagePairChange() {
        let pair = TranslatorLanguagePair(first: firstLanguage, second: secondLanguage)
        guard pair.first != pair.second else {
            languageErrorMessage = localization.string(
                "settings.error.sameLanguages",
                defaultValue: "两种偏好语言不能相同。"
            )
            return
        }

        languageErrorMessage = nil
        switch onSaveLanguagePair(pair) {
        case let .saved(_, savedPair, _):
            savedLanguagePair = savedPair
            firstLanguage = savedPair.first
            secondLanguage = savedPair.second
        case let .failed(errorMessage):
            firstLanguage = savedLanguagePair.first
            secondLanguage = savedLanguagePair.second
            languageErrorMessage = errorMessage
        }
    }

    private func applySavedOutcome(
        profiles savedProfiles: [TranslatorProviderProfile],
        languagePair savedPair: TranslatorLanguagePair,
        storedKeyProfileIDs savedStoredKeyIDs: Set<String>,
        preferredSelectionID: String?
    ) {
        profiles = savedProfiles
        persistedProfiles = savedProfiles
        firstLanguage = savedPair.first
        secondLanguage = savedPair.second
        savedLanguagePair = savedPair
        apiKeys = [:]
        typedKeyBoundEndpoints = [:]
        storedKeyProfileIDs = savedStoredKeyIDs
        hasLoadedCredentialStatuses = true
        newlyAddedProfileIDs.removeAll()
        if let preferredSelectionID,
           savedProfiles.contains(where: { $0.id == preferredSelectionID }) {
            selectedProfileID = preferredSelectionID
        } else {
            selectedProfileID = savedProfiles.first?.id
            if let selected = selectedProfile {
                isAdvancedExpanded = Self.shouldAutoExpandAdvanced(for: selected)
            } else {
                isAdvancedExpanded = false
            }
        }
        saveErrorMessage = nil
        didJustSave = !savedProfiles.isEmpty
        listErrorMessage = nil
        languageErrorMessage = nil
    }

    private func firstValidationFailingProfile(
        in candidateProfiles: [TranslatorProviderProfile],
        apiKeys candidateKeys: [String: String]
    ) -> TranslatorProviderProfile? {
        candidateProfiles.first { profile in
            let hasTypedKey = candidateKeys[profile.id]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false
            return (profile.isEnabled || hasTypedKey) && profile.validationError != nil
        }
    }

    private func firstCredentialFailingProfile(
        in candidateProfiles: [TranslatorProviderProfile],
        apiKeys candidateKeys: [String: String]
    ) -> TranslatorProviderProfile? {
        candidateProfiles.first { profile in
            guard profile.isEnabled else { return false }
            let hasTypedKey = candidateKeys[profile.id]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false
            guard !hasTypedKey else { return false }
            let status = credentialStatus(for: profile)
            return status == .missing || status == .needsReauthorization
        }
    }

    private func revealValidationFailure(for profile: TranslatorProviderProfile) {
        if profiles.contains(where: { $0.id == profile.id }) {
            selectedProfileID = profile.id
        }
        if Self.isAdvancedValidationError(profile.validationError) {
            isAdvancedExpanded = true
        }
    }
}

// MARK: - Add Service Menu

struct TranslatorAddServiceMenu: View {
    @ObservedObject var model: TranslatorSettingsModel
    var showsOnlyWhenNonEmpty = false
    var isProminent = false

    var body: some View {
        if !showsOnlyWhenNonEmpty || !model.profiles.isEmpty {
            let labelTitle = isProminent
                ? model.localization.string("settings.providerList.addService", defaultValue: "添加服务")
                : model.localization.string("settings.providerList.add", defaultValue: "添加")
            Menu {
                ForEach(TranslatorServicePreset.allCases) { preset in
                    Button(preset.displayName(localization: model.localization)) {
                        model.addProfile(preset: preset)
                    }
                }
            } label: {
                Label(labelTitle, systemImage: "plus")
            }
            .menuStyle(.borderedButton)
            .controlSize(isProminent ? .regular : .small)
            .fixedSize()
        }
    }
}

// MARK: - TranslatorSettingsView

struct TranslatorSettingsView: View {
    enum SectionKind {
        case services
        case serviceDetail
        case languages
    }

    @ObservedObject var model: TranslatorSettingsModel
    let section: SectionKind

    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focusedBaseURLProfileID: String?

    private var localization: PluginLocalization { model.localization }

    @ViewBuilder
    var body: some View {
        switch section {
        case .services:
            servicesSection
        case .serviceDetail:
            serviceDetailSection
        case .languages:
            languagesSection
        }
    }

    // MARK: - Services Section

    @ViewBuilder
    private var servicesSection: some View {
        Group {
            if model.profiles.isEmpty {
                emptyServicesView
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.profiles.enumerated()), id: \.element.id) { index, profile in
                        providerRow(index: index, profile: profile)
                        if index < model.profiles.count - 1 {
                            PluginSettingsListDivider()
                        }
                    }

                    if let listErrorMessage = model.listErrorMessage {
                        PluginSettingsListDivider()
                        errorBannerRow(listErrorMessage)
                    }
                }
            }
        }
        .alert(
            deleteAlertTitle,
            isPresented: Binding(
                get: { model.pendingDeletionProfile != nil },
                set: { isPresented in
                    if !isPresented {
                        model.cancelDelete()
                    }
                }
            )
        ) {
            Button(
                localization.string("settings.deleteConfirm.confirm", defaultValue: "删除"),
                role: .destructive
            ) {
                model.confirmDeletePendingProfile()
            }
            Button(
                localization.string("settings.deleteConfirm.cancel", defaultValue: "取消"),
                role: .cancel
            ) {
                model.cancelDelete()
            }
        } message: {
            Text(localization.string(
                "settings.deleteConfirm.message",
                defaultValue: "删除此服务也会移除钥匙串中已保存的 API 密钥。"
            ))
        }
    }

    private var deleteAlertTitle: String {
        guard let profile = model.pendingDeletionProfile else { return "" }
        let name = profile.normalizedName.isEmpty
            ? localization.string("settings.providerRow.unnamed", defaultValue: "未命名服务")
            : profile.normalizedName
        return localization.format("settings.deleteConfirm.title", defaultValue: "删除「%@」？", name)
    }

    private var emptyServicesView: some View {
        HStack {
            Spacer()
            VStack(spacing: PluginSettingsTheme.Spacing.sectionHeaderContent) {
                Image(systemName: "text.bubble")
                    .font(.system(size: PluginSettingsTheme.Size.emptyStateIcon))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                VStack(spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                    Text(localization.string("settings.empty.title", defaultValue: "尚未添加翻译服务"))
                        .font(PluginSettingsTheme.Typography.emphasizedRowTitle)

                    Text(localization.string(
                        "settings.empty.description",
                        defaultValue: "添加一个服务并填入 API 密钥，保存后即可开始翻译。"
                    ))
                    .font(PluginSettingsTheme.Typography.pageDescription)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                }

                TranslatorAddServiceMenu(model: model, isProminent: true)
                    .padding(.top, 2)
            }
            .padding(.vertical, PluginSettingsTheme.Spacing.pagePadding)
            .padding(.horizontal, PluginSettingsTheme.Spacing.rowHorizontal)
            Spacer()
        }
    }

    private func providerRow(index: Int, profile: TranslatorProviderProfile) -> some View {
        let credentialStatus = model.credentialStatus(for: profile)
        let isSelected = model.selectedProfileIndex == index
        let displayName = profile.normalizedName.isEmpty
            ? localization.string("settings.providerRow.unnamed", defaultValue: "未命名服务")
            : profile.normalizedName

        // The row toggle and move/delete buttons handle their own clicks. Only the name/model area
        // selects the row, avoiding nested interactive controls inside one row-level Button.
        return HStack(spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            Toggle(
                displayName,
                isOn: Binding(
                    get: { profile.isEnabled },
                    set: { model.setProfileEnabled(id: profile.id, isEnabled: $0) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            Button {
                model.selectProfile(id: profile.id)
            } label: {
                HStack(spacing: PluginSettingsTheme.Spacing.rowContentControl) {
                    VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                        Text(displayName)
                            .font(PluginSettingsTheme.Typography.rowTitle)
                            .lineLimit(1)

                        Text(profile.configuration.normalizedModel.isEmpty
                            ? localization.string("settings.providerRow.missingModel", defaultValue: "未设置模型")
                            : profile.configuration.normalizedModel)
                            .font(PluginSettingsTheme.Typography.rowDescription)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: PluginSettingsTheme.Spacing.rowContentControl)

                    providerRowStatusBadge(for: profile, credentialStatus: credentialStatus)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            HStack(spacing: 2) {
                iconButton(
                    "chevron.up",
                    help: localization.string("settings.providerRow.moveUpHelp", defaultValue: "上移")
                ) {
                    model.moveProfile(from: index, offset: -1)
                }
                .disabled(index == 0)

                iconButton(
                    "chevron.down",
                    help: localization.string("settings.providerRow.moveDownHelp", defaultValue: "下移")
                ) {
                    model.moveProfile(from: index, offset: 1)
                }
                .disabled(index == model.profiles.count - 1)

                iconButton(
                    "trash",
                    help: localization.string("settings.providerRow.deleteHelp", defaultValue: "删除"),
                    isDestructive: true
                ) {
                    model.requestDeleteProfile(id: profile.id)
                }
            }
        }
        .pluginSettingsListRowPadding(interactive: true)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.field, style: .continuous)
                    .fill(PluginSettingsTheme.Palette.sidebarSelectionBackground)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder
    private func providerRowStatusBadge(
        for profile: TranslatorProviderProfile,
        credentialStatus: TranslatorCredentialStatus
    ) -> some View {
        if profile.isEnabled, let validationError = profile.validationError {
            statusPill(
                text: validationError.errorDescription(localization: localization),
                systemImage: "exclamationmark.triangle.fill",
                foreground: .orange,
                background: Color.orange.opacity(0.14),
                allowsTruncation: true
            )
        } else {
            switch credentialStatus {
            case .unknown:
                EmptyView()
            case .stored:
                statusPill(
                    text: localization.string("settings.provider.apiKey.status.stored", defaultValue: "已保存密钥"),
                    systemImage: "key.fill",
                    foreground: .secondary,
                    background: Color(nsColor: .quaternaryLabelColor).opacity(0.35)
                )
            case .needsReauthorization:
                statusPill(
                    text: localization.string(
                        "settings.provider.apiKey.status.reauthRequired",
                        defaultValue: "需重新输入密钥"
                    ),
                    systemImage: "exclamationmark.triangle.fill",
                    foreground: .orange,
                    background: Color.orange.opacity(0.14)
                )
            case .missing:
                statusPill(
                    text: localization.string("settings.provider.apiKey.status.missing", defaultValue: "未设置密钥"),
                    systemImage: nil,
                    foreground: .secondary,
                    background: Color(nsColor: .quaternaryLabelColor).opacity(0.25)
                )
            }
        }
    }

    // MARK: - Service Detail Section

    @ViewBuilder
    private var serviceDetailSection: some View {
        if let profile = model.selectedProfile {
            let credentialStatus = model.credentialStatus(for: profile)
            let nameTitle = localization.string("settings.provider.name.title", defaultValue: "名称")
            let modelTitle = localization.string("settings.provider.model.title", defaultValue: "模型")

            VStack(spacing: 0) {
                fieldRow(
                    title: nameTitle,
                    description: localization.string("settings.provider.name.description", defaultValue: "显示在翻译结果卡片上。")
                ) {
                    TextField(
                        "",
                        text: profileBinding(for: profile.id, keyPath: \.name),
                        prompt: Text("OpenAI")
                    )
                    .id(profile.id)
                    .labelsHidden()
                    .accessibilityLabel(nameTitle)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 180, idealWidth: 240, maxWidth: 320)
                }

                PluginSettingsListDivider()

                apiKeyRow(profile: profile, credentialStatus: credentialStatus)

                PluginSettingsListDivider()

                fieldRow(
                    title: modelTitle,
                    description: localization.string("settings.provider.model.description", defaultValue: "用于翻译的模型名称。")
                ) {
                    TextField(
                        "",
                        text: profileBinding(for: profile.id, keyPath: \.model),
                        prompt: Text(TranslatorServicePreset.openAI.model)
                    )
                    .id(profile.id)
                    .labelsHidden()
                    .accessibilityLabel(modelTitle)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 180, idealWidth: 240, maxWidth: 320)
                }

                PluginSettingsListDivider()

                advancedDisclosure(profileID: profile.id, credentialStatus: credentialStatus)

                PluginSettingsListDivider()

                detailActionsRow
            }
        }
    }

    private func apiKeyRow(
        profile: TranslatorProviderProfile,
        credentialStatus: TranslatorCredentialStatus
    ) -> some View {
        let placeholder: String = switch credentialStatus {
        case .stored:
            localization.string(
                "settings.provider.apiKey.placeholder.stored",
                defaultValue: "留空以保留当前密钥"
            )
        case .unknown, .needsReauthorization, .missing:
            "sk-..."
        }

        let descriptionText: String = switch credentialStatus {
        case .unknown, .stored:
            localization.string(
                "settings.provider.apiKey.description",
                defaultValue: "留空则保留当前钥匙串内容。"
            )
        case .needsReauthorization:
            localization.string(
                "settings.provider.apiKey.description.reauthRequired",
                defaultValue: "服务地址已变更，请重新输入 API 密钥以授权新地址。"
            )
        case .missing:
            localization.string(
                "settings.provider.apiKey.description.missing",
                defaultValue: "输入服务商提供的 API 密钥，将安全保存在本机钥匙串中。"
            )
        }

        return HStack(alignment: .firstTextBaseline, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                HStack(spacing: PluginSettingsTheme.Spacing.controlCluster) {
                    Text(localization.string("settings.provider.apiKey.title", defaultValue: "API 密钥"))
                        .font(PluginSettingsTheme.Typography.rowTitle)
                    apiKeyStatusBadge(credentialStatus)
                }
                Text(descriptionText)
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(credentialStatus == .needsReauthorization ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)

            Spacer(minLength: PluginSettingsTheme.Spacing.rowContentControl)

            let apiKeyTitle = localization.string("settings.provider.apiKey.title", defaultValue: "API 密钥")
            SecureField(
                "",
                text: Binding(
                    get: { model.apiKeys[profile.id] ?? "" },
                    set: { model.setAPIKey($0, for: profile.id) }
                ),
                prompt: Text(placeholder)
            )
            .id(profile.id)
            .labelsHidden()
            .accessibilityLabel(apiKeyTitle)
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 180, idealWidth: 240, maxWidth: 320)
        }
        .pluginSettingsListRowPadding(interactive: true)
    }

    @ViewBuilder
    private func apiKeyStatusBadge(_ status: TranslatorCredentialStatus) -> some View {
        switch status {
        case .unknown:
            EmptyView()
        case .stored:
            statusPill(
                text: localization.string("settings.provider.apiKey.status.stored", defaultValue: "已保存密钥"),
                systemImage: "checkmark.circle.fill",
                foreground: .green,
                background: Color.green.opacity(0.14)
            )
        case .needsReauthorization:
            statusPill(
                text: localization.string(
                    "settings.provider.apiKey.status.reauthRequired",
                    defaultValue: "需重新输入密钥"
                ),
                systemImage: "exclamationmark.triangle.fill",
                foreground: .orange,
                background: Color.orange.opacity(0.14)
            )
        case .missing:
            statusPill(
                text: localization.string("settings.provider.apiKey.status.missing", defaultValue: "未设置密钥"),
                systemImage: nil,
                foreground: .secondary,
                background: Color(nsColor: .quaternaryLabelColor).opacity(0.3)
            )
        }
    }

    private func advancedDisclosure(
        profileID: String,
        credentialStatus: TranslatorCredentialStatus
    ) -> some View {
        let baseURLTitle = localization.string("settings.provider.baseURL.title", defaultValue: "Base URL")
        let reasoningEffortTitle = localization.string(
            "settings.provider.reasoningEffort.title",
            defaultValue: "推理强度"
        )
        return VStack(spacing: 0) {
            Button {
                if model.isAdvancedExpanded {
                    model.finishEditingBaseURL(for: profileID)
                }
                if accessibilityReduceMotion {
                    model.isAdvancedExpanded.toggle()
                } else {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        model.isAdvancedExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: PluginSettingsTheme.Spacing.rowContentControl) {
                    Text(localization.string("settings.provider.advanced.title", defaultValue: "高级"))
                        .font(PluginSettingsTheme.Typography.rowTitle)
                    Spacer(minLength: PluginSettingsTheme.Spacing.rowContentControl)
                    Image(systemName: "chevron.forward")
                        .font(PluginSettingsTheme.Typography.rowIcon)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(model.isAdvancedExpanded
                            ? (layoutDirection == .rightToLeft ? -90 : 90)
                            : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(model.isAdvancedExpanded ? .isSelected : [])
            .pluginSettingsListRowPadding()

            if model.isAdvancedExpanded {
                PluginSettingsListDivider()

                fieldRow(
                    title: baseURLTitle,
                    description: localization.string(
                        "settings.provider.baseURL.description",
                        defaultValue: "OpenAI 或兼容网关地址。"
                    ),
                    warningNote: credentialStatus == .needsReauthorization
                        ? localization.string(
                            "settings.provider.baseURL.reauthHint",
                            defaultValue: "更改服务地址后，需要重新输入 API 密钥。"
                        )
                        : nil
                ) {
                    TextField(
                        "",
                        text: profileBinding(for: profileID, keyPath: \.baseURL),
                        prompt: Text(TranslatorServicePreset.openAI.baseURL)
                    )
                    .id(profileID)
                    .labelsHidden()
                    .accessibilityLabel(baseURLTitle)
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedBaseURLProfileID, equals: profileID)
                    .onSubmit {
                        model.finishEditingBaseURL(for: profileID)
                    }
                    .onChange(of: focusedBaseURLProfileID) { oldValue, newValue in
                        if let oldValue, oldValue != newValue {
                            model.finishEditingBaseURL(for: oldValue)
                        }
                    }
                    .frame(minWidth: 180, idealWidth: 240, maxWidth: 320)
                }

                PluginSettingsListDivider()

                fieldRow(
                    title: reasoningEffortTitle,
                    description: localization.string(
                        "settings.provider.reasoningEffort.description",
                        defaultValue: "模型不支持时会自动降级重试。"
                    )
                ) {
                    Picker("", selection: profileBinding(for: profileID, keyPath: \.reasoningEffort)) {
                        ForEach(TranslatorReasoningEffort.allCases) { effort in
                            Text(effort.displayName(localization: localization))
                                .tag(effort)
                        }
                    }
                    .id(profileID)
                    .labelsHidden()
                    .accessibilityLabel(reasoningEffortTitle)
                    .frame(minWidth: 160, idealWidth: 200, maxWidth: 240, alignment: .trailing)
                }

                PluginSettingsListDivider()

                promptEditor(profileID: profileID)
            }
        }
    }

    private func promptEditor(profileID: String) -> some View {
        let promptTitle = localization.string("settings.prompt.template.title", defaultValue: "模板")
        return VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
            Text(promptTitle)
                .font(PluginSettingsTheme.Typography.rowTitle)
            Text(localization.string(
                "settings.prompt.template.description",
                defaultValue: "必须包含 {{text}}。可使用 {{source_language}} 和 {{target_language}}。"
            ))
            .font(PluginSettingsTheme.Typography.rowDescription)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: profileBinding(for: profileID, keyPath: \.promptTemplate))
                .id(profileID)
                .accessibilityLabel(promptTitle)
                .font(PluginSettingsTheme.Typography.monospacedValue)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 120, idealHeight: 140, maxHeight: 200)
                .background(PluginSettingsTheme.Palette.fieldBackground)
                .clipShape(RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.field, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.field, style: .continuous)
                        .strokeBorder(
                            PluginSettingsTheme.Palette.separator,
                            lineWidth: PluginSettingsTheme.Stroke.hairline
                        )
                )
                .padding(.top, 4)
        }
        .pluginSettingsListRowPadding(interactive: true)
    }

    private var detailActionsRow: some View {
        let hasSaveStatus = model.saveStatus != .none
        let hasTestStatus = model.testStatus != .idle
        let isSaveError: Bool = {
            if case .error = model.saveStatus { return true }
            return false
        }()

        return HStack(alignment: .center, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            if hasSaveStatus {
                saveStatusView
                    .layoutPriority(isSaveError && hasTestStatus ? 0 : 1)
            }

            if hasTestStatus {
                testStatusView
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .layoutPriority(0)
            } else {
                Spacer(minLength: 0)
            }

            HStack(spacing: PluginSettingsTheme.Spacing.controlCluster) {
                Button(localization.string("settings.action.test", defaultValue: "测试")) {
                    model.testSelectedProfile()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isTestingSelectedProfile)
                .help(localization.string(
                    "settings.action.test.help",
                    defaultValue: "发送一条简短的示例文本以验证配置，可能会消耗少量账户额度。"
                ))

                Button(localization.string("settings.action.save", defaultValue: "保存")) {
                    model.save()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .fixedSize()
            .layoutPriority(2)
        }
        .pluginSettingsListRowPadding(interactive: true)
    }

    @ViewBuilder
    private var saveStatusView: some View {
        switch model.saveStatus {
        case .none:
            EmptyView()
        case .unsavedChanges:
            if let message = model.message {
                Text(message)
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .saved:
            if let message = model.message {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(PluginSettingsTheme.Typography.statusBadge)
                        .foregroundStyle(.green)
                    Text(message)
                        .font(PluginSettingsTheme.Typography.rowDescription)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case let .error(errorMessage):
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(PluginSettingsTheme.Typography.statusBadge)
                    .foregroundStyle(.red)
                Text(errorMessage)
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var testStatusView: some View {
        switch model.testStatus {
        case .idle:
            EmptyView()
        case .testing:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 12, height: 12)
                Text(localization.string("settings.test.running", defaultValue: "正在测试…"))
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .succeeded:
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(PluginSettingsTheme.Typography.statusBadge)
                    .foregroundStyle(.green)
                Text(localization.string("settings.test.success", defaultValue: "测试成功"))
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case let .failed(errorMessage):
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(PluginSettingsTheme.Typography.statusBadge)
                    .foregroundStyle(.red)
                Text(errorMessage)
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Languages Section

    private var languagesSection: some View {
        let firstTitle = localization.string("settings.language.first.title", defaultValue: "第一语言")
        let secondTitle = localization.string("settings.language.second.title", defaultValue: "第二语言")
        return VStack(spacing: 0) {
            fieldRow(
                title: firstTitle,
                description: localization.string(
                    "settings.language.first.description",
                    defaultValue: "自动识别为其他语言时翻译到这里。"
                )
            ) {
                languagePicker(
                    accessibilityLabel: firstTitle,
                    selection: Binding(
                        get: { model.firstLanguage },
                        set: { model.setFirstLanguage($0) }
                    )
                )
            }

            PluginSettingsListDivider()

            fieldRow(
                title: secondTitle,
                description: localization.string(
                    "settings.language.second.description",
                    defaultValue: "识别为第一语言时翻译到这里。"
                )
            ) {
                languagePicker(
                    accessibilityLabel: secondTitle,
                    selection: Binding(
                        get: { model.secondLanguage },
                        set: { model.setSecondLanguage($0) }
                    )
                )
            }

            if let languageErrorMessage = model.languageErrorMessage {
                PluginSettingsListDivider()
                errorBannerRow(languageErrorMessage)
            }
        }
    }

    private func errorBannerRow(_ message: String) -> some View {
        HStack(spacing: PluginSettingsTheme.Spacing.controlCluster) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(PluginSettingsTheme.Typography.statusBadge)
                .foregroundStyle(.red)
            Text(message)
                .font(PluginSettingsTheme.Typography.rowDescription)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .pluginSettingsListRowPadding()
    }

    // MARK: - Shared Row Components

    private func fieldRow<Content: View>(
        title: String,
        description: String,
        warningNote: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                Text(title)
                    .font(PluginSettingsTheme.Typography.rowTitle)
                Text(description)
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let warningNote {
                    Text(warningNote)
                        .font(PluginSettingsTheme.Typography.rowDescription)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .layoutPriority(1)

            Spacer(minLength: PluginSettingsTheme.Spacing.rowContentControl)

            content()
        }
        .pluginSettingsListRowPadding(interactive: true)
    }

    private func languagePicker(
        accessibilityLabel: String,
        selection: Binding<TranslatorLanguage>
    ) -> some View {
        Picker("", selection: selection) {
            ForEach(TranslatorLanguage.allCases) { language in
                Text("\(language.flag) \(language.displayName(localization: localization))")
                    .tag(language)
            }
        }
        .labelsHidden()
        .accessibilityLabel(accessibilityLabel)
        .frame(minWidth: 160, idealWidth: 200, maxWidth: 240, alignment: .trailing)
    }

    @ViewBuilder
    private func statusPill(
        text: String,
        systemImage: String?,
        foreground: Color,
        background: Color,
        allowsTruncation: Bool = false
    ) -> some View {
        let pill = HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(PluginSettingsTheme.Typography.statusBadge)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(background))

        if allowsTruncation {
            pill
                .frame(maxWidth: 180, alignment: .trailing)
                .help(text)
        } else {
            pill
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func iconButton(
        _ systemName: String,
        help: String,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(isDestructive ? Color.red.opacity(0.85) : Color.secondary)
        .help(help)
        .accessibilityLabel(help)
    }

    private func profileBinding<Value>(
        for profileID: String,
        keyPath: WritableKeyPath<TranslatorProviderProfile, Value>
    ) -> Binding<Value> {
        Binding(
            get: {
                guard let profile = model.profiles.first(where: { $0.id == profileID }) else {
                    return TranslatorProviderProfile(name: "")[keyPath: keyPath]
                }
                return profile[keyPath: keyPath]
            },
            set: { newValue in
                model.updateProfile(id: profileID, keyPath: keyPath, value: newValue)
            }
        )
    }
}
