import AppKit

/// Owns only the current clipboard write, never the contents placed there by another app.
@MainActor
final class AuthClipboard {
    private let pasteboard: NSPasteboard?
    private let waitForExpiry: @MainActor () async throws -> Void
    private var pending: (id: UUID, board: NSPasteboard, changeCount: Int)?
    private var expirationTask: Task<Void, Never>?

    init(
        pasteboard: NSPasteboard? = nil,
        waitForExpiry: @escaping @MainActor () async throws -> Void = {
            try await Task.sleep(for: .seconds(30))
        }
    ) {
        self.pasteboard = pasteboard
        self.waitForExpiry = waitForExpiry
    }

    @discardableResult
    func copy(_ code: String) -> Task<Void, Never>? {
        let item = NSPasteboardItem()
        guard item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")),
              item.setString(code, forType: .string) else { return nil }

        let board = pasteboard ?? .general
        expirationTask?.cancel()
        expirationTask = nil
        pending = nil
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else { return nil }

        let id = UUID()
        pending = (id, board, board.changeCount)
        let wait = waitForExpiry
        let task = Task { @MainActor [weak self] in
            do {
                try await wait()
                try Task.checkCancellation()
            } catch { return }
            guard let self, self.pending?.id == id else { return }
            self.clearOwnedContents()
        }
        expirationTask = task
        return task
    }

    /// Called synchronously on normal deactivation, including host termination.
    func clearOwnedContents() {
        expirationTask?.cancel()
        expirationTask = nil
        guard let owned = pending else { return }
        pending = nil
        if owned.board.changeCount == owned.changeCount {
            owned.board.clearContents()
        }
    }
}
