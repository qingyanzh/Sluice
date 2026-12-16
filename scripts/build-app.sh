#!/bin/bash
# Builds dist/Sluice.app: the SwiftUI app with the Rust core embedded in Contents/Resources
# Sparkle.framework in Contents/Frameworks, and the menu bar app in Contents/Library/LoginItems.
#
# Environment (all optional):
#   VERSION=1.2.3          CFBundleShortVersionString (default: Cargo.toml version; a leading "v" is dropped)
#   BUILD_NUMBER=42        CFBundleVersion (default: UTC timestamp); Sparkle compares this
#   BUILD_ARCH=arm64|x86_64  explicit target architecture (for build-dmgs.sh)
#   SIGN_IDENTITY="Developer ID Application: …"   sign with hardened runtime (default: ad-hoc "-")
#   SPARKLE_ED_PUBLIC_KEY  override resources/sparkle-public-key.txt for verifying updates
#   SPARKLE_FEED_URL       SUFeedURL (default: the build architecture’s official feed)
#   LICENSE_PUBLIC_KEY     base64 Ed25519 key the app verifies licenses with
#                          (GET https://sluice.top/api/v1/license/public-key). Required: a missing or
#                          invalid key fails the build (scripts/ci/license_key.py), because an app
#                          without one runs `unchecked` and checks no license at all.
#   ALLOW_UNLICENSED_BUILD=1  development builds only: build without a key, on purpose. Never the default.
#   RELEASE_BUILD=1        declares a release build (release.yml, docs/release.md 0.3); it forbids
#                          ALLOW_UNLICENSED_BUILD, so a release always carries a valid key.
#   SLUICE_API_URL         account API (default: https://sluice.top/api)
set -euo pipefail
cd "$(dirname "$0")/.."
# Check the license key before the long build, and the finished Info.plist again below.
python3 -I scripts/ci/license_key.py key

version=${VERSION:-$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)}
version=${version#v}
# Stamp the same version into the Rust core (build.rs reads SLUICE_VERSION; without it the
# core falls back to Cargo.toml's version). This keeps the core's crash reports and UA in
# lock-step with the app even when VERSION/tag overrides Cargo.toml.
export SLUICE_VERSION="$version"
build=${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M%S)}
identity=${SIGN_IDENTITY:--}
network_extension=${NETWORK_EXTENSION:-0}
build_arch=${BUILD_ARCH:-host}
if [[ $network_extension == 1 ]]; then
  if [[ $identity == - || -z ${TEAM_ID:-} || -z ${APP_PROVISIONING_PROFILE:-} || -z ${TUNNEL_PROVISIONING_PROFILE:-} ]]; then
    echo "Network Extension packaging requires SIGN_IDENTITY, TEAM_ID, APP_PROVISIONING_PROFILE and TUNNEL_PROVISIONING_PROFILE. Use the default helper build for ad-hoc installation." >&2
    exit 1
  fi
  for profile in "$APP_PROVISIONING_PROFILE" "$TUNNEL_PROVISIONING_PROFILE"; do
    [[ -f $profile ]] || { echo "Provisioning profile not found: $profile" >&2; exit 1; }
  done
fi
export SLUICE_BUILD_EXTENSION=$network_extension
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-26.1}
if [[ ${UNIVERSAL:-0} == 1 || $build_arch == universal ]]; then
  echo "Universal installers are no longer published; use BUILD_ARCH=arm64 or x86_64." >&2
  exit 2
fi
feed_arch=$build_arch
[[ $feed_arch != host ]] || feed_arch=$(uname -m)
feed=${SPARKLE_FEED_URL:-https://sluice.top/downloads/appcast-$feed_arch.xml}
case $build_arch in
arm64)
  rustup target add aarch64-apple-darwin >/dev/null
  cargo build --release --target aarch64-apple-darwin
  export SLUICE_CORE_LIB_DIR="$PWD/target/aarch64-apple-darwin/release"
  core=target/aarch64-apple-darwin/release/sluice
  swift_args=(-c release --arch arm64)
  ;;
x86_64)
  rustup target add x86_64-apple-darwin >/dev/null
  cargo build --release --target x86_64-apple-darwin
  export SLUICE_CORE_LIB_DIR="$PWD/target/x86_64-apple-darwin/release"
  core=target/x86_64-apple-darwin/release/sluice
  swift_args=(-c release --arch x86_64)
  ;;
host)
  cargo build --release
  export SLUICE_CORE_LIB_DIR="$PWD/target/release"
  core=target/release/sluice
  swift_args=(-c release)
  ;;
