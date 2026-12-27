import AppKit
@preconcurrency import IOKit.hid
import SwiftUI
import MacToolsPluginKit

public final class DeviceBatteryPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        DeviceBatteryPluginProvider(context: context)
    }
}

@MainActor
private struct DeviceBatteryPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [DeviceBatteryPlugin(context: context, localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

enum DeviceBatterySettingsSearchEntryID {
    static let layout = "layout"
    static let sourceInternal = "source.internal"
    static let sourceAppleMobile = "source.apple-mobile"
    static let sourceBluetooth = "source.bluetooth"
    static let sourceVendorHID = "source.vendor-hid"
    static let lowBatteryNotification = "notification.low-battery"
    static let lowBatteryThreshold = "notification.threshold"
}

enum DeviceBatteryInputMonitoringAuthorizationStatus {
    case granted
    case denied
    case unknown
}

@MainActor
final class DeviceBatteryPlugin: MacToolsPlugin, PluginApplicationActivityStateHandling, PluginSettingsSearchProviding {
    static let pluginID = "device-battery"
    var panelItems: [PluginPanelItem] {
        return [
            .widget(id: "widget", initialPlacement: .dashboard,
                    descriptor: descriptor, state: widgetState,
                    content: { [weak self] context in
                        self?.makeView(context: context) ?? AnyView(EmptyView())
                    })
                .onVisibilityChange { [weak self] visible in
                    if visible { self?.panelItemDidBecomeVisible("widget") }
                    else { self?.panelItemDidBecomeHidden("widget") }
                },
        ]
    }

    private enum ControlID {
        static let openInputMonitoring = "open-input-monitoring"
    }

    private enum PermissionID {
        static let inputMonitoring = "input-monitoring"
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: Self.pluginID,
            title: localization.string("metadata.title", defaultValue: "设备电量"),
            iconName: "battery.75percent",
            iconTint: Color(nsColor: .systemGreen),
            order: 20,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "查看 Mac、Apple 移动设备、蓝牙外设和雷柏鼠标电量"
            )
        )
    }

    var descriptor: PluginPanelWidgetDescriptor {
        PluginPanelWidgetDescriptor(span: componentSpan)
    }

    private let viewModel: DeviceBatteryViewModel
    private let store: DeviceBatteryStore
    private let localization: PluginLocalization
    private let inputMonitoringAuthorizationStatus: () -> DeviceBatteryInputMonitoringAuthorizationStatus
    private let lowBatteryNotificationController: DeviceBatteryLowBatteryNotificationController

    private var componentSpan: PluginPanelWidgetSpan {
        let visibleItemCount = viewModel.snapshot.visibleItems.count
        return PluginPanelWidgetSpan(
            width: DeviceBatteryComponentLayout.width,
            height: DeviceBatteryComponentLayout.spanHeight(
                mode: store.layoutMode,
                visibleItemCount: visibleItemCount
            )
        )!
    }

    convenience init(
        context: PluginRuntimeContext,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.init(
            context: context,
            viewModel: DeviceBatteryViewModel(
                sampler: DeviceBatterySampler(localization: localization),
                vendorHIDMonitor: VendorHIDBatteryMonitor(localization: localization),
                powerSourceObserver: SystemDeviceBatteryPowerSourceObserver(),
                bluetoothConnectionObserver: SystemDeviceBatteryBluetoothConnectionObserver(),
                localization: localization
            ),
            localization: localization
        )
    }

    convenience init(
        context: PluginRuntimeContext,
        viewModel: DeviceBatteryViewModel,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.init(
            context: context,
            viewModel: viewModel,
            localization: localization,
            inputMonitoringAuthorizationStatus: Self.currentInputMonitoringAuthorizationStatus
        )
    }

    init(
        context: PluginRuntimeContext,
        viewModel: DeviceBatteryViewModel,
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        inputMonitoringAuthorizationStatus: @escaping () -> DeviceBatteryInputMonitoringAuthorizationStatus,
        lowBatteryNotifier: any DeviceBatteryLowBatteryNotifying = DeviceBatteryUserNotificationCenterNotifier()
    ) {
        self.viewModel = viewModel
        self.store = DeviceBatteryStore(storage: context.storage)
        self.localization = localization
        self.inputMonitoringAuthorizationStatus = inputMonitoringAuthorizationStatus
        self.lowBatteryNotificationController = DeviceBatteryLowBatteryNotificationController(notifier: lowBatteryNotifier)
        viewModel.setLowBatteryMonitoringEnabled(store.lowBatteryNotificationEnabled)
        viewModel.onSnapshotChange = { [weak self] in
            self?.handleSnapshotChange()
        }
    }

    var onStateChange: (() -> Void)? {
        didSet {
            viewModel.onSnapshotChange = { [weak self] in
                self?.handleSnapshotChange()
            }
        }
    }
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    var widgetState: PluginPanelWidgetState {
        PluginPanelWidgetState(
            subtitle: viewModel.snapshot.subtitle(localization: localization),
            isActive: !viewModel.snapshot.visibleItems.isEmpty,
            isEnabled: true,
            isAvailable: true,
            errorMessage: viewModel.snapshot.errorMessage(localization: localization)
        )
    }

    var permissionRequirements: [PluginPermissionRequirement] {
        [
            PluginPermissionRequirement(
                id: PermissionID.inputMonitoring,
                kind: .inputMonitoring,
                title: localization.string("permission.inputMonitoring.title", defaultValue: "输入监控授权"),
                description: localization.string(
                    "permission.inputMonitoring.description",
                    defaultValue: "用于读取已适配厂商 HID 鼠标的电量、充电状态、设备型号和名称。"
                )
            )
        ]
    }

    var settingsSearchEntries: [PluginSettingsSearchEntry] {
        let sourcesSectionTitle = localization.string("settings.sources.title", defaultValue: "显示内容")
        let notificationSectionTitle = localization.string("settings.notification.title", defaultValue: "低电量通知")
        let lowBatteryTitle = localization.string(
            "settings.notification.lowBattery.title",
            defaultValue: "发送低电量通知"
        )
        var entries: [PluginSettingsSearchEntry] = [
            PluginSettingsSearchEntry(
                id: DeviceBatterySettingsSearchEntryID.layout,
                title: localization.string("settings.layout.title", defaultValue: "组件布局"),
                description: localization.string(
                    "configuration.description",
                    defaultValue: "选择组件面板布局和显示内容。"
                ),
                keywords: DeviceBatteryLayoutMode.allCases.flatMap { mode in
                    [mode.title(localization: localization), mode.subtitle(localization: localization)]
                },
                systemImage: "rectangle.grid.2x2"
            ),
            PluginSettingsSearchEntry(
                id: DeviceBatterySettingsSearchEntryID.sourceInternal,
                title: localization.string("settings.source.internal.title", defaultValue: "Mac 内置电池"),
                description: localization.string(
                    "settings.source.internal.description",
                    defaultValue: "显示本机电量、充电状态和剩余时间。"
                ),
                keywords: [sourcesSectionTitle],
                systemImage: DeviceBatteryKind.internalBattery.iconName
            ),
            PluginSettingsSearchEntry(
                id: DeviceBatterySettingsSearchEntryID.sourceAppleMobile,
                title: localization.string(
                    "settings.source.appleMobile.title",
                    defaultValue: "iPhone、iPad 与 Apple Watch"
                ),
                description: localization.string(
                    "settings.source.appleMobile.description",
                    defaultValue: "读取已信任并通过 USB 或 Wi-Fi 连接的 Apple 移动设备。"
                ),
                keywords: [sourcesSectionTitle],
                systemImage: DeviceBatteryKind.phone.iconName
            ),
            PluginSettingsSearchEntry(
                id: DeviceBatterySettingsSearchEntryID.sourceBluetooth,
                title: localization.string("settings.source.bluetooth.title", defaultValue: "蓝牙与 Apple 外设"),
                description: localization.string(
                    "settings.source.bluetooth.description",
                    defaultValue: "读取系统可见的蓝牙设备、AirPods 分体电量和 Magic 外设。"
                ),
                keywords: [sourcesSectionTitle],
                systemImage: DeviceBatteryKind.bluetooth.iconName
            ),
            PluginSettingsSearchEntry(
                id: DeviceBatterySettingsSearchEntryID.sourceVendorHID,
                title: localization.string("settings.source.vendorHID.title", defaultValue: "厂商 HID 鼠标"),
                description: localization.string(
                    "settings.source.vendorHID.description",
                    defaultValue: "读取已适配鼠标的电量、充电状态、设备型号和名称。"
                ),
                keywords: [sourcesSectionTitle, "HID", "Rapoo", "MCHOSE"],
                systemImage: DeviceBatteryKind.vendorHIDMouse.iconName
            ),
            PluginSettingsSearchEntry(
                id: DeviceBatterySettingsSearchEntryID.lowBatteryNotification,
                title: lowBatteryTitle,
                description: localization.string(
                    "settings.notification.lowBattery.description",
                    defaultValue: "设备电量低于阈值时发送系统通知。"
                ),
                keywords: [notificationSectionTitle],
                systemImage: "bell.badge"
            ),
        ]
        if store.lowBatteryNotificationEnabled {
            entries.append(
                PluginSettingsSearchEntry(
                    id: DeviceBatterySettingsSearchEntryID.lowBatteryThreshold,
                    title: localization.string("settings.notification.threshold.title", defaultValue: "通知阈值"),
                    description: localization.string(
                        "settings.notification.threshold.description",
                        defaultValue: "低于此百分比时提醒。"
                    ),
                    keywords: [notificationSectionTitle, lowBatteryTitle],
                    systemImage: "bell.badge"
                )
            )
        }
        return entries
    }

    var settingsPage: PluginSettingsPage? {
        .form(
            description: localization.string(
                "configuration.description",
                defaultValue: "选择组件面板布局和显示内容。"
            ),
            sections: [
                PluginSettingsSection(
                    id: "layout",
                    title: localization.string("settings.layout.title", defaultValue: "组件布局"),
                    systemImage: "rectangle.grid.2x2",
                    presentation: .edgeToEdge
                ) { [store, localization, weak self] _ in
                    DeviceBatterySettingsView(
                        store: store,
                        localization: localization,
                        onChange: {
                            self?.onStateChange?()
                        },
                        section: .layout
                    )
                },
                PluginSettingsSection(
                    id: "sources",
                    title: localization.string("settings.sources.title", defaultValue: "显示内容"),
                    systemImage: "bolt.horizontal.circle",
                    presentation: .edgeToEdge
                ) { [store, viewModel, localization, weak self] _ in
                    DeviceBatterySettingsView(
                        store: store,
                        localization: localization,
                        onChange: {
                            viewModel.updateSources(
                                includeInternalBattery: store.showInternalBattery,
                                includeBluetoothDevices: store.showBluetoothDevices,
                                includeAppleMobileDevices: store.showAppleMobileDevices,
                                includeVendorHIDDevices: store.showVendorHIDDevices
                            )
                            self?.onStateChange?()
                        },
                        section: .sources
                    )
                },
                PluginSettingsSection(
                    id: "notifications",
                    title: localization.string("settings.notification.title", defaultValue: "低电量通知"),
                    systemImage: "bell.badge",
                    presentation: .edgeToEdge
                ) { [store, viewModel, localization, lowBatteryNotificationController, weak self] _ in
                    DeviceBatterySettingsView(
                        store: store,
                        localization: localization,
                        onChange: {},
                        onNotificationSettingsChange: {
                            if store.lowBatteryNotificationEnabled {
                                lowBatteryNotificationController.requestAuthorization {
                                    lowBatteryNotificationController.evaluate(
                                        snapshot: viewModel.snapshot,
                                        isEnabled: store.lowBatteryNotificationEnabled,
                                        threshold: store.lowBatteryNotificationThreshold,
                                        localization: localization
                                    )
                                }
                            }
                            viewModel.setLowBatteryMonitoringEnabled(
                                store.lowBatteryNotificationEnabled
                            )
                            lowBatteryNotificationController.evaluate(
                                snapshot: viewModel.snapshot,
                                isEnabled: store.lowBatteryNotificationEnabled,
                                threshold: store.lowBatteryNotificationThreshold,
                                localization: localization
                            )
                            self?.onStateChange?()
                        },
                        section: .notifications
                    )
                }
            ]
        )
    }

    func activate(context: PluginRuntimeContext) {
        viewModel.start(
            includeInternalBattery: store.showInternalBattery,
            includeBluetoothDevices: store.showBluetoothDevices,
            includeAppleMobileDevices: store.showAppleMobileDevices,
            includeVendorHIDDevices: store.showVendorHIDDevices
        )
        onStateChange?()
    }

    func deactivate(reason: PluginDeactivationReason) {
        viewModel.stop()
        onStateChange?()
    }

    func refresh() {
        viewModel.refresh(
            includeInternalBattery: store.showInternalBattery,
            includeBluetoothDevices: store.showBluetoothDevices,
            includeAppleMobileDevices: store.showAppleMobileDevices,
            includeVendorHIDDevices: store.showVendorHIDDevices
        )
        onStateChange?()
    }

    func panelItemDidBecomeVisible(_ surface: String) {
        guard surface == "widget" else {
            return
        }

        viewModel.setComponentPanelVisible(true)
    }

    func panelItemDidBecomeHidden(_ surface: String) {
        guard surface == "widget" else {
            return
        }

        viewModel.setComponentPanelVisible(false)
    }

    func applicationActivityStateDidChange(_ state: PluginApplicationActivityState) {
        viewModel.setApplicationActivityState(state)
    }

    func makeView(context: PluginPanelWidgetContext) -> AnyView {
        AnyView(
            DeviceBatteryComponentView(
                viewModel: viewModel,
                store: store,
                localization: localization,
                openSettings: openInputMonitoringSettings
            )
        )
    }

    func permissionState(for permissionID: String) -> PluginPermissionState {
        switch permissionID {
        case PermissionID.inputMonitoring:
            return inputMonitoringPermissionState
        default:
            return PluginPermissionState(isGranted: true, footnote: nil)
        }
    }

    func handlePermissionAction(id: String) {
        guard id == PermissionID.inputMonitoring else {
            return
        }

        openInputMonitoringSettings()
    }

    func handleSettingsAction(_ action: PluginSettingsAction) {
        if case let .invoke(controlID) = action,
           controlID == ControlID.openInputMonitoring {
            openInputMonitoringSettings()
        }
    }

    func handleShortcutAction(id: String) {}

    private func handleSnapshotChange() {
        lowBatteryNotificationController.evaluate(
            snapshot: viewModel.snapshot,
            isEnabled: store.lowBatteryNotificationEnabled,
            threshold: store.lowBatteryNotificationThreshold,
            localization: localization
        )
        onStateChange?()
    }

    private var inputMonitoringPermissionState: PluginPermissionState {
        let authorizationStatus = inputMonitoringAuthorizationStatus()
        if viewModel.snapshot.vendorHIDState == .permissionDenied,
           authorizationStatus != .granted {
            return PluginPermissionState(
                isGranted: false,
                footnote: localization.string(
                    "permission.inputMonitoring.openSettingsFootnote",
                    defaultValue: "前往系统设置 → 隐私与安全性 → 输入监控，允许 MacTools。"
                )
            )
        }

        switch authorizationStatus {
        case .granted:
            return PluginPermissionState(
                isGranted: true,
                footnote: inputMonitoringGrantedFootnote
            )
        case .denied, .unknown:
            return PluginPermissionState(
                isGranted: false,
                footnote: inputMonitoringUnauthorizedFootnote
            )
        }
    }

    private var inputMonitoringGrantedFootnote: String {
        switch viewModel.snapshot.vendorHIDState {
        case .connected:
            return localization.string(
                "permission.inputMonitoring.granted.connected",
                defaultValue: "已允许 MacTools 使用输入监控，并已读取到厂商 HID 鼠标信息。"
            )
        case .failed(let message):
            return localization.format(
                "permission.inputMonitoring.granted.failed",
                defaultValue: "已允许 MacTools 使用输入监控。最近读取厂商 HID 鼠标失败：%@",
                message
            )
        case .idle, .scanning, .waitingForReport, .noDevice, .permissionDenied:
            return localization.string(
                "permission.inputMonitoring.granted.default",
                defaultValue: "已允许 MacTools 使用输入监控，可读取已适配厂商 HID 鼠标信息。"
            )
        }
    }

    private var inputMonitoringUnauthorizedFootnote: String {
        switch viewModel.snapshot.vendorHIDState {
        case .permissionDenied:
            return localization.string(
                "permission.inputMonitoring.openSettingsFootnote",
                defaultValue: "前往系统设置 → 隐私与安全性 → 输入监控，允许 MacTools。"
            )
        case .failed(let message):
            return localization.format(
                "permission.inputMonitoring.unauthorized.failed",
                defaultValue: "授权后可读取厂商 HID 鼠标信息。最近读取失败：%@",
                message
            )
        case .idle, .scanning, .waitingForReport, .connected, .noDevice:
            return localization.string(
                "permission.inputMonitoring.unauthorized.default",
                defaultValue: "授权后可读取厂商 HID 鼠标信息；未授权不影响 Mac 内置电池、系统蓝牙设备和 Apple 外设电量。"
            )
        }
    }

    private static func currentInputMonitoringAuthorizationStatus() -> DeviceBatteryInputMonitoringAuthorizationStatus {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted:
            return .granted
        case kIOHIDAccessTypeDenied:
            return .denied
        case kIOHIDAccessTypeUnknown:
            return .unknown
        default:
            return .unknown
        }
    }

    private func openInputMonitoringSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else {
            return
        }

        NSWorkspace.shared.open(url)
    }
}

