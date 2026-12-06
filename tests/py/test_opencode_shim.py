"""The OpenCode shim: a loopback OpenAI-style endpoint whose answers come from free OpenCode models run in the terminal, rotated on failure.

No model is called here: a fake `run` stands in for `opencode run`, so this proves the rotation, the free-only guard, the prompt and reply
translation and the HTTP shape, not the quality of any model. Run:
  python -I -m unittest discover -s tests/py -p "test_opencode_shim.py"
"""
import contextlib
import io
import json
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "engine" / "aihawk_bridge"))
import opencode_shim as sh  # noqa: E402

TOOLS = [{"type": "function", "function": {"name": "browser_click", "description": "click", "parameters": {"type": "object", "properties": {"ref": {"type": "string"}}}}},
         {"type": "function", "function": {"name": "finish_form", "description": "done", "parameters": {"type": "object", "properties": {}}}}]
MESSAGES = [{"role": "system", "content": "You fill forms."}, {"role": "user", "content": "Fill it in."},
            {"role": "assistant", "content": None, "tool_calls": [{"id": "c1", "type": "function", "function": {"name": "browser_click", "arguments": "{\"ref\": \"e3\"}"}}]},
            {"role": "tool", "tool_call_id": "c1", "content": "clicked"},
            {"role": "user", "content": [{"type": "image_url", "image_url": {"url": "data:image/png;base64,AAAA"}}]}]


class Clock:
    def __init__(self):
        self.t = 1000.0

    def __call__(self):
        return self.t


class FakeRun:
    """Answers per model from a script: a string is a reply, a tuple (None, error type) is a failure."""
    def __init__(self, script):
        self.script, self.calls = script, []

    def __call__(self, model, prompt):
        self.calls.append(model)
        r = self.script[model].pop(0) if isinstance(self.script[model], list) else self.script[model]
        return r if isinstance(r, tuple) else (r, "")


class FreeOnlyTest(unittest.TestCase):
    def test_only_free_names_with_a_zero_price_are_kept(self):
        catalog = {"opencode": {"models": {"big-pickle": {"cost": {"input": 0, "output": 0}}, "x-free": {"cost": {"input": 0, "output": 0}}, "paid-free": {"cost": {"input": 1, "output": 2}}}}}
        ids = ["opencode/big-pickle", "opencode/x-free", "opencode/paid-free", "opencode/not-in-catalog-free", "opencode/claude-sonnet", "anthropic/x-free", "opencode-go/m-contributor", "opencode/big-pickle"]
        kept, rejected = sh.free_pool(ids, catalog)
        self.assertEqual(kept, ["opencode/big-pickle", "opencode/x-free", "opencode/not-in-catalog-free"])   # a free name the catalog does not know is the owner's word
        self.assertEqual({i for i, _ in rejected}, {"opencode/paid-free", "opencode/claude-sonnet", "anthropic/x-free", "opencode-go/m-contributor"})

    def test_an_unreadable_catalog_keeps_nothing(self):
        self.assertEqual(sh.free_pool(["opencode/big-pickle"], None)[0], [])


class KeepResultsTest(unittest.TestCase):
    """Issue #25: AIHawk resends its whole history each step (a dry run: 133 calls, 44 K to 347 K characters). keep_results is opt-in."""

    def history(self):
        msgs = [{"role": "user", "content": "Fill it in."}]
        for i in range(4):
            msgs += [{"role": "assistant", "content": None, "tool_calls": [{"id": f"c{i}", "type": "function", "function": {"name": "browser_snapshot", "arguments": "{}"}}]},
                     {"role": "tool", "tool_call_id": f"c{i}", "content": f"PAGE{i} " + "x" * 3000}]
        msgs += [{"role": "assistant", "content": None, "tool_calls": [{"id": "s", "type": "function", "function": {"name": "browser_click", "arguments": "{}"}}]},
                 {"role": "tool", "tool_call_id": "s", "content": "clicked #a"}]
        return msgs

    def test_off_by_default_nothing_changes(self):
        self.assertEqual(sh.render_prompt(self.history(), TOOLS, None), sh.render_prompt(self.history(), TOOLS, None, keep_results=0))
        for i in range(4):
            self.assertIn(f"PAGE{i} ", sh.render_prompt(self.history(), TOOLS, None))

    def test_only_the_last_long_results_stay_in_full_and_short_ones_always_do(self):
        text = sh.render_prompt(self.history(), TOOLS, None, keep_results=2)
        self.assertEqual([f"PAGE{i} " in text for i in range(4)], [False, False, True, True])
        self.assertIn("clicked #a", text)
        self.assertEqual(text.count("older reading of 3006 characters left out"), 2)
        self.assertLess(len(text), len(sh.render_prompt(self.history(), TOOLS, None)) - 5000)


