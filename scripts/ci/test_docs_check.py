"""Regression tests for keeping the working handoff short and actionable."""
import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("docs_check", Path(__file__).with_name("docs_check.py"))
CHECK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECK)

HANDOFF = """# 开发进度
## 1. 当前状态
已发布版本与工作区分开记录。
## 2. 待办
### 当前任务
- **事项**：整理流程（L0）。
- **负责人**：本会话。
- **范围**：流程文档与检查脚本。
- **交付条件**：状态无冲突，检查通过。
- **验证**：文档检查与回归测试。
- **下一步**：交付差异。
### 待办表
| 序 | 事项 | 状态 | 下一步或恢复条件 |
| --- | --- | --- | --- |
| 1 | 网络验证 | 暂缓 | 专用机 |
"""


class HandoffTests(unittest.TestCase):
    def check(self, text):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            docs = root / "docs"
            docs.mkdir()
            (root / "AGENTS.md").write_text("# 入口\n", encoding="utf-8")
            (docs / "development.md").write_text(text, encoding="utf-8")
            problems = []
            with patch.object(CHECK, "ROOT", root), patch.object(CHECK, "DOCS", docs):
                CHECK.check_sizes(problems)
                CHECK.check_handoff(problems)
            return problems

    def test_short_actionable_handoff_passes(self):
        self.assertEqual(self.check(HANDOFF), [])

    def test_one_line_cannot_hide_a_large_handoff(self):
        problems = self.check(HANDOFF + "证据" * 5000 + "\n")
        self.assertTrue(any("bytes" in p for p in problems), problems)
        self.assertTrue(any("characters" in p for p in problems), problems)

    def test_many_short_lines_still_have_a_total_budget(self):
        problems = self.check(HANDOFF + ("证" * 180 + "\n") * 30)
        self.assertTrue(any("bytes" in p for p in problems), problems)

    def test_starting_without_a_delivery_condition_is_rejected(self):
        text = "\n".join(line for line in HANDOFF.splitlines() if "**交付条件**" not in line)
        self.assertTrue(any("交付条件" in p for p in self.check(text)))

    def test_empty_scope_is_rejected(self):
        text = HANDOFF.replace("**范围**：流程文档与检查脚本。", "**范围**：")
        self.assertTrue(any("范围" in p for p in self.check(text)))

    def test_more_than_two_items_awaiting_the_user_are_rejected(self):
        rows = "".join(f"| {n} | 界面 {n} | 待用户确认 | 看对比 |\n" for n in range(2, 5))
        self.assertTrue(any("await the user" in p for p in self.check(HANDOFF + rows)))
        self.assertEqual(self.check(HANDOFF + rows.split("\n", 2)[0] + "\n"), [])

    def test_a_commit_state_on_the_card_is_rejected(self):
        text = HANDOFF.replace("**事项**：整理流程（L0）。", "**事项**：整理流程（L0）；已交付，未提交。")
        self.assertTrue(any("commit state" in p for p in self.check(text)))

    def test_commit_states_in_the_queue_are_left_alone(self):
        text = HANDOFF + "| 2 | 界面 | 已提交 `abc1234`（未发布） | 看对比 |\n"
        self.assertEqual(self.check(text), [])

    def test_second_current_task_is_rejected(self):
        self.assertTrue(any("当前任务" in p for p in self.check(HANDOFF + "\n### 当前任务\n")))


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

    def devlog(self, entries):
        text = "# 开发记录\n" + "".join(f"## {title}\n\n" + "".join(f"- {line}\n" for line in lines) + "\n"
                                       for title, lines in entries)
        return self.run_check({"docs/dev-log.md": text}, CHECK.check_devlog)

    def test_every_recent_devlog_entry_is_short_not_only_the_newest(self):
        problems = self.devlog([("2026-12-06：新", ["行"] * 4), ("2026-12-05：旧", ["行"] * 9)])
        self.assertTrue(any("2026-12-05：旧" in p and "9 lines" in p for p in problems), problems)

    def test_devlog_lines_cannot_be_joined_to_fit(self):
        problems = self.devlog([("2026-12-06：长", ["证" * 401])])
        self.assertTrue(any("characters" in p for p in problems), problems)

    def test_devlog_history_before_the_limit_is_left_alone(self):
        self.assertEqual(self.devlog([("2026-12-06：新", ["行"] * 3), ("2026-12-04：历史", ["行"] * 14)]), [])

    def test_superseded_table_kept_with_a_note_is_rejected(self):
        files = {"docs/README.md": "# 地图\n", "docs/a.md": "# 标准\n字号见 6.6；下表是旧写法，以 6.6 为准：\n"}
        self.assertTrue(any("superseded" in p for p in self.run_check(files, CHECK.check_superseded)))

    def test_recording_a_rejected_wording_is_allowed(self):
        files = {"docs/README.md": "# 地图\n", "docs/a.md": "# 决定\n否决过：“表头不透明”（文档里的旧写法）。\n"}
        self.assertEqual(self.run_check(files, CHECK.check_superseded), [])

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
