#!/usr/bin/env python3
"""Prepare a release using tiny fixture DMGs and a fake signer, never a real build."""
import base64
import hashlib
import os
import plistlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
KEY = base64.b64encode(bytes(range(32))).decode()


def make_dmg(path, info):
    """A small read-only image holding Sluice.app/Contents/Info.plist, like a real installer."""
    with tempfile.TemporaryDirectory() as stage:
        contents = Path(stage) / "Sluice.app/Contents"
        contents.mkdir(parents=True)
        with open(contents / "Info.plist", "wb") as f:
            plistlib.dump(info, f)
        subprocess.run(["hdiutil", "create", "-quiet", "-ov", "-fs", "HFS+", "-format", "UDZO",
                        "-volname", "Sluice", "-srcfolder", stage, str(path)], check=True)


class SiteReleaseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # hdiutil create takes seconds: make each fixture image once and copy it per test.
        cls.images = tempfile.TemporaryDirectory()
        images = Path(cls.images.name)
        cls.good = images / "good.dmg"
        cls.unlicensed = images / "unlicensed.dmg"
        cls.other_key = images / "other-key.dmg"
        make_dmg(cls.good, {"SluiceLicensePublicKey": KEY})
        make_dmg(cls.unlicensed, {"CFBundleIdentifier": "dev.sluice.Sluice"})
        make_dmg(cls.other_key, {"SluiceLicensePublicKey": base64.b64encode(bytes(32)).decode()})

    @classmethod
    def tearDownClass(cls):
        cls.images.cleanup()

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        for folder in ("scripts/ci", "dist", "website/assets"):
            (self.root / folder).mkdir(parents=True)
        for name in ("site-release.sh", "generate-appcasts.py", "ci/license_key.py"):
            shutil.copy2(ROOT / "scripts" / name, self.root / "scripts" / name)
        for name in ("download.html", "index.html", "assets/i18n.js"):
            shutil.copy2(ROOT / "website" / name, self.root / "website" / name)
        (self.root / "apps/macos").mkdir(parents=True)
        shutil.copy2(ROOT / "apps/macos/Package.swift", self.root / "apps/macos/Package.swift")
        (self.root / "Cargo.toml").write_text('version = "1.2.3"\n')
        for arch in ("apple-silicon", "intel"):
            shutil.copy2(self.good, self.root / f"dist/Sluice-1.2.3-{arch}.dmg")
        (self.root / "dist/Sluice-1.2.3-universal.dmg").write_bytes(b"fixture")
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
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith("SPARKLE_ED_") and key not in ("RELEASE_BUILD", "ALLOW_UNLICENSED_BUILD")}
        # The expected key is given, so the test never asks the live site for it.
        self.env.update(VERSION="1.2.3", BUILD_NUMBER="123", PUBLISH_TEMPLATES="0", LICENSE_PUBLIC_KEY=KEY)
        self.target = self.root / "downloads"
        # The published list a release starts from, holding the installers the page still offers.
        self.target.mkdir()
        self.previous = {"Sluice-2.1.8-apple-silicon.dmg": "a" * 64, "Sluice-2.1.8-intel.dmg": "b" * 64}
        (self.target / "SHA256SUMS").write_text("".join(f"{d}  {n}\n" for n, d in self.previous.items()))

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

    def test_previous_release_links_survive_a_new_release(self):
        page = self.root / "website/download.html"
        block = lambda text: text[text.index("<!-- previous-release"):text.index("<!-- /previous-release -->")]
        before = block(page.read_text())
        self.assertIn("Sluice-2.1.8-apple-silicon.dmg", before)
        result = self.run_release()
        self.assertEqual(result.returncode, 0, result.stderr)
        after = page.read_text()
        self.assertEqual(block(after), before)
        self.assertIn('href="downloads/Sluice-1.2.3-apple-silicon.dmg"', after)

    def sums(self):
        return dict(reversed(line.split("  ")) for line in (self.target / "SHA256SUMS").read_text().splitlines())

    def test_previous_release_checksums_are_carried_forward(self):
        result = self.run_release()
        self.assertEqual(result.returncode, 0, result.stderr)
        sums = self.sums()
        for name, digest in self.previous.items():
            self.assertEqual(sums[name], digest)
        self.assertEqual(sorted(sums), sorted([*self.previous, "Sluice-1.2.3-apple-silicon.dmg", "Sluice-1.2.3-intel.dmg"]))

    def test_previous_release_checksum_is_computed_when_the_installer_is_present(self):
        (self.target / "Sluice-2.1.8-intel.dmg").write_bytes(b"older installer")
        result = self.run_release()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.sums()["Sluice-2.1.8-intel.dmg"], hashlib.sha256(b"older installer").hexdigest())

    def test_previous_release_without_a_checksum_stops_the_release(self):
        (self.target / "SHA256SUMS").write_text(f"{'a' * 64}  Sluice-2.1.8-apple-silicon.dmg\n")
        result = self.run_release()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Sluice-2.1.8-intel.dmg", result.stderr)
        self.assertFalse((self.target / "appcast-arm64.xml").exists(), "no feed may be published without every checksum")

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

    def assert_refused(self, result):
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(list(self.target.glob("*.dmg")) if self.target.exists() else [])
        self.assertFalse(list(self.target.glob("appcast*.xml")) if self.target.exists() else [])
        self.assertEqual(subprocess.run(["hdiutil", "info"], capture_output=True, text=True).stdout.count(self.temporary.name), 0,
                         "the check must detach the images it mounted")

    def test_development_package_without_license_key_is_not_published(self):
        shutil.copy2(self.unlicensed, self.root / "dist/Sluice-1.2.3-intel.dmg")
        self.env["ALLOW_UNLICENSED_BUILD"] = "1"  # declared at build time; publishing ignores it
        result = self.run_release()
        self.assert_refused(result)
        self.assertIn("缺少许可证公钥", result.stderr)

    def test_package_with_another_valid_key_is_not_published(self):
        shutil.copy2(self.other_key, self.root / "dist/Sluice-1.2.3-apple-silicon.dmg")
        result = self.run_release()
        self.assert_refused(result)
        self.assertIn("不一致", result.stderr)


if __name__ == "__main__":
    unittest.main()
