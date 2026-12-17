# AirMic: build, deploy, sign

AirMic is the v2 of wifimic: a macOS installer with no terminal step for the end user. The phone opens a hosted web page, the Mac runs a menu bar app, and audio shows up as an input device called **AirMic**.

## How it fits together

```
phone browser ──HTTPS──> Cloudflare Pages + Durable Object  (web/ page + signaling relay, sees only ciphertext)
      │                        ^
      │                        │ WSS
      └──── WebRTC Opus ───> airmic-receiver (Go, inside AirMic.app)
            (LAN, UDP)             │ AUHAL
                                   v
                     "AirMic Feed" (hidden output) ─loopback─> "AirMic" (input)   [AirMic.driver]
```

| Path | What it is |
| --- | --- |
| `driver/` | CoreAudio HAL plug-in. One bundle, two devices: hidden output "AirMic Feed", visible input "AirMic". 48 kHz, 2 ch, Float32. |
| `mac-app/receiver/` | Go sidecar: pion/webrtc, libopus (static, built from source), lock-free jitter buffer in C, AUHAL output. |
| `mac-app/AirMic/` | SwiftUI menu bar app: QR code, status, level meter, input auto-switch, login item. |
| `web/index.html` | Phone client. Static, single file. |
| `signaling/` | Cloudflare Worker with the Durable Object (`src/worker.js`), Pages front (`pages/`), `deploy.sh`, and a Go dev server with the same protocol (`devserver/`). |
| `packaging/` | `build-pkg.sh`, install scripts, `uninstall.sh`. |

## Requirements to build

- macOS 13 or later, Intel or Apple silicon. The output is universal either way.
- Xcode Command Line Tools (`xcode-select --install`). Full Xcode is not needed.
- Go 1.27 from <https://go.dev/dl/> (the official `.pkg` or tarball; Homebrew is not required).
- Node.js, only for deploying the Worker with `npx wrangler`.

The first build downloads libopus 1.5.2 from downloads.xiph.org, checks its SHA-256 and compiles it for both architectures. That takes a few minutes once; later builds reuse it.

## 1. Deploy the web page and signaling (Cloudflare, free plan)

Two pieces, both on the free plan:

- Worker `airmic` (`signaling/wrangler.toml`): hosts the Room Durable Object, one per pairing room. It has no public address of its own (`workers_dev = false`), because a `*.workers.dev` address contains your Cloudflare account name, and every phone that scans the QR code would see it.
- Pages project (`signaling/pages/`): serves `web/index.html` and forwards `/room/<id>` to the Durable Object. Its address is `https://<project>.pages.dev`, with no account name in it.

Set the project name in `signaling/pages/wrangler.toml` (`name = "..."`, lowercase letters, digits and dashes), then:

```bash
npx wrangler login
```

```bash
signaling/deploy.sh
```

It deploys the Worker, creates the Pages project on first run, deploys it, and prints the address. If the name is already taken by someone else, Cloudflare adds a suffix (for example `airmic-app-3xk.pages.dev`); use the address it prints. Open it in a phone browser: you should see the AirMic page asking you to scan the QR code in the AirMic menu.

To use your own domain instead, add it under the Pages project's Custom domains in the Cloudflare dashboard and use that address below.

## 2. Build the installer

```bash
AIRMIC_SERVER=https://<project>.pages.dev packaging/build-pkg.sh
```

Output: `packaging/build/AirMic-Installer.pkg`. It installs:

- `/Applications/AirMic.app`
- `/Library/Audio/Plug-Ins/HAL/AirMic.driver`

and then restarts `coreaudiod` so the device appears (sound on the Mac cuts out for about a second), and opens the app for the logged-in user. The server address is baked into the app's `Info.plist`; users can change it later under Settings in the menu.

Check the contents without installing:

```bash
pkgutil --payload-files packaging/build/AirMic-app.pkg
pkgutil --payload-files packaging/build/AirMic-driver.pkg
```

## 3. Signing

### Ad-hoc (default, free)

Everything is signed ad-hoc (`codesign --sign -`) and the installer is unsigned. This is fine on the machine that built it. On any other Mac, Gatekeeper blocks a downloaded unsigned installer:

- macOS 15: open the `.pkg`, dismiss the warning, then **System Settings > Privacy & Security > Open Anyway**.
- macOS 13 and 14: Control-click the `.pkg` > **Open** > **Open**.

The macOS firewall, if turned on, asks once whether `airmic-receiver` may accept incoming connections. Allow it: the phone's audio arrives over that connection. With ad-hoc signing it can ask again after each update.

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
xcrun notarytool submit packaging/build/AirMic-Installer.pkg --keychain-profile airmic --wait
```

```bash
xcrun stapler staple packaging/build/AirMic-Installer.pkg
```

A notarized, stapled installer opens on any Mac without warnings. `notarytool` and `stapler` ship with the Command Line Tools.

## Local development (no Cloudflare)

```bash
cd signaling/devserver && go run . -addr 127.0.0.1:8787 -web ../../web
```

```bash
cd mac-app/receiver && ./build.sh && ./build/airmic-receiver -server http://localhost:8787 -device null
```

`-device null` replaces the audio device with a real-time null sink, so this works before the driver is installed. The receiver prints the pairing URL as JSON on stdout. Phone browsers only allow the microphone on HTTPS pages, so a phone cannot use a plain `http://` LAN address: test with a desktop browser on the same Mac, or deploy the Worker.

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
mac-app/build/AirMic.app/Contents/MacOS/AirMic --selftest
```

QR round trip, pairing persistence, bundled receiver, and switching the default input to another device and back. That last check changes the system input for under a second and restores it.

## Security model

- The pairing link is `https://<server>/#r=<room>&k=<secret>`. The secret is in the URL fragment, which browsers never send to the server.
- Offers and answers are encrypted with AES-256-GCM using a key derived from that secret, with the room id as associated data. Cloudflare relays ciphertext it cannot read or forge; the receiver drops anything that fails to decrypt.
- Audio goes directly between phone and Mac over WebRTC (DTLS-SRTP). It does not pass through Cloudflare.
- Anyone holding the QR code or link can stream into the Mac's AirMic input. **Settings > New pairing code** revokes every link handed out before.
- One phone at a time per room: a second phone opening the same link takes over, and the first one shows "Opened on another device".

## Limits

- **Same network only.** No TURN server is configured, so phone and Mac must reach each other directly on the LAN. Guest, hotel and some office Wi-Fi isolate clients from each other; AirMic will connect to signaling but audio will not flow there.
- **Internet is needed for pairing.** The phone page and signaling are hosted. A fallback to a local server does not work: an HTTPS page cannot open an unencrypted `ws://` connection to a LAN address, and a local HTTPS server brings back the certificate warning v1 had.
- **Latency is an estimate, not a measurement.** Phone capture and Opus encoding (20 to 40 ms depending on the phone), network (a few ms on a quiet LAN), jitter buffer (40 ms target; audio above 120 ms is trimmed, and a lasting excess above the target is trimmed too), CoreAudio output and input buffers (about 10 ms). Expect roughly 60 to 90 ms end to end; v1 was in the same range.
- **The phone screen must stay on.** The page holds a wake lock, but iOS and Android suspend the microphone in background tabs.
- **macOS 13 or later**, because of the menu bar API and the Go toolchain.

## Uninstall

```bash
sudo /Applications/AirMic.app/Contents/Resources/uninstall.sh
```

Removes the app, the driver, the app's settings and the installer receipts, then restarts `coreaudiod`. If AirMic was the selected input, macOS falls back to another input.
