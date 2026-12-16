# Menu Bar Mirror

Open **Menu Bar Mirror** from the feature panel or search for it in the Command Palette. Assign its toggle action a global shortcut in plugin settings. Accessibility identifies the items and lets you use their commands. Screen Recording lets the panel display their current appearance. If a permission is missing, choose **Set Up…** in the feature panel to open Mirror’s permission cards. If macOS asks for a restart after granting access, relaunch MacTools.

After the first capture, Mirror keeps the most recent icon grid for each connected display in memory until MacTools quits. It never writes these previews to disk. Disconnecting or reconfiguring a display, changing icon blending, disabling Mirror or losing permission can clear a preview.

Mirror starts a fresh scan each time it opens. Dimmed icons may show old readings. A quick click waits for Mirror to confirm the item and its position. If an app has several indistinguishable items, reveal the menu bar and click again when the icons refresh. A temporary capture failure keeps the last verified icons dimmed while Mirror retries. While the panel is open, Mirror waits one second between scans and pauses during interactions such as dragging or editing. It stops scanning when closed.

The panel follows the display under the pointer. On macOS 27, MacTools popovers and supported left-click menus open beside Mirror. Right-click or Control-click another app’s icon to open its original menu at the menu bar. Third-party popovers and system controls keep their native positions. The pointer may move to the menu bar when the click is delivered.

Turn on **More → Prefer Local Menus** to browse supported app commands when a third-party item has no ready menu. Choose **Open Original Menu** to send the click to the menu bar item. If a checkmark changes or a command becomes unavailable while you’re choosing it, reopen the menu to see the current options. Option-click also sends the click directly with the modifier held.

Type in the search field to filter visible items by name or app. Tab and Shift-Tab move through the matches and back to search. Use the arrow keys to navigate and Return to open the focused item or the first match from search. Escape clears the search before closing the panel. Increase Contrast and Differentiate Without Color preserve the system focus ring.

When the menu bar hides in full screen, you can still search and navigate the last dimmed icons captured on that display. If the panel has no preview, move the pointer to the top of the screen once. Mirror refreshes automatically when the bar is visible.

Activating a cached item can briefly move the pointer to the top edge to reveal the menu bar. Mirror restores the pointer unless you move it. If the original item cannot be verified, Mirror skips the click. Reveal the menu bar manually and try again.

Turn on **More → Blend Icon Backgrounds** to show icons, readings and supported Live Activities directly on the glass. Colored badges keep their color. For some active indicators, the symbol takes on the color of its background. If a capture briefly fails to separate an icon from its background, Mirror can keep the last matching icon for one refresh. If blending still fails, it shows the original image. Turn blending off to see all items as they appear in the menu bar.

Hold **Command** and drag an icon to reorder it directly in Mirror. Other icons slide aside to show where the item will land. With Reduce Motion enabled, they move immediately. Press Escape or drop outside the icon area to cancel. This switches Mirror to manual order after a move and leaves the macOS menu bar unchanged.

Choose **More → Edit Layout** to change the layout or sort order. Drag to reorder, click to hide or restore, then choose **Done**. A wide indicator such as System Status stays together as one item. Manual changes affect only this panel. Apps with multiple unnamed items may change their relative order after a relaunch.

Drag an edge or corner to resize the panel. Icons and search results start at the top left and wrap into rows. The panel keeps room for the search controls and two rows of icons. Scroll to reach additional rows. Mirror remembers the size for each display. Choose **More → Fit to Content** to restore automatic sizing on the current display.

Drag the handle above search or empty space to move the panel. Click the pin beside **More (…)** to keep it visible. Click the filled pin to unpin it. Escape or the shortcut closes it. A pinned panel keeps its position when reopened. Per-display positions and item layout stay on this Mac.
