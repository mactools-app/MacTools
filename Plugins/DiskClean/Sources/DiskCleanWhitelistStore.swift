import Darwin
import Foundation

struct DiskCleanWhitelistRule: Identifiable, Hashable, Sendable {
    enum Source: Hashable, Sendable {
        case defaultRule
        case custom
    }

    let rawPattern: String
    let expandedPattern: String
    let source: Source

    var id: String { expandedPattern }
}

enum DiskCleanWhitelistValidationError: Error, Equatable, Sendable {
    case empty
    case relativePath
    case traversal
    case controlCharacters
    case protectedSystemRoot
}

struct DiskCleanWhitelistStore: Sendable {
    static let finderMetadataSentinel = "FINDER_METADATA"

    static let defaultRulePatterns: [String] = [
        "$HOME/Library/Caches/ms-playwright*",
        "$HOME/.cache/huggingface*",
        "$HOME/.m2/repository/*",
        "$HOME/.gradle/caches/*",
        "$HOME/.gradle/daemon/*",
        "$HOME/.ollama/models/*",
        "$HOME/Library/Caches/com.nssurge.surge-mac/*",
        "$HOME/Library/Application Support/com.nssurge.surge-mac/*",
        "$HOME/Library/Caches/org.R-project.R/R/renv/*",
        "$HOME/Library/Caches/pypoetry/virtualenvs*",
        "$HOME/Library/Caches/JetBrains*",
        "$HOME/Library/Caches/com.jetbrains.toolbox*",
        "$HOME/Library/Caches/tealdeer/tldr-pages",
        "$HOME/Library/Application Support/JetBrains*",
        "$HOME/Library/Caches/com.apple.finder",
        "$HOME/Library/Mobile Documents*",
        "$HOME/Library/Caches/com.apple.FontRegistry*",
        "$HOME/Library/Caches/com.apple.spotlight*",
        "$HOME/Library/Caches/com.apple.Spotlight*",
        "$HOME/Library/Caches/CloudKit*",
        finderMetadataSentinel
    ]

    private struct CompiledRule: Sendable {
        enum Kind: Sendable {
            case finderMetadata
            case path(pattern: String, patternPrefix: String, hasGlob: Bool, needsFnmatch: Bool)
        }

        let rule: DiskCleanWhitelistRule
        let kind: Kind
    }

    private static let globCharacters = CharacterSet(charactersIn: "*?[")

    let homeDirectory: String

    private let cachedExpandedRules: [DiskCleanWhitelistRule]
    private let compiledRules: [CompiledRule]

    init(
        homeDirectory: String = NSHomeDirectory(),
        includeDefaults: Bool = true,
        customRules: [String] = []
    ) {
        let normalizedHome = Self.normalizeSlashes(homeDirectory)
        self.homeDirectory = normalizedHome

        let defaultRules = includeDefaults ? Self.defaultRulePatterns : []
        var seenPatterns = Set<String>()
        var expanded: [DiskCleanWhitelistRule] = []
        expanded.reserveCapacity(defaultRules.count + customRules.count)

        for rawPattern in defaultRules {
            guard let rule = try? Self.makeRule(
                rawPattern,
                homeDirectory: normalizedHome,
                source: .defaultRule,
                validate: true
            ) else {
                continue
            }
            Self.append(rule, to: &expanded, seenPatterns: &seenPatterns)
        }

        for rawPattern in customRules {
            guard let rule = try? Self.makeRule(
                rawPattern,
                homeDirectory: normalizedHome,
                source: .custom,
                validate: true
            ) else {
                continue
            }
            Self.append(rule, to: &expanded, seenPatterns: &seenPatterns)
        }

        self.cachedExpandedRules = expanded
        self.compiledRules = expanded.map { rule in
            let pattern = Self.normalizeSlashes(Self.stripTrailingSlash(rule.expandedPattern))
            if pattern == Self.finderMetadataSentinel {
                return CompiledRule(rule: rule, kind: .finderMetadata)
            }
            let hasGlob = Self.containsGlob(pattern)
            let needsFnmatch = hasGlob || pattern.utf8.contains(UInt8(ascii: "\\"))
            return CompiledRule(
                rule: rule,
                kind: .path(
                    pattern: pattern,
                    patternPrefix: pattern + "/",
                    hasGlob: hasGlob,
                    needsFnmatch: needsFnmatch
                )
            )
        }
    }

    func expandedRules() -> [DiskCleanWhitelistRule] {
        cachedExpandedRules
    }

    func validateCustomRule(_ rawPattern: String) throws -> DiskCleanWhitelistRule {
        try Self.makeRule(
            rawPattern,
            homeDirectory: homeDirectory,
            source: .custom,
            validate: true
        )
    }

