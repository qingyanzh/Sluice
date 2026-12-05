"""Regression tests for the pre-commit hook (.githooks/pre-commit) and the fast group of
scripts/ci/checks.sh that it runs.

Each test commits in a throwaway repository holding the real hook and check list, with the
checker scripts replaced by stubs, so it proves which staged paths run which step and what
the hook says, not what the checkers find.
"""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FAILING_STUB = "import sys\nprint('stub check failed')\nsys.exit(1)\n"
PASSING_STUB = "pass\n"
SHARED_HINT = "可能有其他会话在共用这个工作目录"


class PreCommitTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.repo = Path(self.directory.name) / "repo"
        home = Path(self.directory.name) / "home"
        home.mkdir()
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(home),
            "TMPDIR": self.directory.name,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
        }
        for relative in (".githooks/pre-commit", "scripts/ci/checks.sh"):
            target = self.repo / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / relative, target)
        # Every checker the fast steps name passes unless a test says otherwise.
        for relative in ("scripts/ci/network_inventory.py", "scripts/ci/docs_check.py",
                         "scripts/ci/icon_buttons.py", "scripts/templates.py"):
            self.write(relative, PASSING_STUB)
        self.write("docs/development.md", "status\n")
        self.write("docs/dev-log.md", "log\n")
        self.write("src/net.rs", "fn main() {}\n")
        self.git("init", "-q")
        self.git("config", "core.hooksPath", ".githooks")
        self.git("add", "-A")
        self.git("commit", "-q", "--no-verify", "-m", "base")

    def tearDown(self):
        self.directory.cleanup()

    def write(self, relative, text):
        path = self.repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, env=self.env,
                              capture_output=True, text=True, check=True)

    def commit(self, *paths):
        self.git("add", "--", *paths)
        return subprocess.run(["git", "commit", "-q", "-m", "change"], cwd=self.repo,
                              env=self.env, capture_output=True, text=True)

    # Fast checks: the staged paths pick the steps, and a failing step stops the commit.

    def test_a_failing_step_its_paths_reach_rejects_the_commit(self):
        self.write("scripts/ci/network_inventory.py", FAILING_STUB)
        self.git("commit", "-q", "--no-verify", "-am", "break the inventory")
        self.write("src/net.rs", "fn main() { spawn(); }\n")
        result = self.commit("src/net.rs")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("stub check failed", result.stderr)
        self.assertIn("提交被拒绝", result.stderr)

    def test_a_failing_step_other_paths_do_not_reach_stays_out_of_the_way(self):
        self.write("scripts/ci/icon_buttons.py", FAILING_STUB)
        self.git("commit", "-q", "--no-verify", "-am", "break the icon check")
        self.write("src/net.rs", "fn main() { spawn(); }\n")
        result = self.commit("src/net.rs")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_deleting_a_source_file_still_runs_its_step(self):
        self.write("scripts/ci/network_inventory.py", FAILING_STUB)
        self.git("commit", "-q", "--no-verify", "-am", "break the inventory")
        self.git("rm", "-q", "src/net.rs")
        result = subprocess.run(["git", "commit", "-q", "-m", "remove"], cwd=self.repo,
                                env=self.env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)

    def test_a_template_change_runs_the_template_check(self):
        self.write("scripts/templates.py", FAILING_STUB)
        self.git("commit", "-q", "--no-verify", "-am", "break the templates")
        self.write("resources/templates/smart-cn.yaml", "x: 1\n")
        self.assertNotEqual(self.commit("resources/templates/smart-cn.yaml").returncode, 0)

    # Shared files: a reminder, never a rejection.

    def test_untracked_change_to_a_shared_file_is_reported(self):
        self.write("docs/dev-log.md", "log\nanother session's line\n")
        self.write("notes.txt", "mine\n")
        result = self.commit("notes.txt")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(SHARED_HINT, result.stderr)
        self.assertIn("docs/dev-log.md", result.stderr)

    def test_new_snapshot_baseline_outside_the_commit_is_reported(self):
        self.write("apps/macos/Tests/SluiceAppTests/Snapshots/macos-26/home.png", "png")
        self.write("notes.txt", "mine\n")
        result = self.commit("notes.txt")
        self.assertIn(SHARED_HINT, result.stderr)
        self.assertIn("Snapshots/macos-26/home.png", result.stderr)

    def test_shared_file_partly_staged_is_reported(self):
        self.write("docs/development.md", "status\nmine\n")
        self.git("add", "docs/development.md")
        self.write("docs/development.md", "status\nmine\ntheirs\n")
        result = subprocess.run(["git", "commit", "-q", "-m", "change"], cwd=self.repo,
                                env=self.env, capture_output=True, text=True)
        self.assertIn(SHARED_HINT, result.stderr)

    def test_shared_file_wholly_in_the_commit_is_not_reported(self):
        self.write("docs/development.md", "status\nmine\n")
        result = self.commit("docs/development.md")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(SHARED_HINT, result.stderr)

    def test_other_leftover_files_are_not_reported(self):
        self.write("scratch.txt", "left over\n")
        self.write("notes.txt", "mine\n")
        result = self.commit("notes.txt")
        self.assertNotIn(SHARED_HINT, result.stderr)


if __name__ == "__main__":
    unittest.main()
