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

- Every window gets its own tab, even two windows from the same app. New windows join their app's group by themselves.
- Tabs sit in a bar above the window or in a sidebar on the left or right.
- Split view shows two tabs side by side.
- Unread badges from the Dock show on the tabs.
- Keep several groups and jump between them.
- Liquid Glass (macOS 26) or a solid color.
- Light on battery: Huddle sits idle until something changes.

## Install

1. Download `Huddle-<version>.dmg` from [Releases](https://github.com/Michael-Pham1/Huddle/releases), open it, and drag
   Huddle into Applications.
2. Open Huddle. Because it isn't notarized by Apple, macOS will say it can't check it. Go to System Settings →
   Privacy & Security and click **Open Anyway**.
3. Allow **Accessibility** when asked. Huddle needs it to move, show and hide other apps' windows.

Needs macOS 14 or later on a Mac with Apple silicon. To start Huddle when you log in, pick *Open at Login* in its menu.

## Usage

| | |
|---|---|
| **New group** | Click Huddle's menu bar icon → *New Group…*, tick the windows you want and give the group a name. |
| **Add a window** | Drag it onto the group's tabs, or click **+**. **+** can also open a window for a running app that has none. |
| **Switch tabs** | Click a tab, or press **⌘J** / **⌘K** for the previous / next tab. |
| **Switch groups** | Click a group's icon on the bar, or press **⌘⇧J** / **⌘⇧K**. |
| **Close or remove** | Rest the pointer on a tab: **×** closes the window, **↗** takes it out of the group and leaves it open. You can also drag a tab off the bar. |
| **Split view** | **⌥-click** a tab to show it next to the one you're on. Rest the pointer on either of the pair to swap them or unsplit. |
| **Reorder** | Drag a tab along the bar. |
| **Sidebar** | Menu bar icon → *Tab Bar* → *Left* or *Right*. The buttons at the bottom of the sidebar switch between icons and titles. |
| **Rename or edit** | Click the group's name to rename it. Right-click a tab to edit the group or pick its icon. |

⌘J / ⌘K only work while one of your grouped apps is in front, so other apps keep those shortcuts.

## Privacy

Huddle runs entirely on your Mac and never connects to the internet. It only uses Accessibility to find, move,
show and hide windows and to read their titles for the tabs.

## Good to know

- Two windows from the same app in one group stack on top of each other, so both can still appear in Mission Control.
- A split shows as two windows in Mission Control.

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
