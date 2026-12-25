#!/usr/bin/env python3
from __future__ import annotations

from functools import lru_cache
import json
import re
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[2]
PLUGINS_ROOT = REPO_ROOT / "Plugins"
LEGACY_V4_CATALOG = REPO_ROOT / "docs/plugins/v4/catalog.json"
PLUGIN_RELEASE_WORKFLOW = REPO_ROOT / ".github/workflows/plugin-release.yml"
MAKEFILE = REPO_ROOT / "Makefile"
ACTION_MODELS = REPO_ROOT / "Sources/MacToolsPluginKit/ActionModels.swift"
COMPONENT_THEME_MODELS = REPO_ROOT / "Sources/MacToolsPluginKit/PluginComponentTheme.swift"
PLUGIN_PALETTE_COMPONENTS = REPO_ROOT / "Sources/MacToolsPluginKit/PluginPaletteComponents.swift"
PLUGIN_MODELS = REPO_ROOT / "Sources/MacToolsPluginKit/PluginModels.swift"
PLUGIN_INTERFACES = REPO_ROOT / "Sources/MacToolsPluginKit/PluginInterfaces.swift"
PLUGIN_SETTINGS_MODELS = REPO_ROOT / "Sources/MacToolsPluginKit/PluginSettingsModels.swift"
APP_VERSION_CONFIG = REPO_ROOT / "Configs/AppVersion.xcconfig"
NEW_API_MINIMUM_HOSTS = {
    "ActionConfirmationPreparation": "2.2.5",
    "PluginActionConfirmationProviding": "2.2.5",
    "PluginVoiceProvider": "2.2.0",
    "PluginVoiceCapability": "2.2.0",
    "PluginVoiceRequest": "2.2.0",
    "PluginVoiceReply": "2.2.0",
    "PluginVoiceQuery": "2.2.0",
    "PluginVoiceQueryProviding": "2.2.0",
    "PluginVoiceParameterizedActionProviding": "2.2.0",
    "PluginVoiceSelfActionProviding": "2.2.0",
    "PluginVoiceSelfParameterizedActionProviding": "2.2.5",
    "PluginVoiceConfirmationRequest": "2.2.5",
    "PluginVoiceConfirmationPresenting": "2.2.5",
    "PluginVoiceControlHostContext": "2.2.0",
    "PluginVoiceControlHostContextConsuming": "2.2.0",
    ".microphone": "2.2.0",
    ".opensInterface": "2.2.5",
    "PluginVoiceFunction": "2.2.5",
    "PluginVoiceFunctionProviding": "2.2.5",

    "PluginAppMenuBarIconVisibilityControlling": "2.2.0",
    "PluginMenuBarPanelPresentationRequest": "2.2.0",
    "PluginMenuBarPanelPresenting": "2.2.0",
    "PluginMenuBarPanelDismissalInProgressProviding": "2.2.5",
    "PluginPanelCompactSwitchProviding": "2.1.0",
    "PluginPanelFullWidthWidgetProviding": "2.2.6",
    "TrackpadSensorContact": "2.1.0",
    "TrackpadSensorFrame": "2.1.0",
    "TrackpadSensorTransport": "2.1.0",
    "TrackpadSensorDevice": "2.1.0",
    "TrackpadSensorEvent": "2.1.0",
    "TrackpadInputPurpose": "2.1.0",
    "TrackpadInputService": "2.1.0",
    "TrackpadInputServiceConsuming": "2.1.0",
    "PluginPhysicalInputClaimReporting": "2.2.5",
    "PluginPhysicalInputCompatibilityConsuming": "2.2.5",
    ".macToolsWillClaimPhysicalInput": "2.2.5",
    "PluginTypography": "2.0.1",
    "PluginMetricValue": "2.0.1",
    "PluginPanelWidgetGrid": "1.3.1",
    "PluginPanelIconControl": "1.3.1",
    "iconWidget": "1.3.1",
    "PluginPanelItem": "1.3.1",
    "PluginPanelItemKind": "1.3.1",
    "PluginPanelInitialPlacement": "1.3.1",
    "PluginPanelContent": "1.3.1",
    "PluginPanelRow": "1.3.1",
    "PluginPanelWidget": "1.3.1",
    "PluginPanelRowDescriptor": "1.3.1",
    "PluginPanelRowState": "1.3.1",
    "PluginPanelRowIndicator": "1.3.1",
    "PluginPanelRowCompactIndicator": "1.3.1",
    "PluginPanelRowIndicatorIcon": "1.3.1",
    "PluginPanelWidgetDescriptor": "1.3.1",
    "PluginPanelWidgetState": "1.3.1",
    "PluginPanelWidgetContext": "1.3.1",
    "PluginPanelWidgetSpan": "1.3.1",
    "PluginPanelWidgetLayoutMetrics": "1.3.1",
    "PluginPanelDetailContent": "1.3.1",
    "PluginPanelPresentation": "1.3.1",
    "PluginPanelFocusRestoration": "1.3.1",
    "PluginPanelDismissalMonitor": "1.3.1",
    "PluginObservedContent": "1.3.1",
    "pluginPresentationIsVisible": "1.3.1",
    "PluginShortcutResetRequesting": "1.3.1",
    # Plugin-scoped, exclusive primary menu-bar icon placement.
    "PluginMenuBarIconPlacement": "1.3.1",
    "PluginMenuBarIconDescriptor": "1.3.1",
    "PluginMenuBarIconOwner": "1.3.1",
    "PluginMenuBarIconPlacementError": "1.3.1",
    "PluginMenuBarIconRenderContext": "1.3.1",
    "PluginMenuBarIconSnapshot": "1.3.1",
    "PluginMenuBarIconProviding": "1.3.1",
    "PluginMenuBarIconHostContext": "1.3.1",
    "PluginMenuBarIconHostContextConsuming": "1.3.1",
    "ActionInputDescriptor": "1.3.1",
    "ActionInputSession": "1.3.1",
    "PluginActionInputProviding": "1.3.1",
    "PluginActionInputPresentationRequesting": "1.3.1",

    # Centered guide APIs were added after the released 1.3.0 host.
    "WindowSnapGuideRole": "1.3.1",
    "WindowSnapGuideOrientation": "1.3.1",
    "WindowSnapGuide": "1.3.1",
    "WindowSnapResult": "1.3.1",
    "WindowSnapGeometry": "1.3.1",
    "WindowSnapOverlayController": "1.3.1",
    "PluginWindowSnapCoordinator": "1.3.1",

    # Canonical action registry, execution, discovery, and surface bridges.
    "ActionKey": "1.2.0",
    "ActionParameterSet": "1.2.0",
    "ActionParameterValue": "1.2.0",
    "ActionParameterDefinition": "1.2.0",
    "ActionDefinition": "1.2.0",
    "ActionReference": "1.2.0",
    "ActionCatalogEntry": "1.2.0",
    "ActionAvailability": "1.2.0",
    "ActionRisk": "1.2.0",
    "ActionExternalInvocationPolicy": "1.2.0",
    "ActionExecutionCapabilities": "1.2.0",
    "ActionConfirmation": "1.2.0",
    "ActionInvocation": "1.2.0",
    "ActionExecutionResult": "1.2.0",
    "ActionExecutionHandle": "1.2.0",
    "ActionExecutionSource": "1.2.0",
    "ActionExposureSurface": "1.2.0",
    "ActionExposurePolicy": "1.2.0",
    "PluginActionProviding": "1.2.0",
    "PluginActionShortcutSettingsConfiguration": "1.2.0",
    "PluginActionShortcutSettingsProviding": "1.2.0",
    "PluginShortcutSettingsGroupConfiguration": "1.3.0",
    "PluginGroupedShortcutSettingsProviding": "1.3.0",
    "PluginShortcutSettingsGroupPresentationProviding": "1.3.0",
    "PluginRetiredActionShortcutProviding": "1.2.0",
    "PluginActionShortcutPresetPreviewItem": "1.2.0",
    "PluginActionShortcutPresetPreview": "1.2.0",
    "PluginActionShortcutPresetApplying": "1.2.0",
    "PluginActionShortcutReplacementTransactionApplying": "1.2.1",
    "PluginActionShortcutAssignmentChangeHandling": "1.2.0",
    "PluginActionExecutionRevisionProviding": "1.2.0",
    "PluginActionExposureProviding": "1.2.0",
    "PluginActionPermissionProviding": "1.2.0",
    "LegacyActionShortcutAssignment": "1.2.0",
    "PluginLegacyActionShortcutProviding": "1.2.0",
    "ActionSurfaceCatalogItem": "1.2.0",
    "ActionGridPresentationEntry": "1.2.0",
    "ActionGridHostContext": "1.2.0",
    "ActionGridHostContextConsuming": "1.2.0",
    "TrackpadActionHostContext": "1.2.0",
    "TrackpadActionHostContextConsuming": "1.2.0",
    "PluginActionHostExecutionResult": "1.2.1",
    "PluginActionExecutionHostContext": "1.2.1",
    "PluginActionExecutionHostContextConsuming": "1.2.1",
    "ActionSurfaceAssignmentSummary": "1.2.0",
    "ActionSurfaceAssignmentSummarizing": "1.2.0",
    # Portable preferences and input ownership added with the shared surfaces.
    "PluginPortablePreferencesRestorationReporting": "1.2.0",
    "PluginPortablePreferencesActionReferencesProviding": "1.2.0",
    "PluginActionReferenceBackupDisposition": "1.2.0",
    "PluginActionReferenceBackupProviding": "1.2.0",
    "PluginInputGestureClaim": "1.2.0",
    "PluginInputGestureConflict": "1.2.0",
    "PluginInputGestureClaimProviding": "1.2.0",
    "PluginInputGestureConflictConsuming": "1.2.0",
    # Shared lifecycle and presentation helpers introduced in host 1.2.
    "PluginCallbackContext": "1.2.0",
    "PluginPresentationSafety": "1.2.0",
    "PluginDashboardPresenting": "1.2.1",
    "PluginProcessGroupLease": "1.2.0",
    "PluginSystemImage": "1.2.0",
    # Contextual plugin-settings search contracts introduced in host 1.2.1.
    "PluginSettingsSearchFocusing": "1.2.1",
    "PluginSettingsSearchFocusMetadataProviding": "1.2.1",
    "PluginSettingsSearchTarget": "1.2.1",
    # Side-aware atomic keyboard output introduced in host 1.2.1.
    "KeyboardKeyTap": "1.2.1",
    "KeyboardKeyTapFormatter": "1.2.1",
    "MacToolsSyntheticInputEvent": "1.2.1",
    "KeyboardKeyTapEventTransition": "1.2.1",
    "KeyboardKeyTapEventPoster": "1.2.1",
    "PluginKeyTapPicker": "1.2.1",
    # New accessors on the pre-existing PluginKitLocalization type.
    "keyboardKeyLeft": "1.2.1",
    "keyboardKeyRight": "1.2.1",
    "keyboardKeyTapPickerHelp": "1.2.1",
    "keyboardKeyTapUnset": "1.2.1",
    "keyboardKeyTapUnsupportedHelp": "1.2.1",
    "keyboardKeyGroupModifiers": "1.2.1",
    "keyboardKeyGroupNavigation": "1.2.1",
    "keyboardKeyGroupKeypad": "1.2.1",
    "keyboardKeyGroupOther": "1.2.1",
    # Shared component-panel theme surfaces introduced in host 1.2.
    "PluginComponentTheme": "1.2.0",
    "PluginComponentCardBackground": "1.2.0",
    "PluginActionSafetyStateChangeProviding": "1.2.0",
    # Shared palette, shortcut-recorder, and private-data APIs introduced after v1.2.0.
    "PluginPaletteMetrics": "1.3.0",
    "PluginPaletteColors": "1.3.1",
    "PluginPaletteChrome": "1.3.1",
    "PluginPaletteSearchChrome": "1.3.1",
    "PluginPaletteSearchCommand": "1.3.0",
    "PluginPaletteSearchField": "1.3.0",
    "PluginPaletteSearchBar": "1.3.0",
    "PluginPaletteSearchToolbar": "1.3.0",
    "PluginPaletteSurface": "1.3.0",
    "PluginFloatingPanelAppearance": "2.0.1",
    "PluginFloatingPanelShape": "2.0.1",
    "PluginFloatingPanelSurface": "2.0.1",
    "PluginPaletteSelectableRowModifier": "1.3.0",
    "pluginPaletteSelectableRow": "1.3.0",
    "PluginPaletteToolbarControlStyle": "1.3.0",
    "PluginPaletteKeyboardHint": "1.3.0",
    "PluginPaletteFooter": "1.3.0",
    "PluginPrivateDataKeychainIdentity": "1.3.0",
    "PluginSettingsActionShortcutItem": "1.3.0",
    "PluginSettingsItem": "1.3.1",
    "PluginInlineShortcutSettingsContextConsuming": "1.3.0",
    "PluginShortcutBindingValidating": "1.3.0",
    "actionShortcutItem": "1.3.0",
    "actionShortcutItems": "1.3.0",
    "recordActionShortcut": "1.3.0",
    "clearActionShortcut": "1.3.0",
    "PluginSettingsShortcutRecorderControl": "1.3.0",
    "PluginShortcutRecordingAnchor": "1.3.0",
    "PluginWindowLayoutTargetProviding": "1.3.0",
    # Finder-extension permission presentation introduced after host 1.2.0.
    ".finderExtension": "1.2.1",
}


