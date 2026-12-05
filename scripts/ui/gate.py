#!/usr/bin/env python3
"""Pre-commit gate: an interface change is not committed until its snapshots were reviewed.

Run by `.githooks/pre-commit` only. Not a Stop hook: reviewing happens once the design is settled,
at commit, not after every reply while the design is still being adjusted.

Passes when the working tree has no visual change to the macOS app (no view and no interface
text changed against HEAD), or when `review.py` recorded a review or a waiver covering what every
changed file holds now (so a reviewed change can be staged and committed in parts).
Otherwise exits 2, which keeps Claude working and tells it what is missing.

The record lives in the repository's git directory (`ui-review/record.json`), per worktree,
never committed. Only reads files and runs `git`; takes well under a second.
"""
from __future__ import annotations

import hashlib
import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import impact  # noqa: E402

ROOT = impact.ROOT


def state_dir() -> Path:
    git_dir = subprocess.run(["git", "rev-parse", "--git-dir"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.strip()
    path = (ROOT / git_dir).resolve() / "ui-review"
    path.mkdir(parents=True, exist_ok=True)
    return path


def file_states(files: list[str], root: Path = ROOT) -> dict[str, str]:
    """What each changed interface file holds now: its content hash, or "deleted".

    A review covers contents, not the diff text, so staging a new file or committing part of the
    change does not void it; editing any reviewed file does.
    """
    states = {}
    for f in files:
        path = root / f
        states[f] = hashlib.sha256(path.read_bytes()).hexdigest() if path.exists() else "deleted"
    return states


def covers(recorded: dict | None, files: list[str], root: Path = ROOT) -> bool:
    """True when every file changed now holds exactly what was reviewed."""
    if not isinstance(recorded, dict):
        return False
    return all(recorded.get(f) == state for f, state in file_states(files, root).items())


def record() -> dict:
    try:
        return json.loads((state_dir() / "record.json").read_text())
    except (OSError, ValueError):
        return {}


def check() -> tuple[bool, str]:
    result = impact.analyse("HEAD")
    if not result["files"] or not result["visual"]:
        return True, ""
    if covers(record().get("state"), result["files"]):
        return True, ""
    names = "、".join(Path(f).name for f in result["files"][:8])
    return False, (
        f"界面改动（{names}）还没有核对，不能提交。\n"
        "运行 python3 -I scripts/ui/review.py：先看影响清单，再看它列出的变化裁剪图，"
        "确认无误后 review.py --accept 记录。\n"
        "若这次改动确实不影响显示：python3 -I scripts/ui/review.py --waive \"理由\"。\n"
        "流程见 docs/engineering.md 第 6 节，依据与用户决定见 docs/design-system.md。"
    )


def main() -> int:
    try:
        sys.stdin.read()
    except OSError:
        pass
    try:
        ok, message = check()
    except (subprocess.CalledProcessError, OSError) as error:
        # Never trap a session because git or a file could not be read.
        print(f"ui gate skipped: {error}", file=sys.stderr)
        return 0
    if ok:
        return 0
    print(message, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
