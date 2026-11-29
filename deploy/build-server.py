#!/usr/bin/env python3
"""Validate and build Linux services once per source/toolchain, reusing Cargo caches."""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

BINARIES = ("sluice-account", "sluice-gateway")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fingerprint(source, env):
    toolchain = subprocess.check_output(["rustc", "-Vv"], text=True)
    cargo = subprocess.check_output(["cargo", "-V"], text=True)
    inputs = {"build-server.py": digest(Path(__file__))}
    for name in ("Cargo.toml", "Cargo.lock", "build.rs"):
        path = source / name
        if path.is_file():
            inputs[name] = digest(path)
    for folder in ("src", "tests", "benches", ".cargo"):
        for path in sorted((source / folder).rglob("*")):
            if path.is_file():
                inputs[str(path.relative_to(source))] = digest(path)
    # Cargo also reads parent/user configuration; hash it without printing its content.
    cargo_home = Path(env.get("CARGO_HOME", str(Path.home() / ".cargo")))
    for label, path in [("repository/config", source.parent / ".cargo/config"),
                        ("repository/config.toml", source.parent / ".cargo/config.toml"),
                        ("cargo-home/config", cargo_home / "config"),
                        ("cargo-home/config.toml", cargo_home / "config.toml")]:
        if path.is_file():
            inputs[label] = digest(path)
    settings = {key: value for key, value in env.items()
                if key.startswith(("CARGO_", "RUST", "CC", "CXX", "AR_")) or key in ("CC", "AR")}
    payload = json.dumps([1, toolchain, cargo, inputs, settings], sort_keys=True).encode()
    return hashlib.sha256(payload).hexdigest()


def prepare(source, target, *, force=False):
    source, target = Path(source).resolve(), Path(target).resolve()
    if not (source / "Cargo.lock").is_file():
        raise ValueError(f"Missing locked server project: {source}")
    target.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CARGO_TARGET_DIR=str(target))
    # One shared lock for validation, build and manifest publication. A second deployment
    # waits rather than racing the cache or trusting a half-written validation result.
    with (target / ".sluice-release.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        stamp = target / ".sluice-validated-release.json"
        before = fingerprint(source, env)
        release = target / env.get("CARGO_BUILD_TARGET", "") / "release"
        binaries = {name: release / name for name in BINARIES}
        try:
            recorded = json.loads(stamp.read_text())
        except (OSError, ValueError):
            recorded = {}
        if not force and recorded.get("source") == before and all(
            path.is_file() and os.access(path, os.X_OK) and recorded.get("binaries", {}).get(name) == digest(path)
            for name, path in binaries.items()
        ):
            print("Unchanged validated Linux services; reused both binaries.", flush=True)
            return False
        for command in (["cargo", "test", "--locked"],
                        ["cargo", "clippy", "--locked", "--all-targets", "--", "-D", "warnings"],
                        ["cargo", "build", "--locked", "--release"]):
            subprocess.run(command, cwd=source, env=env, check=True)
        if fingerprint(source, env) != before:
            raise RuntimeError("Server sources changed during validation; rerun before deployment")
        if not all(path.is_file() and os.access(path, os.X_OK) for path in binaries.values()):
            raise RuntimeError("Build did not produce both executable Linux services")
        result = {"source": before, "binaries": {name: digest(path) for name, path in binaries.items()}}
        with tempfile.NamedTemporaryFile(mode="w", dir=target, prefix=".sluice-validation-", delete=False) as out:
            temporary = Path(out.name)
            json.dump(result, out, sort_keys=True)
        try:
            os.replace(temporary, stamp)
        finally:
            temporary.unlink(missing_ok=True)
        print("Validated and built both Linux services.", flush=True)
        return True


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[1] / "server")
    parser.add_argument("--target-dir", type=Path, default=None)
    parser.add_argument("--force", action="store_true", help="rerun validation even when unchanged")
    args = parser.parse_args()
    target = args.target_dir or Path(os.environ.get("CARGO_TARGET_DIR", str(args.source / "target")))
    prepare(args.source, target, force=args.force)
