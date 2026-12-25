import XCTest
import MacToolsPluginKit
@testable import EjectDiskPlugin

@MainActor
final class EjectDiskPluginTests: XCTestCase {
    func testWidgetDiscoversVolumesAndSharesVisibilityWithRow() async throws {
        let probe = VolumeDiscoveryProbe(volumes: [makeVolume("Disk4")])
        let plugin = EjectDiskPlugin(discoverVolumes: { try await probe.discover() })
        let items = plugin.panelItems
        let rowVisibility = try XCTUnwrap(items.first { $0.id == "control" }?.visibilityHandler)
        let widgetVisibility = try XCTUnwrap(items.first { $0.id == "quick-control" }?.visibilityHandler)
        widgetVisibility(true)
        rowVisibility(true)
        rowVisibility(false)
        await waitUntil { plugin.rowState.isEnabled }
        let requestCount = await probe.requestCountValue()
        XCTAssertEqual(requestCount, 1, "Both renderers share one discovery and hiding the row keeps the widget active")
        widgetVisibility(false)
        widgetVisibility(true)
        await waitUntil { plugin.rowState.isEnabled }
        let reopenedCount = await probe.requestCountValue()
        XCTAssertEqual(reopenedCount, 2)
        widgetVisibility(false)
    }

    func testRefreshDoesNotDiscoverVolumesWhilePanelIsHidden() async {
        let probe = VolumeDiscoveryProbe(volumes: [makeVolume("Disk4")])
        let plugin = EjectDiskPlugin(discoverVolumes: { try await probe.discover() })

        plugin.refresh()
        plugin.panelItemDidBecomeVisible("widget")
        await Task.yield()

        let requestCount = await probe.requestCountValue()
        XCTAssertEqual(requestCount, 0)
        XCTAssertFalse(plugin.rowState.isEnabled)
    }

    func testOpeningPrimaryPanelDiscoversMountedEjectableVolumes() async {
        let probe = VolumeDiscoveryProbe(volumes: [
            makeVolume("Disk4"),
            makeVolume("Disk5")
        ])
        let plugin = EjectDiskPlugin(discoverVolumes: { try await probe.discover() })

        plugin.panelItemDidBecomeVisible("control")

        XCTAssertEqual(plugin.rowState.subtitle, "正在检测...")
        await waitUntil { plugin.rowState.subtitle == "2 个可推出的磁盘" }
        let requestCount = await probe.requestCountValue()
        XCTAssertEqual(requestCount, 1)
        XCTAssertTrue(plugin.rowState.isEnabled)
    }

    func testDiscoveryFailureIsReportedInsteadOfSilentlyLookingEmpty() async {
        let plugin = EjectDiskPlugin(discoverVolumes: { throw VolumeDiscoveryProbeError.failed })

        plugin.panelItemDidBecomeVisible("control")

        await waitUntil { plugin.rowState.errorMessage != nil }
        XCTAssertEqual(plugin.rowState.subtitle, "无可推出的磁盘")
        XCTAssertFalse(plugin.rowState.isEnabled)
    }

    func testSuccessfulEjectRemovesVolumesFromSnapshot() async {
        let volumes = [
            makeVolume("Disk4"),
            makeVolume("Disk5")
        ]
        let discoveryProbe = VolumeDiscoveryProbe(volumes: volumes)
        let ejectProbe = VolumeEjectProbe()
        let plugin = EjectDiskPlugin(
            discoverVolumes: { try await discoveryProbe.discover() },
            ejectVolume: { try await ejectProbe.eject($0) }
        )
        plugin.panelItemDidBecomeVisible("control")
        await waitUntil { plugin.rowState.isEnabled }

        plugin.handleAction(.invokeAction(controlID: "execute"))

        await waitUntil { !plugin.rowState.isEnabled && plugin.rowState.subtitle == "无可推出的磁盘" }
        let ejectedIdentifiers = await ejectProbe.ejectedIdentifiers()
        XCTAssertEqual(ejectedIdentifiers, ["/Volumes/Disk4", "/Volumes/Disk5"])
        XCTAssertNil(plugin.rowState.errorMessage)
    }

