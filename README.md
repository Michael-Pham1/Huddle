<p align="center"><img src="assets/icon.png" alt="Huddle icon" width="128" /></p>

<h1 align="center">Huddle</h1>

<p align="center"><strong>Group windows from different apps into one tabbed window on macOS.</strong></p>

Huddle is a small menu bar app. Put windows from Mail, Calendar and Notes in a "Work" group and switch between
them in one shared frame. Huddle puts away inactive windows to declutter Mission Control without adding Spaces.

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

- Every window gets its own tab, including multiple windows from the same app. New windows from a grouped app join automatically.
- Put tabs on top or in a left or right sidebar. Tabs show window titles for apps with multiple tabs, and the icons-only sidebar numbers additional windows from the same app.
- Split view pairs any two grouped windows, including windows from the same app.
- Dock unread badges appear on each app's first tab in a group.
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
| **New group** | Menu bar icon → *New Group…*, select open windows and name the group. |
| **Add Window** | Drag a window onto the group's bar, or click **+**. The menu lists open windows under app headers, with grouped windows under `Move from <group>`. |
| **Switch tabs** | Click a tab, or **⌘J** / **⌘K** (previous / next). |
| **Switch groups** | Click a group's icon on the bar, or **⌘⇧J** / **⌘⇧K** from any app. |
| **Tab buttons** | Rest the pointer on a tab. **×** closes its window and **↗** frees it from the group while keeping it open. Right-click a tab for `Quit <App>`. |
| **Split view** | **⌥-click** a tab to show it next to the current one. Rest the pointer on either tab of the pair for **⇄** (swap sides) and **unsplit**. If two windows are too wide to fit side by side, the tab shakes and a short note says so. |
| **Reorder or remove** | Drag a tab along the bar, or off it to remove. |
| **Sidebar** | Menu bar icon → *Tab Bar* → *Left* or *Right*. Drag the window's edge, or use the buttons at the bottom, to switch between icons and titles. |
| **Rename, edit, icon** | Click the group's name to rename it. Right-click a tab for *Edit Group…*, *Group Icon*, *Ungroup All*. |

Huddle only captures ⌘J / ⌘K while a grouped app is in front (they override Slack's and Discord's ⌘K).
⌘⇧J / ⌘⇧K work in every app once you have two groups.

## Privacy

Huddle runs entirely on your Mac and makes no network connections. It uses Accessibility to find, move, show
and hide windows, and reads window titles for labels and session restore. Groups and settings are stored in
`~/Library/Preferences/com.local.huddle.plist`.

## Known limits

- When several windows from the same app share a group, inactive siblings stack behind the selected one and can also appear in Mission Control.
- A split shows as two windows in Mission Control.
- Switching tabs can move an app's windows to the group's Space when all its grouped windows belong to that group and it has no freed windows. Otherwise each window stays on its own Space.
- Huddle uses a few private window-server calls (window IDs and Spaces), so a macOS update could break them.

## Build from source

Needs the Xcode command line tools.

```sh
./build.sh       # builds Huddle.app next to the source
./test.sh        # runs the layout and window-tab tests
./release.sh     # builds dist/Huddle-<version>.dmg (add --publish to upload it as a GitHub release)
```

The app is ad-hoc signed with a fixed identity, so the Accessibility permission survives rebuilds. If it stops
working, run `tccutil reset Accessibility com.local.huddle` and grant it again. The icon and the images above are
drawn in code: `./assets/make.sh` and `./assets/make.sh visuals`.
