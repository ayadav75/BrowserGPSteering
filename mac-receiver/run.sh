#!/bin/sh
# Builds the receiver as a tiny background app and runs it, printing its status here. Ctrl+C stops it.
# It's an .app because macOS only grants Bluetooth to a program with its own Info.plist.
set -e
cd "$(dirname "$0")"
app="PhoneWheel Receiver.app"
bin="$app/Contents/MacOS/phonewheel"
if [ ! -x "$bin" ] || [ receiver.swift -nt "$bin" ] || [ Info.plist -nt "$bin" ]; then
  mkdir -p "$app/Contents/MacOS"
  cp Info.plist "$app/Contents/"
  swiftc -O receiver.swift -o "$bin"
  # Signed with your Apple Development certificate, Bluetooth permission survives rebuilds.
  # shortcut: falls back to ad-hoc signing (permission resets on each rebuild) if there is no certificate.
  codesign --force -s "Apple Development" "$app" 2>/dev/null || codesign --force -s - "$app"
fi
# Replace a receiver that is already running: macOS won't open a second one, so an old version would stay in use.
if pkill -INT -x phonewheel; then
  while pgrep -x phonewheel >/dev/null; do sleep 0.2; done
fi
out="${PHONEWHEEL_LOG:-$(tty)}"
trap 'pkill -INT -x phonewheel' INT TERM
open -W --stdout "$out" --stderr "$out" "$app"
