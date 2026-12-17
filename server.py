#!/usr/bin/env python3
"""iPhone -> BlackHole 2ch wireless mic relay.

The phone streams mono Int16 PCM over wss://. This server feeds it through a
small jitter buffer into the "BlackHole 2ch" output device, so any macOS app
that selects "BlackHole 2ch" as its input hears the phone.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import math
import os
import secrets
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
STATE_DIR = ROOT / ".state"
INDEX_HTML = ROOT / "index.html"

try:
    import numpy as np
    import sounddevice as sd
    from aiohttp import WSMsgType, web
    import qrcode
except ImportError as e:  # pragma: no cover
    sys.exit(f"Missing dependency ({e.name}). Run ./start.sh to set up the venv.")


# --------------------------------------------------------------------------- #
# Terminal output: one updating HUD line + log lines printed above it
# --------------------------------------------------------------------------- #
_out_lock = threading.Lock()
_TTY = sys.stdout.isatty()


def log(msg: str) -> None:
    with _out_lock:
        sys.stdout.write(("\r\x1b[2K" if _TTY else "") + msg + "\n")
        sys.stdout.flush()


def hud(line: str) -> None:
    if not _TTY:
        return
    with _out_lock:
        sys.stdout.write("\r\x1b[2K" + line)
        sys.stdout.flush()


# --------------------------------------------------------------------------- #
# Network + TLS
# --------------------------------------------------------------------------- #
def detect_lan_ip() -> str:
    """Primary LAN IPv4 (the interface holding the default route)."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))  # UDP connect: routing lookup only, no packet sent
        ip = s.getsockname()[0]
        if not ip.startswith("127."):
            return ip
    except OSError:
        pass
    finally:
        s.close()
    for iface in ("en0", "en1", "en2"):
        try:
            ip = subprocess.run(["ipconfig", "getifaddr", iface], capture_output=True,
                                text=True, timeout=2).stdout.strip()
            if ip:
                return ip
        except (OSError, subprocess.SubprocessError):
            pass
    sys.exit("Could not detect a LAN IP. Are you on Wi-Fi/Ethernet? (or pass --ip)")


def ensure_cert(ip: str) -> tuple[Path, Path]:
    """Self-signed cert with SAN=IP:<ip>, cached; regenerated only if the IP changes."""
    STATE_DIR.mkdir(mode=0o700, exist_ok=True)
    crt, key, stamp = STATE_DIR / "cert.pem", STATE_DIR / "key.pem", STATE_DIR / "cert.ip"
    if crt.exists() and key.exists() and stamp.exists() and stamp.read_text().strip() == ip:
        return crt, key

    openssl = shutil.which("openssl")
    if not openssl:
        sys.exit("openssl not found on PATH (macOS ships one at /usr/bin/openssl).")
    cfg = f"""[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = iPhone Mic Relay {ip}
[v3]
subjectAltName = IP:{ip}
basicConstraints = critical, CA:TRUE
keyUsage = critical, digitalSignature, keyEncipherment, keyCertSign
extendedKeyUsage = serverAuth
subjectKeyIdentifier = hash
"""
    with tempfile.NamedTemporaryFile("w", suffix=".cnf", delete=False) as f:
        f.write(cfg)
        cfg_path = f.name
    try:
        subprocess.run([openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256",
                        "-days", "825", "-keyout", str(key), "-out", str(crt),
                        "-config", cfg_path], check=True, capture_output=True)
    except subprocess.CalledProcessError as e:
        sys.exit("openssl failed:\n" + e.stderr.decode(errors="replace"))
    finally:
        os.unlink(cfg_path)
    key.chmod(0o600)
    stamp.write_text(ip)
    log(f"Generated new TLS certificate for {ip} (accept it once in Safari).")
    return crt, key


def load_token() -> str:
    """Persistent pairing key so other devices on the LAN can't inject audio."""
    STATE_DIR.mkdir(mode=0o700, exist_ok=True)
    p = STATE_DIR / "token"
    if p.exists() and p.read_text().strip():
        return p.read_text().strip()
    tok = secrets.token_urlsafe(9)
    p.write_text(tok)
    p.chmod(0o600)
    return tok


