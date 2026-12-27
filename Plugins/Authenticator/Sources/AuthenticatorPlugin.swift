import Combine
import LocalAuthentication
import MacToolsPluginKit

public final class AuthenticatorPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        AuthPluginProvider(context: context)
    }
}

@MainActor
private struct AuthPluginProvider: PluginProvider {
    let context: PluginRuntimeContext
    func makePlugins() -> [any MacToolsPlugin] {
        let service = PluginPrivateDataKeychainIdentity.service(pluginID: context.pluginID)
        let vault = AuthVault(directory: context.supportDirectory) { create in
            try AuthVault.keychain(service: service, account: PluginPrivateDataKeychainIdentity.encryptionKeyAccount, create: create)
        }
        let icons = AuthIconStore(
            primaryResource: context.resourceURL(forResource: AuthColorIconCatalog.resourceName, withExtension: "plist"),
            loader: AuthIconLoader(cacheDirectory: context.cacheDirectory)
        )
        return [AuthenticatorPlugin(model: AuthModel(vault: vault, storage: context.storage), icons: icons)]
    }
}

@MainActor
final class AuthenticatorPlugin: MacToolsPlugin, PluginSettingsPresenting, PluginApplicationActivityStateHandling {
    let model: AuthModel
    let icons: AuthIconStore
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?
    var requestSettingsPresentation: (() -> Void)?
    init(model: AuthModel, icons: AuthIconStore = .init()) {
        self.model = model
        self.icons = icons
    }
    var metadata: PluginMetadata {
        .init(id: "authenticator", title: authLocalization.string("metadata.title", defaultValue: "验证码"), iconName: "key.viewfinder", iconTint: .indigo,
              order: 80, defaultDescription: authLocalization.string("metadata.description", defaultValue: "离线管理双因素验证码"))
    }
    var panelItems: [PluginPanelItem] {
        [
            .widget(id: "live-codes", title: authLocalization.string("panel.title", defaultValue: "面板验证码"), description: authLocalization.string("panel.description", defaultValue: "在面板查看和复制验证码"),
                    initialPlacement: .featurePanel,
                    descriptor: .init(span: PluginPanelWidgetSpan(width: 4, height: 29)!),
                    state: .init(subtitle: authLocalization.string("panel.subtitle", defaultValue: "在本机查看验证码"), isActive: false, isEnabled: true,
                                 isAvailable: true, errorMessage: nil)) { [weak self, model, icons] context in
                if context.isPreview {
                    AuthPanelPreview()
                } else {
                    AuthPanelWidget(model: model, icons: icons) {
                        context.dismiss()
                        Task { @MainActor [weak self] in self?.requestSettingsPresentation?() }
                    }
                }
            }.onVisibilityChange { [weak model, weak icons] visible in
                model?.setPanelVisible(visible)
                if visible { icons?.prepare() }
            }
        ]
    }
    var settingsPage: PluginSettingsPage? {
        .workspace(description: authLocalization.string("workspace.description", defaultValue: "验证码仅保存在本机；联网只下载公共补充图标。"), scrolling: .selfManaged) { [model, icons] _ in
            AuthWorkspace(model: model, icons: icons)
        }.onVisibilityChange { [weak model, weak icons] visible in
            model?.setSettingsVisible(visible)
            if visible { icons?.prepare() }
        }
    }
    func applicationActivityStateDidChange(_ state: PluginApplicationActivityState) {
        model.setApplicationActivity(state)
    }
    func deactivate(reason: PluginDeactivationReason) {
        icons.cancel()
        model.deactivate()
    }
}

enum AuthUnlockSource { case settings, panel }

