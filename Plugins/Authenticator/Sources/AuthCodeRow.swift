import MacToolsPluginKit
import SwiftUI

/// A row label shared by the panel and workspace; callers own copy and drag actions.
struct AuthCodeRow: View {
    let entry: OTPAccount
    let display: Display
    var detail: String = ""
    var compact = false
    var isCopied = false
    var brandImage: AuthBrandIcon? = nil
    @Environment(\.colorScheme) private var colorScheme
    var secondary: Color = Color(nsColor: .secondaryLabelColor)

    static let workspaceIconSize: CGFloat = 38
    static let compactIconSize: CGFloat = 30
    static let workspaceSpacing: CGFloat = 14
    static let compactSpacing: CGFloat = 10

    nonisolated static func subtitleDetail(group: AuthGroup?, tags: [String]) -> String {
        let groupKey = group.map { AuthGroup.nameKey($0.isCustom ? $0.name : $0.displayName) }
        let visibleTags = tags.compactMap { tag -> String? in
            let label = AuthGroup.trimmed(tag)
            let hasMarker = label.hasPrefix("#") || label.hasPrefix("＃")
            let name = hasMarker ? AuthGroup.trimmed(String(label.dropFirst())) : label
            // Group membership is independent of tags. Only omit their duplicate visual label.
            guard !name.isEmpty, groupKey != AuthGroup.nameKey(label),
                  !hasMarker || groupKey != AuthGroup.nameKey(name) else { return nil }
            return "#" + name
        }
        return ([group?.displayName].compactMap { $0 } + visibleTags).joined(separator: " · ")
    }

    struct Countdown: Equatable {
        let seconds: Int
        let period: Int

        var remainingFraction: Double { Double(seconds) / Double(period) }
        var isExpiring: Bool { (1...5).contains(seconds) }

        static func schedule(from date: Date = .now) -> PeriodicTimelineSchedule {
            // Every supported period is a whole number of seconds since the Unix epoch.
            let second = date.timeIntervalSince1970.rounded(.down)
            return .periodic(from: Date(timeIntervalSince1970: second), by: 1)
        }
    }

    nonisolated static var pinnedAccessibilityStatus: String {
        authLocalization.string("account.pinned", defaultValue: "已置顶")
    }

    struct Display {
        let current: String
        let next: String?
        let countdown: Countdown?
        let revealed: Bool
        let isPinned: Bool

        init(_ entry: OTPAccount, at date: Date, revealed: Bool) {
            self.revealed = revealed
            isPinned = entry.pinned
            let mask = String(repeating: "•", count: entry.digits)
            current = OTPAccount.groupedCode(revealed ? entry.code(at: date) : mask)
            next = entry.kind == .hotp ? nil : (revealed ? entry.nextCode(after: date) : mask).map(OTPAccount.groupedCode)
            countdown = entry.kind == .hotp ? nil : Countdown(seconds: entry.secondsRemaining(at: date), period: entry.period)
        }

        var accessibilityValue: String {
            var parts = isPinned ? [AuthCodeRow.pinnedAccessibilityStatus] : []
            parts.append(revealed ? current : authLocalization.string("a11y.hidden", defaultValue: "已隐藏验证码"))
            if let countdown {
                parts.append(authLocalization.format("a11y.seconds", defaultValue: "剩余 %@ 秒", authNumber(countdown.seconds)))
                if countdown.isExpiring { parts.append(authLocalization.string("a11y.expiring", defaultValue: "即将过期")) }
            } else {
                parts.append("HOTP")
            }
            if revealed, let next { parts.append(authLocalization.format("a11y.next", defaultValue: "下一个：%@", next)) }
            return authAccessibilityList(parts)
        }
    }

