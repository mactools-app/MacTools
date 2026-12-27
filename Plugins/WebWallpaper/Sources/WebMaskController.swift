import AppKit
import Foundation
import MacToolsPluginKit

@MainActor
protocol WebMaskControlling: AnyObject {
    var onStateChange: (() -> Void)? { get set }
    var snapshot: WebMaskSnapshot { get }
    var pages: [WebMaskPage] { get }
    var isGloballyHidden: Bool { get }
    /// True while the controller is active and needs drag input: enabled,
    /// visible, and at least one enabled interactive page present.
    var isDragInputNeeded: Bool { get }
    var recoveryRemaining: TimeInterval? { get }

    func activate()
    func deactivate(reason: PluginDeactivationReason)
    func reload()
    /// Applies the current battery-suspension preference immediately.
    func refreshBatteryState()
    func setEnabled(_ isEnabled: Bool)
    func setPageEnabled(id: UUID, isEnabled: Bool)
    func addPage(_ page: WebMaskPage) -> Bool
    func removePage(id: UUID)
    func updatePage(_ page: WebMaskPage)
    func movePage(from source: IndexSet, to destination: Int)
    func reorder(id: UUID, to destination: MoveDestination)
    func hideAll()
    func showAll()
    /// A load error to surface in the settings page, if any.
    func loadErrorMessage(for pageID: UUID) -> String?
    /// Reloads one page's web content (also clears any selection highlight).
    func reloadPage(id: UUID)
    /// The live view for a page, if it exists.
    func pageView(for pageID: UUID) -> WebMaskPageManaging?
    /// Moves a live page without touching the persisted configuration.
    func movePageView(_ pageID: UUID, toScreenOrigin origin: CGPoint)
    /// Full frame of the display the page lives on.
    func screenFrame(for page: WebMaskPage) -> CGRect
    /// The size the page will actually get, including measured content for
    /// `sizeMode == .auto`.
    func resolvedSize(for pageID: UUID) -> CGSize
    /// The page's current size, but only once it actually has a live view.
    func resolvedSizeIfLoaded(for pageID: UUID) -> CGSize?

    /// Drag session ownership. macOS can translate a trackpad gesture into mouse
    /// events, so the pointer path and the gesture path must never drive the same
    /// page at once; whoever claims first owns the drag.
    @discardableResult
    func claimPointerDrag() -> Bool
    func releasePointerDrag()
    @discardableResult
    func claimTrackpadDrag(for pageID: UUID) -> Bool
    func releaseTrackpadDrag(for pageID: UUID)
    /// Re-places pages after a display topology change (hot-plug or resolution change).
    func refreshDisplayTopology()
}

enum MoveDestination {
    case front
    case end
    case up
    case down
}

/// Which input source currently owns a page drag.
private enum DragSessionOwner: Equatable {
    case pointer
    case trackpad(UUID)
}

/// Owns the desktop-level surfaces that display masks.
///
/// Two kinds of surface, matching how Übersicht splits wallpaper from input:
///
/// * `WebMaskPassiveContainer` — one per display, `ignoresMouseEvents = true`,
///   holds every **non-interactive** page. Those pixels always fall through to
///   whatever is below.
/// * `WebMaskInteractivePageWindow` — exactly one per **interactive** page, and
///   sized to that page, so the web content receives events with no dead zones
///   that would swallow clicks meant for the desktop.
@MainActor
final class WebMaskController: WebMaskControlling {
    var onStateChange: (() -> Void)?

    private let store: WebMaskConfigurationStoring
    private let pageBuilder: WebMaskPageBuilding
    private let screenProviding: WebMaskScreenProviding
    private let batteryMonitoring: WebMaskBatteryMonitoring
    private let localization: PluginLocalization

    private var managedPages: [UUID: WebMaskPageView] = [:]
    private var passiveContainers: [String: WebMaskPassiveContainer] = [:]
    private var interactiveHosts: [UUID: WebMaskInteractivePageWindow] = [:]
    private var refreshTimers: [UUID: Timer] = [:]
    /// Last applied interval per page, so an unrelated layout pass does not
    /// tear down and recreate the timer.
    private var refreshIntervals: [UUID: Double] = [:]
    private var screenObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenSleepObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?
    /// Automatic refresh pauses while the system or displays are asleep.
    private var isSystemAsleep = false
    private var recoveryTimer: Timer?
    private var recoveryDeadline: Date?
    /// Measured content size per page, used by `sizeMode == .auto`.
    private var contentSizes: [UUID: CGSize] = [:]
    /// Pending geometry updates coalesced into a single runloop turn.
    private var pendingLayout = false
    /// Global mouse dragging (see WebMaskDragCoordinator).
    private let dragCoordinator = WebMaskDragCoordinator()
    /// Only one source may own a drag at a time; see `claimPointerDrag`.
    private var dragSessionOwner: DragSessionOwner?
    /// Battery polling and the set of hide reasons.
    ///
    /// Hiding may come from the user or from battery suspension; reasons do not
    /// overwrite each other, and pages only come back once the last reason is
    /// cleared.
    private enum HideReason: Hashable {
        case manual
        case battery
    }
    private var batteryCheckTimer: Timer?
    private var hideReasons: Set<HideReason> = []
    /// Whether battery suspension was active at the previous poll, so actions
    /// only run on state transitions. This keeps a manual show during battery
    /// power from being hidden again by the next poll.
    private var lastBatterySuppressionActive: Bool?
    /// True between `activate()` and `deactivate()`; ambient monitors only run
    /// while the plugin is active.
    private var isActive = false

