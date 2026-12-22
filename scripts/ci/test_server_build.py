#!/usr/bin/env python3
"""Exercise deployment reuse/failure paths without building or touching a server."""
import importlib.util
from pathlib import Path
import subprocess
import shutil
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("server_build", Path(__file__).resolve().parents[2] / "deploy/build-server.py")
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)


class ServerBuildTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory()
        self.addCleanup(self.work.cleanup)
        self.source = Path(self.work.name) / "server"
        self.source.mkdir()
        (self.source / "src").mkdir()
        (self.source / "src/main.rs").write_text("first")
        (self.source / "Cargo.lock").write_text("lock")
        self.target = Path(self.work.name) / "target"
        self.calls = []
        self.addCleanup(patch.stopall)
        patch.object(builder.subprocess, "check_output", return_value="fixed toolchain").start()
        patch.dict(builder.os.environ, {}, clear=True).start()
        patch.object(builder.subprocess, "run", side_effect=self.build).start()

    def build(self, args, **kwargs):
        self.calls.append(args)
        if args[1] == "build":
            release = self.target / "release"
            release.mkdir(parents=True, exist_ok=True)
            for name in builder.BINARIES:
                (release / name).write_bytes(b"executable")
                (release / name).chmod(0o755)

    def prepare(self, **kwargs):
        return builder.prepare(self.source, self.target, **kwargs)

    def test_unchanged_source_and_binaries_skip_all_three_cargo_steps(self):
        self.assertTrue(self.prepare())
        self.assertEqual([call[1] for call in self.calls], ["test", "clippy", "build"])
        self.calls.clear()
        self.assertFalse(self.prepare())
        self.assertEqual(self.calls, [])

    def test_source_dependency_toolchain_and_binary_changes_invalidate_reuse(self):
        self.prepare()
        for change in [lambda: (self.source / "src/main.rs").write_text("second"),
                       lambda: (self.source / "Cargo.lock").write_text("new dependency"),
                       lambda: (self.target / "release/sluice-gateway").write_bytes(b"replaced"),
                       lambda: builder.os.environ.update(RUSTFLAGS="-C opt-level=2")]:
            change()
            self.calls.clear()
            self.assertTrue(self.prepare())
            self.assertEqual(len(self.calls), 3)
        with patch.object(builder.subprocess, "check_output", return_value="new toolchain"):
            self.assertTrue(self.prepare())

    def test_failure_never_marks_new_sources_valid_or_runs_later_steps(self):
        self.prepare()
        stamp = self.target / ".sluice-validated-release.json"
        previous = stamp.read_bytes()
        (self.source / "src/main.rs").write_text("broken")
        with patch.object(builder.subprocess, "run", side_effect=subprocess.CalledProcessError(1, "cargo test")) as run:
            with self.assertRaises(subprocess.CalledProcessError):
                self.prepare()
            self.assertEqual(run.call_count, 1)
        self.assertEqual(stamp.read_bytes(), previous)

    def test_sources_changed_during_build_are_never_marked_valid(self):
        def change(args, **kwargs):
            self.build(args, **kwargs)
            (self.source / "src/main.rs").write_text("changed during validation")
        with patch.object(builder.subprocess, "run", side_effect=change):
            with self.assertRaisesRegex(RuntimeError, "changed during validation"):
                self.prepare()
        self.assertFalse((self.target / ".sluice-validated-release.json").exists())

    def test_force_revalidates_and_missing_binary_cannot_be_reused(self):
        self.prepare()
        self.assertTrue(self.prepare(force=True))
        (self.target / "release/sluice-account").unlink()
        self.assertTrue(self.prepare())

    def test_repository_configuration_reuses_across_checkouts_and_invalidates_on_change(self):
        config = self.source.parent / ".cargo/config.toml"
        config.parent.mkdir()
        config.write_text('[target.aarch64-apple-darwin]\nrustflags = ["--cfg", "aes_armv8"]\n')
        self.prepare()
        other = self.source.parent / "another-checkout/server"
        shutil.copytree(self.source, other)
        other_config = other.parent / ".cargo/config.toml"
        other_config.parent.mkdir()
        shutil.copy2(config, other_config)
        self.calls.clear()
        self.assertFalse(builder.prepare(other, self.target), "a different checkout path does not change compiler settings")
        self.assertEqual(self.calls, [])
        other_config.write_text('[build]\nrustflags = ["-C", "opt-level=2"]\n')
        self.assertTrue(builder.prepare(other, self.target))


if __name__ == "__main__":
    unittest.main()
