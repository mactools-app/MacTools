import XCTest
@testable import MacTools
@testable import XcodeCleanPlugin

final class XcodeCleanScannerTests: XCTestCase {
    func testScansAllowedCategoryAndComputesSize() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }

        let derivedRoot = temp.appendingPathComponent("DerivedData")
        try FileManager.default.createDirectory(at: derivedRoot, withIntermediateDirectories: true)
        let projectDir = derivedRoot.appendingPathComponent("MyProject-abc")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let largeFile = projectDir.appendingPathComponent("build.o")
        try Data(repeating: 0x41, count: 1024).write(to: largeFile)

        let catalog = XcodeCleanRuleCatalog(rules: [
            XcodeCleanRule(
                id: "test.derived",
                category: .derivedData,
                pathPatterns: [derivedRoot.path + "/*"]
            )
        ])
        let scanner = XcodeCleanScanner(
            ruleCatalog: catalog,
            fileSystem: LocalXcodeCleanFileSystem(),
            allowedRoots: [derivedRoot.path],
            now: { Date(timeIntervalSince1970: 0) }
        )

        let result = try await scanner.scan(categories: [.derivedData])

        XCTAssertEqual(result.candidates.count, 1)
        let candidate = try XCTUnwrap(result.candidates.first)
        XCTAssertEqual(candidate.category, .derivedData)
        XCTAssertEqual(candidate.safety, .allowed)
        XCTAssertEqual(candidate.sizeBytes, 1024)
    }

    func testRejectsPathsOutsideAllowedRoots() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }

        let outsideDir = temp.appendingPathComponent("Outside")
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try Data([0, 1, 2]).write(to: outsideDir.appendingPathComponent("blob"))

        let catalog = XcodeCleanRuleCatalog(rules: [
            XcodeCleanRule(
                id: "test.outside",
                category: .derivedData,
                pathPatterns: [outsideDir.path + "/*"]
            )
        ])
        let scanner = XcodeCleanScanner(
            ruleCatalog: catalog,
            fileSystem: LocalXcodeCleanFileSystem(),
            allowedRoots: [temp.appendingPathComponent("Allowed").path],
            now: { Date(timeIntervalSince1970: 0) }
        )

        let result = try await scanner.scan(categories: [.derivedData])

        XCTAssertEqual(result.candidates.count, 1)
        XCTAssertEqual(result.candidates.first?.safety, .outsideAllowedRoot)
        XCTAssertEqual(result.cleanableCandidates.count, 0)
    }

    func testSizingTraversesPackagesDeduplicatesHardLinksAndDoesNotFollowSymlinks() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appendingPathComponent("Build")
        let package = root.appendingPathComponent("Sample.app")
        let archive = root.appendingPathComponent("Sample.xcarchive")
        let nested = root.appendingPathComponent("Objects/café %")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive.appendingPathComponent("Products/Applications/Sample.app"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("object.o")
        try Data(repeating: 1, count: 17).write(to: file)
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("alias.o"))
        try Data(repeating: 1, count: 101).write(to: package.appendingPathComponent("payload"))
        try Data(repeating: 1, count: 53).write(to: archive.appendingPathComponent("Products/Applications/Sample.app/binary"))
        let outside = temp.appendingPathComponent("Outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 997).write(to: outside.appendingPathComponent("payload"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("external"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("file-link"), withDestinationURL: file)

        let fileSystem = LocalXcodeCleanFileSystem()
        // Traverses into .app/.xcarchive packages, deduplicates hard links by (devid, fileID), skips symlinks.
        XCTAssertEqual(try fileSystem.sizeOfItem(at: root.path), 17 + 101 + 53)
        XCTAssertEqual(try fileSystem.sizeOfItem(at: package.path), 101)
        XCTAssertEqual(try fileSystem.sizeOfItem(at: archive.path), 53)
        XCTAssertEqual(try fileSystem.sizeOfItem(at: file.path), 17)
        let rootLink = temp.appendingPathComponent("root-link")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: root)
        XCTAssertEqual(try fileSystem.sizeOfItem(at: rootLink.path), 0)
        XCTAssertEqual(try fileSystem.sizeOfItem(at: rootLink.path + "/"), 0)
    }

    func testCancelledSizingThrows() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try LocalXcodeCleanFileSystem().sizeOfItem(at: temp.path)
        }
        do { _ = try await task.value; XCTFail("Cancelled directory sizing must stop") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertThrowsError(
            try LocalXcodeCleanFileSystem().sizeOfItem(at: temp.path, isCancelled: { true })
        ) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testCancellingScanInterruptsInFlightSizing() async throws {
        let enteredSizing = DispatchSemaphore(value: 0)
        let fileSystem = CancellableStubFileSystem(
            paths: ["/allowed/item-0"],
            onEnterSizing: { enteredSizing.signal() }
        )
        let catalog = XcodeCleanRuleCatalog(rules: [
            XcodeCleanRule(id: "test.cancel", category: .derivedData, pathPatterns: ["/allowed/*"])
        ])
        let scanner = XcodeCleanScanner(
            ruleCatalog: catalog,
            fileSystem: fileSystem,
            allowedRoots: ["/allowed"],
            now: { Date(timeIntervalSince1970: 0) }
        )

        let scanTask = Task {
            try await scanner.scan(categories: [.derivedData])
        }

        let started = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredSizing.wait(timeout: .now() + 2) == .success)
            }
        }
        XCTAssertTrue(started)
        scanTask.cancel()

        do {
            _ = try await scanTask.value
            XCTFail("Cancelling scan must throw CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(fileSystem.observedCancellation)
    }

    func testSkipsCategoriesNotInRequest() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }

        let derivedRoot = temp.appendingPathComponent("DerivedData")
        try FileManager.default.createDirectory(at: derivedRoot, withIntermediateDirectories: true)
        try Data([0]).write(to: derivedRoot.appendingPathComponent("blob"))

        let archivesRoot = temp.appendingPathComponent("Archives")
        try FileManager.default.createDirectory(at: archivesRoot, withIntermediateDirectories: true)
        try Data([0]).write(to: archivesRoot.appendingPathComponent("archive"))

        let catalog = XcodeCleanRuleCatalog(rules: [
            XcodeCleanRule(id: "test.derived", category: .derivedData, pathPatterns: [derivedRoot.path + "/*"]),
            XcodeCleanRule(id: "test.archives", category: .archives, pathPatterns: [archivesRoot.path + "/*"])
        ])
        let scanner = XcodeCleanScanner(
            ruleCatalog: catalog,
            allowedRoots: [derivedRoot.path, archivesRoot.path]
        )

        let result = try await scanner.scan(categories: [.derivedData])

        XCTAssertEqual(result.candidates.map(\.category), [.derivedData])
    }

    func testEmitsProgressLog() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }

        let derivedRoot = temp.appendingPathComponent("DerivedData")
        try FileManager.default.createDirectory(at: derivedRoot, withIntermediateDirectories: true)
        try Data([0]).write(to: derivedRoot.appendingPathComponent("blob"))

        let catalog = XcodeCleanRuleCatalog(rules: [
            XcodeCleanRule(id: "test.derived", category: .derivedData, pathPatterns: [derivedRoot.path + "/*"])
        ])
        let scanner = XcodeCleanScanner(
            ruleCatalog: catalog,
            allowedRoots: [derivedRoot.path]
        )

        let recorder = LogRecorder()
        _ = try await scanner.scan(categories: [.derivedData]) { message in
            await recorder.append(message)
        }

        let messages = await recorder.snapshot()
        XCTAssertTrue(messages.contains { $0.text.contains("扫描分类") })
        XCTAssertTrue(messages.contains { $0.text.contains("可清理") })
    }

    func testConcurrentSizingPreservesCandidateOrderAndToleratesSingleItemError() async throws {
        let paths = (0..<8).map { "/allowed/item-\($0)" }
        let fileSystem = ConcurrentStubFileSystem(paths: paths, failingIndex: 2)
        let catalog = XcodeCleanRuleCatalog(rules: [
            XcodeCleanRule(id: "test.rule", category: .derivedData, pathPatterns: ["/allowed/*"])
        ])
        let scanner = XcodeCleanScanner(
            ruleCatalog: catalog,
            fileSystem: fileSystem,
            allowedRoots: ["/allowed"],
            now: { Date(timeIntervalSince1970: 0) }
        )
        let recorder = LogRecorder()
        let result = try await scanner.scan(categories: [.derivedData]) { message in
            await recorder.append(message)
        }

        let expectedSizes: [Int64] = [100, 200, 0, 400, 500, 600, 700, 800]
        XCTAssertEqual(result.candidates.map(\.path), paths)
        XCTAssertEqual(result.candidates.map(\.sizeBytes), expectedSizes)
        let peak = fileSystem.peakConcurrency
        XCTAssertGreaterThan(peak, 1)
        XCTAssertLessThanOrEqual(peak, 4)

        let candidateLogs = await recorder.snapshot().filter { $0.text.contains("可清理：") }
        XCTAssertEqual(candidateLogs.map(\.text), paths.map { "可清理：\($0)" })

        let singleFS = ConcurrentStubFileSystem(paths: ["/allowed/only"], failingIndex: 0)
        let singleScanner = XcodeCleanScanner(
            ruleCatalog: catalog,
            fileSystem: singleFS,
            allowedRoots: ["/allowed"],
            now: { Date(timeIntervalSince1970: 0) }
        )
        let singleResult = try await singleScanner.scan(categories: [.derivedData])
        XCTAssertEqual(singleResult.candidates.map(\.sizeBytes), [0])
    }

    func testStreamsProgressProgressivelyInDeterministicOrderWithMixedSafety() async throws {
        let paths = [
            "/outside/item-0",
            "/allowed/item-1",
            "/allowed/item-2",
            "/outside/item-3",
            "/allowed/item-4"
        ]
        let item1Logged = DispatchSemaphore(value: 0)
        let fileSystem = StreamingStubFileSystem(
            paths: paths,
            sizesByPath: [
                "/allowed/item-1": 100,
                "/allowed/item-2": 200,
                "/allowed/item-4": 400
            ],
            blockedPath: "/allowed/item-2",
            unblockSignal: item1Logged
        )
        let catalog = XcodeCleanRuleCatalog(rules: [
            XcodeCleanRule(id: "test.stream", category: .derivedData, pathPatterns: ["/mixed/*"])
        ])
        let scanner = XcodeCleanScanner(
            ruleCatalog: catalog,
            fileSystem: fileSystem,
            allowedRoots: ["/allowed"],
            now: { Date(timeIntervalSince1970: 0) }
        )
        let recorder = LogRecorder()
        let result = try await scanner.scan(categories: [.derivedData]) { message in
            await recorder.append(message)
            if message.text == "可清理：/allowed/item-1" {
                item1Logged.signal()
            }
        }

        XCTAssertTrue(fileSystem.blockedItemUnblockedBySignal)
        XCTAssertEqual(result.candidates.map(\.path), paths)
        XCTAssertEqual(result.candidates.map(\.sizeBytes), [0, 100, 200, 0, 400])
        XCTAssertEqual(
            result.candidates.map(\.safety),
            [.outsideAllowedRoot, .allowed, .allowed, .outsideAllowedRoot, .allowed]
        )

        let candidateLogs = await recorder.snapshot().filter {
            $0.text.hasPrefix("可清理：") || $0.text.hasPrefix("越界拒绝：")
        }
        XCTAssertEqual(
            candidateLogs.map(\.text),
            [
                "越界拒绝：/outside/item-0",
                "可清理：/allowed/item-1",
                "可清理：/allowed/item-2",
                "越界拒绝：/outside/item-3",
                "可清理：/allowed/item-4"
            ]
        )
    }

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "xcode-clean-scanner-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private final class ConcurrentStubFileSystem: XcodeCleanFileSystemProviding, @unchecked Sendable {
    private let paths: [String]
    private let failingIndex: Int?
    private let lock = NSLock()
    private let enteredTwo = DispatchSemaphore(value: 0)
    private var released = false
    private var active = 0
    private var peak = 0

    init(paths: [String], failingIndex: Int? = nil) {
        self.paths = paths
        self.failingIndex = failingIndex
    }

    var peakConcurrency: Int { lock.withLock { peak } }

    func expandPathPattern(_ pattern: String) throws -> [String] { paths }

    func sizeOfItem(at path: String) throws -> Int64 {
        let shouldWait = lock.withLock { () -> Bool in
            active += 1
            peak = max(peak, active)
            if active >= 2 && !released {
                released = true
                enteredTwo.signal()
                enteredTwo.signal()
                return false
            }
            return !released
        }
        if shouldWait {
            _ = enteredTwo.wait(timeout: .now() + 0.2)
        }
        defer {
            lock.withLock { active -= 1 }
        }
        guard let index = paths.firstIndex(of: path) else { return 0 }
        if index == failingIndex {
            throw CocoaError(.fileReadNoPermission)
        }
        return Int64((index + 1) * 100)
    }

    func itemExists(at path: String) -> Bool { paths.contains(path) }
    func removeItem(at path: String) throws {}
}

