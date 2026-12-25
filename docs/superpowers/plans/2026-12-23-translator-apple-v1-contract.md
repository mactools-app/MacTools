# Translator V1 — implementation contract

Companion to [the approved spec](../specs/2026-12-23-translator-apple-v1.md). The spec says what to build; this file freezes the decisions and interfaces shared by the implementation lanes. Report a needed deviation to the Project Manager instead of changing a name or meaning here.

## Breaking release: what goes and what stays

Design for a fresh setup. No translator migration, shim or legacy acceptance check. Never delete a user's stored preferences or Keychain items; simply stop reading the old ones.

Remove:

- The pre-profile single-service fields: `StorageKey.openAIBaseURL`, `openAIModel`, `openAIPromptTemplate`, `OpenAICompatibleConfiguration.init(storage:)` and `save(to:)`, and `TranslatorProviderProfileStore.legacyProfile()`.
- The unscoped API key: the no-argument `containsAPIKey`, `loadAPIKey`, `saveAPIKey` and `deleteAPIKey`, the protocol's default forwarding extension, `defaultAccount`, and in the plugin `cachedAPIKey`, `didLoadAPIKey`, `hasKnownAPIKey`, `updateLegacyAPIKeyCacheIfNeeded`, the fallback in `loadRawAPIKey`, `providerConfiguration` and the single-profile `saveConfiguration(_:apiKey:languagePair:)`.
- `TranslatorProviderBuildResult`. The provider factory returns `[ResolvedTranslationProvider]`; an empty array means nothing is enabled.
- Tests that only cover the above.

Keep:

- `PluginLegacyActionShortcutProviding` and `legacyActionShortcutAssignments`. Despite the name, this is how the host seeds Option-D and Option-S into the action shortcut store on a fresh install (`PluginHost.migrateLegacyPluginActionShortcutsIfNeeded`). Removing it loses the defaults.
- The current profile JSON and storage key, per-profile Keychain accounts, `PortableCredentialAuthorization` including its seeding call, endpoint and redirect checks, and portable preferences. Current multi-provider data keeps working at no cost, so do not break it on purpose.

A fresh install has **no** profiles: `loadProfiles()` returns `[]`. Settings and the panel both show a setup path. Allow an empty or fully disabled list to be saved, and accept 0 to 64 profiles in portable preferences. When a save stores a key while no profile is enabled, enable that one profile, so first use is add, paste key, save. Nothing else is enabled automatically.

Users whose key was saved before profiles existed must enter it again. State this in the changelog.

## Decisions that resolve open points in the spec

