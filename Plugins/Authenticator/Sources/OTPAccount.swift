import CryptoKit
import Foundation

enum AuthFailure: LocalizedError, Equatable {
    case invalid, version, locked, password, storage, changed, tooLarge, empty, unavailable, groupName, duplicateGroup

    var errorDescription: String? {
        switch self {
        case .invalid: authLocalization.string("error.invalid", defaultValue: "格式或验证码参数不受支持。没有更改数据。")
        case .version: authLocalization.string("error.version", defaultValue: "不支持这个备份版本。")
        case .locked: authLocalization.string("error.locked", defaultValue: "请先打开验证器。")
        case .password: authLocalization.string("error.password", defaultValue: "密码错误或文件损坏。没有导入任何账户。")
        case .storage: authLocalization.string("error.storage", defaultValue: "无法读取或保存保险库。请检查钥匙串和文件权限；原始数据已保留。")
        case .changed: authLocalization.string("error.changed", defaultValue: "保险库已更改。请重新打开后重试。")
        case .tooLarge: authLocalization.string("error.tooLarge", defaultValue: "文件或账户数量超过上限。")
        case .empty: authLocalization.string("error.empty", defaultValue: "没有发现可导入的账户。")
        case .unavailable: authLocalization.string("error.unavailable", defaultValue: "此操作不可用。")
        case .groupName: authLocalization.string("error.groupName", defaultValue: "请输入较短的组名，不能有换行或控制字符。")
        case .duplicateGroup: authLocalization.string("error.duplicateGroup", defaultValue: "这个组名已存在。")
        }
    }
}

enum OTPKind: String, Codable, CaseIterable, Sendable { case totp, hotp, steam }
enum OTPAlgorithm: String, Codable, CaseIterable, Sendable { case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512" }

struct OTPAccount: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var issuer: String
    var account: String
    var secret: Data
    var kind: OTPKind = .totp
    var algorithm: OTPAlgorithm = .sha1
    var digits: Int = 6
    var period: Int = 30
    var counter: UInt64 = 0
    var tags: [String] = []
    var pinned = false
    var note: String? = nil
    var groupID: UUID? = nil
    var customIcon: AuthAccountIcon? = nil

    func validate() throws {
        guard !secret.isEmpty, secret.count <= 1024, (!issuer.isEmpty || !account.isEmpty),
              issuer.utf8.count <= 512, account.utf8.count <= 512, tags.count <= 64, (note?.utf8.count ?? 0) <= 4096,
              tags.allSatisfy({ $0.utf8.count <= 256 }), (1...3600).contains(period),
              kind == .steam ? (algorithm == .sha1 && digits == 5 && period == 30) : (6...8).contains(digits)
        else { throw AuthFailure.invalid }
        try customIcon?.validate()
    }

    func code(at date: Date) -> String {
        let factor = kind == .hotp ? counter : UInt64(max(0, date.timeIntervalSince1970) / Double(period))
        let bytes = withUnsafeBytes(of: factor.bigEndian) { Data($0) }
        let key = SymmetricKey(data: secret)
        let digest: [UInt8]
        switch algorithm {
        case .sha1: digest = Array(HMAC<Insecure.SHA1>.authenticationCode(for: bytes, using: key))
        case .sha256: digest = Array(HMAC<SHA256>.authenticationCode(for: bytes, using: key))
        case .sha512: digest = Array(HMAC<SHA512>.authenticationCode(for: bytes, using: key))
        }
        let offset = Int(digest[digest.count - 1] & 15)
        var number = digest[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } & 0x7fffffff
        if kind == .steam {
            let alphabet = Array("23456789BCDFGHJKMNPQRTVWXY")
            return String((0..<5).map { _ in defer { number /= 26 }; return alphabet[Int(number % 26)] })
        }
        let modulus = (0..<digits).reduce(UInt32(1)) { value, _ in value * 10 }
        let text = String(number % modulus)
        return String(repeating: "0", count: digits - text.count) + text
    }

