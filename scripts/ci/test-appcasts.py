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
    def test_only_two_native_installers_are_published(self):
        self.assertEqual(appcasts.FEEDS, {"appcast-arm64.xml": "apple-silicon", "appcast-x86_64.xml": "intel"})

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
                self.assertEqual(item.find(f"{{{appcasts.SPARKLE}}}minimumSystemVersion").text,
                                 appcasts.minimum_system_version())
            retired = ET.parse(target / "appcast.xml")
            self.assertIsNone(retired.find("./channel/item"), "legacy clients must never receive a wrong-architecture installer")
            self.assertEqual(retired.find("./channel/link").text, "https://sluice.top/download.html")

    def test_minimum_system_version_follows_the_deployment_target(self):
        with tempfile.TemporaryDirectory() as directory:
            package = Path(directory) / "Package.swift"
            package.write_text('let package = Package(platforms: [.macOS("26.1")])')
            self.assertEqual(appcasts.minimum_system_version(package), "26.1")
            package.write_text("let package = Package()")
            with self.assertRaises(ValueError):
                appcasts.minimum_system_version(package)

    def test_later_signing_failure_preserves_all_published_feeds(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory)
            for feed, arch in appcasts.FEEDS.items():
                (target / feed).write_text("previous")
                (target / f"Sluice-1.2.3-{arch}.dmg").write_bytes(b"x")
            (target / "appcast.xml").write_text("previous universal feed")
            signature = base64.b64encode(bytes(64)).decode()
            success = subprocess.CompletedProcess([], 0, stdout=f'sparkle:edSignature="{signature}" length="1"')
            with patch.object(appcasts.subprocess, "run", side_effect=[success, subprocess.CalledProcessError(1, "signer")]):
                with self.assertRaises(subprocess.CalledProcessError):
                    appcasts.generate("1.2.3", "123", "https://sluice.top", target, "signer", [])
            for feed in appcasts.FEEDS:
                self.assertEqual((target / feed).read_text(), "previous")
            self.assertEqual((target / "appcast.xml").read_text(), "previous universal feed")
            self.assertFalse(list(target.glob(".appcasts-*")))

    def test_github_download_base_and_explicit_unsigned_mode(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory)
            for arch in appcasts.FEEDS.values():
                (target / f"Sluice-1.2.3-{arch}.dmg").write_bytes(b"x")
            with patch.object(appcasts.subprocess, "run") as sign:
                appcasts.generate("1.2.3", "123", "https://sluice.top", target, "unused", [],
                                  download_base="https://github.com/o/r/releases/download/v1.2.3", allow_unsigned=True)
                sign.assert_not_called()
            for feed, arch in appcasts.FEEDS.items():
                enclosure = ET.parse(target / feed).find("./channel/item/enclosure")
                self.assertEqual(enclosure.attrib["url"], f"https://github.com/o/r/releases/download/v1.2.3/Sluice-1.2.3-{arch}.dmg")


if __name__ == "__main__":
    unittest.main()
