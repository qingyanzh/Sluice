#!/usr/bin/env python3
"""Stage signed account extension binaries. Run only for an explicit release."""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--extension", choices=("codex-desktop", "claude-desktop"), default="codex-desktop")
    parser.add_argument("--arm64", type=Path)
    parser.add_argument("--x86_64", type=Path)
    parser.add_argument("--output", type=Path, required=True, help="Directory served at /extensions/<extension>/")
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", args.version):
        parser.error("Invalid version")
    if not args.arm64 and not args.x86_64:
        parser.error("Provide at least one architecture")
    artifacts = {}
    executable = "SluiceCodexExtension" if args.extension == "codex-desktop" else "SluiceClaudeExtension"
    verified = []
    for arch in ("arm64", "x86_64"):
        source = getattr(args, arch)
        if source is None:
            continue
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(source)], check=True)
        architectures = subprocess.check_output(["/usr/bin/lipo", "-archs", str(source)], text=True).split()
        if arch not in architectures:
            parser.error(f"{source} does not contain {arch}")
        size = source.stat().st_size
        if not 0 < size <= 104_857_600:
            parser.error("Invalid binary size")
        data = source.read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        relative = f"{args.version}/{executable}-{arch}-{digest[:16]}"
        artifacts[arch] = {"url": f"https://sluice.top/extensions/{args.extension}/" + relative,
                           "sha256": digest, "size": size}
        verified.append((source, args.output / relative))
    # Publish the manifest last. Existing versioned artifacts remain available to old downloads.
    for source, target in verified:
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.exists():
            if target.read_bytes() != source.read_bytes():
                parser.error(f"Refusing to overwrite {target}")
        else:
            shutil.copyfile(source, target)
        target.chmod(0o644)
    manifest = {"protocolVersion": 1, "version": args.version, "artifacts": artifacts}
    temporary = args.output / ".manifest.json.tmp"
    temporary.write_text(json.dumps(manifest, indent=2) + "\n")
    temporary.replace(args.output / "manifest.json")
    print(args.output / "manifest.json")


if __name__ == "__main__":
    main()
