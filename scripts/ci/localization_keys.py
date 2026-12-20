#!/usr/bin/env python3
"""Every Chinese string literal passed to L(), .appHelp() or .actionHelp() has English.

The interface is written in Chinese and the Chinese text is the key into
apps/macos/Localization/en.lproj/Localizable.strings. A key that is missing there shows in
Chinese in the English interface, critical notices included ("网络保护自检未通过", 12-20).
This check resolves each literal the way `Localization.Table.lookup` does at run time: the
exact key, then line by line, then each " · " part, then a template with placeholders.
Interpolated literals are left to InterpolatedLocalizationTests (they need the compiler's
shapes). Exits 1 and lists file:line: text for each literal with no English.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "apps/macos"
SOURCES = APP / "Sources/SluiceApp"
ENGLISH = APP / "Localization/en.lproj/Localizable.strings"

IDEOGRAPH = re.compile(r"[\u4e00-\u9fff]")
CHINESE = re.compile(r"[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef]")
SPECIFIER = re.compile(r"%(?:@|lld|ld|d|u|llu|f|\.\d+f)")
CALLS = ("L(", ".appHelp(", ".actionHelp(")
ESCAPES = {"n": "\n", "t": "\t", '"': '"', "\\": "\\", "'": "'", "r": "\r", "0": "\0"}


def strings_table(text: str) -> dict[str, str]:
    """The key/value pairs of a .strings file (comments skipped, escapes decoded)."""
    out: dict[str, str] = {}
    i, n = 0, len(text)

    def literal(i: int) -> tuple[str, int]:
        assert text[i] == '"'
        i += 1
        buf = []
        while i < n and text[i] != '"':
            if text[i] == "\\" and i + 1 < n:
                c = text[i + 1]
                if c == "U" or c == "u":
                    buf.append(chr(int(text[i + 2:i + 6], 16)))
                    i += 6
                    continue
                buf.append(ESCAPES.get(c, c))
                i += 2
                continue
            buf.append(text[i])
            i += 1
        return "".join(buf), i + 1

    pending: list[str] = []
    while i < n:
        if text.startswith("/*", i):
            end = text.find("*/", i + 2)
            i = n if end < 0 else end + 2
        elif text.startswith("//", i):
            end = text.find("\n", i)
            i = n if end < 0 else end + 1
        elif text[i] == '"':
            value, i = literal(i)
            pending.append(value)
        elif text[i] == ";":
            if len(pending) == 2:
                out[pending[0]] = pending[1]
            pending = []
            i += 1
        else:
            i += 1
    return out


def expanded(table: dict[str, str]) -> dict[str, str]:
    """Multi-line keys also give each of their lines (`Localization.Table.expanded`)."""
    out = dict(table)
    for key, value in table.items():
        if "\n" not in key:
            continue
        keys, values = key.split("\n"), value.split("\n")
        if len(keys) != len(values):
            continue
        for k, v in zip(keys, values):
            if k and k not in out:
                out[k] = v
    return out


def templates(table: dict[str, str]) -> list[re.Pattern[str]]:
    """Keys with placeholders as patterns (`Localization.Table.templates`)."""
    out = []
    for key in table:
        if "%" not in key or not IDEOGRAPH.search(key):
            continue
        pattern, last = "", 0
        for m in SPECIFIER.finditer(key):
            pattern += re.escape(key[last:m.start()].replace("%%", "%")) + "(.+?)"
            last = m.end()
        pattern += re.escape(key[last:].replace("%%", "%"))
        out.append(re.compile(pattern, re.S))
    return out


class Resolver:
    def __init__(self, table: dict[str, str]):
        self.table = expanded(table)
        self.templates = templates(self.table)

    def covered(self, text: str) -> bool:
        if not CHINESE.search(text) or text in self.table:
            return True
        if "\n" in text:
            return all(self.covered(line) for line in text.split("\n"))
        if " · " in text and all(self.covered(part) for part in text.split(" · ")):
            return True
        for regex in self.templates:
            m = regex.fullmatch(text)
            if m and all(self.covered(part) for part in m.groups()):
                return True
        return False


def literals(text: str):
    """(line, text) of each plain string literal opening a call in CALLS."""
    for call in CALLS:
        start = 0
        while (i := text.find(call + '"', start)) >= 0:
            start = i + 1
            if call == "L(" and i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_"):
                continue
            j, buf, plain = i + len(call) + 1, [], True
            while j < len(text) and text[j] != '"':
                c = text[j]
                if c == "\n":
                    plain = False
                    break
                if c == "\\" and j + 1 < len(text):
                    if text[j + 1] == "(":
                        plain = False
                        break
                    buf.append(ESCAPES.get(text[j + 1], text[j + 1]))
                    j += 2
                    continue
                buf.append(c)
                j += 1
            if plain and IDEOGRAPH.search("".join(buf)):
                yield text.count("\n", 0, i) + 1, "".join(buf)


def missing() -> list[str]:
    resolver = Resolver(strings_table(ENGLISH.read_text(encoding="utf-8")))
    out = []
    for path in sorted(SOURCES.rglob("*.swift")):
        source = path.read_text(encoding="utf-8")
        for line, text in literals(source):
            if not resolver.covered(text):
                out.append(f"{path.relative_to(ROOT)}:{line}: {text!r}")
    return out


def main() -> int:
    problems = missing()
    for problem in problems:
        print(problem)
    if problems:
        print(f"{len(problems)} string(s) have no English; add them to {ENGLISH.relative_to(ROOT)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
