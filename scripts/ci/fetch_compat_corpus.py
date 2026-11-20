#!/usr/bin/env python3
"""Download the public profiles listed in import-compat-corpus.json into a corpus dir.

Usage: fetch_compat_corpus.py <manifest> <corpus dir>

Each profile is saved as <name>.yaml. A profile that fails to download is reported and
left out (its baseline entry then shows as missing); exit status 1 only when none could
be fetched. Stdlib only.
"""
import json
import sys
import urllib.request
from pathlib import Path


def main():
    if len(sys.argv) != 3:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    manifest = json.loads(Path(sys.argv[1]).read_text())
    corpus = Path(sys.argv[2])
    corpus.mkdir(parents=True, exist_ok=True)
    fetched = 0
    for entry in manifest["profiles"]:
        target = corpus / f"{entry['name']}.yaml"
        request = urllib.request.Request(entry["url"], headers={"User-Agent": "sluice-import-compat"})
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                body = response.read()
        except OSError as e:
            print(f"skip {entry['name']}: {e}", file=sys.stderr)
            continue
        # Profiles are text; anything else (an HTML error page, a binary) is not one.
        try:
            body.decode("utf-8")
        except UnicodeDecodeError:
            print(f"skip {entry['name']}: not UTF-8 text", file=sys.stderr)
            continue
        target.write_bytes(body)
        fetched += 1
        print(f"fetched {entry['name']} ({len(body)} bytes)")
    return 0 if fetched else 1


if __name__ == "__main__":
    sys.exit(main())
