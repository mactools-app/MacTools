import AuthenticatorSodium
import Foundation

/// Ente Auth's v1 password-encrypted JSON contains exactly one authenticated
/// libsodium XChaCha20-Poly1305 secretstream record of UTF-8 otpauth lines.
enum AuthEnteEncrypted {
    private struct Backup: Decodable {
        let version: Int
        let kdfParams: Parameters
        let encryptedData: String
        let encryptionNonce: String
    }

    private struct Parameters: Decodable {
        let memLimit: UInt64
        let opsLimit: UInt64
        let salt: String
    }

    // Genuine Ente sensitive exports use 1 GiB × 4, 256 MiB × 16,
    // or fewer bytes with proportionally more iterations. Bound untrusted KDF costs.
    private static let maximumMemory: UInt64 = 1_073_741_824
    private static let maximumWork = maximumMemory * 4
    private static let maximumOperations: UInt64 = 1024
    private static let derivationLock = NSLock()

    private static func readEnvelope(_ data: Data) throws -> Backup {
        guard data.count <= AuthTransfer.limit else { throw AuthFailure.tooLarge }
        let backup: Backup
        do { backup = try JSONDecoder().decode(Backup.self, from: data) }
        catch { throw AuthFailure.invalid }
        guard backup.version == 1 else { throw AuthFailure.version }
        let params = backup.kdfParams
        guard params.memLimit >= 8192, params.memLimit % 1024 == 0, params.opsLimit > 0 else {
            throw AuthFailure.invalid
        }
        guard params.memLimit <= maximumMemory, params.opsLimit <= maximumOperations,
              params.opsLimit <= maximumWork / params.memLimit else { throw AuthFailure.tooLarge }
        return backup
    }

    /// Verify the Ente JSON structure without requesting or deriving a password.
    static func validateEnvelope(_ data: Data) throws {
        _ = try readEnvelope(data)
    }

    static func decode(_ data: Data, password: String) throws -> [OTPAccount] {
        let backup = try readEnvelope(data)
        let params = backup.kdfParams
        guard let salt = Data(base64Encoded: params.salt), salt.count == Int(crypto_pwhash_saltbytes()),
              let header = Data(base64Encoded: backup.encryptionNonce),
              header.count == Int(crypto_secretstream_xchacha20poly1305_headerbytes()),
              let ciphertext = Data(base64Encoded: backup.encryptedData),
              ciphertext.count > Int(crypto_secretstream_xchacha20poly1305_abytes())
        else { throw AuthFailure.invalid }
        guard !password.isEmpty, password.utf8.count <= 4096 else { throw AuthFailure.password }

        // Do not run multiple memory-intensive KDFs concurrently if a canceled importer is reopened.
        return try derivationLock.withLock {
            try Task.checkCancellation()
            guard sodium_init() >= 0 else { throw AuthFailure.unavailable }
            var passwordBytes = Array(password.utf8)
            var key = Data(count: Int(crypto_secretstream_xchacha20poly1305_keybytes()))
            defer {
                passwordBytes.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) }
                key.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) }
            }
            let derived = key.withUnsafeMutableBytes { output in
                passwordBytes.withUnsafeBytes { input in
                    salt.withUnsafeBytes { saltBytes in
                        crypto_pwhash(output.bindMemory(to: UInt8.self).baseAddress!, UInt64(output.count),
                                      input.bindMemory(to: CChar.self).baseAddress!, UInt64(input.count),
                                      saltBytes.bindMemory(to: UInt8.self).baseAddress!, params.opsLimit,
                                      Int(params.memLimit), crypto_pwhash_alg_argon2id13())
                    }
                }
            }
            guard derived == 0 else { throw AuthFailure.unavailable }
            try Task.checkCancellation()
            var state = crypto_secretstream_xchacha20poly1305_state()
            defer { withUnsafeMutableBytes(of: &state) { sodium_memzero($0.baseAddress, $0.count) } }
            let initialized = header.withUnsafeBytes { headerBytes in
                key.withUnsafeBytes { keyBytes in
                    crypto_secretstream_xchacha20poly1305_init_pull(
                        &state, headerBytes.bindMemory(to: UInt8.self).baseAddress!,
                        keyBytes.bindMemory(to: UInt8.self).baseAddress!
                    )
                }
            }
            guard initialized == 0 else { throw AuthFailure.password }

            var plaintext = Data(count: ciphertext.count - Int(crypto_secretstream_xchacha20poly1305_abytes()))
            defer { plaintext.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) } }
            var count: UInt64 = 0
            var tag: UInt8 = 0
            let opened = plaintext.withUnsafeMutableBytes { output in
                ciphertext.withUnsafeBytes { input in
                    crypto_secretstream_xchacha20poly1305_pull(
                        &state, output.bindMemory(to: UInt8.self).baseAddress!, &count, &tag,
                        input.bindMemory(to: UInt8.self).baseAddress!, UInt64(input.count), nil, 0
                    )
                }
            }
            // Older Ente exports may mark the one complete record as MESSAGE instead of FINAL.
            // Both must authenticate the complete ciphertext; no truncated or extra records are accepted.
            guard opened == 0, count == UInt64(plaintext.count),
                  tag == crypto_secretstream_xchacha20poly1305_tag_final()
                    || tag == crypto_secretstream_xchacha20poly1305_tag_message()
            else { throw AuthFailure.password }
            try Task.checkCancellation()
            return try AuthTransfer.decodeOTPText(plaintext)
        }
    }
}
