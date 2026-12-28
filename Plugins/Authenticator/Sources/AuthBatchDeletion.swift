import Foundation
import MacToolsPluginKit
import SwiftUI

struct AuthBatchSelection {
    private(set) var isActive = false
    private(set) var ids: Set<UUID> = []

    mutating func begin() { isActive = true; ids = [] }
    mutating func end() { self = Self() }

    mutating func set(_ id: UUID, selected: Bool) {
        guard isActive else { return }
        if selected { ids.insert(id) } else { ids.remove(id) }
    }

    mutating func selectAll(_ visibleIDs: Set<UUID>) {
        guard isActive else { return }
        ids = visibleIDs
    }

    mutating func restrict(to visibleIDs: Set<UUID>) { ids.formIntersection(visibleIDs) }
}

struct AuthBatchDeletion: Identifiable {
    struct Entry: Identifiable {
        let id: UUID
        let service: String
        let account: String
    }

    let id = UUID()
    let session: UUID
    let revision: Data?
    let entries: [Entry]
}

struct AuthBatchDeleteSheet: View {
    let plan: AuthBatchDeletion
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .accessibilityHidden(true)
                Text(authLocalization.format("batch.confirmTitle", defaultValue: "永久删除 %@ 条验证码？", authNumber(plan.entries.count)))
                    .font(PluginTypography.sectionTitle.font)
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(plan.entries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.service)
                                .font(PluginTypography.body.font.weight(.medium))
                                .textSelection(.enabled)
                            if !entry.account.isEmpty, entry.account != entry.service {
                                Text(entry.account)
                                    .font(PluginTypography.detail.font)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        if entry.id != plan.entries.last?.id {
                            Divider().opacity(0.45).padding(.horizontal, 12)
                        }
                    }
                }
            }
            .frame(height: min(200, max(54, CGFloat(plan.entries.count) * 46)))
            .pluginSettingsCardBackground(.recessed)

            Text(authLocalization.string("batch.confirmHelp", defaultValue: "此操作无法撤销。请先确认还有其他登录方式，或取消并导出加密备份。分组与网站上的两步验证不会改变。"))
                .font(PluginTypography.detail.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    actions
                }
                VStack(alignment: .trailing, spacing: 8) { actions }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(22)
        .frame(idealWidth: 400, maxWidth: 450, alignment: .leading)
    }

    @ViewBuilder private var actions: some View {
        Button(authLocalization.string("action.cancel", defaultValue: "取消")) { dismiss() }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .onExitCommand { dismiss() }
        Button(role: .destructive, action: confirm) {
            Text(authBatchDeleteLabel(plan.entries.count))
                .foregroundStyle(AuthBatchActionButtonStyle.destructiveForeground)
        }
        .buttonStyle(.bordered)
    }
}

func authBatchDeleteLabel(_ count: Int) -> String {
    authLocalization.format("batch.delete", defaultValue: "删除 %@ 项", authNumber(count))
}

/// Keeps the checkbox and the full row as one native toggle action.
struct AuthBatchRowToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        AuthBatchRowButton(isOn: configuration.isOn, toggle: { configuration.isOn.toggle() }) {
            configuration.label
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.checkbox)
        }
    }
}

private struct AuthBatchRowButton<Label: View>: View {
    let isOn: Bool
    let toggle: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var isHovered = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 10) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 15))
                    .foregroundStyle(isOn ? Color.accentColor : Color.secondary.opacity(0.75))
                    .accessibilityHidden(true)
                label()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isOn ? Color.accentColor.opacity(0.07) : (isHovered ? PluginSettingsTheme.Palette.sidebarHoverBackground : Color.clear))
                    .padding(.horizontal, 8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
