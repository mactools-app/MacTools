import AppKit
import CryptoKit
import Foundation

// Build a local-development PNG catalog from the independently verified public
// Iconify package. The optional pack replaces the runtime color catalog download.
private let rightsDigest = "7055934c9a8e14731c76fc58c5f591f59290f1a460df7cd76948bd028c816fb5"
private let licenseDigest = "7a679e60d78db32455aea3b4613d2d3f3bec929edf8cbb608ccc40b37c663aed"
private let rightsCommit = "254a12699a4389a66312affc9c067f16cf9b9b90"

private struct BrandRights: Decodable {
    let slug: String
    let title: String
    let aliases: [String]?
    let variants: [String: String]
    let license: String
    let url: String?
    let guidelines: String?
    let collection: String?
}

private struct Raster {
    let asset: Pack.Asset
    let hasDistinctColor: Bool
    let compact: Bool
}

private struct Pack: Encodable {
    struct Asset: Encodable {
        let png: Data
        let contrastBackdrop: String?
    }
    let packageVersion = AuthColorSVG.version
    let assets: [String: Asset]
    let aliases: [String: String]
}

private func labelKey(_ name: String) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
}

private func pinned(_ arg: String, digest: String) throws -> Data {
    let result = try Data(contentsOf: URL(fileURLWithPath: arg))
    guard SHA256.hash(data: result).map({ String(format: "%02x", $0) }).joined() == digest else {
        throw CocoaError(.fileReadCorruptFile)
    }
    return result
}

private func renderValidatedIcons(_ source: AuthColorSVG, script: String, module: String) throws -> [String: Data] {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("mactools-icon-render-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appendingPathComponent("validated.json")
    let output = folder.appendingPathComponent("rendered.json")
    let validated = source.icons.compactMapValues { source.validatedSVG(for: $0) }
    try JSONEncoder().encode(validated).write(to: input)
    let renderer = Process()
    renderer.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    renderer.arguments = ["node", script, input.path, output.path, module]
    try renderer.run()
    renderer.waitUntilExit()
    guard renderer.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    return try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: output))
}

@main enum BuildColorIconPack {
    @MainActor static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 8 else {
            fatalError("Usage: build-color-pack icons.json rights.json LICENSE color-brand-icons.plist color-brand-notices.txt render.cjs renderer-module")
        }
        let source = try JSONDecoder().decode(AuthColorSVG.self, from: pinned(args[1], digest: AuthColorSVG.digest))
        let rights = try JSONDecoder().decode([BrandRights].self, from: pinned(args[2], digest: rightsDigest))
        let upstreamLicense = try String(decoding: pinned(args[3], digest: licenseDigest), as: UTF8.self)
        guard source.prefix == "thesvg-color" else { fatalError("Expected theSVG Color catalog.") }

        let primaryPNGs = try renderValidatedIcons(source, script: args[6], module: args[7])
        let canonicalSlugs = Set(rights.map(\.slug))
        let variantNames = [("icon", 5), ("color", 4), ("light", 2), ("dark", 1), ("refresh", 0)]
        var artwork: [String: Raster] = [:]
        var titles: [String: BrandRights] = [:]
        var ambiguous = Set<String>()
        var aliases: [String: String] = [:]
        var canonical: [String: String] = [:]
        var ownership: [String: BrandRights] = [:]
        var skipped: [String] = []

        // Every drawing still supplied in the pinned public file is a candidate.
        // Iconify's hidden metadata is carried into the notice, not used as a brand filter.
        for key in source.icons.keys.sorted() {
            let rendered = autoreleasepool {
                primaryPNGs[key].flatMap { data -> Raster? in
                    guard let raster = AuthColorRaster.render(data),
                          let png = raster.bitmap.representation(using: .png, properties: [:]),
                          png.count <= 32 * 1024 else { return nil }
                    return Raster(asset: .init(png: png, contrastBackdrop: raster.backdrop?.rawValue),
                                  hasDistinctColor: raster.hasDistinctColor, compact: raster.compact)
                }
            }
            if let rendered { artwork[key] = rendered } else { skipped.append(key) }
        }

        for right in rights {
            let slug = right.slug
            ownership[slug] = right
            let keys = variantNames.compactMap { variant, rank -> (String, Int)? in
                guard right.variants[variant] != nil, !canonicalSlugs.contains(slug + "-" + variant) else { return nil }
                let key = slug + "-" + variant
                ownership[key] = right
                return (key, rank)
            }
            let choices = ([(slug, 6)] + keys).compactMap { key, rank in artwork[key].map { (key, rank, $0) } }
            let chosen = choices.max { lhs, rhs in
                (lhs.2.hasDistinctColor ? 1 : 0, lhs.2.compact ? 1 : 0, lhs.1)
                    < (rhs.2.hasDistinctColor ? 1 : 0, rhs.2.compact ? 1 : 0, rhs.1)
            }?.0
            if let chosen { canonical[slug] = chosen }
            for title in [right.title] + (right.aliases ?? []) {
                let key = labelKey(title)
                guard !key.isEmpty, !canonicalSlugs.contains(key), artwork[key] == nil, source.aliases[key] == nil else {
                    continue
                }
                if let previous = titles[key], previous.slug != slug { ambiguous.insert(key) }
                titles[key] = right
            }
        }

        for (key, alias) in source.aliases where artwork[key] == nil {
            if artwork[alias.parent] != nil { aliases[key] = alias.parent }
        }
        for (key, right) in titles where !ambiguous.contains(key) {
            if let target = canonical[right.slug] ?? aliases[right.slug] { aliases[key] = target }
        }
        for (key, target) in canonical where key != target {
            aliases[key] = target
        }

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(Pack(assets: artwork.mapValues(\.asset), aliases: aliases))
        try data.write(to: URL(fileURLWithPath: args[4]), options: .atomic)
        let header = """
        theSVG Color artwork (Iconify distribution @iconify-json/thesvg-color \(AuthColorSVG.version))
        https://www.npmjs.com/package/@iconify-json/thesvg-color/v/\(AuthColorSVG.version)
        Rights registry: https://github.com/glincker/thesvg/blob/\(rightsCommit)/src/data/icons.json
        https://github.com/glincker/thesvg/blob/\(rightsCommit)/LEGAL.md

        This raster snapshot is for the private MacTools Dev build. It is not cleared for public redistribution.
        All marks remain the property of their respective owners. No endorsement is implied.
        No artwork was recolored. Included PNGs are reduced-size renders of the listed vector versions.
        Source license labels are reproduced below; an unknown label is not a grant of additional rights.

        CC0 1.0: https://creativecommons.org/publicdomain/zero/1.0/legalcode

        """
        let legend = "\nIncluded assets (tab-separated): Iconify key, registry slug, upstream license, visibility flag, title, brand URL, guidelines.\n"
        let notices = artwork.keys.sorted().map { key in
            let owner = ownership[key]
            return [key, owner?.slug ?? "", owner?.license ?? "not listed",
                    source.icons[key]?.hidden == true ? "hidden" : "visible",
                    owner?.title ?? "", owner?.url ?? "", owner?.guidelines ?? ""].joined(separator: "\t")
        }
        let text = header + upstreamLicense + legend + notices.joined(separator: "\n") + "\n"
        try text.write(to: URL(fileURLWithPath: args[5]), atomically: true, encoding: .utf8)
        print("Rendered \(artwork.count)/\(source.icons.count) drawings, \(aliases.count) exact aliases, \(data.count) bytes.")
        if !skipped.isEmpty { print("Unavailable in the safe rasterizer: \(skipped.joined(separator: ", "))") }
    }
}
