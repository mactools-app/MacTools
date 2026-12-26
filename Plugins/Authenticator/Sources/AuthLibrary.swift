import Foundation

struct AuthGroup: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String

    static let frequent = AuthGroup(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)), name: "常用")
    static let infrequent = AuthGroup(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2)), name: "不常用")
    static let builtIn = [frequent, infrequent]
    // Persisted identities and user-chosen group names never change with the app language.
    var displayName: String {
        switch id {
        case Self.frequent.id: return authLocalization.string("group.favorites", defaultValue: "常用")
        case Self.infrequent.id: return authLocalization.string("group.other", defaultValue: "不常用")
        default:
            if Self.currentReservedNameKeys.contains(Self.nameKey(name)) {
                // Older vaults can contain these names. Distinguish them without renaming data.
                return authLocalization.format("group.customDisplay", defaultValue: "%@（自定义）", name)
            }
            return name
        }
    }

    var isCustom: Bool { !Self.builtIn.contains { $0.id == id } }
    var icon: String { id == Self.frequent.id ? "star" : id == Self.infrequent.id ? "tray" : "folder" }

    private static let reservedLabels = [
        ("group.all", "全部"), ("group.favorites", "常用"), ("group.other", "不常用"),
        ("workspace.all", "全部验证码"),
    ]

    private static var currentReservedNameKeys: Set<String> {
        Set(reservedLabels.map { nameKey(authLocalization.string($0.0, defaultValue: $0.1)) })
    }

    /// Reserve translated system labels across language changes, not just in the current UI.
    static let reservedNameKeys = reservedNameKeys(in: authLocalization.bundle)

    static func reservedNameKeys(in bundle: Bundle) -> Set<String> {
        var keys = Set((reservedLabels.map { $0.1 } + ["All", "Favorites", "Other", "All Codes"]).map(nameKey))
        for language in bundle.localizations {
            guard let url = bundle.url(forResource: language, withExtension: "lproj"),
                  let localized = Bundle(url: url) else { continue }
            for (key, fallback) in reservedLabels {
                keys.insert(nameKey(localized.localizedString(forKey: key, value: fallback, table: nil)))
            }
        }
        return keys
    }

    static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }
    static func nameKey(_ value: String) -> String {
        trimmed(value).folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

struct AuthLibrary: Codable, Equatable, Sendable {
    private(set) var schemaVersion = 2
    private(set) var customGroups: [AuthGroup] = []
    // Optional so existing encrypted vaults/backups retain alphabetical ordering until the first move.
    private(set) var manualOrder: [UUID]?
    var accounts: [OTPAccount] = [] {
        didSet {
            if let order = manualOrder {
                let live = Set(accounts.map(\.id))
                let retained = order.filter { live.contains($0) }
                manualOrder = retained.isEmpty ? nil : retained
            }
        }
    }

    var groups: [AuthGroup] { AuthGroup.builtIn + customGroups }
    var canExport: Bool { !accounts.isEmpty || !customGroups.isEmpty }

    static let defaultPanelGroupID = AuthGroup.frequent.id

    func accounts(in groupID: UUID?) -> [OTPAccount] {
        orderedAccounts(in: groupID)
    }

    func orderedAccounts(in groupID: UUID? = nil) -> [OTPAccount] {
        let entries = groupID.map { id in accounts.filter { $0.groupID == id } } ?? accounts
        let alphabetical = entries.sorted {
            let title = $0.title.localizedStandardCompare($1.title)
            if title != .orderedSame { return title == .orderedAscending }
            return $0.account.localizedStandardCompare($1.account) == .orderedAscending
        }
        guard let order = manualOrder else { return pinnedFirst(alphabetical) }
        let indexed = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let sequenced = order.compactMap { indexed[$0] }
        let positioned = Set(order)
        return pinnedFirst(sequenced + alphabetical.filter { !positioned.contains($0.id) })
    }

    private func pinnedFirst(_ entries: [OTPAccount]) -> [OTPAccount] {
        entries.filter(\.pinned) + entries.filter { !$0.pinned }
    }

    /// Reuse only the occupied slots within the current result and pin tier.
    /// A group or search can never reorder an account that was outside that result.
    @discardableResult
    mutating func reorder(_ source: UUID, relativeTo target: UUID, before: Bool, within scope: Set<UUID>) -> Bool {
        guard source != target, scope.contains(source), scope.contains(target) else { return false }
        let current = orderedAccounts()
        guard let sourceAccount = current.first(where: { $0.id == source }) else { return false }
        let slots = current.indices.filter { scope.contains(current[$0].id) && current[$0].pinned == sourceAccount.pinned }
        var movable = slots.map { current[$0].id }
        guard let start = movable.firstIndex(of: source) else { return false }
        movable.remove(at: start)
        guard let position = movable.firstIndex(of: target) else { return false }
        movable.insert(source, at: position + (before ? 0 : 1))
        let previous = current.map(\.id)
        var next = previous
        for (slot, id) in zip(slots, movable) { next[slot] = id }
        guard next != previous else { return false }
        manualOrder = next
        return true
    }

    func group(_ id: UUID?) -> AuthGroup? { groups.first { $0.id == id } }
    private func containsStoredName(_ name: String, excluding id: UUID? = nil) -> Bool {
        let key = AuthGroup.nameKey(name)
        return key == AuthGroup.nameKey("全部") || groups.contains { $0.id != id && AuthGroup.nameKey($0.name) == key }
    }

    func validate() throws {
        guard schemaVersion == 2 else { throw AuthFailure.version }
        guard customGroups.count <= 100, accounts.count <= 2000 else { throw AuthFailure.tooLarge }
        guard Set(groups.map(\.id)).count == groups.count, Set(accounts.map(\.id)).count == accounts.count else {
            throw AuthFailure.invalid
        }
        if let manualOrder {
            let orderIDs = Set(manualOrder)
            guard orderIDs.count == manualOrder.count,
                  orderIDs.isSubset(of: Set(accounts.map(\.id))) else { throw AuthFailure.invalid }
        }
        for group in customGroups { try validateStoredName(group.name, keeping: group.id) }
        let ids = Set(groups.map(\.id))
        for account in accounts {
            try account.validate()
            guard let groupID = account.groupID, ids.contains(groupID) else { throw AuthFailure.invalid }
        }
    }

    /// Read-only migration of the original ungrouped, authenticated account array.
    static func migrated(_ accounts: [OTPAccount]) throws -> Self {
        var result = Self()
        result.accounts = accounts.map {
            var account = $0
            account.groupID = account.pinned ? AuthGroup.frequent.id : AuthGroup.infrequent.id
            return account
        }
        try result.validate()
        return result
    }

    static func decodeVault(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        if data.first(where: { ![9, 10, 13, 32].contains($0) }) == 91 { // JSON array
            return try migrated(decoder.decode([OTPAccount].self, from: data))
        }
        let result = try decoder.decode(Self.self, from: data)
        try result.validate()
        return result
    }

    @discardableResult
    mutating func createGroup(named value: String) throws -> AuthGroup {
        let name = AuthGroup.trimmed(value)
        try validateNewName(name)
        return try appendGroup(named: name)
    }

    mutating func renameGroup(_ id: UUID, to value: String) throws {
        guard let index = customGroups.firstIndex(where: { $0.id == id }) else { throw AuthFailure.changed }
        let name = AuthGroup.trimmed(value)
        guard name != customGroups[index].name else { return }
        try validateNewName(name, keeping: id)
        customGroups[index].name = name
    }

    mutating func deleteGroup(_ id: UUID) throws {
        guard let index = customGroups.firstIndex(where: { $0.id == id }) else { throw AuthFailure.changed }
        customGroups.remove(at: index)
        for index in accounts.indices where accounts[index].groupID == id {
            accounts[index].groupID = AuthGroup.infrequent.id
        }
    }

    @discardableResult
    mutating func move(_ accountID: UUID, to groupID: UUID) throws -> Bool {
        guard group(groupID) != nil, let index = accounts.firstIndex(where: { $0.id == accountID }) else {
            throw AuthFailure.changed
        }
        guard accounts[index].groupID != groupID else { return false }
        accounts[index].groupID = groupID
        return true
    }

    /// Move a complete selection without changing account metadata or manual ordering.
    @discardableResult
    mutating func move(_ ids: Set<UUID>, to groupID: UUID) throws -> Int {
        guard !ids.isEmpty, group(groupID) != nil, ids.isSubset(of: Set(accounts.map(\.id))) else {
            throw AuthFailure.changed
        }
        var moved = 0
        for index in accounts.indices where ids.contains(accounts[index].id) && accounts[index].groupID != groupID {
            accounts[index].groupID = groupID
            moved += 1
        }
        return moved
    }

    mutating func add(_ newAccounts: [OTPAccount], to groupID: UUID) throws {
        guard group(groupID) != nil else { throw AuthFailure.changed }
        accounts = try AuthMerge.imported(newAccounts.map {
            var account = $0; account.groupID = groupID; return account
        }, into: accounts)
    }

    /// Merge portable groups by name; an existing credential always keeps its local group.
    mutating func restore(_ backup: Self) throws {
        try backup.validate()
        var merged = self
        var groupMap: [UUID: UUID] = [:]
        for group in backup.customGroups {
            let name = AuthGroup.nameKey(group.name)
            if let existing = merged.customGroups.first(where: { AuthGroup.nameKey($0.name) == name }) {
                groupMap[group.id] = existing.id
            } else if merged.group(group.id) == nil {
                guard merged.customGroups.count < 100 else { throw AuthFailure.tooLarge }
                merged.customGroups.append(group)
                groupMap[group.id] = group.id
            } else {
                groupMap[group.id] = try merged.appendGroup(named: group.name).id
            }
        }
        if !backup.accounts.isEmpty {
            let localOrder = merged.orderedAccounts().map(\.id)
            let locals = Set(localOrder)
            let incoming = backup.manualOrder == nil ? backup.accounts : backup.orderedAccounts()
            merged.accounts = try AuthMerge.imported(incoming.map {
                var account = $0
                if let id = account.groupID, let remapped = groupMap[id] { account.groupID = remapped }
                return account
            }, into: merged.accounts)
            if backup.manualOrder != nil {
                let added = merged.accounts.map(\.id).filter { !locals.contains($0) }
                // Restoring into an existing vault must not rearrange its accounts.
                if !added.isEmpty { merged.manualOrder = localOrder + added }
            }
        }
        try merged.validate()
        self = merged
    }

    private mutating func appendGroup(named name: String) throws -> AuthGroup {
        try validateStoredName(name)
        guard customGroups.count < 100 else { throw AuthFailure.tooLarge }
        let group = AuthGroup(id: UUID(), name: name)
        customGroups.append(group)
        return group
    }

    private func validateNewName(_ value: String, keeping id: UUID? = nil) throws {
        try validateStoredName(value, keeping: id)
        guard !AuthGroup.reservedNameKeys.contains(AuthGroup.nameKey(value)) else {
            throw AuthFailure.duplicateGroup
        }
    }

    // Keep the persisted-schema rules unchanged for loading and merging old backups.
    private func validateStoredName(_ value: String, keeping id: UUID? = nil) throws {
        guard !value.isEmpty, value.utf8.count <= 96, value == AuthGroup.trimmed(value),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw AuthFailure.groupName }
        guard !containsStoredName(value, excluding: id) else { throw AuthFailure.duplicateGroup }
    }
}

/// A process-local, one-use drag ticket. Only the ticket UUID leaves the row.
struct AuthDrag: Sendable {
    struct Ticket: Sendable {
        let token: UUID
        let accountID: UUID
        let session: UUID
    }
    private var ticket: Ticket?

    mutating func issue(accountID: UUID, session: UUID) -> UUID {
        let next = Ticket(token: UUID(), accountID: accountID, session: session)
        ticket = next
        return next.token
    }

    mutating func take(_ token: UUID, session: UUID) -> UUID? {
        guard let ticket, ticket.token == token, ticket.session == session else { return nil }
        self.ticket = nil
        return ticket.accountID
    }

    mutating func reset() { ticket = nil }
}
