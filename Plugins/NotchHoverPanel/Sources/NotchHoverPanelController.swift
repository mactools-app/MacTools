import AppKit
import Foundation
import MacToolsPluginKit

struct NotchHoverPanelSnapshot: Equatable, Sendable {
    let isEnabled: Bool
    let hasSupportedDisplay: Bool
    let showsMenuBarIcon: Bool
    let panelStyle: NotchHoverPanelStyle
    let animationSpeed: Double
    let isBelowTriggerEnabled: Bool
    let triggerWidth: Double
    let verticalTriggerReach: Double
    let showDelay: Double
    let hideDelay: Double
    let isPanelVisible: Bool
}

@MainActor
protocol NotchHoverPanelControlling: AnyObject, PluginMenuBarPanelPresenting,
    PluginAppMenuBarIconVisibilityControlling {
    var onStateChange: (() -> Void)? { get set }
    var snapshot: NotchHoverPanelSnapshot { get }
    var isMenuBarPanelDismissalInProgress: (() -> Bool)? { get set }

    func activate()
    func deactivate()
    func refresh()
    func setApplicationActivityState(_ state: PluginApplicationActivityState)
    func setPanelStyleSelectionSupported(_ supported: Bool)
    func setEnabled(_ isEnabled: Bool)
    func setShowsMenuBarIcon(_ showsMenuBarIcon: Bool)
    func setPanelStyle(_ style: NotchHoverPanelStyle)
    func setAnimationSpeed(_ speed: Double)
    func setEnableBelowTrigger(_ enabled: Bool)
    func setTriggerWidth(_ width: Double)
    func setVerticalTriggerReach(_ reach: Double)
    func setShowDelay(_ delay: Double)
    func setHideDelay(_ delay: Double)
    func resetToDefaults()
}

@MainActor
final class NotchHoverPanelController: NotchHoverPanelControlling {
    private enum StorageKey {
        static let enabled = "notch-hover.enabled"
        static let showsMenuBarIcon = "notch-hover.show-menu-bar-icon"
        static let enableBelowTrigger = "notch-hover.enable-below-trigger"
        static let triggerWidth = "notch-hover.trigger-width"
        static let verticalTriggerReach = "notch-hover.vertical-reach"
        static let showDelay = "notch-hover.show-delay"
        static let hideDelay = "notch-hover.hide-delay"
    }

    private enum Defaults {
        static let isEnabled = true
        static let showsMenuBarIcon = true
        static let enableBelowTrigger = true
        static let triggerWidth = Double(NotchHoverGeometry.defaultTriggerWidth)
        static let verticalTriggerReach = Double(NotchHoverGeometry.defaultVerticalTriggerReach)
        static let animationSpeed = NotchHoverPanelAnimationSpeed.defaultValue
        static let showDelay = 0.18
        static let hideDelay = 0.28
    }

    private static let panelHitInset: CGFloat = 8
    private static let mouseEventMask: NSEvent.EventTypeMask = [
        .mouseMoved,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .leftMouseUp, .rightMouseUp, .otherMouseUp,
    ]

    var onStateChange: (() -> Void)?
    var requestMenuBarPanelPresentation:
        ((PluginMenuBarPanelPresentationRequest) -> Bool)?
    var requestMenuBarPanelDismissal: ((_ animated: Bool) -> Bool)?
    var presentedMenuBarPanelScreenFrame: (() -> NSRect?)?
    var isPresentedMenuBarPanelVisible: (() -> Bool)?
    var isMenuBarPanelDismissalInProgress: (() -> Bool)?
    var requestAppMenuBarIconVisibility: ((Bool) -> Void)?

    private let storage: any PluginStorage
    private let screensProvider: @MainActor () -> [NotchHoverScreenSnapshot]
    private let mouseLocationProvider: @MainActor () -> NSPoint
    private let logger = NotchHoverPanelLog.controller

