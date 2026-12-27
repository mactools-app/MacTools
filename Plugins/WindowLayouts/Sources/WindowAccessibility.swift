import AppKit
import ApplicationServices
import Foundation
import MacToolsPluginKit

final class AccessibilityWindowHandle: @unchecked Sendable {
    let identity: WindowIdentity
    let bundleIdentifier: String?
    let title: String
    let windowNumber: UInt32?
    let canMove: Bool
    let canResize: Bool
    let canToggleFullScreen: Bool
    let isFullScreen: Bool
    let element: AXUIElement?
    let hostWindow: NSWindow?

    init(
        identity: WindowIdentity,
        bundleIdentifier: String? = nil,
        title: String = "",
        windowNumber: UInt32? = nil,
        canMove: Bool,
        canResize: Bool,
        canToggleFullScreen: Bool = false,
        isFullScreen: Bool = false,
        element: AXUIElement? = nil,
        hostWindow: NSWindow? = nil
    ) {
        self.identity = identity
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        self.windowNumber = windowNumber
        self.canMove = canMove
        self.canResize = canResize
        self.canToggleFullScreen = canToggleFullScreen
        self.isFullScreen = isFullScreen
        self.element = element
        self.hostWindow = hostWindow
    }
}

@MainActor
protocol FocusedWindowResolving {
    func resolveFocusedWindow() async throws -> AccessibilityWindowHandle
}

@MainActor
protocol WindowFrameReading {
    func frame(of window: AccessibilityWindowHandle) async throws -> CGRect
    func isValid(_ window: AccessibilityWindowHandle) async -> Bool
}

enum WindowFrameWriteResult: Equatable, Sendable {
    case success
    case resizedDespiteUnsupported(CGSize)
}

@MainActor
protocol WindowFrameWriting {
    @discardableResult
    func setFrame(
        _ frame: CGRect,
        of window: AccessibilityWindowHandle,
        resize: Bool
    ) async throws -> WindowFrameWriteResult

    /// Writes a frame during a continuous pointer gesture. Returning `false` means the
    /// target application was temporarily busy and the caller should coalesce and retry.
    func setFrameInteractively(
        _ frame: CGRect,
        of window: AccessibilityWindowHandle,
        resize: Bool
    ) async throws -> Bool
}

extension WindowFrameWriting {
    func setFrameInteractively(
        _ frame: CGRect,
        of window: AccessibilityWindowHandle,
        resize: Bool
    ) async throws -> Bool {
        try await setFrame(frame, of: window, resize: resize)
        return true
    }
}

@MainActor
protocol WindowFullScreenWriting {
    func setFullScreen(_ isFullScreen: Bool, for window: AccessibilityWindowHandle) async throws
}

struct ExternalFocusedWindowTarget: Sendable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let preferredWindowNumber: Int?
    let pointerLocation: CGPoint?

    init(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        preferredWindowNumber: Int?,
        pointerLocation: CGPoint? = nil
    ) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.preferredWindowNumber = preferredWindowNumber
        self.pointerLocation = pointerLocation
    }
}

func firstCancellableMatch<Element>(
    in elements: [Element],
    where predicate: (Element) -> Bool
) throws -> Element? {
    for element in elements {
        try Task.checkCancellation()
        if predicate(element) {
            return element
        }
    }
    return nil
}

protocol ExternalWindowResolving: Sendable {
    func resolveFocusedWindow(
        target: ExternalFocusedWindowTarget
    ) async throws -> AccessibilityWindowHandle
}

