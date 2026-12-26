import ApplicationServices
import Foundation
import Darwin

/// Used only on the owning process worker queue. AXWindows may omit windows on
/// other Spaces, so a selected exact window can require a bounded remote lookup.
struct WindowSwitcherOffSpaceResolver {
    static let defaultCacheLimit = 64

    private struct TargetKey: Hashable {
        let pid: pid_t
        let number: CGWindowID
    }

    private typealias CreateElement = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private static let createElement: CreateElement? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let pointer = dlsym(handle, "_AXUIElementCreateWithRemoteToken") else { return nil }
        return unsafeBitCast(pointer, to: CreateElement.self)
    }()

    // Continue a sparse lookup on the next explicit selection instead of
    // repeatedly scanning the same prefix. This is not a background polling loop.
    private(set) var nextElementID: UInt64 = 0
    private let cacheLimit: Int
    private var searchTarget: TargetKey?
    private var cached: [TargetKey: AXUIElement] = [:]
    private var cacheOrder: [TargetKey] = []

    init(cacheLimit: Int = defaultCacheLimit) {
        self.cacheLimit = max(0, cacheLimit)
    }

    mutating func resolve(pid: pid_t, number: CGWindowID, access: any WindowSwitcherAXAccess,
                          candidates: [AXUIElement], shouldContinue: () -> Bool,
                          now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                          candidate: ((pid_t, UInt64) -> AXUIElement?)? = nil) -> AXUIElement? {
        guard pid > 0, number > 0, shouldContinue() else { return nil }
        let deadline = now() + 0.25
        let key = TargetKey(pid: pid, number: number)
        var seen: Set<WindowSwitcherAXIdentity> = []

        func isMatchingWindow(_ element: AXUIElement) -> Bool {
            guard access.windowNumber(element) == number,
                  let attributes = access.windowAttributes(element),
                  attributes.first as? String == kAXWindowRole else { return false }
            return true
        }

        if let existing = cached[key] {
            guard now() < deadline else { return nil }
            if isMatchingWindow(existing) {
                promoteCachedKey(key)
                return shouldContinue() ? existing : nil
            }
            removeCachedKey(key)
            seen.insert(WindowSwitcherAXIdentity(element: existing))
        }

        for element in candidates {
            guard shouldContinue(), now() < deadline else { return nil }
            guard seen.insert(WindowSwitcherAXIdentity(element: element)).inserted else { continue }
            if isMatchingWindow(element) {
                remember(element, for: key)
                clearSearchState(ifMatching: key)
                return shouldContinue() ? element : nil
            }
        }

        guard candidate != nil || (access.observesSystemNotifications && Self.createElement != nil) else { return nil }
        if searchTarget != key {
            searchTarget = key
            nextElementID = 0
        }
        let make = candidate ?? Self.element
        // Both time and count are bounded even if an injected/system clock stalls.
        for _ in 0..<20_000 {
            guard shouldContinue(), now() < deadline else { return nil }
            let id = nextElementID
            guard let element = make(pid, id) else {
                nextElementID = id == UInt64.max ? 0 : id + 1
                continue
            }
            guard shouldContinue(), now() < deadline else { return nil }
            if seen.contains(WindowSwitcherAXIdentity(element: element)) {
                nextElementID = id == UInt64.max ? 0 : id + 1
                continue
            }
            AXUIElementSetMessagingTimeout(element, 0.025)
            if isMatchingWindow(element) {
                remember(element, for: key)
                clearSearchState(ifMatching: key)
                return shouldContinue() ? element : nil
            }
            nextElementID = id == UInt64.max ? 0 : id + 1
        }
        return nil
    }

    private mutating func clearSearchState(ifMatching key: TargetKey) {
        guard searchTarget == key else { return }
        searchTarget = nil
        nextElementID = 0
    }

    private mutating func remember(_ element: AXUIElement, for key: TargetKey) {
        guard cacheLimit > 0 else { return }
        if cached.count >= cacheLimit {
            cached.removeValue(forKey: cacheOrder.removeFirst())
        }
        cached[key] = element
        cacheOrder.append(key)
    }

    private mutating func promoteCachedKey(_ key: TargetKey) {
        guard cacheOrder.last != key, let index = cacheOrder.firstIndex(of: key) else { return }
        cacheOrder.remove(at: index)
        cacheOrder.append(key)
    }

    private mutating func removeCachedKey(_ key: TargetKey) {
        cached.removeValue(forKey: key)
        if let index = cacheOrder.firstIndex(of: key) {
            cacheOrder.remove(at: index)
        }
    }

    private static func element(pid: pid_t, id: UInt64) -> AXUIElement? {
        // Runtime token layout: process ID, reserved word, Cocoa marker, element ID.
        // The unaligned ID field is written as bytes, never loaded through a pointer.
        var token = Data(count: 20)
        token.withUnsafeMutableBytes {
            $0.storeBytes(of: pid, toByteOffset: 0, as: pid_t.self)
            $0.storeBytes(of: UInt32(0x636f636f), toByteOffset: 8, as: UInt32.self)
            $0.storeBytes(of: id, toByteOffset: 12, as: UInt64.self)
        }
        return createElement?(token as CFData)?.takeRetainedValue()
    }
}

/// The handle remains confined to its process worker for reads and mutations.
struct WindowSwitcherResolvedWindow: @unchecked Sendable {
    let number: CGWindowID
    let element: AXUIElement
    var ownerPID: pid_t? = nil
}
