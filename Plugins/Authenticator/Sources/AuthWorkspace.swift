import AppKit
import MacToolsPluginKit
import SwiftUI
import UniformTypeIdentifiers

private struct AuthImportRequest<Format: Sendable>: Sendable {
    let format: Format
    let group: UUID
    let session: UUID
}

private enum AuthSheet: Identifiable {
    case add(UUID), edit(OTPAccount), icon(UUID), importFormat(group: UUID, session: UUID), file(URL, AuthImportRequest<AuthImportFormat>), export, group(AuthGroup?), newBatchGroup(AuthBatchMove)
    var id: String {
        switch self {
        case .add: "add"
        case .edit(let account): account.id.uuidString
        case .icon(let id): "icon-" + id.uuidString
        case .importFormat: "import-format"
        case .file: "file"
        case .export: "export"
        case .group(let group): group?.id.uuidString ?? "new-group"
        case .newBatchGroup(let plan): "batch-group-" + plan.id.uuidString
        }
    }
}

/// All completion notices are transient. Errors remain owned by the model
/// or by the active editor, and are never affected by a notice timer.
struct AuthNotice {
    static let defaultDuration: Duration = .seconds(1)
    static var copyMessage: String { Success.copied.message }

    enum Success {
        case copied
        case accountSaved
        case accountUpdated
        case batchDeleted(Int)
        case groupMoved(String)
        case groupCreated
        case groupRenamed
        case groupDeleted
        case iconUpdated
        case iconAutomaticRestored
        case qrImported
        case imported(read: Int, added: Int)
        case backupExported

        var message: String {
            switch self {
            case .copied: authLocalization.string("codes.copied", defaultValue: "已复制验证码。")
            case .accountSaved: authLocalization.string("account.saved", defaultValue: "账户已保存。")
            case .accountUpdated: authLocalization.string("account.updated", defaultValue: "账户已更新。")
            case .batchDeleted(let count):
                authLocalization.format("batch.deleted", defaultValue: "已删除 %@ 条验证码。", authNumber(count))
            case .groupMoved(let name):
                authLocalization.format("group.moved", defaultValue: "已移到「%@」。", name)
            case .groupCreated: authLocalization.string("group.created", defaultValue: "分组已创建。")
            case .groupRenamed: authLocalization.string("group.renamed", defaultValue: "分组已重命名。")
            case .groupDeleted: authLocalization.string("group.deleted", defaultValue: "分组已删除，账户保留在「不常用」。")
            case .iconUpdated: authLocalization.string("icon.updated", defaultValue: "图标已更新。")
            case .iconAutomaticRestored: authLocalization.string("icon.automaticRestored", defaultValue: "已恢复自动匹配。")
            case .qrImported: authLocalization.string("import.qrDone", defaultValue: "二维码已导入。")
            case let .imported(read, added):
                authLocalization.format("import.done", defaultValue: "已读取 %@ 个账户，新增 %@ 个。", authNumber(read), authNumber(added))
            case .backupExported: authLocalization.string("export.done", defaultValue: "加密备份已导出。")
            }
        }
    }

    private var transient: (id: UUID, success: Success)?
    var transientID: UUID? { transient?.id }
    var message: String? { transient?.success.message }

    mutating func show(_ success: Success) { transient = (UUID(), success) }
    mutating func clear() { transient = nil }

    mutating func expire(_ id: UUID) {
        guard transient?.id == id else { return }
        clear()
    }
}

struct AuthWorkspace: View {
    @ObservedObject var model: AuthModel
    @ObservedObject var icons: AuthIconStore
    private let noticeDuration: Duration
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var localeSource = PluginRuntimeLocalization.source
    @State private var groupID: UUID?
    @State private var query = ""
    @State private var sheet: AuthSheet?
    @State private var pendingImport: AuthImportRequest<AuthImportSource>?
    @State private var importPanel: NSOpenPanel?
    @State private var batch = AuthBatchSelection()
    @State private var batchPlan: AuthBatchDeletion?
    @State private var batchMovePlan: AuthBatchMove?
    @State private var removing: UUID?
    @State private var removingGroup: AuthGroup?
    @State private var advancing: UUID?
    @State private var notice = AuthNotice()
    @State private var copiedID: UUID?
    @State private var hoveredRowID: UUID?
    @State private var showLockSettings = false
    @State private var zones = AuthDropZones()
    @State private var drag: AccountDrag?
    @GestureState private var dragActive = false
    @FocusState private var searchFocused: Bool

    init(model: AuthModel, icons: AuthIconStore, noticeDuration: Duration = AuthNotice.defaultDuration) {
        self.model = model
        self.icons = icons
        self.noticeDuration = noticeDuration
    }

    private struct AccountDrag {
        let accountID: UUID
        let token: UUID
        let start: CGPoint
        let scope: Set<UUID>
        var point: CGPoint
    }

