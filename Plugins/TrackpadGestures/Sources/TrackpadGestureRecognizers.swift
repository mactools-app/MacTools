import Foundation
import MacToolsPluginKit

typealias TrackpadContactSnapshot = TrackpadSensorContact
typealias TrackpadContactFrame = TrackpadSensorFrame

extension TrackpadSensorContact {
    func distance(to other: TrackpadSensorContact) -> Double {
        hypot(x - other.x, y - other.y)
    }
}

struct TrackpadContactSet: Sendable {
    private(set) var contacts: [TrackpadContactSnapshot]

    static let empty = TrackpadContactSet(uniqueContacts: [])

    init(contacts: [TrackpadContactSnapshot]) {
        let count = contacts.count
        if count <= 1 {
            self.contacts = contacts
            return
        }
        if count <= 16 {
            var hasDuplicate = false
            outer: for i in 0..<(count - 1) {
                let id = contacts[i].identifier
                for j in (i + 1)..<count where contacts[j].identifier == id {
                    hasDuplicate = true
                    break outer
                }
            }
            if !hasDuplicate {
                self.contacts = contacts
                return
            }
        }
        var seen = Set<Int>(minimumCapacity: count)
        var deduped: [TrackpadContactSnapshot] = []
        deduped.reserveCapacity(count)
        for index in stride(from: count - 1, through: 0, by: -1) {
            let contact = contacts[index]
            if seen.insert(contact.identifier).inserted {
                deduped.append(contact)
            }
        }
        deduped.reverse()
        self.contacts = deduped
    }

    init(single contact: TrackpadContactSnapshot) {
        self.contacts = [contact]
    }

    private init(uniqueContacts: [TrackpadContactSnapshot]) {
        self.contacts = uniqueContacts
    }

    var isEmpty: Bool { contacts.isEmpty }
    var count: Int { contacts.count }

    subscript(identifier: Int) -> TrackpadContactSnapshot? {
        for contact in contacts where contact.identifier == identifier {
            return contact
        }
        return nil
    }

    func contains(identifier: Int) -> Bool {
        for contact in contacts where contact.identifier == identifier {
            return true
        }
        return false
    }

    mutating func formUnionKeepingExisting(with other: TrackpadContactSet) {
        for contact in other.contacts where !contains(identifier: contact.identifier) {
            contacts.append(contact)
        }
    }

    func firstContact(excluding excluded: TrackpadContactSet) -> TrackpadContactSnapshot? {
        for contact in contacts where !excluded.contains(identifier: contact.identifier) {
            return contact
        }
        return nil
    }

    func subtracting(_ excluded: TrackpadContactSet) -> TrackpadContactSet {
        var result: [TrackpadContactSnapshot] = []
        for contact in contacts where !excluded.contains(identifier: contact.identifier) {
            result.append(contact)
        }
        return TrackpadContactSet(uniqueContacts: result)
    }

    func sortedByIdentifier() -> [TrackpadContactSnapshot] {
        contacts.sorted { $0.identifier < $1.identifier }
    }
}

struct TrackpadGestureRecognitionThresholds: Equatable, Sendable {
    var fixedFingerMovement: Double = 0.035
    var tappingFingerMovement: Double = 0.045
    var tipTapSeparation: Double = 0.04
    var tipTapMiddleMinimumSpan: Double = 0.04
    var tipTapMiddleInsetRatio: Double = 0.20
    var tipTapFixedMinimumDuration: TimeInterval = 0.08
    var tapMinimumDuration: TimeInterval = 0.015
    var tapMaximumDuration: TimeInterval = 0.22
    var acquisitionMaximumDuration: TimeInterval = 0.10
    var longTouchMinimumDuration: TimeInterval = 0.55
    var doubleTapMaximumInterval: TimeInterval = 0.32
    var cooldown: TimeInterval = 0.28

    static let `default` = TrackpadGestureRecognitionThresholds()
}

enum TipTapEpisodeRejectionReason: Equatable, Sendable {
    case fixedFingersNotSettled
    case fixedFingersBecameUnstable
    case tooBrief
    case tooLong
    case movedTooFar
    case wrongRegion
    case extraContact
}

struct TipTapGuideGeometry: Equatable, Sendable {
    let minimumFixedX: Double
    let maximumFixedX: Double
    let leftBoundaryX: Double
    let rightBoundaryX: Double
    let middleRange: ClosedRange<Double>?

    static func make(
        fixedContacts: [TrackpadContactSnapshot],
        thresholds: TrackpadGestureRecognitionThresholds = .default
    ) -> TipTapGuideGeometry? {
        guard let first = fixedContacts.first else {
            return nil
        }
        var minimumX = first.x
        var maximumX = first.x
        for contact in fixedContacts.dropFirst() {
            if contact.x < minimumX { minimumX = contact.x }
            if contact.x > maximumX { maximumX = contact.x }
        }
        let span = maximumX - minimumX
        let middleRange: ClosedRange<Double>?
        if fixedContacts.count >= 2, span >= thresholds.tipTapMiddleMinimumSpan {
            let inset = span * thresholds.tipTapMiddleInsetRatio
            middleRange = (minimumX + inset) ... (maximumX - inset)
        } else {
            middleRange = nil
        }
        return TipTapGuideGeometry(
            minimumFixedX: minimumX,
            maximumFixedX: maximumX,
            leftBoundaryX: minimumX - thresholds.tipTapSeparation,
            rightBoundaryX: maximumX + thresholds.tipTapSeparation,
            middleRange: middleRange
        )
    }

    func classify(x: Double) -> TipTapRegion? {
        if x <= leftBoundaryX {
            return .left
        }
        if x >= rightBoundaryX {
            return .right
        }
        if middleRange?.contains(x) == true {
            return .middle
        }
        return nil
    }
}

struct TipTapRecognizer: Sendable {
    private struct AddedContactEpisode: Sendable {
        let identifier: Int
        let initialContact: TrackpadContactSnapshot
        let startedAt: TimeInterval
    }

