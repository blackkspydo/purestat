<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-white.png">
    <img src="docs/images/logo-dark.png" alt="purestat." width="320">
  </picture>
</p>

<p align="center">System monitor and fan control for the Mac menu bar.</p>

![PureStats popup in Curve and Manual fan modes](docs/images/hero.jpg)

PureStats puts your Mac's fans, temperatures, usage and network in one menu bar popup, and lets you take over the fans when macOS is too quiet about it.

## What it does

### Fan control

![The Fans tile in Auto, Manual, Curve and Max](docs/images/fan-modes.jpg)

Four modes, switched from the popup:

- **Auto**: macOS controls the fans.
- **Manual**: both fans held at a speed you pick with a slider.
- **Curve**: fan speed follows the hottest CPU (or CPU and GPU) sensor along a curve you set in Settings.
- **Max**: both fans at full speed until you switch back.

Fans are driven by a small privileged helper. It hands the fans back to macOS when the Mac sleeps, when the app quits or stops responding, when no temperature sensor can be read, and when another program takes over the fans. Manual and Max are never remembered across launches, so a fixed speed cannot get stuck on.

### One popup

<p align="center"><img src="docs/images/popup.jpg" alt="The combined popup" width="520"></p>

A single menu bar item opens a bento-style popup with:

- the Fans tile
- CPU, GPU, SSD and battery temperatures
- CPU, GPU, memory, disk and battery usage
- network speed

A list layout is available in Settings if you prefer it.

### One menu bar item or several

Each module can have its own menu bar item, or all of them can share one. The shared item shows a thermometer with the CPU and GPU temperatures (with their unit) over the fan speed, plus any usage readings you add, and opens the popup above. Choosing a reading turns on the module it comes from. Switch between the two with the menu bar button in any popup header, in Settings → Menu Bar, or by picking the One item preset when the app first starts. Settings → Menu Bar is also where you choose what goes on the top and bottom lines. On macOS 26 and later the popup uses Liquid Glass, with a style and tint setting.

![The list layout](docs/images/list.jpg)

### Detail views

![The popup with the CPU and Sensors detail views](docs/images/details.jpg)

Clicking a tile opens that module's full view beside the popup: usage history, per-core load, frequency, memory pressure, disk activity, battery health and every sensor.

![CPU, GPU, RAM, Disk and Battery detail views](docs/images/modules.jpg)

## Requirements

- macOS 12 (Monterey) or newer for the app. Liquid Glass needs macOS 26 or newer.
- Fan control has been tested on one machine: a MacBook Pro with M5 Pro on macOS 27. Other Macs may behave differently; treat it as experimental there.

## Installation

There are no packaged releases yet. Build it from source:

```bash
git clone https://github.com/blackkspydo/stats.git
cd stats
xcodebuild -project Stats.xcodeproj -scheme Stats -configuration Release build
```

The fan helper runs as root, so macOS only loads it from an app signed with an Apple Developer certificate. Set your own team and signing identity in Xcode, or pass them to `xcodebuild`. The first time you pick Manual, Curve or Max, macOS asks you to allow the helper in **System Settings → General → Login Items**.

Do not run PureStats' fan control alongside another fan controller such as TG Pro or Macs Fan Control. Two programs writing fan speeds will fight each other; PureStats gives the fans back when it notices.

## Good to know

- **No update checks.** The built-in updater is switched off, because it pointed at the original project's releases.
- **Public IP lookup.** The Network module reads your public address from `ip.mac-stats.com`, a service run by the original project's author. Block that host if you don't want the request made; the Public IP row will then stay empty.
- **No telemetry.** The app does not collect analytics.
- **Bundle name.** The app builds as `PureStats.app` with the bundle identifier `com.blackkspydo.purestat`. It does not share settings or its fan helper with the original Stats.

## Tests

```bash
python3 Kit/scripts/run-smc-tests.py
```

This runs the unit tests for the fan curve engine, the fan controller and the SMC layer without touching real fans.

## A fork of Stats

PureStats is a fork of [Stats](https://github.com/exelban/stats) by [Serhiy Mytrovtsiy (exelban)](https://github.com/exelban). The modules, readers, widgets, translations and most of the app are his work and that of the Stats contributors. This fork adds the fan controller and its helper changes, the combined bento popup and list layout, Liquid Glass support, and the new name.

This fork is not affiliated with or supported by the original project. Please do not report problems with PureStats to the Stats issue tracker.

## License

[MIT License](LICENSE). Copyright (c) 2019 Serhiy Mytrovtsiy for the original Stats code; the fork's changes are released under the same license.