    private var activeGroup: AuthGroup? { model.library.group(groupID) }
    private var destination: UUID { activeGroup?.id ?? AuthGroup.infrequent.id }
    private var counts: [UUID: Int] {
        model.accounts.reduce(into: [:]) { result, account in
            if let id = account.groupID { result[id, default: 0] += 1 }
        }
    }
    private var groupAccounts: [OTPAccount] { model.library.orderedAccounts(in: activeGroup?.id) }
    private var filtered: [OTPAccount] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return groupAccounts.filter { account in
            term.isEmpty || ([account.issuer, account.account, account.note ?? ""] + account.tags)
                .contains { $0.localizedCaseInsensitiveContains(term) }
        }
    }

    var body: some View {
        let _ = localeSource.revision
        let noticeID = notice.transientID
        let visibleSelectionScope = batch.isActive ? Set(filtered.map(\.id)) : []
        let workspaceShape = RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.hostCard, style: .continuous)
        Group {
            if model.settingsCanShowCodes {
                GeometryReader { layout in
                    Group {
                        if layout.size.width >= 610 {
                            HStack(spacing: 0) {
                                groupSidebar.frame(width: 176)
                                PluginSettingsListDivider(.vertical)
                                content
                            }
                        } else {
                            VStack(spacing: 0) {
                                compactGroups
                                PluginSettingsListDivider(.horizontal, leadingInset: 0, trailingInset: 0)
                                content
                            }
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if !batch.isActive, dragActive, let drag {
                            if let slot = sortSlot(for: drag, at: drag.point) {
                                Capsule()
                                    .fill(Color.accentColor)
                                    .frame(width: max(0, slot.width - 36), height: 2.5)
                                    .position(x: slot.x, y: slot.y)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                            if zones.destination(at: drag.point) != nil {
                                Label(authLocalization.string("account.move", defaultValue: "移动账户"), systemImage: "folder")
                                    .font(PluginTypography.detail.font.weight(.medium))
                                    .padding(.horizontal, 9).padding(.vertical, 5)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(PluginSettingsTheme.Palette.separator.opacity(0.6), lineWidth: 0.5) }
                                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                                    .offset(x: min(max(2, drag.point.x + 12), max(2, layout.size.width - 94)),
                                            y: min(max(2, drag.point.y + 10), max(2, layout.size.height - 26)))
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                    }
                }
                .coordinateSpace(name: AuthDropZones.space)
                .onPreferenceChange(AuthDropZoneKey.self) { zones = $0 }
            } else if model.lockEnabled {
                locked
            } else {
                unavailable
            }
        }
        .background(workspaceShape.fill(PluginSettingsTheme.Palette.fieldBackground))
        .clipShape(workspaceShape)
        .overlay {
            workspaceShape.strokeBorder(PluginSettingsTheme.Palette.separator.opacity(0.55), lineWidth: PluginSettingsTheme.Stroke.hairline)
        }
        .controlSize(.small)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: notice.message)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: copiedID)
        .task(id: noticeID) {
            guard let noticeID else { return }
            do { try await Task.sleep(for: noticeDuration) }
            catch { return }
            guard !Task.isCancelled else { return }
            notice.expire(noticeID)
            if notice.transientID == nil { copiedID = nil }
        }
        .sheet(item: $sheet, onDismiss: openPendingImport) { selection in
            localizedSheet {
                if case let .importFormat(group, session) = selection {
                    AuthImportFormatSheet { format in
                        if model.settingsCanShowCodes, model.session == session {
                            pendingImport = .init(format: format, group: group, session: session)
                        }
                        sheet = nil
                    }
                } else if case .group(let group) = selection {
                    AuthGroupSheet(group: group) { name in
                        try saveGroup(group, name: name)
                        sheet = nil
                    }
                } else if case .newBatchGroup(let plan) = selection {
                    AuthGroupSheet(group: nil) { name in
                        try completeBatchMove(plan, to: .newGroup(name))
                        sheet = nil
                    }
                } else if case .icon(let id) = selection, let account = model.accounts.first(where: { $0.id == id }) {
                    AuthIconPicker(model: model, icons: icons, account: account) { icon in
                        try model.update {
                            guard let index = $0.accounts.firstIndex(where: { $0.id == id }) else { throw AuthFailure.changed }
                            $0.accounts[index].customIcon = icon
                        }
                        notice.show(icon == nil ? .iconAutomaticRestored : .iconUpdated)
                        sheet = nil
                    }
                } else {
                    AuthEntrySheet(model: model, selection: selection) { result in
                        notice.show(result)
                        sheet = nil
                    }
                }
            }
        }
        .sheet(isPresented: $showLockSettings) {
            localizedSheet { AuthLockSettings(model: model) }
        }
        .sheet(item: $batchPlan) { plan in
            localizedSheet {
                AuthBatchDeleteSheet(plan: plan) { confirmBatchDeletion(plan) }
            }
        }
        .confirmationDialog(authLocalization.string("account.deleteQuestion", defaultValue: "删除此账户？"), isPresented: present($removing), presenting: removing) { id in
            Button(authLocalization.string("action.delete", defaultValue: "删除"), role: .destructive) {
                model.perform { try model.update { $0.accounts.removeAll { $0.id == id } } }
            }
        } message: { _ in Text(authLocalization.string("account.deleteMessage", defaultValue: "请先确认你还有其他登录方式。")) }
        .confirmationDialog(authLocalization.string("group.deleteQuestion", defaultValue: "删除分组？"), isPresented: present($removingGroup), presenting: removingGroup) { group in
            Button(authLocalization.string("group.delete", defaultValue: "删除分组"), role: .destructive) { deleteGroup(group) }
        } message: { _ in Text(authLocalization.string("group.delete.message", defaultValue: "其中的验证码会移到「不常用」，不会被删除。")) }
        .confirmationDialog(authLocalization.string("hotp.advanceQuestion", defaultValue: "前进 HOTP 计数？"), isPresented: present($advancing), presenting: advancing) { id in
            Button(authLocalization.string("hotp.advance", defaultValue: "前进一位")) { modify(id) { if $0.counter < .max { $0.counter += 1 } } }
        } message: { _ in Text(authLocalization.string("hotp.advanceMessage", defaultValue: "这一步无法撤销。请仅在服务需要下一个验证码时使用。")) }
        .onChange(of: model.unlocked) { _, unlocked in
            if !unlocked { resetWorkspace() }
        }
        .onChange(of: visibleSelectionScope) { _, visibleIDs in batch.restrict(to: visibleIDs) }
        .onChange(of: batch.ids) { _, ids in
            if let plan = batchMovePlan, plan.ids != ids { batchMovePlan = nil }
        }
        .onChange(of: model.settingsCanShowCodes) { _, available in
            if !available {
                notice.clear()
                cancelImportPanel()
                pendingImport = nil
                sheet = nil
                endBatchSelection()
            }
        }
        .onChange(of: query) { _, _ in model.noteUserInteraction() }
        .onChange(of: sheet?.id) { _, id in if id != nil { model.noteUserInteraction() } }
        .onDisappear { resetWorkspace() }
    }

    private func localizedSheet<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .controlSize(.regular)
            .environment(\.locale, locale)
            .environment(\.layoutDirection, layoutDirection)
    }

    private func resetWorkspace() {
        cancelImportPanel()
        pendingImport = nil
        sheet = nil; notice.clear(); copiedID = nil; hoveredRowID = nil; query = ""; showLockSettings = false
        removing = nil; removingGroup = nil; advancing = nil; groupID = nil; drag = nil
        endBatchSelection()
    }

    private func endBatchSelection() {
        batchPlan = nil
        batchMovePlan = nil
        batch.end()
    }

    private func startBatchMove(_ visibleIDs: Set<UUID>) {
        guard batch.isActive, batchPlan == nil, sheet == nil else { return }
        if batchMovePlan != nil { batchMovePlan = nil; return }
        do {
            batchMovePlan = try model.prepareBatchMove(batch.ids.intersection(visibleIDs))
            model.noteUserInteraction()
        } catch { model.show(error) }
    }

    private func createBatchGroup(_ plan: AuthBatchMove) {
        batchMovePlan = nil
        // Leave the popover dismissal transaction before presenting the name editor.
        Task { @MainActor in
            guard batch.isActive, model.settingsCanShowCodes, model.session == plan.session,
                  sheet == nil, plan.ids == batch.ids.intersection(Set(filtered.map(\.id))) else { return }
            sheet = .newBatchGroup(plan)
        }
    }

    private func completeBatchMove(_ plan: AuthBatchMove, to destination: AuthBatchMove.Destination) throws {
        guard batch.isActive, plan.ids == batch.ids.intersection(Set(filtered.map(\.id))) else { throw AuthFailure.changed }
        guard let group = try model.moveBatch(plan, to: destination) else { return }
        endBatchSelection()
        notice.show(.groupMoved(group.displayName))
        AccessibilityNotification.Announcement(notice.message ?? "").post()
    }

    private func startBatchDeletion(_ shown: [OTPAccount]) {
        let visibleIDs = shown.compactMap { batch.ids.contains($0.id) ? $0.id : nil }
        guard batch.isActive, !visibleIDs.isEmpty else { return }
        model.noteUserInteraction()
        do { batchPlan = try model.prepareBatchDeletion(visibleIDs) }
        catch { reportBatchFailure(error) }
    }

    private func confirmBatchDeletion(_ plan: AuthBatchDeletion) {
        guard batch.isActive, batchPlan?.id == plan.id else { return }
        let currentIDs = Set(filtered.map(\.id)).intersection(batch.ids)
        guard currentIDs == Set(plan.entries.map(\.id)) else {
            reportBatchFailure(AuthFailure.changed)
            return
        }
        do {
            try model.deleteBatch(plan)
            endBatchSelection()
            notice.show(.batchDeleted(plan.entries.count))
            AccessibilityNotification.Announcement(notice.message ?? "").post()
        } catch { reportBatchFailure(error) }
    }

    private func reportBatchFailure(_ error: Error) {
        batchPlan = nil
        let failure = error as? AuthFailure ?? .storage
        switch failure {
        case .changed, .locked: endBatchSelection()
        default: break
        }
        model.show(failure)
    }

    private var locked: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.shield")
                .font(.system(size: 30, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
                .frame(width: 62, height: 62)
                .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
            VStack(spacing: 6) {
                Text(authLocalization.string("lock.title", defaultValue: "验证码已锁定")).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(authLocalization.string("lock.instructions", defaultValue: "用 Touch ID 或 Mac 登录密码打开。"))
                    .font(PluginTypography.detail.font).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button { Task { await model.open() } } label: {
                if model.busy { ProgressView().controlSize(.small).padding(.horizontal, 12) }
                else { Text(authLocalization.string("lock.unlock", defaultValue: "解锁")).padding(.horizontal, 12) }
            }
            .accessibilityLabel(authLocalization.string("lock.unlockVault", defaultValue: "解锁验证码保险库"))
            .buttonStyle(.borderedProminent).controlSize(.regular).disabled(model.busy)
            if let message = model.message {
                Text(message).font(PluginTypography.detail.font).foregroundStyle(.secondary)
            }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unavailable: some View {
        VStack(spacing: 9) {
            if let message = model.message {
                Label(authLocalization.string("workspace.openFailed", defaultValue: "暂时无法打开验证码"), systemImage: "exclamationmark.circle")
                    .font(.title3.weight(.semibold))
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(authLocalization.string("action.retry", defaultValue: "重试")) { Task { await model.open() } }
                    .buttonStyle(.bordered).disabled(model.busy)
            } else {
                ProgressView(authLocalization.string("workspace.opening", defaultValue: "正在打开验证码…")).controlSize(.small)
            }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var groupSidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(authLocalization.string("group.heading", defaultValue: "分组"))
                    .font(PluginTypography.caption.font.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                newGroupButton
            }
            .padding(.horizontal, 8)
            .padding(.top, 14)

            ScrollView {
                VStack(spacing: 2) {
                    groupButton(nil)
                    Divider().opacity(0.55).padding(.horizontal, 8).padding(.vertical, 4)
                    ForEach(AuthGroup.builtIn) { groupButton($0) }
                    if !model.library.customGroups.isEmpty {
                        Divider().opacity(0.55).padding(.horizontal, 8).padding(.vertical, 4)
                        ForEach(model.library.customGroups) { groupButton($0) }
                    }
                }
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
            .authDropViewport()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .background(PluginSettingsTheme.Palette.recessedControlBackground.opacity(0.55))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(authLocalization.string("group.label", defaultValue: "验证码分组"))
    }

    private var compactGroups: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    groupButton(nil, compact: true)
                    ForEach(model.library.groups) { groupButton($0, compact: true) }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
            .authDropViewport()
            newGroupButton
        }
        .padding(.vertical, 8).padding(.horizontal, 12)
        .background(PluginSettingsTheme.Palette.recessedControlBackground.opacity(0.55))
    }

    private var newGroupButton: some View {
        AuthSidebarIconButton(
            systemImage: "plus",
            help: authLocalization.string("group.create", defaultValue: "新建分组"),
            action: { sheet = .group(nil) }
        )
        .disabled(batch.isActive)
    }

    private func groupButton(_ group: AuthGroup?, compact: Bool = false) -> some View {
        let selected = groupID == group?.id
        let count = group.map { counts[$0.id, default: 0] } ?? model.accounts.count
        let targeting: Bool
        if !batch.isActive, dragActive, let drag, let group {
            targeting = zones.destination(at: drag.point) == group.id
        } else {
            targeting = false
        }
        return AuthGroupButton(group: group, count: count, selected: selected, compact: compact, targeting: targeting, allowsEditing: !batch.isActive,
                               select: { groupID = group?.id; notice.clear(); copiedID = nil; model.noteUserInteraction() },
                               rename: { sheet = .group(group) },
                               remove: { removingGroup = group })
    }

    private var content: some View {
        let shown = filtered
        return VStack(alignment: .leading, spacing: 0) {
            toolbar(shown)
            PluginSettingsListDivider(.horizontal, leadingInset: 0, trailingInset: 0)
            if let errorMessage = model.message {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .font(PluginTypography.detail.font)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(Color(nsColor: .systemRed).opacity(0.08))
                PluginSettingsListDivider(.horizontal, leadingInset: 0, trailingInset: 0)
            }
            if shown.isEmpty { emptyState } else { accountList(shown) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PluginSettingsTheme.Palette.fieldBackground)
        .overlay(alignment: .bottom) {
            if model.message == nil, let message = notice.message {
                AuthCopiedToast(message: message)
                    .padding(.bottom, 16)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    private func toolbar(_ shown: [OTPAccount]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(activeGroup?.displayName ?? authLocalization.string("workspace.all", defaultValue: "全部验证码"))
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Text(authAccountCount(groupAccounts.count))
                        .font(PluginTypography.caption.font)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 8)
                if !batch.isActive {
                    HStack(spacing: 6) {
                        Button(authLocalization.string("batch.select", defaultValue: "选择"), systemImage: "checkmark.circle") {
                            drag = nil
                            batch.begin()
                            model.noteUserInteraction()
                        }
                        .buttonStyle(.bordered)
                        .fixedSize()
                        .disabled(shown.isEmpty)

                        Button(authLocalization.string("export.button", defaultValue: "导出备份"), systemImage: "square.and.arrow.up") { sheet = .export }
                            .buttonStyle(.bordered)
                            .fixedSize()
                            .help(model.library.canExport ? authLocalization.string("export.help", defaultValue: "导出所有账户和分组的加密备份") : authLocalization.string("export.disabled", defaultValue: "添加账户或创建自定义分组后可导出备份"))
                            .disabled(!model.library.canExport)

                        if model.lockEnabled {
                            Button { model.lock() } label: {
                                Image(systemName: "lock")
                                    .frame(width: 14, height: 14)
                            }
                            .buttonStyle(.bordered)
                            .help(authLocalization.string("lock.action", defaultValue: "锁定"))
                            .accessibilityLabel(authLocalization.string("lock.vault", defaultValue: "锁定保险库"))
                        }

                        Menu {
                            Button(authLocalization.string("import.file", defaultValue: "从文件导入…"), systemImage: "doc") { selectFile() }
                            Button(authLocalization.string("import.qr", defaultValue: "导入二维码图片…"), systemImage: "qrcode") { selectQR() }
                            Divider()
                            Button(authLocalization.string("lock.settingsMore", defaultValue: "锁定设置…"), systemImage: "lock.shield") { showLockSettings = true }
                            if let group = activeGroup, group.isCustom {
                                Divider()
                                Button(authLocalization.string("group.renameMore", defaultValue: "重命名分组…"), systemImage: "pencil") { sheet = .group(group) }
                                Button(authLocalization.string("group.deleteMore", defaultValue: "删除分组…"), systemImage: "trash", role: .destructive) { removingGroup = group }
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .frame(width: 26, height: 22)
                                .background(
                                    Color(nsColor: .controlBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(PluginSettingsTheme.Palette.separator.opacity(0.65), lineWidth: 0.75)
                                }
                                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(authLocalization.string("action.manage", defaultValue: "管理"))
                        .accessibilityLabel(authLocalization.string("action.manage", defaultValue: "管理"))

                        Button(authLocalization.string("action.add", defaultValue: "添加"), systemImage: "plus") { sheet = .add(destination) }
                            .buttonStyle(.borderedProminent)
                            .fixedSize()
                            .help(authLocalization.string("account.add", defaultValue: "添加验证码"))
                            .accessibilityLabel(authLocalization.string("account.add", defaultValue: "添加验证码"))
                    }
                }
            }
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(searchFocused ? Color.accentColor : .secondary)
                        .accessibilityHidden(true)
                    TextField(authLocalization.string("workspace.searchPlaceholder", defaultValue: "搜索服务、账户或标签"), text: $query)
                        .textFieldStyle(.plain)
                        .font(PluginTypography.detail.font)
                        .focused($searchFocused)
                        .accessibilityLabel(authLocalization.string("workspace.searchGroup", defaultValue: "搜索此分组"))
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help(authLocalization.string("action.clearSearch", defaultValue: "清除搜索"))
                            .accessibilityLabel(authLocalization.string("action.clearSearch", defaultValue: "清除搜索"))
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(
                    PluginSettingsTheme.Palette.recessedControlBackground.opacity(0.65),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            searchFocused ? Color.accentColor.opacity(0.85) : PluginSettingsTheme.Palette.separator.opacity(0.55),
                            lineWidth: searchFocused ? 1.25 : 0.75
                        )
                }

                if !batch.isActive {
                    Button { model.toggleCodeVisibility(from: .settings) } label: {
                        Image(systemName: model.codesRevealed ? "eye.slash" : "eye")
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.bordered)
                    .help(model.codesRevealed ? authLocalization.string("codes.hide", defaultValue: "隐藏验证码") : authLocalization.string("codes.show", defaultValue: "显示验证码"))
                    .accessibilityLabel(model.codesRevealed ? authLocalization.string("codes.hide", defaultValue: "隐藏验证码") : authLocalization.string("codes.show", defaultValue: "显示验证码"))
                }
            }
            if batch.isActive {
                batchToolbar(shown)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        Color.accentColor.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 0.75)
                    }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    private func batchToolbar(_ shown: [OTPAccount]) -> some View {
        let visibleIDs = Set(shown.map(\.id))
        let count = batch.ids.intersection(visibleIDs).count
        let selected = authLocalization.format("batch.selected", defaultValue: "已选 %@ 项", authNumber(count))
        let spacing = PluginSettingsTheme.Spacing.controlCluster
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing) {
                batchSelectionSummary(selected)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: PluginSettingsTheme.Spacing.rowContentControl)
                HStack(spacing: spacing) {
                    batchActions(shown, visibleIDs: visibleIDs, count: count)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: spacing) {
                batchSelectionSummary(selected)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: spacing) {
                        batchActions(shown, visibleIDs: visibleIDs, count: count)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .trailing, spacing: spacing) {
                        batchActions(shown, visibleIDs: visibleIDs, count: count)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private func batchSelectionSummary(_ selected: String) -> some View {
        HStack(spacing: PluginSettingsTheme.Spacing.controlCluster) {
            Button(authLocalization.string("action.cancel", defaultValue: "取消"), systemImage: "xmark") {
                guard batch.isActive, batchPlan == nil, batchMovePlan == nil, sheet == nil else { return }
                endBatchSelection()
            }
            .buttonStyle(AuthBatchActionButtonStyle())
            .keyboardShortcut(.cancelAction)
            .disabled(batchPlan != nil || batchMovePlan != nil || sheet != nil)
            .fixedSize()
            Text(selected)
                .font(PluginTypography.detail.font)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func batchActions(_ shown: [OTPAccount], visibleIDs: Set<UUID>, count: Int) -> some View {
        Button(authLocalization.string("batch.selectVisible", defaultValue: "全选当前结果")) {
            batch.selectAll(visibleIDs)
            model.noteUserInteraction()
        }
        .buttonStyle(AuthBatchActionButtonStyle())
        .disabled(visibleIDs.isEmpty || count == visibleIDs.count)
        Button { startBatchMove(visibleIDs) } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: "arrow.forward.circle.fill")
                            .font(.system(size: 8, weight: .semibold))
                            .background(Color(nsColor: .controlBackgroundColor), in: Circle())
                    }
                    .accessibilityHidden(true)
                Text(authLocalization.string("group.moveTo", defaultValue: "移到分组") + "…")
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
            }
        }
        .buttonStyle(AuthBatchActionButtonStyle())
        .disabled(count == 0)
        .popover(item: $batchMovePlan, arrowEdge: .top) { plan in
            let sourceGroups = Set(model.accounts.filter { plan.ids.contains($0.id) }.compactMap(\.groupID))
            localizedSheet {
                AuthBatchMovePopover(groups: model.library.groups,
                                     unavailableGroup: sourceGroups.count == 1 ? sourceGroups.first : nil,
                                     move: { id in
                                         do { try completeBatchMove(plan, to: .existing(id)) }
                                         catch { batchMovePlan = nil; model.show(error) }
                                     },
                                     create: { createBatchGroup(plan) },
                                     interact: { model.noteUserInteraction() })
            }
        }
        Button(authBatchDeleteLabel(count), role: .destructive) { startBatchDeletion(shown) }
            .buttonStyle(AuthBatchActionButtonStyle(destructive: true))
            .disabled(count == 0)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(query.isEmpty ? (model.accounts.isEmpty ? authLocalization.string("account.empty", defaultValue: "还没有验证码") : authLocalization.string("group.empty", defaultValue: "此分组为空")) : authLocalization.string("workspace.noMatches", defaultValue: "没有匹配的账户"),
                  systemImage: query.isEmpty ? "tray" : "magnifyingglass")
        } description: {
            Text(query.isEmpty
                 ? (model.accounts.isEmpty ? authLocalization.string("account.emptyHelp", defaultValue: "添加设置密钥，或导入已有的二维码与备份。") : authLocalization.string("group.emptyHelp", defaultValue: "把账户拖到这个分组，或使用账户菜单「移到分组」。"))
                 : authLocalization.string("workspace.searchHelp", defaultValue: "试试服务名、账户名或标签。"))
        } actions: {
            if !query.isEmpty { Button(authLocalization.string("action.clearSearch", defaultValue: "清除搜索")) { query = "" }.buttonStyle(.bordered) }
            else if model.accounts.isEmpty, !batch.isActive {
                Button(authLocalization.string("account.addFirst", defaultValue: "添加第一个账户")) { sheet = .add(destination) }
                    .buttonStyle(.borderedProminent)
                Button(authLocalization.string("import.file", defaultValue: "从文件导入…")) { selectFile() }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func accountList(_ shown: [OTPAccount]) -> some View {
        let dividerLeading: CGFloat = 18 + AuthCodeRow.workspaceIconSize + AuthCodeRow.workspaceSpacing
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(shown) { account in
                        VStack(spacing: 0) {
                            if batch.isActive { selectableAccountRow(account) }
                            else { accountRow(account, shown: shown) }
                            if account.id != shown.last?.id {
                                Divider()
                                    .opacity(0.45)
                                    .padding(.leading, dividerLeading)
                                    .padding(.trailing, 18)
                            }
                        }
                        .authSortZone(account.id)
                        .id(account.id)
                    }
                }
                .padding(.vertical, 6)
            }
            .authSortViewport()
            .task(id: scrollDirection) { await scrollIfNeeded(using: proxy) }
        }
        .accessibilityElement(children: .contain).accessibilityLabel(authLocalization.string("account.list", defaultValue: "账户列表"))
    }

    private var scrollDirection: Int? {
        guard dragActive, !batch.isActive, let drag, let viewport = zones.rowViewport,
              viewport.contains(drag.point) else { return nil }
        if drag.point.y - viewport.minY < 28 { return -1 }
        if viewport.maxY - drag.point.y < 28 { return 1 }
        return nil
    }

    private func scrollIfNeeded(using proxy: ScrollViewProxy) async {
        guard let direction = scrollDirection else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
            guard scrollDirection == direction, let viewport = zones.rowViewport else { return }
            let ids = filtered.map(\.id)
            let intersecting = ids.indices.filter { zones.rows[ids[$0]]?.intersects(viewport) == true }
            guard let edge = direction < 0 ? intersecting.first : intersecting.last,
                  ids.indices.contains(edge + direction) else { return }
            proxy.scrollTo(ids[edge + direction], anchor: direction < 0 ? .top : .bottom)
        }
    }

    private func selectableAccountRow(_ account: OTPAccount) -> some View {
        let visibleGroup = activeGroup == nil ? model.library.group(account.groupID) : nil
        let detail = AuthCodeRow.subtitleDetail(group: visibleGroup, tags: account.tags)
        let brandImage = icons.image(for: account)
        let checked = batch.ids.contains(account.id)
        let selection = Binding(get: { batch.ids.contains(account.id) }, set: {
            guard batch.isActive else { return }
            batch.set(account.id, selected: $0)
            model.noteUserInteraction()
        })
        return Toggle(isOn: selection) {
            TimelineView(AuthCodeRow.Countdown.schedule()) { tick in
                AuthCodeRow(entry: account, display: .init(account, at: tick.date, revealed: false),
                            detail: detail, brandImage: brandImage)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(true)
            }
        }
        .toggleStyle(AuthBatchRowToggleStyle())
        .accessibilityLabel(authAccessibilityList(
            [account.title] + (account.account.isEmpty || account.title == account.account ? [] : [account.account])
                + (account.pinned ? [AuthCodeRow.pinnedAccessibilityStatus] : [])
        ))
        .accessibilityAddTraits(checked ? .isSelected : [])
        .privacySensitive()
    }

    private func accountRow(_ account: OTPAccount, shown: [OTPAccount]) -> some View {
        let peers = shown.filter { $0.pinned == account.pinned }
        let position = peers.firstIndex { $0.id == account.id }
        let scope = Set(shown.map(\.id))
        let isHovered = hoveredRowID == account.id
        return HStack(spacing: 0) {
            copyableAccountContent(account)
            Menu {
                Menu(authLocalization.string("group.moveTo", defaultValue: "移到分组"), systemImage: "folder") {
                    ForEach(model.library.groups) { group in
                        Button(group.displayName, systemImage: group.icon) {
                            recordMove(to: group.id) { try model.move(account.id, to: group.id) }
                        }.disabled(account.groupID == group.id)
                    }
                }
                if let position, peers.count > 1 {
                    Button(authLocalization.string("sort.up", defaultValue: "上移"), systemImage: "arrow.up") {
                        guard position > 0 else { return }
                        recordReorder { try model.reorder(account.id, relativeTo: peers[position - 1].id, before: true, within: scope) }
                    }.disabled(position == 0)
                    Button(authLocalization.string("sort.down", defaultValue: "下移"), systemImage: "arrow.down") {
                        guard position < peers.count - 1 else { return }
                        recordReorder { try model.reorder(account.id, relativeTo: peers[position + 1].id, before: false, within: scope) }
                    }.disabled(position == peers.count - 1)
                }
                Button(authLocalization.string("account.editMore", defaultValue: "编辑账户…"), systemImage: "pencil") { sheet = .edit(account) }
                Button(authLocalization.string("icon.changeMore", defaultValue: "更换图标…"), systemImage: "photo") { sheet = .icon(account.id) }
                Button(account.pinned ? authLocalization.string("account.unpin", defaultValue: "取消置顶") : authLocalization.string("account.pin", defaultValue: "置顶"), systemImage: account.pinned ? "pin.slash" : "pin") {
                    modify(account.id) { $0.pinned.toggle() }
                }
                if account.kind == .hotp {
                    Button(authLocalization.string("hotp.nextCounter", defaultValue: "使用下一个计数…"), systemImage: "arrow.right") { advancing = account.id }.disabled(account.counter == .max)
                }
                Divider()
                Button(authLocalization.string("action.deleteMore", defaultValue: "删除…"), systemImage: "trash", role: .destructive) { removing = account.id }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(isHovered ? Color.primary : Color.secondary.opacity(0.72))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(authLocalization.string("account.actions", defaultValue: "账户操作"))
            .accessibilityLabel(authLocalization.format("account.actionsFor", defaultValue: "%@ 的账户操作", account.title))
            .padding(.trailing, 18)
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? PluginSettingsTheme.Palette.sidebarHoverBackground : Color.clear)
                .padding(.horizontal, 8)
        )
        .onHover { hovering in
            if hovering { hoveredRowID = account.id }
            else if hoveredRowID == account.id { hoveredRowID = nil }
        }
    }

    private func copyableAccountContent(_ account: OTPAccount) -> some View {
        let visibleGroup = activeGroup == nil ? model.library.group(account.groupID) : nil
        let detail = AuthCodeRow.subtitleDetail(group: visibleGroup, tags: account.tags)
        let brandImage = icons.image(for: account)
        return TimelineView(AuthCodeRow.Countdown.schedule()) { tick in
            let display = AuthCodeRow.Display(account, at: tick.date, revealed: model.settingsCodesRevealed)

            Button {
                if model.settingsCanShowCodes, model.copyCode(for: account.id) {
                    copiedID = account.id
                    notice.show(.copied)
                    AccessibilityNotification.Announcement(AuthNotice.copyMessage).post()
                }
            } label: {
                AuthCodeRow(
                    entry: account,
                    display: display,
                    detail: detail,
                    isCopied: copiedID == account.id,
                    brandImage: brandImage
                )
                .padding(.leading, 18)
                .padding(.trailing, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .highPriorityGesture(accountDrag(account.id))
            .help(authLocalization.string("sort.rowHelp", defaultValue: "单击整行复制当前验证码；拖动排序，或拖到分组以移动。"))
            .accessibilityLabel(authLocalization.format("a11y.copy", defaultValue: "复制 %@ 验证码", account.title))
            .accessibilityValue(display.accessibilityValue)
            .privacySensitive()
        }
    }

    private func accountDrag(_ accountID: UUID) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(AuthDropZones.space))
            .updating($dragActive) { _, active, _ in active = true }
            .onChanged { value in
                guard !batch.isActive else { return }
                if drag?.accountID != accountID || drag?.start != value.startLocation {
                    guard let token = model.beginDrag(accountID: accountID) else { return }
                    drag = AccountDrag(accountID: accountID, token: token, start: value.startLocation,
                                       scope: Set(filtered.map(\.id)), point: value.location)
                } else {
                    drag?.point = value.location
                }
            }
            .onEnded { value in
                defer { drag = nil }
                guard !batch.isActive, let current = drag, current.accountID == accountID else { return }
                defer { model.discardDrag(current.token) }
                if let groupID = zones.destination(at: value.location) {
                    recordMove(to: groupID) { try model.acceptDrop(current.token, to: groupID) }
                } else if current.scope == Set(filtered.map(\.id)),
                          let slot = sortSlot(for: current, at: value.location) {
                    recordReorder { try model.acceptReorder(current.token, relativeTo: slot.target,
                                                            before: slot.before, within: current.scope) }
                }
            }
    }

    private func sortSlot(for drag: AccountDrag, at point: CGPoint) -> AuthDropZones.Slot? {
        guard zones.destination(at: point) == nil,
              let source = model.accounts.first(where: { $0.id == drag.accountID }) else { return nil }
        let eligible = Set(model.accounts.lazy
            .filter { $0.pinned == source.pinned && $0.id != source.id && drag.scope.contains($0.id) }
            .map(\.id))
        return zones.slot(at: point, eligible: eligible)
    }

    private func recordReorder(_ action: () throws -> Bool) {
        guard !batch.isActive else { return }
        do { _ = try action() } catch { model.show(error) }
    }

    @discardableResult
    private func recordMove(to groupID: UUID, action: () throws -> Bool) -> Bool {
        do {
            guard try action() else { return false }
            if let group = model.library.group(groupID) { notice.show(.groupMoved(group.displayName)) }
            return true
        } catch {
            model.show(error)
            return false
        }
    }
    private func saveGroup(_ group: AuthGroup?, name: String) throws {
        var library = model.library
        let id: UUID
        if let group {
            try library.renameGroup(group.id, to: name); id = group.id
        } else {
            id = try library.createGroup(named: name).id
        }
        try model.save(library)
        groupID = id; query = ""; notice.show(group == nil ? .groupCreated : .groupRenamed)
    }
    private func deleteGroup(_ group: AuthGroup) {
        model.perform {
            try model.update { try $0.deleteGroup(group.id) }
            if groupID == group.id { groupID = AuthGroup.infrequent.id }
            notice.show(.groupDeleted)
        }
    }
    private func present<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }
    private func modify(_ id: UUID, edit: (inout OTPAccount) -> Void) {
        model.perform {
            try model.update {
                guard let index = $0.accounts.firstIndex(where: { $0.id == id }) else { throw AuthFailure.changed }
                edit(&$0.accounts[index])
            }
        }
    }

    private func selectFile() {
        guard model.settingsCanShowCodes, model.fileTransferID == nil, importPanel == nil else { return }
        model.noteUserInteraction()
        pendingImport = nil
        sheet = .importFormat(group: destination, session: model.session)
    }

    private func openPendingImport() {
        guard let request = pendingImport else { return }
        pendingImport = nil
        // Leave SwiftUI's dismissal transaction before presenting the AppKit picker.
        Task { @MainActor in openImport(request) }
    }

    private func selectQR() {
        openImport(.init(format: .qrImage, group: destination, session: model.session))
    }

    private func openImport(_ request: AuthImportRequest<AuthImportSource>) {
        guard model.settingsCanShowCodes, model.session == request.session,
              model.fileTransferID == nil, importPanel == nil,
              model.library.group(request.group) != nil else { return }
        let types = request.format.allowedContentTypes
        guard !types.isEmpty else { model.show(AuthFailure.unavailable); return }
        model.noteUserInteraction()

        // Only show the native picker after the format sheet has dismissed.
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = types
        panel.prompt = authLocalization.string("action.open", defaultValue: "打开")
        importPanel = panel
        // Do not nest a modal run loop inside a SwiftUI sheet dismissal.
        panel.begin { response in
            let url = response == .OK ? panel.url : nil
            Task { @MainActor in
                guard importPanel === panel else { return }
                importPanel = nil
                guard let url else { return }
                finishImportSelection(url, request: request)
            }
        }
    }

    private func cancelImportPanel() {
        guard let panel = importPanel else { return }
        importPanel = nil
        panel.cancel(nil)
    }

    private func finishImportSelection(_ url: URL, request: AuthImportRequest<AuthImportSource>) {
        guard model.settingsCanShowCodes, model.session == request.session,
              model.fileTransferID == nil, model.library.group(request.group) != nil else { return }
        if request.format == .qrImage {
            model.importFile(from: url, format: .qrImage, password: "", to: request.group) { result in
                switch result {
                case .success: notice.show(.qrImported)
                case .failure(let error): model.show(error)
                }
            }
        } else if let format = request.format.fixedFormat {
            presentImportConfirmation(url, request: request, format: format)
        } else {
            model.inspectFile(from: url, source: request.format) { result in
                switch result {
                case .success(let format): presentImportConfirmation(url, request: request, format: format)
                case .failure(let error): model.show(error)
                }
            }
        }
    }

    private func presentImportConfirmation(_ url: URL, request: AuthImportRequest<AuthImportSource>, format: AuthImportFormat) {
        guard sheet == nil, model.settingsCanShowCodes, model.session == request.session,
              model.library.group(request.group) != nil else { return }
        sheet = .file(url, .init(format: format, group: request.group, session: request.session))
    }
}

private struct AuthSidebarIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isHovered && isEnabled ? Color.primary : Color.secondary)
                .frame(width: 22, height: 22)
                .background(
                    isHovered && isEnabled ? PluginSettingsTheme.Palette.sidebarHoverBackground : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct AuthLockSettings: View {
    @ObservedObject var model: AuthModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.section) {
            Text(authLocalization.string("lock.settings", defaultValue: "锁定设置"))
                .font(PluginTypography.pageTitle.font)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 0) {
                Toggle(isOn: Binding(
                    get: { model.lockEnabled },
                    set: { enabled in Task { await model.setLockEnabled(enabled) } }
                )) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(authLocalization.string("lock.toggle", defaultValue: "锁定验证码"))
                            .font(PluginSettingsTheme.Typography.rowTitle)
                        Text(authLocalization.string("lock.toggle.help", defaultValue: "开启后，需要 Touch ID 或 Mac 登录密码才能查看。"))
                            .font(PluginSettingsTheme.Typography.rowDescription)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .accessibilityLabel(authLocalization.string("lock.toggle", defaultValue: "锁定验证码"))
                .accessibilityHint(authLocalization.string("lock.hint", defaultValue: "开启后需要验证 Mac 用户身份"))
                .disabled(model.busy)
                .padding(PluginSettingsTheme.Spacing.cardContent)

                if model.lockEnabled {
                    PluginSettingsListDivider(.horizontal, leadingInset: PluginSettingsTheme.Spacing.cardContent, trailingInset: PluginSettingsTheme.Spacing.cardContent)
                    HStack(spacing: PluginSettingsTheme.Spacing.rowContentControl) {
                        Text(authLocalization.string("lock.auto", defaultValue: "自动锁定"))
                            .font(PluginSettingsTheme.Typography.rowTitle)
                        Spacer(minLength: 8)
                        Picker(authLocalization.string("lock.auto", defaultValue: "自动锁定"), selection: Binding(
                            get: { model.autoLockPolicy }, set: { model.setAutoLockPolicy($0) }
                        )) {
                            ForEach(AuthAutoLockPolicy.allCases) { option in Text(option.title).tag(option) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 180)
                        .disabled(model.busy)
                    }
                    .padding(PluginSettingsTheme.Spacing.cardContent)
                }
            }
            .pluginSettingsCardBackground(.recessed)

            if let message = model.message {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(authLocalization.string("action.done", defaultValue: "完成")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)
            }
        }
        .padding(22).frame(width: 390)
    }
}