    func testPartialEjectFailureKeepsOnlyFailedVolume() async {
        let volumes = [
            makeVolume("Disk4"),
            makeVolume("Disk5")
        ]
        let discoveryProbe = VolumeDiscoveryProbe(volumes: volumes)
        let ejectProbe = VolumeEjectProbe(failingIdentifiers: ["/Volumes/Disk5"])
        let plugin = EjectDiskPlugin(
            discoverVolumes: { try await discoveryProbe.discover() },
            ejectVolume: { try await ejectProbe.eject($0) }
        )
        plugin.panelItemDidBecomeVisible("control")
        await waitUntil { plugin.rowState.isEnabled }

        plugin.handleAction(.invokeAction(controlID: "execute"))

        await waitUntil { plugin.rowState.subtitle == "1 个可推出的磁盘" }
        XCTAssertTrue(plugin.rowState.isEnabled)
        XCTAssertNotNil(plugin.rowState.errorMessage)
        let ejectedIdentifiers = await ejectProbe.ejectedIdentifiers()
        XCTAssertEqual(ejectedIdentifiers, ["/Volumes/Disk4", "/Volumes/Disk5"])
    }

    func testCanonicalActionDiscoversAndEjectsWithoutOpeningThePanel() async throws {
        let volumes = [makeVolume("Disk4"), makeVolume("Disk5")]
        let discoveryProbe = VolumeDiscoveryProbe(volumes: volumes)
        let ejectProbe = VolumeEjectProbe()
        let plugin = EjectDiskPlugin(
            discoverVolumes: { try await discoveryProbe.discover() },
            ejectVolume: { try await ejectProbe.eject($0) }
        )
        let definition = try XCTUnwrap(plugin.actionDefinitions.first)
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        XCTAssertEqual(definition.risk, .confirmationRequired)
        XCTAssertEqual(definition.externalInvocationPolicy, .confirmAlways)
        XCTAssertFalse(definition.capabilities.contains(.cancellable))
        XCTAssertEqual(definition.executionTimeoutSeconds, 120)

        let result = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()

        XCTAssertEqual(result, .succeeded())
        let ejectedIdentifiers = await ejectProbe.ejectedIdentifiers()
        XCTAssertEqual(ejectedIdentifiers, ["/Volumes/Disk4", "/Volumes/Disk5"])
    }

    func testCanonicalActionRejectsInvalidReferenceParametersAndSchemaVersion() async throws {
        let discoveryProbe = VolumeDiscoveryProbe(volumes: [makeVolume("Disk4")])
        let ejectProbe = VolumeEjectProbe()
        let plugin = EjectDiskPlugin(
            discoverVolumes: { try await discoveryProbe.discover() },
            ejectVolume: { try await ejectProbe.eject($0) }
        )
        let validKey = ActionKey(providerID: plugin.metadata.id, actionID: "eject-all")
        let unexpectedParameters = try ActionParameterSet(["target": .string("disk4")])
        let invalidReferences: [(ActionReference, String)] = [
            (
                ActionReference(key: ActionKey(providerID: "other-plugin", actionID: "eject-all")),
                PluginKitLocalization.actionUnavailable
            ),
            (
                ActionReference(key: ActionKey(providerID: plugin.metadata.id, actionID: "unknown")),
                PluginKitLocalization.actionUnavailable
            ),
            (
                ActionReference(key: validKey, schemaVersion: 2),
                PluginKitLocalization.actionInvalidParameters
            ),
            (
                ActionReference(key: validKey, schemaVersion: 0),
                PluginKitLocalization.actionInvalidParameters
            ),
            (
                ActionReference(key: validKey, schemaVersion: 1, parameters: unexpectedParameters),
                PluginKitLocalization.actionInvalidParameters
            ),
        ]

        for (reference, expectedAvailabilityReason) in invalidReferences {
            XCTAssertEqual(
                plugin.actionAvailability(for: reference),
                .unavailable(expectedAvailabilityReason)
            )
            let result = try await plugin.beginAction(
                ActionInvocation(reference: reference, source: .test, mode: .background)
            ).result()
            XCTAssertEqual(result, .failed(message: PluginKitLocalization.actionInvalidParameters))
        }

        let discoveryCount = await discoveryProbe.requestCountValue()
        let ejectedIdentifiers = await ejectProbe.ejectedIdentifiers()
        XCTAssertEqual(discoveryCount, 0)
        XCTAssertTrue(ejectedIdentifiers.isEmpty)
    }

