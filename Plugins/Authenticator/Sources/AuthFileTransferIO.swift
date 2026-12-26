import Foundation

/// Private file operations are prepared off the main actor and committed by the authorized model.
struct AuthFileTransferIO: Sendable {
    let inspectFile: @Sendable (URL, AuthImportSource) async throws -> AuthImportFormat
    let readFile: @Sendable (URL, AuthImportFormat, String) async throws -> AuthTransfer.Import
    let encodeBackup: @Sendable (AuthLibrary, String) async throws -> Data

    static let live = Self(
        inspectFile: { try AuthTransfer.inspectFile($0, source: $1) },
        readFile: { url, format, password in
            let bytes = try AuthTransfer.read(url, maximumBytes: format.maximumFileBytes)
            try Task.checkCancellation()
            return try AuthTransfer.decode(bytes, as: format, password: password)
        },
        encodeBackup: { library, password in try AuthTransfer.backup(library, password: password) }
    )
}

struct AuthImportCounts {
    let read: Int
    let added: Int
}
