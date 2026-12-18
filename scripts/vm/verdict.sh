#!/bin/bash
# Host: puts this checkout's core and app into the test VM for checking the network verdict's
# pages in a real window (docs/acceptance.md 1.1.2). Builds both (NO_BUILD=1 skips it),
# assembles a bare test bundle so the English interface can be read (en.lproj; this is not
# the release package: no Helper, no menu bar app, no signing identity), and copies it with
# scripts/vm/verdict/ and the fake portal to ~/verdict in $SLUICE_VM (default sluice-test).
# Then, in the VM: ~/verdict/tour.sh <name> [zh|en] [light|dark]. MENUBAR=1 adds the menu bar
# helper (status menu on its real path; then start the app with MENUBAR=1 app.sh start ...).
set -euo pipefail
cd "$(dirname "$0")/../.."
. scripts/vm/common.sh
out=${TMPDIR:-/tmp}/sluice-verdict-check
rm -rf "$out"; mkdir -p "$out"
# RELEASE=1: the app in its release configuration, for timings (perf.sh); default debug.
config=debug; [[ ${RELEASE:-} == 1 ]] && config=release
if [[ ${NO_BUILD:-} != 1 ]]; then cargo build --release; (cd apps/macos && swift build -c "$config"); fi
app=$out/SluiceCheck.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
cp "apps/macos/.build/$config/SluiceApp" "$app/Contents/MacOS/SluiceApp"
ditto "$(find apps/macos/.build -maxdepth 4 -name Sparkle.framework -path "*$([[ $config == release ]] && echo Release || echo Debug)*" | head -1)" "$app/Contents/Frameworks/Sparkle.framework"
cp -R apps/macos/Localization/en.lproj apps/macos/Localization/zh-Hans.lproj "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Sluice</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
  <key>CFBundleIdentifier</key><string>dev.sluice.Sluice.vmcheck</string>
  <key>CFBundleExecutable</key><string>SluiceApp</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.0.0</string>
  <key>CFBundleVersion</key><string>0</string>
  <key>LSMinimumSystemVersion</key><string>26.1</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --deep -s - "$app/Contents/Frameworks/Sparkle.framework" 2>/dev/null
# The desktop widgets, under the test bundle's id (an extension's id extends its app's).
widget="$app/Contents/PlugIns/SluiceWidget.appex"
mkdir -p "$widget/Contents/MacOS" "$widget/Contents/Resources"
cp "apps/macos/.build/$config/SluiceWidget" "$widget/Contents/MacOS/SluiceWidget"
cp apps/macos/Widget/Info.plist "$widget/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.sluice.Sluice.vmcheck.Widget" "$widget/Contents/Info.plist"
cp -R apps/macos/Localization/en.lproj apps/macos/Localization/zh-Hans.lproj "$widget/Contents/Resources/"
codesign --force -s - --entitlements apps/macos/Entitlements/Widget.entitlements "$widget"
# MENUBAR=1: the menu bar helper as the release has it, to check the status menu on its real
# path (the helper accepts only an app whose id is dev.sluice.Sluice: MenuPeerIdentity).
if [[ ${MENUBAR:-} == 1 ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.sluice.Sluice" "$app/Contents/Info.plist"
  menu_app="$app/Contents/Library/LoginItems/SluiceMenuBar.app"
  mkdir -p "$menu_app/Contents/MacOS"
  cp "apps/macos/.build/$config/SluiceMenuBar" "$menu_app/Contents/MacOS/SluiceMenuBar"
  cat > "$menu_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>dev.sluice.Sluice.MenuBar</string>
  <key>CFBundleExecutable</key><string>SluiceMenuBar</string>
  <key>CFBundleName</key><string>SluiceMenuBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>26.1</string>
</dict>
</plist>
PLIST
  codesign --force -s - "$menu_app"
fi
codesign --force -s - "$app" 2>/dev/null
cp target/release/sluice scripts/vm/verdict/*.sh scripts/vm/verdict/*.conf scripts/vm/verdict/*.py scripts/vm/verdict/*.applescript "$out/"
swiftc -O -o "$out/fakeportal" scripts/vm/captive/fakeportal.swift
swiftc -O -o "$out/mouse" scripts/vm/verdict/mouse.swift
vm_start; vm_wait_ssh
vm_ssh 'rm -rf ~/verdict.new && mkdir -p ~/verdict.new'
tar -C "$out" -cf - . | vm_ssh 'tar -C ~/verdict.new -xf - && mkdir -p ~/verdict/shots && rsync -a ~/verdict.new/ ~/verdict/ && rm -rf ~/verdict.new'
echo "copied to $VM:~/verdict"