    func testCanonicalActionBlocksConcurrentRunsAndPanelHideCannotBreakExclusion() async throws {
        let discoveryGate = AsyncGate()
        let ejectGate = AsyncGate()
        let discoveryProbe = VolumeDiscoveryProbe(volumes: [makeVolume("Disk4")])
        let ejectProbe = VolumeEjectProbe()
        let plugin = EjectDiskPlugin(
            discoverVolumes: {
                let volumes = try await discoveryProbe.discover()
                await discoveryGate.wait()
                return volumes
            },
            ejectVolume: { volume in
                try await ejectProbe.eject(volume)
                await ejectGate.wait()
            }
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)
        let invocation = ActionInvocation(reference: reference, source: .test, mode: .background)

        let firstHandle = try plugin.beginAction(invocation)
        let preIssuedSecondHandle = try plugin.beginAction(invocation)
        let firstTask = Task { @MainActor in
            await firstHandle.result()
        }

        await waitUntil { !plugin.actionAvailability(for: reference).isAvailable }
        XCTAssertEqual(plugin.actionAvailability(for: reference), .unavailable("正在检测..."))

        plugin.panelItemDidBecomeVisible("control")
        plugin.panelItemDidBecomeHidden("control")
        plugin.deactivate(reason: .hostShutdown)
        XCTAssertFalse(plugin.actionAvailability(for: reference).isAvailable)

        let rejectedDuringDiscovery = try await plugin.beginAction(invocation).result()
        XCTAssertEqual(rejectedDuringDiscovery, .failed(message: "正在检测..."))

        await discoveryGate.open()
        await waitUntil { plugin.rowState.subtitle == "推出中..." }
        XCTAssertEqual(plugin.actionAvailability(for: reference), .unavailable("推出中..."))

        let rejectedPreIssued = await preIssuedSecondHandle.result()
        XCTAssertEqual(rejectedPreIssued, .failed(message: "推出中..."))

        let rejectedDuringEject = try await plugin.beginAction(invocation).result()
        XCTAssertEqual(rejectedDuringEject, .failed(message: "推出中..."))

        await ejectGate.open()
        let firstResult = await firstTask.value
        XCTAssertEqual(firstResult, .succeeded())
        XCTAssertEqual(plugin.actionAvailability(for: reference), .available)

        let discoveryCount = await discoveryProbe.requestCountValue()
        let ejectedIdentifiers = await ejectProbe.ejectedIdentifiers()
        XCTAssertEqual(discoveryCount, 1)
        XCTAssertEqual(ejectedIdentifiers, ["/Volumes/Disk4"])
    }

    func testUIEjectBlocksConcurrentCanonicalAndDuplicateUIEjects() async throws {
        let ejectGate = AsyncGate()
        let discoveryProbe = VolumeDiscoveryProbe(volumes: [makeVolume("Disk4")])
        let ejectProbe = VolumeEjectProbe()
        let plugin = EjectDiskPlugin(
            discoverVolumes: { try await discoveryProbe.discover() },
            ejectVolume: { volume in
                try await ejectProbe.eject(volume)
                await ejectGate.wait()
            }
        )
        let reference = try XCTUnwrap(plugin.actionCatalogEntries.first?.reference)

        plugin.panelItemDidBecomeVisible("control")
        await waitUntil { plugin.rowState.isEnabled }

        plugin.handleAction(.invokeAction(controlID: "execute"))
        await waitUntil { plugin.rowState.subtitle == "推出中..." }

        plugin.panelItemDidBecomeHidden("control")
        plugin.panelItemDidBecomeVisible("control")
        plugin.handleAction(.invokeAction(controlID: "execute"))

        let canonicalResult = try await plugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        XCTAssertEqual(canonicalResult, .failed(message: "推出中..."))

        await ejectGate.open()
        await waitUntil { plugin.rowState.subtitle == "无可推出的磁盘" }
        XCTAssertEqual(plugin.actionAvailability(for: reference), .available)

        let discoveryCount = await discoveryProbe.requestCountValue()
        let ejectedIdentifiers = await ejectProbe.ejectedIdentifiers()
        XCTAssertEqual(discoveryCount, 1)
        XCTAssertEqual(ejectedIdentifiers, ["/Volumes/Disk4"])
    }

