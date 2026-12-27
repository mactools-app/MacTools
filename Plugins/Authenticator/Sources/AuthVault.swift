import CryptoKit
import Darwin
import Foundation
import Security

struct AuthVault {
    let directory: URL?
    let fetchKey: (_ create: Bool) throws -> SymmetricKey

    struct Snapshot { let library: AuthLibrary; let revision: Data? }

    // The host pre-creates the directory, and older vaults can have more permissive modes.
    private static func secureIfPresent(_ url: URL, isDirectory: Bool) throws -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return false }
        guard fd >= 0 else { throw AuthFailure.storage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == (isDirectory ? S_IFDIR : S_IFREG),
              isDirectory || info.st_nlink == 1 else { throw AuthFailure.storage }
        let mode: mode_t = isDirectory ? 0o700 : 0o600
        if info.st_mode & 0o7777 != mode, fchmod(fd, mode) != 0 { throw AuthFailure.storage }
        return true
    }

    private func contents() throws -> Data? {
        guard let directory, directory.isFileURL else { throw AuthFailure.storage }
        let file = directory.appendingPathComponent("accounts.v1")
        guard try Self.secureIfPresent(directory, isDirectory: true),
              try Self.secureIfPresent(file, isDirectory: false) else { return nil }
        return try AuthTransfer.read(file)
    }

    func load() throws -> Snapshot {
        guard let data = try contents() else { return Snapshot(library: AuthLibrary(), revision: nil) }
        let clear = try AES.GCM.open(.init(combined: data), using: fetchKey(false))
        return Snapshot(library: try AuthLibrary.decodeVault(clear), revision: Data(SHA256.hash(data: data)))
    }

    func save(_ library: AuthLibrary, replacing revision: Data?) throws -> Data {
        guard let directory, directory.isFileURL else { throw AuthFailure.storage }
        try library.validate()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try contents().map({ Data(SHA256.hash(data: $0)) }) == revision else { throw AuthFailure.changed }
        let clear = try JSONEncoder().encode(library)
        guard clear.count + 28 <= AuthTransfer.limit else { throw AuthFailure.tooLarge }
        guard let sealed = try AES.GCM.seal(clear, using: fetchKey(revision == nil)).combined else { throw AuthFailure.storage }
        try Self.writePrivateFile(sealed, to: directory.appendingPathComponent("accounts.v1"))
        return Data(SHA256.hash(data: sealed))
    }

    // Stage encrypted data privately from the first byte, even in a shared export directory.
    static func writePrivateFile(_ data: Data, to url: URL) throws {
        guard url.isFileURL else { throw AuthFailure.storage }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AuthFailure.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else { throw AuthFailure.storage }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    struct KeychainBackend {
        var lookup: ([String: Any]) -> (OSStatus, Data?)
        var add: ([String: Any]) -> OSStatus

        static var system: Self {
            Self(lookup: { query in
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                return (status, result as? Data)
            }, add: { attributes in
                SecItemAdd(attributes as CFDictionary, nil)
            })
        }
    }

    static func keychain(service: String, account: String, create: Bool, backend: KeychainBackend = .system) throws -> SymmetricKey {
        // Match the host's private-data Keychain lookup and deletion, preserving existing
        // entries. File-based items use macOS Keychain ACLs, not Data Protection accessibility.
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: false,
        ]
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, bytes) = backend.lookup(query)
        if status == errSecSuccess {
            guard let bytes, bytes.count == 32 else { throw AuthFailure.storage }
            return SymmetricKey(data: bytes)
        }
        guard create, status == errSecItemNotFound else { throw AuthFailure.storage }
        let fresh = SymmetricKey(size: .bits256)
        var insert = base
        insert[kSecValueData as String] = fresh.withUnsafeBytes { Data($0) }
        switch backend.add(insert) {
        case errSecSuccess: return fresh
        case errSecDuplicateItem:
            // A concurrent initializer may have saved the correct key first.
            return try keychain(service: service, account: account, create: false, backend: backend)
        default: throw AuthFailure.storage
        }
    }
}

enum AuthMerge {
    /// Append or merge identically labelled credentials. Do not overwrite a rotated secret.
    static func imported(_ incoming: [OTPAccount], into existing: [OTPAccount]) throws -> [OTPAccount] {
        var result = existing
        for var candidate in try OTPAccount.batch(incoming) {
            if let i = result.firstIndex(where: { $0.sameCredential(as: candidate) }) {
                if candidate.kind == .hotp { result[i].counter = max(result[i].counter, candidate.counter) }
                result[i].pinned = result[i].pinned || candidate.pinned
                if result[i].note?.isEmpty != false { result[i].note = candidate.note }
                for tag in candidate.tags where !result[i].tags.contains(tag) { result[i].tags.append(tag) }
            } else {
                if result.contains(where: { $0.id == candidate.id }) { candidate.id = UUID() }
                result.append(candidate)
            }
        }
        return try OTPAccount.batch(result)
    }
}