@MainActor
final class AuthModel: ObservableObject {
    @Published private(set) var library = AuthLibrary()
    var accounts: [OTPAccount] { library.accounts }
    @Published private(set) var unlocked = false
    /// A memory-only display preference shared by every mounted view.
    /// Authorization is checked separately before any code can be revealed.
    @Published private(set) var codesRevealed = false
    @Published private(set) var panelVisible = false
    @Published private(set) var panelCanContinue = false
    @Published private(set) var lockEnabled: Bool
    @Published private(set) var autoLockPolicy: AuthAutoLockPolicy
    @Published var busy = false
    @Published var message: String?
    private var revision: Data?
    private var drag = AuthDrag()
    private(set) var session = UUID()
    private var authentication: LAContext?
    private var unlockSource: AuthUnlockSource?
    private var authRequestSource: AuthUnlockSource?
    private var panelApproval: (id: UUID, expires: ContinuousClock.Instant)?
    private var panelApprovalTask: Task<Void, Never>?
    private var settingsVisible = false
    private var applicationInteractive = true
    private var access: AuthAccessWindow?
    private var autoLockTask: Task<Void, Never>?
    private let vault: AuthVault
    private let storage: (any PluginStorage)?
    private let authenticate: @MainActor (LAContext, String) async throws -> Bool
    private var automaticLoadTask: Task<Void, Never>?
    private let fileIO: AuthFileTransferIO
    private let clipboard: AuthClipboard
    @Published private(set) var fileTransferID: UUID?
    private var fileTransferTask: Task<Void, Never>?