actor WindowAccessibilityWorker: ExternalWindowResolving {
    private let messagingTimeout: Float

    init(messagingTimeout: Float = 0.25) {
        self.messagingTimeout = messagingTimeout
    }

    func resolveFocusedWindow(
        target: ExternalFocusedWindowTarget
    ) throws -> AccessibilityWindowHandle {
        try Task.checkCancellation()
        // In-process Accessibility can synchronously invoke AppKit on this actor's
        // executor. Host windows must be resolved through the main-actor AppKit path.
        guard target.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            throw WindowLayoutError.windowUnavailable
        }
        let applicationElement = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, messagingTimeout)
        let resolvedWindow = try resolveWindow(applicationElement, target: target)
        try Task.checkCancellation()
        guard let window = resolvedWindow else {
            throw WindowLayoutError.noFocusedWindow
        }
        AXUIElementSetMessagingTimeout(window, messagingTimeout)

        let isFullScreen = copyBooleanAttribute(window, "AXFullScreen") == true
            || copyStringAttribute(window, kAXSubroleAttribute) == "AXFullScreenWindow"

        guard hasAttribute(window, kAXPositionAttribute),
              hasAttribute(window, kAXSizeAttribute) else {
            throw WindowLayoutError.windowUnavailable
        }

        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(window, &processIdentifier) == .success,
              processIdentifier == target.processIdentifier else {
            throw WindowLayoutError.windowUnavailable
        }
        let windowNumber = Self.windowNumber(of: window)
        let token = windowNumber.map { "window-number:\($0)" }
            ?? "ax-hash:\(CFHash(window))"

        try Task.checkCancellation()
        return AccessibilityWindowHandle(
            identity: WindowIdentity(
                processIdentifier: processIdentifier,
                token: token
            ),
            bundleIdentifier: target.bundleIdentifier,
            title: copyStringAttribute(window, kAXTitleAttribute) ?? "",
            windowNumber: windowNumber,
            canMove: isAttributeSettable(window, kAXPositionAttribute),
            canResize: isAttributeSettable(window, kAXSizeAttribute),
            canToggleFullScreen: isAttributeSettable(window, "AXFullScreen"),
            isFullScreen: isFullScreen,
            element: window
        )
    }

    func frame(of window: AccessibilityWindowHandle) throws -> CGRect {
        try Task.checkCancellation()
        let element = try externalElement(for: window)
        let position = try pointAttribute(element, kAXPositionAttribute)
        let size = try sizeAttribute(element, kAXSizeAttribute)
        guard size.width > 0, size.height > 0 else {
            throw WindowLayoutError.frameReadFailed
        }
        try Task.checkCancellation()
        return CGRect(origin: position, size: size)
    }

    func isValid(_ window: AccessibilityWindowHandle) -> Bool {
        guard let element = window.element else { return false }
        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(element, &processIdentifier) == .success,
              processIdentifier == window.identity.processIdentifier else {
            return false
        }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(
            element,
            kAXRoleAttribute as CFString,
            &value
        ) == .success
    }

    /// Read compositor geometry without sending synchronous Accessibility messages
    /// to the app that is currently processing a drag. Full eligibility is checked
    /// separately before tracking and again before any release-time write.
    func centeredGuideTrackingSnapshot(_ window: AccessibilityWindowHandle) throws -> WindowCenteredGuideSnapshot {
        guard let number = window.windowNumber,
              let entries = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]],
              let entry = entries.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == number }),
              (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == window.identity.processIdentifier,
              (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
              let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds), WindowCenteredGuidePolicy.valid(frame)
        else { throw WindowLayoutError.windowUnavailable }
        return WindowCenteredGuideSnapshot(frame: frame)
    }

    func centeredGuideSnapshot(_ window: AccessibilityWindowHandle) throws -> WindowCenteredGuideSnapshot {
        try Task.checkCancellation()
        guard AXIsProcessTrusted(),
              window.identity.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            throw WindowLayoutError.windowUnavailable
        }
        let element = try externalElement(for: window)
        let application = AXUIElementCreateApplication(window.identity.processIdentifier)
        AXUIElementSetMessagingTimeout(application, messagingTimeout)
        // Batch window state so a drag sample does not make a separate IPC round trip
        // for every attribute. Missing or malformed required state still fails closed.
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXMinimizedAttribute,
                          "AXFullScreen", kAXPositionAttribute, kAXSizeAttribute]
        var rawValues: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &rawValues) == .success,
              let values = rawValues as? [AnyObject], values.count == attributes.count,
              let role = values[0] as? String, let subrole = values[1] as? String,
              CFGetTypeID(values[2]) == CFBooleanGetTypeID(),
              let hidden = copyBooleanAttribute(application, kAXHiddenAttribute),
              CFGetTypeID(values[4]) == AXValueGetTypeID(),
              CFGetTypeID(values[5]) == AXValueGetTypeID() else {
            throw WindowLayoutError.windowUnavailable
        }
        let fullScreen: Bool
        if CFGetTypeID(values[3]) == CFBooleanGetTypeID() {
            fullScreen = (values[3] as! Bool) || subrole == "AXFullScreenWindow"
        } else {
            guard CFGetTypeID(values[3]) == AXValueGetTypeID() else { throw WindowLayoutError.windowUnavailable }
            var error = AXError.success
            guard AXValueGetValue(values[3] as! AXValue, .axError, &error), error == .attributeUnsupported else {
                throw WindowLayoutError.windowUnavailable
            }
            fullScreen = subrole == "AXFullScreenWindow"
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(values[4] as! AXValue, .cgPoint, &position),
              AXValueGetValue(values[5] as! AXValue, .cgSize, &size) else {
            throw WindowLayoutError.frameReadFailed
        }
        return WindowCenteredGuideSnapshot(
            frame: CGRect(origin: position, size: size), isFullScreen: fullScreen,
            isMinimized: values[2] as! Bool, isHidden: hidden,
            canMove: isAttributeSettable(element, kAXPositionAttribute),
            isStandardWindow: role == kAXWindowRole && subrole == kAXStandardWindowSubrole
        )
    }

    func snapCenteredGuide(
        _ window: AccessibilityWindowHandle,
        expected: CGRect,
        target: CGRect,
        usableFrame: CGRect
    ) throws {
        // Revalidate inside the worker immediately before the only write. A queued
        // release must not move a resized, replaced, hidden or newly full-screen target.
        let snapshot = try centeredGuideSnapshot(window)
        guard WindowCenteredGuidePolicy.canReleaseSnap(
            snapshot: snapshot, expected: expected, target: target, usableFrame: usableFrame
        ) else { return }
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { return }
        // One position write only: no resize, retry, activation, or fallback target.
        try setPoint(target.origin, on: externalElement(for: window))
    }

    @discardableResult
    func setFrame(
        _ frame: CGRect,
        of window: AccessibilityWindowHandle,
        resize: Bool,
        preserveEnhancedUI: Bool = true
    ) throws -> WindowFrameWriteResult {
        try Task.checkCancellation()
        let element = try externalElement(for: window)
        guard window.canMove else {
            throw WindowLayoutError.windowCannotMove
        }
        if resize, !window.canResize {
            throw WindowLayoutError.windowCannotResize
        }

        guard resize else {
            let originalPosition = try pointAttribute(element, kAXPositionAttribute)
            try Task.checkCancellation()
            try WindowFrameWriteTransaction.applyPosition(
                originalPosition: originalPosition,
                targetPosition: frame.origin,
                setPosition: { [self] in
                    try Task.checkCancellation()
                    try setPoint($0, on: element)
                },
                readPosition: { [self] in
                    try Task.checkCancellation()
                    return try pointAttribute(element, kAXPositionAttribute)
                }
            )
            return .success
        }

        let originalFrame = CGRect(
            origin: try pointAttribute(element, kAXPositionAttribute),
            size: try sizeAttribute(element, kAXSizeAttribute)
        )
        try Task.checkCancellation()
        guard isValid(window) else { throw WindowLayoutError.windowUnavailable }
        let application = AXUIElementCreateApplication(window.identity.processIdentifier)
        AXUIElementSetMessagingTimeout(application, messagingTimeout)
        return try WindowEnhancedUIFrameGuard.perform(
            preserveEnhancedUI: preserveEnhancedUI,
            readEnabled: {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(
                    application, "AXEnhancedUserInterface" as CFString, &value
                ) == .success, let value, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                    return nil
                }
                return (value as! CFBoolean) == kCFBooleanTrue
            },
            setEnabled: { enabled in
                AXUIElementSetAttributeValue(
                    application,
                    "AXEnhancedUserInterface" as CFString,
                    enabled ? kCFBooleanTrue : kCFBooleanFalse
                ) == .success
            }
        ) {
            try WindowFrameWriteTransaction.apply(
                originalFrame: originalFrame,
                targetFrame: frame,
                setPosition: { [self] in
                    try Task.checkCancellation()
                    try setPoint($0, on: element)
                },
                setSize: { [self] in
                    try Task.checkCancellation()
                    return try setSize($0, on: element)
                },
                readFrame: { [self] in
                    try Task.checkCancellation()
                    return CGRect(
                        origin: try pointAttribute(element, kAXPositionAttribute),
                        size: try sizeAttribute(element, kAXSizeAttribute)
                    )
                }
            )
        }
    }

    func setFrameInteractively(
        _ frame: CGRect,
        of window: AccessibilityWindowHandle,
        resize: Bool,
        preserveEnhancedUI: Bool = true
    ) throws -> Bool {
        try Task.checkCancellation()
        let element = try externalElement(for: window)
        guard window.canMove else {
            throw WindowLayoutError.windowCannotMove
        }
        guard !resize else {
            try setFrame(frame, of: window, resize: true, preserveEnhancedUI: preserveEnhancedUI)
            return true
        }

        var point = frame.origin
        guard let value = AXValueCreate(.cgPoint, &point) else {
            throw WindowLayoutError.frameWriteFailed
        }
        let result = AXUIElementSetAttributeValue(
            element,
            kAXPositionAttribute as CFString,
            value
        )
        if result == .cannotComplete {
            return false
        }
        guard result == .success else {
            throw mappedError(result, fallback: .windowCannotMove)
        }
        return true
    }

    func setFullScreen(
        _ isFullScreen: Bool,
        for window: AccessibilityWindowHandle
    ) throws {
        try Task.checkCancellation()
        let element = try externalElement(for: window)
        guard window.canToggleFullScreen else {
            throw WindowLayoutError.fullScreenUnsupported
        }
        let result = AXUIElementSetAttributeValue(
            element,
            "AXFullScreen" as CFString,
            isFullScreen as CFBoolean
        )
        guard result == .success else {
            throw mappedError(result, fallback: .fullScreenUnsupported)
        }
    }

    private func externalElement(for window: AccessibilityWindowHandle) throws -> AXUIElement {
        guard window.hostWindow == nil, let element = window.element else {
            throw WindowLayoutError.windowUnavailable
        }
        return element
    }

    private func copyWindowAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func resolveWindow(
        _ application: AXUIElement,
        target: ExternalFocusedWindowTarget
    ) throws -> AXUIElement? {
        // A captured identity is authoritative. Never replace it with whichever
        // application happens to be under the pointer when this async work runs.
        if let preferredWindowNumber = target.preferredWindowNumber {
            return try copyWindow(application, matching: preferredWindowNumber)
        }
        if let pointerLocation = target.pointerLocation,
           let window = try copyWindow(at: pointerLocation, processIdentifier: target.processIdentifier) {
            return window
        }
        return copyWindowAttribute(application, kAXFocusedWindowAttribute)
            ?? copyWindowAttribute(application, kAXMainWindowAttribute)
    }

    private func copyWindow(
        at location: CGPoint,
        processIdentifier: pid_t
    ) throws -> AXUIElement? {
        try Task.checkCancellation()
        let applicationElement = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, messagingTimeout)
        var element: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(
            applicationElement,
            Float(location.x),
            Float(location.y),
            &element
        )
        guard result == .success, let element else {
            return nil
        }
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        guard let window = try windowContaining(element) else {
            return nil
        }
        var resolvedProcessIdentifier: pid_t = 0
        guard AXUIElementGetPid(window, &resolvedProcessIdentifier) == .success,
              resolvedProcessIdentifier == processIdentifier else {
            return nil
        }
        return window
    }

    private func windowContaining(_ element: AXUIElement) throws -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<12 {
            try Task.checkCancellation()
            guard let currentElement = current else { return nil }
            AXUIElementSetMessagingTimeout(currentElement, messagingTimeout)
            if copyStringAttribute(currentElement, kAXRoleAttribute) == kAXWindowRole {
                return currentElement
            }
            if let window = copyWindowAttribute(currentElement, kAXWindowAttribute) {
                return window
            }
            current = copyWindowAttribute(currentElement, kAXParentAttribute)
        }
        return nil
    }

    private func copyWindow(
        _ application: AXUIElement,
        matching windowNumber: Int
    ) throws -> AXUIElement? {
        guard windowNumber > 0 else { return nil }
        try Task.checkCancellation()
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            application,
            kAXWindowsAttribute as CFString,
            &value
        ) == .success,
              let windows = value as? [AXUIElement] else {
            return nil
        }
        return try firstCancellableMatch(in: windows) { window in
            AXUIElementSetMessagingTimeout(window, messagingTimeout)
            return Self.windowNumber(of: window).map(Int.init) == windowNumber
        }
    }

    // Match the optional read-only AX-to-CG bridge used by Window Switcher.
    // Some apps (including Telegram) omit the AXWindowNumber attribute.
    private typealias WindowNumberLookup = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let windowNumberLookup: WindowNumberLookup? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: WindowNumberLookup.self)
    }()

    static func windowNumber(of window: AXUIElement) -> CGWindowID? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &value) == .success,
              value as? String == kAXWindowRole else { return nil }
        if AXUIElementCopyAttributeValue(window, "AXWindowNumber" as CFString, &value) == .success,
           let number = value as? NSNumber, number.uint32Value > 0 { return number.uint32Value }
        guard let lookup = windowNumberLookup else { return nil }
        var number: CGWindowID = 0
        guard lookup(window, &number) == .success, number > 0 else { return nil }
        return number
    }

    private func hasAttribute(_ element: AXUIElement, _ attribute: String) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
            && value != nil
    }

    private func copyBooleanAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? Bool
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func copyNumberAttribute(_ element: AXUIElement, _ attribute: String) -> NSNumber? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? NSNumber
    }

    private func isAttributeSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var isSettable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(
            element,
            attribute as CFString,
            &isSettable
        ) == .success && isSettable.boolValue
    }

    private func pointAttribute(_ element: AXUIElement, _ attribute: String) throws -> CGPoint {
        let value = try accessibilityValue(element, attribute: attribute)
        var point = CGPoint.zero
        guard AXValueGetType(value) == .cgPoint,
              AXValueGetValue(value, .cgPoint, &point) else {
            throw WindowLayoutError.frameReadFailed
        }
        return point
    }

    private func sizeAttribute(_ element: AXUIElement, _ attribute: String) throws -> CGSize {
        let value = try accessibilityValue(element, attribute: attribute)
        var size = CGSize.zero
        guard AXValueGetType(value) == .cgSize,
              AXValueGetValue(value, .cgSize, &size) else {
            throw WindowLayoutError.frameReadFailed
        }
        return size
    }

    private func accessibilityValue(_ element: AXUIElement, attribute: String) throws -> AXValue {
        var rawValue: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue)
        guard result == .success, let rawValue else {
            throw mappedError(result, fallback: .frameReadFailed)
        }
        guard CFGetTypeID(rawValue) == AXValueGetTypeID() else {
            throw WindowLayoutError.frameReadFailed
        }
        return (rawValue as! AXValue)
    }

    private func setPoint(_ point: CGPoint, on element: AXUIElement) throws {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else {
            throw WindowLayoutError.frameWriteFailed
        }
        let result = AXUIElementSetAttributeValue(
            element,
            kAXPositionAttribute as CFString,
            value
        )
        guard result == .success else {
            throw mappedError(result, fallback: .windowCannotMove)
        }
    }

    private func setSize(
        _ size: CGSize,
        on element: AXUIElement
    ) throws -> WindowFrameWriteTransaction.SizeWrite {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else {
            throw WindowLayoutError.frameWriteFailed
        }
        let result = AXUIElementSetAttributeValue(
            element,
            kAXSizeAttribute as CFString,
            value
        )
        if result == .attributeUnsupported {
            try Task.checkCancellation()
            return .unsupported(observed: try sizeAttribute(element, kAXSizeAttribute))
        }
        guard result == .success else {
            throw mappedError(result, fallback: .windowCannotResize)
        }
        return .success
    }

    private func mappedError(_ error: AXError, fallback: WindowLayoutError) -> WindowLayoutError {
        switch error {
        case .apiDisabled:
            .accessibilityRequired
        case .invalidUIElement, .cannotComplete, .noValue:
            .windowUnavailable
        default:
            fallback
        }
    }
}

