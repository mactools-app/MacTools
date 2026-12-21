import XCTest
@testable import WebWallpaperPlugin

/// Remote address policy: HTTPS everywhere, plain HTTP only for loopback and
/// literal private ranges that the host's ATS exceptions already cover.
final class WebMaskURLPolicyTests: XCTestCase {

    func testHTTPSIsAlwaysAllowed() {
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "https://example.com/board"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "https://example.com/board?x=1"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "https://192.168.1.10/"))
    }

    func testPlainHTTPIsRejectedForPublicHosts() {
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://example.com/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://8.8.8.8/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://172.15.0.1/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://172.32.0.1/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://192.169.0.1/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://11.0.0.1/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://[2001:db8::1]/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://[fe80::1]/"))
    }

    func testPlainHTTPIsAllowedForLoopback() {
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://localhost:8080/"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://app.localhost/"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://127.0.0.1:3000/"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://127.5.6.7/"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://[::1]:8080/"))
    }

    func testPlainHTTPIsAllowedForPrivateLiteralRanges() {
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://10.0.0.1/"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://10.255.255.254/x"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://172.16.0.1/"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://172.31.255.255/"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://192.168.0.1/"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://[fc00::1]/"))
        XCTAssertNotNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://[fd12:3456::1]/"))
    }

    func testDNSNamesAreNeverTrustedForPlainHTTP() {
        // Resolution can change after validation, so only literals qualify.
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://nas.local/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://router.lan/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "http://intranet/"))
    }

    func testOtherSchemesAndMalformedAddressesAreRejected() {
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "file:///etc/passwd"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "javascript:alert(1)"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "data:text/html,hello"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "ftp://example.com/"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "https://"))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: ""))
        XCTAssertNil(WebMaskURLPolicy.allowedRemoteURL(from: "   "))
    }

    func testPageResolvedURLFollowsThePolicy() {
        var page = WebMaskPage(name: "remote")
        page.sourceKind = .remoteURL
        page.remoteURL = "http://example.com/"
        XCTAssertNil(page.resolvedURL)

        page.remoteURL = "https://example.com/"
        XCTAssertEqual(page.resolvedURL?.absoluteString, "https://example.com/")

        page.remoteURL = "http://192.168.1.20:8080/panel"
        XCTAssertNotNil(page.resolvedURL)
    }

    func testLocalFilePagesAreUnaffected() {
        var page = WebMaskPage(name: "local")
        page.sourceKind = .localFile
        page.localPath = "/tmp/demo.html"
        XCTAssertEqual(page.resolvedURL?.path, "/tmp/demo.html")

        page.localPath = "/tmp/demo.HTM"
        XCTAssertEqual(page.resolvedURL?.path, "/tmp/demo.HTM")
    }

    func testLocalPagesRejectNonHTMLFiles() {
        var page = WebMaskPage(name: "local")
        page.sourceKind = .localFile
        for path in ["/tmp/notes.txt", "/tmp/secret.pdf", "/tmp/script.js", "/tmp/noext"] {
            page.localPath = path
            XCTAssertNil(page.resolvedURL, "\(path) 不应被当作本地 HTML 页面加载")
        }
    }

    func testNavigationPolicyKeepsRemotePagesOffFileAndPublicHTTP() {
        let https = URL(string: "https://example.com/next")!
        let publicHTTP = URL(string: "http://example.com/next")!
        let loopbackHTTP = URL(string: "http://127.0.0.1:8080/next")!
        let fileURL = URL(string: "file:///tmp/demo.html")!
        let javascript = URL(string: "javascript:alert(1)")!
        let about = URL(string: "about:blank")!
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)

        XCTAssertTrue(WebMaskNavigationPolicy.allows(https, isLocalPage: false))
        XCTAssertFalse(WebMaskNavigationPolicy.allows(publicHTTP, isLocalPage: false))
        XCTAssertTrue(WebMaskNavigationPolicy.allows(loopbackHTTP, isLocalPage: false))
        XCTAssertFalse(WebMaskNavigationPolicy.allows(fileURL, isLocalPage: false))
        XCTAssertFalse(WebMaskNavigationPolicy.allows(javascript, isLocalPage: false))
        XCTAssertTrue(WebMaskNavigationPolicy.allows(about, isLocalPage: false))

        XCTAssertTrue(WebMaskNavigationPolicy.allows(
            fileURL,
            isLocalPage: true,
            localDirectory: directory
        ))
        XCTAssertFalse(WebMaskNavigationPolicy.allows(
            fileURL,
            isLocalPage: true,
            localDirectory: nil
        ), "a local page without a granted directory must not open file URLs")
        XCTAssertFalse(WebMaskNavigationPolicy.allows(
            fileURL,
            isLocalPage: false,
            localDirectory: directory
        ), "a remote page must never navigate to file URLs")
        XCTAssertTrue(WebMaskNavigationPolicy.allows(https, isLocalPage: true))
        XCTAssertFalse(WebMaskNavigationPolicy.allows(publicHTTP, isLocalPage: true))
    }

    func testLocalReadAccessDirectoryResolvesSymlinksAndRejectsRoot() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("web-mask-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("index.html")
        let directory = try XCTUnwrap(WebMaskNavigationPolicy.localReadAccessDirectory(for: file))
        XCTAssertEqual(
            directory.resolvingSymlinksInPath().path,
            root.resolvingSymlinksInPath().path
        )
        XCTAssertNil(
            WebMaskNavigationPolicy.localReadAccessDirectory(
                for: URL(fileURLWithPath: "/index.html")
            ),
            "a file at the filesystem root must not grant read access to /"
        )
    }

    func testNavigationPolicyConfinesFileURLsToTheLocalDirectory() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("web-mask-scope-\(UUID().uuidString)", isDirectory: true)
        let allowed = root.appendingPathComponent("allowed", isDirectory: true)
        let sibling = root.appendingPathComponent("allowed-sibling", isDirectory: true)
        let nested = allowed.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let directory = try XCTUnwrap(
            WebMaskNavigationPolicy.localReadAccessDirectory(
                for: allowed.appendingPathComponent("index.html")
            )
        )
        let inside = nested.appendingPathComponent("page.html")
        let siblingFile = sibling.appendingPathComponent("page.html")
        let parentEscape = allowed.appendingPathComponent("../outside.html")
        let outside = URL(fileURLWithPath: "/etc/hosts")

        XCTAssertTrue(WebMaskNavigationPolicy.allows(
            inside,
            isLocalPage: true,
            localDirectory: directory
        ))
        XCTAssertTrue(WebMaskNavigationPolicy.allows(
            allowed.appendingPathComponent("index.html"),
            isLocalPage: true,
            localDirectory: directory
        ))
        XCTAssertFalse(WebMaskNavigationPolicy.allows(
            siblingFile,
            isLocalPage: true,
            localDirectory: directory
        ), "a sibling directory with the same prefix must stay outside the scope")
        XCTAssertFalse(WebMaskNavigationPolicy.allows(
            parentEscape,
            isLocalPage: true,
            localDirectory: directory
        ), "relative traversal out of the directory must be rejected")
        XCTAssertFalse(WebMaskNavigationPolicy.allows(
            outside,
            isLocalPage: true,
            localDirectory: directory
        ))
        XCTAssertFalse(WebMaskNavigationPolicy.allows(
            URL(string: "file://localhost/etc/hosts")!,
            isLocalPage: true,
            localDirectory: directory
        ))
    }

    func testNavigationPolicyRejectsSymlinkEscapingTheLocalDirectory() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("web-mask-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let outsideFile = root.deletingLastPathComponent()
            .appendingPathComponent("outside-\(UUID().uuidString).html")
        FileManager.default.createFile(atPath: outsideFile.path, contents: Data("<html></html>".utf8))
        defer { try? FileManager.default.removeItem(at: outsideFile) }
        let link = root.appendingPathComponent("link.html")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outsideFile)

        let directory = try XCTUnwrap(
            WebMaskNavigationPolicy.localReadAccessDirectory(
                for: root.appendingPathComponent("index.html")
            )
        )
        XCTAssertFalse(WebMaskNavigationPolicy.allows(
            link,
            isLocalPage: true,
            localDirectory: directory
        ), "a symlink pointing outside the directory must be rejected")
    }
}
