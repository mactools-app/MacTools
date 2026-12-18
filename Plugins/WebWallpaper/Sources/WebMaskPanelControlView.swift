import MacToolsPluginKit
import SwiftUI

/// Compact control shown in the panel: the plugin name plus a hide/restore
/// button and a settings button. Host rows allow only one primary control, so
/// this custom widget places all of them in one grid cell while keeping the
/// visual footprint of a single list row and one widget.
struct WebMaskPanelControlView: View {
    /// Reports the explicit content height; without it the host allocates no
    /// room and treats the placement as invalid.
    var reportHeight: (CGFloat) -> Void = { _ in }
    /// Preview placements are measured by the host; they must not report a
    /// height back into the preview host.
    var isPreview = false
    /// Plugin name shown on the left side of the row.
    let pluginName: String
    let isHidden: Bool
    /// Deadline of the pending automatic recovery, when hiding has a finite
    /// countdown. The widget renders the remaining time below the name and
    /// updates it once per second without requiring a host rebuild.
    var recoveryDeadline: Date? = nil
    /// Localized template with one `%@` placeholder for the formatted time.
    var countdownTemplate: String = ""
    let hideTitle: String
    let showTitle: String
    let hideShort: String
    let showShort: String
    let settingsShort: String
    let settingsTitle: String
    let onHideAll: () -> Void
    let onOpenSettings: () -> Void

    @Environment(\.pluginComponentTheme) private var theme

    var body: some View {
        Group {
            if isHidden, let recoveryDeadline {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    content(
                        countdown: WebMaskCountdown.text(
                            deadline: recoveryDeadline,
                            now: context.date,
                            template: countdownTemplate
                        )
                    )
                }
            } else {
                content(countdown: nil)
            }
        }
        // Fill the width the host allocates to this row; the name stays on the
        // left and the icons align to the trailing edge.
        .frame(maxWidth: .infinity)
        .frame(height: 34)
        .onAppear {
            guard !isPreview else { return }
            reportHeight(34)
        }
    }

    private func content(countdown: String?) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(pluginName)
                    .font(PluginTypography.caption.font.weight(.medium))
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                if let countdown {
                    Text(countdown)
                        .font(PluginTypography.caption.font)
                        .foregroundStyle(theme.text.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            // Moon hides everything; sun restores it immediately while hidden.
            Button(action: onHideAll) {
                Image(systemName: isHidden ? "sun.max" : "moon.stars")
                    .font(PluginTypography.control.font.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isHidden ? showTitle : hideTitle)
            .help(isHidden ? showTitle : hideTitle)

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
                    .font(PluginTypography.control.font.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(settingsTitle)
            .help(settingsTitle)
        }
    }
}

/// Formats the hide-all countdown shown in the panel widget and its subtitle.
enum WebMaskCountdown {
    /// Rounds up so the first visible value is the full delay and the final
    /// visible value is `0:01`; `0:00` only appears at the deadline itself.
    static func format(_ seconds: TimeInterval) -> String {
        let total = max(Int(ceil(max(seconds, 0))), 0)
        let minutes = total / 60
        let remainder = total % 60
        return String(format: "%d:%02d", minutes, remainder)
    }

    static func text(deadline: Date, now: Date, template: String) -> String {
        let remaining = max(deadline.timeIntervalSince(now), 0)
        return String(format: template, format(remaining))
    }
}

/// Localized labels for the compact panel control.
struct MaskPanelStrings {
    let hideAll: String
    let showAll: String
    let hideShort: String
    let showShort: String
    let settingsShort: String
    let settings: String

    init(localization: PluginLocalization) {
        hideAll = localization.string("panel.control.hideAll", defaultValue: "暂时隐藏全部")
        showAll = localization.string("panel.control.showAll", defaultValue: "立即恢复显示")
        hideShort = localization.string("panel.control.hideShort", defaultValue: "暂隐")
        showShort = localization.string("panel.control.showShort", defaultValue: "即显")
        settingsShort = localization.string("panel.control.settingsShort", defaultValue: "设置")
        settings = localization.string("panel.openSettings", defaultValue: "打开设置…")
    }
}
