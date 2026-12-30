# Auto-hide Menu Bar automation access

Open **Settings → Auto-hide Menu Bar → Automation** and choose **Request Authorization**.
Allow MacTools to control System Events when macOS asks. You can then change
menu bar visibility from the feature panel. Requesting access alone leaves
the current menu bar mode unchanged.

If you denied the request, choose **Open Settings**, expand MacTools under
**Privacy & Security → Automation**, and enable **System Events**. Return to
MacTools to check the result. If System Events is missing, request access
from the plugin settings first.

## Local verification

Captured on macOS 27.3.1 using isolated Debug builds of the app and the
Auto-hide Menu Bar plugin. The baseline is `e6c139c`. Each image shows
the native settings pane in Simplified Chinese.

| Appearance | Before | After | Granted |
| --- | --- | --- | --- |
| Light | ![Open Settings](before-light.png) | ![Request Authorization](after-light.png) | ![Granted in a narrower window](granted-light-compact.png) |
| Dark | ![Open Settings](before-dark.png) | ![Request Authorization](after-dark.png) | ![Granted](granted-dark.png) |

[Watch the permission card update](authorization.gif). The capture harness
invokes the host action used by the button and records the app pane only.
The macOS consent dialog is outside the captured view.