    private enum State: Sendable {
        case waitingForZero
        case ready
        case acquiring(initial: TrackpadContactSet, startedAt: TimeInterval)
        case settling(initial: TrackpadContactSet, startedAt: TimeInterval)
        case fixed(
            initial: TrackpadContactSet,
            startedAt: TimeInterval,
            addedContact: AddedContactEpisode?
        )
        case rejectedEpisode(
            initial: TrackpadContactSet,
            startedAt: TimeInterval,
            contacts: TrackpadContactSet,
            reason: TipTapEpisodeRejectionReason
        )
        case cancelled
    }

    private struct TestingRejectionContext: Sendable {
        let anchors: [TrackpadContactSnapshot]
        let candidates: [TrackpadContactSnapshot]
    }

    let fixedFingerCount: Int
    let region: TipTapRegion
    let thresholds: TrackpadGestureRecognitionThresholds

    private var state: State = .waitingForZero
    private var lastRecognitionAt: TimeInterval = -.infinity
    private(set) var lastRejectionReason: TipTapEpisodeRejectionReason?
    private(set) var rejectionSequence: UInt64 = 0
    private var surfacedTestingRejectionSequence: UInt64 = 0
    private var testingRejectionContext: TestingRejectionContext?

    /// Whether the current contact episode contains an added finger that can complete this
    /// recognizer's configured TipTap. The native click correlator reads this synchronously so a
    /// click event emitted at the contact-count peak is not mistaken for a physical finger click.
    var hasQualifiedAddedContact: Bool {
        guard case let .fixed(_, _, addedContact) = state, addedContact != nil else {
            return false
        }
        return true
    }

    var isAwaitingAddedContact: Bool {
        switch state {
        case .settling:
            return true
        case let .fixed(_, _, addedContact):
            return addedContact == nil
        default:
            return false
        }
    }

    var isRejectingAddedContactEpisode: Bool {
        if case .rejectedEpisode = state {
            return true
        }
        return false
    }

    init(
        fixedFingerCount: Int,
        region: TipTapRegion,
        thresholds: TrackpadGestureRecognitionThresholds = .default
    ) {
        self.fixedFingerCount = fixedFingerCount
        self.region = region
        self.thresholds = thresholds
    }

    mutating func process(_ frame: TrackpadContactFrame) -> Bool {
        process(frame, activeContacts: TrackpadContactSet(contacts: frame.contacts))
    }

    mutating func process(
        _ frame: TrackpadContactFrame,
        activeContacts active: TrackpadContactSet
    ) -> Bool {
        switch state {
        case .waitingForZero, .cancelled:
            if active.isEmpty {
                state = .ready
                testingRejectionContext = nil
            }
            return false

        case .ready:
            guard frame.timestamp - lastRecognitionAt >= thresholds.cooldown else {
                if !active.isEmpty {
                    state = .waitingForZero
                }
                return false
            }
            guard !active.isEmpty else {
                return false
            }
            guard active.count <= fixedFingerCount else {
                state = .cancelled
                return false
            }
            if active.count == fixedFingerCount {
                state = .settling(initial: active, startedAt: frame.timestamp)
            } else {
                state = .acquiring(initial: active, startedAt: frame.timestamp)
            }
            return false

        case let .acquiring(initial, startedAt):
            guard !active.isEmpty,
                  active.count <= fixedFingerCount,
                  frame.timestamp - startedAt <= thresholds.acquisitionMaximumDuration,
                  fixedFingersRemainStable(initial: initial, active: active)
            else {
                state = active.isEmpty ? .ready : .cancelled
                return false
            }

            var accumulated = initial
            accumulated.formUnionKeepingExisting(with: active)
            if accumulated.count == fixedFingerCount {
                state = .settling(initial: accumulated, startedAt: frame.timestamp)
            } else {
                state = .acquiring(initial: accumulated, startedAt: startedAt)
            }
            return false

        case let .settling(initial, startedAt):
            guard fixedFingersRemainStable(initial: initial, active: active) else {
                state = active.isEmpty ? .ready : .cancelled
                return false
            }

            let addedCount = active.count - initial.count
            guard frame.timestamp - startedAt >= thresholds.tipTapFixedMinimumDuration else {
                if addedCount > 0 {
                    rejectEpisode(
                        initial: initial,
                        startedAt: startedAt,
                        addedContacts: active.subtracting(initial),
                        reason: .fixedFingersNotSettled
                    )
                }
                return false
            }

            if addedCount == 0 {
                state = .fixed(initial: initial, startedAt: startedAt, addedContact: nil)
                return false
            }
            beginEpisode(
                initial: initial,
                startedAt: startedAt,
                active: active,
                addedCount: addedCount,
                timestamp: frame.timestamp
            )
            return false

        case let .fixed(initial, startedAt, addedContact):
            guard fixedFingersRemainStable(initial: initial, active: active) else {
                if let addedContact {
                    testingRejectionContext = TestingRejectionContext(
                        anchors: initial.sortedByIdentifier(),
                        candidates: [addedContact.initialContact]
                    )
                    recordRejection(.fixedFingersBecameUnstable)
                }
                state = active.isEmpty ? .ready : .cancelled
                return false
            }

            let addedCount = active.count - initial.count
            guard let addedContact else {
                if addedCount == 0 {
                    return false
                }
                beginEpisode(
                    initial: initial,
                    startedAt: startedAt,
                    active: active,
                    addedCount: addedCount,
                    timestamp: frame.timestamp
                )
                return false
            }

            let duration = frame.timestamp - addedContact.startedAt
            guard duration <= thresholds.tapMaximumDuration else {
                rejectOrRearm(
                    initial: initial,
                    startedAt: startedAt,
                    active: active,
                    addedCount: addedCount,
                    reason: .tooLong
                )
                return false
            }

            if let currentTap = active[addedContact.identifier] {
                guard addedCount == 1 else {
                    rejectEpisode(
                        initial: initial,
                        startedAt: startedAt,
                        addedContacts: active.subtracting(initial),
                        reason: .extraContact
                    )
                    return false
                }
                guard currentTap.distance(to: addedContact.initialContact)
                    <= thresholds.tappingFingerMovement else {
                    rejectEpisode(
                        initial: initial,
                        startedAt: startedAt,
                        addedContacts: TrackpadContactSet(single: currentTap),
                        reason: .movedTooFar
                    )
                    return false
                }
                return false
            }

            guard addedCount == 0 else {
                rejectEpisode(
                    initial: initial,
                    startedAt: startedAt,
                    addedContacts: active.subtracting(initial),
                    reason: .extraContact
                )
                return false
            }
            guard duration >= thresholds.tapMinimumDuration else {
                recordRejection(.tooBrief)
                state = .fixed(initial: initial, startedAt: startedAt, addedContact: nil)
                return false
            }

            lastRecognitionAt = frame.timestamp
            lastRejectionReason = nil
            // The release frame still contains the original fixed contacts, so it is already a
            // safe boundary for the next distinct added-finger tap. The contact lifecycle itself
            // prevents duplicate recognition; the generic cooldown remains for brand-new sessions.
            state = .fixed(initial: initial, startedAt: startedAt, addedContact: nil)
            return true

        case let .rejectedEpisode(initial, startedAt, _, reason):
            guard fixedFingersRemainStable(initial: initial, active: active) else {
                state = active.isEmpty ? .ready : .cancelled
                return false
            }
            if active.count > initial.count {
                state = .rejectedEpisode(
                    initial: initial,
                    startedAt: startedAt,
                    contacts: active.subtracting(initial),
                    reason: reason
                )
                return false
            }
            if frame.timestamp - startedAt >= thresholds.tipTapFixedMinimumDuration {
                state = .fixed(initial: initial, startedAt: startedAt, addedContact: nil)
            } else {
                state = .settling(initial: initial, startedAt: startedAt)
            }
            return false
        }
    }

