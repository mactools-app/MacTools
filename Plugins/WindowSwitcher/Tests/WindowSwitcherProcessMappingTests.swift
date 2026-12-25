import XCTest
@testable import WindowSwitcherPlugin

final class WindowSwitcherProcessMappingTests: XCTestCase {
    func testNestedHelperBundleMapsToTheLongestHostPath() {
        let chrome = candidate(100, bundle: "com.google.Chrome", path: "/Applications/Google Chrome.app", regular: true)
        let canary = candidate(101, bundle: "com.google.Chrome.canary", path: "/Applications/Google Chrome Canary.app", regular: true)
        let helper = candidate(
            200,
            bundle: "com.google.Chrome.helper",
            path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app",
            regular: false
        )
        let snapshot = WindowSwitcherProcessMapping.snapshot(candidates: [chrome, canary, helper], ownPID: 1)
        XCTAssertEqual(snapshot.host(for: 200), 100)
        XCTAssertEqual(snapshot.host(for: 100), 100)
        XCTAssertEqual(snapshot.hostByOwner, [200: 100])
    }

    func testAccessoryHelperBundleNameMapsWhenPathIsUnavailable() {
        let chrome = candidate(100, bundle: "com.google.Chrome", path: nil, regular: true)
        let helper = candidate(200, bundle: "com.google.Chrome.helper", path: nil, regular: false)
        let snapshot = WindowSwitcherProcessMapping.snapshot(candidates: [chrome, helper], ownPID: 1)
        XCTAssertEqual(snapshot.host(for: 200), 100)
    }

    func testRegularSiblingAppsAreNotTreatedAsHelpers() {
        let chrome = candidate(100, bundle: "com.google.Chrome", path: "/Applications/Google Chrome.app", regular: true)
        let canary = candidate(101, bundle: "com.google.Chrome.canary", path: "/Applications/Google Chrome Canary.app", regular: true)
        let snapshot = WindowSwitcherProcessMapping.snapshot(candidates: [chrome, canary], ownPID: 1)
        XCTAssertEqual(snapshot.host(for: 101), 101)
        XCTAssertTrue(snapshot.hostByOwner.isEmpty)
    }

