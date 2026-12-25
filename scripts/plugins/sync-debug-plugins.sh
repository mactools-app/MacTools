#!/bin/zsh
set -euo pipefail

if [[ -z "${PYTHON3:-}" ]]; then
    if [[ -x /usr/bin/python3 ]]; then
        PYTHON3=/usr/bin/python3
    else
        PYTHON3=python3
    fi
fi
export PYTHON3

usage() {
    cat <<'USAGE'
Usage:
  sync-debug-plugins.sh --source-dir Plugins --products-dir build/DerivedData/Build/Products/Debug --output-dir build/LocalPlugins

Synchronizes Debug plugin bundles already built by the main MacTools scheme into
development .mactoolsplugin packages, generates a local debug catalog, and copies
the packages into the MacTools Dev installed plugin store.

This script does not run xcodebuild. Run it after the Debug app build.
USAGE
}

SOURCE_DIR=""
PRODUCTS_DIR=""
OUTPUT_DIR=""
INSTALL_DIR="$HOME/Library/Application Support/MacTools Dev/Plugins/Installed"
SKIP_INSTALL=0
PLUGIN_FILTERS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --source-dir)
            SOURCE_DIR="${2:-}"
            shift 2
            ;;
        --products-dir)
            PRODUCTS_DIR="${2:-}"
            shift 2
            ;;
        --output-dir)
            OUTPUT_DIR="${2:-}"
            shift 2
            ;;
        --install-dir)
            INSTALL_DIR="${2:-}"
            shift 2
            ;;
        --plugin)
            remaining_plugin_filters="${2:-}"
            while [[ -n "$remaining_plugin_filters" ]]; do
                raw_plugin_filter="${remaining_plugin_filters%%,*}"
                if [[ "$remaining_plugin_filters" == *,* ]]; then
                    remaining_plugin_filters="${remaining_plugin_filters#*,}"
                else
                    remaining_plugin_filters=""
                fi
                raw_plugin_filter="${raw_plugin_filter#"${raw_plugin_filter%%[![:space:]]*}"}"
                raw_plugin_filter="${raw_plugin_filter%"${raw_plugin_filter##*[![:space:]]}"}"
                [[ -n "$raw_plugin_filter" ]] && PLUGIN_FILTERS+=("$raw_plugin_filter")
            done
            shift 2
            ;;
        --skip-install)
            SKIP_INSTALL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ -z "$SOURCE_DIR" || -z "$PRODUCTS_DIR" || -z "$OUTPUT_DIR" ]]; then
    usage >&2
    exit 1
fi

SOURCE_DIR="$(cd "$SOURCE_DIR" 2>/dev/null && pwd || true)"
if [[ -z "$SOURCE_DIR" || ! -d "$SOURCE_DIR" ]]; then
    echo "Plugin source directory not found: $SOURCE_DIR" >&2
    exit 1
fi
SOURCE_IS_SINGLE_PLUGIN=0
if [[ -f "$SOURCE_DIR/plugin.json" ]]; then
    SOURCE_IS_SINGLE_PLUGIN=1
fi

PRODUCTS_DIR="$(cd "$PRODUCTS_DIR" 2>/dev/null && pwd -P || true)"
if [[ -z "$PRODUCTS_DIR" || ! -d "$PRODUCTS_DIR" ]]; then
    echo "Debug build products directory not found. Run 'make build' first: $PRODUCTS_DIR" >&2
    exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MANIFEST_COPY_SCRIPT="$REPO_ROOT/scripts/plugins/copy-plugin-manifest.py"
APP_VERSION_CONFIG="$REPO_ROOT/Configs/AppVersion.xcconfig"
DEVELOPMENT_HOST_VERSION="$(
    "$PYTHON3" "$MANIFEST_COPY_SCRIPT" host-version \
        --app-version-config "$APP_VERSION_CONFIG"
)"