@MainActor
final class SystemFocusedWindowResolver: FocusedWindowResolving {
    private let accessibilityTrusted: @MainActor @Sendable () -> Bool
    private let frontmostTarget: @MainActor @Sendable () -> PluginFocusedWindowTarget?
    private let hostWindow: @MainActor @Sendable (Int) -> NSWindow?
    private let worker: WindowAccessibilityWorker

    init(
        accessibilityTrusted: @escaping @MainActor @Sendable () -> Bool = AXIsProcessTrusted,
        frontmostTarget: @escaping @MainActor @Sendable () -> PluginFocusedWindowTarget? = {
            guard let application = NSWorkspace.shared.frontmostApplication else { return nil }
            return PluginFocusedWindowTarget(application: application)
        },
        hostWindow: @escaping @MainActor @Sendable (Int) -> NSWindow? = { windowNumber in
            NSApp.windows.first(where: {
                $0.windowNumber == windowNumber && $0.isVisible
            })
        },
        messagingTimeout: Float = 0.25,
        worker: WindowAccessibilityWorker? = nil
    ) {
        self.accessibilityTrusted = accessibilityTrusted
        self.frontmostTarget = frontmostTarget
        self.hostWindow = hostWindow
        self.worker = worker ?? WindowAccessibilityWorker(messagingTimeout: messagingTimeout)
    }

