#!/usr/bin/env python3
"""Regressions for the license public key gate (scripts/ci/license_key.py) and its wiring."""
import base64
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import license_key  # noqa: E402

GOOD = base64.b64encode(bytes(range(32))).decode()


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf-8") as f:
        return f.read()


class KeyPolicy(unittest.TestCase):
    def test_valid_key_passes_in_every_mode(self):
        for env in ({}, {"RELEASE_BUILD": "1"}, {"ALLOW_UNLICENSED_BUILD": "1"}):
            self.assertTrue(license_key.decide(GOOD, env)[0], env)
        self.assertTrue(license_key.decide(f" {GOOD}\t", {})[0])

    def test_missing_key_fails_unless_development_is_declared(self):
        for value in (None, "", "  "):
            self.assertFalse(license_key.decide(value, {})[0])
            self.assertFalse(license_key.decide(value, {"RELEASE_BUILD": "1"})[0])
            self.assertFalse(license_key.decide(value, {"ALLOW_UNLICENSED_BUILD": "0"})[0])
            self.assertFalse(license_key.decide(value, {"ALLOW_UNLICENSED_BUILD": "yes"})[0])
            self.assertTrue(license_key.decide(value, {"ALLOW_UNLICENSED_BUILD": "1"})[0])

    def test_release_build_cannot_skip(self):
        env = {"RELEASE_BUILD": "1", "ALLOW_UNLICENSED_BUILD": "1"}
        self.assertFalse(license_key.decide(None, env)[0])
        self.assertFalse(license_key.decide(GOOD, env)[0])

    def test_invalid_key_fails_even_when_development_is_declared(self):
        bad = [
            "not base64!",
            base64.b64encode(bytes(31)).decode(),
            base64.b64encode(bytes(33)).decode(),
            base64.b64encode(bytes(64)).decode(),
            GOOD.rstrip("="),  # missing padding: Data(base64Encoded:) rejects it too
            GOOD[:20] + "\n" + GOOD[20:],
            "<string>" + GOOD,
            42,
        ]
        for value in bad:
            for env in ({}, {"ALLOW_UNLICENSED_BUILD": "1"}, {"RELEASE_BUILD": "1"}):
                self.assertFalse(license_key.decide(value, env)[0], (value, env))


class AppCheck(unittest.TestCase):
    def make_app(self, root, info):
        app = os.path.join(root, "Sluice.app")
        os.makedirs(os.path.join(app, "Contents"))
        with open(os.path.join(app, "Contents", "Info.plist"), "wb") as f:
            plistlib.dump(info, f)
        return app

    def run_cli(self, *args, env=None):
        clean = {k: v for k, v in os.environ.items() if k not in ("LICENSE_PUBLIC_KEY", "RELEASE_BUILD", "ALLOW_UNLICENSED_BUILD")}
        clean.update(env or {})
        return subprocess.run([sys.executable, "-I", os.path.join(HERE, "license_key.py"), *args],
                              env=clean, capture_output=True, text=True)

    def test_app_with_valid_key_passes(self):
        with tempfile.TemporaryDirectory() as d:
            app = self.make_app(d, {"CFBundleIdentifier": "dev.sluice.Sluice", "SluiceLicensePublicKey": GOOD})
            self.assertEqual(self.run_cli("app", app, env={"RELEASE_BUILD": "1"}).returncode, 0)

    def test_app_without_key_fails(self):
        # What the old build-app.sh produced when LICENSE_PUBLIC_KEY was not set.
        with tempfile.TemporaryDirectory() as d:
            app = self.make_app(d, {"CFBundleIdentifier": "dev.sluice.Sluice"})
            result = self.run_cli("app", app)
            self.assertEqual(result.returncode, 1)
            self.assertIn("缺少许可证公钥", result.stderr)
            self.assertEqual(self.run_cli("app", app, env={"RELEASE_BUILD": "1"}).returncode, 1)
            self.assertEqual(self.run_cli("app", app, env={"ALLOW_UNLICENSED_BUILD": "1"}).returncode, 0)

    def test_app_with_bad_key_or_plist_fails(self):
        with tempfile.TemporaryDirectory() as d:
            app = self.make_app(d, {"SluiceLicensePublicKey": base64.b64encode(bytes(16)).decode()})
            self.assertEqual(self.run_cli("app", app, env={"ALLOW_UNLICENSED_BUILD": "1"}).returncode, 1)
        self.assertEqual(self.run_cli("app", "/nonexistent/Sluice.app").returncode, 1)

    def test_app_must_carry_the_given_key(self):
        other = base64.b64encode(bytes(32)).decode()
        with tempfile.TemporaryDirectory() as d:
            app = self.make_app(d, {"SluiceLicensePublicKey": other})
            self.assertEqual(self.run_cli("app", app).returncode, 0)
            result = self.run_cli("app", app, env={"RELEASE_BUILD": "1", "LICENSE_PUBLIC_KEY": GOOD})
            self.assertEqual(result.returncode, 1)
            self.assertIn("不一致", result.stderr)
            self.assertEqual(self.run_cli("app", app, env={"LICENSE_PUBLIC_KEY": f" {other} "}).returncode, 0)
        with tempfile.TemporaryDirectory() as d:
            app = self.make_app(d, {})
            self.assertEqual(self.run_cli("app", app, env={"ALLOW_UNLICENSED_BUILD": "1", "LICENSE_PUBLIC_KEY": GOOD}).returncode, 1)

    def test_corrupt_info_plist_fails_with_a_message(self):
        with tempfile.TemporaryDirectory() as d:
            app = self.make_app(d, {})
            with open(os.path.join(app, "Contents", "Info.plist"), "w") as f:
                f.write("<?xml version='1.0'?><plist><dict><key>x</key>")
            result = self.run_cli("app", app, env={"ALLOW_UNLICENSED_BUILD": "1"})
            self.assertEqual(result.returncode, 1)
            self.assertIn("无法读取", result.stderr)
            self.assertNotIn("Traceback", result.stderr)

    def test_key_command_reads_the_environment(self):
        self.assertEqual(self.run_cli("key").returncode, 1)
        self.assertEqual(self.run_cli("key", env={"LICENSE_PUBLIC_KEY": GOOD}).returncode, 0)
        self.assertEqual(self.run_cli("key", env={"ALLOW_UNLICENSED_BUILD": "1"}).returncode, 0)
        self.assertEqual(self.run_cli("key", env={"LICENSE_PUBLIC_KEY": "abc"}).returncode, 1)
        self.assertEqual(self.run_cli().returncode, 2)


