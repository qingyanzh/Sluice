#!/usr/bin/env python3
"""Check package selection and fail-closed feed publication without signing keys."""

import base64
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

spec = importlib.util.spec_from_file_location("appcasts", Path(__file__).resolve().parents[1] / "generate-appcasts.py")
appcasts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(appcasts)


class AppcastTests(unittest.TestCase):
    def test_packages_have_distinct_signatures_and_matching_lengths(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory)
            for index, arch in enumerate(appcasts.FEEDS.values(), 1):
                (target / f"Sluice-1.2.3-{arch}.dmg").write_bytes(bytes([index]) * index)

            def sign(args, **kwargs):
                data = Path(args[-1]).read_bytes()
                signature = base64.b64encode(data[:1] * 64).decode()
                return subprocess.CompletedProcess(args, 0, stdout=f'sparkle:edSignature="{signature}" length="{len(data)}"')

            with patch.object(appcasts.subprocess, "run", side_effect=sign):
                appcasts.generate("1.2.3", "123", "https://sluice.top", target, "signer", [])
            for index, (feed, arch) in enumerate(appcasts.FEEDS.items(), 1):
                item = ET.parse(target / feed).find("./channel/item")
                enclosure = item.find("enclosure")
                self.assertEqual(enclosure.attrib["url"], f"https://sluice.top/downloads/Sluice-1.2.3-{arch}.dmg")
                self.assertEqual(int(enclosure.attrib["length"]), index)
                self.assertEqual(base64.b64decode(enclosure.attrib[f"{{{appcasts.SPARKLE}}}edSignature"]), bytes([index]) * 64)
                self.assertEqual(item.find(f"{{{appcasts.SPARKLE}}}version").text, "123")

    def test_later_signing_failure_preserves_all_published_feeds(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory)
            for feed, arch in appcasts.FEEDS.items():
                (target / feed).write_text("previous")
                (target / f"Sluice-1.2.3-{arch}.dmg").write_bytes(b"x")
            signature = base64.b64encode(bytes(64)).decode()
            success = subprocess.CompletedProcess([], 0, stdout=f'sparkle:edSignature="{signature}" length="1"')
            with patch.object(appcasts.subprocess, "run", side_effect=[success, subprocess.CalledProcessError(1, "signer")]):
                with self.assertRaises(subprocess.CalledProcessError):
                    appcasts.generate("1.2.3", "123", "https://sluice.top", target, "signer", [])
            for feed in appcasts.FEEDS:
                self.assertEqual((target / feed).read_text(), "previous")
            self.assertFalse(list(target.glob(".appcasts-*")))


if __name__ == "__main__":
    unittest.main()
