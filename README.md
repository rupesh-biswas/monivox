# <img src="docs/icon.png" width="44" align="absmiddle" alt=""> MoniVox

**External monitor and volume control for Mac, with buttons for a Logitech MX Master 3S.**

It keeps a MacBook and its monitors equally bright, and follows the light in the room. Your eyes no longer readjust each time you look at another screen. It also chooses the speakers and the microphone, and gives monitor speakers the volume control that macOS leaves out.

## Install

Copy this line, paste it into Terminal and press Return:

```sh
/bin/zsh -c "$(curl -fsSL https://raw.githubusercontent.com/rupesh-biswas/monivox/main/install.sh)"
```

MoniVox opens, and from then on it starts at every login. You find it in Spotlight and behind the two screens in the menu bar.

- **It needs** a Mac with Apple silicon and macOS 26 or later.
- **[The script](install.sh)** downloads the app that GitHub built from this source, checks its signature and puts it into your home folder.
- **To update,** choose **Check for Updates…** in its menu. Or switch on **Update automatically** in the General tab: MoniVox then looks for a new version once a day, soon after the screens go off, and installs it. The install line works too, and version 0.4 needs it once.
- **It uses the internet** only for these updates. It sends nothing about you or your Mac, but as with any website, GitHub sees your internet address.
- **From version 0.1 or the `displaymatch` tool:** the same line replaces them and leaves the volume keys on. The app matches your screens anew.

To remove it, open the lid, connect your monitors and choose **Default**, which gives every screen its earlier settings back. Then run this. Your match and the log stay in your Library folder, so a later install starts at Default until you choose another button.

```sh
/bin/zsh -c "$(curl -fsSL https://raw.githubusercontent.com/rupesh-biswas/monivox/main/install.sh)" - uninstall
```

## Screens

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screens-dark.png">
  <img src="docs/screens-light.png" width="800" alt="The Screens tab. 1: three buttons for all screens: Auto Set, Best View and Default. 2: Auto Brightness follows the light in the room with this Mac's light sensor. 3: a map shows the screens it found, and dragging one rearranges them.">
</picture>

- **Three buttons for all screens,** in the window and in the menu bar:

  | Button | What every screen does |
  |---|---|
  | **Auto Set** | Easy on the eyes: all equally bright, matched to the light in the room |
  | **Best View** | Each on its own: as bright as it can be in this room, in its own colors. In a lit room that is its maximum, in the dark a comfortable level |
  | **Default** | The settings from before MoniVox: brightness, color, True Tone, macOS auto-brightness and Monitor Settings |

  Your choice stays until you change it, also after a restart. Auto Set and Best View each remember the changes you make by hand. Choose the same button again to undo them.
- **Auto Brightness for every screen,** matched or each at its best, whether that is one monitor or three. It reads the MacBook's own light sensor.
- **Few, slow changes.** A passing shadow changes nothing. A lamp switched off counts after about 12 seconds, a small drift after a minute. Then all screens fade together.
- **Arrange the screens.** Drag a screen to where it stands on your desk. This is the arrangement from Display Settings, so it stays after you quit.
- **Your settings come back.** Unplug the monitors, and the MacBook returns to its own settings, macOS auto-brightness and True Tone included. Quit, and every connected monitor returns to its earlier brightness too. Open the lid before you quit, because a closed MacBook's screen cannot be set.

### Each screen on its own

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/monitor-dark.png">
  <img src="docs/monitor-light.png" width="800" alt="One monitor in the Screens tab. 1: how it is connected and whether its backlight can be controlled. 2: its highest resolution, what was set and what it was before. 3: the monitor's own menu, with only the settings it really offers.">
</picture>

- **What it found and what it did:** the connection, the highest resolution (4K, 5K, 8K and so on) and whether that is in use, the brightness it set and the one before.
- **Your taste counts.** Move Brightness, and Auto Brightness learns it for this light. In Best View only that screen changes, and so do the brightness keys: they move the MacBook alone. Warmth stays where you put it, day and night.
- **Monitor Settings** offers what the monitor itself lists: picture mode, color, red, green, blue, contrast and sharpness. The app reads each value back, and matches the brightness again if a picture mode changed it.
- **Auto Set** next to a screen returns that one to the best match, **Best View** to its best.

### Match once by eye

Monitors do not report how bright they really are, so the first match is an estimate. Click **Show Test Cards** to put the same white page on every screen, then move the Brightness and Warmth sliders until the pages look alike. Do it in daylight, then adjust only the brightness once more at night: it is remembered for the light in the room at that moment.

## Sound

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/sound-dark.png">
  <img src="docs/sound-light.png" width="800" alt="The Sound tab. 1: choose the speakers, monitors included. 2: the volume of a monitor's speakers, sent over the display cable. 3: choose the microphone, set its volume or mute it. 4: the volume keys also work while a monitor plays the sound.">
