import Carbon.HIToolbox
import Foundation
import MacToolsPluginKit

enum AIAssistantConstants {
    static let pluginID = "ai-assistant"

    enum PermissionID {
        static let accessibility = "accessibility"
        static let automation = "automation"
    }

    enum ShortcutGroupID {
        static let prompts = "ai-assistant-prompts"
    }

    enum SettingsSectionID {
        static let preferencesBackup = "preferences-backup"
        static let service = "ai-service"
        static let shortcutInput = "shortcut-input"
        static let selectionCapture = "selection-capture"
        static let prompts = "ai-prompts"
    }

    enum SettingsSearchEntryID {
        static let service = "ai-service"
        static let serviceBaseURL = "ai-service.base-url"
        static let serviceAPIKey = "ai-service.api-key"
        static let serviceModel = "ai-service.model"
        static let serviceReasoning = "ai-service.reasoning"
        static let prompts = "ai-prompts"
    }

    enum StorageKey {
        static let shortcutEnabled = "ai-assistant.shortcut.enabled"
        static let shortcutUsesClipboard = "ai-assistant.shortcut.uses-clipboard"
        static let allowsSimulatedCopy = "ai-assistant.capture.allows-simulated-copy"
        static let providerProfiles = "ai-assistant.providers.profiles"
        static let prompts = "ai-assistant.prompts"
    }

    enum Defaults {
        static let shortcutEnabled = true
        static let translateShortcut = ShortcutBinding(keyCode: UInt16(kVK_ANSI_1), modifiers: [.option])
        static let summarizeShortcut = ShortcutBinding(keyCode: UInt16(kVK_ANSI_2), modifiers: [.option])
        static let polishShortcut = ShortcutBinding(keyCode: UInt16(kVK_ANSI_3), modifiers: [.option])
    }
}
