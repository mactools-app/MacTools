import AppKit
import XCTest
import MacToolsPluginKit
@testable import MacTools
@testable import QuitAppsPlugin

@MainActor
final class QuitAppsPluginTests: XCTestCase {

    // MARK: - Plugin Metadata

    func testActionPresentationFollowsLiveLanguageChanges() throws {
        let original = UserDefaults.standard.string(
            forKey: PluginRuntimeLocalization.preferenceUserDefaultsKey
        )
        defer { PluginRuntimeLocalization.source.setPreference(original) }
        let resource = try makeLocalizationBundle()
        defer { try? FileManager.default.removeItem(at: resource.directory) }
        PluginRuntimeLocalization.source.setPreference("en")
        var presentationCount = 0
        let plugin = QuitAppsPlugin(
            localization: PluginLocalization(bundle: resource.bundle),
            runningAppCountProvider: { 2 },
            selectionPresenter: { presentationCount += 1; return true }
        )
        plugin.refresh()
        let metadata = plugin.metadata
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        let definition = try XCTUnwrap(plugin.actionDefinitions.first)
        XCTAssertEqual(definition.title, "English title")

        PluginRuntimeLocalization.source.setPreference("ar")
        XCTAssertEqual(plugin.metadata.title, "عنوان عربي")
        XCTAssertEqual(plugin.actionDefinitions.first?.title, "عنوان عربي")
        XCTAssertEqual(plugin.actionDefinitions.first?.description, "وصف عربي")
        XCTAssertEqual(plugin.actionCatalogEntries.first?.title, "عنوان عربي")
        XCTAssertEqual(plugin.metadata.id, metadata.id)
        XCTAssertEqual(plugin.metadata.order, metadata.order)
        XCTAssertEqual(plugin.metadata.iconName, metadata.iconName)
        XCTAssertEqual(plugin.actionDefinitions.first?.key, definition.key)
        XCTAssertEqual(plugin.actionCatalogEntries.first?.reference, reference)
        XCTAssertTrue(plugin.actionAvailability(for: reference).isAvailable)
        XCTAssertEqual(presentationCount, 0)

        PluginRuntimeLocalization.source.setPreference("en")
        XCTAssertEqual(plugin.actionDefinitions.first?.title, "English title")
        XCTAssertEqual(plugin.actionDefinitions.first?.description, "English description")
    }

    // MARK: - QuitAppsViewModel – invertSelection
    func testInvertSelectionTogglesAllEntries() {
        let vm = QuitAppsViewModel()
        vm.entries = [
            makeEntry(id: "a", isSelected: false),
            makeEntry(id: "b", isSelected: true),
        ]

        vm.invertSelection()

        XCTAssertTrue(vm.entries[0].isSelected)
        XCTAssertFalse(vm.entries[1].isSelected)
    }

    // MARK: - QuitAppsViewModel – toggleEntry

    func testToggleEntryChangesSelectionState() {
        let vm = QuitAppsViewModel()
        vm.entries = [makeEntry(id: "x", isSelected: false)]

        vm.toggleEntry(id: "x")

        XCTAssertTrue(vm.entries[0].isSelected)
    }

    func testLoadExcludesHostApp() {
        let vm = QuitAppsViewModel()
        let host = FakeQuitAppRunningApplication(
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "host"
        )

        vm.load(applications: [host])

        let containsHost = vm.entries.contains { $0.id == Bundle.main.bundleIdentifier }
        XCTAssertFalse(containsHost)
    }

    func testLoadPreservesExistingSelection() {
        let vm = QuitAppsViewModel()
        let application = FakeQuitAppRunningApplication(bundleIdentifier: "com.example.app")
        vm.load(applications: [application])

        let first = vm.entries[0]
        vm.toggleEntry(id: first.id)

        vm.load(applications: [application])

        XCTAssertTrue(vm.entries.first { $0.id == first.id }?.isSelected == true)
    }

    func testLoadGroupsMultipleInstancesOfTheSameApplication() {
        let first = FakeQuitAppRunningApplication(
            bundleIdentifier: "com.example.app",
            localizedName: "Example"
        )
        let second = FakeQuitAppRunningApplication(
            bundleIdentifier: "com.example.app",
            localizedName: "Example"
        )
        let vm = QuitAppsViewModel()

        vm.load(applications: [first, second])

        XCTAssertEqual(vm.entries.count, 1)
        XCTAssertEqual(vm.entries[0].id, "com.example.app")
        XCTAssertEqual(vm.entries[0].displayName, "Example")
        XCTAssertEqual(vm.entries[0].applications.count, 2)
    }

