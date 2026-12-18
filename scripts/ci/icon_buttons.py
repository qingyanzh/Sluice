"""Fails when a SwiftUI button, menu or toggle shows only an SF Symbol and has no accessible name.

VoiceOver would read the symbol's name (or nothing). A name comes from `.accessibilityLabel`,
`.actionHelp` (sets the label) or `.adaptiveAction`; `.appHelp` sets only a hint.
Usage: scripts/ci/icon_buttons.py [dir, default apps/macos/Sources/SluiceApp]. Stdlib only.
"""
import glob
import re
import sys

NAMED = ("accessibilityLabel", "actionHelp(", "adaptiveAction(", "accessibilityHidden(true)")


def block(s, i):
    """End index (exclusive) of the brace block starting at s[i] == '{'."""
    depth = 0
    for j in range(i, len(s)):
        if s[j] == "{":
            depth += 1
        elif s[j] == "}":
            depth -= 1
            if depth == 0:
                return j + 1
    return len(s)


def modifiers(s, i):
    """The modifier chain after index i: following lines that start with '.'.

    Comment lines and blank lines between modifiers do not end the chain: Swift reads
    `.a()\n// why\n.b()` as one expression."""
    out = []
    rest = s[i:]
    first, _, tail = rest.partition("\n")
    out.append(first)
    for line in tail.split("\n"):
        stripped = line.strip()
        if stripped.startswith("."):
            out.append(line)
        elif stripped.startswith("//") or not stripped:
            continue
        else:
            break
    return "\n".join(out)


found = []
folder = sys.argv[1] if len(sys.argv) > 1 else "apps/macos/Sources/SluiceApp"
for path in sorted(glob.glob(folder + "/**/*.swift", recursive=True)):
    s = open(path, encoding="utf-8").read()
    for m in re.finditer(r"\b(Button|Menu|Toggle)\b(?!Style)", s):
        k = m.end()
        args = ""
        # Button(role: ...) { action } label: { ... }   or   Button { action } label: { ... }
        if k < len(s) and s[k] == "(":
            depth = 0
            for j in range(k, len(s)):
                depth += s[j] == "("
                depth -= s[j] == ")"
                if depth == 0:
                    args = s[k:j + 1]
                    k = j + 1
                    break
            if '"' in args or "LocalizedStringKey" in args:
                continue  # titled button
        while k < len(s) and s[k] in " \n":
            k += 1
        if k >= len(s) or s[k] != "{":
            continue
        end = block(s, k)
        after = s[end:end + 20].lstrip()
        if after.startswith("label:"):
            lab = end + s[end:].index("{")
            lab_end = block(s, lab)
            label = s[lab + 1:lab_end - 1].strip()
        else:
            # Button(action: x) { label } and Toggle(isOn: x) { label }: the block is the label.
            label = s[k + 1:end - 1].strip() if args else ""
            lab_end = end
        if not label.startswith("Image(systemName:"):
            continue
        if "Text(" in label or "Label(" in label:
            continue
        chain = label + modifiers(s, lab_end)
        if not any(n in chain for n in NAMED):
            found.append(f"{path.rsplit('/', 1)[1]}:{s[:m.start()].count(chr(10)) + 1}")
if found:
    print("Icon-only controls without an accessible name (add .actionHelp or .accessibilityLabel):")
    print("\n".join(found))
    sys.exit(1)
print("icon-only controls: all named")
