# Web Mask

`Plugins/WebWallpaper/` shows user-chosen web content on the desktop layer, behind regular windows. It is a positioned memo board rather than a web browser: pages are fixed regions of the desktop that stay put while you work in other apps.

A page loads either a local HTML file or a remote URL. Up to 15 pages can be configured. Every enabled page gets its own position, size, opacity, color-inversion setting, and refresh interval, so one mask can behave like a clock while another behaves like a static note.

## Presentation model

Two host surfaces cover the cases:

- **Non-interactive pages** share one passive container sized to the display. It ignores mouse events, so clicks fall through to whatever is underneath, and several pages on the same display render inside it.
- **Interactive pages** get one borderless window sized exactly to the page, which makes the region draggable without first activating anything.
- **Transparent by default.** The WKWebView canvas is transparent, so gaps in the page show the desktop. Keep `html`/`body` (and any full-size container) transparent when a floating widget look is wanted; setting an opaque background color there will paint that color instead.

Position is stored as the bottom-left origin in screen coordinates (`offsetX`, `offsetY`) plus width and height. Choosing a preset writes those values once; afterwards dragging, nudging, and resizing never snap back to the anchor. Geometry is clamped inside the target display. A stable `screenID` remembers which display a page belongs to across hot-plug and relaunch.

Dragging uses two complementary paths. Interactive pages install a transparent overlay above the web content that turns the page window's own mouse events into a drag, so a press is honoured exactly when the system delivered it to that window — no guesswork about overlapping windows, and no need for the page to become key. A global mouse monitor remains as a fallback for presses the page window did not receive; that path checks whether another application's opaque window covers the point before taking over, so clicks aimed at an app above the mask are never stolen. Three-finger dragging continues to use the host's `TrackpadInputService`.

Because macOS can translate a three-finger drag into mouse events, both paths may observe the same physical gesture. Drag ownership is exclusive: whichever claims the session first drives the page, and the other yields until the gesture ends.

Known limitation: with the system's three-finger drag enabled, starting the gesture very close to a display edge can also start the desktop's rectangular selection. The marquee and the mask then move independently, which reads as the mask lagging behind. Starting the drag inside the page, away from the edge, behaves normally.

## Settings

Global settings cover enablement, the automatic recovery delay after a hide-all, and behavior toggles. Per-page appearance covers opacity, color inversion, drag permission, position preset, horizontal and vertical position, size mode, automatic refresh, reload, width, and height.

Defaults are enabled, a `60 s` recovery delay, hide-all countdown shown, suspend-on-battery on, power saving off, automatic sizing, manual offsets at `0`, opacity `1`, no inversion, drag permission off, and no automatic refresh.

Behavior specifics:

- **Automatic refresh** reloads one page on its chosen interval. Power saving pauses every page's automatic refresh and leaves the current content in place; disabling power saving resumes it.
- **Suspend on battery** hides all pages while the Mac runs on battery, checks power state periodically, and restores them when the Mac is plugged in again or the option is turned off.
- **Automatic recovery** restores a hide-all after the selected delay. While a finite countdown is pending, the panel widget shows the remaining time under its name and updates it once per second. The immediate option restores within about a third of a second; the never option keeps the pages hidden until the panel's show control is used.
- **Media never plays.** A document-start script pauses playback, strips autoplay, and neutralizes `play()`; `mediaTypesRequiringUserActionForPlayback` is set to `.all`. Muting rows were removed because muting still decodes and still costs energy.
- **Sleep pauses refresh.** System sleep and display sleep stop every automatic-refresh timer; wake re-applies them through the normal presentation pass. Hide-all, battery suspend, and power saving already stop them as well.

## Network and content boundaries

- **Remote addresses.** Remote pages require `https://`. Plain `http://` is accepted only for `localhost`/loopback and literal private addresses (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `fc00::/7`) that the host's ATS exceptions already cover. A host name is never trusted merely because it resolves to a private address. With the host's `NSExceptionDomains` entries (present since MacTools 2.2.0), WKWebView loads private-literal and loopback HTTP while public plain HTTP is rejected by ATS with `NSURLErrorAppTransportSecurityRequiresSecureConnection`; verified on macOS 27.0.1.
- **Local files.** The file picker only offers `.html` and `.htm` documents, and a config pointing at any other extension is not loaded. The selected path is standardized and symlinks are resolved before `WKWebView.loadFileURL(_:allowingReadAccessTo:)` is scoped to the file's parent directory, never to `/` or the home directory. Local-page navigation, including links, redirects, and iframes, is confined to that canonical directory; symlinks cannot escape it.
- **Disposable browsing state.** Every page uses `WKWebsiteDataStore.nonPersistent()`, so cookies, caches, and local storage do not survive the view.
- **Permission and popup denial.** The UI delegate denies media-capture and geolocation requests, refuses file upload panels, and blocks new windows. Links and redirects follow the same rules as the initial address: `https`, `about`, loopback/private `http`, and `file` only within the local page's granted directory; every other scheme (custom app schemes, `javascript:`, `data:`) is cancelled. Download navigations and non-renderable or `attachment` responses are cancelled as well.
- **No ambient cost.** The plugin itself makes no network requests, sends no telemetry, and requests no system permissions. The global pointer monitor, battery polling timer, and trackpad subscription are installed only while the mask is active, enabled, visible, and has demand (drag monitoring also needs an enabled interactive page); they are torn down when idle. A page only fetches its configured address and whatever subresources that page asks for. Debug logging uses `OSLog` and is opt-in via `MACTOOLS_WEB_MASK_DEBUG=1`.

Configuration lives locally; `preferencesBackup` is declared `localOnly` because page paths and per-display positions are machine-specific. The package implements `TrackpadInputServiceConsuming`, `DisplayTopologyRefreshing`, and targets the host's ATS exceptions, so it requires MacTools `2.2.0` or later.

## Build and Verification

Run `make generate`, then:

```sh
make build-plugin PLUGIN=WebWallpaper
xcodebuild -project MacTools.xcodeproj -scheme MacTools -configuration Debug \
  -derivedDataPath build/DerivedData test -quiet \
  -only-testing:MacToolsTests/WebMaskGeometryTests \
  -only-testing:MacToolsTests/WebMaskDragCoordinatorTests \
  -only-testing:MacToolsTests/WebMaskBehaviorTests
```

Manual checks: add a local HTML page and confirm it appears on the desktop layer, that clicking it reaches the app beneath when drag permission is off, that dragging follows the pointer and stops at display edges, that the position sliders match after a drag, that resizing keeps the page inside the display, that automatic refresh reloads on the chosen interval and stops in power saving, and that hide-all returns after the selected delay.
