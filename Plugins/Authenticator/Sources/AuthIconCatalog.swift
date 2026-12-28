import AppKit
import Combine
import CryptoKit
import Foundation

struct AuthIconCatalog: Decodable, Sendable {
    struct Symbol: Decodable, Sendable {
        let body: String
    }

    struct Alias: Decodable, Sendable {
        let parent: String
    }

    let prefix: String
    let width: Int
    let height: Int
    let icons: [String: Symbol]
    let aliases: [String: Alias]

    private static let issuerAliases = [
        "github enterprise": "github", "google workspace": "google", "google account": "google",
        "google accounts": "google", "google.com": "google",
        "microsoft account": "microsoft", "microsoft.com": "microsoft",
        "openai account": "openai", "chatgpt": "openai", "chat gpt": "openai", "apple id": "apple", "apple account": "apple", "icloud": "icloud",
        "battle.net": "battledotnet", "battle net": "battledotnet", "proton mail": "protonmail",
        "proton.me": "proton", "x.com": "x", "twitter": "x", "steam guard": "steam",
        "telegram messenger": "telegram", "weixin": "wechat", "微信": "wechat",
        "哔哩哔哩": "bilibili", "腾讯 qq": "qq"
    ]

    func symbolKey(for issuer: String) -> String? {
        let name = AuthGroup.nameKey(issuer).lowercased()
        guard !name.isEmpty, name.utf8.count <= 128 else { return nil }
        let key: String
        if let alias = Self.issuerAliases[name] {
            key = alias
        } else {
            // Use whole service labels only: never infer a brand from a login, path, or private hostname.
            guard name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0)
                || $0 == 32 || $0 == 45 || $0 == 95 }) else { return nil }
            key = String(name.filter { $0 != " " && $0 != "-" && $0 != "_" })
        }
        let result = aliases[key]?.parent ?? key
        return icons[result] == nil ? nil : result
    }

    func sanitizedSVG(for key: String) -> Data? {
        guard let icon = icons[key],
              prefix == "simple-icons", width == 24, height == 24 else { return nil }
        let prefix = #"<path fill="currentColor" d=""#
        let suffix = #""/>"#
        let body = icon.body
        guard body.utf8.count <= 64 * 1024, body.hasPrefix(prefix), body.hasSuffix(suffix) else { return nil }
        let path = body.dropFirst(prefix.count).dropLast(suffix.count)
        guard let initial = path.first, initial == "M" || initial == "m",
              path.utf8.allSatisfy(Self.pathCharacters.contains) else { return nil }

        // Rebuild a single fixed-size vector from validated path data. Remote XML, hrefs, attributes,
        // libraries and executable content never enter the system image decoder.
        let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><path fill="#000000" d="\##(path)"/></svg>"##
        return Data(svg.utf8)
    }

    private static let pathCharacters = Set("MmZzLlHhVvCcSsQqTtAaEe0123456789.,+- \t\r\n".utf8)
}

enum AuthIconResource: String, Codable, CaseIterable, Sendable {
    case theSVG
    case simpleIcons

    var title: String {
        switch self {
        case .theSVG: "theSVG Color"
        case .simpleIcons: "Simple Icons"
        }
    }

    var url: URL {
        switch self {
        case .theSVG: URL(string: "https://cdn.jsdelivr.net/npm/@iconify-json/thesvg-color@\(AuthColorSVG.version)/icons.json")!
        case .simpleIcons: URL(string: "https://cdn.jsdelivr.net/npm/@iconify-json/simple-icons@1.2.107/icons.json")!
        }
    }

    // Both files were checked against package/icons.json in their versioned npm tarballs.
    var digest: String {
        switch self {
        case .theSVG: AuthColorSVG.digest
        case .simpleIcons: "529bed9e0c92a79f4b51a2939a960a2e6dd316cae2e0c22fa7db970e804620c6"
        }
    }

