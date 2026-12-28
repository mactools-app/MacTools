import MacToolsPluginKit
import SwiftUI

/// Editor and library previews never hold a reference to the live vault.
struct AuthPanelPreview: View {
    @Environment(\.pluginComponentTheme) private var theme
    @ObservedObject private var localeSource = PluginRuntimeLocalization.source

    var body: some View {
        let _ = localeSource.revision
        VStack(spacing: 10) {
            Image(systemName: "key.viewfinder")
                .font(.system(size: 22, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .background(
                    theme.interaction.subtleTint(Color.accentColor),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .accessibilityHidden(true)
            VStack(spacing: 3) {
                Text(authLocalization.string("panel.title", defaultValue: "面板验证码"))
                    .font(PluginTypography.body.font.weight(.semibold))
                Text(authLocalization.string("panel.preview.description", defaultValue: "打开功能面板查看"))
                    .font(PluginTypography.caption.font)
                    .foregroundStyle(theme.text.secondary)
            }
        }
        .foregroundStyle(theme.text.primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PluginComponentCardBackground())
    }
}

struct AuthPanelWidget: View {
    @ObservedObject var model: AuthModel
    @ObservedObject var icons: AuthIconStore
    let manage: () -> Void
    @Environment(\.pluginComponentTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var localeSource = PluginRuntimeLocalization.source
    @State private var groupID: UUID? = AuthLibrary.defaultPanelGroupID
    @State private var feedback = AuthNotice()
    @State private var copiedID: UUID?
    @State private var groupHovered = false

    private var group: AuthGroup? {
        guard let groupID else { return nil }
        return model.library.group(groupID) ?? .frequent
    }

    var body: some View {
        let _ = localeSource.revision
        let noticeID = feedback.transientID
        VStack(alignment: .leading, spacing: 8) {
            header
            if model.panelCanShowCodes {
                unlockedContent
            } else if model.lockEnabled {
                lockedContent
            } else {
                unavailableContent
            }
            if let errorMessage = model.message {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(theme.status.critical)
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .font(PluginTypography.caption.font)
                        .foregroundStyle(theme.text.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(12)
        .controlSize(.small)
        .foregroundStyle(theme.text.primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PluginComponentCardBackground())
        .overlay(alignment: .bottom) {
            if model.panelCanShowCodes, model.message == nil, let message = feedback.message {
                AuthCopiedToast(message: message)
                    .padding(.bottom, 10)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: feedback.message)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: copiedID)
        .task(id: noticeID) {
            guard let noticeID else { return }
            do { try await Task.sleep(for: AuthNotice.defaultDuration) }
            catch { return }
            guard !Task.isCancelled else { return }
            feedback.expire(noticeID)
            if feedback.transientID == nil { copiedID = nil }
        }
        .onChange(of: model.panelVisible) { _, visible in if !visible { reset() } }
        .onChange(of: model.unlocked) { _, unlocked in if !unlocked { reset() } }
        .onDisappear { reset() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if model.panelCanShowCodes { groupSelector(group) }
            Spacer(minLength: 6)
            HStack(spacing: 2) {
                if model.panelCanShowCodes, !model.accounts.isEmpty {
                    Button { model.toggleCodeVisibility(from: .panel) } label: {
                        Image(systemName: model.codesRevealed ? "eye.slash" : "eye")
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(AuthPanelActionButtonStyle())
                    .help(model.codesRevealed ? authLocalization.string("codes.hide", defaultValue: "隐藏验证码") : authLocalization.string("codes.show", defaultValue: "显示验证码"))
                    .accessibilityLabel(model.codesRevealed ? authLocalization.string("codes.hide", defaultValue: "隐藏验证码") : authLocalization.string("codes.show", defaultValue: "显示验证码"))
                }
                if model.lockEnabled, model.panelCanShowCodes {
                    Button { model.lock() } label: {
                        Image(systemName: "lock")
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(AuthPanelActionButtonStyle())
                    .help(authLocalization.string("lock.action", defaultValue: "锁定"))
                    .accessibilityLabel(authLocalization.string("lock.vaultAction", defaultValue: "锁定验证码保险库"))
                }
                Button(action: manage) {
                    Text(authLocalization.string("action.manage", defaultValue: "管理"))
                        .font(PluginTypography.caption.font.weight(.medium))
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                }
                .buttonStyle(AuthPanelActionButtonStyle())
                .help(authLocalization.string("workspace.open", defaultValue: "打开验证码设置"))
                .accessibilityLabel(authLocalization.string("workspace.manage", defaultValue: "管理验证码"))
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .frame(minHeight: 22)
    }

    private func groupSelector(_ selected: AuthGroup?) -> some View {
        let all = authLocalization.string("group.all", defaultValue: "全部")
        let name = selected?.displayName ?? all
        return Menu {
            Button(all, systemImage: selected == nil ? "checkmark" : "square.stack") {
                selectGroup(nil)
            }
            ForEach(model.library.groups) { target in
                Button(target.displayName, systemImage: target.id == selected?.id ? "checkmark" : target.icon) {
                    selectGroup(target)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: selected?.icon ?? "square.stack")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                Text(name)
                    .font(PluginTypography.body.font.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(theme.text.tertiary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                groupHovered ? theme.surfaces.controlHover : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .onHover { groupHovered = $0 }
        .accessibilityLabel(authLocalization.format("a11y.group", defaultValue: "验证码分组：%@", name))
    }

    private func selectGroup(_ target: AuthGroup?) {
        groupID = target?.id
        feedback.clear()
        copiedID = nil
        model.noteUserInteraction()
    }

    private var lockedContent: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.shield")
                .font(.system(size: 22, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .background(
                    theme.interaction.subtleTint(Color.accentColor),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .accessibilityHidden(true)
            VStack(spacing: 3) {
                Text(model.panelCanContinue ? authLocalization.string("lock.verified", defaultValue: "身份已验证") : authLocalization.string("lock.title", defaultValue: "验证码已锁定"))
                    .font(PluginTypography.body.font.weight(.semibold))
                Text(model.panelCanContinue ? authLocalization.string("lock.continueHelp", defaultValue: "继续查看本机验证码。") : authLocalization.string("lock.panelHelp", defaultValue: "解锁后显示「常用」组。"))
                    .font(PluginTypography.caption.font).foregroundStyle(theme.text.secondary)
                    .multilineTextAlignment(.center)
            }
            Button(model.panelCanContinue ? authLocalization.string("lock.continue", defaultValue: "继续查看") : authLocalization.string("lock.unlock", defaultValue: "解锁")) { Task { await model.open(from: .panel) } }
                .buttonStyle(.borderedProminent)
                .disabled(!model.panelVisible || model.busy)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unavailableContent: some View {
        VStack(spacing: 8) {
            if model.message != nil {
                Text(authLocalization.string("workspace.openFailed", defaultValue: "暂时无法打开验证码")).font(PluginTypography.body.font.weight(.medium))
                Button(authLocalization.string("action.retry", defaultValue: "重试")) { Task { await model.open(from: .panel) } }
                    .buttonStyle(.bordered).disabled(!model.panelVisible || model.busy)
            } else if model.panelVisible {
                ProgressView(authLocalization.string("workspace.opening", defaultValue: "正在打开验证码…")).controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unlockedContent: some View {
        let selected = group
        let entries = model.panelAccounts(in: selected?.id)
        return VStack(alignment: .leading, spacing: 4) {
            Divider().opacity(0.55)
            if entries.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: selected?.icon ?? "tray")
                        .font(.title3)
                        .foregroundStyle(theme.text.tertiary)
                        .accessibilityHidden(true)
                    Text(selected.map { authLocalization.format("panel.groupEmpty", defaultValue: "「%@」还没有验证码", $0.displayName) }
                         ?? authLocalization.string("account.empty", defaultValue: "还没有验证码")).font(PluginTypography.body.font.weight(.medium))
                        .lineLimit(2).multilineTextAlignment(.center)
                    Text(authLocalization.string("panel.groupEmptyHelp", defaultValue: "可以切换分组，或点「管理」添加。"))
                        .font(PluginTypography.caption.font).foregroundStyle(theme.text.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Poll only the mounted, visible card, and never put values in host metadata.
                TimelineView(AuthCodeRow.Countdown.schedule()) { tick in
                    if model.panelCanShowCodes {
                        ScrollView {
                            LazyVStack(spacing: 1) {
                                ForEach(entries) { entry in
                                    accountRow(entry, at: tick.date)
                                    if entry.id != entries.last?.id {
                                        Divider().opacity(0.45).padding(.leading, AuthCodeRow.compactIconSize + AuthCodeRow.compactSpacing + 6)
                                    }
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func accountRow(_ entry: OTPAccount, at date: Date) -> some View {
        let display = AuthCodeRow.Display(entry, at: date, revealed: model.panelCodesRevealed)
        return AuthPanelRowButton(action: {
            if model.copyPanelCode(for: entry.id) {
                copiedID = entry.id
                feedback.show(.copied)
                AccessibilityNotification.Announcement(AuthNotice.copyMessage).post()
            }
        }) {
            AuthCodeRow(
                entry: entry,
                display: display,
                compact: true,
                isCopied: copiedID == entry.id,
                brandImage: icons.image(for: entry),
                secondary: theme.text.secondary
            )
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .help(authLocalization.string("codes.copyHelp", defaultValue: "单击整行复制当前验证码"))
        .accessibilityLabel(authLocalization.format("a11y.copy", defaultValue: "复制 %@ 验证码", entry.title))
        .accessibilityValue(display.accessibilityValue)
        .privacySensitive()
    }

    private func reset() {
        groupID = AuthLibrary.defaultPanelGroupID
        feedback.clear()
        copiedID = nil
    }
}

private struct AuthPanelActionButtonStyle: ButtonStyle {
    @Environment(\.pluginComponentTheme) private var theme
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isHovered || configuration.isPressed ? theme.text.primary : theme.text.secondary)
            .background(
                configuration.isPressed
                    ? theme.surfaces.track
                    : (isHovered ? theme.surfaces.controlHover : Color.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onHover { isHovered = $0 }
    }
}

private struct AuthPanelRowButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(\.pluginComponentTheme) private var theme
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    isHovered ? theme.surfaces.controlHover.opacity(0.65) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

struct AuthCopiedToast: View {
    let message: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(nsColor: .systemGreen))
                .accessibilityHidden(true)
            Text(message)
                .font(PluginTypography.caption.font.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(PluginSettingsTheme.Palette.separator.opacity(0.5), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