    init(
        vault: AuthVault,
        storage: (any PluginStorage)? = nil,
        fileIO: AuthFileTransferIO = .live,
        clipboard: AuthClipboard = .init(),
        authenticate: @escaping @MainActor (LAContext, String) async throws -> Bool = {
            try await $0.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: $1)
        }
    ) {
        self.vault = vault
        self.storage = storage
        self.fileIO = fileIO
        self.clipboard = clipboard
        self.authenticate = authenticate
        let oldPolicy = storage?.string(forKey: AuthAutoLockPolicy.storageKey)
        autoLockPolicy = AuthAutoLockPolicy(stored: oldPolicy)
        lockEnabled = AuthLockPreference.isEnabled(
            explicit: storage?.object(forKey: AuthLockPreference.storageKey) as? Bool, legacyPolicy: oldPolicy
        )
    }

    func setApplicationActivity(_ state: PluginApplicationActivityState) {
        let interactive = state == .interactive
        guard applicationInteractive != interactive else { return }
        applicationInteractive = interactive
        if interactive { scheduleUngatedLoad() } else { lock() }
    }

    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        visibilityChanged(.panel, visible: visible)
    }

    func setSettingsVisible(_ visible: Bool) {
        guard settingsVisible != visible else { return }
        settingsVisible = visible
        if !visible { cancelFileTransfer() }
        visibilityChanged(.settings, visible: visible)
    }

    private func isVisible(_ source: AuthUnlockSource) -> Bool {
        source == .panel ? panelVisible : settingsVisible
    }

    private func visibilityChanged(_ source: AuthUnlockSource, visible: Bool) {
        if visible {
            if !lockEnabled {
                scheduleUngatedLoad()
                return
            }
            guard expireIfNeeded(), applicationInteractive, access != nil else { return }
            if !unlocked { loadVisibleVault() }
            noteUserInteraction()
            return
        }

        if !lockEnabled {
            if !panelVisible, !settingsVisible { lock() }
            return
        }

        if source == .settings, authRequestSource == .settings, busy {
            lock()
        } else if autoLockPolicy == .onClose, access != nil,
                  (source == .settings || unlockSource == .panel || !settingsVisible) {
            lock()
        } else if !panelVisible, !settingsVisible, unlocked {
            // Between visits, retain only the in-memory authorization window.
            clearDecryptedVault()
        }
    }

    /// Changing the plugin's optional gate never changes the Keychain item or the vault.
    func setLockEnabled(_ enabled: Bool) async {
        guard enabled != lockEnabled, settingsCanShowCodes, !busy else { return }
        if !enabled {
            // Reducing a configured protection requires a fresh user verification,
            // not merely access to an already-open settings window.
            let ticket = session
            busy = true; message = nil; authRequestSource = .settings
            let auth = LAContext(); authentication = auth
            defer {
                if ticket == session { busy = false; authentication = nil; authRequestSource = nil }
            }
            do {
                let verified = try await authenticate(auth, authLocalization.string("lock.disable.reason", defaultValue: "关闭验证码锁定"))
                guard ticket == session, settingsCanShowCodes else { return }
                guard verified else {
                    message = authLocalization.string("lock.disableFailed", defaultValue: "未能验证 Mac 用户身份。锁定仍保持开启。")
                    return
                }
            } catch {
                if ticket == session { message = authLocalization.string("lock.disableFailed", defaultValue: "未能验证 Mac 用户身份。锁定仍保持开启。") }
                return
            }
        }
        storage?.set(enabled, forKey: AuthLockPreference.storageKey)
        lockEnabled = enabled
        lock()
        if !enabled { scheduleUngatedLoad() }
    }

    private func scheduleUngatedLoad() {
        guard !lockEnabled, applicationInteractive, panelVisible || settingsVisible,
              !unlocked, automaticLoadTask == nil else { return }
        let ticket = session
        automaticLoadTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.session == ticket else { return }
            self.automaticLoadTask = nil
            await self.open(from: self.settingsVisible ? .settings : .panel)
        }
    }

    func setAutoLockPolicy(_ policy: AuthAutoLockPolicy) {
        guard lockEnabled, settingsCanShowCodes, !busy, policy != autoLockPolicy else { return }
        _ = expireIfNeeded()
        autoLockPolicy = policy
        storage?.set(policy.rawValue, forKey: AuthAutoLockPolicy.storageKey)
        if policy == .onClose, !panelVisible, !settingsVisible { lock(); return }
        if expireIfNeeded() { scheduleAutoLock() }
    }

    func noteUserInteraction() {
        guard panelVisible || settingsVisible, unlocked, applicationInteractive,
              let current = access else { return }
        let now = ContinuousClock.now
        guard current.isValid(at: now, policy: autoLockPolicy) else { lock(); return }
        guard autoLockPolicy.idleDuration != nil else { return }
        guard access?.noteInteraction(at: now, policy: autoLockPolicy) == true else { return }
        scheduleAutoLock()
    }

    func open(from source: AuthUnlockSource = .settings) async {
        guard applicationInteractive, !busy, isVisible(source) else { return }
        if !lockEnabled {
            if !unlocked { loadVisibleVault() }
            return
        }
        if expireIfNeeded(), access != nil {
            if !unlocked { loadVisibleVault() }
            return
        }
        if source == .panel, let approval = panelApproval, approval.expires > .now {
            forgetPanelApproval()
            openVault(from: source)
            return
        }
        forgetPanelApproval()
        let ticket = session
        busy = true; message = nil; authRequestSource = source
        let auth = LAContext(); authentication = auth
        defer {
            if ticket == session { busy = false; authentication = nil; authRequestSource = nil }
        }
        do {
            guard try await authenticate(auth, authLocalization.string("lock.openReason", defaultValue: "打开本机验证码保险库")),
                  ticket == session, applicationInteractive else { return }
        } catch {
            if ticket == session { message = authLocalization.string("lock.authFailed", defaultValue: "未能验证 Mac 用户身份。保险库保持锁定。") }
            return
        }
        if source == .panel, !panelVisible {
            // macOS may briefly dismiss a menu panel to show its system prompt.
            // Do not read the vault in the background: require a second click
            // in the reopened panel, and keep this confirmation only briefly.
            let id = UUID()
            panelApproval = (id, .now.advanced(by: .seconds(15)))
            panelCanContinue = true
            panelApprovalTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard self?.panelApproval?.id == id else { return }
                self?.forgetPanelApproval()
            }
            return
        }
        guard isVisible(source) else { return }
        openVault(from: source)
    }

    private func openVault(from source: AuthUnlockSource) {
        access = AuthAccessWindow(authorizedAt: .now)
        unlockSource = source
        loadVisibleVault()
        scheduleAutoLock()
    }

    private func loadVisibleVault() {
        guard applicationInteractive, panelVisible || settingsVisible, expireIfNeeded() else { return }
        let ticket = session
        do {
            let opened = try vault.load()
            // A system Keychain dialog can cause a panel to go away during the read.
            guard ticket == session, applicationInteractive, panelVisible || settingsVisible, expireIfNeeded() else { return }
            library = opened.library; revision = opened.revision; unlocked = true; message = nil
        } catch {
            guard ticket == session else { return }
            lock()
            message = AuthFailure.storage.localizedDescription
        }
    }

    private func expireIfNeeded() -> Bool {
        guard lockEnabled else { return true }
        guard let access else { return false }
        if access.isValid(at: .now, policy: autoLockPolicy) { return true }
        lock()
        return false
    }

    private func scheduleAutoLock() {
        autoLockTask?.cancel()
        autoLockTask = nil
        guard let access else { return }
        let id = access.id
        let deadline = access.deadline(for: autoLockPolicy)
        autoLockTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard let self, let current = self.access, current.id == id,
                  current.deadline(for: self.autoLockPolicy) == deadline, !Task.isCancelled else { return }
            _ = self.expireIfNeeded()
        }
    }

    private func forgetPanelApproval() {
        panelApproval = nil
        panelCanContinue = false
        panelApprovalTask?.cancel(); panelApprovalTask = nil
    }

    private func clearDecryptedVault() {
        cancelFileTransfer()
        session = UUID()
        unlocked = false; library = AuthLibrary(); revision = nil; message = nil
        drag.reset()
    }

    func lock() {
        automaticLoadTask?.cancel(); automaticLoadTask = nil
        forgetPanelApproval()
        authentication?.invalidate(); authentication = nil
        authRequestSource = nil; busy = false
        unlockSource = nil; access = nil
        autoLockTask?.cancel(); autoLockTask = nil
        clearDecryptedVault()
    }

    func deactivate() {
        panelVisible = false
        settingsVisible = false
        codesRevealed = false
        clipboard.clearOwnedContents()
        lock()
    }

    @discardableResult
    func inspectFile(from url: URL, source: AuthImportSource, completion: @escaping (Result<AuthImportFormat, Error>) -> Void) -> Task<Void, Never>? {
        beginFileTransfer(
            prepare: { [fileIO] in try await fileIO.inspectFile(url, source) },
            commit: { _, format in format },
            completion: completion
        )
    }

    @discardableResult
    func importFile(from url: URL, format: AuthImportFormat, password: String, to group: UUID,
                    completion: @escaping (Result<AuthImportCounts, Error>) -> Void) -> Task<Void, Never>? {
        beginFileTransfer(
            prepare: { [fileIO] in try await fileIO.readFile(url, format, password) },
            commit: { model, incoming in try model.commitImport(incoming, to: group) },
            completion: completion
        )
    }

    @discardableResult
    func exportBackup(to url: URL, password: String,
                      completion: @escaping (Result<Void, Error>) -> Void) -> Task<Void, Never>? {
        guard settingsCanShowCodes, fileTransferID == nil else { return nil }
        let library = library
        return beginFileTransfer(
            prepare: { [fileIO] in try await fileIO.encodeBackup(library, password) },
            commit: { _, bytes in try AuthVault.writePrivateFile(bytes, to: url) },
            completion: completion
        )
    }

    private func commitImport(_ incoming: AuthTransfer.Import, to group: UUID) throws -> AuthImportCounts {
        let before = accounts.count
        try importAccounts(incoming, to: group)
        return .init(read: incoming.count, added: accounts.count - before)
    }

    private func beginFileTransfer<Prepared: Sendable, Output>(
        prepare: @escaping @Sendable () async throws -> Prepared,
        commit: @escaping (AuthModel, Prepared) throws -> Output,
        completion: @escaping (Result<Output, Error>) -> Void
    ) -> Task<Void, Never>? {
        guard settingsCanShowCodes, fileTransferID == nil else { return nil }
        let id = UUID(), ticket = session
        fileTransferID = id
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let prepared = try await prepare()
                try Task.checkCancellation()
                return prepared
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self, self.fileTransferID == id else { return }
            defer {
                if self.fileTransferID == id {
                    self.fileTransferID = nil
                    self.fileTransferTask = nil
                }
            }
            guard !Task.isCancelled, self.session == ticket, self.settingsCanShowCodes else { return }

            // No suspension between checking the authorized session and committing private data.
            completion(Result { try commit(self, result.get()) })
        }
        fileTransferTask = task
        return task
    }

    private func cancelFileTransfer() {
        fileTransferID = nil
        fileTransferTask?.cancel()
        fileTransferTask = nil
    }

    private var canUseCodes: Bool {
        applicationInteractive && unlocked && (panelVisible || settingsVisible)
            && (!lockEnabled || access?.isValid(at: .now, policy: autoLockPolicy) == true)
    }

    var panelCanShowCodes: Bool { panelVisible && canUseCodes }
    var settingsCanShowCodes: Bool { settingsVisible && canUseCodes }
    var panelCodesRevealed: Bool { codesRevealed && panelCanShowCodes }
    var settingsCodesRevealed: Bool { codesRevealed && settingsCanShowCodes }

    func toggleCodeVisibility(from source: AuthUnlockSource) {
        guard expireIfNeeded(), source == .panel ? panelCanShowCodes : settingsCanShowCodes else { return }
        codesRevealed.toggle()
        noteUserInteraction()
    }

    func panelAccounts(in groupID: UUID?) -> [OTPAccount] {
        guard panelCanShowCodes else { return [] }
        return library.accounts(in: groupID)
    }

    func copyPanelCode(for id: UUID) -> Bool { panelCanShowCodes && copyCode(for: id) }

    func save(_ proposed: AuthLibrary) throws {
        guard expireIfNeeded(), canUseCodes else { throw AuthFailure.locked }
        revision = try vault.save(proposed, replacing: revision)
        drag.reset()
        library = proposed; message = nil
        noteUserInteraction()
    }

    func update(_ edit: (inout AuthLibrary) throws -> Void) throws {
        var proposed = library
        try edit(&proposed)
        try save(proposed)
    }

    func prepareBatchDeletion(_ visibleOrderedIDs: [UUID]) throws -> AuthBatchDeletion {
        guard expireIfNeeded(), settingsCanShowCodes else { throw AuthFailure.locked }
        guard !visibleOrderedIDs.isEmpty, Set(visibleOrderedIDs).count == visibleOrderedIDs.count else {
            throw AuthFailure.invalid
        }
        let byID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let entries = try visibleOrderedIDs.map { id -> AuthBatchDeletion.Entry in
            guard let account = byID[id] else { throw AuthFailure.changed }
            return .init(id: id, service: account.title, account: account.account)
        }
        return .init(session: session, revision: revision, entries: entries)
    }

    func deleteBatch(_ plan: AuthBatchDeletion) throws {
        guard expireIfNeeded(), settingsCanShowCodes, plan.session == session else { throw AuthFailure.locked }
        guard plan.revision == revision else { throw AuthFailure.changed }
        let ids = Set(plan.entries.map(\.id))
        guard !ids.isEmpty, ids.count == plan.entries.count,
              ids.isSubset(of: Set(accounts.map(\.id))) else { throw AuthFailure.changed }
        try update { $0.accounts.removeAll { ids.contains($0.id) } }
    }

    func prepareBatchMove(_ visibleIDs: Set<UUID>) throws -> AuthBatchMove {
        guard expireIfNeeded(), settingsCanShowCodes else { throw AuthFailure.locked }
        guard !visibleIDs.isEmpty, visibleIDs.isSubset(of: Set(accounts.map(\.id))) else { throw AuthFailure.changed }
        return .init(session: session, revision: revision, ids: visibleIDs)
    }

    /// Group creation and moving the selected accounts are committed together.
    func moveBatch(_ plan: AuthBatchMove, to destination: AuthBatchMove.Destination) throws -> AuthGroup? {
        guard expireIfNeeded(), settingsCanShowCodes, plan.session == session else { throw AuthFailure.locked }
        guard plan.revision == revision, !plan.ids.isEmpty,
              plan.ids.isSubset(of: Set(accounts.map(\.id))) else { throw AuthFailure.changed }
        var proposed = library
        let group: AuthGroup
        switch destination {
        case .existing(let id):
            guard let existing = proposed.group(id) else { throw AuthFailure.changed }
            group = existing
        case .newGroup(let name):
            group = try proposed.createGroup(named: name)
        }
        guard try proposed.move(plan.ids, to: group.id) > 0 else { return nil }
        try save(proposed)
        return group
    }

    func importAccounts(_ result: AuthTransfer.Import, to groupID: UUID) throws {
        try update {
            switch result {
            case .accounts(let incoming): try $0.add(incoming, to: groupID)
            case .backup(let library): try $0.restore(library)
            }
        }
    }

    @discardableResult
    func move(_ accountID: UUID, to groupID: UUID) throws -> Bool {
        guard expireIfNeeded(), canUseCodes else { throw AuthFailure.locked }
        var proposed = library
        guard try proposed.move(accountID, to: groupID) else { return false }
        try save(proposed); return true
    }

    func beginDrag(accountID: UUID) -> UUID? {
        guard expireIfNeeded(), canUseCodes, accounts.contains(where: { $0.id == accountID }) else { return nil }
        noteUserInteraction()
        return drag.issue(accountID: accountID, session: session)
    }

    @discardableResult
    func acceptDrop(_ token: UUID, to groupID: UUID) throws -> Bool {
        guard expireIfNeeded(), canUseCodes, let accountID = drag.take(token, session: session) else { return false }
        return try move(accountID, to: groupID)
    }

    @discardableResult
    func reorder(_ id: UUID, relativeTo target: UUID, before: Bool, within scope: Set<UUID>) throws -> Bool {
        guard expireIfNeeded(), settingsCanShowCodes else { throw AuthFailure.locked }
        var proposed = library
        guard proposed.reorder(id, relativeTo: target, before: before, within: scope) else { return false }
        try save(proposed)
        return true
    }

    @discardableResult
    func acceptReorder(_ token: UUID, relativeTo target: UUID, before: Bool, within scope: Set<UUID>) throws -> Bool {
        guard expireIfNeeded(), settingsCanShowCodes, let id = drag.take(token, session: session) else { return false }
        return try reorder(id, relativeTo: target, before: before, within: scope)
    }

    func discardDrag(_ token: UUID) { _ = drag.take(token, session: session) }

    func perform(_ block: () throws -> Void) {
        do { try block() } catch { show(error) }
    }
    func show(_ error: Error) {
        // Do not forward parser or system errors: they can contain input, paths or secrets.
        message = (error as? AuthFailure ?? .storage).localizedDescription
    }

    @discardableResult func copyCode(for id: UUID) -> Bool {
        guard expireIfNeeded(), canUseCodes, let value = accounts.first(where: { $0.id == id }) else { return false }
        guard clipboard.copy(value.code(at: Date())) != nil else {
            message = authLocalization.string("codes.copyFailed", defaultValue: "无法复制验证码。")
            return false
        }
        noteUserInteraction()
        return true
    }
}