    func testCanonicalActionReportsDiscoveryAndEjectFailuresAndHandlesCancellation() async throws {
        let failingDiscoveryPlugin = EjectDiskPlugin(
            discoverVolumes: { throw VolumeDiscoveryProbeError.failed },
            ejectVolume: { _ in }
        )
        let reference = try XCTUnwrap(failingDiscoveryPlugin.actionCatalogEntries.first?.reference)
        let discoveryFailure = try await failingDiscoveryPlugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        guard case let .failed(discoveryMessage) = discoveryFailure else {
            return XCTFail("Expected discovery failure, got \(discoveryFailure)")
        }
        XCTAssertFalse(discoveryMessage.isEmpty)

        let ejectProbe = VolumeEjectProbe(failingIdentifiers: ["/Volumes/Disk5"])
        let partialVolumes = [makeVolume("Disk4"), makeVolume("Disk5")]
        let partialFailurePlugin = EjectDiskPlugin(
            discoverVolumes: { partialVolumes },
            ejectVolume: { try await ejectProbe.eject($0) }
        )
        let partialFailure = try await partialFailurePlugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        ).result()
        guard case let .failed(ejectMessage) = partialFailure else {
            return XCTFail("Expected eject failure, got \(partialFailure)")
        }
        XCTAssertTrue(ejectMessage.contains("Disk5"))
        XCTAssertEqual(partialFailurePlugin.actionAvailability(for: reference), .available)

