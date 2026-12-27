import AppKit
import SwiftUI
import MacToolsPluginKit

// MARK: - App Entry Model

struct QuitAppEntry: Identifiable {
    let id: String
    let displayName: String
    let icon: NSImage?
    let applications: [any QuitAppRunningApplication]
    var isSelected: Bool

    init(group: QuitAppGroup, isSelected: Bool) {
        self.id = group.id
        self.displayName = group.displayName
        self.icon = group.icon
        self.applications = group.applications
        self.isSelected = isSelected
    }
}

struct QuitAppsQuitOutcome: Equatable {
    let requestedAppCount: Int
    let failedAppNames: [String]
    let errorMessage: String?

    var didSucceed: Bool {
        requestedAppCount > 0 && failedAppNames.isEmpty && errorMessage == nil
    }
}

// MARK: - View Model

@MainActor
final class QuitAppsViewModel: ObservableObject {
    @Published var entries: [QuitAppEntry] = []
    @Published private(set) var errorMessage: String?

    private let localization: PluginLocalization
    private let excludingBundleIdentifier: String?
    private let excludingProcessIdentifier: pid_t?
    private let onQuitOutcome: ((QuitAppsQuitOutcome) -> Void)?
    private let onErrorMessageChange: ((String?) -> Void)?
    private var failedEntryIDs: Set<String> = []

    var selectedEntries: [QuitAppEntry] { entries.filter(\.isSelected) }

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        excludingBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        excludingProcessIdentifier: pid_t? = ProcessInfo.processInfo.processIdentifier,
        onQuitOutcome: ((QuitAppsQuitOutcome) -> Void)? = nil,
        onErrorMessageChange: ((String?) -> Void)? = nil
    ) {
        self.localization = localization
        self.excludingBundleIdentifier = excludingBundleIdentifier
        self.excludingProcessIdentifier = excludingProcessIdentifier
        self.onQuitOutcome = onQuitOutcome
        self.onErrorMessageChange = onErrorMessageChange
    }

    var confirmTitle: String {
        let count = selectedEntries.count
        guard count > 0 else {
            return localization.string("selection.confirm.quitAll", defaultValue: "退出全部应用")
        }
        return localization.format("selection.confirm.quitCountFormat", defaultValue: "退出 %d 个应用", count)
    }

    func load() {
        apply(groups: QuitAppsApplicationCatalog.currentGroups(
            excludingBundleIdentifier: excludingBundleIdentifier,
            excludingProcessIdentifier: excludingProcessIdentifier
        ))
    }

    func load(applications: [any QuitAppRunningApplication]) {
        apply(groups: QuitAppsApplicationCatalog.groups(
            from: applications,
            excludingBundleIdentifier: excludingBundleIdentifier,
            excludingProcessIdentifier: excludingProcessIdentifier
        ))
    }

    private func apply(groups: [QuitAppGroup]) {
        let currentSelectionIDs = Set(entries.filter(\.isSelected).map(\.id))
        entries = groups.map { group in
            QuitAppEntry(
                group: group,
                isSelected: currentSelectionIDs.contains(group.id)
            )
        }
        if !failedEntryIDs.isEmpty {
            let activeIDs = Set(entries.map(\.id))
            let remainingFailedIDs = failedEntryIDs.intersection(activeIDs)
            if remainingFailedIDs.isEmpty {
                failedEntryIDs.removeAll()
                updateErrorMessage(nil)
            } else if remainingFailedIDs != failedEntryIDs {
                failedEntryIDs = remainingFailedIDs
                let remainingNames = entries
                    .filter { remainingFailedIDs.contains($0.id) }
                    .map(\.displayName)
                updateErrorMessage(
                    localization.format(
                        "error.quitFailedFormat",
                        defaultValue: "未能退出以下应用：%@",
                        remainingNames.joined(separator: ", ")
                    )
                )
            }
        } else if !entries.isEmpty {
            updateErrorMessage(nil)
        }
    }

    private func updateErrorMessage(_ message: String?) {
        guard errorMessage != message else { return }
        errorMessage = message
        onErrorMessageChange?(message)
    }

    func invertSelection() {
        failedEntryIDs.removeAll()
        updateErrorMessage(nil)
        entries = entries.map { var e = $0; e.isSelected = !e.isSelected; return e }
    }

    func toggleEntry(id: String) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        failedEntryIDs.removeAll()
        updateErrorMessage(nil)
        entries[idx].isSelected.toggle()
    }

    @discardableResult
    func confirmQuit(onDone: () -> Void = {}) -> QuitAppsQuitOutcome {
        let targets = selectedEntries.isEmpty ? entries : selectedEntries
        var requestedAppCount = 0
        var nextFailedEntryIDs = Set<String>()
        var failedAppNames: [String] = []

        for entry in targets {
            let eligibleApplications = entry.applications.filter { application in
                QuitAppsApplicationCatalog.eligibleBundleIdentifier(
                    for: application,
                    excludingBundleIdentifier: excludingBundleIdentifier,
                    excludingProcessIdentifier: excludingProcessIdentifier
                ) != nil
            }
            guard !eligibleApplications.isEmpty else {
                continue
            }

            var entryFailed = false
            for application in eligibleApplications {
                if !application.terminate() {
                    entryFailed = true
                }
            }

            if entryFailed {
                nextFailedEntryIDs.insert(entry.id)
                failedAppNames.append(entry.displayName)
            } else {
                requestedAppCount += 1
            }
        }

        let outcome: QuitAppsQuitOutcome
        if !failedAppNames.isEmpty {
            let failedList = failedAppNames.joined(separator: ", ")
            let message = requestedAppCount > 0
                ? localization.format(
                    "error.quitPartialFailedFormat",
                    defaultValue: "已请求退出 %d 个应用，%d 个未能退出：%@",
                    requestedAppCount,
                    failedAppNames.count,
                    failedList
                )
                : localization.format(
                    "error.quitFailedFormat",
                    defaultValue: "未能退出以下应用：%@",
                    failedList
                )
            failedEntryIDs = nextFailedEntryIDs
            errorMessage = message
            outcome = QuitAppsQuitOutcome(
                requestedAppCount: requestedAppCount,
                failedAppNames: failedAppNames,
                errorMessage: message
            )
        } else if requestedAppCount == 0 {
            let message = localization.string(
                "error.noEligibleApps",
                defaultValue: "没有可退出的应用"
            )
            failedEntryIDs.removeAll()
            errorMessage = message
            outcome = QuitAppsQuitOutcome(
                requestedAppCount: 0,
                failedAppNames: [],
                errorMessage: message
            )
        } else {
            failedEntryIDs.removeAll()
            errorMessage = nil
            outcome = QuitAppsQuitOutcome(
                requestedAppCount: requestedAppCount,
                failedAppNames: [],
                errorMessage: nil
            )
        }

        onQuitOutcome?(outcome)
        if outcome.didSucceed {
            onDone()
        }
        return outcome
    }
}

