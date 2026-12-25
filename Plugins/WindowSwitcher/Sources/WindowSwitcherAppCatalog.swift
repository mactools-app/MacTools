import AppKit
import ApplicationServices
import Foundation

struct WindowSwitcherOpening {
    let entries: [WindowSwitcherAppEntry]
    let focusedWindowID: String?
}

@MainActor
protocol WindowSwitcherCatalog: AnyObject {
    var onChange: (() -> Void)? { get set }
    var listingPolicy: WindowSwitcherListingPolicy { get set }
    func start()
    func stop()
    func refresh()
    func prepareForInvocation(sortMode: WindowSwitcherSortMode)
    func opening(sortMode: WindowSwitcherSortMode, deadlineReached: Bool) -> WindowSwitcherOpening?
    func cancelInvocation()
    func entries(sortMode: WindowSwitcherSortMode) -> [WindowSwitcherAppEntry]
    func activate(_ entry: WindowSwitcherAppEntry, intent: WindowSwitcherActivationIntent) async -> WindowSwitcherActionResult
    func closeWindow(_ entry: WindowSwitcherAppEntry) async -> WindowSwitcherActionResult
    func quitApplication(_ entry: WindowSwitcherAppEntry) -> WindowSwitcherActionResult
}

extension WindowSwitcherCatalog {
    func prepareForInvocation(sortMode: WindowSwitcherSortMode) { refresh() }
    func cancelInvocation() {}

    var listingPolicy: WindowSwitcherListingPolicy {
        get { .default }
        set { _ = newValue }
    }
}

@MainActor
final class WindowSwitcherAppCatalog: WindowSwitcherCatalog {
    struct Application {
        struct Presentation {
            var localizedName: String?
            var icon: NSImage?
            var isHidden: Bool
            var isActive: Bool
        }

        var processIdentifier: pid_t
        var bundleIdentifier: String?
        var bundlePath: String?
        var localizedName: String?
        var icon: NSImage? = nil
        var launchDate: Date? = nil
        var lifetime: UUID? = nil
        var isRegular = true
        var isHidden = false
        var isActive = false
        var loadPresentation: (() -> Presentation)? = nil

        func withPresentation() -> Application {
            guard let loadPresentation else { return self }
            let presentation = loadPresentation()
            var result = self
            result.localizedName = presentation.localizedName
            result.icon = presentation.icon
            result.isHidden = presentation.isHidden
            result.isActive = presentation.isActive
            result.loadPresentation = nil
            return result
        }
    }

    struct DiscoveryEnvironment {
        var applications: (() -> [Application])? = nil
        var isAccessibilityTrusted: () -> Bool = { AXIsProcessTrusted() }
        var isDragging: () -> Bool = { CGEventSource.buttonState(.combinedSessionState, button: .left) }
        var foregroundPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    }

    private struct LaunchCheck {
        enum Retry { case waiting, queued, reading, complete }

        let pid: pid_t
        let id = UUID()
        var isOpening = false
        var scan: WindowSwitcherScan?
        var retry: Retry?
        var focusRevision = UUID()
    }

    var onChange: (() -> Void)?
    private(set) var isInitialDiscoveryComplete = false
    private(set) var isInvocationReady = false
    private(set) var unavailableApplicationCount = 0
    var focusedWindowID: String? { publication.recency.focusedID }
    var listingPolicy = WindowSwitcherListingPolicy.default {
        didSet {
            guard listingPolicy != oldValue else { return }
            rebuildPublication()
            onChange?()
        }
    }
    private struct ScreenGeometry {
        let rect: CGRect
        let id: UInt32?
        let name: String
    }

    private struct IndexedRecords {
        var byPID: [pid_t: [WindowSwitcherWindowRecord]] = [:]
        var byHost: [pid_t: [WindowSwitcherWindowRecord]] = [:]
        var byWindowNumber: [CGWindowID: [WindowSwitcherWindowRecord]] = [:]
        var helpersByHost: [pid_t: Set<pid_t>] = [:]
    }

    private var processMapping = WindowSwitcherProcessMapping.Snapshot()
    private var processMappingVersion: UInt64 = 0
    private var helperPIDsByHost: [pid_t: Set<pid_t>] = [:]
    private var expectedHostPIDs: Set<pid_t> = []
    private let notificationCenter: NotificationCenter
    private let accessFactory: @Sendable (pid_t) -> any WindowSwitcherAXAccess
    private var observers: [NSObjectProtocol] = []
    private var workers: [pid_t: WindowSwitcherProcessWorker] = [:]
    private var snapshots: [pid_t: [WindowSwitcherAppEntry]] = [:]
    private var launchRetryRemovedNumbers: [pid_t: Set<CGWindowID>] = [:]
    private var completeWindowLists: [pid_t: WindowSwitcherPublishedWindows.CompleteWindowList] = [:]
    private var inFlight: Set<pid_t> = []
    // Kept across stop/start until the actual worker returns.
    private var activeScanCount = 0
    private var dirtyHosts: Set<pid_t> = []
    private var pendingInvalidations: Set<pid_t> = []
    private var pendingRecordsInvalidation = false
    private var applicationsByPID: [pid_t: Application] = [:]
    private var mappingCandidates: [WindowSwitcherProcessMapping.Candidate] = []
    private let applicationInventory: WindowSwitcherApplicationInventory?
    private static let maximumConcurrentScans = 4
    private var unavailable: Set<pid_t> = []
    private var timer: Timer?
    private var running = false
    private var invalidationTask: Task<Void, Never>?
    private var publicationTask: Task<Void, Never>?
    private var publicationDirty = false
    private var removedProcesses: Set<pid_t> = []
    private var pendingFocus: [pid_t: (id: String?, unavailable: Bool)] = [:]
    private var windowRecordsPending = false
    private var sleeping = false
    private var sessionInactive = false
    private var suspended: Bool { sleeping || sessionInactive }
    private var invocationGeneration = UUID()
    private var invocationRequiredHosts: Set<pid_t> = []
    private var invocationRequiresRecords = false
    private var hasApplicationInventory = false
    private var appsAwaitingFirstForeground: Set<pid_t> = []
    private var foregroundPID: pid_t?
    private var launchCheck: LaunchCheck?
    private var openingLaunchPID: pid_t? { launchCheck?.isOpening == true ? launchCheck?.pid : nil }
    private var launchRetryTask: Task<Void, Never>?
    private var launchCheckUpdated = false
    private let allSpacesCatalog: WindowSwitcherWindowRecords
    private let discovery: DiscoveryEnvironment
    private var publication = WindowSwitcherPublishedWindows()
    private var publishedEntriesByID: [String: WindowSwitcherAppEntry] = [:]
    private var publishedEntriesByPID: [pid_t: [WindowSwitcherAppEntry]] = [:]
    private var hasAwaitingWindowConfirmation = false
    private var cachedFixedEntries: [WindowSwitcherAppEntry]?
    private var cachedRecentEntries: [WindowSwitcherAppEntry]?
    private let hostWindows = WindowSwitcherHostWindows()
    private var allSpacesRecordsAreFresh = false
    private var windowRecordsStartedAt: ContinuousClock.Instant?
    private var allSpacesRecords: [WindowSwitcherWindowRecord] = []
    private var allSpacesRecordsByPID: [pid_t: [WindowSwitcherWindowRecord]] = [:]
    private var allSpacesRecordsByHost: [pid_t: [WindowSwitcherWindowRecord]] = [:]
    private var allSpacesRecordsByWindowNumber: [CGWindowID: [WindowSwitcherWindowRecord]] = [:]
    private var allSpacesRefreshTask: Task<Void, Never>?
    private var allSpacesGeneration = UUID()
    private var didReadAllSpaces = false

    init(notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         accessFactory: @escaping @Sendable (pid_t) -> any WindowSwitcherAXAccess = { _ in SystemWindowSwitcherAXAccess() },
         allSpacesCatalog: WindowSwitcherWindowRecords = WindowSwitcherWindowRecords(),
         discovery: DiscoveryEnvironment = DiscoveryEnvironment()) {
        self.notificationCenter = notificationCenter
        self.accessFactory = accessFactory
        self.allSpacesCatalog = allSpacesCatalog
        self.discovery = discovery
        applicationInventory = discovery.applications == nil ? WindowSwitcherApplicationInventory() : nil
    }

