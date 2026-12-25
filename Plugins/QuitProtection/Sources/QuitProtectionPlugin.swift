import AppKit
import ApplicationServices
import SwiftUI
import UniformTypeIdentifiers
import MacToolsPluginKit

public final class QuitProtectionPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        QuitProtectionProvider(context: context)
    }
}

@MainActor
private struct QuitProtectionProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] { [QuitProtectionPlugin(context: context)] }
}

enum QuitProtectionSettingsSearchEntryID {
    static let protectionEnabled = "master.enabled"
    static let confirmationMode = "quit.mode"
    static let confirmationDuration = "quit.duration"
    static let voiceOverDuration = "quit.voiceOverDuration"
    static let showsFeedback = "feedback.enabled"
    static let appScope = "quit.scope"
    static let appList = "quit.add"
}

@MainActor
final class QuitProtectionPlugin: MacToolsPlugin, PluginApplicationActivityStateHandling, AccessibilityPermissionRefreshing,
    PluginPhysicalInputCompatibilityConsuming {
    private struct Settings: Codable, Equatable {
        var isEnabled = false
        var showsFeedback = true
        var quit = QuitProtectionRule()

        // Preserve the effective state of settings saved with two switches.
        var protectionEnabled: Bool {
            get { isEnabled && quit.isEnabled }
            set {
                isEnabled = newValue
                quit.isEnabled = newValue
            }
        }
    }

    private static let storageKey = "settings"
    private static let accessibility = "accessibility"
    private static let inputMonitoring = "input-monitoring"
    private let storage: any PluginStorage
    private let localization: PluginLocalization
    private let isVoiceOverEnabled: () -> Bool
    private let session = QuitProtectionSession()
    private let feedback = QuitProtectionFeedback()
    private var settings: Settings
    private var active = false
    private var hasCompatibleInputPlugins = false
    private var activity: PluginApplicationActivityState = .interactive
    private var appPicker: NSOpenPanel?
    private var appPickerRejectedSelection = false
    private var permissionObserver: (any NSObjectProtocol)?
    private var voiceOverObserver: NSKeyValueObservation?

    var onStateChange: (() -> Void)?
    var onPersistentPreferencesChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    init(
        context: PluginRuntimeContext,
        isVoiceOverEnabled: @escaping () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    ) {
        storage = context.storage
        localization = PluginLocalization(bundle: context.resourceBundle)
        self.isVoiceOverEnabled = isVoiceOverEnabled
        settings = storage.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? Settings()
        if let interval = settings.quit.voiceOverDoublePressInterval {
            settings.quit.voiceOverDoublePressInterval = min(.seconds(5), max(.milliseconds(500), interval))
        }
        switch settings.quit.confirmation {
        case let .hold(duration):
            settings.quit.confirmation = .hold(min(.seconds(2), max(.milliseconds(500), duration)))
        case let .doublePress(interval):
            settings.quit.confirmation = .doublePress(min(.seconds(2), max(.milliseconds(500), interval)))
        case .extraModifier:
            // The prototype mode never offered active protection. Recover its
            // settings form without enabling protection on the user's behalf.
            settings.protectionEnabled = false
            settings.quit.confirmation = .hold(.milliseconds(800))
        }
        session.showFeedback = { [weak self] app, state in
            guard let self, self.settings.showsFeedback || state == .chromeUnavailable else { return }
            self.feedback.show(for: app, localization: self.localization, state: state)
        }
        session.hideFeedback = { [weak self] in self?.feedback.hide() }
        session.availabilityChanged = { [weak self] in self?.refresh() }
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "quit-protection", title: text("Quit Protection"), iconName: "shield.lefthalf.filled",
            iconTint: Color(nsColor: .systemBlue), order: 105,
            defaultDescription: text("Prevent accidental quits with a confirmation shortcut.")
        )
    }

    private var protectionStatus: String {
        if !settings.protectionEnabled { return text("Paused") }
        if !hasQuitScope { return text("Choose apps to protect in Settings") }
        if !hasCompatibleInputPlugins {
            return text("Update Input Remapping, Trackpad Gestures, or Window Switcher to use Quit Protection.")
        }
        return text(session.isProtecting ? "Protecting ⌘Q" : "Protection unavailable")
    }

    var panelItems: [PluginPanelItem] {
        return [
            .row(id: "protection", initialPlacement: .featurePanel,
                 descriptor: PluginPanelRowDescriptor(controlStyle: .switch, menuActionBehavior: .keepPresented),
                 state: PluginPanelRowState(subtitle: protectionStatus, isOn: settings.protectionEnabled, isEnabled: true,
                                            isAvailable: true, detail: nil, errorMessage: nil)) {
                [weak self] action in
                guard let self, case let .setSwitch(enabled) = action else { return }
                var next = self.settings
                next.protectionEnabled = enabled
                self.save(next)
            }
        ]
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        [
            PluginPermissionRequirement(id: Self.accessibility, kind: .accessibility, title: text("Accessibility"),
                                        description: text("Intercept and deliver confirmed quit shortcuts.")),
            PluginPermissionRequirement(id: Self.inputMonitoring, kind: .inputMonitoring, title: text("Input Monitoring"),
                                        description: text("Identify the original keyboard shortcut and its destination."))
        ]
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        let granted = switch permissionID {
        case Self.accessibility: AXIsProcessTrusted() && CGPreflightPostEventAccess()
        case Self.inputMonitoring: CGPreflightListenEventAccess()
        default: false
        }
        return PluginPermissionState(isGranted: granted, footnote: nil)
    }

    func handlePermissionAction(id: String) {
        let pane: String
        switch id {
        case Self.accessibility: pane = "Privacy_Accessibility"
        case Self.inputMonitoring: pane = "Privacy_ListenEvent"
        default: return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    func activate(context: PluginRuntimeContext) {
        active = true
        voiceOverObserver = NSWorkspace.shared.observe(\.isVoiceOverEnabled, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.active else { return }
                self.refresh()
            }
        }
        refresh()
    }

    func deactivate(reason: PluginDeactivationReason) {
        active = false
        voiceOverObserver?.invalidate()
        voiceOverObserver = nil
        observePermissionChanges(false)
        appPicker?.cancel(nil)
        session.stop()
        feedback.hide()
    }

    func applicationActivityStateDidChange(_ state: PluginApplicationActivityState) {
        activity = state
        refresh()
    }

    func refreshAccessibilityPermission() { refresh() }

    func physicalInputCompatibilityDidChange(isCompatible: Bool) -> Bool {
        guard hasCompatibleInputPlugins != isCompatible else { return false }
        hasCompatibleInputPlugins = isCompatible
        updateSession()
        return true
    }

    func refresh() {
        updateSession()
        onStateChange?()
    }

    private func updateSession() {
        let wantsProtection = active && activity == .interactive && settings.protectionEnabled && hasQuitScope
            && hasCompatibleInputPlugins
        if !active {
            session.stop()
        } else if activity != .interactive {
            session.suspend()
        } else {
            let canRun = wantsProtection && QuitProtectionSession.hasRequiredPermissions
            session.update(
                quit: settings.quit, enabled: canRun, showsFeedback: settings.showsFeedback,
                voiceOverEnabled: isVoiceOverEnabled()
            )
        }
        observePermissionChanges(wantsProtection)
    }

    private func observePermissionChanges(_ shouldObserve: Bool) {
        let center = NSWorkspace.shared.notificationCenter
        if shouldObserve, permissionObserver == nil {
            // Input Monitoring can change independently of the AX trust observer.
            // Recheck when the user leaves System Settings or activates another app.
            permissionObserver = center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.session.isProtecting != QuitProtectionSession.hasRequiredPermissions else { return }
                    self.refresh()
                }
            }
        } else if !shouldObserve, let permissionObserver {
            center.removeObserver(permissionObserver)
            self.permissionObserver = nil
        }
    }

    private var confirmationModeID: String {
        switch settings.quit.confirmation {
        case .hold, .extraModifier: "hold"
        case .doublePress: "double"
        }
    }

    private var usesVoiceOverTiming: Bool {
        confirmationModeID == "double" && settings.showsFeedback && isVoiceOverEnabled()
    }

    private var showsAppList: Bool {
        settings.quit.scope != .all
    }

    var settingsPage: PluginSettingsPage? {
        .form(sections: [
            PluginSettingsSection(id: "master", systemImage: "shield.lefthalf.filled", rows: [
                PluginSettingsRow(id: QuitProtectionSettingsSearchEntryID.protectionEnabled,
                                  title: text("Enable Protection"),
                                  description: protectionStatus,
                                  keywords: [
                                      text("Quit Protection"),
                                      text("Quit App (⌘Q)"),
                                      text("Prevent accidental quits with a confirmation shortcut."),
                                      "⌘Q"
                                  ],
                                  control: .toggle(isOn: settings.protectionEnabled))
            ]),
            confirmationSection,
            scopeSection
        ])
    }

    private var hasQuitScope: Bool {
        if case .extraModifier = settings.quit.confirmation { return false }
        return settings.quit.scope != .selected || !settings.quit.selectedApps.isEmpty
    }

    private var scopeSection: PluginSettingsSection {
        let rule = settings.quit
        let scopeOptions = [
            PluginSettingsOption(id: "all", title: text("All Apps")),
            PluginSettingsOption(id: "selected", title: text("Selected Apps")),
            PluginSettingsOption(id: "allExcept", title: text("All Apps Except"))
        ]
        var rows = [
            PluginSettingsRow(id: QuitProtectionSettingsSearchEntryID.appScope, title: text("App Scope"),
                              description: PortableAppScope.canTransfer(rule) ? nil
                                  : text("App scope stays on this Mac until both lists have valid identifiers and at most 512 apps."),
                              keywords: [
                                  text("Quit Protection"),
                                  text("Protected Apps"),
                                  text("Excluded Apps")
                              ],
                              control: .picker(selectionID: rule.scope.rawValue, options: scopeOptions, style: .menu))
        ]
        if showsAppList {
            let list = rule.scope == .selected ? rule.selectedApps : rule.excludedApps
            let description: String? = if appPickerRejectedSelection {
                text("Apps couldn’t be added. Use valid app identifiers and keep each list to 512 apps.")
            } else if list.isEmpty {
                text(rule.scope == .selected ? "No apps selected" : "No exclusions")
            } else {
                nil
            }
            rows.append(PluginSettingsRow(
                id: QuitProtectionSettingsSearchEntryID.appList,
                title: text(rule.scope == .selected ? "Protected Apps" : "Excluded Apps"),
                description: description,
                keywords: [
                    text("Quit Protection"),
                    text("App Scope"),
                    text(rule.scope == .selected ? "Selected Apps" : "All Apps Except"),
                    text("Add Apps…"),
                    text("Remove")
                ],
                control: .action(title: text("Add Apps…"), role: .normal)
            ))
            for identifier in list.sorted() {
                let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)
                let name = app?.deletingPathExtension().lastPathComponent ?? identifier
                rows.append(PluginSettingsRow(id: "quit.remove." + identifier, title: name,
                                              control: .action(title: text("Remove"), role: .destructive)))
            }
        }
        return PluginSettingsSection(
            id: "scope", systemImage: "app.badge.checkmark",
            footer: text("App switchers and forwarded shortcuts keep their normal behavior."), rows: rows
        )
    }

    private var confirmationSection: PluginSettingsSection {
        let modes = [
            PluginSettingsOption(id: "hold", title: text("Hold to Confirm")),
            PluginSettingsOption(id: "double", title: text("Double Press"))
        ]
        let modeID = confirmationModeID
        let duration: Duration
        switch settings.quit.confirmation {
        case let .hold(value): duration = value
        case let .doublePress(value): duration = value
        case .extraModifier: duration = .milliseconds(800)
        }
        var rows = [
            PluginSettingsRow(id: QuitProtectionSettingsSearchEntryID.confirmationMode, title: text("Confirm With"),
                              keywords: [
                                  text("Hold ⌘Q to quit"),
                                  text("Press ⌘Q again to quit"),
                                  "⌘Q"
                              ],
                              control: .picker(selectionID: modeID, options: modes, style: .menu))
        ]
        let voiceOverTiming = usesVoiceOverTiming
        let timingTitle = if voiceOverTiming {
            "VoiceOver Time Between Presses"
        } else {
            modeID == "hold" ? "Hold Duration" : "Time Between Presses"
        }
        let timingKeywords = if voiceOverTiming {
            [
                text("Double Press"),
                text("Time Between Presses"),
                text("Press ⌘Q again to quit"),
                text("Show Confirmation Feedback"),
                "VoiceOver",
                "⌘Q"
            ]
        } else {
            [
                text("Confirm With"),
                text(modeID == "hold" ? "Hold to Confirm" : "Double Press"),
                text(modeID == "hold" ? "Hold ⌘Q to quit" : "Press ⌘Q again to quit"),
                "⌘Q"
            ]
        }
        rows.append(PluginSettingsRow(
            id: voiceOverTiming
                ? QuitProtectionSettingsSearchEntryID.voiceOverDuration
                : QuitProtectionSettingsSearchEntryID.confirmationDuration,
            title: text(timingTitle),
            keywords: timingKeywords,
            control: .slider(value: (voiceOverTiming ? settings.quit.voiceOverInterval : duration) / .seconds(1),
                             range: voiceOverTiming ? QuitProtectionRule.voiceOverTimingRange : QuitProtectionRule.standardTimingRange,
                             step: 0.1,
                             valueFormat: PluginSettingsSliderValueFormat(suffix: " s", fractionDigits: 1))
        ))
        rows.append(PluginSettingsRow(id: QuitProtectionSettingsSearchEntryID.showsFeedback,
                                      title: text("Show Confirmation Feedback"),
                                      keywords: [
                                          text("Hold ⌘Q to quit"),
                                          text("Press ⌘Q again to quit"),
                                          text("Release Q to quit"),
                                          "HUD",
                                          "⌘Q"
                                      ],
                                      control: .toggle(isOn: settings.showsFeedback)))
        return PluginSettingsSection(id: "quit", title: text("Quit App (⌘Q)"), systemImage: "command", rows: rows)
    }

    func handleSettingsAction(_ action: PluginSettingsAction) {
        var next = settings
        switch action {
        case let .setBoolean(QuitProtectionSettingsSearchEntryID.protectionEnabled, enabled): next.protectionEnabled = enabled
        case let .setBoolean(QuitProtectionSettingsSearchEntryID.showsFeedback, enabled): next.showsFeedback = enabled
        default:
            var rule = next.quit
            switch action {
            case let .setSelection(QuitProtectionSettingsSearchEntryID.appScope, selection):
                guard let scope = QuitProtectionRule.AppScope(rawValue: selection) else { return }
                rule.scope = scope
            case let .setSelection(QuitProtectionSettingsSearchEntryID.confirmationMode, selection):
                switch selection {
                case "hold": rule.confirmation = .hold(.milliseconds(800))
                case "double": rule.confirmation = .doublePress(.milliseconds(600))
                default: return
                }
            case let .setNumber(QuitProtectionSettingsSearchEntryID.voiceOverDuration, seconds, .committed):
                guard case .doublePress = rule.confirmation, QuitProtectionRule.voiceOverTimingRange.contains(seconds) else { return }
                rule.voiceOverDoublePressInterval = .milliseconds(Int((seconds * 1_000).rounded()))
            case let .setNumber(QuitProtectionSettingsSearchEntryID.confirmationDuration, seconds, .committed):
                guard QuitProtectionRule.standardTimingRange.contains(seconds) else { return }
                let duration = Duration.milliseconds(Int((seconds * 1_000).rounded()))
                switch rule.confirmation {
                case .hold: rule.confirmation = .hold(duration)
                case .doublePress: rule.confirmation = .doublePress(duration)
                case .extraModifier: return
                }
            case .invoke(QuitProtectionSettingsSearchEntryID.appList): chooseApps(); return
            case let .invoke(id) where id.hasPrefix("quit.remove."):
                let identifier = String(id.dropFirst("quit.remove.".count))
                if rule.scope == .selected {
                    rule.selectedApps.remove(identifier)
                } else if rule.scope == .allExcept {
                    rule.excludedApps.remove(identifier)
                }
            default: return
            }
            next.quit = rule
        }
        save(next)
    }

    private func chooseApps() {
        guard appPicker == nil, settings.quit.scope != .all else { return }
        let scope = settings.quit.scope
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        appPicker = panel
        panel.begin { [weak self, weak panel] response in
            guard let self, let panel else { return }
            self.appPicker = nil
            guard self.active, response == .OK else { return }
            self.addApps(panel.urls.map { Bundle(url: $0)?.bundleIdentifier }, to: scope)
        }
    }

    func addApps(_ identifiers: [String?], to scope: QuitProtectionRule.AppScope) {
        guard scope != .all else { return }
        let additions = identifiers.compactMap { $0 }
        let current = scope == .selected ? settings.quit.selectedApps : settings.quit.excludedApps
        let candidate = current.union(additions)
        guard additions.count == identifiers.count, PortableAppScope.accepts(candidate) else {
            appPickerRejectedSelection = true
            onStateChange?()
            return
        }
        var next = settings
        if scope == .selected {
            next.quit.selectedApps = candidate
        } else {
            next.quit.excludedApps = candidate
        }
        if next == settings, appPickerRejectedSelection {
            appPickerRejectedSelection = false
            onStateChange?()
        } else {
            save(next)
        }
    }

    @discardableResult
    private func save(_ next: Settings) -> Bool {
        guard next != settings else { return true }
        guard let data = try? JSONEncoder().encode(next) else { return false }
        let previous = storage.object(forKey: Self.storageKey)
        storage.set(data, forKey: Self.storageKey)
        guard storage.data(forKey: Self.storageKey) == data else {
            if let previous { storage.set(previous, forKey: Self.storageKey) }
            else { storage.removeObject(forKey: Self.storageKey) }
            return false
        }
        let portableChanged = PortableSettings(settings) != PortableSettings(next)
        if settings.showsFeedback != next.showsFeedback { feedback.hide() }
        settings = next
        appPickerRejectedSelection = false
        refresh()
        if portableChanged { onPersistentPreferencesChange?() }
        return true
    }

    private func text(_ key: String) -> String { localization.string(key, defaultValue: key) }
}