1. **Reuse host panel infrastructure.** `PluginPaletteSurface` draws the background and `PluginPanelDismissalMonitor` owns outside-click, focus-loss and menu-tracking dismissal. `Plugins/MenuBarMirror/Sources/MirrorPanelController.swift` and `MirrorPanelContent.swift` are the reference usage. Remove the panel window's own `resignKey` dismissal. No PluginKit or host changes.
2. **Pin.** `isPinned` lives in the snapshot. Pinned ignores outside clicks and focus loss. Escape and close always dismiss and reset the pin. A new capture keeps the pin.
3. **Leaving for settings.** Opening plugin settings or System Settings from the panel must not dismiss it, so the typed source survives. The panel controller suspends dismissal until the panel becomes key again.
4. **Saving settings does not close the panel or drop the coordinator.** The plugin calls `coordinator.providersDidChange()`. Restoring a preferences backup and deactivation still close it.
5. **Target language** is a menu in the header. A choice is a session override (`targetOverride`), cleared by a new capture, new input or close, and never persisted. Source is always detected from the current text. If the detected source equals the override, fall back to the automatic rule in `AutomaticLanguageSelector`. Changing the target invalidates output and sends nothing.
6. **Swap.** Take the first `.success` text in configured order, make it the source, and set `targetOverride` to the previously detected source (nil if unknown). Output is cleared. Nothing is sent. Disabled when no row succeeded.
7. **Quiet screenshot cancel.** Cancelling region selection shows no error. Remember the last pinned panel with settled (`.ready`) content until a capture delivers text or the user closes/unpins the panel; cancelling restores that settled panel with in-flight rows set to `.idle` (even across repeated screenshot triggers or recapture during `.recognizing`). If there was none, stay closed.
8. **Extraction never touches providers.** Extract text must not call the provider factory, read the Keychain, or build a request until the user presses Translate.
9. **Engine choice persists as `TranslatorProviderProfile.isEnabled`.** Order, names, endpoints, models, prompts and stored keys stay untouched. Applying from the panel checklist updates only `isEnabled` for persisted services in any open Settings draft, leaving unsaved field edits, newly added services, and typed API keys intact so a typed key never separates from the endpoint it was typed for. An option is selectable when its profile validates, its endpoint is authorized (`PortableCredentialAuthorization`) and `containsAPIKey` is true. Use the non-interactive `containsAPIKey`; do not load a key to build the list. An already enabled but unconfigured engine can be unchecked. At least one engine stays selected.
10. **Settings draft isolation and address-bound typed keys.** Service switches, reordering, deletion, and preferred languages take effect immediately and persist only themselves; name, model, endpoint, prompt, and typed API keys stay a draft until Save (and are discarded on leaving Settings). A typed API key is bound to the `normalizedBaseURL` present when it was typed (or, if typed while the endpoint was empty for a custom service, to the first non-empty endpoint whose editing finishes via blur, submit, switching selection, or Save); changing `normalizedBaseURL` afterward clears the typed key immediately so neither switching on nor Save can store or authorize it for a different address (surrounding whitespace changes do nothing). Editing an address or failing validation does not write to the Keychain. If a save fails after credential writes begin, already-written keys are not rolled back. The recovery path attempts to restore prior authorization only for keys verified to be unchanged; other affected services require reauthorization. Reordering persists only already-saved services (moving or deleting an unsaved service stores nothing); switching off works at once while keeping drafts; switching on updates only the stored flag of a saved service without unsaved edits of its own, otherwise refuses, selects the service, and reports that it must be saved first. Save stores a typed key for any valid profile, enabled or not, bound to that profile's endpoint, so a configured engine can later be switched on from the panel. If a profile with a typed key does not validate, return its validation error and write nothing. A blank key keeps the stored one. Next to Save, show a save error if present, otherwise "有未保存的更改" while any service has an unsaved edit or typed key, and "已保存" only after Save while nothing has changed since. Imported or edited endpoints stay unauthorized until the user types a key for them. Replace the assertion in `testDisabledImportedProfileCannotAuthorizeUnsavedReplacementKey` that contradicts this; keep its check that an endpoint without a saved key is not authorized.
11. **`temperature` is no longer sent.** Current OpenAI models reject it while reasoning is on and DeepSeek ignores it, so an editable model ID would otherwise fail with an opaque error.
12. **One source for service defaults.** The preset table below replaces `defaultBaseURL` and `defaultModel`.
13. **Service connection test in Settings.** In 服务详情, a secondary `测试` button sits directly left of `保存` on the same actions row, with help noting it sends a short sample text and may use a small amount of account quota. Clicking `测试` finishes any in-progress Base URL edit (locking an initially empty custom address), validates `profile.configuration` (blank name is allowed; collapsed Advanced validation errors expand Advanced), and sends one non-retried `"Hello"` (English -> Simplified Chinese) request through `OpenAICompatibleClient` (with its redirect protection) to the selected service only, even if disabled or unsaved. It uses the typed key if present (bound to the tested address), otherwise the stored key via `loadAPIKey(for:)` only when `PortableCredentialAuthorization` allows the form's address. Nothing is saved, enabled, authorized, or written, and `有未保存的更改` is preserved beside the test outcome (`正在测试…`, `测试成功`, or a short failure reason). Refused-key, timeout, empty-reply, and parse errors keep their existing texts; other transport/HTTP failures use a test-specific message pointing to address, model, and account quota, never showing raw error text, reply body, or keys, and without changing the translation panel's error text. Only one test runs at a time; editing the selected service or its key, switching/deleting it, leaving Settings, replacing form values, or turning the plugin off cancels any running test and clears its outcome (late replies are ignored), whereas `保存` leaves a running test and its outcome intact.