    private mutating func beginEpisode(
        initial: TrackpadContactSet,
        startedAt: TimeInterval,
        active: TrackpadContactSet,
        addedCount: Int,
        timestamp: TimeInterval
    ) {
        guard addedCount == 1, let added = active.firstContact(excluding: initial) else {
            rejectEpisode(
                initial: initial,
                startedAt: startedAt,
                addedContacts: active.subtracting(initial),
                reason: .extraContact
            )
            return
        }
        guard classify(x: added.x, relativeTo: initial) == region else {
            rejectEpisode(
                initial: initial,
                startedAt: startedAt,
                addedContacts: TrackpadContactSet(single: added),
                reason: .wrongRegion
            )
            return
        }
        lastRejectionReason = nil
        state = .fixed(
            initial: initial,
            startedAt: startedAt,
            addedContact: AddedContactEpisode(
                identifier: added.identifier,
                initialContact: added,
                startedAt: timestamp
            )
        )
    }

    private mutating func rejectOrRearm(
        initial: TrackpadContactSet,
        startedAt: TimeInterval,
        active: TrackpadContactSet,
        addedCount: Int,
        reason: TipTapEpisodeRejectionReason
    ) {
        if addedCount == 0 {
            recordRejection(reason)
            state = .fixed(initial: initial, startedAt: startedAt, addedContact: nil)
        } else {
            rejectEpisode(
                initial: initial,
                startedAt: startedAt,
                addedContacts: active.subtracting(initial),
                reason: reason
            )
        }
    }

    private mutating func rejectEpisode(
        initial: TrackpadContactSet,
        startedAt: TimeInterval,
        addedContacts: TrackpadContactSet,
        reason: TipTapEpisodeRejectionReason
    ) {
        recordRejection(reason)
        state = .rejectedEpisode(
            initial: initial,
            startedAt: startedAt,
            contacts: addedContacts,
            reason: reason
        )
    }

    private mutating func recordRejection(_ reason: TipTapEpisodeRejectionReason) {
        lastRejectionReason = reason
        rejectionSequence &+= 1
    }

    mutating func testingSnapshot(
        for gesture: TrackpadGesture
    ) -> TrackpadGestureRecognitionSnapshot {
        let pendingRejectionReason = rejectionSequence > surfacedTestingRejectionSequence
            ? lastRejectionReason
            : nil
        let pendingRejectionContext = pendingRejectionReason == nil
            ? nil
            : testingRejectionContext
        if pendingRejectionReason != nil {
            surfacedTestingRejectionSequence = rejectionSequence
            testingRejectionContext = nil
        }
        var phase: TrackpadGestureRecognitionPhase
        var anchors: [TrackpadContactSnapshot]
        var candidates: [TrackpadContactSnapshot]
        let startedAt: TimeInterval?
        let deadline: TimeInterval?
        switch state {
        case .waitingForZero, .cancelled:
            phase = .waitingForReset
            anchors = []
            candidates = []
            startedAt = nil
            deadline = nil
        case .ready:
            phase = .ready
            anchors = []
            candidates = []
            startedAt = nil
            deadline = nil
        case let .acquiring(initial, start):
            phase = .acquiring
            anchors = initial.sortedByIdentifier()
            candidates = []
            startedAt = start
            deadline = start + thresholds.acquisitionMaximumDuration
        case let .settling(initial, start):
            phase = .settling
            anchors = initial.sortedByIdentifier()
            candidates = []
            startedAt = start
            deadline = start + thresholds.tipTapFixedMinimumDuration
        case let .fixed(initial, _, addedContact):
            phase = addedContact == nil ? .armed : .candidate
            anchors = initial.sortedByIdentifier()
            candidates = addedContact.map { [$0.initialContact] } ?? []
            startedAt = addedContact?.startedAt
            deadline = addedContact.map { $0.startedAt + thresholds.tapMaximumDuration }
        case let .rejectedEpisode(initial, _, contacts, reason):
            phase = .rejected(reason)
            anchors = initial.sortedByIdentifier()
            candidates = contacts.sortedByIdentifier()
            startedAt = nil
            deadline = nil
        }
        if let pendingRejectionReason {
            phase = .rejected(pendingRejectionReason)
            if let pendingRejectionContext {
                anchors = pendingRejectionContext.anchors
                candidates = pendingRejectionContext.candidates
            }
        }
        return TrackpadGestureRecognitionSnapshot(
            gesture: gesture,
            phase: phase,
            anchorContacts: anchors,
            candidateContacts: candidates,
            requiredContactCount: fixedFingerCount + 1,
            movementTolerance: thresholds.tappingFingerMovement,
            startedAt: startedAt,
            deadline: deadline,
            thresholds: thresholds,
            rejectionSequence: rejectionSequence
        )
    }