    private var isEnabled: Bool
    private var showsMenuBarIcon: Bool
    private var animationSpeed: Double
    private var enableBelowTrigger: Bool
    private var triggerWidth: Double
    private var verticalTriggerReach: Double
    private var showDelay: Double
    private var hideDelay: Double
    private var isActivated = false
    private var allowsBackgroundWork = true
    private var displays: [NotchHoverDisplay] = []
    private var minimumTriggerY: CGFloat = .infinity
    private var activeDisplay: NotchHoverDisplay?
    private var ownsPanelPresentation = false
    /// True while this controller's own pointer-left close animates.
    private var dismissingForPointer = false
    /// Whether the pointer was last seen outside the trigger while the panel was
    /// on screen. A close that follows such an exit needs no further exit.
    private var pointerLeftTriggerWhilePresented = false
    /// After a non-pointer close, hovering reopens only once the pointer has left
    /// the trigger and come back.
    private var waitsForTriggerExit = false
    private var showWorkItem: DispatchWorkItem?
    private var hideWorkItem: DispatchWorkItem?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var menuTrackingObservers: [NSObjectProtocol] = []
    private var menuTrackingCount = 0
    /// The host only offers the style picker on builds that can morph the panel.
    /// Older hosts always use the Classic presentation, so saved geometry applies.
    private var supportsPanelStyleSelection = false

    init(
        storage: any PluginStorage,
        screensProvider: @escaping @MainActor () -> [NotchHoverScreenSnapshot] = {
            NotchHoverScreenCatalog.snapshots()
        },
        mouseLocationProvider: @escaping @MainActor () -> NSPoint = {
            NSEvent.mouseLocation
        }
    ) {
        self.storage = storage
        self.screensProvider = screensProvider
        self.mouseLocationProvider = mouseLocationProvider

        if storage.object(forKey: StorageKey.enabled) == nil {
            isEnabled = Defaults.isEnabled
        } else {
            isEnabled = storage.bool(forKey: StorageKey.enabled)
        }

        if storage.object(forKey: StorageKey.showsMenuBarIcon) == nil {
            showsMenuBarIcon = Defaults.showsMenuBarIcon
        } else {
            showsMenuBarIcon = storage.bool(forKey: StorageKey.showsMenuBarIcon)
        }

        if storage.object(forKey: StorageKey.enableBelowTrigger) == nil {
            enableBelowTrigger = Defaults.enableBelowTrigger
        } else {
            enableBelowTrigger = storage.bool(forKey: StorageKey.enableBelowTrigger)
        }

        if storage.object(forKey: NotchHoverPanelAnimationSpeed.storageKey) == nil {
            animationSpeed = Defaults.animationSpeed
        } else {
            animationSpeed = NotchHoverPanelAnimationSpeed.clamped(
                storage.object(forKey: NotchHoverPanelAnimationSpeed.storageKey) as? Double
                    ?? Defaults.animationSpeed
            )
        }

        if storage.object(forKey: StorageKey.triggerWidth) == nil {
            triggerWidth = Defaults.triggerWidth
        } else {
            triggerWidth = Self.clampedTriggerWidth(
                Double(storage.integer(forKey: StorageKey.triggerWidth))
            )
        }

        if storage.object(forKey: StorageKey.verticalTriggerReach) == nil {
            verticalTriggerReach = Defaults.verticalTriggerReach
        } else {
            verticalTriggerReach = Self.clampedVerticalTriggerReach(
                Double(storage.integer(forKey: StorageKey.verticalTriggerReach))
            )
        }

        if storage.object(forKey: StorageKey.showDelay) == nil {
            showDelay = Defaults.showDelay
        } else {
            showDelay = Self.clampedShowDelay(
                storage.object(forKey: StorageKey.showDelay) as? Double ?? Defaults.showDelay
            )
        }

        if storage.object(forKey: StorageKey.hideDelay) == nil {
            hideDelay = Defaults.hideDelay
        } else {
            hideDelay = Self.clampedHideDelay(
                storage.object(forKey: StorageKey.hideDelay) as? Double ?? Defaults.hideDelay
            )
        }

        refreshDisplays()
    }

