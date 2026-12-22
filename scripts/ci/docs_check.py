#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Checks the parts of the documentation rules (docs/README.md) a machine can check.

- every project-maintained document is on the map, including module and vendor patch notes;
- every `name.md` a document refers to exists;
- numbered section references, local Markdown links, anchors, titles and fences are valid;
- the repository paths, files, symbols and tests a document names exist;
- AGENTS.md and docs/development.md, which every session reads, stay short.

Run by .githooks/pre-commit and in CI (scripts/ci/checks.sh). Reads files only.
Exit 0 when clean, 1 with one line per problem otherwise.
"""
from __future__ import annotations

import re
import subprocess
import sys
import os
from urllib.parse import unquote, urlsplit
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DOCS = ROOT / "docs"

# Only project-maintained prose: bundled upstream README files keep their own conventions.
ROOT_DOCUMENTS = ("AGENTS.md", "README.md")
DOCUMENT_TREES = ("docs", "deploy", "scripts", "server", "website", "resources", "tests")
GENERATED_DIRECTORIES = {"target", "node_modules", "dist", "ci-logs", "__pycache__"}

# Read at the start of every session: detail belongs to the document that owns it, history to git.
MAX_BYTES = {"AGENTS.md": 8 * 1024, "docs/development.md": 12 * 1024}


def maintained_documents() -> list[Path]:
    files = {ROOT / name for name in ROOT_DOCUMENTS if (ROOT / name).is_file()}
    for tree in DOCUMENT_TREES:
        for directory, subdirs, names in os.walk(ROOT / tree):
            subdirs[:] = [name for name in subdirs
                          if not name.startswith(".") and name not in GENERATED_DIRECTORIES]
            files.update(Path(directory) / name for name in names if name.endswith((".md", ".mdx")))
    files.update(p for p in (ROOT / "vendor").glob("README.md"))
    files.update((ROOT / "vendor").glob("*/SLUICE-PATCH.md"))
    return sorted(files)


def prose_lines(path: Path) -> tuple[list[tuple[int, str]], bool]:
    result = []
    fence = None
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        marker = re.match(r"^\s*(`{3,}|~{3,})(.*)$", line)
        if marker:
            run, tail = marker.groups()
            if fence is None:
                fence = run
            elif run[0] == fence[0] and len(run) >= len(fence) and not tail.strip():
                fence = None
            continue
        if fence is None:
            result.append((number, line))
    return result, fence is not None


def heading_anchors(path: Path) -> set[str]:
    found = set()
    counts = {}
    for _, line in prose_lines(path)[0]:
        heading = re.match(r"^#{1,6}\s+(.+?)\s*#*$", line)
        if heading:
            label = re.sub(r"<[^>]+>", "", heading[1]).lower()
            label = re.sub(r"[^\w\- ]", "", label).replace(" ", "-")
            count = counts.get(label, 0)
            counts[label] = count + 1
            found.add(label + (f"-{count}" if count else ""))
        found.update(re.findall(r"<a\s+(?:id|name)=[\"']([^\"']+)", line))
    return found


def check_map(problems: list[str]) -> None:
    readme = (DOCS / "README.md").read_text(encoding="utf-8")
    listed = {match[1] for line in readme.splitlines()
              if (match := re.match(r"^\|\s*`([\w./-]+\.mdx?)`\s*\|", line))}
    present = {p.relative_to(ROOT).as_posix() for p in maintained_documents()} - {"docs/README.md"}
    for name in sorted(present - listed):
        problems.append(f"docs/README.md: {name} is not on the document map")
    for name in sorted(listed):
        if not (ROOT / name).is_file():
            problems.append(f"docs/README.md: the map lists {name}, which does not exist")


def resolve_document(doc: Path, name: str) -> Path | None:
    candidates = [doc.parent / name, ROOT / name, DOCS / name]
    candidates.extend(ROOT / parent / name for parent in ("deploy", "website", "resources"))
    return next((p for p in candidates if p.is_file()), None)


def check_references(problems: list[str]) -> None:
    for doc in maintained_documents():
        for line_number, text in prose_lines(doc)[0]:
            for match in re.finditer(r"`((?:[\w.-]+/)*[\w-]+\.mdx?)`", text):
                name = match[1]
                if name in {"SLUICE-PATCH.md", "CLAUDE.md"}:
                    continue
                if resolve_document(doc, name) is None:
                    problems.append(f"{doc.relative_to(ROOT)}:{line_number}: `{name}` does not exist")
            for match in re.finditer(r"`((?:[\w.-]+/)*[\w-]+\.mdx?)`\s*第\s*(\d+(?:\.\d+)*)\s*节", text):
                target = resolve_document(doc, match[1])
                if target is None:
                    continue
                number = re.escape(match[2])
                pattern = rf"^#{{2,6}}\s+{number}(?:\.(?!\d)|[、．\s]|$)"
                if not any(re.match(pattern, line) for _, line in prose_lines(target)[0]):
                    problems.append(f"{doc.relative_to(ROOT)}:{line_number}: {match[1]} has no section {match[2]}")


def check_structure(problems: list[str]) -> None:
    anchor_cache = {}
    for doc in maintained_documents():
        prose, unclosed = prose_lines(doc)
        if unclosed:
            problems.append(f"{doc.relative_to(ROOT)}: unclosed code fence")
        if sum(bool(re.match(r"^# ", line)) for _, line in prose) != 1:
            problems.append(f"{doc.relative_to(ROOT)}: needs exactly one top-level title")
        for number, line in prose:
            for link in re.findall(r"\[[^\]\n]*\]\(([^)]+)\)", line):
                link = link.strip("<>")
                parsed = urlsplit(link)
                if parsed.scheme or parsed.netloc:
                    continue
                target = (doc.parent / unquote(parsed.path)).resolve() if parsed.path else doc
                if not target.exists():
                    problems.append(f"{doc.relative_to(ROOT)}:{number}: missing link {link}")
                elif parsed.fragment and target.suffix in {".md", ".mdx"}:
                    if target not in anchor_cache:
                        anchor_cache[target] = heading_anchors(target)
                    if unquote(parsed.fragment) not in anchor_cache[target]:
                        problems.append(f"{doc.relative_to(ROOT)}:{number}: missing anchor {link}")


def check_sizes(problems: list[str]) -> None:
    for name, limit in MAX_BYTES.items():
        size = (ROOT / name).stat().st_size
        if size > limit:
            problems.append(f"{name}: {size} bytes, over {limit}; move detail to the document that owns it")


# Facts a document states about the repository: paths, files, `file · symbol` and test classes
# must exist, so a removed test or renamed file cannot stay described as current.
REPO_ROOTS = ("src/", "apps/", "scripts/", "server/", "website/", "docs/", "deploy/", "resources/",
              "tests/", "vendor/", "benches/", "fuzz/", ".github/", ".githooks/", ".claude/")
CODE_SUFFIXES = (".swift", ".rs", ".py", ".sh")
# Paths that live outside this checkout, named on purpose (each with where it lives).
EXTERNAL_PATHS = {
    "website/extensions/": "the deployed site's extension feeds on the server, kept when syncing",
    ".claude/settings.local.json": "a person's local Claude Code settings, never committed",
    "docs/config.yaml": "mihomo's upstream example configuration, fetched into the corpus",
}


def source_files() -> list[Path]:
    found = []
    for directory, subdirs, names in os.walk(ROOT):
        subdirs[:] = [n for n in subdirs if not n.startswith(".") and n not in GENERATED_DIRECTORIES
                      and n not in {"Snapshots", "build"}]
        found.extend(Path(directory) / n for n in names if n.endswith(CODE_SUFFIXES))
    return found


def git_ignored(path: str) -> bool:
    result = subprocess.run(["git", "check-ignore", "-q", "--no-index", path], cwd=ROOT, capture_output=True)
    return result.returncode == 0


def check_facts(problems: list[str]) -> None:
    sources = source_files()
    by_name: dict[str, list[Path]] = {}
    for path in sources:
        by_name.setdefault(path.name, []).append(path)
    test_classes = set()
    for path in sources:
        if path.suffix in {".swift", ".py"} and "test" in path.as_posix().lower():
            test_classes.update(re.findall(r"\b(?:class|struct)\s+(\w+Tests)\b",
                                           path.read_text(encoding="utf-8", errors="replace")))
    texts: dict[Path, str] = {}
    code = "\n".join(texts.setdefault(f, f.read_text(encoding="utf-8", errors="replace"))
                     for f in sources if f.suffix in {".swift", ".rs"})
    own_types = set(re.findall(r"\b(?:struct|class|enum|protocol|actor|extension|trait|type)\s+([A-Z]\w*)", code))
    words = set(re.findall(r"\b\w+\b", code))
    for doc in maintained_documents():
        where = doc.relative_to(ROOT)
        # Test names in commands, code blocks included: a skip list naming a removed class
        # silently runs everything else.
        for number, line in enumerate(doc.read_text(encoding="utf-8").splitlines(), 1):
            for match in re.finditer(r"(?:swift test[^'\n]*--(?:skip|filter)\s+|--skip`?\s*)'([\w|]+)'", line):
                for name in match[1].split("|"):
                    if name.endswith("Tests") and name not in test_classes:
                        problems.append(f"{where}:{number}: test class `{name}` in a test command does not exist")
        for number, line in prose_lines(doc)[0]:
            for match in re.finditer(r"`([^`\s]+)`", line):
                token = match[1]
                if token.startswith(REPO_ROOTS) and not re.search(r"[<{*?$]", token):
                    path = re.split(r"[:#]", token)[0]
                    if path in EXTERNAL_PATHS or path.rstrip("/") + "/" in EXTERNAL_PATHS:
                        continue
                    if not any((base / path).exists() for base in (ROOT, doc.parent)) and not git_ignored(path):
                        problems.append(f"{where}:{number}: `{token}` does not exist")
                elif re.fullmatch(r"[A-Z]\w*Tests", token) and token not in test_classes:
                    problems.append(f"{where}:{number}: test class `{token}` does not exist")
                elif re.fullmatch(r"[\w-]+\.(?:swift|rs|py|sh)", token) and token not in by_name:
                    problems.append(f"{where}:{number}: `{token}` is not a file in the repository")
            # `module::…::name` naming a Rust module of the core: the last name must exist.
            for match in re.finditer(r"`((?:[a-z_][a-z0-9_]*::)+)([a-z_][a-z0-9_]*)`", line):
                module = match[1].split("::")[0]
                if ((ROOT / "src" / f"{module}.rs").exists() or (ROOT / "src" / module).is_dir()) \
                        and match[2] not in words:
                    problems.append(f"{where}:{number}: `{match[1]}{match[2]}` is not in the code")
            # `Type.member` for a type this repository defines: the member must exist too.
            for match in re.finditer(r"`([A-Z]\w*)\.([a-z_]\w*)(?:\([^`]*\))?`", line):
                if match[1] in own_types and match[2] not in words:
                    problems.append(f"{where}:{number}: `{match[1]}.{match[2]}` is not in the code")
            # `file` · `symbol` (or `file` `symbol`, with more symbols after 、): each in that file.
            for match in re.finditer(r"`([\w./-]+\.(?:swift|rs|py|sh))`\s*(?:·\s*)?((?:`[\w.:()]+`(?:、|，|\s)*)+)", line):
                files = by_name.get(Path(match[1]).name, [])
                for named in re.findall(r"`([\w.:()]+)`", match[2]):
                    symbol = re.split(r"[.:]+", re.sub(r"\(.*", "", named).rstrip(".:"))[-1]
                    if files and symbol and not any(
                            re.search(rf"\b{re.escape(symbol)}\b",
                                      texts.setdefault(f, f.read_text(encoding="utf-8", errors="replace")))
                            for f in files):
                        problems.append(f"{where}:{number}: `{named}` is not in {match[1]}")


# Code and scripts that point at a document: the document must exist, so a comment never sends
# the reader to a file that was merged away.
CODE_MENTION_SUFFIXES = (".swift", ".rs", ".py", ".sh", ".yml", ".yaml", ".toml", ".css", ".js", ".html")


def removed_documents() -> set[str]:
    """Documents this repository once had under docs/ and no longer has. A mention of any other
    `docs/<name>.md` is an upstream project's document (anytls-go, mieru) and is left alone."""
    result = subprocess.run(["git", "log", "--format=", "--name-only", "--diff-filter=D", "--", "docs/"],
                            cwd=ROOT, capture_output=True, text=True)
    head = subprocess.run(["git", "ls-tree", "--name-only", "HEAD", "docs/"], cwd=ROOT, capture_output=True, text=True)
    names = result.stdout.split() + head.stdout.split()
    return {Path(line).name for line in names if line.endswith(".md") and not (DOCS / Path(line).name).is_file()}


