import AppKit
import Foundation

struct MenuBarIconSymbolCatalog: Sendable {
    static let curatedSymbolNames: [String] = [
        // Favorites, shapes, and app chrome
        "sparkles",
        "star",
        "star.fill",
        "heart",
        "heart.fill",
        "bolt",
        "bolt.fill",
        "flame",
        "flame.fill",
        "crown",
        "crown.fill",
        "wand.and.stars",
        "diamond",
        "diamond.fill",
        "seal",
        "seal.fill",
        "rosette",
        "infinity",
        "circle.grid.2x2",
        "square.grid.2x2",
        "square.grid.2x2.fill",
        "square.grid.3x3",
        "square.stack",
        "switch.2",
        "slider.horizontal.3",
        "menubar.rectangle",
        "macwindow",
        "command",
        "option",
        "globe",
        "house",
        "house.fill",
        "bookmark",
        "bookmark.fill",
        "flag",
        "flag.fill",
        "pin",
        "pin.fill",
        "tag",
        "tag.fill",
        "bell",
        "bell.fill",
        "magnifyingglass",

        // Work, productivity, and developer tools
        "terminal",
        "terminal.fill",
        "chevron.left.forwardslash.chevron.right",
        "curlybraces",
        "hammer",
        "hammer.fill",
        "wrench",
        "wrench.fill",
        "wrench.and.screwdriver",
        "wrench.and.screwdriver.fill",
        "gearshape",
        "gearshape.fill",
        "gearshape.2",
        "folder",
        "folder.fill",
        "doc",
        "doc.text",
        "clipboard",
        "list.bullet",
        "checklist",
        "note.text",
        "calendar",
        "clock",
        "clock.fill",
        "timer",
        "stopwatch",
        "alarm",
        "paperplane",
        "paperplane.fill",
        "envelope",
        "envelope.fill",
        "tray",
        "tray.fill",
        "archivebox",
        "shippingbox",
        "briefcase",
        "briefcase.fill",
        "paperclip",
        "link",
        "pencil",
        "scissors",
        "paintbrush",
        "eyedropper",

        // Hardware, system, and connectivity
        "laptopcomputer",
        "desktopcomputer",
        "display",
        "keyboard",
        "computermouse",
        "cpu",
        "memorychip",
        "internaldrive",
        "externaldrive",
        "server.rack",
        "wifi",
        "network",
        "cloud",
        "cloud.fill",
        "icloud",
        "icloud.fill",
        "bolt.horizontal",
        "antenna.radiowaves.left.and.right",
        "power",
        "powerplug",
        "battery.100",
        "cable.connector",
        "iphone",
        "ipad",
        "applewatch",
        "airpods",
        "headphones",
        "printer",
        "scanner",

        // Media, audio, and learning
        "music.note",
        "music.note.list",
        "play.fill",
        "play.circle",
        "pause.circle",
        "speaker.wave.2",
        "speaker.wave.2.fill",
        "mic",
        "mic.fill",
        "camera",
        "camera.fill",
        "photo",
        "photo.fill",
        "film",
        "tv",
        "gamecontroller",
        "gamecontroller.fill",
        "book",
        "book.fill",
        "books.vertical",
        "graduationcap",
        "puzzlepiece",
        "puzzlepiece.extension",

        // Weather, nature, animals, and lifestyle
        "sun.max",
        "sun.max.fill",
        "moon",
        "moon.fill",
        "moon.stars",
        "moon.stars.fill",
        "cloud.sun",
        "cloud.rain",
        "snowflake",
        "wind",
        "drop",
        "drop.fill",
        "leaf",
        "leaf.fill",
        "tree",
        "pawprint",
        "pawprint.fill",
        "hare",
        "tortoise",
        "bird",
        "fish",
        "ant",
        "ladybug",
        "cat",
        "dog",
        "cup.and.saucer",
        "cup.and.saucer.fill",
        "mug",
        "fork.knife",
        "cart",
        "bag",
        "creditcard",
        "wallet.pass",
        "gift",
        "airplane",
        "car",
        "bicycle",
        "figure.walk",
        "compass.drawing",
        "map",
        "location",
        "location.fill",

        // Security, status, and communication
        "shield",
        "shield.fill",
        "lock",
        "lock.fill",
        "lock.shield",
        "key",
        "key.fill",
        "eye",
        "eye.fill",
        "hand.raised",
        "checkmark.circle",
        "checkmark.seal",
        "exclamationmark.triangle",
        "info.circle",
        "questionmark.circle",
        "bubble.left",
        "bubble.left.and.bubble.right",
        "phone",
        "video",
        "person",
        "person.2",
        "speedometer",
        "gauge.with.needle",
        "target",
        "scope",
        "lightbulb",
        "lightbulb.fill",
        "thermometer.medium",
        "fan",
        "atom",
        "aqi.medium"
    ]