_WORD_TOKEN_RE = re.compile(r"[A-Za-z0-9_]+")
_SIMPLE_IDENTIFIER_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\Z")
_COMPILED_SYMBOL_PATTERNS: dict[str, re.Pattern[str]] = {}


def _symbol_pattern(symbol: str) -> re.Pattern[str]:
    pattern = _COMPILED_SYMBOL_PATTERNS.get(symbol)
    if pattern is None:
        pattern = re.compile(rf"(?<![A-Za-z0-9_]){re.escape(symbol)}(?![A-Za-z0-9_])")
        _COMPILED_SYMBOL_PATTERNS[symbol] = pattern
    return pattern


def source_uses_symbol(source: str, symbol: str) -> bool:
    return _symbol_pattern(symbol).search(source) is not None


def _source_uses_symbol_with_tokens(
    source: str,
    word_tokens: frozenset[str],
    symbol: str,
    is_simple_word: bool | None = None,
    bare_word: str | None = None,
) -> bool:
    if is_simple_word is None:
        is_simple_word = bool(_SIMPLE_IDENTIFIER_RE.fullmatch(symbol))
    if is_simple_word:
        return symbol in word_tokens
    bare = symbol.lstrip(".") if bare_word is None else bare_word
    if bare and bare not in word_tokens:
        return False
    return source_uses_symbol(source, symbol)


