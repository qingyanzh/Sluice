#!/bin/bash
# Publishes the current DMGs to the website: copies them into the downloads folder the
# gateway serves, writes SHA256SUMS and two native Sparkle update feeds, and updates the version, file names and sizes
# on website/download.html, website/index.html and the English strings. It also
# optionally publishes smart-profile templates when PUBLISH_TEMPLATES=1.
#
#   scripts/site-release.sh [downloads-dir]      (default: deploy/downloads)
#
# Build the DMGs first with scripts/build-dmgs.sh. Environment:
#   PUBLISH_TEMPLATES=1         also publish templates (default: app packages only)
#   VERSION                     overrides the Cargo.toml version
#   BUILD_NUMBER                CFBundleVersion (default: the built app's Info.plist)
#   SITE_URL                    default https://sluice.top
#   SPARKLE_ED_PRIVATE_KEY      EdDSA private key (base64, from Sparkle's generate_keys -x)
#   SPARKLE_ED_KEY_FILE         protected private key file; otherwise uses the macOS Keychain
#   LICENSE_PUBLIC_KEY          the license key both DMGs must carry (default: $SITE_URL/api/v1/license/public-key)
set -euo pipefail
cd "$(dirname "$0")/.."

version=${VERSION:-$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)}
target=${1:-deploy/downloads}
mkdir -p "$target"

site=${SITE_URL:-https://sluice.top}

# Publishing is a release: both DMGs must carry the license key the account server signs with,
# whatever environment they were built in (scripts/ci/license_key.py, docs/release.md).
license_key=${LICENSE_PUBLIC_KEY:-$(curl -fsS --retry 3 "$site/api/v1/license/public-key" \
  | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["key"])')}
mounts=$(mktemp -d)
release_mounts() {
  local m
  for m in "$mounts"/*; do
    [[ -d $m ]] || continue
    # Detach whatever is still mounted (a failed check exits before its own detach).
    hdiutil detach -quiet -force "$m" 2>/dev/null || true
  done
  rm -rf "$mounts"
}
trap release_mounts EXIT
for arch in apple-silicon intel; do
  dmg="dist/Sluice-$version-$arch.dmg"
  [[ -f $dmg ]] || { echo "missing $dmg; run scripts/build-dmg.sh" >&2; exit 1; }
  mkdir "$mounts/$arch"
  hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mounts/$arch" "$dmg" >/dev/null
  env -u ALLOW_UNLICENSED_BUILD RELEASE_BUILD=1 LICENSE_PUBLIC_KEY="$license_key" \
    python3 -I scripts/ci/license_key.py app "$mounts/$arch/Sluice.app"
  hdiutil detach -quiet "$mounts/$arch"
done
release_mounts
trap - EXIT

files=()
for arch in apple-silicon intel; do
  dmg="dist/Sluice-$version-$arch.dmg"
  cmp -s "$dmg" "$target/$(basename "$dmg")" || cp "$dmg" "$target/"
  chmod 644 "$target/$(basename "$dmg")"
  files+=("Sluice-$version-$arch.dmg")
done
# Installers the download page still offers for older macOS (its previous-release block) keep
# their checksums: computed when the file is here, else carried from the published list.
python3 -I - "$target" "${files[@]}" > "$target/SHA256SUMS.new" <<'PY'
import hashlib, pathlib, re, sys
target, current = pathlib.Path(sys.argv[1]), sys.argv[2:]
page = pathlib.Path("website/download.html").read_text(encoding="utf-8")
blocks = re.findall(r"<!-- previous-release.*?<!-- /previous-release -->", page, flags=re.S)
previous = sorted({name for block in blocks for name in re.findall(r"Sluice-[0-9][0-9.]*-[a-z-]+\.dmg", block)} - set(current))
published = {}
sums = target / "SHA256SUMS"
if sums.is_file():
    for line in sums.read_text().splitlines():
        digest, _, name = line.partition("  ")
        if name:
            published[name] = digest
for name in [*current, *previous]:
    path = target / name
    if path.is_file():
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
    elif name in published:
        digest = published[name]
    else:
        sys.exit(f"{name} is offered on website/download.html but is neither in {target} nor in its SHA256SUMS")
    print(f"{digest}  {name}")
PY
mv "$target/SHA256SUMS.new" "$target/SHA256SUMS"
chmod 644 "$target/SHA256SUMS"

# Publish two native feeds and retire the old package feed without sending a wrong-architecture DMG.
build=${BUILD_NUMBER:-$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" dist/Sluice.app/Contents/Info.plist)}
sign_update=apps/macos/.build/artifacts/sparkle/Sparkle/bin/sign_update
[[ -x $sign_update ]] || { echo "Sparkle sign_update is missing; build the app first" >&2; exit 1; }
key_args=()
if [[ -n ${SPARKLE_ED_PRIVATE_KEY:-} ]]; then
  keyfile=$(mktemp); trap 'rm -f "$keyfile"' EXIT
  chmod 600 "$keyfile"
  printf '%s' "$SPARKLE_ED_PRIVATE_KEY" > "$keyfile"
  key_args=(--ed-key-file "$keyfile")
elif [[ -n ${SPARKLE_ED_KEY_FILE:-} ]]; then
  key_args=(--ed-key-file "$SPARKLE_ED_KEY_FILE")
fi
python3 -I scripts/generate-appcasts.py "$version" "$build" "$site" "$target" "$sign_update" ${key_args[@]+"${key_args[@]}"}
# Templates have their own release cadence. Avoid downloading/checking/signing the same
# database again for an app-only release; opt in when both really changed.
if [[ ${PUBLISH_TEMPLATES:-0} == 1 ]]; then
  scripts/publish-templates.sh "$target"
fi

python3 -I - "$version" "$target" "$build" <<'PY'
import glob, os, re, sys
version, target, build = sys.argv[1:]
def size(arch):
    return round(os.path.getsize(os.path.join(target, f"Sluice-{version}-{arch}.dmg")) / 1e6)
def edit(path, fn):
    text = open(path, encoding="utf-8").read()
    new = fn(text)
    if new != text:
        open(path, "w", encoding="utf-8").write(new)
        print("updated", path)
def downloads(text):
    # The previous-release block links an older installer for older macOS; keep it as written.
    parts = re.split(r"(<!-- previous-release.*?<!-- /previous-release -->)", text, flags=re.S)
    for index in range(0, len(parts), 2):
        for arch in ("apple-silicon", "intel"):
            parts[index] = re.sub(rf"Sluice-[0-9][0-9.]*-{arch}\.dmg( · \d+ MB)?",
                                  lambda m: f"Sluice-{version}-{arch}.dmg" + (f" · {size(arch)} MB" if m.group(1) else ""),
                                  parts[index])
    return "".join(parts)
def versions(text):
    text = re.sub(r"版本 [0-9][0-9.]*", f"版本 {version}", text)
    return re.sub(r"Version [0-9][0-9.]*", f"Version {version}", text)
edit("website/download.html", downloads)
edit("website/index.html", versions)
edit("website/assets/i18n.js", versions)
for path in glob.glob("website/*.html"):
    edit(path, lambda text: re.sub(r'(assets/(?:site\.css|site\.js|i18n\.js|admin\.js|admin\.css|home\.css|home\.js))\?v=[^"\s]+',
                                  lambda m: f'{m.group(1)}?v={build}', text))
PY
echo "published Sluice $version (build $build) to $target, with native appcasts:"
cat "$target/SHA256SUMS"
