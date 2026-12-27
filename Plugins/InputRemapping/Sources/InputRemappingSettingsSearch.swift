import Combine
import Foundation
import MacToolsPluginKit

enum InputRemappingSettingsSearchEntryID {
    static let addRule = "add-rule"
    static let rules = "rules"
}

@MainActor
final class InputRemappingSettingsSearchFocusController: ObservableObject {
    @Published private(set) var requestID: UInt = 0
    private var consumedRequestID: UInt = 0

    func requestFocus() {
        requestID &+= 1
    }

    func consumePendingFocusRequest() -> Bool {
        guard consumedRequestID != requestID else { return false }
        consumedRequestID = requestID
        return true
    }

    func clearPendingFocusRequest() {
        consumedRequestID = requestID
    }
}

enum InputRemappingRuleSearchMatcher {
    static func shouldShowSearchField(
        ruleCount: Int,
        query: String,
        isExplicitlyRevealed: Bool
    ) -> Bool {
        ruleCount >= 2
            || isExplicitlyRevealed
            || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func inputKindTitle(
        for trigger: InputRemappingTrigger,
        localization: PluginLocalization
    ) -> String {
        switch trigger {
        case .keyboard:
            localization.string("settings.input.kind.keyboard", defaultValue: "Keyboard")
        case .mouseButton:
            localization.string("settings.input.kind.mouse", defaultValue: "Mouse")
        case .trackpadGesture:
            localization.string("settings.input.kind.trackpad", defaultValue: "Trackpad")
        case .scroll:
            localization.string("settings.input.kind.scroll", defaultValue: "Scroll")
        }
    }

    static func triggerTitle(
        for trigger: InputRemappingTrigger,
        localization: PluginLocalization
    ) -> String {
        switch trigger {
        case let .keyboard(keyCode, modifiers):
            localization.format(
                "settings.trigger.keyboard.format",
                defaultValue: "Key %@%d",
                modifiers.symbolString,
                keyCode
            )
        case let .mouseButton(number, modifiers, _):
            localization.format(
                "settings.trigger.mouse.format",
                defaultValue: "Mouse button %@%d",
                modifiers.symbolString,
                number
            )
        case let .scroll(direction, modifiers):
            localization.format(
                "settings.trigger.scroll.format",
                defaultValue: "Scroll %@%@",
                modifiers.symbolString,
                scrollTitle(direction, localization: localization)
            )
        case let .trackpadGesture(gesture):
            localization.format(
                "settings.trigger.trackpad.format",
                defaultValue: "Trackpad %@",
                trackpadGestureTitle(gesture, localization: localization)
            )
        }
    }

    static func trackpadGestureTitle(
        _ gesture: TrackpadGesture,
        localization: PluginLocalization
    ) -> String {
        localization.string(
            "settings.trackpadGesture.\(gesture.rawValue)",
            defaultValue: gesture.displayTitle
        )
    }

    static func mouseInteractionTitle(
        _ interaction: InputRemappingMouseInteraction,
        localization: PluginLocalization
    ) -> String {
        switch interaction {
        case .click:
            localization.string("settings.mouseInteraction.click", defaultValue: "Click")
        case .doubleClick:
            localization.string("settings.mouseInteraction.doubleClick", defaultValue: "Double-click")
        case .longPress:
            localization.string("settings.mouseInteraction.longPress", defaultValue: "Long press")
        }
    }

    static func scrollTitle(
        _ direction: InputRemappingScrollDirection,
        localization: PluginLocalization
    ) -> String {
        switch direction {
        case .up:
            localization.string("settings.scroll.up", defaultValue: "up")
        case .down:
            localization.string("settings.scroll.down", defaultValue: "down")
        case .left:
            localization.string("settings.scroll.left", defaultValue: "left")
        case .right:
            localization.string("settings.scroll.right", defaultValue: "right")
        }
    }

    static func searchableStrings(
        for rule: InputRemappingRule,
        localization: PluginLocalization
    ) -> [String] {
        var terms: [String] = []

        if rule.isInputConfigured {
            terms.append(inputKindTitle(for: rule.trigger, localization: localization))
            terms.append(triggerTitle(for: rule.trigger, localization: localization))
            switch rule.trigger {
            case let .mouseButton(_, _, interaction):
                terms.append(mouseInteractionTitle(interaction, localization: localization))
            case let .trackpadGesture(gesture):
                terms.append(trackpadGestureTitle(gesture, localization: localization))
                terms.append(gesture.displayTitle)
            case let .scroll(direction, _):
                terms.append(scrollTitle(direction, localization: localization))
            case .keyboard:
                break
            }
        } else {
            terms.append(localization.string("settings.input.record", defaultValue: "Record input"))
        }

        if rule.isOutputConfigured {
            terms.append(rule.action.kindTitle(localization: localization))
            terms.append(rule.action.title(localization: localization))
            switch rule.action {
            case let .shortcut(binding):
                terms.append(
                    localization.format(
                        "settings.shortcut.current",
                        defaultValue: "%@%d",
                        binding.modifiers.symbolString,
                        binding.keyCode
                    )
                )
            case let .keyTap(keyTap):
                terms.append(KeyboardKeyTapFormatter.displayString(for: keyTap))
            default:
                break
            }
        } else {
            terms.append(
                localization.string("settings.action.choose", defaultValue: "Choose an action")
            )
        }

        terms.append(localization.string("settings.context.global", defaultValue: "Everywhere"))
        if rule.isEnabled {
            terms.append(localization.string("settings.enabled", defaultValue: "Enabled"))
        }

        var seen = Set<String>()
        return terms.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func matches(
        rule: InputRemappingRule,
        query: String,
        localization: PluginLocalization
    ) -> Bool {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return true }
        let fields = searchableStrings(for: rule, localization: localization)
        return tokens.allSatisfy { token in
            fields.contains { $0.localizedCaseInsensitiveContains(token) }
        }
    }

    static func filter(
        rules: [InputRemappingRule],
        query: String,
        localization: PluginLocalization
    ) -> [InputRemappingRule] {
        rules.filter { matches(rule: $0, query: query, localization: localization) }
    }

    static func visibleRules(
        in rules: [InputRemappingRule],
        query: String,
        stickyRuleIDs: Set<UUID>,
        activeCaptureRuleID: UUID?,
        localization: PluginLocalization
    ) -> [InputRemappingRule] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rules }
        return rules.filter { rule in
            rule.id == activeCaptureRuleID
                || stickyRuleIDs.contains(rule.id)
                || matches(rule: rule, query: trimmed, localization: localization)
        }
    }
}