    private func fixedFingersRemainStable(
        initial: TrackpadContactSet,
        active: TrackpadContactSet
    ) -> Bool {
        guard active.count >= initial.count else { return false }
        for initialContact in initial.contacts {
            guard let current = active[initialContact.identifier],
                  current.distance(to: initialContact) <= thresholds.fixedFingerMovement else {
                return false
            }
        }
        return true
    }

    private func classify(
        x: Double,
        relativeTo fixedContacts: TrackpadContactSet
    ) -> TipTapRegion? {
        TipTapGuideGeometry.make(
            fixedContacts: fixedContacts.contacts,
            thresholds: thresholds
        )?.classify(x: x)
    }
}

struct MultiFingerTapRecognizer: Sendable {
    private enum State: Sendable {
        case waitingForZero
        case ready
        case acquiring(initial: TrackpadContactSet, startedAt: TimeInterval)
        case tracking(initial: TrackpadContactSet, startedAt: TimeInterval, isReleasing: Bool)
        case cancelled
    }

    let fingerCount: Int
    let thresholds: TrackpadGestureRecognitionThresholds

    private var state: State = .waitingForZero
    private var lastRecognitionAt: TimeInterval = -.infinity

    init(
        fingerCount: Int,
        thresholds: TrackpadGestureRecognitionThresholds = .default
    ) {
        self.fingerCount = fingerCount
        self.thresholds = thresholds
    }

    mutating func process(_ frame: TrackpadContactFrame) -> Bool {
        process(frame, activeContacts: TrackpadContactSet(contacts: frame.contacts))
    }

    mutating func process(
        _ frame: TrackpadContactFrame,
        activeContacts active: TrackpadContactSet
    ) -> Bool {
        switch state {
        case .waitingForZero, .cancelled:
            if active.isEmpty {
                state = .ready
            }
            return false
        case .ready:
            guard frame.timestamp - lastRecognitionAt >= thresholds.cooldown else {
                if !active.isEmpty {
                    state = .waitingForZero
                }
                return false
            }
            guard !active.isEmpty else {
                return false
            }
            guard active.count <= fingerCount else {
                state = .cancelled
                return false
            }
            if active.count == fingerCount {
                state = .tracking(initial: active, startedAt: frame.timestamp, isReleasing: false)
            } else {
                state = .acquiring(initial: active, startedAt: frame.timestamp)
            }
            return false
        case let .acquiring(initial, startedAt):
            guard !active.isEmpty,
                  active.count <= fingerCount,
                  frame.timestamp - startedAt <= thresholds.acquisitionMaximumDuration,
                  initial.contacts.allSatisfy({ first in
                      guard let current = active[first.identifier] else { return false }
                      return current.distance(to: first) <= thresholds.tappingFingerMovement
                  })
            else {
                state = .cancelled
                return false
            }

            var accumulated = initial
            accumulated.formUnionKeepingExisting(with: active)
            if accumulated.count == fingerCount {
                state = .tracking(initial: accumulated, startedAt: startedAt, isReleasing: false)
            } else {
                state = .acquiring(initial: accumulated, startedAt: startedAt)
            }
            return false
        case let .tracking(initial, startedAt, wasReleasing):
            let duration = frame.timestamp - startedAt
            guard duration <= thresholds.tapMaximumDuration,
                  active.contacts.allSatisfy({ contact in
                      guard let first = initial[contact.identifier] else { return false }
                      return contact.distance(to: first) <= thresholds.tappingFingerMovement
                  })
            else {
                state = .cancelled
                return false
            }

            if active.isEmpty {
                guard duration >= thresholds.tapMinimumDuration else {
                    state = .cancelled
                    return false
                }
                lastRecognitionAt = frame.timestamp
                state = .ready
                return true
            }

            let isReleasing = wasReleasing || active.count < fingerCount
            if isReleasing && active.count == fingerCount {
                state = .cancelled
                return false
            }
            state = .tracking(initial: initial, startedAt: startedAt, isReleasing: isReleasing)
            return false
        }
    }

    func testingSnapshot(for gesture: TrackpadGesture) -> TrackpadGestureRecognitionSnapshot {
        let phase: TrackpadGestureRecognitionPhase
        let anchors: [TrackpadContactSnapshot]
        let startedAt: TimeInterval?
        let deadline: TimeInterval?
        switch state {
        case .waitingForZero, .cancelled:
            phase = .waitingForReset
            anchors = []
            startedAt = nil
            deadline = nil
        case .ready:
            phase = .ready
            anchors = []
            startedAt = nil
            deadline = nil
        case let .acquiring(initial, start):
            phase = .acquiring
            anchors = initial.sortedByIdentifier()
            startedAt = start
            deadline = start + thresholds.acquisitionMaximumDuration
        case let .tracking(initial, start, _):
            phase = .tracking
            anchors = initial.sortedByIdentifier()
            startedAt = start
            deadline = start + thresholds.tapMaximumDuration
        }
        return TrackpadGestureRecognitionSnapshot(
            gesture: gesture,
            phase: phase,
            anchorContacts: anchors,
            candidateContacts: [],
            requiredContactCount: fingerCount,
            movementTolerance: thresholds.tappingFingerMovement,
            startedAt: startedAt,
            deadline: deadline,
            thresholds: thresholds,
            rejectionSequence: 0
        )
    }
}