    var maximumBytes: Int { (self == .theSVG ? 12 : 6) * 1024 * 1024 }
    var cacheName: String { self == .theSVG ? "thesvg-color.json" : "simple-icons.json" }

    var request: URLRequest {
        var result = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        result.httpMethod = "GET"
        result.httpShouldHandleCookies = false
        result.setValue("application/json", forHTTPHeaderField: "Accept")
        result.setValue("MacTools-IconCatalog", forHTTPHeaderField: "User-Agent")
        return result
    }

    static var sessionConfiguration: URLSessionConfiguration {
        let result = URLSessionConfiguration.ephemeral
        result.httpShouldSetCookies = false
        result.httpCookieStorage = nil
        result.urlCredentialStorage = nil
        result.urlCache = nil
        result.waitsForConnectivity = false
        result.timeoutIntervalForResource = 25
        result.allowsConstrainedNetworkAccess = false
        return result
    }

    func accepts(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200 && http.url == url && http.mimeType == "application/json"
            && http.expectedContentLength <= Int64(maximumBytes)
    }

    static func fetch(_ request: URLRequest) async throws -> Data {
        guard let resource = allCases.first(where: { $0.request == request }) else { throw URLError(.unsupportedURL) }
        let session = URLSession(configuration: sessionConfiguration, delegate: FixedOrigin(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        guard resource.accepts(response) else { throw URLError(.badServerResponse) }
        var bytes = Data()
        if response.expectedContentLength > 0 { bytes.reserveCapacity(Int(response.expectedContentLength)) }
        let limit = resource.maximumBytes
        for try await byte in stream {
            guard bytes.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            bytes.append(byte)
        }
        return bytes
    }

    private final class FixedOrigin: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            completionHandler(Self.disposition(for: challenge), nil)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            completionHandler(Self.disposition(for: challenge), nil)
        }

        private static func disposition(for challenge: URLAuthenticationChallenge) -> URLSession.AuthChallengeDisposition {
            challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                ? .performDefaultHandling : .cancelAuthenticationChallenge
        }
    }
}

actor AuthIconLoader {
    private let cacheDirectory: URL?
    private let expectedDigests: [AuthIconResource: String]
    private let download: @Sendable (URLRequest) async throws -> Data

    init(cacheDirectory: URL?, expectedDigests: [AuthIconResource: String] = [:],
         download: @escaping @Sendable (URLRequest) async throws -> Data = AuthIconResource.fetch) {
        self.cacheDirectory = cacheDirectory
        self.expectedDigests = expectedDigests
        self.download = download
    }

    func load() async throws -> AuthIconCatalog {
        try await load(.simpleIcons) { bytes in
            let result = try JSONDecoder().decode(AuthIconCatalog.self, from: bytes)
            guard result.prefix == "simple-icons", result.width == 24, result.height == 24,
                  (1...5_000).contains(result.icons.count) else { throw URLError(.cannotParseResponse) }
            return result
        }
    }

    func loadColor(bundled: URL? = nil) async throws -> AuthColorIconCatalog {
        if let bundled, let pack = AuthColorIconCatalog.loadBundled(bundled) { return pack }
        return try await load(.theSVG, decode: AuthColorIconCatalog.downloaded)
    }

    private func load<Catalog>(_ resource: AuthIconResource, decode: (Data) throws -> Catalog) async throws -> Catalog {
        let expected = expectedDigests[resource] ?? resource.digest
        func validated(_ bytes: Data) throws -> Catalog {
            guard !bytes.isEmpty, bytes.count <= resource.maximumBytes,
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == expected
            else { throw URLError(.cannotDecodeRawData) }
            return try decode(bytes)
        }

        try Task.checkCancellation()
        let cachedFile = cacheDirectory?.appendingPathComponent(resource.cacheName)
        if let cachedFile, let handle = try? FileHandle(forReadingFrom: cachedFile) {
            defer { try? handle.close() }
            if let bytes = try? handle.read(upToCount: resource.maximumBytes + 1),
               let cached = try? validated(bytes) { return cached }
        }
        try Task.checkCancellation()
        let bytes = try await download(resource.request)
        try Task.checkCancellation()
        let catalog = try validated(bytes)
        try Task.checkCancellation()
        if let cachedFile, let cacheDirectory {
            // Cache only the verified public catalog, never issuer lookups.
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? bytes.write(to: cachedFile, options: .atomic)
        }
        return catalog
    }
}