class TranslateTest(unittest.TestCase):
    def test_the_prompt_carries_history_tools_and_no_picture_bytes(self):
        p = sh.render_prompt(MESSAGES, TOOLS, None)
        for want in ("You fill forms.", "Fill it in.", "browser_click", "finish_form", "clicked", '{"ref": "e3"}'):
            self.assertIn(want, p)
        self.assertNotIn("AAAA", p)
        self.assertIn("picture", p.lower())

    def test_a_json_tool_call_in_the_reply_becomes_a_tool_call(self):
        for reply in ('{"tool": "browser_click", "arguments": {"ref": "e9"}}', 'Sure.\n```json\n{"tool": "browser_click", "arguments": {"ref": "e9"}}\n```'):
            content, calls = sh.parse_reply(reply, TOOLS)
            self.assertEqual((content, [(c["function"]["name"], json.loads(c["function"]["arguments"])) for c in calls]), (None, [("browser_click", {"ref": "e9"})]), reply)
        self.assertTrue(calls[0]["id"].startswith("call_"))

    def test_text_and_unknown_tools_stay_text(self):
        for reply in ("I am done.", '{"tool": "rm_rf", "arguments": {}}', '{"tool": "browser_click", "arguments": "not an object"}', ""):
            content, calls = sh.parse_reply(reply, TOOLS)
            self.assertEqual((content, calls), (reply, []), reply)