    func matchingRule(for path: String) -> DiskCleanWhitelistRule? {
        let normalizedPath = Self.normalizeSlashes(
            Self.stripTrailingSlash(Self.expandHome(in: path, homeDirectory: homeDirectory))
        )
        guard !normalizedPath.isEmpty else { return nil }

        let pathPrefix = normalizedPath + "/"
        let pathHasEmbeddedNul = normalizedPath.utf8.contains(0)

        for compiled in compiledRules {
            switch compiled.kind {
            case .finderMetadata:
                if Self.isFinderMetadataPath(normalizedPath) {
                    return compiled.rule
                }

            case let .path(pattern, patternPrefix, hasGlob, needsFnmatch):
                if normalizedPath == pattern {
                    return compiled.rule
                }
                if (needsFnmatch || pathHasEmbeddedNul) && Self.fnmatch(pattern: pattern, path: normalizedPath) {
                    return compiled.rule
                }
                if pattern.hasPrefix(pathPrefix) {
                    return compiled.rule
                }
                if !hasGlob && normalizedPath.hasPrefix(patternPrefix) {
                    return compiled.rule
                }
            }
        }

        return nil
    }

    func isWhitelisted(_ path: String) -> Bool {
        matchingRule(for: path) != nil
    }

    private static func makeRule(
        _ rawPattern: String,
        homeDirectory: String,
        source: DiskCleanWhitelistRule.Source,
        validate: Bool
    ) throws -> DiskCleanWhitelistRule {
        let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DiskCleanWhitelistValidationError.empty
        }

        guard !Self.containsControlCharacter(trimmed) else {
            throw DiskCleanWhitelistValidationError.controlCharacters
        }

        if trimmed == Self.finderMetadataSentinel {
            return DiskCleanWhitelistRule(
                rawPattern: trimmed,
                expandedPattern: trimmed,
                source: source
            )
        }

        let expanded = Self.normalizeSlashes(
            Self.stripTrailingSlash(Self.expandHome(in: trimmed, homeDirectory: homeDirectory))
        )

        guard expanded.hasPrefix("/") else {
            throw DiskCleanWhitelistValidationError.relativePath
        }

        guard !Self.containsTraversalComponent(expanded) else {
            throw DiskCleanWhitelistValidationError.traversal
        }

        if validate, Self.isProtectedSystemRoot(expanded) {
            throw DiskCleanWhitelistValidationError.protectedSystemRoot
        }

        return DiskCleanWhitelistRule(
            rawPattern: trimmed,
            expandedPattern: expanded,
            source: source
        )
    }

    private static func expandHome(in pattern: String, homeDirectory: String) -> String {
        if pattern == "~" || pattern == "$HOME" || pattern == "${HOME}" {
            return homeDirectory
        }
        if pattern.hasPrefix("~/") {
            return homeDirectory + String(pattern.dropFirst())
        }
        if pattern.hasPrefix("$HOME/") {
            return homeDirectory + String(pattern.dropFirst("$HOME".count))
        }
        if pattern.hasPrefix("${HOME}/") {
            return homeDirectory + String(pattern.dropFirst("${HOME}".count))
        }
        return pattern
    }

    private static func append(
        _ rule: DiskCleanWhitelistRule,
        to rules: inout [DiskCleanWhitelistRule],
        seenPatterns: inout Set<String>
    ) {
        guard seenPatterns.insert(rule.expandedPattern).inserted else {
            return
        }
        rules.append(rule)
    }

    private static func isFinderMetadataPath(_ normalizedPath: String) -> Bool {
        if !normalizedPath.hasSuffix("/.")
            && !normalizedPath.hasSuffix("/..")
            && !normalizedPath.contains("/./")
            && !normalizedPath.contains("/../") {
            let trimmed = normalizedPath.hasSuffix("/")
                ? normalizedPath.dropLast()
                : normalizedPath[...]
            return trimmed == ".DS_Store" || trimmed.hasSuffix("/.DS_Store")
        }
        return URL(fileURLWithPath: normalizedPath).lastPathComponent == ".DS_Store"
    }

    private static func normalizeSlashes(_ path: String) -> String {
        guard path.contains("//") else { return path }
        var normalized = path
        while normalized.contains("//") {
            normalized = normalized.replacingOccurrences(of: "//", with: "/")
        }
        return normalized
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        guard path.count > 1 else { return path }
        return String(path.dropLast(path.hasSuffix("/") ? 1 : 0))
    }

    private static func containsControlCharacter(_ pattern: String) -> Bool {
        pattern.unicodeScalars.contains { scalar in
            scalar.value < 32 || scalar.value == 127
        }
    }

    private static func containsTraversalComponent(_ pattern: String) -> Bool {
        pattern.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    private static func containsGlob(_ pattern: String) -> Bool {
        pattern.rangeOfCharacter(from: globCharacters) != nil
    }

    private static func fnmatch(pattern: String, path: String) -> Bool {
        pattern.withCString { patternPointer in
            path.withCString { pathPointer in
                Darwin.fnmatch(patternPointer, pathPointer, 0) == 0
            }
        }
    }

    private static func isProtectedSystemRoot(_ pattern: String) -> Bool {
        let path = stripTrailingGlob(from: stripTrailingSlash(pattern))
        if path == "/" {
            return true
        }

        let protectedRoots = [
            "/System",
            "/bin",
            "/sbin",
            "/usr",
            "/etc",
            "/private",
            "/var",
            "/Library"
        ]

        return protectedRoots.contains { root in
            path == root || path.hasPrefix(root + "/")
        }
    }

    private static func stripTrailingGlob(from pattern: String) -> String {
        guard let globRange = pattern.rangeOfCharacter(from: globCharacters) else {
            return pattern
        }
        return stripTrailingSlash(String(pattern[..<globRange.lowerBound]))
    }
}
