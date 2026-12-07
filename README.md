<p align="center">
  <img src="docs/icon.png" width="160" alt="XliteMouseControl icon">
</p>

<h1 align="center">XliteMouseControl</h1>

<p align="center">
  Battery, DPI, buttons, macros and LED of Pulsar Fusion mice (tested on the Xlite v4 Wireless) from the macOS menu bar. A Pulsar Fusion alternative for Mac.
</p>

<p align="center">
  <a href="https://github.com/AnyByte/XliteMouseControl/releases/latest"><img src="https://img.shields.io/github/v/release/AnyByte/XliteMouseControl?label=release&color=0a84ff" alt="Latest release"></a>
  <a href="https://github.com/AnyByte/XliteMouseControl/actions/workflows/release.yml"><img src="https://img.shields.io/github/actions/workflow/status/AnyByte/XliteMouseControl/release.yml?label=build" alt="Build"></a>
  <a href="https://github.com/AnyByte/XliteMouseControl/releases"><img src="https://img.shields.io/github/downloads/AnyByte/XliteMouseControl/total?color=34c759" alt="Downloads"></a>
  <img src="https://img.shields.io/badge/macOS-12%2B-000000?logo=apple&logoColor=white" alt="macOS 12+">
  <img src="https://img.shields.io/badge/Apple%20Silicon%20%2B%20Intel-universal-555555" alt="Universal binary">
  <img src="https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white" alt="Swift">
</p>

---

XliteMouseControl is a small menu bar app for **Pulsar Fusion mice**: it recognises the 11 models Pulsar Fusion 1.0.5.4
lists, on their USB cable or behind the 1K dongle (`3710:5402`) and the 8K dongles (`3710:5403`, `3710:5404`). It shows the
charge next to a mouse icon and lets you change the mouse settings without the vendor software.

> [!IMPORTANT]
> Only the **Pulsar Xlite v4 Wireless** (on the 1K dongle or its cable) is tested. The other ten models use the same
> commands as Fusion but are **experimental**: the app shows them read-only until you press "I understand the risks,
> allow changes" in the settings window banner. Before the first change it saves your current settings (once per mouse,
> the first copy is kept), and "Restore saved settings" in the top bar puts back whatever differs from it, checks the
> result and then drops the copy. Macros stay view-only on those mice. Their LED brightness and colour-by-charge choices
> are remembered per mouse and are never applied automatically until you set them for that mouse.

| Model | Cable | Dongles | Status |
|---|---|---|---|
| Pulsar Xlite v4 | `3401` | `5402`, `5403` | tested |
| Pulsar X2 V3 | `3402` | `5402`, `5403` | experimental |
| Pulsar X2H V3 | `3403` | `5402`, `5403` | experimental |
| Pulsar X2A V3 (right side buttons) | `3404` | `5402`, `5403` | experimental |
| Pulsar X3 | `3409` | `5402`, `5403` | experimental |
| Pulsar X3 LHD | `3410` | `5402`, `5403` | experimental |
| Pulsar Feinmann F01 | `3413` | `5402`, `5403`, `5404` | experimental |
| Pulsar Xlite V3 Wired | `1401` | none (wired only, no battery) | experimental |
| Pulsar X2 V2 Wired | `1402` | none (wired only, no battery) | experimental |
| Pulsar X2H Wired | `1403` | none (wired only, no battery) | experimental |
| Pulsar X2A Wired (right side buttons) | `1404` | none (wired only, no battery) | experimental |

The 8K dongles unlock polling rates up to 8000 Hz; `5403` also has a status LED setting. The CrazyLight, signature and
collab mice (Pulsar software v1.32) speak another protocol and are not supported: use Pulsar's software for them.
The consent for experimental mice is a global setting of the app; to take it back run
`defaults delete org.anybyte.xlite-mouse-control allowUntestedMice`.

**Reporting a mouse:** menu bar menu, **About XliteMouseControl**, then **Copy diagnostics** (or **Report an issue**, which
copies the same text and opens the issues page: paste it into the issue). The text holds the app and macOS versions, the connection, the mouse model, its firmware and settings
as the app reads them, and the end of the log; no serial number.

<p align="center">
  <img src="docs/menubar.png" width="405" alt="Menu bar: the mouse icon with its charge, 91%">
