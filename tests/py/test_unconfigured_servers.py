"""vault_mcp and mailbox_mcp: honest 'not configured' servers. Run: python -I -m unittest discover -s tests/py -p "test_unconfigured_servers.py" """
import ast
import io
import json
import os
import sys
import unittest
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parents[2] / "engine" / "tools"
sys.path.insert(0, str(TOOLS_DIR))
import mailbox_mcp  # noqa: E402
import mcp_stdio  # noqa: E402
import vault_mcp  # noqa: E402

CASES = ((vault_mcp, "vault", "login-required"), (mailbox_mcp, "mailbox", "email-verification-required"))


def talk(mod, *requests):
    lines = "".join(json.dumps(r) + "\n" for r in requests)
    out = io.StringIO()
    mod.main(io.StringIO(lines), out)
    return [json.loads(x) for x in out.getvalue().splitlines()]


class UnconfiguredServerTests(unittest.TestCase):
    def test_initialize_returns_server_info_and_instructions(self):
        for mod, word, reason in CASES:
            r = talk(mod, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}})[0]["result"]
            self.assertEqual(r["protocolVersion"], "2025-11-25")
            self.assertTrue(r["serverInfo"]["name"] and r["serverInfo"]["version"])
            text = r["instructions"]
            self.assertIn("not configured", text)
            self.assertIn(word, text)
            self.assertIn("needs-human", text)
            self.assertIn(reason, text)
            self.assertIn("docs/TOOLS.md", text)

    def test_the_two_servers_name_different_reasons(self):
        self.assertNotIn("email-verification-required", vault_mcp.INSTRUCTIONS)
        self.assertNotIn("login-required", mailbox_mcp.INSTRUCTIONS)

    def test_tools_list_is_empty(self):
        for mod, _w, _r in CASES:
            r = talk(mod, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})[0]["result"]
            self.assertEqual(r["tools"], [])

    def test_any_tool_call_is_an_error_result(self):
        for mod, _w, _r in CASES:
            for name in ("get_password", "read_code", "", "anything"):
                r = talk(mod, {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": name, "arguments": {}}})[0]["result"]
                self.assertTrue(r["isError"], name)

    def test_ping_and_unknown_method_behave(self):
        for mod, _w, _r in CASES:
            r = talk(mod, {"jsonrpc": "2.0", "id": 4, "method": "ping"}, {"jsonrpc": "2.0", "id": 5, "method": "resources/list"})
            self.assertEqual(r[0]["result"], {})
            self.assertEqual(r[1]["error"]["code"], -32601)

    def test_modules_import_only_json_sys_pathlib_mcp_stdio(self):
        allowed = {"json", "sys", "pathlib", "mcp_stdio"}
        for mod, _w, _r in CASES:
            tree = ast.parse(Path(mod.__file__).read_text(encoding="utf-8"))
            names = set()
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    names.update(a.name.split(".")[0] for a in node.names)
                elif isinstance(node, ast.ImportFrom):
                    names.add((node.module or "").split(".")[0])
            self.assertLessEqual(names, allowed, f"{mod.__name__}: {names - allowed}")

    def test_no_file_open_or_network_calls_in_the_source(self):
        for mod, _w, _r in CASES:
            src = Path(mod.__file__).read_text(encoding="utf-8")
            for bad in ("open(", "read_text", "read_bytes", "socket", "urllib", "subprocess", "os.environ", "getenv"):
                self.assertNotIn(bad, src, f"{mod.__name__} mentions {bad}")

    def test_serve_is_the_shared_helper(self):
        self.assertIs(vault_mcp.mcp_stdio, mcp_stdio)
        self.assertIs(mailbox_mcp.mcp_stdio, mcp_stdio)


if __name__ == "__main__":
    unittest.main()