    func testLoadExcludesTerminatedAndNonRegularApplications() {
        let terminated = FakeQuitAppRunningApplication(
            bundleIdentifier: "com.example.terminated",
            isTerminated: true
        )
        let accessory = FakeQuitAppRunningApplication(
            activationPolicy: .accessory,
            bundleIdentifier: "com.example.accessory"
        )
        let running = FakeQuitAppRunningApplication(bundleIdentifier: "com.example.running")
        let vm = QuitAppsViewModel()

        vm.load(applications: [terminated, accessory, running])

        XCTAssertEqual(vm.entries.map(\.id), ["com.example.running"])
    }

    func testConfirmQuitTerminatesEveryInstanceInSelectedApplication() {
        let first = FakeQuitAppRunningApplication(bundleIdentifier: "com.example.selected")
        let second = FakeQuitAppRunningApplication(bundleIdentifier: "com.example.selected")
        let unselected = FakeQuitAppRunningApplication(bundleIdentifier: "com.example.other")
        let vm = QuitAppsViewModel()
        vm.load(applications: [first, second, unselected])
        vm.toggleEntry(id: "com.example.selected")
        var didFinish = false

        vm.confirmQuit { didFinish = true }

        XCTAssertEqual(first.terminateCallCount, 1)
        XCTAssertEqual(second.terminateCallCount, 1)
        XCTAssertEqual(unselected.terminateCallCount, 0)
        XCTAssertTrue(didFinish)
    }

    func testCatalogProducesUniqueIDsAndStableOrdering() {
        let second = FakeQuitAppRunningApplication(
            bundleIdentifier: "com.example.second",
            localizedName: "Same Name"
        )
        let first = FakeQuitAppRunningApplication(
            bundleIdentifier: "com.example.first",
            localizedName: "Same Name"
        )
        let duplicate = FakeQuitAppRunningApplication(
            bundleIdentifier: "com.example.first",
            localizedName: "Same Name"
        )

        let groups = QuitAppsApplicationCatalog.groups(
            from: [second, first, duplicate],
            excludingBundleIdentifier: nil
        )

        XCTAssertEqual(groups.map(\.id), ["com.example.first", "com.example.second"])
        XCTAssertEqual(Set(groups.map(\.id)).count, groups.count)
        XCTAssertEqual(
            QuitAppsApplicationCatalog.applicationCount(
                from: [second, first, duplicate],
                excludingBundleIdentifier: nil
            ),
            2
        )
    }

