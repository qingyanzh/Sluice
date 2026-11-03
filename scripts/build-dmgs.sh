#!/bin/bash
# Builds Apple Silicon, Intel, and universal drag-to-install disk images.
set -euo pipefail
cd "$(dirname "$0")/.."

for arch in arm64 x86_64 universal; do
  echo "Building $arch DMG..."
  UNIVERSAL=0 BUILD_ARCH=$arch scripts/build-app.sh
  UNIVERSAL=0 BUILD_ARCH=$arch SKIP_APP_BUILD=1 scripts/build-dmg.sh
done

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" dist/Sluice.app/Contents/Info.plist)
for arch in apple-silicon intel universal; do
  hdiutil verify "dist/Sluice-$version-$arch.dmg"
done
echo "Built all three installers: dist/Sluice-$version-{apple-silicon,intel,universal}.dmg"
