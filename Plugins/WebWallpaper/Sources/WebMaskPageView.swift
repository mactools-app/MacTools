import AppKit
import MacToolsPluginKit
import WebKit

enum WebMaskPageError: LocalizedError {
    case invalidSize

    var errorDescription: String? {
        switch self {
        case .invalidSize:
            return "The web mask has an invalid size."
        }
    }
}

/// One mask page rendered as a `WKWebView` subview of a container window.
///
/// This replaces the old per-page `NSWindow`. A single desktop-level container
/// now owns every page, so window level, spaces behaviour, z-order and input
/// routing are decided once for the whole mask instead of once per page. The
/// view itself only knows how to display a page and how to be dragged.
///
/// Interaction model (following Plash):
/// * Interactive page — a drag surface covers the view, so a press anywhere
///   moves the page. Clicks do not reach the web content.
/// * Non-interactive page — `hitTest` returns nil, so clicks fall through to
///   whatever is below (the desktop).
@MainActor
final class WebMaskPageView: NSView {
    private let webView: WKWebView
    private var navigationDelegate: WebMaskPageNavigationDelegate?
    private var uiDelegate: WebMaskPageUIDelegate?
    private var invertFilter: CIFilter?
    private var urlObservation: NSKeyValueObservation?
    private let dragOverlay = WebMaskDragOverlayView()
    /// Set by `tearDown()` so delayed measurement retries and callbacks stop.
    private var isTornDown = false

    /// The page this view displays, used to attribute a completed drag.
    var pageID: UUID?

    var onContentSizeMeasured: ((CGSize) -> Void)?
    /// Non-fatal: the page could not be loaded (offline, bad URL, HTTP error).
    var onLoadFailed: ((String) -> Void)?
    /// The web content process died; the controller reloads it once.
    var onProcessTerminated: (() -> Void)?

    /// Drag callbacks in screen coordinates. Only wired for interactive pages.
    var onDragStart: ((CGPoint) -> Void)?
    var onDragMoved: ((CGPoint) -> Void)?
    var onDragEnded: (() -> Void)?

    /// Whether this page accepts pointer events at all.
    var isInteractive = false

    private static let measurementRetryCount = 5

    private static let measurementScript = """
    (function() {
      var body = document.body;
      var html = document.documentElement;
      var width = Math.max(
        body ? body.scrollWidth : 0,
        body ? body.offsetWidth : 0,
        html ? html.scrollWidth : 0,
        html ? html.clientWidth : 0
      );
      var height = Math.max(
        body ? body.scrollHeight : 0,
        body ? body.offsetHeight : 0,
        html ? html.scrollHeight : 0,
        html ? html.clientHeight : 0
      );
      return JSON.stringify({ width: width, height: height });
    })();
    """

    /// Installed at document start on every frame: pauses media, strips
    /// autoplay and neutralises `play()`. The mask is a passive note surface —
    /// it never plays audio or video.
    static let mediaSuppressScript = """
    (function() {
      try {
        HTMLMediaElement.prototype.play = function() { return Promise.resolve(); };
        HTMLMediaElement.prototype.autoplay = false;
      } catch (error) {}
      function suppress() {
        var nodes = document.querySelectorAll('video, audio');
        for (var i = 0; i < nodes.length; i++) {
          try {
            nodes[i].muted = true;
            nodes[i].pause();
            nodes[i].removeAttribute('autoplay');
          } catch (error) {}
        }
      }
      suppress();
      document.addEventListener('DOMContentLoaded', suppress);
      try {
        new MutationObserver(suppress).observe(document.documentElement, {
          childList: true,
          subtree: true
        });
      } catch (error) {}
    })();
    """

    private static let sharedNonPersistentDataStore = WKWebsiteDataStore.nonPersistent()

