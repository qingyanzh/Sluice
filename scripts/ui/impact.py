#!/usr/bin/env python3
"""What an interface change touches, found mechanically instead of from memory.

Reads the working tree's diff (against HEAD, or --base) for the macOS app and prints:

- the snapshot fixtures that render a changed view (directly or through the views that
  use it), as the names `SLUICE_SNAPSHOT_FILTER` takes;
- changed views that no snapshot renders (to be looked at another way, or given a fixture);
- copy: Chinese text removed by the diff that still appears elsewhere (a copy left with the
  old wording), and added text without an English entry.

The view graph is per file: a file reaches another when it names a type or a view modifier
declared there. It over-reaches (a file with several views counts as one), never under-reaches
for named types. `--json` prints the same as data for `review.py`.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "apps/macos"
SOURCE_DIRS = [APP / "Sources/SluiceApp", APP / "Sources/SluiceMenuKit"]
UI_PREFIXES = ("apps/macos/Sources/SluiceApp/", "apps/macos/Sources/SluiceMenuKit/", "apps/macos/Sources/SluiceMenuBar/")
TEST_DIR = APP / "Tests/SluiceAppTests"
SNAPSHOT_TESTS = ["PageSnapshotTests", "DialogSnapshotTests", "AcceptanceSnapshotTests", "RichPageSnapshotTests"]
ENGLISH = APP / "Localization/en.lproj/Localizable.strings"

TYPE_DECL = re.compile(r"^\s*(?:@\w+\s+)*(?:(?:public|private|fileprivate|internal|final|indirect)\s+)*(?:struct|class|enum|protocol|actor)\s+(\w+)", re.M)
VIEW_DECL = re.compile(r"(?:struct|class|enum)\s+\w+[^{\n]*:\s*[^{\n]*\b(?:View|ViewModifier|ButtonStyle|ToggleStyle|MenuStyle|LabelStyle|Shape|NSViewRepresentable)\b")
EXTENSION = re.compile(r"^extension\s+(\w+)")
MEMBER_FUNC = re.compile(r"^    (?:@\w+\s+)*(?:(?:public|private|fileprivate|internal|static|nonisolated)\s+)*func\s+(\w+)")
VIEWISH = {"View", "Text", "Image", "Shape", "Button", "Label", "Toggle", "Menu", "Picker", "TextField"}
CHINESE_LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*[一-鿿](?:[^"\\\n]|\\.)*)"')
ENTRY = re.compile(r'\(\s*"([\w-]+)",\s*AnyView\(')
SELF_CALL = re.compile(r"Self\.(\w+)\(")
STATIC_FUNC = re.compile(r"^    (?:@MainActor\s+)?(?:private\s+)?static func (\w+)", re.M)


def git(*args: str) -> str:
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True, check=True).stdout


def changed_files(base: str) -> list[str]:
    tracked = git("diff", "--name-only", base, "--").split()
    untracked = git("ls-files", "--others", "--exclude-standard").split()
    return sorted({f for f in tracked + untracked if f.endswith(".swift") and f.startswith(UI_PREFIXES)})


def diff_lines(base: str, files: list[str]) -> tuple[list[str], list[str], dict[str, set[int] | None]]:
    """Added and removed lines of the diff, and the changed line numbers of each file in the
    working tree (None: the whole file, for an untracked one)."""
    added, removed = [], []
    where: dict[str, set[int] | None] = {}
    current = None
    tracked = set(git("ls-files", *files).split()) if files else set()
    if tracked:
        for line in git("diff", "-U0", base, "--", *sorted(tracked)).splitlines():
            if line.startswith("+++ "):
                current = line[6:] if line.startswith("+++ b/") else None
                continue
            if line.startswith("@@") and current:
                m = re.match(r"@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", line)
                first, count = int(m.group(1)), int(m.group(2) or 1)
                # A pure deletion touches the line it left a gap before.
                where.setdefault(current, set()).update(range(first, first + max(count, 1)))
                continue
            if line.startswith("+") and not line.startswith("+++"):
                added.append(line[1:])
            elif line.startswith("-") and not line.startswith("---"):
                removed.append(line[1:])
    for f in files:
        if f not in tracked and (ROOT / f).exists():
            added.extend((ROOT / f).read_text(encoding="utf-8", errors="replace").splitlines())
            where[f] = None
    return added, removed, where


TOP = re.compile(r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|private|fileprivate|internal|final|indirect)\s+)*(struct|class|enum|extension|protocol|actor|func)\s+(\w+)")


class Graph:
    """Top-level declarations (a type, an extension, a free function) and what each names.

    A node is one top-level chunk of a file. Naming a type reaches every chunk of that type
    (its declaration and its extensions); calling `.modifier(` reaches the extension that
    declares it. Extensions of View and other system types are reached only through their
    modifiers, never by the system type's name.
    """

    def __init__(self) -> None:
        self.text: dict[str, str] = {}
        for folder in SOURCE_DIRS:
            for path in folder.rglob("*.swift"):
                self.text[str(path.relative_to(ROOT))] = path.read_text(encoding="utf-8", errors="replace")
        # node id -> (file, first line, last line, kind, name, body)
        self.nodes: dict[str, tuple[str, int, int, str, str, str]] = {}
        by_type: dict[str, set[str]] = {}
        modifier: dict[str, str] = {}
        for f, t in self.text.items():
            lines = t.splitlines()
            heads = [(i, m.group(1), m.group(2)) for i, line in enumerate(lines) if (m := TOP.match(line))]
            for k, (i, kind, name) in enumerate(heads):
                j = heads[k + 1][0] if k + 1 < len(heads) else len(lines)
                # Leading comments and attributes of the next chunk belong to it, not to this one.
                body = "\n".join(lines[i:j])
                node = f"{f}:{i + 1}"
                self.nodes[node] = (f, i + 1, j, kind, name, body)
                if kind == "extension" and name in VIEWISH:
                    for line in lines[i:j]:
                        if fm := MEMBER_FUNC.match(line):
                            modifier.setdefault(fm.group(1), node)
                elif kind == "func":
                    modifier.setdefault(name, node)
                else:
                    by_type.setdefault(name, set()).add(node)
        self.by_type, self.modifier = by_type, modifier
        # A model that names a view (an enum of pages, a store that opens a window) does not draw
        # it: from a non-view chunk only other non-view chunks are reached. Otherwise every page
        # reaches every other page through `Core`.
        self.view_nodes = {n for n in self.nodes if self.is_view(n)}
        self.edges = {}
        for node, (*_, body) in self.nodes.items():
            named = self.named_in(body) - {node}
            self.edges[node] = named if node in self.view_nodes else named - self.view_nodes

    def named_in(self, text: str) -> set[str]:
        found: set[str] = set()
        for w in set(re.findall(r"\b[A-Z]\w*\b", text)):
            found |= self.by_type.get(w, set())
        for w in set(re.findall(r"\.?\b([a-z]\w*)\(", text)):
            if w in self.modifier:
                found.add(self.modifier[w])
        return found

    def is_view(self, node: str) -> bool:
        _, _, _, kind, name, body = self.nodes[node]
        return (kind == "extension" and name in VIEWISH) or bool(VIEW_DECL.search(body.split("{", 1)[0] + "{"))

    def reach(self, start: set[str]) -> set[str]:
        seen, stack = set(start), list(start)
        while stack:
            for nxt in self.edges.get(stack.pop(), ()):
                if nxt not in seen:
                    seen.add(nxt)
                    stack.append(nxt)
        return seen

    def nodes_at(self, file: str, lines: set[int] | None) -> set[str]:
        """The chunks of `file` that contain any of `lines` (all of them when None)."""
        return {n for n, (f, a, b, *_) in self.nodes.items() if f == file and (lines is None or any(a <= x <= b for x in lines))}


def fixtures(graph: Graph) -> list[dict]:
    """Each snapshot fixture: test, short name and the source files it renders."""
    out = []
    for test in SNAPSHOT_TESTS:
        path = TEST_DIR / f"{test}.swift"
        if not path.exists():
            continue
        text = path.read_text(encoding="utf-8")
        helpers: dict[str, str] = {}
        starts = [(m.start(), m.group(1)) for m in STATIC_FUNC.finditer(text)]
        for i, (pos, name) in enumerate(starts):
            end = starts[i + 1][0] if i + 1 < len(starts) else len(text)
            helpers[name] = text[pos:end]
        matches = list(ENTRY.finditer(text))
        for i, m in enumerate(matches):
            end = matches[i + 1].start() if i + 1 < len(matches) else m.end() + 400
            body = text[m.start():end]
            # A list entry ends at the line closing it; the next entry or the list's end follows.
            body = body.split("\n        ]", 1)[0]
            for _ in range(3):
                body += "".join(helpers.get(name, "") for name in set(SELF_CALL.findall(body)))
            out.append({"test": test, "name": m.group(1), "nodes": graph.reach(graph.named_in(body))})
    return out


def english_keys() -> set[str]:
    keys = set()
    if ENGLISH.exists():
        for m in re.finditer(r'^"((?:[^"\\]|\\.)*)"\s*=', ENGLISH.read_text(encoding="utf-8"), re.M):
            keys.add(m.group(1))
    return keys


def analyse(base: str) -> dict:
    files = changed_files(base)
    graph = Graph()
    added, removed, where = diff_lines(base, files)
    changed = set().union(*(graph.nodes_at(f, where.get(f)) for f in files)) if files else set()
    changed_views = sorted(n for n in changed if graph.is_view(n))
    all_fixtures = fixtures(graph)
    hit = [fx for fx in all_fixtures if fx["nodes"] & changed]
    covered = set().union(*(fx["nodes"] for fx in all_fixtures)) if all_fixtures else set()
    uncovered = [f"{graph.nodes[n][4]}（{graph.nodes[n][0].split('/')[-1]}:{graph.nodes[n][1]}）" for n in changed_views if n not in covered]
    changed_ui = sorted({graph.nodes[n][0] for n in changed_views})
    # Copy: wording the diff removed but that is still written somewhere else. Only interface
    # text counts: not the DEBUG-only Xcode previews (`Previews/`), not comments, and not the
    # command palette's search keywords (`keywords:`), which are matched, never shown.
    copy_files = [f for f in files if "/Previews/" not in f]
    copy_added, copy_removed, _ = diff_lines(base, copy_files) if copy_files else ([], [], {})

    def interface(line: str) -> str:
        if line.lstrip().startswith("//"):
            return ""
        return re.sub(r'keywords:\s*"[^"]*"', "", line)

    added_text = {s for line in copy_added for s in CHINESE_LITERAL.findall(interface(line))}
    removed_text = {s for line in copy_removed for s in CHINESE_LITERAL.findall(interface(line))} - added_text
    stale = []
    for phrase in sorted(removed_text):
        if len(phrase) < 2:
            continue
        for f, t in graph.text.items():
            for n, line in enumerate(t.splitlines(), 1):
                if f'"{phrase}"' in line:
                    stale.append({"text": phrase, "at": f"{f}:{n}"})
    keys = english_keys()
    untranslated = sorted(s for s in added_text if "\\(" not in s and s not in keys and not s.startswith(("app.", "/")))
    return {
        "base": base,
        "files": files,
        "ui_files": changed_ui,
        "fixtures": [{"test": fx["test"], "name": fx["name"]} for fx in hit],
        "page_filter": sorted({fx["name"] for fx in hit if fx["test"] == "PageSnapshotTests"}),
        "everything": bool(all_fixtures) and len(hit) == len(all_fixtures),
        "uncovered": uncovered,
        "stale_copy": stale,
        "untranslated": untranslated,
        # Whether the change can alter what is drawn: a view, or interface text, changed.
        "visual": bool(changed_views) or bool(added_text ^ {s for line in removed for s in CHINESE_LITERAL.findall(line)}),
    }


def report(result: dict) -> str:
    lines = []
    if not result["files"]:
        return "没有界面代码改动。"
    lines.append(f"改动的界面文件（{len(result['files'])}）：" + "、".join(Path(f).name for f in result["files"]))
    if result["everything"]:
        lines.append("受影响的快照：全部（改到了共用部件）。")
    else:
        names = sorted({f"{fx['test'].replace('SnapshotTests', '')}:{fx['name']}" for fx in result["fixtures"]})
        lines.append(f"受影响的快照（{len(names)}）：" + ("、".join(names) if names else "无"))
    if result["uncovered"]:
        lines.append("⚠ 没有快照覆盖的改动视图（用实时截图看，或给它加夹具）：")
        lines += [f"  - {f}" for f in result["uncovered"]]
    if result["stale_copy"]:
        lines.append("⚠ 被替换的文案在别处仍是旧说法：")
        lines += [f"  - 「{s['text']}」 {s['at']}" for s in result["stale_copy"]]
    if result["untranslated"]:
        lines.append("⚠ 新文案没有英文（Localization/en.lproj/Localizable.strings，若经 L() 或 SwiftUI 查找）：")
        lines += [f"  - 「{s}」" for s in result["untranslated"][:30]]
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--base", default="HEAD", help="compare with this revision (default HEAD)")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    result = analyse(args.base)
    print(json.dumps(result, ensure_ascii=False, indent=1) if args.json else report(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
