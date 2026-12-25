import AppKit
import Foundation

/// Chrome, Electron, and similar apps often render user windows in an accessory
/// helper. Display and app activation use the host PID; AX actions retain their
/// source worker, while capture and WindowServer operations use the owner PID.
enum WindowSwitcherProcessMapping {
    struct Candidate: Equatable, Sendable {
        var processIdentifier: pid_t
        var bundleIdentifier: String?
        var bundlePath: String?
        var isRegular: Bool
        var isTerminated: Bool = false
    }

    struct Snapshot: Equatable, Sendable {
        var hostByOwner: [pid_t: pid_t] = [:]

        func host(for pid: pid_t) -> pid_t { hostByOwner[pid] ?? pid }

        func helpersByHost(owningWindowsIn records: [WindowSwitcherWindowRecord]) -> [pid_t: Set<pid_t>] {
            guard !hostByOwner.isEmpty else { return [:] }
            var helpers: [pid_t: Set<pid_t>] = [:]
            for record in records {
                let owner = record.processIdentifier
                guard let host = hostByOwner[owner], host != owner else { continue }
                helpers[host, default: []].insert(owner)
            }
            return helpers
        }
    }

    private struct LiveCandidate {
        let processIdentifier: pid_t
        let bundleIdentifier: String?
        let normalizedBundlePath: String?
        let isRegular: Bool
    }

    static func snapshot(
        runningApplications: [NSRunningApplication] = NSWorkspace.shared.runningApplications,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> Snapshot {
        snapshot(
            candidates: runningApplications.compactMap { app in
                let pid = app.processIdentifier
                guard pid > 0, pid != ownPID, !app.isTerminated else { return nil }
                return Candidate(
                    processIdentifier: pid,
                    bundleIdentifier: app.bundleIdentifier,
                    bundlePath: app.bundleURL?.path,
                    isRegular: app.activationPolicy == .regular
                )
            },
            ownPID: ownPID
        )
    }

    static func snapshot(candidates: [Candidate], ownPID: pid_t) -> Snapshot {
        var seenPIDs: Set<pid_t> = []
        seenPIDs.reserveCapacity(candidates.count)
        var live: [LiveCandidate] = []
        live.reserveCapacity(candidates.count)
        var hostByPath: [Substring: pid_t] = [:]
        var hostByBundle: [Substring: pid_t] = [:]

        for candidate in candidates {
            let pid = candidate.processIdentifier
            guard !candidate.isTerminated, pid > 0, pid != ownPID else { continue }
            guard seenPIDs.insert(pid).inserted else { continue }

            let bundlePath = normalizedPath(candidate.bundlePath)
            live.append(
                LiveCandidate(
                    processIdentifier: pid,
                    bundleIdentifier: candidate.bundleIdentifier,
                    normalizedBundlePath: bundlePath,
                    isRegular: candidate.isRegular
                )
            )

            guard candidate.isRegular else { continue }
            if let bundlePath {
                recordHost(pid, for: bundlePath[...], in: &hostByPath)
            }
            if let bundleID = normalizedBundleIdentifier(candidate.bundleIdentifier) {
                recordHost(pid, for: bundleID[...], in: &hostByBundle)
            }
        }

        guard !hostByPath.isEmpty || !hostByBundle.isEmpty else {
            return Snapshot()
        }

        var hostByOwner: [pid_t: pid_t] = [:]
        for candidate in live {
            let pid = candidate.processIdentifier
            if let path = candidate.normalizedBundlePath,
               let host = embeddedHostPID(normalizedHelperPath: path, hostByPath: hostByPath) {
                hostByOwner[pid] = host
                continue
            }
            if !candidate.isRegular,
               !hostByBundle.isEmpty,
               let helperBundle = normalizedBundleIdentifier(candidate.bundleIdentifier),
               let host = helperHostPID(normalizedHelperBundle: helperBundle, hostByBundle: hostByBundle) {
                hostByOwner[pid] = host
            }
        }

        flattenHostChains(&hostByOwner)
        return Snapshot(hostByOwner: hostByOwner)
    }

    static func embeddedHostPID(helperBundlePath: String, regularBundlePaths: [pid_t: String]) -> pid_t? {
        guard let helperPath = normalizedPath(helperBundlePath) else { return nil }
        var hostByPath: [Substring: pid_t] = [:]
        hostByPath.reserveCapacity(regularBundlePaths.count)
        for (pid, rawHostPath) in regularBundlePaths {
            guard pid > 0, let hostPath = normalizedPath(rawHostPath) else { continue }
            recordHost(pid, for: hostPath[...], in: &hostByPath)
        }
        return embeddedHostPID(normalizedHelperPath: helperPath, hostByPath: hostByPath)
    }

    static func looksLikeHelperBundle(_ helper: String, host: String) -> Bool {
        guard let normalizedHelper = normalizedBundleIdentifier(helper),
              let normalizedHost = normalizedBundleIdentifier(host) else {
            return false
        }
        return helperHostPID(normalizedHelperBundle: normalizedHelper, hostByBundle: [normalizedHost[...]: 1]) != nil
    }

    private static func recordHost(_ pid: pid_t, for key: Substring, in index: inout [Substring: pid_t]) {
        if let existing = index[key] {
            if pid < existing {
                index[key] = pid
            }
        } else {
            index[key] = pid
        }
    }

    private static func embeddedHostPID(
        normalizedHelperPath helperPath: String,
        hostByPath: [Substring: pid_t]
    ) -> pid_t? {
        guard !hostByPath.isEmpty else { return nil }
        let bytes = helperPath.utf8
        let start = bytes.startIndex
        var cursor = bytes.endIndex
        while cursor > start {
            cursor = bytes.index(before: cursor)
            if bytes[cursor] == UInt8(ascii: "/") {
                if cursor == start { break }
                if let hostPID = hostByPath[helperPath[..<cursor]] {
                    return hostPID
                }
            }
        }
        return nil
    }

    private static func helperHostPID(
        normalizedHelperBundle helperBundle: String,
        hostByBundle: [Substring: pid_t]
    ) -> pid_t? {
        let bytes = helperBundle.utf8
        let wholeSlice = helperBundle[...].utf8
        guard bytes.suffix(4).elementsEqual(".gpu".utf8)
            || containsASCII("helper", in: wholeSlice)
            || containsASCII("renderer", in: wholeSlice)
            || containsASCII("plugin", in: wholeSlice) else {
            return nil
        }
        let start = bytes.startIndex
        var cursor = bytes.endIndex
        while cursor > start {
            cursor = bytes.index(before: cursor)
            if bytes[cursor] == UInt8(ascii: ".") {
                if cursor == start { break }
                let tailStart = bytes.index(after: cursor)
                guard tailStart < bytes.endIndex else { continue }
                guard isHelperBundleTail(helperBundle[tailStart...].utf8) else { continue }
                if let hostPID = hostByBundle[helperBundle[..<cursor]] {
                    return hostPID
                }
            }
        }
        return nil
    }

    private static func flattenHostChains(_ hostByOwner: inout [pid_t: pid_t]) {
        guard hostByOwner.values.contains(where: { hostByOwner[$0] != nil }) else { return }
        for (owner, initialHost) in Array(hostByOwner) {
            var resolved = initialHost
            while let next = hostByOwner[resolved] {
                resolved = next
            }
            if resolved != initialHost {
                hostByOwner[owner] = resolved
            }
        }
    }

    private static func isHelperBundleTail(_ tail: Substring.UTF8View) -> Bool {
        tail.elementsEqual("gpu".utf8)
            || containsASCII("helper", in: tail)
            || containsASCII("renderer", in: tail)
            || containsASCII("plugin", in: tail)
    }

    private static func containsASCII(_ needle: StaticString, in haystack: Substring.UTF8View) -> Bool {
        let needleCount = needle.utf8CodeUnitCount
        guard haystack.count >= needleCount else { return false }
        return needle.withUTF8Buffer { needleBuffer in
            let firstByte = needleBuffer[0]
            var index = haystack.startIndex
            let lastStart = haystack.index(haystack.endIndex, offsetBy: -(needleCount - 1))
            while index < lastStart {
                if haystack[index] == firstByte {
                    var matched = true
                    var h = haystack.index(after: index)
                    var n = 1
                    while n < needleCount {
                        if haystack[h] != needleBuffer[n] {
                            matched = false
                            break
                        }
                        h = haystack.index(after: h)
                        n += 1
                    }
                    if matched { return true }
                }
                index = haystack.index(after: index)
            }
            return false
        }
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    private static func normalizedBundleIdentifier(_ bundleIdentifier: String?) -> String? {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return nil }
        let bytes = bundleIdentifier.utf8
        var isASCII = true
        var hasUppercase = false
        for byte in bytes {
            if byte >= 0x80 {
                isASCII = false
                break
            }
            if byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") {
                hasUppercase = true
            }
        }
        if isASCII {
            var start = bytes.startIndex
            var end = bytes.endIndex
            while start < end, isASCIIWhitespace(bytes[start]) {
                start = bytes.index(after: start)
            }
            while end > start {
                let prev = bytes.index(before: end)
                guard isASCIIWhitespace(bytes[prev]) else { break }
                end = prev
            }
            guard start < end else { return nil }
            if !hasUppercase {
                return start == bytes.startIndex && end == bytes.endIndex
                    ? bundleIdentifier
                    : String(bundleIdentifier[start..<end])
            }
            return String(
                decoding: bytes[start..<end].map { byte in
                    (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) ? (byte &+ 32) : byte
                },
                as: UTF8.self
            )
        }

        let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }

