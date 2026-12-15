# Menu Bar Mirror

Open **Menu Bar Mirror** from the feature panel or search for it in the Command Palette. Assign its toggle action a global shortcut in plugin settings. Accessibility identifies the items and lets you use their commands. Screen Recording lets the panel display their current appearance. If macOS asks for a restart after granting access, relaunch MacTools.

After the first capture, Mirror keeps the most recent icon grid for each connected display in memory until MacTools quits. It never writes these previews to disk. Disconnecting or reconfiguring a display, changing icon blending, disabling Mirror or losing permission can clear a preview.

Mirror starts a fresh scan each time it opens. Dimmed icons may show old readings. A quick click waits for Mirror to confirm the item and its position. While the panel is open, Mirror waits one second between scans and pauses during interactions such as dragging or editing. It stops scanning when closed.

The panel follows the display under the pointer. Click or right-click an icon to browse its available commands beside it. **More → Prefer Local Menus** is on by default. If a third-party item has no ready menu, Mirror looks for supported commands in the app’s main menu without pressing the status item. Selecting a command such as Settings may open a window.

Turn off **Prefer Local Menus** to open third-party popups directly when there is no ready menu. On macOS 27, Mirror places supported movable popovers near the icon. For supported fixed popups you can press buttons, toggle switches and scroll vertical lists in a live copy beside Mirror. The original window stays open. Keyboard and VoiceOver users can use the native command list. MacTools and system controls retain their native behavior.

### Hide the original popup

On macOS 27, turn on **More → Hide Original Popup** to cover a supported popup while using the live copy. With **Prefer Local Menus** off, click an icon once. With it on, choose **Mirror Popup Controls** from the local menu when available. This command needs a previous popup position. If hiding is off, it offers a list of named controls instead.

The original popup stays active under a live view of the area behind it. A still image covers the area while capture starts. The copy stays open until you dismiss it or the source or capture becomes unavailable. Press Escape or click outside to dismiss. Clicking the covered area dismisses the copy without activating anything underneath.

On the first opening after an app launches, its popup may appear briefly. If Mirror cannot verify the windows, start capture or fit the copy and cover separately, the original may remain visible. Images stay in memory.

Turn off **Hide Original Popup** to see both windows. Use the original for typing, dragging or unsupported controls. **Open Original Menu** and Option-click still allow direct interaction with the original.

Use the arrow keys to move the focus highlight and Return to activate an item. Increase Contrast and Differentiate Without Color preserve the system focus ring.

Only visible items exposed by macOS can be mirrored. Reveal an auto-hidden menu bar if the panel is empty.

Turn on **More → Blend Icon Backgrounds** to show icons, readings and supported Live Activities directly on the glass. Colored badges keep their color. For some active indicators, the symbol takes on the color of its background. If Mirror cannot separate the artwork safely, it keeps the original image. Turn blending off to see all items as they appear in the menu bar.

Hold **Command** and drag an icon to reorder it directly in Mirror. Other icons slide aside to show where the item will land. With Reduce Motion enabled, they move immediately. Press Escape or drop outside the icon area to cancel. This switches Mirror to manual order after a move and leaves the macOS menu bar unchanged.

Choose **More → Edit Layout** to change the layout or sort order. Drag to reorder, click to hide or restore, then choose **Done**. A wide indicator such as System Status stays together as one item. Manual changes affect only this panel. Apps with multiple unnamed items may change their relative order after a relaunch.

Drag an edge or corner to resize the panel. Icons adjust in size and wrap into rows. Scroll to reach additional rows in a small panel. Mirror remembers the size for each display. Choose **More → Fit to Content** to restore automatic sizing on the current display.

Drag empty space to move the panel. Click the pin beside **More (…)** to keep it visible. Click the filled pin to unpin it. Escape or the shortcut closes it. A pinned panel keeps its position when reopened. Per-display positions and item layout stay on this Mac.
