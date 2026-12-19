# AirMic: build, deploy, sign

AirMic is the v2 of wifimic: a macOS installer with no terminal step for the end user. The phone opens a hosted web page, the Mac runs a menu bar app, and audio shows up as an input device called **AirMic**.

## How it fits together

```
phone browser ──HTTPS──> Cloudflare Pages + Durable Object  (web/ page + signaling relay, sees only ciphertext)
      │                        ^
      │                        │ WSS
      └──── WebRTC Opus ───> airmic-receiver (Go, inside AirMic.app)
            (P2P, UDP)             │ Opus decode -> RNNoise (AI Clean) -> jitter buffer -> AUHAL
                                   v
                     "AirMic Feed" (hidden output) ─loopback─> "AirMic" (input)   [AirMic.driver]
```

| Path | What it is |
| --- | --- |
| `driver/` | CoreAudio HAL plug-in. One bundle, two devices: hidden output "AirMic Feed", visible input "AirMic". 48 kHz, 2 ch, Float32. |
| `mac-app/receiver/` | Go sidecar: pion/webrtc, libopus and RNNoise (static, built from source), the denoise stage (`denoise.c`), lock-free jitter buffer in C, AUHAL output. |
| `mac-app/AirMic/` | Menu bar app (AppKit + SwiftUI): QR code, status, level meter, input auto-switch, AI Clean, remote controls (`RemoteControl.swift`), AirMic Dictate (`Dictation.swift`), login item. |
| `web/` | Phone client (`index.html`, single file) plus the web app manifest and icons. |
| `assets/icon.png` | Source of every icon: `mac-app/AppIcon.icns` and the `web/*.png` icons are generated from it. |
| `signaling/` | Cloudflare Worker with the Durable Object (`src/worker.js`), Pages front (`pages/`), `deploy.sh`, and a Go dev server with the same protocol (`devserver/`). |
| `packaging/` | `build-pkg.sh`, install scripts, `uninstall.sh`. |

## Requirements to build

- macOS 13 or later, Intel or Apple silicon. The output is universal either way.
- Xcode Command Line Tools (`xcode-select --install`). Full Xcode is not needed.
- Go 1.27 from <https://go.dev/dl/> (the official `.pkg` or tarball; Homebrew is not required).
- Node.js, only for deploying the Worker with `npx wrangler`.

The first build downloads two libraries, checks their SHA-256 and compiles them for both architectures. That takes several minutes once; later builds reuse them.

- libopus 1.5.2 from downloads.xiph.org, checked against xiph's published SHA-256.
- RNNoise 0.2 (BSD-3-Clause) from the xiph/rnnoise GitHub release. Xiph publishes no checksum for it, so `build-rnnoise.sh` pins the SHA-256 of the tarball. Its sources match the `v0.2` git tag, and its model weights match the `rnnoise_data-0b50c45` model on media.xiph.org. Version 0.2 includes `os_support.h` without shipping it; `rnnoise-compat/os_support.h` provides the one macro it uses. On arm64 the NEON path is turned off, so both architectures run the same C code the tests check on Intel.

License texts for libopus, RNNoise and every Go module in the receiver are collected into `AirMic.app/Contents/Resources/Licenses`.

## 1. Deploy the web page and signaling (Cloudflare, free plan)

Two pieces, both on the free plan:

- Worker `airmic` (`signaling/wrangler.toml`): hosts the Room Durable Object, one per pairing room. It has no public address of its own (`workers_dev = false`), because a `*.workers.dev` address contains your Cloudflare account name, and every phone that scans the QR code would see it.
- Pages project (`signaling/pages/`): serves everything in `web/` and forwards `/room/<id>` to the Durable Object. Its address is `https://<project>.pages.dev`, with no account name in it.

Set the project name in `signaling/pages/wrangler.toml` (`name = "..."`, lowercase letters, digits and dashes), then:

```bash
npx wrangler login
```

```bash
signaling/deploy.sh
```

It deploys the Worker, creates the Pages project on first run, deploys it, and prints the address. If the name is already taken by someone else, Cloudflare adds a suffix (for example `airmic-app-3xk.pages.dev`); use the address it prints. Open it in a phone browser: you should see the AirMic page asking you to scan the QR code in the AirMic menu.

The script stamps the page with a build id (app version and commit). A phone page that is already open checks it when it comes back to the front or when the Mac reconnects, and reloads itself when the site has a newer page, so phones pick up an update without the user doing anything. It never reloads while the mic is live.

The Durable Object class is SQLite-backed (`new_sqlite_classes` in `wrangler.toml`), which is what the free plan allows, and uses the WebSocket hibernation API, so an idle paired Mac holds a socket without keeping the object in memory or billing duration.

