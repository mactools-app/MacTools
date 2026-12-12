import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import MacToolsPluginKit

struct ClipboardPrivateCopyLease: Codable, Equatable, Sendable {
    let baselineChangeCount: Int
    let expiresAt: Date
}

@MainActor
final class PluginStorageClipboardPrivateCopyLeaseStore {
    private static let storageKey = "private-copy-suppression-lease"
    private static let maximumRestoredDuration: TimeInterval = 30

    private let storage: PluginStorage
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(storage: PluginStorage) {
        self.storage = storage
    }

    func load(now: Date = Date()) -> ClipboardPrivateCopyLease? {
        guard let data = storage.data(forKey: Self.storageKey),
              let lease = try? decoder.decode(ClipboardPrivateCopyLease.self, from: data),
              lease.expiresAt > now,
              lease.expiresAt.timeIntervalSince(now) <= Self.maximumRestoredDuration else {
            clear()
            return nil
        }
        return lease
    }

    func save(baselineChangeCount: Int, expiresAt: Date) {
        guard let data = try? encoder.encode(ClipboardPrivateCopyLease(
            baselineChangeCount: baselineChangeCount,
            expiresAt: expiresAt
        )) else {
            clear()
            return
        }
        storage.set(data, forKey: Self.storageKey)
    }

    func clear() {
        storage.removeObject(forKey: Self.storageKey)
    }
}

@MainActor
protocol ClipboardCopyCommandSending {
    /// Calls `beforeSending` immediately before posting Command-C so capture suppression can be
    /// armed without covering the time spent waiting for the shortcut's modifiers to be released.
    func sendCopyCommand(
        to processIdentifier: pid_t,
        beforeSending: () -> Bool
    ) async -> Bool
}

@MainActor
protocol ClipboardPasteCommandSending {
    func sendPasteCommand(to processIdentifier: pid_t, beforeSending: () -> Bool) async -> Bool
}

extension ClipboardPasteCommandSending {
    func sendPasteCommand(to destination: ClipboardPasteDestination, beforeSending: () -> Bool) async -> Bool {
        await sendPasteCommand(to: destination.processIdentifier) {
            beforeSending() && destination.isCurrent
        }
    }
}

@MainActor
struct SystemClipboardCopyCommandSender: ClipboardCopyCommandSending {
    func sendCopyCommand(
        to processIdentifier: pid_t,
        beforeSending: () -> Bool
    ) async -> Bool {
        await waitForModifierKeysToClear()

        guard !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier,
              AXIsProcessTrusted(),
              let source = CGEventSource(stateID: .combinedSessionState),
              let keyDown = CGEvent(
                  keyboardEventSource: source,
                  virtualKey: CGKeyCode(kVK_ANSI_C),
                  keyDown: true
              ),
              let keyUp = CGEvent(
                  keyboardEventSource: source,
                  virtualKey: CGKeyCode(kVK_ANSI_C),
                  keyDown: false
              ) else {
            return false
        }

        guard beforeSending(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier else {
            return false
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.postToPid(processIdentifier)
        keyUp.postToPid(processIdentifier)
        // Do not let a rapid sequential-paste request replace the pasteboard payload before the
        // destination application has handled the synthetic Command-V event.
        try? await Task.sleep(for: .milliseconds(120))
        return !Task.isCancelled
    }

    private func waitForModifierKeysToClear() async {
        let trackedModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let deadline = Date().addingTimeInterval(0.3)

        while Date() < deadline {
            let current = CGEventSource.flagsState(.combinedSessionState)
            if current.intersection(trackedModifiers).isEmpty {
                return
            }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
    }
}

/// Keep the target app fixed while letting it paste into its currently focused field.
@MainActor
struct ClipboardPasteDestination {
    let processIdentifier: pid_t
    private let frontmostProcessIdentifier: () -> pid_t?

    init(
        processIdentifier: pid_t,
        frontmostProcessIdentifier: @escaping () -> pid_t? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
    ) {
        self.processIdentifier = processIdentifier
        self.frontmostProcessIdentifier = frontmostProcessIdentifier
    }

    var isCurrent: Bool {
        !Task.isCancelled && frontmostProcessIdentifier() == processIdentifier
    }

    func restoreIfNeeded(activate: () -> Bool) async -> Bool {
        if isCurrent { return true }
        // Only hand focus back if MacTools took it. Never activate over another app.
        let host = ProcessInfo.processInfo.processIdentifier
        guard !Task.isCancelled, frontmostProcessIdentifier() == host, activate() else { return false }

        let deadline = ContinuousClock.now + .milliseconds(400)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            let current = frontmostProcessIdentifier()
            if current == processIdentifier { return true }
            guard current == host else { return false }
            do { try await Task.sleep(for: .milliseconds(8)) } catch { return false }
        }
        return false
    }
}

@MainActor
struct SystemClipboardPasteCommandSender: ClipboardPasteCommandSending {
    private static let trackedModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    func sendPasteCommand(to processIdentifier: pid_t, beforeSending: () -> Bool) async -> Bool {
        let isFrontmost = { NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier }
        guard await Self.waitForModifierRelease(isFrontmost: isFrontmost),
              AXIsProcessTrusted(),
              let source = CGEventSource(stateID: .combinedSessionState),
              let keyDown = CGEvent(
                  keyboardEventSource: source,
                  virtualKey: CGKeyCode(kVK_ANSI_V),
                  keyDown: true
              ),
              let keyUp = CGEvent(
                  keyboardEventSource: source,
                  virtualKey: CGKeyCode(kVK_ANSI_V),
                  keyDown: false
              ) else {
            return false
        }

        // No suspension between the caller's ownership check and event dispatch.
        guard beforeSending(), !Task.isCancelled, isFrontmost(),
              CGEventSource.flagsState(.combinedSessionState).intersection(Self.trackedModifiers).isEmpty else {
            return false
        }
        keyDown.setIntegerValueField(.eventSourceUserData, value: SystemClipboardSnippetReplacementAccess.syntheticEventMarker)
        keyUp.setIntegerValueField(.eventSourceUserData, value: SystemClipboardSnippetReplacementAccess.syntheticEventMarker)
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.postToPid(processIdentifier)
        keyUp.postToPid(processIdentifier)
        return true
    }

    static func waitForModifierRelease(
        isFrontmost: () -> Bool,
        flags: () -> CGEventFlags = { CGEventSource.flagsState(.combinedSessionState) }
    ) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !flags().intersection(trackedModifiers).isEmpty {
            guard !Task.isCancelled, isFrontmost(), ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(8)) } catch { return false }
        }
        return !Task.isCancelled && isFrontmost()
    }
}

enum ClipboardHistoryAccessibilityCheck {
    static func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    static func requestTrust(prompt: Bool) -> Bool {
        guard prompt else { return AXIsProcessTrusted() }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}
