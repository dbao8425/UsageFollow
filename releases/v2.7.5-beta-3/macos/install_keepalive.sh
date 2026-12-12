#!/bin/zsh
# Optional: relaunch Usage Follow automatically if macOS kills it (exit != 0).
# Quitting from the app's "Thoát" button exits 0 and is NOT relaunched.
# Usage: ./install_keepalive.sh [/path/to/UsageFollow.app]   |   ./install_keepalive.sh --remove
set -e
LABEL=com.local.UsageFollow.keepalive
PLIST=$HOME/Library/LaunchAgents/$LABEL.plist
if [ "$1" = "--remove" ]; then
  launchctl bootout gui/$(id -u) "$PLIST" 2>/dev/null || true
  rm -f "$PLIST"; echo "Removed."; exit 0
fi
APP=${1:-$(cd "$(dirname "$0")" && pwd)/UsageFollow.app}
BIN="$APP/Contents/MacOS/UsageFollow"
[ -x "$BIN" ] || { echo "Not found: $BIN"; exit 1; }
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>$BIN</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
<key>ThrottleInterval</key><integer>10</integer>
</dict></plist>
PL
launchctl bootout gui/$(id -u) "$PLIST" 2>/dev/null || true
launchctl bootstrap gui/$(id -u) "$PLIST"
echo "Installed keep-alive for $APP"
