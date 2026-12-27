# Authenticator

Authenticator generates two-factor codes from setup keys stored on this Mac. It supports TOTP, counter-based HOTP, and five-character Steam codes. Code generation and account management work offline without any cloud account. There is no cloud sync or web client.

## View and copy codes

Open **Feature Panel → Panel Codes**. The card opens on **Favorites**; choose **All** or another group from the group menu to see other accounts. Select **Manage** on the card or go to **Settings → Plugin Settings → Authenticator** to open the workspace. Both views and their dialogs follow the MacTools language setting.

- Click a code row to copy the **current** code, not the next one. Codes are initially masked in both the panel and the workspace. The eye button changes their shared visibility for the current app run without changing whether an unlocked row can be copied. Locking the vault always hides the codes.
- TOTP and Steam show the next code and a countdown ring. The ring and the current code turn red for the last five seconds. HOTP has no countdown or next-code preview; copying it does not advance the counter. Use **Use Next Counter…** in the account menu only when the service expects the next code.
- The copy confirmation lasts one second. Authenticator clears its clipboard write after 30 seconds or on normal plugin deactivation or MacTools quit, whichever comes first, provided the clipboard has not changed. Other apps may still read the clipboard during that time.

## Organize accounts

- Use **Add** to enter a setup key or an `otpauth://` link. The account's **⋯** menu lets you edit its name, tags or notes, pin it, or delete it. **All** searches the whole library; selecting a group limits the search to that group.
- **Favorites** and **Other** are built in. Their translated names and the **All** label are reserved; older custom groups with conflicting names remain available with a custom-group label. Use **+** next to **Groups** to create a custom group. Drag a row onto a group or choose **⋯ → Move to Group**. New accounts and file imports go into the selected group, or **Other** from **All**. Deleting a custom group moves its accounts to **Other**.
- To reorder, drag a row above or below another one, or choose **Move Up** or **Move Down**. The order saves without a success message and is shared with the panel. Sorting changes only the rows in the current group or search results; pinned and unpinned rows sort separately.
- Choose **Select**, mark rows or use **Select All Results**. Only selected rows that still match the current group and search are included. Use **Move to Group…** to choose an existing group or create a new one, or **Delete** to review permanent deletion. Deleting codes from Authenticator does not disable two-factor authentication at the service. **Cancel** or Esc exits selection without changes.

## Import and back up

Choose **Manage → Import from File…**, then select the source. Ente Auth text, HTML and encrypted JSON exports share one entry, and the confirmation identifies the selected file’s actual format. Each choice opens a file picker restricted to the corresponding file types; the decoder checks the selected format before importing. Canceling either dialog leaves the vault unchanged.

| Source | Where to import |
| --- | --- |
| 2FAS v3 or v4 backup (`.2fas`, `.json` or `.bin`, including `.2fas..bin`) | **2FAS Backup**. Encrypted files require the original backup password; unencrypted files do not request a password. |
| Text containing one `otpauth://` link per line, including Ente Auth plain-text exports | **Ente Auth / otpauth**. No backup password is needed. |
| Ente Auth HTML export (`.html` or `.htm`) | **Ente Auth / otpauth**. Reads the embedded account QR codes locally, without opening a page or loading remote images. |
| Ente Auth v1 encrypted JSON (`.json`) | **Ente Auth / otpauth**. Enter the original export password. |
| Image containing standard `otpauth://` QR codes | **QR Code Image**, or the existing **Manage → Import QR Image…** shortcut. No camera access is needed. Google Authenticator bulk transfer QR codes are not supported. |
| Authenticator encrypted backup (`.mtauth`) | **MacTools Encrypted Backup**, with the original backup password. |

The HTML importer requires a readable embedded QR code for each entry; it does not guess missing OTP parameters from the visible summary. HTML imports are limited to 32 MiB and 2,000 accounts. Ente encrypted backups are decrypted locally with the original Argon2id parameters and authenticated libsodium secretstream; abnormal resource requests are rejected before deriving a key. No Ente account or service connection is required.

Use **Export Backup** to save a password-protected `.mtauth` file containing accounts, custom groups, order, and custom icons. Choose a password of at least 12 characters and keep it somewhere safe. Imports validate the entire file before saving. Duplicate accounts keep their existing local group, and reimporting does not roll an HOTP counter back. The vault is not included in MacTools settings backups.

Keep your original authenticator and recovery codes until you have checked the imported accounts and tested sign-in. Setup links, QR images, and unencrypted backups contain setup keys; do not put them in issue reports.

## Lock, storage, and icons

