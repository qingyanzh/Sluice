"""What counts as a change's history in a comment (scripts/ci/comments_check.py)."""
import importlib.util
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location("comments_check", Path(__file__).with_name("comments_check.py"))
CHECK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECK)


class CommentTests(unittest.TestCase):
    def test_history_is_reported(self):
        for comment in ("// VM round 13: the row jumped", "// cut to one line (todo 26)", "/// grey (user 12-17)",
                        "// said once (user: “太多了”)", "// the band is the app's (12-18: it was not)"):
            self.assertEqual(len(CHECK.offenders(comment)), 1, comment)

    def test_facts_and_data_are_left_alone(self):
        for line in ("// Measured in the test VM: 184 pt.", "// 2026-11-07 00:00 Beijing = 2026-11-06 16:00 UTC.",
                     "// waits 10-20 ms between tries", 'let day = "12-18"', "/// `user:password` pairs, one a line",
                     'let url = "https://example.com/12-18"'):
            self.assertEqual(CHECK.offenders(line), [], line)


if __name__ == "__main__":
    unittest.main()
