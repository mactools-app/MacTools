import Foundation

/// Keep the user's application name intact. Aliases apply only to provider matches.
struct VoiceDiscoverySearch {
    private static let aliases = [
        ["brightness", "brighter", "dimmer", "dim", "亮度", "调亮", "调暗"],
        ["volume", "louder", "quieter", "音量", "声音"],
        ["mute", "unmute", "silence", "静音"],
        ["microphone", "mic", "麦克风"],
        ["battery", "charge", "charging", "电量", "电池"],
        ["temperature", "thermal", "hot", "温度", "发热"],
        ["monitor", "screen", "display", "显示器", "屏幕"],
        ["awake", "wake", "caffeine", "阻止休眠"],
        ["workflow", "workflows", "automation", "工作流", "自动化"]
    ]
    private static let appWords: Set<String> = [
        "open", "launch", "activate", "switch", "to", "the", "app", "apps", "application",
        "applications", "browser", "or", "and", "please", "again", "now", "打开", "启动", "切换到"
    ]

    let terms: [String]
    let appTerms: [String]
    private let groups: [[String]]
    private let phrase: String

    init(_ input: String) {
        let tokens = input.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        terms = tokens
        phrase = tokens.joined(separator: " ")
        appTerms = tokens.filter { !Self.appWords.contains($0) }
        groups = tokens.map { term in
            Self.aliases.first { $0.contains(term) } ?? []
        }
    }

    func score(title: String, details: String) -> Int {
        guard !terms.isEmpty else { return 0 }
        let title = title.lowercased()
        let text = title + " " + details.lowercased()
        if title == phrase { return 1000 }
        var score = 0
        for (term, group) in zip(terms, groups) {
            if title.contains(term) { score += 8 }
            else if text.contains(term) { score += 4 }
            else if group.contains(where: { text.contains($0) }) { score += 2 }
        }
        return score
    }
}