    isolated deinit {
        stopMouseMonitoring()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    var snapshot: NotchHoverPanelSnapshot {
        NotchHoverPanelSnapshot(
            isEnabled: isEnabled,
            hasSupportedDisplay: !displays.isEmpty,
            showsMenuBarIcon: showsMenuBarIcon,
            panelStyle: NotchHoverPanelStyle.stored(in: storage),
            animationSpeed: animationSpeed,
            isBelowTriggerEnabled: enableBelowTrigger,
            triggerWidth: triggerWidth,
            verticalTriggerReach: verticalTriggerReach,
            showDelay: showDelay,
            hideDelay: hideDelay,
            isPanelVisible: ownsPanelPresentation
        )
    }

    var isMouseMonitoringActive: Bool {
        localMouseMonitor != nil || globalMouseMonitor != nil
    }

    // MARK: - Lifecycle

    func activate() {
        isActivated = true
        installScreenObserver()
        installMenuTrackingObserver()
        refreshDisplays()
        applyMenuBarIconVisibility()
    }

    func deactivate() {
        isActivated = false
        cancelScheduledInteractions()
        stopMouseMonitoring()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        menuTrackingObservers.forEach(NotificationCenter.default.removeObserver)
        menuTrackingObservers.removeAll()
        menuTrackingCount = 0
        dismissOwnedPanel(animated: false)
        // Deactivation must not keep stale ownership when the host declines to
        // close the panel, for example while the panel layout is being edited.
        ownsPanelPresentation = false
        activeDisplay = nil
        requestAppMenuBarIconVisibility?(true)
    }

    func refresh() {
        refreshDisplays()
        // Display hot-plugging can remove the only notch-capable screen, so the
        // host icon state must follow the refreshed trigger inventory.
        applyMenuBarIconVisibility()
        if ownsPanelPresentation,
           let activeDisplay,
           !displays.contains(where: { $0.displayID == activeDisplay.displayID }) {
            dismissOwnedPanel(animated: true)
        }
        onStateChange?()
    }

    func setApplicationActivityState(_ state: PluginApplicationActivityState) {
        let allowed = state.allowsBackgroundWork
        guard allowsBackgroundWork != allowed else { return }
        allowsBackgroundWork = allowed
        reconcileMouseMonitoring()
        if !allowed {
            dismissOwnedPanel(animated: false)
        }
    }

    // MARK: - Preferences

    func setEnabled(_ isEnabled: Bool) {
        guard self.isEnabled != isEnabled else { return }
        self.isEnabled = isEnabled
        storage.set(isEnabled, forKey: StorageKey.enabled)

        if isEnabled {
            refreshDisplays()
        } else {
            cancelScheduledInteractions()
            stopMouseMonitoring()
            dismissOwnedPanel(animated: true)
        }
        applyMenuBarIconVisibility()
        onStateChange?()
    }

    func setShowsMenuBarIcon(_ showsMenuBarIcon: Bool) {
        guard self.showsMenuBarIcon != showsMenuBarIcon else { return }
        self.showsMenuBarIcon = showsMenuBarIcon
        storage.set(showsMenuBarIcon, forKey: StorageKey.showsMenuBarIcon)
        applyMenuBarIconVisibility()
        onStateChange?()
    }

    func setEnableBelowTrigger(_ enabled: Bool) {
        guard enableBelowTrigger != enabled else { return }
        enableBelowTrigger = enabled
        storage.set(enabled, forKey: StorageKey.enableBelowTrigger)
        refreshDisplays()
        onStateChange?()
    }

    func setPanelStyle(_ style: NotchHoverPanelStyle) {
        guard style != NotchHoverPanelStyle.stored(in: storage) else { return }
        storage.set(style.rawValue, forKey: NotchHoverPanelStyle.storageKey)
        refreshDisplays()
        onStateChange?()
    }

    func setPanelStyleSelectionSupported(_ supported: Bool) {
        guard supportsPanelStyleSelection != supported else { return }
        supportsPanelStyleSelection = supported
        refreshDisplays()
    }

    func setAnimationSpeed(_ speed: Double) {
        let clamped = NotchHoverPanelAnimationSpeed.clamped(speed)
        guard animationSpeed != clamped else { return }
        animationSpeed = clamped
        storage.set(clamped, forKey: NotchHoverPanelAnimationSpeed.storageKey)
        onStateChange?()
    }

    func setTriggerWidth(_ width: Double) {
        let clamped = Self.clampedTriggerWidth(width)
        guard triggerWidth != clamped else { return }
        triggerWidth = clamped
        storage.set(Int(clamped.rounded()), forKey: StorageKey.triggerWidth)
        refreshDisplays()
        onStateChange?()
    }

    func setVerticalTriggerReach(_ reach: Double) {
        let clamped = Self.clampedVerticalTriggerReach(reach)
        guard verticalTriggerReach != clamped else { return }
        verticalTriggerReach = clamped
        storage.set(Int(clamped.rounded()), forKey: StorageKey.verticalTriggerReach)
        refreshDisplays()
        onStateChange?()
    }

    func setShowDelay(_ delay: Double) {
        let clamped = Self.clampedShowDelay(delay)
        guard showDelay != clamped else { return }
        showDelay = clamped
        storage.set(clamped, forKey: StorageKey.showDelay)
        onStateChange?()
    }

    func setHideDelay(_ delay: Double) {
        let clamped = Self.clampedHideDelay(delay)
        guard hideDelay != clamped else { return }
        hideDelay = clamped
        storage.set(clamped, forKey: StorageKey.hideDelay)
        onStateChange?()
    }

    func resetToDefaults() {
        isEnabled = Defaults.isEnabled
        showsMenuBarIcon = Defaults.showsMenuBarIcon
        enableBelowTrigger = Defaults.enableBelowTrigger
        triggerWidth = Defaults.triggerWidth
        verticalTriggerReach = Defaults.verticalTriggerReach
        animationSpeed = Defaults.animationSpeed
        showDelay = Defaults.showDelay
        hideDelay = Defaults.hideDelay

        storage.set(isEnabled, forKey: StorageKey.enabled)
        storage.set(showsMenuBarIcon, forKey: StorageKey.showsMenuBarIcon)
        storage.removeObject(forKey: NotchHoverPanelStyle.storageKey)
        storage.set(animationSpeed, forKey: NotchHoverPanelAnimationSpeed.storageKey)
        storage.set(enableBelowTrigger, forKey: StorageKey.enableBelowTrigger)
        storage.set(Int(triggerWidth.rounded()), forKey: StorageKey.triggerWidth)
        storage.set(Int(verticalTriggerReach.rounded()), forKey: StorageKey.verticalTriggerReach)
        storage.set(showDelay, forKey: StorageKey.showDelay)
        storage.set(hideDelay, forKey: StorageKey.hideDelay)

        refreshDisplays()
        if !isEnabled {
            dismissOwnedPanel(animated: true)
        }
        applyMenuBarIconVisibility()
        onStateChange?()
    }

    // MARK: - Pointer handling

    func handlePointerLocation(_ point: NSPoint) {
        guard isEnabled else { return }

        syncOwnedPanelVisibility()

        let triggerDisplay = displayContainingTrigger(point)
        if let triggerDisplay {
            activeDisplay = triggerDisplay
        }

        let panelFrame = presentedMenuBarPanelScreenFrame?()
        let isInsideTrigger = triggerDisplay != nil
        if ownsPanelPresentation, isPresentedMenuBarPanelVisible?() == true {
            pointerLeftTriggerWhilePresented = !isInsideTrigger
        }
        if waitsForTriggerExit, !isInsideTrigger { waitsForTriggerExit = false }
        let isInsideActiveArea = pointerIsActive(
            point,
            triggerDisplay: triggerDisplay,
            panelFrame: panelFrame
        )

        if isInsideActiveArea {
            cancelScheduledHide()
            if isInsideTrigger, !waitsForTriggerExit, !ownsPanelPresentation, isPresentedMenuBarPanelVisible?() != true {
                scheduleShow()
            } else {
                cancelScheduledShow()
            }
            if ownsPanelPresentation,
               let activeDisplay,
               isPresentedMenuBarPanelVisible?() == true,
               dismissingForPointer {
                // Reverse only a pointer-driven close; an already-open panel
                // needs no new presentation request.
                _ = requestMenuBarPanelPresentation?(
                    PluginMenuBarPanelPresentationRequest(anchorRect: activeDisplay.notchFrame)
                )
                dismissingForPointer = false
            }
        } else {
            cancelScheduledShow()
            if ownsPanelPresentation {
                scheduleHide()
            }
        }
    }

    private func pointerIsActive(
        _ point: NSPoint,
        triggerDisplay: NotchHoverDisplay?,
        panelFrame: NSRect?
    ) -> Bool {
        if let triggerDisplay,
           NotchHoverGeometry.isPointerActive(
               point,
               triggers: triggerDisplay.triggerRects,
               notchFrame: triggerDisplay.notchFrame,
               panelFrame: nil
           ) {
            return true
        }

        if let panelFrame,
           panelFrame.insetBy(dx: -Self.panelHitInset, dy: -Self.panelHitInset).contains(point) {
            return true
        }

        guard let activeDisplay else { return false }
        return NotchHoverGeometry.isPointerActive(
            point,
            triggers: activeDisplay.triggerRects,
            notchFrame: activeDisplay.notchFrame,
            panelFrame: panelFrame
        )
    }

    private func displayContainingTrigger(_ point: NSPoint) -> NotchHoverDisplay? {
        displays.first { display in
            display.triggerRects.contains(where: { $0.contains(point) })
        }
    }

    // MARK: - Scheduled presentation

    private func scheduleShow() {
        guard showWorkItem == nil else { return }
        cancelScheduledHide()
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.showWorkItem = nil
                self?.presentPanelIfNeeded()
            }
        }
        showWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + showDelay, execute: workItem)
    }

    private func cancelScheduledShow() {
        showWorkItem?.cancel()
        showWorkItem = nil
    }

    private func scheduleHide() {
        guard hideWorkItem == nil else { return }
        cancelScheduledShow()
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.hideWorkItem = nil
                self?.dismissPanelIfPointerLeft()
            }
        }
        hideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + hideDelay, execute: workItem)
    }

    private func cancelScheduledHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
    }

    private func cancelScheduledInteractions() {
        cancelScheduledShow()
        cancelScheduledHide()
    }

    private func presentPanelIfNeeded() {
        guard isEnabled, !ownsPanelPresentation else { return }
        guard isPresentedMenuBarPanelVisible?() != true else { return }

        let point = mouseLocationProvider()
        guard let display = displayContainingTrigger(point) else { return }
        activeDisplay = display

        let request = PluginMenuBarPanelPresentationRequest(anchorRect: display.notchFrame)
        guard requestMenuBarPanelPresentation?(request) == true else {
            logger.debug("host declined notch panel presentation")
            return
        }

        ownsPanelPresentation = true
        dismissingForPointer = false
        pointerLeftTriggerWhilePresented = false
        onStateChange?()
    }

    private func dismissPanelIfPointerLeft() {
        guard ownsPanelPresentation else { return }
        guard menuTrackingCount == 0, NSApp.modalWindow == nil else { return }
        guard NSEvent.pressedMouseButtons == 0 else {
            scheduleHide()
            return
        }

        let point = mouseLocationProvider()
        guard !pointerIsActive(
            point,
            triggerDisplay: displayContainingTrigger(point),
            panelFrame: presentedMenuBarPanelScreenFrame?()
        ) else { return }

        dismissOwnedPanel(animated: true, forPointer: true)
    }

    private func dismissOwnedPanel(animated: Bool, forPointer: Bool = false) {
        guard ownsPanelPresentation else { return }
        cancelScheduledInteractions()

        // A rejected dismissal (for example while the panel layout is being
        // edited) must not clear ownership, otherwise a later pointer update
        // cannot retry or cancel the close.
        let accepted = requestMenuBarPanelDismissal?(animated) ?? true
        if !accepted {
            // A `false` result means either that the host is still folding an
            // accepted animated close or that it declined the request.
            if let isHostClosing = isMenuBarPanelDismissalInProgress {
                guard isHostClosing() else { return }
            } else {
                guard animated else { return }
            }
        }
        // Keep ownership while the host animates a pointer-driven close so the
        // pointer can move back onto the island and reverse it.
        if forPointer, animated, isEnabled, isPresentedMenuBarPanelVisible?() == true {
            dismissingForPointer = true
            return
        }

        ownsPanelPresentation = false
        activeDisplay = nil
        pointerLeftTriggerWhilePresented = false
        onStateChange?()
    }

    private func syncOwnedPanelVisibility() {
        guard ownsPanelPresentation, isPresentedMenuBarPanelVisible?() == false else { return }
        waitsForTriggerExit = !dismissingForPointer && !pointerLeftTriggerWhilePresented
        dismissingForPointer = false
        pointerLeftTriggerWhilePresented = false
        ownsPanelPresentation = false
        activeDisplay = nil
        cancelScheduledInteractions()
        onStateChange?()
    }

    // MARK: - Environment

    private func refreshDisplays() {
        let appliesClassicGeometry = !supportsPanelStyleSelection
            || NotchHoverPanelStyle.stored(in: storage) == .classic
        displays = NotchHoverGeometry.displays(
            from: screensProvider(),
            triggerWidth: appliesClassicGeometry ? CGFloat(triggerWidth) : 0,
            verticalTriggerReach: appliesClassicGeometry ? CGFloat(verticalTriggerReach) : 0,
            enableBelowTrigger: appliesClassicGeometry ? enableBelowTrigger : false
        )
        minimumTriggerY = displays
            .flatMap(\.triggerRects)
            .map(\.minY)
            .min() ?? .infinity
        // Keep the active display aligned with the refreshed trigger inventory so
        // removing the lower trigger while the panel is open does not keep it
        // active through stale trigger geometry.
        if let activeDisplay,
           let matching = displays.first(where: { $0.displayID == activeDisplay.displayID }) {
            self.activeDisplay = matching
        }
        reconcileMouseMonitoring()
    }

    private func reconcileMouseMonitoring() {
        if isActivated && isEnabled && !displays.isEmpty && allowsBackgroundWork {
            startMouseMonitoring()
        } else {
            cancelScheduledInteractions()
            stopMouseMonitoring()
        }
    }

    private func applyMenuBarIconVisibility() {
        // Keep the host icon visible when the plugin is disabled or when no
        // display can host the hover trigger, so the panel stays reachable.
        let shouldShowIcon = !isEnabled || showsMenuBarIcon || displays.isEmpty
        requestAppMenuBarIconVisibility?(shouldShowIcon)
    }

    private func installScreenObserver() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    private func installMenuTrackingObserver() {
        guard menuTrackingObservers.isEmpty else { return }
        let center = NotificationCenter.default
        menuTrackingObservers.append(center.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.menuTrackingCount += 1
                self?.cancelScheduledHide()
            }
        })
        menuTrackingObservers.append(center.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.menuTrackingCount = max(0, self.menuTrackingCount - 1)
                self.handlePointerLocation(self.mouseLocationProvider())
            }
        })
    }

    private func startMouseMonitoring() {
        guard localMouseMonitor == nil, globalMouseMonitor == nil else { return }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: Self.mouseEventMask
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleMouseEvent()
            }
            return event
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: Self.mouseEventMask
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMouseEvent()
            }
        }
    }

    private func handleMouseEvent() {
        let location = mouseLocationProvider()
        if !ownsPanelPresentation,
           !waitsForTriggerExit,
           showWorkItem == nil,
           location.y < minimumTriggerY {
            return
        }
        handlePointerLocation(location)
    }

    private func stopMouseMonitoring() {
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
    }

    // MARK: - Clamping

    private static func clampedTriggerWidth(_ value: Double) -> Double {
        min(
            max(value, NotchHoverGeometry.allowedTriggerWidthRange.lowerBound),
            NotchHoverGeometry.allowedTriggerWidthRange.upperBound
        )
    }

    private static func clampedVerticalTriggerReach(_ value: Double) -> Double {
        min(
            max(value, NotchHoverGeometry.allowedVerticalTriggerReachRange.lowerBound),
            NotchHoverGeometry.allowedVerticalTriggerReachRange.upperBound
        )
    }

    private static func clampedShowDelay(_ value: Double) -> Double {
        min(max(value, 0), 0.8)
    }

    private static func clampedHideDelay(_ value: Double) -> Double {
        min(max(value, 0.05), 1)
    }
}
