#!/usr/bin/env python3
"""Validate localization contracts and inventory English fallback coverage.

Static lookup discovery covers host tables, PluginKit, Finder Sync, and plugin
wrappers. Computed keys and user-authored content still need manual review.
Translation gaps are reported separately from broken lookups. The repository
validation gate uses --require-complete to reject missing supported languages.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
from collections import Counter

ROOT = Path(__file__).resolve().parents[1]
LOCALES = frozenset("en zh-Hans zh-Hant es fr ru pt de ja ko ar tr".split())
TABLES = {
    "settings": "Settings", "plugins": "Plugins", "search": "Search",
    "preferencesBackup": "PreferencesBackup", "feature": "FeatureUI",
}
LITERAL = r'"((?:\\.|[^"\\])*)"'
FORMAT = re.compile(r'%(?:(\d+)\$)?[-+#0 ]*(?:\d+|\*)?(?:\.(?:\d+|\*))?(hh|ll|[hljztqL])?([@diuoxXfFeEgGcsSpaA%])')
FORMAT_RESOURCE = re.compile(r'%(?:\d+\$)?(?:[-+#0 ]*\d*(?:\.\d+)?)(?:hh|ll|[hljztqL])?[@diuoxXfFeEgGcsS](?![a-zA-Z])')
COMMENT_OR_STRING = re.compile(r'"""[\s\S]*?"""|"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/')
CONTROL_CHAR = re.compile(r'[\x00-\x1f]')
LEGACY_STRINGS_ENTRY = re.compile(LITERAL + r'\s*=\s*' + LITERAL + r'\s*;')
COMPUTED_SUFFIX = re.compile(r'\s*\+')
APP_L10N_PATTERNS = tuple(
    (
        f"AppL10n.{method}",
        re.compile(r'AppL10n\.' + method + r'(?:PluralFormat|Format)?\(\s*' + LITERAL),
        f"Sources/Resources/Localization/{table}.xcstrings",
    )
    for method, table in TABLES.items()
)
FEATURE_L10N_PATTERN = re.compile(r'FeatureL10n\.(?:string|format)\(\s*' + LITERAL)
RIGHT_CLICK_PATTERN = re.compile(r'RightClickLocalization\.(?:string|format)\(\s*' + LITERAL)
FINDER_LOCALIZED_PATTERN = re.compile(r'\blocalized\(\s*' + LITERAL)
DETAIL_SECTION_PATTERN = re.compile(r'detailSection\(\s*' + LITERAL)
PANEL_TEXT_PATTERN = re.compile(r'\btext\(\s*' + LITERAL)
ALIAS_LABEL_PATTERN = re.compile(r'\blabel\(\s*' + LITERAL)
DETAIL_COPY_PATTERN = re.compile(LITERAL + r'\s*:\s*' + LITERAL)
PLUGINKIT_STRING_PATTERN = re.compile(r'\bstring\(\s*' + LITERAL + r'(?=\s*,\s*defaultValue:)')
APP_INTENTS_PATTERN = re.compile(
    r'(?:String\(\s*localized:|LocalizedStringResource\s*=|IntentDescription\(|TypeDisplayRepresentation\(\s*name:|@Parameter\(title:|shortTitle:)\s*'
    + LITERAL
)
PLUGIN_LOCALIZATION_PATTERN = re.compile(
    r'(?:localization|l10n|(?<=\w)Localization)\.(?:string|format)\(\s*' + LITERAL
)
PLUGIN_LOWER_LOCALIZATION_PATTERN = re.compile(r'localization\.(?:string|format)\(\s*' + LITERAL)
PLUGIN_L10N_PATTERN = re.compile(r'l10n\.(?:string|format)\(\s*' + LITERAL)
PLUGIN_NAMED_LOCALIZATION_PATTERN = re.compile(r'Localization\.(?:string|format)\(\s*' + LITERAL)
WORD_CHAR = re.compile(r'\w')
PLUGIN_LOCALIZED_HELPER_PATTERN = re.compile(r'\blocalized(?:Format|Key)?\(\s*' + LITERAL)
DISK_CLEAN_PREFIX_PATTERN = re.compile(r'localizationKeyPrefix:\s*' + LITERAL)
PLUGIN_SHORT_HELPER_PATTERN = re.compile(r'\b(?:text|string|format)\(\s*' + LITERAL + r'(?=\s*,\s*")')
MAC_SETTINGS_PATTERN = re.compile(r'MacSettingsStrings\.(?:text|format)\(\s*' + LITERAL)
SIRI_TEXT_PATTERN = re.compile(r'\btext\(\s*' + LITERAL)
SPECIAL_HOST_PATHS = frozenset({
    "Sources/Extensions/RightClickFinderSync/RightClickFinderSync.swift",
    "Sources/App/MarketplacePluginDetailView.swift",
    "Sources/App/PanelLayoutEditingSession.swift",
    "Sources/App/CommandPaletteAliasSettings.swift",
    "Sources/App/MarketplacePluginDetailCopy.swift",
})
SHORT_HELPER_PLUGINS = frozenset({
    "AIUsage", "Screenshot", "DisplayBrightness", "WindowSwitcher", "StorageExplorer"
})


def literal(value: str) -> str:
    if "\\" not in value and CONTROL_CHAR.search(value) is None:
        return value
    return json.loads('"' + value + '"')


def _strip_comment(match: re.Match[str]) -> str:
    text = match[0]
    if text.startswith('"'):
        return text
    if text.startswith("//"):
        return ""
    newline_count = text.count("\n")
    return "\n" * newline_count if newline_count else " "


def source_without_comments(source: str) -> str:
    # Preserve string literals and line numbers, including comment-like URLs.
    if "//" not in source and "/*" not in source:
        return source
    return COMMENT_OR_STRING.sub(_strip_comment, source)


def string_units(value: dict):
    if "stringUnit" in value:
        yield value["stringUnit"]
    for children in value.get("variations", {}).values():
        for child in children.values():
            yield from string_units(child)
    for substitution in value.get("substitutions", {}).values():
        yield from string_units(substitution)


def format_signature(value: str) -> dict[int, str]:
    if "%" not in value:
        return {}
    result = {}
    next_index = 1
    for match in FORMAT.finditer(value):
        if match[3] == "%":
            continue
        index = int(match[1]) if match[1] else next_index
        conversion = match[3]
        # Signedness does not change the ABI; widths and pointer types do.
        conversion = "d" if conversion in "diuoxX" else conversion
        result[index] = (match[2] or "") + conversion
        next_index = index + 1
    return result


def _collect_repo_files(root: Path) -> tuple[list[tuple[list[Path], list[Path]]], list[Path]]:
    catalog_groups: list[tuple[list[Path], list[Path]]] = []
    swift_paths: list[Path] = []
    for base_name in ("Sources", "Plugins"):
        base_dir = root / base_name
        if not base_dir.exists():
            continue
        base_xcstrings: list[Path] = []
        base_legacy: list[Path] = []
        base_swift: list[Path] = []
        for dirpath, _, filenames in os.walk(base_dir):
            current = Path(dirpath)
            is_lproj = current.name.endswith(".lproj")
            in_tests = "Tests" in current.relative_to(root).parts
            for filename in filenames:
                if filename.endswith(".xcstrings"):
                    base_xcstrings.append(current / filename)
                elif is_lproj and filename.endswith(".strings"):
                    base_legacy.append(current / filename)
                elif not in_tests and filename.endswith(".swift"):
                    base_swift.append(current / filename)
        catalog_groups.append((sorted(base_xcstrings), sorted(base_legacy)))
        swift_paths.extend(sorted(base_swift))
    return catalog_groups, swift_paths


def _load_catalogs_from_groups(
    root: Path,
    catalog_groups: list[tuple[list[Path], list[Path]]],
) -> dict[str, dict]:
    catalogs = {}
    for xcstrings_paths, legacy_strings_paths in catalog_groups:
        for path in xcstrings_paths:
            catalogs[str(path.relative_to(root))] = json.loads(path.read_text())["strings"]
        # System Soft Restart deliberately ships hand-authored .strings tables.
        for path in legacy_strings_paths:
            table = str(path.parent.parent.relative_to(root) / (path.stem + ".xcstrings"))
            language = path.parent.stem
            entries = catalogs.setdefault(table, {})
            for match in LEGACY_STRINGS_ENTRY.finditer(path.read_text()):
                entries.setdefault(literal(match[1]), {}).setdefault("localizations", {})[language] = {
                    "stringUnit": {"state": "translated", "value": literal(match[2])}
                }
    return catalogs


def load_catalogs(root: Path) -> dict[str, dict]:
    catalog_groups, _ = _collect_repo_files(root)
    return _load_catalogs_from_groups(root, catalog_groups)


def references(path: str, source: str):
    parts = Path(path).parts
    plugin_catalog = str(Path(*parts[:2]) / "Resources/Localizable.xcstrings") if parts[0] == "Plugins" else None
    has_shared_trigger = (
        "AppL10n." in source
        or "FeatureL10n." in source
        or "RightClickLocalization." in source
    )
    if plugin_catalog is None:
        if (
            not has_shared_trigger
            and path not in SPECIAL_HOST_PATHS
            and parts[:2] not in {("Sources", "MacToolsPluginKit"), ("Sources", "MacToolsAppIntents")}
        ):
            return
    elif (
        not has_shared_trigger
        and parts[1] not in SHORT_HELPER_PLUGINS
        and parts[1] not in {"DiskClean", "MacSettings", "Siri"}
        and "localization." not in source
        and "l10n." not in source
        and "Localization." not in source
        and "localized" not in source
    ):
        return

    source = source_without_comments(source)

    def matches(pattern: re.Pattern[str], catalog: str, prefix: str = "", require_word_before: bool = False):
        last_offset = 0
        last_line = 1
        for match in pattern.finditer(source):
            if require_word_before:
                start = match.start()
                if start == 0 or WORD_CHAR.match(source, start - 1) is None:
                    continue
            raw = match[match.lastindex]
            # A literal prefix of a computed expression is not a complete key.
            if "\\(" in raw or COMPUTED_SUFFIX.match(source, match.end()):
                continue
            start = match.start()
            last_line += source.count("\n", last_offset, start)
            last_offset = start
            yield {"path": path, "line": last_line,
                   "catalog": catalog, "key": prefix + literal(raw)}

    if "AppL10n." in source:
        for needle, pattern, catalog in APP_L10N_PATTERNS:
            if needle in source:
                yield from matches(pattern, catalog)
    if "FeatureL10n." in source:
        yield from matches(FEATURE_L10N_PATTERN, "Sources/Resources/Localization/FeatureUI.xcstrings")
    if "RightClickLocalization." in source:
        yield from matches(RIGHT_CLICK_PATTERN, "Sources/Core/RightClick/RightClick.xcstrings")
    if path == "Sources/Extensions/RightClickFinderSync/RightClickFinderSync.swift":
        yield from matches(FINDER_LOCALIZED_PATTERN, "Sources/Core/RightClick/RightClick.xcstrings")
    if path == "Sources/App/MarketplacePluginDetailView.swift":
        yield from matches(DETAIL_SECTION_PATTERN, "Sources/Resources/Localization/Plugins.xcstrings")
    if path == "Sources/App/PanelLayoutEditingSession.swift":
        yield from matches(PANEL_TEXT_PATTERN, "Sources/Resources/Localization/Settings.xcstrings", "panel.layout.")
    if path == "Sources/App/CommandPaletteAliasSettings.swift":
        yield from matches(ALIAS_LABEL_PATTERN, "Sources/Resources/Localization/Settings.xcstrings", "actionInput.alias.")
    if path == "Sources/App/MarketplacePluginDetailCopy.swift":
        last_offset = 0
        last_line = 1
        for match in DETAIL_COPY_PATTERN.finditer(source):
            start = match.start()
            last_line += source.count("\n", last_offset, start)
            last_offset = start
            yield {"path": path, "line": last_line,
                   "catalog": "Sources/Resources/Localization/Plugins.xcstrings",
                   "key": "plugin.marketplace.label." + literal(match[1])}
    if parts[:2] == ("Sources", "MacToolsPluginKit") and "string(" in source:
        yield from matches(PLUGINKIT_STRING_PATTERN, "Sources/MacToolsPluginKit/Resources/Localizable.xcstrings")
    if parts[:2] == ("Sources", "MacToolsAppIntents"):
        yield from matches(APP_INTENTS_PATTERN, "Sources/MacToolsAppIntents/Resources/Localizable.xcstrings")
    if plugin_catalog:
        has_lower = "localization." in source
        has_l10n = "l10n." in source
        has_named = "Localization." in source
        trigger_count = has_lower + has_l10n + has_named
        if trigger_count == 1:
            if has_lower:
                yield from matches(PLUGIN_LOWER_LOCALIZATION_PATTERN, plugin_catalog)
            elif has_l10n:
                yield from matches(PLUGIN_L10N_PATTERN, plugin_catalog)
            else:
                yield from matches(PLUGIN_NAMED_LOCALIZATION_PATTERN, plugin_catalog, require_word_before=True)
        elif trigger_count > 1:
            yield from matches(PLUGIN_LOCALIZATION_PATTERN, plugin_catalog)
        if path != "Plugins/DiskClean/Sources/DiskCleanRuleModels.swift" and "localized" in source:
            yield from matches(PLUGIN_LOCALIZED_HELPER_PATTERN, plugin_catalog)
        if parts[1] == "DiskClean" and "localizationKeyPrefix:" in source:
            last_offset = 0
            last_line = 1
            for match in DISK_CLEAN_PREFIX_PATTERN.finditer(source):
                start = match.start()
                last_line += source.count("\n", last_offset, start)
                last_offset = start
                prefix = literal(match[1])
                for field in ("whyMatched", "consequence", "regeneration"):
                    yield {"path": path, "line": last_line,
                           "catalog": plugin_catalog, "key": prefix + "." + field}
        if parts[1] in SHORT_HELPER_PLUGINS:
            prefix = "storageExplorer." if parts[1] == "StorageExplorer" else ""
            yield from matches(PLUGIN_SHORT_HELPER_PATTERN, plugin_catalog, prefix)
        if parts[1] == "MacSettings" and "MacSettingsStrings." in source:
            yield from matches(MAC_SETTINGS_PATTERN, "Plugins/MacSettings/Resources/MacSettings.xcstrings")
        if parts[1] == "Siri" and "text(" in source:
            yield from matches(SIRI_TEXT_PATTERN, plugin_catalog)


def vocabulary_references(root: Path):
    """Check computed Marketplace keys against the manifest's closed vocabularies."""
    path = root / "docs/plugins/plugin-manifest.schema.json"
    if not path.exists():
        return
    schema = json.loads(path.read_text())
    definitions = schema["$defs"]
    privacy = schema["properties"]["privacy"]["properties"]
    groups = {
        "risk": definitions["actionPolicy"]["properties"]["risk"]["enum"],
        "surface": definitions["surface"]["enum"],
        "permission": definitions["permission"]["enum"],
        "network": privacy["networkUse"]["enum"],
        "data.telemetry": privacy["telemetry"]["enum"],
        "retention": privacy["retention"]["properties"]["policy"]["enum"],
    }
    for group, values in groups.items():
        for value in values:
            yield {"path": str(path.relative_to(root)),
                   "catalog": "Sources/Resources/Localization/Plugins.xcstrings",
                   "key": f"plugin.marketplace.{group}.{value}"}


