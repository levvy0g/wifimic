<p align="center"><img src="assets/icon.png" width="88" alt="AirMic icon"></p>

# wifimic

Use your iPhone or Android phone as a wireless microphone for your Mac. The phone streams over your Wi-Fi to a Mac input device called **AirMic**, which works in any app that lets you pick a microphone: Zoom, Discord, OBS, QuickTime, GarageBand, macOS dictation. No app on the phone, no cables, no account.

## Install

1. Download **[AirMic-v2.1.0.pkg](https://github.com/levvy0g/wifimic/releases/download/v2.1.0/AirMic-v2.1.0.pkg)** from the [latest release](https://github.com/levvy0g/wifimic/releases/latest).
2. Open it. The installer is not signed with an Apple Developer ID yet, so macOS stops it the first time:
   - macOS 15: close the warning, then **System Settings > Privacy & Security > Open Anyway**.
   - macOS 13 and 14: Control-click the file, choose **Open**, then **Open**.
3. Click through the installer and enter your Mac password. Sound on the Mac stops for about a second near the end while the audio system loads the AirMic device.

A waveform icon appears in the menu bar and its panel opens with a QR code.

## Use

1. Scan the QR code with the phone camera and open the link.
2. Tap **START** and allow the microphone.
3. Tap again to go **LIVE**. The menu bar waveform turns red while you are live.

You scan once. The phone remembers the Mac, so next time you open the page it connects by itself. To keep it one tap away, add the page to the home screen: **Share > Add to Home Screen** in Safari, **Add to Home screen** in the Chrome menu. On iPhone the home screen app keeps its own storage, so add it right after scanning, while the pairing link is still in the address bar.

While the phone is connected, AirMic switches the Mac's input to itself and switches back to your previous input when the phone leaves. You can turn that off in the panel. The phone page has two modes, Toggle (tap for live or mute) and Push-to-talk (hold to talk), plus a gain control.

Keep the phone screen on while you talk: phones pause the microphone in background tabs.

## Dictating to coding agents

If you talk to Claude Code, Cursor or ChatGPT through macOS dictation or a tool like Superwhisper, the phone can drive it while you walk around:

1. In the Mac panel, turn on **Remote controls**. macOS asks for Accessibility permission the first time, because AirMic presses keys for you. The microphone works without it.
2. Under **Dictate presses**, pick the shortcut your dictation tool listens for: Fn (Globe) twice, which is the macOS default, Control twice, Right Command twice, or record your own.
3. On the phone, **Dictate** goes live and starts dictation on the Mac. **Send** presses Return.

The Mac only accepts these two keys from the phone, at most four per second, and only while **Remote controls** is on.

## Calls, streams and recording

Turn on **AI Clean** on the phone or in the Mac panel to remove fan hum, hiss, keyboard clatter and room noise. It runs [RNNoise](https://github.com/xiph/rnnoise) on the Mac, on the audio coming from the phone, and can be switched mid-sentence without a click in the audio. It adds 30 ms of delay while on, none while off.

For a guest on a podcast or a second voice in a stream, send them the QR link: their phone becomes a microphone with nothing to install. One phone is connected at a time.

## Requirements

- Mac with macOS 13 or later, Intel or Apple silicon
- iPhone (Safari) or Android (Chrome, Firefox, Samsung Internet)
- Phone and Mac on the same Wi-Fi network, and an internet connection for pairing

Guest, hotel and some office networks block devices from talking to each other. AirMic pairs there but no audio arrives.

## How it works

The phone page sends Opus audio to the Mac over WebRTC, directly across your network. A small helper inside the Mac app decodes it, optionally cleans it with RNNoise, smooths out Wi-Fi timing with a 40 ms jitter buffer, and writes it into the AirMic audio driver, which presents it to macOS as a microphone. End-to-end delay is roughly 60 to 90 ms.

The page is hosted on Cloudflare, so the phone gets a normal HTTPS page with no certificate warning. Cloudflare only relays the short pairing messages, and those are encrypted with a key that sits in the part of the QR link the browser never sends to a server. The audio itself never leaves your network.

Anyone who has your QR link can send audio to your Mac, and press Dictate and Send if Remote controls is on. **Settings > Reset pairing** in the panel makes every old link stop working; phones then need to scan the new QR code. **Forget this Mac** on the phone removes the saved pairing from the phone.

## Uninstall

```bash
sudo /Applications/AirMic.app/Contents/Resources/uninstall.sh
```

## Build it yourself

The driver is C, the audio helper is Go with libopus and RNNoise, the menu bar app is Swift, and the pairing relay runs on Cloudflare's free plan. Only the Xcode Command Line Tools and Go are needed. See [docs/DEPLOY.md](docs/DEPLOY.md) for building the installer, hosting your own relay, and signing with a Developer ID.

```
driver/      CoreAudio driver: AirMic input + hidden feed output
mac-app/     menu bar app (Swift) and audio helper (Go)
web/         phone page
signaling/   Cloudflare pairing relay and a local dev server
packaging/   installer build and uninstaller
```

## Legacy Python version

The first version is a single Python script in the repository root (`server.py`, `start.sh`). It routes audio into the free [BlackHole](https://github.com/ExistentialAudio/BlackHole) virtual device and serves the phone page from your Mac, so the phone shows a certificate warning once and has none of the features above. Run `./start.sh`: it installs `portaudio` and `blackhole-2ch` with Homebrew if missing and prints a QR code. Then select **BlackHole 2ch** as the Mac input. `python3 server.py --help` lists the options.

## License

MIT. The app bundles libopus and RNNoise (BSD-3-Clause), pion/webrtc (MIT) and a few other Go modules; all their license texts are in `AirMic.app/Contents/Resources/Licenses`.