# Resolve a path to its canonical form, following symlinks in every existing
# component. The path may not exist yet: the deepest existing directory
# ancestor is resolved and the remaining components are appended verbatim.
# A symlink component (even a dangling one) stops the walk so it is resolved
# or refused instead of being silently appended to a different location.
resolve_path() {
    local path="$1"
    local current="$path"
    local suffix=""
    local parent=""
    while [[ -n "$current" && "$current" != "/" && ! -d "$current" && ! -L "$current" ]]; do
        suffix="/${current##*/}${suffix}"
        parent="${current%/*}"
        if [[ "$parent" == "$current" ]]; then
            current="/"
            break
        fi
        current="$parent"
    done
    if [[ -z "$current" ]]; then
        current="/"
    fi
    local resolved
    resolved="$(cd -P -- "$current" 2>/dev/null && pwd -P 2>/dev/null)" || true
    if [[ -z "$resolved" ]]; then
        printf '%s' ""
        return 1
    fi
    printf '%s%s' "$resolved" "$suffix"
}

# Refuse operations on a destination that resolves outside its intended root,
# including when an intermediate component (e.g. a pre-existing Packages
# symlink) would redirect the real location elsewhere.
assert_path_within_root() {
    local path="$1"
    local root="$2"
    local resolved_root resolved_path
    resolved_root="$(resolve_path "$root" 2>/dev/null)" || true
    resolved_path="$(resolve_path "$path" 2>/dev/null)" || true
    if [[ -z "$resolved_root" || -z "$resolved_path" ]]; then
        echo "Refusing to operate on unresolvable path outside $root: $path" >&2
        exit 1
    fi
    local root_with_slash="${resolved_root%/}/"
    if [[ "$resolved_path" != "${resolved_root%/}" && "$resolved_path" != "$root_with_slash"* ]]; then
        echo "Refusing to operate outside $resolved_root: $path (resolves to $resolved_path)" >&2
        exit 1
    fi
}

copy_package_to_installed_store() {
    local package_path="$1"
    local plugin_id="$2"
    local destination="$INSTALL_DIR/$plugin_id.mactoolsplugin"
    local staging="$INSTALL_DIR/.$plugin_id.syncing.$$.mactoolsplugin"

    assert_path_within_root "$destination" "$INSTALL_DIR"
    assert_path_within_root "$staging" "$INSTALL_DIR"

    rm -rf "$staging"
    ditto "$package_path" "$staging"
    rm -rf "$destination"
    mv "$staging" "$destination"
}