To use your own domain instead, add it under the Pages project's Custom domains in the Cloudflare dashboard and use that address below.

## 2. Build the installer

```bash
AIRMIC_SERVER=https://<project>.pages.dev packaging/build-pkg.sh
```

Output: `packaging/build/AirMic-v<version>.pkg`, with the version taken from `CFBundleShortVersionString` in `mac-app/Info.plist` (keep `driver/Info.plist` in step). It installs:

- `/Applications/AirMic.app`
- `/Library/Audio/Plug-Ins/HAL/AirMic.driver`

and then restarts `coreaudiod` so the device appears (sound on the Mac cuts out for about a second), and opens the app for the logged-in user. The server address is baked into the app's `Info.plist`; users can change it later under Settings in the menu.

Check the contents without installing:

```bash
pkgutil --payload-files packaging/build/AirMic-app.pkg
pkgutil --payload-files packaging/build/AirMic-driver.pkg
```

## 3. Signing

### Self-signed (default, free)

Run this once on the build Mac:

```bash
packaging/make-signing-identity.sh
```

It creates a self-signed code signing certificate in its own keychain under `~/Library/Application Support/AirMic-Build` (nothing goes into the repo or the login keychain). From then on the build scripts sign the app and the receiver with it (`packaging/signing.sh`). Without it they fall back to ad-hoc signing (`codesign --sign -`).

Why it matters: macOS ties the Accessibility and Speech Recognition permissions that **Remote controls** and AirMic Dictate need to the app's code signature. An ad-hoc signature changes with every build, so every update silently loses those permissions. With the fixed certificate the app's designated requirement ("bundle id `io.github.levvy0g.airmic`, signed by this certificate") stays the same, and permissions carry over. Back up that folder: a new certificate means one more permission reset for every user.

A self-signed certificate does not satisfy Gatekeeper, and the installer stays unsigned. On another Mac, a downloaded installer is blocked once:

- macOS 15: open the `.pkg`, dismiss the warning, then **System Settings > Privacy & Security > Open Anyway**.
- macOS 13 and 14: Control-click the `.pkg` > **Open** > **Open**.

The macOS firewall, if turned on, asks once whether `airmic-receiver` may accept incoming connections. Allow it: the phone's audio arrives over that connection.

### Developer ID (Apple Developer Program, 99 USD/year)

Create a "Developer ID Application" and a "Developer ID Installer" certificate in your Apple Developer account and install both into your login keychain. Then:

```bash
AIRMIC_SERVER=https://<project>.pages.dev \
AIRMIC_SIGN_ID="Developer ID Application: Your Name (TEAMID)" \
AIRMIC_INSTALLER_ID="Developer ID Installer: Your Name (TEAMID)" \
packaging/build-pkg.sh
```

This signs the driver, the receiver and the app with the hardened runtime and a secure timestamp, and signs the installer with `productsign`. Then notarize and staple:

```bash
xcrun notarytool store-credentials airmic --apple-id you@example.com --team-id TEAMID
```

```bash
xcrun notarytool submit packaging/build/AirMic-v2.3.0.pkg --keychain-profile airmic --wait
```

```bash
xcrun stapler staple packaging/build/AirMic-v2.3.0.pkg
```

A notarized, stapled installer opens on any Mac without warnings. `notarytool` and `stapler` ship with the Command Line Tools.

## Local development (no Cloudflare)

```bash
cd signaling/devserver && go run . -addr 127.0.0.1:8787 -web ../../web
```

```bash
cd mac-app/receiver && ./build.sh && ./build/airmic-receiver -server http://localhost:8787 -device null
```

`-device null` replaces the audio device with a real-time null sink, so this works before the driver is installed. The receiver prints the pairing URL as JSON on stdout, along with `status` and `action` events, and reads commands on stdin, one JSON object per line: `{"cmd":"clean","on":true}` and `{"cmd":"controls","on":true}`. `-clean` starts with AI Clean on. `{"cmd":"phone","msg":{...}}` forwards a message to the phone's controls channel. `-tap <path>` opens a Unix socket (mode 0600) that streams the decoded 48 kHz mono audio as raw float32 while a reader is connected; the app reads it for AirMic Dictate. Phone browsers only allow the microphone on HTTPS pages, so a phone cannot use a plain `http://` LAN address: test with a desktop browser on the same Mac, or deploy the Worker.

To run the menu bar app against the dev server: `mac-app/build-app.sh` (defaults to `http://localhost:8787`) and open `mac-app/build/AirMic.app`.

## Tests

```bash
make -C driver test
```

Loads the built driver with a stub host: device and stream properties, shared clock, sample-exact loopback, wrap-around, no stale audio after the feed stops (29 checks).