    func resolveFocusedWindow() async throws -> AccessibilityWindowHandle {
        guard accessibilityTrusted() else {
            throw WindowLayoutError.accessibilityRequired
        }
        guard let target = frontmostTarget(), !target.application.isTerminated else {
            throw WindowLayoutError.noFocusedWindow
        }
        let application = target.application
        if application.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            guard let preferredWindowNumber = target.preferredWindowNumber,
                  preferredWindowNumber > 0,
                  let window = hostWindow(preferredWindowNumber),
                  window.windowNumber == preferredWindowNumber,
                  window.isVisible
            else {
                throw WindowLayoutError.noFocusedWindow
            }
            return AccessibilityWindowHandle(
                identity: WindowIdentity(
                    processIdentifier: application.processIdentifier,
                    token: "window-number:\(preferredWindowNumber)"
                ),
                bundleIdentifier: application.bundleIdentifier,
                title: window.title,
                windowNumber: UInt32(exactly: preferredWindowNumber),
                canMove: window.isMovable,
                canResize: window.styleMask.contains(.resizable),
                canToggleFullScreen: window.styleMask.contains(.titled)
                    && window.styleMask.contains(.resizable),
                isFullScreen: window.styleMask.contains(.fullScreen),
                hostWindow: window
            )
        }

