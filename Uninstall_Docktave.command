#!/bin/bash
# Completely removes Docktave (app, settings, login item, permissions).
BUNDLE_ID="local.dockbeat"
echo "== Docktave uninstaller =="
osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1
pkill -x Docktave >/dev/null 2>&1
pkill -x DockBeat >/dev/null 2>&1
sleep 1
rm -rf "/Applications/DockBeat.app" "/Applications/Docktave.app" "$HOME/Applications/Docktave.app" "$HOME/Desktop/Docktave.app"
rm -f "$HOME/Library/Preferences/$BUNDLE_ID.plist" "$HOME/Library/LaunchAgents/$BUNDLE_ID.plist"
tccutil reset All "$BUNDLE_ID" >/dev/null 2>&1
echo "Docktave has been removed."
read -n 1 -s -r -p "Press any key to close..."; echo
