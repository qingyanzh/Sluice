#!/bin/bash
# CI only: install the official Hysteria v1 server (v1.3.5, the last v1 release) as
# `hysteria1`, checked against the release's own hashes. Homebrew's `hysteria` is v2.
set -euo pipefail
bin_dir=${1:?usage: install-hysteria1.sh BIN_DIR}
version=v1.3.5
asset=hysteria-darwin-arm64
mkdir -p "$bin_dir"
download=$(mktemp -d)
trap 'rm -rf "$download"' EXIT
gh release download "$version" --repo apernet/hysteria --pattern "$asset" --pattern hashes.txt --dir "$download"
expected=$(awk -v a="$asset" '$2 == a || $2 == "./" a {print $1}' "$download/hashes.txt")
actual=$(shasum -a 256 "$download/$asset" | awk '{print $1}')
if [[ -z "$expected" || "$expected" != "$actual" ]]; then
    echo "::error::$asset hash $actual does not match the release's hashes.txt ($expected)"
    exit 1
fi
cp "$download/$asset" "$bin_dir/hysteria1"
chmod +x "$bin_dir/hysteria1"
"$bin_dir/hysteria1" --version
