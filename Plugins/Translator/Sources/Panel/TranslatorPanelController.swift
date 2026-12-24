import AppKit
import Combine
import MacToolsPluginKit
import SwiftUI

@MainActor
final class TranslatorPanelController: NSObject, TranslatorPanelControlling, NSWindowDelegate {
    private static let initialSize = NSSize(width: TranslatorPanelGeometry.panelWidth, height: 220)
    private static let fallbackVisibleFrame = CGRect(x: 0, y: 0, width: 1280, height: 800)

    private var panelWindow: TranslatorPanelWindow?
    private var savedTopLeft: CGPoint?
    private var lastVisibleTopLeft: CGPoint?
    private var lastVisibleFrame: CGRect?
    private var activeAnchor: TranslatorPanelAnchor?
    private var isPresented = false
    private var isPositioning = false
    private var isSuspendedForSettings = false
    private var lastMeasuredHeight: CGFloat = 220
    private var nextSourceFocusRequestID: UInt = 0
    private let model = TranslatorPanelModel()
    private let dismissalMonitor = PluginPanelDismissalMonitor()
    private let localization: PluginLocalization
    private let displaysProvider: @MainActor () -> [(frame: CGRect, visibleFrame: CGRect)]
    private let presentPanel: (@MainActor (NSPanel) -> Void)?
    private var localeSubscription: AnyCancellable?

    var onAction: ((TranslatorPanelAction) -> Void)?

    var isVisible: Bool {
        if presentPanel != nil {
            return isPresented && panelWindow != nil
        }
        return panelWindow?.isVisible ?? false
    }

    var window: NSWindow? {
        panelWindow
    }

    var currentMaxPanelHeight: CGFloat {
        model.maxPanelHeight
    }

    var currentSourceFocusRequestID: UInt {
        model.sourceFocusRequestID
    }

