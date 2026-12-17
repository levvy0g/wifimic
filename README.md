<p align="center"><img src="assets/voice.svg" height="56" alt="Audio waveform"></p>

# wifimic

Use your iPhone or Android phone as a wireless microphone for your Mac. The phone streams over your Wi-Fi to a Mac input device called **AirMic**, which works in any app that lets you pick a microphone: Zoom, Discord, OBS, QuickTime, GarageBand, dictation. No app on the phone, no cables, no account.

## Install

1. Download **[AirMic-Installer.pkg](https://github.com/levvy0g/wifimic/releases/latest/download/AirMic-Installer.pkg)** from the [latest release](https://github.com/levvy0g/wifimic/releases/latest).
2. Open it. The installer is not signed with an Apple Developer ID yet, so macOS stops it the first time:
   - macOS 15: close the warning, then **System Settings > Privacy & Security > Open Anyway**.
   - macOS 13 and 14: Control-click the file, choose **Open**, then **Open**.
3. Click through the installer and enter your Mac password. Sound on the Mac stops for about a second near the end while the audio system loads the AirMic device.

A white microphone appears in the menu bar and its panel opens with a QR code.

## Use

1. Scan the QR code with the phone camera and open the link.
2. Tap **START** and allow the microphone.
3. Tap again to go **LIVE**. The menu bar icon gets a red dot while you are live.

While the phone is connected, AirMic switches the Mac's input to itself and switches back to your previous input when the phone leaves. You can turn that off in the panel. The phone page has two modes: Toggle (tap for live or mute) and Push-to-Talk (hold to talk), plus a gain control.

Keep the phone screen on while you talk: phones pause the microphone in background tabs.

## Requirements

- Mac with macOS 13 or later, Intel or Apple silicon
- iPhone (Safari) or Android (Chrome, Firefox, Samsung Internet)
- Phone and Mac on the same Wi-Fi network, and an internet connection for pairing

Guest, hotel and some office networks block devices from talking to each other. AirMic pairs there but no audio arrives.

## How it works

The phone page sends Opus audio to the Mac over WebRTC, directly across your network. A small helper inside the Mac app decodes it, smooths out Wi-Fi timing with a 40 ms jitter buffer, and writes it into the AirMic audio driver, which presents it to macOS as a microphone. End-to-end delay is roughly 60 to 90 ms.

The page is hosted on Cloudflare, so the phone gets a normal HTTPS page with no certificate warning. Cloudflare only relays the short pairing messages, and those are encrypted with a key that sits in the part of the QR link the browser never sends to a server. The audio itself never leaves your network.

Anyone who has your QR link can send audio to your Mac. **Settings > New pairing code** in the panel makes every old link stop working.

## Uninstall

```bash
sudo /Applications/AirMic.app/Contents/Resources/uninstall.sh
```

## Build it yourself

The driver is C, the audio helper is Go with libopus, the menu bar app is Swift, and the pairing relay runs on Cloudflare's free plan. Only the Xcode Command Line Tools and Go are needed. See [docs/DEPLOY.md](docs/DEPLOY.md) for building the installer, hosting your own relay, and signing with a Developer ID.

```
driver/      CoreAudio driver: AirMic input + hidden feed output
mac-app/     menu bar app (Swift) and audio helper (Go)
web/         phone page
signaling/   Cloudflare pairing relay and a local dev server
packaging/   installer build and uninstaller
```

## Python version

The first version of this project is a single Python script with no installer. It routes audio into the free [BlackHole](https://github.com/ExistentialAudio/BlackHole) virtual device and serves the phone page from your Mac, so the phone shows a certificate warning once.

```bash
git clone https://github.com/levvy0g/wifimic.git
cd wifimic
./start.sh
```

`start.sh` installs `portaudio` and `blackhole-2ch` with Homebrew if missing, builds a `.venv`, and starts the server.

1. Scan the QR code in the terminal with the phone camera and open the link.
2. Trust the local certificate once:
   - iOS Safari: **Show Details > visit this website > Visit Website**
   - Android Chrome / Samsung Internet: **Advanced > Proceed to &lt;IP&gt; (unsafe)**
   - Android Firefox: **Advanced > Accept the Risk and Continue**
3. On the Mac, select **BlackHole 2ch** in **System Settings > Sound > Input**.
4. Tap **START**, allow the microphone, then tap again to go **LIVE**.

| Flag | Default | Effect |
|---|---|---|
| `--latency MS` | `50` | Jitter buffer target. Raise it on unstable Wi-Fi. |
| `--max-latency MS` | `150` | Drop buffered audio above this fill. |
| `--port N` | `8443` | HTTPS/WSS port. |
| `--ip ADDR` | auto | LAN IP used in the URL and certificate. |
| `--device NAME` | `BlackHole 2ch` | Output device. |

Needs Homebrew and Python 3.9 or later.

## License

MIT
