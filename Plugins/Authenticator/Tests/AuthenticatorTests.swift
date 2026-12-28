import AppKit
import CoreImage
import CryptoKit
import Foundation
import MacToolsPluginKit
import Security
import UniformTypeIdentifiers
@testable import AuthenticatorPlugin

#if !AUTH_CHECK_RUNNER
import XCTest
#endif

// A dependency-free runner uses exactly these checks on Macs with Command Line Tools only.
private enum Checks {
    enum Failed: Error { case check(Int) }
    static func expect(_ ok: Bool, line: Int = #line) throws { if !ok { throw Failed.check(line) } }
    static func reject(_ work: () throws -> Void, line: Int = #line) throws {
        do { try work() } catch { return }
        throw Failed.check(line)
    }

    private static func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    static func vectors() throws {
        var a = OTPAccount(issuer: "RFC", account: "sample", secret: Data("12345678901234567890".utf8), kind: .hotp)
        for (i, expected) in ["755224","287082","359152","969429","338314","254676","287922","162583","399871","520489"].enumerated() {
            a.counter = UInt64(i)
            try expect(a.code(at: .distantPast) == expected)
        }
        a.kind = .totp; a.digits = 8
        for (alg, length, expected) in [(OTPAlgorithm.sha1,20,"94287082"),(.sha256,32,"46119246"),(.sha512,64,"90693936")] {
            a.algorithm = alg; a.secret = Data(String(repeating: "1234567890", count: 7).prefix(length).utf8)
            try expect(a.code(at: Date(timeIntervalSince1970: 59)) == expected)
        }
        a.kind = .steam; a.secret = Data("12345678901234567890".utf8); a.algorithm = .sha1; a.digits = 5
        try expect(a.code(at: Date(timeIntervalSince1970: 59)) == "PV9M4")
        let uri = "otpauth://hotp/Test:a%40example.invalid?secret=JBSWY3DPEHPK3PXP&counter=6"
        let parsed = try OTPAccount.uri(uri)
        try expect(parsed.account == "a@example.invalid" && parsed.kind == .hotp && parsed.counter == 6)
        try reject { _ = try OTPAccount.uri(uri + "&counter=2") }
        try reject { _ = try OTPAccount.uri(uri.replacingOccurrences(of: "&counter=6", with: "")) }
        try reject { _ = try OTPAccount.uri(uri + "&algorithm=MD5") }
        try reject { _ = try OTPAccount.base32("ABC?") }
    }
    static func codePreview() throws {
        var value = OTPAccount(issuer: "Example", account: "fixture", secret: Data("12345678901234567890".utf8))
        value.period = 15
        let before = Date(timeIntervalSince1970: 14.999)
        let boundary = Date(timeIntervalSince1970: 15)
        let first = AuthCodeRow.Display(value, at: before, revealed: true)
        let second = AuthCodeRow.Display(value, at: boundary, revealed: true)
        let warningBoundary = Date(timeIntervalSince1970: 10)
        let beforeWarning = AuthCodeRow.Display(value, at: warningBoundary.addingTimeInterval(-0.001), revealed: true)
        let warning = AuthCodeRow.Display(value, at: warningBoundary, revealed: true)
        try expect(beforeWarning.countdown?.seconds == 6 && beforeWarning.countdown?.isExpiring == false)
        try expect(warning.countdown?.seconds == 5 && warning.countdown?.isExpiring == true)
        try expect(warning.countdown?.remainingFraction == 1.0 / 3)
        try expect(first.countdown?.seconds == 1 && first.countdown?.isExpiring == true)
        try expect(second.countdown?.seconds == 15 && second.countdown?.isExpiring == false && second.countdown?.remainingFraction == 1)
        let expiring = authLocalization.string("a11y.expiring", defaultValue: "即将过期")
        try expect(warning.accessibilityValue.contains(expiring) && !beforeWarning.accessibilityValue.contains(expiring))
        let ticks = Array(AuthCodeRow.Countdown.schedule(from: warningBoundary.addingTimeInterval(-0.8))
            .entries(from: warningBoundary.addingTimeInterval(-0.4), mode: .normal).prefix(3))
        try expect(ticks == [-1.0, 0, 1].map { warningBoundary.addingTimeInterval($0) })
        try expect(first.current == "755 224" && first.next == second.current && second.current == "287 082")
        try expect(second.next == "359 152")
        let hidden = AuthCodeRow.Display(value, at: before, revealed: false)
        try expect(hidden.current == "••• •••" && hidden.next == "••• •••")
        try expect(!hidden.accessibilityValue.contains(first.current) &&
                   !hidden.accessibilityValue.contains(second.current))
        try expect(!hidden.accessibilityValue.contains(AuthCodeRow.pinnedAccessibilityStatus))
        value.pinned = true
        let pinned = AuthCodeRow.Display(value, at: before, revealed: false)
        try expect(pinned.accessibilityValue.contains(AuthCodeRow.pinnedAccessibilityStatus))
        try expect(!pinned.accessibilityValue.contains(first.current) &&
                   !pinned.accessibilityValue.contains(second.current))
        value.pinned = false
        value.kind = .steam; value.digits = 5; value.period = 30
        try expect(value.nextCode(after: Date(timeIntervalSince1970: 59.99)) == value.code(at: Date(timeIntervalSince1970: 60)))
        let steam = AuthCodeRow.Display(value, at: Date(timeIntervalSince1970: 55), revealed: true)
        try expect(steam.countdown?.seconds == 5 && steam.countdown?.isExpiring == true)
        try expect(OTPAccount.groupedCode("ABCDE") == "ABCDE")
        try expect(OTPAccount.groupedCode("12345678") == "1234 5678")
        value.kind = .hotp; value.counter = 7; value.digits = 6
        let hotp = AuthCodeRow.Display(value, at: before, revealed: true)
        try expect(hotp.countdown == nil && hotp.next == nil && value.counter == 7)
    }

    private static func iconDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func publicIcons() async throws {
        let good = #"<path fill="currentColor" d="M3 3h18v18H3z"/>"#
        let unexpected = #"<path fill="currentColor" d="M0 0" class="unexpected"/>"#
        let metadata: [String: Any] = [
            "prefix": "simple-icons", "width": 24, "height": 24,
            "icons": ["github": ["body": good], "discord": ["body": good], "unexpected": ["body": unexpected],
                      "hiddenbrand": ["body": good, "hidden": true]],
            "aliases": ["githubmirror": ["parent": "github"]]
        ]
        let payload = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        let resource = AuthIconResource.simpleIcons
        let digests = [resource: iconDigest(payload)]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        actor Transport {
            let payload: Data
            var requests: [URLRequest] = []
            init(payload: Data) { self.payload = payload }
            func get(_ request: URLRequest) -> Data {
                requests.append(request)
                return payload
            }
        }
        let transport = Transport(payload: payload)
        let loaded = try await AuthIconLoader(cacheDirectory: dir, expectedDigests: digests) {
            await transport.get($0)
        }.load()
        try expect(loaded.symbolKey(for: " GitHub ") == "github")
        try expect(loaded.symbolKey(for: "Discord") == "discord")
        try expect(loaded.symbolKey(for: "GitHub Mirror") == "github")
        for label in ["github.example.invalid", "private.example.invalid", "https://github.com",
                      "person@github.com", "GitHub?param", "Unknown Example", ""] {
            try expect(loaded.symbolKey(for: label) == nil)
        }
        guard let svg = loaded.sanitizedSVG(for: "github") else { throw Failed.check(#line) }
        let safe = String(decoding: svg, as: UTF8.self)
        try expect(safe.contains(#"d="M3 3h18v18H3z""#) && !safe.contains("currentColor"))
        try expect(loaded.sanitizedSVG(for: "unexpected") == nil)
        try expect(loaded.symbolKey(for: "HiddenBrand") == "hiddenbrand")
        try expect(loaded.sanitizedSVG(for: "hiddenbrand") != nil)

        let requests = await transport.requests
        try expect(requests.count == 1 && requests[0].url == resource.url && requests[0].url?.query == nil)
        try expect(requests[0].httpMethod == "GET" && requests[0].httpBody == nil && !requests[0].httpShouldHandleCookies)
        try expect(requests[0].value(forHTTPHeaderField: "Cookie") == nil && requests[0].value(forHTTPHeaderField: "Authorization") == nil)
        let config = AuthIconResource.sessionConfiguration
        try expect(config.httpCookieStorage == nil && config.urlCredentialStorage == nil && config.urlCache == nil)

        let cached = try await AuthIconLoader(cacheDirectory: dir, expectedDigests: digests) { _ in
            throw Failed.check(#line)
        }.load()
        try expect(cached.symbolKey(for: "GitHub") == "github")   // Disk cache works with no network.
        let cache = dir.appendingPathComponent(resource.cacheName)
        try expect(try Data(contentsOf: cache) == payload)     // No issuer lookup goes into disk cache.
        try Data("untrusted pack".utf8).write(to: cache)
        let repaired = try await AuthIconLoader(cacheDirectory: dir, expectedDigests: digests) {
            await transport.get($0)
        }.load()
        try expect(repaired.symbolKey(for: "Discord") == "discord")
        let repairedRequests = await transport.requests
        try expect(repairedRequests == [resource.request, resource.request])

        let offline = AuthIconLoader(cacheDirectory: nil, expectedDigests: digests) { _ in
            throw URLError(.notConnectedToInternet)
        }
        let offlineResult = try? await offline.load()
        try expect(offlineResult == nil)
        let noIcon = await MainActor.run { AuthIconStore().image(for: "GitHub") == nil }
        try expect(noIcon)

        let acceptHeaders = ["Content-Type": "application/json", "Content-Length": "\(payload.count)"]
        guard let goodResponse = HTTPURLResponse(url: resource.url, statusCode: 200, httpVersion: nil, headerFields: acceptHeaders),
              let redirect = HTTPURLResponse(url: resource.url, statusCode: 302, httpVersion: nil, headerFields: acceptHeaders),
              let oversized = HTTPURLResponse(url: resource.url, statusCode: 200, httpVersion: nil,
                                              headerFields: ["Content-Type":"application/json","Content-Length":"7000000"])
        else { throw Failed.check(#line) }
        try expect(resource.accepts(goodResponse) && !resource.accepts(redirect) && !resource.accepts(oversized))
    }

    @MainActor
    private static func prepareIcons(_ store: AuthIconStore) async throws {
        store.prepare()
        for _ in 0..<100 where store.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }
        try expect(!store.isLoading)
    }

    @MainActor
    static func downloadedIcons() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let drawing = ##"<path fill="#f00" d="M0 0h12v24H0z"/><path fill="#00f" d="M12 0h12v24H12z"/>"##
        let external = drawing + #"<use href="https://example.invalid/art.svg#shape"/>"#
        let color = try JSONSerialization.data(withJSONObject: [
            "prefix": "thesvg-color", "width": 24, "height": 24,
            "icons": ["github": ["body": ""], "github-light": ["body": drawing], "unsafe": ["body": external]],
            "aliases": ["fixture": ["parent": "github-light"]]
        ] as [String: Any])
        let path = #"<path fill="currentColor" d="M3 3h18v18H3z"/>"#
        let simple = try JSONSerialization.data(withJSONObject: [
            "prefix": "simple-icons", "width": 24, "height": 24,
            "icons": ["github": ["body": path], "unsafe": ["body": path]], "aliases": [:]
        ] as [String: Any])
        let digests: [AuthIconResource: String] = [.theSVG: iconDigest(color), .simpleIcons: iconDigest(simple)]
        let loader = AuthIconLoader(cacheDirectory: dir, expectedDigests: digests) { request in
            if request == AuthIconResource.theSVG.request { return color }
            guard request == AuthIconResource.simpleIcons.request else { throw Failed.check(#line) }
            return simple
        }
        let store = AuthIconStore(loader: loader)
        try await prepareIcons(store)
        try expect(store.image(for: "GitHub")?.image.isTemplate == false)
        try expect(store.image(for: "Fixture")?.image.isTemplate == false)
        let matches = AuthIconReference.search("GitHub", primary: store.primary, supplemental: store.catalog)
        try expect(matches.first == AuthIconReference(provider: .theSVG, key: "github-light"))
        try expect(store.image(for: "Unsafe")?.image.isTemplate == true)
        try expect(store.image(for: "unknown.example") == nil)

        let offline = AuthIconLoader(cacheDirectory: dir, expectedDigests: digests) { _ in
            throw URLError(.notConnectedToInternet)
        }
        let cached = try await offline.loadColor()
        try expect(cached.symbolKey(for: "GitHub") == "github-light")
        // A parseable but altered file must fail the digest check without losing Simple Icons.
        let file = dir.appendingPathComponent(AuthIconResource.theSVG.cacheName)
        try (color + Data(" ".utf8)).write(to: file)
        try expect((try? await offline.loadColor()) == nil)
        let fallback = AuthIconStore(loader: offline)
        try await prepareIcons(fallback)
        try expect(fallback.image(for: "GitHub")?.image.isTemplate == true)
        try expect(fallback.image(for: "Fixture") == nil)
    }

    @MainActor
    static func colorIconPriority() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAAmElEQVR4nO3QMREAIBDAsBeBaHRiBGRkoEP2Xmftc382OkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAO0BW9TSSmNEzRIAAAAASUVORK5CYII=") else { throw Failed.check(#line) }
        let primaryURL = dir.appendingPathComponent("color-brand-icons.plist")
        let primary: [String: Any] = [
            "packageVersion": "1.2.40",
            "assets": ["github": ["png": png], "color-only": ["png": png], "wechat": ["png": png],
                       "microsoft": ["png": png], "google": ["png": png], "openai-light": ["png": png]],
            "aliases": ["git-hub": "github", "openai": "openai-light"]
        ]
        try PropertyListSerialization.data(fromPropertyList: primary, format: .binary, options: 0).write(to: primaryURL)
        let supplemental = Data(#"{"prefix":"simple-icons","width":24,"height":24,"icons":{"github":{"body":"<path fill=\"currentColor\" d=\"M3 3h18v18H3z\"/>"},"supplemental":{"body":"<path fill=\"currentColor\" d=\"M3 3h18v18H3z\"/>"}},"aliases":{}}"#.utf8)
        let loader = AuthIconLoader(cacheDirectory: nil, expectedDigests: [.simpleIcons: iconDigest(supplemental)]) { _ in supplemental }
        let store = AuthIconStore(primaryResource: primaryURL, loader: loader)
        try await prepareIcons(store)
        try expect(store.primary?.symbolKey(for: "GitHub") == "github")
        try expect(store.catalog?.symbolKey(for: "GitHub") == "github")
        try expect(store.image(for: "GitHub")?.image.isTemplate == false)
        try expect(store.image(for: "Color Only")?.image.isTemplate == false)
        try expect(store.image(for: "微信")?.image.isTemplate == false)
        try expect(store.image(for: "Microsoft")?.image.isTemplate == false)
        try expect(store.image(for: "Google")?.image.isTemplate == false)
        try expect(store.primary?.symbolKey(for: "OpenAI") == "openai-light")
        try expect(store.primary?.symbolKey(for: "ChatGPT") == "openai-light")
        try expect(store.image(for: "ChatGPT")?.image.isTemplate == false)
        try expect(store.image(for: "Git-hub")?.image.isTemplate == false)
        try expect(store.image(for: "Supplemental")?.image.isTemplate == true)
        try expect(store.image(for: "GitHub-private-example") == nil)
        try expect(store.image(for: "github.private.example") == nil)
        try expect(store.image(for: "unmatched.example") == nil)

        let theSVG = AuthIconReference(provider: .theSVG, key: "github")
        let simple = AuthIconReference(provider: .simpleIcons, key: "github")
        let both = AuthIconReference.search("Git-hub", primary: store.primary, supplemental: store.catalog)
        try expect(both.prefix(2).elementsEqual([theSVG, simple]))
        try expect(AuthIconReference.search("Color Only", primary: store.primary, supplemental: store.catalog).first?.key == "color-only")
        try expect(AuthIconReference.search("unmatched.example", primary: store.primary, supplemental: store.catalog).isEmpty)

        let old = try OTPAccount.uri("otpauth://hotp/GitHub:demo?secret=JBSWY3DPEHPK3PXP&counter=9")
        let oldData = try JSONEncoder().encode(old)
        try expect(try JSONDecoder().decode(OTPAccount.self, from: oldData).customIcon == nil)
        try expect(store.image(for: old)?.image.isTemplate == false)

        var account = old
        account.customIcon = .catalog(simple)
        try expect(store.image(for: account)?.image.isTemplate == true)
        account.customIcon = .catalog(.init(provider: .simpleIcons, key: "not-in-catalog"))
        try expect(store.image(for: account)?.image.isTemplate == false)
        account.customIcon = nil
        try expect(store.image(for: account)?.image.isTemplate == false)

        let pngBytes = try AuthLocalIcon.png(from: png)
        try reject { _ = try AuthLocalIcon.png(from: Data("<svg/>".utf8)) }
        try reject { try AuthAccountIcon.localPNG(Data([137, 80, 78])).validate() }
        try reject { try AuthAccountIcon.catalog(.init(provider: .theSVG, key: "https://not-an-id")).validate() }
        account.customIcon = .localPNG(pngBytes)
        try expect(store.image(for: account)?.image.isTemplate == false)

        let vault = AuthVault(directory: dir) { _ in SymmetricKey(data: Data(repeating: 9, count: 32)) }
        var library = AuthLibrary()
        try library.add([account], to: AuthGroup.infrequent.id)
        let known = try OTPAccount.uri("otpauth://totp/Another:fixture?secret=JBSWY3DPEHPK3PXP")
        var named = known
        named.customIcon = .catalog(theSVG)
        try library.add([named], to: AuthGroup.frequent.id)
        _ = try vault.save(library, replacing: nil)
        try expect(try vault.load().library == library)
        let backup = try AuthTransfer.backup(library, password: "synthetic-only-pass")
        var restored = AuthLibrary()
        try restored.restore(try backupLibrary(AuthTransfer.decode(backup, as: .macTools, password: "synthetic-only-pass")))
        try expect(restored == library)
        guard let index = restored.accounts.firstIndex(where: { $0.id == account.id }) else { throw Failed.check(#line) }
        restored.accounts[index].customIcon = nil
        try restored.restore(library)
        try expect(restored.accounts.count == 2 && restored.accounts[index].customIcon == nil)
    }

    static func credentials(_ result: AuthTransfer.Import) throws -> [OTPAccount] {
        guard case .accounts(let accounts) = result else { throw Failed.check(#line) }
        return accounts
    }
    static func backupLibrary(_ result: AuthTransfer.Import) throws -> AuthLibrary {
        guard case .backup(let library) = result else { throw Failed.check(#line) }
        return library
    }
    static func migration() throws {
        var uri = URLComponents(string: "otpauth://totp/Demo:test?secret=JBSWY3DPEHPK3PXP")!
        uri.queryItems?.append(.init(name: "codeDisplay", value: #"{"tags":["office"],"pinned":true,"note":"fixture"}"#))
        let ente = try credentials(AuthTransfer.decode(Data((uri.string! + "\n").utf8), as: .otpText))
        try expect(ente.count == 1 && ente[0].tags == ["office"] && ente[0].pinned && ente[0].note == "fixture")
        let png = try qrPNG("otpauth://totp/Demo:test?secret=JBSWY3DPEHPK3PXP")
        let codes = try credentials(AuthTransfer.decode(png, as: .qrImage))
        try expect(codes.count == 1 && codes[0].sameCredential(as: ente[0]))
        // Synthetic 2FAS export produced with Node's independent PBKDF2 and AES-GCM.
        let protected = #"{"schemaVersion":4,"reference":"fixture","groups":[{"id":"group1","name":"Examples"}],"servicesEncrypted":"FY9xcfh8m+yPRZY9zRoT25V1/JodhiF72wWRqmP/GgBew5E0LmTQ7bWBi9wHRkMT3qENAKTJX/1u1bCEfy+jdH1KKUIwn7cPcBQdvaQr4XOi9/0fxkzfUwoJBBoc4VSbe8C0oMV6EfNi7WijEASYgXM2x2CP5PaXfRE5RoHxPg==:ExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTExM=:FRUVFRUVFRUVFRUV"}"#
        let imported = try credentials(AuthTransfer.decode(Data(protected.utf8), as: .twoFASEncrypted, password: "mock test pass"))
        try expect(imported.count == 1 && imported[0].issuer == "Demo" && imported[0].account == "example" && imported[0].tags == ["Examples"])
        try reject { _ = try AuthTransfer.decode(Data(protected.utf8), as: .twoFASEncrypted, password: "wrong") }
        let plain = #"{"schemaVersion":3,"services":[{"name":"Counter","secret":"JBSWY3DPEHPK3PXP","otp":{"account":"demo","tokenType":"HOTP","counter":7}}]}"#
        guard var a = try credentials(AuthTransfer.decode(Data(plain.utf8), as: .twoFAS)).first else { throw Failed.check(#line) }
        var b = a; b.id = UUID(); b.counter = 2; b.pinned = true
        let merged = try AuthMerge.imported([b], into: [a])
        try expect(merged.count == 1 && merged[0].counter == 7 && merged[0].pinned)
        a.counter = 9
        try expect(try AuthMerge.imported([a], into: merged)[0].counter == 9)
        let library = try AuthLibrary.migrated(merged)
        let archive = try AuthTransfer.backup(library, password: "synthetic-only-pass")
        try expect(try backupLibrary(AuthTransfer.decode(archive, as: .macTools, password: "synthetic-only-pass")) == library)
        try reject { _ = try AuthTransfer.decode(archive, as: .macTools, password: "wrong") }
        var corrupt = archive; corrupt[corrupt.count - 1] ^= 1
        try reject { _ = try AuthTransfer.decode(corrupt, as: .macTools, password: "synthetic-only-pass") }
        try reject { _ = try AuthTransfer.decode(Data("otpauth://totp/A?secret=MY\ninvalid".utf8), as: .otpText) }
        let text = Data((uri.string! + "\n").utf8)
        let fixtures: [(AuthImportFormat, Data, String)] = [
            (.twoFAS, Data(plain.utf8), ""),
            (.twoFASEncrypted, Data(protected.utf8), "mock test pass"),
            (.macTools, archive, "synthetic-only-pass"),
            (.otpText, text, ""),
            (.qrImage, png, ""),
        ]
        for (format, bytes, password) in fixtures {
            for other in AuthImportFormat.allCases where other != format {
                try reject { _ = try AuthTransfer.decode(bytes, as: other, password: password) }
            }
        }
        try reject { _ = try AuthTransfer.decode(archive, as: .macTools) }
        try reject { _ = try AuthTransfer.decode(Data(protected.utf8), as: .twoFASEncrypted) }
        try expect(!AuthImportFormat.twoFAS.requiresPassword && AuthImportFormat.twoFASEncrypted.requiresPassword)
        try expect(AuthImportFormat.macTools.requiresPassword)
        try expect(!AuthImportFormat.otpText.requiresPassword && !AuthImportFormat.qrImage.requiresPassword)
        try expect(AuthImportFormat.twoFAS.allowedContentTypes.contains(.json))
        try expect(AuthImportFormat.macTools.allowedContentTypes.contains {
            $0.tags[.filenameExtension]?.contains("mtauth") == true
        })
        try expect(AuthImportFormat.otpText.allowedContentTypes.contains(.plainText))
        try expect(AuthImportFormat.qrImage.allowedContentTypes == [.image])
        try expect(AuthImportSource.allCases == [.twoFAS, .macTools, .ente, .qrImage])
        try expect(AuthImportSource.ente.fixedFormat == nil && AuthImportSource.twoFAS.fixedFormat == nil)
        try expect(AuthImportSource.ente.allowedContentTypes.contains(.plainText))
        try expect(AuthImportSource.ente.allowedContentTypes.contains(.html))
        try expect(AuthImportSource.ente.allowedContentTypes.contains(.json))
        try expect(AuthImportSource.ente.allowedContentTypes.contains {
            $0.tags[.filenameExtension]?.contains("otpauth") == true
        })
        for source in [AuthImportSource.macTools, .qrImage] {
            try expect(source.allowedContentTypes == source.fixedFormat?.allowedContentTypes)
        }

    }

    @MainActor
    static func twoFASBin() async throws {
        // Independently encrypted using Node's PBKDF2-HMAC-SHA256 (10,000 rounds)
        // and AES-256-GCM, including the official Android 256-byte salt.
        let protected = Data(#"{"schemaVersion":4,"services":[],"groups":[{"id":"g","name":"Synthetic group"}],"reference":"VygLbpgoHW1Pd9yQXGT2dcSZJm7vMWCJdYGQUME0nuGmSX+yt/yBQv922YK2aYO1cx0i13J1BYCYHw2DzrZNt69HptZRUwBPvjCP0txsQwlYRB6QC79S/brE8WwCg1JYJtNY5hDr+3gokWrb3umCUPz/lIPyLZNg+tqkexgZajCP+6twoaW7JtujVC9BKLgtWsNq6i3vHA9HWuQpJmJ7A3Ebq3/G0eOmjW+g93OdObXNfJKZS4QP0t7qu/b3MuOmW4p0+eVaiLnm99zOH0HDvXIgLSd/+WnZNwKyd8FT9qaguE+VUmbX3YxCNO0C9EMLaIhhBHgA0QuVS5M7d6XKnOQ1YwDKjI1ZqtzlxrZiNuI=:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ1Njc4OTo7PD0+P0BBQkNERUZHSElKS0xNTk9QUVJTVFVWV1hZWltcXV5fYGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn+AgYKDhIWGh4iJiouMjY6PkJGSk5SVlpeYmZqbnJ2en6ChoqOkpaanqKmqq6ytrq+wsbKztLW2t7i5uru8vb6/wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t/g4eLj5OXm5+jp6uvs7e7v8PHy8/T19vf4+fr7/P3+/w==:CQkJCQkJCQkJCQkJ","servicesEncrypted":"/1HO8Ee+XINt6WlVYXOQQ8y1f4criMgt/He2AW+q+I2mZTXfqxSrGvqB+/4Z4UM3/+VEkp2bkdtex8x9NFQvfgW3xxWs//OKbHEiZE3tbHUwqZx8JdWWwqDPzHztIVK+VlNJwh3P+vjo2M3MjPjuxZ5EaeWbw4doGuMkM3iL5ahEStutML42o9eMmxlGa9T4Ro0wjxv5j5Vr4HpGdf9zSdXzyy3j8NiFktNNftQHkfBqJteCfZDZTKd+rTN24f4Am7O7gnBnrgQ/EqU=:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ1Njc4OTo7PD0+P0BBQkNERUZHSElKS0xNTk9QUVJTVFVWV1hZWltcXV5fYGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn+AgYKDhIWGh4iJiouMjY6PkJGSk5SVlpeYmZqbnJ2en6ChoqOkpaanqKmqq6ytrq+wsbKztLW2t7i5uru8vb6/wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t/g4eLj5OXm5+jp6uvs7e7v8PHy8/T19vf4+fr7/P3+/w==:CAgICAgICAgICAgI"}"#.utf8)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let binary = directory.appendingPathComponent("2fas-backup-synthetic.2fas..bin")
        try protected.write(to: binary)
        let plain = directory.appendingPathComponent("plain.2fas")
        try Data(#"{"schemaVersion":3,"services":[{"name":"Plain","secret":"JBSWY3DPEHPK3PXP","otp":{"account":"demo"}}]}"#.utf8).write(to: plain)
        let invalid = directory.appendingPathComponent("not-2fas.bin")
        try Data([0, 255, 13, 10, 7]).write(to: invalid)
        try expect(AuthImportSource.twoFAS.allowedContentTypes.contains {
            $0.tags[.filenameExtension]?.contains("bin") == true
        })
        try expect(try AuthTransfer.inspectFile(binary, source: .twoFAS) == .twoFASEncrypted)
        try expect(try AuthTransfer.inspectFile(plain, source: .twoFAS) == .twoFAS)
        try reject { _ = try AuthTransfer.inspectFile(invalid, source: .twoFAS) }
        try reject { _ = try AuthTransfer.inspectFile(binary, source: .ente) }
        let jsonURL = directory.appendingPathComponent("renamed.json")
        try protected.write(to: jsonURL)
        try expect(try AuthTransfer.inspectFile(jsonURL, source: .twoFAS) == .twoFASEncrypted)

        // No credentials are saved while identifying the container or after a password error.
        let key = SymmetricKey(size: .bits256)
        let vault = AuthVault(directory: directory) { _ in key }
        _ = try vault.save(AuthLibrary(), replacing: nil)
        let model = AuthModel(vault: vault)
        model.setSettingsVisible(true)
        await model.open()
        let prior = try vault.load()
        var format: AuthImportFormat?
        guard let inspect = model.inspectFile(from: binary, source: .twoFAS, completion: {
            format = try? $0.get()
        }) else { throw Failed.check(#line) }
        await inspect.value
        try expect(format == .twoFASEncrypted && format?.requiresPassword == true)
        try expect(try vault.load().revision == prior.revision)
        var rejected = false
        guard let wrong = model.importFile(from: binary, format: .twoFASEncrypted, password: "wrong synthetic password", to: AuthGroup.infrequent.id, completion: {
            if case .failure(let error) = $0 { rejected = (error as? AuthFailure) == .password }
        }) else { throw Failed.check(#line) }
        await wrong.value
        try expect(rejected && model.accounts.isEmpty && (try vault.load().revision) == prior.revision)
        var counts: AuthImportCounts?
        guard let job = model.importFile(from: binary, format: .twoFASEncrypted, password: "synthetic-2fas-test", to: AuthGroup.infrequent.id, completion: {
            counts = try? $0.get()
        }) else { throw Failed.check(#line) }
        await job.value
        try expect(counts?.read == 1 && counts?.added == 1 && model.accounts.count == 1)
        try expect(model.accounts[0].algorithm == .sha256 && model.accounts[0].digits == 8
                   && model.accounts[0].period == 45 && model.accounts[0].tags == ["Synthetic group"])
    }

    private static func qrPNG(_ uri: String, transparentBackground: Bool = false) throws -> Data {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { throw Failed.check(#line) }
        filter.setValue(Data(uri.utf8), forKey: "inputMessage")
        guard let image = filter.outputImage else { throw Failed.check(#line) }
        let clear = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
        let code = transparentBackground ? image.applyingFilter("CIFalseColor", parameters: [
            "inputColor0": CIColor.black, "inputColor1": clear
        ]) : image
        let padded = code.composited(over: CIImage(color: transparentBackground ? clear : .white)
            .cropped(to: image.extent.insetBy(dx: -4, dy: -4)))
        let scaled = padded.transformed(by: .init(scaleX: 8, y: 8))
        let ctx = CIContext(options: [.useSoftwareRenderer: true])
        guard let png = ctx.pngRepresentation(of: scaled, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()) else {
            throw Failed.check(#line)
        }
        return png
    }

    @MainActor
    static func enteFormats() async throws {
        // Independent libsodium C exporter fixtures: Ente's v1 JSON envelope,
        // Argon2id13 with explicit memory/operations, and one authenticated secretstream record.
        // Current uses the real Ente export cost (256 MiB, 16 operations, FINAL).
        // Legacy uses an authenticated MESSAGE record and older moderate test parameters.
        let password = "synthetic-ente-test"
        let current = Data(#"{"version":1,"kdfParams":{"memLimit":268435456,"opsLimit":16,"salt":"ERITFBUWFxgZGhscHR4fIA=="},"encryptedData":"pjnInU6RQ90DqCv8sjav/2o+wSDdJzfqK6hJsNMVWFXZ3bRWWbmQYB7Sn4u9zeHhD0wwDg7gpeu0ACt3/QGyTflrSDt6EoVEivQQyTKh49Y248tYTPM5RfS9rmPWYSUrVHZk7ZBN/slfNnJ5M+2tckDkEMywBFw+j2uLGZ3NrK55DFXab4E0Bf9g7N7C/JCoZixbPlti3R3fPKQRAjdY235je9QVJ4jeUPmHMdkyGGKwuxDhMSK/C7YL5ukQWezBXOw++1XM4GNeyqP2HnJChywmw5snTTrEp0a+YuzD0JQJUXrcyaC/QQ3LJsPuvCcxVR3bW4lGMiYr6EEUoj0dWh/gDJLB73l0qhyaskfdnmg/VRaPK1iNRXcEvgYnspv97FUn7HX8LpFGkGM+mGU=","encryptionNonce":"45WCa9Fx0dUsee/mqL3qFOwPT5+9/nhg"}"#.utf8)
        let legacy = Data(#"{"version":1,"kdfParams":{"memLimit":67108864,"opsLimit":2,"salt":"ERITFBUWFxgZGhscHR4fIA=="},"encryptedData":"pNtlojaVSpYcGjfr4l8/iO12DJ9n9ftLxdcc1jgtSZ8s7oGwFqyM0bkUH83BN5mJ9ZiXEA8Umu3g+w1aAMUbNuPqCZMcV/n4st2DlgHmB9nFzs85+Ic67GEkJ0vmB33xf1S8hVKhtaNm71Sowqbgy9sv9BT/iD3tm5+fbOQBsf26FC+LLLYRZswgd5YjgLNxWv3yNoyO4HazjrHOp+5CJ9kd/I2KmXswftEh3LlLmsn1KUXu4RSAgwml/H+27pf56JJY4QBtQCT/c1WH75Hs2YBznjZvSmwpdolLWwHsPKsFA0bEuTc6u7drrPjUOiIaddWp9Fdvn6rFes88h3NvnuKgs9GN2b2gnI4VYFwUSaonl3KCJeJWxkKNg3eG2iUlryq0XtoDftaFJtSrP64=","encryptionNonce":"DJAwVMxGXHj/7El29Z3D87IIaVsIInnS"}"#.utf8)

        let textURI = "otpauth://totp/Synthetic%20Ente:time?secret=JBSWY3DPEHPK3PXP&algorithm=SHA256&digits=8&period=45&codeDisplay=%7B%22pinned%22%3Atrue%2C%22tags%22%3A%5B%22Fixture%22%5D%2C%22note%22%3A%22Synthetic%22%7D"
        let counterURI = "otpauth://hotp/Synthetic%20Ente:counter?secret=JBSWY3DPEHPK3PXP&counter=27&digits=6"
        let uris = [textURI, counterURI]
        let expected = try uris.map(OTPAccount.uri)
        let tables = try uris.enumerated().map { index, uri in
            // Ente paints black QR modules on a transparent PNG. Retain opaque image coverage too.
            let png = try qrPNG(uri, transparentBackground: index == 0)
            // Structural Ente HTML fixture. The exported summary omits period and HOTP count;
            // the QR contains those values and the codeDisplay metadata.
            return "<section class=\"otp-entry-card\"><table class=\"otp-entry\"><tr><td>Fixture</td><td class=\"otp-qr\"><img alt=\"QR Code\" src=\"data:image/png;base64,\(png.base64EncodedString())\"></td></tr></table></section>"
        }
        let html = Data(("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><script>throw new Error('not executed')</script></head><body>"
                         + tables.joined() + "<img src=\"https://example.invalid/ignored.png\"></body></html>").utf8)
        let htmlEntries = try credentials(AuthTransfer.decode(html, as: .enteHTML))
        try expect(htmlEntries.count == 2 && zip(htmlEntries, expected).allSatisfy { $0.sameCredential(as: $1) })
        try expect(htmlEntries[0].period == 45 && htmlEntries[0].pinned && htmlEntries[0].tags == ["Fixture"] && htmlEntries[0].note == "Synthetic")
        try expect(htmlEntries[1].counter == 27)
        let remote = Data("<table class=\"otp-entry\"><tr><td class=\"otp-qr\"><img src=\"https://example.invalid/not-local.png\"></td></tr></table>".utf8)
        let incomplete = Data("<table class=\"otp-entry\"><tr><td>Missing QR</td></tr></table>".utf8)
        try reject { _ = try AuthTransfer.decode(remote, as: .enteHTML) }
        try reject { _ = try AuthTransfer.decode(incomplete, as: .enteHTML) }
        try reject { _ = try AuthTransfer.decode(html, as: .enteEncrypted, password: password) }
        try reject { _ = try AuthTransfer.decode(current, as: .twoFAS, password: password) }
        try reject { _ = try AuthTransfer.decode(current, as: .enteHTML) }

        let old = try credentials(AuthTransfer.decode(legacy, as: .enteEncrypted, password: password))
        try expect(old.count == 2 && zip(old, expected).allSatisfy { $0.sameCredential(as: $1) })
        try expect(old[0].note == "Synthetic" && old[1].counter == 27)
        var damaged = try JSONSerialization.jsonObject(with: legacy) as! [String: Any]
        var ciphertext = Data(base64Encoded: damaged["encryptedData"] as! String)!
        ciphertext[ciphertext.count - 1] ^= 1
        damaged["encryptedData"] = ciphertext.base64EncodedString()
        try reject { _ = try AuthTransfer.decode(JSONSerialization.data(withJSONObject: damaged), as: .enteEncrypted, password: password) }
        damaged = try JSONSerialization.jsonObject(with: legacy) as! [String: Any]
        damaged["version"] = 2
        try reject { _ = try AuthTransfer.decode(JSONSerialization.data(withJSONObject: damaged), as: .enteEncrypted, password: password) }
        damaged["version"] = 1
        var params = damaged["kdfParams"] as! [String: Any]
        params["memLimit"] = UInt64(1) << 32
        damaged["kdfParams"] = params
        try reject { _ = try AuthTransfer.decode(JSONSerialization.data(withJSONObject: damaged), as: .enteEncrypted, password: password) }
        try reject { _ = try AuthTransfer.decode(legacy, as: .enteEncrypted) }
        try expect(AuthImportFormat.enteHTML.allowedContentTypes == [.html] && !AuthImportFormat.enteHTML.requiresPassword)
        try expect(AuthImportFormat.enteEncrypted.allowedContentTypes == [.json] && AuthImportFormat.enteEncrypted.requiresPassword)

        // Exercise the same model file transfer entry point as the native import confirmation.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let htmlURL = directory.appendingPathComponent("synthetic.htm")
        let jsonURL = directory.appendingPathComponent("synthetic.json")
        let textURL = directory.appendingPathComponent("synthetic.txt")
        let wrongURL = directory.appendingPathComponent("not-ente.json")
        try html.write(to: htmlURL)
        try current.write(to: jsonURL)
        try Data(uris.joined(separator: "\n").utf8).write(to: textURL)
        try Data(#"{"schemaVersion":4,"services":[]}"#.utf8).write(to: wrongURL)
        // The shared chooser recognizes actual content, even when the extension is misleading.
        try expect(try AuthTransfer.inspectFile(htmlURL, source: .ente) == .enteHTML)
        try expect(try AuthTransfer.inspectFile(textURL, source: .ente) == .otpText)
        try expect(try AuthTransfer.inspectFile(jsonURL, source: .ente) == .enteEncrypted)
        try reject { _ = try AuthTransfer.inspectFile(wrongURL, source: .ente) }
        try current.write(to: textURL)
        try expect(try AuthTransfer.inspectFile(textURL, source: .ente) == .enteEncrypted)
        let key = SymmetricKey(size: .bits256)
        let vault = AuthVault(directory: directory) { _ in key }
        var library = AuthLibrary()
        let group = try library.createGroup(named: "Ente synthetic group")
        _ = try vault.save(library, replacing: nil)
        let model = AuthModel(vault: vault)
        model.setSettingsVisible(true)
        await model.open()
        let beforeInspection = try vault.load()
        var detected: AuthImportFormat?
        guard let inspection = model.inspectFile(from: jsonURL, source: .ente, completion: { detected = try? $0.get() }) else {
            throw Failed.check(#line)
        }
        await inspection.value
        try expect(detected == .enteEncrypted && detected?.requiresPassword == true)
        guard let wrongInspection = model.inspectFile(from: wrongURL, source: .ente, completion: { detected = try? $0.get() }) else {
            throw Failed.check(#line)
        }
        await wrongInspection.value
        try expect(detected == nil && model.accounts.isEmpty && model.fileTransferID == nil)
        try expect(try vault.load().revision == beforeInspection.revision)
        var result: AuthImportCounts?
        guard let htmlJob = model.importFile(from: htmlURL, format: .enteHTML, password: "", to: group.id, completion: {
            result = try? $0.get()
        }) else { throw Failed.check(#line) }
        await htmlJob.value
        try expect(result?.read == 2 && result?.added == 2 && model.accounts.allSatisfy { $0.groupID == group.id })

        result = nil
        guard let jsonJob = model.importFile(from: jsonURL, format: .enteEncrypted, password: password, to: group.id, completion: {
            result = try? $0.get()
        }) else { throw Failed.check(#line) }
        await jsonJob.value
        try expect(result?.read == 2 && result?.added == 0 && model.accounts.count == 2)
        let prior = try vault.load()
        try legacy.write(to: jsonURL)
        var rejected = false
        guard let wrongJob = model.importFile(from: jsonURL, format: .enteEncrypted, password: "bad synthetic password", to: group.id, completion: {
            if case .failure(let error) = $0 { rejected = (error as? AuthFailure) == .password }
        }) else { throw Failed.check(#line) }
        await wrongJob.value
        let after = try vault.load()
        try expect(rejected && after.revision == prior.revision && after.library == prior.library)
        try expect(model.library == after.library && model.accounts.first(where: { $0.kind == .hotp })?.counter == 27)
    }

    static func groupLifecycle() throws {
        let sample = try OTPAccount.uri("otpauth://totp/Test:first?secret=JBSWY3DPEHPK3PXP")
        let second = try OTPAccount.uri("otpauth://totp/Test:second?secret=JBSWY3DPEHPK3PXP")
        var library = AuthLibrary()
        try expect(library.groups.map(\.name) == ["常用", "不常用"])
        let work = try library.createGroup(named: "  Work ")
        let empty = try library.createGroup(named: "Personal")
        try expect(library.group(work.id)?.name == "Work")
        try reject { try library.createGroup(named: "ＷＯＲＫ") }
        try reject { try library.createGroup(named: "全部") }
        try reject { try library.createGroup(named: "bad\nname") }
        try library.add([sample], to: AuthGroup.infrequent.id)
        try library.add([second], to: AuthGroup.frequent.id)
        try expect(try library.move(sample.id, to: work.id))
        try expect(!(try library.move(sample.id, to: work.id)))
        try reject { try library.move(sample.id, to: UUID()) }
        try reject { try library.move(UUID(), to: work.id) }

        let session = UUID()
        var drag = AuthDrag()
        let token = drag.issue(accountID: second.id, session: session)
        try expect(drag.take(token, session: UUID()) == nil)
        try expect(drag.take(UUID(), session: session) == nil)
        guard let dragged = drag.take(token, session: session) else { throw Failed.check(#line) }
        try expect(drag.take(token, session: session) == nil)
        try expect(try library.move(dragged, to: work.id))
        let stale = drag.issue(accountID: sample.id, session: session)
        drag.reset(); try expect(drag.take(stale, session: session) == nil)
        try expect(library.accounts.map(\.groupID) == [work.id, work.id])

        try library.renameGroup(work.id, to: "Office")
        try expect(try backupLibrary(AuthTransfer.decode(AuthTransfer.backup(library, password: "synthetic-only-pass"),
                                                       as: .macTools, password: "synthetic-only-pass")) == library)
        var existing = AuthLibrary()
        let matchingName = try existing.createGroup(named: "office")
        try existing.add([sample], to: AuthGroup.frequent.id)
        try existing.restore(library)
        try expect(existing.accounts.map(\.groupID) == [AuthGroup.frequent.id, matchingName.id])
        try expect(existing.groups.filter { $0.id == empty.id }.count == 1)

        try library.deleteGroup(work.id)
        try expect(library.group(work.id) == nil && library.group(empty.id) != nil)
        try expect(library.accounts.map(\.groupID) == [AuthGroup.infrequent.id, AuthGroup.infrequent.id])
        try expect(library.accounts.map(\.secret) == [sample.secret, second.secret])
        try reject { try library.deleteGroup(AuthGroup.frequent.id) }
    }

    static func groupSubtitle() throws {
        var library = AuthLibrary()
        let work = try library.createGroup(named: "Work")
        let distinct = try library.createGroup(named: "Work Abroad")
        let sign = try library.createGroup(named: "#Important")
        var sample = try OTPAccount.uri("otpauth://totp/Example:display?secret=JBSWY3DPEHPK3PXP")
        sample.tags = ["Work", "  ＃ＷＯＲＫ  ", "workshop", "#Travel", "Work Abroad"]
        try library.add([sample], to: work.id)
        guard let account = library.accounts.first else { throw Failed.check(#line) }
        try expect(library.group(account.groupID) == work)
        try expect(AuthCodeRow.subtitleDetail(group: work, tags: account.tags) == "Work · #workshop · #Travel · #Work Abroad")
        try expect(AuthCodeRow.subtitleDetail(group: distinct, tags: account.tags) == "Work Abroad · #Work · #ＷＯＲＫ · #workshop · #Travel")
        try expect(AuthCodeRow.subtitleDetail(group: nil, tags: ["Work"]) == "#Work")
        let favorites = AuthGroup.frequent.displayName
        try expect(AuthCodeRow.subtitleDetail(group: .frequent, tags: [favorites, "Travel"]) == "\(favorites) · #Travel")
        try expect(AuthCodeRow.subtitleDetail(group: .infrequent, tags: []) == AuthGroup.infrequent.displayName)
        try expect(AuthCodeRow.subtitleDetail(group: sign, tags: ["#Important"]) == "#Important")
        try expect(library.accounts.first?.tags == sample.tags)
    }

    @MainActor
    static func featurePanel() throws {
        var library = AuthLibrary()
        var frequent = try OTPAccount.uri("otpauth://totp/Panel:frequent?secret=JBSWY3DPEHPK3PXP")
        frequent.pinned = true
        let infrequent = try OTPAccount.uri("otpauth://totp/Panel:infrequent?secret=JBSWY3DPEHPK3PXP")
        try library.add([frequent], to: AuthGroup.frequent.id)
        try library.add([infrequent], to: AuthGroup.infrequent.id)
        try expect(library.accounts(in: AuthLibrary.defaultPanelGroupID).map(\.id) == [frequent.id])
        try expect(library.accounts(in: AuthGroup.infrequent.id).map(\.id) == [infrequent.id])
        try expect(library.accounts(in: UUID()).isEmpty)

        let model = AuthModel(vault: AuthVault(directory: nil) { _ in throw Failed.check(#line) })
        let plugin = AuthenticatorPlugin(model: model)
        let items = plugin.panelItems
        try expect(items.map(\.id) == ["live-codes"])
        guard let item = items.first,
              case .widget = item.content,
              let visibility = item.visibilityHandler,
              let settings = plugin.settingsPage,
              case .workspace = settings.body else { throw Failed.check(#line) }
        try expect(item.initialPlacement == .featurePanel)
        visibility(true)
        try expect(model.panelVisible && !model.panelCanShowCodes)
        try expect(model.panelAccounts(in: AuthLibrary.defaultPanelGroupID).isEmpty)
        try expect(model.panelAccounts(in: nil).isEmpty)
        try expect(!model.copyPanelCode(for: frequent.id))
        visibility(false)
        try expect(!model.panelVisible && !model.panelCanShowCodes)
    }

    @MainActor
    static func autoLock() throws {
        let start = ContinuousClock.now
        try expect(AuthAutoLockPolicy(stored: nil) == .onClose)
        try expect(AuthAutoLockPolicy(stored: "never") == .onClose)
        try expect(AuthAutoLockPolicy.oneMinute.idleDuration == .seconds(60))
        try expect(AuthAutoLockPolicy.fiveMinutes.idleDuration == .seconds(300))
        try expect(AuthAutoLockPolicy.fifteenMinutes.idleDuration == .seconds(900))

        var lease = AuthAccessWindow(authorizedAt: start)
        try expect(lease.isValid(at: start.advanced(by: .seconds(59)), policy: .oneMinute))
        try expect(!lease.isValid(at: start.advanced(by: .seconds(60)), policy: .oneMinute))
        try expect(lease.noteInteraction(at: start.advanced(by: .seconds(50)), policy: .oneMinute))
        try expect(lease.isValid(at: start.advanced(by: .seconds(109)), policy: .oneMinute))
        try expect(!lease.noteInteraction(at: start.advanced(by: .seconds(110)), policy: .oneMinute))
        try expect(lease.deadline(for: .oneMinute) == start.advanced(by: .seconds(110)))

        var longLease = AuthAccessWindow(authorizedAt: start)
        try expect(longLease.noteInteraction(at: start.advanced(by: .seconds(899)), policy: .fifteenMinutes))
        try expect(longLease.deadline(for: .fifteenMinutes) == start.advanced(by: .seconds(900)))
        try expect(!longLease.isValid(at: start.advanced(by: .seconds(900)), policy: .onClose))

    }

    @MainActor
    static func optionalLock() async throws {
        let domain = "AuthenticatorTests.AutoLock.\(UUID())"
        guard let defaults = UserDefaults(suiteName: domain) else { throw Failed.check(#line) }
        defer { defaults.removePersistentDomain(forName: domain) }
        let storage = UserDefaultsPluginStorage(pluginID: "authenticator-test", userDefaults: defaults)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let entry = try OTPAccount.uri("otpauth://totp/Example:fixture?secret=JBSWY3DPEHPK3PXP")
        var library = AuthLibrary()
        try library.add([entry], to: AuthGroup.frequent.id)
        let writer = AuthVault(directory: dir) { _ in key }
        _ = try writer.save(library, replacing: nil)
        let file = dir.appendingPathComponent("accounts.v1")
        let original = try Data(contentsOf: file)

        var reads = 0
        @MainActor final class AuthenticationProbe {
            var count = 0
            var approved = true
        }
        let probe = AuthenticationProbe()
        let source = AuthVault(directory: dir) { _ in reads += 1; return key }
        let model = AuthModel(vault: source, storage: storage) { _, _ in
            probe.count += 1
            return probe.approved
        }
        try expect(!model.lockEnabled && reads == 0)
        model.setSettingsVisible(true)
        await model.open()
        try expect(model.settingsCanShowCodes && probe.count == 0 && reads == 1)

        await model.setLockEnabled(true)
        try expect(model.lockEnabled && !model.settingsCanShowCodes && model.accounts.isEmpty)
        await model.setLockEnabled(false) // A locked view cannot turn protection off.
        try expect(model.lockEnabled && probe.count == 0)
        await model.open()
        try expect(model.settingsCanShowCodes && probe.count == 1)
        model.setSettingsVisible(false)
        try expect(!model.unlocked && model.accounts.isEmpty)
        model.setSettingsVisible(true)
        try expect(!model.settingsCanShowCodes)
        await model.open()
        probe.approved = false
        await model.setLockEnabled(false)
        try expect(model.lockEnabled && model.settingsCanShowCodes && probe.count == 3)
        probe.approved = true
        model.setAutoLockPolicy(.fiveMinutes)
        model.setSettingsVisible(false)
        model.setPanelVisible(true)
        try expect(model.panelCanShowCodes && probe.count == 3)
        model.setPanelVisible(false)
        try expect(!model.unlocked && model.accounts.isEmpty)
        model.setSettingsVisible(true)
        try expect(model.settingsCanShowCodes && probe.count == 3)
        model.setApplicationActivity(.sessionInactive)
        try expect(!model.unlocked && model.accounts.isEmpty)
        model.setApplicationActivity(.interactive)
        try expect(!model.settingsCanShowCodes)
        await model.open()
        await model.setLockEnabled(false)
        try expect(!model.lockEnabled && !model.unlocked && probe.count == 5)
        await model.open()
        try expect(model.settingsCanShowCodes && model.accounts.map(\.id) == [entry.id] && probe.count == 5)
        model.setSettingsVisible(false)
        try expect(!model.unlocked && model.accounts.isEmpty)
        try expect(try Data(contentsOf: file) == original) // Lock preferences never rewrite the vault.

        let restarted = AuthModel(vault: source, storage: storage)
        try expect(!restarted.lockEnabled && restarted.autoLockPolicy == .fiveMinutes)
        // An old saved policy stays protected; the policy did not exist unless explicitly changed.
        storage.removeObject(forKey: AuthLockPreference.storageKey)
        let migrated = AuthModel(vault: source, storage: storage)
        migrated.setPanelVisible(true)
        try expect(migrated.lockEnabled && migrated.autoLockPolicy == .fiveMinutes && !migrated.panelCanShowCodes)
    }

    @MainActor
    static func sharedCodeVisibility() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let vault = AuthVault(directory: directory) { _ in key }
        let account = try OTPAccount.uri("otpauth://totp/Synthetic:visibility?secret=JBSWY3DPEHPK3PXP")
        var library = AuthLibrary()
        try library.add([account], to: AuthGroup.frequent.id)
        _ = try vault.save(library, replacing: nil)
        let before = try vault.load()
        let model = AuthModel(vault: vault, authenticate: { _, _ in true })

        try expect(!model.codesRevealed && !model.panelCodesRevealed && !model.settingsCodesRevealed)
        model.toggleCodeVisibility(from: .settings)
        try expect(!model.codesRevealed)
        model.setSettingsVisible(true)
        await model.open()
        model.setPanelVisible(true)
        await model.open(from: .panel)
        try expect(model.settingsCanShowCodes && model.panelCanShowCodes)
        try expect(!model.settingsCodesRevealed && !model.panelCodesRevealed)

        // Either surface updates the shared preference; hidden rendering never exposes
        // the current or next code, including in accessibility values.
        model.toggleCodeVisibility(from: .settings)
        try expect(model.settingsCodesRevealed && model.panelCodesRevealed)
        model.toggleCodeVisibility(from: .panel)
        try expect(!model.settingsCodesRevealed && !model.panelCodesRevealed)
        let now = Date(timeIntervalSince1970: 59)
        let hidden = AuthCodeRow.Display(account, at: now, revealed: model.panelCodesRevealed)
        try expect(!hidden.revealed && !hidden.accessibilityValue.contains(account.code(at: now)))
        model.toggleCodeVisibility(from: .panel)
        try expect(model.settingsCodesRevealed && model.panelCodesRevealed)

        // Closing and reopening either surface retains the choice in this app run.
        model.setPanelVisible(false)
        try expect(model.settingsCodesRevealed && !model.panelCodesRevealed)
        model.setPanelVisible(true)
        try expect(model.panelCodesRevealed)
        model.setSettingsVisible(false)
        try expect(!model.settingsCodesRevealed && model.panelCodesRevealed)
        model.setPanelVisible(false)
        try expect(!model.unlocked && model.accounts.isEmpty && model.codesRevealed)
        model.setSettingsVisible(true)
        await model.open()
        try expect(model.settingsCodesRevealed)
        model.setPanelVisible(true)
        try expect(model.panelCodesRevealed)

        // The display preference never overrides authorization or changes stored data.
        await model.setLockEnabled(true)
        try expect(model.lockEnabled && !model.unlocked && model.accounts.isEmpty)
        try expect(!model.settingsCodesRevealed && !model.panelCodesRevealed && model.codesRevealed)
        model.toggleCodeVisibility(from: .panel)
        try expect(model.codesRevealed)
        await model.open()
        try expect(model.settingsCodesRevealed && model.panelCodesRevealed)
        model.toggleCodeVisibility(from: .panel)
        model.lock()
        try expect(!model.settingsCodesRevealed && !model.panelCodesRevealed)
        await model.open(from: .panel)
        try expect(model.panelCanShowCodes && model.settingsCanShowCodes)
        try expect(!model.panelCodesRevealed && !model.settingsCodesRevealed)
        model.toggleCodeVisibility(from: .settings)
        model.deactivate()
        try expect(!model.codesRevealed && model.accounts.isEmpty)
        try expect(try vault.load().revision == before.revision)
        let restarted = AuthModel(vault: vault)
        try expect(!restarted.codesRevealed)
    }

    static func successFeedback() throws {
        try expect(AuthNotice.defaultDuration == .seconds(1))
        let successes: [AuthNotice.Success] = [
            .copied, .accountSaved, .accountUpdated, .batchDeleted(2),
            .groupMoved("Synthetic group"), .groupCreated, .groupRenamed, .groupDeleted,
            .iconUpdated, .iconAutomaticRestored, .qrImported,
            .imported(read: 5, added: 2), .backupExported
        ]

        var notice = AuthNotice()
        for success in successes {
            notice.show(success)
            guard let first = notice.transientID, let message = notice.message, !message.isEmpty else {
                throw Failed.check(#line)
            }
            notice.show(success)
            guard let latest = notice.transientID, latest != first else { throw Failed.check(#line) }
            notice.expire(first)
            try expect(notice.transientID == latest && notice.message == message)
            notice.expire(latest)
            try expect(notice.transientID == nil && notice.message == nil)
        }

        // Different operations replace rather than queue or restore earlier successes.
        notice.show(.imported(read: 4, added: 1))
        guard let importID = notice.transientID else { throw Failed.check(#line) }
        notice.show(.groupMoved("Synthetic group"))
        guard let moveID = notice.transientID else { throw Failed.check(#line) }
        notice.expire(importID)
        try expect(notice.transientID == moveID && notice.message?.contains("Synthetic group") == true)
        notice.show(.copied)
        guard let copyID = notice.transientID else { throw Failed.check(#line) }
        notice.expire(moveID)
        try expect(notice.transientID == copyID && notice.message == AuthNotice.copyMessage)
        notice.expire(copyID)
        try expect(notice.message == nil)

        // Closing, locking or changing groups discards the notice and its timer.
        notice.show(.accountUpdated)
        guard let oldID = notice.transientID else { throw Failed.check(#line) }
        notice.clear()
        notice.show(.groupCreated)
        let currentID = notice.transientID
        notice.expire(oldID)
        try expect(notice.transientID == currentID)
        notice.clear()
        try expect(notice.transientID == nil && notice.message == nil)
    }

    @MainActor
    static func accountOrdering() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = try OTPAccount.uri("otpauth://totp/Alpha:example?secret=JBSWY3DPEHPK3PXP")
        let b = try OTPAccount.uri("otpauth://totp/Beta:example?secret=JBSWY3DPEHPK3PXP")
        let c = try OTPAccount.uri("otpauth://totp/Cedar:example?secret=JBSWY3DPEHPK3PXP")
        let d = try OTPAccount.uri("otpauth://totp/Dune:example?secret=JBSWY3DPEHPK3PXP")
        var pin = try OTPAccount.uri("otpauth://totp/Pine:example?secret=JBSWY3DPEHPK3PXP")
        pin.pinned = true
        let frequent = AuthGroup.frequent.id
        let other = AuthGroup.infrequent.id

        var library = AuthLibrary()
        try library.add([c, a], to: frequent)
        try library.add([pin, d, b], to: other)
        let storedWithoutOrder = try JSONEncoder().encode(library)
        let prior = try AuthLibrary.decodeVault(storedWithoutOrder)
        try expect(prior.orderedAccounts().map(\.id) == [pin.id, a.id, b.id, c.id, d.id])
        let oldBackup = try AuthTransfer.backup(prior, password: "synthetic-only-pass")
        let oldRestore = try backupLibrary(AuthTransfer.decode(oldBackup, as: .macTools, password: "synthetic-only-pass"))
        try expect(oldRestore.orderedAccounts().map(\.id) == prior.orderedAccounts().map(\.id))

        try expect(library.reorder(c.id, relativeTo: a.id, before: true, within: [a.id, c.id]))
        try expect(library.orderedAccounts().map(\.id) == [pin.id, c.id, b.id, a.id, d.id])
        try expect(library.accounts(in: frequent).map(\.id) == [c.id, a.id])
        try expect(library.reorder(d.id, relativeTo: b.id, before: true, within: [b.id, d.id]))
        try expect(library.orderedAccounts().map(\.id) == [pin.id, c.id, d.id, a.id, b.id])
        try expect(!library.reorder(d.id, relativeTo: pin.id, before: true, within: [d.id, pin.id]))
        try expect(!library.reorder(d.id, relativeTo: b.id, before: true, within: [d.id]))
        try expect(!library.reorder(c.id, relativeTo: c.id, before: false, within: [a.id, c.id]))

        let key = SymmetricKey(size: .bits256)
        let vault = AuthVault(directory: directory) { _ in key }
        _ = try vault.save(library, replacing: nil)
        let model = AuthModel(vault: vault)
        model.setSettingsVisible(true)
        model.setPanelVisible(true)
        await model.open()
        try expect(model.panelAccounts(in: frequent).map(\.id) == [c.id, a.id])
        try expect(model.panelAccounts(in: nil).map(\.id) == [pin.id, c.id, d.id, a.id, b.id])
        guard let token = model.beginDrag(accountID: a.id) else { throw Failed.check(#line) }
        try expect(try model.acceptReorder(token, relativeTo: c.id, before: true, within: [a.id, c.id]))
        try expect(!(try model.acceptReorder(token, relativeTo: c.id, before: false, within: [a.id, c.id])))
        try expect(model.panelAccounts(in: frequent).map(\.id) == [a.id, c.id])
        try expect(model.panelAccounts(in: nil).map(\.id) == [pin.id, a.id, d.id, c.id, b.id])
        let observed = try vault.load().library
        try expect(observed.orderedAccounts().map(\.id) == [pin.id, a.id, d.id, c.id, b.id])

        let backup = try AuthTransfer.backup(observed, password: "synthetic-only-pass")
        let exported = try backupLibrary(AuthTransfer.decode(backup, as: .macTools, password: "synthetic-only-pass"))
        var restored = AuthLibrary()
        try restored.restore(exported)
        try expect(restored.orderedAccounts().map(\.id) == observed.orderedAccounts().map(\.id))
        try expect(restored.accounts(in: frequent).map(\.id) == [a.id, c.id])
        try expect(restored.reorder(c.id, relativeTo: a.id, before: true, within: [a.id, c.id]))
        try restored.restore(exported)
        try expect(restored.accounts.count == 5 && restored.accounts(in: frequent).map(\.id) == [c.id, a.id])
        restored.accounts.removeAll { $0.id == c.id }
        try restored.validate()
        try expect(!restored.orderedAccounts().contains { $0.id == c.id })
        try expect(try restored.move(a.id, to: other))
        try expect(restored.accounts(in: frequent).isEmpty)

        var zones = AuthDropZones()
        zones.rowViewport = CGRect(x: 50, y: 60, width: 100, height: 120)
        zones.rows[c.id] = CGRect(x: 50, y: 100, width: 100, height: 50)
        try expect(zones.slot(at: CGPoint(x: 85, y: 110), eligible: [c.id])?.before == true)
        try expect(zones.slot(at: CGPoint(x: 85, y: 140), eligible: [c.id])?.before == false)
        try expect(zones.slot(at: CGPoint(x: 85, y: 140), eligible: [a.id]) == nil)
        try expect(zones.slot(at: CGPoint(x: 185, y: 140), eligible: [c.id]) == nil)
    }

    @MainActor
    static func batchDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = try OTPAccount.uri("otpauth://totp/Example:first?secret=JBSWY3DPEHPK3PXP")
        let b = try OTPAccount.uri("otpauth://totp/Example:second?secret=JBSWY3DPEHPK3PXP")
        let c = try OTPAccount.uri("otpauth://hotp/Example:third?secret=JBSWY3DPEHPK3PXP&counter=7")
        var library = AuthLibrary()
        let group = try library.createGroup(named: "Office")
        try library.add([a, b], to: AuthGroup.frequent.id)
        try library.add([c], to: group.id)

        var selection = AuthBatchSelection()
        selection.begin()
        selection.selectAll([a.id, b.id, c.id])
        selection.restrict(to: [a.id, c.id])
        selection.restrict(to: [a.id, b.id, c.id])
        try expect(selection.ids == [a.id, c.id])
        selection.set(c.id, selected: false)
        try expect(selection.ids == [a.id])
        selection.end()
        try expect(!selection.isActive && selection.ids.isEmpty)

        let key = SymmetricKey(size: .bits256)
        var failWrite = false
        let vault = AuthVault(directory: directory) { _ in
            if failWrite { throw AuthFailure.storage }
            return key
        }
        _ = try vault.save(library, replacing: nil)
        let model = AuthModel(vault: vault)
        model.setSettingsVisible(true)
        await model.open()
        try expect(model.settingsCanShowCodes)
        try reject { _ = try model.prepareBatchDeletion([a.id, UUID()]) }
        try reject { _ = try model.prepareBatchDeletion([a.id, a.id]) }
        let canceled = try model.prepareBatchDeletion([b.id, a.id])
        try expect(canceled.entries.map(\.account) == ["second", "first"])
        try expect(try vault.load().library == library) // Preparing/reviewing is read-only.

        model.lock()
        await model.open()
        do { try model.deleteBatch(canceled); throw Failed.check(#line) }
        catch AuthFailure.locked {}
        try expect(try vault.load().library == library)

        let stale = try model.prepareBatchDeletion([a.id, b.id])
        try model.update { $0.accounts[0].note = "new local revision" }
        do { try model.deleteBatch(stale); throw Failed.check(#line) }
        catch AuthFailure.changed {}
        try expect(Set(try vault.load().library.accounts.map(\.id)) == [a.id, b.id, c.id])

        let externalPlan = try model.prepareBatchDeletion([a.id, b.id])
        let saved = try vault.load()
        var externallyEdited = saved.library
        externallyEdited.accounts[1].note = "new disk revision"
        _ = try vault.save(externallyEdited, replacing: saved.revision)
        do { try model.deleteBatch(externalPlan); throw Failed.check(#line) }
        catch AuthFailure.changed {}
        try expect(try vault.load().library == externallyEdited)

        model.lock(); await model.open()
        let confirmed = try model.prepareBatchDeletion([a.id, b.id])
        failWrite = true
        defer { failWrite = false }
        do { try model.deleteBatch(confirmed); throw Failed.check(#line) }
        catch AuthFailure.storage {}
        failWrite = false
        try expect(try vault.load().library == externallyEdited && model.library == externallyEdited)
        try model.deleteBatch(confirmed)
        let after = try vault.load().library
        try expect(after.accounts.map(\.id) == [c.id] && after.accounts.first?.counter == 7)
        try expect(after.customGroups == [group] && model.library == after)
        try reject { try model.deleteBatch(confirmed) }

        var notice = AuthNotice()
        notice.show(.batchDeleted(2))
        guard let id = notice.transientID else { throw Failed.check(#line) }
        try expect(notice.message?.contains(authNumber(2)) == true && AuthNotice.defaultDuration == .seconds(1))
        notice.expire(id)
        try expect(notice.message == nil)
    }

    @MainActor
    static func batchMovement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var a = try OTPAccount.uri("otpauth://totp/Alpha:synthetic?secret=JBSWY3DPEHPK3PXP")
        a.pinned = true; a.note = "fixture"; a.tags = ["test"]
        let b = try OTPAccount.uri("otpauth://hotp/Beta:synthetic?secret=JBSWY3DPEHPK3PXP&counter=11")
        let c = try OTPAccount.uri("otpauth://totp/Cedar:synthetic?secret=JBSWY3DPEHPK3PXP")
        var original = try AuthLibrary.migrated([a, b, c])
        let target = try original.createGroup(named: "Target")
        _ = try original.move(a.id, to: target.id)
        _ = original.reorder(c.id, relativeTo: b.id, before: true, within: Set([a.id, b.id, c.id]))
        let order = original.orderedAccounts().map(\.id)
        let key = SymmetricKey(size: .bits256)
        var failWrite = false
        let vault = AuthVault(directory: directory) { _ in
            if failWrite { throw AuthFailure.storage }
            return key
        }
        _ = try vault.save(original, replacing: nil)
        let model = AuthModel(vault: vault)
        model.setSettingsVisible(true)
        await model.open()
        try reject { _ = try model.prepareBatchMove([]) }
        try reject { _ = try model.prepareBatchMove([a.id, UUID()]) }

        // Opening or canceling the picker never changes the vault.
        let before = try vault.load()
        let canceled = try model.prepareBatchMove([a.id, b.id])
        try expect(try vault.load().revision == before.revision)
        model.lock(); await model.open()
        do { _ = try model.moveBatch(canceled, to: .existing(target.id)); throw Failed.check(#line) }
        catch AuthFailure.locked {}
        let stale = try model.prepareBatchMove([a.id, b.id])
        try model.update { $0.accounts[0].note = "updated synthetic metadata" }
        do { _ = try model.moveBatch(stale, to: .existing(target.id)); throw Failed.check(#line) }
        catch AuthFailure.changed {}

        let current = try vault.load().library
        let plan = try model.prepareBatchMove([a.id, b.id])
        try reject { _ = try model.moveBatch(plan, to: .existing(UUID())) }
        try expect(try model.moveBatch(plan, to: .existing(target.id)) == target)
        let moved = try vault.load().library
        try expect(model.library == moved && moved.orderedAccounts().map(\.id) == order)
        for account in current.accounts {
            var expected = account
            if plan.ids.contains(account.id) { expected.groupID = target.id }
            try expect(moved.accounts.first(where: { $0.id == expected.id }) == expected)
        }
        let noOp = try model.prepareBatchMove(plan.ids)
        let movedRevision = try vault.load().revision
        try expect(try model.moveBatch(noOp, to: .existing(target.id)) == nil)
        try expect(try vault.load().revision == movedRevision)

        // A new group and the selected accounts are committed as one operation.
        let create = try model.prepareBatchMove([b.id, c.id])
        try reject { _ = try model.moveBatch(create, to: .newGroup("Target")) }
        failWrite = true
        do { _ = try model.moveBatch(create, to: .newGroup("Atomic group")); throw Failed.check(#line) }
        catch AuthFailure.storage {}
        failWrite = false
        try expect(model.library == moved && (try vault.load().revision) == movedRevision)
        guard let created = try model.moveBatch(create, to: .newGroup("Atomic group")) else { throw Failed.check(#line) }
        let final = try vault.load().library
        try expect(final.group(created.id) == created)
        try expect(Set(final.accounts(in: created.id).map(\.id)) == [b.id, c.id])
        try expect(final.accounts.first(where: { $0.id == b.id })?.counter == 11)
        try expect(final.accounts.first(where: { $0.id == a.id })?.groupID == target.id)
        try expect(final.orderedAccounts().map(\.id) == order)
        try reject { _ = try model.moveBatch(create, to: .newGroup("Stale group")) }

        let external = try model.prepareBatchMove([a.id])
        let saved = try vault.load()
        var changed = saved.library
        changed.accounts[0].note = "external synthetic revision"
        _ = try vault.save(changed, replacing: saved.revision)
        do { _ = try model.moveBatch(external, to: .newGroup("Must not exist")); throw Failed.check(#line) }
        catch AuthFailure.changed {}
        try expect(try vault.load().library == changed)
    }

    static func legacy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var a = try OTPAccount.uri("otpauth://totp/Test:favorite?secret=JBSWY3DPEHPK3PXP")
        a.pinned = true
        let b = try OTPAccount.uri("otpauth://totp/Test:normal?secret=JBSWY3DPEHPK3PXP")
        let clear = try JSONEncoder().encode([a, b])
        let key = SymmetricKey(size: .bits256)
        let file = dir.appendingPathComponent("accounts.v1")
        let legacy = try AES.GCM.seal(clear, using: key).combined!
        try legacy.write(to: file)
        let vault = AuthVault(directory: dir) { _ in key }
        let original = try vault.load()
        try expect(try Data(contentsOf: file) == legacy) // Merely opening never upgrades the file.
        try expect(original.library.accounts.map(\.groupID) == [AuthGroup.frequent.id, AuthGroup.infrequent.id])
        try expect(original.library.accounts.map(\.id) == [a.id, b.id])
        var changed = original.library
        let group = try changed.createGroup(named: "Persistent")
        try changed.move(b.id, to: group.id)
        _ = try vault.save(changed, replacing: original.revision)
        try expect(try vault.load().library == changed)

        let salt = Data(repeating: 42, count: 16)
        let header = Data("MTAUTH01".utf8) + salt
        let password = "synthetic-only-pass"
        let portableKey = try AuthTransfer.derive(password, salt: salt, iterations: 600_000)
        let oldBackup = try AES.GCM.seal(clear, using: portableKey, authenticating: header).combined!
        try expect(try backupLibrary(AuthTransfer.decode(header + oldBackup, as: .macTools, password: password)) == original.library)
    }

    @MainActor
    static func fileTransferLifecycle() async throws {
        actor SuspendedWork {
            private var waiting: CheckedContinuation<Void, Never>?
            private var began: CheckedContinuation<Void, Never>?
            private(set) var observedCancellation = false

            func run() async {
                await withCheckedContinuation { continuation in
                    waiting = continuation
                    began?.resume()
                    began = nil
                }
                observedCancellation = Task.isCancelled
            }

            func waitUntilStarted() async {
                if waiting != nil { return }
                await withCheckedContinuation { began = $0 }
            }

            func release() {
                waiting?.resume()
                waiting = nil
            }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let vault = AuthVault(directory: directory) { _ in key }
        let original = OTPAccount(issuer: "Synthetic Original", account: "demo", secret: Data(repeating: 9, count: 20))
        let incoming = OTPAccount(issuer: "Synthetic Incoming", account: "demo", secret: Data(repeating: 8, count: 20))
        let originalLibrary = try AuthLibrary.migrated([original])
        let revision = try vault.save(originalLibrary, replacing: nil)
        let importURL = directory.appendingPathComponent("synthetic.2fas")
        let exports = directory.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exports.path)
        let destination = exports.appendingPathComponent("test-output.mtauth")
        let group = AuthGroup.infrequent.id

        for kind in 0..<6 {
            let blocker = SuspendedWork()
            let io = AuthFileTransferIO(
                inspectFile: { _, _ in await blocker.run(); return .enteEncrypted },
                readFile: { _, _, _ in await blocker.run(); return .accounts([incoming]) },
                encodeBackup: { _, _ in await blocker.run(); return Data("would be written".utf8) }
            )
            let model = AuthModel(vault: vault, fileIO: io)
            let plugin = AuthenticatorPlugin(model: model)
            model.setSettingsVisible(true)
            await model.open()
            try expect(model.settingsCanShowCodes)
            var notified = false
            let job: Task<Void, Never>?
            switch kind {
            case 0: job = model.importFile(from: importURL, format: .twoFAS, password: "", to: group) { _ in notified = true }
            case 1: job = model.importFile(from: importURL, format: .qrImage, password: "", to: group) { _ in notified = true }
            case 2: job = model.importFile(from: importURL, format: .enteHTML, password: "", to: group) { _ in notified = true }
            case 3: job = model.importFile(from: importURL, format: .enteEncrypted, password: "synthetic", to: group) { _ in notified = true }
            case 4: job = model.inspectFile(from: importURL, source: .ente) { _ in notified = true }
            default: job = model.exportBackup(to: destination, password: "synthetic-only-pass") { _ in notified = true }
            }
            guard let job else { throw Failed.check(#line) }
            await blocker.waitUntilStarted()
            try expect(model.fileTransferID != nil)
            plugin.deactivate(reason: .disabled)
            try expect(model.fileTransferID == nil && !model.settingsCanShowCodes && model.accounts.isEmpty)

            // A reopened settings page must not authorize a stale worker.
            model.setSettingsVisible(true)
            await model.open()
            try expect(model.settingsCanShowCodes)
            await blocker.release()
            await job.value
            let workerWasCancelled = await blocker.observedCancellation
            try expect(workerWasCancelled)
            try expect(!notified && model.accounts.map(\.id) == [original.id])
            try expect(try vault.load().revision == revision)
            try expect(!FileManager.default.fileExists(atPath: destination.path))
        }

        // Positive path against real file parsing and encrypted backup writing.
        let fixture = #"{"schemaVersion":4,"services":[{"name":"Synthetic Example","secret":"JBSWY3DPEHPK3PXP","otp":{"account":"demo@example.invalid","tokenType":"TOTP"}}]}"#
        try Data(fixture.utf8).write(to: importURL)
        let model = AuthModel(vault: vault)
        model.setSettingsVisible(true)
        await model.open()
        let beforeWrongFormat = try vault.load()
        var wrongFormatRejected = false
        guard let wrongJob = model.importFile(from: importURL, format: .otpText, password: "", to: group, completion: {
            if case .failure(let error) = $0 { wrongFormatRejected = (error as? AuthFailure) == .invalid }
        }) else { throw Failed.check(#line) }
        await wrongJob.value
        try expect(wrongFormatRejected && model.library == beforeWrongFormat.library)
        try expect(try vault.load().revision == beforeWrongFormat.revision)

        var counts: AuthImportCounts?
        guard let importJob = model.importFile(from: importURL, format: .twoFAS, password: "", to: group, completion: { counts = try? $0.get() }) else {
            throw Failed.check(#line)
        }
        await importJob.value
        try expect(counts?.read == 1 && counts?.added == 1 && model.accounts.count == 2 && model.fileTransferID == nil)
        try Data("previous backup".utf8).write(to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
        var didExport = false
        guard let exportJob = model.exportBackup(to: destination, password: "synthetic-only-pass", completion: {
            if case .success = $0 { didExport = true }
        }) else { throw Failed.check(#line) }
        await exportJob.value
        try expect(didExport)
        try expect(try permissions(destination) == 0o600 && permissions(exports) == 0o755)
        let restored = try backupLibrary(AuthTransfer.decode(AuthTransfer.read(destination), as: .macTools, password: "synthetic-only-pass"))
        try expect(restored.accounts.map(\.id) == model.accounts.map(\.id))
    }

    static func keychainCompatibility() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Fake all Security calls. The identity and backing store remain the same as older builds.
        var stored: Data?
        var lookupError: OSStatus?
        var additions = 0
        let service = "test-only." + UUID().uuidString
        let account = "fixture-key"
        var compatibleQueries = true
        func check(_ query: [String: Any]) {
            compatibleQueries = compatibleQueries
                && query[kSecAttrService as String] as? String == service
                && query[kSecAttrAccount as String] as? String == account
                && query[kSecUseDataProtectionKeychain as String] as? Bool == false
                && query[kSecAttrSynchronizable as String] as? Bool == false
                && query[kSecAttrAccessible as String] == nil
        }
        let backend = AuthVault.KeychainBackend(lookup: { query in
            check(query)
            if let lookupError { return (lookupError, nil) }
            return stored.map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil)
        }, add: { attributes in
            check(attributes)
            additions += 1
            guard stored == nil, let data = attributes[kSecValueData as String] as? Data else {
                return errSecDuplicateItem
            }
            stored = data
            return errSecSuccess
        })
        let vault = AuthVault(directory: directory) { create in
            try AuthVault.keychain(service: service, account: account, create: create, backend: backend)
        }
        let entry = try OTPAccount.uri("otpauth://totp/Fixture:local?secret=JBSWY3DPEHPK3PXP")
        let library = try AuthLibrary.migrated([entry])
        _ = try vault.save(library, replacing: nil)
        let generated = stored
        try expect(generated?.count == 32 && additions == 1 && compatibleQueries)
        try expect(try vault.load().library == library)
        try expect(stored == generated && additions == 1)
        let file = directory.appendingPathComponent("accounts.v1")

        // Pre-existing encrypted file created with the legacy file-based key.
        let legacy = Data(repeating: 0x5A, count: 32)
        stored = legacy
        let clear = try JSONEncoder().encode([entry])
        let encrypted = try AES.GCM.seal(clear, using: SymmetricKey(data: legacy)).combined!
        try encrypted.write(to: file)
        let opened = try vault.load()
        try expect(opened.library.accounts.map(\.id) == [entry.id])
        try expect(try Data(contentsOf: file) == encrypted && stored == legacy && additions == 1)
        _ = try vault.save(library, replacing: opened.revision)
        try expect(try vault.load().library == library && stored == legacy && additions == 1)
        let saved = try Data(contentsOf: file)
        lookupError = errSecInteractionNotAllowed
        try reject { _ = try vault.load() }
        try reject { _ = try AuthVault.keychain(service: service, account: account, create: true, backend: backend) }
        lookupError = nil
        stored = nil
        try reject { _ = try vault.load() }
        try expect(try Data(contentsOf: file) == saved && additions == 1)
        stored = Data(repeating: 1, count: 31)
        try reject { _ = try AuthVault.keychain(service: service, account: account, create: true, backend: backend) }
        try expect(additions == 1 && compatibleQueries)

        // A concurrent creator owns the winning key; a duplicate insert only reloads it.
        var found = false
        let winning = Data(repeating: 0x7B, count: 32)
        let racing = AuthVault.KeychainBackend(lookup: { _ in
            found ? (errSecSuccess, winning) : (errSecItemNotFound, nil)
        }, add: { _ in
            found = true
            return errSecDuplicateItem
        })
        let winner = try AuthVault.keychain(service: service, account: account, create: true, backend: racing)
        try expect(winner.withUnsafeBytes { Data($0) } == winning)
    }

    @MainActor
    static func clipboardOwnership() async throws {
        // A unique named pasteboard, never the system's general pasteboard.
        let board = NSPasteboard(name: .init("mactools.authenticator.fixture." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        @MainActor final class ExpirationGate {
            var waiting: [CheckedContinuation<Void, Never>] = []
            private var readiness: CheckedContinuation<Void, Never>?
            func delay() async {
                await withCheckedContinuation { continuation in
                    waiting.append(continuation)
                    readiness?.resume()
                    readiness = nil
                }
            }
            func started(_ count: Int) async {
                while waiting.count < count {
                    await withCheckedContinuation { readiness = $0 }
                }
            }
            func expire(_ index: Int) { waiting[index].resume() }
        }
        let gate = ExpirationGate()
        let clipboard = AuthClipboard(pasteboard: board, waitForExpiry: { await gate.delay() })
        guard let first = clipboard.copy("111111") else { throw Failed.check(#line) }
        await gate.started(1)
        guard let second = clipboard.copy("222222") else { throw Failed.check(#line) }
        await gate.started(2)
        gate.expire(0)
        await first.value
        try expect(board.string(forType: .string) == "222222")
        try expect(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        gate.expire(1)
        await second.value
        try expect(board.string(forType: .string) == nil)

        guard let third = clipboard.copy("333333") else { throw Failed.check(#line) }
        await gate.started(3)
        board.clearContents()
        board.setString("clipboard owned by another writer", forType: .string)
        gate.expire(2)
        await third.value
        try expect(board.string(forType: .string) == "clipboard owned by another writer")

        // Exercise the actual model copy path and normal lifecycle callback.
        let entry = try OTPAccount.uri("otpauth://totp/Fixture:copy?secret=JBSWY3DPEHPK3PXP")
        let key = SymmetricKey(size: .bits256)
        let vault = AuthVault(directory: directory) { _ in key }
        _ = try vault.save(AuthLibrary.migrated([entry]), replacing: nil)
        let model = AuthModel(vault: vault, clipboard: AuthClipboard(pasteboard: board))
        let plugin = AuthenticatorPlugin(model: model)
        model.setSettingsVisible(true)
        await model.open()
        try expect(model.copyCode(for: entry.id))
        try expect(board.string(forType: .string) != nil)
        plugin.deactivate(reason: .disabled)
        try expect(board.string(forType: .string) == nil && !model.unlocked)

        model.setSettingsVisible(true)
        await model.open()
        try expect(model.copyCode(for: entry.id))
        board.clearContents()
        board.setString("unrelated fixture text", forType: .string)
        plugin.deactivate(reason: .hostShutdown)
        try expect(board.string(forType: .string) == "unrelated fixture text")
    }

    @MainActor
    static func localizedGroupNames() throws {
        var library = AuthLibrary()
        let group = try library.createGroup(named: "Fixture Work")
        for name in ["All", " all ", "ＦＡＶＯＲＩＴＥＳ", "Other", "All Codes", "全部", " 常用 ", "不常用"] {
            try reject { try library.createGroup(named: name) }
            try reject { try library.renameGroup(group.id, to: name) }
        }
        // XCTest links the core into MacToolsTests, but translations live in the plugin bundle.
        #if AUTH_CHECK_RUNNER
        let bundle = authLocalization.bundle
        #else
        let products = Bundle.main.bundleURL.deletingLastPathComponent()
        let bundle = try XCTUnwrap(Bundle(url: products.appendingPathComponent("Authenticator.bundle")))
        #endif
        let reserved = AuthGroup.reservedNameKeys(in: bundle)
        let languages = ["ar", "de", "en", "es", "fr", "ja", "ko", "pt", "ru", "tr", "zh-Hans", "zh-Hant"]
        for language in languages {
            let url = bundle.url(forResource: language, withExtension: "lproj")
            #if AUTH_CHECK_RUNNER
            // A standalone executable may run without any packaged resources.
            if url == nil { continue }
            #endif
            guard let url, let resources = Bundle(url: url) else { throw Failed.check(#line) }
            for key in ["group.all", "group.favorites", "group.other", "workspace.all"] {
                let label = resources.localizedString(forKey: key, value: "", table: nil)
                try expect(!label.isEmpty && reserved.contains(AuthGroup.nameKey(label)))
                if bundle == authLocalization.bundle {
                    try reject { try library.createGroup(named: " " + label + " ") }
                    try reject { try library.renameGroup(group.id, to: label.uppercased()) }
                }
            }
        }
        let entry = try OTPAccount.uri("otpauth://totp/Fixture:legacy?secret=JBSWY3DPEHPK3PXP")
        try library.add([entry], to: group.id)
        // Simulate a genuine schema-v2 library from before translated names were reserved.
        var encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(library)) as! [String: Any]
        encoded["customGroups"] = [["id": group.id.uuidString, "name": "Favorites"]]
        let legacy = try AuthLibrary.decodeVault(JSONSerialization.data(withJSONObject: encoded))
        try expect(legacy.group(group.id)?.name == "Favorites")
        try expect(legacy.accounts.first?.groupID == group.id)
        let previousLanguage = PluginRuntimeLocalization.preferredLanguages.first
        PluginRuntimeLocalization.source.setPreference("en")
        defer { PluginRuntimeLocalization.source.setPreference(previousLanguage) }
        // The test host may only have fallback strings. Exercise a collision in its active language.
        let conflict = AuthGroup(id: group.id, name: AuthGroup.frequent.displayName)
        try expect(conflict.displayName != conflict.name && conflict.displayName.contains(conflict.name))
        let backup = try AuthTransfer.backup(legacy, password: "synthetic-only-pass")
        let portable = try backupLibrary(AuthTransfer.decode(backup, as: .macTools, password: "synthetic-only-pass"))
        try expect(portable == legacy)
        var restored = AuthLibrary()
        try restored.restore(portable)
        try expect(restored == legacy)
        // A pre-existing local UUID collision must preserve the imported legacy group and its members.
        var collision = try AuthLibrary.decodeVault(JSONEncoder().encode(library))
        var incoming = portable
        let newEntry = try OTPAccount.uri("otpauth://totp/Fixture:legacy-new?secret=JBSWY3DPEHPK3PXP")
        try incoming.add([newEntry], to: group.id)
        try collision.restore(incoming)
        try expect(collision.customGroups.count == 2)
        guard let importedGroup = collision.customGroups.first(where: { $0.name == "Favorites" }) else {
            throw Failed.check(#line)
        }
        try expect(importedGroup.id != group.id)
        try expect(collision.accounts.first(where: { $0.id == entry.id })?.groupID == group.id)
        try expect(collision.accounts.first(where: { $0.id == newEntry.id })?.groupID == importedGroup.id)
        try restored.renameGroup(group.id, to: "Personal Fixtures")
        try expect(restored.accounts.first?.groupID == group.id)
    }

    static func persistence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let a = try OTPAccount.uri("otpauth://totp/Test:synthetic-account?secret=JBSWY3DPEHPK3PXP")
        let k = SymmetricKey(size: .bits256)
        let vault = AuthVault(directory: dir) { _ in k }
        let initial = try vault.load()
        try expect(initial.revision == nil && initial.library.accounts.isEmpty)
        let library = try AuthLibrary.migrated([a])
        let revision = try vault.save(library, replacing: nil)
        let file = dir.appendingPathComponent("accounts.v1")
        try expect(try permissions(dir) == 0o700 && permissions(file) == 0o600)
        let sealed = try Data(contentsOf: file)
        try expect(sealed.range(of: Data("synthetic-account".utf8)) == nil)
        // Opening a legacy vault should repair its permissions without re-encrypting it.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try expect(try vault.load().library == library)
        try expect(try permissions(dir) == 0o700 && permissions(file) == 0o600)
        try reject { _ = try vault.save(AuthLibrary(), replacing: nil) }
        let missingKey = AuthVault(directory: dir) { _ in throw AuthFailure.storage }
        try reject { _ = try missingKey.load() }
        try expect(try Data(contentsOf: file) == sealed)
        var bad = sealed; bad[bad.count - 1] ^= 1; try bad.write(to: file)
        try reject { _ = try vault.load() }
        try reject { _ = try vault.save(AuthLibrary(), replacing: revision) }
        try expect(try Data(contentsOf: file) == bad)
    }
}

#if AUTH_CHECK_RUNNER
@main enum AuthenticatorChecks {
    @MainActor
    static func main() async throws {
        try Checks.vectors(); try Checks.migration(); try await Checks.twoFASBin(); try await Checks.enteFormats(); try Checks.persistence(); try Checks.keychainCompatibility(); try await Checks.clipboardOwnership(); try Checks.localizedGroupNames(); try Checks.groupLifecycle(); try Checks.legacy(); try Checks.successFeedback(); try await Checks.batchDeletion(); try await Checks.batchMovement(); try await Checks.accountOrdering(); try await Checks.fileTransferLifecycle(); try Checks.featurePanel(); try Checks.groupSubtitle(); try Checks.autoLock(); try Checks.codePreview(); try await Checks.optionalLock(); try await Checks.sharedCodeVisibility(); try await Checks.publicIcons(); try await Checks.colorIconPriority()
        try await Checks.downloadedIcons()
        print("PASS: OTP and QR vectors, Ente HTML and encrypted JSON interoperability, group lifecycle and drag tickets, backup restore, legacy migration, vault failure handling and Keychain compatibility, clipboard ownership and lifecycle, translated group names, copy feedback, scoped atomic batch deletion and movement, drag ordering and restoration, cancelled and successful file transfers, panel defaults, group subtitle display, next-code rollover, optional lock policy, shared code visibility, offline icon caches and brand fallback.")
    }
}
#else
final class AuthenticatorTests: XCTestCase {
    func testTimeBasedPreviewRollsOverWithoutAdvancingHOTP() throws { try Checks.codePreview() }
    func testPublicIconCatalogSupportsOfflineCacheAndSafeLocalMatching() async throws { try await Checks.publicIcons() }
    @MainActor func testDownloadedColorIconsTakePriorityAndFallBackOffline() async throws { try await Checks.downloadedIcons() }
    @MainActor func testBundledBrandColorsTakePriorityAndMissingBrandsFallBack() async throws { try await Checks.colorIconPriority() }
    func testKnownVectorsAndURIValidation() throws { try Checks.vectors() }
    func testProtectedMigrationAndBackup() throws { try Checks.migration() }
    @MainActor func testEncrypted2FASBinaryBackupInteroperability() async throws { try await Checks.twoFASBin() }
    @MainActor func testDeactivateCancelsPrivateFileTransfers() async throws { try await Checks.fileTransferLifecycle() }
    @MainActor func testEnteHTMLAndEncryptedBackupInteroperability() async throws { try await Checks.enteFormats() }
    func testKeychainCompatibilityPreservesExistingKeysAndFiles() throws { try Checks.keychainCompatibility() }
    @MainActor func testClipboardOwnershipAndPluginDeactivation() async throws { try await Checks.clipboardOwnership() }
    @MainActor func testTranslatedGroupNamesAndLegacyRestoration() throws { try Checks.localizedGroupNames() }
    func testVaultPreservesDataOnFailure() throws { try Checks.persistence() }
    func testGroupSubtitleHidesOnlyTagsThatDuplicateTheDisplayedGroup() throws { try Checks.groupSubtitle() }
    func testGroupLifecycleAndDragTickets() throws { try Checks.groupLifecycle() }
    func testLegacyVaultAndPortableBackup() throws { try Checks.legacy() }
    func testAllCompletionNoticesExpireAndNeverRestorePreviousFeedback() throws { try Checks.successFeedback() }
    @MainActor func testAccountOrderingPersistsWithoutMovingOutOfScope() async throws { try await Checks.accountOrdering() }
    @MainActor func testBatchDeleteHonorsScopeAndVaultRevisions() async throws { try await Checks.batchDeletion() }
    @MainActor func testBatchMoveCommitsAllSelectedAccountsAndNewGroupAtomically() async throws { try await Checks.batchMovement() }
    @MainActor func testFeaturePanelDefaultsToFrequentAndHidesLockedCodes() throws { try Checks.featurePanel() }
    @MainActor func testOptionalLockDefaultsOffAndRequiresApprovalToDisable() async throws { try await Checks.optionalLock() }
    @MainActor func testCodeVisibilityIsSharedWithoutGrantingAccessOrChangingVault() async throws { try await Checks.sharedCodeVisibility() }
    @MainActor func testAutoLockBoundsExpiration() throws { try Checks.autoLock() }
}
#endif