        return try await worker.resolveFocusedWindow(target: ExternalFocusedWindowTarget(
            processIdentifier: application.processIdentifier,
            bundleIdentifier: application.bundleIdentifier,
            preferredWindowNumber: target.preferredWindowNumber
        ))
    }
}

@MainActor
final class AccessibilityWindowFrameAdapter: WindowFrameReading, WindowFrameWriting, WindowFullScreenWriting {
    private let worker: WindowAccessibilityWorker

    init(
        messagingTimeout: Float = 0.25,
        worker: WindowAccessibilityWorker? = nil
    ) {
        self.worker = worker ?? WindowAccessibilityWorker(messagingTimeout: messagingTimeout)
    }

    func frame(of window: AccessibilityWindowHandle) async throws -> CGRect {
        if let hostWindow = window.hostWindow {
            guard isValidHostWindow(hostWindow, for: window),
                  let anchorMaximumY = WindowCoordinateSpace.anchorMaximumY(in: NSScreen.screens)
            else {
                throw WindowLayoutError.windowUnavailable
            }
            let frame = WindowCoordinateSpace.accessibilityRect(
                hostWindow.frame,
                anchorMaximumY: anchorMaximumY
            )
            guard frame.width > 0, frame.height > 0 else {
                throw WindowLayoutError.frameReadFailed
            }
            return frame
        }
        return try await worker.frame(of: window)
    }

