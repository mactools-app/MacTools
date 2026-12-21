import AppKit
import Combine
import Foundation
import MacToolsPluginKit
import SwiftUI

/// Drives the page-management sheet from a non-view context (the plugin).
@MainActor
final class WebMaskPageManagementPresentation: ObservableObject {
    @Published var isPresented = false

    func open() {
        isPresented = true
    }

    func close() {
        isPresented = false
    }
}

/// Page management sheet: add, remove and reorder mask pages.
///
/// The host's settings form has no push navigation, so the page list is
/// presented as a sheet instead. It forwards the settings context's locale and
/// layout direction so RTL languages render correctly.
@MainActor
struct WebMaskPageManagementView: View {
    @ObservedObject private var bridge: WebMaskPageManagementBridge
    @ObservedObject private var runtimeLocale = PluginRuntimeLocalization.source
    /// Closes the hosting window. The view is not inside a sheet, so the
    /// environment's `dismiss` action does nothing here.
    private let onClose: () -> Void

    init(plugin: WebWallpaperPlugin, onClose: @escaping () -> Void) {
        self.bridge = WebMaskPageManagementBridge(plugin: plugin)
        self.onClose = onClose
    }

    var body: some View {
        let locale = runtimeLocale.locale
        let direction: LayoutDirection = locale.language.characterDirection == .rightToLeft
            ? .rightToLeft
            : .leftToRight
        return content
            .environment(\.locale, locale)
            .environment(\.layoutDirection, direction)
    }

    private var content: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if bridge.pages.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(bridge.pages) { page in
                        row(for: page)
                    }
                    .onMove { source, destination in
                        bridge.move(from: source, to: destination)
                    }
                    .onDelete { offsets in
                        bridge.remove(at: offsets)
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(minWidth: 460, minHeight: 360)
    }

