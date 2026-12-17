<p align="center"><img src="assets/voice.svg" height="56" alt="Audio waveform"></p>

# wifimic

Turn an iPhone or Android phone into a low-latency wireless microphone for your Mac over local Wi-Fi. No phone app, no cables, no local speech models.

> **v2 (AirMic), this branch:** a macOS installer with a menu bar app and its own audio device. No terminal, no Homebrew, no certificate warning on the phone. Build and deploy steps: [docs/DEPLOY.md](docs/DEPLOY.md). The instructions below are for v1.

## Install & run

```bash
git clone https://github.com/levvy0g/wifimic.git
cd wifimic
./start.sh
```

`start.sh` installs `portaudio` and `blackhole-2ch` with Homebrew if missing, builds a `.venv`, and starts the server.

1. Scan the QR code in the terminal with the phone camera and open the link in the browser.
2. Trust the local certificate once:
   - iOS Safari: **Show Details → visit this website → Visit Website**
   - Android Chrome / Samsung Internet: **Advanced → Proceed to &lt;IP&gt; (unsafe)**
   - Android Firefox: **Advanced → Accept the Risk and Continue**
3. On the Mac, select **BlackHole 2ch** in **System Settings → Sound → Input**.
4. Tap **START**, allow the microphone, then tap again to go **LIVE** and speak.

## How it works

The phone browser captures mono audio in an AudioWorklet and streams 20 ms Int16 frames to the Mac over self-signed HTTPS/WSS on your LAN. `server.py` passes them through a 50 ms jitter buffer into the BlackHole 2ch virtual device, which any app can select as its microphone. The QR link carries a pairing key, so other devices on the network cannot inject audio. The phone has two modes: Toggle (tap for live/mute) and Push-to-Talk (hold to talk).

## Options

| Flag | Default | Effect |
|---|---|---|
| `--latency MS` | `50` | Jitter buffer target. Raise it on unstable Wi-Fi. |
| `--max-latency MS` | `150` | Drop buffered audio above this fill. |
| `--port N` | `8443` | HTTPS/WSS port. |
| `--ip ADDR` | auto | LAN IP used in the URL and certificate. |
| `--device NAME` | `BlackHole 2ch` | Output device. |

## Requirements

- macOS (Intel or Apple Silicon) with Homebrew
- Python 3.9+
- iPhone (Safari) or Android (Chrome, Firefox, Samsung Internet) on the same Wi-Fi network

## License

MIT