</p>

<p align="center">
  <img src="docs/menu.png" width="302" alt="XliteMouseControl menu: battery, signal, profile, DPI and LED">
</p>

<p align="center">
  <img src="docs/window.png" width="760" alt="Settings window: profiles, button bindings, DPI steps, global settings and LED">
</p>

<p align="center">
  <img src="docs/macros.png" width="376" alt="Macros sheet: the mouse's macros with Edit and Delete">
  <img src="docs/macro-editor.png" width="376" alt="Macro editor: steps, delays, repeat selection and Save to mouse">
</p>

## ✨ Features

| | |
|---|---|
| 🔋 **Battery in the menu bar** | Charge level with a charging mark. The icon appears only while the mouse is reachable (dongle plugged in and mouse awake, or mouse on the USB cable). |
| 📶 **Live signal quality** | Link quality in the menu, updated every second while the menu is open. |
| 🪟 **Settings window** | **Settings…** (⌘,) opens a Liquid Glass window with all the mouse's profiles (as many as the mouse reports): pick a profile, make it active, and edit it without the vendor software. Every change is read back and verified. |
| 🖱️ **Buttons** | Remap the wheel click, both side buttons and the DPI button per profile: mouse buttons, back/forward, double-click, scroll up/down, DPI cycle/up/down, Profile+/Profile− (next/previous, wraps around), media keys, a keyboard shortcut recorded from the keyboard, or off. Buttons can run macros (repeat while held, toggle repeat, or run N times); bindings made in the vendor software are shown by name and kept. |
| 🎬 **Macros** | **Macros…** in the window's top bar lists the mouse's on-mouse macros and creates, edits and deletes them by hand, no recording: key presses (with modifiers), mouse clicks, scroll steps and delays (0-65535 ms), up to 1000 steps and a 25-character name, byte-compatible with Pulsar Fusion. Every save is read back and compared. An edit is written as a new copy first; only after it reads back do the buttons that used the macro move to it (on all profiles) and the old copy go, so a failed save normally leaves the macro and its buttons as they were (if the mouse drops out halfway through, the app says what was left: a spare copy to delete, or both versions on the buttons). Deleting a macro resets the buttons that used it on all profiles. |
| 🎯 **DPI steps and lift-off** | One to six DPI steps per profile with the active one marked, and the lift-off distance. |
| ⚙️ **All profiles** | Polling rate, motion sync, angle snapping, ripple control, debounce, sleep timer, power-saving threshold. |
| 💡 **Side LED** | Off, steady or breathing, brightness down to barely visible, and an optional mode where the LED colour shows the charge from red to green. The mouse resets brightness after every sleep; the app puts yours back as soon as it wakes up. |
| ⚡ **Quick settings in the menu** | Profile, DPI and LED effect/brightness right in the menu bar menu, next to the battery and signal quality. |
| 🌍 **8 languages** | English, 简体中文, 日本語, 한국어, Français, Español, Deutsch and Русский, the languages Pulsar Fusion offers. Follows the system language by default; switch it in the menu under Language. |
| ⌨️ **CLI** | `--once`, `--settings`, `--profiles`, `--macros`, `--diagnostics` and `--set key=value` for scripts and debugging. |

## 📦 Install

