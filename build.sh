#!/bin/zsh
# Builds WinMac and bundles it into build/WinMac.app
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/WinMac.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/WinMac "$APP/Contents/MacOS/WinMac"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>WinMac</string>
  <key>CFBundleIdentifier</key><string>local.winmac</string>
  <key>CFBundleExecutable</key><string>WinMac</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>NSDesktopFolderUsageDescription</key><string>WinMac shows your Desktop files as icons.</string>
</dict></plist>
EOF
codesign --force --sign - -r="designated => identifier \"local.winmac\"" "$APP" >/dev/null 2>&1 || true
echo "Built $APP"

# Install to ~/Applications and start at login (restarted if it crashes; "Quit WinMac" keeps it quit).
DEST="$HOME/Applications/WinMac.app"
AGENT="$HOME/Library/LaunchAgents/local.winmac.plist"
launchctl bootout "gui/$(id -u)/local.winmac" 2>/dev/null || true
pkill -f "WinMac.app/Contents/MacOS/WinMac" 2>/dev/null || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$DEST" && cp -R "$APP" "$DEST"
cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.winmac</string>
  <key>ProgramArguments</key><array><string>$DEST/Contents/MacOS/WinMac</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$AGENT"
echo "Installed $DEST (starts at login)"
