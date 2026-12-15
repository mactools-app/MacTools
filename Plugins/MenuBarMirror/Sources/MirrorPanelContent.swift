import AppKit
import MacToolsPluginKit
import SwiftUI

struct MirrorPanelContent: View {
    @ObservedObject var model: MirrorPanelController
    @FocusState private var focused: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    private var items: [MirrorItem] { model.layout.sorted(model.snapshot?.items ?? []) }
    private var shown: [MirrorItem] { items.filter { !model.layout.hidden.contains($0.id) } }
    private var hidden: [MirrorItem] { items.filter { model.layout.hidden.contains($0.id) } }
    private var customSize: CGSize? { model.editing ? nil : model.panelSize }
    private func text(_ key: String, _ fallback: String) -> String {
        model.localization.string(key, defaultValue: fallback)
    }

    var body: some View {
        let visible = shown
        Group {
            if model.editing {
                editor
            } else if visible.isEmpty {
                HStack(spacing: 8) {
                    Group {
                        if model.snapshot == nil, model.failure == nil {
                            ProgressView().controlSize(.small).frame(width: 130)
                        } else {
                            Text(model.failure ?? (items.isEmpty
                                ? text("empty", "没有可见的菜单栏项目")
                                : text("allHidden", "所有项目均已隐藏")))
                                .font(PluginTypography.detail.font).padding(6)
                        }
                    }
                    controls
                }
            } else {
                grid(visible, hiding: false)
            }
        }
        .padding(12)
        .frame(width: customSize?.width, height: customSize?.height)
        .fixedSize()
        .background { PluginPaletteSurface(reducesTransparency: false) }
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
            model.fitContent(size)
        }
        .overlay(alignment: .topLeading) {
            if let drag = model.reorder, let icon = model.snapshot?.images[drag.id] {
                artwork(icon)
                    .frame(width: min(model.widths[drag.id] ?? 36, 160), height: 28)
                    .padding(3)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                    .position(x: drag.point.x, y: drag.point.y - 13)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onMoveCommand { direction in
            guard !model.editing, !shown.isEmpty else { return }
            let cells = shown
            guard let index = cells.firstIndex(where: { $0.id == focused }) else {
                focused = cells.first?.id
                return
            }
            switch direction {
            case .left, .right:
                let step = direction == .left ? -1 : 1
                focused = cells[(index + step + cells.count) % cells.count].id
            case .up, .down:
                let rows = model.gridLayout(cells).rows
                guard let row = rows.firstIndex(where: { $0.contains(index) }) else { return }
                let step = direction == .up ? -1 : 1
                let next = rows[(row + step + rows.count) % rows.count]
                let column = index - rows[row].lowerBound
                focused = cells[next.lowerBound + min(column, next.count - 1)].id
            default: break
            }
        }
        .onExitCommand { model.escape() }
    }

    private var controls: some View {
        let pinned = model.layout.pinned
        let title = pinned ? text("unpin", "取消固定") : text("pin", "固定")
        return HStack(spacing: 2) {
            Button(action: model.pin) {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(PluginPaletteToolbarControlStyle(size: CGSize(width: 28, height: 28)))
            .accessibilityLabel(title)
            .help(title)
            more
        }
        .frame(width: model.menuWidth, height: 32, alignment: .trailing)
        .background { GridBounds { model.menuView = $0 } }
    }

    private var more: some View {
        Menu {
            Button(text("edit", "编辑布局")) { model.editing = true }.disabled(model.isPreview)
            if model.panelSize != nil {
                Button(text("fitContent", "适应内容大小")) { model.resetSize() }
            }
            Toggle(text("preferLocalMenus", "优先使用本地菜单"), isOn: Binding(
                get: { model.layout.preferLocalMenus ?? true },
                set: { model.layout.preferLocalMenus = $0 }
            ))
            if #available(macOS 27, *) {
                Toggle(text("hideOriginalPopup", "隐藏原始弹窗"), isOn: Binding(
                    get: { model.layout.hideOriginalPopup == true },
                    set: { model.layout.hideOriginalPopup = $0 }
                ))
                .help(text("popupControlsHelp", "实时显示原始弹窗后方的画面。按 Esc 退出。"))
            }
            Toggle(text("blendIcons", "融合图标背景"), isOn: Binding(
                get: { model.layout.blendIcons == true },
                set: { model.layout.blendIcons = $0 }
            ))
            Picker(text("position", "打开位置"), selection: $model.layout.placement) {
                Text(text("center", "屏幕中央")).tag(MirrorLayout.Placement.center)
                Text(text("pointer", "指针附近")).tag(MirrorLayout.Placement.pointer)
                Text(text("last", "上次位置")).tag(MirrorLayout.Placement.last)
            }
            .disabled(model.layout.pinned)
            Divider()
            Button(text("close", "关闭")) { model.close() }
        } label: {
            Image(systemName: "ellipsis").frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .frame(width: 28, height: 28)
        .accessibilityLabel(text("more", "更多"))
        .help(text("more", "更多"))
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(text("edit", "编辑布局")).font(PluginTypography.sectionTitle.font)
                Spacer()
                Picker("", selection: $model.layout.style) {
                    Text(text("row", "横排")).tag(MirrorLayout.Style.row)
                    Text(text("grid", "网格")).tag(MirrorLayout.Style.grid)
                    Text(text("column", "竖排")).tag(MirrorLayout.Style.column)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                Button(text("done", "完成")) { model.editing = false }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            Divider()
            HStack {
                Text(text("shown", "面板中显示"))
                Spacer()
                Picker(text("sort", "排序"), selection: $model.layout.sort) {
                    Text(text("original", "菜单栏顺序")).tag(MirrorLayout.Sort.original)
                    Text(text("name", "名称")).tag(MirrorLayout.Sort.name)
                    Text(text("manual", "手动")).tag(MirrorLayout.Sort.manual)
                }.fixedSize()
            }
            grid(shown, hiding: false)
            Text(text("hidden", "面板中隐藏"))
            grid(hidden, hiding: true)
            Text(text("hint", "拖移以排序，点按以隐藏或恢复。"))
                .font(PluginTypography.detail.font).foregroundStyle(.secondary)
        }
        .frame(width: model.editorWidth)
        .controlSize(.small)
        .font(PluginTypography.body.font)
    }

    private func grid(_ group: [MirrorItem], hiding: Bool) -> some View {
        let plan = model.gridLayout(group)
        let width = plan.rows.map { plan.width($0) }.max() ?? 36
        let viewport = model.gridSize ?? CGSize(width: model.editing ? model.editorWidth - 16 : width,
                                                height: min(plan.height, model.maxHeight))
        let frames = plan.frames(in: viewport)
        let preview = model.reorder?.target?.frames ?? [:]
        return ScrollViewReader { reader in
            ScrollView([.horizontal, .vertical]) {
                VStack(spacing: MirrorLayout.Grid.gap) {
                    ForEach(plan.rows, id: \.lowerBound) { range in
                        HStack(spacing: MirrorLayout.Grid.gap) {
                            ForEach(Array(zip(group[range], frames[range])), id: \.0.id) { item, frame in
                                cell(item, hiding: hiding, frame: frame, destination: preview[item.id] ?? frame)
                                    .id(item.id)
                            }
                        }
                        .padding(.trailing, plan.inset(range))
                    }
                }
                .frame(minWidth: viewport.width, minHeight: viewport.height)
                .background {
                    if !model.editing { GridBounds { model.gridContent = $0 } }
                }
                .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .scrollView).minY }) { _ in
                    model.refreshDragTarget()
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: viewport.width, height: viewport.height)
            .overlay(alignment: .topTrailing) {
                if !model.editing {
                    controls.padding(.top, (plan.rowHeight - 32) / 2)
                }
            }
            .background {
                if !model.editing { GridBounds(register: model.registerGrid) }
            }
            .task(id: model.reorder?.scrollDirection) {
                guard let direction = model.reorder?.scrollDirection, direction != 0 else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
                    guard let target = model.nextDragRow(direction: direction) else { return }
                    reader.scrollTo(target, anchor: direction < 0 ? .top : .bottom)
                }
            }
            .onChange(of: focused) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
        .padding(model.editing ? 8 : 0)
        .background(.primary.opacity(model.editing ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { values, _ in
            guard model.editing, let id = values.first, items.contains(where: { $0.id == id }) else { return false }
            model.layout.move(id, before: nil, hiding: hiding, items: items)
            return true
        }
    }

    private func glyphColor(_ icon: MirrorIcon) -> Color {
        guard let tint = icon.tint else { return .primary }
        let color = Color(cgColor: tint)
        if #available(macOS 15, *) {
            return color.mix(with: .primary, by: contrast == .increased ? 0.55 : 0.3)
        }
        return color
    }

    private func artwork(_ icon: MirrorIcon) -> some View {
        Image(decorative: icon.image, scale: 1)
            .renderingMode(icon.isTemplate ? .template : .original)
            .resizable().aspectRatio(contentMode: .fit)
            .foregroundStyle(glyphColor(icon))
            .overlay {
                if let colors = icon.colors {
                    Image(decorative: colors, scale: 1).renderingMode(.original).resizable()
                }
            }
    }

    @ViewBuilder private func cell(_ item: MirrorItem, hiding: Bool, frame: CGRect, destination: CGRect) -> some View {
        if let icon = model.snapshot?.images[item.id] {
            let isPill = model.layout.blendIcons == true && item.isActivity
            let focusedHere = !model.editing && focused == item.id
            let highlight = focusedHere ? Color.accentColor.opacity(0.23)
                : Color.primary.opacity(model.hovered == item.id ? 0.14 : 0)
            let dragging = model.reorder != nil
            let lifted = model.reorder?.id == item.id
            let waiting = model.snapshot?.unconfirmed.contains(item.id) == true
            let iconHeight = max(1, destination.height - 10)
            let offset = CGSize(width: destination.midX - frame.midX, height: destination.midY - frame.midY)
            let glyph = artwork(icon)
                .frame(width: max(1, destination.width - 8), height: iconHeight)
                .clipShape(RoundedRectangle(cornerRadius: isPill ? iconHeight / 2 : 5))
                .frame(width: destination.width, height: destination.height)
                .opacity(lifted ? 0 : model.isPreview || waiting ? 0.68 : 1)
                .background(lifted ? Color.primary.opacity(0.08) : dragging ? .clear : highlight,
                            in: RoundedRectangle(cornerRadius: 8))
                .offset(offset)
                .animation(dragging && !reduceMotion ? .easeOut(duration: 0.15) : nil, value: offset)
                .frame(width: frame.width, height: frame.height)
                .contentShape(Rectangle())
                .onHover { inside in
                    if inside { model.hovered = item.id } else if model.hovered == item.id { model.hovered = nil }
                }
            if model.editing {
                Button {
                    if hiding { model.layout.hidden.remove(item.id) }
                    else { model.layout.hidden.insert(item.id) }
                } label: { glyph }
                .buttonStyle(.plain)
                .help(item.name).accessibilityLabel(item.name)
                .draggable(item.id)
                .dropDestination(for: String.self) { values, point in
                    guard let id = values.first, items.contains(where: { $0.id == id }), id != item.id else { return false }
                    let group = (hiding ? hidden : shown).filter { $0.id != id }
                    guard let index = group.firstIndex(of: item) else { return false }
                    let before = point.x < (model.widths[item.id] ?? 36) / 2
                    let target = before ? item.id : group.dropFirst(index + 1).first?.id
                    model.layout.move(id, before: target, hiding: hiding, items: items)
                    return true
                }
            } else {
                Button {
                    model.click(item, right: false, modifiers: NSEvent.modifierFlags)
                } label: { glyph }
                .buttonStyle(.plain)
                .overlay {
                    SecondaryClick(register: { model.register($0, for: item.id) }) {
                        model.click(item, right: true, modifiers: $0)
                    }
                }
                .help(item.name).accessibilityLabel(item.name)
                .disabled(waiting)
                .focusable()
                .focused($focused, equals: item.id)
                .focusEffectDisabled(contrast != .increased && !differentiateWithoutColor)
                .onKeyPress(.return) {
                    model.click(item, right: false, modifiers: NSEvent.modifierFlags)
                    return .handled
                }
            }
        }
    }
}

/// Register native coordinates for the viewport, scrolling content and toolbar.
private struct GridBounds: NSViewRepresentable {
    let register: (NSView) -> Void
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { register(view) }
}

/// Let SwiftUI own primary clicks, accessibility and keyboard activation.
private struct SecondaryClick: NSViewRepresentable {
    let register: (NSView) -> Void
    let action: (NSEvent.ModifierFlags) -> Void

    final class Target: NSView {
        var action: ((NSEvent.ModifierFlags) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .rightMouseDown ||
                (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }
        override func rightMouseDown(with event: NSEvent) {}
        override func rightMouseUp(with event: NSEvent) { action?(event.modifierFlags) }
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) { action?(event.modifierFlags) }
    }

    func makeNSView(context: Context) -> Target { Target() }
    func updateNSView(_ view: Target, context: Context) {
        view.action = action
        register(view)
    }
}