    init(
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        displaysProvider: (@MainActor () -> [(frame: CGRect, visibleFrame: CGRect)])? = nil,
        presentPanel: (@MainActor (NSPanel) -> Void)? = nil
    ) {
        self.localization = localization
        self.displaysProvider = displaysProvider ?? {
            NSScreen.screens.map { ($0.frame, $0.visibleFrame) }
        }
        self.presentPanel = presentPanel
        super.init()
        localeSubscription = PluginRuntimeLocalization.source.$revision.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.refreshPanelLocalization() }
        }
    }

    func show(
        snapshot: TranslatorPanelSnapshot,
        focusSource: Bool,
        placement: TranslatorPanelPlacement = .standard
    ) {
        isSuspendedForSettings = false
        let wasVisible = isVisible
        model.snapshot = snapshot

        let panel = panelWindow ?? makePanel()
        panelWindow = panel
        refreshPanelLocalization()

        let anchor = resolveAnchor(for: placement, panel: panel, wasVisible: wasVisible)
        activeAnchor = anchor
        updateMaxPanelHeight(anchor.maxHeight)

        applyFrame(height: lastMeasuredHeight, to: panel, anchor: anchor)

        if snapshot.activity != .capturing {
            if !focusSource {
                model.sourceFocusRequestID = 0
                panel.makeFirstResponder(panel)
            }
            isPositioning = true
            if let presentPanel {
                presentPanel(panel)
            } else {
                PluginPanelPresentation.present(panel)
            }
            isPositioning = false
            isPresented = true
            lastVisibleTopLeft = CGPoint(x: panel.frame.minX, y: panel.frame.maxY)
            lastVisibleFrame = anchor.visibleFrame

            if presentPanel == nil {
                startDismissalMonitor(for: panel)
            }
            if focusSource {
                nextSourceFocusRequestID &+= 1
                if nextSourceFocusRequestID == 0 {
                    nextSourceFocusRequestID = 1
                }
                model.sourceFocusRequestID = nextSourceFocusRequestID
            } else {
                model.sourceFocusRequestID = 0
                panel.makeFirstResponder(panel)
            }
        }
    }

    func update(snapshot: TranslatorPanelSnapshot) {
        let previous = model.snapshot
        model.snapshot = snapshot
        announceResultUpdates(from: previous, to: snapshot)
    }

    func close() {
        dismissalMonitor.stop()
        isSuspendedForSettings = false
        model.sourceFocusRequestID = 0
        guard let panelWindow else {
            isPresented = false
            activeAnchor = nil
            return
        }
        if isVisible {
            lastVisibleTopLeft = CGPoint(x: panelWindow.frame.minX, y: panelWindow.frame.maxY)
            lastVisibleFrame = activeAnchor?.visibleFrame ?? visibleFrameForWindow(panelWindow)
        }
        isPresented = false
        activeAnchor = nil
        panelWindow.makeFirstResponder(nil)
        panelWindow.orderOut(nil)
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        guard !isPositioning, let panelWindow, isVisible else { return }
        let draggedTopLeft = CGPoint(x: panelWindow.frame.minX, y: panelWindow.frame.maxY)
        savedTopLeft = draggedTopLeft
        lastVisibleTopLeft = draggedTopLeft
        let visibleFrame = visibleFrameForWindow(panelWindow)
        lastVisibleFrame = visibleFrame
        let draggedAnchor = TranslatorPanelGeometry.topEdgeAnchor(
            topLeft: draggedTopLeft,
            visibleFrame: visibleFrame
        )
        activeAnchor = draggedAnchor
        updateMaxPanelHeight(draggedAnchor.maxHeight)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        isSuspendedForSettings = false
    }

    // MARK: - Window Construction & Sizing

    private func makePanel() -> TranslatorPanelWindow {
        let panel = TranslatorPanelWindow(initialSize: Self.initialSize)
        panel.delegate = self
        panel.onEscape = { [weak self] in
            guard let self else { return }
            self.dispatchAction(TranslatorPanelGeometry.escapeAction(for: self.model.snapshot))
        }
        panel.onCommandReturn = { [weak self] in
            guard let self else { return }
            guard TranslatorPanelPresentation.canSubmitWithShortcut(self.model.snapshot) else { return }
            self.dispatchAction(.submit)
        }

        let container = NSView(frame: panel.contentLayoutRect)
        container.wantsLayer = true
        container.layer?.cornerRadius = PluginPaletteMetrics.surfaceCornerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true

        let rootView = TranslatorPanelHostView(
            model: model,
            localization: localization,
            onContentHeightChange: { [weak self] height in
                self?.fitContentHeight(height)
            },
            onCopyFeedback: { [weak self] in
                self?.announce(self?.localization.string("panel.action.copied", defaultValue: "已复制") ?? "已复制")
            },
            onAction: { [weak self] action in
                self?.dispatchAction(action)
            }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.safeAreaRegions = []
        hostingView.sizingOptions = []
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)

        panel.contentView = container
        return panel
    }

    func fitContentHeight(_ contentHeight: CGFloat) {
        guard contentHeight > 0 else { return }
        lastMeasuredHeight = contentHeight
        guard let panelWindow else { return }

        let anchor: TranslatorPanelAnchor
        if let activeAnchor {
            anchor = activeAnchor
        } else {
            let visibleFrame = visibleFrameForWindow(panelWindow)
            let topLeft = isVisible
                ? CGPoint(x: panelWindow.frame.minX, y: panelWindow.frame.maxY)
                : savedTopLeft
            anchor = TranslatorPanelGeometry.topEdgeAnchor(topLeft: topLeft, visibleFrame: visibleFrame)
            activeAnchor = anchor
        }

        updateMaxPanelHeight(anchor.maxHeight)
        applyFrame(height: contentHeight, to: panelWindow, anchor: anchor)
    }

    private func updateMaxPanelHeight(_ height: CGFloat) {
        if abs(model.maxPanelHeight - height) > 0.5 {
            model.maxPanelHeight = height
        }
    }

    private func applyFrame(height: CGFloat, to panel: NSPanel, anchor: TranslatorPanelAnchor) {
        let targetFrame = TranslatorPanelGeometry.frame(
            for: anchor,
            size: CGSize(width: TranslatorPanelGeometry.panelWidth, height: ceil(height))
        )
        guard abs(targetFrame.minX - panel.frame.minX) > 0.5
            || abs(targetFrame.minY - panel.frame.minY) > 0.5
            || abs(targetFrame.width - panel.frame.width) > 0.5
            || abs(targetFrame.height - panel.frame.height) > 0.5 else {
            return
        }

        isPositioning = true
        panel.setFrame(targetFrame, display: true)
        isPositioning = false
        if isVisible {
            lastVisibleTopLeft = CGPoint(x: targetFrame.minX, y: targetFrame.maxY)
            lastVisibleFrame = anchor.visibleFrame
        }
    }

    private func resolveAnchor(
        for placement: TranslatorPanelPlacement,
        panel: NSPanel,
        wasVisible: Bool
    ) -> TranslatorPanelAnchor {
        switch placement {
        case let .nearPointer(pointer):
            let visibleFrame = displayVisibleFrame(containing: pointer) ?? fallbackVisibleFrame(for: panel)
            return TranslatorPanelGeometry.pointerAnchor(for: pointer, visibleFrame: visibleFrame)

        case .preserveCurrent:
            let preservedTopLeft: CGPoint?
            let visibleFrame: CGRect
            if wasVisible {
                preservedTopLeft = CGPoint(x: panel.frame.minX, y: panel.frame.maxY)
                visibleFrame = activeAnchor?.visibleFrame ?? visibleFrameForWindow(panel)
            } else if let lastVisibleTopLeft {
                preservedTopLeft = lastVisibleTopLeft
                visibleFrame = lastVisibleFrame
                    ?? displayVisibleFrame(containing: CGPoint(x: lastVisibleTopLeft.x + 1, y: lastVisibleTopLeft.y - 1))
                    ?? fallbackVisibleFrame(for: panel)
            } else {
                preservedTopLeft = savedTopLeft
                visibleFrame = visibleFrameForTopLeft(savedTopLeft, panel: panel)
            }
            return TranslatorPanelGeometry.topEdgeAnchor(topLeft: preservedTopLeft, visibleFrame: visibleFrame)

        case .standard:
            let visibleFrame = visibleFrameForTopLeft(savedTopLeft, panel: panel)
            return TranslatorPanelGeometry.topEdgeAnchor(topLeft: savedTopLeft, visibleFrame: visibleFrame)
        }
    }

    private func displayVisibleFrame(containing point: CGPoint) -> CGRect? {
        TranslatorPanelGeometry.displayVisibleFrame(containing: point, displays: displaysProvider())
    }

    private func visibleFrameForTopLeft(_ topLeft: CGPoint?, panel: NSPanel) -> CGRect {
        if let topLeft,
           let matched = displayVisibleFrame(containing: CGPoint(x: topLeft.x + 1, y: topLeft.y - 1)) {
            return matched
        }
        return fallbackVisibleFrame(for: panel)
    }

    private func visibleFrameForWindow(_ panel: NSPanel) -> CGRect {
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        if let matched = displayVisibleFrame(containing: center) {
            return matched
        }
        return fallbackVisibleFrame(for: panel)
    }

    private func fallbackVisibleFrame(for panel: NSPanel) -> CGRect {
        if let firstProvided = displaysProvider().first?.visibleFrame {
            if let screenFrame = panel.screen?.visibleFrame,
               displaysProvider().contains(where: { $0.visibleFrame == screenFrame }) {
                return screenFrame
            }
            return (NSScreen.main?.visibleFrame).flatMap { mainFrame in
                displaysProvider().contains(where: { $0.visibleFrame == mainFrame }) ? mainFrame : nil
            } ?? firstProvided
        }
        return panel.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? Self.fallbackVisibleFrame
    }

    private func startDismissalMonitor(for panel: NSPanel) {
        dismissalMonitor.start(
            for: panel,
            isSuspended: { [weak self] in
                guard let self else { return false }
                return self.model.snapshot.isPinned || self.isSuspendedForSettings
            },
            onDismiss: { [weak self] in
                self?.onAction?(.close)
            }
        )
    }

    private func dispatchAction(_ action: TranslatorPanelAction) {
        if TranslatorPanelGeometry.shouldSuspendDismissal(for: action) {
            isSuspendedForSettings = true
        }
        onAction?(action)
    }

    private func refreshPanelLocalization() {
        guard let panelWindow else { return }
        panelWindow.title = localization.string("metadata.title", defaultValue: "翻译")
        panelWindow.setAccessibilityTitle(panelWindow.title)
    }

    private func announceResultUpdates(
        from previous: TranslatorPanelSnapshot,
        to current: TranslatorPanelSnapshot
    ) {
        guard isVisible else { return }
        let previousPhases = Dictionary(uniqueKeysWithValues: previous.results.map { ($0.id, $0.phase) })
        for row in current.results {
            guard previousPhases[row.id] == .translating else { continue }
            if row.phase == .success {
                announce(localization.format(
                    "panel.accessibility.resultReadyFormat",
                    defaultValue: "%@ 翻译完成",
                    row.providerTitle
                ))
            } else if row.phase == .error {
                announce(localization.format(
                    "panel.accessibility.resultFailedFormat",
                    defaultValue: "%@ 翻译失败",
                    row.providerTitle
                ))
            }
        }
    }

    private func announce(_ message: String) {
        guard let panelWindow, panelWindow.isVisible else { return }
        NSAccessibility.post(
            element: panelWindow,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.low.rawValue,
            ]
        )
    }
}