struct MultiFingerDoubleTapRecognizer: Sendable {
    let fingerCount: Int
    let thresholds: TrackpadGestureRecognitionThresholds

    private var tapRecognizer: MultiFingerTapRecognizer
    private var firstTapRecognizedAt: TimeInterval?
    private var firstTapContactEpisodeID: TrackpadContactEpisodeID?
    private(set) var recognitionEvidence: TrackpadGestureRecognitionEvidence?
    private var hasActiveEpisode = false

    init(
        fingerCount: Int,
        thresholds: TrackpadGestureRecognitionThresholds = .default
    ) {
        self.fingerCount = fingerCount
        self.thresholds = thresholds
        var episodeThresholds = thresholds
        episodeThresholds.cooldown = 0
        self.tapRecognizer = MultiFingerTapRecognizer(
            fingerCount: fingerCount,
            thresholds: episodeThresholds
        )
    }

    mutating func process(
        _ frame: TrackpadContactFrame,
        contactEpisodeID: TrackpadContactEpisodeID? = nil
    ) -> Bool {
        process(
            frame,
            activeContacts: TrackpadContactSet(contacts: frame.contacts),
            contactEpisodeID: contactEpisodeID
        )
    }

    mutating func process(
        _ frame: TrackpadContactFrame,
        activeContacts: TrackpadContactSet,
        contactEpisodeID: TrackpadContactEpisodeID? = nil
    ) -> Bool {
        recognitionEvidence = nil
        if let firstTapRecognizedAt,
           frame.timestamp - firstTapRecognizedAt > thresholds.doubleTapMaximumInterval {
            self.firstTapRecognizedAt = nil
            self.firstTapContactEpisodeID = nil
        }

        let wasActiveEpisode = hasActiveEpisode
        if !activeContacts.isEmpty {
            hasActiveEpisode = true
        }

        guard tapRecognizer.process(frame, activeContacts: activeContacts) else {
            if activeContacts.isEmpty && wasActiveEpisode {
                // A contact episode occurred but failed the ordinary tap constraints. It must
                // break the pair instead of allowing the recognizer to skip over it.
                hasActiveEpisode = false
                firstTapRecognizedAt = nil
                firstTapContactEpisodeID = nil
            }
            return false
        }

        hasActiveEpisode = false

        if let firstTapRecognizedAt,
           frame.timestamp - firstTapRecognizedAt <= thresholds.doubleTapMaximumInterval {
            if let firstTapContactEpisodeID, let contactEpisodeID {
                recognitionEvidence = .doubleTapEpisodes(
                    first: firstTapContactEpisodeID,
                    second: contactEpisodeID
                )
            }
            self.firstTapRecognizedAt = nil
            self.firstTapContactEpisodeID = nil
            return true
        }

        firstTapRecognizedAt = frame.timestamp
        firstTapContactEpisodeID = contactEpisodeID
        return false
    }

    func testingSnapshot(for gesture: TrackpadGesture) -> TrackpadGestureRecognitionSnapshot {
        let tapSnapshot = tapRecognizer.testingSnapshot(for: gesture)
        guard let firstTapRecognizedAt, !hasActiveEpisode else {
            return tapSnapshot
        }
        return TrackpadGestureRecognitionSnapshot(
            gesture: gesture,
            phase: .waitingForSecondTap,
            anchorContacts: [],
            candidateContacts: [],
            requiredContactCount: fingerCount,
            movementTolerance: thresholds.tappingFingerMovement,
            startedAt: firstTapRecognizedAt,
            deadline: firstTapRecognizedAt + thresholds.doubleTapMaximumInterval,
            thresholds: thresholds,
            rejectionSequence: 0
        )
    }
}

struct LongTouchRecognizer: Sendable {
    private enum State: Sendable {
        case waitingForZero
        case ready
        case acquiring(initial: TrackpadContactSet, startedAt: TimeInterval)
        case tracking(initial: TrackpadContactSet, startedAt: TimeInterval)
        case recognized
        case cancelled
    }

    let fingerCount: Int
    let thresholds: TrackpadGestureRecognitionThresholds

    private var state: State = .waitingForZero

    init(
        fingerCount: Int,
        thresholds: TrackpadGestureRecognitionThresholds = .default
    ) {
        self.fingerCount = fingerCount
        self.thresholds = thresholds
    }

    mutating func process(_ frame: TrackpadContactFrame) -> Bool {
        process(frame, activeContacts: TrackpadContactSet(contacts: frame.contacts))
    }

    mutating func process(
        _ frame: TrackpadContactFrame,
        activeContacts active: TrackpadContactSet
    ) -> Bool {
        switch state {
        case .waitingForZero, .cancelled, .recognized:
            if active.isEmpty {
                state = .ready
            }
            return false
        case .ready:
            guard !active.isEmpty else {
                return false
            }
            guard active.count <= fingerCount else {
                state = .cancelled
                return false
            }
            if active.count == fingerCount {
                state = .tracking(initial: active, startedAt: frame.timestamp)
            } else {
                state = .acquiring(initial: active, startedAt: frame.timestamp)
            }
            return false
        case let .acquiring(initial, startedAt):
            guard !active.isEmpty,
                  active.count <= fingerCount,
                  frame.timestamp - startedAt <= thresholds.acquisitionMaximumDuration,
                  initial.contacts.allSatisfy({ first in
                      guard let current = active[first.identifier] else { return false }
                      return current.distance(to: first) <= thresholds.fixedFingerMovement
                  })
            else {
                state = .cancelled
                return false
            }

            var accumulated = initial
            accumulated.formUnionKeepingExisting(with: active)
            if accumulated.count == fingerCount {
                state = .tracking(initial: accumulated, startedAt: frame.timestamp)
            } else {
                state = .acquiring(initial: accumulated, startedAt: startedAt)
            }
            return false
        case let .tracking(initial, startedAt):
            guard active.count == fingerCount,
                  active.contacts.allSatisfy({ contact in
                      guard let first = initial[contact.identifier] else { return false }
                      return contact.distance(to: first) <= thresholds.fixedFingerMovement
                  })
            else {
                state = .cancelled
                return false
            }

            guard frame.timestamp - startedAt >= thresholds.longTouchMinimumDuration else {
                return false
            }
            state = .recognized
            return true
        }
    }

