import AppKit
import SwiftUI
import XCTest
import MacToolsPluginKit
@testable import ActivityBarPlugin

@MainActor
final class ActivityBarPluginTests: XCTestCase {
    func testPortablePresentationDoesNotImportTrackingOrHistory() throws {
        let source = ActivityBarPresentationPreferences(storage: ActivityBarMemoryStorage())
        source.statsExpanded = false
        source.chartRange = .thirtyDays
        let storage = ActivityBarMemoryStorage()
        storage.set(false, forKey: "tracking.enabled")
        storage.set(Data("private".utf8), forKey: "statistics")
        let destination = ActivityBarPresentationPreferences(storage: storage)
        XCTAssertTrue(destination.restorePortableBackup(try XCTUnwrap(source.portableBackup())))
        XCTAssertFalse(destination.statsExpanded)
        XCTAssertEqual(destination.chartRange, .thirtyDays)
        XCTAssertEqual(storage.object(forKey: "tracking.enabled") as? Bool, false)
        XCTAssertEqual(storage.data(forKey: "statistics"), Data("private".utf8))
    }


    func testSwitchStartsAndStopsRuntime() {
        let harness = makeHarness()

        harness.plugin.handleAction(.setSwitch(true))

        XCTAssertTrue(harness.controller.isTrackingEnabled)
        XCTAssertEqual(harness.inputMonitor.startCallCount, 1)
        XCTAssertEqual(harness.socketServer.startCallCount, 0)
        XCTAssertTrue(harness.plugin.rowState.isOn)

        harness.plugin.handleAction(.setSwitch(false))

        XCTAssertFalse(harness.controller.isTrackingEnabled)
        XCTAssertEqual(harness.inputMonitor.stopCallCount, 1)
        XCTAssertEqual(harness.socketServer.stopCallCount, 0)
    }

    func testCanonicalTrackingActionUsesThePanelMutationPath() async throws {
        let harness = makeHarness()
        let reference = try XCTUnwrap(harness.plugin.actionCatalogEntries.first?.reference)

        let handle = try harness.plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )

        XCTAssertFalse(harness.controller.isTrackingEnabled)
        XCTAssertEqual(harness.inputMonitor.startCallCount, 0)

