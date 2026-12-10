#!/bin/bash
# Docktave installer / updater. Double-click (or right-click > Open the first time).
# Builds the new version FIRST, then replaces the previous one.
# To update: replace Docktave.swift (and bump VERSION below), then double-click again.
# The app is signed with a permanent local certificate, so macOS keeps its permissions
# (Accessibility, System Audio) across updates.
cd "$(dirname "$0")" || exit 1
BUNDLE_ID="local.dockbeat"
DEST="/Applications/Docktave.app"
VERSION="1.66"
SIGN_NAME="DockBeat Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
WORK="$(mktemp -d)"
LOG="$WORK/build.log"

pause() { read -n 1 -s -r -p "Press any key to close..."; echo; }

echo "== Docktave $VERSION installer =="

# 1. Compiler
if ! command -v swiftc >/dev/null 2>&1; then
  echo "Apple's command line tools are needed. A popup will ask you to install them."
  echo "When that finishes, double-click this installer again."
  xcode-select --install
  pause; exit 0
fi

# 2. Build into a temp folder (the old version stays untouched if this fails)
APP="$WORK/Docktave.app"
mkdir -p "$APP/Contents/MacOS"
echo "Building..."
# Built for macOS 26 and later, whatever this Mac's tools default to (a newer SDK than the system
# would otherwise make an app this Mac refuses to open).
ARCH="$(uname -m)"
if ! swiftc -O -swift-version 5 -target "$ARCH-apple-macos26.0" Docktave.swift -o "$APP/Contents/MacOS/Docktave" >"$LOG" 2>&1; then
  echo ""
  echo "BUILD FAILED. Your existing version (if any) was left in place."
  echo "---- error output ----"
  cat "$LOG"
  echo "----------------------"
  echo "Please send me this text."
  pause; exit 1
fi

# App icon + menu bar icon (optional files next to this installer)
mkdir -p "$APP/Contents/Resources"
if [ -f icon_1024.png ] && command -v iconutil >/dev/null 2>&1; then
  ICONSET="$WORK/AppIcon.iconset"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null 2>&1
    sips -z $((s*2)) $((s*2)) icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null 2>&1
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" >/dev/null 2>&1
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Docktave</string>
  <key>CFBundleDisplayName</key><string>Docktave</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>Docktave</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Docktave hides the real Dock while the replica dances, and brings it back afterwards.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Docktave makes the Dock icons dance to the sound your Mac plays.</string>
</dict>
</plist>
PLIST

# 3. Sign with a permanent local certificate (created once) so permissions survive updates
ensure_identity() {
  security find-certificate -c "$SIGN_NAME" "$KEYCHAIN" >/dev/null 2>&1 && return 0
  echo "Creating Docktave's local signing certificate (one time)."
  echo "macOS may ask for your password to trust it."
  local T; T="$(mktemp -d)"
  cat > "$T/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $SIGN_NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$T/cert.cnf" \
    -keyout "$T/key.pem" -out "$T/cert.pem" >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  openssl pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" -out "$T/id.p12" \
    -passout pass:dockbeat >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  security import "$T/id.p12" -k "$KEYCHAIN" -P dockbeat -T /usr/bin/codesign >/dev/null 2>&1 || { rm -rf "$T"; return 1; }
  security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$T/cert.pem" >/dev/null 2>&1
  rm -rf "$T"
  security find-certificate -c "$SIGN_NAME" "$KEYCHAIN" >/dev/null 2>&1
}

SIGNED_WITH="certificate"
if ensure_identity && codesign --force --deep --sign "$SIGN_NAME" "$APP" >/dev/null 2>&1; then
  :
else
  # Fallback: ad-hoc signature with a fixed designated requirement (the app's identifier)
  SIGNED_WITH="ad-hoc"
  codesign --force --deep --sign - -r="designated => identifier \"$BUNDLE_ID\"" "$APP" >/dev/null 2>&1
fi

# 4. Replace the previous version. Permissions are only reset if the app's identity changed.
OLD_VER=""
OLD_DR=""
PREV="$DEST"
[ -d "$PREV" ] || PREV="/Applications/DockBeat.app"     # the same app, under its earlier name
if [ -d "$PREV" ]; then
  OLD_VER="$(defaults read "$PREV/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo 0)"
  OLD_DR="$(codesign -d -r- "$PREV" 2>&1 | grep 'designated')"
fi
NEW_DR="$(codesign -d -r- "$APP" 2>&1 | grep 'designated')"

osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1
pkill -x Docktave >/dev/null 2>&1
pkill -x DockBeat >/dev/null 2>&1
sleep 1
rm -rf "$DEST" "$HOME/Applications/Docktave.app" "$HOME/Desktop/Docktave.app"
rm -rf "/Applications/DockBeat.app" "$HOME/Applications/DockBeat.app" "$HOME/Desktop/DockBeat.app"
[ -n "$OLD_VER" ] && echo "Replaced previous version $OLD_VER."

KEEP_PERMS=0
if [ -n "$OLD_DR" ] && [ "$OLD_DR" = "$NEW_DR" ]; then
  KEEP_PERMS=1
  echo "Permissions kept (same app identity)."
else
  tccutil reset All "$BUNDLE_ID" >/dev/null 2>&1
fi

# 5. Install and launch
cp -R "$APP" "$DEST" || { echo "Could not copy to /Applications."; pause; exit 1; }
xattr -cr "$DEST" >/dev/null 2>&1
chmod +x "$DEST/Contents/MacOS/Docktave"
# Tell Finder about the new app right away (no stale "can't open" badge from an earlier attempt)
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST" >/dev/null 2>&1
rm -rf "$WORK"
open "$DEST"
echo ""
echo "Installed Docktave $VERSION in /Applications (signed: $SIGNED_WITH)."
echo ""
if [ "$KEEP_PERMS" = "1" ]; then
  echo "All set. Your permissions were kept, nothing to re-grant."
else
  sleep 2
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  echo "ONE-TIME setup. In System Settings > Privacy & Security > Accessibility,"
  echo "switch ON Docktave (opened for you). Future updates will keep this permission."
  echo "If Docktave is listed but looks wrong, remove it with the - button and add it again with +."
fi
echo ""
echo "Test: play music, put the pointer on the Dock and swipe up with two fingers. Swipe down on the Dock to stop. First time: allow Screen Recording for Docktave (it hides the real Dock seamlessly), then switch it on again."

# Success. If there is nothing left to do, close this Terminal window by itself.
# (A first-time setup keeps the window open: it has instructions to follow.)
if [ "$KEEP_PERMS" = "1" ] && [ -z "$DOCKTAVE_KEEP_WINDOW" ]; then
  echo ""
  echo "This window closes by itself..."
  MY_TTY="$(tty)"
  # After this script has exited, close exactly this window (found by its terminal device).
  nohup /bin/sh -c "sleep 1.5; osascript -e 'tell application \"Terminal\" to close (every window whose tty of selected tab is \"$MY_TTY\")' " >/dev/null 2>&1 &
  exit 0
fi
pause