    func testingSnapshot(for gesture: TrackpadGesture) -> TrackpadGestureRecognitionSnapshot {
        let phase: TrackpadGestureRecognitionPhase
        let anchors: [TrackpadContactSnapshot]
        let startedAt: TimeInterval?
        let deadline: TimeInterval?
        switch state {
        case .waitingForZero, .cancelled:
            phase = .waitingForReset
            anchors = []
            startedAt = nil
            deadline = nil
        case .ready:
            phase = .ready
            anchors = []
            startedAt = nil
            deadline = nil
        case let .acquiring(initial, start):
            phase = .acquiring
            anchors = initial.sortedByIdentifier()
            startedAt = start
            deadline = start + thresholds.acquisitionMaximumDuration
        case let .tracking(initial, start):
            phase = .holding
            anchors = initial.sortedByIdentifier()
            startedAt = start
            deadline = start + thresholds.longTouchMinimumDuration
        case .recognized:
            phase = .recognized
            anchors = []
            startedAt = nil
            deadline = nil
        }
        return TrackpadGestureRecognitionSnapshot(
            gesture: gesture,
            phase: phase,
            anchorContacts: anchors,
            candidateContacts: [],
            requiredContactCount: fingerCount,
            movementTolerance: thresholds.fixedFingerMovement,
            startedAt: startedAt,
            deadline: deadline,
            thresholds: thresholds,
            rejectionSequence: 0
        )
    }
}

private enum TrackpadGestureRecognizer: Sendable {
    case tipTap(TipTapRecognizer)
    case tap(MultiFingerTapRecognizer)
    case doubleTap(MultiFingerDoubleTapRecognizer)
    case longTouch(LongTouchRecognizer)

    var recognitionEvidence: TrackpadGestureRecognitionEvidence? {
        guard case let .doubleTap(recognizer) = self else { return nil }
        return recognizer.recognitionEvidence
    }

    mutating func process(
        _ frame: TrackpadContactFrame,
        activeContacts: TrackpadContactSet,
        contactEpisodeID: TrackpadContactEpisodeID? = nil
    ) -> Bool {
        switch self {
        case .tipTap(var recognizer):
            let recognized = recognizer.process(frame, activeContacts: activeContacts)
            self = .tipTap(recognizer)
            return recognized
        case .tap(var recognizer):
            let recognized = recognizer.process(frame, activeContacts: activeContacts)
            self = .tap(recognizer)
            return recognized
        case .doubleTap(var recognizer):
            let recognized = recognizer.process(
                frame,
                activeContacts: activeContacts,
                contactEpisodeID: contactEpisodeID
            )
            self = .doubleTap(recognizer)
            return recognized
        case .longTouch(var recognizer):
            let recognized = recognizer.process(frame, activeContacts: activeContacts)
            self = .longTouch(recognizer)
            return recognized
        }
    }

    mutating func testingSnapshot(
        for gesture: TrackpadGesture
    ) -> TrackpadGestureRecognitionSnapshot {
        switch self {
        case .tipTap(var recognizer):
            let snapshot = recognizer.testingSnapshot(for: gesture)
            self = .tipTap(recognizer)
            return snapshot
        case let .tap(recognizer):
            return recognizer.testingSnapshot(for: gesture)
        case let .doubleTap(recognizer):
            return recognizer.testingSnapshot(for: gesture)
        case let .longTouch(recognizer):
            return recognizer.testingSnapshot(for: gesture)
        }
    }
}

struct TrackpadGestureProcessingResult: Equatable, Sendable {
    let recognized: [TrackpadGesture]
    var recognitionEvidence: [TrackpadGesture: TrackpadGestureRecognitionEvidence] = [:]
}

struct TrackpadGestureEngine: Sendable {
    private struct ActiveSlot: Sendable {
        let gesture: TrackpadGesture
        let tipTapConsumedMask: UInt64
        let doubleTapConsumedMask: UInt64
    }

    private struct TapSlot: Sendable {
        let bitMask: UInt64
        let slotIndex: Int
    }

    private var configuredGestures = Set<TrackpadGesture>()
    private var activeSlots: [ActiveSlot] = []
    private var slotIndexByGesture: [TrackpadGesture: Int] = [:]
    private var tapSlots: [TapSlot] = []
    private var initialRecognizerTemplate: [TrackpadGestureRecognizer] = []
    private var recognizersByDevice: [UInt64: [TrackpadGestureRecognizer]] = [:]
    private var devicesWithActiveContacts = Set<UInt64>()
    private var devicesWaitingForContactReset = Set<UInt64>()
    private var devicesReadyAfterSuppression = Set<UInt64>()
    private var devicesReadyAfterLifecycleSuppression = Set<UInt64>()
    private var requiresInitialContactReset = false
    private var requiresLifecycleContactReset = false
    private let thresholds: TrackpadGestureRecognitionThresholds

    init(
        gestures: Set<TrackpadGesture> = [],
        thresholds: TrackpadGestureRecognitionThresholds = .default
    ) {
        self.configuredGestures = gestures
        self.thresholds = thresholds
        rebuildCompiledSlots()
    }

