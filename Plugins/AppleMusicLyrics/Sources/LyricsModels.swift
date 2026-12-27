import Foundation

enum PlayerState: String, Equatable, Sendable {
    case playing
    case paused
    case stopped
    case unknown

    init(appleScriptValue: String) {
        switch appleScriptValue.lowercased() {
        case "playing": self = .playing
        case "paused": self = .paused
        case "stopped": self = .stopped
        default: self = .unknown
        }
    }
}

struct TrackInfo: Equatable, Sendable {
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let position: TimeInterval
    let state: PlayerState

    var identityKey: String {
        "\(artist.lowercased())|\(title.lowercased())|\(Int(duration.rounded()))"
    }

    var displayName: String {
        if artist.isEmpty {
            return title
        }
        return "\(title) — \(artist)"
    }
}

/// One singable unit (character for CJK, word/syllable chunk for Latin).
struct LyricWord: Equatable, Sendable {
    let text: String
    /// Absolute start time in seconds.
    let start: TimeInterval
    /// Absolute end time in seconds.
    let end: TimeInterval
}

struct LyricLine: Equatable, Sendable, Identifiable {
    let time: TimeInterval
    /// Absolute end time in seconds, when the source provides it.
    let end: TimeInterval?
    let text: String
    /// Per-unit timings for karaoke highlighting.
    let words: [LyricWord]
    /// Optional localized meaning aligned to this line.
    let translation: String?
    let hasMonotonicNonOverlappingWords: Bool

    var id: String { "\(time)-\(text.hashValue)" }

    init(
        time: TimeInterval,
        end: TimeInterval? = nil,
        text: String,
        words: [LyricWord] = [],
        translation: String? = nil
    ) {
        self.time = time
        self.end = end
        self.text = text
        self.words = words
        self.translation = translation
        self.hasMonotonicNonOverlappingWords = Self.areWordsMonotonicNonOverlapping(words)
    }

    var endTime: TimeInterval {
        words.last?.end ?? end ?? time
    }

    func firstUnsungWordIndex(at position: TimeInterval) -> Int {
        guard !words.isEmpty else { return 0 }
        guard hasMonotonicNonOverlappingWords, !position.isNaN else {
            return words.firstIndex { position < $0.end } ?? words.count
        }
        if position < words[0].end { return 0 }
        if position >= words[words.count - 1].end { return words.count }

        var lo = 0
        var hi = words.count
        while lo < hi {
            let mid = lo + ((hi - lo) >> 1)
            if position < words[mid].end {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        return lo
    }

    private static func areWordsMonotonicNonOverlapping(_ words: [LyricWord]) -> Bool {
        var previousEnd = -Double.infinity
        for word in words {
            guard !word.start.isNaN, !word.end.isNaN,
                  word.start <= word.end,
                  previousEnd <= word.start else {
                return false
            }
            previousEnd = word.end
        }
        return true
    }
}

enum WordTimingQuality: String, Equatable, Sendable {
    /// No per-word data.
    case none
    /// Exact timings from Apple Music word-timed TTML.
    case exact
}

struct LyricsDocument: Equatable, Sendable {
    let lines: [LyricLine]
    let source: String
    let isSynced: Bool
    let wordTiming: WordTimingQuality

    init(
        lines: [LyricLine],
        source: String,
        isSynced: Bool,
        wordTiming: WordTimingQuality
    ) {
        self.lines = lines
        self.source = source
        self.isSynced = isSynced
        self.wordTiming = wordTiming
    }

    static let empty = LyricsDocument(
        lines: [],
        source: "none",
        isSynced: false,
        wordTiming: .none
    )

    func lineIndex(at position: TimeInterval) -> Int? {
        lineIndex(at: position, hint: nil)
    }

    func lineIndex(at position: TimeInterval, hint: Int?) -> Int? {
        guard !lines.isEmpty, !position.isNaN else { return nil }

        if let hint, hint >= 0, hint < lines.count, lines[hint].time <= position {
            if hint + 1 == lines.count || position < lines[hint + 1].time {
                return hint
            }
            let next = hint + 1
            if next + 1 == lines.count || position < lines[next + 1].time {
                return next
            }
        }

        if position < lines[0].time { return nil }
        if position >= lines[lines.count - 1].time { return lines.count - 1 }

        var lo = 0
        var hi = lines.count - 1
        while lo < hi {
            let mid = lo + ((hi - lo + 1) >> 1)
            if lines[mid].time <= position {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    func line(at position: TimeInterval) -> LyricLine? {
        guard let index = lineIndex(at: position) else { return nil }
        return lines[index]
    }

    static func nearestLineIndex(in lines: [LyricLine], to target: TimeInterval) -> Int? {
        guard !lines.isEmpty else { return nil }
        guard !target.isNaN else { return 0 }

        var lo = 0
        var hi = lines.count
        while lo < hi {
            let mid = lo + ((hi - lo) >> 1)
            if lines[mid].time < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        if lo == 0 {
            return 0
        }

        let leftTime = lines[lo - 1].time
        let leftIndex: Int
        if lo == 1 || lines[lo - 2].time < leftTime {
            leftIndex = lo - 1
        } else {
            var firstLo = 0
            var firstHi = lo - 1
            while firstLo < firstHi {
                let mid = firstLo + ((firstHi - firstLo) >> 1)
                if lines[mid].time < leftTime {
                    firstLo = mid + 1
                } else {
                    firstHi = mid
                }
            }
            leftIndex = firstLo
        }

        if lo == lines.count {
            return leftIndex
        }

        let leftDistance = abs(lines[leftIndex].time - target)
        let rightDistance = abs(lines[lo].time - target)
        return leftDistance <= rightDistance ? leftIndex : lo
    }
}
