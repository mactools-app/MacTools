import XCTest
import MacToolsPluginKit
@testable import MacTools
@testable import HomebrewPlugin

@MainActor
final class HomebrewPluginTests: XCTestCase {
    
    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "mactools.homebrew.customPath")
    }
    
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "mactools.homebrew.customPath")
        super.tearDown()
    }
    
    // Fake runner for testing
    @MainActor
    final class FakeHomebrewCommandRunner: HomebrewCommandRunning {
        var stubbedStatus: Int32 = 0
        var stubbedOutputs: [String: String] = [:]
        var runCalls: [[String]] = []
        var isCancelled = false
        var cancelCount = 0
        var suspendNextRun = false
        var suspendCancelCompletion = false
        private var suspendedRunContinuation: CheckedContinuation<Int32, Never>?
        private var suspendedCancelContinuation: CheckedContinuation<Void, Never>?
        
        func run(
            executable: String,
            arguments: [String],
            onOutput: @escaping @MainActor (String) -> Void,
            onError: @escaping @MainActor (String) -> Void
        ) async throws -> Int32 {
            runCalls.append(arguments)
            if suspendNextRun {
                suspendNextRun = false
                return await withCheckedContinuation { continuation in
                    suspendedRunContinuation = continuation
                }
            }
            
            // Determine stubbed output based on arguments
            var matchKey = ""
            if arguments.contains("tap") {
                matchKey = "tap"
            } else if arguments.contains("list") && arguments.contains("--formula") {
                matchKey = "list-formula"
            } else if arguments.contains("list") && arguments.contains("--cask") {
                matchKey = "list-cask"
            } else if arguments.contains("outdated") {
                matchKey = "outdated"
            } else if arguments.contains("info") && arguments.contains("--installed") {
                matchKey = "info-installed"
            } else if arguments.contains("search") && arguments.contains("--formula") {
                matchKey = "search-formula"
            } else if arguments.contains("search") && arguments.contains("--cask") {
                matchKey = "search-cask"
            }
            
            if let output = stubbedOutputs[matchKey] {
                onOutput(output)
            }
            
            return stubbedStatus
        }
        
        func cancel() async {
            isCancelled = true
            cancelCount += 1
            let continuation = suspendedRunContinuation
            suspendedRunContinuation = nil
            continuation?.resume(returning: 143)
            if suspendCancelCompletion {
                suspendCancelCompletion = false
                await withCheckedContinuation { continuation in
                    suspendedCancelContinuation = continuation
                }
            }
        }

        func releaseCancelCompletion() {
            let continuation = suspendedCancelContinuation
            suspendedCancelContinuation = nil
            continuation?.resume()
        }
    }
    

    func testCanonicalMaintenanceActionsAreBoundedAndReportCommandCompletion() async throws {
        let runner = FakeHomebrewCommandRunner()
        let controller = HomebrewController(runner: runner)
        controller.isBrewAvailable = true
        controller.brewPath = "/opt/homebrew/bin/brew"
        let plugin = HomebrewPlugin(controller: controller, localization: PluginLocalization(bundle: .main))

        XCTAssertEqual(
            plugin.actionDefinitions.map(\.key.actionID),
            ["update", "upgrade-all", "doctor", "cleanup"]
        )
        XCTAssertEqual(plugin.actionDefinitions.map(\.externalInvocationPolicy), Array(repeating: .unavailable, count: 4))
        XCTAssertEqual(plugin.actionDefinitions.map(\.risk), [.safe, .confirmationRequired, .safe, .confirmationRequired])
        XCTAssertTrue(plugin.actionDefinitions.allSatisfy { $0.executionTimeoutSeconds == 7_200 })
        XCTAssertTrue(plugin.actionDefinitions.allSatisfy {
            $0.capabilities.contains(.reportsProgress)
        })

        let doctor = try XCTUnwrap(plugin.actionDefinitions.first { $0.key.actionID == "doctor" })
        let handle = try plugin.beginAction(
            ActionInvocation(
                reference: ActionReference(key: doctor.key),
                source: .actionGrid,
                mode: .background
            )
        )

        let result = await handle.result()
        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(runner.runCalls, [["doctor"]])
        XCTAssertFalse(controller.isBusy)
    }

    func testUpdatingDeactivationCancelsAnActiveOperation() async {
        let runner = FakeHomebrewCommandRunner()
        let controller = HomebrewController(runner: runner)
        controller.isBusy = true
        let plugin = HomebrewPlugin(
            controller: controller,
            localization: PluginLocalization(bundle: .main)
        )

        plugin.deactivate(reason: .updating)
        for _ in 0 ..< 20 where runner.cancelCount == 0 {
            await Task.yield()
        }

        XCTAssertEqual(runner.cancelCount, 1)
        XCTAssertFalse(controller.isBusy)
    }

    func testCommandRunnerCancellationKillsDescendantProcessGroup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HomebrewCommandRunnerTests-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("bin")
        let brew = bin.appendingPathComponent("brew")
        let started = root.appendingPathComponent("started")
        let childPIDFile = root.appendingPathComponent("child.pid")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try """
        #!/bin/sh
        # HOMEBREW cancellation fixture
        trap '' TERM
        (
          trap '' TERM
          exec sleep 30
        ) &
        echo $! > "$1"
        echo started > "$2"
        wait
        """.write(to: brew, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: brew.path
        )
        let runner = HomebrewCommandRunner()
        let runTask = Task {
            try await runner.run(
                executable: brew.path,
                arguments: [childPIDFile.path, started.path],
                onOutput: { _ in },
                onError: { _ in }
            )
        }
        let deadline = ContinuousClock().now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: started.path),
              ContinuousClock().now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started.path))
        let childPID = try XCTUnwrap(Int32(
            try String(contentsOf: childPIDFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        ))
        defer { _ = kill(childPID, SIGKILL) }

        await runner.cancel()
        let status = try await runTask.value
        let exitDeadline = ContinuousClock.now + .seconds(1)
        while kill(childPID, 0) == 0, ContinuousClock.now < exitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertNotEqual(status, 0)
        XCTAssertEqual(kill(childPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testCommandRunnerWaitsForDescendantBeforeReturningSuccess() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HomebrewCommandRunnerTests-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("bin")
        let brew = bin.appendingPathComponent("brew")
        let completed = root.appendingPathComponent("completed")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try """
        #!/bin/sh
        # HOMEBREW descendant completion fixture
        (
          trap '' HUP TERM
          sleep 0.6
          echo completed > "$1"
        ) </dev/null >/dev/null 2>&1 &
        exit 0
        """.write(to: brew, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: brew.path
        )
        let runner = HomebrewCommandRunner()

        let status = try await runner.run(
            executable: brew.path,
            arguments: [completed.path],
            onOutput: { _ in },
            onError: { _ in }
        )

        XCTAssertEqual(status, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completed.path))
    }

    

    
    func testScanPopulatesPackagesAndTaps() async throws {
        let runner = FakeHomebrewCommandRunner()
        runner.stubbedOutputs = [
            "tap": "homebrew/core\nhomebrew/cask\n",
            "outdated": "{\"formulae\":[{\"name\":\"git\",\"installed_versions\":[\"2.51.0\"],\"current_version\":\"2.55.0\",\"pinned\":false}],\"casks\":[]}",
            "info-installed": "{\"formulae\":[{\"name\":\"git\",\"installed\":[{\"version\":\"2.51.0\"}],\"desc\":\"Distributed revision control system\",\"homepage\":\"https://git-scm.com/\",\"dependencies\":[\"pcre2\",\"openssl\"]},{\"name\":\"ripgrep\",\"installed\":[{\"version\":\"15.1.0\"}],\"desc\":\"\",\"homepage\":\"\",\"dependencies\":[]}],\"casks\":[{\"token\":\"iterm2\",\"installed\":\"3.5.0\",\"desc\":\"\",\"homepage\":\"\"}]}"
        ]
        
        let controller = HomebrewController(runner: runner)
        controller.isBrewAvailable = true // override for testing
        controller.brewPath = "/nonexistent/bin/brew"
        
        // Trigger scan
        controller.scanAll()
        
        // Wait for async operations to settle in controller (robust wait loop)
        let deadline = Date().addingTimeInterval(5.0)
        while controller.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        
        XCTAssertEqual(controller.taps.count, 2)
        XCTAssertEqual(controller.taps.map(\.name), ["homebrew/core", "homebrew/cask"])
        XCTAssertFalse(runner.runCalls.contains { $0.first == "list" })
        
        XCTAssertEqual(controller.installedPackages.count, 3)
        let gitPkg = try XCTUnwrap(controller.installedPackages.first { $0.name == "git" })
        XCTAssertEqual(gitPkg.version, "2.51.0")
        XCTAssertEqual(gitPkg.latestVersion, "2.55.0")
        XCTAssertTrue(gitPkg.isOutdated)
        XCTAssertEqual(gitPkg.desc, "Distributed revision control system")
        XCTAssertEqual(gitPkg.homepage, "https://git-scm.com/")
        XCTAssertEqual(gitPkg.dependencies, ["pcre2", "openssl"])
        
        // Verify reverse dependency logic
        let ripPkg = try XCTUnwrap(controller.installedPackages.first { $0.name == "ripgrep" })
        XCTAssertFalse(ripPkg.isOutdated)
        XCTAssertEqual(ripPkg.requiredBy(in: controller.installedPackages), [])
    }

    
    

    func testCaskPackageActionsUseBrewSubcommandBeforeCaskFlag() async throws {
        let runner = FakeHomebrewCommandRunner()
        runner.stubbedStatus = 1

        let controller = HomebrewController(runner: runner)
        controller.isBrewAvailable = true
        controller.brewPath = "/opt/homebrew/bin/brew"

        let package = BrewPackage(
            name: "iterm2",
            version: "3.5.0",
            latestVersion: "3.5.0",
            isCask: true,
            desc: "",
            homepage: "",
            isOutdated: false,
            isPinned: false
        )

        controller.install(package: package)
        var deadline = Date().addingTimeInterval(5.0)
        while controller.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(runner.runCalls.last, ["install", "--cask", "iterm2"])

        runner.runCalls.removeAll()
        controller.uninstall(package: package)
        deadline = Date().addingTimeInterval(5.0)
        while controller.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(runner.runCalls.last, ["uninstall", "--cask", "iterm2"])

        runner.runCalls.removeAll()
        controller.upgrade(package: package)
        deadline = Date().addingTimeInterval(5.0)
        while controller.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(runner.runCalls.last, ["upgrade", "--cask", "iterm2"])
    }
    
    
    func testScanAllFailurePath() async throws {
        let runner = FakeHomebrewCommandRunner()
        runner.stubbedStatus = 1 // non-zero status indicating failure
        
        let controller = HomebrewController(runner: runner)
        controller.isBrewAvailable = true
        controller.brewPath = "/opt/homebrew/bin/brew"
        
        controller.scanAll()
        
        let deadline = Date().addingTimeInterval(5.0)
        while controller.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        
        // Verify logs contain system error entries and do not falsely log completion
        let hasErrorLog = controller.logs.contains { $0.isError }
        XCTAssertTrue(hasErrorLog)
        XCTAssertFalse(controller.logs.contains { $0.text.contains("扫描完成") })
    }

    func testEnumerateTapsReadsTempDirectoryLayoutAndStripsHomebrewPrefix() throws {
        let fileManager = FileManager.default
        let prefix = fileManager.temporaryDirectory
            .appendingPathComponent("HomebrewTapsTests-\(UUID().uuidString)", isDirectory: true)
        let tapsDir = prefix.appendingPathComponent("Library/Taps", isDirectory: true)
        defer { try? fileManager.removeItem(at: prefix) }

        let directories = [
            "homebrew/homebrew-core",
            "homebrew/homebrew-cask",
            "acme/tools",
            "acme/homebrew-custom",
            ".hidden/homebrew-ignored",
        ]
        for relative in directories {
            try fileManager.createDirectory(
                at: tapsDir.appendingPathComponent(relative, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        try Data().write(to: tapsDir.appendingPathComponent("stray-file"))
        try Data().write(to: tapsDir.appendingPathComponent("acme/README.md"))

        let brewPath = prefix.appendingPathComponent("bin/brew").path
        XCTAssertEqual(
            HomebrewController.enumerateTaps(forBrewPath: brewPath),
            ["acme/custom", "acme/tools", "homebrew/cask", "homebrew/core"]
        )

        let missingBrewPath = prefix.appendingPathComponent("missing/bin/brew").path
        XCTAssertNil(HomebrewController.enumerateTaps(forBrewPath: missingBrewPath))
    }

    func testInvalidCustomPathIsRejected() {
        UserDefaults.standard.removeObject(forKey: "mactools.homebrew.customPath")
        let runner = FakeHomebrewCommandRunner()
        let controller = HomebrewController(runner: runner)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let binDir = tempDir.appendingPathComponent("bin")
        let invalidBrewFile = binDir.appendingPathComponent("brew")
        try? FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try? "#!/bin/sh\n# not homebrew\n".write(to: invalidBrewFile, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: invalidBrewFile.path)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults.standard.removeObject(forKey: "mactools.homebrew.customPath")
        }

        controller.updateCustomPath(invalidBrewFile.path)

        XCTAssertNil(UserDefaults.standard.string(forKey: "mactools.homebrew.customPath"))
        XCTAssertNotEqual(controller.brewPath, invalidBrewFile.path)
        XCTAssertTrue(controller.logs.contains { $0.isError })
    }

    func testFormulaAndCaskWithSameNameKeepIsolatedMetadataAndDependencies() async throws {
        let runner = FakeHomebrewCommandRunner()
        runner.stubbedOutputs = [
            "tap": "homebrew/core\n",
            "outdated": """
            {"formulae":[{"name":"docker","installed_versions":["27.0.0"],"current_version":"27.1.0","pinned":true}],"casks":[{"name":"docker","installed_versions":["4.30.0"],"current_version":"4.32.0"}]}
            """,
            "info-installed": """
            {"formulae":[{"name":"docker","installed":[{"version":"27.0.0"}],"desc":"Docker CLI","homepage":"https://example.com/cli","dependencies":["go"]},{"name":"helper","installed":[{"version":"1.0.0"}],"desc":"Helper","homepage":"https://example.com/helper","dependencies":["docker"]}],"casks":[{"token":"docker","installed":"4.30.0","name":["Docker Desktop"],"desc":"Docker Desktop app","homepage":"https://example.com/desktop"}]}
            """,
        ]

        let controller = HomebrewController(runner: runner)
        controller.isBrewAvailable = true
        controller.brewPath = "/nonexistent/bin/brew"
        controller.scanAll()

        let deadline = Date().addingTimeInterval(5.0)
        while controller.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        let formula = try XCTUnwrap(controller.installedPackages.first { $0.name == "docker" && !$0.isCask })
        let cask = try XCTUnwrap(controller.installedPackages.first { $0.name == "docker" && $0.isCask })
        let outdatedFormula = try XCTUnwrap(controller.outdatedPackages.first { $0.name == "docker" && !$0.isCask })
        let outdatedCask = try XCTUnwrap(controller.outdatedPackages.first { $0.name == "docker" && $0.isCask })
        XCTAssertEqual(formula.latestVersion, "27.1.0")
        XCTAssertTrue(formula.isPinned)
        XCTAssertEqual(formula.desc, "Docker CLI")
        XCTAssertEqual(formula.homepage, "https://example.com/cli")
        XCTAssertEqual(formula.dependencies, ["go"])
        XCTAssertEqual(formula.requiredBy(in: controller.installedPackages), ["helper"])
        XCTAssertEqual(outdatedFormula.desc, "Docker CLI")

        XCTAssertEqual(cask.latestVersion, "4.32.0")
        XCTAssertFalse(cask.isPinned)
        XCTAssertEqual(cask.desc, "Docker Desktop app")
        XCTAssertEqual(cask.homepage, "https://example.com/desktop")
        XCTAssertEqual(cask.dependencies, [])
        XCTAssertEqual(cask.requiredBy(in: controller.installedPackages), [])
        XCTAssertEqual(outdatedCask.desc, "Docker Desktop app")
    }

    func testNewSearchSupersedesInFlightSearchAndEmptyQueryClears() async throws {
        let runner = FakeHomebrewCommandRunner()
        runner.suspendNextRun = true
        runner.stubbedOutputs = [
            "search-formula": "ripgrep\n",
            "search-cask": "",
        ]
        let controller = HomebrewController(runner: runner)
        controller.isBrewAvailable = true
        controller.brewPath = "/opt/homebrew/bin/brew"

        controller.search(query: "old")
        let startDeadline = Date().addingTimeInterval(2.0)
        while !runner.runCalls.contains(["search", "--formula", "old"]) && Date() < startDeadline {
            await Task.yield()
        }
        XCTAssertTrue(runner.runCalls.contains(["search", "--formula", "old"]))
        controller.search(query: "ripgrep")

        let deadline = Date().addingTimeInterval(5.0)
        while controller.isSearching && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.searchQuery, "ripgrep")
        XCTAssertEqual(controller.searchResults.map(\.name), ["ripgrep"])
        XCTAssertGreaterThanOrEqual(runner.cancelCount, 1)

        runner.suspendNextRun = true
        controller.search(query: "hanging")
        let hangDeadline = Date().addingTimeInterval(2.0)
        while !runner.runCalls.contains(["search", "--formula", "hanging"]) && Date() < hangDeadline {
            await Task.yield()
        }
        controller.search(query: "   ")
        XCTAssertEqual(controller.searchQuery, "")
        XCTAssertTrue(controller.searchResults.isEmpty)
        XCTAssertFalse(controller.isSearching)
        let cancelDeadline = Date().addingTimeInterval(2.0)
        while runner.cancelCount < 2 && Date() < cancelDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(runner.cancelCount, 2)

        let idleCancels = runner.cancelCount
        controller.cancelCurrentOperation()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(runner.cancelCount, idleCancels)
    }

    func testBusyCommandCancelsSearchBeforeEmptySearchRaceAndHonorsCancelDuringPriorCancel() async throws {
        let runner = FakeHomebrewCommandRunner()
        runner.suspendNextRun = true
        runner.suspendCancelCompletion = true
        let controller = HomebrewController(runner: runner)
        controller.isBrewAvailable = true
        controller.brewPath = "/opt/homebrew/bin/brew"

        controller.search(query: "alpha")
        let startDeadline = Date().addingTimeInterval(2.0)
        while runner.runCalls.isEmpty && Date() < startDeadline {
            await Task.yield()
        }

        let pkg = BrewPackage(
            name: "wget",
            version: "",
            latestVersion: "",
            isCask: false,
            desc: "",
            homepage: "",
            isOutdated: false,
            isPinned: false
        )
        controller.install(package: pkg)
        controller.search(query: "")
        controller.search(query: "blocked-while-busy")
        controller.cancelCurrentOperation()
        runner.releaseCancelCompletion()

        let deadline = Date().addingTimeInterval(2.0)
        while controller.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(runner.runCalls.allSatisfy { $0.first == "search" && $0.last == "alpha" })
        XCTAssertGreaterThanOrEqual(runner.cancelCount, 1)
    }
}
