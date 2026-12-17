#!/usr/bin/env bash
# One-command launcher: checks deps, builds .venv, starts the relay.
# Extra args pass through to server.py, e.g.  ./start.sh --latency 40 --port 9443
set -euo pipefail
cd "$(dirname "$0")"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m%s\033[0m\n' "$*" >&2; exit 1; }

[[ "$(uname -s)" == "Darwin" ]] || die "macOS only."
command -v brew >/dev/null || die "Homebrew missing. Install from https://brew.sh then re-run."

# PortAudio (sounddevice's backend)
if ! brew list --formula portaudio >/dev/null 2>&1; then
  bold "Installing portaudio…"
  brew install portaudio
fi

# BlackHole 2ch virtual audio device
if [[ ! -d "/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver" ]]; then
  bold "BlackHole 2ch is not installed."
  read -r -p "Install it now with Homebrew (asks for your password)? [y/N] " ans
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    brew install blackhole-2ch
    echo "Restarting CoreAudio so the new device appears…"
    sudo killall -9 coreaudiod || true
    sleep 2
  else
    die $'Install manually, then re-run:\n    brew install blackhole-2ch\n    sudo killall -9 coreaudiod'
  fi
fi

# Python venv (rebuilt only when requirements.txt changes)
PY="$(command -v python3 || true)"
[[ -n "$PY" ]] || die "python3 not found. Install with: brew install python"
"$PY" -c 'import sys; sys.exit(sys.version_info < (3, 9))' || die "Python 3.9+ required."

if [[ ! -x .venv/bin/python ]]; then
  bold "Creating .venv…"
  "$PY" -m venv .venv
fi
STAMP=.venv/.requirements.sha
SUM="$(shasum requirements.txt | cut -d' ' -f1)"
if [[ ! -f "$STAMP" || "$(cat "$STAMP")" != "$SUM" ]]; then
  bold "Installing Python dependencies…"
  .venv/bin/python -m pip install --quiet --upgrade pip
  .venv/bin/python -m pip install --quiet -r requirements.txt
  echo "$SUM" > "$STAMP"
fi

exec .venv/bin/python server.py "$@"