    static let shared = MenuBarIconSymbolCatalog()

    private struct IndexedSymbol: Sendable {
        let name: String
        let lowercasedName: String
        let components: [String]
    }

    private let indexedSymbols: [IndexedSymbol]
    private let symbolAvailability: @Sendable (String) -> Bool

    let availableSymbols: [String]

    init(
        symbolNames: [String] = Self.curatedSymbolNames,
        isSymbolAvailable: @escaping @Sendable (String) -> Bool = Self.systemSymbolIsAvailable
    ) {
        var seen = Set<String>()
        var available: [String] = []
        var indexed: [IndexedSymbol] = []
        available.reserveCapacity(symbolNames.count)
        indexed.reserveCapacity(symbolNames.count)

        for rawName in symbolNames {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty,
                  seen.insert(name).inserted,
                  isSymbolAvailable(name)
            else {
                continue
            }

            let lowercased = name.lowercased()
            available.append(name)
            indexed.append(
                IndexedSymbol(
                    name: name,
                    lowercasedName: lowercased,
                    components: lowercased.split(separator: ".").map(String.init)
                )
            )
        }

        self.indexedSymbols = indexed
        self.availableSymbols = available
        self.symbolAvailability = isSymbolAvailable
    }

    func isAvailable(_ symbolName: String) -> Bool {
        let trimmed = symbolName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == symbolName,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            return false
        }

        return symbolAvailability(trimmed)
    }

    func search(_ query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return availableSymbols
        }

        let normalizedQuery = trimmed.lowercased()
        let tokens = normalizedQuery
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }

        var rankedMatches: [(rank: Int, index: Int, name: String)] = []
        for (index, item) in indexedSymbols.enumerated() {
            guard let rank = Self.matchRank(
                item: item,
                normalizedQuery: normalizedQuery,
                tokens: tokens
            ) else {
                continue
            }
            rankedMatches.append((rank: rank, index: index, name: item.name))
        }

        rankedMatches.sort { lhs, rhs in
            if lhs.rank != rhs.rank {
                return lhs.rank < rhs.rank
            }
            return lhs.index < rhs.index
        }

        var results = rankedMatches.map(\.name)
        if let exactSymbol = resolvedExactSymbolName(for: trimmed),
           !results.contains(exactSymbol) {
            results.insert(exactSymbol, at: 0)
        }
        return results
    }

    static func systemSymbolIsAvailable(_ symbolName: String) -> Bool {
        let trimmed = symbolName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == symbolName,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            return false
        }

        return NSImage(systemSymbolName: trimmed, accessibilityDescription: nil) != nil
    }

    static func accessibilityLabel(for symbolName: String) -> String {
        let readable = symbolName
            .split(separator: ".")
            .joined(separator: " ")
        return readable.isEmpty ? symbolName : readable
    }

    private func resolvedExactSymbolName(for trimmedQuery: String) -> String? {
        guard !trimmedQuery.isEmpty,
              trimmedQuery.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            return nil
        }

        if symbolAvailability(trimmedQuery) {
            return trimmedQuery
        }

        let lowercased = trimmedQuery.lowercased()
        if lowercased != trimmedQuery, symbolAvailability(lowercased) {
            return lowercased
        }

        return nil
    }

    private static func matchRank(
        item: IndexedSymbol,
        normalizedQuery: String,
        tokens: [String]
    ) -> Int? {
        guard !tokens.isEmpty else {
            return nil
        }

        if item.lowercasedName == normalizedQuery {
            return 0
        }

        let allTokensMatch = tokens.allSatisfy { token in
            item.lowercasedName.contains(token)
                || item.components.contains { $0.contains(token) }
        }
        guard allTokensMatch else {
            return nil
        }

        if item.lowercasedName.hasPrefix(normalizedQuery) {
            return 1
        }

        let allTokensMatchComponentPrefix = tokens.allSatisfy { token in
            item.components.contains { $0.hasPrefix(token) }
        }
        if allTokensMatchComponentPrefix {
            return 2
        }

        return 3
    }
}
