# Huddle

A macOS menu bar app that groups windows from different apps into one tabbed window, a bit
like Stage Manager but without turning Stage Manager on. Mission Control then shows **one
window per group** instead of one per app, which keeps it uncluttered without adding Spaces.

## How it works

Each group has one shared frame with a tab bar on top. The active tab's window fills that
frame, and the group's other apps are hidden (like ⌘H). Hidden apps don't appear in Mission
Control. ⌘Tab or a Dock click on any app in a group switches the group to that tab.

## Using it

- **Make a group:** menu bar icon → *New Group…*. Tick the apps (the app you were using is pre-ticked), type a name, *Create Group*. *Add Other App…* lets you include apps that aren't open yet.
- **Add apps:** drag any window onto a group's tab bar (it lights up: "Add Slack to this group"), click **+** on the bar, or, with an app that isn't grouped in front, menu bar icon → *Add <App> to*.
- **Switch tabs:** click a tab, or press **⌘J** (previous) / **⌘K** (next) while a grouped app is in front.
- **Switch groups:** with two or more groups, every bar shows a group switcher: an icon per group, the bar's own highlighted. On the top bar it sits after the group's name, before the tabs; in a sidebar it's at the bottom above the width buttons (a row when the sidebar is wide or expanded, stacked in the icons-only strip). Click an icon, or press **⌘⇧J** (previous group) / **⌘⇧K** (next group) from any app; from an app outside every group, the first press goes back to the group you used last. Each group's icon is the first letter of its name until you pick a symbol: right-click an icon (or a tab → *Group Icon*), or choose one next to the name in Edit Group.
- **Reorder tabs:** drag a tab left or right.
- **Tab buttons:** rest the pointer on a tab for a moment (0.75 s) to show **⏻** (quit the app), **×** (close its window) and **↗** (pop it out of the group). The delay keeps you from hitting them by accident. Each button has a tooltip, and the same actions are in the tab's right-click menu. Closing or quitting the tab you're on shows the nearest tab first.
- **Split view:** show two tabs side by side, e.g. Calendar next to Canary Mail. Right-click a tab → *Split View with <the tab you're on>* (or, on the tab you're on, *Split View with ▸* and pick an app), or **⌥-click** a tab. The pair acts as one tab: clicking either tab shows both, and clicking the other side's window or tab only moves the focus. ⌘J/⌘K step through the two sides like any other tabs. Right-click either tab → *Swap Sides* or *Unsplit*. A group has at most one pair. ⌥-clicking another tab while a pair shows replaces the side you're not focused on.
- **Resize or move a pair:** drag the edge between the two windows to move the divider, or drag either window's outer edges or title bar. The bar hides while you drag. When you let go, the other window snaps to fit and the bar comes back. Keyboard tiling and apps resizing themselves are handled the same way.
- **Tabs on the side (vertical tabs):** with a grouped app in front, menu bar icon → *Tab Bar* → under *Tab Position*, *Top*, *Left* or *Right* (applies to that app's group). Left or Right shows the group's tabs in a glass sidebar beside the window: the group's name, a row per app (icon, name, and the window's title on a second line, e.g. the Slack channel or what Spotify is playing), and *Add App*. Every group keeps the same space on screen: a full-width window gets narrower by the sidebar's width and takes back the top bar's height. Each group has its own setting and sidebar width.
- **Sidebar width:** the sidebar has two widths: a 52 pt strip of icons, or 160 pt with names and window titles. Click one of the two buttons at its bottom (stacked in the icon strip, side by side otherwise), or drag the window's edge next to the sidebar: its rows follow your pointer and it snaps to the nearer width when you let go. Rest the pointer on the icon strip for 0.75 s and it slides out over the window to 220 pt: names and window titles, plus a column with every row's ⏻ × ↗ buttons, shown right away (no hover delay) and never covering the text, then tucks back in when the pointer leaves. Moving the whole window toward the sidebar's screen edge squeezes it to icons when titles no longer fit. The width is saved per group.
- **Sidebar rows:** drag a row up or down to reorder, or more than 40 pt sideways onto the window to remove it. Drop another app's window onto the sidebar to add it. ⌘J moves to the row above, ⌘K to the row below.
- **Remove an app:** drag its tab off the bar (up or down) and let go, hover it and click **↗**, or right-click → *Remove*.
- **Edit a group:** right-click a tab → *Edit Group…* (apps and name in one window), or click the group name on the bar to rename it. In a sidebar the name turns into a text field right there: Return saves, Esc cancels, clicking elsewhere saves; on the top bar it opens a small dialog.
- **Ungroup:** right-click a tab → *Ungroup All*.
- **Jump to a group:** menu bar icon → a group → *Go to <group>*, or one of its tabs.
- **Tab bar settings:** menu bar icon → *Tab Bar*. First *Tab Location*: where the current group's tabs sit (*Top*, *Left* or *Right*). Then *Animate Tab Switching*, which turns the sliding highlight on or off. Last, *Vertical Tab Properties*: *Auto-Hide* makes the bar float over the window and only appear when the pointer touches the window's edge (the top edge for a top bar, the sidebar's side for a sidebar; the window then takes the sidebar's space), and *Fade In* or *Slide In* sets how it appears. *Tab Background* switches every bar and sidebar between *Liquid Glass* and a solid *Color…*, which opens the macOS Colors window: pick from the wheel or palettes, or type a hex code under Color Sliders → RGB. The opacity slider makes the color see-through, and the tab text turns light or dark to suit it.
- **Open at Login:** toggle it in the menu bar menu.