def public_top_level_type_names(source: str) -> set[str]:
    return set(re.findall(
        r"^public\s+(?:final\s+)?(?:struct|enum|protocol|class|actor|typealias)\s+"
        r"([A-Za-z_][A-Za-z0-9_]*)",
        source,
        flags=re.MULTILINE,
    ))


def public_extension_function_names(source: str, extended_type: str) -> set[str]:
    names: set[str] = set()
    depth = 0
    inside_extension = False
    extension_pattern = re.compile(
        rf"^public\s+extension\s+{re.escape(extended_type)}\s*\{{"
    )
    for line in source.splitlines():
        if not inside_extension:
            if extension_pattern.search(line):
                inside_extension = True
                depth = line.count("{") - line.count("}")
            continue
        if depth == 1:
            match = re.match(r"^\s*func\s+([A-Za-z_][A-Za-z0-9_]*)", line)
            if match is not None:
                names.add(match.group(1))
        depth += line.count("{") - line.count("}")
        if depth == 0:
            inside_extension = False
    return names


def version_tuple(value: str) -> tuple[int, ...]:
    return tuple(int(component) for component in value.split("."))


_PARSED_MINIMUM_HOSTS: tuple[tuple[str, str, tuple[int, ...], bool, str], ...] = tuple(
    (
        symbol,
        required,
        version_tuple(required),
        bool(_SIMPLE_IDENTIFIER_RE.fullmatch(symbol)),
        symbol.lstrip("."),
    )
    for symbol, required in NEW_API_MINIMUM_HOSTS.items()
)