extension DeviceBatteryPlugin: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    var onPersistentPreferencesChange: (() -> Void)? {
        get { store.onPersistentPreferencesChange }
        set { store.onPersistentPreferencesChange = newValue }
    }
    func makePortablePreferencesBackup() -> Data? { store.portableBackup() }
    func restorePortablePreferences(from data: Data) { _ = restorePortablePreferencesReportingResult(from: data) }
    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        guard store.restorePortableBackup(data) else { return false }
        viewModel.setLowBatteryMonitoringEnabled(store.lowBatteryNotificationEnabled)
        viewModel.updateSources(
            includeInternalBattery: store.showInternalBattery, includeBluetoothDevices: store.showBluetoothDevices,
            includeAppleMobileDevices: store.showAppleMobileDevices, includeVendorHIDDevices: store.showVendorHIDDevices
        )
        onStateChange?()
        return true
    }
}

@MainActor
extension DeviceBatteryPlugin: PluginVoiceQueryProviding {
    var voiceQueries: [PluginVoiceQuery] {
        [.init(id: "accessories", title: metadata.title,
               description: "Last observed battery and connection, with sample times. Only noDevices indicates a completed empty scan. When sampling is paused, data is historical.",
               includesPrivateContent: true,
               confirmation: .init(
                   title: metadata.title,
                   message: localization.string("voice.share.message", defaultValue: "将设备名称和电量发送至 OpenAI？"),
                   confirmButtonTitle: localization.string("voice.share.button", defaultValue: "允许")
               ))]
    }

