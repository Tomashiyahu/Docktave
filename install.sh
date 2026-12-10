#!/bin/bash
# Docktave: install or update in one line (Terminal):
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/Tomashiyahu/Docktave/main/install.sh)"
# Downloads the newest Docktave and builds it on this Mac (nothing to unzip, no Gatekeeper prompts).
set -e
REPO="Tomashiyahu/Docktave"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "Downloading Docktave..."
curl -fsSL "https://github.com/$REPO/archive/refs/heads/main.zip" -o "$TMP/docktave.zip"
ditto -x -k "$TMP/docktave.zip" "$TMP"
DIR="$(dirname "$(find "$TMP" -name Install_Docktave.command -maxdepth 3 | head -1)")"
[ -f "$DIR/Install_Docktave.command" ] || { echo "The download has no installer. Please try again later."; exit 1; }
cd "$DIR"
DOCKTAVE_KEEP_WINDOW=1 bash ./Install_Docktave.command