## Actions

| Action ID | Shortcut ID | Default | Permissions | SF Symbol |
| --- | --- | --- | --- | --- |
| `select-translation` | `translator.select-translation` | Option-D (unchanged) | accessibility, automation | unchanged |
| `screenshot-translation` | `translator.screenshot-translation` | Option-S (unchanged) | screen-recording | unchanged |
| `input-translation` | `translator.input-translation` | none | none | `character.cursor.ibeam` |
| `extract-text` | `translator.extract-text` | none | screen-recording | `text.viewfinder` |

Append new actions after existing ones. Titles: 输入翻译, 提取文字. The pause switch makes all four unavailable. Follow `ScreenshotPlugin` for a shortcut definition with a nil default.

## Panel state (`TranslatorModels.swift`)

Names and meanings are frozen. Adding private helpers is fine.

```swift
enum TranslatorPanelMode: Equatable, Sendable { case translation, extraction }

enum TranslatorPanelActivity: Equatable, Sendable {
    case ready        // source is editable
    case capturing    // selection or region capture; the panel is not on screen
    case recognizing  // local OCR is running
}

enum TranslatorPanelRecovery: Equatable, Sendable {
    case openPluginSettings, openAccessibilitySettings, openScreenRecordingSettings, recaptureRegion
}

struct TranslatorPanelNotice: Equatable, Sendable {
    var error: TranslatorPanelError
    var message: String              // localized
    var recovery: TranslatorPanelRecovery?
}

enum TranslatorProviderResultPhase: Equatable, Sendable { case idle, translating, success, error }

struct TranslatorProviderResult: Equatable, Identifiable, Sendable {
    var id: String
    var providerTitle: String
    var phase: TranslatorProviderResultPhase
    var translation: TranslationResult?
    var errorMessage: String?
}

struct TranslatorEngineOption: Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var isSelected: Bool
    var isConfigured: Bool
}

struct TranslatorPanelSnapshot: Equatable, Sendable {
    var mode: TranslatorPanelMode
    var activity: TranslatorPanelActivity
    var sourceText: String
    var sourceRevision: Int          // see "Source editing"
    var sourceLanguage: TranslatorLanguage?
    var targetLanguage: TranslatorLanguage
    var results: [TranslatorProviderResult]      // enabled engines, configured order; empty in extraction mode
    var configuredServiceIDs: [String] = []      // configured services in order, for consistent engine dot colors
    var notice: TranslatorPanelNotice?
    var engineOptions: [TranslatorEngineOption]? // non-nil while the engine checklist is open
    var engineSelectionError: String?
    var isPinned: Bool

    var canSwap: Bool        // any result succeeded
    var canSubmit: Bool      // ready, and source is not blank
    var isTranslating: Bool  // any result is translating
}

enum TranslatorPanelAction: Equatable, Sendable {
    case sourceChanged(String)
    case submit                       // Translate, Retranslate All, and Translate in extraction mode
    case retryProvider(String)
    case swap
    case selectTarget(TranslatorLanguage)
    case copySource
    case copyProviderTranslation(String)
    case speakSource
    case speakProviderTranslation(String)
    case togglePin
    case openEngineSelection
    case cancelEngineSelection
    case applyEngineSelection(ids: Set<String>, translate: Bool)
    case recover(TranslatorPanelRecovery)
    case openSettings
    case close
}

enum TranslatorPanelPlacement: Equatable, Sendable {
    case standard
    case nearPointer(CGPoint)
    case preserveCurrent
}

@MainActor protocol TranslatorPanelControlling: AnyObject {
    var onAction: ((TranslatorPanelAction) -> Void)? { get set }
    var isVisible: Bool { get }
    func show(snapshot: TranslatorPanelSnapshot, focusSource: Bool, placement: TranslatorPanelPlacement)
    func update(snapshot: TranslatorPanelSnapshot)   // never orders the window or takes focus
    func close()
}

@MainActor protocol TranslatorEngineSelecting: AnyObject {
    func configuredServiceIDs() -> [String]                 // in-memory order only; never touches Keychain
    func engineOptions() -> [TranslatorEngineOption]
    func applyEngineSelection(ids: Set<String>) -> String?   // localized error, nil on success
}
```