def print_qr(url: str) -> None:
    qr = qrcode.QRCode(border=2, error_correction=qrcode.constants.ERROR_CORRECT_L)
    qr.add_data(url)
    qr.make(fit=True)
    try:
        qr.print_tty() if _TTY else qr.print_ascii(invert=True)
    except OSError:
        qr.print_ascii(invert=True)


# --------------------------------------------------------------------------- #
# Jitter buffer (thread-safe ring, click-free underrun / overflow handling)
# --------------------------------------------------------------------------- #
class JitterBuffer:
    FADE = 64  # samples (~1.3 ms) used for fades and crossfades

    def __init__(self, target_ms: float, max_ms: float, slack_ms: float = 40.0):
        self.target_ms, self.max_ms, self.slack_ms = target_ms, max_ms, slack_ms
        self.lock = threading.Lock()
        self._down = np.linspace(1.0, 0.0, self.FADE, dtype=np.float32)
        self._up = self._down[::-1].copy()
        self.reset(48000)

    def reset(self, rate: int) -> None:
        with self.lock:
            self.rate = rate
            self.cap = rate  # 1 s of storage
            self.buf = np.zeros(self.cap, np.float32)
            self.r = self.n = 0
            self.target = int(rate * self.target_ms / 1000)
            self.max = int(rate * self.max_ms / 1000)
            self.slack = int(rate * self.slack_ms / 1000)
            self.primed = False
            self.high_since: float | None = None
            self.last = 0.0
            self.underruns = self.drops = 0
            self.expecting = False  # True while the phone is live (counts underruns)

    # -- ring primitives (call with lock held) --
    def _peek(self, m: int) -> np.ndarray:
        idx = (self.r + np.arange(m)) % self.cap
        return self.buf[idx]

    def _skip(self, m: int) -> None:
        m = min(m, self.n)
        self.r = (self.r + m) % self.cap
        self.n -= m

    def _read(self, m: int) -> np.ndarray:
        out = self._peek(m)
        self._skip(m)
        return out

    # -- producer (network thread) --
    def push(self, x: np.ndarray) -> None:
        with self.lock:
            m = len(x)
            if m >= self.cap:
                x, m = x[-self.cap:], self.cap
            overflow = self.n + m - self.cap
            if overflow > 0:
                self._skip(overflow)
                self.drops += 1
            w = (self.r + self.n) % self.cap
            first = min(m, self.cap - w)
            self.buf[w:w + first] = x[:first]
            self.buf[:m - first] = x[first:]
            self.n += m

    # -- consumer (PortAudio callback thread) --
    def pull(self, frames: int) -> np.ndarray:
        out = np.zeros(frames, np.float32)
        F = self.FADE
        with self.lock:
            if not self.primed:
                if self.n >= self.target:
                    self.primed = True
                    fade_in = True
                else:
                    self._tail(out, 0)
                    return out
            else:
                fade_in = False

            pos = 0
            # Latency control: hard cap at max, soft pull-back if above target+slack for 1 s.
            now = time.monotonic()
            if self.n > self.target + self.slack:
                self.high_since = self.high_since or now
            else:
                self.high_since = None
            if (self.n > self.max or (self.high_since and now - self.high_since > 1.0)) \
                    and self.n - self.target >= F and frames >= F:
                old = self._peek(F)
                self._skip(self.n - self.target)
                new = self._read(F)
                out[:F] = old * self._down + new * self._up
                pos = F
                self.drops += 1
                self.high_since = None

            want = frames - pos
            if self.n >= want:
                out[pos:] = self._read(want)
            else:
                avail = self.n
                out[pos:pos + avail] = self._read(avail)
                self.primed = False
                if self.expecting:
                    self.underruns += 1
                self._tail(out, pos + avail)

            if fade_in:
                k = min(F, frames)
                out[:k] *= self._up[:k]
            self.last = float(out[-1])
        return out

    def _tail(self, out: np.ndarray, start: int) -> None:
        """Decay from the last real sample to silence instead of stepping (no click)."""
        prev = out[start - 1] if start > 0 else self.last
        k = min(self.FADE, len(out) - start)
        if k > 0 and prev != 0.0:
            out[start:start + k] = prev * self._down[:k]
        self.last = float(out[-1])

    def fill_ms(self) -> float:
        return 1000.0 * self.n / self.rate