private struct AuthGroupButton: View {
    let group: AuthGroup?
    let count: Int
    let selected: Bool
    let compact: Bool
    let targeting: Bool
    let allowsEditing: Bool
    let select: () -> Void
    let rename: () -> Void
    let remove: () -> Void
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var isHovered = false

    var body: some View {
        if let group {
            button.authDropZone(group.id)
            .contextMenu {
                if allowsEditing, group.isCustom {
                    Button(authLocalization.string("action.rename", defaultValue: "重命名…"), action: rename)
                    Button(authLocalization.string("group.deleteMore", defaultValue: "删除分组…"), role: .destructive, action: remove)
                }
            }
        } else { button }
    }

    private var iconName: String {
        if selected && differentiateWithoutColor { return "checkmark.circle.fill" }
        return group?.icon ?? "square.stack"
    }

    private var backgroundFill: Color {
        if targeting { return Color.accentColor.opacity(0.18) }
        if selected { return PluginSettingsTheme.Palette.sidebarSelectionBackground }
        if isHovered { return PluginSettingsTheme.Palette.sidebarHoverBackground }
        return .clear
    }

    private var button: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 14 : 7, style: .continuous)
        return Button(action: select) {
            HStack(spacing: compact ? 5 : 8) {
                Image(systemName: iconName)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .symbolVariant(selected && !differentiateWithoutColor ? .fill : .none)
                    .foregroundStyle(selected || targeting ? Color.accentColor : Color.secondary)
                    .frame(width: 15)
                    .accessibilityHidden(true)
                Text(group?.displayName ?? authLocalization.string("group.all", defaultValue: "全部"))
                    .lineLimit(1)
                    .font(PluginTypography.detail.font.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.88))
                if !compact { Spacer(minLength: 4) }
                Text(authNumber(count))
                    .font(PluginTypography.caption.font.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, selected && !compact ? 5 : 0)
                    .padding(.vertical, selected && !compact ? 1 : 0)
                    .background(
                        selected && !compact ? Color.accentColor.opacity(0.12) : Color.clear,
                        in: Capsule()
                    )
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, compact ? 10 : 8)
            .frame(minHeight: compact ? 26 : 30)
            .contentShape(shape)
            .background(backgroundFill, in: shape)
            .overlay {
                shape.strokeBorder(targeting ? Color.accentColor : .clear, lineWidth: 1.25)
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityLabel(authAccessibilityList([group?.displayName ?? authLocalization.string("group.all", defaultValue: "全部"), authAccountCount(count)]))
        .help(group?.displayName ?? authLocalization.string("workspace.all", defaultValue: "全部验证码"))
    }
}