def audit(root: Path) -> dict:
    catalog_groups, swift_paths = _collect_repo_files(root)
    catalogs = _load_catalogs_from_groups(root, catalog_groups)
    errors = []
    gaps = []
    all_references = []
    for path in swift_paths:
        for ref in references(str(path.relative_to(root)), path.read_text()):
            all_references.append(ref)
    all_references.extend(vocabulary_references(root))
    english_keys_by_catalog: dict[str, set[str]] = {}
    for path, entries in catalogs.items():
        english_keys = set()
        for key, entry in entries.items():
            localizations = entry.get("localizations", {})
            if not LOCALES.issubset(localizations):
                gaps.append({"catalog": path, "key": key, "languages": sorted(LOCALES - set(localizations))})
            units_by_language: dict[str, list[dict]] = {}
            for language, localization in localizations.items():
                if "variations" not in localization and "substitutions" not in localization:
                    if "stringUnit" in localization:
                        unit = localization["stringUnit"]
                        units = [unit]
                        if not unit.get("value") or unit.get("state") != "translated":
                            errors.append({"kind": "unfinished_translation", "catalog": path, "key": key, "language": language})
                    else:
                        units = []
                        errors.append({"kind": "unfinished_translation", "catalog": path, "key": key, "language": language})
                else:
                    units = list(string_units(localization))
                    if not units or any(not unit.get("value") or unit.get("state") != "translated" for unit in units):
                        errors.append({"kind": "unfinished_translation", "catalog": path, "key": key, "language": language})
                units_by_language[language] = units
            english = units_by_language.get("en", [])
            if english:
                english_keys.add(key)
            # Only format resources are checked. Plain copy can contain literal
            # percentages such as "100% per core", which are not printf inputs.
            if any("%" in unit["value"] and FORMAT_RESOURCE.search(unit["value"]) for unit in english):
                other = localizations.get("en", {}).get("variations", {}).get("plural", {}).get("other", {})
                # Prefer the required catch-all form when branches have the
                # same number of arguments; a count-free form can have fewer.
                expected = max((format_signature(unit["value"]) for unit in [*string_units(other), *english]), key=len)
                for language, localization in localizations.items():
                    units = units_by_language[language]
                    allowed = [expected]
                    if "plural" in localization.get("variations", {}) and expected.get(1) in {"d", "ld", "lld", "hd", "hhd", "jd", "zd", "td", "qd"}:
                        # Some plural forms express the count in words. Other
                        # arguments must retain their original positions/types.
                        allowed.append({index: kind for index, kind in expected.items() if index != 1})
                    for unit in units:
                        if format_signature(unit["value"]) not in allowed:
                            errors.append({"kind": "format_mismatch", "catalog": path, "key": key, "language": language})
        english_keys_by_catalog[path] = english_keys
    missing_errors = [
        {"kind": "missing_english_resource", **ref}
        for ref in all_references
        if ref["key"] not in english_keys_by_catalog.get(ref["catalog"], ())
    ]
    errors = missing_errors + errors
    return {"catalog_count": len(catalogs), "key_count": sum(map(len, catalogs.values())),
            "reference_count": len(all_references), "errors": errors, "translation_gaps": gaps}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--json", action="store_true", help="Include every finding for review")
    parser.add_argument("--require-complete", action="store_true", help="Fail when a supported language is missing")
    args = parser.parse_args()
    result = audit(args.root)
    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
    else:
        print(f"Audited {result['catalog_count']} catalogs, {result['key_count']} keys, and {result['reference_count']} resource references.")
        for error in result["errors"]:
            print("ERROR: " + json.dumps(error, ensure_ascii=False))
        for path, count in sorted(Counter(gap["catalog"] for gap in result["translation_gaps"]).items()):
            print(f"English fallback: {path}: {count} partially translated keys")
    return bool(result["errors"] or (args.require_complete and result["translation_gaps"]))


if __name__ == "__main__":
    raise SystemExit(main())
