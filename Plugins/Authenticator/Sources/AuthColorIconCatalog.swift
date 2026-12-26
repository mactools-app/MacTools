import AppKit
import ImageIO

final class AuthBrandIcon {
    typealias Backdrop = AuthColorRaster.Backdrop

    let image: NSImage
    let backdrop: Backdrop?

    init(image: NSImage, backdrop: Backdrop? = nil) {
        self.image = image
        self.backdrop = backdrop
    }
}

struct AuthColorIconCatalog: Decodable, Sendable {
    enum Asset: Decodable, Sendable {
        case png(Data, AuthBrandIcon.Backdrop?)
        case svg(Data)

        // Only the optional offline Debug pack contains PNGs.
        init(from decoder: Decoder) throws {
            struct Entry: Decodable {
                let png: Data
                let contrastBackdrop: AuthBrandIcon.Backdrop?
            }
            let entry = try Entry(from: decoder)
            self = .png(entry.png, entry.contrastBackdrop)
        }

        @MainActor func image() -> AuthBrandIcon? {
            switch self {
            case .png(let png, let backdrop):
                guard let match = AuthLocalIcon.singlePNG(png, maximumBytes: 32 * 1024, acceptingSize: { $0 == 64 && $1 == 64 }),
                      let rendered = CGImageSourceCreateImageAtIndex(match.source, 0, nil)
                else { return nil }
                return AuthBrandIcon(image: NSImage(cgImage: rendered, size: .init(width: 32, height: 32)), backdrop: backdrop)
            case .svg(let data):
                guard let raster = AuthColorRaster.render(data), let image = raster.bitmap.cgImage else { return nil }
                return AuthBrandIcon(image: NSImage(cgImage: image, size: .init(width: 32, height: 32)), backdrop: raster.backdrop)
            }
        }
    }

    static let resourceName = "color-brand-icons"
    let packageVersion: String
    let assets: [String: Asset]
    let aliases: [String: String]

    private static let exactLabels = [
        "amazon web services": "aws", "amazon aws": "aws", "chatgpt": "openai",
        "chat gpt": "openai", "open ai": "openai", "openai account": "openai",
        "google account": "google", "google accounts": "google", "google.com": "google",
        "microsoft account": "microsoft", "microsoft.com": "microsoft",
        "github enterprise": "github", "github.com": "github", "b站": "bilibili",
        "哔哩哔哩": "bilibili", "微信": "wechat", "weixin": "wechat",
        "steam guard": "steam", "twitter": "x", "x.com": "x",
        "apple id": "apple", "apple account": "apple", "protonmail": "proton-mail"
    ]

    static func loadBundled(_ url: URL) -> Self? {
        let maximum = 18 * 1024 * 1024
        guard url.isFileURL,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: maximum + 1), data.count <= maximum,
              let result = try? PropertyListDecoder().decode(Self.self, from: data),
              result.packageVersion == AuthColorSVG.version, !result.assets.isEmpty, result.assets.count <= 5_500
        else { return nil }
        return result
    }

    static func downloaded(_ bytes: Data) throws -> Self {
        let source = try JSONDecoder().decode(AuthColorSVG.self, from: bytes)
        guard source.prefix == "thesvg-color", source.width == 24, source.height == 24,
              (1...5_500).contains(source.icons.count), source.aliases.count <= 5_500
        else { throw URLError(.cannotParseResponse) }

        var assets: [String: Asset] = [:]
        for (key, drawing) in source.icons {
            try Task.checkCancellation()
            if let data = autoreleasepool(invoking: { source.validatedSVG(for: drawing) }) {
                assets[key] = .svg(data)
            }
        }
        guard !assets.isEmpty else { throw URLError(.cannotParseResponse) }
        var aliases = source.aliases.mapValues(\.parent).filter { assets[$0.value] != nil }
        // Some brands have only named variants (e.g. github-light and github-dark).
        for suffix in ["-icon", "-color", "-light", "-dark"] {
            for key in assets.keys where key.hasSuffix(suffix) {
                let slug = String(key.dropLast(suffix.count))
                if assets[slug] == nil, aliases[slug] == nil { aliases[slug] = key }
            }
        }
        return Self(packageVersion: AuthColorSVG.version, assets: assets, aliases: aliases)
    }

    func symbolKey(for issuer: String) -> String? {
        let name = AuthGroup.nameKey(issuer).lowercased()
        guard !name.isEmpty, name.utf8.count <= 128 else { return nil }
        if let declared = assetKey(for: name) { return declared }
        if let known = Self.exactLabels[name], let resolved = assetKey(for: known) { return resolved }
        // Match a whole known slug, not text before a dot, a URL, or part of a private hostname.
        guard name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0)
            || $0 == 32 || $0 == 45 || $0 == 95 }) else { return nil }
        let parts = name.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" })
        let slug = parts.joined(separator: "-")
        return assetKey(for: slug) ?? assetKey(for: parts.joined())
    }

    private func assetKey(for slug: String) -> String? {
        let publishedKey = aliases[slug] ?? slug
        return assets[publishedKey] == nil ? nil : publishedKey
    }
}
