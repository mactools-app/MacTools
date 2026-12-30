import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MacToolsPluginKit

private enum MenuBarIconSettingsMetrics {
    static let galleryColumnWidth: CGFloat = 128
    static let galleryColumnSpacing: CGFloat = 10
    static let galleryColumnCount = 4
    static let galleryContentWidth: CGFloat = 554
    static let galleryContentHeight: CGFloat = 340
    static let galleryPopoverWidth: CGFloat = 582
    static let galleryPreviewHeight: CGFloat = 34
    static let galleryPreviewMaxWidth: CGFloat = 122
    static let galleryTileSize = CGSize(width: 128, height: 52)
    static let galleryCellSize = CGSize(width: 128, height: 82)
    static let galleryTitleWidth: CGFloat = 120
}

private enum MenuBarIconAction: CaseIterable, Hashable {
    case upload
    case symbols
    case gallery

    var title: String {
        switch self {
        case .upload:
            return AppL10n.settings("menuBarIcon.upload", defaultValue: "上传")
        case .symbols:
            return AppL10n.settings("menuBarIcon.symbols.title", defaultValue: "SF Symbols")
        case .gallery:
            return AppL10n.settings("menuBarIcon.gallery.title", defaultValue: "在线图库")
        }
    }

    var systemImage: String {
        switch self {
        case .upload:
            return "square.and.arrow.up"
        case .symbols:
            return "square.grid.2x2"
        case .gallery:
            return "sparkles"
        }
    }
}

private struct MenuBarIconActionLabel: View {
    let action: MenuBarIconAction