    var body: some View {
        let iconSize = compact ? Self.compactIconSize : Self.workspaceIconSize
        let currentSize: CGFloat = compact ? 20 : 24
        let isExpiring = display.revealed && display.countdown?.isExpiring == true
        HStack(alignment: .center, spacing: compact ? Self.compactSpacing : Self.workspaceSpacing) {
            serviceIcon
                .frame(width: iconSize, height: iconSize)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: compact ? 1 : 2) {
                HStack(spacing: 4) {
                    Text(entry.title)
                        .font(compact ? PluginTypography.body.font.weight(.semibold) : PluginTypography.sectionTitle.font)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if entry.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: compact ? 8 : 9, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                    }
                }
                let identity = entry.account == entry.title ? "" : entry.account
                let caption = [identity, detail].filter { !$0.isEmpty }.joined(separator: " · ")
                if !caption.isEmpty {
                    Text(caption)
                        .font(PluginTypography.caption.font)
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(display.current)
                    .font(.system(size: currentSize, weight: display.revealed ? .semibold : .regular))
                    .tracking(display.revealed ? (compact ? 0.6 : 1.0) : (compact ? 0.8 : 1.2))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(codeForeground(isExpiring: isExpiring))
                    .padding(.top, compact ? 1 : 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailingStatus
                .foregroundStyle(secondary)
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(minHeight: compact ? 50 : 58)
    }

    private func codeForeground(isExpiring: Bool) -> Color {
        if isExpiring { return expiryColor }
        return display.revealed ? Color.primary : secondary.opacity(0.68)
    }

    @ViewBuilder
    private var trailingStatus: some View {
        HStack(spacing: compact ? 8 : 12) {
            if isCopied {
                copiedIndicator
                    .transition(.opacity.combined(with: .scale(scale: 0.88)))
            } else if let countdown = display.countdown {
                countdownRing(countdown)
                    .transition(.opacity)
            } else {
                hotpBadge
                    .transition(.opacity)
            }

            if let next = display.next {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(authLocalization.string("codes.next", defaultValue: "下一个"))
                        .font(PluginTypography.caption.font)
                        .foregroundStyle(secondary.opacity(0.85))
                    Text(next)
                        .font(.system(size: compact ? 13 : 15, weight: .medium))
                        .tracking(display.revealed ? 0.3 : 0.6)
                        .monospacedDigit()
                        .foregroundStyle(display.revealed ? secondary : secondary.opacity(0.6))
                        .lineLimit(1)
                }
                .frame(minWidth: compact ? 56 : 68, alignment: .trailing)
            }
        }
    }

    private var copiedIndicator: some View {
        let diameter: CGFloat = compact ? 28 : 32
        return Image(systemName: "checkmark")
            .font(.system(size: compact ? 12 : 14, weight: .semibold))
            .foregroundStyle(Color(nsColor: .systemGreen))
            .frame(width: diameter, height: diameter)
            .background(Color(nsColor: .systemGreen).opacity(0.14), in: Circle())
            .accessibilityHidden(true)
    }

    private var hotpBadge: some View {
        Text("HOTP")
            .font(PluginTypography.caption.font.weight(.medium))
            .foregroundStyle(secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(secondary.opacity(0.12), in: Capsule())
    }

    private var expiryColor: Color {
        // Keep both the thin arc and the small countdown legible in either appearance.
        colorScheme == .dark ? Color(red: 1, green: 0.45, blue: 0.43) : Color(red: 0.69, green: 0.13, blue: 0.16)
    }

    private func countdownRing(_ countdown: Countdown) -> some View {
        let stroke: CGFloat = compact ? 2.2 : 2.5
        let diameter: CGFloat = compact ? 28 : 32
        let ink = countdown.isExpiring ? expiryColor : secondary
        return ZStack {
            if countdown.isExpiring {
                Circle().fill(ink.opacity(0.10))
            }
            Circle().strokeBorder(ink.opacity(0.18), lineWidth: stroke)
            Circle().trim(from: 0, to: countdown.remainingFraction)
                .stroke(ink, style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(stroke / 2)
            Text(authNumber(countdown.seconds))
                .font(PluginTypography.caption.font.weight(.semibold)).monospacedDigit()
                .foregroundStyle(ink).lineLimit(1).minimumScaleFactor(0.75)
                .padding(.horizontal, stroke + 1)
        }
        .frame(width: diameter, height: diameter)
        // Step with the real remaining seconds without interpolating across a rollover.
        .animation(nil, value: countdown)
        .accessibilityHidden(true) // The enclosing row exposes the countdown and expiry status.
    }

    @ViewBuilder private var serviceIcon: some View {
        let cornerRadius: CGFloat = compact ? 7.5 : 9.5
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if let brandImage {
            Image(nsImage: brandImage.image)
                .renderingMode(brandImage.image.isTemplate ? .template : .original)
                .resizable().scaledToFit()
                .foregroundStyle(.primary)
                .padding(compact ? 4 : 5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    AuthBrandIcon.backdropColor(
                        for: brandImage.backdrop,
                        colorScheme: colorScheme,
                        fallback: colorScheme == .dark ? Color.white.opacity(0.06) : Color.primary.opacity(0.03)
                    ),
                    in: shape
                )
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.5)
                }
        } else {
            let tint = fallbackTint(for: entry.title)
            Text(String(entry.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased())
                .font(.system(size: compact ? 13 : 16, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(tint.opacity(colorScheme == .dark ? 0.20 : 0.12), in: shape)
                .overlay {
                    shape.strokeBorder(tint.opacity(colorScheme == .dark ? 0.28 : 0.18), lineWidth: 0.5)
                }
        }
    }

    private func fallbackTint(for title: String) -> Color {
        let palette: [Color] = [
            Color(nsColor: .systemBlue),
            Color(nsColor: .systemIndigo),
            Color(nsColor: .systemTeal),
            Color(nsColor: .systemPurple),
            Color(nsColor: .systemOrange),
            Color(nsColor: .systemGreen),
            Color(nsColor: .systemPink),
        ]
        let hash = title.lowercased().utf8.reduce(5381) { ($0 &* 33) &+ Int($1) }
        return palette[abs(hash) % palette.count]
    }
}

extension AuthBrandIcon {
    static func backdropColor(
        for preferred: Backdrop?,
        colorScheme: ColorScheme,
        fallback: Color
    ) -> Color {
        if preferred == .light, colorScheme == .dark { return .white }
        if preferred == .dark, colorScheme == .light { return Color(nsColor: .darkGray) }
        return fallback
    }
}
