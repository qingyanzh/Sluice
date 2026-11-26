#!/bin/bash
# Publishes the smart-profile templates and the GeoSite database they are checked against,
# independently of app releases: writes into <downloads-dir>/templates/
#   geosite.dat, geosite.dat.sig      the database smart profiles read (`sluice:geosite`)
#   smart-*.yaml, smart-*.yaml.sig    the templates
# each with a detached Ed25519 signature made with the release (Sparkle) key. The core checks
# the signatures against resources/sparkle-public-key.txt, so templates reach apps signed,
# unchanged and limited to groups and rules, and never older than the version an app has.
#
#   scripts/publish-templates.sh [downloads-dir]      (default: deploy/downloads)
#
# Before signing anything it checks that resources/templates/ matches scripts/templates.py
# and routes known hosts through both templates with the database being published
# (scripts/check-templates.py); a failure publishes nothing. Raise VERSION in
# scripts/templates.py for every published change, and `MIN_APP` when a template needs a
# newer core (older apps keep their built-in copy). Served at
# https://sluice.top/downloads/templates/; deploying is a copy of that folder (docs/release.md
# "只更新智能配置模板"). Environment, as for site-release.sh:
#   TEMPLATE_ROLLOUT=<percent>  publish the templates to that share of installs only
#                               (`# sluice-template-rollout:`, inside the signature); the rest
#                               keep what they have until a later publish without it
#   GEOSITE_FILE                the database to publish (default: download the latest
#                               MetaCubeX meta-rules-dat geosite.dat)
#   SLUICE                      the core used for the routing check (default: build
#                               target/release/sluice from this checkout)
#   SPARKLE_ED_PRIVATE_KEY      EdDSA private key (base64, from Sparkle's generate_keys -x)
#   SPARKLE_ED_KEY_FILE         protected private key file; otherwise uses the macOS Keychain
set -euo pipefail
cd "$(dirname "$0")/.."

target=${1:-deploy/downloads}/templates
sign_update=apps/macos/.build/artifacts/sparkle/Sparkle/bin/sign_update
[[ -x $sign_update ]] || { echo "Sparkle sign_update is missing; build the app first" >&2; exit 1; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
key_args=()
if [[ -n ${SPARKLE_ED_PRIVATE_KEY:-} ]]; then
  keyfile="$work/key"
  ( umask 077; printf '%s' "$SPARKLE_ED_PRIVATE_KEY" > "$keyfile" )
  key_args=(--ed-key-file "$keyfile")
elif [[ -n ${SPARKLE_ED_KEY_FILE:-} ]]; then
  key_args=(--ed-key-file "$SPARKLE_ED_KEY_FILE")
fi

python3 -I scripts/templates.py --check

geosite="$work/geosite.dat"
if [[ -n ${GEOSITE_FILE:-} ]]; then
  cp "$GEOSITE_FILE" "$geosite"
else
  curl -fsSL --max-filesize 33554432 -o "$geosite" https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat
fi
[[ $(wc -c < "$geosite") -gt 1000000 ]] || { echo "geosite.dat looks truncated" >&2; exit 1; }

sluice=${SLUICE:-}
if [[ -z $sluice ]]; then
  cargo build --release --locked --quiet
  sluice=target/release/sluice
fi
python3 -I scripts/check-templates.py --sluice "$sluice" --geosite "$geosite"

# Stage and sign everything, then move into place: the database first, so a template never
# arrives before the categories it was checked against.
stage="$work/stage"
mkdir -p "$stage"
sign() {
  local file=$1 signature
  signature=$("$sign_update" ${key_args[@]+"${key_args[@]}"} -p "$file")
  # 64 bytes of Ed25519 signature in base64.
  [[ $(printf '%s' "$signature" | base64 -d 2>/dev/null | wc -c | tr -d ' ') == 64 ]] || { echo "bad signature for $file" >&2; exit 1; }
  "$sign_update" ${key_args[@]+"${key_args[@]}"} --verify "$file" "$signature" >/dev/null
  printf '%s\n' "$signature" > "$file.sig"
}
cp "$geosite" "$stage/geosite.dat"
sign "$stage/geosite.dat"
for template in resources/templates/*.yaml; do
  name=$(basename "$template")
  if [[ -n ${TEMPLATE_ROLLOUT:-} ]]; then
    [[ $TEMPLATE_ROLLOUT =~ ^[0-9]+$ && $TEMPLATE_ROLLOUT -le 100 ]] || { echo "TEMPLATE_ROLLOUT must be 0-100" >&2; exit 1; }
    { head -n 1 "$template"; echo "# sluice-template-rollout: $TEMPLATE_ROLLOUT"; tail -n +2 "$template"; } > "$stage/$name"
  else
    cp "$template" "$stage/$name"
  fi
  sign "$stage/$name"
done

mkdir -p "$target"
for file in geosite.dat geosite.dat.sig "$stage"/*.yaml "$stage"/*.yaml.sig; do
  file=$(basename "$file")
  mv -f "$stage/$file" "$target/$file"
  echo "published $target/$file"
done
