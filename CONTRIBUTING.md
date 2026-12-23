# Contributing to MacTools

**English** · [简体中文](CONTRIBUTING.zh-CN.md)

Help improve a native, lightweight macOS utility collection. Bug fixes, plugins, translations, documentation, and focused UI improvements are welcome. Keep each pull request about one problem and verify the behavior you change.

## Before you start

Search [existing issues](https://github.com/mactools-app/MacTools/issues) and pull requests first. Discuss new plugins, public PluginKit APIs, and substantial interaction changes in an issue before implementation. Describe the user need, proposed behavior, and tradeoffs. Prefer English for commit messages and PR titles; clear reports in Chinese are also welcome.

### Issue format

Start from [New issue](https://github.com/mactools-app/MacTools/issues/new/choose) and choose [Bug report](https://github.com/mactools-app/MacTools/issues/new?template=bug_report.yml) or [Feature or plugin request](https://github.com/mactools-app/MacTools/issues/new?template=feature_request.yml). Templates use English; responses in English or Chinese are welcome.

- **Bug:** three required fields: what went wrong, what you were doing, and the MacTools version. If the version is unavailable, enter “Unknown”. System/plugin details and screenshots are optional. Intermittent problems do not need reliable reproduction steps.
- **Feature:** two required fields: what you want to do and what improvement would help. Examples are optional; no technical solution is required.

A few sentences are enough. Use a specific title, report one problem or idea at a time, and search open and closed issues first. Add evidence to a matching report instead of duplicating it. Remove private information from attachments. Use [Discussions](https://github.com/mactools-app/MacTools/discussions) for usage questions and general discussion.

### Issue triage for maintainers

Forms apply `bug` or `enhancement` automatically. Keep follow-up lightweight:

- Review scope and duplicates; use `documentation` for documentation work. Direct usage questions to Discussions.
- Ask only for information needed to investigate. Use `question` while waiting, then remove it after the reply. Do not reject useful reports because optional fields are blank or automatically close confirmed bugs because they are old.
- Link the implementation PR and verification result. Explain why an issue is closed; link the original for `duplicate`, explain the tradeoff for `wontfix`, and state the release containing a fix or that it is awaiting release. Assign an owner when work starts and a milestone when a release target is agreed.

Templates take effect after merging into the default branch. The chooser hides blank issues for ordinary contributors; maintainers and API/CLI submissions can still bypass it. The approach draws on [LocalSend's bug form](https://github.com/localsend/localsend/blob/main/.github/ISSUE_TEMPLATE/bug_report.yml) and [VS Code's triage workflow](https://github.com/microsoft/vscode/wiki/Issue-Tracking).

## Build and run

Use macOS, an Xcode toolchain supporting Swift 6, and XcodeGen. The app targets macOS 14+; individual APIs may require newer versions. The [Build workflow](.github/workflows/build.yml) defines the CI environment.

```bash
brew install xcodegen
make setup
```

Fill in `DEVELOPMENT_TEAM` and a stable `BUNDLE_IDENTIFIER_PREFIX` in the generated `LocalConfig.xcconfig`, then run:

```bash
make run
```

This builds the app and plugins, syncs the Debug catalog, and installs `~/Applications/MacTools Dev.app`. A full Debug sync moves packages absent from the checkout into a recoverable quarantine; a filtered sync preserves unrelated packages.

| Command | Purpose |
| --- | --- |
| `make generate` | Generate plugin targets and the Xcode project. Use this instead of bare `xcodegen generate`. |
| `make build` | Compile the app and its plugin targets. |
| `make run-plugin PLUGIN=calendar` | Build only the app host and the selected plugin, then sync, install, and launch. Fastest single-plugin debug cycle. |
| `make sync-debug-plugins PLUGIN=calendar` | Build the app host and the selected plugin, then sync only that Debug plugin without launching the app. |
| `make build-plugin PLUGIN=calendar` | Validate a standalone plugin package and its Debug catalog. |
| `make clean` | Remove build products and the generated project. |
| `make clean-installed` | Remove the installed Debug app and installed plugin packages (separate from `make clean`). |

Keep local configuration, credentials, generated projects, and build products out of commits. See [local plugin development](docs/plugins/local-native-plugins.md) for package setup and debugging.

Stable plugin publication reuses one aggregate `Release` build for package signing, avoiding separate clean builds of shared dependencies. Preserve the release plan's package selection and the check for missing prebuilt bundles when changing this flow. See [plugin release and recovery instructions](docs/github-actions.md#plugin-releases).

## Where changes belong

| Path | Responsibility |
| --- | --- |
| `Sources/App/` | Menu-bar panels, settings, windows, and app routing. |
| `Sources/Core/` | Plugin hosting, actions, permissions, shortcuts, storage, and updates. |
| `Sources/MacToolsPluginKit/` | Shared plugin protocols, declarative UI, and runtime context. |
| `Plugins/<PluginName>/` | `plugin.json`, `Sources/`, `Bundle/`, resources, and adjacent `Tests/`. |
| `Tests/` | Shared App/Core tests. |
| `docs/plugins/` | Feature contracts and plugin development guides. |

Ordinary plugins do not need root `project.yml` edits. Put necessary build overrides in the plugin's own `project.yml`; app extensions such as Finder Sync must be embedded by the host.

Voice state queries require host 2.2.0 or later. Declare only the state the query reads, preserve unavailable observations, and use native approval for private content; see [Voice Assistant](docs/plugins/voice-control.md).

General Voice Assistant tasks and managed commands retain the host executor and the user's chosen control mode. New primitives must preserve scoped app identities, cancellation, bounded work and observed-result reporting; see [computer tasks](docs/plugins/voice-computer-tasks.md). The optional in-panel confirmation companion requires host 2.2.4 or later and retains the same host admission checks.

Actions that only open a picker, panel or preview must declare `.opensInterface` (host 2.2.4). They remain callable as explicit interface navigation, rather than being reported as completed app operations. `PluginVoiceFunctionProviding` can publish stable semantic names for canonical voice actions; it grants no additional exposure or authority.

## Development standards

Follow the [plugin development standards](docs/plugins/development-guidelines.md) and the adjacent implementation. The common requirements are:

- **Keep remote system calls off the UI thread.** Accessibility registration, focus reads, and teardown may wait on another app. Use a worker with a bounded lifecycle and discard results after stop or an app change; see the [performance rules](docs/plugins/development-guidelines.md#performance-and-energy).
- **Respect the host contract.** Implement `MacToolsPlugin`, publish stable `panelItems`, and keep manifest capabilities, action policies, permissions, and minimum-host requirements consistent with runtime behavior. Reuse host actions and shortcuts.
- **Include host behavior requirements.** Clipboard filters require host 2.2.4 for shortcut ownership arbitration and effective binding notifications for local shortcuts. Declare that minimum even when using existing PluginKit types; older hosts retain the compatible installed plugin.
- [Menu Bar Mirror](docs/plugins/menu-bar-mirror.md) presents existing status items. Keep panel order and visibility independent of the system menu bar. Check wide readings, permission loss, and display changes on macOS.
- **Make capabilities discoverable.** Add implemented feature names and aliases across all 12 locales to source-manifest discovery metadata. Use `discovery.localizedSynonymRefs` to reuse active `productStrings` translations, then regenerate website data and try representative searches in either website language. Follow the [metadata authoring guidance](docs/plugins/plugin-catalog.md#product-and-capability-metadata); resource strings alone do not prove a current feature.
- **Match native macOS.** Prefer system controls, semantic fonts and colors, and native keyboard, focus, and accessibility behavior. Keep equivalent controls consistent across settings, menu-bar panels, widgets, and floating windows, with density appropriate to each surface. Follow the [shared UI rules](docs/plugins/development-guidelines.md#visual-and-interaction-design), reuse host renderers and shared themes, and extend shared components when needed. Localize user-facing copy and verify long labels.
- **Reuse typography roles.** Follow the [typography contract](docs/plugins/typography.md) for titles, supporting text, numbers, and AppKit text measurement. `PluginTypography` and `PluginMetricValue` require host 2.0.1; declare that minimum when consuming these new APIs.
- **Build reusable widgets.** Support zero or multiple placements, isolated previews, view recycling, and independent per-placement presentation state. Preserve declared widget sizes when the popup width changes. The host sizes original rows independently and measures their details at the resolved width. Simple switch rows may opt in to `PluginPanelCompactSwitchProviding` with host 2.1.0 as their minimum; keep conditional-detail rows in their original presentation. See [panel items](docs/plugins/panel-items.md).
- **Keep background work economical.** Use cached snapshots, event-driven updates, bounded asynchronous work, and visibility-aware presentation. Index dynamic actions by ID so rendering a catalog avoids scanning the provider's entire library for each row. Preserve intentional monitoring while hidden and stop owned work on deactivation. See [performance requirements](docs/plugins/development-guidelines.md#performance-and-energy).
- **Declare backup coverage.** Classify portable and excluded configuration in `plugin.json.preferencesBackup`, implement verified restore and meaningful change signals, and regenerate the [coverage inventory](docs/plugins/preferences-backup-inventory.md). Follow the [backup contract](docs/plugins/preferences-backup.md); never transfer credentials or local consent.
- **Preserve user control.** Handle denied permissions, cancellation, unsupported hardware, and system changes. Keep existing confirmations, recovery paths, and destructive-operation safeguards.

Trackpad input is owned by the host through `TrackpadInputService` (host 2.1.0). Trackpad Gestures, Middle Click, and the optional [experimental Trackpad Scale](docs/plugins/trackpad-scale.md) subscribe to the same listener; preserve temporary gesture suspension and callback lifecycle boundaries when extending this path.

Quit Protection's [routing checks](docs/superpowers/specs/2026-11-07-quit-protection.md#local-prototype) use disposable AppKit fixtures. Validate changes to keyboard routing there before testing against apps with open documents.
The Quit Protection, Window Switcher, Input Remapping, and Trackpad Gestures packages that coordinate these shortcuts require MacTools 2.2.5. Earlier 2.2.4 Nightly builds lack the required PluginKit symbols.

For Clipboard History paste changes, use synthetic clips and an isolated pasteboard. Measure panel dismissal and insertion separately. Switch apps before pressing Return and check that the new app receives the paste. While delivery is pending, moving between fields in that app should work, but switching apps or copying a new value should cancel delivery.

Host 2.1.0 requires Trackpad Gestures and Middle Click package versions 2.0.2 or later, enforced before loading and installation. Publish these compatible packages before distributing the new host; older packages stay installed with update guidance and preserved preferences.

Translator's private-IP HTTP support requires host 2.2.0 for the matching system-network exceptions. Keep the plugin's literal-address policy and the host's ATS ranges aligned; see the [network boundaries](docs/plugins/development-guidelines.md#safety-and-data). Publish the host support before distributing the updated Translator package to older installations.

Shared filesystem metadata code lives in `Sources/MacToolsFileSystem`. Disk Clean, Storage Explorer, and Xcode Clean link this static module into their bundles; their core targets use it as a build dependency. Use `FileSystemDirectoryReader.readBatches` to bound enumeration memory for wide folders. Keep cleanup policy in the owning plugin and run the affected plugins' filesystem tests after changing the shared reader or parser.

Installed application enumeration is shared by Launchpad and voice app control through `Sources/PluginSupport/InstalledApplicationScanner.swift`. Keep scans off the UI thread; voice issues opaque targets, revalidates the app before opening, and never accepts an application path supplied by the model. Voice owners expose only fixed self-controls declared through `PluginVoiceSelfActionProviding`, retaining canonical validation and native confirmation.

Voice Assistant also bundles the pinned in-process Cua SDK for requested app interactions. Its separately declared parameterized self-actions require host 2.2.2 and preserve canonical admission checks. See [the integration guide](docs/plugins/voice-control.md#bundled-computer-interaction) for SDK preparation, permissions, lifecycle, verification, and the no-helper boundary.

## Validation

Keep a compact suite covering the main user flow and consequential boundaries such as data loss, permission checks, cancellation, or compatibility. Reuse existing coverage across layers. A past bug alone does not require a permanent test; omit unlikely combinations in settled code unless their recurrence would have a significant impact. See the [core test scope](docs/testing/core-tests.md).

There is no per-PR test-count or coverage-percentage target. Do not add tests that merely repeat the implementation, assert private call sequences, or check fixed wording, colors, and spacing. Choose checks by their distinct behavior and risk, not their UI/unit/integration label. Use manual review for appearance and keep desktop-dependent evidence checks on demand; retain automated integration checks when they establish a critical outcome that cheaper tests cannot cover.

Run the smallest relevant test class or method. For example:

```bash
make test TEST_FILTER=ActionExecutorTests
```

Use `TEST_FILTER=ClassName/testMethod` for one method, or `make test` for all retained XCTest cases. The target regenerates the project and uses serial execution with per-test timeouts. `make script-tests` validates tooling separately; `make ci` also checks frozen-client binary compatibility. Use temporary directories, fixtures, and fake services rather than real user data or accounts. Broaden validation only for failures, shared contracts, or other affected behavior.

Unsigned XCTest builds use `build/DerivedDataTests` by default, separate from the signed app used by `make run`. Override `TEST_DERIVED_DATA` when needed, keeping it separate from `DERIVED_DATA` to avoid leaving a test bundle inside the installed app.

Set `DERIVED_DATA` and `TEST_DERIVED_DATA` through the environment or Make command-line overrides; command-line values take precedence. Relative paths are interpreted from the checkout directory, and absolute paths are used directly. Quote paths containing spaces, for example:

```bash
make build DERIVED_DATA="/path/to/build storage/Debug"
make test TEST_DERIVED_DATA="/path/to/build storage/Tests"
```

Fallback plugin packaging compiles reuse a locked internal compiler cache, while packages and per-run logs remain in the requested output directory. Use `MACTOOLS_PLUGIN_FRESH_BUILD=1 make build-plugin PLUGIN=<name>` for a cold validation build. See [local plugin build storage](docs/plugins/local-native-plugins.md#development-steps) for cache roots and probe isolation; normal Makefile app/test reuse and aggregate-product packaging keep their existing paths.

For copy and catalog changes, run `make validate-localization` to check English resources, complete coverage of all 11 supported languages, and translation format contracts. `make script-tests` includes this audit and fails when a translation is missing. To inspect per-key findings, run `python3 scripts/audit-localization.py --require-complete --json`. Follow the [plugin localization rules](docs/plugins/development-guidelines.md#protocols-and-ownership), and manually check language switching and affected UI layout. Action-symbol changes must keep manifests and runtime definitions consistent; verify them with `make test TEST_FILTER=PluginRuntimeActionSnapshotTests`.

| Change | Verification scope |
| --- | --- |
| App or plugin behavior | Compile and run relevant existing tests. Add coverage only for missing core behavior or a regression; manually check hardware/system integration where needed. |
| UI or widgets | Attach the UI evidence below. Check affected interactions; add logic tests only when state, actions, or lifecycle change. |
| PluginKit API/ABI or cross-module behavior | `make ci` before pushing these code changes; it includes script tests, XCTest, and frozen-client compatibility. Register newly introduced APIs in `scripts/tests/test_plugin_minimum_host_compatibility.py`; consumers of already listed APIs need a compatible `minHostVersion`, not another inventory entry. |
| Scripts, manifests, or catalogs | Focused script tests for isolated logic; `make script-tests` for package/schema/compatibility changes or new public API consumers. Regenerate website data with `python3 scripts/plugins/generate_website_plugin_data.py` after metadata/action changes. |
| Panel drag routing or hit testing | Run the relevant layout state tests, then manually check the affected [panel interactions](docs/testing/panel-layout-editing.md). |
| Changelog fragments | `make validate-changelog` before committing or pushing. |
| Documentation only | Check changed links, examples, formatting, and rendered layout; no app build is needed. |

Plugins using `PluginFloatingPanelSurface`, `PluginFloatingPanelShape`, or `PluginFloatingPanelAppearance` require MacTools 2.0.1 or later. Keep menu-bar themes separate from this system-managed floating-panel preference.

For release workflow changes, see [non-publishing Nightly validation](docs/plugins/cli-release.md#nightly-and-local-stable-validation).

## Submit a pull request

Use the [PR template](.github/PULL_REQUEST_TEMPLATE.md). Explain the problem, resulting behavior, verification, and relevant limitations. Link the issue and keep unrelated refactoring or formatting out of the diff. Contributors remain responsible for understanding and testing all submitted code, including assisted code.

**UI changes require before/after screenshots.** For a new surface, provide the resulting UI and describe its entry point. Include light and dark appearances for visual changes and a representative custom theme when theme behavior changes. Use a short recording for dragging, focus, keyboard navigation, or other behavior a still image cannot demonstrate. Show enough of the surrounding window to assess layout; remove private content.

Check the interactions, states, translations, and window sizes affected by the change; this is not an exhaustive checklist for every PR. Include a comparable before/after observation when changing background workload, sampling frequency, large-data rendering, or claiming a performance improvement; routine UI edits do not need profiling. See the [measurement guide](docs/plugins/development-guidelines.md#performance-and-energy).

Before requesting review:

- [ ] Relevant checks pass; the PR lists commands, results, and any checks that could not run.
- [ ] UI evidence is attached when applicable, and the design follows native macOS conventions and shared components and themes.
- [ ] Root READMEs stay concise and cover installation, requirements, and major capabilities; feature guides change only for durable instructions, important limitations, or recovery steps. Minor changes need no guide; user-visible app and plugin changes include the required English fragment in `changes/unreleased/`.
- [ ] Manifest metadata, API compatibility, permissions, and action policies match the implementation.
- [ ] Third-party sources and licenses are recorded; no secrets, local configuration, or unrelated generated files are included.

Changelog fragments use `release: app` or `release: plugin` and a supported `type`. Keep each entry within 220 characters and two sentences. If both channels are affected, explain each impact separately. Documentation-only changes do not need a release fragment. See [changelog instructions](changes/README.md).

## Licensing and releases

Contributions must follow [LICENSE](LICENSE) and [LICENSING.md]. Project-authored app, CLI, PluginKit, official plugins, tooling, and documentation use **GPL-3.0-only**. Submit only material you have the right to contribute under the applicable terms. Bundled speech models follow the [Voice Assistant model and streaming contract](docs/plugins/voice-control.md#local-speech-onset-and-connection-cost). Third-party material retains its own notices; record its source, exact revision, affected products, source paths, and license text in [ThirdPartyNotices](Sources/Resources/ThirdPartyNotices/manifest.json). Plugins accepted into the official catalog must use GPLv3-compatible terms unless the licensing policy documents an exception. Icon contributions also follow the [asset catalog rules](docs/icon-gallery.md).

Releases are maintainer-owned. Feature PRs should not pre-bump plugin versions, change signed catalogs, or regenerate release history. Follow the [release workflow](docs/github-actions.md), [plugin catalog](docs/plugins/plugin-catalog.md), and [CLI release gates](docs/plugins/cli-release.md) for release work.

Plugin release preparation regenerates website plugin data after version bumps and includes it in the release commit, including with `--skip-check`. Keep this generated data synchronized so Pages can deploy the signed plugin catalog.

For an agent-assisted readiness review, use the repository skill [`mactools-release-preflight`](.agents/skills/mactools-release-preflight/SKILL.md). It consolidates pending changelog fragments and reports PluginKit compatibility, old/new app and plugin behavior, release scope, and remaining prerequisites; other changes and release execution require separate user instructions.

For [Voice Assistant state queries](docs/plugins/voice-control-coverage.md), declare private data and provide a localized approval prompt. Keep queries bounded and distinguish current readings, cached samples and configured targets. Verify typed writes against the same live targets as panel actions.

The Voice Assistant bundle builds its pinned Cua SDK with the official Rust 1.97.1 toolchain. Install it with `rustup toolchain install 1.97.1 --profile minimal --target aarch64-apple-darwin,x86_64-apple-darwin`. The build caches the universal native library under `build/Dependencies/CuaDriver/`; it never installs a Cua app, CLI, or daemon. Native inspection supports a bounded toolbar scope; preserve approved-window ownership, explicit completeness and unverified-result handling when changing it.

Voice Assistant confirmation requests use the optional `PluginVoiceConfirmationPresenting` companion. `allowsDirectControl` stays false for setup changes that require an individual local button decision. Only local settings can grant Direct control; it is not a portable preference.
