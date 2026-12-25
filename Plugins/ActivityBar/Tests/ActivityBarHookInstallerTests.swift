import Darwin
import XCTest
@testable import ActivityBarPlugin

final class ActivityBarHookInstallerTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ActivityBarHookInstallerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    func testInstallWritesScriptsAndToolConfigurations() throws {
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: temporaryDirectory,
            hookScriptsDirectory: temporaryDirectory.appendingPathComponent("hooks")
        )
        let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")

        let summary = try installer.install()

        XCTAssertEqual(summary.installedTools, ["Claude Code", "Cursor", "Codex"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.hookScriptsDirectory.path))

        let claudeScript = paths.hookScriptsDirectory.appendingPathComponent("mactools-activity-claude-hook.sh")
        let scriptText = try String(contentsOf: claudeScript, encoding: .utf8)
        XCTAssertTrue(scriptText.contains("/tmp/mactools-test.sock"))

        let permissions = try FileManager.default.attributesOfItem(atPath: claudeScript.path)[.posixPermissions] as? Int
        XCTAssertEqual((permissions ?? 0) & 0o111, 0o111)

        let claudeSettings = try readJSONObject(paths.claudeSettingsPath)
        let claudeHooks = try XCTUnwrap(claudeSettings["hooks"] as? [String: Any])
        XCTAssertNotNil(claudeHooks["UserPromptSubmit"])

        let cursorSettings = try readJSONObject(paths.cursorHooksPath)
        let cursorHooks = try XCTUnwrap(cursorSettings["hooks"] as? [String: Any])
        XCTAssertNotNil(cursorHooks["beforeSubmitPrompt"])

        let codexConfig = try String(contentsOf: paths.codexConfigPath, encoding: .utf8)
        XCTAssertTrue(codexConfig.contains("codex_hooks = true"))

        let codexSettings = try readJSONObject(paths.codexHooksPath)
        let codexHooks = try XCTUnwrap(codexSettings["hooks"] as? [String: Any])
        XCTAssertNotNil(codexHooks["PreToolUse"])
    }

    func testInstallIsIdempotentForClaudeHooks() throws {
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: temporaryDirectory,
            hookScriptsDirectory: temporaryDirectory.appendingPathComponent("hooks")
        )
        let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")

        _ = try installer.install()
        let first = try Data(contentsOf: paths.claudeSettingsPath)
        _ = try installer.install()
        let second = try Data(contentsOf: paths.claudeSettingsPath)

        XCTAssertEqual(first, second)
    }

    func testUninstallRemovesOnlyActivityBarHooks() throws {
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: temporaryDirectory,
            hookScriptsDirectory: temporaryDirectory.appendingPathComponent("hooks")
        )
        try writeJSONObject(
            [
                "hooks": [
                    "UserPromptSubmit": [
                        [
                            "matcher": "",
                            "hooks": [
                                [
                                    "type": "command",
                                    "command": "/usr/bin/true",
                                ]
                            ],
                        ]
                    ],
                ],
            ],
            to: paths.claudeSettingsPath
        )
        try writeJSONObject(
            [
                "version": 1,
                "hooks": [
                    "beforeSubmitPrompt": [
                        [
                            "command": "/usr/bin/true",
                        ]
                    ],
                ],
            ],
            to: paths.cursorHooksPath
        )
        try writeJSONObject(
            [
                "hooks": [
                    "PreToolUse": [
                        [
                            "matcher": "",
                            "hooks": [
                                [
                                    "type": "command",
                                    "command": "/usr/bin/true",
                                ]
                            ],
                        ]
                    ],
                ],
            ],
            to: paths.codexHooksPath
        )

        let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")

        _ = try installer.install()
        let summary = try installer.uninstall()

        XCTAssertEqual(summary.removedTools, ["Claude Code", "Cursor", "Codex"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.hookScriptsDirectory.path))

        let claudeObject = try readJSONObject(paths.claudeSettingsPath)
        let cursorObject = try readJSONObject(paths.cursorHooksPath)
        let codexObject = try readJSONObject(paths.codexHooksPath)
        let claudeSettings = try serializedJSONObject(claudeObject)
        let cursorSettings = try serializedJSONObject(cursorObject)
        let codexSettings = try serializedJSONObject(codexObject)

        XCTAssertFalse(claudeSettings.contains("mactools-activity"))
        XCTAssertFalse(cursorSettings.contains("mactools-activity"))
        XCTAssertFalse(codexSettings.contains("mactools-activity"))
        XCTAssertTrue(containsString("/usr/bin/true", in: claudeObject))
        XCTAssertTrue(containsString("/usr/bin/true", in: cursorObject))
        XCTAssertTrue(containsString("/usr/bin/true", in: codexObject))
    }

    func testStableAndNightlyHooksCoexistRegardlessOfInstallAndUninstallOrder() throws {
        for nightlyFirst in [false, true] {
            let home = temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let stableNamespace = ActivityBarNamespace(releaseChannel: "stable")
            let nightlyNamespace = ActivityBarNamespace(releaseChannel: "nightly")
            // Include spaces and a quote, as real Application Support paths may contain both.
            let stablePaths = ActivityBarHookInstallerPaths(
                homeDirectory: home, hookScriptsDirectory: home.appendingPathComponent("Stable's hooks")
            )
            let nightlyPaths = ActivityBarHookInstallerPaths(
                homeDirectory: home, hookScriptsDirectory: home.appendingPathComponent("Nightly's hooks")
            )
            let stable = ActivityBarHookInstaller(paths: stablePaths, namespace: stableNamespace)
            let nightly = ActivityBarHookInstaller(paths: nightlyPaths, namespace: nightlyNamespace)
            let first = nightlyFirst ? nightly : stable
            let second = nightlyFirst ? stable : nightly
            _ = try first.install()
            _ = try second.install()
            let configs = [stablePaths.claudeSettingsPath, stablePaths.cursorHooksPath, stablePaths.codexHooksPath]
            let before = try configs.map { try Data(contentsOf: $0) }
            _ = try first.install()
            _ = try second.install()
            XCTAssertEqual(try configs.map { try Data(contentsOf: $0) }, before)
            for config in configs {
                let text = try serializedJSONObject(readJSONObject(config))
                XCTAssertTrue(text.contains("mactools-activity-"))
                XCTAssertTrue(text.contains("mactools-nightly-activity-"))
            }
            for tool in ["claude", "cursor", "codex"] {
                let stableName = stableNamespace.hookFileName(tool: tool)
                let nightlyName = nightlyNamespace.hookFileName(tool: tool)
                // Older Stable versions match the full filename as a substring.
                XCTAssertFalse(nightlyName.contains(stableName))
                let script = try String(
                    contentsOf: nightlyPaths.hookScriptsDirectory.appendingPathComponent(nightlyName), encoding: .utf8
                )
                XCTAssertTrue(script.contains(nightlyNamespace.socketPath))
                XCTAssertFalse(script.contains(stableNamespace.socketPath))
            }
            _ = try first.uninstall()
            let removedPrefix = nightlyFirst ? "mactools-nightly-activity-" : "mactools-activity-"
            let retainedPrefix = nightlyFirst ? "mactools-activity-" : "mactools-nightly-activity-"
            for config in configs {
                let text = try serializedJSONObject(readJSONObject(config))
                XCTAssertFalse(text.contains(removedPrefix))
                XCTAssertTrue(text.contains(retainedPrefix))
            }
            _ = try second.uninstall()
            for config in configs {
                let text = try serializedJSONObject(readJSONObject(config))
                XCTAssertFalse(text.contains("mactools-activity-"))
                XCTAssertFalse(text.contains("mactools-nightly-activity-"))
            }
        }
    }

    func testUninstallPreservesSameFilenameOwnedByAnotherDirectory() throws {
        let firstPaths = ActivityBarHookInstallerPaths(
            homeDirectory: temporaryDirectory, hookScriptsDirectory: temporaryDirectory.appendingPathComponent("first")
        )
        let secondPaths = ActivityBarHookInstallerPaths(
            homeDirectory: temporaryDirectory, hookScriptsDirectory: temporaryDirectory.appendingPathComponent("second")
        )
        let first = ActivityBarHookInstaller(paths: firstPaths)
        let second = ActivityBarHookInstaller(paths: secondPaths)
        _ = try first.install()
        let configs = [firstPaths.claudeSettingsPath, firstPaths.cursorHooksPath, firstPaths.codexHooksPath]
        let original = try configs.map { try Data(contentsOf: $0) }
        _ = try second.install()
        _ = try second.uninstall()
        XCTAssertEqual(try configs.map { try Data(contentsOf: $0) }, original)
    }

    func testInstallAndUninstallAreIdempotentAcrossAllManagedFiles() throws {
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: temporaryDirectory,
            hookScriptsDirectory: temporaryDirectory.appendingPathComponent("hooks")
        )
        let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")

        _ = try installer.install()

        let allManagedFiles = [
            paths.hookScriptsDirectory.appendingPathComponent("mactools-activity-claude-hook.sh"),
            paths.hookScriptsDirectory.appendingPathComponent("mactools-activity-cursor-hook.sh"),
            paths.hookScriptsDirectory.appendingPathComponent("mactools-activity-codex-hook.sh"),
            paths.claudeSettingsPath,
            paths.cursorHooksPath,
            paths.codexConfigPath,
            paths.codexHooksPath,
        ]
        let firstBytes = try allManagedFiles.map { try Data(contentsOf: $0) }
        let firstInodes = try allManagedFiles.map { try fileInode(at: $0) }

        _ = try installer.install()

        XCTAssertEqual(try allManagedFiles.map { try Data(contentsOf: $0) }, firstBytes)
        XCTAssertEqual(try allManagedFiles.map { try fileInode(at: $0) }, firstInodes)

        _ = try installer.uninstall()
        let configFiles = [paths.claudeSettingsPath, paths.cursorHooksPath, paths.codexHooksPath]
        let afterFirstUninstallBytes = try configFiles.map { try Data(contentsOf: $0) }
        let afterFirstUninstallInodes = try configFiles.map { try fileInode(at: $0) }

        _ = try installer.uninstall()

        XCTAssertEqual(try configFiles.map { try Data(contentsOf: $0) }, afterFirstUninstallBytes)
        XCTAssertEqual(try configFiles.map { try fileInode(at: $0) }, afterFirstUninstallInodes)
    }

    func testInstallDeduplicatesOwnedHooksAndPreservesUserConfiguration() throws {
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: temporaryDirectory,
            hookScriptsDirectory: temporaryDirectory.appendingPathComponent("hooks")
        )
        let claudeScript = paths.hookScriptsDirectory
            .appendingPathComponent("mactools-activity-claude-hook.sh").path
        let cursorScript = paths.hookScriptsDirectory
            .appendingPathComponent("mactools-activity-cursor-hook.sh").path
        let ownedClaudeCommand = "'\(claudeScript)'"
        let ownedCursorCommand = "'\(cursorScript)' beforeSubmitPrompt"

        try writeJSONObject(
            [
                "model": "claude-sonnet",
                "hooks": [
                    "PreToolUse": [
                        [
                            "matcher": "Bash",
                            "hooks": [
                                ["type": "command", "command": "/usr/bin/true"],
                                ["type": "command", "command": ownedClaudeCommand, "timeout": 5000],
                                ["type": "command", "command": ownedClaudeCommand, "timeout": 5000],
                            ],
                        ],
                        [
                            "matcher": "",
                            "hooks": [
                                ["type": "command", "command": ownedClaudeCommand, "timeout": 5000],
                            ],
                        ],
                    ],
                ],
            ],
            to: paths.claudeSettingsPath
        )
        try writeJSONObject(
            [
                "version": 2,
                "hooks": [
                    "beforeSubmitPrompt": [
                        ["command": "/usr/bin/true"],
                        ["command": ownedCursorCommand],
                        ["command": ownedCursorCommand],
                    ],
                ],
            ],
            to: paths.cursorHooksPath
        )

        let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")
        _ = try installer.install()

        let claudeRoot = try readJSONObject(paths.claudeSettingsPath)
        XCTAssertEqual(claudeRoot["model"] as? String, "claude-sonnet")
        let claudeHooks = try XCTUnwrap(claudeRoot["hooks"] as? [String: Any])
        let preToolGroups = try XCTUnwrap(claudeHooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(preToolGroups.count, 1)
        let preToolHooks = try XCTUnwrap(preToolGroups[0]["hooks"] as? [[String: Any]])
        XCTAssertEqual(preToolHooks.count, 2)
        XCTAssertEqual(preToolHooks.filter { ($0["command"] as? String) == ownedClaudeCommand }.count, 1)

        let cursorRoot = try readJSONObject(paths.cursorHooksPath)
        XCTAssertEqual(cursorRoot["version"] as? Int, 2)
        let cursorHooks = try XCTUnwrap(cursorRoot["hooks"] as? [String: Any])
        let promptEntries = try XCTUnwrap(cursorHooks["beforeSubmitPrompt"] as? [[String: Any]])
        XCTAssertEqual(promptEntries.count, 2)
        XCTAssertEqual(promptEntries.filter { ($0["command"] as? String) == ownedCursorCommand }.count, 1)

        let claudeInode = try fileInode(at: paths.claudeSettingsPath)
        let cursorInode = try fileInode(at: paths.cursorHooksPath)
        _ = try installer.install()
        XCTAssertEqual(try fileInode(at: paths.claudeSettingsPath), claudeInode)
        XCTAssertEqual(try fileInode(at: paths.cursorHooksPath), cursorInode)

        _ = try installer.uninstall()
        let cleanedClaude = try readJSONObject(paths.claudeSettingsPath)
        XCTAssertEqual(cleanedClaude["model"] as? String, "claude-sonnet")
        XCTAssertTrue(containsString("/usr/bin/true", in: cleanedClaude))
        XCTAssertFalse(try serializedJSONObject(cleanedClaude).contains("mactools-activity"))

        let cleanedCursor = try readJSONObject(paths.cursorHooksPath)
        XCTAssertEqual(cleanedCursor["version"] as? Int, 2)
        XCTAssertTrue(containsString("/usr/bin/true", in: cleanedCursor))
        XCTAssertFalse(try serializedJSONObject(cleanedCursor).contains("mactools-activity"))
    }

    func testUninstallPreservesUnrelatedEmptyHookArraysAndGroups() throws {
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: temporaryDirectory,
            hookScriptsDirectory: temporaryDirectory.appendingPathComponent("hooks")
        )
        try writeJSONObject(
            [
                "hooks": [
                    "CustomEvent": [],
                    "PreToolUse": [
                        [
                            "matcher": "Edit",
                            "hooks": [],
                        ],
                    ],
                ],
            ],
            to: paths.claudeSettingsPath
        )
        let originalData = try Data(contentsOf: paths.claudeSettingsPath)
        let originalInode = try fileInode(at: paths.claudeSettingsPath)

        let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")
        _ = try installer.uninstall()

        XCTAssertEqual(try Data(contentsOf: paths.claudeSettingsPath), originalData)
        XCTAssertEqual(try fileInode(at: paths.claudeSettingsPath), originalInode)
    }

    func testCodexConfigMergingHandlesTOMLConstructsIdempotently() throws {
        let cases: [(initial: String?, expected: String)] = [
            (
                nil,
                "[features]\ncodex_hooks = true\n"
            ),
            (
                "model = \"gpt-5\"\nfeatures.codex_hooks = true\n",
                "model = \"gpt-5\"\nfeatures.codex_hooks = true\n"
            ),
            (
                "features.codex_hooks = false\n",
                "features.codex_hooks = true\n"
            ),
            (
                "features.shell_snapshot = true\n",
                "features.shell_snapshot = true\nfeatures.codex_hooks = true\n"
            ),
            (
                "features = { shell_snapshot = true }\n",
                "features = { shell_snapshot = true, codex_hooks = true }\n"
            ),
            (
                "features = {}\n",
                "features = { codex_hooks = true }\n"
            ),
            (
                "features = { codex_hooks = false, shell_snapshot = true }\n",
                "features = { codex_hooks = true, shell_snapshot = true }\n"
            ),
            (
                "[\"features\"]\ncodex_hooks = false\n",
                "[\"features\"]\ncodex_hooks = true\n"
            ),
            (
                "[features]\n\"codex_hooks\" = false\n",
                "[features]\n\"codex_hooks\" = true\n"
            ),
            (
                "developer_instructions = \"\"\"\nExample:\n[features]\nfoo = true\n\"\"\"\n",
                "developer_instructions = \"\"\"\nExample:\n[features]\nfoo = true\n\"\"\"\n\n[features]\ncodex_hooks = true\n"
            ),
            (
                "[features]\nshell_snapshot = true\n\n[profiles.\"my[1]\"]\ncodex_hooks = false\n",
                "[features]\ncodex_hooks = true\nshell_snapshot = true\n\n[profiles.\"my[1]\"]\ncodex_hooks = false\n"
            ),
            (
                "[features]\nmatrix = [\n  [\"foo\"]\n]\ncodex_hooks = false\n",
                "[features]\nmatrix = [\n  [\"foo\"]\n]\ncodex_hooks = true\n"
            ),
            (
                "[features]\ncodex_hooks_extra = false\n",
                "[features]\ncodex_hooks = true\ncodex_hooks_extra = false\n"
            ),
            (
                "[other]\ncodex_hooks = false\n",
                "[other]\ncodex_hooks = false\n\n[features]\ncodex_hooks = true\n"
            ),
            (
                "[features]\r\nshell_snapshot = true\r\n",
                "[features]\r\ncodex_hooks = true\r\nshell_snapshot = true\r\n"
            ),
        ]

        for testCase in cases {
            let home = temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let paths = ActivityBarHookInstallerPaths(
                homeDirectory: home,
                hookScriptsDirectory: home.appendingPathComponent("hooks")
            )
            if let initial = testCase.initial {
                try FileManager.default.createDirectory(
                    at: paths.codexConfigPath.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(initial.utf8).write(to: paths.codexConfigPath)
            }

            let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")
            _ = try installer.install()

            let first = try String(contentsOf: paths.codexConfigPath, encoding: .utf8)
            XCTAssertEqual(first, testCase.expected)

            let firstInode = try fileInode(at: paths.codexConfigPath)
            _ = try installer.install()
            XCTAssertEqual(try String(contentsOf: paths.codexConfigPath, encoding: .utf8), first)
            XCTAssertEqual(try fileInode(at: paths.codexConfigPath), firstInode)
        }
    }

    func testMalformedOrConflictingCodexConfigIsPreservedWithoutPartialWrites() throws {
        let invalidPayloads: [Data] = [
            Data([0xFF, 0xFE, 0x00, 0x80]),
            Data("features = \"not-a-table\"\n".utf8),
            Data("[[features]]\ncodex_hooks = false\n".utf8),
            Data("developer_instructions = \"\"\"\nunclosed\n".utf8),
            Data("[features]\ncodex_hooks = \"yes\"\n".utf8),
        ]

        for payload in invalidPayloads {
            let home = temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let paths = ActivityBarHookInstallerPaths(
                homeDirectory: home,
                hookScriptsDirectory: home.appendingPathComponent("hooks")
            )
            try FileManager.default.createDirectory(
                at: paths.codexConfigPath.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try payload.write(to: paths.codexConfigPath)

            let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")
            XCTAssertThrowsError(try installer.install()) { error in
                XCTAssertEqual(
                    error as? ActivityBarHookInstallerError,
                    .invalidConfig(paths.codexConfigPath)
                )
            }

            XCTAssertEqual(try Data(contentsOf: paths.codexConfigPath), payload)
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.claudeSettingsPath.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cursorHooksPath.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.hookScriptsDirectory.path))
        }
    }

    func testMalformedJSONFilesArePreservedWithoutPartialInstallWrites() throws {
        let malformedPayloads = [
            "{ not valid json",
            "",
            "[1, 2, 3]",
            "{\"hooks\": \"invalid\"}",
            "{\"hooks\": {\"PreToolUse\": \"invalid\"}}",
            "{\"hooks\": {\"PreToolUse\": [123]}}",
            "{\"hooks\": {\"PreToolUse\": [{\"matcher\": \"\", \"hooks\": \"invalid\"}]}}",
            "{\"hooks\": {\"PreToolUse\": [{\"matcher\": \"\", \"hooks\": [123]}]}}",
        ]

        for payload in malformedPayloads {
            let home = temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let paths = ActivityBarHookInstallerPaths(
                homeDirectory: home,
                hookScriptsDirectory: home.appendingPathComponent("hooks")
            )
            try FileManager.default.createDirectory(
                at: paths.codexHooksPath.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let originalBytes = Data(payload.utf8)
            try originalBytes.write(to: paths.codexHooksPath)

            let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")
            XCTAssertThrowsError(try installer.install()) { error in
                XCTAssertEqual(
                    error as? ActivityBarHookInstallerError,
                    .invalidJSON(paths.codexHooksPath)
                )
            }

            XCTAssertEqual(try Data(contentsOf: paths.codexHooksPath), originalBytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.claudeSettingsPath.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cursorHooksPath.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.codexConfigPath.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.hookScriptsDirectory.path))
        }
    }

    func testMalformedJSONFilesArePreservedWithoutPartialUninstallWrites() throws {
        let malformedPayloads = [
            "{ truncated",
            "{\"hooks\": \"invalid\"}",
            "{\"hooks\": {\"PreToolUse\": \"invalid\"}}",
            "{\"hooks\": {\"PreToolUse\": [{\"matcher\": \"\", \"hooks\": \"invalid\"}]}}",
        ]

        for payload in malformedPayloads {
            let home = temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let paths = ActivityBarHookInstallerPaths(
                homeDirectory: home,
                hookScriptsDirectory: home.appendingPathComponent("hooks")
            )
            let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")
            _ = try installer.install()

            let claudeBefore = try Data(contentsOf: paths.claudeSettingsPath)
            let cursorBefore = try Data(contentsOf: paths.cursorHooksPath)
            let corruptBytes = Data(payload.utf8)
            try corruptBytes.write(to: paths.codexHooksPath)

            XCTAssertThrowsError(try installer.uninstall()) { error in
                XCTAssertEqual(
                    error as? ActivityBarHookInstallerError,
                    .invalidJSON(paths.codexHooksPath)
                )
            }

            XCTAssertEqual(try Data(contentsOf: paths.codexHooksPath), corruptBytes)
            XCTAssertEqual(try Data(contentsOf: paths.claudeSettingsPath), claudeBefore)
            XCTAssertEqual(try Data(contentsOf: paths.cursorHooksPath), cursorBefore)
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: paths.hookScriptsDirectory
                        .appendingPathComponent("mactools-activity-claude-hook.sh").path
                )
            )
        }
    }

    func testAtomicWritePreservesFilePermissionsAndRepairsScriptMode() throws {
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: temporaryDirectory,
            hookScriptsDirectory: temporaryDirectory.appendingPathComponent("hooks")
        )
        try writeJSONObject(["model": "opus"], to: paths.claudeSettingsPath)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: paths.claudeSettingsPath.path
        )

        let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")
        _ = try installer.install()

        XCTAssertEqual(try filePermissions(at: paths.claudeSettingsPath), 0o600)

        let claudeScript = paths.hookScriptsDirectory.appendingPathComponent("mactools-activity-claude-hook.sh")
        XCTAssertEqual(try filePermissions(at: claudeScript), 0o755)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: claudeScript.path)
        _ = try installer.install()
        XCTAssertEqual(try filePermissions(at: claudeScript), 0o755)

        for directory in [
            paths.hookScriptsDirectory,
            paths.claudeSettingsPath.deletingLastPathComponent(),
            paths.cursorHooksPath.deletingLastPathComponent(),
            paths.codexHooksPath.deletingLastPathComponent(),
        ] {
            let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertFalse(entries.contains { $0.contains(".mactools-tmp-") })
        }
    }

    func testReadOnlyConfigDirectoryFailsWithoutPartialInstallWrites() throws {
        let home = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: home,
            hookScriptsDirectory: home.appendingPathComponent("hooks")
        )
        let codexDir = paths.codexConfigPath.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: codexDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codexDir.path)
        }

        let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")
        XCTAssertThrowsError(try installer.install()) { error in
            guard case .atomicWriteFailed(paths.codexConfigPath, _)? = error as? ActivityBarHookInstallerError else {
                return XCTFail("Expected atomicWriteFailed for codexConfigPath, got \(error)")
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.hookScriptsDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.claudeSettingsPath.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cursorHooksPath.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.codexConfigPath.path))
        let codexEntries = try FileManager.default.contentsOfDirectory(atPath: codexDir.path)
        XCTAssertFalse(codexEntries.contains { $0.contains(".mactools-tmp-") })
    }

    func testLiveAndDanglingSymlinkSettingsFilesAreRejected() throws {
        let liveHome = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outsideFile = temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString).json")
        let sentinel = Data("{\"sentinel\":true}".utf8)
        try sentinel.write(to: outsideFile)

        let livePaths = ActivityBarHookInstallerPaths(
            homeDirectory: liveHome,
            hookScriptsDirectory: liveHome.appendingPathComponent("hooks")
        )
        try FileManager.default.createDirectory(
            at: livePaths.claudeSettingsPath.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: livePaths.claudeSettingsPath, withDestinationURL: outsideFile)

        let liveInstaller = ActivityBarHookInstaller(paths: livePaths, socketPath: "/tmp/mactools-test.sock")
        XCTAssertThrowsError(try liveInstaller.install()) { error in
            XCTAssertEqual(error as? ActivityBarHookInstallerError, .unsafePath(livePaths.claudeSettingsPath))
        }
        XCTAssertEqual(try Data(contentsOf: outsideFile), sentinel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: livePaths.hookScriptsDirectory.path))

        let danglingHome = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let danglingPaths = ActivityBarHookInstallerPaths(
            homeDirectory: danglingHome,
            hookScriptsDirectory: danglingHome.appendingPathComponent("hooks")
        )
        try FileManager.default.createDirectory(
            at: danglingPaths.claudeSettingsPath.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let missingTarget = temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).json")
        try FileManager.default.createSymbolicLink(at: danglingPaths.claudeSettingsPath, withDestinationURL: missingTarget)

        let danglingInstaller = ActivityBarHookInstaller(paths: danglingPaths, socketPath: "/tmp/mactools-test.sock")
        XCTAssertThrowsError(try danglingInstaller.install()) { error in
            XCTAssertEqual(error as? ActivityBarHookInstallerError, .unsafePath(danglingPaths.claudeSettingsPath))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingTarget.path))
    }

    func testSymlinkedConfigAndScriptDirectoriesAreRejected() throws {
        let configHome = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outsideConfigDir = temporaryDirectory.appendingPathComponent("outside-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: configHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideConfigDir, withIntermediateDirectories: true)

        let configPaths = ActivityBarHookInstallerPaths(
            homeDirectory: configHome,
            hookScriptsDirectory: configHome.appendingPathComponent("hooks")
        )
        try FileManager.default.createSymbolicLink(
            at: configPaths.claudeSettingsPath.deletingLastPathComponent(),
            withDestinationURL: outsideConfigDir
        )

        let configInstaller = ActivityBarHookInstaller(paths: configPaths, socketPath: "/tmp/mactools-test.sock")
        XCTAssertThrowsError(try configInstaller.install()) { error in
            XCTAssertEqual(error as? ActivityBarHookInstallerError, .unsafePath(configPaths.claudeSettingsPath))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outsideConfigDir.path).isEmpty)

        let hooksHome = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outsideHooksDir = temporaryDirectory.appendingPathComponent("outside-hooks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: hooksHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideHooksDir, withIntermediateDirectories: true)

        let hooksPaths = ActivityBarHookInstallerPaths(
            homeDirectory: hooksHome,
            hookScriptsDirectory: hooksHome.appendingPathComponent("hooks")
        )
        try FileManager.default.createSymbolicLink(at: hooksPaths.hookScriptsDirectory, withDestinationURL: outsideHooksDir)

        let hooksInstaller = ActivityBarHookInstaller(paths: hooksPaths, socketPath: "/tmp/mactools-test.sock")
        XCTAssertThrowsError(try hooksInstaller.install()) { error in
            XCTAssertEqual(error as? ActivityBarHookInstallerError, .unsafePath(hooksPaths.hookScriptsDirectory))
        }
        XCTAssertThrowsError(try hooksInstaller.uninstall()) { error in
            XCTAssertEqual(error as? ActivityBarHookInstallerError, .unsafePath(hooksPaths.hookScriptsDirectory))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outsideHooksDir.path).isEmpty)
    }

    func testSymlinkedHookScriptIsRejectedOnInstallAndUninstall() throws {
        let home = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outsideFile = temporaryDirectory.appendingPathComponent("outside-script-\(UUID().uuidString).sh")
        let sentinel = Data("#!/bin/sh\necho safe\n".utf8)
        try sentinel.write(to: outsideFile)

        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: home,
            hookScriptsDirectory: home.appendingPathComponent("hooks")
        )
        try FileManager.default.createDirectory(at: paths.hookScriptsDirectory, withIntermediateDirectories: true)
        let scriptURL = paths.hookScriptsDirectory.appendingPathComponent("mactools-activity-claude-hook.sh")
        try FileManager.default.createSymbolicLink(at: scriptURL, withDestinationURL: outsideFile)

        let installer = ActivityBarHookInstaller(paths: paths, socketPath: "/tmp/mactools-test.sock")
        XCTAssertThrowsError(try installer.install()) { error in
            XCTAssertEqual(error as? ActivityBarHookInstallerError, .unsafePath(scriptURL))
        }
        XCTAssertThrowsError(try installer.uninstall()) { error in
            XCTAssertEqual(error as? ActivityBarHookInstallerError, .unsafePath(scriptURL))
        }
        XCTAssertEqual(try Data(contentsOf: outsideFile), sentinel)
    }

    func testTraversalAndInvalidSocketPathsAreRejected() throws {
        let home = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let traversalDir = home.appendingPathComponent("sub/../hooks")
        let traversalPaths = ActivityBarHookInstallerPaths(homeDirectory: home, hookScriptsDirectory: traversalDir)
        let traversalInstaller = ActivityBarHookInstaller(paths: traversalPaths, socketPath: "/tmp/mactools-test.sock")
        XCTAssertThrowsError(try traversalInstaller.install()) { error in
            XCTAssertEqual(error as? ActivityBarHookInstallerError, .unsafePath(traversalDir))
        }

        for badSocket in ["", "relative.sock", "/tmp/bad\nline.sock", "/tmp/../escape.sock"] {
            let socketHome = temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let paths = ActivityBarHookInstallerPaths(
                homeDirectory: socketHome,
                hookScriptsDirectory: socketHome.appendingPathComponent("hooks")
            )
            let installer = ActivityBarHookInstaller(paths: paths, socketPath: badSocket)
            XCTAssertThrowsError(try installer.install()) { error in
                XCTAssertEqual(error as? ActivityBarHookInstallerError, .invalidSocketPath(badSocket))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: socketHome.path))
        }
    }

    func testUninstallPreservesUnrelatedFilesAndQuotesSocketPath() throws {
        let home = temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: home,
            hookScriptsDirectory: home.appendingPathComponent("hooks")
        )
        let socketPath = "/tmp/mactools $(echo safe).sock"
        let installer = ActivityBarHookInstaller(paths: paths, socketPath: socketPath)
        _ = try installer.install()

        let claudeScript = paths.hookScriptsDirectory.appendingPathComponent("mactools-activity-claude-hook.sh")
        let scriptText = try String(contentsOf: claudeScript, encoding: .utf8)
        XCTAssertTrue(scriptText.contains("SOCKET_PATH='\(socketPath)'"))

        let userFile = paths.hookScriptsDirectory.appendingPathComponent("custom-user-script.sh")
        try Data("#!/bin/sh\n".utf8).write(to: userFile)
        _ = try installer.uninstall()

        XCTAssertTrue(FileManager.default.fileExists(atPath: userFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: claudeScript.path))
    }

    private func fileInode(at url: URL) throws -> UInt64 {
        var status = stat()
        XCTAssertEqual(lstat(url.path, &status), 0)
        return status.st_ino
    }

    private func filePermissions(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? Int)
    }

    private func readJSONObject(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func serializedJSONObject(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    private func writeJSONObject(_ object: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: url, options: .atomic)
    }

    private func containsString(_ expected: String, in object: Any) -> Bool {
        if let value = object as? String {
            return value == expected
        }

        if let values = object as? [Any] {
            return values.contains { containsString(expected, in: $0) }
        }

        if let values = object as? [String: Any] {
            return values.values.contains { containsString(expected, in: $0) }
        }

        return false
    }
}