    func testHelpersOwningWindowsAreTheOnlyOnesScanned() {
        let snapshot = WindowSwitcherProcessMapping.Snapshot(hostByOwner: [200: 100, 201: 100, 300: 101])
        let records = [
            WindowSwitcherWindowRecord(windowNumber: 1, processIdentifier: 200, title: "Tab", isOnScreen: true,
                                       bounds: CGRect(x: 0, y: 0, width: 800, height: 600)),
            WindowSwitcherWindowRecord(windowNumber: 2, processIdentifier: 300, title: "Other", isOnScreen: true,
                                       bounds: CGRect(x: 0, y: 0, width: 800, height: 600)),
            WindowSwitcherWindowRecord(windowNumber: 3, processIdentifier: 200, title: "Second tab", isOnScreen: true,
                                       bounds: CGRect(x: 0, y: 0, width: 800, height: 600)),
            WindowSwitcherWindowRecord(windowNumber: 4, processIdentifier: 999, title: "Unmapped", isOnScreen: true,
                                       bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        ]
        XCTAssertEqual(snapshot.helpersByHost(owningWindowsIn: records), [100: [200], 101: [300]])
        XCTAssertTrue(snapshot.helpersByHost(owningWindowsIn: []).isEmpty)
    }

    func testDuplicateTerminatedAndInvalidPIDsDoNotCrashOrMapStaleHosts() {
        let terminatedHost = candidate(100, bundle: "com.stale.App", path: "/Applications/Stale.app", regular: true, terminated: true)
        let liveHost = candidate(100, bundle: "com.google.Chrome", path: "/Applications/Google Chrome.app", regular: true)
        let duplicateLiveHost = candidate(100, bundle: "com.other.App", path: "/Applications/Other.app", regular: true)
        let ownProcess = candidate(1, bundle: "com.mactools.App", path: "/Applications/MacTools.app", regular: true)
        let invalidZero = candidate(0, bundle: "com.invalid.Zero", path: "/Applications/Zero.app", regular: true)
        let invalidNegative = candidate(-1, bundle: "com.invalid.Neg", path: "/Applications/Neg.app", regular: true)
        let helper = candidate(
            200,
            bundle: "com.google.Chrome.helper",
            path: "/Applications/Google Chrome.app/Contents/Helpers/Helper.app",
            regular: false
        )
        let duplicateHelper = candidate(200, bundle: "com.stale.App.helper", path: "/Applications/Stale.app/Helper.app", regular: false)
        let terminatedHelper = candidate(
            201,
            bundle: "com.google.Chrome.helper",
            path: "/Applications/Google Chrome.app/Contents/Helpers/Dead.app",
            regular: false,
            terminated: true
        )

        let snapshot = WindowSwitcherProcessMapping.snapshot(
            candidates: [
                terminatedHost, liveHost, duplicateLiveHost, ownProcess,
                invalidZero, invalidNegative, helper, duplicateHelper, terminatedHelper
            ],
            ownPID: 1
        )
        XCTAssertEqual(snapshot.hostByOwner, [200: 100])
        XCTAssertEqual(snapshot.host(for: 201), 201)
    }

    func testBundleIdentifierNormalizationAndLongestHostMatch() {
        let chrome = candidate(100, bundle: "  com.google.Chrome ", path: nil, regular: true)
        let canary = candidate(101, bundle: "com.google.Chrome.Canary", path: nil, regular: true)
        let canaryHelper = candidate(200, bundle: " com.google.chrome.canary.Helper ", path: nil, regular: false)
        let gpuHelper = candidate(201, bundle: "com.google.CHROME.GPU", path: nil, regular: false)

        let forward = WindowSwitcherProcessMapping.snapshot(
            candidates: [chrome, canary, canaryHelper, gpuHelper],
            ownPID: 1
        )
        let reversed = WindowSwitcherProcessMapping.snapshot(
            candidates: [gpuHelper, canaryHelper, canary, chrome],
            ownPID: 1
        )
        XCTAssertEqual(forward.hostByOwner, [200: 101, 201: 100])
        XCTAssertEqual(reversed.hostByOwner, [200: 101, 201: 100])

        XCTAssertTrue(WindowSwitcherProcessMapping.looksLikeHelperBundle("com.google.chrome.Helper", host: "com.google.Chrome"))
        XCTAssertFalse(WindowSwitcherProcessMapping.looksLikeHelperBundle(".helper", host: ""))
        XCTAssertFalse(WindowSwitcherProcessMapping.looksLikeHelperBundle("   .helper", host: "   "))
    }

    func testPathNormalizationAndDeterministicTieBreaking() {
        let rootCandidate = candidate(50, bundle: "com.system.Root", path: "/", regular: true)
        let blankPathHost = candidate(60, bundle: "com.blank.App", path: "   ", regular: true)
        let laterInstance = candidate(150, bundle: "com.google.Chrome", path: "/Applications/Google Chrome.app/", regular: true)
        let earlierInstance = candidate(100, bundle: "com.google.Chrome", path: "/Applications//Google Chrome.app", regular: true)
        let helper = candidate(
            200,
            bundle: nil,
            path: "/Applications/Google Chrome.app/Contents/./Frameworks/../Helpers/Google Chrome Helper.app/",
            regular: false
        )
        let unrelated = candidate(300, bundle: "com.unrelated.Tool", path: "/Applications/Google Chrome.app2/Helper.app", regular: false)

        let snapshot = WindowSwitcherProcessMapping.snapshot(
            candidates: [rootCandidate, blankPathHost, laterInstance, earlierInstance, helper, unrelated],
            ownPID: 1
        )
        XCTAssertEqual(snapshot.hostByOwner, [200: 100])
        XCTAssertEqual(snapshot.host(for: 150), 150)
        XCTAssertEqual(snapshot.host(for: 300), 300)

        let directHost = WindowSwitcherProcessMapping.embeddedHostPID(
            helperBundlePath: "/Applications/Google Chrome.app/Contents/Helpers/Helper.app/",
            regularBundlePaths: [
                50: "/",
                150: "/Applications/Google Chrome.app/",
                100: "/Applications//Google Chrome.app"
            ]
        )
        XCTAssertEqual(directHost, 100)
    }

    func testPrivateVarAndUnicodeCanonicalEquivalenceMatchAcrossPathAndBundleAPIs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("window-switcher-mapping-\(UUID().uuidString)", isDirectory: true)
        let helperDir = root.appendingPathComponent("MyApp.app/Contents/Helpers/MyApp Helper.app", isDirectory: true)
        try FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let varAppPath = root.appendingPathComponent("MyApp.app").standardizedFileURL.path
        let privateVarAppPath = varAppPath.hasPrefix("/private/") ? varAppPath : "/private" + varAppPath
        let varHelperPath = helperDir.standardizedFileURL.path
        let privateVarHelperPath = varHelperPath.hasPrefix("/private/") ? varHelperPath : "/private" + varHelperPath

        let mixedSnap = WindowSwitcherProcessMapping.snapshot(
            candidates: [
                candidate(100, bundle: nil, path: privateVarAppPath, regular: true),
                candidate(200, bundle: nil, path: varHelperPath, regular: false)
            ],
            ownPID: 1
        )
        XCTAssertEqual(mixedSnap.hostByOwner, [200: 100])

        let trailingSlashSnap = WindowSwitcherProcessMapping.snapshot(
            candidates: [
                candidate(100, bundle: nil, path: privateVarAppPath + "/", regular: true),
                candidate(200, bundle: nil, path: privateVarHelperPath, regular: false)
            ],
            ownPID: 1
        )
        XCTAssertEqual(trailingSlashSnap.hostByOwner, [200: 100])

        let nfcHost = "/Applications/Caf\u{00E9}.app"
        let nfdHost = "/Applications/Cafe\u{0301}.app"
        let nfcHelper = "/Applications/Caf\u{00E9}.app/Contents/Helpers/Helper.app/"
        XCTAssertEqual(
            WindowSwitcherProcessMapping.embeddedHostPID(
                helperBundlePath: nfcHelper,
                regularBundlePaths: [200: nfdHost + "/", 100: nfcHost]
            ),
            100
        )
        XCTAssertTrue(WindowSwitcherProcessMapping.looksLikeHelperBundle("com.cafe\u{0301}.App.helper", host: "com.caf\u{00E9}.App"))
        XCTAssertTrue(WindowSwitcherProcessMapping.looksLikeHelperBundle("com.caf\u{00E9}.App.helper", host: "com.cafe\u{0301}.App"))
    }