</picture>

- **Choose the speakers and the microphone** in the window or in the menu bar, which names the ones in use. Both list the same devices as macOS, monitors included.
- **Volume for monitor speakers.** macOS greys out the volume while a monitor plays the sound. MoniVox sets the monitor's own speaker volume over the display cable.
- **Volume keys.** Switch on **Volume Keys for Monitors**, and volume up, down and mute work there too. With MacBook speakers, headphones or AirPods as the output, the keys behave as usual.
- **On-screen level** in the macOS style: a glass capsule with the percentage at the top right, under the menu bar, on the screen with the pointer. It never takes focus, follows Reduce Motion and Reduce Transparency, and announces the level to VoiceOver.
- **Command line:** `~/.local/bin/monivox` shows the monitor's volume. Add `40`, `+5` or `-5` to change it.

### Why Accessibility

The volume keys need this permission, and mouse buttons that press keys for you. MoniVox has to catch the volume keys before macOS does, which macOS allows only for apps that are switched on in System Settings > Privacy & Security > Accessibility. It subscribes only to media-key events (volume, mute, play and the like), never to ordinary keystrokes, and passes everything except the three volume keys straight through.

**Switch Volume Keys for Monitors off before you take this permission away.** Developers [report](https://developer.apple.com/forums/thread/844416) that macOS can freeze keyboard and mouse when an app loses it while listening. MoniVox checks every two seconds and then stops listening, but that is not tested against the real freeze.

macOS ties the permission to the app's signature. Every release has the same one, so an update keeps the permission. An app you build yourself does not: the installer then clears the old entry, macOS asks again, and you switch it on once more.

## Mouse

For a Logitech MX Master 3S connected by Bluetooth. It works without Logi Options+, which has to be quit first because it uses the same buttons.

- **See the mouse:** battery, firmware and which of its three paired computers is in use.
- **Change what the mouse keeps itself:** pointer speed, whether the wheel clicks or spins freely, and the direction of both wheels. MoniVox shows what the mouse reports back, never what it only asked for.
- **Give its buttons actions:** switch on **Mouse Buttons** and choose one for each:

  | Button | Default | Your choice |
  |---|---|---|
  | Thumb button, click | Mission Control | Any action |
  | Thumb button, hold and move up or down | Mission Control, App Exposé | Any action |
  | Thumb button, hold and move left or right | The desktop on the right or left | Any action |
  | Back, forward, wheel click, button behind the wheel | As usual | Any action |

- **Drag the screen to the next desktop:** hold the thumb button and move left or right, and the screen follows your hand, as on a trackpad. This needs Accessibility; the other defaults work without. On macOS 26 the desktop changes in one step instead.
- **Everything stays on this Mac.** No account, no usage data, no cloud copy of your settings.

## Keyboard

- **Screenshots to the clipboard.** Switch on **Copy screenshots to the clipboard**, and the screenshot key of your keyboard and Shift-Command-4 copy the area you select, ready to paste, instead of saving a file on the Desktop. It is macOS's own setting (Shift-Command-5 > Options), so it covers every keyboard and Shift-Command-3 too, and it stays after you quit or remove MoniVox. Switched off, your earlier choice comes back.
- **See each keyboard,** whether it is on Bluetooth or USB, and its battery. This updates by itself. The menu in the menu bar shows the batteries of your keyboard and mouse too, a few minutes old at most. MoniVox says when macOS counts one as low, and when a Bluetooth keyboard charges on this Mac's USB. At another charger macOS may not know it. A charging mouse shows in the Mouse tab.
- **No permission needed.** MoniVox never sees what you type here.

### Which permission for what

| You use | Permission in Privacy & Security |
|---|---|
| Screens, speakers, microphone, Keyboard tab | None |
| The Mouse tab, and buttons for Mission Control, App Exposé, Show Desktop, Apps or the wheel | Input Monitoring |
| Buttons that press keys, such as Copy, Back, a desktop or a media key | Accessibility |
| Volume Keys for Monitors | Accessibility |

Newer versions of macOS call Accessibility **System & App Protection Override** and warn that it gives full control. macOS offers nothing smaller for pressing a key. MoniVox reads only the mouse through Input Monitoring, never the keyboard.

## What works with which screen

| Screen | Brightness | Warmth | More |
|---|---|---|---|
| MacBook | Backlight | Yes | True Tone |
| Monitor that answers DDC/CI | Backlight | Yes | Monitor Settings, volume |
| Any other monitor | Picture, so it can only be dimmed | Yes | |

DDC/CI is how a computer talks to a monitor over the display cable. Most monitors have a switch for it in their own menu.

- With Auto Set the weakest screen sets the limit, so the others do not outshine it. You can still raise one screen yourself, or choose Best View.
- True Tone is off with Auto Set, because the other screens cannot follow it. Switch it on if you prefer it to the match. In Best View the MacBook keeps the True Tone setting it had.
- The app never changes a monitor's input or power. Resolution, refresh rate, the main screen, mirroring, color profile and Night Shift stay in Display Settings.

## When something does not work

| What you see | What helps |
|---|---|
| A monitor can only be dimmed, or shows no volume | Turn on DDC/CI in the monitor's own menu. Some docks, adapters and built-in HDMI ports block it, so try USB-C or DisplayPort. |
| The volume keys do nothing on a monitor | Switch on **Volume Keys for Monitors** in the Sound tab and allow MoniVox in Accessibility settings. |
| They still do nothing, although MoniVox is allowed there | That entry belongs to an earlier copy. Switch the keys off, remove MoniVox from the list with the minus button, then switch the keys on again. |
| A monitor stops at about 75% | See the next section. |
| An update fails | MoniVox says why. Run the install line again, which does the same from Terminal. |
| Zoom keeps its own microphone | Apps with their own sound settings keep the device chosen there. |
| A mouse button does nothing | Quit Logi Options+, then switch **Mouse Buttons** off and on. If the mouse itself seems stuck, switch it off and on. |
| Anything else | `~/Library/Logs/MoniVox.log` says what the app tried. |

### A monitor that stops at about 75%

Some monitors refuse to go brighter when a computer asks. A Dell S2725QC stops at 75%. The likely reason is in its manual: the first time the brightness goes above the default level, the monitor asks whether to use more power, with "No" preselected. EU rules ask for such a question (Regulation (EU) 2019/2021, Annex II). An app cannot answer it.

Raise the brightness once with the monitor's own buttons, choose "Yes", then click **Auto Set** or **Best View** next to that monitor. The manual says the question does not come back the next time. Until then the app matches the other screens to what the monitor accepts.

## Limits

- Auto Brightness needs a MacBook's light sensor. With the lid closed the sensor is covered, so the brightness stays where it is.
- Two monitors of the same model look alike over the cable. The app never sends a command that could reach the wrong one: it only dims their picture, both share one saved setting, and their volume stays in their own menus. Not tested with two real ones.
- Do not run it next to another app that changes brightness or colors, such as f.lux, Lunar or MonitorControl.
- It uses private macOS interfaces (`DisplayServices`, `CoreBrightness`, `IOAVService`, the light sensor, a call to the Dock for Mission Control), which a macOS update can break.
- The Mouse tab knows only the MX Master 3S on Bluetooth, not through a USB receiver. Actions that press keys use their places on a US keyboard.
- Tested on macOS 27.2 with a Dell S2725QC (USB-C, DDC/CI) and an LG W1643 (HDMI, no DDC/CI).

## For developers

Swift, Objective-C and Apple's frameworks, no dependencies. Building needs Apple's Command Line Tools for macOS 26 or later.

```sh
git clone https://github.com/rupesh-biswas/monivox.git
cd monivox
./install.sh build    # build/MoniVox.app; without "build" it also installs
APP=build/MoniVox.app/Contents/MacOS/MoniVox
$APP selfcheck        # light curve, waiting times, arranging, units and the macOS interfaces
$APP light 20         # the running app pretends the room has 20 lux
$APP light off        # back to the real sensor
$APP update           # the running app installs the newest version
```

| File in `src/` | What it does |
|---|---|
| `engine.m` | Screens: detecting, matching, fading, remembering, giving back |
| `sound.m` | Speakers, microphones and volume |
| `ddc.h`, `ddc.m` | Talking to a monitor over DDC/CI; every write is read back before it counts |
| `volume-keys.m` | The volume keys, the on-screen level and the `monivox` command |
| `mouse.m` | The mouse: its settings, its buttons and what they do |
| `app.swift`, `window.swift`, `sound.swift`, `mouse.swift`, `keyboard.swift` | The window and the menu bar |
| `updates.swift` | Newer versions; the app carries a copy of `install.sh`, which finds and installs them |

**To release,** raise the version in `src/Info.plist` and merge. GitHub [builds and signs the app](.github/workflows/build.yml), installs, updates and removes it on a fresh Mac, then publishes it. The signing key exists only as a secret of this repository.

## Credits

The DDC/CI framing follows [m1ddc](https://github.com/waydabber/m1ddc). [MonitorControl](https://github.com/MonitorControl/MonitorControl) is an established app for the brightness and volume of monitors. How an MX Master 3S talks over Bluetooth is described by [lazy-mouse](https://github.com/RRY/lazy-mouse) and [Mouser](https://github.com/TomBadash/Mouser). How macOS 27 expects a desktop swipe comes from [WhichSpace](https://github.com/gechr/WhichSpace) (MIT).

## License

[MIT](LICENSE)