    func readVoiceQuery(id: String) async throws -> String {
        guard id == "accessories" else { throw CocoaError(.featureUnsupported) }
        return try Self.voiceSample(viewModel.snapshot, sampling: viewModel.isSamplingEnabled)
    }

    static func voiceSample(_ snapshot: DeviceBatterySnapshot, sampling: Bool) throws -> String {
        let status = switch snapshot.accessState {
        case .idle: "unsampled"
        case .scanning: "scanning"
        case .ready: "ready"
        case .noDevices: snapshot.lastUpdated == nil ? "unsampled" : "noDevices"
        case .permissionDenied: "permissionDenied"
        case .failed: "failed"
        }
        let items = snapshot.visibleItems.prefix(40).map { item -> [String: Any] in
            var row: [String: Any] = ["name": String(item.name.prefix(80)), "lastObservedConnected": item.isConnected]
            row["percent"] = item.level
            row["updatedAt"] = item.lastUpdated?.ISO8601Format()
            return row
        }
        var value: [String: Any] = [
            "status": status, "sampling": sampling, "devices": items, "truncated": snapshot.items.count > items.count
        ]
        value["lastSampleAt"] = snapshot.lastUpdated?.ISO8601Format()
        value["ageSeconds"] = snapshot.lastUpdated.map { max(0, -$0.timeIntervalSinceNow) }
        if snapshot.vendorHIDState.isError { value["partial"] = true }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}
