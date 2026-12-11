#!/bin/zsh
# Builds UsageFollow.app v2.7.5-beta-2 (menu bar only, no Dock icon).
set -e
cd "$(dirname "$0")"
swift build -c release
APP=UsageFollow.app
rm -rf $APP; mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp Resources/AppIcon.icns $APP/Contents/Resources/
if [ -d Resources/ProviderIcons ]; then
    cp -R Resources/ProviderIcons $APP/Contents/Resources/
fi
cp .build/release/UsageFollow $APP/Contents/MacOS/
cat > $APP/Contents/Info.plist <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>UsageFollow</string>
<key>CFBundleIdentifier</key><string>com.local.UsageFollow</string>
<key>CFBundleName</key><string>Usage Follow</string>
<key>CFBundleShortVersionString</key><string>2.7.5-beta-2</string>
<key>CFBundleVersion</key><string>2.7.5-beta-2</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSUIElement</key><true/>
<key>NSSupportsAutomaticTermination</key><false/>
<key>NSSupportsSuddenTermination</key><false/>
<key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
PL
codesign --force --sign - $APP
echo "Built $APP — run: open $APP"
