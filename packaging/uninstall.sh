#!/bin/sh
# Removes AirMic: app, driver, login item, settings, installer receipts.
#   sudo /Applications/AirMic.app/Contents/Resources/uninstall.sh
set -e
if [ "$(id -u)" != 0 ]; then echo "run with sudo: sudo $0"; exit 1; fi
USER_NAME=$(stat -f %Su /dev/console)

pkill -x AirMic 2>/dev/null || true   # its receiver exits with it; the app restores the previous input on quit
sleep 1
if [ -n "$USER_NAME" ] && [ "$USER_NAME" != root ]; then
  sudo -u "$USER_NAME" defaults delete io.github.levvy0g.airmic 2>/dev/null || true
fi
rm -rf /Applications/AirMic.app /Library/Audio/Plug-Ins/HAL/AirMic.driver
pkgutil --forget io.github.levvy0g.airmic.app >/dev/null 2>&1 || true
pkgutil --forget io.github.levvy0g.airmic.driver >/dev/null 2>&1 || true
launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod 2>/dev/null || true
echo "AirMic removed."