        let cancelGate = AsyncGate()
        let cancelledVolume = makeVolume("Disk4")
        let cancellablePlugin = EjectDiskPlugin(
            discoverVolumes: {
                await cancelGate.wait()
                try Task.checkCancellation()
                return [cancelledVolume]
            },
            ejectVolume: { _ in }
        )
        let handle = try cancellablePlugin.beginAction(
            ActionInvocation(reference: reference, source: .test, mode: .background)
        )
        let cancelTask = Task { @MainActor in
            await handle.result()
        }
        await waitUntil { !cancellablePlugin.actionAvailability(for: reference).isAvailable }
        handle.cancel()
        await cancelGate.open()
        let cancelledResult = await cancelTask.value
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertEqual(cancellablePlugin.actionAvailability(for: reference), .available)
        XCTAssertNil(cancellablePlugin.rowState.errorMessage)
    }

    func testEjectServiceRejectsVolumeWithoutMountPoints() async {
        let missingMountVolume = EjectableVolume(
            mountURLs: [],
            name: "Broken",
            deviceIdentifier: "disk9",
            isLocal: true
        )
        do {
            try await EjectDiskService.eject(
                missingMountVolume,
                mountedVolumePaths: { [] },
                unmountAndEject: { _ in },
                unmountVolume: { _ in },
                runDiskutil: { _ in DiskutilResult(terminationStatus: 0) }
            )
            XCTFail("Expected missing mount point error")
        } catch {
            XCTAssertEqual(error as? EjectDiskServiceError, .missingMountPoint)
        }
    }

    func testEjectServiceDoesNotSwallowPrimaryErrorWhenMountEnumerationIsUnavailable() async {
        let disk4 = makeVolume("Disk4")
        do {
            try await EjectDiskService.eject(
                disk4,
                mountedVolumePaths: { nil },
                unmountAndEject: { _ in throw DescribedTestError("Volume is busy") },
                unmountVolume: { _ in },
                runDiskutil: { _ in
                    DiskutilResult(
                        terminationStatus: 1,
                        terminationReason: .exit,
                        standardOutput: Data(),
                        standardError: Data("Volume Disk4 failed to eject\n".utf8)
                    )
                }
            )
            XCTFail("Expected eject failure when mount enumeration is unavailable")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Volume Disk4 failed to eject")
        }
    }

    func testEjectServiceEjectsRemainingPartitionsWhenFirstPartitionDisappears() async {
        let url1 = URL(fileURLWithPath: "/Volumes/Part1", isDirectory: true)
        let url2 = URL(fileURLWithPath: "/Volumes/Part2", isDirectory: true)
        let multiPartition = EjectableVolume(
            mountURLs: [url1, url2],
            name: "ExternalSSD",
            deviceIdentifier: "disk8",
            isLocal: true
        )
        let mountedState = MountedPathsBox(["/Volumes/Part1", "/Volumes/Part2"])
        let attemptedURLs = AttemptedURLsProbe()
        do {
            try await EjectDiskService.eject(
                multiPartition,
                mountedVolumePaths: { mountedState.snapshot() },
                unmountAndEject: { url in
                    await attemptedURLs.record(url.path)
                    if url.path == "/Volumes/Part1" {
                        mountedState.remove("/Volumes/Part1")
                    }
                    throw DescribedTestError("Primary failed for \(url.lastPathComponent)")
                },
                unmountVolume: { _ in },
                runDiskutil: { _ in
                    DiskutilResult(
                        terminationStatus: 15,
                        terminationReason: .uncaughtSignal,
                        standardOutput: Data(),
                        standardError: Data()
                    )
                }
            )
            XCTFail("Expected eject failure for still-mounted second partition")
        } catch {
            let recordedPaths = await attemptedURLs.values()
            XCTAssertEqual(recordedPaths, ["/Volumes/Part1", "/Volumes/Part2"])
            XCTAssertEqual(
                error.localizedDescription,
                "Primary failed for Part2 (diskutil terminated by signal 15)"
            )
        }
    }

    func testEjectServiceRunProcessReportsExitOutputStatusAndSignals() async throws {
        let stderrResult = try await EjectDiskService.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo 'out'; echo 'disk busy' >&2; exit 1"]
        )
        XCTAssertFalse(stderrResult.succeeded)
        XCTAssertEqual(stderrResult.terminationReason, .exit)
        XCTAssertEqual(stderrResult.terminationStatus, 1)
        XCTAssertEqual(stderrResult.failureDescription(primaryError: "Primary"), "disk busy")

        let stdoutFallbackResult = try await EjectDiskService.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo 'stdout failure'; exit 2"]
        )
        XCTAssertFalse(stdoutFallbackResult.succeeded)
        XCTAssertEqual(stdoutFallbackResult.failureDescription(primaryError: "Primary"), "stdout failure")

        let silentExitResult = try await EjectDiskService.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exit 3"]
        )
        XCTAssertFalse(silentExitResult.succeeded)
        XCTAssertEqual(
            silentExitResult.failureDescription(primaryError: "Resource busy"),
            "Resource busy (diskutil exited with status 3)"
        )

        let signalResult = try await EjectDiskService.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "kill -TERM $$"]
        )
        XCTAssertFalse(signalResult.succeeded)
        XCTAssertEqual(signalResult.terminationReason, .uncaughtSignal)
        XCTAssertTrue(signalResult.failureDescription(primaryError: "").contains("signal"))
    }

    func testEjectServiceRunProcessDrainsLargeStdoutAndStderrWithoutDeadlock() async throws {
        let pipeBufferExceedingBytes = 131_072
        let largeOutputResult = try await EjectDiskService.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: [
                "-c",
                "head -c \(pipeBufferExceedingBytes) /dev/zero | tr '\\0' 'e' >&2; head -c \(pipeBufferExceedingBytes) /dev/zero | tr '\\0' 'o'"
            ]
        )
        XCTAssertTrue(largeOutputResult.succeeded)
        XCTAssertEqual(largeOutputResult.standardOutput.count, pipeBufferExceedingBytes)
        XCTAssertEqual(largeOutputResult.standardError.count, pipeBufferExceedingBytes)
    }

    func testEjectEligibilityIncludesDiskImagesAndRemovableMedia() {
        XCTAssertTrue(EjectDiskService.shouldOfferEject(
            mountPath: "/Volumes/Vorssaint",
            isInternal: nil,
            isRemovable: true,
            isEjectable: true,
            isLocal: true,
            isUnmountable: true
        ))
    }

    func testEjectEligibilityIncludesFixedExternalAndNetworkVolumes() {
        XCTAssertTrue(EjectDiskService.shouldOfferEject(
            mountPath: "/Volumes/ExternalSSD",
            isInternal: false,
            isRemovable: false,
            isEjectable: false,
            isLocal: true,
            isUnmountable: true
        ))
        XCTAssertTrue(EjectDiskService.shouldOfferEject(
            mountPath: "/Volumes/Shared",
            isInternal: nil,
            isRemovable: false,
            isEjectable: false,
            isLocal: false,
            isUnmountable: true
        ))
    }

    func testEjectEligibilityRejectsStartupAndUnknownVolumes() {
        XCTAssertFalse(EjectDiskService.shouldOfferEject(
            mountPath: "/",
            isInternal: false,
            isRemovable: true,
            isEjectable: true,
            isLocal: true,
            isUnmountable: true
        ))
        XCTAssertFalse(EjectDiskService.shouldOfferEject(
            mountPath: "/Volumes/Unknown",
            isInternal: nil,
            isRemovable: nil,
            isEjectable: nil,
            isLocal: nil,
            isUnmountable: false
        ))
        XCTAssertFalse(EjectDiskService.shouldOfferEject(
            mountPath: "/System/Volumes/Hidden",
            isInternal: false,
            isRemovable: true,
            isEjectable: true,
            isLocal: true,
            isUnmountable: true,
            isBrowsable: false
        ))
    }

    func testVolumesOnSameDeviceAreEjectedOnce() {
        let volumes = [
            makeVolume("ExternalData", deviceIdentifier: "disk8"),
            makeVolume("ExternalBackup", deviceIdentifier: "disk8"),
            makeVolume("DiskImage", deviceIdentifier: "disk9")
        ]

        let targets = EjectDiskService.deduplicate(volumes)

        XCTAssertEqual(targets.count, 2)
        XCTAssertEqual(targets[0].deviceIdentifier, "disk8")
        XCTAssertEqual(targets[0].mountURLs.count, 2)
        XCTAssertEqual(targets[1].deviceIdentifier, "disk9")
    }

    private func makeVolume(
        _ name: String,
        deviceIdentifier: String? = nil
    ) -> EjectableVolume {
        EjectableVolume(
            mountURL: URL(fileURLWithPath: "/Volumes/\(name)", isDirectory: true),
            name: name,
            deviceIdentifier: deviceIdentifier
        )
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<40 {
            if condition() {
                return
            }
            await Task.yield()
        }

        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(condition(), file: file, line: line)
    }
}