    var isGloballyHidden: Bool { !hideReasons.isEmpty }

    init(
        store: WebMaskConfigurationStoring,
        pageBuilder: WebMaskPageBuilding = WebMaskPageViewBuilder(),
        screenProviding: WebMaskScreenProviding = WebMaskScreenProvider(),
        batteryMonitoring: WebMaskBatteryMonitoring = WebMaskBatteryMonitor(),
        localization: PluginLocalization
    ) {
        self.store = store
        self.pageBuilder = pageBuilder
        self.screenProviding = screenProviding
        self.batteryMonitoring = batteryMonitoring
        self.localization = localization

        dragCoordinator.frameProvider = { [weak self] pageID in
            self?.managedPages[pageID]?.screenFrame ?? .zero
        }
        dragCoordinator.interactionProvider = { [weak self] pageID in
            guard let page = self?.store.configuration.pages.first(where: { $0.id == pageID }) else { return false }
            return page.isInteractive
        }
        dragCoordinator.pageIDsProvider = { [weak self] in
            (self?.store.configuration.enabledPages ?? []).map(\.id)
        }
        dragCoordinator.coverageProvider = { point in
            Self.isPointCoveredByOtherWindows(point)
        }
        // Three-finger drags are translated into mouse events; whichever path
        // claims the session first wins and the other yields.
        dragCoordinator.canStartPointerDrag = { [weak self] in
            self?.claimPointerDrag() ?? false
        }
        dragCoordinator.onPointerSessionEnded = { [weak self] in
            self?.releasePointerDrag()
        }
        dragCoordinator.onDragChanged = { [weak self] pageID, origin in
            self?.movePageView(pageID, toScreenOrigin: origin)
        }
        dragCoordinator.onDragEnded = { [weak self] pageID, origin in
            self?.handleDragEnded(origin, for: pageID)
            self?.releasePointerDrag()
        }
    }

