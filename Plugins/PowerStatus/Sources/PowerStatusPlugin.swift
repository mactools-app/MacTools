import SwiftUI
import MacToolsPluginKit

public final class PowerStatusPluginFactory: NSObject, MacToolsPluginBundleFactory {
    public static func makeProvider(context: PluginRuntimeContext) throws -> any PluginProvider {
        PowerStatusPluginProvider(context: context)
    }
}

@MainActor
private struct PowerStatusPluginProvider: PluginProvider {
    let context: PluginRuntimeContext

    func makePlugins() -> [any MacToolsPlugin] {
        [PowerStatusPlugin(context: context, localization: PluginLocalization(bundle: context.resourceBundle))]
    }
}

@MainActor
final class PowerStatusPlugin: MacToolsPlugin {
    var panelItems: [PluginPanelItem] {
        [
            .widget(
                id: "widget",
                initialPlacement: .dashboard,
                descriptor: descriptor,
                state: widgetState,
                content: { [weak self] context in
                    self?.makeView(context: context) ?? AnyView(EmptyView())
                }
            )
            .onVisibilityChange { [weak self] visible in
                self?.viewModel.setPanelVisible(visible)
            },
        ]
    }

    var metadata: PluginMetadata {
        PluginMetadata(
            id: "power-status",
            title: localization.string("metadata.title", defaultValue: "电源状态"),
            iconName: "bolt.circle",
            iconTint: Color(nsColor: .systemYellow),
            order: 25,
            defaultDescription: localization.string(
                "metadata.description",
                defaultValue: "实时查看系统功耗、电池状态和充电信息"
            )
        )
    }

    var descriptor: PluginPanelWidgetDescriptor {
        let snapshot = viewModel.snapshot
        let height: CGFloat
        if snapshot.isDataAvailable {
            height = PowerStatusLayout.contentHeight(
                flowRowCount: PowerStatusLayout.flowRowCount(for: snapshot),
                diagramRowCount: PowerStatusLayout.flowDiagramRowCount(for: snapshot),
                capacityTileCount: PowerStatusLayout.capacityTileCount(for: snapshot),
                voltageCurrentTileCount: PowerStatusLayout.voltageCurrentTileCount(for: snapshot),
                energyAppCount: snapshot.topEnergyApps.count,
                isEnergyAppsExpanded: viewModel.isEnergyAppsExpanded,
                sensorRowCount: viewModel.sensorSnapshot.components.count,
                isSensorsExpanded: viewModel.isSensorsExpanded,
                isDataAvailable: true
            )
        } else {
            height = PowerStatusLayout.emptyContentHeight
        }
        let spanHeight = PluginPanelWidgetLayoutMetrics.default.heightSpan(
            fittingContentHeight: height
        )
        return PluginPanelWidgetDescriptor(
            span: PluginPanelWidgetSpan(width: 4, height: spanHeight)!
        )
    }

    private let viewModel: PowerStatusViewModel
    private let localization: PluginLocalization

    // The widget observes telemetry directly. Only its presentation in the host
    // needs a panel refresh when a new sample arrives.
    private struct Presentation: Equatable {
        let span: PluginPanelWidgetSpan
        let subtitle: String
        let isAvailable: Bool
    }
    private var lastPresentation: Presentation?

    init(
        context: PluginRuntimeContext,
        localization: PluginLocalization = PluginLocalization(bundle: .main),
        viewModel: PowerStatusViewModel = PowerStatusViewModel()
    ) {
        self.viewModel = viewModel
        self.localization = localization
        viewModel.onSnapshotChange = { [weak self] in
            self?.publishIfChanged()
        }
    }

    var onStateChange: (() -> Void)? {
        didSet { lastPresentation = nil }
    }
    var requestPermissionGuidance: ((String) -> Void)?
    var shortcutBindingResolver: ((String) -> ShortcutBinding?)?

    var widgetState: PluginPanelWidgetState {
        PluginPanelWidgetState(
            subtitle: subtitle,
            isActive: viewModel.snapshot.isDataAvailable,
            isEnabled: true,
            isAvailable: viewModel.snapshot.isDataAvailable,
            errorMessage: nil
        )
    }

    func activate(context: PluginRuntimeContext) {
        lastPresentation = nil
        publishIfChanged()
    }

    func deactivate(reason: PluginDeactivationReason) {
        viewModel.setPanelVisible(false)
        lastPresentation = nil
        onStateChange?()
    }

    func refresh() {
        viewModel.refresh()
        if lastPresentation == nil {
            publishIfChanged()
        }
    }

    private func publishIfChanged() {
        guard let onStateChange else { return }
        let presentation = Presentation(
            span: descriptor.span, subtitle: subtitle, isAvailable: viewModel.snapshot.isDataAvailable
        )
        guard presentation != lastPresentation else { return }
        lastPresentation = presentation
        onStateChange()
    }

    func makeView(context: PluginPanelWidgetContext) -> AnyView {
        AnyView(
            PowerStatusComponentView(
                viewModel: viewModel,
                localization: localization,
                onContentHeightChange: context.reportContentHeight
            )
        )
    }

    // MARK: - Private

    private var subtitle: String {
        guard viewModel.snapshot.isDataAvailable else { return "" }
        let power = PowerStatusValueText.wholeWatts(viewModel.snapshot.headerPowerW)
        return "\(viewModel.snapshot.powerSourceText(localization)) · \(power)"
    }
}


extension PowerStatusPlugin: PluginVoiceQueryProviding {
    var voiceQueries: [PluginVoiceQuery] {
        [.init(id: "power-state", title: metadata.title,
               description: "Fresh battery percentage, charging state, AC connection and measured power. No application energy list or other private content.")]
    }
    func readVoiceQuery(id: String) async throws -> String {
        guard id == "power-state" else { throw VoicePowerStateError.unknownQuery }
        let sample = PowerStatusSampler.readSnapshot()
        let value = VoicePowerState(sampledAt: Date.now.ISO8601Format(), available: sample.isDataAvailable,
            batteryPercent: sample.isDataAvailable ? sample.batteryPercent : nil,
            charging: sample.isDataAvailable ? sample.isCharging : nil,
            onAC: sample.isDataAvailable ? sample.isOnAC : nil,
            systemPowerWatts: sample.systemPowerW, acInputWatts: sample.acInputW)
        return String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }
}

private enum VoicePowerStateError: Error { case unknownQuery }
private struct VoicePowerState: Encodable {
    let sampledAt: String
    let available: Bool
    let batteryPercent: Int?
    let charging: Bool?
    let onAC: Bool?
    let systemPowerWatts: Double?
    let acInputWatts: Double?
}
