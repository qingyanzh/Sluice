"""Regression tests for the interface review record (scripts/ui/gate.py)."""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

UI = Path(__file__).resolve().parent.parent / "ui"
sys.path.insert(0, str(UI))
SPEC = importlib.util.spec_from_file_location("gate", UI / "gate.py")
GATE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GATE)


class ReviewRecordTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        (self.root / "A.swift").write_text("a\n")
        (self.root / "B.swift").write_text("b\n")
        self.files = ["A.swift", "B.swift"]
        self.recorded = GATE.file_states(self.files, self.root)

    def tearDown(self):
        self.directory.cleanup()

    def test_unchanged_contents_stay_covered(self):
        self.assertTrue(GATE.covers(self.recorded, self.files, self.root))

    def test_committing_part_of_the_reviewed_change_keeps_the_rest_covered(self):
        self.assertTrue(GATE.covers(self.recorded, ["B.swift"], self.root))

    def test_editing_a_reviewed_file_voids_the_review(self):
        (self.root / "B.swift").write_text("b changed\n")
        self.assertFalse(GATE.covers(self.recorded, self.files, self.root))

    def test_a_file_the_review_never_saw_is_not_covered(self):
        (self.root / "C.swift").write_text("c\n")
        self.assertFalse(GATE.covers(self.recorded, self.files + ["C.swift"], self.root))

    def test_deleting_a_reviewed_file_voids_the_review(self):
        (self.root / "A.swift").unlink()
        self.assertFalse(GATE.covers(self.recorded, self.files, self.root))

    def test_an_old_diff_hash_record_is_not_trusted(self):
        self.assertFalse(GATE.covers(None, self.files, self.root))


if __name__ == "__main__":
    unittest.main()