class Wiring(unittest.TestCase):
    """The packaging scripts and the release workflow must run the gate, in the right places."""

    def test_build_app_checks_before_building_and_after_writing_info_plist(self):
        script = read("scripts/build-app.sh")
        key_check = script.find("scripts/ci/license_key.py key")
        app_check = script.find('scripts/ci/license_key.py app "$app"')
        self.assertGreater(key_check, 0, "build-app.sh must check LICENSE_PUBLIC_KEY")
        self.assertLess(key_check, script.find("cargo build"), "check the key before the long build")
        last_edit = max(script.rfind('"$app/Contents/Info.plist"'), script.rfind("NSSystemExtensionUsageDescription"))
        self.assertGreater(app_check, last_edit, "check after the last Info.plist edit")
        self.assertLess(app_check, script.find("codesign "), "check Info.plist before signing")
        # The old behaviour: a missing key only printed a warning.
        self.assertNotIn("this build does not check licenses", script)
        for path in ("scripts/build-app.sh", "scripts/build-dmg.sh", "scripts/site-release.sh"):
            for line in read(path).splitlines():
                if "license_key.py" in line and not line.lstrip().startswith("#"):
                    self.assertNotRegex(line, r"\|\||^\s*if\b|!\s*python", f"{path}: the gate's failure must stop the script")
            self.assertNotIn("set +e", read(path))

    def test_build_dmg_checks_the_app_it_packages(self):
        script = read("scripts/build-dmg.sh")
        check = script.find("scripts/ci/license_key.py app dist/Sluice.app")
        self.assertGreater(check, 0)
        self.assertLess(check, script.find("hdiutil create"))

    def test_site_release_checks_both_packages_before_publishing(self):
        script = read("scripts/site-release.sh")
        check = script.find("scripts/ci/license_key.py app")
        self.assertGreater(check, 0)
        self.assertIn("RELEASE_BUILD=1", script[script.rfind("\n", 0, script.rfind("\n", 0, check)):check])
        self.assertLess(check, script.find("cp \"$dmg\""), "check before copying any package")
        self.assertLess(check, script.find("generate-appcasts.py \"$version\""))

    def test_development_callers_declare_the_skip(self):
        self.assertIn("ALLOW_UNLICENSED_BUILD=1 bash scripts/build-app.sh", read(".github/workflows/integration.yml"))
        local = read("scripts/local-check.sh")
        self.assertIn("ALLOW_UNLICENSED_BUILD=1 scripts/build-app.sh", local)
        self.assertIn("ALLOW_UNLICENSED_BUILD=1 scripts/build-dmg.sh", local)

    def test_release_workflow_declares_a_release_build_with_the_secret_key(self):
        workflow = read(".github/workflows/release.yml")
        self.assertRegex(workflow, r"\n      LICENSE_PUBLIC_KEY: \$\{\{ secrets\.LICENSE_PUBLIC_KEY \}\}\n")
        self.assertRegex(workflow, r'\n      RELEASE_BUILD: "1"\n')
        self.assertNotIn("ALLOW_UNLICENSED_BUILD", workflow)
        self.assertLess(workflow.find("scripts/ci/license_key.py key"), workflow.find("scripts/build-dmgs.sh"))

    def test_release_checklist_declares_a_release_build(self):
        doc = read("docs/release.md")
        section = doc[doc.find("### 0.3"):doc.find("### 0.4")]
        self.assertIn("RELEASE_BUILD=1", section)
        self.assertIn("LICENSE_PUBLIC_KEY=", section)
        self.assertNotIn("ALLOW_UNLICENSED_BUILD=1 ", section.split("```")[1])


if __name__ == "__main__":
    unittest.main()
