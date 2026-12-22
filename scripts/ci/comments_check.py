#!/usr/bin/env python3
"""Comments say why the code is as it is, not when it changed or who asked (AGENTS.md).

Reports comments in the Rust and Swift sources that carry a change's history: a test round, a
backlog number, a quoted request, or a month-day date. History belongs to git. A full date
(2026-12-01) is left alone: tests and formats use them as data.

Run by the pre-commit hook and in CI (scripts/ci/checks.sh). Exits 1 and lists file:line: text.
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
COMMENT = re.compile(r"(?:^|(?<=[\s;{}),]))//.*")
HISTORY = re.compile(
    r"\bVM rounds? \d|\btodo \d+|\((?:the )?user,? ?\d|\((?:the )?user: ?“"
    r"|(?<![\d-])(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01])(?![\d-])(?=[:),;. ])"
)
# "10-20 pt" is a range, not a day.
RANGE = re.compile(r"\d-\d+ ?(?:ms|pt|px|s|MB|KB|bytes|%|hops)\b")


def offenders(text: str) -> list[tuple[int, str]]:
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        comment = COMMENT.search(line)
        if comment and HISTORY.search(RANGE.sub("", comment[0])):
            found.append((number, line.strip()))
    return found


def main() -> int:
    names = subprocess.run(["git", "ls-files", "src", "server/src", "benches", "fuzz", "apps/macos"],
                           cwd=ROOT, capture_output=True, text=True, check=True).stdout.split("\n")
    failed = False
    for name in names:
        path = ROOT / name
        if not name.endswith((".rs", ".swift")) or not path.is_file():
            continue
        for number, line in offenders(path.read_text(encoding="utf-8")):
            print(f"{name}:{number}: {line[:160]}")
            failed = True
    if failed:
        print("write what holds and why; when it changed is in git (AGENTS.md)")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