# --------------------------------------------------------------------------- #
# Audio output to BlackHole
# --------------------------------------------------------------------------- #
def find_output_device(name: str) -> tuple[int, dict]:
    for i, d in enumerate(sd.query_devices()):
        if name.lower() in d["name"].lower() and d["max_output_channels"] > 0:
            return i, d
    print(f"""
\x1b[1;31m'{name}' output device not found.\x1b[0m

Install the BlackHole virtual audio driver, then restart CoreAudio:

    brew install blackhole-2ch
    sudo killall -9 coreaudiod

Then run ./start.sh again.
""")
    sys.exit(1)


class AudioOut:
    def __init__(self, device: int, channels: int, jb: JitterBuffer):
        self.device, self.channels, self.jb = device, channels, jb
        self.stream: sd.OutputStream | None = None
        self.rate = 0
        self._lock = threading.Lock()

    def _cb(self, outdata, frames, _time, _status) -> None:
        outdata[:] = self.jb.pull(frames)[:, None]

    def ensure(self, rate: int) -> None:
        """(Re)open the stream at the phone's sample rate. Blocking; run off the event loop."""
        with self._lock:
            if self.stream is not None and self.rate == rate:
                return
            self.close()
            self.jb.reset(rate)
            sd.check_output_settings(device=self.device, channels=self.channels,
                                     samplerate=rate, dtype="float32")
            self.stream = sd.OutputStream(device=self.device, channels=self.channels,
                                          samplerate=rate, dtype="float32", blocksize=0,
                                          latency="low", callback=self._cb)
            self.stream.start()
            self.rate = rate

    def close(self) -> None:
        if self.stream is not None:
            try:
                self.stream.stop()
                self.stream.close()
            finally:
                self.stream = None


# --------------------------------------------------------------------------- #
# Relay server
# --------------------------------------------------------------------------- #
class Relay:
    def __init__(self, audio: AudioOut, jb: JitterBuffer, token: str):
        self.audio, self.jb, self.token = audio, jb, token
        self.ws: web.WebSocketResponse | None = None
        self.peer = ""
        self.live = False
        self.peak = 0.0

    async def index(self, _req: web.Request) -> web.StreamResponse:
        return web.FileResponse(INDEX_HTML, headers={"Cache-Control": "no-store"})

    async def cert(self, _req: web.Request) -> web.StreamResponse:
        return web.FileResponse(STATE_DIR / "cert.pem",
                                headers={"Content-Type": "application/x-x509-ca-cert"})

    async def websocket(self, req: web.Request) -> web.StreamResponse:
        if not secrets.compare_digest(req.query.get("k", ""), self.token):
            return web.Response(status=403, text="bad pairing key")

        ws = web.WebSocketResponse(heartbeat=4.0, compress=False, max_msg_size=1 << 20)
        await ws.prepare(req)
        if self.ws is not None and not self.ws.closed:  # newest phone connection wins
            await self.ws.close(code=4000, message=b"replaced")
        self.ws, self.peer, self.live = ws, req.remote or "?", False
        log(f"\x1b[32m●\x1b[0m phone connected from {self.peer}")
        stats_task = asyncio.create_task(self._send_stats(ws))
        loop = asyncio.get_running_loop()
        rate = 0
        try:
            async for msg in ws:
                if msg.type == WSMsgType.BINARY:
                    if not rate:
                        continue
                    pcm = np.frombuffer(msg.data, dtype="<i2").astype(np.float32) * (1 / 32768)
                    if pcm.size:
                        self.peak = max(self.peak, float(np.abs(pcm).max()))
                        self.jb.push(pcm)
                elif msg.type == WSMsgType.TEXT:
                    try:
                        data = json.loads(msg.data)
                    except ValueError:
                        continue
                    kind = data.get("type")
                    if kind == "hello":
                        new_rate = int(data.get("sampleRate", 48000))
                        if not 8000 <= new_rate <= 192000:
                            await ws.close(code=4001, message=b"bad sample rate")
                            break
                        try:
                            await loop.run_in_executor(None, self.audio.ensure, new_rate)
                        except Exception as e:  # noqa: BLE001
                            log(f"\x1b[31mCannot open output at {new_rate} Hz: {e}\x1b[0m")
                            await ws.close(code=4002, message=b"audio device error")
                            break
                        rate = new_rate
                        await ws.send_json({"type": "ready", "sampleRate": rate,
                                            "targetMs": self.jb.target_ms})
                    elif kind == "state":
                        self.live = bool(data.get("live"))
                        self.jb.expecting = self.live
        finally:
            stats_task.cancel()
            if self.ws is ws:
                self.ws, self.live = None, False
                self.jb.expecting = False
                log(f"\x1b[33m○\x1b[0m phone disconnected ({self.peer})")
        return ws

    async def _send_stats(self, ws: web.WebSocketResponse) -> None:
        while not ws.closed:
            await asyncio.sleep(0.5)
            try:
                await ws.send_json({"type": "stats", "bufferMs": round(self.jb.fill_ms()),
                                    "underruns": self.jb.underruns, "drops": self.jb.drops})
            except (ConnectionError, RuntimeError):
                return

    async def hud_loop(self) -> None:
        level = 0.0
        while True:
            await asyncio.sleep(0.1)
            level = max(self.peak, level * 0.7)
            self.peak = 0.0
            if self.ws is None:
                state = "\x1b[2m… waiting for phone\x1b[0m"
            elif self.live:
                state = "\x1b[1;32m● LIVE \x1b[0m"
            else:
                state = "\x1b[33m○ MUTED\x1b[0m"
            db = 20 * math.log10(level) if level > 1e-5 else -100.0
            bars = max(0, min(24, int((db + 60) / 60 * 24)))
            color = "31" if db > -3 else "33" if db > -12 else "32"
            meter = f"\x1b[{color}m{'█' * bars}\x1b[0m{'·' * (24 - bars)}"
            rate = f"{self.audio.rate / 1000:g} kHz" if self.audio.rate else "-- kHz"
            hud(f" {state}  {rate}  buf {self.jb.fill_ms():5.1f} ms  [{meter}] {db:6.1f} dB"
                f"  xrun {self.jb.underruns}  drop {self.jb.drops} ")