## Behavior notes

- The tab bar uses the native Liquid Glass style on macOS 26 (a blur on older versions), lives on the same Space as its group's window, and is hidden from Mission Control.
- It extends slightly behind the window to fill in the window's rounded top corners.
- Red unread badges are copied from each app's Dock icon.
- When tabs get narrow they shrink to icons; hover one to see its name.
- Hidden apps' windows are kept at the group's size in the background, so switching tabs is just show/hide.
- If you close a tab's window (⌘W, its red button, or **×** on the tab), the group switches to the nearest app right away (like closing a browser tab) and the closed tab dims: click it to reopen the window. **×** is the smoothest: it shows the next tab first and closes the window behind it. With ⌘W or the red button the window is already gone, so you may see what's behind it for a moment.
- Clicking the tab of an app that isn't open opens it in the background. The tab shows a spinner,
  and the group switches to it once its window is ready.
- Apps stay in their group after they quit. When one opens again in the background (e.g. at login), Huddle tucks it into its group instead of leaving it loose.
- The bar hides while you drag or resize the window, then fades back in when you let go.
- **Split view and app sizes:** Huddle learns how narrow each app lets its window get, and never squeezes a side below that (or below 200 pt). Two apps that don't fit side by side in the group's width can't be split: the menu item is greyed out with the reason.
- **When a side of a split closes or quits,** the other side fills the group's frame on its own. The pair comes back when you reopen the closed side's window (click its dimmed tab). Removing a side from the group, minimizing it, or dragging its tab away from its partner ends the split. ⌘H on either side hides both.
- Windows can't be pushed up into the tab bar's space, or into a docked sidebar's space (except by dragging, which resizes the sidebar). Huddle keeps them clear of it. Keyboard tiling and apps resizing themselves get nudged clear too.
- **Split view in a sidebar group:** the pair gets the sidebar's space as well (pairs rarely fit next to a sidebar), and the sidebar appears over the left window when the pointer touches its edge, as with Auto-Hide. The sidebar's width can't be changed while it floats.
- Window titles are read only for sidebar groups: live for the window on screen, every 2 s for hidden apps.
- To save battery, Huddle mostly reacts to macOS notifications (apps activating, hiding or quitting, Space changes, the window moving or closing) and only checks in 5×/s as a safety net. The per-frame tracking only runs while a mouse button is held, and Auto-Hide adds a 20×/s pointer check only while it's on. Badges are read from the grouped apps' Dock icons only.
- ⌘J/⌘K are only captured while a grouped app is frontmost. In Slack and Discord this overrides their own ⌘K.
- ⌘⇧J/⌘⇧K are captured in every app while there are two or more groups (e.g. Chrome's ⌘⇧J Downloads won't reach Chrome).
- Quitting Huddle unhides every grouped app so nothing stays hidden.

## Limits

- Tabs are per app: all of an app's windows hide or show together.
- A split shows as two windows in Mission Control.
- If you switch to a tab whose window is on another Space, Huddle first moves that app's windows
  to the group's Space, so you stay where you are. All of the app's windows move, since tabs are
  per app. After a ⌘Tab, macOS has already taken you to the app's Space, so the group follows you there.
- Uses a few private macOS window-server calls (window ID lookup and Space assignment), so a
  future macOS update could break them.

## Requirements and permissions

- macOS 14 or later, Apple silicon.
- **Accessibility** access (System Settings → Privacy & Security → Accessibility). Huddle uses it
  to find, move and raise windows. It doesn't read window contents or use the network.

## Build

```sh
./build.sh                         # builds Huddle.app next to the source
cp -R Huddle.app ~/Applications/
```

The build is ad-hoc signed with a designated requirement of `identifier "com.local.huddle"`,
so the Accessibility permission survives rebuilds. If it ever stops working after a rebuild,
reset it with `tccutil reset Accessibility com.local.huddle` and grant access again.