discover_plugin_records() {
    local plugin_filters_serialized=""
    for plugin_filter in "${PLUGIN_FILTERS[@]-}"; do
        plugin_filters_serialized+=$'\n'"$plugin_filter"
    done

    "$PYTHON3" - \
        "$SOURCE_DIR" \
        "$PRODUCTS_DIR" \
        "$plugin_filters_serialized" \
        "$DEVELOPMENT_HOST_VERSION" \
        "$OUTPUT_DIR" \
        "$INSTALL_DIR" \
        "$SKIP_INSTALL" \
        "$$" <<'PY'
import hashlib
import json
import os
import pathlib
import re
import sys

source_dir = pathlib.Path(sys.argv[1])
products_dir = pathlib.Path(sys.argv[2])
serialized_filters = sys.argv[3] if len(sys.argv) > 3 else ""
development_host_version = sys.argv[4]
raw_output_dir = sys.argv[5]
raw_install_dir = sys.argv[6]
skip_install = sys.argv[7] == "1"
shell_pid = sys.argv[8]
filters = {item for item in serialized_filters.splitlines() if item}

def emit_error(message: str) -> None:
    print(message, file=sys.stderr)
    raise SystemExit(1)

def validate_field(value: str) -> str:
    if "\t" in value or "\n" in value:
        emit_error(f"Unsupported tab or newline in plugin sync field: {value!r}")
    return value

PLUGIN_ID_PATTERN = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{1,126}[A-Za-z0-9]\Z")
RESERVED_PLUGIN_ID = "marketplace"
INVALID_PATH_COMPONENTS = frozenset({"", ".", ".."})
SAFE_STATE_CHAR_PATTERN = re.compile(r"[^A-Za-z0-9._-]")

def resolve_path_canonical(path: str) -> str:
    if not path:
        return ""
    current = path if path.startswith("/") else os.path.join(os.getcwd(), path)
    while len(current) > 1 and current.endswith("/"):
        current = current[:-1]
    suffix = ""
    while current and current != "/" and not os.path.isdir(current) and not os.path.islink(current):
        head, tail = os.path.split(current)
        suffix = f"/{tail}{suffix}"
        if head == current:
            current = "/"
            break
        current = head or "/"
    if not current:
        current = "/"
    if os.path.islink(current) and not os.path.isdir(current):
        return ""
    if not os.path.isdir(current):
        return ""
    resolved = os.path.realpath(current)
    if suffix:
        return f"{resolved.rstrip('/')}{suffix}"
    return resolved

def assert_within_root(path: str, root: str) -> str:
    resolved_root = resolve_path_canonical(root)
    resolved_path = resolve_path_canonical(path)
    if not resolved_root or not resolved_path:
        emit_error(f"Refusing to operate on unresolvable path outside {root}: {path}")
    root_clean = resolved_root.rstrip("/") or "/"
    root_with_slash = "/" if root_clean == "/" else f"{root_clean}/"
    if resolved_path != root_clean and not resolved_path.startswith(root_with_slash):
        emit_error(f"Refusing to operate outside {resolved_root}: {path} (resolves to {resolved_path})")
    return resolved_path

def state_file_for_plugin(state_dir: str, plugin_id: str) -> str:
    safe_name = SAFE_STATE_CHAR_PATTERN.sub("_", plugin_id)
    return f"{state_dir}/{safe_name}.sha256"

def trees_match(package_path: pathlib.Path, install_path: pathlib.Path) -> bool:
    if not install_path.is_dir() or install_path.is_symlink():
        return False

    def collect(root: pathlib.Path) -> dict[str, tuple[object, ...]]:
        entries: dict[str, tuple[object, ...]] = {}
        for current, dirs, files in os.walk(root, followlinks=False):
            current_path = pathlib.Path(current)
            rel_dir = current_path.relative_to(root).as_posix()
            for name in list(dirs):
                entry = current_path / name
                rel = name if rel_dir == "." else f"{rel_dir}/{name}"
                if entry.is_symlink():
                    entries[rel] = ("symlink", os.readlink(entry))
                    dirs.remove(name)
                else:
                    entries[rel] = ("dir", None)
            for name in files:
                entry = current_path / name
                rel = name if rel_dir == "." else f"{rel_dir}/{name}"
                if entry.is_symlink():
                    entries[rel] = ("symlink", os.readlink(entry))
                else:
                    st = entry.lstat()
                    entries[rel] = ("file", st.st_size, st.st_mode & 0o7777)
        return entries

    pkg_entries = collect(package_path)
    inst_entries = collect(install_path)
    if pkg_entries != inst_entries:
        return False

    for rel, metadata in pkg_entries.items():
        if metadata[0] != "file":
            continue
        with (package_path / rel).open("rb") as left, (install_path / rel).open("rb") as right:
            while True:
                left_chunk = left.read(65536)
                right_chunk = right.read(65536)
                if left_chunk != right_chunk:
                    return False
                if not left_chunk:
                    break
    return True

def validate_plugin_identity(
    plugin_id: str,
    bundle_relative_path: str,
    manifest: pathlib.Path,
) -> None:
    if (
        plugin_id == RESERVED_PLUGIN_ID
        or PLUGIN_ID_PATTERN.fullmatch(plugin_id) is None
    ):
        emit_error(
            f"Invalid plugin id {plugin_id!r} in {manifest}: must match the "
            "PluginPackageManifestLoader grammar "
            "([A-Za-z0-9][A-Za-z0-9._-]{1,126}[A-Za-z0-9], not 'marketplace')"
        )

    if (
        not bundle_relative_path
        or bundle_relative_path.startswith("/")
        or any(
            part in INVALID_PATH_COMPONENTS
            for part in bundle_relative_path.split("/")
        )
    ):
        emit_error(
            f"Invalid bundleRelativePath {bundle_relative_path!r} in {manifest}: "
            "must be a normalized relative path with no absolute, empty, '.', "
            "or '..' components"
        )

def discover_candidates() -> list[pathlib.Path]:
    if (source_dir / "plugin.json").is_file():
        return [source_dir]

    candidates = []
    for root, dirs, files in os.walk(source_dir):
        root_path = pathlib.Path(root)
        depth = len(root_path.relative_to(source_dir).parts)
        if depth >= 3:
            dirs[:] = []
        if "plugin.json" in files:
            candidates.append(root_path)

    return sorted(set(candidates), key=lambda path: path.name.lower())

def input_fingerprint(manifest: pathlib.Path, bundle: pathlib.Path) -> str:
    digest = hashlib.sha256()
    digest.update(b"debug-manifest-v1\0")
    digest.update(development_host_version.encode("utf-8"))
    digest.update(b"\0")

    def is_ignored(path: pathlib.Path) -> bool:
        relative_parts = path.relative_to(bundle).parts
        return "_CodeSignature" in relative_parts

    def update_file(label: str, path: pathlib.Path) -> None:
        stat = path.lstat()
        digest.update(label.encode("utf-8"))
        digest.update(b"\0file\0")
        digest.update(oct(stat.st_mode & 0o7777).encode("utf-8"))
        digest.update(b"\0")
        with path.open("rb") as file:
            for chunk in iter(lambda: file.read(1024 * 1024), b""):
                digest.update(chunk)
        digest.update(b"\0")

    def update_symlink(label: str, path: pathlib.Path) -> None:
        stat = path.lstat()
        digest.update(label.encode("utf-8"))
        digest.update(b"\0symlink\0")
        digest.update(oct(stat.st_mode & 0o7777).encode("utf-8"))
        digest.update(b"\0")
        digest.update(os.readlink(path).encode("utf-8"))
        digest.update(b"\0")

    update_file("plugin.json", manifest)

    for path in sorted(bundle.rglob("*"), key=lambda item: item.relative_to(bundle).as_posix()):
        if is_ignored(path):
            continue

        relative = path.relative_to(bundle).as_posix()
        if path.is_symlink():
            update_symlink(relative, path)
        elif path.is_file():
            update_file(relative, path)

    return digest.hexdigest()

resolved_output_dir = resolve_path_canonical(raw_output_dir)
if not resolved_output_dir:
    emit_error(f"Refusing to operate on unresolvable output directory: {raw_output_dir}")

resolved_install_dir = ""
if not skip_install:
    resolved_install_dir = resolve_path_canonical(raw_install_dir)
    if not resolved_install_dir:
        emit_error(f"Refusing to operate on unresolvable install directory: {raw_install_dir}")

packages_dir = f"{resolved_output_dir}/Packages"
state_dir = f"{resolved_output_dir}/.sync-state"
catalog_path = f"{resolved_output_dir}/catalog.dev.json"

records = []
for plugin_root in discover_candidates():
    manifest = plugin_root / "plugin.json"
    with manifest.open("r", encoding="utf-8") as file:
        data = json.load(file)

    plugin_id = data.get("id") or ""
    bundle_relative_path = data.get("bundleRelativePath") or ""
    if not plugin_id or not bundle_relative_path:
        emit_error(f"plugin.json must include id and bundleRelativePath: {manifest}")

    if filters and plugin_root.name not in filters and plugin_id not in filters:
        continue

    validate_plugin_identity(plugin_id, bundle_relative_path, manifest)

    bundle_name = pathlib.Path(bundle_relative_path).name
    bundle_path = products_dir / bundle_name
    if not bundle_path.is_dir():
        emit_error(
            f"Built plugin bundle not found for {plugin_id}: {bundle_path}\n"
            "Run 'make build' and ensure the plugin target is included in the MacTools scheme."
        )

    package_path_str = f"{packages_dir}/{plugin_id}.mactoolsplugin"
    assert_within_root(package_path_str, resolved_output_dir)
    assert_within_root(str(bundle_path), str(products_dir))
    assert_within_root(f"{package_path_str}/{bundle_relative_path}", resolved_output_dir)
    state_path_str = state_file_for_plugin(state_dir, plugin_id)
    assert_within_root(state_path_str, resolved_output_dir)
    if not skip_install:
        install_path_str = f"{resolved_install_dir}/{plugin_id}.mactoolsplugin"
        assert_within_root(install_path_str, resolved_install_dir)
        staging_path_str = f"{resolved_install_dir}/.{plugin_id}.syncing.{shell_pid}.mactoolsplugin"
        assert_within_root(staging_path_str, resolved_install_dir)

    fingerprint = input_fingerprint(manifest, bundle_path)
    package_path = pathlib.Path(package_path_str)
    state_path = pathlib.Path(state_path_str)
    previous_fingerprint = ""
    if state_path.is_file():
        try:
            previous_fingerprint = (
                state_path.read_bytes().decode("utf-8", errors="replace").strip()
            )
        except OSError:
            previous_fingerprint = ""
    package_complete = (
        (package_path / "plugin.json").is_file()
        and (package_path / bundle_relative_path).is_dir()
    )
    needs_package_sync = fingerprint != previous_fingerprint or not package_complete
    if skip_install:
        needs_install_sync = False
    elif needs_package_sync:
        needs_install_sync = True
    else:
        needs_install_sync = not trees_match(
            package_path, pathlib.Path(f"{resolved_install_dir}/{plugin_id}.mactoolsplugin")
        )

    records.append((
        "RECORD",
        str(plugin_root),
        str(manifest),
        plugin_id,
        bundle_relative_path,
        str(bundle_path),
        fingerprint,
        "1" if needs_package_sync else "0",
        "1" if needs_install_sync else "0",
        state_path_str,
    ))

if not records:
    if filters:
        emit_error(f"No plugin matched requested filters in {source_dir}: {' '.join(sorted(filters))}")
    emit_error(f"No plugins found in {source_dir}.")

assert_within_root(catalog_path, resolved_output_dir)

print("\t".join(validate_field(field) for field in ("ROOTS", resolved_output_dir, resolved_install_dir)))
for record in records:
    print("\t".join(validate_field(field) for field in record))
PY
}