private final class StreamingStubFileSystem: XcodeCleanFileSystemProviding, @unchecked Sendable {
    private let paths: [String]
    private let sizesByPath: [String: Int64]
    private let blockedPath: String
    private let unblockSignal: DispatchSemaphore
    private let lock = NSLock()
    private var unblockedBySignal = false

    init(
        paths: [String],
        sizesByPath: [String: Int64],
        blockedPath: String,
        unblockSignal: DispatchSemaphore
    ) {
        self.paths = paths
        self.sizesByPath = sizesByPath
        self.blockedPath = blockedPath
        self.unblockSignal = unblockSignal
    }

    var blockedItemUnblockedBySignal: Bool { lock.withLock { unblockedBySignal } }

    func expandPathPattern(_ pattern: String) throws -> [String] { paths }

    func sizeOfItem(at path: String) throws -> Int64 {
        if path == blockedPath {
            let result = unblockSignal.wait(timeout: .now() + 2)
            lock.withLock { unblockedBySignal = (result == .success) }
        }
        return sizesByPath[path] ?? 0
    }

    func itemExists(at path: String) -> Bool { paths.contains(path) }
    func removeItem(at path: String) throws {}
}

private final class CancellableStubFileSystem: XcodeCleanFileSystemProviding, @unchecked Sendable {
    private let paths: [String]
    private let onEnterSizing: @Sendable () -> Void
    private let lock = NSLock()
    private var sawCancellation = false

    init(paths: [String], onEnterSizing: @escaping @Sendable () -> Void) {
        self.paths = paths
        self.onEnterSizing = onEnterSizing
    }

    var observedCancellation: Bool { lock.withLock { sawCancellation } }

    func expandPathPattern(_ pattern: String) throws -> [String] { paths }

    func sizeOfItem(at path: String) throws -> Int64 { 0 }

    func sizeOfItem(at path: String, isCancelled: @Sendable () -> Bool) throws -> Int64 {
        onEnterSizing()
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if isCancelled() {
                lock.withLock { sawCancellation = true }
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return 100
    }

    func itemExists(at path: String) -> Bool { paths.contains(path) }
    func removeItem(at path: String) throws {}
}

private actor LogRecorder {
    private var messages: [XcodeCleanScanLogMessage] = []
    func append(_ message: XcodeCleanScanLogMessage) {
        messages.append(message)
    }
    func snapshot() -> [XcodeCleanScanLogMessage] { messages }
}