    func isValid(_ window: AccessibilityWindowHandle) async -> Bool {
        if let hostWindow = window.hostWindow {
            return isValidHostWindow(hostWindow, for: window)
        }
        return await worker.isValid(window)
    }

    @discardableResult
    func setFrame(
        _ frame: CGRect,
        of window: AccessibilityWindowHandle,
        resize: Bool
    ) async throws -> WindowFrameWriteResult {
        if let hostWindow = window.hostWindow {
            guard isValidHostWindow(hostWindow, for: window),
                  let anchorMaximumY = WindowCoordinateSpace.anchorMaximumY(in: NSScreen.screens)
            else {
                throw WindowLayoutError.windowUnavailable
            }
            guard window.canMove else {
                throw WindowLayoutError.windowCannotMove
            }
            if resize, !window.canResize {
                throw WindowLayoutError.windowCannotResize
            }
            let appKitFrame = WindowCoordinateSpace.appKitRect(
                frame,
                anchorMaximumY: anchorMaximumY
            )
            if resize {
                hostWindow.setFrame(appKitFrame, display: true)
            } else {
                hostWindow.setFrameOrigin(appKitFrame.origin)
            }
            return .success
        }
        return try await worker.setFrame(
            frame, of: window, resize: resize,
            preserveEnhancedUI: NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
        )
    }