def _minimum_host_violations_with_tokens(
    plugin_id: str,
    declared: str,
    source: str,
    word_tokens: frozenset[str] | None = None,
) -> list[str]:
    declared_version = version_tuple(declared)
    applicable = [
        entry for entry in _PARSED_MINIMUM_HOSTS if declared_version < entry[2]
    ]
    if not applicable:
        return []
    tokens = (
        frozenset(_WORD_TOKEN_RE.findall(source))
        if word_tokens is None
        else word_tokens
    )
    return [
        f"{plugin_id} uses {symbol} but declares "
        f"minHostVersion {declared} (< {required})"
        for symbol, required, _, is_simple_word, bare_word in applicable
        if _source_uses_symbol_with_tokens(
            source,
            tokens,
            symbol,
            is_simple_word=is_simple_word,
            bare_word=bare_word,
        )
    ]


def minimum_host_violations(plugin_id: str, declared: str, source: str) -> list[str]:
    return _minimum_host_violations_with_tokens(plugin_id, declared, source)


@lru_cache(maxsize=1)
def _load_repository_plugin_sources() -> tuple[
    tuple[tuple[dict, str, frozenset[str]], ...],
    str,
    frozenset[str],
]:
    entries: list[tuple[dict, str, frozenset[str]]] = []
    all_sources: list[str] = []
    all_tokens: set[str] = set()
    for manifest_path in sorted(PLUGINS_ROOT.glob("*/plugin.json")):
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        source = "\n".join(
            path.read_text(encoding="utf-8")
            for path in sorted((manifest_path.parent / "Sources").rglob("*.swift"))
        )
        tokens = frozenset(_WORD_TOKEN_RE.findall(source))
        entries.append((manifest, source, tokens))
        all_sources.append(source)
        all_tokens.update(tokens)
    return tuple(entries), "\n".join(all_sources), frozenset(all_tokens)