extension QuitProtectionPlugin: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    private struct PortableAppScope: Codable, Equatable {
        private static let bundleIdentifierCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))

        let scope: QuitProtectionRule.AppScope
        let selectedApps: [String]
        let excludedApps: [String]

        init?(_ rule: QuitProtectionRule) {
            guard Self.canTransfer(rule) else { return nil }
            scope = rule.scope
            selectedApps = rule.selectedApps.sorted()
            excludedApps = rule.excludedApps.sorted()
        }

        var isValid: Bool {
            Self.accepts(selectedApps) && Set(selectedApps).count == selectedApps.count
                && Self.accepts(excludedApps) && Set(excludedApps).count == excludedApps.count
        }

        static func canTransfer(_ rule: QuitProtectionRule) -> Bool {
            accepts(rule.selectedApps) && accepts(rule.excludedApps)
        }

        static func accepts(_ identifiers: some Collection<String>) -> Bool {
            identifiers.count <= 512 && identifiers.allSatisfy {
                !$0.isEmpty && $0.utf8.count <= 256
                    && $0.unicodeScalars.allSatisfy(bundleIdentifierCharacters.contains)
            }
        }
    }

    private struct PortableSettings: Codable, Equatable {
        static let maximumBytes = 512 * 1_024

        let formatVersion: Int
        let showsFeedback: Bool
        let confirmation: QuitProtectionRule.Confirmation
        let voiceOverDoublePressInterval: Duration?
        let appScope: PortableAppScope?

        init(_ settings: Settings) {
            formatVersion = 1
            showsFeedback = settings.showsFeedback
            confirmation = settings.quit.confirmation
            voiceOverDoublePressInterval = settings.quit.voiceOverDoublePressInterval
            appScope = PortableAppScope(settings.quit)
        }

        var isValid: Bool {
            let duration: Duration
            switch confirmation {
            case let .hold(value), let .doublePress(value): duration = value
            case .extraModifier: return false
            }
            return formatVersion == 1
                && QuitProtectionRule.standardTimingRange.contains(duration / .seconds(1))
                && (voiceOverDoublePressInterval.map {
                    QuitProtectionRule.voiceOverTimingRange.contains($0 / .seconds(1))
                } ?? true)
                && (appScope?.isValid ?? true)
        }
    }

    private var hasReadableSavedSettings: Bool {
        guard let raw = storage.object(forKey: Self.storageKey) else { return true }
        guard let data = raw as? Data else { return false }
        return (try? JSONDecoder().decode(Settings.self, from: data)) != nil
    }

    func makePortablePreferencesBackup() -> Data? {
        guard hasReadableSavedSettings else { return nil }
        let payload = PortableSettings(settings)
        guard payload.isValid, let data = try? JSONEncoder().encode(payload),
              data.count <= PortableSettings.maximumBytes else { return nil }
        return data
    }

    func restorePortablePreferences(from data: Data) {
        _ = restorePortablePreferencesReportingResult(from: data)
    }

    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        guard data.count <= PortableSettings.maximumBytes,
              let payload = try? JSONDecoder().decode(PortableSettings.self, from: data),
              payload.isValid, hasReadableSavedSettings else { return false }
        var next = settings
        next.showsFeedback = payload.showsFeedback
        next.quit.confirmation = payload.confirmation
        next.quit.voiceOverDoublePressInterval = payload.voiceOverDoublePressInterval
        // Scope and lists travel together. A legacy list stays local until the user repairs it.
        if let appScope = payload.appScope, PortableAppScope.canTransfer(settings.quit) {
            next.quit.scope = appScope.scope
            next.quit.selectedApps = Set(appScope.selectedApps)
            next.quit.excludedApps = Set(appScope.excludedApps)
        }
        return save(next)
    }
}
