#!/bin/sh
# Wraps the debug build in an app bundle, so Accessibility Inspector and other tools can target it.
set -e
cd "$(dirname "$0")"
swift build
A=.build/SidebarList.app/Contents
mkdir -p "$A/MacOS"
cp .build/debug/SidebarList "$A/MacOS/SidebarList"
cat > "$A/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>test.sluice.experiment.sidebarlist</string>
<key>CFBundleName</key><string>SidebarList</string>
<key>CFBundleExecutable</key><string>SidebarList</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
</dict></plist>
P
codesign -s - --force .build/SidebarList.app >/dev/null 2>&1 || true
echo "$PWD/.build/SidebarList.app"
