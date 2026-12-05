"""mcp_stdio framing and the read-only profile server. Run: python -I -m unittest discover -s tests/py"""
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parents[2] / "engine" / "tools"
sys.path.insert(0, str(TOOLS_DIR))
import mcp_stdio  # noqa: E402
import profile_mcp  # noqa: E402


def talk(tools, *requests):
    """Send requests (dicts or raw strings) through serve(); return the parsed reply lines."""
    lines = "".join((r if isinstance(r, str) else json.dumps(r)) + "\n" for r in requests)
    out = io.StringIO()
    mcp_stdio.serve("t", "0", tools, "hint", io.StringIO(lines), out)
    return [json.loads(x) for x in out.getvalue().splitlines()]


ECHO = {"echo": ("echo", {"type": "object"}, lambda a: a.get("x", "")),
        "boom": ("raises", {"type": "object"}, lambda a: 1 / 0)}


class FramingTests(unittest.TestCase):
    def test_initialize_echoes_client_version_and_lists_tools_capability(self):
        r = talk(ECHO, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}})[0]
        self.assertEqual(r["id"], 1)
        self.assertEqual(r["result"]["protocolVersion"], "2025-11-25")
        self.assertIn("tools", r["result"]["capabilities"])
        self.assertEqual(r["result"]["instructions"], "hint")

    def test_notification_gets_no_reply(self):
        self.assertEqual(talk(ECHO, {"jsonrpc": "2.0", "method": "notifications/initialized"}), [])

    def test_tools_list_and_call(self):
        r = talk(ECHO, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
                 {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "echo", "arguments": {"x": "hi"}}})
        self.assertEqual([t["name"] for t in r[0]["result"]["tools"]], ["echo", "boom"])
        self.assertEqual(r[1]["result"], {"content": [{"type": "text", "text": "hi"}], "isError": False})

    def test_a_raising_tool_is_a_tool_error_without_a_traceback(self):
        r = talk(ECHO, {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "boom"}})[0]["result"]
        self.assertTrue(r["isError"])
        self.assertNotIn("Traceback", r["content"][0]["text"])

    def test_unknown_tool_and_unknown_method_and_garbage(self):
        r = talk(ECHO, {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "nope"}},
                 {"jsonrpc": "2.0", "id": 6, "method": "frobnicate"}, "not json", "[1,2]")
        self.assertTrue(r[0]["result"]["isError"])
        self.assertEqual(r[1]["error"]["code"], -32601)
        self.assertEqual(r[2]["error"]["code"], -32700)
        self.assertEqual(r[3]["error"]["code"], -32600)

    def test_a_reply_is_exactly_one_line(self):
        out = io.StringIO()
        mcp_stdio.serve("t", "0", ECHO, "", io.StringIO(json.dumps({"jsonrpc": "2.0", "id": 7, "method": "tools/call",
                        "params": {"name": "echo", "arguments": {"x": "a\nb"}}}) + "\n"), out)
        self.assertEqual(len(out.getvalue().splitlines()), 1)


class ProfileTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.old = os.environ.get("JOBPILOT_HOME")
        os.environ["JOBPILOT_HOME"] = self.tmp.name
        (Path(self.tmp.name) / "profile").mkdir()

    def tearDown(self):
        if self.old is None:
            os.environ.pop("JOBPILOT_HOME", None)
        else:
            os.environ["JOBPILOT_HOME"] = self.old

    def put(self, name, text):
        (Path(self.tmp.name) / "profile" / name).write_text(text, encoding="utf-8")

    def call(self, tool, **args):
        r = talk(profile_mcp.TOOLS, {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool, "arguments": args}})[0]["result"]
        return r["isError"], r["content"][0]["text"]

    def test_no_write_tool_and_no_path_argument(self):
        self.assertEqual(sorted(profile_mcp.TOOLS), ["get_answer", "get_preferences", "get_resume", "list_answer_keys"])
        for _d, schema, _h in profile_mcp.TOOLS.values():
            self.assertNotIn("path", schema.get("properties", {}))

    def test_resume_and_preferences_are_read_and_missing_is_reported(self):
        self.put("resume.md", "# Ann Example")
        self.assertEqual(self.call("get_resume"), (False, "# Ann Example"))
        self.assertIn("NOT FOUND", self.call("get_preferences")[1])

    def test_answers_by_dotted_key_and_list_shows_keys_only(self):
        self.put("answers.yaml", "contact:\n  first: Ann\nwork_authorization:\n  us: true\nsalary: null\n")
        self.assertEqual(self.call("get_answer", key="contact.first"), (False, "Ann"))
        self.assertEqual(self.call("get_answer", key="work_authorization.us"), (False, "True"))
        keys = self.call("list_answer_keys")[1]
        self.assertIn("contact.first", keys)
        self.assertNotIn("Ann", keys)
        self.assertNotIn("salary", keys)

    def test_a_missing_null_or_branch_answer_is_not_set_never_guessed(self):
        self.put("answers.yaml", "contact:\n  first: Ann\nsalary: null\n")
        for key in ("salary", "sponsorship.needed", "contact"):
            self.assertTrue(self.call("get_answer", key=key)[1].startswith("NOT SET"), key)

    def test_a_bad_key_is_a_tool_error(self):
        self.assertTrue(self.call("get_answer", key="")[0])
        self.assertTrue(self.call("get_answer", key="x" * 300)[0])


if __name__ == "__main__":
    unittest.main()