    /// Polls power state every 15 seconds; switching between battery and AC
    /// triggers suspension or restoration.
    private func startBatteryMonitoring() {
        guard batteryCheckTimer == nil else { return }
        batteryCheckTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateBatteryState()
            }
        }
    }

    private func stopBatteryMonitoring() {
        batteryCheckTimer?.invalidate()
        batteryCheckTimer = nil
    }

    /// True while the global mouse monitor is installed (for tests).
    var isPointerMonitoringActive: Bool { dragCoordinator.isMonitoring }
    /// True while the battery poll timer is scheduled (for tests).
    var isBatteryPollingActive: Bool { batteryCheckTimer != nil }

    var isDragInputNeeded: Bool { needsDragMonitoring }

    private var needsDragMonitoring: Bool {
        guard isActive, !isSystemAsleep else { return false }
        let configuration = store.configuration
        guard configuration.isEnabled, !isGloballyHidden else { return false }
        return configuration.enabledPages.contains(where: \.isInteractive)
    }

    private var needsBatteryMonitoring: Bool {
        guard isActive, !isSystemAsleep else { return false }
        let configuration = store.configuration
        guard configuration.isEnabled,
              configuration.suspendOnBattery,
              !configuration.enabledPages.isEmpty
        else { return false }
        // Keep polling while battery-hidden so reconnecting power restores the
        // pages; an idle or manually hidden mask needs no poll.
        return hideReasons.contains(.battery) || !isGloballyHidden
    }

    /// Installs or tears down ambient monitors according to current demand.
    private func updateMonitoringDemand() {
        if needsDragMonitoring {
            dragCoordinator.start()
        } else {
            dragCoordinator.stop()
        }
        if needsBatteryMonitoring {
            startBatteryMonitoring()
        } else {
            stopBatteryMonitoring()
        }
    }

    /// Re-evaluates battery suspension after the preference changes. Keeping
    /// this on the protocol lets the settings toggle restore battery-hidden
    /// pages immediately instead of waiting for a poll that demand gating has
    /// already stopped.
    func refreshBatteryState() {
        evaluateBatteryState()
    }

    func evaluateBatteryState() {
        let configuration = store.configuration
        let active = configuration.isEnabled
            && configuration.suspendOnBattery
            && batteryMonitoring.isOnBattery
        let wasActive = lastBatterySuppressionActive ?? false
        lastBatterySuppressionActive = active

        if active {
            guard !wasActive else { return }
            addHideReason(.battery)
            onStateChange?()
        } else if hideReasons.contains(.battery) {
            removeHideReason(.battery)
            onStateChange?()
        }
        updateMonitoringDemand()
    }

    /// Adds a hide reason without disturbing the others. Surfaces are only torn
    /// down on the first reason.
    private func addHideReason(_ reason: HideReason) {
        let wasHidden = !hideReasons.isEmpty
        hideReasons.insert(reason)
        if !wasHidden {
            hideAllSurfaces()
        } else {
            updateMonitoringDemand()
        }
    }

    /// Removes one hide reason. Pages come back only once no reason remains;
    /// the manual recovery timer is cancelled as soon as the manual reason goes.
    private func removeHideReason(_ reason: HideReason) {
        hideReasons.remove(reason)
        if reason == .manual || hideReasons.isEmpty {
            recoveryTimer?.invalidate()
            recoveryTimer = nil
            recoveryDeadline = nil
        }
        if hideReasons.isEmpty {
            syncPresentation()
        } else {
            updateMonitoringDemand()
        }
    }

    /// Converts a point from AppKit screen coordinates (origin bottom-left)
    /// to the top-left origin used by `CGWindowListCopyWindowInfo` bounds.
    /// The point is covered when another app's window is above the desktop.
    static func windowListPoint(from point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    private static func isPointCoveredByOtherWindows(_ point: CGPoint) -> Bool {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? 0
        let windowPoint = Self.windowListPoint(from: point, primaryHeight: primaryHeight)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for entry in list {
            guard let pid = entry[kCGWindowOwnerPID as String] as? Int, pid != ownPID,
                  let layer = entry[kCGWindowLayer as String] as? Int, layer >= 0,
                  let alpha = entry[kCGWindowAlpha as String] as? Double, alpha > 0.05,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? Double, let y = bounds["Y"] as? Double,
                  let w = bounds["Width"] as? Double, let h = bounds["Height"] as? Double
            else { continue }
            if CGRect(x: x, y: y, width: w, height: h).contains(windowPoint) { return true }
        }
        return false
    }

    // MARK: - Derived state

    var pages: [WebMaskPage] {
        store.configuration.pages
    }

    var snapshot: WebMaskSnapshot {
        let configuration = store.configuration
        let visibleCount = managedPages.values.filter { $0.superview != nil || $0.window != nil }.count
        let state = WebMaskSnapshot.State(
            isEnabled: configuration.isEnabled,
            pageCount: configuration.pages.count,
            visibleCount: visibleCount,
            isHidden: isGloballyHidden,
            recoveryRemaining: recoveryRemaining
        )

        if !configuration.isEnabled {
            return .idle(state: state)
        }
        if configuration.pages.count >= WebMaskConfiguration.maximumPageCount {
            return .limitReached(state: state)
        }
        return .idle(state: state)
    }

    var recoveryRemaining: TimeInterval? {
        guard let recoveryDeadline, isGloballyHidden else { return nil }
        return max(recoveryDeadline.timeIntervalSinceNow, 0)
    }

    // MARK: - Lifecycle

    func activate() {
        guard screenObserver == nil else { return }
        isActive = true
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.relayoutAllPages()
            }
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let sleep: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in
                self?.isSystemAsleep = true
                self?.suspendRefreshTimers()
                self?.suspendAuxiliaryTimersForSleep()
                self?.syncPresentation()
            }
        }
        let wake: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in
                self?.isSystemAsleep = false
                self?.resumeAuxiliaryTimersAfterWake()
                self?.relayoutAllPages()
            }
        }
        sleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: sleep
        )
        wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: wake
        )
        screenSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main, using: sleep
        )
        screenWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main, using: wake
        )

        evaluateBatteryState()
        syncPresentation()
    }

    func deactivate(reason: PluginDeactivationReason) {
        isActive = false
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        recoveryDeadline = nil

        refreshTimers.values.forEach { $0.invalidate() }
        refreshTimers.removeAll()
        refreshIntervals.removeAll()

        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        screenObserver = nil

        if let observer = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        sleepObserver = nil

        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        wakeObserver = nil

        if let observer = screenSleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        screenSleepObserver = nil

        if let observer = screenWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        screenWakeObserver = nil
        isSystemAsleep = false

        dragCoordinator.stop()
        stopBatteryMonitoring()
        hideAllSurfaces()
        managedPages.removeAll()
        contentSizes.removeAll()
        dragSessionOwner = nil
        hideReasons.removeAll()
        lastBatterySuppressionActive = nil
    }

    func reload() {
        syncPresentation()
        onStateChange?()
    }

    // MARK: - Global enable / disable

    func setEnabled(_ isEnabled: Bool) {
        store.update { $0.isEnabled = isEnabled }
        if isEnabled {
            evaluateBatteryState()
            syncPresentation()
        } else {
            hideAllSurfaces()
        }
        onStateChange?()
    }

    func hideAll() {
        let configuration = store.configuration
        guard configuration.isEnabled else { return }

        addHideReason(.manual)
        scheduleRecoveryIfNeeded(configuration.recoveryInterval)
        onStateChange?()
    }

    /// Explicit show from the panel or an action clears every hide reason.
    func showAll() {
        hideReasons.removeAll()
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        recoveryDeadline = nil
        syncPresentation()
        onStateChange?()
    }

    private func scheduleRecoveryIfNeeded(_ interval: Double) {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        recoveryDeadline = nil

        // 0 means restore immediately; a negative value means never restore.
        guard interval >= 0 else { return }
        recoveryDeadline = Date().addingTimeInterval(max(interval, 0.3))
        scheduleRecoveryTimer(after: interval)
    }

    private func scheduleRecoveryTimer(after interval: TimeInterval) {
        recoveryTimer?.invalidate()
        recoveryTimer = Timer.scheduledTimer(withTimeInterval: max(interval, 0), repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.removeHideReason(.manual)
                self.onStateChange?()
            }
        }
        recoveryTimer?.tolerance = min(0.5, max(interval, 0) / 10)
    }

    /// Sleep stops the auxiliary timers too; otherwise the battery poll keeps
    /// waking the run loop and an expiring recovery timer can fire while the
    /// lid is closed.
    private func suspendAuxiliaryTimersForSleep() {
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        updateMonitoringDemand()
    }

    private func resumeAuxiliaryTimersAfterWake() {
        evaluateBatteryState()
        updateMonitoringDemand()
        guard hideReasons.contains(.manual), let recoveryDeadline else { return }
        let remaining = recoveryDeadline.timeIntervalSinceNow
        guard remaining > 0 else {
            removeHideReason(.manual)
            onStateChange?()
            return
        }
        scheduleRecoveryTimer(after: remaining)
    }

    // MARK: - Page mutations

    func setPageEnabled(id: UUID, isEnabled: Bool) {
        store.update { configuration in
            guard let index = configuration.pages.firstIndex(where: { $0.id == id }) else { return }
            configuration.pages[index].isEnabled = isEnabled
        }
        syncPresentation()
        onStateChange?()
    }

    @discardableResult
    func addPage(_ page: WebMaskPage) -> Bool {
        var configuration = store.configuration
        guard configuration.pages.count < WebMaskConfiguration.maximumPageCount else {
            onStateChange?()
            return false
        }
        configuration.pages.append(page)
        store.configuration = configuration
        syncPresentation()
        onStateChange?()
        return true
    }

    func removePage(id: UUID) {
        invalidateRefreshTimer(for: id)
        removeHost(for: id)
        managedPages[id]?.tearDown()
        managedPages[id]?.removeFromSuperview()
        managedPages[id] = nil
        contentSizes[id] = nil

        store.update { configuration in
            configuration.pages.removeAll { $0.id == id }
        }
        syncPresentation()
        onStateChange?()
    }

    func updatePage(_ page: WebMaskPage) {
        store.update { configuration in
            guard let index = configuration.pages.firstIndex(where: { $0.id == page.id }) else { return }
            configuration.pages[index] = page
        }
        updateMonitoringDemand()
        applyRefreshTimer(for: page)
        scheduleLayout()
        onStateChange?()
    }

    func movePage(from source: IndexSet, to destination: Int) {
        store.update { configuration in
            configuration.pages.move(fromOffsets: source, toOffset: destination)
        }
        syncPresentation()
        onStateChange?()
    }

    func reorder(id: UUID, to destination: MoveDestination) {
        store.update { configuration in
            guard let index = configuration.pages.firstIndex(where: { $0.id == id }) else { return }
            let page = configuration.pages.remove(at: index)
            switch destination {
            case .front:
                configuration.pages.insert(page, at: 0)
            case .end:
                configuration.pages.append(page)
            case .up:
                let target = max(index - 1, 0)
                configuration.pages.insert(page, at: target)
            case .down:
                let target = min(index + 1, configuration.pages.count)
                configuration.pages.insert(page, at: target)
            }
        }
        syncPresentation()
        onStateChange?()
    }

    // MARK: - Live presentation accessors

    private var loadErrors: [UUID: String] = [:]
    /// How many automatic recoveries a page has attempted after its content
    /// process died. Bounded so a persistently crashing page cannot loop.
    private var recoveryAttempts: [UUID: Int] = [:]

    func loadErrorMessage(for pageID: UUID) -> String? {
        loadErrors[pageID]
    }

    func reloadPage(id: UUID) {
        loadErrors[id] = nil
        recoveryAttempts[id] = 0
        managedPages[id]?.reload()
    }

    func pageView(for pageID: UUID) -> WebMaskPageManaging? {
        managedPages[pageID]
    }

    func movePageView(_ pageID: UUID, toScreenOrigin origin: CGPoint) {
        guard let view = managedPages[pageID] else { return }
        let clamped = WebMaskGeometry.clampInside(
            origin: origin,
            size: view.screenFrame.size,
            in: screenFrame(for: view)
        )
        if let host = interactiveHosts[pageID] {
            host.setPageFrame(CGRect(origin: clamped, size: view.screenFrame.size))
        } else {
            view.setScreenFrame(CGRect(origin: clamped, size: view.screenFrame.size))
        }
    }

    /// Full frame of the display the page belongs to.
    func screenFrame(for page: WebMaskPage) -> CGRect {
        if let display = screen(for: page) {
            return display.frame
        }
        return screenProviding.currentScreenFrame(for: store.configuration)
    }

    func resolvedSize(for pageID: UUID) -> CGSize {
        let page = store.configuration.pages.first { $0.id == pageID } ?? WebMaskPage()
        return WebMaskGeometry.resolvedSize(
            for: page,
            in: screenFrame(for: page),
            contentSize: contentSizes[pageID]
        )
    }

    func resolvedSizeIfLoaded(for pageID: UUID) -> CGSize? {
        guard managedPages[pageID] != nil else { return nil }
        return resolvedSize(for: pageID)
    }

    // MARK: - Drag session ownership

    @discardableResult
    func claimPointerDrag() -> Bool {
        guard dragSessionOwner == nil else { return false }
        dragSessionOwner = .pointer
        return true
    }

    func releasePointerDrag() {
        if case .pointer = dragSessionOwner {
            dragSessionOwner = nil
        }
    }

    @discardableResult
    func claimTrackpadDrag(for pageID: UUID) -> Bool {
        guard dragSessionOwner == nil else { return false }
        dragSessionOwner = .trackpad(pageID)
        return true
    }

    func releaseTrackpadDrag(for pageID: UUID) {
        if case let .trackpad(id) = dragSessionOwner, id == pageID {
            dragSessionOwner = nil
        }
    }

    // MARK: - Presentation synchronization

    /// Reconciles surfaces with the configured, enabled pages.
    private func syncPresentation() {
        let configuration = store.configuration
        guard configuration.isEnabled, !isGloballyHidden, !isSystemAsleep else {
            hideAllSurfaces()
            return
        }

        let activePages = configuration.enabledPages
        let activeIDs = Set(activePages.map(\.id))

        // Remove pages that disappeared. Their refresh timers must go with
        // them: a disabled or deleted page used to keep firing every interval
        // even though it no longer had a view.
        for (id, view) in managedPages where !activeIDs.contains(id) {
            invalidateRefreshTimer(for: id)
            removeHost(for: id)
            view.tearDown()
            view.removeFromSuperview()
            managedPages[id] = nil
            contentSizes[id] = nil
            loadErrors[id] = nil
            recoveryAttempts[id] = nil
        }
        for id in Array(refreshTimers.keys) where !activeIDs.contains(id) {
            invalidateRefreshTimer(for: id)
        }

        // Create missing views.
        for page in activePages {
            if managedPages[page.id] == nil {
                guard let display = screen(for: page),
                      let view = makePageView(for: page, on: display)
                else { continue }
                wireHandlers(for: view, pageID: page.id)
                managedPages[page.id] = view
                view.load(page: page)
            }
        }

        let placements: [(page: WebMaskPage, display: WebMaskDisplay)] = activePages.compactMap { page in
            guard let display = screen(for: page) else { return nil }
            return (page, display)
        }

        // Remember which display each page lives on. Written only when it
        // changes, so the settings sliders and clamping use the right screen.
        for (page, display) in placements {
            guard page.screenID != display.id else { continue }
            store.update { configuration in
                guard let index = configuration.pages.firstIndex(where: { $0.id == page.id }) else { return }
                configuration.pages[index].screenID = display.id
            }
        }

        // Passive containers, only for displays that have non-interactive pages.
        let passiveDisplays = Set(
            placements.filter { !$0.page.isInteractive }.map(\.display.id)
        )
        for (displayID, container) in passiveContainers where !passiveDisplays.contains(displayID) {
            container.dismiss()
            passiveContainers[displayID] = nil
        }
        for (page, display) in placements where !page.isInteractive {
            let displayID = display.id
            if let existing = passiveContainers[displayID] {
                if existing.screenFrame != display.frame {
                    existing.setScreenFrame(display.frame)
                }
            } else {
                let container = WebMaskPassiveContainer(frame: display.frame)
                passiveContainers[displayID] = container
                container.show()
            }
            // A page that became passive leaves its interactive window behind.
            if let host = interactiveHosts.removeValue(forKey: page.id) {
                host.detach()
                host.dismiss()
            }
            guard let container = passiveContainers[displayID],
                  let view = managedPages[page.id],
                  view.superview !== container.containerView
            else { continue }
            view.removeFromSuperview()
            container.containerView.addSubview(view)
        }

        // One window per interactive page, sized exactly like the page.
        let interactiveIDs = Set(placements.filter(\.page.isInteractive).map(\.page.id))
        for (id, host) in interactiveHosts where !interactiveIDs.contains(id) {
            host.detach()
            host.dismiss()
            interactiveHosts[id] = nil
        }
        for (page, display) in placements where page.isInteractive {
            guard let view = managedPages[page.id] else { continue }
            if let host = interactiveHosts[page.id] {
                if host.pageView !== view {
                    host.attach(pageView: view)
                }
            } else {
                // Start at the page's own frame, not the whole display: an
                // auto-sized interactive page measures its viewport as soon as
                // it loads, and a full-display first frame made pages with
                // `height: 100%` expand to the entire screen.
                let placement = WebMaskGeometry.frame(
                    for: page,
                    in: display.frame,
                    contentSize: contentSizes[page.id]
                )
                let host = WebMaskInteractivePageWindow(frame: placement.frame)
                host.attach(pageView: view)
                interactiveHosts[page.id] = host
                host.show()
            }
        }

        // Place every page.
        for (page, display) in placements {
            guard let view = managedPages[page.id] else { continue }
            apply(page: page, to: view, in: display.frame)
            applyRefreshTimer(for: page)
        }

        applyZOrder(activePages: activePages)
        updateMonitoringDemand()
        #if DEBUG
        debugDump(note: "sync")
        #endif
    }

    private func makePageView(for page: WebMaskPage, on display: WebMaskDisplay) -> WebMaskPageView? {
        let placement = WebMaskGeometry.frame(
            for: page,
            in: display.frame,
            contentSize: contentSizes[page.id]
        )
        do {
            return try pageBuilder.makePageView(frame: placement.frame, page: page)
        } catch {
            return nil
        }
    }

    private func wireHandlers(for view: WebMaskPageView, pageID: UUID) {
        view.pageID = pageID
        view.onContentSizeMeasured = { [weak self] size in
            self?.handleContentSize(size, for: pageID)
        }
        view.onLoadFailed = { [weak self] reason in
            self?.handleLoadFailed(reason, for: pageID)
        }
        view.onProcessTerminated = { [weak self] in
            self?.handleProcessTermination(for: pageID)
        }
        // The page window receives the press itself whenever the system delivers
        // it to us, so this path needs no coverage heuristic.
        view.onDragStart = { [weak self] point in
            self?.dragCoordinator.beginFromWindow(at: point)
        }
        view.onDragMoved = { [weak self] point in
            self?.dragCoordinator.drag(to: point)
        }
        view.onDragEnded = { [weak self] in
            self?.dragCoordinator.finish()
        }
    }

    private func apply(page: WebMaskPage, to view: WebMaskPageView, in screenFrame: CGRect) {
        let size = resolvedSize(for: page.id)
        let requested = CGPoint(x: CGFloat(page.offsetX), y: CGFloat(page.offsetY))
        let clamped = WebMaskGeometry.clampInside(origin: requested, size: size, in: screenFrame)

        // Interactive pages live in a window that is exactly their frame, so
        // the window itself is moved; passive pages are subviews and only their
        // frame inside the container changes.
        if let host = interactiveHosts[page.id] {
            host.setPageFrame(CGRect(origin: clamped, size: size))
        } else {
            view.setScreenFrame(CGRect(origin: clamped, size: size))
        }
        if clamped != requested {
            store.update { configuration in
                guard let index = configuration.pages.firstIndex(where: { $0.id == page.id }) else { return }
                configuration.pages[index].offsetX = Double(clamped.x)
                configuration.pages[index].offsetY = Double(clamped.y)
            }
        }
        view.setInteractive(page.isInteractive)
        view.applyOpacity(page.opacity)
        view.applyInvert(page.invertColors)
    }

    /// Later pages render on top of earlier ones.
    private func applyZOrder(activePages: [WebMaskPage]) {
        var previousHost: WebMaskInteractivePageWindow?
        for page in activePages where page.isInteractive {
            guard let host = interactiveHosts[page.id] else { continue }
            // `.above` relative to the previously placed host keeps the list
            // order intact; the first host goes above the passive container.
            if let previousHost {
                host.order(.above, relativeTo: previousHost.windowNumber)
            } else {
                host.orderFrontRegardless()
            }
            previousHost = host
        }
        // Passive pages are subviews of their display's container, so moving a
        // page up or down in the list must also re-order those subviews.
        for page in activePages where !page.isInteractive {
            guard let view = managedPages[page.id], let container = view.superview else { continue }
            container.addSubview(view, positioned: .above, relativeTo: nil)
        }
    }

    private func handleLoadFailed(_ reason: String, for pageID: UUID) {
        // Keep it short: the settings row shows this inline. An empty reason
        // means the page was rejected locally by `resolvedURL` before loading.
        let message: String
        if !reason.isEmpty {
            message = reason
        } else if let page = store.configuration.pages.first(where: { $0.id == pageID }),
                  page.sourceKind == .remoteURL {
            message = localization.string(
                "load.error.remotePolicy",
                defaultValue: "远程页面仅支持 HTTPS（或 localhost / 私网明文地址）"
            )
        } else if let page = store.configuration.pages.first(where: { $0.id == pageID }),
                  page.sourceKind == .localFile {
            message = localization.string(
                "load.error.localPolicy",
                defaultValue: "本地页面仅支持 .html / .htm 文件"
            )
        } else {
            message = localization.string("load.error.generic", defaultValue: "页面加载失败")
        }
        loadErrors[pageID] = message
        onStateChange?()
    }

    private func handleProcessTermination(for pageID: UUID) {
        guard managedPages[pageID] != nil else { return }
        let attempts = recoveryAttempts[pageID] ?? 0
        guard attempts < 1 else {
            loadErrors[pageID] = localization.string(
            "load.error.processTerminated",
            defaultValue: "页面内容进程已停止，请点击「重新加载页面」。"
        )
            onStateChange?()
            return
        }
        recoveryAttempts[pageID] = attempts + 1
        // WebKit needs a beat before it will accept a new load on that view.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.managedPages[pageID] != nil else { return }
            self.loadErrors[pageID] = nil
            self.managedPages[pageID]?.reload()
            self.onStateChange?()
        }
    }

    /// Auto-size: an `.auto` page is resized once its content has been measured.
    private func handleContentSize(_ size: CGSize, for pageID: UUID) {
        // A finished navigation means the page loaded: drop any stale error.
        loadErrors[pageID] = nil
        let previous = contentSizes[pageID]
        guard previous != size else { return }
        contentSizes[pageID] = size

        let configuration = store.configuration
        guard configuration.isEnabled, !isGloballyHidden else { return }
        guard let page = configuration.pages.first(where: { $0.id == pageID }),
              page.sizeMode == .auto,
              let view = managedPages[pageID]
        else { return }

        apply(page: page, to: view, in: screenFrame(for: view))
        #if DEBUG
        debugDump(note: "content")
        #endif
        onStateChange?()
    }

    /// Persists a completed three-finger drag as a custom position.
    private func handleDragEnded(_ origin: NSPoint, for pageID: UUID) {
        guard let view = managedPages[pageID] else { return }
        let clamped = WebMaskGeometry.clampInside(
            origin: origin,
            size: view.screenFrame.size,
            in: screenFrame(for: view)
        )

        store.update { configuration in
            guard let index = configuration.pages.firstIndex(where: { $0.id == pageID }) else { return }
            configuration.pages[index].positionPreset = .custom
            configuration.pages[index].offsetX = Double(clamped.x)
            configuration.pages[index].offsetY = Double(clamped.y)
        }
        onStateChange?()
    }

    // MARK: - Helpers

    /// The display a live page currently sits on.
    ///
    /// Drag clamping must use the **screen**, never the page's own window frame:
    /// clamping an origin into a rect the size of the page pins it to wherever it
    /// already is, so the page appeared frozen during a drag and jumped to its
    /// final spot on release.
    private func screenFrame(for view: WebMaskPageView) -> CGRect {
        let pageID = view.pageID
        let page = pageID.flatMap { id in store.configuration.pages.first { $0.id == id } }
        if let page, let display = screen(for: page) {
            return display.frame
        }
        let frame = view.screenFrame
        return screenProviding.displays().first(where: { $0.frame.intersects(frame) })?.frame
            ?? screenProviding.currentScreenFrame(for: store.configuration)
    }

    private func screen(for page: WebMaskPage) -> WebMaskDisplay? {
        WebMaskPlacement.display(for: page, in: screenProviding.displays())
    }

    /// Removes whichever surface currently hosts the page.
    private func removeHost(for pageID: UUID) {
        if let host = interactiveHosts.removeValue(forKey: pageID) {
            host.detach()
            host.dismiss()
        }
    }

    private func hideAllSurfaces() {
        for view in managedPages.values {
            view.stopLoading()
            view.removeFromSuperview()
            view.tearDown()
        }
        managedPages.removeAll()
        contentSizes.removeAll()
        loadErrors.removeAll()
        recoveryAttempts.removeAll()
        for host in interactiveHosts.values {
            host.dismiss()
        }
        interactiveHosts.removeAll()
        for container in passiveContainers.values {
            container.dismiss()
        }
        passiveContainers.removeAll()
        refreshTimers.values.forEach { $0.invalidate() }
        refreshTimers.removeAll()
        // Clear the applied intervals too, otherwise the next presentation pass
        // would skip recreating timers after hide/show or battery resume.
        refreshIntervals.removeAll()
        updateMonitoringDemand()
    }

    private func relayoutAllPages() {
        let configuration = store.configuration
        guard configuration.isEnabled, !isGloballyHidden else { return }
        syncPresentation()
    }

    private func scheduleLayout() {
        guard !pendingLayout else { return }
        pendingLayout = true
        Task { @MainActor [weak self] in
            self?.pendingLayout = false
            self?.syncPresentation()
        }
    }

    private func applyRefreshTimer(for page: WebMaskPage) {
        let configuration = store.configuration
        guard configuration.isEnabled,
              !isGloballyHidden,
              configuration.pages.contains(where: { $0.id == page.id && $0.isEnabled })
        else {
            invalidateRefreshTimer(for: page.id)
            return
        }
        // Power saving and system/display sleep pause every automatic refresh
        // (the effective interval becomes 0).
        let paused = configuration.powerSavingMode || isSystemAsleep
        let effectiveInterval = paused ? 0 : page.refreshInterval
        guard refreshIntervals[page.id] != effectiveInterval else { return }
        invalidateRefreshTimer(for: page.id)
        refreshIntervals[page.id] = effectiveInterval
        guard effectiveInterval > 0 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: effectiveInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                WebMaskDiagnostics.log(
                    "refresh page=\(page.id.uuidString.prefix(8)) hasView=\(self?.managedPages[page.id] != nil)"
                )
                self?.managedPages[page.id]?.reload()
            }
        }
        timer.tolerance = min(effectiveInterval / 10, 1)
        refreshTimers[page.id] = timer
        WebMaskDiagnostics.log("scheduled page=\(page.id.uuidString.prefix(8)) interval=\(effectiveInterval)")
    }

    private func invalidateRefreshTimer(for id: UUID) {
        refreshTimers[id]?.invalidate()
        refreshTimers[id] = nil
        refreshIntervals[id] = nil
    }

    /// Stops every refresh timer. Sleep also unmounts web surfaces through
    /// `syncPresentation()`, and wake rebuilds them through `relayoutAllPages()`.
    private func suspendRefreshTimers() {
        refreshTimers.values.forEach { $0.invalidate() }
        refreshTimers.removeAll()
        refreshIntervals.removeAll()
    }

    func refreshDisplayTopology() {
        relayoutAllPages()
    }

    /// True while a page has a scheduled automatic-refresh timer.
    func hasScheduledRefreshTimer(for pageID: UUID) -> Bool {
        refreshTimers[pageID] != nil
    }

    var managedPageCount: Int {
        managedPages.count
    }

    private func debugDump(note: String) {
        let configuration = store.configuration
        let pagesByID = Dictionary(uniqueKeysWithValues: configuration.pages.map { ($0.id, $0) })
        var lines: [String] = [
            "[\(note)] enabled=\(configuration.isEnabled) hidden=\(isGloballyHidden)",
            "displays=" + screenProviding.displays().map { "\($0.frame)" }.joined(separator: ",")
        ]
        for (pageID, view) in managedPages.sorted(by: { "\($0.key)" < "\($1.key)" }) {
            let size = resolvedSize(for: pageID)
            let stored = pagesByID[pageID]
            let host = (view.window as? WebMaskPassiveContainer) != nil
                ? "passive"
                : (interactiveHosts[pageID] != nil ? "window" : "none")
            lines.append(
                "page \(pageID.uuidString.prefix(8)) preset=\(stored?.positionPreset.rawValue ?? "none") storedOffset=(\(stored?.offsetX ?? -1),\(stored?.offsetY ?? -1)) size=(\(size.width),\(size.height)) screenFrame=\(view.screenFrame) interactive=\(view.isInteractive) host=\(host)"
            )
        }
        for (displayID, container) in passiveContainers.sorted(by: { $0.key < $1.key }) {
            lines.append(
                "passive display=\(displayID) frame=\(container.frame) subviews=\(container.containerView.subviews.count) ignoresMouse=\(container.ignoresMouseEvents)"
            )
        }
        for (pageID, host) in interactiveHosts.sorted(by: { "\($0.key)" < "\($1.key)" }) {
            lines.append("interactive \(pageID.uuidString.prefix(8)) frame=\(host.frame)")
        }
        WebMaskDiagnostics.log(lines.joined(separator: "\n"))
    }
}
