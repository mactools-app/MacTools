import Foundation
import MacToolsPluginKit
import SwiftUI

@MainActor
struct VoiceComputerSettings: View {
    @ObservedObject var plugin: VoiceControlPlugin
    @ObservedObject var model: VoiceConversation
    let pluginID: String
    @State private var showsReadingConsent = false
    var body: some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
            VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                Toggle(model.text("允许电脑交互"), isOn: .init(get: { plugin.computerUse.enabled }, set: { plugin.setComputerInteraction($0) }))
                    .toggleStyle(.switch).disabled(model.active || model.credentialBusy)
                    .accessibilityIdentifier("voice-control.computer-interaction")
                Text(model.text("支持网页、剪贴板、多步应用任务与命令。"))
                    .font(PluginSettingsTheme.Typography.rowDescription).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pluginSettingsSearchAnchor(pluginID: pluginID, entryID: VoiceControlSettingsSearchEntryID.computerInteraction)
            Divider()
            VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                Toggle(model.text("允许读取应用内容"), isOn: .init(get: { plugin.allowsAppReading }, set: {
                    if $0 { showsReadingConsent = true } else { plugin.setAppReadingConsent(false) }
                }))
                    .toggleStyle(.switch)
                    .disabled(model.credentialBusy || (!plugin.allowsAppReading && (model.active || !plugin.computerUse.enabled)))
                    .accessibilityIdentifier("voice-control.app-reading-consent")
                Text(model.text("对话期间，按请求读取的应用内容会发送到 OpenAI。"))
                    .font(PluginSettingsTheme.Typography.rowDescription).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pluginSettingsSearchAnchor(pluginID: pluginID, entryID: VoiceControlSettingsSearchEntryID.appReadingConsent)
        }
        .alert(model.text("允许读取应用内容？"), isPresented: $showsReadingConsent) {
            Button(model.text("允许读取")) { plugin.setAppReadingConsent(true) }
            Button(model.text("取消"), role: .cancel) {}
        } message: {
            Text(model.text("语音助手将在对话期间读取你指定应用的控件和内容，并将请求的数据发送到 OpenAI。停止、关闭助手或撤销此设置会结束读取。输入操作使用你选择的控制模式。"))
        }
    }
}

@MainActor
struct VoiceControlModeSettings: View {
    let plugin: VoiceControlPlugin
    @ObservedObject var model: VoiceConversation
    @ObservedObject private var approvals: VoiceApprovals
    init(plugin: VoiceControlPlugin, model: VoiceConversation) {
        self.plugin = plugin; self.model = model; approvals = model.approvals
    }
    var body: some View {
        PluginSettingsItem(title: model.text("直接控制"),
            description: model.text("对话期间直接执行明确请求的操作与命令。关闭时使用按钮逐项确认。此选择仅保存在本机。")) {
            Toggle(model.text("直接控制"), isOn: .init(get: { approvals.directControlEnabled }, set: { plugin.setDirectControl($0) }))
                .labelsHidden().toggleStyle(.switch)
                .disabled(model.credentialBusy || (!approvals.directControlEnabled && model.active))
                .accessibilityIdentifier("voice-control.direct-control")
        }
    }
}

