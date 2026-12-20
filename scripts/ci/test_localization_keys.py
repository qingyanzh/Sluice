import unittest

import localization_keys as lk


class ResolverTests(unittest.TestCase):
    def setUp(self):
        table = lk.strings_table(
            '/* c */ "错误" = "Error";\n"共 %lld 个" = "%lld in all";\n"第一行\\n第二行" = "One\\nTwo";\n'
        )
        self.resolver = lk.Resolver(table)

    def test_the_lookup_falls_back_as_the_app_does(self):
        self.assertTrue(self.resolver.covered("错误"))
        self.assertTrue(self.resolver.covered("错误 · 错误"), "each ' · ' part")
        self.assertTrue(self.resolver.covered("第二行"), "a line of a multi-line key")
        self.assertTrue(self.resolver.covered("共 3 个"), "a template")
        self.assertTrue(self.resolver.covered("Safari"), "no Chinese, nothing to translate")
        self.assertFalse(self.resolver.covered("调试"))
        self.assertFalse(self.resolver.covered("错误 · 调试"))

    def test_only_plain_literals_of_the_translating_calls_are_read(self):
        source = 'L("调试")\nText("标题")\nL("共 \\(n) 个")\nfooL("错误")\n.actionHelp("移除", detail: "")\n'
        self.assertEqual(list(lk.literals(source)), [(1, "调试"), (5, "移除")])

    def test_the_app_has_english_for_every_literal(self):
        self.assertEqual(lk.missing(), [])


if __name__ == "__main__":
    unittest.main()