Only `show` may order the window or take focus. A provider reply uses `update`, so a late reply cannot reopen a closed panel.

## Panel surface and inset content group

- One `PluginPaletteSurface` glass window (`484 pt` wide, `14 pt` corner radius). Header and footer sit directly on the glass, outside a single inset rounded content group (`12 pt` horizontal gutter on both sides, `12 pt` corner radius, low-contrast semantic tint and hairline, no extra shadow).
- No edge-to-edge fills or header/footer dividers. Separators exist only inside the inset group and are inset `12 pt` from the group's left and right edges. Text inside the group starts `24 pt` from the window edge (`12 pt` gutter + `12 pt` inner padding), with header and footer content aligned to the group.
- Editable source focus uses a subtle concentric accent-tinted outline (`4 pt` inset, `8 pt` corner radius; thicker and higher opacity under Increase Contrast) overlaid without shifting layout, rather than an edge-to-edge stripe.
- Compact sizing: a one-line source or single translation collapses to one line without leaving a tall empty block; empty input retains a comfortable two-line area (`46 pt`).
- Chrome-derived height budgets: text and checklist scroll heights are derived from the measured heights of fixed chrome (header, footer, notice, checklist explanation), keeping header, footer, and notice fully visible for every allowed height from `240 pt` up.
- Consistent engine colors: results and checklist both derive each service's dot color index from its position in `configuredServiceIDs`.
- Keyboard Escape: plain Escape closes the panel (or cancels the checklist) when not IME-composing; word completion keys (`F5`, `Option-Escape`, `complete(_:)`) do not close the panel.
- The recognizing state, inline notice (inside the group, below source), and engine checklist share the same inset content group structure.

## Behavior

- **Source editing.** Typing sends `sourceChanged`; the coordinator stores the text and does not change `sourceRevision`. The coordinator increments `sourceRevision` only when it replaces the text itself (capture, swap, new input). The view writes into the text view only when the revision changes, so the caret, undo and IME composition survive snapshot updates.
- **Any change of text** cancels all requests, sets results to `.idle`, clears the notice, and refreshes the detected language locally. No request while typing.
- **Submit** trims only for the blank check and the request, never the visible text. It resolves providers once, uses one source and target snapshot for all engines, and starts them concurrently. Rows keep configured order.
- **Retry** runs only that engine on the current source and target. Sibling requests keep running and sibling results stay. Each row has its own request token, and a reply is applied only if both the batch and the row token are current.
- **No usable engine:** keep the source, set `notice` to `missingConfiguration` with `openPluginSettings`, and keep per-row errors.
- **Engine selection.** Cancel changes nothing. Applying an unchanged set just closes the checklist, plus submit when `translate` is true. A changed set cancels in-flight work, keeps successful rows that remain selected, and adds new rows as `.idle`. Text goes to a new engine only through `translate: true`, submit or that row's retry. A persistence error keeps the checklist open and sets `engineSelectionError`.
- **`providersDidChange()`** cancels in-flight translation requests (never an in-flight capture or OCR recognition), rebuilds rows when ready (successful rows of still enabled engines stay unless the target language changed), and clears a `missingConfiguration` notice. Changing the target language during `.recognizing` likewise updates `targetOverride` without discarding recognition; when OCR finishes, screenshot translation uses the then-current language and services and sends once, while extraction shows text and sends nothing. It does not order the window. No-op while the panel is closed.
- **Selection.** Hide the panel, capture, then show. Missing selection shows an empty focused source with no notice. Missing Accessibility permission shows the same editable source plus a notice with `openAccessibilitySettings`.
- **Panel placement.**
  - Unpinned selection translation reads the pointer synchronously when triggered (before async capture) and opens near that point on the containing display's `visibleFrame` (including displays with negative or offset origins), even when capture fails with a notice. Prefer below the pointer with a small vertical gap (`20 pt`), flipping above when below has less than comfortable room (`340 pt`) and above has more room; clamp horizontally inside the display. Decide the side once on open, never using a stale height from prior content: keep the top edge fixed when placed below and the bottom edge fixed when placed above, bounding `maxPanelHeight` to the chosen side's room when usable (`>= 240 pt`).
  - Never follow the pointer after opening (results, resize, retry, engine selection). A user drag switches to top-edge anchoring at the dragged position for the rest of the interaction and updates the saved position reused by standard openings.
  - Top-edge anchoring (`topEdgeAnchor`, used for standard, dragged, and pinned panels) bounds `maxPanelHeight` to the room below `edgeY` when `>= 240 pt` (`minimumUsableSideRoom`) so long results scroll inside instead of pushing the panel upward; only when less than `240 pt` remains below may the panel shift up, and no further than needed for `240 pt`.
  - When pinned, all four entry points keep the panel in its current place (`.preserveCurrent`), including through screenshot recognition, OCR results, capture/recognition errors, and cancellation.
  - When unpinned, input translation (even if a selection panel is already open), screenshot translation, and text extraction use standard placement (`.standard`: top-right on first open, then the last user-dragged position clamped to screen); automatic pointer placement never overwrites that saved position.
