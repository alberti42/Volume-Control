# Changelog

All notable changes to Volume Control are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Versions before 2.0.0 are listed in the [README](README.md#versions).

## [Unreleased]

### Added

- While Logi Options+ is running, **Keyboard Shortcuts...** in the menu shows ⚠️, and the Keyboard Shortcuts window says that Logi Options+ can keep the volume keys of a Logitech keyboard from Volume Control ([#63](https://github.com/alberti42/Volume-Control/issues/63)). A dialog says so once. The warning disappears when shortcuts for volume up, volume down and mute are set. "Learn how..." opens the new [troubleshooting entry](https://github.com/alberti42/Volume-Control#logi-options), which gives two solutions: let Logi Options+ send keyboard shortcuts instead of the volume keys, or use the previous method of catching the volume keys, which needs the Accessibility permission.
- Copy Diagnostics says whether Logi Options+ is running.

### Fixed

- While the menu of Volume Control was open, the volume keys and the shortcuts did nothing, and the key presses took effect together when the menu closed (since 2.9.0).

## [2.9.0] - 2026-12-24

### Added

- **Keyboard Shortcuts...** in the menu: shortcuts of your own for volume up, volume down and mute, in addition to the volume keys. A shortcut needs ⌘, ⌥ or ⌃, unless its key is a function key. Holding a shortcut changes the volume continuously, as holding a volume key does. Untick **Respond to the volume keys** in the same window to leave the volume keys to macOS and use only your shortcuts; Volume Control then removes its remapping of the volume keys.
- While Volume Control handles the volume keys and another app takes them, **Keyboard Shortcuts...** in the menu shows ⚠️, and the Keyboard Shortcuts window says which app: BetterDisplay with "Listen to native audio keys" on, Lunar with "Listen for volume keys" on, or an app found in the key mappings, which Copy Diagnostics lists.

### Changed

- **Volume Control no longer needs the Accessibility permission**, which macOS 27.3 calls System & App Protection Override ([#62](https://github.com/alberti42/Volume-Control/issues/62)). macOS 27.3 lists every app with that permission in the menu bar as "Accessing keyboard and mouse". While Volume Control runs, it remaps the volume keys to F18, F19 and F20 and catches them as keyboard shortcuts, which needs no permission. Unticking **Enable** or quitting Volume Control removes the remapping. You can remove Volume Control from the permission's list in System Settings.
- Option + a volume or mute key still opens the Sound settings. Shift + Option + a volume key still changes the volume in quarter steps, now of the player whose volume Volume Control changes, not of the system volume.
- **Stay ahead of other apps** is no longer in the menu: other apps no longer receive the volume keys while Volume Control runs.
- The warning that BetterDisplay or Lunar handles the volume keys moved from **Control display volume...** to **Keyboard Shortcuts...**, and appears whether or not **Control display volume** is on. It does not appear while Volume Control leaves the volume keys to macOS.
- Volume Control requires macOS 13 (Ventura) or later, as the README says. Version 2.8.1 also started on macOS 11 and 12.
- When the output device's volume cannot be changed by macOS (the speakers of most monitors and TVs), the volume keys do nothing. Volume Control no longer passes them on to macOS or to an app such as BetterDisplay. Turn on **Control display volume** to change such a display's volume.

### Fixed

- With **Control display volume** on, Volume Control did not notice when BetterDisplay or Lunar started after it, because macOS does not announce the start of apps without a Dock icon to other apps. The display is now looked up when the app starts, not only when the output device changes or a volume key is pressed.
- The mute key left a faint sound on the system output during a Zoom call, because it only set the volume to 0. It now also mutes the output device, as macOS's mute key does. Lowering the volume to 0 % with the volume keys still leaves the device unmuted.

## [2.8.1] - 2026-11-30

### Fixed

- The windows that Volume Control opens from its menu (Check for Updates…, About, Copy Diagnostics…) and its alerts sometimes opened behind the app in front, so they seemed not to appear.

## [2.8.0] - 2026-11-30

### Added

- **Support for Spotifast**, using its local socket for playback state and volume. Spotifast has its own checkbox and volume percentage in the menu and appears in Copy Diagnostics.

## [2.7.1] - 2026-10-27

### Fixed

- On macOS 26, the volume HUD's glass turned nearly white over light backgrounds, so its white title and slider could not be read ([#60](https://github.com/alberti42/Volume-Control/issues/60)). The glass now has a black tint, which keeps it grey, as the system volume HUD is.

## [2.7.0] - 2026-10-16

### Added

- **Control display volume** can use [Lunar](https://github.com/alin23/Lunar) (its free version is enough) instead of BetterDisplay. The dialog lists BetterDisplay and Lunar, says whether each is installed and running, and lets you choose one; an app that is not installed cannot be chosen. Turn off "Listen for volume keys" in Lunar, so that only Volume Control handles the volume keys. While the option is on but the chosen app is not installed, not running, or handles the volume keys itself, the menu item shows ⚠️ and its tooltip gives the reason. Copy Diagnostics shows which app is used, and the state of both.

### Changed

- The alert that says BetterDisplay or Lunar is not running appears on each volume key press while the app is not running, instead of only the first time. It has a button that turns off **Control display volume**, and it suggests adding the app to the login items.

## [2.6.0] - 2026-10-14

### Added

- **Control display volume** in the menu, off by default. The speakers of most monitors and TVs have no software volume control, so macOS cannot change their volume. With this option on and [BetterDisplay](https://github.com/waydabber/BetterDisplay#readme) running (its free version is enough), the volume keys change the display's volume through BetterDisplay when they act on the system volume, and Volume Control shows its HUD. Turn off "Listen to native audio keys" in BetterDisplay, so that only Volume Control handles the volume keys. While the option is on but BetterDisplay is not installed, not running, or still listens to native audio keys, the menu item shows ⚠️ and its tooltip gives the reason. When BetterDisplay controls the display, the menu's System line shows the display's volume instead of "n/a". Copy Diagnostics has a "Control display volume" section.

## [2.5.1] - 2026-10-13

### Changed

- **Copy Diagnostics**: the "System" line says whether Volume Control can control the system volume, instead of "NOT targeted" when the output device has no software volume control.

### Fixed

- When the output device has no software volume control and no music player was playing, the volume keys did nothing. Volume Control now passes them on to macOS, as it already did with ⌘ + volume key, so an app such as BetterDisplay can change the display's volume.

## [2.5.0] - 2026-10-13

### Added

- **Stay ahead of other apps** in the menu, off by default. Another app that handles the volume keys, such as BetterDisplay or MonitorControl, can take them away from Volume Control. With this option on, Volume Control checks every second whether such an app receives the system keys before it, and if so, reconnects to the keyboard, which puts it in front again. If the other app moves itself back in front 3 times within 10 s, Volume Control turns the option off and says which app it is. Copy Diagnostics shows how often Volume Control moved back in front, and which app was ahead. With this option on and an app such as BetterDisplay handling the volume keys, both apps work together: when Volume Control acts on the system volume and the output device has no software volume control, it passes the key on, and BetterDisplay changes the display's volume.

## [2.4.1] - 2026-10-13

### Changed

- **Copy Diagnostics** lists the apps that intercept system keys (the volume, brightness and media keys), and whether each can block them. An app that can block them and is listed before Volume Control may take the volume keys away.

### Fixed

- With Spotify, volume up changed the volume by less than volume down: at the default increment, 2 per press instead of 3.4 ([#43](https://github.com/alberti42/Volume-Control/issues/43)). Both now change it by the same amount.
- **Copy Diagnostics** could freeze Volume Control when macOS did not answer whether Volume Control may control a player, as happened with Spotify on macOS 27. The report now shows "macOS did not answer within 1 s" for that player.
- Option + volume or mute key opens the Sound settings again, and Option + Shift + volume key changes the system volume in fine steps. Volume Control used to take these key presses.

## [2.4.0] - 2026-10-11

### Changed

- On macOS 26 and later, the volume HUD looks like the system volume HUD: the same Liquid Glass with its bright rim, the same slider with tick marks and speaker icons, and the same size, font and position on screen.

### Fixed

- On macOS 27, with the menu bar set to hide automatically, the HUD appeared under the menu bar icon's position while the menu bar was hidden. It is centred again.
- Includes the fixes of the 2.3.3 and 2.3.4 pre-releases.

## [2.3.4] - 2026-10-06

Pre-release; included in 2.4.0.

### Changed

- **Copy Diagnostics**: "Event tap receiving keys" is now "Event tap enabled", which is what it reports; "Event tap created" shows how long ago the event tap was created; the new line "Last media key seen by tap" updates on every volume key press.

### Fixed

- On some Macs the volume keys stopped working after a while, and only relaunching Volume Control brought them back ([#43](https://github.com/alberti42/Volume-Control/issues/43)). Waking the Mac from sleep, or unticking and re-ticking **Enable**, now brings them back.
- When macOS disables the event tap "by user input", Volume Control re-enables it.
- Volume Control turns the volume keys off only after five consecutive event tap timeouts, as intended. Before, it counted every timeout since launch.

## [2.3.3] - 2026-09-24

Pre-release; included in 2.4.0.

### Changed

- **Copy Diagnostics**: the "Last volume key press" section shows both "Command on the event" and "Command on the keyboard".

### Fixed

- On some Macs, holding Command did not switch the volume keys between the music player and the system volume, because the volume key event arrived without the Command key ([#56](https://github.com/alberti42/Volume-Control/issues/56)). Volume Control now also reads which modifier keys are held on the keyboard. A tool such as BetterTouchTool or Karabiner-Elements that sends a volume key while you hold Command is now treated as Command + volume key.

## [2.3.2] - 2026-09-23

### Added

- Support for macOS 27 Golden Gate.
- **Copy Diagnostics** includes whether Volume Control receives the volume keys, which players the volume keys target, the settings that change which volume the keys act on, and the last volume key press.

### Fixed

- A player that stopped answering Apple Events made Volume Control wait about 2 minutes for each answer; on macOS 27, an Apple Music that did not respond at launch kept the menu bar icon from appearing. Volume Control now waits at most 2 s, then skips the player and shows **(n/a)** next to it until it answers again.

## [2.3.1] - 2026-08-11

Pre-release; its changes are listed under 2.3.2.

## [2.3.0] - 2026-07-11

### Added

- **Copy Diagnostics** menu item: copies a plain-text report (app and macOS versions, permission status, and the volume controls of every audio output device) to the clipboard, for bug reports.

### Fixed

- Displays with no software volume control (USB-C, DisplayPort, HDMI monitors) are detected: the menu shows **(n/a)** for the system volume, and the volume keys are handed back to macOS ([#53](https://github.com/alberti42/Volume-Control/issues/53)).
- Devices with per-channel volume but no master volume, such as AirPods, can be controlled.
- Lowering the system volume to 0% no longer leaves the output device stuck muted.

## [2.2.2] - 2026-04-21

### Fixed

- The volume HUD appeared in the top-right corner with **Hide from Status Bar** on, and in the top-left corner when Ice or Bartender hid the menu bar icon ([#50](https://github.com/alberti42/Volume-Control/issues/50)). It is centred near the top of the screen in both cases.
- With the menu bar set to hide automatically, the HUD appeared too close to the top of the screen.

## [2.2.1] - 2026-04-07

### Fixed

- Holding a volume key changes the volume smoothly again; on macOS Tahoe it changed in uneven steps.
- The HUD's volume bar could show about 25% when the volume was near zero.

## [2.2.0] - 2026-04-06

### Added

- Support for the Swinsian music player ([#25](https://github.com/alberti42/Volume-Control/issues/25)).

## [2.1.0] - 2025-10-26

### Added

- The volume HUD is back on macOS Sequoia and Tahoe.

### Fixed

- Volume Control handles revoked permissions without freezing the keyboard.

## [2.0.2] - 2025-10-02

Tagged but not published as a release; the fix shipped in 2.1.0.

### Fixed

- When the event tap timed out, Volume Control retries enabling it 5 times, 2 s apart, before turning the volume keys off.

## [2.0.1] - 2025-09-30

### Fixed

- Volume Control could not control the music players' volume.

## [2.0.0] - 2025-09-30

### Added

- Support for macOS Tahoe (macOS Ventura and later).
- Notarized by Apple.

### Removed

- The volume HUD on macOS Tahoe (it returned in 2.1.0).

### Fixed

- The Mac could become unresponsive when Accessibility permission was revoked while Volume Control was running.
- Volume keys from the MacBook Pro Touch Bar are handled.
- The system volume can be muted completely; 0 was not silent before.

[Unreleased]: https://github.com/alberti42/Volume-Control/compare/v2.9.0...HEAD
[2.9.0]: https://github.com/alberti42/Volume-Control/compare/v2.8.1...v2.9.0
[2.8.1]: https://github.com/alberti42/Volume-Control/compare/v2.8.0...v2.8.1
[2.8.0]: https://github.com/alberti42/Volume-Control/compare/v2.7.1...v2.8.0
[2.7.1]: https://github.com/alberti42/Volume-Control/compare/v2.7.0...v2.7.1
[2.7.0]: https://github.com/alberti42/Volume-Control/compare/v2.6.0...v2.7.0
[2.6.0]: https://github.com/alberti42/Volume-Control/compare/v2.5.1...v2.6.0
[2.5.1]: https://github.com/alberti42/Volume-Control/compare/v2.5.0...v2.5.1
[2.5.0]: https://github.com/alberti42/Volume-Control/compare/v2.4.1...v2.5.0
[2.4.1]: https://github.com/alberti42/Volume-Control/compare/v2.4.0...v2.4.1
[2.4.0]: https://github.com/alberti42/Volume-Control/compare/v2.3.2...v2.4.0
[2.3.4]: https://github.com/alberti42/Volume-Control/compare/v2.3.3...v2.3.4
[2.3.3]: https://github.com/alberti42/Volume-Control/compare/v2.3.2...v2.3.3
[2.3.2]: https://github.com/alberti42/Volume-Control/compare/v2.3.0...v2.3.2
[2.3.1]: https://github.com/alberti42/Volume-Control/compare/v2.3.0...v2.3.1
[2.3.0]: https://github.com/alberti42/Volume-Control/compare/v2.2.2...v2.3.0
[2.2.2]: https://github.com/alberti42/Volume-Control/compare/v2.2.1...v2.2.2
[2.2.1]: https://github.com/alberti42/Volume-Control/compare/v2.2.0...v2.2.1
[2.2.0]: https://github.com/alberti42/Volume-Control/compare/v2.1.0...v2.2.0
[2.1.0]: https://github.com/alberti42/Volume-Control/compare/v2.0.2...v2.1.0
[2.0.2]: https://github.com/alberti42/Volume-Control/compare/v2.0.1...v2.0.2
[2.0.1]: https://github.com/alberti42/Volume-Control/compare/v2.0.0...v2.0.1
[2.0.0]: https://github.com/alberti42/Volume-Control/releases/tag/v2.0.0
