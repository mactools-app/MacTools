import AppKit
import MacToolsPluginKit

/// One mask page, addressed through the controller.
@MainActor
protocol WebMaskPageManaging: AnyObject {
    var pageID: UUID? { get set }
    /// Frame in screen coordinates, used for hit-testing and dragging.
    var screenFrame: CGRect { get }
    /// Whether the page accepts pointer events.
    var isInteractive: Bool { get }
    var onContentSizeMeasured: ((CGSize) -> Void)? { get set }
    var onLoadFailed: ((String) -> Void)? { get set }
    var onProcessTerminated: (() -> Void)? { get set }
    func setScreenFrame(_ frame: CGRect)
    func setInteractive(_ isInteractive: Bool)
    func applyOpacity(_ opacity: Double)
    func applyInvert(_ enabled: Bool)
    func load(page: WebMaskPage)
    func reload()
    func stopLoading()
    /// Removes text selection/focus highlights left over from a drag.
    func clearSelection()
    func tearDown()
}

/// Hosts every **non-interactive** page on one display.
///
/// `ignoresMouseEvents` is what makes a mask click-through. Returning nil from
/// `hitTest` is not sufficient: AppKit still routes the event to the window, so
/// the click dies instead of reaching the desktop. This is the same split
/// Übersicht uses — its background window sets `ignoresMouseEvents` and a
/// separate foreground window owns interaction.
@MainActor
final class WebMaskPassiveContainer: NSPanel {
    static let containerLevel = NSWindow.Level(
        rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
    )

    private(set) var containerView: WebMaskContainerContentView!
    private(set) var screenFrame: CGRect = .zero

    init(frame: CGRect) {
        let frame = frame
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        screenFrame = frame

        isOpaque = false
        backgroundColor = .clear
        // Clicks must fall through to whatever is below (desktop icons, Dock).
        ignoresMouseEvents = true
        isFloatingPanel = false
        becomesKeyOnlyIfNeeded = true
        hasShadow = false
        animationBehavior = .none
        level = Self.containerLevel
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false

        containerView = WebMaskContainerContentView(frame: NSRectFromCGRect(frame))
        containerView.autoresizingMask = [.width, .height]
        contentView = containerView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setScreenFrame(_ frame: CGRect) {
        screenFrame = frame
        setFrame(frame, display: true)
    }

    func show() {
        PluginPresentationSafety.prepareForWindowOrdering(self)
        orderFrontRegardless()
    }

    func dismiss() {
        orderOut(nil)
        close()
    }
}

/// Hosts a single **interactive** page.
///
/// The window is exactly the page's frame, so there are no dead zones: every
/// point inside it belongs to the page, every point outside belongs to the
/// desktop (or another page).
@MainActor
final class WebMaskInteractivePageWindow: NSPanel {
    static let windowLevel = NSWindow.Level(
        rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 2
    )

    private(set) var pageView: WebMaskPageView?

    init(frame: CGRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        isFloatingPanel = false
        becomesKeyOnlyIfNeeded = true
        hasShadow = false
        animationBehavior = .none
        level = Self.windowLevel
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Moves the window (and therefore the page) to a screen-space frame.
    func setPageFrame(_ screenFrame: CGRect) {
        setFrame(NSRectFromCGRect(screenFrame), display: false)
    }

    /// Installs the page view as the window's content.
    func attach(pageView: WebMaskPageView) {
        self.pageView = pageView
        pageView.autoresizingMask = [.width, .height]
        contentView = pageView
        pageView.frame = NSRect(x: 0, y: 0, width: frame.width, height: frame.height)
    }

    func detach() {
        contentView = nil
        pageView = nil
    }

    func show() {
        PluginPresentationSafety.prepareForWindowOrdering(self)
        orderFrontRegardless()
    }

    func dismiss() {
        orderOut(nil)
        close()
    }
}

/// Content view for the passive container. Everything is click-through at the
/// window level, so this only needs to lay pages out.
final class WebMaskContainerContentView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Never let an event land here: the window ignores mouse events, but
        // returning nil keeps behaviour correct if that ever changes.
        nil
    }
}
