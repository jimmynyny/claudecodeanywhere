#!/bin/bash
# Build and install the Claude Code Anywhere menu bar icon as a per-user launchd job.
# The app is compiled from apps/menubar/main.swift on this Mac, so nothing is downloaded
# and nothing needs notarizing. It starts at login and after every (re)install.
#
#   scripts/install-menubar.sh               build, install, start
#   scripts/install-menubar.sh --if-changed  do nothing when the installed build is current
#                                            (the agent runs this each time it starts)
#   scripts/install-menubar.sh --uninstall   stop it and remove it
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="com.claudecodeanywhere.menubar"
APP_DIR="$HOME/Library/Application Support/ClaudeCodeAnywhere"
APP="$APP_DIR/CCA Menu Bar.app"
BIN="$APP/Contents/MacOS/CCAMenuBar"
STAMP="$APP_DIR/menubar.build"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOGDIR="$HOME/Library/Logs/ClaudeCodeAnywhere"
SRC="$REPO/apps/menubar/main.swift"
DOMAIN="gui/$(id -u)"
MODE="${1:-}"

loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
unload() {
  loaded || return 0
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do loaded || return 0; sleep 1; done
}

if [ "$MODE" = "--uninstall" ]; then
  unload
  rm -f "$PLIST" "$STAMP"
  rm -rf "$APP"
  echo "removed $LABEL"
  exit 0
fi

# The stamp covers everything that decides what gets built and how it is launched.
WANT="$(cat "$SRC" "$0" | shasum -a 256 | cut -d' ' -f1)"
if [ "$MODE" = "--if-changed" ] && [ -x "$BIN" ] && [ -f "$PLIST" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$WANT" ]; then
  # Current build. Start it if it is installed but not loaded (it stays quit only until the next login).
  loaded || launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null || true
  exit 0
fi

# Go through xcrun so that the compiler gets the macOS SDK; the bare toolchain binary cannot find
# the standard library when it is started from launchd.
if xcrun --sdk macosx -f swiftc >/dev/null 2>&1; then SWIFTC=(xcrun --sdk macosx swiftc)
elif command -v swiftc >/dev/null 2>&1; then SWIFTC=(swiftc)
else SWIFTC=(); fi
if [ ${#SWIFTC[@]} -eq 0 ]; then
  echo "swiftc not found (it comes with the Xcode Command Line Tools: xcode-select --install); menu bar icon not installed" >&2
  exit 1
fi

BUILD="$(mktemp -d /tmp/cca-menubar-build.XXXX)"
trap 'rm -rf "$BUILD"' EXIT
mkdir -p "$BUILD/CCA Menu Bar.app/Contents/MacOS" "$LOGDIR" "$HOME/Library/LaunchAgents" "$APP_DIR"
"${SWIFTC[@]}" -O -o "$BUILD/CCA Menu Bar.app/Contents/MacOS/CCAMenuBar" "$SRC" 2>"$BUILD/swiftc.log" || {
  echo "the menu bar app did not compile:" >&2; tail -20 "$BUILD/swiftc.log" >&2; exit 1; }
cat > "$BUILD/CCA Menu Bar.app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>CCA Menu Bar</string>
  <key>CFBundleExecutable</key><string>CCAMenuBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF
codesign --force --sign - "$BUILD/CCA Menu Bar.app" 2>/dev/null || true
# A build that cannot even report the state must not replace a working one.
"$BUILD/CCA Menu Bar.app/Contents/MacOS/CCAMenuBar" --print-state >/dev/null

unload
rm -rf "$APP"
mv "$BUILD/CCA Menu Bar.app" "$APP"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key><false/>
  </dict>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOGDIR/menubar.log</string>
  <key>StandardErrorPath</key><string>$LOGDIR/menubar.log</string>
</dict>
</plist>
EOF
launchctl bootstrap "$DOMAIN" "$PLIST"
echo "$WANT" > "$STAMP"
echo "installed $LABEL ($APP)"
