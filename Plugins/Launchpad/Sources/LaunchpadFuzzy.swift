import Foundation

/// Subsequence fuzzy matching with relevance scoring for the launcher search.
///
/// A query matches a name when its characters appear in order (case-insensitive).
/// Scoring keeps the common cases on top: a prefix outranks a substring, which
/// outranks a scattered subsequence; consecutive runs are rewarded so "saf" still
/// surfaces "Safari" above incidental subsequence hits.
enum LaunchpadFuzzy {
    static let prefixScore = 1000
    static let substringScore = 500

    private enum FastPathResult {
        case score(Int?)
        case fallback
    }

    /// Returns a relevance score (higher = better) if `query` matches `name`, else nil.
    /// An empty query matches everything with score 0 (caller keeps its own order).
    static func score(name: String, query: String) -> Int? {
        guard !query.isEmpty else { return 0 }

        switch scoreASCIIFastPath(name: name, query: query) {
        case .score(let value):
            return value
        case .fallback:
            return scoreUnicode(name: name, query: query)
        }
    }

    private static func scoreASCIIFastPath(name: String, query: String) -> FastPathResult {
        let result: FastPathResult? = query.utf8.withContiguousStorageIfAvailable { qBuf in
            guard isPlainASCII(qBuf) else { return .fallback }
            return name.utf8.withContiguousStorageIfAvailable { nBuf in
                scorePlainASCII(name: nBuf, query: qBuf)
            } ?? .fallback
        }
        return result ?? .fallback
    }

    @inline(__always)
    private static func isPlainASCIIByte(_ byte: UInt8) -> Bool {
        byte < 0x80 && byte != UInt8(ascii: "\r")
    }

    @inline(__always)
    private static func isPlainASCII(_ buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        for byte in buffer where !isPlainASCIIByte(byte) {
            return false
        }
        return true
    }

    @inline(__always)
    private static func foldASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    private static func scorePlainASCII(
        name nBuf: UnsafeBufferPointer<UInt8>,
        query qBuf: UnsafeBufferPointer<UInt8>
    ) -> FastPathResult {
        let nLen = nBuf.count
        let qLen = qBuf.count
        guard qLen <= nLen else {
            return isPlainASCII(nBuf) ? .score(nil) : .fallback
        }

        let q0 = foldASCII(qBuf[0])
        let firstSearchLimit = nLen - qLen

        var firstMatch = -1
        var ni = 0
        while ni <= firstSearchLimit {
            let byte = nBuf[ni]
            if !isPlainASCIIByte(byte) {
                return .fallback
            }
            if foldASCII(byte) == q0 {
                firstMatch = ni
                ni += 1
                break
            }
            ni += 1
        }
        while ni < nLen {
            if !isPlainASCIIByte(nBuf[ni]) {
                return .fallback
            }
            ni += 1
        }

        guard firstMatch >= 0 else { return .score(nil) }

        var run = 1
        var score = 1 + run
        ni = firstMatch + 1
        var qi = 1
        while qi < qLen {
            let target = foldASCII(qBuf[qi])
            let limit = nLen - (qLen - qi)
            var matched = false
            while ni <= limit {
                let candidate = foldASCII(nBuf[ni])
                ni += 1
                if candidate == target {
                    run += 1
                    score += 1 + run
                    matched = true
                    break
                }
                run = 0
            }
            if !matched {
                return .score(nil)
            }
            qi += 1
        }

        if run == qLen {
            return .score(firstMatch == 0 ? prefixScore : substringScore)
        }

        if containsLaterSubstringPlainASCII(name: nBuf, query: qBuf, q0: q0, from: firstMatch + 1) {
            return .score(substringScore)
        }

        return .score(score)
    }

    private static func containsLaterSubstringPlainASCII(
        name nBuf: UnsafeBufferPointer<UInt8>,
        query qBuf: UnsafeBufferPointer<UInt8>,
        q0: UInt8,
        from startOffset: Int
    ) -> Bool {
        let qLen = qBuf.count
        let lastStart = nBuf.count - qLen

        var start = startOffset
        while start <= lastStart {
            if foldASCII(nBuf[start]) == q0 {
                var offset = 1
                while offset < qLen && foldASCII(nBuf[start + offset]) == foldASCII(qBuf[offset]) {
                    offset += 1
                }
                if offset == qLen {
                    return true
                }
            }
            start += 1
        }
        return false
    }

    private static func scoreUnicode(name: String, query: String) -> Int? {
        let q = lowercasedIfNeeded(query)

        // UAX #15 canonical equivalence: after lowercasing (which maps U+212A to 'k'),
        // only U+037E (;) and U+1FEF (`) match plain ASCII.
        if hasUnmatchableNonASCIIForPlainASCII(q),
           name.utf8.withContiguousStorageIfAvailable({ isPlainASCII($0) }) == true {
            return nil
        }

        let n = lowercasedIfNeeded(name)

        var qIdx = q.startIndex
        let qFirst = q[qIdx]

        var nIdx = n.startIndex
        var firstMatchIndex: String.Index?
        while nIdx < n.endIndex {
            if n[nIdx] == qFirst {
                firstMatchIndex = nIdx
                break
            }
            nIdx = n.index(after: nIdx)
        }
        guard let firstMatch = firstMatchIndex else { return nil }

        var run = 1
        var score = 1 + run
        var qCount = 1
        nIdx = n.index(after: firstMatch)
        qIdx = q.index(after: qIdx)

        while qIdx < q.endIndex {
            let qc = q[qIdx]
            qCount += 1
            var matched = false
            while nIdx < n.endIndex {
                let nc = n[nIdx]
                nIdx = n.index(after: nIdx)
                if nc == qc {
                    run += 1
                    score += 1 + run
                    matched = true
                    break
                }
                run = 0
            }
            if !matched { return nil }
            qIdx = q.index(after: qIdx)
        }

        if run == qCount {
            return firstMatch == n.startIndex ? prefixScore : substringScore
        }

        let searchStart = n.index(after: firstMatch)
        if n[searchStart...].contains(q) {
            return substringScore
        }

        return score
    }

    @inline(__always)
    private static func isCaseInvariantNonASCII(_ value: UInt32) -> Bool {
        (value >= 0x3000 && value <= 0x30FF)
            || (value >= 0x3400 && value <= 0x4DBF)
            || (value >= 0x4E00 && value <= 0x9FFF)
            || (value >= 0xAC00 && value <= 0xD7A3)
            || (value >= 0xF900 && value <= 0xFAFF)
    }

    @inline(__always)
    private static func hasUnmatchableNonASCIIForPlainASCII(_ string: String) -> Bool {
        for scalar in string.unicodeScalars {
            let value = scalar.value
            if value >= 0x80 && value != 0x037E && value != 0x1FEF {
                return true
            }
        }
        return false
    }

    @inline(__always)
    private static func lowercasedIfNeeded(_ string: String) -> String {
        for scalar in string.unicodeScalars {
            let value = scalar.value
            if value < 0x80 {
                if value >= 0x41 && value <= 0x5A {
                    return string.lowercased()
                }
            } else if !isCaseInvariantNonASCII(value) {
                return string.lowercased()
            }
        }
        return string
    }
}