@MainActor
struct VoiceKeySettings: View {
    @ObservedObject var model: VoiceConversation
    let pluginID: String
    @State private var draftKey = ""
    @State private var editing = false
    var body: some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            HStack(spacing: PluginSettingsTheme.Spacing.controlCluster) {
                Label(model.text(model.credentialStatus), systemImage: "key")
                    .font(PluginSettingsTheme.Typography.rowTitle)
                    .accessibilityIdentifier("voice-control.credential-status")
                Spacer(minLength: 12)
                if model.credentialBusy { ProgressView().controlSize(.small) }
                if model.hasCredentials && !editing {
                    Button(model.text("更换密钥…")) { editing = true }
                        .accessibilityIdentifier("voice-control.replace-key")
                }
                Menu {
                    if model.hasCredentials {
                        Button(model.text("忘记密钥"), role: .destructive) {
                            Task { await model.forgetKey(); draftKey = "" }
                        }
                        Divider()
                    }
                    Section(model.text("故障排查")) {
                        Button(model.text("测试扬声器")) { model.testSpeaker() }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(model.text("连接选项"))
                .accessibilityIdentifier("voice-control.connection-options")
            }.disabled(model.active || model.credentialBusy)
            if editing || !model.hasCredentials {
                HStack(spacing: PluginSettingsTheme.Spacing.controlCluster) {
                    SecureField("", text: $draftKey, prompt: Text(model.text("粘贴你的 API 密钥")))
                        .labelsHidden().textFieldStyle(.roundedBorder)
                        .frame(minWidth: 180, idealWidth: 320, maxWidth: 440)
                        .accessibilityLabel(model.text("粘贴你的 API 密钥"))
                        .accessibilityIdentifier("voice-control.key-input")
                        .onSubmit { save() }
                    Button(model.text("保存密钥")) { save() }
                        .buttonStyle(.borderedProminent)
                        .disabled(draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("voice-control.save-key")
                    if model.hasCredentials {
                        Button(model.text("取消")) { draftKey = ""; editing = false }
                            .accessibilityIdentifier("voice-control.cancel-key-edit")
                    }
                }.disabled(model.active || model.credentialBusy)
            }
            if let message = model.credentialMessage {
                Text(model.text(message)).font(PluginSettingsTheme.Typography.rowDescription)
                    .foregroundStyle(model.credentialError ? Color.red : Color.secondary)
            }
            Divider().padding(.vertical, PluginSettingsTheme.Spacing.rowTitleDescription)
            VoicePricingSettings(model: model)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.bordered).controlSize(.small)
        .pluginSettingsSearchAnchor(pluginID: pluginID, entryID: VoiceControlSettingsSearchEntryID.credentials)
        .onDisappear { draftKey = ""; editing = false }
    }
    private func save() {
        let key = draftKey
        Task { if await model.saveKey(key) { draftKey = ""; editing = false } }
    }
}

@MainActor
private struct VoicePricingSettings: View {
    @ObservedObject var model: VoiceConversation
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
            HStack {
                Text(model.text("语音模型"))
                Spacer(minLength: 12)
                Link(VoiceTools.voiceModelID, destination: modelURL(VoiceTools.voiceModelID))
                    .accessibilityIdentifier("voice-control.voice-model-pricing")
            }
            HStack {
                Text(model.text("指令模型"))
                Spacer(minLength: 12)
                Link(VoiceTools.backendModelID, destination: modelURL(VoiceTools.backendModelID))
                    .accessibilityIdentifier("voice-control.command-model-pricing")
            }
            Text(model.text("US$0.05/分钟，按秒计费"))
                .accessibilityIdentifier("voice-control.voice-rate")
            Text(model.text("连接后，即使无声或麦克风静音也计费。指令处理另按 Token 计费。"))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup(model.text("模型与价格…"), isExpanded: $showsDetails) {
                VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowTitleDescription) {
                    HStack {
                        Text(model.text("本机语音检测"))
                        Spacer(minLength: 12)
                        Text(verbatim: "Silero VAD")
                            .accessibilityIdentifier("voice-control.local-speech-model")
                    }
                    Text(model.text("连接前的语音检测在本机运行，不产生 OpenAI 费用。"))
                        .foregroundStyle(.secondary)
                    Link(model.text("查看 OpenAI 价格"), destination: URL(string: "https://developers.openai.com/api/docs/pricing")!)
                        .accessibilityIdentifier("voice-control.openai-pricing")
                    Text(model.text("参考费率核对日期：2026-10-30。价格可能调整。"))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, PluginSettingsTheme.Spacing.rowTitleDescription)
            }
            .accessibilityIdentifier("voice-control.pricing-details")
        }
        .font(PluginSettingsTheme.Typography.rowDescription)
    }

    private func modelURL(_ id: String) -> URL {
        URL(string: "https://developers.openai.com/api/docs/models/\(id)")!
    }
}

@MainActor
struct VoiceConversationSettings: View {
    @Environment(\.pluginSettingsSearchTarget) private var searchTarget
    let plugin: VoiceControlPlugin
    @ObservedObject var model: VoiceConversation
    let context: PluginSettingsContext
    @State private var showsMoreOptions = false