    var body: some View {
        Label(
            action.title,
            systemImage: PluginSystemImage.resolvedName(action.systemImage)
        )
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct MenuBarIconActionRowLayout: Layout {
    let spacing: CGFloat

    init(spacing: CGFloat = PluginSettingsTheme.Spacing.controlCluster) {
        self.spacing = max(spacing, 0)
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let rows = makeRows(for: proposal.width ?? .infinity, sizes: sizes)
        let widestRow = (rows.map { rowWidth($0) }.max() ?? 0).rounded(.up)
        let width = min(widestRow, proposal.width ?? .infinity)
        let height = rows.reduce(CGFloat.zero) { partial, row in
            partial + (row.map { $0.size.height }.max() ?? 0)
        } + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        // Wrap from the proposal `sizeThatFits` measured, not from the rounded bounds, so the rows match.
        let rows = makeRows(for: proposal.width ?? .infinity, sizes: sizes)
        var y = bounds.minY

        for row in rows {
            let currentRowWidth = rowWidth(row)
            let currentRowHeight = row.map { $0.size.height }.max() ?? 0
            var x = max(bounds.minX, bounds.maxX - currentRowWidth)

            for item in row {
                let itemY = y + (currentRowHeight - item.size.height) / 2
                subviews[item.index].place(
                    at: CGPoint(x: x, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }

            y += currentRowHeight + spacing
        }
    }

    private struct RowItem {
        let index: Int
        let size: CGSize
    }

    private func makeRows(for maxWidth: CGFloat, sizes: [CGSize]) -> [[RowItem]] {
        var rows: [[RowItem]] = []
        var currentRow: [RowItem] = []
        var currentWidth: CGFloat = 0

        for (index, size) in sizes.enumerated() {
            let itemWidth = currentRow.isEmpty ? size.width : spacing + size.width
            if !currentRow.isEmpty, currentWidth + itemWidth > maxWidth {
                rows.append(currentRow)
                currentRow = [RowItem(index: index, size: size)]
                currentWidth = size.width
            } else {
                currentRow.append(RowItem(index: index, size: size))
                currentWidth += itemWidth
            }
        }

        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        return rows
    }

    private func rowWidth(_ row: [RowItem]) -> CGFloat {
        row.reduce(CGFloat.zero) { $0 + $1.size.width }
            + spacing * CGFloat(max(row.count - 1, 0))
    }
}

struct MenuBarIconSettingsView: View {
    @ObservedObject var iconSettings: MenuBarIconSettings
    @ObservedObject var gallery: MenuBarIconGalleryLibrary
    @ObservedObject var iconCoordinator: PluginMenuBarIconCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            header

            MenuBarIconEditorControls(iconSettings: iconSettings, gallery: gallery)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, GeneralSettingsCardLayout.horizontalPadding)
        .padding(.vertical, GeneralSettingsCardLayout.verticalPadding)
    }

    private var header: some View {
        HStack(spacing: GeneralSettingsCardLayout.headerSpacing) {
            ZStack {
                RoundedRectangle(cornerRadius: GeneralSettingsCardLayout.iconCornerRadius, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))

                Image(systemName: "menubar.rectangle")
                    .font(PluginSettingsTheme.Typography.pageDescription.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: GeneralSettingsCardLayout.iconSize, height: GeneralSettingsCardLayout.iconSize)

            VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                Text(AppL10n.settings("menuBarIcon.title", defaultValue: "菜单栏图标"))
                    .font(PluginSettingsTheme.Typography.emphasizedRowTitle)

                Text(iconDescription)
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: PluginSettingsTheme.Spacing.controlCluster) {
                currentIconPreview

                Button {
                    iconSettings.resetToDefault()
                } label: {
                    Label(AppL10n.settings("menuBarIcon.restoreDefault", defaultValue: "恢复默认"), systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!iconSettings.hasCustomIcon)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .frame(maxWidth: .infinity, minHeight: GeneralSettingsCardLayout.minRowHeight, alignment: .leading)
        .help(AppL10n.settings("menuBarIcon.help", defaultValue: "设置菜单栏图标"))
    }

    private var iconDescription: String {
        guard let owner = iconCoordinator.primaryIconOwner else {
            return AppL10n.settings(
                "menuBarIcon.description",
                defaultValue: "统一设置菜单栏图标，自动适应浅色和深色外观。"
            )
        }
        if owner.requiresRestart {
            return AppL10n.settingsFormat(
                "menuBarIcon.pendingOwnerFormat",
                defaultValue: "「%@」将在重启后恢复，当前使用下方设置的图标。",
                owner.pluginTitle
            )
        }
        return AppL10n.settingsFormat(
            "menuBarIcon.activeOwnerFormat",
            defaultValue: "当前由「%@」提供。以下设置在取消替换后生效。",
            owner.pluginTitle
        )
    }

    private var currentIconPreview: some View {
        MenuBarIconThumbnail(
            image: iconSettings.previewImage(for: .light),
            height: PluginSettingsTheme.Size.rowIcon,
            maxWidth: 26
        )
        .frame(width: 34, height: PluginSettingsTheme.Size.controlHeight)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
        .help(AppL10n.settings("menuBarIcon.title", defaultValue: "菜单栏图标"))
        .accessibilityLabel(AppL10n.settings("menuBarIcon.title", defaultValue: "菜单栏图标"))
    }
}

private struct MenuBarIconEditorControls: View {
    @ObservedObject var iconSettings: MenuBarIconSettings
    @ObservedObject var gallery: MenuBarIconGalleryLibrary

    private let rowLabelWidth: CGFloat = 76
    private let contentMaxWidth: CGFloat = 520

    var body: some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.controlCluster) {
            controlRow(AppL10n.settings("menuBarIcon.source", defaultValue: "图标来源")) {
                actionButtons
            }

            contentOnlyRow {
                Text(AppL10n.settings(
                    "menuBarIcon.sourceDescription",
                    defaultValue: "支持透明背景的图标和轻量动画，也可搜索 SF Symbols 或从在线图库选择。"
                ))
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorMessage = iconSettings.lastErrorMessage {
                contentOnlyRow {
                    Label(errorMessage, systemImage: "xmark.circle")
                        .font(PluginSettingsTheme.Typography.rowDescription)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func controlRow<Content: View>(
        _ title: String,
        alignment: VerticalAlignment = .center,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: alignment, spacing: 12) {
            Text(title)
                .font(PluginSettingsTheme.Typography.secondaryLabel)
                .foregroundStyle(.secondary)
                .frame(width: rowLabelWidth, alignment: .leading)

            content()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func contentOnlyRow<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Color.clear
                .frame(width: rowLabelWidth, height: 1)

            content()
                .frame(maxWidth: contentMaxWidth, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actionButtons: some View {
        MenuBarIconActionRowLayout(spacing: PluginSettingsTheme.Spacing.controlCluster) {
            Button {
                selectMedia()
            } label: {
                MenuBarIconActionLabel(action: .upload)
            }
            .buttonStyle(.borderedProminent)

            MenuBarIconSymbolPicker(iconSettings: iconSettings)

            MenuBarIconGalleryPicker(iconSettings: iconSettings, gallery: gallery)
        }
        .frame(
            maxWidth: contentMaxWidth,
            minHeight: PluginSettingsTheme.Size.controlHeight,
            alignment: .trailing
        )
        .controlSize(.regular)
    }

    private func selectMedia() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = MenuBarIconProcessing.supportedImageContentTypes
            + MenuBarIconProcessing.supportedAnimationContentTypes
        panel.message = AppL10n.settings(
            "menuBarIcon.openPanel.message",
            defaultValue: "选择图片、GIF 或 MP4 作为 MacTools 状态栏图标"
        )

        PluginPresentationSafety.prepareForWindowOrdering()
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        let contentType = UTType(filenameExtension: url.pathExtension)
        if let contentType,
           MenuBarIconProcessing.supportedAnimationContentTypes.contains(where: { contentType.conforms(to: $0) }) {
            Task {
                await iconSettings.importAnimation(from: url)
            }
        } else {
            iconSettings.importIcon(from: url)
        }
    }
}

private struct MenuBarIconSymbolPicker: View {
    @ObservedObject var iconSettings: MenuBarIconSettings
    @State private var isPickerPresented = false

    var body: some View {
        Button {
            isPickerPresented.toggle()
        } label: {
            MenuBarIconActionLabel(action: .symbols)
        }
        .buttonStyle(.bordered)
        .popover(isPresented: $isPickerPresented, arrowEdge: .bottom) {
            MenuBarIconSymbolPickerContent(
                iconSettings: iconSettings,
                isPresented: $isPickerPresented
            )
        }
    }
}

/// The popover's content. The symbol catalog checks every name with AppKit when it is first used,
/// so it is only read here, after the popover opens.
private struct MenuBarIconSymbolPickerContent: View {
    @ObservedObject var iconSettings: MenuBarIconSettings
    @Binding var isPresented: Bool
    @State private var searchQuery = ""
    @FocusState private var isSearchFocused: Bool

    private var filteredSymbols: [String] {
        let catalog = MenuBarIconSymbolCatalog.shared
        let results = catalog.search(searchQuery)
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty,
           let selected = iconSettings.selectedSymbolName,
           catalog.isAvailable(selected),
           !results.contains(selected) {
            return [selected] + results
        }
        return results
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(AppL10n.settings("menuBarIcon.symbols.title", defaultValue: "SF Symbols"))
                .font(PluginSettingsTheme.Typography.emphasizedRowTitle)

            searchField

            content
        }
        .padding(14)
        .frame(width: MenuBarIconSettingsMetrics.galleryPopoverWidth)
        .onAppear {
            isSearchFocused = true
        }
    }

    private var searchField: some View {
        HStack(spacing: PluginSettingsTheme.Spacing.controlCluster) {
            Image(systemName: "magnifyingglass")
                .font(PluginSettingsTheme.Typography.rowDescription)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField(
                AppL10n.settings(
                    "menuBarIcon.symbols.searchPrompt",
                    defaultValue: "搜索 SF Symbols 或输入完整名称"
                ),
                text: $searchQuery
            )
            .textFieldStyle(.plain)
            .font(PluginSettingsTheme.Typography.rowTitle)
            .focused($isSearchFocused)

            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(PluginSettingsTheme.Typography.rowDescription)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(AppL10n.settings(
                    "menuBarIcon.symbols.clearSearch",
                    defaultValue: "清除搜索"
                ))
                .accessibilityLabel(AppL10n.settings(
                    "menuBarIcon.symbols.clearSearch",
                    defaultValue: "清除搜索"
                ))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.control, style: .continuous)
                .fill(SettingsStyle.fieldBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.control, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var content: some View {
        let symbols = filteredSymbols
        if symbols.isEmpty {
            ContentUnavailableView(
                AppL10n.settings("menuBarIcon.symbols.emptyTitle", defaultValue: "没有匹配的符号"),
                systemImage: "magnifyingglass",
                description: Text(AppL10n.settings(
                    "menuBarIcon.symbols.emptyDescription",
                    defaultValue: "请尝试其他关键词，或输入完整的 SF Symbol 名称。"
                ))
            )
            .frame(
                width: MenuBarIconSettingsMetrics.galleryContentWidth,
                height: MenuBarIconSettingsMetrics.galleryContentHeight
            )
        } else {
            ScrollView {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(
                            .fixed(MenuBarIconSettingsMetrics.galleryColumnWidth),
                            spacing: MenuBarIconSettingsMetrics.galleryColumnSpacing
                        ),
                        count: MenuBarIconSettingsMetrics.galleryColumnCount
                    ),
                    alignment: .leading,
                    spacing: 10
                ) {
                    ForEach(symbols, id: \.self) { symbolName in
                        let isSelected = iconSettings.selectedSymbolName == symbolName
                        Button {
                            if iconSettings.useSymbol(symbolName) {
                                isPresented = false
                            }
                        } label: {
                            MenuBarIconSymbolCell(
                                symbolName: symbolName,
                                isSelected: isSelected
                            )
                        }
                        .buttonStyle(.plain)
                        .help(AppL10n.settingsFormat(
                            "menuBarIcon.symbols.useSymbolFormat",
                            defaultValue: "使用 %@",
                            symbolName
                        ))
                        .accessibilityLabel(MenuBarIconSymbolCatalog.accessibilityLabel(for: symbolName))
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(
                width: MenuBarIconSettingsMetrics.galleryContentWidth,
                height: MenuBarIconSettingsMetrics.galleryContentHeight
            )
        }
    }
}

private struct MenuBarIconSymbolCell: View {
    let symbolName: String
    let isSelected: Bool

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbolName)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(.primary)
                .frame(
                    width: MenuBarIconSettingsMetrics.galleryTileSize.width,
                    height: MenuBarIconSettingsMetrics.galleryTileSize.height
                )
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isSelected ? 2 : 1)
                )
                .overlay(alignment: .topTrailing) {
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                            .background(Color(nsColor: .windowBackgroundColor))
                            .clipShape(Circle())
                            .padding(5)
                    }
                }

            Text(symbolName)
                .font(PluginSettingsTheme.Typography.statusBadge)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: MenuBarIconSettingsMetrics.galleryTitleWidth)
        }
        .frame(
            width: MenuBarIconSettingsMetrics.galleryCellSize.width,
            height: MenuBarIconSettingsMetrics.galleryCellSize.height
        )
        .contentShape(Rectangle())
    }

    private var borderColor: Color {
        isSelected ? .accentColor : Color.primary.opacity(0.1)
    }
}

private struct MenuBarIconGalleryPicker: View {
    @ObservedObject var iconSettings: MenuBarIconSettings
    @ObservedObject var gallery: MenuBarIconGalleryLibrary
    @State private var selectedCategoryID: String?
    @State private var isPickerPresented = false
    @State private var activeAssetID: String?

    private var selectedCategory: String? {
        selectedCategoryID ?? gallery.categories.first?.id
    }

    private var filteredAssets: [MenuBarIconGalleryAsset] {
        guard let selectedCategory else {
            return []
        }

        return gallery.assets.filter { asset in
            asset.categoryID == selectedCategory
        }
    }

    var body: some View {
        Button {
            isPickerPresented.toggle()
        } label: {
            MenuBarIconActionLabel(action: .gallery)
        }
        .buttonStyle(.bordered)
        .popover(isPresented: $isPickerPresented, arrowEdge: .bottom) {
            pickerContent
                .task {
                    await gallery.loadCatalogIfNeeded()
                    if selectedCategoryID == nil {
                        selectedCategoryID = gallery.categories.first?.id
                    }
                }
        }
    }

    private var pickerContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text(AppL10n.settings("menuBarIcon.gallery.title", defaultValue: "在线图库"))
                    .font(PluginSettingsTheme.Typography.emphasizedRowTitle)

                Spacer()

                if gallery.status.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 18, height: 18)
                }

                Button {
                    Task {
                        await gallery.refreshCatalog()
                        selectedCategoryID = selectedCategoryID ?? gallery.categories.first?.id
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(AppL10n.settings("menuBarIcon.gallery.refresh", defaultValue: "刷新图库"))
                .disabled(gallery.status.isLoading)

                Picker(AppL10n.settings("menuBarIcon.gallery.category", defaultValue: "分组"), selection: Binding(
                    get: { selectedCategoryID ?? gallery.categories.first?.id ?? "" },
                    set: { selectedCategoryID = $0 }
                )) {
                    ForEach(gallery.categories) { category in
                        Text(category.title).tag(category.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 110)
                .disabled(gallery.categories.isEmpty)
            }

            content
        }
        .padding(14)
        .frame(width: MenuBarIconSettingsMetrics.galleryPopoverWidth)
    }

    @ViewBuilder
    private var content: some View {
        if gallery.status.isLoading && gallery.assets.isEmpty {
            ProgressView()
                .frame(
                    width: MenuBarIconSettingsMetrics.galleryContentWidth,
                    height: MenuBarIconSettingsMetrics.galleryContentHeight
                )
        } else if gallery.assets.isEmpty {
            ContentUnavailableView(
                AppL10n.settings("menuBarIcon.gallery.unavailable", defaultValue: "图库不可用"),
                systemImage: "wifi.exclamationmark",
                description: Text(gallery.lastErrorMessage ?? AppL10n.settings("menuBarIcon.gallery.tryLater", defaultValue: "稍后再试。"))
            )
            .frame(
                width: MenuBarIconSettingsMetrics.galleryContentWidth,
                height: MenuBarIconSettingsMetrics.galleryContentHeight
            )
        } else {
            ScrollView {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(
                            .fixed(MenuBarIconSettingsMetrics.galleryColumnWidth),
                            spacing: MenuBarIconSettingsMetrics.galleryColumnSpacing
                        ),
                        count: MenuBarIconSettingsMetrics.galleryColumnCount
                    ),
                    alignment: .leading,
                    spacing: 10
                ) {
                    ForEach(filteredAssets) { asset in
                        Button {
                            Task {
                                activeAssetID = asset.id
                                let didSelect = await gallery.selectAsset(asset, iconSettings: iconSettings)
                                activeAssetID = nil
                                if didSelect {
                                    isPickerPresented = false
                                }
                            }
                        } label: {
                            MenuBarIconGalleryAssetCell(
                                asset: asset,
                                state: gallery.state(for: asset),
                                previewImage: gallery.previewImage(for: asset),
                                isBusy: activeAssetID == asset.id,
                                isSelected: iconSettings.selectedRemoteAsset?.id == asset.id
                                    && iconSettings.selectedRemoteAsset?.version == asset.version
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(activeAssetID != nil)
                        .help(AppL10n.settingsFormat("menuBarIcon.gallery.useAssetFormat", defaultValue: "使用 %@", asset.title))
                        .task {
                            await gallery.loadPreviewIfNeeded(for: asset)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(
                width: MenuBarIconSettingsMetrics.galleryContentWidth,
                height: MenuBarIconSettingsMetrics.galleryContentHeight
            )
        }
    }
}

private struct MenuBarIconGalleryAssetCell: View {
    let asset: MenuBarIconGalleryAsset
    let state: MenuBarIconGalleryAssetState
    let previewImage: NSImage?
    let isBusy: Bool
    let isSelected: Bool

    var body: some View {
        VStack(spacing: 6) {
            preview
                .frame(
                    width: MenuBarIconSettingsMetrics.galleryTileSize.width,
                    height: MenuBarIconSettingsMetrics.galleryTileSize.height
                )
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isSelected ? 2 : 1)
                )
                .overlay(alignment: .topTrailing) {
                    stateBadge
                        .padding(5)
                }
                .overlay(alignment: .bottomTrailing) {
                    if asset.isAnimated {
                        animatedBadge
                            .padding(4)
                    }
                }

            Text(asset.title)
                .font(PluginSettingsTheme.Typography.statusBadge)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: MenuBarIconSettingsMetrics.galleryTitleWidth)
        }
        .frame(
            width: MenuBarIconSettingsMetrics.galleryCellSize.width,
            height: MenuBarIconSettingsMetrics.galleryCellSize.height
        )
    }

    @ViewBuilder
    private var preview: some View {
        if let previewImage {
            MenuBarIconThumbnail(
                image: previewImage,
                height: MenuBarIconSettingsMetrics.galleryPreviewHeight,
                maxWidth: MenuBarIconSettingsMetrics.galleryPreviewMaxWidth
            )
        } else {
            MenuBarIconThumbnail(
                image: nil,
                height: MenuBarIconSettingsMetrics.galleryPreviewHeight,
                maxWidth: MenuBarIconSettingsMetrics.galleryPreviewMaxWidth
            )
        }
    }

    @ViewBuilder
    private var stateBadge: some View {
        if isBusy {
            ProgressView()
                .controlSize(.small)
                .frame(width: 14, height: 14)
                .background(Color(nsColor: .windowBackgroundColor))
                .clipShape(Circle())
        } else {
            switch state {
            case .cached:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(Circle())
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.orange)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(Circle())
            case .downloading:
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 14, height: 14)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(Circle())
            case .available:
                Image(systemName: "icloud.and.arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(Circle())
            }
        }
    }

    private var animatedBadge: some View {
        Image(systemName: "play.fill")
            .font(.system(size: 6, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 14, height: 14)
            .background(Color.black.opacity(0.68), in: Circle())
            .overlay(
                Circle()
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.14), radius: 1, y: 1)
            .accessibilityLabel(AppL10n.settings("menuBarIcon.gallery.animated", defaultValue: "动态"))
    }

    private var borderColor: Color {
        isSelected ? .accentColor : Color.primary.opacity(0.1)
    }
}

private struct MenuBarIconThumbnail: View {
    let image: NSImage?
    let height: CGFloat
    let maxWidth: CGFloat?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .renderingMode(image.isTemplate ? .template : .original)
                    .foregroundStyle(.primary)
                    .scaledToFit()
                    .frame(height: height)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: height, height: height)
            }
        }
        .frame(maxWidth: maxWidth, maxHeight: height)
    }
}