private struct AuthGroupSheet: View {
    let group: AuthGroup?
    let apply: (String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var name = ""
    @State private var problem: String?

    private var title: String { group == nil ? authLocalization.string("group.create", defaultValue: "新建分组") : authLocalization.string("group.rename", defaultValue: "重命名分组") }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(PluginTypography.sectionTitle.font).accessibilityAddTraits(.isHeader)
            TextField(authLocalization.string("group.name", defaultValue: "分组名称"), text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle.fill")
                    .font(PluginTypography.detail.font)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(authLocalization.string("action.cancel", defaultValue: "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(group == nil ? authLocalization.string("action.create", defaultValue: "创建") : authLocalization.string("action.save", defaultValue: "保存")) {
                    do { try apply(name) }
                    catch { problem = (error as? AuthFailure ?? .storage).localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent).disabled(AuthGroup.trimmed(name).isEmpty)
            }
        }
        .padding(22).frame(width: 340)
        .defaultFocus($focused, true)
        .onAppear { name = group?.name ?? ""; focused = true }
    }
}


private struct AuthImportFormatSheet: View {
    let choose: (AuthImportSource) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: AuthImportSource?
    @State private var hovered: AuthImportSource?

    var body: some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.section) {
            Text(authLocalization.string("import.chooseFormat", defaultValue: "选择导入格式"))
                .font(PluginTypography.sectionTitle.font)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 8) {
                ForEach(AuthImportSource.allCases, id: \.self) { format in
                    let isSelected = selected == format
                    let isHovered = hovered == format
                    let shape = RoundedRectangle(cornerRadius: PluginSettingsTheme.Radius.card, style: .continuous)
                    Button { selected = format } label: {
                        HStack(alignment: .center, spacing: 12) {
                            Image(systemName: format.icon)
                                .font(.body.weight(.medium))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                .frame(width: 32, height: 32)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.12) : PluginSettingsTheme.Palette.recessedControlBackground,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(format.title)
                                    .font(PluginTypography.body.font.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(format.detail)
                                    .font(PluginTypography.detail.font)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.body)
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            isSelected
                                ? Color.accentColor.opacity(0.08)
                                : (isHovered ? PluginSettingsTheme.Palette.sidebarHoverBackground : PluginSettingsTheme.Palette.recessedControlBackground.opacity(0.5)),
                            in: shape
                        )
                        .overlay {
                            shape.strokeBorder(
                                isSelected ? Color.accentColor.opacity(0.7) : PluginSettingsTheme.Palette.separator.opacity(0.45),
                                lineWidth: isSelected ? 1.25 : 0.75
                            )
                        }
                        .contentShape(shape)
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering { hovered = format }
                        else if hovered == format { hovered = nil }
                    }
                    .accessibilityLabel(authAccessibilityList([format.title, format.detail]))
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(authLocalization.string("import.chooseFormat", defaultValue: "选择导入格式"))

            HStack {
                Spacer()
                Button(authLocalization.string("action.cancel", defaultValue: "取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(authLocalization.string("import.chooseFile", defaultValue: "选择文件…")) {
                    if let selected { choose(selected) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(selected == nil)
            }
        }
        .padding(22)
        .frame(minWidth: 380, idealWidth: 430, maxWidth: 470, alignment: .leading)
    }
}

private struct AuthEntrySheet: View {
    @ObservedObject var model: AuthModel
    let selection: AuthSheet
    let finish: (AuthNotice.Success) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var issuer = ""
    @State private var account = ""
    @State private var secret = ""
    @State private var tags = ""
    @State private var note = ""
    @State private var password = ""
    @State private var verify = ""
    @State private var kind = OTPKind.totp
    @State private var algorithm = OTPAlgorithm.sha1
    @State private var digits = 6
    @State private var period = 30
    @State private var counter = "0"
    private var busy: Bool { model.fileTransferID != nil }
    @State private var errorText: String?
    @FocusState private var exportFocus: ExportFocus?
    @FocusState private var importPasswordFocused: Bool

    private enum ExportFocus: Hashable { case password, confirmation }

    private var title: String {
        switch selection {
        case .add: authLocalization.string("account.add", defaultValue: "添加验证码")
        case .edit: authLocalization.string("account.edit", defaultValue: "编辑账户")
        case .file: authLocalization.string("import.accounts", defaultValue: "导入账户")
        case .export: authLocalization.string("export.encrypted", defaultValue: "导出加密备份")
        default: ""
        }
    }
    private var actionTitle: String {
        if busy { return authLocalization.string("action.processing", defaultValue: "处理中…") }
        if case .export = selection { return authLocalization.string("export.chooseDestination", defaultValue: "选择保存位置…") }
        return authLocalization.string("action.confirm", defaultValue: "确认")
    }
    var body: some View {
        Group {
            if case .export = selection { exportContent }
            else if case let .file(url, request) = selection { importContent(url: url, format: request.format) }
            else { entryContent }
        }
        .interactiveDismissDisabled(busy)
    }

    private var entryContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(PluginTypography.sectionTitle.font)
                .accessibilityAddTraits(.isHeader)
            Form {
                switch selection {
                case .add:
                    Section {
                        SecureField(authLocalization.string("account.setupKey", defaultValue: "设置密钥或 otpauth:// 链接"), text: recordingActivity($secret))
                        TextField(authLocalization.string("account.service", defaultValue: "服务名称"), text: recordingActivity($issuer))
                        TextField(authLocalization.string("account.label", defaultValue: "账户"), text: recordingActivity($account))
                    }
                    Section {
                        TextField(authLocalization.string("account.tags", defaultValue: "标签（以逗号分隔）"), text: recordingActivity($tags))
                        TextField(authLocalization.string("account.note", defaultValue: "备注（可选）"), text: recordingActivity($note))
                    }
                    if !secret.lowercased().hasPrefix("otpauth://") {
                        Section {
                            Picker(authLocalization.string("otp.kind", defaultValue: "类型"), selection: recordingActivity($kind)) { ForEach(OTPKind.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) } }
                            if kind != .steam {
                                Picker(authLocalization.string("otp.algorithm", defaultValue: "算法"), selection: recordingActivity($algorithm)) { ForEach(OTPAlgorithm.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                                Picker(authLocalization.string("otp.digits", defaultValue: "位数"), selection: recordingActivity($digits)) { ForEach(6...8, id: \.self) { Text("\($0)").tag($0) } }
                                if kind == .hotp { TextField(authLocalization.string("hotp.currentCounter", defaultValue: "当前计数"), text: recordingActivity($counter)) }
                                else { TextField(authLocalization.string("otp.period", defaultValue: "周期（秒）"), value: recordingActivity($period), format: .number) }
                            }
                        }
                    }
                case .edit:
                    Section {
                        TextField(authLocalization.string("account.service", defaultValue: "服务名称"), text: recordingActivity($issuer))
                        TextField(authLocalization.string("account.label", defaultValue: "账户"), text: recordingActivity($account))
                    }
                    Section {
                        TextField(authLocalization.string("account.tags", defaultValue: "标签（以逗号分隔）"), text: recordingActivity($tags))
                        TextField(authLocalization.string("account.note", defaultValue: "备注（可选）"), text: recordingActivity($note))
                    }
                default:
                    EmptyView()
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, -12)
            .frame(minHeight: isAddSelection ? (secret.lowercased().hasPrefix("otpauth://") ? 235 : 395) : 185)

            if let errorText {
                Label(errorText, systemImage: "exclamationmark.circle.fill")
                    .font(PluginTypography.detail.font)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                actionButtons
            }
        }
        .padding(22)
        .frame(minWidth: 410, idealWidth: 450)
        .onAppear { if case let .edit(a) = selection { issuer = a.issuer; account = a.account; tags = a.tags.joined(separator: ", "); note = a.note ?? "" } }
    }

    private var isAddSelection: Bool {
        if case .add = selection { return true }
        return false
    }

    private func importContent(url: URL, format: AuthImportFormat) -> some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.section) {
            Text(title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)

            importFileSummary(url: url, format: format)

            if format.requiresPassword {
                importPasswordField
            }

            if let errorText {
                Label {
                    Text(errorText)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .accessibilityHidden(true)
                }
                .font(PluginTypography.detail.font)
                .foregroundStyle(.red)
            }

            Divider()

            ViewThatFits(in: .horizontal) {
                HStack(spacing: PluginSettingsTheme.Spacing.controlCluster) {
                    Spacer(minLength: 0)
                    actionButtons
                }
                VStack(alignment: .trailing, spacing: PluginSettingsTheme.Spacing.controlCluster) {
                    actionButtons
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .controlSize(.regular)
        .padding(22)
        .frame(minWidth: 320, idealWidth: 390, maxWidth: 440, alignment: .leading)
        .defaultFocus($importPasswordFocused, format.requiresPassword)
    }

    private func importFileSummary(url: URL, format: AuthImportFormat) -> some View {
        HStack(alignment: .top, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            Image(systemName: format.icon)
                .font(.system(size: 25, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(authLocalization.string("import.selectedFile", defaultValue: "所选文件"))
                        .font(PluginTypography.detail.font)
                        .foregroundStyle(.secondary)
                    Text(verbatim: url.lastPathComponent)
                        .font(PluginTypography.body.font.weight(.semibold))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(url.lastPathComponent)
                }
                .accessibilityElement(children: .combine)

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text(authLocalization.string("import.formatLabel", defaultValue: "文件格式"))
                        .font(PluginTypography.detail.font)
                        .foregroundStyle(.secondary)
                    Text(format.title)
                        .font(PluginTypography.body.font.weight(.medium))
                    Text(format.detail)
                        .font(PluginTypography.detail.font)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(PluginSettingsTheme.Spacing.cardContent)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pluginSettingsCardBackground(.recessed)
    }

    private var importPasswordField: some View {
        let label = authLocalization.string("import.requiredPassword", defaultValue: "原备份密码")

        return VStack(alignment: .leading, spacing: 7) {
            Text(label)
                .font(PluginTypography.body.font.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)

            SecureField("", text: recordingActivity($password))
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity)
                .focused($importPasswordFocused)
                .accessibilityLabel(label)
        }
    }

    private var exportContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(PluginTypography.sectionTitle.font)
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                Text(authLocalization.string("export.description", defaultValue: "导出账户和分组到加密文件；请把密码另存到安全位置。"))
                    .font(PluginTypography.detail.font).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            exportField(authLocalization.string("export.password", defaultValue: "备份密码（至少 12 个字符）"), text: $password, focus: .password)
            exportField(authLocalization.string("export.confirmPassword", defaultValue: "再次输入密码"), text: $verify, focus: .confirmation)

            if let errorText {
                Text(errorText).font(PluginTypography.detail.font).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    actionButtons
                }
                VStack(alignment: .trailing, spacing: 8) {
                    actionButtons
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(20)
        .frame(idealWidth: 380, maxWidth: 420, alignment: .leading)
        .defaultFocus($exportFocus, .password)
    }

    private func exportField(_ label: String, text: Binding<String>, focus: ExportFocus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(PluginTypography.detail.font)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            SecureField("", text: recordingActivity(text))
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity)
                .focused($exportFocus, equals: focus)
                .accessibilityLabel(label)
        }
    }

    private var missingImportPassword: Bool {
        if case let .file(_, request) = selection, request.format.requiresPassword { return password.isEmpty }
        return false
    }

    private var confirmButton: some View {
        Button(actionTitle) { apply() }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(busy || missingImportPassword)
    }

    @ViewBuilder private var actionButtons: some View {
        Button(authLocalization.string("action.cancel", defaultValue: "取消")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
        confirmButton
    }

    private func recordingActivity<Value>(_ binding: Binding<Value>) -> Binding<Value> {
        Binding(get: { binding.wrappedValue }, set: {
            binding.wrappedValue = $0
            model.noteUserInteraction()
        })
    }

    private var labels: [String] {
        tags.split(whereSeparator: { $0 == "," || $0 == "，" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    private func apply() {
        guard model.settingsCanShowCodes, !busy else { return }
        model.noteUserInteraction()
        let ticket = model.session
        do {
            switch selection {
            case .add(let group):
                var a: OTPAccount
                if secret.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("otpauth://") {
                    a = try OTPAccount.uri(secret)
                    if !issuer.isEmpty { a.issuer = issuer }
                    if !account.isEmpty { a.account = account }
                } else {
                    guard let c = UInt64(counter) else { throw AuthFailure.invalid }
                    a = try OTPAccount(issuer: issuer, account: account, secret: OTPAccount.base32(secret), kind: kind,
                        algorithm: kind == .steam ? .sha1 : algorithm, digits: kind == .steam ? 5 : digits,
                        period: kind == .totp ? period : 30, counter: kind == .hotp ? c : 0)
                }
                if !tags.isEmpty { a.tags = labels }; if !note.isEmpty { a.note = note }; try model.importAccounts(.accounts([a]), to: group); finish(.accountSaved)
            case let .edit(a):
                var list = model.accounts
                guard let i = list.firstIndex(where: { $0.id == a.id }) else { throw AuthFailure.changed }
                list[i].issuer = issuer; list[i].account = account; list[i].tags = labels; list[i].note = note.isEmpty ? nil : note
                try model.update { $0.accounts = list }; finish(.accountUpdated)
            case let .file(url, request):
                guard ticket == request.session else { throw AuthFailure.locked }
                guard !request.format.requiresPassword || !password.isEmpty else { throw AuthFailure.password }
                model.importFile(from: url, format: request.format, password: request.format.requiresPassword ? password : "", to: request.group) { result in
                    switch result {
                    case .success(let counts):
                        finish(.imported(read: counts.read, added: counts.added))
                    case .failure(let error): report(error)
                    }
                }
            case .export:
                guard model.library.canExport else { throw AuthFailure.empty }
                guard password.count >= 12 else { errorText = authLocalization.string("export.passwordShort", defaultValue: "备份密码至少需要 12 个字符。"); return }
                guard password == verify else { errorText = authLocalization.string("export.passwordMismatch", defaultValue: "两次输入的备份密码不一致。"); return }
                errorText = nil
                let panel = NSSavePanel()
                if let backupType = UTType(filenameExtension: "mtauth", conformingTo: .data) {
                    panel.allowedContentTypes = [backupType]
                    panel.nameFieldStringValue = "Authenticator"
                } else {
                    panel.nameFieldStringValue = "Authenticator.mtauth"
                }
                panel.isExtensionHidden = false
                panel.prompt = authLocalization.string("action.save", defaultValue: "保存")
                guard panel.runModal() == .OK, let url = panel.url, ticket == model.session, model.settingsCanShowCodes else { return }
                model.exportBackup(to: url, password: password) { result in
                    switch result {
                    case .success: finish(.backupExported)
                    case .failure(let error): report(error)
                    }
                }
            default:
                break
            }
        } catch { report(error) }
    }
    private func report(_ error: Error) { errorText = (error as? AuthFailure ?? .storage).localizedDescription }
}
