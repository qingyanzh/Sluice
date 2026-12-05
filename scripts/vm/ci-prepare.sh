#!/bin/bash
# Builds the local CI image: a copy of the plain test guest plus this Mac's Xcode and Rust
# toolchain, so the guest needs no download and builds with the same compilers as the host.
#
#   scripts/vm/ci-prepare.sh            build the image if it is missing
#   scripts/vm/ci-prepare.sh --rebuild  replace it (after updating Xcode or Rust on the host)
#
# Touches nothing on this Mac's network; the guest is offline while it is prepared.
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/vm/ci-common.sh

if [[ ${1:-} == --rebuild ]]; then
  ci_vm_stop "$CI_VM"
  tart delete "$CI_VM" 2>/dev/null || true
fi
if ci_vm_exists "$CI_VM"; then
  echo "$CI_VM exists; pass --rebuild to replace it"
  exit 0
fi
ci_vm_exists "$CI_BASE" || { echo "no $CI_BASE: run scripts/vm/prepare.sh first" >&2; exit 1; }

xcode=$(xcode-select -p | sed 's#/Contents/Developer$##')
[[ -d $xcode/Contents/Developer/Platforms ]] || { echo "the host has no full Xcode at $xcode" >&2; exit 1; }
toolchain=$(rustc --print sysroot)
deny=$(command -v cargo-deny) || { echo "the host has no cargo-deny" >&2; exit 1; }
echo "== image $CI_VM from $CI_BASE: $(xcodebuild -version | head -1), $(rustc --version), $(cargo deny --version)"

# Directory shares do not carry framework symlinks intact, so the toolchains travel as archives.
stage=$CI_HOME/image
rm -rf "$stage"
mkdir -p "$stage"
trap 'rm -rf "$stage"' EXIT
echo "== packing Xcode and Rust"
tar -C "$(dirname "$xcode")" -cf "$stage/xcode.tar" "$(basename "$xcode")"
tar -C "$toolchain" -cf "$stage/rust.tar" .
cp "$deny" "$stage/"
echo "$(basename "$xcode")" > "$stage/xcode-name"

tart clone "$CI_BASE" "$CI_VM"
tart set "$CI_VM" --memory $((CI_MEMORY_GB * 1024)) --cpu "$CI_CPUS"
ci_vm_start "$CI_VM" "$CI_HOME/prepare.log" --dir="image:$stage:ro"

if ! tart exec -i "$CI_VM" /bin/bash -s <<GUEST
set -euo pipefail
sudo -n true
for i in \$(/sbin/ifconfig -l); do case \$i in en*) sudo /sbin/ifconfig "\$i" down ;; esac; done
echo "== installing Xcode"
sudo rm -rf /Applications/Xcode.app "/Applications/\$(cat "$SHARED/image/xcode-name")"
sudo tar -C /Applications -xf "$SHARED/image/xcode.tar"
[[ \$(cat "$SHARED/image/xcode-name") == Xcode.app ]] || sudo mv "/Applications/\$(cat "$SHARED/image/xcode-name")" /Applications/Xcode.app
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept
sudo xcodebuild -runFirstLaunch > /dev/null 2>&1 || echo "warning: xcodebuild -runFirstLaunch failed" >&2
echo "== installing Rust"
rm -rf ~/rust
mkdir -p ~/rust
tar -C ~/rust -xf "$SHARED/image/rust.tar"
cp "$SHARED/image/cargo-deny" ~/rust/bin/
export PATH=~/rust/bin:\$PATH
xcodebuild -version | head -1
swift --version 2>&1 | head -1
rustc --version
cargo clippy --version
cargo deny --version
GUEST
then
  ci_vm_stop "$CI_VM"
  tart delete "$CI_VM"
  echo "preparing the guest failed; $CI_VM removed" >&2
  exit 1
fi

ci_vm_stop "$CI_VM"
echo "Ready: $CI_VM. scripts/vm/ci-run.sh runs one commit in a copy of it."
