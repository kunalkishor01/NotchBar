# NotchBar

A free, open-source **Dynamic Island for the MacBook notch** — a lightweight alternative to NotchNook / Droppy, written in a single Swift file with no dependencies.

Hover (or press **⌥ Space**) and the notch expands into a card with everything you reach for during the day.

![NotchBar](docs/hero.png)

## Features

| Tab | What you get |
|-----|--------------|
| **Home** | Now playing (Spotify, Apple Music, system / browser media) with real play-pause state, artwork and controls · battery · clock · drag-and-drop **file shelf** |
| **Calendar** | Today's events from Calendar.app |
| **Clipboard** | Clipboard history — click any entry to copy it back |
| **Timer** | Pomodoro focus timer |
| **Controls** | Volume and brightness sliders |
| **Stats** | CPU, memory and weather at a glance |

Also: screenshot button, global **⌥ Space** shortcut, launch at login, Settings window to hide tabs you don't use, and a menu-bar icon for quitting. No Dock icon.

Now-playing data comes from macOS MediaRemote via a tiny helper (`mradapter.m`) so play/pause state is the real state, not a guess.

## Screenshots

| Calendar | Stats |
|---|---|
| ![Calendar](docs/calendar.png) | ![Stats](docs/stats.png) |

![Settings](docs/settings.png)

## Install (prebuilt)

1. Download `NotchBar-v1.0.zip` from the [Releases](../../releases) page and unzip it.
2. Move `NotchBar.app` to `/Applications` (optional) and open it.
3. First launch: macOS will warn that the app is from an unidentified developer (it is ad-hoc signed, not notarised). Right-click → **Open**, or allow it under *System Settings → Privacy & Security*.
4. Grant Calendar and Automation (Spotify / Music) access when asked.

Requires macOS 13 Ventura or newer, Apple Silicon.

## Build from source

Needs Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/kunalkishor01/NotchBar.git
cd NotchBar
./build.sh        # compiles, signs and launches NotchBar.app
```

Or just double-click `Build NotchBar.command`. The app writes `debug.txt` next to itself for diagnostics.

## Project layout

```
NotchBar.swift   # the whole app: panel, state, tabs, settings (SwiftUI + AppKit)
mradapter.m      # MediaRemote now-playing helper, built as a dylib
build.sh         # one-step build script
```

## Why

NotchNook and Droppy are paid and closed. I wanted the same idea as something I could read, change and trust — so I built it. Issues and PRs welcome.

## License

MIT © Kunal Kishor