@MainActor
final class AuthIconStore: ObservableObject {
    @Published private(set) var catalog: AuthIconCatalog?
    @Published private(set) var primary: AuthColorIconCatalog?
    private let loader: AuthIconLoader?
    private let primaryResource: URL?
    private let images = NSCache<NSString, AuthBrandIcon>()
    private var unrenderableColorKeys = Set<String>()
    @Published private var tasks: [AuthIconResource: Task<Void, Never>] = [:]
    private var retryAfter: [AuthIconResource: ContinuousClock.Instant] = [:]

    var isLoading: Bool { !tasks.isEmpty }

    init(primaryResource: URL? = nil, loader: AuthIconLoader? = nil) {
        self.primaryResource = primaryResource
        self.loader = loader
        images.countLimit = 128
    }

    func prepare() {
        guard let loader else { return }
        // Fetch independently of account names. A stalled or failed source never blocks the other.
        for resource in AuthIconResource.allCases {
            let loaded = resource == .theSVG ? primary != nil : catalog != nil
            guard !loaded, tasks[resource] == nil, retryAfter[resource].map({ $0 <= .now }) ?? true else { continue }
            tasks[resource] = Task { [weak self, primaryResource] in
                do {
                    switch resource {
                    case .theSVG:
                        let result = try await loader.loadColor(bundled: primaryResource)
                        try Task.checkCancellation()
                        self?.primary = result
                    case .simpleIcons:
                        let result = try await loader.load()
                        try Task.checkCancellation()
                        self?.catalog = result
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    // Retry on a later opening without polling.
                    self?.retryAfter[resource] = .now.advanced(by: .seconds(600))
                }
                self?.tasks[resource] = nil
            }
        }
    }

    func cancel() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }

    func image(for account: OTPAccount) -> AuthBrandIcon? {
        image(for: account.customIcon, defaultIssuer: account.issuer)
    }

    func image(for customIcon: AuthAccountIcon?, defaultIssuer issuer: String) -> AuthBrandIcon? {
        switch customIcon {
        case .catalog(let reference):
            if let selected = image(for: reference) { return selected }
        case .localPNG(let png):
            if let selected = AuthLocalIcon.image(png) { return selected }
        case nil:
            break
        }
        return image(for: issuer)
    }

    func image(for issuer: String) -> AuthBrandIcon? {
        if let key = primary?.symbolKey(for: issuer), let result = image(for: .init(provider: .theSVG, key: key)) {
            return result
        }
        guard let key = catalog?.symbolKey(for: issuer) else { return nil }
        return image(for: .init(provider: .simpleIcons, key: key))
    }

    func image(for reference: AuthIconReference) -> AuthBrandIcon? {
        let key = "\(reference.provider.rawValue)/\(reference.key)" as NSString
        if let cached = images.object(forKey: key) { return cached }
        let result: AuthBrandIcon
        switch reference.provider {
        case .theSVG:
            guard let asset = primary?.assets[reference.key], !unrenderableColorKeys.contains(reference.key) else { return nil }
            guard let icon = asset.image() else {
                // Avoid retrying a blank drawing on every countdown tick.
                unrenderableColorKeys.insert(reference.key)
                return nil
            }
            result = icon
        case .simpleIcons:
            guard let svg = catalog?.sanitizedSVG(for: reference.key),
                  let image = NSImage(data: svg), image.isValid,
                  image.size == NSSize(width: 24, height: 24) else { return nil }
            image.isTemplate = true
            result = AuthBrandIcon(image: image)
        }
        images.setObject(result, forKey: key)
        return result
    }
}
