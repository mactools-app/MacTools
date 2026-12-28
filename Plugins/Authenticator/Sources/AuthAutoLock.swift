import Foundation

enum AuthAutoLockPolicy: String, CaseIterable, Identifiable, Sendable {
    static let storageKey = "auto-lock-policy"

    case onClose = "on-close"
    case oneMinute = "idle-1m"
    case fiveMinutes = "idle-5m"
    case fifteenMinutes = "idle-15m"

    var id: String { rawValue }

    init(stored: String?) {
        self = Self(rawValue: stored ?? "") ?? .onClose
    }

    var title: String {
        switch self {
        case .onClose: authLocalization.string("lock.onClose", defaultValue: "关闭时立即锁定")
        case .oneMinute: authLocalization.format("lock.idle", defaultValue: "闲置 %@ 分钟", authNumber(1))
        case .fiveMinutes: authLocalization.format("lock.idle", defaultValue: "闲置 %@ 分钟", authNumber(5))
        case .fifteenMinutes: authLocalization.format("lock.idle", defaultValue: "闲置 %@ 分钟", authNumber(15))
        }
    }

    var idleDuration: Duration? {
        switch self {
        case .onClose: nil
        case .oneMinute: .seconds(60)
        case .fiveMinutes: .seconds(300)
        case .fifteenMinutes: .seconds(900)
        }
    }
}

enum AuthLockPreference {
    static let storageKey = "lock-enabled"

    static func isEnabled(explicit: Bool?, legacyPolicy: String?) -> Bool {
        if let explicit { return explicit }
        // Older versions only persisted the duration after an explicit policy change.
        return legacyPolicy.flatMap(AuthAutoLockPolicy.init(rawValue:)) != nil
    }
}

/// Memory-only authorization after a successful macOS identity check.
/// This contains no vault key, account metadata, codes, or decrypted data.
struct AuthAccessWindow {
    static let maximumDuration: Duration = .seconds(900)

    let id = UUID()
    let authorizedAt: ContinuousClock.Instant
    private(set) var lastInteraction: ContinuousClock.Instant

    init(authorizedAt now: ContinuousClock.Instant) {
        authorizedAt = now
        lastInteraction = now
    }

    func deadline(for policy: AuthAutoLockPolicy) -> ContinuousClock.Instant {
        let hardLimit = authorizedAt.advanced(by: Self.maximumDuration)
        guard let idle = policy.idleDuration else { return hardLimit }
        return min(hardLimit, lastInteraction.advanced(by: idle))
    }

    func isValid(at now: ContinuousClock.Instant, policy: AuthAutoLockPolicy) -> Bool {
        now < deadline(for: policy)
    }

    @discardableResult
    mutating func noteInteraction(at now: ContinuousClock.Instant, policy: AuthAutoLockPolicy) -> Bool {
        guard isValid(at: now, policy: policy) else { return false }
        lastInteraction = max(lastInteraction, now)
        return true
    }
}
