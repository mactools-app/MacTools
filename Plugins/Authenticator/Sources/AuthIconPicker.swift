import AppKit
import MacToolsPluginKit
import SwiftUI

struct AuthIconPicker: View {
    @ObservedObject var model: AuthModel
    @ObservedObject var icons: AuthIconStore
    private let title: String
    private let issuer: String
    private let original: AuthAccountIcon?
    let save: (AuthAccountIcon?) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var localeSource = PluginRuntimeLocalization.source
    @Environment(\.colorScheme) private var colorScheme
    @State private var draft: AuthAccountIcon?
    @State private var query = ""
    @State private var results: [AuthIconReference] = []
    @State private var loadingFile = false
    @State private var errorText: String?
    @State private var hoveredOption: AuthIconReference?
    @FocusState private var searching: Bool

    init(model: AuthModel, icons: AuthIconStore, account: OTPAccount, save: @escaping (AuthAccountIcon?) throws -> Void) {
        self.model = model
        self.icons = icons
        title = account.title
        issuer = account.issuer
        original = account.customIcon
        _draft = State(initialValue: account.customIcon)
        self.save = save
    }

    private struct Search: Equatable {
        let term: String
        let primary: Bool
        let supplemental: Bool
    }

    private let columns = [
        GridItem(.adaptive(minimum: 74, maximum: 92), spacing: 8)
    ]

    var body: some View {
        let _ = localeSource.revision
        let search = Search(term: query, primary: icons.primary != nil, supplemental: icons.catalog != nil)
        VStack(alignment: .leading, spacing: 14) {
            Text(authLocalization.string("icon.change", defaultValue: "更换图标"))
                .font(PluginTypography.sectionTitle.font)
                .accessibilityAddTraits(.isHeader)

            HStack(spacing: 12) {
                artwork(icons.image(for: draft, defaultIssuer: issuer), initials: title, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(PluginTypography.body.font.weight(.semibold))
                        .lineLimit(1)
                    Text(previewLabel)
                        .font(PluginTypography.caption.font)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .pluginSettingsCardBackground(.recessed)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(authLocalization.format("icon.preview", defaultValue: "预览：%@，%@", title, previewLabel))

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(searching ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                TextField(authLocalization.string("icon.searchPlaceholder", defaultValue: "搜索 theSVG Color 和 Simple Icons"), text: $query)
                    .textFieldStyle(.plain)
                    .accessibilityLabel(authLocalization.string("icon.search", defaultValue: "搜索图库"))
                    .focused($searching)
                    .onChange(of: query) { _, _ in model.noteUserInteraction() }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help(authLocalization.string("action.clearSearch", defaultValue: "清除搜索"))
                        .accessibilityLabel(authLocalization.string("action.clearSearch", defaultValue: "清除搜索"))
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(PluginSettingsTheme.Palette.fieldBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        searching ? Color.accentColor.opacity(0.85) : PluginSettingsTheme.Palette.separator.opacity(0.6),
                        lineWidth: searching ? 1.25 : 0.75
                    )
            }

            if results.isEmpty {
                VStack(spacing: 8) {
                    if icons.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "magnifyingglass")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    Text(icons.isLoading ? authLocalization.string("icon.loading", defaultValue: "正在准备图库…") : authLocalization.string("icon.noMatches", defaultValue: "没有匹配的图标"))
                        .font(PluginTypography.detail.font)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 236)
                .pluginSettingsCardBackground(.recessed)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(results) { option in
                            if let image = icons.image(for: option) {
                                resultTile(option, image: image)
                            }
                        }
                    }
                    .padding(10)
                }
                .frame(height: 248)
                .pluginSettingsCardBackground(.recessed)
                .overlay {
                    RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.card, style: .continuous)
                        .strokeBorder(PluginSettingsTheme.Palette.separator.opacity(0.45), lineWidth: PluginSettingsTheme.Stroke.hairline)
                }
                .accessibilityLabel(authLocalization.string("icon.results", defaultValue: "图标搜索结果"))
            }