    private var header: some View {
        HStack {
            Text(bridge.title)
                .font(.headline)
            Spacer()
            Button(bridge.addLocalTitle) {
                bridge.addLocalFile()
            }
            .keyboardShortcut("o", modifiers: .command)
            Button(bridge.addRemoteTitle) {
                bridge.addRemoteURL()
            }
            Button(bridge.doneTitle) {
                onClose()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding()
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.on.rectangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(bridge.emptyTitle)
                .font(.headline)
            Text(bridge.emptyHelp)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button(bridge.addLocalTitle) {
                    bridge.addLocalFile()
                }
                .buttonStyle(.borderedProminent)
                Button(bridge.addRemoteTitle) {
                    bridge.addRemoteURL()
                }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func row(for page: WebMaskPage) -> some View {
        HStack(spacing: 12) {
            Image(systemName: page.sourceKind == .localFile ? "doc.text" : "link")
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(page.displayTitle)
                    .font(.body)
                Text(bridge.subtitle(for: page))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { page.isEnabled },
                set: { bridge.setEnabled($0, for: page.id) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)

            Menu {
                Button(bridge.bringToFrontTitle) {
                    bridge.reorder(page.id, to: .end)
                }
                Button(bridge.sendToBackTitle) {
                    bridge.reorder(page.id, to: .front)
                }
                Divider()
                Button(bridge.deleteTitle, role: .destructive) {
                    bridge.remove(id: page.id)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 2)
    }
}

/// Drives the page management sheet from the plugin's persisted configuration.
@MainActor
final class WebMaskPageManagementBridge: ObservableObject {
    @Published private(set) var pages: [WebMaskPage] = []

    private weak var plugin: WebWallpaperPlugin?
    private let fileSelecting: WebMaskFileSelecting

    init(plugin: WebWallpaperPlugin, fileSelecting: WebMaskFileSelecting? = nil) {
        self.plugin = plugin
        self.fileSelecting = fileSelecting ?? WebMaskFileSelector(localization: plugin.localization)
        self.pages = plugin.pages
    }

    func refresh() {
        pages = plugin?.pages ?? []
    }

    func addLocalFile() {
        guard let url = fileSelecting.selectLocalFile() else { return }
        let page = WebMaskPage(
            name: url.lastPathComponent,
            sourceKind: .localFile,
            localPath: url.path
        )
        plugin?.addPage(page)
        refresh()
    }

    func addRemoteURL() {
        let prompt = plugin?.localization.string(
            "settings.pages.addRemote",
            defaultValue: "输入远程 URL"
        ) ?? "输入远程 URL"
        guard let value = fileSelecting.promptForText(prompt) else { return }
        let page = WebMaskPage(
            name: displayName(for: value),
            sourceKind: .remoteURL,
            remoteURL: value
        )
        plugin?.addPage(page)
        refresh()
    }

    func remove(at offsets: IndexSet) {
        for index in offsets {
            guard pages.indices.contains(index) else { continue }
            plugin?.removePage(id: pages[index].id)
        }
        refresh()
    }

    func remove(id: UUID) {
        plugin?.removePage(id: id)
        refresh()
    }

    func move(from source: IndexSet, to destination: Int) {
        plugin?.movePage(from: source, to: destination)
        refresh()
    }

    func setEnabled(_ isEnabled: Bool, for id: UUID) {
        plugin?.setPageEnabled(id: id, isEnabled: isEnabled)
        refresh()
    }

    func reorder(_ id: UUID, to destination: MoveDestination) {
        plugin?.reorderPage(id: id, to: destination)
        refresh()
    }

    func subtitle(for page: WebMaskPage) -> String {
        if let url = page.resolvedURL {
            return url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent
        }
        return plugin?.localization.string(
            "settings.page.invalidSource",
            defaultValue: "来源无效"
        ) ?? "来源无效"
    }

    private func displayName(for urlString: String) -> String {
        guard let host = URL(string: urlString)?.host, !host.isEmpty else {
            return plugin?.localization.string(
                "settings.page.untitled",
                defaultValue: "未命名页面"
            ) ?? "未命名页面"
        }
        return host
    }

    // MARK: - Labels

    var title: String {
        plugin?.localization.string("settings.pages.manage", defaultValue: "管理页面")
            ?? "管理页面"
    }
    var doneTitle: String {
        plugin?.localization.string("common.done", defaultValue: "完成") ?? "完成"
    }
    var addLocalTitle: String {
        plugin?.localization.string(
            "settings.pages.addLocal",
            defaultValue: "添加本地 HTML 文件…"
        ) ?? "添加本地 HTML 文件…"
    }
    var addRemoteTitle: String {
        plugin?.localization.string(
            "settings.pages.addRemote",
            defaultValue: "添加远程网页…"
        ) ?? "添加远程网页…"
    }
    var emptyTitle: String {
        plugin?.localization.string(
            "settings.pages.empty.title",
            defaultValue: "还没有遮罩页面"
        ) ?? "还没有遮罩页面"
    }
    var emptyHelp: String {
        plugin?.localization.string(
            "settings.pages.empty.help",
            defaultValue: "添加一个本地 HTML 文件或远程网页，它会作为桌面层的一个遮罩显示。"
        ) ?? "添加一个本地 HTML 文件或远程网页，它会作为桌面层的一个遮罩显示。"
    }
    var bringToFrontTitle: String {
        plugin?.localization.string(
            "context.bringToFront",
            defaultValue: "移到最前"
        ) ?? "移到最前"
    }
    var sendToBackTitle: String {
        plugin?.localization.string(
            "context.sendToBack",
            defaultValue: "移到最后"
        ) ?? "移到最后"
    }
    var deleteTitle: String {
        plugin?.localization.string("common.delete", defaultValue: "删除") ?? "删除"
    }
}

/// Presents the page-management UI in a plugin-owned window.
///
/// The settings form has no push navigation, and attaching a `.sheet` to a
/// throwaway view inside `form(sections:)` silently did nothing — the flag was
/// set but nothing was observing it, so "Manage Pages" never appeared and pages
/// could not be deleted afterwards. A real window is hosted instead.
@MainActor
final class WebMaskPageManagementPresenter {
    private var hostingController: NSHostingController<WebMaskPageManagementView>?
    private var window: NSWindow?
    private var localeCancellable: AnyCancellable?
    private weak var plugin: WebWallpaperPlugin?

    /// Whether the management window is currently on screen.
    var isPresented: Bool { window?.isVisible ?? false }

    func present(plugin: WebWallpaperPlugin) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        self.plugin = plugin

        let rootView = WebMaskPageManagementView(plugin: plugin) { [weak self] in
            self?.dismiss()
        }
        let controller = NSHostingController(rootView: rootView)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = plugin.localization.string(
            "settings.pages.manage",
            defaultValue: "管理页面"
        )
        panel.contentView = controller.view
        panel.isReleasedWhenClosed = false
        panel.center()
        PluginPresentationSafety.prepareForWindowOrdering(panel)
        panel.makeKeyAndOrderFront(nil)

        hostingController = controller
        window = panel
        localeCancellable = PluginRuntimeLocalization.source.$revision
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateWindowTitle()
                }
            }
    }

    private func updateWindowTitle() {
        guard let plugin, let window else { return }
        window.title = plugin.localization.string(
            "settings.pages.manage",
            defaultValue: "管理页面"
        )
    }

    func dismiss() {
        localeCancellable?.cancel()
        localeCancellable = nil
        window?.orderOut(nil)
        window = nil
        hostingController = nil
        plugin = nil
    }
}
