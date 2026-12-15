import AppKit
import MacToolsPluginKit
import SwiftUI

private final class MirrorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func sendEvent(_ event: NSEvent) {
        if (delegate as? MirrorPanelController)?.handlePanelEvent(event) == true { return }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { (delegate as? MirrorPanelController)?.escape() }
}

// Keep just the last icon grid per attached display. No AX elements or popup images.
struct MirrorPreview {
    let display: MirrorDisplay
    let snapshot: MirrorSnapshot
    let widths: [String: CGFloat]
    let size: CGSize?

    func matches(_ target: MirrorDisplay, blend: Bool) -> Bool {
        display == target && snapshot.blended == blend && !snapshot.items.isEmpty
    }
}

@MainActor
final class MirrorPanelController: NSObject, ObservableObject, NSWindowDelegate {
    private static let storageKey = "panel-layout.v1"
    private let storage: PluginStorage
    let localization: PluginLocalization
    private let source = MirrorSource()
    private let dismissal = PluginPanelDismissalMonitor()
    private var panel: MirrorPanel?
    private var previews: [CGDirectDisplayID: MirrorPreview] = [:]
    private var earlyClick: (item: MirrorItem, right: Bool, modifiers: NSEvent.ModifierFlags,
                             deadline: ContinuousClock.Instant)?
    private(set) var isPreview = false
    private var refreshTask: Task<Void, Never>?
    private var clickTask: Task<Void, Never>?
    private var menuPresenter: MirrorMenuPresenter?
    private var livePopup: MirrorLivePopup?
    private var cover: MirrorPopupCover?
    private weak var ownedPopover: NSPopover?
    private var externalPopup: CGWindowID?
    private var presentingPopover = false
    private let buttons = NSMapTable<NSString, NSView>.strongToWeakObjects()
    private var display: MirrorDisplay?
    private var anchor: CGPoint?
    private var pointer: CGPoint = .zero
    private var positioning = false
    private var resizing = false
    private var dragStart: (item: MirrorItem, point: CGPoint, targets: [MirrorLayout.DropTarget])?
    weak var gridContent: NSView?
    private weak var gridView: NSView?
    weak var menuView: NSView?
    struct Reorder {
        let id: String
        let point: CGPoint
        let target: MirrorLayout.DropTarget?
        let scrollDirection: Int
    }
    @Published private(set) var reorder: Reorder?
    @Published private(set) var panelSize: CGSize?
    private var moveTask: Task<Void, Never>?
    var permissionsLost: (() -> Void)?

    @Published var layout: MirrorLayout {
        didSet {
            if let data = try? JSONEncoder().encode(layout) { storage.set(data, forKey: Self.storageKey) }
        }
    }
    @Published var editing = false {
        didSet { if editing { cancelReorder() } }
    }
    @Published var hovered: String?
    @Published private(set) var snapshot: MirrorSnapshot?
    @Published private(set) var failure: String?
    @Published private(set) var available = CGSize(width: 600, height: 500)
    private(set) var widths: [String: CGFloat] = [:]

    init(context: PluginRuntimeContext) {
        storage = context.storage
        localization = PluginLocalization(bundle: context.resourceBundle)
        layout = storage.data(forKey: Self.storageKey).flatMap {
            try? JSONDecoder().decode(MirrorLayout.self, from: $0)
        } ?? MirrorLayout()
    }

    private func key(_ screen: NSScreen) -> String {
        guard let id = MirrorDisplay(screen)?.id, let uuid = CGDisplayCreateUUIDFromDisplayID(id) else {
            return screen.localizedName
        }
        return CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String
    }