// MARK: - Selection Window

@MainActor
final class QuitAppsSelectionWindow: NSPanel {

    private let viewModel: QuitAppsViewModel
    private let localization: PluginLocalization
    private var launchObserver: (any NSObjectProtocol)?
    private var terminateObserver: (any NSObjectProtocol)?
    private var onDismiss: (() -> Void)?
    private var isDismissing = false

    var isEmpty: Bool {
        viewModel.entries.isEmpty
    }

    override func cancelOperation(_ sender: Any?) {
        dismiss()
    }

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        onQuitOutcome: ((QuitAppsQuitOutcome) -> Void)? = nil,
        onErrorMessageChange: ((String?) -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.localization = localization
        self.viewModel = QuitAppsViewModel(
            localization: localization,
            onQuitOutcome: onQuitOutcome,
            onErrorMessageChange: onErrorMessageChange
        )
        let size = NSSize(width: 360, height: 460)
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.onDismiss = onDismiss
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let effectView = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effectView.material = .sidebar
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.maskImage = Self.roundedMaskImage(size: size, cornerRadius: 16)

        let rootView = QuitAppsSelectionView(
            viewModel: viewModel,
            localization: localization,
            onDismiss: { [weak self] in
                self?.dismiss()
            },
            onLocaleChange: { [weak self] in
                guard let self else { return }
                self.title = localization.string("selection.title", defaultValue: "退出应用")
                self.setAccessibilityLabel(self.title)
            }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = effectView.bounds
        hostingView.autoresizingMask = [.width, .height]
        effectView.addSubview(hostingView)
        contentView = effectView
        setContentSize(size)

        viewModel.load()
        setupAppObservers()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()

        guard isVisible else { return }
        dismiss()
    }

    func dismiss(notifyingOwner: Bool = true) {
        guard !isDismissing else { return }
        isDismissing = true

        cleanup()
        orderOut(nil)

        let dismissalHandler = onDismiss
        onDismiss = nil
        if notifyingOwner {
            dismissalHandler?()
        }
    }

    private func setupAppObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        launchObserver = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.viewModel.load() }
        }
        terminateObserver = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.viewModel.load() }
        }
    }

    private func cleanup() {
        let nc = NSWorkspace.shared.notificationCenter
        if let obs = launchObserver { nc.removeObserver(obs); launchObserver = nil }
        if let obs = terminateObserver { nc.removeObserver(obs); terminateObserver = nil }
    }

    private static func roundedMaskImage(size: NSSize, cornerRadius: CGFloat) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(
            top: cornerRadius, left: cornerRadius,
            bottom: cornerRadius, right: cornerRadius
        )
        image.resizingMode = .stretch
        return image
    }
}

