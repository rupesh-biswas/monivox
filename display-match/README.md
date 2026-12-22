# displaymatch

Makes a MacBook screen and external monitors look alike, so your eyes do not readjust between them.

- **External screen connected:** auto-brightness and True Tone turn off, and your saved brightness and warmth apply to every screen.
- **MacBook alone:** your normal settings come back.
- **Tuning by eye:** `displaymatch tune` shows a white card on every screen with Dimmer, Brighter, Warmer and Cooler buttons. Each click saves.

## Install

Needs an Apple Silicon MacBook and the Xcode Command Line Tools.

```sh
./install.sh
displaymatch tune
```

Remove it with `./install.sh uninstall`.

## How each screen is controlled

| Screen | Brightness | Warmth |
|---|---|---|
| MacBook | Backlight | Software (gamma table) |
| Monitor with DDC/CI | Backlight, over DDC/CI | Software |
| Monitor without DDC/CI | Software: can only dim | Software |

## Limits

- There is no light sensor: you judge the match.
- Two monitors with the same name share one saved setting.
- It uses private macOS APIs (`DisplayServices`, `CoreBrightness`, `IOAVService`), which a macOS update can break. Failures go to `~/Library/Logs/displaymatch.log`.
- Tested on macOS 27.2 with a Dell S2725QC (DDC/CI) and an LG W1643 (no DDC/CI reply).
