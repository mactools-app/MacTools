import AppKit
import MacToolsPluginKit
import SwiftUI

/// A move uses the same visible-selection and vault revision boundaries as batch deletion.
struct AuthBatchMove: Identifiable {
    enum Destination {
        case existing(UUID)
        case newGroup(String)
    }

    let id = UUID()
    let session: UUID
    let revision: Data?
    let ids: Set<UUID>
}

/// Native buttons with a distinct, quiet surface for the batch action bar.
struct AuthBatchActionButtonStyle: ButtonStyle {
    static var destructiveForeground: Color { Color(nsColor: .systemRed) }

    var destructive = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let fill: Color = {
            if configuration.isPressed {
                return destructive ? Self.destructiveForeground.opacity(0.16) : PluginSettingsTheme.Palette.sidebarSelectionBackground
            }
            if isHovered && enabled {
                return destructive ? Self.destructiveForeground.opacity(0.09) : PluginSettingsTheme.Palette.sidebarHoverBackground
            }
            return PluginSettingsTheme.Palette.fieldBackground
        }()
        return configuration.label
            .font(PluginTypography.detail.font.weight(.medium))
            .foregroundStyle(destructive ? Self.destructiveForeground : Color.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(shape.fill(fill))
            .overlay {
                shape.strokeBorder(
                    focused ? Color.accentColor
                        : (destructive && isHovered && enabled ? Self.destructiveForeground.opacity(0.4) : PluginSettingsTheme.Palette.separator.opacity(0.6)),
                    lineWidth: focused ? 1.5 : 0.75
                )
            }
            .opacity(enabled ? 1 : 0.42)
            .onHover { isHovered = $0 }
    }
}

struct AuthBatchMovePopover: View {
    let groups: [AuthGroup]
    let unavailableGroup: UUID?
    let move: (UUID) -> Void
    let create: () -> Void
    let interact: () -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var filterFocused: Bool
    @State private var filter = ""
    @State private var hoveredGroup: UUID?
    @State private var hoveredCreate = false

    private var filteredGroups: [AuthGroup] {
        let term = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return groups.filter { term.isEmpty || $0.displayName.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        let shown = filteredGroups
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(filterFocused ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                TextField(authLocalization.string("batch.filterGroups", defaultValue: "筛选分组…"), text: $filter)
                    .textFieldStyle(.plain)
                    .font(PluginTypography.detail.font)
                    .focused($filterFocused)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(PluginSettingsTheme.Palette.fieldBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(filterFocused ? Color.accentColor.opacity(0.85) : PluginSettingsTheme.Palette.separator.opacity(0.6), lineWidth: filterFocused ? 1.25 : 0.75)
            }

            if shown.isEmpty {
                Text(authLocalization.string("batch.noGroups", defaultValue: "没有匹配的分组"))
                    .font(PluginTypography.detail.font)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(shown) { group in
                            let available = group.id != unavailableGroup
                            Button { move(group.id) } label: {
                                row(group.displayName, icon: group.icon, highlighted: available && hoveredGroup == group.id)
                            }
                            .buttonStyle(.plain)
                            .disabled(!available)
                            .help(group.displayName)
                            .onHover { hoveredGroup = $0 ? group.id : nil }
                        }
                    }
                }
                .frame(height: min(224, CGFloat(shown.count) * 28))
            }

            Divider().opacity(0.6)
            Button(action: create) {
                row(authLocalization.string("group.create", defaultValue: "新建分组") + "…",
                    icon: "folder.badge.plus", highlighted: hoveredCreate)
            }
            .buttonStyle(.plain)
            .onHover { hoveredCreate = $0 }
        }
        .controlSize(.small)
        .padding(12)
        .frame(width: 244)
        .defaultFocus($filterFocused, true)
        .onChange(of: filter) { _, _ in interact() }
        .onExitCommand { dismiss() }
    }

    private func row(_ name: String, icon: String, highlighted: Bool) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .font(PluginTypography.detail.font)
        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
        .padding(.horizontal, 6)
        .background(highlighted ? PluginSettingsTheme.Palette.sidebarSelectionBackground : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
    }
}