- The local vault uses AES-GCM with an unsynchronized key in the macOS file-based Keychain, even when the optional UI lock is off. It uses the host’s Keychain access control and existing key identity; it does not claim Data Protection or hardware-bound key storage. The optional UI lock controls access to decrypted codes separately. Enable the lock in **Manage → Lock Settings… → Lock Authenticator**. It defaults to off unless an earlier installation explicitly saved a lock setting. When enabled, unlock with Touch ID or your Mac login password. Choose to lock on close or after 1, 5, or 15 minutes of inactivity; an unlock never lasts more than 15 minutes. Screen lock, sleep, switching users, or quitting also ends the session. Turning off an enabled lock requires fresh Mac verification.
- Use **⋯ → Change Icon…** to search the available icon catalog or pick a local PNG, JPEG, or WebP. Choose **Restore Automatic** to remove the override. Local images are resized on-device and stay in the encrypted vault.
- Automatic matching prefers **theSVG Color**, then **Simple Icons**, then the account's initial. A manually chosen icon takes priority. If the color catalog loads later, matching accounts switch to their color icons automatically.
- Opening the panel or workspace can download two fixed public catalogs from `cdn.jsdelivr.net`. Authenticator verifies and caches each catalog separately for offline use. All matching happens on this Mac. Requests never include service or account names, setup keys, codes, or images. Code generation works even if both downloads fail.
- Release and Nightly packages contain no brand artwork. Debug builds can use an [optional local icon pack](#optional-debug-icons) instead of downloading theSVG Color.

## Build and verification

The first build downloads and verifies the [pinned libsodium source](../../Plugins/Authenticator/Vendor/Libsodium/README.md) for encrypted Ente imports. Later builds reuse the local cache. The installed plugin needs no additional library.

Run these commands in a configured MacTools checkout.

```sh
make build-plugin PLUGIN=Authenticator
make test TEST_FILTER=AuthenticatorTests
```

See the [local plugin development guide](local-native-plugins.md) for setup and signing requirements. For manual verification, use synthetic accounts in an isolated Debug host: add or import accounts, move and reorder them, check that the panel reflects the order, and export and restore an encrypted backup. Never use real setup keys for tests.

## Optional Debug icons

For private MacTools Dev builds, place `color-brand-icons.plist` and `color-brand-notices.txt` in `.build/Authenticator/PrivateDevAssets/`. Git ignores this directory and `make clean` preserves it. You can reuse an existing pair. Only generating a new pair requires Node.js and npm.

The generator checks the complete [theSVG Color 1.2.40 feed](https://www.npmjs.com/package/@iconify-json/thesvg-color/v/1.2.40) against [theSVG's per-asset rights registry](https://github.com/glincker/thesvg/blob/254a12699a4389a66312affc9c067f16cf9b9b90/src/data/icons.json). Read the [upstream legal notice](https://github.com/glincker/thesvg/blob/254a12699a4389a66312affc9c067f16cf9b9b90/LEGAL.md). The package's MIT label does not license every mark.

To generate the pair, run these commands from the repository root on macOS.

```sh
work="$(mktemp -d)"
assets=".build/Authenticator/PrivateDevAssets"
mkdir -p "$assets"
base="https://raw.githubusercontent.com/glincker/thesvg/254a12699a4389a66312affc9c067f16cf9b9b90"
curl --fail --silent --show-error --proto '=https' \
  https://registry.npmjs.org/@iconify-json/thesvg-color/-/thesvg-color-1.2.40.tgz -o "$work/color.tgz"
tar -xOf "$work/color.tgz" package/icons.json > "$work/icons.json"
curl --fail --silent --show-error --proto '=https' "$base/src/data/icons.json" -o "$work/rights.json"
curl --fail --silent --show-error --proto '=https' "$base/LICENSE" -o "$work/LICENSE"
npm install --prefix "$work/renderer" --ignore-scripts --no-audit --no-fund --save-exact @resvg/resvg-js@2.6.2
swiftc -swift-version 6 -O -parse-as-library \
  Plugins/Authenticator/Sources/AuthColorSVG.swift scripts/plugins/build-authenticator-icons.swift -o "$work/pack"
"$work/pack" "$work/icons.json" "$work/rights.json" "$work/LICENSE" \
  "$assets/color-brand-icons.plist" \
  "$assets/color-brand-notices.txt" \
  scripts/plugins/render-authenticator-icons.cjs \
  "$work/renderer/node_modules/@resvg/resvg-js"
```

The generator verifies all three SHA-256 hashes, resolves aliases and brand variants locally, and attempts every drawing, including those marked hidden by Iconify. It accepts static SVGs with internal references and uses the pinned resvg renderer to create 64 × 64 PNGs. The plugin uses Simple Icons or initials for missing artwork.

Run `make build-plugin PLUGIN=Authenticator` to rebuild the Debug package. In a configured checkout, `make sync-debug-plugins PLUGIN=Authenticator` builds and installs it. Restart MacTools Dev to load the updated bundle. The Debug target copies the pair only when both files exist. If either is missing, or for Release and Nightly builds, it removes any previously staged copies.

Keep the generated files and any Debug bundles containing them private. The notices retain the upstream license, asset metadata, visibility flags, and brand guidelines. Public distribution requires an independent review of each asset's rights and brand guidelines, plus distribution notices. Do not add the private catalog to `Resources/`.
