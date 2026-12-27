import AppKit

protocol QuitAppRunningApplication: AnyObject {
    var processIdentifier: pid_t { get }
    var activationPolicy: NSApplication.ActivationPolicy { get }
    var bundleIdentifier: String? { get }
    var localizedName: String? { get }
    var icon: NSImage? { get }
    var isTerminated: Bool { get }

    @discardableResult
    func terminate() -> Bool
}

extension NSRunningApplication: QuitAppRunningApplication {}

struct QuitAppInstanceSnapshot {
    let bundleIdentifier: String
    let application: any QuitAppRunningApplication
    let displayName: String?
    let icon: NSImage?

    init?(
        application: any QuitAppRunningApplication,
        excludingBundleIdentifier: String?,
        excludingProcessIdentifier: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) {
        guard let bundleIdentifier = QuitAppsApplicationCatalog.eligibleBundleIdentifier(
            for: application,
            excludingBundleIdentifier: excludingBundleIdentifier,
            excludingProcessIdentifier: excludingProcessIdentifier
        )
        else {
            return nil
        }

        let normalizedName = application.localizedName?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        self.bundleIdentifier = bundleIdentifier
        self.application = application
        self.displayName = normalizedName?.isEmpty == false ? normalizedName : nil
        self.icon = application.icon
    }
}

struct QuitAppGroup {
    let id: String
    let displayName: String
    let icon: NSImage?
    let applications: [any QuitAppRunningApplication]
}

enum QuitAppsApplicationCatalog {
    static let protectedBundleIdentifiers: Set<String> = [
        "com.apple.controlcenter",
        "com.apple.coreservicesuiagent",
        "com.apple.dock",
        "com.apple.finder",
        "com.apple.loginwindow",
        "com.apple.notificationcenterui",
        "com.apple.screencaptureui",
        "com.apple.securityagent",
        "com.apple.spotlight",
        "com.apple.systemuiserver",
        "com.apple.windowmanager",
    ]

    @MainActor
    static func currentApplicationCount(
        excludingBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        excludingProcessIdentifier: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) -> Int {
        let applications = NSWorkspace.shared.runningApplications.map {
            $0 as any QuitAppRunningApplication
        }
        return applicationCount(
            from: applications,
            excludingBundleIdentifier: excludingBundleIdentifier,
            excludingProcessIdentifier: excludingProcessIdentifier
        )
    }

    @MainActor
    static func currentGroups(
        excludingBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        excludingProcessIdentifier: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) -> [QuitAppGroup] {
        let applications = NSWorkspace.shared.runningApplications.map {
            $0 as any QuitAppRunningApplication
        }
        return groups(
            from: applications,
            excludingBundleIdentifier: excludingBundleIdentifier,
            excludingProcessIdentifier: excludingProcessIdentifier
        )
    }

    static func applicationCount(
        from applications: [any QuitAppRunningApplication],
        excludingBundleIdentifier: String?,
        excludingProcessIdentifier: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) -> Int {
        Set(applications.compactMap {
            eligibleBundleIdentifier(
                for: $0,
                excludingBundleIdentifier: excludingBundleIdentifier,
                excludingProcessIdentifier: excludingProcessIdentifier
            )?.lowercased()
        }).count
    }

    static func eligibleBundleIdentifier(
        for application: any QuitAppRunningApplication,
        excludingBundleIdentifier: String?,
        excludingProcessIdentifier: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) -> String? {
        guard application.activationPolicy == .regular,
              !application.isTerminated
        else {
            return nil
        }

        if let excludingProcessIdentifier,
           excludingProcessIdentifier > 0,
           application.processIdentifier == excludingProcessIdentifier {
            return nil
        }

        guard let rawBundleIdentifier = application.bundleIdentifier else {
            return nil
        }
        let bundleIdentifier = rawBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleIdentifier.isEmpty else {
            return nil
        }

        let normalizedBundleIdentifier = bundleIdentifier.lowercased()
        if let excludingBundleIdentifier = excludingBundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !excludingBundleIdentifier.isEmpty,
           normalizedBundleIdentifier == excludingBundleIdentifier.lowercased() {
            return nil
        }

        guard !protectedBundleIdentifiers.contains(normalizedBundleIdentifier) else {
            return nil
        }

        return bundleIdentifier
    }

    static func groups(
        from applications: [any QuitAppRunningApplication],
        excludingBundleIdentifier: String?,
        excludingProcessIdentifier: pid_t? = ProcessInfo.processInfo.processIdentifier
    ) -> [QuitAppGroup] {
        let snapshots = applications.compactMap {
            QuitAppInstanceSnapshot(
                application: $0,
                excludingBundleIdentifier: excludingBundleIdentifier,
                excludingProcessIdentifier: excludingProcessIdentifier
            )
        }
        return groups(from: snapshots)
    }

    static func groups(from snapshots: [QuitAppInstanceSnapshot]) -> [QuitAppGroup] {
        Dictionary(grouping: snapshots, by: { $0.bundleIdentifier.lowercased() })
            .map { normalizedID, instances in
                var seenApplications = Set<ObjectIdentifier>()
                let applications = instances.compactMap { instance in
                    let identifier = ObjectIdentifier(instance.application)
                    return seenApplications.insert(identifier).inserted
                        ? instance.application
                        : nil
                }

                return QuitAppGroup(
                    id: normalizedID,
                    displayName: instances.compactMap(\.displayName).first
                        ?? instances.first?.bundleIdentifier
                        ?? normalizedID,
                    icon: instances.compactMap(\.icon).first,
                    applications: applications
                )
            }
            .sorted { lhs, rhs in
                let order = lhs.displayName.localizedStandardCompare(rhs.displayName)
                return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
            }
    }
}