            HStack(spacing: 8) {
                Button(authLocalization.string("icon.chooseImage", defaultValue: "选择本地图片…"), systemImage: "photo", action: chooseFile)
                    .disabled(loadingFile)
                Button(authLocalization.string("icon.restoreAutomatic", defaultValue: "恢复自动匹配")) { select(nil) }
                    .disabled(draft == nil || loadingFile)
                Spacer(minLength: 0)
            }
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.circle.fill")
                    .font(PluginTypography.detail.font)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer(minLength: 0)
                Button(authLocalization.string("action.cancel", defaultValue: "取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(authLocalization.string("action.save", defaultValue: "保存")) { apply() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft == original || loadingFile || !model.settingsCanShowCodes)
            }
        }
        .padding(22)
        .frame(idealWidth: 490, maxWidth: 540, alignment: .leading)
        .defaultFocus($searching, true)
        .task(id: search) {
            let primary = icons.primary
            let supplemental = icons.catalog
            if !search.term.isEmpty {
                do { try await Task.sleep(for: .milliseconds(135)) } catch { return }
            }
            let matching = await Task.detached(priority: .userInitiated) {
                AuthIconReference.search(search.term, primary: primary, supplemental: supplemental)
            }.value
            guard !Task.isCancelled else { return }
            results = matching
        }
    }

    private var previewLabel: String {
        switch draft {
        case nil: authLocalization.string("icon.automatic", defaultValue: "自动匹配")
        case .catalog(let reference): reference.title + " · " + reference.provider.title
        case .localPNG: authLocalization.string("icon.localImage", defaultValue: "本地图片")
        }
    }

    private func resultTile(_ option: AuthIconReference, image: AuthBrandIcon) -> some View {
        let selected = draft == .catalog(option)
        let isHovered = hoveredOption == option
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button { select(.catalog(option)) } label: {
            VStack(spacing: 5) {
                artwork(image, initials: option.title, size: 32)
                Text(option.title)
                    .font(PluginTypography.caption.font)
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 4)
            .background(
                selected
                    ? Color.accentColor.opacity(0.12)
                    : (isHovered ? PluginSettingsTheme.Palette.sidebarHoverBackground : PluginSettingsTheme.Palette.fieldBackground.opacity(0.7)),
                in: shape
            )
            .overlay {
                shape.strokeBorder(
                    selected ? Color.accentColor : PluginSettingsTheme.Palette.separator.opacity(isHovered ? 0.65 : 0.3),
                    lineWidth: selected ? 1.5 : 0.5
                )
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(4)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { hoveredOption = option }
            else if hoveredOption == option { hoveredOption = nil }
        }
        .help(option.title + " · " + option.provider.title)
        .accessibilityLabel(authAccessibilityList([option.title, option.provider.title]))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(loadingFile)
    }

    private func artwork(_ value: AuthBrandIcon?, initials: String, size: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: max(6, size / 4.5), style: .continuous)
        return Group {
            if let value {
                Image(nsImage: value.image)
                    .renderingMode(value.image.isTemplate ? .template : .original)
                    .resizable().scaledToFit().padding(size * 0.14)
            } else {
                Text(String(initials.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased())
                    .font(PluginTypography.body.font.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(backdrop(value), in: shape)
        .overlay {
            shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }

    private func backdrop(_ value: AuthBrandIcon?) -> Color {
        AuthBrandIcon.backdropColor(
            for: value?.backdrop,
            colorScheme: colorScheme,
            fallback: colorScheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.85)
        )
    }

    private func chooseFile() {
        guard model.settingsCanShowCodes, !loadingFile else { return }
        model.noteUserInteraction()
        let session = model.session
        let chooser = NSOpenPanel()
        chooser.prompt = authLocalization.string("action.open", defaultValue: "打开")
        chooser.allowedContentTypes = AuthLocalIcon.fileTypes
        chooser.canChooseDirectories = false
        chooser.allowsMultipleSelection = false
        guard chooser.runModal() == .OK, let url = chooser.url,
              model.settingsCanShowCodes, model.session == session else { return }
        loadingFile = true
        errorText = nil
        Task {
            defer { loadingFile = false }
            do {
                let png = try await Task.detached(priority: .userInitiated) {
                    try AuthLocalIcon.png(from: AuthTransfer.read(url))
                }.value
                guard model.settingsCanShowCodes, model.session == session else { return }
                select(.localPNG(png))
            } catch {
                guard model.settingsCanShowCodes, model.session == session else { return }
                errorText = authLocalization.string("icon.error", defaultValue: "无法读取图片。请选择不超过 8 MB、可正常打开的 PNG、JPEG 或 WebP。")
            }
        }
    }

    private func select(_ value: AuthAccountIcon?) {
        guard model.settingsCanShowCodes else { return }
        draft = value
        errorText = nil
        model.noteUserInteraction()
    }

    private func apply() {
        guard model.settingsCanShowCodes, draft != original, !loadingFile else { return }
        do { try save(draft) }
        catch { errorText = (error as? AuthFailure ?? .storage).localizedDescription }
    }
}