    func setFrameInteractively(
        _ frame: CGRect,
        of window: AccessibilityWindowHandle,
        resize: Bool
    ) async throws -> Bool {
        if let hostWindow = window.hostWindow {
            guard isValidHostWindow(hostWindow, for: window) else {
                throw WindowLayoutError.windowUnavailable
            }
            guard window.canMove else {
                throw WindowLayoutError.windowCannotMove
            }
            if resize, !window.canResize {
                throw WindowLayoutError.windowCannotResize
            }
            guard let anchorMaximumY = WindowCoordinateSpace.anchorMaximumY(in: NSScreen.screens) else {
                throw WindowLayoutError.windowUnavailable
            }
            let appKitFrame = WindowCoordinateSpace.appKitRect(
                frame,
                anchorMaximumY: anchorMaximumY
            )
            if resize {
                hostWindow.setFrame(appKitFrame, display: true)
            } else {
                hostWindow.setFrameOrigin(appKitFrame.origin)
            }
            return true
        }
        return try await worker.setFrameInteractively(
            frame, of: window, resize: resize,
            preserveEnhancedUI: NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
        )
    }

    func setFullScreen(_ isFullScreen: Bool, for window: AccessibilityWindowHandle) async throws {
        if let hostWindow = window.hostWindow {
            guard isValidHostWindow(hostWindow, for: window) else {
                throw WindowLayoutError.windowUnavailable
            }
            guard window.canToggleFullScreen else {
                throw WindowLayoutError.fullScreenUnsupported
            }
            if hostWindow.styleMask.contains(.fullScreen) != isFullScreen {
                hostWindow.toggleFullScreen(nil)
            }
            return
        }
        try await worker.setFullScreen(isFullScreen, for: window)
    }