// MARK: - SwiftUI View

private struct QuitAppsSelectionView: View {
    @ObservedObject var viewModel: QuitAppsViewModel
    @ObservedObject private var runtimeLocale = PluginRuntimeLocalization.source
    let localization: PluginLocalization
    let onDismiss: () -> Void
    let onLocaleChange: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 72), spacing: 8)]

    var body: some View {
        let _ = runtimeLocale.revision
        let locale = runtimeLocale.locale
        VStack(spacing: 0) {
            headerView
            Divider().opacity(0.5)
            appGridView
            Divider().opacity(0.5)
            footerView
        }
        .environment(\.locale, locale)
        .environment(
            \.layoutDirection,
            locale.language.characterDirection == .rightToLeft ? .rightToLeft : .leftToRight
        )
        .onChange(of: runtimeLocale.revision, initial: true) { _, _ in onLocaleChange() }
    }

    // MARK: Header

    private var headerView: some View {
        HStack(spacing: 8) {
            Image(systemName: "power")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.red)
            Text(localization.string("selection.title", defaultValue: "退出应用"))
                .font(PluginTypography.pageTitle.font)
                .foregroundStyle(.primary)
            Spacer()
            Text(localization.format(
                "selection.appCountFormat",
                defaultValue: "%d 个应用",
                viewModel.entries.count
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
            if !viewModel.selectedEntries.isEmpty {
                Button(action: { viewModel.invertSelection() }) {
                    Text(localization.string("selection.invert", defaultValue: "反选"))
                        .font(PluginTypography.control.font)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: App Grid

    private var appGridView: some View {
        ScrollView {
            if viewModel.entries.isEmpty {
                VStack(spacing: 8) {
                    Spacer(minLength: 60)
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text(localization.string("selection.empty", defaultValue: "没有正在运行的应用"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 60)
                }
                .frame(maxWidth: .infinity)
            } else {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(viewModel.entries) { entry in
                        AppIconCell(entry: entry) {
                            viewModel.toggleEntry(id: entry.id)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: Footer

    private var footerView: some View {
        VStack(spacing: 6) {
            if let errorMessage = viewModel.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(PluginTypography.detail.font)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.red.opacity(0.1))
                )
            }

            Button(action: {
                viewModel.confirmQuit(onDone: onDismiss)
            }) {
                Text(viewModel.confirmTitle)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(.red)
            .disabled(viewModel.entries.isEmpty)

            Button(action: onDismiss) {
                Text(localization.string("selection.cancel", defaultValue: "取消"))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }
}

// MARK: - App Icon Cell

private struct AppIconCell: View {
    let entry: QuitAppEntry
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 5) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let icon = entry.icon {
                            Image(nsImage: icon)
                                .resizable()
                                .frame(width: 46, height: 46)
                        } else {
                            Image(systemName: "app.fill")
                                .resizable()
                                .frame(width: 46, height: 46)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                entry.isSelected ? Color.red : Color.clear,
                                lineWidth: 2
                            )
                    )

                    if entry.isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white, .red)
                            .offset(x: 5, y: -5)
                    }
                }

                Text(entry.displayName)
                    .font(PluginTypography.detail.font)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(entry.isSelected ? Color.red : Color.primary)
                    .frame(width: 68)
                    .help(entry.displayName)
            }
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(entry.isSelected ? Color.red.opacity(0.08) : Color.clear)
        )
    }
}
