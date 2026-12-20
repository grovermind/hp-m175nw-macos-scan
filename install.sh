#!/bin/bash
# Builds the bridge, finds the printer, and starts it at login.
# usage: ./install.sh [--host <printer-host> --uuid <printer-uuid>]
set -euo pipefail
cd "$(dirname "$0")"

LABEL=local.m175nw.bridge
APP="$HOME/Applications/M175nw Scanner Bridge.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/m175nw-bridge.log"
HOST="" UUID="" NAME="HP LaserJet 100 colorMFP M175nw"
while [ $# -ge 2 ]; do
  case "$1" in --host) HOST=$2 ;; --uuid) UUID=$2 ;; *) echo "unknown option $1" >&2; exit 2 ;; esac
  shift 2
done

# dns-sd never exits by itself, so give it a few seconds and read what it found.
dnssd() { local out pid; out=$(mktemp); /usr/bin/dns-sd "$@" >"$out" 2>&1 & pid=$!; sleep 3; kill $pid; wait $pid 2>/dev/null || true; /bin/cat "$out"; rm -f "$out"; }

if [ -z "$HOST" ] || [ -z "$UUID" ]; then
  echo "Looking for the printer..."
  INSTANCE=$(dnssd -B _ipp._tcp local. | sed -n 's/.*_ipp\._tcp\. *\(.*M175.*\)$/\1/p' | head -1)
  [ -n "$INSTANCE" ] || { echo "No M175 found. Is it on and on this network? Or pass --host and --uuid." >&2; exit 1; }
  INFO=$(dnssd -L "$INSTANCE" _ipp._tcp local.)
  HOST=$(sed -n 's/.*can be reached at \(.*\)\.:[0-9]* .*/\1/p' <<<"$INFO" | head -1)
  UUID=$(sed -n 's/.*UUID=\([0-9A-Fa-f-]*\).*/\1/p' <<<"$INFO" | head -1)
  [ -n "$HOST" ] && [ -n "$UUID" ] || { echo "Found \"$INSTANCE\" but could not read its address." >&2; exit 1; }
  echo "Found \"$INSTANCE\" at $HOST"
fi

swift build -c release --product m175-bridge
BIN="$(swift build -c release --show-bin-path)/m175-bridge"

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
mkdir -p "$APP/Contents/MacOS" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cp "$BIN" "$APP/Contents/MacOS/m175-bridge"
cp Info.plist "$APP/Contents/Info.plist"
# A stable signature lets macOS remember the Local Network permission across rebuilds.
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID Application/ {print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP"

rm -f "$PLIST"
plutil -create xml1 "$PLIST"
plutil -insert Label -string "$LABEL" "$PLIST"
plutil -insert ProgramArguments -json '[]' "$PLIST"
for a in "$APP/Contents/MacOS/m175-bridge" --host "$HOST" --uuid "$UUID" --name "$NAME"; do plutil -insert ProgramArguments -string "$a" -append "$PLIST"; done
plutil -insert AssociatedBundleIdentifiers -string "$LABEL" "$PLIST"
plutil -insert RunAtLoad -bool true "$PLIST"
plutil -insert KeepAlive -bool true "$PLIST"
plutil -insert StandardOutPath -string "$LOG" "$PLIST"
plutil -insert StandardErrorPath -string "$LOG" "$PLIST"
for _ in 1 2 3 4 5; do launchctl bootstrap "gui/$UID" "$PLIST" 2>/dev/null && break; sleep 1; done
launchctl print "gui/$UID/$LABEL" >/dev/null || { echo "Could not start the bridge." >&2; exit 1; }

cat <<MSG
Installed. Open Image Capture and look for "$NAME".
If macOS asks whether "M175nw Scanner Bridge" may find devices on your local network, click Allow.
Log: $LOG
MSG