    func testNestedRegularHostChainsResolveToRootHost() {
        let outer = candidate(100, bundle: "com.example.Outer", path: "/Applications/Outer.app", regular: true)
        let inner = candidate(200, bundle: "com.example.Inner", path: "/Applications/Outer.app/Contents/Apps/Inner.app", regular: true)
        let pathHelper = candidate(
            300,
            bundle: "com.example.Inner.helper",
            path: "/Applications/Outer.app/Contents/Apps/Inner.app/Contents/Helpers/Worker.app",
            regular: false
        )
        let bundleHelper = candidate(301, bundle: "com.example.Inner.renderer", path: nil, regular: false)

        let snapshot = WindowSwitcherProcessMapping.snapshot(
            candidates: [bundleHelper, pathHelper, inner, outer],
            ownPID: 1
        )
        XCTAssertEqual(snapshot.hostByOwner, [200: 100, 300: 100, 301: 100])

        let records = [
            WindowSwitcherWindowRecord(windowNumber: 1, processIdentifier: 300, title: "Worker", isOnScreen: true,
                                       bounds: CGRect(x: 0, y: 0, width: 600, height: 400)),
            WindowSwitcherWindowRecord(windowNumber: 2, processIdentifier: 301, title: "Renderer", isOnScreen: true,
                                       bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
        ]
        XCTAssertEqual(snapshot.helpersByHost(owningWindowsIn: records), [100: [300, 301]])
    }

    private func candidate(
        _ pid: pid_t,
        bundle: String?,
        path: String?,
        regular: Bool,
        terminated: Bool = false
    ) -> WindowSwitcherProcessMapping.Candidate {
        WindowSwitcherProcessMapping.Candidate(
            processIdentifier: pid,
            bundleIdentifier: bundle,
            bundlePath: path,
            isRegular: regular,
            isTerminated: terminated
        )
    }
}