def check_code_mentions(problems: list[str], removed: set[str] | None = None) -> None:
    removed = removed_documents() if removed is None else removed
    roots = ("src", "apps", "scripts", "server", "website", "fuzz", "benches", ".github", ".githooks")
    for top in roots:
        for directory, subdirs, names in os.walk(ROOT / top):
            subdirs[:] = [n for n in subdirs if not n.startswith(".") and n not in GENERATED_DIRECTORIES
                          and n not in {"Snapshots", "build", "corpus", "artifacts"}] if top != ".github" else subdirs
            for name in names:
                path = Path(directory) / name
                if not name.endswith(CODE_MENTION_SUFFIXES) and path.parent.name != ".githooks":
                    continue
                if path.name in {"docs_check.py", "test_docs_check.py"}:
                    continue
                text = path.read_text(encoding="utf-8", errors="replace")
                for number, line in enumerate(text.splitlines(), 1):
                    for match in re.finditer(r"\bdocs/([\w.-]+\.md)\b", line):
                        if match[1] in removed and not (DOCS / match[1]).is_file():
                            problems.append(f"{path.relative_to(ROOT)}:{number}: docs/{match[1]} does not exist")


def main() -> int:
    problems: list[str] = []
    check_map(problems)
    check_references(problems)
    check_structure(problems)
    check_sizes(problems)
    check_facts(problems)
    check_code_mentions(problems)
    for p in problems:
        print(p)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
