#!/bin/bash
# Publishes the current DMGs to the website: copies them into the downloads folder the
# gateway serves, writes SHA256SUMS and the Sparkle appcast.xml (the app's update feed,
# https://sluice.top/downloads/appcast.xml), and updates the version, file names and sizes
# on website/download.html, website/index.html and the English strings.
#
#   scripts/site-release.sh [downloads-dir]      (default: deploy/downloads)
#
# Build the DMGs first with scripts/build-dmgs.sh. Environment:
#   VERSION                     overrides the Cargo.toml version
#   BUILD_NUMBER                CFBundleVersion of the build (default: VERSION)
#   SITE_URL                    default https://sluice.top
#   SPARKLE_ED_PRIVATE_KEY      EdDSA private key (base64, from Sparkle's generate_keys -x);
#                               without it the appcast is unsigned and Sparkle rejects it
set -euo pipefail
cd "$(dirname "$0")/.."

version=${VERSION:-$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)}
target=${1:-deploy/downloads}
mkdir -p "$target"

files=()
for arch in apple-silicon intel universal; do
  dmg="dist/Sluice-$version-$arch.dmg"
  [[ -f $dmg ]] || { echo "missing $dmg; run scripts/build-dmg.sh" >&2; exit 1; }
  cp "$dmg" "$target/"
  files+=("Sluice-$version-$arch.dmg")
done
(cd "$target" && shasum -a 256 "${files[@]}" > SHA256SUMS)

# Sparkle appcast. One feed serves every Mac, so updates use the universal DMG.
site=${SITE_URL:-https://sluice.top}
build=${BUILD_NUMBER:-$version}
update="Sluice-$version-universal.dmg"
sign_update=$(ls apps/macos/.build/artifacts/sparkle/Sparkle/bin/sign_update 2>/dev/null || true)
if [[ -n ${SPARKLE_ED_PRIVATE_KEY:-} && -x $sign_update ]]; then
  keyfile=$(mktemp); trap 'rm -f "$keyfile"' EXIT
  printf '%s' "$SPARKLE_ED_PRIVATE_KEY" > "$keyfile"
  enclosure=$("$sign_update" --ed-key-file "$keyfile" "$target/$update")
else
  echo "warning: SPARKLE_ED_PRIVATE_KEY not set (or sign_update missing); appcast.xml is unsigned and the app will refuse it" >&2
  enclosure="length=\"$(stat -f %z "$target/$update")\""
fi
cat > "$target/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Sluice</title>
    <item>
      <title>$version</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <link>$site/download.html</link>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure url="$site/downloads/$update" type="application/octet-stream" $enclosure/>
    </item>
  </channel>
</rss>
XML

python3 -I - "$version" "$target" <<'PY'
import os, re, sys
version, target = sys.argv[1], sys.argv[2]
def size(arch):
    return round(os.path.getsize(os.path.join(target, f"Sluice-{version}-{arch}.dmg")) / 1e6)
def edit(path, fn):
    text = open(path, encoding="utf-8").read()
    new = fn(text)
    if new != text:
        open(path, "w", encoding="utf-8").write(new)
        print("updated", path)
def downloads(text):
    for arch in ("apple-silicon", "intel", "universal"):
        text = re.sub(rf"Sluice-[0-9][0-9.]*-{arch}\.dmg( · \d+ MB)?",
                      lambda m: f"Sluice-{version}-{arch}.dmg" + (f" · {size(arch)} MB" if m.group(1) else ""), text)
    return text
def versions(text):
    text = re.sub(r"版本 [0-9][0-9.]*", f"版本 {version}", text)
    return re.sub(r"Version [0-9][0-9.]*", f"Version {version}", text)
edit("website/download.html", downloads)
edit("website/index.html", versions)
edit("website/assets/i18n.js", versions)
PY
echo "published Sluice $version (build $build) to $target, with appcast.xml:"
cat "$target/SHA256SUMS"
