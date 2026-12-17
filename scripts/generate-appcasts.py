#!/usr/bin/env python3
"""Sign both native update feeds before replacing any published feed."""

import argparse
import base64
from email.utils import formatdate
import os
from pathlib import Path
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
FEEDS = {"appcast-arm64.xml": "apple-silicon", "appcast-x86_64.xml": "intel"}
PACKAGE = Path(__file__).resolve().parents[1] / "apps/macos/Package.swift"


def minimum_system_version(package=PACKAGE):
    """The app's deployment target, so Sparkle never offers it to a Mac that cannot run it."""
    match = re.search(r'\.macOS\("([0-9][0-9.]*)"\)', Path(package).read_text(encoding="utf-8"))
    if not match:
        raise ValueError(f"No macOS deployment target in {package}")
    return match.group(1)


def generate(version, build, site, target, signer, key_args, *, download_base=None, allow_unsigned=False):
    target = Path(target)
    ET.register_namespace("sparkle", SPARKLE)
    date = formatdate(usegmt=True)
    minimum = minimum_system_version()
    with tempfile.TemporaryDirectory(prefix=".appcasts-", dir=target) as staging:
        for feed, arch in FEEDS.items():
            filename = f"Sluice-{version}-{arch}.dmg"
            dmg = target / filename
            if allow_unsigned:
                enclosure = ET.Element("enclosure", length=str(dmg.stat().st_size))
            else:
                result = subprocess.run([str(signer), *key_args, str(dmg)], check=True, capture_output=True, text=True)
                enclosure = ET.fromstring(f'<enclosure xmlns:sparkle="{SPARKLE}" {result.stdout.strip()}/>')
                signature = enclosure.attrib[f"{{{SPARKLE}}}edSignature"]
                if len(base64.b64decode(signature, validate=True)) != 64 or int(enclosure.attrib["length"]) != dmg.stat().st_size:
                    raise ValueError(f"Invalid signature metadata for {filename}")
            base = download_base or f"{site.rstrip('/')}/downloads"
            enclosure.set("url", f"{base.rstrip('/')}/{filename}")
            enclosure.set("type", "application/octet-stream")
            rss = ET.Element("rss", version="2.0")
            channel = ET.SubElement(rss, "channel")
            ET.SubElement(channel, "title").text = "Sluice"
            item = ET.SubElement(channel, "item")
            for name, text in [("title", version), ("pubDate", date), ("link", f"{site.rstrip('/')}/download.html"),
                               (f"{{{SPARKLE}}}version", build), (f"{{{SPARKLE}}}shortVersionString", version),
                               (f"{{{SPARKLE}}}minimumSystemVersion", minimum)]:
                ET.SubElement(item, name).text = text
            item.append(enclosure)
            ET.indent(rss)
            path = Path(staging) / feed
            ET.ElementTree(rss).write(path, encoding="utf-8", xml_declaration=True)
            path.chmod(0o644)
        # Old clients cannot choose an architecture. Leave a valid empty feed and a
        # manual-download link instead of continuing to publish a universal installer
        # or ever offering an ARM package to an Intel Mac.
        retired = ET.Element("rss", version="2.0")
        channel = ET.SubElement(retired, "channel")
        ET.SubElement(channel, "title").text = "Sluice — download for your Mac"
        ET.SubElement(channel, "link").text = f"{site.rstrip('/')}/download.html"
        ET.SubElement(channel, "description").text = "Download the installer for your Mac from the website."
        retired_path = Path(staging) / "appcast.xml"
        ET.ElementTree(retired).write(retired_path, encoding="utf-8", xml_declaration=True)
        retired_path.chmod(0o644)
        for feed in [*FEEDS, "appcast.xml"]:
            os.replace(Path(staging) / feed, target / feed)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("version", "build", "site", "target", "signer"):
        parser.add_argument(name)
    parser.add_argument("--download-base")
    parser.add_argument("--allow-unsigned", action="store_true", help="GitHub builds without a signing secret only")
    args, key_args = parser.parse_known_args()
    generate(args.version, args.build, args.site, args.target, args.signer, key_args,
             download_base=args.download_base, allow_unsigned=args.allow_unsigned)