    private static func normalizedPath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if isAlreadyStandardizedAbsolutePath(path) {
            return path
        }
        guard !path.allSatisfy(\.isWhitespace) else { return nil }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return standardized == "/" ? nil : standardized
    }

    private static func isAlreadyStandardizedAbsolutePath(_ path: String) -> Bool {
        let bytes = path.utf8
        guard bytes.count > 1,
              bytes.first == UInt8(ascii: "/"),
              bytes.last != UInt8(ascii: "/"),
              !bytes.starts(with: "/private/".utf8) else {
            return false
        }

        var index = bytes.startIndex
        let end = bytes.endIndex
        while index < end {
            let byte = bytes[index]
            if byte >= 0x80 {
                return false
            }
            if byte == UInt8(ascii: "/") {
                let next = bytes.index(after: index)
                let nextByte = bytes[next]
                if nextByte == UInt8(ascii: "/") {
                    return false
                }
                if nextByte == UInt8(ascii: ".") {
                    let afterDot = bytes.index(after: next)
                    if afterDot == end || bytes[afterDot] == UInt8(ascii: "/") {
                        return false
                    }
                    if bytes[afterDot] == UInt8(ascii: ".") {
                        let afterDotDot = bytes.index(after: afterDot)
                        if afterDotDot == end || bytes[afterDotDot] == UInt8(ascii: "/") {
                            return false
                        }
                    }
                }
            }
            index = bytes.index(after: index)
        }
        return true
    }
}