quarantine_stale_installed_packages() {
    local quarantine_dir
    local installed_package
    local is_expected
    local package_path
    local package_name
    local quarantine_path

    quarantine_dir="$(dirname "$INSTALL_DIR")/Quarantined"
    for installed_package in "$INSTALL_DIR"/*.mactoolsplugin(N/); do
        package_name="${installed_package:t}"
        is_expected=0
        for package_path in "${packages[@]}"; do
            if [[ "${package_path:t}" == "$package_name" ]]; then
                is_expected=1
                break
            fi
        done
        [[ "$is_expected" == "0" ]] || continue

        mkdir -p "$quarantine_dir"
        quarantine_path="$quarantine_dir/$package_name"
        if [[ -e "$quarantine_path" ]]; then
            quarantine_path="$quarantine_dir/${package_name%.mactoolsplugin}.$$.mactoolsplugin"
        fi
        mv "$installed_package" "$quarantine_path"
        quarantined_count=$((quarantined_count + 1))
    done
}

packages=()
state_paths=()
synced_count=0
installed_count=0
skipped_count=0
quarantined_count=0
removed_count=0

echo "Discovering Debug plugin bundles..."
if plugin_records="$(discover_plugin_records)"; then
    :
else
    discovery_status=$?
    exit "$discovery_status"
fi

# Preflight ran inside discover_plugin_records before creating any directories.
while IFS=$'\t' read -r record_kind field1 field2 _rest; do
    if [[ "$record_kind" == "ROOTS" ]]; then
        OUTPUT_DIR="$field1"
        if [[ "$SKIP_INSTALL" != "1" ]]; then
            INSTALL_DIR="$field2"
        fi
        break
    fi
done <<< "$plugin_records"

PACKAGES_DIR="$OUTPUT_DIR/Packages"
CATALOG_PATH="$OUTPUT_DIR/catalog.dev.json"
STATE_DIR="$OUTPUT_DIR/.sync-state"

mkdir -p "$OUTPUT_DIR" "$PACKAGES_DIR" "$STATE_DIR"
if [[ "$SKIP_INSTALL" != "1" ]]; then
    mkdir -p "$INSTALL_DIR"
fi

echo "Synchronizing Debug plugin packages..."
while IFS=$'\t' read -r record_kind plugin_root manifest plugin_id bundle_relative_path bundle_path fingerprint needs_package_sync needs_install_sync state_path; do
    [[ "$record_kind" == "RECORD" && -n "$plugin_root" ]] || continue

    package_path="$PACKAGES_DIR/$plugin_id.mactoolsplugin"
    if [[ "$needs_package_sync" == "1" ]]; then
        assert_path_within_root "$package_path" "$OUTPUT_DIR"
        assert_path_within_root "$bundle_path" "$PRODUCTS_DIR"
        bundle_destination="$package_path/$bundle_relative_path"
        assert_path_within_root "$bundle_destination" "$OUTPUT_DIR"
        assert_path_within_root "$state_path" "$OUTPUT_DIR"
        rm -rf "$package_path"
        mkdir -p "$package_path/$(dirname "$bundle_relative_path")"
        "$PYTHON3" "$MANIFEST_COPY_SCRIPT" copy \
            --source "$manifest" \
            --destination "$package_path/plugin.json" \
            --configuration Debug \
            --allow-sparse-legacy \
            --app-version-config "$APP_VERSION_CONFIG"
        ditto "$bundle_path" "$package_path/$bundle_relative_path"
        printf '%s\n' "$fingerprint" > "$state_path"
        synced_count=$((synced_count + 1))
    else
        skipped_count=$((skipped_count + 1))
    fi

    if [[ "$SKIP_INSTALL" != "1" && "$needs_install_sync" == "1" ]]; then
        copy_package_to_installed_store "$package_path" "$plugin_id"
        installed_count=$((installed_count + 1))
    fi

    packages+=("$package_path")
    state_paths+=("$state_path")
done <<< "$plugin_records"

plugin_filter_count=0
for _plugin_filter in "${PLUGIN_FILTERS[@]-}"; do
    plugin_filter_count=$((plugin_filter_count + 1))
done

if [[ ${#packages[@]} -eq 0 ]]; then
    if [[ "$plugin_filter_count" -gt 0 ]]; then
        echo "No plugin matched requested filters in $SOURCE_DIR: ${PLUGIN_FILTERS[*]-}" >&2
    else
        echo "No plugins found in $SOURCE_DIR." >&2
    fi
    exit 1
fi

if [[ "$plugin_filter_count" -eq 0 && "$SOURCE_IS_SINGLE_PLUGIN" -eq 0 ]]; then
    for existing_package in "$PACKAGES_DIR"/*.mactoolsplugin(N/); do
        is_expected=0
        for package_path in "${packages[@]}"; do
            if [[ "$existing_package" == "$package_path" ]]; then
                is_expected=1
                break
            fi
        done
        [[ "$is_expected" == 0 ]] || continue
        rm -rf -- "$existing_package"
        removed_count=$((removed_count + 1))
    done
    for existing_state in "$STATE_DIR"/*.sha256(N); do
        is_expected=0
        for state_path in "${state_paths[@]}"; do
            if [[ "$existing_state" == "$state_path" ]]; then
                is_expected=1
                break
            fi
        done
        [[ "$is_expected" == 0 ]] || continue
        rm -f -- "$existing_state"
    done
fi

catalog_args=()
for package in "${packages[@]}"; do
    catalog_args+=(--package "$package")
done

if [[ "$synced_count" -gt 0 || "$removed_count" -gt 0 || ! -f "$CATALOG_PATH" ]]; then
    assert_path_within_root "$CATALOG_PATH" "$OUTPUT_DIR"
    echo "Generating local plugin catalog..."
    "$REPO_ROOT/scripts/plugins/generate-plugin-catalog.sh" \
        --mode debug \
        --output "$CATALOG_PATH" \
        --plugins-root "$SOURCE_DIR" \
        --allow-sparse-legacy \
        "${catalog_args[@]}"
fi

if [[ "$SKIP_INSTALL" != "1"
    && "$plugin_filter_count" -eq 0
    && "$SOURCE_IS_SINGLE_PLUGIN" -eq 0 ]]; then
    quarantine_stale_installed_packages
fi

echo "Synced $synced_count changed debug plugin package(s); skipped $skipped_count unchanged."
if [[ "$removed_count" -gt 0 ]]; then
    echo "Removed $removed_count stale debug output package(s)."
fi
echo "Catalog: $CATALOG_PATH"
if [[ "$SKIP_INSTALL" != "1" ]]; then
    echo "Installed $installed_count debug plugin package(s)."
    echo "Quarantined $quarantined_count stale debug plugin package(s)."
    echo "Installed store: $INSTALL_DIR"
fi
