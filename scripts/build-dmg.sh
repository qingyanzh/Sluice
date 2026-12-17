#!/bin/bash
# Builds dist/Sluice-<version>-<architecture>.dmg: Sluice.app next to an Applications link, for drag-to-install.
# Takes the same environment as build-app.sh; SKIP_APP_BUILD=1 packages an existing dist/Sluice.app
# (whose license key is checked the same way, scripts/ci/license_key.py).
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ${UNIVERSAL:-0} == 1 || ${BUILD_ARCH:-} == universal ]]; then
  echo "Universal installers are no longer published; use BUILD_ARCH=arm64 or x86_64." >&2
  exit 2
fi
if [[ ${SKIP_APP_BUILD:-0} != 1 && -z ${BUILD_ARCH:-} ]]; then
  scripts/build-dmgs.sh
  exit 0
fi

[[ ${SKIP_APP_BUILD:-0} == 1 ]] || scripts/build-app.sh

# SKIP_APP_BUILD packages an app built earlier: check its license key here too.
python3 -I scripts/ci/license_key.py app dist/Sluice.app
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" dist/Sluice.app/Contents/Info.plist)
case ${BUILD_ARCH:-$(uname -m)} in
  arm64|aarch64) arch_label=apple-silicon; expected_arch=arm64 ;;
  x86_64) arch_label=intel; expected_arch=x86_64 ;;
  *) echo "Unsupported DMG architecture: ${BUILD_ARCH:-$(uname -m)}" >&2; exit 2 ;;
esac
for binary in Contents/MacOS/Sluice Contents/MacOS/SluiceHelper Contents/Resources/sluice \
  Contents/Library/LoginItems/SluiceMenuBar.app/Contents/MacOS/SluiceMenuBar \
  Contents/PlugIns/SluiceWidget.appex/Contents/MacOS/SluiceWidget; do
  [[ -f "dist/Sluice.app/$binary" ]] || { echo "$binary is missing. Rebuild the app (scripts/build-app.sh)." >&2; exit 2; }
  actual_arch=$(lipo -archs "dist/Sluice.app/$binary")
  [[ $actual_arch == "$expected_arch" ]] || {
    echo "$binary is $actual_arch; expected only $expected_arch. Rebuild the matching native app." >&2
    exit 2
  }
done
dmg="dist/Sluice-$version-$arch_label.dmg"
stage=$(mktemp -d)
trap 'rm -rf "$stage" "$stage.rw.dmg"' EXIT

ditto dist/Sluice.app "$stage/Sluice.app"
ln -s /Applications "$stage/Applications"
if [[ -d dist/Extensions ]]; then
  ditto dist/Extensions "$stage/扩展"
fi

# Window background: drag arrow and the first-open guide (apps/macos/Icon/make-dmg-background.swift).
mkdir -p "$stage/.background"
swift apps/macos/Icon/make-dmg-background.swift "$stage/.background/bg.png" "$stage/.background/bg@2x.png" >/dev/null
tiffutil -cathidpicheck "$stage/.background/bg.png" "$stage/.background/bg@2x.png" -out "$stage/.background/background.tiff" >/dev/null
rm "$stage/.background/bg.png" "$stage/.background/bg@2x.png"

rm -f "$dmg"
volume="Sluice $version"
rw="$stage.rw.dmg"
hdiutil create -volname "$volume" -srcfolder "$stage" -fs HFS+ -format UDRW -ov "$rw" >/dev/null
mount=$(hdiutil attach -readwrite -noverify -noautoopen "$rw" | awk -F'\t' '/\/Volumes\//{print $NF; exit}')
# Lay out the Finder window: 128-point icons, the app on the left, Applications on the right.
if ! osascript <<APPLESCRIPT >/dev/null 2>&1
tell application "Finder"
  tell disk "$(basename "$mount")"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 860, 608}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 128
    set text size of opts to 13
    set background picture of opts to file ".background:background.tiff"
    set position of item "Sluice.app" of container window to {170, 170}
    set position of item "Applications" of container window to {490, 170}
    if exists item "扩展" of container window then set position of item "扩展" of container window to {330, 330}
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT
then
  echo "warning: Finder could not lay out the DMG window (allow Terminal to control Finder); using the default layout" >&2
fi
chflags hidden "$mount/.background" 2>/dev/null || true
sync
hdiutil detach "$mount" -quiet || hdiutil detach "$mount" -force -quiet
hdiutil convert "$rw" -format UDZO -imagekey zlib-level=9 -ov -o "$dmg" >/dev/null
rm -f "$rw"
[[ ${SIGN_IDENTITY:--} != - ]] && codesign --force --timestamp --sign "$SIGN_IDENTITY" "$dmg"
echo "built $dmg"
