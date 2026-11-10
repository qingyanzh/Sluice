#!/bin/bash
# Builds dist/Sluice-<version>.dmg: Sluice.app next to an Applications link, for drag-to-install.
# Takes the same environment as build-app.sh; SKIP_APP_BUILD=1 packages an existing dist/Sluice.app.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ${SKIP_APP_BUILD:-0} != 1 && -z ${BUILD_ARCH:-} && ${UNIVERSAL:-0} != 1 ]]; then
  scripts/build-dmgs.sh
  exit 0
fi

[[ ${SKIP_APP_BUILD:-0} == 1 ]] || scripts/build-app.sh

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" dist/Sluice.app/Contents/Info.plist)
if [[ ${UNIVERSAL:-0} == 1 && -z ${BUILD_ARCH:-} ]]; then
  dmg="dist/Sluice-$version.dmg"
else
  case ${BUILD_ARCH:-$(uname -m)} in
    arm64|aarch64) arch_label=apple-silicon ;;
    x86_64) arch_label=intel ;;
    universal) arch_label=universal ;;
    *) echo "Unsupported DMG architecture: ${BUILD_ARCH:-$(uname -m)}" >&2; exit 2 ;;
  esac
  dmg="dist/Sluice-$version-$arch_label.dmg"
fi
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