    private func isValidHostWindow(
        _ hostWindow: NSWindow,
        for window: AccessibilityWindowHandle
    ) -> Bool {
        window.identity.processIdentifier == ProcessInfo.processInfo.processIdentifier
            && hostWindow.isVisible
            && hostWindow.windowNumber > 0
            && window.windowNumber == UInt32(exactly: hostWindow.windowNumber)
    }

}

enum WindowFrameWriteTransaction {
    enum SizeWrite {
        case success
        case unsupported(observed: CGSize)
    }

    static func applyPosition(
        originalPosition: CGPoint,
        targetPosition: CGPoint,
        setPosition: (CGPoint) throws -> Void,
        readPosition: (() throws -> CGPoint)? = nil
    ) throws {
        do {
            try setPosition(targetPosition)
            if let readPosition,
               !approximatelyEqual(try readPosition(), targetPosition) {
                try setPosition(targetPosition)
            }
        } catch {
            try? setPosition(originalPosition)
            throw error
        }
    }

    @discardableResult
    static func apply(
        originalFrame: CGRect,
        targetFrame: CGRect,
        setPosition: (CGPoint) throws -> Void,
        setSize: (CGSize) throws -> SizeWrite,
        readFrame: (() throws -> CGRect)? = nil
    ) throws -> WindowFrameWriteResult {
        struct UnchangedSize: Error {}
        var moved = false
        var appliedSize: CGSize?
        func setTargetSize() throws {
            guard case let .unsupported(size) = try setSize(targetFrame.size) else { return }
            // A settable AXSize can report unsupported after applying a grid-rounded
            // size. Compare with the start of the transaction, including on retries.
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
                throw WindowLayoutError.frameReadFailed
            }
            if size != originalFrame.size {
                // A subsequent write of the same size can return success.
                appliedSize = size
                return
            }
            if approximatelyEqual(size, targetFrame.size) { return }

            let moveMakesRoom = (targetFrame.width > size.width && targetFrame.minX < originalFrame.minX)
                || (targetFrame.height > size.height && targetFrame.minY < originalFrame.minY)
            if moved || !moveMakesRoom { throw UnchangedSize() }
        }

        do {
            // Some applications accept an expanded size only after the window has moved far
            // enough to fit it. Reapply both values so either app-specific ordering settles on
            // the requested frame while keeping the transaction bounded.
            try setTargetSize()
            try setPosition(targetFrame.origin)
            moved = true
            try setTargetSize()
            try setPosition(targetFrame.origin)
            if let readFrame {
                let observedFrame = try readFrame()
                // Moving can give an expanding window more room than the initial write had.
                if appliedSize != nil { appliedSize = observedFrame.size }
                if appliedSize == nil, !approximatelyEqual(observedFrame.size, targetFrame.size) {
                    try setTargetSize()
                    try setPosition(targetFrame.origin)
                } else if !approximatelyEqual(observedFrame.origin, targetFrame.origin) {
                    try setPosition(targetFrame.origin)
                }
            }
            if let appliedSize, appliedSize != originalFrame.size {
                return .resizedDespiteUnsupported(appliedSize)
            }
            return .success
        } catch is UnchangedSize {
            if moved, originalFrame.origin != targetFrame.origin { try setPosition(originalFrame.origin) }
            throw WindowLayoutError.windowCannotResize
        } catch {
            // Either Accessibility write may have partially mutated the window.
            _ = try? setSize(originalFrame.size)
            try? setPosition(originalFrame.origin)
            throw error
        }
    }

    private static func approximatelyEqual(_ lhs: CGSize, _ rhs: CGSize) -> Bool {
        abs(lhs.width - rhs.width) <= WindowLayoutCalculator.geometryTolerance
            && abs(lhs.height - rhs.height) <= WindowLayoutCalculator.geometryTolerance
    }

    private static func approximatelyEqual(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool {
        abs(lhs.x - rhs.x) <= 2 && abs(lhs.y - rhs.y) <= 2
    }
}