    init(frame: CGRect, page: WebMaskPage) {
        let configuration = WKWebViewConfiguration()
        // Untrusted mask pages get no persistent cookies, caches or local storage
        // between launches.
        configuration.websiteDataStore = Self.sharedNonPersistentDataStore
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: Self.mediaSuppressScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        // Keep the web view transparent so the desktop shows through gaps in
        // the page. `underPageBackgroundColor` covers the area behind the
        // document, but WebKit still draws an opaque canvas unless its
        // `drawsBackground` property is disabled; that property is exposed to
        // Objective-C/KVC even though Swift does not expose a setter.
        webView.underPageBackgroundColor = .clear
        webView.setValue(false, forKey: "drawsBackground")

        self.webView = webView
        super.init(frame: frame)

        // NOTE: no `wantsLayer` here. A layer-backed view hosting a WKWebView
        // can composite the web content away; clipping is unnecessary because
        // the controller always gives the view an exact frame.
        webView.autoresizingMask = [.width, .height]
        webView.frame = bounds
        addSubview(webView)

        // Interactive pages need their own mouse events: the page window is a
        // non-activating panel that is never key, and a WKWebView would swallow
        // the events anyway. This overlay sits above the web content only while
        // dragging is allowed for the page.
        dragOverlay.autoresizingMask = [.width, .height]
        dragOverlay.frame = bounds
        dragOverlay.isHidden = !page.isInteractive
        dragOverlay.onDragStart = { [weak self] point in self?.onDragStart?(point) }
        dragOverlay.onDragMoved = { [weak self] point in self?.onDragMoved?(point) }
        dragOverlay.onDragEnded = { [weak self] in self?.onDragEnded?() }
        addSubview(dragOverlay)

        let initialDirectory = page.sourceKind == .localFile
            ? page.resolvedURL.flatMap(WebMaskNavigationPolicy.localReadAccessDirectory)
            : nil
        let delegate = WebMaskPageNavigationDelegate(
            isLocalPage: page.sourceKind == .localFile && initialDirectory != nil,
            localDirectory: initialDirectory,
            onFinished: { [weak self] in
                self?.measureContentSize()
            },
            onFailed: { [weak self] reason in
                self?.onLoadFailed?(reason)
            },
            onTerminated: { [weak self] in
                self?.onProcessTerminated?()
            }
        )
        navigationDelegate = delegate
        webView.navigationDelegate = delegate
        let uiDelegate = WebMaskPageUIDelegate()
        self.uiDelegate = uiDelegate
        webView.uiDelegate = uiDelegate

        if page.invertColors {
            applyInvert(true)
        }

        // Block-based KVO invalidates itself with the token and does not need a
        // deinit hook, so releasing the view off the main thread cannot trap.
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.measureContentSize()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Interaction

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Non-interactive pages pass clicks through; interactive pages are
        // dragged through the global monitor and the overlay's own events.
        guard isInteractive else { return nil }
        return super.hitTest(point)
    }

    func setInteractive(_ isInteractive: Bool) {
        self.isInteractive = isInteractive
        applySelectionSuppression(isInteractive)
        dragOverlay.isHidden = !isInteractive
    }

    // MARK: - Layout

    /// The page's frame in screen coordinates.
    var screenFrame: CGRect {
        guard let window else { return frame }
        return NSRectToCGRect(window.convertToScreen(frame))
    }

    /// Positions the page from a screen-space frame.
    func setScreenFrame(_ screenFrame: CGRect) {
        guard let window else { return }
        frame = NSRectFromCGRect(window.convertFromScreen(NSRectFromCGRect(screenFrame)))
    }

    /// Positions the page directly inside its container.
    func setContainerFrame(_ frame: CGRect) {
        self.frame = NSRectFromCGRect(frame)
    }

    // MARK: - Hit testing

    /// Disables text selection on pages that exist to be dragged around.
    private func applySelectionSuppression(_ enabled: Bool) {
        let script = enabled
            ? "document.documentElement.style.webkitUserSelect='none'; document.documentElement.style.userSelect='none';"
            : "document.documentElement.style.webkitUserSelect=''; document.documentElement.style.userSelect='';"
        webView.evaluateJavaScript(script) { _, _ in }
    }

