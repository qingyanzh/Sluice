"""Regression tests for the document checker."""
import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("docs_check", Path(__file__).with_name("docs_check.py"))
CHECK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECK)

class SizeTests(unittest.TestCase):
    def test_a_long_entry_page_is_reported(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "docs").mkdir()
            (root / "AGENTS.md").write_text("# 入口\n", encoding="utf-8")
            (root / "docs/development.md").write_text("# 进度\n" + "证据" * 5000, encoding="utf-8")
            problems = []
            with patch.object(CHECK, "ROOT", root):
                CHECK.check_sizes(problems)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("docs/development.md", problems[0])


class DocumentTests(unittest.TestCase):
    def run_check(self, files, callback):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, text in files.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, encoding="utf-8")
            problems = []
            with patch.object(CHECK, "ROOT", root), patch.object(CHECK, "DOCS", root / "docs"):
                callback(problems)
            return problems

    def test_code_examples_do_not_become_headings_or_links(self):
        files = {"docs/a.md": "# 文档\n```sh\n# 注释\n[示例](missing.md)\n```\n"}
        self.assertEqual(self.run_check(files, CHECK.check_structure), [])

    def test_unclosed_code_fence_is_rejected(self):
        self.assertTrue(self.run_check({"docs/a.md": "# 文档\n```sh\necho x\n"}, CHECK.check_structure))

    def test_relative_links_and_chinese_heading_anchors(self):
        files = {"docs/a.md": "# 入口\n[安装](../server/README.md#安装与启动)\n",
                 "server/README.md": "# 服务\n## 安装与启动\n"}
        self.assertEqual(self.run_check(files, CHECK.check_structure), [])

    def test_existing_file_with_a_missing_anchor_is_rejected(self):
        files = {"docs/a.md": "# 入口\n[旧节](b.md#gone)\n", "docs/b.md": "# 目标\n"}
        self.assertTrue(any("anchor" in p for p in self.run_check(files, CHECK.check_structure)))

    def test_map_covers_documents_outside_docs(self):
        files = {"docs/README.md": "# 地图\n", "website/AUTH.md": "# 契约\n"}
        self.assertTrue(any("website/AUTH.md" in p for p in self.run_check(files, CHECK.check_map)))

    def test_new_module_document_cannot_escape_the_map(self):
        files = {"docs/README.md": "# 地图\n", "server/OPERATIONS.md": "# 运维\n"}
        self.assertTrue(any("server/OPERATIONS.md" in p for p in self.run_check(files, CHECK.check_map)))

    def test_current_engineering_sections_are_not_mistaken_for_old_sections(self):
        files = {"docs/a.md": "# 入口\n见 `engineering.md` 第 3 节与第 10 节。\n",
                 "docs/engineering.md": "# 流程\n## 3. 决定权\n## 10. 复盘\n"}
        self.assertEqual(self.run_check(files, CHECK.check_references), [])


    FACT_SOURCES = {"docs/README.md": "# 地图\n",
                    "apps/Tests/LiveTests.swift": "@MainActor final class LiveTests: XCTestCase {}\n",
                    "src/route.rs": "pub fn decide() {}\n"}

    def facts(self, text):
        return self.run_check({**self.FACT_SOURCES, "docs/a.md": "# 测试\n" + text}, CHECK.check_facts)

    def test_existing_facts_pass(self):
        self.assertEqual(self.facts("`LiveTests` 覆盖；`src/route.rs` · `decide`；`route.rs`。\n"), [])

    def test_removed_test_class_is_reported(self):
        self.assertTrue(any("GoneTests" in p for p in self.facts("`GoneTests` 覆盖迁移。\n")))

    def test_removed_test_in_a_skip_list_is_reported(self):
        text = "```bash\nswift test --skip 'LiveTests|GoneTests'\n```\n"
        self.assertTrue(any("GoneTests" in p for p in self.facts(text)))

    def test_missing_path_file_and_symbol_are_reported(self):
        problems = self.facts("`src/old.rs`；`old.swift`；`src/route.rs` · `gone`。\n")
        self.assertEqual(len(problems), 3, problems)

    def test_type_members_and_rust_paths_are_checked(self):
        self.assertEqual(self.facts("系统类型不查：`NSToolbar.displayMode`；`route::decide`。\n"), [])
        problems = self.facts("`LiveTests.removedHelper`；`route::tests::gone_case`。\n")
        self.assertEqual(len(problems), 2, problems)

    def test_a_table_cell_naming_a_file_and_several_symbols_checks_each(self):
        problems = self.facts("| 源码 | `src/route.rs` `decide`、`gone_fn` |\n")
        self.assertEqual([p for p in problems if "gone_fn" in p] != [], True, problems)
        self.assertFalse(any("`decide`" in p for p in problems), problems)

    def test_code_comments_cannot_point_at_a_removed_document(self):
        files = {"docs/README.md": "# 地图\n", "src/a.rs": "// see docs/helper.md\n// anytls-go/docs/protocol.md\n"}
        problems = self.run_check(files, lambda found: CHECK.check_code_mentions(found, removed={"helper.md"}))
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("docs/helper.md", problems[0])

    def test_placeholders_and_named_external_paths_pass(self):
        self.assertEqual(self.facts("`fuzz/artifacts/<目标>/`；`website/extensions/`。\n"), [])


if __name__ == "__main__":
    unittest.main()
