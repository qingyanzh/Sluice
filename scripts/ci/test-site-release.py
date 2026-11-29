#!/usr/bin/env python3
"""Prepare a release using fake package bytes and a fake signer, never a real build."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]


class SiteReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        for folder in ("scripts", "dist", "website/assets"):
            (self.root / folder).mkdir(parents=True)
        for name in ("site-release.sh", "generate-appcasts.py"):
            shutil.copy2(ROOT / "scripts" / name, self.root / "scripts" / name)
        for name in ("download.html", "index.html", "assets/i18n.js"):
            shutil.copy2(ROOT / "website" / name, self.root / "website" / name)
        (self.root / "Cargo.toml").write_text('version = "1.2.3"\n')
        for arch in ("apple-silicon", "intel", "universal"):
            (self.root / f"dist/Sluice-1.2.3-{arch}.dmg").write_bytes(b"fixture")
        signer = self.root / "apps/macos/.build/artifacts/sparkle/Sparkle/bin/sign_update"
        signer.parent.mkdir(parents=True)
        signer.write_text('''#!/usr/bin/env python3
import base64, pathlib, sys
file = pathlib.Path(sys.argv[-1])
print('sparkle:edSignature="' + base64.b64encode(bytes(64)).decode() + '" length="' + str(file.stat().st_size) + '"')
''')
        signer.chmod(0o755)
        templates = self.root / "scripts/publish-templates.sh"
        templates.write_text('#!/bin/bash\nset -eu\nprintf called > "$1/templates-called"\n')
        templates.chmod(0o755)
        self.env = {key: value for key, value in os.environ.items() if not key.startswith("SPARKLE_ED_")}
        self.env.update(VERSION="1.2.3", BUILD_NUMBER="123", PUBLISH_TEMPLATES="0")
        self.target = self.root / "downloads"

    def run_release(self):
        return subprocess.run(["bash", str(self.root / "scripts/site-release.sh"), str(self.target)],
                              env=self.env, capture_output=True, text=True)

    def test_only_native_files_checksums_and_feeds_without_template_work(self):
        result = self.run_release()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(p.name for p in self.target.glob("*.dmg")),
                         ["Sluice-1.2.3-apple-silicon.dmg", "Sluice-1.2.3-intel.dmg"])
        self.assertNotIn("universal", (self.target / "SHA256SUMS").read_text())
        self.assertIsNone(ET.parse(self.target / "appcast.xml").find("./channel/item"))
        self.assertFalse((self.target / "templates-called").exists())

    def test_template_publication_requires_explicit_opt_in(self):
        self.env["PUBLISH_TEMPLATES"] = "1"
        result = self.run_release()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.target / "templates-called").exists())

    def test_public_download_files_remain_readable_with_a_private_umask(self):
        previous = os.umask(0o077)
        try:
            result = self.run_release()
        finally:
            os.umask(previous)
        self.assertEqual(result.returncode, 0, result.stderr)
        for path in self.target.iterdir():
            self.assertEqual(path.stat().st_mode & 0o777, 0o644, path.name)

    def test_missing_native_package_does_not_publish_any_feed(self):
        (self.root / "dist/Sluice-1.2.3-intel.dmg").unlink()
        result = self.run_release()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(list(self.target.glob("appcast*.xml")))


if __name__ == "__main__":
    unittest.main()
