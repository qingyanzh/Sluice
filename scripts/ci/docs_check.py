#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Checks the parts of the documentation rules (docs/README.md section 3) a machine can check.

- every document under docs/ is on the map in docs/README.md, and every map entry exists;
- every `name.md` a live document refers to exists;
- no live document points at a section that moved in the 2026-12-04 reorganisation;
- AGENTS.md stays an entry page, docs/development.md stays one screen per part;
- the newest entry in docs/dev-log.md keeps to the fixed short form.

Run by .githooks/pre-commit when a Markdown file is staged, and in CI. Reads files only.
Exit 0 when clean, 1 with one line per problem otherwise.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DOCS = ROOT / "docs"

# Records keep history as it was written; they may name old sections.
HISTORY = {"dev-log.md", "postmortems.md"}

# Places a reference may resolve to, besides docs/.
ELSEWHERE = [ROOT, ROOT / "deploy", ROOT / "website", ROOT / "resources"]

# Section references that moved on 2026-12-04 (see docs/README.md). Each is (pattern, where it went).
MOVED = [
    (r"engineering\.md`?\s*(第\s*)?5\.5", "engineering.md section 6"),
    (r"engineering\.md`?\s*第\s*3(\.\d)?\s*节", "architecture.md section 6"),
    (r"engineering\.md`?\s*第\s*10\s*节", "architecture.md section 7"),
    (r"engineering\.md`?\s*10\.\d", "architecture.md section 7"),
    (r"development\.md`?\s*“(关键设计|开发记录|验证|发布历史|代码审查)", "design-notes / dev-log / test-matrix / release"),
    (r"规划\s*→\s*K", "development.md section 2"),
    (r"最新开发记录|见最新记录", "dev-log.md"),
]

AGENTS_MAX_BYTES = 8 * 1024
STATUS_MAX_LINES = 40      # development.md section 1, without the real-machine list
DEVELOPMENT_MAX_LINES = 150
DEVLOG_ENTRY_MAX_LINES = 10


def live_documents() -> list[Path]:
    files = sorted(DOCS.glob("*.md")) + [ROOT / "AGENTS.md", ROOT / "README.md"]
    return [f for f in files if f.name not in HISTORY]


def check_map(problems: list[str]) -> None:
    readme = (DOCS / "README.md").read_text(encoding="utf-8")
    listed = set(re.findall(r"`docs/([\w.-]+\.md)`", readme))
    present = {p.name for p in DOCS.glob("*.md")} - {"README.md"}
    for name in sorted(present - listed):
        problems.append(f"docs/README.md: docs/{name} is not on the document map")
    for name in sorted(listed - present):
        problems.append(f"docs/README.md: the map lists docs/{name}, which does not exist")


def resolves(name: str) -> bool:
    if (DOCS / name).exists():
        return True
    return any((base / name).exists() for base in ELSEWHERE)


def check_references(problems: list[str]) -> None:
    for doc in live_documents():
        text = doc.read_text(encoding="utf-8")
        for match in re.finditer(r"`(?:docs/)?([\w-]+\.md)`", text):
            name = match.group(1)
            if name in {"SLUICE-PATCH.md", "CLAUDE.md"} or "UPGRADE-GUIDE" in name:
                continue
            if not resolves(name):
                problems.append(f"{doc.relative_to(ROOT)}: `{name}` does not exist")
        for pattern, where in MOVED:
            for match in re.finditer(pattern, text):
                line = text.count("\n", 0, match.start()) + 1
                problems.append(f"{doc.relative_to(ROOT)}:{line}: '{match.group(0)}' moved; now {where}")


def section(text: str, heading: str) -> list[str]:
    lines = text.split("\n")
    start = next((i for i, l in enumerate(lines) if l.startswith(heading)), None)
    if start is None:
        return []
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith(("## ", "### "))), len(lines))
    return lines[start + 1:end]


def check_sizes(problems: list[str]) -> None:
    agents = (ROOT / "AGENTS.md").read_bytes()
    if len(agents) > AGENTS_MAX_BYTES:
        problems.append(f"AGENTS.md: {len(agents)} bytes, over {AGENTS_MAX_BYTES}; module detail belongs in docs/codemap.md")
    dev = (DOCS / "development.md").read_text(encoding="utf-8")
    total = dev.count("\n")
    if total > DEVELOPMENT_MAX_LINES:
        problems.append(f"docs/development.md: {total} lines, over {DEVELOPMENT_MAX_LINES}; evidence belongs in docs/dev-log.md")
    status = [l for l in section(dev, "## 1.") if l.strip()]
    if not status:
        problems.append("docs/development.md: no '## 1.' current-status section")
    elif len(status) > STATUS_MAX_LINES:
        problems.append(f"docs/development.md: current status has {len(status)} lines, over {STATUS_MAX_LINES}")


def check_devlog(problems: list[str]) -> None:
    log = (DOCS / "dev-log.md").read_text(encoding="utf-8")
    entries = [e for e in re.split(r"^## ", log, flags=re.M)[1:] if re.match(r"\d{4}-\d{2}-\d{2}", e)]
    if not entries:
        problems.append("docs/dev-log.md: no dated entries ('## YYYY-MM-DD：…')")
        return
    newest = [l for l in entries[0].split("\n")[1:] if l.strip()]
    if len(newest) > DEVLOG_ENTRY_MAX_LINES:
        problems.append(f"docs/dev-log.md: newest entry has {len(newest)} lines, over {DEVLOG_ENTRY_MAX_LINES} (engineering.md section 1.1)")


def main() -> int:
    problems: list[str] = []
    check_map(problems)
    check_references(problems)
    check_sizes(problems)
    check_devlog(problems)
    for p in problems:
        print(p)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
