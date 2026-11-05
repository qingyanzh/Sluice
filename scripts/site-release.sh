#!/bin/bash
# Publishes the current DMGs to the website: copies them into the downloads folder the
# gateway serves, writes SHA256SUMS, and updates the version, file names and sizes on
# website/download.html, website/index.html and the English strings.
#
#   scripts/site-release.sh [downloads-dir]      (default: deploy/downloads)
#
# Build the DMGs first with scripts/build-dmg.sh. VERSION overrides the Cargo.toml version.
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
echo "published Sluice $version to $target:"
cat "$target/SHA256SUMS"