    static func shouldExpandMoreOptions(
        for target: PluginSettingsSearchTarget?,
        pluginID: String,
        dismissShortcutID: String?
    ) -> Bool {
        guard let dismissShortcutID else { return false }
        return target == PluginSettingsSearchTarget(pluginID: pluginID, entryID: dismissShortcutID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            shortcut("toggle-assistant")
            Divider()
            VoiceControlModeSettings(plugin: plugin, model: model)
                .pluginSettingsSearchAnchor(
                    pluginID: context.pluginID,
                    entryID: VoiceControlSettingsSearchEntryID.directControl
                )
            Divider()
            PluginSettingsItem(title: model.text("说话后连接")) {
                Toggle(model.text("说话后连接"), isOn: Binding(
                    get: { model.connectOnSpeech }, set: { plugin.setConnectOnSpeech($0) }))
                    .labelsHidden().toggleStyle(.switch)
                    .disabled(model.active || model.credentialBusy)
                    .accessibilityIdentifier("voice-control.connect-on-speech")
            }
            .help(model.text("先在本机检测语音，再连接 OpenAI。连接后正常传输对话音频。"))
            .pluginSettingsSearchAnchor(
                pluginID: context.pluginID,
                entryID: VoiceControlSettingsSearchEntryID.connectOnSpeech
            )
            PluginSettingsItem(title: model.text("自动结束闲置对话")) {
                Picker(model.text("自动结束闲置对话"), selection: Binding(
                    get: { model.idleTimeout }, set: { plugin.setIdleTimeout($0) })) {
                    ForEach(VoiceIdleTimeout.allCases, id: \.rawValue) { timeout in
                        Text(timeout.duration.formatted(.units(allowed: [.minutes, .seconds], width: .wide)
                            .locale(PluginRuntimeLocalization.locale))).tag(timeout)
                    }
                }
                .labelsHidden().pickerStyle(.menu)
                .frame(minWidth: 110, idealWidth: 150, maxWidth: 180)
                .disabled(model.active || model.credentialBusy)
                .accessibilityIdentifier("voice-control.idle-timeout")
            }
            .help(model.text("闲置时停止录音并断开连接，浮动面板保持打开。"))
            .pluginSettingsSearchAnchor(
                pluginID: context.pluginID,
                entryID: VoiceControlSettingsSearchEntryID.idleTimeout
            )
            DisclosureGroup(model.text("更多选项"), isExpanded: $showsMoreOptions) {
                shortcut("dismiss-assistant")
                    .padding(.top, PluginSettingsTheme.Spacing.rowContentControl)
            }
            .font(PluginSettingsTheme.Typography.rowDescription)
            .accessibilityIdentifier("voice-control.more-options")
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: searchTarget, initial: true) { _, target in
            if Self.shouldExpandMoreOptions(
                for: target,
                pluginID: context.pluginID,
                dismissShortcutID: context.shortcutItem(definitionID: "dismiss-assistant")?.id
            ) {
                showsMoreOptions = true
            }
        }
    }

    @ViewBuilder
    private func shortcut(_ definitionID: String) -> some View {
        if let item = context.shortcutItem(definitionID: definitionID) {
            PluginSettingsItem(title: item.title, description: item.description) {
                PluginSettingsShortcutRecorderControl(
                    title: item.title, displayText: item.bindingText, canClear: item.canClear,
                    clearTitle: model.text("清除快捷键"),
                    onRecord: { context.recordShortcut($0, for: item.id) },
                    onBeginRecording: { context.beginShortcutRecording(for: item.id) },
                    onClear: { context.clearShortcut(for: item.id) })
            }
            .pluginSettingsSearchAnchor(pluginID: context.pluginID, entryID: item.id)
        }
    }
}

@MainActor
struct VoiceScopeSettings: View {
    let plugin: VoiceControlPlugin
    @ObservedObject var model: VoiceConversation
    let pluginID: String
    @State private var showsFeatures = false
    var body: some View {
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.rowContentControl) {
            HStack {
                Text(voiceAccessSummary(model)).font(PluginSettingsTheme.Typography.rowTitle)
                Spacer(minLength: 12)
                Button(model.text("管理功能…")) { showsFeatures = true }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("voice-control.manage-features")
            }
            .pluginSettingsSearchAnchor(
                pluginID: pluginID,
                entryID: VoiceControlSettingsSearchEntryID.allowedFeatures
            )
            PluginSettingsItem(title: model.text("自动允许新安装的插件")) {
                Toggle(model.text("自动允许新安装的插件"), isOn: Binding(
                    get: { model.featureAccess.automaticallyAllowNewPlugins },
                    set: { plugin.setProviderAccess([:], automaticallyAllowNewPlugins: $0) }))
                    .labelsHidden().toggleStyle(.switch)
                    .disabled(model.active || model.credentialBusy)
                    .accessibilityIdentifier("voice-control.automatically-allow-new-plugins")
            }
            .help(model.text("关闭后保留当前选择，新插件需手动允许。"))
            .pluginSettingsSearchAnchor(
                pluginID: pluginID,
                entryID: VoiceControlSettingsSearchEntryID.automaticallyAllowNewPlugins
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showsFeatures) { VoiceFeatureAccessSheet(plugin: plugin, model: model) }
    }
}

@MainActor
private func voiceAccessSummary(_ model: VoiceConversation) -> String {
    let providers = model.context?.providers() ?? []
    let allowed = providers.filter { model.featureAccess.isAllowed($0.id) }.count
    return String.localizedStringWithFormat(model.text("已允许 %lld 项，共 %lld 项"), allowed, providers.count)
}

/// Keep switch edits local: provider discovery and preference backups must not run per click.
@MainActor
final class VoiceFeatureAccessDraft: ObservableObject {
    let providers: [PluginVoiceProvider]
    private let originalAccess: VoiceFeatureAccess
    @Published private(set) var featureAccess: VoiceFeatureAccess