- **Screenshot translation and extraction** share one capture and OCR path that differs only after recognition. No recognized text, a too small region and a failed capture show a notice with `recaptureRegion`, which repeats the same mode. Missing permission uses `openScreenRecordingSettings`.
- **Submit in extraction mode** switches to translation mode with the edited text and sends it. No second capture.
- **Timeout** gets its own user-facing message distinct from a generic request failure.
- **Close** cancels everything and invalidates all tokens. A focus request cancelled by `close()` or an unfocused `show()` (request ID `0`) cancels any pending focus retry immediately and checks the live request ID before calling `makeFirstResponder`, so stale retries cannot steal focus later.
- Never log source, result, prompt, image, key or header.

## Presets

| Preset | Name | Endpoint stored in the profile | Model |
| --- | --- | --- | --- |
| OpenAI | OpenAI | `https://api.openai.com` | `gpt-6-luna` |
| DeepSeek | DeepSeek | `https://api.deepseek.com/chat/completions` | `deepseek-flash` |
| Gemini | Gemini | `https://generativelanguage.googleapis.com/v1beta/openai/chat/completions` | `gemini-helium` |
| Custom | 自定义服务 | empty | empty |

Checked on 2026-12-23 against the [OpenAI models](https://developers.openai.com/api/docs/models), [DeepSeek API](https://api-docs.deepseek.com/) and [Gemini OpenAI compatibility](https://aistudio.google.com/docs/openai) pages. The full path is stored for DeepSeek and Gemini because `endpointURL()` appends `/v1/chat/completions` to anything else. A preset only fills in a new profile; it is not stored as a type and new profiles stay disabled. DeepSeek enables thinking at high effort by default, which is slow and billed, so requests whose host is exactly `api.deepseek.com` send `"reasoning_effort": "none"`. No other host receives an extra field.

## File ownership

The Core lane lands first. Panel and Settings then run in parallel in separate worktrees on top of it.

| Lane | Owns |
| --- | --- |
| Core | Everything under `Plugins/Translator` that is not a SwiftUI/AppKit view: models, coordinator, plugin class, constants, capture, OCR, client, configuration, presets, profile and secret stores, `plugin.json`, their tests, `scripts/tests/test_plugin_source_manifest.py`, plugin docs and generated site data affected by the manifest |
| Panel | `Sources/Panel/*` and tests for its non-visual logic |
| Settings | `Sources/Settings/TranslatorSettingsView.swift` and the changelog fragment |

Core makes only the view edits needed to compile; Panel and Settings replace those views. Core provides `TranslatorServicePreset` (`openAI`, `deepSeek`, `gemini`, `custom`) and `TranslatorProviderProfileStore.makeProfile(preset:existingProfiles:)`, which returns a disabled profile with a unique name.

Every lane adds its own keys to `Resources/Localizable.xcstrings` for all 12 languages and leaves unrelated entries and formatting unchanged.