    func start() {
        guard !running else { return }
        running = true
        let lifecycle = allSpacesGeneration
        applicationInventory?.onChange = { [weak self] pids in
            guard let self, running else { return }
            reloadApplications()
            invalidate(processIdentifiers: pids, windowRecords: true)
        }
        applicationInventory?.start()
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification] {
            observers.append(notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                if name == NSWorkspace.didActivateApplicationNotification, let pid {
                    MainActor.assumeIsolated {
                        guard let self, self.running, self.allSpacesGeneration == lifecycle else { return }
                        self.observeForeground(pid)
                    }
                }
                Task { @MainActor [weak self] in
                    guard let self, running, allSpacesGeneration == lifecycle else { return }
                    applicationInventory?.reconcile(notify: false)
                    if let pid { applicationInventory?.reload(processIdentifier: pid) }
                    reloadApplications()
                    if let pid { invalidate(processIdentifiers: [pid], windowRecords: true) }
                    else { refresh() }
                }
            })
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                if name == NSWorkspace.activeSpaceDidChangeNotification {
                    MainActor.assumeIsolated {
                        guard let self, self.running, self.allSpacesGeneration == lifecycle else { return }
                        self.invalidateLaunchFocus()
                    }
                }
                Task { @MainActor [weak self] in
                    guard let self, running, allSpacesGeneration == lifecycle else { return }
                    if name == NSWorkspace.didWakeNotification { sleeping = false }
                    if name == NSWorkspace.sessionDidBecomeActiveNotification { sessionInactive = false }
                    refresh()
                }
            })
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, running, allSpacesGeneration == lifecycle else { return }
                    if name == NSWorkspace.willSleepNotification { sleeping = true }
                    if name == NSWorkspace.sessionDidResignActiveNotification { sessionInactive = true }
                }
            })
        }
        // Recover omitted/unsupported AX events without continuously scanning
        // every application. Invocation always requests its own reconciliation.
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, allSpacesGeneration == lifecycle else { return }
                refresh()
            }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    func stop() {
        running = false
        sleeping = false
        sessionInactive = false
        invalidationTask?.cancel(); invalidationTask = nil
        publicationTask?.cancel(); publicationTask = nil
        publicationDirty = false
        removedProcesses.removeAll()
        pendingFocus.removeAll()
        applicationInventory?.stop()
        allSpacesGeneration = UUID()
        invocationGeneration = UUID()
        invocationRequiredHosts.removeAll()
        invocationRequiresRecords = false
        clearLaunchCheck()
        launchCheckUpdated = false
        hasApplicationInventory = false
        appsAwaitingFirstForeground.removeAll()
        foregroundPID = nil
        launchRetryRemovedNumbers.removeAll()
        isInvocationReady = false
        windowRecordsPending = false
        allSpacesRefreshTask?.cancel(); allSpacesRefreshTask = nil
        allSpacesCatalog.stop()
        allSpacesRecords.removeAll()
        allSpacesRecordsByPID.removeAll()
        allSpacesRecordsByHost.removeAll()
        allSpacesRecordsByWindowNumber.removeAll()
        publication = WindowSwitcherPublishedWindows()
        publishedEntriesByID.removeAll()
        publishedEntriesByPID.removeAll()
        hasAwaitingWindowConfirmation = false
        cachedFixedEntries = nil
        cachedRecentEntries = nil
        hostWindows.reset()
        allSpacesRecordsAreFresh = false
        windowRecordsStartedAt = nil
        didReadAllSpaces = false
        isInitialDiscoveryComplete = false
        expectedHostPIDs = []
        processMapping = WindowSwitcherProcessMapping.Snapshot()
        processMappingVersion &+= 1
        mappingCandidates.removeAll()
        applicationsByPID.removeAll()
        helperPIDsByHost.removeAll()
        dirtyHosts.removeAll()
        pendingInvalidations.removeAll()
        pendingRecordsInvalidation = false
        timer?.invalidate(); timer = nil
        observers.forEach(notificationCenter.removeObserver); observers.removeAll()
        workers.values.forEach { $0.stop() }; workers.removeAll()
        snapshots.removeAll(); inFlight.removeAll(); unavailable.removeAll()
        completeWindowLists.removeAll()
        unavailableApplicationCount = 0
    }

    /// Coalesces events by owner. A dirty host remains queued when a scan is in
    /// flight, so changes arriving during that scan get one follow-up read.
    func invalidate(processIdentifiers: Set<pid_t>, windowRecords: Bool, eventKind: WindowSwitcherProcessEvent.Kind? = nil) {
        guard running else { return }
        let checkPID = eventKind != .metadata ? launchCheck?.pid : nil
        var shouldInvalidateLaunchFocus = false
        for pid in processIdentifiers {
            let host = processMapping.host(for: pid)
            if host == checkPID { shouldInvalidateLaunchFocus = true }
            if expectedHostPIDs.contains(host) { pendingInvalidations.insert(host) }
        }
        if shouldInvalidateLaunchFocus { invalidateLaunchFocus() }
        pendingRecordsInvalidation = pendingRecordsInvalidation || windowRecords
        if processIdentifiers.contains(ProcessInfo.processInfo.processIdentifier) { markPublicationDirty() }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard running, !suspended, invalidationTask == nil else { return }
        invalidationTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            invalidationTask = nil
            applyInvalidations()
            drainRefreshes()
        }
    }

    private func applyInvalidations() {
        for pid in pendingInvalidations where expectedHostPIDs.contains(pid) {
            dirtyHosts.insert(pid)
        }
        pendingInvalidations.removeAll()
        windowRecordsPending = windowRecordsPending || pendingRecordsInvalidation
        pendingRecordsInvalidation = false
    }

    func refresh() {
        guard running, !suspended else { return }
        applicationInventory?.reconcile(notify: false)
        reloadApplications()
        applyInvalidations()
        dirtyHosts.formUnion(expectedHostPIDs)
        windowRecordsPending = true
        markPublicationDirty()
        drainRefreshes()
    }

    func prepareForInvocation(sortMode: WindowSwitcherSortMode) {
        guard running else { return }
        cancelInvocation()
        invocationGeneration = UUID()
        isInvocationReady = false
        applicationInventory?.reconcile(notify: false)
        reloadApplications()
        if sortMode == .recentUse, let pid = launchCheck?.pid, expectedHostPIDs.contains(pid) {
            launchCheck?.isOpening = true
            launchCheck?.scan = nil
            pendingFocus.removeValue(forKey: pid)
        }
        applyInvalidations()
        invocationRequiredHosts = expectedHostPIDs
        invocationRequiresRecords = true
        dirtyHosts.formUnion(expectedHostPIDs)
        windowRecordsPending = true
        markPublicationDirty()
        drainRefreshes()
    }

    func cancelInvocation() {
        launchCheck?.isOpening = false
        if launchCheck?.retry == .waiting || launchCheck?.retry == .queued {
            launchCheck?.retry = nil
        }
        launchRetryTask?.cancel()
        launchRetryTask = nil
    }

    private func clearLaunchCheck() {
        cancelInvocation()
        launchCheck = nil
    }

    private func invalidateLaunchFocus() {
        launchCheck?.focusRevision = UUID()
        launchCheck?.scan = nil
    }

    private func observeForeground(_ pid: pid_t?) {
        if foregroundPID != pid {
            foregroundPID = pid
            if launchCheck != nil {
                clearLaunchCheck()
                launchCheckUpdated = true
                schedulePublication()
            }
        }
        if let pid, expectedHostPIDs.contains(pid), appsAwaitingFirstForeground.remove(pid) != nil {
            launchCheck = LaunchCheck(pid: pid)
        }
    }

    private func reloadApplications() {
        let oldMapping = processMapping
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let runningApps = discovery.applications?() ?? applicationInventory?.applications ?? []
        if hasApplicationInventory {
            let launchPID = launchCheck?.pid
            var launchCheckReplaced = false
            for app in runningApps {
                let pid = app.processIdentifier
                if let previous = applicationsByPID[pid],
                   previous.lifetime == app.lifetime, previous.launchDate == app.launchDate { continue }
                appsAwaitingFirstForeground.insert(pid)
                if pid == launchPID { launchCheckReplaced = true }
            }
            if launchCheckReplaced {
                clearLaunchCheck()
                launchCheckUpdated = true
                schedulePublication()
            }
        }
        hasApplicationInventory = true
        var nextApplicationsByPID: [pid_t: Application] = [:]
        nextApplicationsByPID.reserveCapacity(runningApps.count)
        var candidates: [WindowSwitcherProcessMapping.Candidate] = []
        candidates.reserveCapacity(runningApps.count)
        for app in runningApps {
            if nextApplicationsByPID[app.processIdentifier] == nil {
                nextApplicationsByPID[app.processIdentifier] = app
            }
            candidates.append(.init(processIdentifier: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier, bundlePath: app.bundlePath, isRegular: app.isRegular))
        }
        applicationsByPID = nextApplicationsByPID
        candidates.sort { $0.processIdentifier < $1.processIdentifier }
        if candidates != mappingCandidates {
            mappingCandidates = candidates
            processMapping = WindowSwitcherProcessMapping.snapshot(candidates: candidates, ownPID: ownPID)
            processMappingVersion &+= 1
            rebuildAllSpacesHostMapping()
        }
        var nextExpectedHosts = Set<pid_t>()
        nextExpectedHosts.reserveCapacity(runningApps.count)
        for app in runningApps where app.isRegular && app.processIdentifier != ownPID && app.processIdentifier > 0 {
            if processMapping.host(for: app.processIdentifier) == app.processIdentifier {
                nextExpectedHosts.insert(app.processIdentifier)
            }
        }
        expectedHostPIDs = nextExpectedHosts
        appsAwaitingFirstForeground.formIntersection(applicationsByPID.keys)
        observeForeground(discovery.foregroundPID())
        if let pid = launchCheck?.pid, !expectedHostPIDs.contains(pid) { clearLaunchCheck() }
        var liveWorkerPIDs = expectedHostPIDs
        for helpers in helperPIDsByHost.values {
            liveWorkerPIDs.formUnion(helpers)
        }
        var staleWorkerPIDs: [pid_t] = []
        for (pid, worker) in workers {
            guard liveWorkerPIDs.contains(pid), let app = applicationsByPID[pid],
                  worker.launchDate == app.launchDate,
                  worker.applicationLifetime == app.lifetime else {
                staleWorkerPIDs.append(pid)
                continue
            }
        }
        for pid in staleWorkerPIDs {
            workers.removeValue(forKey: pid)?.stop()
            inFlight.remove(pid)
            unavailable.remove(pid)
            snapshots.removeValue(forKey: pid)
            launchRetryRemovedNumbers.removeValue(forKey: pid)
            completeWindowLists.removeValue(forKey: pid)
            pendingFocus.removeValue(forKey: pid)
            removedProcesses.insert(pid)
            dirtyHosts.insert(oldMapping.host(for: pid))
            markPublicationDirty()
        }
        var staleSnapshotPIDs: [pid_t] = []
        for pid in snapshots.keys where !expectedHostPIDs.contains(pid) {
            staleSnapshotPIDs.append(pid)
        }
        for pid in staleSnapshotPIDs {
            snapshots.removeValue(forKey: pid)
            launchRetryRemovedNumbers.removeValue(forKey: pid)
            completeWindowLists.removeValue(forKey: pid)
            removedProcesses.insert(pid)
            markPublicationDirty()
        }
        dirtyHosts.formIntersection(expectedHostPIDs)
        invocationRequiredHosts.formIntersection(expectedHostPIDs)
        for pid in expectedHostPIDs where snapshots[pid] == nil {
            dirtyHosts.insert(pid)
        }
    }

    private func drainRefreshes() {
        guard running, !suspended else { return }
        guard discovery.isAccessibilityTrusted() else {
            onChange?()
            return
        }
        // Preserve pending work during tracking; the short retry exists only
        // while a user drag prevents a requested refresh from proceeding.
        guard !discovery.isDragging() else { scheduleRefresh(); return }
        if windowRecordsPending { refreshAllSpaces() }
        if activeScanCount < Self.maximumConcurrentScans, !dirtyHosts.isEmpty {
            let launchPID = openingLaunchPID
            var activePIDs: [pid_t] = []
            var inactivePIDs: [pid_t] = []
            inactivePIDs.reserveCapacity(dirtyHosts.count)
            for pid in dirtyHosts {
                if pid == launchPID || activeWorkerPID(for: pid) != nil {
                    activePIDs.append(pid)
                } else {
                    inactivePIDs.append(pid)
                }
            }
            activePIDs.sort()
            inactivePIDs.sort()
            let pids = activePIDs + inactivePIDs
            for pid in pids {
                guard activeScanCount < Self.maximumConcurrentScans else { break }
                guard !inFlight.contains(pid), let application = applicationsByPID[pid] else { continue }
                let worker = ensureWorker(pid: pid, launchDate: application.launchDate, applicationLifetime: application.lifetime)
                dirtyHosts.remove(pid)
                inFlight.insert(pid)
                activeScanCount += 1
                let app = application.withPresentation()
                let invocation = invocationGeneration
                let handoffID = openingLaunchPID == pid ? launchCheck?.id : nil
                let focusRevision = launchCheck?.focusRevision
                let isRetry = handoffID != nil && launchCheck?.retry == .queued
                if isRetry { launchCheck?.retry = .reading }
                let recordsBeforeScan = allSpacesRecords
                let hostRecordsBeforeScan = allSpacesRecordsByHost[pid] ?? []
                let mappingVersionBeforeScan = processMappingVersion
                Task { [weak self] in
                    defer {
                        if let self {
                            activeScanCount -= 1
                            drainRefreshes()
                        }
                    }
                    let startedAt = ContinuousClock.now
                    let result = await worker.scan()
                    guard let self, running, workers[pid] === worker else { return }
                    var cachedScreens: [ScreenGeometry]?
                    var entries = windowEntries(from: result, app: app, ownerPID: pid, screens: &cachedScreens)
                    var helperUnavailable = false
                    var helperFocusIDs: [pid_t: String] = [:]
                    var completedHelpers = Set<pid_t>()
                    if let helpers = helperPIDsByHost[pid], !helpers.isEmpty {
                        var claimedWindowNumbers = Set<CGWindowID>()
                        var hasClaimedHostEntries = false
                        for helperPID in helpers.sorted() {
                            guard let helperApp = applicationsByPID[helperPID] else { continue }
                            let helperWorker = ensureWorker(pid: helperPID, launchDate: helperApp.launchDate,
                                                            applicationLifetime: helperApp.lifetime)
                            let helperScan = await helperWorker.scan()
                            guard running, workers[pid] === worker else { return }
                            guard workers[helperPID] === helperWorker else { continue }
                            if helperScan.unavailable { helperUnavailable = true }
                            helperFocusIDs[helperPID] = helperScan.focusedID
                            completedHelpers.insert(helperPID)
                            let helperEntries = windowEntries(from: helperScan, app: app, ownerPID: helperPID, screens: &cachedScreens)
                            if !hasClaimedHostEntries {
                                hasClaimedHostEntries = true
                                claimedWindowNumbers.reserveCapacity(entries.count + helperEntries.count)
                                entries.removeAll { entry in
                                    guard let number = entry.windowNumber else { return false }
                                    return !claimedWindowNumbers.insert(number).inserted
                                }
                            }
                            for entry in helperEntries {
                                if let number = entry.windowNumber {
                                    guard claimedWindowNumbers.insert(number).inserted else { continue }
                                }
                                entries.append(entry)
                            }
                        }
                    }
                    inFlight.remove(pid)
                    let unavailableScan = result.unavailable || helperUnavailable
                    if unavailableScan { unavailable.insert(pid) } else { unavailable.remove(pid) }
                    unavailableApplicationCount = unavailable.count
                    if let handoffID, launchCheck?.id == handoffID {
                        if (invocation == invocationGeneration || isRetry), openingLaunchPID == pid,
                           launchCheck?.focusRevision == focusRevision {
                            launchCheck?.scan = result
                        }
                        if isRetry { launchCheck?.retry = .complete }
                        launchCheckUpdated = true
                    }
                    // A failed window-list read cannot supersede the last AX exclusions.
                    if isRetry, !result.windowListReadSucceeded {
                        schedulePublication()
                        return
                    }
                    let previous = snapshots[pid]
                    if isRetry, unavailableScan, let previous {
                        let liveIDs = Set(result.windows.map(\.id))
                        var removedNumbers = Set<CGWindowID>()
                        for entry in previous {
                            guard entry.axWorkerPID == pid, let id = entry.workerWindowID,
                                  !liveIDs.contains(id), let number = entry.windowNumber else { continue }
                            removedNumbers.insert(number)
                        }
                        launchRetryRemovedNumbers[pid] = removedNumbers.isEmpty ? nil : removedNumbers
                        // An incomplete metadata read does not undo an earlier AX
                        // confirmation that excluded unverified current-Space rows.
                        if let empty = previous.first(where: { !$0.isWindowEntry && !$0.metadataUnavailable }) {
                            entries.append(empty)
                        }
                    }
                    var verified = Set<CGWindowID>()
                    for entry in entries where !entry.metadataUnavailable {
                        if let number = entry.windowNumber { verified.insert(number) }
                    }
                    if let excluded = launchRetryRemovedNumbers[pid] {
                        // A later AX read can confirm a window with a reused number.
                        // Merely reading the other windows does not clear the exclusion.
                        let remaining = excluded.subtracting(verified)
                        launchRetryRemovedNumbers[pid] = remaining.isEmpty ? nil : remaining
                    }
                    let currentHelpers = helperPIDsByHost[pid]
                    let allWorkersRead = currentHelpers.map { $0.isSubset(of: completedHelpers) } ?? true
                    let previousList = completeWindowLists[pid]
                    if !unavailableScan, allWorkersRead {
                        let listReadAt = result.windowListReadAt ?? startedAt
                        let windowServerNumbersAtEmptyRead = entries.isEmpty
                            ? emptyListExclusions(for: pid, readAt: listReadAt,
                                                  recordsBeforeScan: recordsBeforeScan,
                                                  hostRecordsBeforeScan: hostRecordsBeforeScan,
                                                  mappingVersionBeforeScan: mappingVersionBeforeScan,
                                                  previousList: previousList) : nil
                        completeWindowLists[pid] = .init(startedAt: listReadAt, windowNumbers: verified,
                            windowServerNumbersAtEmptyRead: windowServerNumbersAtEmptyRead, previous: previousList)
                    } else if !verified.isEmpty {
                        // A partial read proves presence, never absence.
                        completeWindowLists[pid]?.windowNumbers.formUnion(verified)
                    }
                    let completeList = completeWindowLists[pid]
                    if !result.windowListReadSucceeded, entries.isEmpty, let previous, !previous.isEmpty {
                        entries = previous.map { var entry = $0; entry.metadataUnavailable = true; return entry }
                    } else if entries.isEmpty, !unavailableScan || isRetry || previous?.isEmpty == false {
                        // Keep app metadata for WindowServer rows even if an incomplete
                        // read could not produce any current AX windows.
                        let application = WindowSwitcherAppEntry(id: "app:\(worker.lifetime)", processIdentifier: pid,
                            bundleIdentifier: app.bundleIdentifier, appName: app.localizedName ?? "App",
                            windowTitle: nil, icon: app.icon, windowElement: nil, isMinimized: false,
                            applicationLaunchDate: app.launchDate, shortcutToken: nil, isHidden: app.isHidden,
                            metadataUnavailable: unavailableScan || !allWorkersRead)
                        entries = [application]
                    }
                    snapshots[pid] = entries
                    let changedWindowListFreshness = windowRecordsStartedAt.map { capturedAt in
                        (previousList.map { $0.startedAt > capturedAt } == true)
                            != (completeList.map { $0.startedAt > capturedAt } == true)
                    } ?? false
                    if previous != entries || changedWindowListFreshness
                        || previousList?.windowNumbers != completeList?.windowNumbers
                        || previousList?.windowServerNumbersAtEmptyRead != completeList?.windowServerNumbersAtEmptyRead {
                        markPublicationDirty()
                    }
                    if openingLaunchPID != pid, let activePID = activeWorkerPID(for: pid) {
                        pendingFocus[pid] = (activePID == pid ? result.focusedID : helperFocusIDs[activePID], unavailableScan)
                        markPublicationDirty()
                    }
                    if invocation == invocationGeneration {
                        invocationRequiredHosts.remove(pid)
                    }
                    schedulePublication()
                }
            }
        }
        schedulePublication()
    }

    private func activeWorkerPID(for hostPID: pid_t) -> pid_t? {
        if let helpers = helperPIDsByHost[hostPID], !helpers.isEmpty {
            var smallestActiveHelper: pid_t?
            for helperPID in helpers where applicationsByPID[helperPID]?.isActive == true {
                if let current = smallestActiveHelper {
                    if helperPID < current { smallestActiveHelper = helperPID }
                } else {
                    smallestActiveHelper = helperPID
                }
            }
            if let smallestActiveHelper { return smallestActiveHelper }
        }
        return applicationsByPID[hostPID]?.isActive == true ? hostPID : nil
    }

    func entries(sortMode: WindowSwitcherSortMode) -> [WindowSwitcherAppEntry] {
        switch sortMode {
        case .recentUse:
            if let cachedRecentEntries { return cachedRecentEntries }
            let filtered = WindowSwitcherListing.apply(publication.entries, policy: listingPolicy)
            let sorted = publication.recency.sort(filtered)
            cachedRecentEntries = sorted
            return sorted
        case .fixed:
            if let cachedFixedEntries { return cachedFixedEntries }
            let filtered = WindowSwitcherListing.apply(publication.entries, policy: listingPolicy)
            let sorted = Self.sortFixed(filtered)
            cachedFixedEntries = sorted
            return sorted
        }
    }

    private static func sortFixed(_ entries: [WindowSwitcherAppEntry]) -> [WindowSwitcherAppEntry] {
        guard entries.count > 1 else { return entries }
        var keys: [(index: Int, appName: String, displayName: String, id: String)] = []
        keys.reserveCapacity(entries.count)
        for index in entries.indices {
            let entry = entries[index]
            keys.append((index, entry.appName, fastDisplayName(for: entry), entry.id))
        }
        keys.sort { lhs, rhs in
            let appOrder: ComparisonResult = lhs.appName == rhs.appName
                ? .orderedSame
                : lhs.appName.localizedCaseInsensitiveCompare(rhs.appName)
            let order: ComparisonResult
            if appOrder == .orderedSame {
                order = lhs.displayName == rhs.displayName
                    ? .orderedSame
                    : lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            } else {
                order = appOrder
            }
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
        var sorted: [WindowSwitcherAppEntry] = []
        sorted.reserveCapacity(entries.count)
        for key in keys {
            sorted.append(entries[key.index])
        }
        return sorted
    }

    private static func fastDisplayName(for entry: WindowSwitcherAppEntry) -> String {
        if let title = entry.windowTitle, !title.isEmpty {
            let utf8 = title.utf8
            if let first = utf8.first, let last = utf8.last,
               first > 0x20, first < 0x7F, last > 0x20, last < 0x7F {
                return title
            }
        }
        return entry.displayName
    }

    func opening(sortMode: WindowSwitcherSortMode, deadlineReached: Bool = false) -> WindowSwitcherOpening? {
        guard !invocationRequiresRecords else { return nil }
        publishCompletedUpdates()
        guard isInvocationReady else { return nil }
        var focusedID = focusedWindowID
        var inferredID: String?
        if let check = launchCheck, check.isOpening, discovery.foregroundPID() == check.pid, expectedHostPIDs.contains(check.pid) {
            focusedID = nil
            if let scan = check.scan, let id = scan.focusedID,
               let window = launchWindow(pid: check.pid, workerID: id) {
                publication.recency.record(window.id)
                invalidateRecentEntriesCache()
                focusedID = window.id
            } else if let scan = check.scan, let window = inferLaunchWindow(pid: check.pid, scan: scan) {
                focusedID = window.id
                inferredID = window.id
            } else if !deadlineReached, check.retry != .complete || check.scan == nil || awaitsLaunchWindow(check) {
                // The ordinary refresh can supply focus after the targeted retry.
                if check.retry == nil { scheduleLaunchRetry(for: check.pid) }
                return nil
            }
        }
        let sortedEntries = entries(sortMode: sortMode)
        var rows = hasAwaitingWindowConfirmation
            ? sortedEntries.filter { !$0.isAwaitingWindowConfirmation }
            : sortedEntries
        if let inferredID, let index = rows.firstIndex(where: { $0.id == inferredID }) {
            let row = rows.remove(at: index)
            rows.insert(row, at: 0)
        }
        guard !rows.isEmpty else { return nil }
        if openingLaunchPID != nil { clearLaunchCheck() }
        let focus: String?
        if let focusedID,
           let entry = publishedEntriesByID[focusedID],
           !entry.isAwaitingWindowConfirmation,
           listingPolicy.admits(entry) {
            focus = focusedID
        } else {
            focus = nil
        }
        return WindowSwitcherOpening(entries: rows, focusedWindowID: focus)
    }

    private func launchWindow(pid: pid_t, workerID: String) -> WindowSwitcherAppEntry? {
        guard activeWorkerPID(for: pid).map({ $0 == pid }) != false else { return nil }
        guard let pidEntries = publishedEntriesByPID[pid] else { return nil }
        return pidEntries.first {
            $0.axWorkerPID == pid && $0.workerWindowID == workerID
                && $0.windowElement != nil && !$0.metadataUnavailable && !$0.isHidden
                && !$0.isMinimized && !$0.isOnOtherDesktop && listingPolicy.admits($0)
        }
    }

    private func awaitsLaunchWindow(_ check: LaunchCheck) -> Bool {
        guard let scan = check.scan, allSpacesRecordsAreFresh else { return false }
        guard let pidRecords = allSpacesRecordsByPID[check.pid], !pidRecords.isEmpty else { return false }
        // A record can justify waiting for AX without supplying focus or a row.
        var resolvedNumbers = launchRetryRemovedNumbers[check.pid] ?? []
        for window in scan.windows where !window.unavailable {
            if let number = window.windowNumber { resolvedNumbers.insert(number) }
        }
        let includeFullscreen = listingPolicy.includesFullscreenSpaceWindows
        return pidRecords.contains {
            $0.isOnScreen == true && $0.isOnActiveSpace != false
                && !resolvedNumbers.contains($0.windowNumber)
                && (includeFullscreen || $0.isOnFullscreenSpace != true)
        }
    }

    private func inferLaunchWindow(pid: pid_t, scan: WindowSwitcherScan) -> WindowSwitcherAppEntry? {
        guard !scan.reportedFocusedWindow, !scan.unavailable, allSpacesRecordsAreFresh,
              scan.windows.count == 1, let observed = scan.windows.first,
              let number = observed.windowNumber, !dirtyHosts.contains(pid), !inFlight.contains(pid)
        else { return nil }
        var publishedWindowCount = 0
        for entry in publishedEntriesByPID[pid] ?? [] where entry.isWindowEntry {
            publishedWindowCount += 1
            if publishedWindowCount > 1 { return nil }
        }
        guard publishedWindowCount == 1 else { return nil }
        var singleVisible: WindowSwitcherWindowRecord?
        for record in allSpacesRecordsByHost[pid] ?? []
            where record.isOnScreen == true && record.isOnActiveSpace != false {
            if singleVisible != nil { return nil }
            singleVisible = record
        }
        guard let visible = singleVisible, visible.windowNumber == number,
              visible.processIdentifier == pid else { return nil }
        return launchWindow(pid: pid, workerID: observed.id)
    }

    private func scheduleLaunchRetry(for pid: pid_t) {
        launchCheck?.retry = .waiting
        let invocation = invocationGeneration
        launchRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, invocation == invocationGeneration, launchCheck?.pid == pid else { return }
            launchRetryTask = nil
            guard discovery.foregroundPID() == pid, expectedHostPIDs.contains(pid) else {
                clearLaunchCheck()
                launchCheckUpdated = true
                schedulePublication()
                return
            }
            launchCheck?.retry = .queued
            dirtyHosts.insert(pid)
            drainRefreshes()
        }
    }

    private func ensureWorker(pid: pid_t, launchDate: Date?, applicationLifetime: UUID? = nil) -> WindowSwitcherProcessWorker {
        if let existing = workers[pid], existing.launchDate == launchDate,
           existing.applicationLifetime == applicationLifetime { return existing }
        workers.removeValue(forKey: pid)?.stop()
        if processMapping.host(for: pid) == pid {
            snapshots.removeValue(forKey: pid)
            launchRetryRemovedNumbers.removeValue(forKey: pid)
            completeWindowLists.removeValue(forKey: pid)
            removedProcesses.insert(pid)
            markPublicationDirty()
        }
        inFlight.remove(pid)
        let created = WindowSwitcherProcessWorker(pid: pid, launchDate: launchDate,
            applicationLifetime: applicationLifetime, access: accessFactory(pid)) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, workers[event.processIdentifier]?.lifetime == event.lifetime else { return }
                invalidate(processIdentifiers: [event.processIdentifier], windowRecords: event.kind.requiresWindowRecords,
                           eventKind: event.kind)
            }
        }
        workers[pid] = created
        return created
    }

    private func windowEntries(from scan: WindowSwitcherScan, app: Application, ownerPID: pid_t,
                               screens: inout [ScreenGeometry]?) -> [WindowSwitcherAppEntry] {
        guard !scan.windows.isEmpty else { return [] }
        let resolvedScreens: [ScreenGeometry]
        if let existing = screens {
            resolvedScreens = existing
        } else {
            let loaded = Self.currentScreenGeometries()
            screens = loaded
            resolvedScreens = loaded
        }
        return scan.windows.map { window in
            var entry = WindowSwitcherAppEntry(id: window.id, processIdentifier: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier, appName: app.localizedName ?? "App",
                windowTitle: window.title, icon: app.icon, windowElement: window.element,
                isMinimized: window.minimized, windowNumber: window.windowNumber, applicationLaunchDate: app.launchDate, shortcutToken: nil)
            entry.bounds = window.bounds
            entry.isHidden = app.isHidden
            entry.metadataUnavailable = window.unavailable
            entry.windowOwnerPID = ownerPID
            entry.axWorkerPID = ownerPID
            entry.isOnFullscreenSpace = window.isFullscreen
            entry.workerWindowID = window.id
            let display = Self.displayContext(for: window.bounds, screens: resolvedScreens)
            entry.displayNameContext = display?.name
            entry.displayID = display?.id
            return entry
        }
    }

    private func processWorker(for entry: WindowSwitcherAppEntry) -> WindowSwitcherProcessWorker? {
        // A compositor owner can differ from the process exposing this AX record.
        // Never redirect a recorded AX identity to another worker.
        if let axWorkerPID = entry.axWorkerPID { return workers[axWorkerPID] }
        if entry.windowElement != nil { return workers[entry.processIdentifier] }
        return workers[entry.owningProcessIdentifier] ?? workers[entry.processIdentifier]
    }

    private func rebuildPublishedEntryIndexes() {
        cachedFixedEntries = nil
        cachedRecentEntries = nil
        publishedEntriesByID.removeAll(keepingCapacity: true)
        publishedEntriesByPID.removeAll(keepingCapacity: true)
        publishedEntriesByID.reserveCapacity(publication.entries.count)
        var hasPending = false
        for entry in publication.entries {
            if publishedEntriesByID[entry.id] == nil {
                publishedEntriesByID[entry.id] = entry
            }
            publishedEntriesByPID[entry.processIdentifier, default: []].append(entry)
            if entry.isAwaitingWindowConfirmation { hasPending = true }
        }
        hasAwaitingWindowConfirmation = hasPending
    }

    private func invalidateRecentEntriesCache() {
        cachedRecentEntries = nil
    }

    private func rebuildAllSpacesHostMapping() {
        allSpacesRecordsByHost.removeAll(keepingCapacity: true)
        helperPIDsByHost.removeAll(keepingCapacity: true)
        for record in allSpacesRecords {
            let owner = record.processIdentifier
            let host = processMapping.host(for: owner)
            allSpacesRecordsByHost[host, default: []].append(record)
            if host != owner {
                helperPIDsByHost[host, default: []].insert(owner)
            }
        }
    }

    private static func indexRecords(
        _ records: [WindowSwitcherWindowRecord],
        processMapping: WindowSwitcherProcessMapping.Snapshot
    ) -> IndexedRecords {
        var indexed = IndexedRecords()
        indexed.byWindowNumber.reserveCapacity(records.count)
        for record in records {
            let owner = record.processIdentifier
            let host = processMapping.host(for: owner)
            indexed.byPID[owner, default: []].append(record)
            indexed.byHost[host, default: []].append(record)
            indexed.byWindowNumber[record.windowNumber, default: []].append(record)
            if host != owner {
                indexed.helpersByHost[host, default: []].insert(owner)
            }
        }
        return indexed
    }

    private static func haveSameWindowRecords(
        _ lhs: [WindowSwitcherWindowRecord],
        _ rhs: [WindowSwitcherWindowRecord]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs == rhs { return true }
        return lhs.sorted { $0.windowNumber < $1.windowNumber }
            == rhs.sorted { $0.windowNumber < $1.windowNumber }
    }

    private static func hasNonWhitespaceContent(_ text: String?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        var needsFallback = false
        for byte in text.utf8 {
            if byte > 0x20 && byte < 0x7F { return true }
            if byte >= 0x80 || (byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x0B && byte != 0x0C) {
                needsFallback = true
            }
        }
        return needsFallback ? !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : false
    }

    private func rebuildPublication() {
        var cachedScreens: [ScreenGeometry]?
        publication.update(snapshots: snapshots, records: allSpacesRecords, recordsAreFresh: allSpacesRecordsAreFresh, localEntries: hostWindows.entries(),
                           helperProcessIdentifiers: helperPIDsByHost,
                           excludedFallbackNumbers: launchRetryRemovedNumbers,
                           completeWindowLists: completeWindowLists,
                           recordsStartedAt: windowRecordsStartedAt,
                           displayContext: { bounds in
                               let resolvedScreens: [ScreenGeometry]
                               if let existing = cachedScreens {
                                   resolvedScreens = existing
                               } else {
                                   let loaded = Self.currentScreenGeometries()
                                   cachedScreens = loaded
                                   resolvedScreens = loaded
                               }
                               return Self.displayContext(for: bounds, screens: resolvedScreens)
                           })
        rebuildPublishedEntryIndexes()
        // Pending windows now carry their own confirmation times.
        for (pid, list) in completeWindowLists where !list.firstOmissions.isEmpty {
            completeWindowLists[pid]?.firstOmissions.removeAll()
        }
        if NSApp.isActive, let focusedID = hostWindows.focusedID {
            publication.recency.observeForeground(
                entries: publishedEntriesByPID[ProcessInfo.processInfo.processIdentifier] ?? [],
                focusedWindowID: focusedID, unavailable: false)
        }
    }

    private func markPublicationDirty() {
        publicationDirty = true
        schedulePublication()
    }

    private func publishWindowRows() {
        guard publicationDirty else { return }
        publicationDirty = false
        for pid in removedProcesses { publication.removeProcess(pid) }
        removedProcesses.removeAll()
        rebuildPublication()
    }

    private func publishCompletedUpdates() {
        publishWindowRows()
        if !pendingFocus.isEmpty {
            var updatedRecency = false
            for (pid, focus) in pendingFocus where activeWorkerPID(for: pid) != nil {
                let entries = publishedEntriesByPID[pid] ?? []
                let id = focus.id.flatMap { targetID in
                    entries.first { ($0.workerWindowID ?? $0.id) == targetID }?.id
                }
                publication.recency.observeForeground(entries: entries, focusedWindowID: id, unavailable: focus.unavailable)
                updatedRecency = true
            }
            pendingFocus.removeAll()
            if updatedRecency { invalidateRecentEntriesCache() }
        }
        isInitialDiscoveryComplete = didReadAllSpaces && expectedHostPIDs.allSatisfy { snapshots[$0] != nil }
        isInvocationReady = isInitialDiscoveryComplete && !invocationRequiresRecords && invocationRequiredHosts.isEmpty
    }

    private func schedulePublication() {
        guard running, publicationTask == nil else { return }
        publicationTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard !Task.isCancelled, let self, running else { return }
            publicationTask = nil
            let oldEntries = publication.entries
            let hadDirtyPublication = publicationDirty
            let oldFocus = focusedWindowID
            let wasComplete = isInitialDiscoveryComplete
            let wasReady = isInvocationReady
            let launchChanged = launchCheckUpdated
            launchCheckUpdated = false
            publishCompletedUpdates()
            let entriesChanged = hadDirtyPublication && oldEntries != publication.entries
            if entriesChanged || oldFocus != focusedWindowID
                || wasComplete != isInitialDiscoveryComplete || wasReady != isInvocationReady || launchChanged {
                onChange?()
            }
        }
    }

    private func refreshAllSpaces() {
        guard allSpacesRefreshTask == nil else { return }
        windowRecordsPending = false
        let generation = allSpacesGeneration
        let invocation = invocationGeneration
        allSpacesRefreshTask = Task { [weak self] in
            guard let self else { return }
            let result = await allSpacesCatalog.freshWindowRecordSnapshot()
            guard !Task.isCancelled, running, allSpacesGeneration == generation else { return }
            allSpacesRefreshTask = nil
            let recordsChanged = allSpacesRecords != result.records
            let oldHelpers = helperPIDsByHost
            let capturedAt = result.startedAt ?? windowRecordsStartedAt
            var needsSpaceConfirmation = false
            let indexed = recordsChanged ? Self.indexRecords(result.records, processMapping: processMapping) : nil
            let recordsByHost = indexed?.byHost ?? allSpacesRecordsByHost
            var changedOwners = Set<pid_t>()
            if let indexed {
                for (ownerPID, oldList) in allSpacesRecordsByPID {
                    if let newList = indexed.byPID[ownerPID] {
                        if !Self.haveSameWindowRecords(oldList, newList) { changedOwners.insert(ownerPID) }
                    } else {
                        changedOwners.insert(ownerPID)
                    }
                }
                for ownerPID in indexed.byPID.keys where allSpacesRecordsByPID[ownerPID] == nil {
                    changedOwners.insert(ownerPID)
                }
            }
            if let startedAt = result.startedAt {
                // An older capture can finish after the AX list read. A newer
                // capture can only retire exclusions for that read.
                needsSpaceConfirmation = publication.needsSpaceConfirmation(in: recordsByHost, capturedAt: startedAt)
                for (pid, list) in completeWindowLists {
                    guard let numbersAtEmptyRead = list.windowServerNumbersAtEmptyRead else { continue }
                    let captured = recordsByHost[pid] ?? []
                    if startedAt <= list.startedAt {
                        var updated = numbersAtEmptyRead
                        for record in captured where Self.canBeExcludedByEmptyAXRead(record) {
                            updated.insert(record.windowNumber)
                        }
                        completeWindowLists[pid]?.windowServerNumbersAtEmptyRead = updated
                    } else if !numbersAtEmptyRead.isEmpty {
                        var active = Set<CGWindowID>()
                        for record in captured where record.isOnActiveSpace != false {
                            active.insert(record.windowNumber)
                        }
                        completeWindowLists[pid]?.windowServerNumbersAtEmptyRead = numbersAtEmptyRead.intersection(active)
                    }
                }
            }
            let windowListsChangedFreshness = windowRecordsStartedAt != capturedAt && completeWindowLists.values.contains { list in
                (windowRecordsStartedAt.map { $0 < list.startedAt } == true) != (capturedAt.map { $0 < list.startedAt } == true)
            }
            let pendingWindowEvidenceChanged = result.startedAt.map {
                publication.hasNewPendingWindowEvidence(from: windowRecordsStartedAt, to: $0)
            } == true
            if recordsChanged || allSpacesRecordsAreFresh != result.isFresh
                || windowListsChangedFreshness || pendingWindowEvidenceChanged {
                markPublicationDirty()
            }
            if let indexed {
                allSpacesRecords = result.records
                allSpacesRecordsByPID = indexed.byPID
                allSpacesRecordsByHost = indexed.byHost
                allSpacesRecordsByWindowNumber = indexed.byWindowNumber
                helperPIDsByHost = indexed.helpersByHost
            }
            if result.isFresh, !launchRetryRemovedNumbers.isEmpty {
                launchRetryRemovedNumbers = launchRetryRemovedNumbers.compactMapValues { excluded in
                    let remaining = excluded.filter { allSpacesRecordsByWindowNumber[$0] != nil }
                    return remaining.isEmpty ? nil : remaining
                }
            }
            allSpacesRecordsAreFresh = result.isFresh
            windowRecordsStartedAt = capturedAt
            let helpersChanged = oldHelpers != helperPIDsByHost
            if helpersChanged { reloadApplications() }
            // New helper ownership and missing AX events must schedule a scoped
            // scan, including when another read of that host is already active.
            if helpersChanged || !changedOwners.isEmpty {
                let changedHosts = changedOwners.isEmpty
                    ? Set<pid_t>()
                    : Set(changedOwners.map { processMapping.host(for: $0) })
                for pid in expectedHostPIDs {
                    if oldHelpers[pid] != helperPIDsByHost[pid] || (changedHosts.contains(pid) && snapshots[pid] != nil) {
                        dirtyHosts.insert(pid)
                    }
                }
            }
            didReadAllSpaces = true
            if needsSpaceConfirmation { windowRecordsPending = true }
            else if invocation == invocationGeneration { invocationRequiresRecords = false }
            if !isInvocationReady { invocationRequiredHosts.formUnion(dirtyHosts) }
            schedulePublication()
            drainRefreshes()
        }
    }

    private func emptyListExclusions(for pid: pid_t, readAt: ContinuousClock.Instant,
                                     recordsBeforeScan: [WindowSwitcherWindowRecord],
                                     hostRecordsBeforeScan: [WindowSwitcherWindowRecord],
                                     mappingVersionBeforeScan: UInt64,
                                     previousList: WindowSwitcherPublishedWindows.CompleteWindowList?) -> Set<CGWindowID> {
        let captureFollowsRead = windowRecordsStartedAt.map { $0 > readAt } == true
        let currentHostRecords = allSpacesRecordsByHost[pid] ?? []
        var excluded = Set<CGWindowID>()
        if captureFollowsRead {
            if mappingVersionBeforeScan == processMappingVersion {
                for record in hostRecordsBeforeScan where Self.canBeExcludedByEmptyAXRead(record) {
                    excluded.insert(record.windowNumber)
                }
            } else {
                for record in recordsBeforeScan
                    where processMapping.host(for: record.processIdentifier) == pid && Self.canBeExcludedByEmptyAXRead(record) {
                    excluded.insert(record.windowNumber)
                }
            }
        } else {
            for record in currentHostRecords where Self.canBeExcludedByEmptyAXRead(record) {
                excluded.insert(record.windowNumber)
            }
        }
        // AX can already identify a closed window before WindowServer has
        // provided its first usable capture.
        if let previousNumbers = previousList?.windowNumbers {
            excluded.formUnion(previousNumbers)
        }
        if let previousEmpty = previousList?.windowServerNumbersAtEmptyRead {
            excluded.formUnion(previousEmpty)
        }
        for record in currentHostRecords where record.isOnActiveSpace == false {
            excluded.remove(record.windowNumber)
        }
        guard captureFollowsRead else { return excluded }
        var activeNumbers = Set<CGWindowID>()
        for record in currentHostRecords where record.isOnActiveSpace != false {
            activeNumbers.insert(record.windowNumber)
        }
        return excluded.intersection(activeNumbers)
    }

    private static func canBeExcludedByEmptyAXRead(_ record: WindowSwitcherWindowRecord) -> Bool {
        record.isOnActiveSpace != false
            && (record.isOnScreen == true || (record.isOnScreen == nil && record.hasSpace != true))
    }

    /// Only confirmed system IDs link AX and CG identities. Geometry/title
    /// guesses remain preview-only and must never rename a row or route actions.
    static func mergeAllSpacesEntries(_ entries: [WindowSwitcherAppEntry], records: [WindowSwitcherWindowRecord],
                                      knownWindowIDs: [CGWindowID: String] = [:],
                                      confirmedAXWindowNumbers: Set<CGWindowID> = [],
                                      windowNumbersExcludedByEmptyAXList: Set<CGWindowID> = [],
                                      helperProcessIdentifiers: Set<pid_t> = [],
                                      unconfirmedWindowNumbers: Set<CGWindowID> = [],
                                      excludedFallbackNumbers: Set<CGWindowID> = []) -> [WindowSwitcherAppEntry] {
        guard let application = entries.first else { return entries }
        let hostPID = application.processIdentifier
        let hasHelpers = !helperProcessIdentifiers.isEmpty
        var hasNumberedAXWindow = false
        for entry in entries where entry.windowElement != nil && entry.windowNumber != nil {
            hasNumberedAXWindow = true
            break
        }
        var filteredRecords: [WindowSwitcherWindowRecord] = []
        filteredRecords.reserveCapacity(records.count)
        var recordsByNumber: [CGWindowID: WindowSwitcherWindowRecord] = [:]
        if hasNumberedAXWindow { recordsByNumber.reserveCapacity(records.count) }
        for record in records {
            let pid = record.processIdentifier
            guard pid == hostPID || (hasHelpers && helperProcessIdentifiers.contains(pid)) else { continue }
            filteredRecords.append(record)
            if hasNumberedAXWindow, recordsByNumber[record.windowNumber] == nil {
                recordsByNumber[record.windowNumber] = record
            }
        }
        var claimed = Set<CGWindowID>()
        var result: [WindowSwitcherAppEntry] = []
        result.reserveCapacity(entries.count + filteredRecords.count)
        var unnumberedWindowBounds: [CGRect] = []
        for entry in entries where entry.windowElement != nil {
            var window = entry
            window.workerWindowID = entry.workerWindowID ?? entry.id
            if let number = entry.windowNumber {
                // Multiple AX aliases for one system window are one row.
                guard claimed.insert(number).inserted else { continue }
                if let knownID = knownWindowIDs[number] { window.id = knownID }
                if let record = recordsByNumber[number] {
                    // AX can expose titleless compositor surfaces as ordinary
                    // windows. A WindowServer record with no Space and no
                    // on-screen presence confirms that this is not a window
                    // the user can switch to. Keep minimized windows, whose
                    // Space membership may be absent while they are restored.
                    if !window.isMinimized,
                       record.hasSpace == false, record.isOnScreen != true,
                       !hasNonWhitespaceContent(window.windowTitle) {
                        continue
                    }
                    window.windowOwnerPID = record.processIdentifier
                    window.isOnOtherDesktop = record.isOnActiveSpace == false
                    window.isOnFullscreenSpace = window.isOnFullscreenSpace || record.isOnFullscreenSpace == true
                }
            } else {
                unnumberedWindowBounds.append(window.bounds)
            }
            result.append(window)
        }
        var fallbackIDPrefix: String?
        for record in filteredRecords {
            let number = record.windowNumber
            guard !claimed.contains(number) else { continue }
            if record.isOnScreen == true, record.isOnActiveSpace != false,
               excludedFallbackNumbers.contains(number) { continue }
            // A complete empty AX scan rules out current-Space window rows.
            // WindowServer may still retain named surfaces after the last window
            // closes. Retain previously known rows while Space evidence catches up.
            let awaitingConfirmation = unconfirmedWindowNumbers.contains(number)
            guard !windowNumbersExcludedByEmptyAXList.contains(number) || awaitingConfirmation || record.isOnScreen == false
                    || (record.isOnScreen == nil && record.hasSpace == true) else { continue }
            // Only a pending row can bridge an empty Space list. It stays out
            // of new choosers and cannot authorize activation or Close.
            guard awaitingConfirmation || record.isOnScreen == true || record.hasSpace == true
                || (record.hasSpace == nil && confirmedAXWindowNumbers.contains(number)) else { continue }
            // Do not replace usable AX windows with ambiguous CG duplicates.
            if !unnumberedWindowBounds.isEmpty,
               unnumberedWindowBounds.contains(where: { sameBounds($0, record.bounds) }) { continue }
            // Missing title metadata (for example without Screen Recording)
            // must not hide otherwise valid off-Space candidates. Explicitly
            // empty titles still require AX confirmation to exclude helper surfaces.
            let unavailableOffSpaceTitle = !record.titleIsAvailable
                && record.isOnScreen != true && record.hasSpace == true
            guard confirmedAXWindowNumbers.contains(number)
                || hasNonWhitespaceContent(record.title)
                || unavailableOffSpaceTitle else { continue }
            let entryID: String
            if let knownID = knownWindowIDs[number] {
                entryID = knownID
            } else {
                let prefix = fallbackIDPrefix ?? {
                    let built = "window:cg:\(hostPID):\(application.applicationLaunchDate.map { String($0.timeIntervalSince1970) } ?? application.id):"
                    fallbackIDPrefix = built
                    return built
                }()
                entryID = "\(prefix)\(number)"
            }
            var fallbackEntry = WindowSwitcherAppEntry(id: entryID,
                processIdentifier: hostPID, bundleIdentifier: application.bundleIdentifier,
                appName: application.appName, windowTitle: record.titleIsAvailable ? record.title : nil, icon: application.icon,
                windowElement: nil, isMinimized: false, windowNumber: number,
                windowBounds: record.bounds, applicationLaunchDate: application.applicationLaunchDate,
                shortcutToken: nil, bounds: record.bounds, isHidden: application.isHidden)
            fallbackEntry.windowOwnerPID = record.processIdentifier
            fallbackEntry.isOnOtherDesktop = record.isOnActiveSpace == false
            fallbackEntry.isOnFullscreenSpace = record.isOnFullscreenSpace == true
            result.append(fallbackEntry)
        }
        return result
    }

    static func sameBounds(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) < 2 && abs(lhs.minY - rhs.minY) < 2 &&
            abs(lhs.width - rhs.width) < 2 && abs(lhs.height - rhs.height) < 2
    }

    static func matchingFallbackWindowID(_ entry: WindowSwitcherAppEntry, windows: [WindowSwitcherWindowSnapshot],
                                         records: [WindowSwitcherWindowRecord] = [], expectedElement: AXUIElement? = nil) -> String? {
        if let number = entry.windowNumber {
            var matchedWindow: WindowSwitcherWindowSnapshot?
            for window in windows where !window.unavailable && window.windowNumber == number {
                if let expectedElement, !CFEqual(expectedElement, window.element) { continue }
                matchedWindow = window
                break
            }
            guard let matchedWindow else { return nil }
            let hostPID = entry.processIdentifier
            if let record = records.first(where: { $0.processIdentifier == hostPID && $0.windowNumber == number }) {
                if !matchedWindow.minimized,
                   record.hasSpace == false, record.isOnScreen != true,
                   !hasNonWhitespaceContent(matchedWindow.title) {
                    return nil
                }
            }
            return matchedWindow.id
        }
        var singleGeometryID: String?
        var geometryCount = 0
        var singleTitledID: String?
        var titledCount = 0
        let expectedTitle = entry.windowTitle
        let hasExpectedTitle = expectedTitle?.isEmpty == false
        for window in windows where !window.unavailable {
            if let expectedElement, !CFEqual(expectedElement, window.element) { continue }
            guard sameBounds(window.bounds, entry.bounds) else { continue }
            geometryCount += 1
            if geometryCount == 1 { singleGeometryID = window.id }
            if hasExpectedTitle, window.title == expectedTitle {
                titledCount += 1
                if titledCount == 1 { singleTitledID = window.id }
            }
        }
        if geometryCount == 1 { return singleGeometryID }
        return titledCount == 1 ? singleTitledID : nil
    }

    /// Wait for Space transitions by observing fresh state, never replaying the
    /// app activation or choosing an arbitrary same-title window.
    static func waitForFallbackWindow(_ entry: WindowSwitcherAppEntry,
                                      expectedElement: AXUIElement? = nil,
                                      timeout: Duration = .seconds(1.2),
                                      scan: () async -> WindowSwitcherScan,
                                      records: () async -> [WindowSwitcherWindowRecord]) async -> String? {
        let deadline = ContinuousClock.now + timeout
        repeat {
            guard !Task.isCancelled else { return nil }
            let snapshot = await scan()
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            let currentRecords = await records()
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            if snapshot.windowListReadSucceeded,
               let id = matchingFallbackWindowID(entry, windows: snapshot.windows, records: currentRecords,
                                                 expectedElement: expectedElement) { return id }
            guard ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(60))
        } while true
    }

    private func currentEntry(matching entry: WindowSwitcherAppEntry) -> WindowSwitcherAppEntry? {
        guard let current = publishedEntriesByID[entry.id], listingPolicy.admits(current) else { return nil }
        return current
    }

    func canActivate(_ entry: WindowSwitcherAppEntry) -> Bool {
        // The open chooser may still hold the row from before it became pending.
        currentEntry(matching: entry)?.isAwaitingWindowConfirmation == false
    }

    func activate(_ entry: WindowSwitcherAppEntry, intent: WindowSwitcherActivationIntent) async -> WindowSwitcherActionResult {
        guard intent.shouldContinue() else { return .cancelled }
        if entry.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            let result = await hostWindows.activate(entry, intent: intent)
            if result == .succeeded {
                publication.recency.record(entry.id)
                invalidateRecentEntriesCache()
            }
            refresh()
            return result
        }
        guard canActivate(entry),
              let worker = processWorker(for: entry),
              let app = NSRunningApplication(processIdentifier: entry.processIdentifier), !app.isTerminated else { return .unavailable }
        let expectedElement = entry.windowElement ?? publication.retainedAXElement(for: entry)
        var isFallback = entry.windowElement == nil && entry.windowNumber != nil
        guard entry.applicationLaunchDate == nil || app.launchDate == nil || entry.applicationLaunchDate == app.launchDate else { return .unavailable }
        let isValid: Bool
        if isFallback {
            isValid = await allSpacesCatalog.isCurrentFallback(entry)
        } else if entry.isWindowEntry {
            let live = await worker.validate(entry.workerWindowID ?? entry.id)
            // Some apps omit other-Space windows from AXWindows. A fresh exact
            // WindowServer record can authorize reveal, followed by AX reacquisition.
            if !live, entry.windowNumber != nil {
                isFallback = true
                isValid = await allSpacesCatalog.isCurrentFallback(entry)
            } else {
                isValid = live
            }
        } else {
            isValid = true
        }
        guard intent.shouldContinue() else { return .cancelled }
        guard isValid, processWorker(for: entry) === worker else { return .unavailable }
        let ownerPID = entry.owningProcessIdentifier
        // A minimized window on the active or an unknown Space needs ordinary
        // AX restoration. An explicitly other-Space target still needs the
        // exact path, which restores it before switching to that Space.
        let needsExactReveal = isFallback || Self.needsExactSpaceReveal(
            entry,
            records: entry.windowNumber.flatMap { allSpacesRecordsByWindowNumber[$0] } ?? []
        )
        let resolved: WindowSwitcherResolvedWindow?
        if needsExactReveal, WindowSwitcherWindowServer.supportsExactActivation, let number = entry.windowNumber {
            resolved = await worker.resolveOffSpaceWindow(number, ownerPID: ownerPID, cancellation: intent.cancellation)
        } else { resolved = nil }
        guard intent.shouldContinue(), processWorker(for: entry) === worker, !app.isTerminated else { return .cancelled }
        guard canActivate(entry) else { return .unavailable }
        if let resolved {
            guard expectedElement.map({ CFEqual($0, resolved.element) }) != false else { return .unavailable }
            if app.isHidden {
                _ = app.unhide()
                let deadline = ContinuousClock.now + .seconds(1)
                while app.isHidden && ContinuousClock.now < deadline {
                    guard intent.shouldContinue(), !app.isTerminated else { return .cancelled }
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
            guard intent.shouldContinue(), !app.isTerminated, !app.isHidden else { return .cancelled }
            guard canActivate(entry) else { return .unavailable }
            let result = await worker.focusOffSpaceWindow(resolved, cancellation: intent.cancellation)
            guard intent.shouldContinue() else { return .cancelled }
            let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == entry.processIdentifier
            if result == .succeeded && isFrontmost {
                publication.recency.record(entry.id)
                invalidateRecentEntriesCache()
            }
            refresh()
            return result == .succeeded && !isFrontmost ? .failed : result
        }
        let prepared = await WindowSwitcherApplicationActivation.prepare(state: {
            .init(isHidden: app.isHidden,
                  isFrontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier == entry.processIdentifier,
                  isTerminated: app.isTerminated || self.processWorker(for: entry) !== worker)
        }, request: { request in
            guard intent.shouldContinue() else { return }
            switch request {
            case .unhide: _ = app.unhide()
            case .activate:
                if needsExactReveal, expectedElement == nil, let number = entry.windowNumber,
                   WindowSwitcherWindowServer.activate(number, pid: ownerPID, cancellation: intent.cancellation) { return }
                NSApp.yieldActivation(to: app)
                if isFallback {
                    // Public fallback when the optional exact-window bridge is unavailable.
                    _ = app.activate(options: [.activateAllWindows])
                    return
                }
                // Native activation is a request, not a guarantee. Its observed
                // outcome controls the one-shot alternate path below.
                _ = app.activate(options: [])
            }
        }, activateAllSpaces: needsExactReveal, fallbackRequest: {
            guard intent.shouldContinue() else { return }
            _ = await worker.requestApplicationActivation(cancellation: intent.cancellation)
        }, shouldContinue: {
            intent.shouldContinue()
        })
        guard prepared == .succeeded else { return prepared }
        if !entry.isWindowEntry {
            publication.recency.record(entry.id)
            invalidateRecentEntriesCache()
            refresh()
            return .succeeded
        }
        let cancellation = intent.cancellation
        let targetPID = entry.processIdentifier
        let targetID: String
        if isFallback {
            // Re-read after the owning app switches Spaces. Never choose one of
            // several same-title/geometry candidates or replay activation.
            guard let matchedID = await Self.waitForFallbackWindow(entry, expectedElement: expectedElement, scan: { await worker.scan() },
                records: { await self.allSpacesCatalog.freshRecordsForActivation() }) else {
                return intent.shouldContinue() ? .unavailable : .cancelled
            }
            guard self.processWorker(for: entry) === worker, !Task.isCancelled else { return .cancelled }
            targetID = matchedID
        } else {
            targetID = entry.workerWindowID ?? entry.id
        }
        guard intent.shouldContinue(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else { return .cancelled }
        guard canActivate(entry) else { return .unavailable }
        let result = await worker.perform(targetID, close: false, cancellation: cancellation)
        let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == entry.processIdentifier
        if result == .succeeded && isFrontmost {
            publication.recency.record(entry.id)
            invalidateRecentEntriesCache()
        }
        refresh()
        return result == .succeeded && !isFrontmost ? .failed : result
    }

    static func needsExactSpaceReveal(
        _ entry: WindowSwitcherAppEntry,
        records: [WindowSwitcherWindowRecord]
    ) -> Bool {
        guard let windowNumber = entry.windowNumber else { return false }
        let entryPID = entry.processIdentifier
        let ownerPID = entry.owningProcessIdentifier
        let isMinimized = entry.isMinimized
        return records.contains {
            let matches = $0.windowNumber == windowNumber
                && ($0.processIdentifier == entryPID || $0.processIdentifier == ownerPID)
                && $0.isOnScreen != true && $0.hasSpace == true
            guard matches else { return false }
            return !isMinimized || $0.isOnActiveSpace == false
        }
    }

    func closeWindow(_ entry: WindowSwitcherAppEntry) async -> WindowSwitcherActionResult {
        if entry.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            let result = hostWindows.close(entry)
            refresh()
            return result
        }
        guard let target = confirmedCloseTarget(matching: entry),
              let worker = processWorker(for: target) else { return .unavailable }
        let targetID: String
        if let element = target.windowElement {
            if let originalElement = entry.windowElement {
                guard CFEqual(originalElement, element) else { return .unavailable }
                targetID = target.workerWindowID ?? target.id
            } else {
                // The menu may still hold a WindowServer-only row. Validate
                // that row before using the Accessibility handle found later.
                guard entry.windowNumber == target.windowNumber,
                      await allSpacesCatalog.isCurrentFallback(entry, requireSameOwner: true),
                      let current = confirmedCloseTarget(matching: entry),
                      current.windowNumber == entry.windowNumber, processWorker(for: current) === worker,
                      let currentElement = current.windowElement, CFEqual(currentElement, element) else { return .unavailable }
                targetID = current.workerWindowID ?? current.id
            }
        } else {
            let previousElement = publication.retainedAXElement(for: target)
            let fallback = entry.windowElement == nil ? entry : target
            guard fallback.windowNumber == target.windowNumber,
                  await allSpacesCatalog.isCurrentFallback(fallback, requireSameOwner: true) else { return .unavailable }
            let scan = await worker.scan()
            guard scan.windowListReadSucceeded,
                  let matchedID = Self.matchingFallbackWindowID(
                      target,
                      windows: scan.windows,
                      records: allSpacesRecordsByPID[target.processIdentifier] ?? []
                  ),
                  let matchedWindow = scan.windows.first(where: { $0.id == matchedID }),
                  let current = confirmedCloseTarget(matching: target), current.windowNumber == target.windowNumber,
                  processWorker(for: current) === worker else { return .unavailable }
            // A reused WindowServer number cannot override a known AX identity.
            let currentElement = current.windowElement ?? publication.retainedAXElement(for: current)
            guard entry.windowElement.map({ CFEqual($0, matchedWindow.element) }) != false,
                  previousElement.map({ CFEqual($0, matchedWindow.element) }) != false,
                  currentElement.map({ CFEqual($0, matchedWindow.element) }) != false else { return .unavailable }
            targetID = matchedWindow.id
        }
        let result = await worker.perform(targetID, close: true)
        refresh()
        return result
    }

    private func confirmedCloseTarget(matching entry: WindowSwitcherAppEntry) -> WindowSwitcherAppEntry? {
        guard let current = currentEntry(matching: entry), current.processIdentifier == entry.processIdentifier,
              entry.windowElement != nil || current.owningProcessIdentifier == entry.owningProcessIdentifier,
              current.isWindowEntry, !current.isAwaitingWindowConfirmation,
              current.windowElement != nil || !current.metadataUnavailable else { return nil }
        return current
    }

    func quitApplication(_ entry: WindowSwitcherAppEntry) -> WindowSwitcherActionResult {
        guard currentEntry(matching: entry) != nil,
              let app = NSRunningApplication(processIdentifier: entry.processIdentifier), !app.isTerminated else { return .unavailable }
        guard entry.applicationLaunchDate == nil || app.launchDate == nil || entry.applicationLaunchDate == app.launchDate else { return .unavailable }
        let requested = app.terminate()
        refresh()
        return requested ? .requested : .failed
    }

    private static func currentScreenGeometries() -> [ScreenGeometry] {
        // AX uses a top-left origin. Convert screens without treating an offscreen
        // window as belonging to another Space; public AX exposes no Space ID.
        let screens = NSScreen.screens
        guard let first = screens.first else { return [] }
        let top = first.frame.maxY
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        var geometries: [ScreenGeometry] = []
        geometries.reserveCapacity(screens.count)
        for screen in screens {
            let frame = screen.frame
            let rect = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
            let id = (screen.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value
            geometries.append(ScreenGeometry(rect: rect, id: id, name: screen.localizedName))
        }
        return geometries
    }

    private static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }

    private static func displayContext(for bounds: CGRect, screens: [ScreenGeometry]) -> (id: UInt32, name: String)? {
        guard var best = screens.first else { return nil }
        var bestArea = intersectionArea(best.rect, bounds)
        for screen in screens.dropFirst() {
            let area = intersectionArea(screen.rect, bounds)
            if bestArea < area {
                best = screen
                bestArea = area
            }
        }
        guard best.rect.intersects(bounds), let id = best.id else { return nil }
        return (id, best.name)
    }
}
