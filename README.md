# Monivox

Volume keys for your monitor's speakers on Apple Silicon Macs.

When a Mac sends sound to a monitor over USB-C, DisplayPort or HDMI, macOS greys out the volume slider and the volume keys do nothing: the Mac sends fixed-level digital audio and expects the monitor to set the volume. Monivox sets the monitor's own speaker volume over DDC/CI, so the keys work again.

- **Volume up, down and mute keys** adjust the monitor whenever a monitor is the sound output.
- **Everything else is untouched.** With MacBook speakers, headphones or AirPods as the output, the keys behave as usual.
- **On-screen level** in the macOS style: a glass capsule at the top right, under the menu bar, on the screen with the pointer. It never takes focus, follows Reduce Motion and Reduce Transparency, and announces the level to VoiceOver.
- **Command line:** `monivox`, `monivox 40`, `monivox +5`, `monivox -5`.
- One small native binary (Objective-C, Apple frameworks only). No dependencies, no network, no Dock icon.

## Install

Needs an Apple Silicon Mac and the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/rupesh-biswas/monivox.git
cd monivox
./install.sh
```

Then turn on **Monivox** in System Settings > Privacy & Security > Accessibility. The keys work right away and Monivox starts at every login.

Uninstall with `./install.sh uninstall`.

## Why Accessibility

Monivox has to catch the volume keys before macOS does, which macOS only allows for apps with the Accessibility permission. It subscribes only to media-key events (volume, mute, play and the like), never to ordinary keystrokes, and passes everything except the three volume keys straight through.

macOS ties the permission to the app's signature. With the default ad-hoc signature every rebuild is a new app, so `./install.sh` clears the old entry and you turn it on once more. To keep the permission across rebuilds, run `./install.sh make-cert` once: it creates a self-signed "Monivox Local Signing" certificate in your login keychain, and later installs sign with it. `SIGN_IDENTITY` picks any other identity.

## Also here: Display Match

[`display-match/`](display-match/README.md) is a separate app that keeps a MacBook screen and its external monitors at the same brightness and warmth, and follows the light in the room.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `no valid DDC reply` | Turn on DDC/CI in the monitor's on-screen menu. |
| `no DDC connection` | Some built-in HDMI ports on Apple Silicon Macs block DDC; use USB-C or DisplayPort. Docks and adapters can block it too. |
| `reports speaker volume as unsupported` | The monitor does not expose speaker volume (VCP 0x62) over DDC. |
| Keys do nothing | Check `~/Library/Logs/monivox.log`; it says when it is still waiting for the permission. |

## How it works

- macOS exposes no volume control for DisplayPort and HDMI audio devices, so the slider is disabled.
- Monivox finds the monitor that is the current sound output, matching the Core Audio device name to the display's EDID name.
- It reads and writes VCP code 0x62 (speaker volume) over DDC/CI through `IOAVService`, a private Apple Silicon API. Every write is read back before it counts.
- A login agent (`~/Library/LaunchAgents/io.github.rupesh-biswas.monivox.plist`) runs `monivox --keys`, which listens for the media keys with an event tap.

The private API can change with a macOS update. Tested on macOS 27.2 with a Dell S2725QC over USB-C.

## Credits

The DDC/CI framing follows [m1ddc](https://github.com/waydabber/m1ddc). [MonitorControl](https://github.com/MonitorControl/MonitorControl) does this and more if you want a full app.

## License

[MIT](LICENSE)
