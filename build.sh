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