    mutating func updateGestures(_ gestures: Set<TrackpadGesture>) {
        guard configuredGestures != gestures else {
            return
        }
        configuredGestures = gestures
        rebuildCompiledSlots()
        recognizersByDevice.removeAll()
        devicesWaitingForContactReset.formUnion(devicesWithActiveContacts)
        devicesReadyAfterSuppression.subtract(devicesWithActiveContacts)
        requiresInitialContactReset = !devicesWaitingForContactReset.isEmpty
    }

    mutating func beginSuppression(activeDeviceIDs: Set<UInt64>? = nil) {
        if let activeDeviceIDs {
            devicesWithActiveContacts = activeDeviceIDs
            devicesWaitingForContactReset = activeDeviceIDs
        }
        let knownDevices = Set(recognizersByDevice.keys)
        if activeDeviceIDs == nil {
            devicesWaitingForContactReset.formUnion(devicesWithActiveContacts)
        }
        devicesReadyAfterSuppression.formUnion(knownDevices.subtracting(devicesWithActiveContacts))
        devicesReadyAfterSuppression.subtract(devicesWithActiveContacts)
        recognizersByDevice.removeAll()
        requiresInitialContactReset = !devicesWaitingForContactReset.isEmpty
    }

    mutating func beginSuppression(deviceID: UInt64) {
        recognizersByDevice.removeValue(forKey: deviceID)
        if devicesWithActiveContacts.contains(deviceID) {
            devicesWaitingForContactReset.insert(deviceID)
            devicesReadyAfterSuppression.remove(deviceID)
        } else {
            devicesWaitingForContactReset.remove(deviceID)
            devicesReadyAfterSuppression.insert(deviceID)
        }
    }

    mutating func beginLifecycleSuppression() {
        recognizersByDevice.removeAll()
        devicesWithActiveContacts.removeAll()
        devicesWaitingForContactReset.removeAll()
        devicesReadyAfterSuppression.removeAll()
        devicesReadyAfterLifecycleSuppression.removeAll()
        requiresInitialContactReset = false
        requiresLifecycleContactReset = true
    }

    mutating func process(
        _ frame: TrackpadContactFrame,
        suppressRecognition: Bool = false,
        contactEpisodeID: TrackpadContactEpisodeID? = nil
    ) -> TrackpadGestureProcessingResult {
        if frame.contacts.isEmpty {
            devicesWithActiveContacts.remove(frame.deviceID)
        } else {
            devicesWithActiveContacts.insert(frame.deviceID)
        }
        guard !configuredGestures.isEmpty else {
            return TrackpadGestureProcessingResult(recognized: [])
        }

        if suppressRecognition {
            beginSuppression()
            if frame.contacts.isEmpty {
                devicesWaitingForContactReset.remove(frame.deviceID)
                devicesReadyAfterSuppression.insert(frame.deviceID)
                if requiresLifecycleContactReset {
                    devicesReadyAfterLifecycleSuppression.insert(frame.deviceID)
                }
            } else {
                devicesWaitingForContactReset.insert(frame.deviceID)
                devicesReadyAfterSuppression.remove(frame.deviceID)
                if requiresLifecycleContactReset {
                    devicesReadyAfterLifecycleSuppression.remove(frame.deviceID)
                }
            }
            requiresInitialContactReset = !devicesWaitingForContactReset.isEmpty
            return TrackpadGestureProcessingResult(recognized: [])
        }

        if requiresLifecycleContactReset,
           !devicesReadyAfterLifecycleSuppression.contains(frame.deviceID) {
            if frame.contacts.isEmpty {
                devicesWaitingForContactReset.remove(frame.deviceID)
                devicesReadyAfterSuppression.insert(frame.deviceID)
                devicesReadyAfterLifecycleSuppression.insert(frame.deviceID)
            } else {
                devicesWaitingForContactReset.insert(frame.deviceID)
            }
            return TrackpadGestureProcessingResult(recognized: [])
        }

        if requiresInitialContactReset {
            if frame.contacts.isEmpty {
                devicesWaitingForContactReset.remove(frame.deviceID)
                devicesReadyAfterSuppression.insert(frame.deviceID)
                guard devicesWaitingForContactReset.isEmpty else {
                    return TrackpadGestureProcessingResult(recognized: [])
                }
                requiresInitialContactReset = false
            } else {
                devicesWaitingForContactReset.insert(frame.deviceID)
                devicesReadyAfterSuppression.remove(frame.deviceID)
                return TrackpadGestureProcessingResult(recognized: [])
            }
        }

        if devicesWaitingForContactReset.contains(frame.deviceID) {
            guard frame.contacts.isEmpty else {
                return TrackpadGestureProcessingResult(recognized: [])
            }
            devicesWaitingForContactReset.remove(frame.deviceID)
        }

        let needsEmptyReset = devicesReadyAfterSuppression.remove(frame.deviceID) != nil
        if activeSlots.isEmpty {
            if recognizersByDevice[frame.deviceID] == nil {
                recognizersByDevice[frame.deviceID] = []
            }
            return TrackpadGestureProcessingResult(recognized: [])
        }

        let activeContacts = TrackpadContactSet(contacts: frame.contacts)
        return Self.processActiveSlots(
            frame: frame,
            activeContacts: activeContacts,
            contactEpisodeID: contactEpisodeID,
            needsEmptyReset: needsEmptyReset,
            activeSlots: activeSlots,
            tapSlots: tapSlots,
            initialRecognizerTemplate: initialRecognizerTemplate,
            recognizers: &recognizersByDevice[frame.deviceID, default: initialRecognizerTemplate]
        )
    }

    mutating func removeDevice(_ deviceID: UInt64) {
        recognizersByDevice.removeValue(forKey: deviceID)
        devicesWithActiveContacts.remove(deviceID)
        let wasWaiting = devicesWaitingForContactReset.remove(deviceID) != nil
        devicesReadyAfterSuppression.remove(deviceID)
        devicesReadyAfterLifecycleSuppression.remove(deviceID)
        if wasWaiting && devicesWaitingForContactReset.isEmpty {
            requiresInitialContactReset = false
        }
    }