def declared_app_version() -> str:
    match = re.search(
        r"(?m)^\s*MARKETING_VERSION\s*=\s*([^\s#]+)",
        APP_VERSION_CONFIG.read_text(encoding="utf-8"),
    )
    if match is None:
        raise AssertionError("MARKETING_VERSION is missing")
    return match.group(1)


class PluginMinimumHostCompatibilityTests(unittest.TestCase):
    def test_legacy_v4_catalog_remains_compatible_with_shipped_1_1_6_verifier(self) -> None:
        catalog = json.loads(LEGACY_V4_CATALOG.read_text(encoding="utf-8"))
        self.assertEqual(catalog["minimumHostVersion"], "1.1.6")
        incompatible = [
            entry["id"]
            for entry in catalog["plugins"]
            if version_tuple(entry["minimumHostVersion"]) > version_tuple("1.1.6")
        ]
        self.assertEqual(incompatible, [])

    def test_plugin_kit5_schema3_release_targets_a_new_compatibility_catalog(self) -> None:
        workflow = PLUGIN_RELEASE_WORKFLOW.read_text(encoding="utf-8")
        makefile = MAKEFILE.read_text(encoding="utf-8")
        self.assertIn(
            'PLUGIN_CATALOG_RELATIVE_PATH="docs/plugins/v5/schema3/catalog.json"',
            workflow,
        )
        self.assertIn('PLUGIN_CATALOG_MINIMUM_HOST_VERSION="1.2.1"', workflow)
        self.assertIn(
            "PLUGIN_CATALOG_MINIMUM_HOST_VERSION ?= 1.2.1",
            makefile,
        )
        released_catalog = json.loads(
            (REPO_ROOT / "docs/plugins/v5/catalog.json").read_text(encoding="utf-8")
        )
        self.assertEqual(released_catalog["schemaVersion"], 2)

    def test_schema3_release_floor_applies_to_future_plugin_kit_versions(self) -> None:
        workflow = PLUGIN_RELEASE_WORKFLOW.read_text(encoding="utf-8")
        makefile = MAKEFILE.read_text(encoding="utf-8")
        self.assertIn(
            'PLUGIN_CATALOG_RELATIVE_PATH="docs/plugins/v${PLUGIN_KIT_VERSION}/catalog.json"',
            workflow,
        )
        self.assertGreaterEqual(workflow.count('PLUGIN_CATALOG_MINIMUM_HOST_VERSION="1.2.1"'), 2)
        self.assertIn("PluginKit versions below 5 use immutable legacy catalogs", workflow)
        self.assertIn("if (( PLUGIN_KIT_VERSION < 5 )); then", workflow)
        self.assertIn('case " 1 2 3 4 " in', makefile)

    def test_every_current_plugin_targets_plugin_kit7_and_host_1_3_1(self) -> None:
        compatibility = (REPO_ROOT / "Sources/MacToolsPluginKit/PluginKitCompatibility.swift").read_text()
        self.assertIn("currentVersion = 7", compatibility)
        incompatible = []
        plugin_entries, _, _ = _load_repository_plugin_sources()
        app_version = version_tuple(declared_app_version())
        min_supported = version_tuple("1.3.1")
        for manifest, _, _ in plugin_entries:
            if (
                manifest["pluginKitVersion"] != 7
                or version_tuple(manifest["minHostVersion"]) < min_supported
                or version_tuple(manifest["minHostVersion"]) > app_version
            ):
                incompatible.append(manifest["id"])
        self.assertEqual(incompatible, [])

    def test_every_new_plugin_kit_api_is_exported_by_the_declared_app_version(self) -> None:
        app_version = declared_app_version()
        newer_symbols = {
            symbol: required
            for symbol, required in NEW_API_MINIMUM_HOSTS.items()
            if version_tuple(required) > version_tuple(app_version)
        }
        self.assertEqual(newer_symbols, {})

    def test_new_plugin_kit_api_consumers_require_compatible_host(self) -> None:
        violations: list[str] = []
        plugin_entries, _, _ = _load_repository_plugin_sources()
        for manifest, source, word_tokens in plugin_entries:
            declared = manifest.get("minHostVersion", "0")
            violations += _minimum_host_violations_with_tokens(
                manifest["id"], declared, source, word_tokens
            )

        self.assertEqual(violations, [], "\n".join(violations))

    def test_voice_bridge_public_types_have_recorded_minimum_hosts(self) -> None:
        source = PLUGIN_INTERFACES.with_name("PluginVoiceControlHostContext.swift").read_text(encoding="utf-8")
        for symbol in public_top_level_type_names(source):
            with self.subTest(symbol=symbol):
                expected = "2.2.5" if symbol == "PluginVoiceSelfParameterizedActionProviding" else "2.2.0"
                previous = "2.2.0" if expected == "2.2.5" else "2.1.0"
                self.assertEqual(NEW_API_MINIMUM_HOSTS.get(symbol), expected)
                self.assertTrue(minimum_host_violations("probe", previous, symbol))
        approvals = PLUGIN_INTERFACES.with_name("PluginVoiceConfirmation.swift").read_text(encoding="utf-8")
        for symbol in public_top_level_type_names(approvals):
            with self.subTest(symbol=symbol):
                self.assertEqual(NEW_API_MINIMUM_HOSTS.get(symbol), "2.2.5")
                self.assertTrue(minimum_host_violations("probe", "2.2.4", symbol))

    def test_physical_input_claim_packages_exclude_pre_claim_nightly_hosts(self) -> None:
        for plugin in ("InputRemapping", "QuitProtection", "TrackpadGestures", "WindowSwitcher"):
            with self.subTest(plugin=plugin):
                manifest = json.loads((PLUGINS_ROOT / plugin / "plugin.json").read_text(encoding="utf-8"))
                self.assertGreater(version_tuple(manifest["minHostVersion"]), version_tuple("2.2.4"))

    def test_semantic_voice_function_contract_records_minimum_host(self) -> None:
        source = PLUGIN_INTERFACES.with_name("PluginVoiceFunctions.swift").read_text(encoding="utf-8")
        for symbol in public_top_level_type_names(source):
            with self.subTest(symbol=symbol):
                self.assertEqual(NEW_API_MINIMUM_HOSTS.get(symbol), "2.2.5")
                self.assertTrue(minimum_host_violations("probe", "2.2.4", symbol))
        self.assertTrue(minimum_host_violations("probe", "2.2.4", ".opensInterface"))

    def test_plugin_permission_kind_preserves_released_case_order(self) -> None:
        source = PLUGIN_MODELS.read_text(encoding="utf-8")
        match = re.search(
            r"public enum PluginPermissionKind\s*\{(?P<body>.*?)\n\}",
            source,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(match)
        cases = re.findall(r"^\s*case\s+(\w+)", match.group("body"), flags=re.MULTILINE)
        self.assertEqual(
            cases[:6],
            [
                "accessibility",
                "inputMonitoring",
                "calendarFullAccess",
                "automation",
                "screenRecording",
                "finderExtension",
            ],
        )

    def test_action_model_inventory_covers_every_public_type_used_by_plugins(self) -> None:
        action_model_symbols = public_top_level_type_names(
            ACTION_MODELS.read_text(encoding="utf-8")
            + "\n" + ACTION_MODELS.with_name("ActionInputModels.swift").read_text(encoding="utf-8")
        )
        _, plugin_source, plugin_tokens = _load_repository_plugin_sources()
        used_symbols = {
            symbol
            for symbol in action_model_symbols
            if _source_uses_symbol_with_tokens(plugin_source, plugin_tokens, symbol)
        }
        self.assertEqual(
            used_symbols - NEW_API_MINIMUM_HOSTS.keys(),
            set(),
            "Public ActionModels types used by plugins must declare their minimum host",
        )

    def test_menu_bar_icon_inventory_covers_new_public_types(self) -> None:
        source = PLUGIN_INTERFACES.with_name("PluginMenuBarIcon.swift").read_text(encoding="utf-8")
        symbols = public_top_level_type_names(source)
        self.assertEqual(symbols - NEW_API_MINIMUM_HOSTS.keys(), set())
        for symbol in symbols:
            with self.subTest(symbol=symbol):
                self.assertTrue(minimum_host_violations("probe", "1.3.0", symbol))
                self.assertEqual(minimum_host_violations("probe", "1.3.1", symbol), [])

    def test_action_input_apis_reject_released_host_1_3_0(self) -> None:
        source = ACTION_MODELS.with_name("ActionInputModels.swift").read_text(encoding="utf-8")
        symbols = {
            "ActionInputDescriptor",
            "ActionInputSession",
            "PluginActionInputProviding",
            "PluginActionInputPresentationRequesting",
        }
        self.assertTrue(symbols <= public_top_level_type_names(source))
        for symbol in symbols:
            with self.subTest(symbol=symbol):
                self.assertEqual(NEW_API_MINIMUM_HOSTS[symbol], "1.3.1")
                self.assertEqual(len(minimum_host_violations("probe", "1.3.0", symbol)), 1)
                self.assertEqual(minimum_host_violations("probe", "1.3.1", symbol), [])

    def test_action_execution_bridge_inventory_requires_the_first_compatible_host(self) -> None:
        bridge = REPO_ROOT / "Sources/MacToolsPluginKit/PluginActionExecutionHostContext.swift"
        symbols = public_top_level_type_names(bridge.read_text(encoding="utf-8"))
        self.assertTrue(symbols)
        for symbol in symbols:
            with self.subTest(symbol=symbol):
                self.assertEqual(NEW_API_MINIMUM_HOSTS.get(symbol), "1.2.1")
                self.assertTrue(minimum_host_violations("legacy", "1.2.0", symbol))

    def test_dashboard_presentation_apis_reject_host_1_2_0(self) -> None:
        symbols = {
            "PluginDashboardPresenting",
        }
        interfaces = (REPO_ROOT / "Sources/MacToolsPluginKit/PluginInterfaces.swift").read_text(
            encoding="utf-8"
        )
        self.assertTrue(symbols <= public_top_level_type_names(interfaces))
        for symbol in symbols:
            self.assertEqual(NEW_API_MINIMUM_HOSTS[symbol], "1.2.1")
            self.assertEqual(len(minimum_host_violations("probe", "1.2.0", symbol)), 1)
            self.assertEqual(minimum_host_violations("probe", "1.2.1", symbol), [])

    def test_host_2_2_0_apis_require_host_2_2_0(self) -> None:
        symbols = {
            "PluginAppMenuBarIconVisibilityControlling",
            "PluginMenuBarPanelPresentationRequest",
            "PluginMenuBarPanelPresenting",
        }
        interfaces = PLUGIN_INTERFACES.read_text(encoding="utf-8")
        self.assertTrue(symbols <= public_top_level_type_names(interfaces))
        for symbol in symbols:
            with self.subTest(symbol=symbol):
                self.assertEqual(NEW_API_MINIMUM_HOSTS[symbol], "2.2.0")
                self.assertEqual(len(minimum_host_violations("probe", "2.1.0", symbol)), 1)
                self.assertEqual(minimum_host_violations("probe", "2.2.0", symbol), [])

    def test_global_panel_inventory_requires_host_1_3_1(self) -> None:
        source = (REPO_ROOT / "Sources/MacToolsPluginKit/PluginPanelPresentation.swift").read_text(encoding="utf-8")
        for symbol in public_top_level_type_names(source):
            with self.subTest(symbol=symbol):
                self.assertEqual(NEW_API_MINIMUM_HOSTS.get(symbol), "1.3.1")
                self.assertTrue(minimum_host_violations("probe", "1.3.0", symbol))
                self.assertEqual(minimum_host_violations("probe", "1.3.1", symbol), [])

    def test_icon_widget_inventory_requires_host_1_3_1(self) -> None:
        for symbol in ("PluginPanelIconControl", "iconWidget"):
            self.assertEqual(NEW_API_MINIMUM_HOSTS[symbol], "1.3.1")
            self.assertTrue(minimum_host_violations("probe", "1.3.0", symbol))
            self.assertEqual(minimum_host_violations("probe", "1.3.1", symbol), [])

    def test_centered_window_snap_inventory_requires_host_1_3_1(self) -> None:
        for filename in ("WindowSnapGeometry.swift", "WindowSnapOverlayController.swift", "PluginWindowSnapCoordinator.swift"):
            source = (REPO_ROOT / "Sources/MacToolsPluginKit" / filename).read_text(encoding="utf-8")
            for symbol in public_top_level_type_names(source):
                self.assertEqual(NEW_API_MINIMUM_HOSTS[symbol], "1.3.1")
                self.assertTrue(minimum_host_violations("probe", "1.3.0", symbol))
                self.assertEqual(minimum_host_violations("probe", "1.3.1", symbol), [])

    def test_component_theme_inventory_covers_every_public_type_used_by_plugins(self) -> None:
        component_theme_symbols = public_top_level_type_names(
            COMPONENT_THEME_MODELS.read_text(encoding="utf-8")
            + "\n" + COMPONENT_THEME_MODELS.with_name("PluginTypography.swift").read_text(encoding="utf-8")
            + "\n" + COMPONENT_THEME_MODELS.with_name("PluginMetricValue.swift").read_text(encoding="utf-8")
        )
        _, plugin_source, plugin_tokens = _load_repository_plugin_sources()
        used_symbols = {
            symbol
            for symbol in component_theme_symbols
            if _source_uses_symbol_with_tokens(plugin_source, plugin_tokens, symbol)
        }
        self.assertEqual(
            used_symbols - NEW_API_MINIMUM_HOSTS.keys(),
            set(),
            "Public component-theme types used by plugins must declare their minimum host",
        )

    def test_palette_inventory_covers_every_public_api_used_by_plugins(self) -> None:
        source = PLUGIN_PALETTE_COMPONENTS.read_text(encoding="utf-8")
        palette_symbols = public_top_level_type_names(source)
        palette_symbols |= public_extension_function_names(source, "View")
        _, plugin_source, plugin_tokens = _load_repository_plugin_sources()
        used_symbols = {
            symbol
            for symbol in palette_symbols
            if _source_uses_symbol_with_tokens(plugin_source, plugin_tokens, symbol)
        }
        self.assertEqual(
            used_symbols - NEW_API_MINIMUM_HOSTS.keys(),
            set(),
            "Public palette APIs used by plugins must declare their minimum host",
        )

    def test_clipboard_shortcut_extension_apis_require_host_1_3(self) -> None:
        interfaces = PLUGIN_INTERFACES.read_text(encoding="utf-8")
        settings_models = PLUGIN_SETTINGS_MODELS.read_text(encoding="utf-8")
        symbols_by_source = {
            "PluginShortcutBindingValidating": interfaces,
            "actionShortcutItem": settings_models,
            "actionShortcutItems": settings_models,
            "recordActionShortcut": settings_models,
            "clearActionShortcut": settings_models,
        }
        for symbol, source in symbols_by_source.items():
            with self.subTest(symbol=symbol):
                self.assertTrue(source_uses_symbol(source, symbol))
                self.assertEqual(NEW_API_MINIMUM_HOSTS.get(symbol), "1.3.0")
                self.assertTrue(minimum_host_violations("legacy", "1.2.1", symbol))
    def test_symbol_matching_rejects_legacy_consumer_without_substring_false_positive(self) -> None:
        self.assertTrue(source_uses_symbol("let risk: ActionRisk = .safe", "ActionRisk"))
        self.assertFalse(source_uses_symbol("struct MyActionRiskWrapper {}", "ActionRisk"))
        self.assertEqual(
            minimum_host_violations("synthetic-legacy-plugin", "1.1.6", "let x = 123ActionRisk"),
            [],
        )
        self.assertEqual(
            minimum_host_violations("synthetic-legacy-plugin", "2.1.0", "let x = foo.microphone"),
            [],
        )
        self.assertEqual(
            minimum_host_violations("synthetic-legacy-plugin", "2.1.0", "case .microphone:"),
            [
                "synthetic-legacy-plugin uses .microphone but declares "
                "minHostVersion 2.1.0 (< 2.2.0)"
            ],
        )
        self.assertEqual(
            minimum_host_violations(
                "synthetic-legacy-plugin",
                "1.1.6",
                "let risk: ActionRisk = .safe",
            ),
            [
                "synthetic-legacy-plugin uses ActionRisk but declares "
                "minHostVersion 1.1.6 (< 1.2.0)"
            ],
        )
        self.assertEqual(
            minimum_host_violations(
                "synthetic-legacy-plugin",
                "1.2.0",
                "final class Plugin: PluginInlineShortcutSettingsContextConsuming {}\n"
                "let anchor = PluginShortcutRecordingAnchor()",
            ),
            [
                "synthetic-legacy-plugin uses "
                "PluginInlineShortcutSettingsContextConsuming but declares "
                "minHostVersion 1.2.0 (< 1.3.0)",
                "synthetic-legacy-plugin uses PluginShortcutRecordingAnchor but declares "
                "minHostVersion 1.2.0 (< 1.3.0)",
            ],
        )


if __name__ == "__main__":
    unittest.main()
