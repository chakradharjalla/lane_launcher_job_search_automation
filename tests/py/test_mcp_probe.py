"""The MCP probe helper (tests/py/mcp_probe.py) against real servers and deliberately broken ones. Run: python -I -m unittest discover -s tests/py"""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOLS = HERE.parents[1] / "engine" / "tools"
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(TOOLS))
import ledger_mcp  # noqa: E402
import mcp_probe  # noqa: E402


class ProbeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = self.tmp.name
        self.env = dict(os.environ, JOBPILOT_HOME=self.home)

    def script(self, name, body):
        p = Path(self.tmp.name) / name
        p.write_text(body, encoding="utf-8")
        return [sys.executable, "-I", str(p)]

    def run_probe(self, argv, timeout=10.0):
        return mcp_probe.probe(argv, self.tmp.name, self.env, timeout)

    def test_a_real_profile_server_advertises_its_four_read_only_tools(self):
        r = self.run_probe([sys.executable, "-I", str(TOOLS / "profile_mcp.py")])
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["tools"], ["get_answer", "get_preferences", "get_resume", "list_answer_keys"])

    def test_the_stand_in_servers_advertise_no_tools(self):
        for name in ("vault_mcp.py", "mailbox_mcp.py"):
            r = self.run_probe([sys.executable, "-I", str(TOOLS / name)])
            self.assertEqual((r["ok"], r["tools"]), (True, []), name)

    def test_ledger_with_a_lane_advertises_exactly_that_lane(self):
        r = self.run_probe([sys.executable, "-I", str(TOOLS / "ledger_mcp.py"), "--lane", "score"])
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["tools"], sorted(ledger_mcp.MATRIX["score"]))

    def test_ledger_without_a_lane_exits_3_and_is_reported_as_a_failure(self):
        r = self.run_probe([sys.executable, "-I", str(TOOLS / "ledger_mcp.py")])
        self.assertFalse(r["ok"])
        self.assertIn("exited", r["error"])
        self.assertIn("code 3", r["error"])

    def test_a_server_that_never_answers_times_out(self):
        r = self.run_probe(self.script("hang.py", "import time\ntime.sleep(60)\n"), timeout=1.0)
        self.assertFalse(r["ok"])
        self.assertIn("TimeoutError", r["error"])

    def test_a_server_that_prints_a_non_json_line_fails(self):
        r = self.run_probe(self.script("noise.py", "print('hello, not json', flush=True)\nimport time\ntime.sleep(60)\n"), timeout=5.0)
        self.assertFalse(r["ok"])
        self.assertIn("not JSON", r["error"])

    def test_a_command_that_does_not_exist_is_a_failure_not_a_crash(self):
        r = self.run_probe(["definitely-not-a-command-xyz"])
        self.assertFalse(r["ok"])
        self.assertIn("cannot start", r["error"])

    def test_a_notification_before_the_reply_is_skipped(self):
        body = ("import sys, json\n"
                "for line in sys.stdin:\n"
                "    m = json.loads(line)\n"
                "    if 'id' not in m: continue\n"
                "    print(json.dumps({'jsonrpc':'2.0','method':'notifications/message','params':{}}), flush=True)\n"
                "    res = {} if m['method'] == 'initialize' else {'tools': [{'name': 'x'}]}\n"
                "    print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':res}), flush=True)\n")
        r = self.run_probe(self.script("chatty.py", body))
        self.assertEqual((r["ok"], r["tools"]), (True, ["x"]))


class ConfigTests(unittest.TestCase):
    def write(self, obj):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        p = Path(d.name) / "c.json"
        p.write_text(json.dumps(obj), encoding="utf-8")
        return p

    def test_an_opencode_config_is_read_as_command_lists(self):
        p = self.write({"mcp": {"servers": {"ledger": {"type": "local", "command": ["python", "-I", "a.py", "--lane", "score"]}}}})
        self.assertEqual(mcp_probe.servers_from_config(p, "opencode"), [("ledger", ["python", "-I", "a.py", "--lane", "score"], {})])

    def test_a_claude_config_is_read_as_command_args_env(self):
        p = self.write({"mcpServers": {"profile": {"command": "python", "args": ["-I", "p.py"], "env": {"JOBPILOT_HOME": "h"}}}})
        self.assertEqual(mcp_probe.servers_from_config(p, "claude"), [("profile", ["python", "-I", "p.py"], {"JOBPILOT_HOME": "h"})])

    def test_an_empty_claude_config_has_no_servers(self):
        self.assertEqual(mcp_probe.servers_from_config(self.write({"mcpServers": {}}), "claude"), [])

    def test_expectations_come_from_the_servers_own_tables(self):
        self.assertEqual(mcp_probe.expected_tools("ledger", ["python", "-I", "x", "--lane", "tailor"]), sorted(ledger_mcp.MATRIX["tailor"]))
        self.assertIsNone(mcp_probe.expected_tools("ledger", ["python", "-I", "x"]))
        self.assertIsNone(mcp_probe.expected_tools("ledger", ["python", "-I", "x", "--lane", "banana"]))
        self.assertEqual(mcp_probe.expected_tools("vault", []), [])
        self.assertEqual(len(mcp_probe.expected_tools("profile", [])), 4)

    def test_main_skips_the_browser_and_reports_one_line_per_server(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        p = self.write({"mcpServers": {
            "browser": {"command": "npx", "args": ["@playwright/mcp@0.0.86"]},
            "vault": {"command": sys.executable, "args": ["-I", str(TOOLS / "vault_mcp.py")]}}})
        import contextlib
        import io
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = mcp_probe.main([str(p), "--kind", "claude", "--cwd", home.name, "--home", home.name])
        lines = [json.loads(x) for x in buf.getvalue().splitlines()]
        self.assertEqual(rc, 0)
        self.assertEqual([x["server"] for x in lines], ["browser", "vault"])
        self.assertIn("skipped", lines[0])
        self.assertTrue(lines[1]["match"], lines[1])

    def test_main_returns_2_for_an_unreadable_config(self):
        self.assertEqual(mcp_probe.main(["no-such-file.json", "--kind", "claude", "--cwd", ".", "--home", "."]), 2)


if __name__ == "__main__":
    unittest.main()