1. Download `XliteMouseControl-<version>.zip` from the
   [latest release](https://github.com/AnyByte/XliteMouseControl/releases/latest).
2. Unzip it and move `XliteMouseControl.app` to `/Applications`.
3. The app is not notarized, so remove the quarantine flag once before the first launch:

   ```sh
   xattr -dr com.apple.quarantine /Applications/XliteMouseControl.app
   ```

4. To start it at login, add it in **System Settings → General → Login Items**.

> [!NOTE]
> Up to v1.2.0 the app was called **XliteBattery**. XliteMouseControl takes over its settings and
> quits it on launch; delete the old app and its login item, and grant Input Monitoring again.

> [!NOTE]
> On the first launch macOS asks for **Input Monitoring**: the dongle sends link and signal
> events through its input interface. Battery and settings work without it; signal quality
> and instant wake/sleep detection need it.

## 🛠️ Build from source

Needs the Xcode command line tools (`xcode-select --install`).

```sh
./build.sh      # build.noindex/XliteMouseControl.app, universal arm64 + x86_64
./install.sh    # build, copy to ~/Applications, start at login via a LaunchAgent
```

The code is in `Sources/` (menu bar app and settings windows in `Sources/UI/`), the translations in `Resources/<lang>.lproj/Localizable.strings`
and `scripts/check-strings.py`, which `build.sh` runs before compiling: it fails the build when a translation is missing,
unused or has other `%@` placeholders than its English text.

The icon is an Icon Composer file (`icon/AppIcon.icon`); `icon/compile.sh` compiles it
with Xcode 26+ and the output is committed, so builds do not need a new Xcode.

## 🧪 Tests

```sh
scripts/test.sh                      # self-tests without a mouse: macro codec, model table and write gate, restore, languages
scripts/hardware-test.sh baseline    # Xlite v4 only: save the mouse's settings with a known-good build
scripts/hardware-test.sh check       # read them back, run the write tests on profile 5, compare at the end
```

GitHub Actions builds the app and runs `scripts/test.sh` on every push to `main` and every pull request. The
hardware test needs a real Pulsar Xlite v4: it writes a test macro and the lift-off distance of profile 5 and puts
both back, so keep nothing you care about on profile 5.

## 🌐 Translations

English and Russian are written by hand. The other six (简体中文, 日本語, 한국어, Français, Español, Deutsch) are machine
translations, not made by native speakers, that use Pulsar Fusion's own terms for the mouse settings, so
they may read oddly in places. Korean and Japanese in particular would benefit from a native speaker's pass. Corrections
are welcome as pull requests to `Resources/<lang>.lproj/Localizable.strings`: the English text is the key, and the
build checks the keys and placeholders.

## ⌨️ Command line

The command line is for scripts and bug reports, so its output (and `--diagnostics` and the log) is always English, whatever the app's language is.

```sh
XliteMouseControl.app/Contents/MacOS/XliteMouseControl --once            # battery level
XliteMouseControl.app/Contents/MacOS/XliteMouseControl --settings        # dump all settings
XliteMouseControl.app/Contents/MacOS/XliteMouseControl --set dpi=1600    # write and verify
```

Keys for `--set`: `dpi`, `polling` (125-1000 Hz; 2000, 4000 and 8000 Hz on the 8K dongles), `lod`, `angle_snap`, `ripple`, `motion_sync`,
`debounce`, `sleep`, `low_power`, `led`, `led_brightness`, `led_charge`, `active_profile`,
`dongle_led` (`1` connection status, `2` battery warning only; 5403 dongle), `steps` (`active:dpi,dpi,...`) and `button` (`id,type,a1,a2` in hex; type 04, run a macro N times, adds the count: `id,04,lo,hi,count`). Add `--profile N` to
write per-profile settings (buttons, DPI steps, lift-off, LED) to another profile;
`--profiles` dumps all profiles. `--restore [--profile N]` writes back what differs from the saved baseline of the connected
mouse (the first snapshot taken before its first change; a full restore that checks out deletes it), `--diagnostics` prints the report for an issue, `--model-selftest` checks the model table and the write gate, and `--l10n-selftest` the language tables.

## 🚀 Releases

Pushing a tag `v*` runs the GitHub Actions workflow, which builds the universal app and
attaches the zip to a new release:

```sh
git tag v1.2.3 && git push origin v1.2.3
```

## 🔌 Protocol

The dongle speaks the Fusion2/Sonix protocol: 64-byte feature reports without a report ID
on USB interface 3. Every Fusion model uses the same frames; behind a dongle, `01/84` names the mouse (its cable PID).
The mouse on its cable answers the same frames on its own interface 3;
while it is wired the app talks to it directly, since the dongle has no radio link then. The register map comes from
[pulsar-mouse-linux](https://github.com/packerlschupfer/pulsar-mouse-linux) and
[mousectl](https://github.com/D3m0nZOnFire/mousectl).

> [!WARNING]
> Do not send other vendors' frames to the dongle: the 17-byte X2 V2 protocol locks it up
> until it is replugged.

---

<p align="center"><sub>Not affiliated with Pulsar Gaming Gears.</sub></p>
