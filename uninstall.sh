#!/bin/bash
# Stops the bridge and removes everything install.sh created.
set -u
LABEL=local.m175nw.bridge
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist" "$HOME/Library/Logs/m175nw-bridge.log"
rm -rf "$HOME/Applications/M175nw Scanner Bridge.app"
echo "Removed."