    func toggle() -> Bool {
        if panel != nil {
            close()
            return true
        }
        pointer = NSEvent.mouseLocation
        let screens = NSScreen.screens
        let pinned = layout.pinned ? screens.first { key($0) == layout.pinnedDisplay } : nil
        guard let screen = pinned ?? screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main,
              let target = MirrorDisplay(screen) else { return false }
        let window = MirrorPanel(contentRect: NSRect(origin: .zero, size: CGSize(width: 240, height: 60)),
                                 styleMask: PluginPanelPresentation.styleMask.union(.resizable),
                                 backing: .buffered, defer: false)
        PluginPanelPresentation.configure(window)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.level = .floating
        window.isMovableByWindowBackground = true
        window.delegate = self
        window.title = localization.string("metadata.title", defaultValue: "菜单栏镜像")
        panel = window
        display = target
        available = screen.visibleFrame.size
        panelSize = layout.size(on: key(screen), available: available)
        anchor = layout.pinned || layout.placement == .last ? layout.positions[key(screen)] : nil
        let cachedSize = restorePreview(on: target)
        // Start the first read while AppKit builds the window contents.
        startRefreshing(target)
        let host = NSHostingView(rootView: MirrorPanelContent(model: self))
        host.sizingOptions = []
        window.contentView = host
        window.minSize = MirrorLayout.minimumSize
        window.maxSize = available
        resize(panelSize ?? cachedSize ?? window.frame.size)
        PluginPanelPresentation.present(window)
        dismissal.start(for: window, isSuspended: { [weak self] in
            self?.layout.pinned == true || self?.resizing == true || self?.dragStart != nil
                || self?.menuPresenter != nil || self?.presentingPopover == true
                || self?.ownedPopover?.isShown == true || self?.externalPopup != nil
        }) { [weak self] in
            self?.close()
        }
        return true
    }

    private func startRefreshing(_ target: MirrorDisplay) {
        refreshTask?.cancel()
        let blend = layout.blendIcons == true
        let initialItems = snapshot?.items ?? []
        refreshTask = Task.detached(priority: .userInitiated) { [weak self, source] in
            var style: Bool? = blend
            var previous = initialItems
            while !Task.isCancelled {
                if let style {
                    do {
                        let next = try await source.snapshot(for: target, blendIcons: style, previous: previous)
                        previous = next.items
                        await self?.show(next, on: target)
                    } catch MirrorSource.Failure.screenshotSelection {
                        // Keep the last verified images during screenshot selection.
                    } catch {
                        previous = []
                        await self?.show(nil, on: target)
                    }
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                style = await self.nextRefreshStyle(on: target)
            }
        }
    }

    // A nil style pauses reading the strip during interaction.
    private func nextRefreshStyle(on target: MirrorDisplay) async -> Bool? {
        guard !Task.isCancelled, display == target, checkPermissions() else { return nil }
        if let popup = externalPopup, !(await source.isPopupVisible(popup)),
           !Task.isCancelled, externalPopup == popup {
            externalPopup = nil
        }
        guard !Task.isCancelled, clickTask == nil, dragStart == nil, !editing || snapshot == nil else { return nil }
        return layout.blendIcons == true
    }

    private func checkPermissions() -> Bool {
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
            invalidate()
            permissionsLost?()
            return false
        }
        return true
    }

    private func show(_ next: MirrorSnapshot?, on target: MirrorDisplay) {
        guard !Task.isCancelled, display == target, checkPermissions(), clickTask == nil, dragStart == nil else { return }
        let intent = earlyClick
        earlyClick = nil
        isPreview = false
        guard var next else {
            snapshot = nil
            failure = localization.string("capture.failed", defaultValue: "无法读取菜单栏，正在重试…")
            return
        }
        layout.stabilizeNames(&next.items, after: snapshot?.items ?? [])
        if next.items != snapshot?.items {
            let liveIDs = Set(next.items.map(\.id))
            widths = widths.filter { liveIDs.contains($0.key) }
            for item in next.items {
                let width = ceil(item.frame.width * 28 / item.frame.height)
                // A changing digit should not rewrap the grid. Fit small
                // variations into the existing slot, but allow real growth.
                if let current = widths[item.id], width + 8 <= current + 4 { continue }
                widths[item.id] = max(36, width + 8)
            }
        }
        snapshot = next
        if failure != nil { failure = nil }
        if let intent, .now < intent.deadline, let live = next.confirmedTarget(intent.item) {
            click(live, right: intent.right, modifiers: intent.modifiers)
        }
    }