# --------------------------------------------------------------------------- #
def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="iPhone -> BlackHole 2ch wireless mic relay")
    p.add_argument("--port", type=int, default=8443)
    p.add_argument("--ip", help="LAN IP to advertise / put in the cert (auto-detected)")
    p.add_argument("--latency", type=float, default=50.0, metavar="MS",
                   help="jitter buffer target in ms (default 50; 30-60 is typical)")
    p.add_argument("--max-latency", type=float, default=150.0, metavar="MS",
                   help="drop oldest audio above this buffer fill (default 150)")
    p.add_argument("--device", default="BlackHole 2ch", help="output device name (substring)")
    return p.parse_args()


async def main() -> None:
    args = parse_args()
    dev_idx, dev = find_output_device(args.device)
    ip = args.ip or detect_lan_ip()
    crt, key = ensure_cert(ip)
    token = load_token()

    jb = JitterBuffer(args.latency, max(args.max_latency, args.latency + 20))
    audio = AudioOut(dev_idx, min(2, dev["max_output_channels"]), jb)
    relay = Relay(audio, jb, token)

    app = web.Application()
    app.router.add_get("/", relay.index)
    app.router.add_get("/ws", relay.websocket)
    app.router.add_get("/cert.pem", relay.cert)

    ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    ctx.load_cert_chain(crt, key)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    try:
        await web.TCPSite(runner, "0.0.0.0", args.port, ssl_context=ctx).start()
    except OSError as e:
        sys.exit(f"Cannot listen on port {args.port}: {e.strerror}. "
                 "Is another copy running? Otherwise try --port 9443.")

    url = f"https://{ip}:{args.port}/#k={token}"
    print()
    print_qr(url)
    print(f"\n  \x1b[1m{url}\x1b[0m")
    print(f"  Output → \x1b[1m{dev['name']}\x1b[0m   jitter target {jb.target_ms:g} ms"
          f" (max {jb.max_ms:g} ms)")
    print("  Select 'BlackHole 2ch' as the input in macOS / your browser. Ctrl+C to quit.\n")

    hud_task = asyncio.create_task(relay.hud_loop())
    loop = asyncio.get_running_loop()
    loop.add_signal_handler(signal.SIGTERM, hud_task.cancel)
    try:
        await hud_task
    except asyncio.CancelledError:
        pass
    finally:
        audio.close()
        await runner.cleanup()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
    log("bye.")