    func testCanonicalActionOpensTheInteractiveAppChooser() async throws {
        var presentationCount = 0
        let plugin = QuitAppsPlugin(
            runningAppCountProvider: { 2 },
            selectionPresenter: { presentationCount += 1; return true }
        )
        plugin.refresh()
        let definition = try XCTUnwrap(plugin.actionDefinitions.first)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertEqual(definition.capabilities, [.foregroundInteractive, .opensInterface])
        XCTAssertEqual(definition.externalInvocationPolicy, .unavailable)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .foreground)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(presentationCount, 1)
    }

    func testCanonicalActionIsUnavailableWithoutRunningApps() throws {
        let plugin = QuitAppsPlugin(runningAppCountProvider: { 0 })
        plugin.refresh()
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
    }

    func testActionValidationRejectsUnknownKeyUnsupportedSchemaAndUnexpectedParameters() async throws {
        var presentationCount = 0
        let plugin = QuitAppsPlugin(
            runningAppCountProvider: { 2 },
            selectionPresenter: { presentationCount += 1; return true }
        )
        plugin.refresh()
        let validReference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let unknownReferences = [
            ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "choose-apps")),
            ActionReference(key: ActionKey(providerID: "quit-apps", actionID: "unknown-action")),
        ]
        for reference in unknownReferences {
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(PluginKitLocalization.actionUnavailable)
            )
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .foreground)
            ).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionUnavailable))
        }

        let invalidParameterReferences = [
            ActionReference(key: validReference.key, schemaVersion: 0),
            ActionReference(key: validReference.key, schemaVersion: 2),
            ActionReference(
                key: validReference.key,
                schemaVersion: 1,
                parameters: try ActionParameterSet(["force": .boolean(true)])
            ),
        ]
        for reference in invalidParameterReferences {
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(PluginKitLocalization.actionInvalidParameters)
            )
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .foreground)
            ).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionInvalidParameters))
        }

        XCTAssertEqual(presentationCount, 0)
    }

    func testBeginActionRejectsBackgroundAutomaticAndExternalSources() async throws {
        var presentationCount = 0
        let plugin = QuitAppsPlugin(
            runningAppCountProvider: { 2 },
            selectionPresenter: { presentationCount += 1; return true }
        )
        plugin.refresh()
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let disallowedInvocations = [
            ActionInvocation(reference: reference, source: .test, mode: .background),
            ActionInvocation(reference: reference, source: .automaticRule, mode: .foreground),
            ActionInvocation(reference: reference, source: .runLink, mode: .foreground),
            ActionInvocation(reference: reference, source: .appIntent, mode: .foreground),
            ActionInvocation(reference: reference, source: .cli, mode: .foreground),
        ]

        for invocation in disallowedInvocations {
            let result = try await plugin.beginAction(invocation).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionUnavailable))
        }

        XCTAssertEqual(presentationCount, 0)
    }

    func testBeginActionRefreshesCountAndFailsTruthfullyWhenNoAppsRemainOrPresenterFails() async throws {
        var currentCount = 2
        var presentationCount = 0
        let plugin = QuitAppsPlugin(
            runningAppCountProvider: { currentCount },
            selectionPresenter: { presentationCount += 1; return true }
        )
        plugin.refresh()
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        let cancelledHandle = try plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .foreground)
        )
        cancelledHandle.cancel()
        let cancelledResult = await cancelledHandle.result()
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertEqual(presentationCount, 0)

        plugin.handleQuitOutcome(QuitAppsQuitOutcome(
            requestedAppCount: 0,
            failedAppNames: ["OldApp"],
            errorMessage: "Failed to quit: OldApp"
        ))
        XCTAssertEqual(plugin.rowState.errorMessage, "Failed to quit: OldApp")

        currentCount = 0
        let staleResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .foreground)
        ).result()
        XCTAssertEqual(staleResult, .failed(message: "无正在运行的应用"))
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertEqual(presentationCount, 0)

        let failingPlugin = QuitAppsPlugin(
            runningAppCountProvider: { 1 },
            selectionPresenter: { false }
        )
        failingPlugin.refresh()
        let failingResult = try await failingPlugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .foreground)
        ).result()
        XCTAssertEqual(failingResult, .failed(message: PluginKitLocalization.actionFailed))
        XCTAssertEqual(failingPlugin.rowState.errorMessage, PluginKitLocalization.actionFailed)

        currentCount = 2
        plugin.refresh()
        plugin.deactivate(reason: .disabled)
        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)
        let deactivatedResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .foreground)
        ).result()
        XCTAssertEqual(deactivatedResult, .failed(message: PluginKitLocalization.actionUnavailable))
        XCTAssertEqual(presentationCount, 0)
    }

    func testCatalogAndViewModelExcludeProtectedSystemAppsAndSelfProcess() {
        let hostPID: pid_t = 4242
        let applications: [any QuitAppRunningApplication] = [
            FakeQuitAppRunningApplication(processIdentifier: 100, bundleIdentifier: "com.apple.finder", localizedName: "Finder"),
            FakeQuitAppRunningApplication(processIdentifier: 101, bundleIdentifier: " COM.APPLE.FINDER ", localizedName: "Finder Upper"),
            FakeQuitAppRunningApplication(processIdentifier: 102, bundleIdentifier: "com.apple.dock", localizedName: "Dock"),
            FakeQuitAppRunningApplication(processIdentifier: 103, bundleIdentifier: "com.apple.loginwindow", localizedName: "loginwindow"),
            FakeQuitAppRunningApplication(processIdentifier: 104, bundleIdentifier: "com.apple.SystemUIServer", localizedName: "SystemUIServer"),
            FakeQuitAppRunningApplication(processIdentifier: 105, bundleIdentifier: "com.apple.WindowManager", localizedName: "WindowManager"),
            FakeQuitAppRunningApplication(processIdentifier: 106, bundleIdentifier: "com.apple.controlcenter", localizedName: "Control Center"),
            FakeQuitAppRunningApplication(processIdentifier: 107, bundleIdentifier: "CC.GGBOND.MACTOOLS", localizedName: "MacTools"),
            FakeQuitAppRunningApplication(processIdentifier: hostPID, bundleIdentifier: "com.example.samepid", localizedName: "Self PID"),
            FakeQuitAppRunningApplication(processIdentifier: 108, bundleIdentifier: "   ", localizedName: "Whitespace"),
            FakeQuitAppRunningApplication(processIdentifier: 200, bundleIdentifier: "com.example.notes", localizedName: "Notes"),
        ]

        let count = QuitAppsApplicationCatalog.applicationCount(
            from: applications,
            excludingBundleIdentifier: "cc.ggbond.mactools",
            excludingProcessIdentifier: hostPID
        )
        XCTAssertEqual(count, 1)

        let vm = QuitAppsViewModel(
            excludingBundleIdentifier: "cc.ggbond.mactools",
            excludingProcessIdentifier: hostPID
        )
        vm.load(applications: applications)

        XCTAssertEqual(vm.entries.map(\.id), ["com.example.notes"])
    }

    func testConfirmQuitNeverTerminatesProtectedOrSelfAppsAndReportsNoEligibleApps() {
        let hostPID: pid_t = 5151
        let finder = FakeQuitAppRunningApplication(
            processIdentifier: 10,
            bundleIdentifier: "com.apple.finder",
            localizedName: "Finder"
        )
        let selfByBundle = FakeQuitAppRunningApplication(
            processIdentifier: 11,
            bundleIdentifier: "cc.ggbond.mactools",
            localizedName: "MacTools"
        )
        let selfByPID = FakeQuitAppRunningApplication(
            processIdentifier: hostPID,
            bundleIdentifier: "com.example.alias",
            localizedName: "Alias"
        )
        let alreadyTerminated = FakeQuitAppRunningApplication(
            processIdentifier: 12,
            bundleIdentifier: "com.example.closed",
            localizedName: "Closed",
            isTerminated: true
        )

        let vm = QuitAppsViewModel(
            excludingBundleIdentifier: "cc.ggbond.mactools",
            excludingProcessIdentifier: hostPID
        )
        vm.entries = [
            QuitAppEntry(group: QuitAppGroup(id: "com.apple.finder", displayName: "Finder", icon: nil, applications: [finder]), isSelected: false),
            QuitAppEntry(group: QuitAppGroup(id: "cc.ggbond.mactools", displayName: "MacTools", icon: nil, applications: [selfByBundle]), isSelected: false),
            QuitAppEntry(group: QuitAppGroup(id: "com.example.alias", displayName: "Alias", icon: nil, applications: [selfByPID]), isSelected: false),
            QuitAppEntry(group: QuitAppGroup(id: "com.example.closed", displayName: "Closed", icon: nil, applications: [alreadyTerminated]), isSelected: false),
        ]

        var didFinish = false
        let outcome = vm.confirmQuit { didFinish = true }

        XCTAssertEqual(finder.terminateCallCount, 0)
        XCTAssertEqual(selfByBundle.terminateCallCount, 0)
        XCTAssertEqual(selfByPID.terminateCallCount, 0)
        XCTAssertEqual(alreadyTerminated.terminateCallCount, 0)
        XCTAssertFalse(outcome.didSucceed)
        XCTAssertEqual(outcome.requestedAppCount, 0)
        XCTAssertTrue(outcome.failedAppNames.isEmpty)
        XCTAssertNotNil(outcome.errorMessage)
        XCTAssertEqual(vm.errorMessage, outcome.errorMessage)
        XCTAssertFalse(didFinish)
    }

    func testConfirmQuitReportsFailurePartialFailureAndMultiInstanceFailureTruthfully() {
        let stubborn = FakeQuitAppRunningApplication(
            processIdentifier: 301,
            bundleIdentifier: "com.example.stubborn",
            localizedName: "Stubborn",
            terminateResult: false
        )
        let totalFailVM = QuitAppsViewModel(excludingBundleIdentifier: nil, excludingProcessIdentifier: 9999)
        totalFailVM.load(applications: [stubborn])
        var totalDidFinish = false
        let totalOutcome = totalFailVM.confirmQuit { totalDidFinish = true }

        XCTAssertFalse(totalOutcome.didSucceed)
        XCTAssertEqual(totalOutcome.requestedAppCount, 0)
        XCTAssertEqual(totalOutcome.failedAppNames, ["Stubborn"])
        XCTAssertTrue(totalOutcome.errorMessage?.contains("Stubborn") == true)
        XCTAssertEqual(totalFailVM.errorMessage, totalOutcome.errorMessage)
        XCTAssertFalse(totalDidFinish)

        let closingApp = FakeQuitAppRunningApplication(
            processIdentifier: 302,
            bundleIdentifier: "com.example.closing",
            localizedName: "Closing",
            terminateResult: true
        )
        let unsavedApp = FakeQuitAppRunningApplication(
            processIdentifier: 303,
            bundleIdentifier: "com.example.unsaved",
            localizedName: "Unsaved Editor",
            terminateResult: false
        )
        var reportedOutcomes: [QuitAppsQuitOutcome] = []
        let partialVM = QuitAppsViewModel(
            excludingBundleIdentifier: nil,
            excludingProcessIdentifier: 9999,
            onQuitOutcome: { reportedOutcomes.append($0) }
        )
        partialVM.load(applications: [closingApp, unsavedApp])
        var partialDidFinish = false
        let partialOutcome = partialVM.confirmQuit { partialDidFinish = true }

        XCTAssertFalse(partialOutcome.didSucceed)
        XCTAssertEqual(partialOutcome.requestedAppCount, 1)
        XCTAssertEqual(partialOutcome.failedAppNames, ["Unsaved Editor"])
        XCTAssertTrue(partialOutcome.errorMessage?.contains("Unsaved Editor") == true)
        XCTAssertEqual(reportedOutcomes, [partialOutcome])
        XCTAssertFalse(partialDidFinish)

        partialVM.load(applications: [unsavedApp])
        XCTAssertEqual(partialVM.errorMessage, partialOutcome.errorMessage)

        partialVM.load(applications: [])
        XCTAssertNil(partialVM.errorMessage)

        let firstInstance = FakeQuitAppRunningApplication(
            processIdentifier: 304,
            bundleIdentifier: "com.example.multi",
            localizedName: "Multi",
            terminateResult: true
        )
        let secondInstance = FakeQuitAppRunningApplication(
            processIdentifier: 305,
            bundleIdentifier: "com.example.multi",
            localizedName: "Multi",
            terminateResult: false
        )
        let multiVM = QuitAppsViewModel(excludingBundleIdentifier: nil, excludingProcessIdentifier: 9999)
        multiVM.load(applications: [firstInstance, secondInstance])
        var multiDidFinish = false
        let multiOutcome = multiVM.confirmQuit { multiDidFinish = true }

        XCTAssertEqual(firstInstance.terminateCallCount, 1)
        XCTAssertEqual(secondInstance.terminateCallCount, 1)
        XCTAssertFalse(multiOutcome.didSucceed)
        XCTAssertEqual(multiOutcome.requestedAppCount, 0)
        XCTAssertEqual(multiOutcome.failedAppNames, ["Multi"])
        XCTAssertFalse(multiDidFinish)
    }

    func testPluginSurfacesQuitOutcomeFailureAndClearsWhenNoAppsRemain() {
        var runningCount = 2
        let plugin = QuitAppsPlugin(runningAppCountProvider: { runningCount })
        var stateChanges = 0
        plugin.onStateChange = { stateChanges += 1 }
        plugin.refresh()
        stateChanges = 0

        runningCount = 1
        let failedOutcome = QuitAppsQuitOutcome(
            requestedAppCount: 1,
            failedAppNames: ["Editor"],
            errorMessage: "Failed to quit: Editor"
        )
        plugin.handleQuitOutcome(failedOutcome)

        XCTAssertEqual(plugin.rowState.errorMessage, "Failed to quit: Editor")
        XCTAssertEqual(stateChanges, 1)

        runningCount = 0
        plugin.refresh()

        XCTAssertNil(plugin.rowState.errorMessage)
        XCTAssertFalse(plugin.rowState.isEnabled)
        XCTAssertEqual(stateChanges, 2)
    }

    func testMultiAppFailureUpdatesRemainingFailedNamesAndPreservesCaseInsensitiveGroupIdentity() {
        let appA = FakeQuitAppRunningApplication(
            processIdentifier: 401,
            bundleIdentifier: "com.example.a",
            localizedName: "AppA",
            terminateResult: false
        )
        let appB = FakeQuitAppRunningApplication(
            processIdentifier: 402,
            bundleIdentifier: "com.example.b",
            localizedName: "AppB",
            terminateResult: false
        )
        var syncedErrors: [String?] = []
        let vm = QuitAppsViewModel(
            excludingBundleIdentifier: nil,
            excludingProcessIdentifier: 9999,
            onErrorMessageChange: { syncedErrors.append($0) }
        )
        vm.load(applications: [appA, appB])
        _ = vm.confirmQuit()
        XCTAssertTrue(vm.errorMessage?.contains("AppA") == true)
        XCTAssertTrue(vm.errorMessage?.contains("AppB") == true)

        vm.load(applications: [appB])
        XCTAssertEqual(vm.errorMessage?.contains("AppA"), false)
        XCTAssertEqual(vm.errorMessage?.contains("AppB"), true)
        XCTAssertEqual(syncedErrors.last ?? nil, vm.errorMessage)

        vm.load(applications: [])
        XCTAssertNil(vm.errorMessage)
        XCTAssertNil(syncedErrors.last ?? "unexpected")

        let upperInstance = FakeQuitAppRunningApplication(
            processIdentifier: 501,
            bundleIdentifier: "com.example.MyApp",
            localizedName: "MyApp",
            terminateResult: true
        )
        let lowerInstance = FakeQuitAppRunningApplication(
            processIdentifier: 502,
            bundleIdentifier: "com.example.myapp",
            localizedName: "MyApp",
            terminateResult: false
        )
        let caseVM = QuitAppsViewModel(excludingBundleIdentifier: nil, excludingProcessIdentifier: 9999)
        caseVM.load(applications: [upperInstance, lowerInstance])
        XCTAssertEqual(caseVM.entries.map(\.id), ["com.example.myapp"])
        caseVM.toggleEntry(id: "com.example.myapp")
        _ = caseVM.confirmQuit()
        XCTAssertNotNil(caseVM.errorMessage)

        caseVM.load(applications: [lowerInstance])
        XCTAssertEqual(caseVM.entries.map(\.id), ["com.example.myapp"])
        XCTAssertEqual(caseVM.selectedEntries.map(\.id), ["com.example.myapp"])
        XCTAssertNotNil(caseVM.errorMessage)
    }

    private func makeLocalizationBundle() throws -> (bundle: Bundle, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundleURL = directory.appendingPathComponent("LocalizationTests.bundle", isDirectory: true)
        for (language, values) in [
            "en": ["metadata.title": "English title", "metadata.description": "English description"],
            "ar": ["metadata.title": "عنوان عربي", "metadata.description": "وصف عربي"],
        ] {
            let languageURL = bundleURL.appendingPathComponent("\(language).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: languageURL, withIntermediateDirectories: true)
            try values.map { "\"\($0.key)\" = \"\($0.value)\";" }
                .joined(separator: "\n")
                .write(
                    to: languageURL.appendingPathComponent("Localizable.strings"),
                    atomically: true,
                    encoding: .utf8
                )
        }
        return (try XCTUnwrap(Bundle(url: bundleURL)), directory)
    }

    private func makeEntry(id: String, isSelected: Bool) -> QuitAppEntry {
        QuitAppEntry(
            group: QuitAppGroup(
                id: id,
                displayName: id,
                icon: nil,
                applications: [FakeQuitAppRunningApplication(bundleIdentifier: id)]
            ),
            isSelected: isSelected
        )
    }
}

private final class FakeQuitAppRunningApplication: QuitAppRunningApplication {
    let processIdentifier: pid_t
    let activationPolicy: NSApplication.ActivationPolicy
    let bundleIdentifier: String?
    let localizedName: String?
    let icon: NSImage?
    var isTerminated: Bool
    let terminateResult: Bool
    private(set) var terminateCallCount = 0

    init(
        processIdentifier: pid_t = -1,
        activationPolicy: NSApplication.ActivationPolicy = .regular,
        bundleIdentifier: String?,
        localizedName: String? = "Example",
        icon: NSImage? = nil,
        isTerminated: Bool = false,
        terminateResult: Bool = true
    ) {
        self.processIdentifier = processIdentifier
        self.activationPolicy = activationPolicy
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.icon = icon
        self.isTerminated = isTerminated
        self.terminateResult = terminateResult
    }

    func terminate() -> Bool {
        terminateCallCount += 1
        if terminateResult {
            isTerminated = true
        }
        return terminateResult
    }
}
