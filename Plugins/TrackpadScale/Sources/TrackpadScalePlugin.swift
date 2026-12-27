import AppKit
import Foundation
import SwiftUI
import MacToolsPluginKit

public final class TrackpadScalePluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        TrackpadScalePluginProvider(context: context)
    }
}

@MainActor
private struct TrackpadScalePluginProvider: PluginProvider {
    let context: PluginRuntimeContext
    func makePlugins() -> [any MacToolsPlugin] { [TrackpadScalePlugin(context: context)] }
}

enum TrackpadScaleSettingsSearchEntryID {
    static let measurement = "measurement"
    static let calibration = "calibration"
}

@MainActor
final class TrackpadScalePlugin: MacToolsPlugin, PluginSettingsPresenting,
    PluginSettingsSearchProviding, TrackpadInputServiceConsuming,
    PluginApplicationActivityStateHandling, PluginRuntimeLocalizationRefreshing {
    static let pluginID = "trackpad-scale"

    var metadata: PluginMetadata {
        PluginMetadata(
            id: Self.pluginID,
            title: localization.string("metadata.title", defaultValue: "触控板称重"),
            iconName: "scalemass", iconTint: .accentColor, order: 215,
            defaultDescription: localization.string("metadata.description", defaultValue: "用内置 Force Touch 触控板估算小物件重量（实验性）")
        )
    }
    let model: TrackpadScaleModel
    private let localization: PluginLocalization
    var onStateChange: (() -> Void)?
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?
    var requestSettingsPresentation: (() -> Void)?

    init(context: PluginRuntimeContext) {
        localization = PluginLocalization(bundle: context.resourceBundle)
        model = TrackpadScaleModel(storage: context.storage)
    }

    func refreshLocalization() {
        model.objectWillChange.send()
        onStateChange?()
    }

    var panelItems: [PluginPanelItem] {
        [.row(id: "open-scale", initialPlacement: .featurePanel,
              descriptor: PluginPanelRowDescriptor(controlStyle: .button,
                  menuActionBehavior: .dismissBeforeHandling,
                  buttonTitleProvider: { [localization] in localization.string("open", defaultValue: "打开") }),
              state: PluginPanelRowState(subtitle: metadata.defaultDescription, isOn: false,
                  isEnabled: true, isAvailable: true, detail: nil, errorMessage: nil),
              action: { [weak self] _ in self?.requestSettingsPresentation?() })]
    }

    var settingsSearchEntries: [PluginSettingsSearchEntry] {
        [
            PluginSettingsSearchEntry(
                id: TrackpadScaleSettingsSearchEntryID.measurement,
                title: localization.string("measurement", defaultValue: "称重"),
                description: localization.string(
                    "metadata.description",
                    defaultValue: "用内置 Force Touch 触控板估算小物件重量（实验性）"
                ),
                keywords: [
                    localization.string("reading.title", defaultValue: "估算重量"),
                    localization.string("autoCapture.title", defaultValue: "自动记录"),
                    localization.string("step.autoTare", defaultValue: "自动归零"),
                    localization.string("tare", defaultValue: "归零"),
                ],
                systemImage: "scalemass"
            ),
            PluginSettingsSearchEntry(
                id: TrackpadScaleSettingsSearchEntryID.calibration,
                title: localization.string("calibration.title", defaultValue: "校准"),
                description: localization.string(
                    "calibration.instructions",
                    defaultValue: "先在没有物件时归零，再放置已知重量的物件（1–100 g）。保持同一根手指轻触，稳定后保存。"
                ),
                keywords: [
                    localization.string("calibration", defaultValue: "已知重量校准"),
                    localization.string("knownWeight", defaultValue: "已知重量"),
                    localization.string("saveCalibration", defaultValue: "保存校准"),
                    localization.string("resetCalibration", defaultValue: "重置校准"),
                    localization.string("tare", defaultValue: "归零"),
                ],
                systemImage: "slider.horizontal.3"
            ),
        ]
    }

    var settingsPage: PluginSettingsPage? {
        .form(description: metadata.defaultDescription, sections: [
            PluginSettingsSection(
                id: TrackpadScaleSettingsSearchEntryID.measurement,
                title: localization.string("measurement", defaultValue: "称重"),
                systemImage: "scalemass"
            ) { [self] _ in
                TrackpadScaleView(model: model, localization: self.localization)
            },
            PluginSettingsSection(
                id: TrackpadScaleSettingsSearchEntryID.calibration,
                footer: localization.string("safeUse", defaultValue: "仅轻放小物件，勿用尖锐或重物。不可用于关键测量。")
            ) { [self] _ in
                TrackpadScaleCalibrationView(model: model, localization: self.localization)
            }
        ]).onVisibilityChange { [weak self] visible in
            if !visible {
                self?.model.stop()
                self?.model.setCalibrationExpanded(false)
            }
        }
    }

    func setTrackpadInputService(_ service: any TrackpadInputService) { model.setService(service) }
    func applicationActivityStateDidChange(_ state: PluginApplicationActivityState) {
        if state != .interactive, model.isRunning { model.stop(interrupted: true) }
    }
    func deactivate(reason: PluginDeactivationReason) { model.stop() }
}

// MARK: - Portable preferences

extension TrackpadScalePlugin: PluginPortablePreferencesProviding, PluginPortablePreferencesRestorationReporting,
    PluginPersistentPreferencesChangeSignaling {
    var onPersistentPreferencesChange: (() -> Void)? {
        get { model.onPersistentPreferencesChange }
        set { model.onPersistentPreferencesChange = newValue }
    }

    func makePortablePreferencesBackup() -> Data? { model.portableBackup() }
    func restorePortablePreferences(from data: Data) { _ = restorePortablePreferencesReportingResult(from: data) }
    func restorePortablePreferencesReportingResult(from data: Data) -> Bool {
        guard model.restorePortableBackup(data) else { return false }
        onStateChange?()
        return true
    }
}
