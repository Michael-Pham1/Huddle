<p align="center"><img src="assets/icon.png" alt="Huddle icon" width="128" /></p>

<h1 align="center">Huddle</h1>

<p align="center"><strong>Group windows from different apps into one tabbed window on macOS.</strong></p>

Huddle is a small menu bar app. Put Mail, Calendar and Notes in a "Work" group, and they share one window with
tabs: the active tab's app fills the frame and the others are hidden. Mission Control then shows one window per
group instead of one per app, without adding more Spaces.

<p align="center">
  <img src="assets/top-bar.png" alt="A Huddle group with its tabs in a bar above the window" width="720" />
  <br />
  <em>Tabs in a bar above the window</em>
</p>

<p align="center">
  <img src="assets/sidebar.png" alt="A Huddle group with its tabs in a sidebar showing each window's title" width="720" />
  <br />
  <em>Or in a sidebar, with each window's title</em>
</p>

<p align="center">
  <img src="assets/mission-control.png" alt="Mission Control with seven app windows, versus two Huddle groups" width="720" />
  <br />
  <em>Mission Control stays tidy</em>
</p>

## What it does

- Groups any apps into one tabbed window. Switching tabs just shows one app and hides the others.
- Tabs on top, or in a sidebar on the left or right: icons only, or names and window titles.
- Split view: two tabs side by side, acting as one.
- Unread badges copied from the Dock.
- Several groups, with a switcher and an icon for each.
- Liquid Glass bars (macOS 26), or a solid color of your choice.
- Stays out of the way: mostly idle, reacting to macOS notifications instead of polling.

## Install

1. Download `Huddle-<version>.dmg` from [Releases](https://github.com/Michael-Pham1/Huddle/releases), open it, and drag
   Huddle into Applications.
2. Open Huddle. It isn't notarized by Apple, so macOS will say it can't verify it. Go to System Settings →
   Privacy & Security and click **Open Anyway** (or run `xattr -dr com.apple.quarantine /Applications/Huddle.app`).
3. Give it **Accessibility** access when asked (System Settings → Privacy & Security → Accessibility). Huddle
   needs it to move, show and hide other apps' windows.

Requires macOS 14 or later on Apple silicon. To start it at login, use *Open at Login* in its menu.

## Usage

| | |
|---|---|
| **New group** | Menu bar icon → *New Group…*, tick the apps, name it. |
| **Add an app** | Drag its window onto a group's tabs, or click **+**. |
| **Switch tabs** | Click a tab, or **⌘J** / **⌘K** (previous / next). |
| **Switch groups** | Click a group's icon on the bar, or **⌘⇧J** / **⌘⇧K** from any app. |
| **Tab buttons** | Rest the pointer on a tab: **⏻** quit, **×** close the window, **↗** remove from the group. |
| **Split view** | **⌥-click** a tab to show it next to the current one. |
| **Reorder or remove** | Drag a tab along the bar, or off it to remove. |
| **Sidebar** | Menu bar icon → *Tab Bar* → *Left* or *Right*. Drag the window's edge, or use the buttons at the bottom, to switch between icons and titles. |
| **Rename, edit, icon** | Click the group's name to rename it. Right-click a tab for *Edit Group…*, *Group Icon*, *Ungroup All*. |

Huddle only captures ⌘J / ⌘K while a grouped app is in front (they override Slack's and Discord's ⌘K).
⌘⇧J / ⌘⇧K work in every app once you have two groups.

## Privacy

Huddle runs entirely on your Mac and makes no network connections. It uses Accessibility to find, move, show
and hide windows, and reads window titles only to label sidebar tabs. Groups and settings are stored in
`~/Library/Preferences/com.local.huddle.plist`.

## Known limits

- Tabs are per app: all of an app's windows show and hide together.
- A split shows as two windows in Mission Control.
- Switching to a tab whose window is on another Space moves that app's windows to the group's Space.
- Huddle uses a few private window-server calls (window IDs and Spaces), so a macOS update could break them.

## Build from source

Needs the Xcode command line tools.

```sh
./build.sh       # builds Huddle.app next to the source
./test.sh        # runs the layout tests
./release.sh     # builds dist/Huddle-<version>.dmg (add --publish to upload it as a GitHub release)
```

The app is ad-hoc signed with a fixed identity, so the Accessibility permission survives rebuilds. If it stops
working, run `tccutil reset Accessibility com.local.huddle` and grant it again. The icon and the images above are
drawn in code: `./assets/make.sh` and `./assets/make.sh visuals`.
