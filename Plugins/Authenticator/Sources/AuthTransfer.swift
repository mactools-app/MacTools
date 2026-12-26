import CommonCrypto
import CryptoKit
import Foundation

/// Import existing credentials with their supplied password. Export is deliberately
/// password-protected; this plugin never writes a plaintext seed list.
enum AuthTransfer {
    static let limit = 8 * 1024 * 1024
    static let magic = Data("MTAUTH02".utf8)
    static let legacyMagic = Data("MTAUTH01".utf8)
    private static let rounds: UInt32 = 600_000

    static func read(_ url: URL, maximumBytes: Int = limit) throws -> Data {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        guard try h.seekToEnd() <= UInt64(maximumBytes) else { throw AuthFailure.tooLarge }
        try h.seek(toOffset: 0)
        let data = try h.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw AuthFailure.tooLarge }
        return data
    }

    static func derive(_ password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        guard !password.isEmpty, password.utf8.count <= 4096, !salt.isEmpty else { throw AuthFailure.password }
        var key = [UInt8](repeating: 0, count: 32)
        defer { _ = key.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let status = password.utf8CString.withUnsafeBufferPointer { p in
            salt.withUnsafeBytes { s in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.baseAddress, p.count - 1,
                    s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &key, 32)
            }
        }
        guard status == kCCSuccess else { throw AuthFailure.unavailable }
        return SymmetricKey(data: key)
    }

    static func backup(_ library: AuthLibrary, password: String) throws -> Data {
        guard password.count >= 12 else { throw AuthFailure.password }
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let header = magic + salt
        try library.validate()
        guard library.canExport else { throw AuthFailure.empty }
        let data = try JSONEncoder().encode(library)
        guard data.count + header.count + 28 <= limit else { throw AuthFailure.tooLarge }
        let key = try derive(password, salt: salt, iterations: rounds)
        guard let sealed = try AES.GCM.seal(data, using: key, authenticating: header).combined else { throw AuthFailure.unavailable }
        return header + sealed
    }

    enum Import: Sendable {
        case backup(AuthLibrary)
        case accounts([OTPAccount])

        var count: Int {
            switch self { case .backup(let library): library.accounts.count; case .accounts(let accounts): accounts.count }
        }
    }

    static func decode(_ data: Data, as format: AuthImportFormat, password: String = "") throws -> Import {
        guard data.count <= format.maximumFileBytes else { throw AuthFailure.tooLarge }
        switch format {
        case .macTools:
            guard data.starts(with: magic) || data.starts(with: legacyMagic) else { throw AuthFailure.invalid }
            let n = magic.count + 16
            guard data.count > n + 28 else { throw AuthFailure.invalid }
            let key = try derive(password, salt: data.subdata(in: magic.count..<n), iterations: rounds)
            let clear: Data
            do {
                let envelope = try AES.GCM.SealedBox(combined: data.dropFirst(n))
                clear = try AES.GCM.open(envelope, using: key, authenticating: data.prefix(n))
            } catch { throw AuthFailure.password }
            do { return .backup(try AuthLibrary.decodeVault(clear)) }
            catch let problem as AuthFailure { throw problem }
            catch { throw AuthFailure.invalid }
        case .otpText:
            return .accounts(try decodeOTPText(data))
        case .enteHTML:
            return .accounts(try AuthEnteHTML.decode(data))
        case .enteEncrypted:
            return .accounts(try AuthEnteEncrypted.decode(data, password: password))
        case .qrImage:
            return .accounts(try AuthQR.decode(data))
        case .twoFAS, .twoFASEncrypted:
            return try decodeTwoFAS(data, encrypted: format == .twoFASEncrypted, password: password)
        }
    }

    /// Inspect only the local container before showing the format-specific confirmation.
    static func inspectFile(_ url: URL, source: AuthImportSource) throws -> AuthImportFormat {
        switch source {
        case .twoFAS:
            let data = try read(url)
            try Task.checkCancellation()
            let root = try readTwoFAS(data)
            if let encrypted = root.servicesEncrypted {
                _ = try TwoFASEnvelope(encrypted)
                return .twoFASEncrypted
            }
            guard root.reference == nil, root.services != nil else { throw AuthFailure.invalid }
            return .twoFAS
        case .ente:
            return try inspectEnteFile(url)
        case .macTools:
            return .macTools
        case .qrImage:
            return .qrImage
        }
    }

    /// Determine Ente's export format from bounded local content, not its filename.
    /// Decoding and authentication still take place when the user confirms the import.
    private static func inspectEnteFile(_ url: URL) throws -> AuthImportFormat {
        let data = try read(url, maximumBytes: AuthEnteHTML.limit)
        try Task.checkCancellation()
        let contents = data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data
        let first = contents.first { $0 != 9 && $0 != 10 && $0 != 13 && $0 != 32 }
        switch first {
        case 0x7b: // JSON object: do not confuse a 2FAS export with an Ente backup.
            try AuthEnteEncrypted.validateEnvelope(data)
            return .enteEncrypted
        case 0x3c: // HTML markup: the inert HTML/QR decoder validates all entries on confirmation.
            return .enteHTML
        default:
            _ = try otpText(data)
            return .otpText
        }
    }

    private static func otpText(_ data: Data) throws -> String {
        guard data.count <= limit else { throw AuthFailure.tooLarge }
        guard let text = String(data: data, encoding: .utf8),
              text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("otpauth://")
        else { throw AuthFailure.invalid }
        return text
    }

    static func decodeOTPText(_ data: Data) throws -> [OTPAccount] {
        let text = try otpText(data)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.count <= 2000 else { throw AuthFailure.tooLarge }
        return try OTPAccount.batch(lines.map(OTPAccount.uri))
    }

    private static func readTwoFAS(_ data: Data) throws -> TwoFAS {
        let root: TwoFAS
        do { root = try JSONDecoder().decode(TwoFAS.self, from: data) } catch { throw AuthFailure.invalid }
        guard [3, 4].contains(root.schemaVersion) else { throw AuthFailure.version }
        return root
    }

    private struct TwoFASEnvelope {
        let content: Data
        let salt: Data
        let nonce: Data

        init(_ encoded: String) throws {
            let parts = encoded.components(separatedBy: ":")
            // Official 2FAS Android backups use 256-byte salts. Earlier files
            // and interoperable exporters can use shorter salts.
            guard parts.count == 3, let content = Data(base64Encoded: parts[0]), content.count >= 16,
                  let salt = Data(base64Encoded: parts[1]), (1...256).contains(salt.count),
                  let nonce = Data(base64Encoded: parts[2]), nonce.count == 12 else { throw AuthFailure.invalid }
            self.content = content
            self.salt = salt
            self.nonce = nonce
        }
    }

    private static func decodeTwoFAS(_ data: Data, encrypted: Bool, password: String) throws -> Import {
        let root = try readTwoFAS(data)
        let services: [TwoFAS.Service]
        if encrypted {
            guard let encoded = root.servicesEncrypted else { throw AuthFailure.invalid }
            let envelope = try TwoFASEnvelope(encoded)
            let key = try derive(password, salt: envelope.salt, iterations: 10_000)
            do {
                let clear = try AES.GCM.open(.init(nonce: .init(data: envelope.nonce), ciphertext: envelope.content.dropLast(16),
                                                  tag: envelope.content.suffix(16)), using: key)
                services = try JSONDecoder().decode([TwoFAS.Service].self, from: clear)
            } catch { throw AuthFailure.password }
        } else {
            guard root.servicesEncrypted == nil, root.reference == nil, let values = root.services else { throw AuthFailure.invalid }
            services = values
        }
        guard services.count <= 2000 else { throw AuthFailure.tooLarge }
        let groups = (root.groups ?? []).reduce(into: [String:String]()) { $0[$1.id] = $1.name }
        return .accounts(try OTPAccount.batch(services.map { service in
            let otp = service.otp
            let raw = (otp.tokenType ?? "TOTP").lowercased()
            guard let kind = OTPKind(rawValue: raw), let algorithm = OTPAlgorithm(rawValue: (otp.algorithm ?? "SHA1").uppercased()) else { throw AuthFailure.invalid }
            let linked = otp.source?.lowercased() == "link" ? otp.link.flatMap { try? OTPAccount.uri($0) } : nil
            return try OTPAccount(issuer: [service.name, otp.issuer, linked?.issuer].compactMap { $0 }.first { !$0.isEmpty } ?? "",
                account: [otp.account, otp.label, linked?.account].compactMap { $0 }.first { !$0.isEmpty } ?? "",
                secret: OTPAccount.base32(service.secret), kind: kind, algorithm: algorithm,
                digits: otp.digits ?? (kind == .steam ? 5 : 6), period: otp.period ?? 30, counter: otp.counter ?? 0,
                tags: service.groupId.flatMap { groups[$0] }.map { [$0] } ?? [])
        }))
    }

    private struct TwoFAS: Decodable {
        struct Group: Decodable { let id: String; let name: String }
        struct OTP: Decodable {
            let tokenType, algorithm, issuer, account, label, source, link: String?
            let digits, period: Int?
            let counter: UInt64?
        }
        struct Service: Decodable { let name, groupId: String?; let secret: String; let otp: OTP }
        let schemaVersion: Int
        let groups: [Group]?
        let services: [Service]?
        let servicesEncrypted, reference: String?
    }
}
