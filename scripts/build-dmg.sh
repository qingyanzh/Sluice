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
trap 'rm -rf "$stage"' EXIT

ditto dist/Sluice.app "$stage/Sluice.app"
ln -s /Applications "$stage/Applications"

rm -f "$dmg"
hdiutil create -volname "Sluice $version" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$dmg" >/dev/null
[[ ${SIGN_IDENTITY:--} != - ]] && codesign --force --timestamp --sign "$SIGN_IDENTITY" "$dmg"
echo "built $dmg"
