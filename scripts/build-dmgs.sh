#!/bin/bash
# Builds Apple Silicon, Intel, and universal drag-to-install disk images.
# The three installers must share ONE CFBundleVersion (build number): site-release.sh
# publishes the last .app's build number into every appcast's <sparkle:version>, and
# Sparkle compares that build number, not the marketing version. If each arch got its
# own timestamp, arm64/intel would carry an older build than the appcast and users would
# be offered the "same version" again in a loop.
set -euo pipefail
cd "$(dirname "$0")/.."

export BUILD_NUMBER=${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M%S)}

for arch in arm64 x86_64 universal; do
  echo "Building $arch DMG (build $BUILD_NUMBER)..."
  UNIVERSAL=0 BUILD_ARCH=$arch scripts/build-app.sh
  UNIVERSAL=0 BUILD_ARCH=$arch SKIP_APP_BUILD=1 scripts/build-dmg.sh
done

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" dist/Sluice.app/Contents/Info.plist)
for arch in apple-silicon intel universal; do
  hdiutil verify "dist/Sluice-$version-$arch.dmg"
done
echo "Built all three installers: dist/Sluice-$version-{apple-silicon,intel,universal}.dmg (build $BUILD_NUMBER)"
