<p align="center"><img src="assets/icon.png" alt="Huddle icon" width="128" /></p>

<h1 align="center">Huddle</h1>

<p align="center"><strong>Group windows from different apps into one tabbed window on macOS.</strong></p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-7D3C98" alt="macOS 14 or later" />
  <img src="https://img.shields.io/badge/Apple%20silicon-only-7D3C98" alt="Apple silicon only" />
  <img src="https://img.shields.io/badge/Swift-AppKit-7D3C98" alt="Written in Swift with AppKit" />
</p>

<p align="center">
  <a href="https://github.com/Michael-Pham1/Huddle/releases/latest"><strong>Download for Mac</strong></a>
  &nbsp;·&nbsp; <a href="#install">Install</a>
  &nbsp;·&nbsp; <a href="#usage">Usage</a>
  &nbsp;·&nbsp; <a href="#troubleshooting">Troubleshooting</a>
</p>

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

## Features

- Every window gets its own tab, even two windows from the same app. New windows join their app's group by themselves.
- Tabs sit in a bar above the window or in a sidebar on the left or right.
- Split view shows two tabs side by side.
- Unread badges from the Dock show on the tabs.
- Keep several groups and jump between them.
- Liquid Glass (macOS 26) or a solid color.
- Light on battery: Huddle does very little until something changes.

## Install

You need macOS 14 or later on a Mac with Apple silicon.

1. Download the `.dmg` from the [latest release](https://github.com/Michael-Pham1/Huddle/releases/latest), open it, and
   drag **Huddle** into **Applications**.
2. Open Huddle. macOS will say it can't check the app, because it isn't notarized by Apple. Close the message, go to
   **System Settings → Privacy & Security**, and click **Open Anyway** next to Huddle. You only do this once per version.
3. Turn on Huddle under **Accessibility** when macOS asks. It needs this to move, show and hide other apps' windows.

Huddle's icon is now in the menu bar. Pick *New Group…* there to make your first group, and *Open at Login* to start
Huddle with your Mac.

**Update:** quit Huddle from its menu, then install the new version over the old one. Your groups are kept.

**Uninstall:** quit Huddle and move it from Applications to the Trash. To remove its saved groups and permission too, run:

```sh
defaults delete com.local.huddle
tccutil reset Accessibility com.local.huddle
```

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

## Troubleshooting

- **Huddle is on under Accessibility, but nothing happens.** The permission can go stale after an update. Quit Huddle, run
  `tccutil reset Accessibility com.local.huddle`, then open it and allow it again.
- **A window won't split.** Some apps have a minimum width, and the two windows have to fit side by side.
- **A group still shows several windows in Mission Control.** Two windows from one app stack on top of each other, and a
  split is two windows, so those can still appear separately.

Found a bug? [Open an issue](https://github.com/Michael-Pham1/Huddle/issues) with your macOS version and the apps involved.

## Build from source

Needs the Xcode command line tools.

```sh
./build.sh       # builds Huddle.app next to the source
./test.sh        # runs the layout and window-tab tests
./release.sh     # tests, builds and packs dist/Huddle-<version>.dmg
```

`./release.sh --publish` also uploads the DMG as a GitHub release. The version comes from `Info.plist`. The icon, the
images above and the installer window are drawn in code by `./assets/make.sh`, with `visuals` or `dmg` for the last two.

## License

[MIT](LICENSE)