        let result = await handle.result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertTrue(harness.controller.isTrackingEnabled)
        XCTAssertEqual(harness.inputMonitor.startCallCount, 1)
    }

    func testCanonicalTrackingActionFailsClosedWhenPersistenceIsRejected() async throws {
        let harness = makeHarness()
        let reference = try XCTUnwrap(harness.plugin.actionCatalogEntries.first?.reference)
        harness.storage.enqueueWriteBehaviors(
            [.ignore],
            forKey: "activity-bar.tracking.enabled"
        )

        let result = try await harness.plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        guard case .failed = result else {
            return XCTFail("Expected rejected persistence to fail the action")
        }
        XCTAssertFalse(harness.controller.isTrackingEnabled)
        XCTAssertEqual(harness.inputMonitor.startCallCount, 0)
        XCTAssertNil(harness.storage.object(forKey: "activity-bar.tracking.enabled"))
    }

    func testCanonicalResetActionRequiresConfirmationAndClearsToday() async throws {
        let harness = makeHarness()
        harness.controller.setTrackingEnabled(true)
        harness.inputMonitor.emit(.keystroke(app: "Terminal"))
        let entry = try XCTUnwrap(
            harness.plugin.actionCatalogEntries.first { $0.reference.key.actionID == "reset-today" }
        )
        let definition = try XCTUnwrap(
            harness.plugin.actionDefinitions.first { $0.key.actionID == "reset-today" }
        )

        XCTAssertEqual(definition.risk, .confirmationRequired)
        XCTAssertEqual(definition.externalInvocationPolicy, .unavailable)
        let result = try await harness.plugin.beginAction(
            ActionInvocation(reference: entry.reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        XCTAssertEqual(harness.controller.todayInputStats.totalInputs, 0)
    }

    func testCanonicalResetRollsBackInputStatsWhenCodingPersistenceFails() async throws {
        let harness = makeHarness()
        harness.inputMonitor.emit(.keystroke(app: "Terminal"))
        harness.controller.inputStats.flushPendingChanges()
        harness.controller.codingStats.handleEvent(
            ActivityBarHookEvent(
                sessionID: "session-1",
                cwd: "/tmp/MacTools",
                event: .userPromptSubmit,
                status: .processing,
                userPrompt: "keep this",
                tool: nil,
                interactive: true
            )
        )
        harness.storage.enqueueWriteBehaviors(
            [.ignore],
            forKey: "activity-bar.coding.days.v1"
        )
        let entry = try XCTUnwrap(
            harness.plugin.actionCatalogEntries.first { $0.reference.key.actionID == "reset-today" }
        )

        let result = try await harness.plugin.beginAction(
            ActionInvocation(reference: entry.reference, source: .test, mode: .background)
        ).result()

        guard case .failed = result else {
            return XCTFail("Expected the cross-store reset to fail")
        }
        XCTAssertEqual(harness.controller.todayInputStats.keystrokes, 1)
        XCTAssertEqual(harness.controller.todayCodingStats.wordCount, 2)

        let inputReloaded = ActivityBarStatsStore(storage: harness.storage)
        let codingReloaded = ActivityBarCodingSessionStore(storage: harness.storage)
        XCTAssertEqual(inputReloaded.today.keystrokes, 1)
        XCTAssertEqual(codingReloaded.today.wordCount, 2)
    }

    func testActivateStartsInstalledHookSocketWithoutInputTracking() {
        let storage = ActivityBarMemoryStorage()
        storage.set("2026-05-18 09:00", forKey: "activity-bar.hooks.installed-at")
        let harness = makeHarness(storage: storage)

        harness.plugin.activate(context: harness.context)

        XCTAssertFalse(harness.controller.isTrackingEnabled)
        XCTAssertEqual(harness.inputMonitor.startCallCount, 0)
        XCTAssertEqual(harness.socketServer.startCallCount, 1)
        XCTAssertTrue(harness.socketServer.isRunning)
        XCTAssertTrue(harness.plugin.widgetState.isActive)
        XCTAssertEqual(harness.plugin.widgetState.subtitle, "AI 监听中")
    }

    func testUninstallHooksStopsSocketAndClearsInstalledState() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ActivityBarPluginTests-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let paths = ActivityBarHookInstallerPaths(
            homeDirectory: root,
            hookScriptsDirectory: root.appendingPathComponent("hooks")
        )
        let harness = makeHarness(hookInstallerPaths: paths)

        harness.controller.installHooks()
        harness.controller.uninstallHooks()

        XCTAssertNil(harness.storage.string(forKey: "activity-bar.hooks.installed-at"))
        XCTAssertEqual(harness.controller.hookInstallState, .notInstalled)
        XCTAssertEqual(harness.socketServer.stopCallCount, 1)
        XCTAssertFalse(harness.socketServer.isRunning)
        XCTAssertFalse(harness.plugin.widgetState.isActive)
    }

    func testDeactivateForUpdatingStopsHookSocket() {
        let storage = ActivityBarMemoryStorage()
        storage.set("2026-05-18 09:00", forKey: "activity-bar.hooks.installed-at")
        let harness = makeHarness(storage: storage)

        harness.plugin.activate(context: harness.context)
        harness.plugin.deactivate(reason: .updating)

        XCTAssertEqual(harness.socketServer.startCallCount, 1)
        XCTAssertEqual(harness.socketServer.stopCallCount, 1)
        XCTAssertFalse(harness.socketServer.isRunning)
    }

    func testHostShutdownFlushesPendingInputStats() {
        let harness = makeHarness()

        harness.inputMonitor.emit(.keystroke(app: "Terminal"))
        harness.plugin.deactivate(reason: .hostShutdown)

        let reloaded = ActivityBarStatsStore(storage: harness.storage)

        XCTAssertEqual(reloaded.today.totalInputs, 1)
    }

    func testHostShutdownFlushesActiveCodingDuration() {
        let storage = ActivityBarMemoryStorage()
        var now = activityBarTestDate(hour: 10)
        let codingStats = ActivityBarCodingSessionStore(
            storage: storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )
        let harness = makeHarness(storage: storage, codingStats: codingStats)

        harness.controller.codingStats.handleEvent(
            ActivityBarHookEvent(
                sessionID: "session-1",
                cwd: "/tmp/MacTools",
                event: .sessionStart,
                status: .processing,
                userPrompt: nil,
                tool: nil,
                interactive: true
            )
        )

        now = now.addingTimeInterval(10)
        harness.plugin.deactivate(reason: .hostShutdown)

        let reloaded = ActivityBarCodingSessionStore(
            storage: harness.storage,
            calendar: activityBarTestCalendar(),
            dateProvider: { now }
        )

        XCTAssertEqual(reloaded.today.durationSeconds, 10, accuracy: 0.1)
    }

    func testFormattingCacheRespectsLocaleCalendarAndTimeZone() throws {
        let date = activityBarTestDate(year: 2026, month: 5, day: 18, hour: 23, minute: 30)
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let enUS = Locale(identifier: "en_US")
        let arSA = Locale(identifier: "ar_SA")
        let zhHans = Locale(identifier: "zh_Hans")

        func referenceMonthDay(_ d: Date, locale: Locale, timeZone: TimeZone) -> String {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = locale.calendar
            formatter.timeZone = timeZone
            formatter.setLocalizedDateFormatFromTemplate("MMM d")
            return formatter.string(from: d)
        }

        func referenceTimestamp(_ d: Date, locale: Locale, calendar: Calendar, timeZone: TimeZone) -> String {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = timeZone
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return formatter.string(from: d)
        }

        XCTAssertEqual(
            ActivityBarFormatting.monthDay(date, locale: enUS, timeZone: losAngeles),
            referenceMonthDay(date, locale: enUS, timeZone: losAngeles)
        )
        XCTAssertEqual(
            ActivityBarFormatting.monthDay(date, locale: enUS, timeZone: tokyo),
            referenceMonthDay(date, locale: enUS, timeZone: tokyo)
        )
        XCTAssertNotEqual(
            ActivityBarFormatting.monthDay(date, locale: enUS, timeZone: losAngeles),
            ActivityBarFormatting.monthDay(date, locale: enUS, timeZone: tokyo)
        )
        XCTAssertEqual(
            ActivityBarFormatting.monthDay(date, locale: arSA, timeZone: utc),
            referenceMonthDay(date, locale: arSA, timeZone: utc)
        )
        XCTAssertEqual(
            ActivityBarFormatting.monthDay(date, locale: zhHans, timeZone: tokyo),
            referenceMonthDay(date, locale: zhHans, timeZone: tokyo)
        )

        let gregorian = Calendar(identifier: .gregorian)
        let buddhist = Calendar(identifier: .buddhist)
        XCTAssertEqual(
            ActivityBarController.installTimestamp(date, locale: enUS, calendar: gregorian, timeZone: utc),
            referenceTimestamp(date, locale: enUS, calendar: gregorian, timeZone: utc)
        )
        XCTAssertEqual(
            ActivityBarController.installTimestamp(date, locale: enUS, calendar: buddhist, timeZone: utc),
            referenceTimestamp(date, locale: enUS, calendar: buddhist, timeZone: utc)
        )
        XCTAssertEqual(
            ActivityBarController.installTimestamp(date, locale: enUS, calendar: gregorian, timeZone: tokyo),
            referenceTimestamp(date, locale: enUS, calendar: gregorian, timeZone: tokyo)
        )
        XCTAssertNotEqual(
            ActivityBarController.installTimestamp(date, locale: enUS, calendar: gregorian, timeZone: utc),
            ActivityBarController.installTimestamp(date, locale: enUS, calendar: buddhist, timeZone: utc)
        )

        XCTAssertEqual(ActivityBarFormatting.decimal(12_345, locale: enUS), "12,345")
        XCTAssertEqual(ActivityBarFormatting.decimal(12_345, locale: Locale(identifier: "de_DE")), "12.345")

        let currentDecimalReference = NumberFormatter()
        currentDecimalReference.numberStyle = .decimal
        currentDecimalReference.locale = .current
        XCTAssertEqual(
            ActivityBarFormatting.decimal(1_234_567, locale: .current),
            currentDecimalReference.string(from: NSNumber(value: 1_234_567))
        )
    }

    func testAutoupdatingTimeZoneDoesNotPoisonExplicitTimeZoneCacheEntry() throws {
        let previousTZ = getenv("TZ").map { String(cString: $0) }
        defer {
            if let previousTZ {
                setenv("TZ", previousTZ, 1)
            } else {
                unsetenv("TZ")
            }
            NSTimeZone.resetSystemTimeZone()
        }

        let date = activityBarTestDate(year: 2026, month: 5, day: 18, hour: 23, minute: 30)
        let enUS = Locale(identifier: "en_US")
        let gregorian = Calendar(identifier: .gregorian)
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))

        setenv("TZ", "America/New_York", 1)
        NSTimeZone.resetSystemTimeZone()
        _ = ActivityBarFormatting.monthDay(date, locale: enUS, timeZone: .autoupdatingCurrent)
        _ = ActivityBarController.installTimestamp(
            date,
            locale: enUS,
            calendar: gregorian,
            timeZone: .autoupdatingCurrent
        )

        setenv("TZ", "Asia/Tokyo", 1)
        NSTimeZone.resetSystemTimeZone()
        XCTAssertEqual(
            ActivityBarFormatting.monthDay(date, locale: enUS, timeZone: newYork),
            "May 18"
        )
        XCTAssertEqual(
            ActivityBarController.installTimestamp(
                date,
                locale: enUS,
                calendar: gregorian,
                timeZone: newYork
            ),
            "2026-05-18 19:30"
        )
        XCTAssertEqual(
            ActivityBarFormatting.monthDay(date, locale: enUS, timeZone: .autoupdatingCurrent),
            "May 19"
        )
        XCTAssertEqual(
            ActivityBarController.installTimestamp(
                date,
                locale: enUS,
                calendar: gregorian,
                timeZone: .autoupdatingCurrent
            ),
            "2026-05-19 08:30"
        )
    }

    func testFormattingCacheIsThreadSafeUnderConcurrentAccess() async throws {
        let date = activityBarTestDate(year: 2026, month: 5, day: 18, hour: 14, minute: 45)
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let enUS = Locale(identifier: "en_US")
        let zhHans = Locale(identifier: "zh_Hans")
        let gregorian = Calendar(identifier: .gregorian)
        let buddhist = Calendar(identifier: .buddhist)

        let expectedMonthDayEN = ActivityBarFormatting.monthDay(date, locale: enUS, timeZone: utc)
        let expectedMonthDayZH = ActivityBarFormatting.monthDay(date, locale: zhHans, timeZone: tokyo)
        let expectedTimestampGreg = ActivityBarController.installTimestamp(
            date,
            locale: enUS,
            calendar: gregorian,
            timeZone: utc
        )
        let expectedTimestampBuddhist = ActivityBarController.installTimestamp(
            date,
            locale: enUS,
            calendar: buddhist,
            timeZone: tokyo
        )

        let mismatches = await withTaskGroup(of: Int.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var localMismatches = 0
                    for iteration in 0..<200 {
                        if (worker + iteration).isMultiple(of: 2) {
                            if ActivityBarFormatting.monthDay(date, locale: enUS, timeZone: utc) != expectedMonthDayEN {
                                localMismatches += 1
                            }
                            if ActivityBarController.installTimestamp(
                                date,
                                locale: enUS,
                                calendar: gregorian,
                                timeZone: utc
                            ) != expectedTimestampGreg {
                                localMismatches += 1
                            }
                        } else {
                            if ActivityBarFormatting.monthDay(date, locale: zhHans, timeZone: tokyo) != expectedMonthDayZH {
                                localMismatches += 1
                            }
                            if ActivityBarController.installTimestamp(
                                date,
                                locale: enUS,
                                calendar: buddhist,
                                timeZone: tokyo
                            ) != expectedTimestampBuddhist {
                                localMismatches += 1
                            }
                        }
                        if ActivityBarFormatting.decimal(98_765, locale: enUS) != "98,765" {
                            localMismatches += 1
                        }
                    }
                    return localMismatches
                }
            }

            var total = 0
            for await count in group {
                total += count
            }
            return total
        }

        XCTAssertEqual(mismatches, 0)
    }

    private func makeHarness(
        storage providedStorage: ActivityBarMemoryStorage? = nil,
        codingStats: ActivityBarCodingSessionStore? = nil,
        hookInstallerPaths: ActivityBarHookInstallerPaths? = nil,
        inputEventNotificationDelay: Duration = .milliseconds(750)
    ) -> Harness {
        let storage = providedStorage ?? ActivityBarMemoryStorage()
        let inputMonitor = ActivityBarFakeInputMonitor()
        let socketServer = ActivityBarFakeSocketServer()
        let context = PluginRuntimeContext(
            pluginID: ActivityBarConstants.pluginID,
            storage: storage,
            supportDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("ActivityBarPluginTests-\(UUID().uuidString)")
        )
        let controller = ActivityBarController(
            context: context,
            inputMonitor: inputMonitor,
            socketServer: socketServer,
            codingStats: codingStats,
            hookInstallerPaths: hookInstallerPaths,
            inputEventNotificationDelay: inputEventNotificationDelay
        )
        let plugin = ActivityBarPlugin(context: context, controller: controller)

        return Harness(
            plugin: plugin,
            controller: controller,
            context: context,
            storage: storage,
            inputMonitor: inputMonitor,
            socketServer: socketServer
        )
    }

    private struct Harness {
        let plugin: ActivityBarPlugin
        let controller: ActivityBarController
        let context: PluginRuntimeContext
        let storage: ActivityBarMemoryStorage
        let inputMonitor: ActivityBarFakeInputMonitor
        let socketServer: ActivityBarFakeSocketServer
    }
}
