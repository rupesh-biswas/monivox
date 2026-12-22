# Display Match

A Mac app that keeps a MacBook screen and its external monitors at the same brightness and warmth, and follows the light in the room. Your eyes no longer readjust each time you look at another screen.

- **Auto Brightness for every screen.** It reads the MacBook's own light sensor and sets all connected screens, whether that is one monitor or three.
- **One button for all of it.** **Auto Set All Screens** detects every screen again, finds the best match for the light in the room and undoes changes made by hand. Each screen also has its own **Auto Set**.
- **Few, slow changes.** A passing shadow changes nothing. A lamp switched off counts after about 12 seconds, a small drift after a minute. Then all screens fade together.
- **It shows what it found.** For each screen: how it is connected, its highest resolution (4K, 5K, 8K and so on) and whether that is in use, how it is controlled, what it was set to and what it was before.
- **Arrange the screens.** Drag a screen in the window to where it stands on your desk. This is the arrangement from Display Settings, so it stays after you quit.
- **More options when you want them.** The sliders change a screen by hand, and Auto Brightness learns from that. For the rest, see below.
- **Your settings come back.** Unplug the monitors, and the MacBook returns to its own settings, macOS auto-brightness and True Tone included. Quit, and every connected monitor returns to its earlier brightness too.

## Install

Needs a MacBook with Apple silicon, macOS 15 or later, and the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/rupesh-biswas/monivox.git
cd monivox/display-match
./install.sh
```

It starts in the background now and at every login. Open the window from Spotlight or from the sun in the menu bar.

Uninstall with `./install.sh uninstall`. If you changed anything under Monitor Settings, click **Auto Set All Screens** first: the monitor keeps those changes otherwise.

## Match once by eye

Monitors do not report how bright they really are, so the first match is an estimate. Click **Show Test Cards** to put the same white page on every screen, then move the Brightness and Warmth sliders until the pages look alike. Do it once in daylight and once at night: each change is remembered for the light in the room at that moment.

## How each screen is controlled

| Screen | Brightness | Warmth | More options |
|---|---|---|---|
| MacBook | Backlight | Color table | True Tone |
| Monitor that answers DDC/CI | Backlight, over DDC/CI | Color table | Monitor Settings |
| Any other monitor | Color table, so it can only be dimmed | Color table | None |

The weakest screen sets the limit: the others never outshine it.

- **Monitor Settings** offers what the monitor itself lists: picture mode, color, red, green, blue, contrast and sharpness. The app reads each value back, shows what it was before, and matches the brightness again if a picture mode changed it. The monitor stores these itself, so they stay after you quit, until Auto Set puts them back.
- **Follow light changes** makes Auto Brightness react slowly, normally or quickly.
- **True Tone** is off while matching, because the other screens cannot follow it. Switch it on if you prefer it to the match.
- Resolution, refresh rate, the main screen, mirroring, color profile and Night Shift stay in macOS. **Open Display Settings** takes you there.
- The app never changes a monitor's input, power or volume. For volume there is [Monivox](../README.md).

## A monitor that stops at about 75%

Some monitors refuse to go brighter when a computer asks. A Dell S2725QC stops at 75%. The likely reason is in its manual: the first time the brightness goes above the default level, the monitor asks whether to use more power, with "No" preselected. EU rules ask for such a question (Regulation (EU) 2019/2021, Annex II). An app cannot answer it.

Raise the brightness once with the monitor's own buttons, choose "Yes", then click **Auto Set**. The manual says the question does not come back the next time. Until then the app matches the other screens to what the monitor accepts.

## Limits

- With the lid closed the light sensor is covered, so brightness stays where it is.
- Two monitors with the same name share one saved setting.
- Do not run it next to another app that changes brightness or color tables, such as f.lux, Lunar or MonitorControl.
- It uses private macOS APIs (`DisplayServices`, `CoreBrightness`, `IOAVService`, the light sensor), which a macOS update can break. Problems show in the window and in `~/Library/Logs/displaymatch.log`.
- Tested on macOS 27.2 with a Dell S2725QC (USB-C, DDC/CI) and an LG W1643 (HDMI, no DDC/CI).

## For developers

```sh
./install.sh build
APP="build/Display Match.app/Contents/MacOS/DisplayMatch"
"$APP" selfcheck      # light curve, waiting times, arranging and unit conversions
"$APP" light 20       # the running app pretends the room has 20 lux
"$APP" light off      # back to the real sensor
```

`engine.m` does the work, `window.swift` is the window, `app.swift` the app around it. `ddc.m` is a small helper that talks to one monitor over DDC/CI.