    mutating func testingSnapshot(
        for gesture: TrackpadGesture,
        deviceID: UInt64
    ) -> TrackpadGestureRecognitionSnapshot? {
        if let physicalClickFingerCount = gesture.physicalClickFingerCount {
            return TrackpadGestureRecognitionSnapshot(
                gesture: gesture,
                phase: .physicalClick,
                anchorContacts: [],
                candidateContacts: [],
                requiredContactCount: physicalClickFingerCount,
                movementTolerance: 0,
                startedAt: nil,
                deadline: nil,
                thresholds: .default,
                rejectionSequence: 0
            )
        }
        if let slotIndex = slotIndexByGesture[gesture],
           recognizersByDevice[deviceID]?.indices.contains(slotIndex) == true {
            return recognizersByDevice[deviceID]![slotIndex].testingSnapshot(for: gesture)
        }
        var recognizer = makeTouchRecognizer(for: gesture)
        return recognizer.testingSnapshot(for: gesture)
    }

    private static func processActiveSlots(
        frame: TrackpadContactFrame,
        activeContacts: TrackpadContactSet,
        contactEpisodeID: TrackpadContactEpisodeID?,
        needsEmptyReset: Bool,
        activeSlots: [ActiveSlot],
        tapSlots: [TapSlot],
        initialRecognizerTemplate: [TrackpadGestureRecognizer],
        recognizers: inout [TrackpadGestureRecognizer]
    ) -> TrackpadGestureProcessingResult {
        if needsEmptyReset {
            let emptyFrame = TrackpadContactFrame(
                deviceID: frame.deviceID,
                timestamp: frame.timestamp,
                contacts: []
            )
            for index in recognizers.indices {
                _ = recognizers[index].process(emptyFrame, activeContacts: .empty)
            }
        }

        var recognized: [TrackpadGesture] = []
        var recognitionEvidence: [TrackpadGesture: TrackpadGestureRecognitionEvidence] = [:]
        var tipTapConsumedMask: UInt64 = 0
        var doubleTapConsumedMask: UInt64 = 0

        for index in activeSlots.indices {
            if recognizers[index].process(
                frame,
                activeContacts: activeContacts,
                contactEpisodeID: contactEpisodeID
            ) {
                let slot = activeSlots[index]
                recognized.append(slot.gesture)
                if let evidence = recognizers[index].recognitionEvidence {
                    recognitionEvidence[slot.gesture] = evidence
                }
                tipTapConsumedMask |= slot.tipTapConsumedMask
                doubleTapConsumedMask |= slot.doubleTapConsumedMask
            }
        }

        if tipTapConsumedMask != 0 {
            for tapSlot in tapSlots where (tipTapConsumedMask & tapSlot.bitMask) != 0 {
                // TipTap is the more specific interpretation. Reset the overlapping tap recognizer
                // until the remaining fixed contacts reach zero, so one sequence cannot double-fire.
                recognizers[tapSlot.slotIndex] = initialRecognizerTemplate[tapSlot.slotIndex]
            }
        }

        let suppressedTapMask = tipTapConsumedMask | doubleTapConsumedMask
        if suppressedTapMask != 0 {
            recognized.removeAll { gesture in
                guard let count = gesture.fingerTapCount else {
                    return false
                }
                return (suppressedTapMask & (1 << UInt64(count))) != 0
            }
        }

        return TrackpadGestureProcessingResult(
            recognized: recognized,
            recognitionEvidence: recognitionEvidence
        )
    }

    private mutating func rebuildCompiledSlots() {
        let sortedGestures = configuredGestures.sorted { $0.rawValue < $1.rawValue }
        var slots: [ActiveSlot] = []
        var indicesByGesture = Dictionary<TrackpadGesture, Int>(minimumCapacity: sortedGestures.count)
        var compiledTapSlots: [TapSlot] = []
        var template: [TrackpadGestureRecognizer] = []
        slots.reserveCapacity(sortedGestures.count)
        template.reserveCapacity(sortedGestures.count)

        for gesture in sortedGestures where gesture.physicalClickFingerCount == nil {
            let slotIndex = slots.count
            let tipTapMask: UInt64 = gesture.tipTapConfiguration.map {
                1 << UInt64($0.fixedFingerCount + 1)
            } ?? 0
            let doubleTapMask: UInt64 = gesture.doubleFingerTapCount.map {
                1 << UInt64($0)
            } ?? 0
            slots.append(ActiveSlot(
                gesture: gesture,
                tipTapConsumedMask: tipTapMask,
                doubleTapConsumedMask: doubleTapMask
            ))
            indicesByGesture[gesture] = slotIndex
            if let tapCount = gesture.fingerTapCount {
                compiledTapSlots.append(TapSlot(
                    bitMask: 1 << UInt64(tapCount),
                    slotIndex: slotIndex
                ))
            }
            template.append(makeTouchRecognizer(for: gesture))
        }

        activeSlots = slots
        slotIndexByGesture = indicesByGesture
        tapSlots = compiledTapSlots
        initialRecognizerTemplate = template
    }

    private func makeTouchRecognizer(for gesture: TrackpadGesture) -> TrackpadGestureRecognizer {
        if let tipTap = gesture.tipTapConfiguration {
            return .tipTap(TipTapRecognizer(
                fixedFingerCount: tipTap.fixedFingerCount,
                region: tipTap.region,
                thresholds: thresholds
            ))
        }
        if let count = gesture.fingerTapCount {
            return .tap(MultiFingerTapRecognizer(fingerCount: count, thresholds: thresholds))
        }
        if let count = gesture.doubleFingerTapCount {
            return .doubleTap(MultiFingerDoubleTapRecognizer(
                fingerCount: count,
                thresholds: thresholds
            ))
        }
        return .longTouch(LongTouchRecognizer(
            fingerCount: gesture.longTouchFingerCount ?? 3,
            thresholds: thresholds
        ))
    }
}
