import AppKit
import MacToolsPluginKit
import SwiftUI

/// Keep the file chooser focused when a user copies the path.
@MainActor
final class PermissionPickerGuide: NSPanel {
    private var tracking: Task<Void, Never>?
    private var anchor: CGRect?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(kind: HostPermissionKind, picker: PermissionSettingsPicker) {
        super.init(
            contentRect: .zero,
            styleMask: PluginPanelPresentation.styleMask,
            backing: .buffered,
            defer: false
        )
        PluginPanelPresentation.configure(self)
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        level = .floating
        hasShadow = true
        title = permissionTitle(for: kind)
        let guide = PermissionPickerGuideView(
            kind: kind,
            picker: picker,
            dismiss: { [weak self] in self?.close() }
        )
        let locale = PluginRuntimeLocalization.locale
        let hosting = NSHostingView(rootView: guide
            .environment(\.locale, locale)
            .environment(\.layoutDirection, locale.language.characterDirection == .rightToLeft ? .rightToLeft : .leftToRight)
        )
        contentView = hosting
        setContentSize(hosting.fittingSize)
    }

    func followSettings() {
        tracking?.cancel()
        tracking = Task { [weak self] in
            // Settings may still be launching. Stop polling when its window
            // disappears or the user leaves this permission flow.
            let deadline = ContinuousClock.now + .seconds(8)
            while !Task.isCancelled, let self {
                let front = NSWorkspace.shared.frontmostApplication
                if front?.bundleIdentifier == "com.apple.systempreferences",
                   let pid = front?.processIdentifier, let frame = Self.settingsFrame(pid: pid) {
                    attach(to: frame)
                } else if isVisible {
                    // The system can hand focus to a sheet while adding an app.
                    switch front?.bundleIdentifier {
                    case "com.apple.appkit.xpc.openAndSavePanelService", "com.apple.SecurityAgent": break
                    default: return close()
                    }
                } else if ContinuousClock.now >= deadline {
                    break
                }
                try? await Task.sleep(for: isVisible ? .milliseconds(350) : .milliseconds(150))
            }
            if !Task.isCancelled { self?.close() }
        }
    }

    override func close() {
        tracking?.cancel()
        tracking = nil
        super.close()
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    private func attach(to frame: CGRect) {
        guard frame != anchor else { return }
        anchor = frame
        let screen = NSScreen.screens.max {
            frame.intersection($0.frame).area < frame.intersection($1.frame).area
        }
        guard let screen else { return }
        setFrameOrigin(Self.origin(for: self.frame.size, beside: frame, visible: screen.visibleFrame))
        if !isVisible {
            PluginPresentationSafety.prepareForWindowOrdering(self)
            orderFrontRegardless()
        }
    }

    /// Bounds only. Never request Accessibility or Screen Recording to show a guide.
    private static func settingsFrame(pid: pid_t) -> CGRect? {
        guard let top = NSScreen.screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let frames = windows.compactMap { info -> CGRect? in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  var rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty else { return nil }
            rect.origin.y = top - rect.maxY
            return rect
        }
        return frames.max { $0.area < $1.area }
    }

    static func origin(for size: CGSize, beside pane: CGRect, visible: CGRect) -> CGPoint {
        let gap: CGFloat = 12
        let space = visible.insetBy(dx: gap, dy: gap)
        let x = max(space.minX, min(pane.midX - size.width / 2, space.maxX - size.width))
        let y = max(space.minY, min(pane.maxY - size.height, space.maxY - size.height))
        if pane.maxX + gap + size.width <= space.maxX {
            return CGPoint(x: pane.maxX + gap, y: y)
        }
        if pane.minX - gap - size.width >= space.minX {
            return CGPoint(x: pane.minX - gap - size.width, y: y)
        }
        if pane.minY - gap - size.height >= space.minY {
            return CGPoint(x: x, y: pane.minY - gap - size.height)
        }
        if pane.maxY + gap + size.height <= space.maxY {
            return CGPoint(x: x, y: pane.maxY + gap)
        }
        // On compact screens overlap the sidebar before the permission list.
        return CGPoint(x: space.minX, y: y)
    }

    @discardableResult
    static func copyPath(_ url: URL = Bundle.main.bundleURL, to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(url.path, forType: .string)
    }
}

private extension CGRect {
    var area: CGFloat { width * height }
}

private struct PermissionPickerGuideView: View {
    let kind: HostPermissionKind
    let picker: PermissionSettingsPicker
    let dismiss: () -> Void
    @State private var copyResult: Bool?
    @State private var copyCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: PluginPaletteMetrics.contentSpacing) {
            Label(permissionTitle(for: kind), systemImage: permissionSystemImage(for: kind))
                .font(PluginSettingsTheme.Typography.sectionTitle)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(picker.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: PluginPaletteMetrics.searchContentSpacing) {
                    Image(systemName: "\(index + 1).circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .imageScale(.large)
                        .accessibilityLabel(Text("\(index + 1)"))
                    Text(step)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(PluginSettingsTheme.Typography.rowTitle)
                .accessibilityElement(children: .combine)
            }
            Divider()
            Text(AppL10n.settings(
                "permissions.guide.pathHint",
                defaultValue: "找不到 App？在文件选取窗口中按 ⇧⌘G，粘贴 App 路径并按回车键。"
            ))
            .font(PluginSettingsTheme.Typography.rowDescription)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button {
                    copyResult = PermissionPickerGuide.copyPath()
                    copyCount += 1
                } label: {
                    Label(copyTitle, systemImage: copySymbol)
                }
                .accessibilityIdentifier("permissions.guide.copyPath")
                .task(id: copyCount) {
                    guard copyCount > 0 else { return }
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { copyResult = nil }
                }
                Spacer()
                Button(FeatureL10n.string("完成"), action: dismiss)
                    .accessibilityIdentifier("permissions.guide.done")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(PluginPaletteMetrics.contentPadding)
        .frame(width: 352, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            PluginPaletteSurface(reducesTransparency: false)
        }
    }

    private var copyTitle: String {
        switch copyResult {
        case true: FeatureL10n.string("已复制")
        case false: AppL10n.settings("permissions.guide.copyFailed", defaultValue: "复制失败")
        case nil: AppL10n.settings("permissions.guide.copyPath", defaultValue: "复制 App 路径")
        }
    }

    private var copySymbol: String {
        switch copyResult {
        case true: "checkmark"
        case false: "exclamationmark.triangle"
        case nil: "doc.on.doc"
        }
    }
}