    // MARK: - Visual effects

    /// Applies a `CIColorInvert` filter to the web content. The layer must be
    /// layer-backed for the filter to be evaluated, so it is enabled here.
    func applyInvert(_ enabled: Bool) {
        guard enabled else {
            removeInvertFilter()
            return
        }
        webView.wantsLayer = true
        if webView.layer?.filters == nil {
            invertFilter = CIFilter(name: "CIColorInvert")
        }
        webView.layer?.filters = [invertFilter].compactMap { $0 }
    }

    func removeInvertFilter() {
        webView.layer?.filters = nil
        invertFilter = nil
    }

    func applyOpacity(_ opacity: Double) {
        alphaValue = CGFloat(min(max(opacity, 0.05), 1))
    }

    // MARK: - Content

    private func measureContentSize(attempt: Int = 0) {
        guard !isTornDown else { return }
        webView.evaluateJavaScript(Self.measurementScript) { [weak self] result, _ in
            guard let self, !self.isTornDown else { return }
            guard let raw = result as? String,
                  let data = raw.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let width = decoded["width"] as? Double,
                  let height = decoded["height"] as? Double,
                  width > 0, height > 0
            else {
                // The document may still be parsing. Retry a few times before
                // giving up, otherwise auto-size silently keeps the fallback.
                if attempt < Self.measurementRetryCount {
                    let delay = 0.1 * Double(attempt + 1)
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, !self.isTornDown else { return }
                        self.measureContentSize(attempt: attempt + 1)
                    }
                }
                return
            }
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.onContentSizeMeasured?(CGSize(width: width, height: height))
            }
        }
    }

    func load(page: WebMaskPage) {
        navigationDelegate?.reloadCount &+= 1
        guard let url = page.resolvedURL else {
            // The controller turns an empty reason into a localized message
            // based on the page source.
            navigationDelegate?.updateLocalScope(isLocalPage: false, directory: nil)
            onLoadFailed?("")
            return
        }
        if page.sourceKind == .localFile {
            // Resolve symlinks and relative components before granting read
            // access, so the scope is the real parent directory and a file at
            // `/` can never turn into a read-access root of `/`.
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
            let ext = canonical.pathExtension.lowercased()
            guard ext == "html" || ext == "htm",
                  let directory = WebMaskNavigationPolicy.localReadAccessDirectory(for: canonical)
            else {
                navigationDelegate?.updateLocalScope(isLocalPage: false, directory: nil)
                onLoadFailed?("")
                return
            }
            navigationDelegate?.updateLocalScope(isLocalPage: true, directory: directory)
            webView.loadFileURL(canonical, allowingReadAccessTo: directory)
        } else {
            navigationDelegate?.updateLocalScope(isLocalPage: false, directory: nil)
            webView.load(
                URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 30)
            )
        }
    }

    func reload() {
        webView.reloadFromOrigin()
    }

    func stopLoading() {
        webView.stopLoading()
    }

    /// A three-finger drag leaves the system's text-selection highlight on the
    /// page content. Reloading works but is heavy-handed, so clear it directly.
    func clearSelection() {
        webView.evaluateJavaScript(
            "window.getSelection().removeAllRanges(); if (document.activeElement) document.activeElement.blur();"
        ) { _, _ in }
    }

    func tearDown() {
        isTornDown = true
        urlObservation?.invalidate()
        urlObservation = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        navigationDelegate = nil
        uiDelegate = nil
    }
}

extension WebMaskPageView: WebMaskPageManaging {}

// MARK: - Navigation

@MainActor
final class WebMaskPageNavigationDelegate: NSObject, WKNavigationDelegate {
    private let onFinished: () -> Void

    /// Counts reloads so a stale callback from an abandoned navigation is ignored.
    var reloadCount = 0

    private let onFailed: (String) -> Void
    private let onTerminated: () -> Void
    /// A local file page may keep navigating inside its own directory; a remote
    /// page must never be able to hand a `file:` URL to the system. Both the
    /// flag and the directory are updated by `load(page:)` so a reused view
    /// always reflects the page it currently shows.
    private var isLocalPage: Bool
    private var localDirectory: URL?

