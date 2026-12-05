"""The honest 'not configured' face of vault_mcp and mailbox_mcp.
Run: python -I -m unittest discover -s tests/py -p "test_unconfigured_servers.py"

vault_mcp is always an empty stand-in. mailbox_mcp is an empty stand-in only while
<home>/state/mailbox.json is absent; the configured face is covered by test_mailbox_reader.py.
"""
import ast
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parents[2] / "engine" / "tools"
sys.path.insert(0, str(TOOLS_DIR))
import mailbox_mcp  # noqa: E402
import mcp_stdio  # noqa: E402
import vault_mcp  # noqa: E402


def talk(mod, *requests, home=None):
    lines = "".join(json.dumps(r) + "\n" for r in requests)
    out = io.StringIO()
    if home is None:
        mod.main(io.StringIO(lines), out)
    else:
        mod.main(io.StringIO(lines), out, home=home)
    return [json.loads(x) for x in out.getvalue().splitlines()]


class VaultUnconfiguredTests(unittest.TestCase):
    def test_initialize_returns_server_info_and_instructions(self):
        r = talk(vault_mcp, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}})[0]["result"]
        self.assertEqual(r["protocolVersion"], "2025-11-25")
        self.assertTrue(r["serverInfo"]["name"] and r["serverInfo"]["version"])
        text = r["instructions"]
        for word in ("not configured", "vault", "needs-human", "login-required", "docs/TOOLS.md"):
            self.assertIn(word, text)

    def test_tools_list_is_empty_and_any_call_is_an_error(self):
        got = talk(vault_mcp, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
                   *({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": n, "arguments": {}}}
                     for n in ("get_password", "read_code", "", "anything")))
        self.assertEqual(got[0]["result"]["tools"], [])
        for reply in got[1:]:
            self.assertTrue(reply["result"]["isError"])

    def test_ping_and_unknown_method_behave(self):
        r = talk(vault_mcp, {"jsonrpc": "2.0", "id": 4, "method": "ping"},
                 {"jsonrpc": "2.0", "id": 5, "method": "resources/list"})
        self.assertEqual(r[0]["result"], {})
        self.assertEqual(r[1]["error"]["code"], -32601)


class MailboxUnconfiguredTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def test_initialize_says_it_is_not_configured_and_names_the_reason(self):
        r = talk(mailbox_mcp, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}},
                 home=self.home)[0]["result"]
        self.assertEqual(r["protocolVersion"], "2025-11-25")
        self.assertIn("-unconfigured", r["serverInfo"]["name"])
        text = r["instructions"]
        for word in ("not configured", "mailbox", "needs-human", "email-verification-required", "docs/TOOLS.md"):
            self.assertIn(word, text)
        self.assertNotIn("login-required", text)

    def test_tools_list_is_empty_and_any_call_is_an_error(self):
        got = talk(mailbox_mcp, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
                   *({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": n, "arguments": {}}}
                     for n in ("mailbox_read", "", "anything")), home=self.home)
        self.assertEqual(got[0]["result"]["tools"], [])
        for reply in got[1:]:
            self.assertTrue(reply["result"]["isError"])

    def test_ping_and_unknown_method_behave(self):
        r = talk(mailbox_mcp, {"jsonrpc": "2.0", "id": 4, "method": "ping"},
                 {"jsonrpc": "2.0", "id": 5, "method": "resources/list"}, home=self.home)
        self.assertEqual(r[0]["result"], {})
        self.assertEqual(r[1]["error"]["code"], -32601)


class SharedRulesTests(unittest.TestCase):
    def test_the_two_servers_name_different_reasons(self):
        self.assertNotIn("email-verification-required", vault_mcp.INSTRUCTIONS)
        self.assertNotIn("login-required", mailbox_mcp.UNCONFIGURED)

    def test_imports_stay_within_the_contract(self):
        allowed = {vault_mcp: {"json", "sys", "pathlib", "mcp_stdio"},
                   mailbox_mcp: {"json", "sys", "pathlib", "mailbox_reader", "mcp_stdio"}}
        for mod, names_allowed in allowed.items():
            tree = ast.parse(Path(mod.__file__).read_text(encoding="utf-8"))
            names = set()
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    names.update(a.name.split(".")[0] for a in node.names)
                elif isinstance(node, ast.ImportFrom):
                    names.add((node.module or "").split(".")[0])
            self.assertLessEqual(names, names_allowed, f"{mod.__name__}: {names - names_allowed}")

    def test_no_network_or_subprocess_in_either_source(self):
        for mod in (vault_mcp, mailbox_mcp):
            src = Path(mod.__file__).read_text(encoding="utf-8")
            for bad in ("socket", "urllib", "subprocess", "os.environ", "getenv"):
                self.assertNotIn(bad, src, f"{mod.__name__} mentions {bad}")

    def test_serve_is_the_shared_helper(self):
        self.assertIs(vault_mcp.mcp_stdio, mcp_stdio)
        self.assertIs(mailbox_mcp.mcp_stdio, mcp_stdio)


if __name__ == "__main__":
    unittest.main()
