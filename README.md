# Volume Control for macOS

[![notarized download](https://img.shields.io/github/actions/workflow/status/alberti42/Volume-Control/verify-release.yml?branch=main&label=notarized%20download&logo=apple)](https://github.com/alberti42/Volume-Control/actions/workflows/verify-release.yml)
[![Homebrew cask](https://img.shields.io/homebrew/cask/v/volume-control?logo=homebrew)](https://formulae.brew.sh/cask/volume-control)
[![License](https://img.shields.io/github/license/alberti42/Volume-Control)](LICENSE)

♫ **Control the volume of Apple Music, Spotify, Spotifast, Doppler, Swinsian, and your display with your keyboard's volume keys.**

Free, and it will stay free. Open source (GPL-3.0).

> 🚀 Now compatible with macOS 27 Golden Gate (supports Ventura and newer).<br>
> ✅ Fully notarized — no workarounds required to install.

This app is the spiritual successor to _iTunes Volume Control_, offering a simple yet powerful way to adjust volume for your favorite music apps directly from your keyboard — especially when listening via AirPlay or external speakers.

Volume Control started in 2012 under the name [iTunes Volume Control](https://github.com/alberti42/iTunes-Volume-Control) (now an archived repository), when iTunes was still Apple's music app. It was created because AirPlay speakers follow the music app's volume, not the Mac's system volume.

<img src="Images/app_menu_screenshot.png" alt="Volume Control's menu, open from its menu bar icon" width="296">

On macOS 26 and later, the volume HUD looks like the system volume HUD, with the icon of the player it controls:

<img src="Images/HUD_screenshot.png" alt="Volume Control's HUD under the menu bar, showing Apple Music's icon, the output device AirPods Pro 3 and the volume slider" width="480">

---

## Other apps by the same author

Free and open source (GPL-3.0), signed and notarized. Both require macOS 26 or later.

<table>
<tr>
<td width="50%" valign="top">
<a href="https://github.com/alberti42/SyncGlass"><img src="https://raw.githubusercontent.com/alberti42/SyncGlass/main/Images/AppIcon.png" width="64" align="left" alt="SyncGlass's icon"></a>
<a href="https://github.com/alberti42/SyncGlass"><b>SyncGlass</b></a><br>
A menu-bar app for macOS that shows which files iCloud Drive is uploading and downloading.
</td>
<td width="50%" valign="top">
<a href="https://github.com/alberti42/SpaceJumper"><img src="https://raw.githubusercontent.com/alberti42/SpaceJumper/main/Images/AppIcon.png" width="64" align="left" alt="SpaceJumper's icon"></a>
<a href="https://github.com/alberti42/SpaceJumper"><b>SpaceJumper</b></a><br>
A menu-bar app for macOS that sets how long the animations take when you switch Spaces and when the hidden menu bar and Dock appear, down to no animation at all. It also launches apps with keyboard shortcuts.
</td>
</tr>
</table>

---

## Table of Contents

- [Features](#features)
- [Why Use This App?](#why-use-this-app)
- [Installation](#installation)
- [Permissions](#permissions)
- [Troubleshooting](#troubleshooting)
- [Requirements](#requirements)
- [Building from Source](#building-from-source)
- [Credits](#credits)
- [Donations](#donations)
- [Author](#author)
- [Versions](#versions)

---

## Features

- Control the volume of Apple Music, Spotify, Spotifast, Doppler, and Swinsian 3.0+ using the `volume up` and `volume down` keys.
- Especially useful when using AirPlay devices or external speakers.
- Customize the volume step size.
- On macOS 26 and later, the volume HUD matches the system volume HUD: the same Liquid Glass, slider with tick marks, size and position.
- Option to hide the volume bezel overlay (HUD).
- Control the volume of monitor and TV speakers through [BetterDisplay](https://github.com/waydabber/BetterDisplay#readme) (free version) with **Control display volume** (from 2.6.0), or through [Lunar](https://github.com/alin23/Lunar) (free version, from 2.7.0).
- When Music, Spotify, Spotifast, Doppler, or Swinsian is playing, volume keys affect their volume; otherwise, they adjust system volume.
- Holding `⌘` (Command) key inverts this behavior.
- Toggle behavior with the "Use ⌘ modifier" option.
- Set shortcuts of your own for volume up, volume down and mute with **Keyboard Shortcuts...** in the menu. A shortcut needs ⌘, ⌥ or ⌃, unless its key is a function key. In the same window, untick **Respond to the volume keys** to leave the volume keys to macOS and use only your shortcuts.

---

## Why Use This App?

- macOS does **not** allow controlling Apple Music's volume via keyboard keys — only the system volume.
- AirPlay speakers depend on **app-specific** volume, not system volume.
- This app restores fine-grained volume control directly from your keyboard.
- Avoid the intrusive volume HUD overlay when watching movies.
- Works seamlessly with Spotify, Spotifast, Doppler, and Swinsian, too.

---

## Installation

1. **Download** the [latest notarized release](https://github.com/alberti42/Volume-Control/releases/latest/download/VolumeControl.zip).
2. **Unzip** the archive.
3. **Drag** the app into your `Applications` folder (or anywhere you like).
4. **Launch** the app.

That’s it — no extra Terminal commands or security tweaks are required. 🎉

### With Homebrew

```sh
brew install --cask volume-control
```

Homebrew installs the app into `Applications`. After that, the app updates itself through its built-in updater, so `brew upgrade` leaves it alone unless you run `brew upgrade --greedy`.

---

## Permissions

The app requires the Automation permission to control other apps' volumes.

1. When prompted, allow access to control **Music**, **Spotify**, **Doppler**, and **Swinsian**.
2. If you missed it, go to **System Settings → Privacy & Security → Automation** and ensure all music players are enabled.

Spotifast uses a local socket and does not require Automation permission.

Volume Control does not need the Accessibility permission, which macOS 27.3 calls System & App Protection Override. While it runs, it remaps the volume keys to F18, F19 and F20 and catches them as keyboard shortcuts, which needs no permission. Unticking **Enable**, unticking **Respond to the volume keys** in **Keyboard Shortcuts...**, or quitting Volume Control removes the remapping. Your own shortcuts need no permission either. Versions before this change needed Accessibility; you can remove Volume Control from that list in System Settings.

<img src="Images/Automation.jpg" alt="Screenshot of Automation Permissions" width="50%">

---

## Troubleshooting

**The volume keys do nothing after Volume Control crashed or was force-quit.** The remapping of the volume keys lasts until Volume Control removes it or the Mac restarts. Open Volume Control again and quit it from its menu, or restart the Mac.

**Another app takes the volume keys.** An app that remaps the volume keys itself, as BetterDisplay does with "Listen to native audio keys" and Lunar with "Listen for volume keys", can get them before Volume Control. Volume Control leaves that app's remapping alone and shows ⚠️ on **Keyboard Shortcuts...** in the menu; the Keyboard Shortcuts window says which app. Turn that setting off in the other app, or untick **Respond to the volume keys** to leave the volume keys to it. **Copy Diagnostics...** lists the other app's key mappings under "Volume keys".

The two items below apply only with `defaults write io.alberti42.VolumeControl UseEventTap -bool YES`, which makes Volume Control catch the volume keys with an event tap and the Accessibility permission, as before.

**The volume keys stop working after a while.** Another app that handles the volume keys, such as BetterDisplay or MonitorControl (apps that control the volume of external displays), may take them away from Volume Control. Unticking and re-ticking **Enable** in the menu brings them back until that app takes them again. Turn off that app's handling of the volume keys. If you cannot, tick **Stay ahead of other apps** in the menu (from 2.5.0): Volume Control then checks every second whether another app receives the system keys before it, and moves itself back in front. With this option on and an app such as BetterDisplay handling the volume keys, both apps work together: when Volume Control acts on the system volume and the output device has no software volume control, it passes the key on, and BetterDisplay changes the display's volume. To see which apps intercept system keys (the volume, brightness and media keys), choose **Copy Diagnostics...** and look at the section "Apps that intercept system keys" (from 2.4.1).

**The volume keys never work, although Accessibility is granted.** The permission record is probably stale: quit Volume Control, remove it from **System Settings → Privacy & Security → Accessibility** with the "−" button, then add it again and relaunch.

**The volume keys do not change the system volume.** macOS cannot change the volume of some output devices, for example the speakers of most monitors and TVs. Volume Control can change the volume of such a display if the menu option **Control display volume** is on (from 2.6.0). It does so through one of two third-party apps for managing displays, either [BetterDisplay](https://github.com/waydabber/BetterDisplay#readme) or, from 2.7.0, [Lunar](https://github.com/alin23/Lunar); the free version of either app is enough.

**Reporting a problem.** Choose **Copy Diagnostics...** in the menu. Volume Control copies a diagnostics report to your clipboard. Nothing is sent over the Internet — it is plain text you can read and edit before sharing. Paste it into a [GitHub issue](https://github.com/alberti42/Volume-Control/issues).

---

## Requirements

- macOS **Ventura (13.5)** or later (Sonoma, Sequoia, Tahoe, Golden Gate)
- Intel or Apple Silicon Macs
- Automation permission granted

---

## Building from Source

If you prefer or need to compile the app yourself using Xcode, see the instructions 👉 [here](Docs/Compile.md).

---

## Credits

- Inspired by _Volume for iTunes_ by **Yogi Patel**
- Icon design by **Alexandro Rei**
- Apple Remote integration adapted from `iremotepipe` by **Steven Wittens**
- Native HUD overlay by **Benno Krauss** and reverse-engineered use of `OSDUIHelper`
- Doppler support by **Ed Wellbrook**
- Swinsian support by **Andrea Alberti**
- Spotifast support by **Vincent Hadjedj**
- Insightful discussions and support by [**waydabber**](https://github.com/waydabber) for the Liquid Glass effect for Tahoe HUD

---

## Donations

If this app improves your workflow, consider supporting development:

[<img src="Images/buy_me_coffee.png" width=300 alt="Buy Me a Coffee QR Code"/>](https://buymeacoffee.com/alberti)

Or click here: [![Buy Me a Coffee](https://img.shields.io/badge/Donate-Buy%20Me%20a%20Coffee-orange)](https://buymeacoffee.com/alberti)

---

## Author

**Andrea Alberti**
GitHub: [@alberti42](https://github.com/alberti42)

---

## Versions

What changed in each version since 2.0.0 is listed in [CHANGELOG.md](CHANGELOG.md).

You can download older versions here:

- [2.8.0](https://github.com/alberti42/Volume-Control/releases/download/v2.8.0/VolumeControl.zip): Added support for Spotifast.
- [2.7.1](https://github.com/alberti42/Volume-Control/releases/download/v2.7.1/VolumeControl.zip): On macOS 26, the volume HUD's glass has a black tint, so its title and slider can be read over light backgrounds.
- [2.7.0](https://github.com/alberti42/Volume-Control/releases/download/v2.7.0/VolumeControl.zip): "Control display volume" can use Lunar instead of BetterDisplay; the alert that BetterDisplay or Lunar is not running appears on each volume key press.
- [2.6.0](https://github.com/alberti42/Volume-Control/releases/download/v2.6.0/VolumeControl.zip): Added the "Control display volume" option, which changes the volume of the speakers of a monitor or TV through BetterDisplay.
- [2.5.1](https://github.com/alberti42/Volume-Control/releases/download/v2.5.1/VolumeControl.zip): On a display without software volume control, the volume keys are passed on to macOS when no player is playing; Copy Diagnostics says whether Volume Control can control the system volume.
- [2.5.0](https://github.com/alberti42/Volume-Control/releases/download/v2.5.0/VolumeControl.zip): Added the "Stay ahead of other apps" option, which keeps the volume keys with Volume Control when another app, such as BetterDisplay, takes them.
- [2.4.1](https://github.com/alberti42/Volume-Control/releases/download/v2.4.1/VolumeControl.zip): Spotify's volume steps the same amount up and down; Copy Diagnostics lists the apps that intercept system keys and no longer freezes; Option + volume key opens the Sound settings again.
- [2.4.0](https://github.com/alberti42/Volume-Control/releases/download/v2.4.0/VolumeControl.zip): On macOS 26 and later, the volume HUD looks like the system volume HUD; holding Command switches the volume keys on Macs where the volume key event arrived without the Command key; unticking and re-ticking Enable brings back volume keys that stopped working.
- [2.3.2](https://github.com/alberti42/Volume-Control/releases/download/v2.3.2/VolumeControl.zip): Compatible with macOS 27 Golden Gate; a player that stops responding no longer freezes Volume Control; more detail in Copy Diagnostics.
- [2.3.0](https://github.com/alberti42/Volume-Control/releases/download/v2.3.0/VolumeControl.zip): Better support for displays and devices without a standard volume control; added the Copy Diagnostics menu item.
- [2.2.2](https://github.com/alberti42/Volume-Control/releases/download/v2.2.2/VolumeControl.zip): Fixed the position of the volume HUD when the menu bar icon is hidden or the menu bar hides automatically.
- [2.2.1](https://github.com/alberti42/Volume-Control/releases/download/v2.2.1/VolumeControl.zip): Smoother volume changes when holding a key; fixed the volume HUD jumping to a wrong position.
- [2.2.0](https://github.com/alberti42/Volume-Control/releases/download/v2.2.0/VolumeControl.zip): Added support for Swinsian 3.0+; added support for LocalSigning.xcconfig for easier local development.
- [2.1.0](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v2.1.0.zip): Brought back HUD for volume indication in Tahoe.
- [2.0.1](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v2.0.1.zip): Fixed a bug preventing controlling volume of music players.
- [2.0.0](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v2.0.0.zip): Notarized and compatible with Tahoe. Many improvements under the hood.
- [1.7.7](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v1.7.7.zip): Added option for locking system and player volumes together.
- [1.7.6](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v1.7.6.zip): Fixes some bugs with the volume not reaching zero.
- [1.7.5](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v1.7.5.zip): Universal application compiled to run natively on both Apple Silicon and Apple Intel.
- [1.7.4](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v1.7.4.zip): Added support for Doppler Music Player thanks to Ed Wellbrook.
- [1.7.3](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v1.7.3.zip): Made acoustic feedback when changing volume more responsive. Fixed minor bugs. Switch to updates through GitHub repository.
- [1.7.2](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v1.7.2.zip): Fixed appearance of icon according to Monterey MacOS style.
- [1.7.0](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/VolumeControl-v1.7.0.zip): Changed name to Volume Control; compatibility with Big Sur; compiled for universal bundle for Apple M1 and Intel.
- [1.6.8](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.6.8.zip): Fixed a bug when switching appearance to dark mode; improved volume control with apple key modifier.
- [1.6.7](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.6.7.zip): Improved compatibility with Catalina and new Music app.
- [1.6.6](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.6.6.zip): Restored compatibility with MacOS High Sierra and subsequent versions.
- [1.6.5](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.6.5.zip): Fixed a bug to avoid launching Spotify and iTunes at start of the app, if these program are not already running.
- [1.6.4](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.6.4.zip): Fixed crash on start due to failed permissions for AppleEvents.
- [1.6.3](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.6.3.zip): Removed codesigning that was causing the app to crash when starting.
- [1.6.2](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.6.2.zip): Fixed bug preventing Spotify's volume to be controlled.
- [1.6.1](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.6.1.zip): Improved visualization of volume status using even marks.
- [1.6.0](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.6.0.zip): Able to control Spotify, iTunes, and main volume.
- [1.5.3](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.5.3.zip): Made use of Mojave's native heads-up display to show the volume status.
- [1.5.2](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.5.2.zip): Fixed compatibility with Mojave. Prior versions are no longer supported. Fixed small bug on displaying the volume level when controlling it with the Apple Remote.
- [1.5.1](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.5.1.zip): Added the compatibility with Mac OS X versions greater than OS X 10.7 (Lion).
- [1.5](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.5.zip): Added the possibility to change the increment step on the volume. Backward compatible with Mavericks and Yosemite.
- [1.4.10](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.10.zip): Corrected bug on repositioning the volume indicator on right position.
- [1.4.9](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.9.zip): Started to prepare the transition to Yosemite look.
- [1.4.8](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.8.zip): Updates are now signed with DSA. This improves the security, e.g., preventing man-in-the-middle attacks.
- [1.4.7](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.7.zip): Changed icons and graphics to be compatible with retina display.
- [1.4.6](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.6.zip): Added the option to hide the icon from status bar. The icon reappears temporarily (for 10 seconds) by simply restarting the application. This gives the time to change the hide behavior as desired.
- [1.4.5](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.5.zip): Added the option to enable/disable automatic updates occurring once a week
- [1.4.4](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.4.zip): Corrected two bugs: the focus remains correctly on the selected application after changing the volume; cap lock does not prevent anymore the volume to be changed.
- [1.4.3](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.3.zip): Corrected bug: properly hide transparent panels when animations are completed (thanks to Justin Kerr Sheckler)
- [1.4.2](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.2.zip): Added iTunes icon to volume indicator. Corrected bug when iTunes is busy.
- [1.4.1](https://raw.githubusercontent.com/alberti42/Volume-Control/main/Releases/iTunesVolumeControl-v1.4.1.zip): Added automatic upgrade capability.
- 1.4: Added "mute" control.
- 1.3: Added graphic overlay panel indicating the volume level.
- 1.2: Added options, load at login, use CMD modifier.
- 1.1: Controlling iTunes volume using Apple Remote.
- 1.0: Controlling iTunes volume using keyboard "volume up"/"volume down".

---

> 💡 Found a bug or want to contribute? Open an [issue](https://github.com/alberti42/Volume-Control/issues) or submit a pull request!