*) echo "Unsupported BUILD_ARCH: $build_arch (use arm64 or x86_64)" >&2; exit 2 ;;
esac
# --disable-sandbox: SwiftPM's manifest/plugin sandbox (sandbox-exec) is unavailable in
# sandboxed/CI harnesses and fails with "sandbox_apply: Operation not permitted". The
# Package.swift here is trusted, so building without that nested sandbox is safe.
(cd apps/macos && swift build --disable-sandbox "${swift_args[@]}")
bin=$(cd apps/macos && swift build --disable-sandbox "${swift_args[@]}" --show-bin-path)
bin=apps/macos/${bin#"$PWD/apps/macos/"}

app=dist/Sluice.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks" "$app/Contents/Library/LaunchDaemons"
cp "$bin/SluiceApp" "$app/Contents/MacOS/Sluice"
# Privileged helper for enhanced mode, registered by the app with SMAppService (docs/architecture.md section 8).
cp "$bin/SluiceHelper" "$app/Contents/MacOS/SluiceHelper"
cp apps/macos/Helper/dev.sluice.Sluice.helper.plist "$app/Contents/Library/LaunchDaemons/"
# Menu-bar-only app: the main app launches it with --app-pid (MenuBarBridge.swift).
menu_app="$app/Contents/Library/LoginItems/SluiceMenuBar.app"
mkdir -p "$menu_app/Contents/MacOS" "$menu_app/Contents/Resources"
cp "$bin/SluiceMenuBar" "$menu_app/Contents/MacOS/SluiceMenuBar"
cp apps/macos/Icon/Sluice.icns "$menu_app/Contents/Resources/Sluice.icns"
cat > "$menu_app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>dev.sluice.Sluice.MenuBar</string>
  <key>CFBundleExecutable</key><string>SluiceMenuBar</string>
  <key>CFBundleName</key><string>SluiceMenuBar</string>
  <key>CFBundleIconFile</key><string>Sluice</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>26.1</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
</dict>
</plist>
PLIST
# Desktop widgets (WidgetKit extension; apps/macos/Sources/SluiceWidget, design-system.md 9.4).
# Its id is under the app's; the system lists it in the widget gallery once the app has run.
widget="$app/Contents/PlugIns/SluiceWidget.appex"
mkdir -p "$widget/Contents/MacOS" "$widget/Contents/Resources"
cp "$bin/SluiceWidget" "$widget/Contents/MacOS/SluiceWidget"
cp apps/macos/Widget/Info.plist "$widget/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build" "$widget/Contents/Info.plist"
cp -R apps/macos/Localization/en.lproj apps/macos/Localization/zh-Hans.lproj "$widget/Contents/Resources/"
# Cached SwiftPM artifacts can have framework symlinks flattened into copies.
# Copy the canonical version and rebuild the links before signing.
framework="$app/Contents/Frameworks/Sparkle.framework"
ditto "$bin/Sparkle.framework/Versions/B" "$framework/Versions/B"
ln -s B "$framework/Versions/Current"
for entry in Autoupdate Sparkle Headers Modules PrivateHeaders Resources Updater.app XPCServices; do
  ln -s "Versions/Current/$entry" "$framework/$entry"
done
cp "$core" "$app/Contents/Resources/sluice"
cp resources/geoip-LICENSE "$app/Contents/Resources/geoip-LICENSE"
cp resources/iso-codes-LICENSE "$app/Contents/Resources/iso-codes-LICENSE"
cp resources/README.md "$app/Contents/Resources/geoip-NOTICE.md"
cp apps/macos/Icon/Sluice.icns "$app/Contents/Resources/Sluice.icns"
# Interface languages: Chinese source text is the key; en.lproj holds the translations.
cp -R apps/macos/Localization/en.lproj apps/macos/Localization/zh-Hans.lproj "$app/Contents/Resources/"
public_key=""
sparkle_key=${SPARKLE_ED_PUBLIC_KEY:-$(cat resources/sparkle-public-key.txt)}
[[ -n $sparkle_key ]] && public_key="<key>SUPublicEDKey</key><string>$sparkle_key</string>"
license_key=""
[[ -z ${LICENSE_PUBLIC_KEY:-} ]] || license_key="<key>SluiceLicensePublicKey</key><string>$LICENSE_PUBLIC_KEY</string>"
api_url=${SLUICE_API_URL:-https://sluice.top/api}
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Sluice</string>
  <key>CFBundleDisplayName</key><string>Sluice</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
  <key>CFBundleIdentifier</key><string>dev.sluice.Sluice</string>
  <key>CFBundleExecutable</key><string>Sluice</string>
  <key>CFBundleIconFile</key><string>Sluice</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>LSMinimumSystemVersion</key><string>26.1</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>SUFeedURL</key><string>$feed</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
  $public_key
  $license_key
  <key>SluiceAPIURL</key><string>$api_url</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>dev.sluice.Sluice</string>
    <key>CFBundleURLSchemes</key><array><string>sluice</string></array>
  </dict></array>
</dict>
</plist>
PLIST

app_entitlements=apps/macos/Entitlements/Sluice.entitlements
if [[ $network_extension == 1 ]]; then
  extension="$app/Contents/Library/SystemExtensions/dev.sluice.Sluice.Tunnel.systemextension"
  mkdir -p "$extension/Contents/MacOS"
  cp "$bin/SluiceTunnel" "$extension/Contents/MacOS/SluiceTunnel"
  cp apps/macos/Tunnel/Info.plist "$extension/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$extension/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$extension/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :NetworkExtension:NEMachServiceName ${TEAM_ID:+$TEAM_ID.}dev.sluice.Sluice.Tunnel" "$extension/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Add :NSSystemExtensionUsageDescription string Sluice uses a packet tunnel for enhanced mode routing and DNS.' "$app/Contents/Info.plist"
  [[ -z ${APP_PROVISIONING_PROFILE:-} ]] || cp "$APP_PROVISIONING_PROFILE" "$app/Contents/embedded.provisionprofile"
  [[ -z ${TUNNEL_PROVISIONING_PROFILE:-} ]] || cp "$TUNNEL_PROVISIONING_PROFILE" "$extension/Contents/embedded.provisionprofile"
  app_entitlements=apps/macos/Entitlements/SluiceNetworkExtension.entitlements
fi
# After the last Info.plist edit, before signing: what the app will actually read.
python3 -I scripts/ci/license_key.py app "$app"

# Sign inside-out. With a real identity everything gets the hardened runtime (notarization needs it).
# Ad-hoc builds keep it on the programs the root helper trusts or runs: the app, the helper, the core
# and the menu bar app. Without it any process of the user could inject code into the app through
# DYLD_INSERT_LIBRARIES and drive the helper (docs/architecture.md section 8). The ad-hoc app also needs
# disable-library-validation to load the ad-hoc Sparkle framework (library validation compares team
# IDs, and ad-hoc code has none); DYLD variables stay blocked. Sparkle's own programs keep plain
# ad-hoc signatures, as before.
opts=(--force --timestamp --options runtime --sign "$identity")
hardened=("${opts[@]}")
if [[ $identity == - ]]; then
  opts=(--force --sign -)
  hardened=(--force --sign - --options runtime)
  adhoc_entitlements=$(mktemp -t sluice-entitlements)
  cp "$app_entitlements" "$adhoc_entitlements"
  /usr/libexec/PlistBuddy -c 'Add :com.apple.security.cs.disable-library-validation bool true' "$adhoc_entitlements"
  app_entitlements=$adhoc_entitlements
fi
sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
codesign "${opts[@]}" "$sparkle/XPCServices/Installer.xpc"
codesign "${opts[@]}" --preserve-metadata=entitlements "$sparkle/XPCServices/Downloader.xpc"
codesign "${opts[@]}" "$sparkle/Autoupdate"
codesign "${opts[@]}" "$sparkle/Updater.app"
codesign "${opts[@]}" "$app/Contents/Frameworks/Sparkle.framework"
codesign "${hardened[@]}" --identifier dev.sluice.core --entitlements apps/macos/Entitlements/core.entitlements "$app/Contents/Resources/sluice"
scripts/record-core-cdhash.sh "$app/Contents/MacOS/SluiceHelper" "$app/Contents/Resources/sluice"
codesign "${hardened[@]}" --identifier dev.sluice.Sluice.helper "$app/Contents/MacOS/SluiceHelper"
codesign "${hardened[@]}" --identifier dev.sluice.Sluice.MenuBar "$menu_app"
# Sandboxed, reading only the app's snapshot folder (Entitlements/Widget.entitlements).
codesign "${hardened[@]}" --entitlements apps/macos/Entitlements/Widget.entitlements "$widget"
for provider in Codex Claude; do
  extension_binary="dist/Extensions/Sluice${provider}Extension"
  mkdir -p dist/Extensions
  cp "$bin/Sluice${provider}Extension" "$extension_binary"
  codesign "${opts[@]}" --identifier "Sluice${provider}Extension" "$extension_binary"
  codesign --verify --strict "$extension_binary"
done
if [[ $network_extension == 1 ]]; then
  codesign "${opts[@]}" --entitlements apps/macos/Entitlements/Tunnel.entitlements "$extension"
fi
codesign "${hardened[@]}" --entitlements "$app_entitlements" "$app"
codesign --verify --deep --strict "$app"
# The helper refuses an ad-hoc app without the hardened runtime.
# (Read the output first: `grep -q` exiting early would fail the pipe under pipefail.)
signature=$(codesign -dv "$app" 2>&1)
[[ $signature == *"flags="*"runtime"* ]] || { echo "the app is not signed with the hardened runtime" >&2; exit 1; }
echo "built $app ($version, build $build, signed by ${identity/#-/ad-hoc})"
