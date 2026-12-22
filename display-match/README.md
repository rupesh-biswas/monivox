# Display Match

A Mac app that keeps a MacBook screen and its external monitors at the same brightness and warmth, and follows the light in the room. Your eyes no longer readjust each time you look at another screen.

- **Auto Brightness for every screen.** It reads the MacBook's own light sensor and sets all connected screens, whether that is one monitor or three.
- **Few, slow changes.** A passing shadow changes nothing. A lamp switched off counts after about 12 seconds, a small drift after a minute. Then all screens fade together.
- **It shows what it found.** For each screen: how it is connected, how it is controlled, what it was set to and what it was before.
- **Auto Set** on each screen detects it again and matches it to the others. The sliders change it by hand, and Auto Brightness learns from that.
- **Your settings come back.** Unplug the monitors, and the MacBook returns to its own settings, macOS auto-brightness and True Tone included. Quit, and every connected monitor returns to its earlier brightness too.

## Install

Needs a MacBook with Apple silicon, macOS 15 or later, and the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/rupesh-biswas/monivox.git
cd monivox/display-match
./install.sh
```

It starts in the background now and at every login. Open the window from Spotlight or from the sun in the menu bar.

Uninstall with `./install.sh uninstall`.

## Match once by eye

Monitors do not report how bright they really are, so the first match is an estimate. Click **Show Test Cards** to put the same white page on every screen, then move the Brightness and Warmth sliders until the pages look alike. Do it once in daylight and once at night: each change is remembered for the light in the room at that moment.

## How each screen is controlled

| Screen | Brightness | Warmth |
|---|---|---|
| MacBook | Backlight | Color table |
| Monitor that answers DDC/CI | Backlight, over DDC/CI | Color table |
| Any other monitor | Color table, so it can only be dimmed | Color table |

The weakest screen sets the limit: the others never outshine it.

## Limits

- With the lid closed the light sensor is covered, so brightness stays where it is.
- Some monitors refuse high brightness, for example until you confirm a power message on them. The app then matches the other screens to what the monitor accepts.
- Two monitors with the same name share one saved setting.
- Do not run it next to another app that changes brightness or color tables, such as f.lux, Lunar or MonitorControl.
- It uses private macOS APIs (`DisplayServices`, `CoreBrightness`, `IOAVService`, the light sensor), which a macOS update can break. Problems show in the window and in `~/Library/Logs/displaymatch.log`.
- Tested on macOS 27.2 with a Dell S2725QC (USB-C, DDC/CI) and an LG W1643 (HDMI, no DDC/CI).

## For developers

```sh
./install.sh build
APP="build/Display Match.app/Contents/MacOS/DisplayMatch"
"$APP" selfcheck      # light curve, waiting times and unit conversions
"$APP" light 20       # the running app pretends the room has 20 lux
"$APP" light off      # back to the real sensor
```

`engine.m` does the work, `window.swift` is the window, `app.swift` the app around it. `ddc.m` is a small helper that talks to one monitor over DDC/CI.