private actor VolumeDiscoveryProbe {
    private var requestCount = 0
    private let volumes: [EjectableVolume]

    init(volumes: [EjectableVolume]) {
        self.volumes = volumes
    }

    func discover() throws -> [EjectableVolume] {
        requestCount += 1
        return volumes
    }

    func requestCountValue() -> Int {
        requestCount
    }
}

private actor VolumeEjectProbe {
    private var identifiers: [String] = []
    private let failingIdentifiers: Set<String>

    init(failingIdentifiers: Set<String> = []) {
        self.failingIdentifiers = failingIdentifiers
    }

    func eject(_ volume: EjectableVolume) throws {
        identifiers.append(volume.id)
        if failingIdentifiers.contains(volume.id) {
            throw VolumeEjectProbeError.failed
        }
    }

    func ejectedIdentifiers() -> [String] {
        identifiers
    }
}

private enum VolumeEjectProbeError: Error {
    case failed
}

private enum VolumeDiscoveryProbeError: Error {
    case failed
}

private struct DescribedTestError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let continuations = waiters
        waiters.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }
}

private final class MountedPathsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: Set<String>

    init(_ paths: Set<String>) {
        self.paths = paths
    }

    func snapshot() -> Set<String> {
        lock.withLock { paths }
    }

    func remove(_ path: String) {
        lock.withLock {
            _ = paths.remove(path)
        }
    }
}

private actor AttemptedURLsProbe {
    private var items: [String] = []

    func record(_ path: String) {
        items.append(path)
    }

    func values() -> [String] {
        items
    }
}
