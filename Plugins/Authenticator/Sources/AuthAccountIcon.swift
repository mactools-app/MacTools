import AppKit
import ImageIO
import UniformTypeIdentifiers

enum AuthAccountIcon: Codable, Equatable, Sendable {
    case catalog(AuthIconReference)
    case localPNG(Data)

    func validate() throws {
        switch self {
        case .catalog(let value):
            guard value.isValid else { throw AuthFailure.invalid }
        case .localPNG(let data):
            guard AuthLocalIcon.checkedPNGSource(data) != nil else { throw AuthFailure.invalid }
        }
    }
}

struct AuthIconReference: Codable, Equatable, Hashable, Identifiable, Sendable {
    let provider: AuthIconResource
    let key: String
    var id: Self { self }
    var title: String { key.replacingOccurrences(of: "-", with: " ") }
    fileprivate var isValid: Bool {
        !key.isEmpty && key.utf8.count <= 128 && key.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func search(_ label: String, primary: AuthColorIconCatalog?, supplemental: AuthIconCatalog?) -> [Self] {
        let query = searchKey(label)
        var scores: [Self: Int] = [:]

        func score(_ title: String, _ reference: Self) {
            guard reference.isValid else { return }
            let value = searchKey(title)
            let rank: Int
            if query.isEmpty { rank = 3 }
            else if value == query { rank = 0 }
            else if value.hasPrefix(query) { rank = 1 }
            else if value.contains(query) { rank = 2 }
            else { return }
            scores[reference] = min(scores[reference] ?? rank, rank)
        }

        if let primary {
            for key in primary.assets.keys { score(key, .init(provider: .theSVG, key: key)) }
            if !query.isEmpty {
                for (alias, key) in primary.aliases where primary.assets[key] != nil {
                    score(alias, .init(provider: .theSVG, key: key))
                }
                if let key = primary.symbolKey(for: label) { score(label, .init(provider: .theSVG, key: key)) }
            }
        }
        if let supplemental {
            for key in supplemental.icons.keys { score(key, .init(provider: .simpleIcons, key: key)) }
            if !query.isEmpty {
                for (alias, entry) in supplemental.aliases where supplemental.icons[entry.parent] != nil {
                    score(alias, .init(provider: .simpleIcons, key: entry.parent))
                }
                if let key = supplemental.symbolKey(for: label) { score(label, .init(provider: .simpleIcons, key: key)) }
            }
        }

        return Array(scores.keys.sorted { a, b in
            let scoreA = scores[a] ?? 3, scoreB = scores[b] ?? 3
            if scoreA != scoreB { return scoreA < scoreB }
            if scoreA == 0, a.provider != b.provider { return a.provider == .theSVG }
            if a.key != b.key { return a.key < b.key }
            return a.provider == .theSVG && b.provider == .simpleIcons
        }.prefix(120))
    }

    private static func searchKey(_ value: String) -> String {
        AuthGroup.nameKey(value).lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
    }
}

enum AuthLocalIcon {
    static let maximumBytes = 24 * 1024
    private static let edge = 64
    static let fileTypes: [UTType] = [.png, .jpeg, .webP]

    static func png(from data: Data) throws -> Data {
        guard !data.isEmpty, data.count <= AuthTransfer.limit,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let sourceType = CGImageSourceGetType(source) as String?,
              fileTypes.contains(where: { $0.identifier == sourceType }),
              let (width, height) = dimensions(source),
              width <= 8192, height <= 8192, width * height <= 24_000_000,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge
              ] as CFDictionary) else { throw AuthFailure.invalid }
        let bytes = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)
        else { throw AuthFailure.invalid }
        CGImageDestinationAddImage(output, thumbnail, nil)
        guard CGImageDestinationFinalize(output),
              checkedPNGSource(bytes as Data) != nil else { throw AuthFailure.invalid }
        return bytes as Data
    }

    static let pngSignature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]

    static func singlePNG(
        _ data: Data,
        maximumBytes: Int? = nil,
        acceptingSize: (Int, Int) -> Bool
    ) -> (source: CGImageSource, width: Int, height: Int)? {
        if let maximumBytes, data.count > maximumBytes { return nil }
        guard data.starts(with: pngSignature),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let (width, height) = dimensions(source),
              acceptingSize(width, height)
        else { return nil }
        return (source, width, height)
    }

    static func checkedPNGSource(_ data: Data) -> CGImageSource? {
        singlePNG(data, maximumBytes: maximumBytes) { $0 <= edge && $1 <= edge }?.source
    }

    @MainActor static func image(_ data: Data) -> AuthBrandIcon? {
        guard let source = checkedPNGSource(data), let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return .init(image: NSImage(cgImage: cg, size: .init(width: cg.width, height: cg.height)))
    }

    private static func dimensions(_ source: CGImageSource) -> (Int, Int)? {
        guard CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }
}
