# Huddle

A macOS menu bar app that groups windows from different apps into one tabbed window, a bit
like Stage Manager but without turning Stage Manager on. Mission Control then shows **one
window per group** instead of one per app, which keeps it uncluttered without adding Spaces.

## How it works

Each group has one shared frame with a tab bar on top. The active tab's window fills that
frame, and the group's other apps are hidden (like ⌘H). Hidden apps don't appear in Mission
Control. ⌘Tab or a Dock click on any app in a group switches the group to that tab.

## Using it

- **Make a group:** click a window (e.g. Messages), then menu bar icon → *Group Messages With* → pick an app. You'll be asked to name the group (or skip).
- **Add apps:** click **+** on the tab bar, or right-click a tab → *Add App*.
- **Switch tabs:** click a tab, or press **⌘J** (previous) / **⌘K** (next) while a grouped app is in front.
- **Remove an app:** hover a tab and click its **×**, or right-click → *Remove*.
- **Name or rename a group:** click the group name on the tab bar, right-click a tab, or use the menu bar icon.
- **Ungroup:** right-click a tab → *Ungroup All*, or use the menu bar icon.
- **Open at Login:** toggle it in the menu bar menu.

## Behavior notes

- The tab bar lives on the same Space as its group's window, and is hidden from Mission Control.
- It extends slightly behind the window to fill in the window's rounded top corners.
- It hides while you drag or resize the window, then fades back in when you let go.
- Windows can't be pushed up into the tab bar's space. Huddle keeps them just below it.
- ⌘J/⌘K are only captured while a grouped app is frontmost. In Slack and Discord this overrides their own ⌘K.
- Quitting Huddle unhides every grouped app so nothing stays hidden.

## Limits

- Tabs are per app: all of an app's windows hide or show together.
- Keep a group's apps on the same Space. macOS shows a window again on the Space it came from.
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