    func fitContent(_ size: CGSize) {
        guard !resizing else { return }
        resize(editing ? size : panelSize ?? size)
    }

    func resetSize() {
        guard let screen = panel?.screen else { return }
        if !layout.pinned && layout.placement != .last { anchor = nil }
        layout.remember(nil, on: key(screen))
        panelSize = nil
    }

    private func resize(_ size: CGSize) {
        guard let panel, let display,
              let screen = NSScreen.screens.first(where: { MirrorDisplay($0)?.id == display.id }),
              size.width > 0, size.height > 0 else { return }
        let area = screen.visibleFrame
        let size = CGSize(width: min(area.width, max(size.width, panel.minSize.width)),
                          height: min(area.height, max(size.height, panel.minSize.height)))
        let center = layout.placement == .pointer ? pointer : CGPoint(x: area.midX, y: area.midY)
        let origin = anchor ?? CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2)
        let frame = CGRect(origin: MirrorLayout.position(origin, size: size, in: area), size: size)
        guard frame != panel.frame else { return }
        positioning = true
        panel.setFrame(frame, display: true)
        positioning = false
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        editing ? sender.frame.size : frameSize
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel, !editing else { return }
        moveTask?.cancel()
        resizing = true
    }

    func windowDidResize(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel, !editing,
              !positioning, panel.isVisible, panel.frame.size != panelSize else { return }
        panelSize = panel.frame.size
        if !resizing { saveSize(panel) }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel, resizing else { return }
        resizing = false
        saveSize(panel)
    }

    private func saveSize(_ panel: NSPanel) {
        guard let screen = panel.screen else { return }
        let size = panel.frame.size
        updateScreen(screen)
        anchor = panel.frame.origin
        panelSize = size
        layout.remember(size, on: key(screen))
        resize(size)
        if layout.pinned || layout.placement == .last { rememberPosition() }
    }

    func windowDidMove(_ notification: Notification) {
        guard !positioning, !resizing, let panel, panel.isVisible else { return }
        moveTask?.cancel()
        moveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self, let panel = self.panel, let screen = panel.screen else { return }
            self.updateScreen(screen)
            let size = self.editing ? panel.frame.size : self.panelSize ?? panel.frame.size
            self.anchor = MirrorLayout.position(panel.frame.origin, size: size, in: screen.visibleFrame, snap: 14)
            self.resize(size)
            self.rememberPosition()
        }
    }

    func refreshTopology() {
        defer {
            let connected = NSScreen.screens.compactMap { MirrorDisplay($0) }
            previews = previews.filter { connected.contains($0.value.display) }
        }
        guard let panel else { return }
        guard let screen = panel.screen ?? NSScreen.main else { invalidate(); return }
        updateScreen(screen)
        resize(editing ? panel.frame.size : panelSize ?? panel.frame.size)
    }

    private func updateScreen(_ screen: NSScreen) {
        guard let target = MirrorDisplay(screen) else { return }
        let changed = available != screen.visibleFrame.size
        available = screen.visibleFrame.size
        if target != display || changed {
            cancelReorder()
            positioning = true
            panel?.maxSize = available
            positioning = false
            panelSize = layout.size(on: key(screen), available: available)
        }
        if target != display {
            menuPresenter?.cancel()
            livePopup?.end()
            livePopup = nil
            cover?.clear()
            cover = nil
            clickTask?.cancel()
            clickTask = nil
            presentingPopover = false
            externalPopup = nil
            ownedPopover?.performClose(nil)
            ownedPopover = nil
            savePreview()
            display = target
            _ = restorePreview(on: target)
            startRefreshing(target)
        }
    }

    private func rememberPosition() {
        guard let panel, let screen = panel.screen else { return }
        let id = key(screen)
        layout.positions[id] = panel.frame.origin
        if layout.pinned { layout.pinnedDisplay = id }
    }

    func pin() {
        layout.pinned.toggle()
        anchor = panel?.frame.origin
        rememberPosition()
    }

    func register(_ view: NSView, for id: String) {
        buttons.setObject(view, forKey: id as NSString)
    }

    var gridSize: CGSize? {
        guard !editing, let customSize = panelSize else { return nil }
        return CGSize(width: max(68, customSize.width - 24), height: max(38, customSize.height - 24))
    }
    var menuWidth: CGFloat { editing ? 0 : 62 }
    private var maxLine: CGFloat { max(68, available.width - 24) }
    var maxHeight: CGFloat {
        editing ? max(42, (available.height - 240) / 2) : available.height - 50
    }

    var editorWidth: CGFloat { min(maxLine, max(490, widths.values.max() ?? 0) + 20) }

    func gridLayout(_ group: [MirrorItem]) -> MirrorLayout.Grid {
        let widths = group.map { self.widths[$0.id] ?? 36 }
        let widest = max(widths.max() ?? 36, (widths.first ?? 36) + menuWidth)
        let limit = editing ? editorWidth - 16 : layout.lineLimit(available: maxLine, widest: widest)
        return layout.grid(widths: widths, viewport: gridSize, limit: limit,
                           menuWidth: menuWidth, maxHeight: maxHeight)
    }

    func registerGrid(_ view: NSView) {
        gridView = view
    }

    private func cancelReorder() {
        dragStart = nil
        reorder = nil
    }

    private func overMenu(_ point: CGPoint) -> Bool {
        guard let menuView, menuView.window === panel else { return false }
        return menuView.convert(menuView.bounds, to: nil).contains(point)
    }

    // Empty space moves the window. Command-drag on a visible item stays
    // local to Mirror, without entering the system drag pasteboard.
    fileprivate func handlePanelEvent(_ event: NSEvent) -> Bool {
        guard let panel, panel.isVisible, !editing, clickTask == nil, let snapshot else { return false }
        if event.type == .keyDown, event.keyCode == 53, dragStart != nil {
            cancelReorder()
            return true
        }
        guard event.type == .leftMouseDown || event.type == .leftMouseDragged || event.type == .leftMouseUp
        else { return false }
        let point = event.locationInWindow
        if event.type == .leftMouseDown {
            if dragStart != nil { cancelReorder() }
            guard !event.modifierFlags.contains(.control), !overMenu(point),
                  let gridView, gridView.window === panel else { return false }
            let area = gridView.convert(gridView.bounds, to: nil)
            guard area.contains(point) else { return false }
            let hit = snapshot.items.first { item in
                guard !layout.hidden.contains(item.id), let view = buttons.object(forKey: item.id as NSString),
                      view.window === panel else { return false }
                return view.convert(view.bounds, to: nil).contains(point)
            }
            guard let item = hit else {
                // Keep the scroll indicator draggable too.
                guard point.x < area.maxX - NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle),
                      !event.modifierFlags.contains(.command) else { return false }
                panel.performDrag(with: event)
                return true
            }
            guard event.modifierFlags.contains(.command) else { return false }
            guard !isPreview, !snapshot.unconfirmed.contains(item.id) else { return true }
            let shown = layout.sorted(snapshot.items).filter { !layout.hidden.contains($0.id) }
            let targets = MirrorLayout.targets(for: item.id, in: shown, viewport: area.size, grid: gridLayout)
            dragStart = (item, point, targets)
            return true
        }
        guard let start = dragStart else { return false }
        let released = event.type == .leftMouseUp
        defer { if released { cancelReorder() } }
        if reorder == nil, hypot(point.x - start.point.x, point.y - start.point.y) < 4 {
            if released { click(start.item, right: false, modifiers: event.modifierFlags.union(.command)) }
            return true
        }

        guard let gridView, gridView.window === panel else { return true }
        let drag = dragLocation(start.item.id, point: point, in: panel, grid: gridView)
        if released {
            if let insertion = drag.target?.insertion { layout.reorder(start.item.id, to: insertion, items: snapshot.items) }
            hovered = nil
        } else {
            reorder = drag
        }
        return true
    }

    private func dragCells(in panel: NSPanel) -> [(id: String, frame: CGRect)] {
        (snapshot?.items ?? []).compactMap { item in
            guard !layout.hidden.contains(item.id), let view = buttons.object(forKey: item.id as NSString),
                  view.window === panel else { return nil }
            return (item.id, view.convert(view.bounds, to: nil))
        }
    }

    private func dragLocation(_ id: String, point: CGPoint, in panel: NSPanel, grid: NSView) -> Reorder {
        let area = grid.convert(grid.bounds, to: nil)
        let inside = area.contains(point) && !overMenu(point)
        var target: MirrorLayout.DropTarget?
        if inside, let gridContent, gridContent.window === panel, let dragStart {
            let content = gridContent.convert(gridContent.bounds, to: nil)
            let cursor = CGPoint(x: point.x - content.minX, y: content.maxY - point.y)
            let visible = CGRect(x: 0, y: content.maxY - area.maxY, width: area.width, height: area.height)
            target = dragStart.targets.lazy.filter { $0.gap.intersects(visible) }
                .min { $0.distance(to: cursor) < $1.distance(to: cursor) }
        }
        let direction = !inside ? 0 : point.y > area.maxY - 12 ? -1 : point.y < area.minY + 12 ? 1 : 0
        return Reorder(id: id, point: CGPoint(x: point.x, y: panel.frame.height - point.y),
                       target: target, scrollDirection: direction)
    }

    func refreshDragTarget() {
        guard let panel, let gridView, let drag = reorder else { return }
        let point = CGPoint(x: drag.point.x, y: panel.frame.height - drag.point.y)
        reorder = dragLocation(drag.id, point: point, in: panel, grid: gridView)
    }

    func nextDragRow(direction: Int) -> String? {
        guard let panel, let gridView, reorder?.scrollDirection == direction else { return nil }
        let area = gridView.convert(gridView.bounds, to: nil)
        let cells = dragCells(in: panel)
        if direction < 0 {
            return cells.filter { $0.frame.maxY > area.maxY + 1 }.min { $0.frame.maxY < $1.frame.maxY }?.id
        }
        return cells.filter { $0.frame.minY < area.minY - 1 }.max { $0.frame.minY < $1.frame.minY }?.id
    }

    func click(_ item: MirrorItem, right: Bool, modifiers: NSEvent.ModifierFlags) {
        guard !editing, let display, clickTask == nil, panel?.isVisible == true,
              !layout.hidden.contains(item.id), let item = snapshot?.confirmedTarget(item) else { return }
        // Never send input using cached geometry, even to a local menu.
        // A quick click can follow the first live scan, never a later retry.
        if isPreview {
            earlyClick = (item, right, modifiers, .now + .milliseconds(500))
            return
        }
        let prefersVisual = NSApp.currentEvent?.type != .keyDown && !NSWorkspace.shared.isVoiceOverEnabled
        let flags = CGEventFlags(rawValue: UInt64(modifiers.rawValue))
        let useMenu = modifiers.intersection([.option, .shift, .command]).isEmpty
        clickTask = Task { [weak self, source] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.clickTask = nil } }
            if item.pressRoute(on: display.id, right: right, preferPress: useMenu) == .mainActor {
                guard await source.validatedTarget(item, on: display) != nil,
                      !Task.isCancelled, !self.editing, self.display == display,
                      let view = self.buttons.object(forKey: item.id as NSString),
                      let window = view.window, window === self.panel, window.isVisible else { return }
                self.presentingPopover = true
                let (handled, popover) = MirrorOwnedPress().perform(item, on: display, from: view)
                guard !Task.isCancelled else { return }
                self.presentingPopover = false
                self.ownedPopover = popover
                if !handled { NSSound.beep() }
                else if popover == nil && !self.layout.pinned { self.close() }
                return
            }
            var preferPress = useMenu
            if useMenu, let menu = await source.menu(for: item, on: display,
                                                      preferLocal: self.layout.preferLocalMenus ?? true) {
                guard !Task.isCancelled, !self.editing, self.display == display,
                      let view = self.buttons.object(forKey: item.id as NSString),
                      let window = view.window, window === self.panel, window.isVisible else {
                    await source.discardMenu(menu.id)
                    return
                }
                let presenter = MirrorMenuPresenter()
                self.menuPresenter = presenter
                let original = self.localization.string("originalMenu", defaultValue: "打开原始菜单")
                let controls = self.localization.string("popupControls", defaultValue: "镜像弹窗控件")
                let help = self.localization.string("popupControlsHelp", defaultValue: "实时显示原始弹窗后方的画面。按 Esc 退出。")
                let anchor = MirrorAnchor(view: view, display: display)
                let fits = menu.popupHint.map { anchor?.panel.intersects($0.region) == false } ?? false
                let choice = presenter.present(menu, from: view, originalTitle: original,
                                               controlsTitle: fits ? controls : nil, controlsHelp: help)
                if self.menuPresenter === presenter { self.menuPresenter = nil }
                if case let .command(key) = choice, !Task.isCancelled {
                    let performed = await source.perform(key, in: menu.id)
                    guard !Task.isCancelled else { return }
                    if !performed { NSSound.beep() }
                    else if !self.layout.pinned { self.close() }
                    return
                }
                await source.discardMenu(menu.id)
                if case .popupControls = choice, let hint = menu.popupHint, !Task.isCancelled {
                    self.presentingPopover = true
                    defer { if !Task.isCancelled { self.presentingPopover = false } }
                    // Let the tracking menu fade before capturing the background.
                    try? await Task.sleep(for: .milliseconds(130))
                    let live = prefersVisual && self.layout.hideOriginalPopup == true
                    if !(await self.showControls(hint, item: item, display: display, view: view, live: live)),
                       !Task.isCancelled { NSSound.beep() }
                    return
                }
                guard case .original = choice, !Task.isCancelled else { return }
                preferPress = false
            }
            guard !Task.isCancelled, !self.editing, self.display == display, self.panel?.isVisible == true else { return }
            let view = self.buttons.object(forKey: item.id as NSString)
            let anchor = preferPress && !right && view?.window === self.panel
                ? view.flatMap { MirrorAnchor(view: $0, display: display) } : nil
            self.externalPopup = nil
            self.presentingPopover = anchor != nil
            let hideOriginal = prefersVisual && anchor != nil && self.layout.hideOriginalPopup == true
            if hideOriginal, let view, let hint = await source.popupHint(for: item, on: display),
               await self.showControls(hint, item: item, display: display, view: view, live: true) {
                return
            }
            guard !Task.isCancelled, self.panel?.isVisible == true else { return }
            guard !self.editing, self.display == display else {
                self.presentingPopover = false
                return
            }
            let result = await source.click(item, on: display, right: right, modifiers: flags,
                                            preferPress: preferPress, anchor: anchor)
            if let presentation = result.popup, let menu = presentation.menu {
                guard !Task.isCancelled, !self.editing, self.display == display,
                      let view, let window = view.window, window === self.panel, window.isVisible else {
                    await source.discardMenu(menu.id)
                    return
                }
                if #available(macOS 27, *), prefersVisual, let anchor, let panel = self.panel {
                    if hideOriginal, let (hint, image) = await source.openBackdrop(menu.id),
                       !Task.isCancelled, panel === self.panel,
                       let cover = self.makeCover(hint, image: image, display: display, anchor: anchor, live: true) {
                        await self.presentCoveredCopy(menu, item: item, display: display, anchor: anchor,
                                                      panel: panel, cover: cover, window: presentation.id)
                        return
                    }
                    let shown = await self.presentCopy(menu, item: item, display: display, anchor: anchor,
                                                       panel: panel, cover: nil)
                    let visible = await source.isPopupVisible(presentation.id)
                    if shown || Task.isCancelled || panel !== self.panel || !visible {
                        await source.discardMenu(menu.id)
                        if !Task.isCancelled { self.presentingPopover = false }
                        return
                    }
                }
                let presenter = MirrorMenuPresenter()
                self.menuPresenter = presenter
                // The original dialog is already open. Never press the status item again.
                let choice = presenter.present(menu, from: view, originalTitle: nil)
                if self.menuPresenter === presenter { self.menuPresenter = nil }
                if case let .command(key) = choice, !Task.isCancelled {
                    let performed = await source.perform(key, in: menu.id)
                    if !performed && !Task.isCancelled { NSSound.beep() }
                } else {
                    await source.discardMenu(menu.id)
                }
            }
            guard !Task.isCancelled else { return }
            self.externalPopup = result.popup?.id
            self.presentingPopover = false
            if !result.posted { NSSound.beep() }
            else if self.externalPopup == nil && !self.layout.pinned { self.close() }
        }
    }

    private func makeCover(_ hint: MirrorPopupHint, image: CGImage, display: MirrorDisplay,
                           anchor: MirrorAnchor, live: Bool) -> MirrorPopupCover? {
        if live {
            let map = MirrorPopupMap(window: hint.window, controls: [])
            guard map.placement(at: anchor, avoiding: hint.region) != nil else { return nil }
        }
        return MirrorPopupCover(hint: hint, image: image, display: display, anchor: anchor) { [weak self] in
            self?.livePopup?.end()
            self?.menuPresenter?.cancel()
        }
    }

    @available(macOS 27, *)
    private func presentCopy(_ menu: MirrorMenu, item: MirrorItem, display: MirrorDisplay,
                             anchor: MirrorAnchor, panel: NSPanel, cover: MirrorPopupCover?) async -> Bool {
        guard !Task.isCancelled, panel === self.panel, panel.isVisible else { return false }
        let popup = MirrorLivePopup(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
        livePopup = popup
        defer { if livePopup === popup { livePopup = nil } }
        return await popup.present(menu.id, source: source, item: item, display: display,
                                   anchor: anchor, host: panel, avoiding: cover?.region)
    }

    @available(macOS 27, *)
    private func presentCoveredCopy(_ menu: MirrorMenu, item: MirrorItem, display: MirrorDisplay,
                                    anchor: MirrorAnchor, panel: NSPanel, cover: MirrorPopupCover,
                                    window: CGWindowID) async {
        self.cover = cover
        defer {
            cover.clear()
            if self.cover === cover { self.cover = nil }
            if !Task.isCancelled { presentingPopover = false }
        }
        guard await cover.track(window, pid: item.pid, dismiss: { [weak self] in self?.livePopup?.end() }) else {
            // Leave the already-open original available if the backdrop cannot start.
            await source.discardMenu(menu.id)
            return
        }
        let shown = await presentCopy(menu, item: item, display: display, anchor: anchor, panel: panel, cover: cover)
        cover.stopTracking()
        if shown || Task.isCancelled {
            // Keep the cover until the source has finished dismissing.
            _ = await source.finishPopupControls(menu.id, command: nil)
        } else {
            // Capture or input failed. Reveal the existing window without a second press.
            await source.discardMenu(menu.id)
        }
    }

    // A false result means no press was attempted. Callers may still use the
    // ordinary route when a cover would overlap Mirror or capture is unavailable.
    private func showControls(_ hint: MirrorPopupHint, item: MirrorItem, display: MirrorDisplay,
                              view: NSView, live: Bool) async -> Bool {
        guard !Task.isCancelled, self.display == display,
              let image = await source.backdrop(for: hint, item: item, on: display),
              !Task.isCancelled, !editing, let panel, view.window === panel, panel.isVisible,
              let anchor = MirrorAnchor(view: view, display: display),
              let cover = makeCover(hint, image: image, display: display, anchor: anchor, live: live)
        else { return false }
        presentingPopover = true
        self.cover = cover
        defer {
            if self.cover === cover {
                cover.clear()
                self.cover = nil
            }
            if !Task.isCancelled { presentingPopover = false }
        }
        guard let menu = await source.showPopupControls(hint, item: item, on: display) else {
            if !Task.isCancelled { NSSound.beep() }
            return true
        }
        if #available(macOS 27, *), live, cover.isVisible {
            await presentCoveredCopy(menu, item: item, display: display, anchor: anchor, panel: panel,
                                     cover: cover, window: hint.window.id)
            return true
        }
        var command: UUID?
        if !Task.isCancelled, !editing, view.window === panel, cover.isVisible {
            let presenter = MirrorMenuPresenter()
            guard await cover.track(hint.window.id, pid: item.pid, dismiss: { [weak presenter] in presenter?.cancel() }),
                  !editing, view.window === panel, panel.isVisible else {
                await source.discardMenu(menu.id)
                return true
            }
            menuPresenter = presenter
            let choice = presenter.present(menu, from: view, originalTitle: nil, avoiding: cover.frame)
            cover.stopTracking()
            if menuPresenter === presenter { menuPresenter = nil }
            if case let .command(key) = choice, !Task.isCancelled { command = key }
        }
        let done = await source.finishPopupControls(menu.id, command: command)
        guard !Task.isCancelled else { return true }
        if !done { NSSound.beep() }
        else if command != nil && !layout.pinned { close() }
        return true
    }

    func escape() {
        if dragStart != nil { cancelReorder() }
        else if let livePopup, cover != nil { livePopup.end() }
        else if editing { editing = false }
        else { close() }
    }

    // While open, the live snapshot takes the place of the stored preview.
    // Closing during the initial read simply returns the same grid to the cache.
    private func restorePreview(on target: MirrorDisplay) -> CGSize? {
        earlyClick = nil
        guard let preview = previews.removeValue(forKey: target.id),
              preview.matches(target, blend: layout.blendIcons == true) else {
            isPreview = false
            widths = [:]
            snapshot = nil
            return nil
        }
        isPreview = true
        widths = preview.widths
        snapshot = preview.snapshot
        return preview.size
    }

    private func savePreview() {
        guard let display, let snapshot, !snapshot.items.isEmpty,
              snapshot.blended == (layout.blendIcons == true) else { return }
        previews[display.id] = MirrorPreview(display: display, snapshot: snapshot, widths: widths,
                                             size: editing ? nil : panel?.frame.size)
    }

    func invalidate() {
        close()
        previews.removeAll()
    }

    func close() {
        earlyClick = nil
        savePreview()
        isPreview = false
        menuPresenter?.cancel()
        menuPresenter = nil
        livePopup?.end()
        livePopup = nil
        cover?.clear()
        cover = nil
        cancelReorder()
        gridView = nil
        gridContent = nil
        menuView = nil
        resizing = false
        buttons.removeAllObjects()
        refreshTask?.cancel()
        refreshTask = nil
        moveTask?.cancel()
        moveTask = nil
        clickTask?.cancel()
        clickTask = nil
        dismissal.stop()
        presentingPopover = false
        externalPopup = nil
        ownedPopover?.performClose(nil)
        ownedPopover = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        panelSize = nil
        display = nil
        anchor = nil
        snapshot = nil
        widths = [:]
        failure = nil
        editing = false
        hovered = nil
    }
}