    init(
        isLocalPage: Bool,
        localDirectory: URL?,
        onFinished: @escaping () -> Void,
        onFailed: @escaping (String) -> Void,
        onTerminated: @escaping () -> Void
    ) {
        self.isLocalPage = isLocalPage
        self.localDirectory = localDirectory
        self.onFinished = onFinished
        self.onFailed = onFailed
        self.onTerminated = onTerminated
    }

    func updateLocalScope(isLocalPage: Bool, directory: URL?) {
        self.isLocalPage = isLocalPage
        self.localDirectory = directory
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: any Error
    ) {
        onFailed(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        onFailed(error.localizedDescription)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onTerminated()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onFinished()
    }


    /// Only web content schemes may navigate. Anything else (custom app
    /// schemes, `javascript:`, `data:`, downloads) is cancelled so a page
    /// cannot hand a URL to another application. Remote pages additionally
    /// cannot navigate to `file:` URLs, and public plain HTTP stays blocked.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard navigationAction.shouldPerformDownload == false else {
            WebMaskDiagnostics.log("blocked download navigation")
            decisionHandler(.cancel)
            return
        }
        let url = navigationAction.request.url
        guard WebMaskNavigationPolicy.allows(
            url,
            isLocalPage: isLocalPage,
            localDirectory: localDirectory
        ) else {
            let scheme = url?.scheme?.lowercased() ?? "none"
            WebMaskDiagnostics.log(
                "blocked navigation scheme=\(scheme) local=\(isLocalPage) directory=\(localDirectory?.path ?? "none")"
            )
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    /// A response that WebKit cannot render is a download; cancel it instead of
    /// letting the page write a file or open an external handler.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?
            .lowercased() ?? ""
        guard navigationResponse.canShowMIMEType, !disposition.contains("attachment") else {
            WebMaskDiagnostics.log("blocked download response")
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

/// Keeps untrusted pages from opening windows or asking for private resources.
///
/// A desktop mask is a passive information surface: it never opens popups,
/// never starts a file upload panel, and answers every media-capture or
/// geolocation request with a denial instead of handing it to the user.
@MainActor
final class WebMaskPageUIDelegate: NSObject, WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        completionHandler(nil)
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }

    func webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }
}

// MARK: - Drag overlay

/// Transparent surface that turns the page's own mouse events into drags.
///
/// Only interactive pages install it, and it sits above the web content: those
/// pages are movable boards, not clickable web views. Keeping this in the
/// window (instead of a global monitor) means a press is honoured exactly when
/// the system delivered it to us, with no guesswork about which other window
/// might be "covering" the point.
final class WebMaskDragOverlayView: NSView {
    var onDragStart: ((CGPoint) -> Void)?
    var onDragMoved: ((CGPoint) -> Void)?
    var onDragEnded: (() -> Void)?

    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        self
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let rect = window.convertToScreen(NSRect(origin: event.locationInWindow, size: .zero))
        onDragStart?(rect.origin)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        let rect = window.convertToScreen(NSRect(origin: event.locationInWindow, size: .zero))
        onDragMoved?(rect.origin)
    }

    override func mouseUp(with event: NSEvent) {
        onDragEnded?()
    }
}

// MARK: - Building

@MainActor
protocol WebMaskPageBuilding {
    func makePageView(frame: CGRect, page: WebMaskPage) throws -> WebMaskPageView
}

@MainActor
final class WebMaskPageViewBuilder: WebMaskPageBuilding {
    func makePageView(frame: CGRect, page: WebMaskPage) throws -> WebMaskPageView {
        let minimum = CGFloat(WebMaskPage.minimumSize)
        guard !frame.isEmpty, frame.width >= minimum, frame.height >= minimum else {
            throw WebMaskPageError.invalidSize
        }
        return WebMaskPageView(frame: frame, page: page)
    }
}