    /// Only clock-based codes can be previewed without advancing a counter.
    func nextCode(after date: Date) -> String? {
        guard kind != .hotp else { return nil }
        let elapsed = max(0, date.timeIntervalSince1970)
        let boundary = (floor(elapsed / Double(period)) + 1) * Double(period)
        return code(at: Date(timeIntervalSince1970: boundary))
    }

    func secondsRemaining(at date: Date) -> Int {
        period - Int(max(0, date.timeIntervalSince1970)) % period
    }

    static func groupedCode(_ code: String) -> String {
        guard code.count >= 6 else { return code }
        let split = code.index(code.startIndex, offsetBy: code.count / 2)
        return String(code[..<split]) + " " + String(code[split...])
    }

    var title: String { issuer.isEmpty ? account : issuer }

    // A restored HOTP counter can advance an existing account but never rewind it.
    func sameCredential(as other: Self) -> Bool {
        issuer == other.issuer && account == other.account && secret == other.secret &&
        kind == other.kind && algorithm == other.algorithm && digits == other.digits && period == other.period
    }

    static func batch(_ values: [Self]) throws -> [Self] {
        guard !values.isEmpty else { throw AuthFailure.empty }
        guard values.count <= 2000 else { throw AuthFailure.tooLarge }
        for value in values { try value.validate() }
        return values
    }

    static func base32(_ input: String) throws -> Data {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        let encoded = input.filter { !$0.isWhitespace }.uppercased()
        let groups = encoded.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = groups.first, !first.isEmpty, first.utf8.count <= 1640,
              [0,2,4,5,7].contains(first.utf8.count % 8),
              groups.count == 1 || (groups[1].allSatisfy({ $0 == "=" }) && encoded.count % 8 == 0 && encoded.count - first.count < 8)
        else { throw AuthFailure.invalid }
        var buffer = 0, bits = 0
        var data = Data()
        for character in first.utf8 {
            guard let index = alphabet.firstIndex(of: character) else { throw AuthFailure.invalid }
            buffer = (buffer << 5) | index; bits += 5
            if bits >= 8 {
                bits -= 8; data.append(UInt8(buffer >> bits)); buffer &= (1 << bits) - 1
            }
        }
        guard buffer == 0, !data.isEmpty else { throw AuthFailure.invalid }
        return data
    }

    static func uri(_ text: String) throws -> Self {
        guard let u = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              u.scheme?.lowercased() == "otpauth", let host = u.host?.lowercased(),
              let kind = OTPKind(rawValue: host), u.user == nil, u.password == nil, u.port == nil,
              u.path.hasPrefix("/"), u.path.count > 1 else { throw AuthFailure.invalid }
        var q = [String:String]()
        for item in u.queryItems ?? [] {
            let key = item.name.lowercased()
            guard q[key] == nil, let value = item.value else { throw AuthFailure.invalid }
            q[key] = value
        }
        let parts = u.path.dropFirst().split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let issuer = q["issuer"] ?? (parts.count == 2 ? parts[0] : "")
        let shape = q["encoder"]?.lowercased() == "steam" || (issuer.lowercased() == "steam" && q["digits"] == "5") ? OTPKind.steam : kind
        guard let algorithm = OTPAlgorithm(rawValue: (q["algorithm"] ?? "SHA1").uppercased()),
              let digits = Int(q["digits"] ?? (shape == .steam ? "5" : "6")), let period = Int(q["period"] ?? "30"),
              let counter = UInt64(q["counter"] ?? (shape == .hotp ? "" : "0")) else { throw AuthFailure.invalid }
        var value = try Self(issuer: issuer, account: parts.last ?? "", secret: base32(q["secret"] ?? ""),
                             kind: shape, algorithm: algorithm, digits: digits, period: period, counter: counter)
        if let raw = q["codedisplay"] {
            struct Display: Decodable { let pinned: Bool?; let tags: [String]?; let note: String?; let trashed: Bool? }
            guard let display = try? JSONDecoder().decode(Display.self, from: Data(raw.utf8)), display.trashed != true
            else { throw AuthFailure.invalid }
            value.pinned = display.pinned ?? false; value.tags = display.tags ?? []; value.note = display.note
        }
        try value.validate(); return value
    }
}
