#!/bin/bash
# Publishes the smart-profile templates for apps to update from: copies each
# resources/templates/*.yaml into <downloads-dir>/templates/ with a detached
# Ed25519 signature (<name>.yaml.sig) made with the release (Sparkle) key. The core
# checks the signature against resources/sparkle-public-key.txt, so a template only
# reaches apps signed, unchanged and limited to groups and rules.
#
#   scripts/publish-templates.sh [downloads-dir]      (default: deploy/downloads)
#
# Served at https://sluice.top/downloads/templates/. Raise
# `# sluice-template-min-app:` in a template when it needs a newer core; older apps
# then keep their built-in copy. TEMPLATE_ROLLOUT=<percent> publishes them to that
# share of installs only (`# sluice-template-rollout:`, inside the signature); the rest
# keep the template they have until a later publish without it. Environment, as for
# site-release.sh:
#   SPARKLE_ED_PRIVATE_KEY      EdDSA private key (base64, from Sparkle's generate_keys -x)
#   SPARKLE_ED_KEY_FILE         protected private key file; otherwise uses the macOS Keychain
set -euo pipefail
cd "$(dirname "$0")/.."

target=${1:-deploy/downloads}/templates
mkdir -p "$target"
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

for template in resources/templates/*.yaml; do
  name=$(basename "$template")
  if [[ -n ${TEMPLATE_ROLLOUT:-} ]]; then
    [[ $TEMPLATE_ROLLOUT =~ ^[0-9]+$ && $TEMPLATE_ROLLOUT -le 100 ]] || { echo "TEMPLATE_ROLLOUT must be 0-100" >&2; exit 1; }
    { head -n 1 "$template"; echo "# sluice-template-rollout: $TEMPLATE_ROLLOUT"; tail -n +2 "$template"; } > "$target/$name"
  else
    cp "$template" "$target/$name"
  fi
  signature=$("$sign_update" ${key_args[@]+"${key_args[@]}"} -p "$target/$name")
  # 64 bytes of Ed25519 signature in base64.
  [[ $(printf '%s' "$signature" | base64 -d 2>/dev/null | wc -c | tr -d ' ') == 64 ]] || { echo "bad signature for $name" >&2; exit 1; }
  "$sign_update" ${key_args[@]+"${key_args[@]}"} --verify "$target/$name" "$signature" >/dev/null
  printf '%s\n' "$signature" > "$target/$name.sig"
  echo "published $target/$name"
done
