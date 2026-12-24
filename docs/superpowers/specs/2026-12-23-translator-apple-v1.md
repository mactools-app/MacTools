# Translator V1 — Apple floating panel and multi-engine comparison

Approved 2026-12-23. Implement in `Plugins/Translator` for the existing native macOS host. The approved reference is the Apple floating panel only. The review website, landscape, sample outputs, theme switcher and Raycast/Notion alternatives are not product UI.

## Goal and constraints

Get from selected text, typed text or a screen region to reusable text without leaving the current task. This is a **breaking release** of the Translator plugin. Optimize for a fresh setup. Reuse existing mechanisms where helpful, not legacy constraints. No migration or backward-compatibility layer is required for old provider profiles, key references, language or prompt settings, action bindings or shortcut overrides. Users may need to configure the plugin again. Remove obsolete plugin-only migration paths where simpler; do not erase real user data or Keychain items. Keep host contracts, permission checks, endpoint safeguards and secure credential storage intact. Do not auto-enable additional providers. Keep existing useful actions such as speech accessible without adding permanent clutter.

## Entry points

| Action | Behavior | Permission / data boundary |
| --- | --- | --- |
| Selection (`select-translation`, default Option-D) | Capture and translate immediately. On a genuine empty selection, focus the empty input instead. Preserve permission errors as actionable guidance. | Keep the current capture and clipboard restoration behavior. Capture before taking focus. |
| Screenshot translation (`screenshot-translation`, default Option-S) | Select region, recognize locally, show editable source and translate automatically. Cancellation is quiet. | Screen recording for capture; only recognized text goes to selected services, never pixels. |
| Input translation | Open focused editor, type or paste, Command-Return to submit. Return inserts a newline. | No selection access or screen permission. No requests while typing. |
| Extract text | Select region, recognize locally, edit or copy. Show a local indicator, Copy Text and Translate. Translate explicitly converts this result to translation mode, without a second capture. | No API key or translation request required. Only an explicit Translate action may send text. |

Register the two new actions through the existing command/shortcut system, user-bindable without claiming new global key combinations. Keep manifest, runtime actions, localization and permissions in sync. Apply the defaults above on fresh setup.

## Apple panel contract

- One native SwiftUI/AppKit floating panel. Use the host palette surface, typography, semantic colors, SF Symbols and material/opaque fallbacks. Follow system appearance, contrast and reduced transparency. Target about 484 pt wide, with roughly 16–20 pt content insets and a 50 pt toolbar; adapt to content and visible screen. Bound long text with scrolling while keeping main actions reachable.
- Header: detected source, direction/swap and target language; pin, settings, close at right. Default Chinese/English pair, other languages to the primary preference. Respect the current language preferences. Swap uses the first available successful translation in configured order; disable when none. Never issue an implicit request on swap.
- Editable source with copy action, then a separator and readable selectable output. Editing invalidates previous output and cancels or ignores stale work. Command-Return submits outside IME composition. Drag to reposition. Escape or close dismisses, including while pinned. Outside click dismisses unless pinned; interacting with panel menus must not dismiss it.
- **One engine:** compact single output with engine picker in footer and prominent Copy Translation. **Multiple:** show source once, then a vertical list in configured order. Each row has engine name, independent progress/error, copy and retry. No tabs or horizontal comparison. Footer offers engine count/picker and Retranslate All. Preserve readable completed rows during another engine's progress or failure. No blank cards in OCR mode.
- Selecting engines opens a lightweight checklist with explicit confirmation and a reminder that each receives the text and may bill independently. Cancel leaves the previous selection unchanged. Do not send existing text to newly selected services silently; use an explicit translate/confirm-and-translate action. Return to compact layout when one remains. With none configured, retain editable source and provide a setup path; local OCR remains usable.

## Settings and request behavior

Use OpenAI, DeepSeek, Gemini presets and a custom OpenAI-compatible endpoint. Use documented compatible endpoints and editable model IDs; check against official provider documentation. No new SDK, proxy, interactive chat, or automatic fallback to other providers. Show service, model and secure API key, put endpoint and prompt under advanced controls. Keep credential binding to the correct endpoint. Do not log source, result, screenshot or credentials.

Start each selected engine concurrently on the same source and target snapshot. Update rows independently without reordering. Row retry calls only that engine, retains siblings and cannot overwrite newer work. Retranslate All refreshes the active set. Replacing text, starting a new capture, changing the engine set, or closing must not allow a stale reply to reopen or corrupt the panel. Provide actionable recovery for denied permissions, no recognized text, missing configuration, timeout and partial failure. Do not add history, chat, vocabulary tools, document/web translation, cloud OCR or extra themes.

## Delivery and acceptance

1. Wire actions and editable source/OCR state; verify fresh setup, capture and new configuration persistence.
2. Implement Apple panel, engine picker, presets and independent result controls using existing plugin infrastructure.
3. Verify with focused plugin tests and isolated fixtures, including a slow success plus a fast failure, request counts for row retry, disabled-provider exclusion, stale responses after edits, and zero translation requests before explicit OCR translation. Check new shortcut routing and saved settings after reopening. Document any required reconfiguration in the plugin changelog. Do not call paid services or read real credentials for testing.
4. Build the plugin (`make build-plugin PLUGIN=Translator`), run affected tests (`make test TEST_FILTER=TranslatorPluginTests` and applicable adjacent classes), validate the plugin changelog fragment (`make validate-changelog`), and check the scoped diff. Follow repository instructions for any additional checks.
5. Inspect the native panel with sample data where feasible: single, comparison, OCR, long text, editing, dark/light, pin/dismiss and settings. Report actual evidence, any untested checks and blockers separately. Do not install, publish, push or commit without additional approval.