```bash
cd mac-app/receiver && mkdir -p build && clang -std=c11 -O2 -Wall -Wextra -o build/test_jitter ctest/test_jitter.c jitter.c sinks.c -framework AudioToolbox -framework CoreAudio -framework CoreFoundation && ./build/test_jitter
```

Jitter buffer: steady state under network jitter, click-free trimming after a burst, starvation and recovery, gain ramp, a producer and consumer on real threads.

```bash
cd mac-app/receiver && clang -std=c11 -O2 -Wall -Wextra -Ithird_party/rnnoise/include -o build/test_denoise ctest/test_denoise.c denoise.c third_party/rnnoise/lib/librnnoise.a -lm && ./build/test_denoise
```

AI Clean: off is a bit-exact pass-through with no delay; on, the cleaned audio lines up with the input at exactly 1440 samples (30 ms); white noise drops by more than 15 dB while a voice-like signal keeps its level; switching on and off every 100 ms never jumps more than the input itself does; output is identical for any chunk size and in place; and it runs far faster than real time.

```bash
cd mac-app/receiver && ./build.sh && go test ./...
```

Receiver: remote action validation (allowed names, clamping, dropped fields), rate limits, and the audio tap socket. Run it from a path without spaces, as `build.sh` does.

```bash
mac-app/build/AirMic.app/Contents/MacOS/AirMic --selftest
```

QR round trip, remote control key maps, text chunking for typing, pointer clamping, the app list, phone buttons, pairing persistence in `~/Library/Application Support/AirMic/pairing.json` (mode 0600), the key events each Dictate shortcut sends, bundled receiver, and switching the default input to another device and back. That last check changes the system input for under a second and restores it.

## Security model

- The pairing link is `https://<server>/#r=<room>&k=<secret>`. The secret is in the URL fragment, which browsers never send to the server.
- Offers and answers are encrypted with AES-256-GCM using a key derived from that secret, with the room id as associated data. Cloudflare relays ciphertext it cannot read or forge; the receiver drops anything that fails to decrypt.
- Audio goes directly between phone and Mac over WebRTC (DTLS-SRTP). It does not pass through Cloudflare.
- The phone saves the pairing (room and secret) in the page's local storage so it can reconnect without scanning; the Mac keeps it in `pairing.json`, readable only by the user. **Forget this Mac** on the phone deletes the phone's copy.
- Anyone holding the QR code or link can stream into the Mac's AirMic input. **Settings > Reset pairing** revokes every link handed out before.
- Remote controls are off by default. While on, whoever holds the link can type, click and switch apps on the Mac. The `controls` data channel carries a fixed set of actions, validated by the receiver before the app sees them: `dictate`, `send`, `key` (a named key from a fixed list), `click`, `move` and `scroll` (deltas clamped), `custom` (index of a button the user defined on the Mac), `app` (bundle id of an app already running; nothing is launched), `apps`, `hello`. Pointer actions are limited to 200 per second and everything else to 12 per second. The phone cannot send text to type: Dictate text comes from speech recognition on the Mac, of audio the phone streams.
- AirMic Dictate uses Apple's Speech framework. With the on-device model installed (Keyboard > Dictation) audio stays on the Mac; otherwise Apple's speech service processes it, as macOS dictation does. Long dictation is split into 50-second segments because server recognition stops after about a minute.
- One phone at a time per room: a second phone opening the same link takes over, and the first one shows "Opened on another device".

## Limits

- **No TURN relay.** Phone and Mac always connect directly. On one LAN they use local addresses; across networks they use STUN (Cloudflare and Google, set in `web/index.html` and `mac-app/receiver/peer.go`). Symmetric NAT, strict corporate firewalls and Wi-Fi networks that isolate their clients can block that. Adding a TURN server to both lists would cover those cases, at the cost of relaying the audio.
- **Internet is needed for pairing.** The phone page and signaling are hosted. A fallback to a local server does not work: an HTTPS page cannot open an unencrypted `ws://` connection to a LAN address, and a local HTTPS server brings back the certificate warning v1 had.
- **Latency is an estimate, not a measurement.** Phone capture and Opus encoding (20 to 40 ms depending on the phone), network (a few ms on a quiet LAN), jitter buffer (40 ms target; audio above 120 ms is trimmed, and a lasting excess above the target is trimmed too), CoreAudio output and input buffers (about 10 ms). Expect roughly 60 to 90 ms end to end; v1 was in the same range.
- **The phone screen must stay on.** The page holds a wake lock, but iOS and Android suspend the microphone in background tabs.
- **macOS 13 or later**, because of the menu bar API and the Go toolchain.

## Uninstall

```bash
sudo /Applications/AirMic.app/Contents/Resources/uninstall.sh
```

Removes the app, the driver, the app's settings and the installer receipts, then restarts `coreaudiod`. If AirMic was the selected input, macOS falls back to another input.
