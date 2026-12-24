"""Tests for tools/check_lua_blocks.py.

Run from the repository root:

    python3 -m unittest discover -s tests
"""

import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "tools"))

import check_lua_blocks  # noqa: E402


class CheckTest(unittest.TestCase):
    def setUp(self):
        self._dir = tempfile.TemporaryDirectory()
        self.addCleanup(self._dir.cleanup)

    def check_bytes(self, data: bytes) -> list[str]:
        path = pathlib.Path(self._dir.name) / "sample.lua"
        path.write_bytes(data)
        return check_lua_blocks.check(path)

    def check_source(self, source: str) -> list[str]:
        return self.check_bytes(source.encode("utf-8"))

    def test_balanced_source_passes(self):
        source = """
local function f(x)
  if x then
    for i = 1, 3 do print(i) end
    while false do end
    repeat until true
  end
  return { a = x[1] }
end
"""
        self.assertEqual(self.check_source(source), [])

    def test_missing_end(self):
        problems = self.check_source("local function f()\n  if x then\n  end\n")
        self.assertEqual(problems, ["1 unclosed block(s): missing 'end'"])

    def test_unexpected_end_reports_line(self):
        problems = self.check_source("local x = 1\nend\n")
        self.assertEqual(problems, ["unexpected 'end' at line 2"])

    def test_bracket_imbalance(self):
        self.assertIn("paren imbalance: +1", self.check_source("print((1)\n"))
        self.assertIn("brace imbalance: -1", self.check_source("local t = {}}\n"))
        self.assertIn("bracket imbalance: +1", self.check_source("local v = t[1\n"))

    def test_keywords_in_strings_and_comments_are_ignored(self):
        source = """
-- if this were code it would need an end
--[[ function do if ( { [ ]]
--[==[ nested ]] still a comment ]==]
local a = "end ) } ]"
local b = 'function do \\' if'
local c = [[ if ( function ]]
local d = [=[ end ]] end ]=]
"""
        self.assertEqual(self.check_source(source), [])

    def test_multiline_comments_preserve_line_numbers(self):
        source = """--[[
line 2
line 3
]]
local x = package.loaded
"""
        self.assertEqual(
            self.check_source(source),
            ["forbidden Lightroom sandbox global 'package' at line 5"],
        )

    def test_forbidden_sandbox_globals_are_rejected(self):
        cases = [
            ("if package.loaded.x then end\n", "package"),
            ("dofile('x.lua')\n", "dofile"),
            ("loadfile('x.lua')\n", "loadfile"),
            ("loadstring('return 1')\n", "loadstring"),
            ("local tb = debug.traceback()\n", "debug"),
            ("setfenv(1, {})\n", "setfenv"),
            ("local e = getfenv(1)\n", "getfenv"),
        ]
        for source, name in cases:
            with self.subTest(global_name=name):
                self.assertEqual(
                    self.check_source(source),
                    [f"forbidden Lightroom sandbox global '{name}' at line 1"],
                )

    def test_os_execute_is_rejected(self):
        self.assertEqual(
            self.check_source("os.execute('echo hi')\n"),
            ["forbidden Lightroom sandbox call 'os.execute' at line 1"],
        )

    def test_forbidden_names_as_fields_methods_or_strings_are_allowed(self):
        source = """
-- package.loaded and os.execute in a comment
local s = "package.loaded debug.traceback os.execute"
local x = obj.package
local y = logger:debug("ok")
local z = t.loadfile
"""
        self.assertEqual(self.check_source(source), [])

    def test_utf8_bom_is_rejected(self):
        problems = self.check_bytes(b"\xef\xbb\xbflocal x = 1\n")
        self.assertEqual(problems, ["file starts with a UTF-8 BOM; Lightroom requires none"])

    def test_utf16_is_rejected(self):
        problems = self.check_bytes("local x = 1\n".encode("utf-16"))
        self.assertEqual(problems, ["file is UTF-16; Lightroom requires UTF-8"])

    def test_invalid_utf8_is_rejected(self):
        problems = self.check_bytes(b"local x = '\xff'\n")
        self.assertEqual(len(problems), 1)
        self.assertTrue(problems[0].startswith("not valid UTF-8"))

    def test_plugin_sources_pass(self):
        plugin = pathlib.Path(check_lua_blocks.__file__).resolve().parent.parent / "PublishAll.lrplugin"
        sources = sorted(plugin.glob("*.lua"))
        self.assertTrue(sources)
        for path in sources:
            with self.subTest(file=path.name):
                self.assertEqual(check_lua_blocks.check(path), [])


if __name__ == "__main__":
    unittest.main()