class RotationTest(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()

    def rot(self, script, pool=("a", "b", "c")):
        run = FakeRun(script)
        return sh.Rotation(list(pool), run, now=self.clock), run

    def test_a_free_limit_moves_to_the_next_model_and_cools_the_first(self):
        rot, run = self.rot({"a": (None, "provider.free-limit"), "b": "ok", "c": "unused"})
        self.assertEqual(rot.answer("p"), ("ok", "b"))
        self.assertEqual(run.calls, ["a", "b"])
        run.calls.clear()
        self.assertEqual(rot.answer("p"), ("ok", "b"))   # stays on the model that works, and a is cooling
        self.assertEqual(run.calls, ["b"])

    def test_a_cooled_model_is_tried_again_after_its_cooldown(self):
        rot, run = self.rot({"a": [(None, "provider.free-limit"), "back"], "b": "ok"}, pool=("a", "b"))
        rot.answer("p")
        self.clock.t += sh.COOLDOWN["limit"] + 1
        self.assertEqual(rot.answer("p")[1], "b")   # sticky on b: a is only tried when b fails
        run.script["b"] = (None, "provider.free-limit")
        self.assertEqual(rot.answer("p"), ("back", "a"))

    def test_auth_and_unknown_model_cool_longer_than_a_limit(self):
        self.assertGreater(sh.COOLDOWN["auth"], sh.COOLDOWN["limit"])
        self.assertEqual(sh.cooldown_kind("ProviderAuthError"), "auth")
        self.assertEqual(sh.cooldown_kind("provider.free-limit"), "limit")
        self.assertEqual(sh.cooldown_kind("timeout"), "other")

    def test_an_empty_reply_counts_as_a_failure(self):
        rot, run = self.rot({"a": "   ", "b": "ok"}, pool=("a", "b"))
        self.assertEqual(rot.answer("p"), ("ok", "b"))

    def test_every_model_failing_raises_with_each_reason(self):
        rot, run = self.rot({"a": (None, "provider.free-limit"), "b": (None, "timeout")}, pool=("a", "b"))
        with self.assertRaises(sh.NoModel) as cm:
            rot.answer("p")
        self.assertIn("a: provider.free-limit", str(cm.exception))
        self.assertIn("b: timeout", str(cm.exception))
        with self.assertRaises(sh.NoModel):   # all are cooling now: nothing is called
            rot.answer("p")
        self.assertEqual(run.calls, ["a", "b"])


class CallTimeoutTest(unittest.TestCase):
    def run_main(self, *extra):
        seen, made = [], []
        with tempfile.TemporaryDirectory() as d:
            pool, catalog = Path(d, "pool.txt"), Path(d, "models.json")
            pool.write_text("opencode/x-free\n", encoding="utf-8")
            catalog.write_text(json.dumps({"opencode": {"models": {"x-free": {"cost": {"input": 0, "output": 0}}}}}), encoding="utf-8")
            fake = lambda model, prompt, timeout=300: seen.append(timeout) or ("ok", "")
            quiet = contextlib.redirect_stdout(io.StringIO())   # main prints its banner; argparse errors go to stderr
            with mock.patch.object(sh, "opencode_run", fake), mock.patch.object(sh, "make_server", lambda rot, port, keep=0: made.append(rot) or mock.MagicMock()), quiet, contextlib.redirect_stderr(io.StringIO()):
                code = sh.main(["--pool-file", str(pool), "--catalog", str(catalog), *extra])
        made[0].run("opencode/x-free", "p") if made else None
        return code, seen

    def test_the_call_timeout_defaults_to_300_and_reaches_the_runner(self):
        self.assertEqual(self.run_main(), (0, [300]))
        self.assertEqual(self.run_main("--call-timeout", "90"), (0, [90]))

    def test_a_timeout_under_ten_seconds_is_refused(self):
        with self.assertRaises(SystemExit):
            self.run_main("--call-timeout", "5")


@unittest.skipUnless(sys.platform == "win32", "the hang this guards against is Windows-only (a launcher's node child holds the pipe)")
class RunnerTest(unittest.TestCase):
    """opencode_run captures `opencode` through files, not pipes, and a timed-out run is ended with its children: a pipe held by
    a grandchild is why one whole dry run opened the browser and never typed again (2026-12-05)."""

    def fake_opencode(self, d, body):
        path = Path(d) / "opencode.cmd"
        path.write_text("@echo off\r\n" + body + "\r\n", encoding="utf-8")
        return str(path)

    def test_output_is_read_from_a_redirected_file(self):
        with tempfile.TemporaryDirectory() as d:
            exe = self.fake_opencode(d, 'echo {"type":"text","part":{"text":"hello"}}')
            with mock.patch.object(sh.shutil, "which", lambda name: exe):
                self.assertEqual(sh.opencode_run("opencode/x-free", "p", timeout=30), ("hello", ""))

    def test_a_temp_folder_cleanup_that_fails_does_not_lose_the_reply(self):
        # 2026-12-05: a killed child still held a file in the temp folder, the cleanup raised, and the whole HTTP request died
        # after the model had answered. Cleanup is best-effort now; the reply comes back either way.
        with tempfile.TemporaryDirectory() as d:
            exe = self.fake_opencode(d, 'echo {"type":"text","part":{"text":"kept"}}')
            calls = []
            real = sh.shutil.rmtree
            with mock.patch.object(sh.shutil, "which", lambda name: exe), \
                 mock.patch.object(sh.shutil, "rmtree", lambda p, **kw: calls.append(kw) or real(p, ignore_errors=True)):
                self.assertEqual(sh.opencode_run("opencode/x-free", "p", timeout=30), ("kept", ""))
            self.assertEqual(calls and calls[0].get("ignore_errors"), True, "cleanup must never be allowed to fail the call")

    def test_a_timing_out_run_returns_promptly_and_leaves_no_child(self):
        with tempfile.TemporaryDirectory() as d:
            exe = self.fake_opencode(d, "ping -n 30 127.0.0.1 >nul")
            began = time.monotonic()
            with mock.patch.object(sh.shutil, "which", lambda name: exe):
                self.assertEqual(sh.opencode_run("opencode/x-free", "p", timeout=0.5), (None, "timeout"))
            self.assertLess(time.monotonic() - began, 15, "a killed launcher's child must not hold the shim open")


@unittest.skipUnless(sys.platform == "win32", "the fake `claude` is a .cmd file")
class ClaudeRunnerTest(unittest.TestCase):
    """claude_run is the paid-plan route: one locked-down `claude -p` call per request, prompt on stdin, reply as text (issue #22,
    2026-12-06: the free OpenCode allowance said retry in 3.7 h, and a Claude call answers in 5 s where a free model took 100 s)."""

    def fake_claude(self, d, body):
        path = Path(d) / "claude.cmd"
        path.write_text("@echo off\r\n" + body + "\r\n", encoding="utf-8")
        return str(path)

    def test_the_reply_is_read_and_every_tool_setting_and_hook_is_switched_off(self):
        with tempfile.TemporaryDirectory() as d:
            exe = self.fake_claude(d, 'echo %* > "%~dp0argv.txt"\r\nmore\r\necho reply text')
            with mock.patch.object(sh.shutil, "which", lambda name: exe):
                text, err = sh.claude_run("claude-haiku-5-5", "the prompt", timeout=30)
            argv = Path(d, "argv.txt").read_text(encoding="utf-8")
        self.assertEqual((text.split(), err), (["the", "prompt", "reply", "text"], ""))   # the fake echoes its stdin first: the prompt arrived on stdin
        for flag in ("-p", "--model claude-haiku-5-5", "--tools", "--strict-mcp-config", "--setting-sources", "--disable-slash-commands", "--no-session-persistence"):
            self.assertIn(flag, argv)

    def test_a_failed_call_names_a_limit_or_a_login_and_ignores_the_sign_in_warning(self):
        with tempfile.TemporaryDirectory() as d:
            for body, want in (("echo Usage limit reached 1>&2\r\nexit /b 1", "claude-limit"), ("echo please run claude auth login 1>&2\r\nexit /b 1", "claude-auth"),
                               ("echo boom 1>&2\r\nexit /b 1", "exit-1"), ("echo Warning: this sign-in can end at any time 1>&2\r\necho fine", "")):
                exe = self.fake_claude(d, body)
                with mock.patch.object(sh.shutil, "which", lambda name: exe):
                    self.assertEqual(sh.claude_run("claude-haiku-5-5", "p", timeout=30)[1], want)

    def test_only_claude_family_ids_are_kept_and_the_cooldown_kinds_hold(self):
        self.assertEqual(sh.claude_pool(["claude-haiku-5-5", "gpt-5", "opencode/x-free", "claude-sonnet-5-5", "claude-haiku-5-5"]), ["claude-haiku-5-5", "claude-sonnet-5-5"])
        self.assertEqual((sh.cooldown_kind("claude-limit"), sh.cooldown_kind("claude-auth"), sh.cooldown_kind("exit-1")), ("limit", "auth", "other"))


class BrowserGuardTest(unittest.TestCase):
    """The shim spends the owner's model allowance, so a web page must not be able to drive it: a browser always sends Origin on a
    cross-site POST (a text/plain one needs no preflight), and DNS rebinding arrives with a foreign Host (security review, 2026-12-06)."""

    def call(self, headers):
        server = sh.make_server(sh.Rotation(["a"], FakeRun({"a": "ok"})), port=0)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            req = urllib.request.Request(f"http://127.0.0.1:{server.server_address[1]}/v1/chat/completions", data=json.dumps({"messages": MESSAGES}).encode(), headers=headers)
            try:
                return urllib.request.urlopen(req, timeout=10).status
            except urllib.error.HTTPError as e:
                return e.code
        finally:
            server.shutdown()
            server.server_close()

    def test_a_cross_site_post_and_a_foreign_host_are_refused_and_a_plain_client_is_served(self):
        self.assertEqual(self.call({"Content-Type": "text/plain", "Origin": "https://evil.example"}), 403)
        self.assertEqual(self.call({"Content-Type": "application/json", "Host": "evil.example"}), 403)
        self.assertEqual(self.call({"Content-Type": "application/json"}), 200)


class HttpTest(unittest.TestCase):
    def test_a_chat_completion_comes_back_in_the_openai_shape(self):
        run = FakeRun({"a": '{"tool": "finish_form", "arguments": {}}'})
        server = sh.make_server(sh.Rotation(["a"], run), port=0)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{server.server_address[1]}/v1"
        try:
            req = urllib.request.Request(base + "/chat/completions", data=json.dumps({"model": "ignored", "messages": MESSAGES, "tools": TOOLS}).encode(), headers={"Content-Type": "application/json"})
            got = json.load(urllib.request.urlopen(req, timeout=10))
            msg = got["choices"][0]["message"]
            self.assertEqual((got["object"], got["choices"][0]["finish_reason"], msg["role"], msg["content"], msg["tool_calls"][0]["function"]["name"]), ("chat.completion", "tool_calls", "assistant", None, "finish_form"))
            self.assertEqual(json.load(urllib.request.urlopen(base + "/models", timeout=10)), {"object": "list", "data": []})
            run.script["a"] = (None, "timeout")
            with self.assertRaises(urllib.error.HTTPError) as cm:
                urllib.request.urlopen(req, timeout=10)
            self.assertEqual(cm.exception.code, 503)
            cm.exception.close()
        finally:
            server.shutdown()
            server.server_close()

    def test_it_binds_to_loopback_only(self):
        server = sh.make_server(sh.Rotation(["a"], FakeRun({"a": "x"})), port=0)
        try:
            self.assertEqual(server.server_address[0], "127.0.0.1")
        finally:
            server.server_close()

    def _ask(self, server, tools=TOOLS):
        base = f"http://127.0.0.1:{server.server_address[1]}/v1"
        req = urllib.request.Request(base + "/chat/completions", data=json.dumps({"model": "ignored", "messages": MESSAGES, "tools": tools}).encode(), headers={"Content-Type": "application/json"})
        return json.load(urllib.request.urlopen(req, timeout=30))

    def test_a_prose_reply_is_handed_to_another_model_that_calls_a_tool(self):
        # 2026-12-05: nemotron wrote a form summary instead of calling a tool, three times, and the dry run stopped as stuck.
        poetry = "Here is a summary of the fields I would fill. The submit control is button[type='submit']."
        run = FakeRun({"a": poetry, "b": '{"tool": "browser_click", "arguments": {"ref": "e9"}}'})
        server = sh.make_server(sh.Rotation(["a", "b"], run), port=0)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            msg = self._ask(server)["choices"][0]["message"]
            self.assertEqual((msg["content"], msg["tool_calls"][0]["function"]["name"]), (None, "browser_click"))
            self.assertEqual(run.calls, ["a", "b"])
        finally:
            server.shutdown()
            server.server_close()

    def test_every_model_writing_prose_still_answers_with_prose_not_an_error(self):
        poetry = "I would fill first name, last name and email."
        run = FakeRun({"a": poetry, "b": poetry})
        server = sh.make_server(sh.Rotation(["a", "b"], run), port=0)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            got = self._ask(server)["choices"][0]
            self.assertEqual((got["finish_reason"], got["message"]["content"]), ("stop", poetry))   # the run's idle counter reports it
            self.assertEqual(set(run.calls), {"a", "b"})                                            # each asked once, not a model twice in a row
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