    init(providers: [PluginVoiceProvider], featureAccess: VoiceFeatureAccess) {
        self.providers = providers.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        originalAccess = featureAccess
        self.featureAccess = featureAccess
    }
    var allowedCount: Int { providers.filter { isAllowed($0.id) }.count }
    var access: [String: Bool] { Dictionary(uniqueKeysWithValues: providers.map { ($0.id, isAllowed($0.id)) }) }
    var changes: [String: Bool] {
        access.filter { originalAccess.isAllowed($0.key) != $0.value }
    }
    func isAllowed(_ id: String) -> Bool { featureAccess.isAllowed(id) }
    func matches(_ query: String) -> [PluginVoiceProvider] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return providers.filter { search.isEmpty || $0.title.localizedStandardContains(search) }
    }
    func setAllowed(_ allowed: Bool, for providers: [PluginVoiceProvider]) {
        guard providers.contains(where: { isAllowed($0.id) != allowed }) else { return }
        featureAccess.setAllowed(allowed, for: Set(providers.map(\.id)))
    }
}

@MainActor
private struct VoiceFeatureAccessSheet: View {
    let plugin: VoiceControlPlugin
    @ObservedObject var model: VoiceConversation
    @StateObject private var draft: VoiceFeatureAccessDraft
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    init(plugin: VoiceControlPlugin, model: VoiceConversation) {
        self.plugin = plugin
        self.model = model
        _draft = StateObject(wrappedValue: VoiceFeatureAccessDraft(
            providers: model.context?.providers() ?? [], featureAccess: model.featureAccess))
    }
    private var editingDisabled: Bool { model.active || model.credentialBusy }
    var body: some View {
        let matches = draft.matches(query)
        let filtered = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: PluginSettingsTheme.Spacing.sectionHeaderContent) {
            HStack {
                Text(model.text("允许的功能")).font(PluginSettingsTheme.Typography.pageTitle)
                Spacer()
                Button(model.text("取消")) { dismiss() }
                    .accessibilityIdentifier("voice-control.features-cancel")
                Button(model.text("完成")) {
                    plugin.setProviderAccess(draft.changes)
                    dismiss()
                }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(editingDisabled)
                    .accessibilityIdentifier("voice-control.features-done")
            }
            Text(String.localizedStringWithFormat(model.text("已允许 %lld 项，共 %lld 项"), draft.allowedCount, draft.providers.count))
                .font(PluginSettingsTheme.Typography.rowDescription).foregroundStyle(.secondary)
            TextField("", text: $query, prompt: Text(model.text("搜索功能")))
                .labelsHidden().textFieldStyle(.roundedBorder)
                .accessibilityLabel(model.text("搜索功能"))
                .accessibilityIdentifier("voice-control.feature-search")
                .focused($searchFocused)
            HStack {
                if filtered {
                    Text(String.localizedStringWithFormat(model.text("找到 %lld 项功能"), matches.count))
                        .font(PluginSettingsTheme.Typography.rowDescription).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.text(filtered ? "允许搜索结果" : "全部允许")) { draft.setAllowed(true, for: matches) }
                    .disabled(editingDisabled || matches.allSatisfy { draft.isAllowed($0.id) })
                    .accessibilityIdentifier("voice-control.features-allow-all")
                Button(model.text(filtered ? "禁止搜索结果" : "全部禁止")) { draft.setAllowed(false, for: matches) }
                    .disabled(editingDisabled || matches.allSatisfy { !draft.isAllowed($0.id) })
                    .accessibilityIdentifier("voice-control.features-allow-none")
            }
            List(matches) { provider in
                Toggle(provider.title, isOn: Binding(get: { draft.isAllowed(provider.id) },
                                                    set: { draft.setAllowed($0, for: [provider]) }))
                    .toggleStyle(.switch).controlSize(.small)
                    .font(PluginSettingsTheme.Typography.rowTitle)
                    .disabled(editingDisabled)
                    .accessibilityIdentifier("voice-control.feature." + provider.id)
            }
            .listStyle(.inset)
            .overlay {
                if matches.isEmpty {
                    if draft.providers.isEmpty {
                        ContentUnavailableView(model.text("没有可用功能"), systemImage: "square.stack")
                    } else { ContentUnavailableView.search(text: query) }
                }
            }
            Text(model.text(model.active ? "请先停止对话，再修改允许的功能。" : "选择“完成”保存更改。将在下一次对话生效。"))
                .font(PluginSettingsTheme.Typography.rowDescription).foregroundStyle(.secondary)
        }
        .padding(PluginSettingsTheme.Spacing.pagePadding)
        .frame(width: 480, height: 500)
        .buttonStyle(.bordered).controlSize(.small)
        .onAppear { searchFocused = true }
        .onExitCommand { dismiss() }
    }
}
