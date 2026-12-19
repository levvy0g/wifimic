<p align="center"><img src="assets/icon.png" width="88" alt="AirMic icon"></p>

# wifimic

Use your iPhone or Android phone as a wireless microphone for your Mac. The phone streams straight to a Mac input device called **AirMic**, which works in any app that lets you pick a microphone: Zoom, Discord, OBS, QuickTime, GarageBand, macOS dictation. No app on the phone, no cables, no account.

## Install

1. Download **[AirMic-v2.3.0.pkg](https://github.com/levvy0g/wifimic/releases/download/v2.3.0/AirMic-v2.3.0.pkg)** from the [latest release](https://github.com/levvy0g/wifimic/releases/latest).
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

## Remote control from across the room

Tip: add the AirMic page to your phone's Home Screen (the page offers it after the first connection). Opening it from that icon reconnects to your Mac without scanning the QR code again, even after the phone closed the browser tab.

Turn on **Remote controls** in the Mac panel and the phone becomes a remote for the Mac. macOS asks for Accessibility permission the first time, because AirMic presses keys and moves the pointer for you. The microphone works without it. Until it is allowed, the phone shows a note in place of the remote. From 2.2.1 on, the permission carries over to later updates; when you install 2.2.1 over an older version, turn AirMic off and on again (or remove and re-add it) under **Privacy & Security > Accessibility** once.

- **Dictate** presses the mic button of the app in front on the Mac: the Dictate button in Claude, the mic in ChatGPT, Gemini, Google Docs and other apps and web pages that have one. That app then records you through AirMic, from across the room. The phone shows which app is listening. Press Dictate again to stop, or **Type + Send** to stop, wait for the words to land, and press Return. In apps without a mic button, AirMic Dictate does the job itself: it listens and types what you say, with the words appearing live on the phone. The first time, macOS asks to allow Speech Recognition. It runs on the Mac when the on-device model for your language is installed (turn on **System Settings > Keyboard > Dictation** to get it), otherwise on Apple's speech service. Chrome, Brave, Edge and apps built on them show their buttons to AirMic only with their accessibility support switched on, the same switch VoiceOver uses, so AirMic switches it on for them.
- **Send** presses Return.
- **Apps** lists the apps running on the Mac. Tap one to bring it to the front, so Dictate types into the right window.
- **Trackpad**: move with one finger, tap to click, tap twice to double-click, scroll with two fingers, tap with two fingers to right-click.
- **Keys**: Esc, Tab, Shift-Tab, arrows, Undo, Delete word, Delete line, New line (Shift-Return), Copy, Paste, Select all, Save.
- **Media**: Play/Pause, Previous, Next, volume and mute, Page up and down.
- **Your buttons**: under **Phone buttons** in the Mac panel, add up to eight buttons and record a shortcut for each: start recording in OBS, drop a marker in Logic or Premiere, run a Raycast or Keyboard Maestro command. They show up on the phone with your labels.

If you would rather use macOS dictation or another voice tool, set **Dictate** in the panel to its shortcut (Fn twice, Control twice, Right Command twice, or one you record) and the phone button presses that instead.

For coding agents: Dictate, then **Type + Send**. Esc interrupts the agent, Shift-Tab switches Claude Code's mode, and the up arrow brings back your last prompt.

## Calls, streams and recording

Turn on **AI Clean** on the phone or in the Mac panel to remove fan hum, hiss, keyboard clatter and room noise. It runs [RNNoise](https://github.com/xiph/rnnoise) on the Mac, on the audio coming from the phone, and can be switched mid-sentence without a click in the audio. It adds 30 ms of delay while on, none while off.

For a guest on a podcast or a second voice in a stream, send them the QR link: their phone becomes a microphone with nothing to install. One phone is connected at a time.

## Requirements

- Mac with macOS 13 or later, Intel or Apple silicon
- iPhone (Safari) or Android (Chrome, Firefox, Samsung Internet)
- An internet connection on both, for pairing

On the same Wi-Fi, phone and Mac connect directly over the local network. Across different Wi-Fi networks, and on most 4G and 5G connections, they find each other with STUN and still connect directly. Strict corporate firewalls and carriers that use symmetric NAT can block that direct connection; AirMic then pairs but no audio arrives.

## How it works

The phone page sends Opus audio to the Mac over WebRTC, directly from device to device. A small helper inside the Mac app decodes it, optionally cleans it with RNNoise, smooths out network timing with a 40 ms jitter buffer, and writes it into the AirMic audio driver, which presents it to macOS as a microphone. End-to-end delay is roughly 60 to 90 ms on the same Wi-Fi, and more across networks.

The page is hosted on Cloudflare, so the phone gets a normal HTTPS page with no certificate warning. Cloudflare only relays the short pairing messages, and those are encrypted with a key that sits in the part of the QR link the browser never sends to a server. Audio never passes through a relay: on the same Wi-Fi it stays on your network, and across networks it goes encrypted over the internet from phone to Mac. To find a route, both devices ask public STUN servers run by Cloudflare and Google for their own public address, so those servers see your IP address but no audio.

Anyone who has your QR link can send audio to your Mac from any network, and while Remote controls is on they can also type, click and switch apps on it, as if they were at the keyboard. Remote controls are off by default; leave them off on a Mac whose link you share with guests. **Settings > Reset pairing** in the panel makes every old link stop working; phones then need to scan the new QR code. **Forget this Mac** on the phone removes the saved pairing from the phone.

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
