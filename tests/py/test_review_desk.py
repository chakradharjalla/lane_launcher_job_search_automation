import ast
import contextlib
import http.client
import io
import json
import os
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock
from urllib.parse import urlencode

TOOLS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools")
sys.path.insert(0, TOOLS)
import answer_cache  # noqa: E402
import ledger  # noqa: E402
import review_desk as rd  # noqa: E402

CSP = "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'"
XSS = "<script>alert(1)</script>"


def cli(*argv):
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
        code = rd.main(list(argv))
    text = out.getvalue()
    try:
        return code, json.loads(text)
    except ValueError:
        return code, text


class DeskBase(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = self._t.name
        self.addCleanup(self._t.cleanup)
        self.conn = ledger.connect(self.home)
        self.addCleanup(self.conn.close)

    def parked(self, jid="j1", company="ExampleCo", reason="needs-answer: Why do you want to work here?", url=None, shot=None, title=None):
        ledger.add_job(self.conn, {"id": jid, "company": company, "title": title or f"Engineer {jid}", "site": "greenhouse",
                                   "url": "https://example.com/jobs/" + jid if url is None else url, "status": "queued"}, internal=True)
        app = ledger.add_application(self.conn, jid)["application_id"]
        cols = {"needs_human_reason": reason}
        if shot:
            cols["screenshot_path"] = shot
        ledger.set_app_status(self.conn, app, "needs-human", **cols)
        ledger.set_status(self.conn, jid, "needs-human", reason)
        return jid

    def draft(self, jid="j1", kind="reply", body="Thank you, Tuesday works for me."):
        import followup_state
        return followup_state.draft_reply(self.conn, self.home, jid, kind, body)

    def status(self, jid="j1"):
        return ledger._job(self.conn, jid)["status"]

    def pending_text(self):
        p = Path(self.home) / "profile" / "answers.pending.yaml"
        return p.read_text(encoding="utf-8") if p.exists() else None


class ListTest(DeskBase):
    def test_lists_parked_jobs_with_reason_link_screenshot_and_question(self):
        self.parked("j1", shot="screens/j1.png")
        self.parked("j2", reason="login-required")
        ledger.add_job(self.conn, {"id": "j3", "company": "C", "title": "T3", "url": "https://example.com/3"})  # discovered: not parked
        items = rd.parked_items(self.conn, self.home)
        by_id = {i["id"]: i for i in items["jobs"]}
        self.assertEqual(set(by_id), {"j1", "j2"})
        j1 = by_id["j1"]
        self.assertEqual(j1["question"], "Why do you want to work here?")
        self.assertEqual((j1["url"], j1["screenshot"], j1["company"]), ("https://example.com/jobs/j1", "screens/j1.png", "ExampleCo"))
        self.assertEqual(j1["reason"], "needs-answer: Why do you want to work here?")
        self.assertIsNone(by_id["j2"]["question"])
        self.assertEqual(by_id["j2"]["reason"], "login-required")

    def test_a_category_is_not_shown_as_a_question(self):
        self.parked("j1", reason="needs-answer:salary")
        self.assertIsNone(rd.parked_items(self.conn, self.home)["jobs"][0]["question"])

    def test_a_reason_that_only_the_event_log_carries(self):
        ledger.add_job(self.conn, {"id": "e1", "company": "C", "title": "T", "url": "https://example.com/e1"})
        ledger.set_status(self.conn, "e1", "needs-human", "evaluation: suspicious legitimacy: asks for a fee")
        self.assertIn("suspicious", rd.parked_items(self.conn, self.home)["jobs"][0]["reason"])

    def test_only_drafts_with_status_draft_are_listed(self):
        self.parked("j1")
        a, b = self.draft(), self.draft()
        ledger.set_draft_status(self.conn, b["id"], "approved")
        items = rd.parked_items(self.conn, self.home)
        self.assertEqual([d["id"] for d in items["drafts"]], [a["id"]])
        self.assertEqual(items["drafts"][0]["company"], "ExampleCo")

    def test_a_draft_row_pointing_outside_drafts_is_not_listed(self):
        self.parked("j1")
        self.conn.execute("INSERT INTO drafts (job_id,kind,path,created,status) VALUES ('j1','reply','../../outside.md','2026-01-01T00:00:00Z','draft')")
        self.conn.commit()
        self.assertEqual(rd.parked_items(self.conn, self.home)["drafts"], [])

    def test_empty_desk(self):
        self.assertEqual(rd.parked_items(self.conn, self.home), {"jobs": [], "drafts": [], "snoozed": 0})


class SkipSnoozeTest(DeskBase):
    def test_skip(self):
        self.parked()
        rd.act_skip(self.conn, "j1")
        self.assertEqual(self.status(), "skipped")
        self.assertEqual(rd.parked_items(self.conn, self.home)["jobs"], [])

    def test_skip_only_acts_on_parked_jobs(self):
        ledger.add_job(self.conn, {"id": "d1", "company": "C", "title": "T", "url": "https://example.com/d1"})
        with self.assertRaises(ledger.Refused):
            rd.act_skip(self.conn, "d1")
        with self.assertRaises(ledger.Refused):
            rd.act_skip(self.conn, "nope")
        self.assertEqual(self.status("d1"), "discovered")

    def test_snooze_hides_the_item_without_changing_its_status(self):
        self.parked()
        out = rd.act_snooze(self.conn, "j1", 7)
        self.assertEqual(self.status(), "needs-human")
        self.assertEqual(rd.parked_items(self.conn, self.home)["jobs"], [])
        self.assertEqual(rd.parked_items(self.conn, self.home)["snoozed"], 1)
        self.assertTrue(out["until"].endswith("Z"))
        later = datetime.now(timezone.utc) + timedelta(days=8)
        self.assertEqual([j["id"] for j in rd.parked_items(self.conn, self.home, now=later)["jobs"]], ["j1"])

    def test_snooze_days_are_one_to_ninety(self):
        self.parked()
        for ok in (1, 90, "30"):
            rd.act_snooze(self.conn, "j1", ok)
        for bad in (0, 91, -1, 1.5, True, "x", "", None, "1e1", "9" * 30):
            with self.assertRaises(ValueError, msg=repr(bad)):
                rd.act_snooze(self.conn, "j1", bad)

    def test_snooze_refuses_unparked_and_unknown_jobs(self):
        with self.assertRaises(ledger.Refused):
            rd.act_snooze(self.conn, "nope", 3)


class AnswerTest(DeskBase):
    def test_the_answer_goes_to_the_cache_and_the_pending_file_never_answers_yaml(self):
        self.parked()
        profile = Path(self.home) / "profile"
        profile.mkdir()
        (profile / "answers.yaml").write_bytes(b"custom: {}\n")
        out = rd.act_answer(self.conn, self.home, "j1", "why_us", "I like the mission.")
        self.assertEqual((profile / "answers.yaml").read_bytes(), b"custom: {}\n")
        self.assertEqual(sorted(p.name for p in profile.iterdir()), ["answers.pending.yaml", "answers.yaml"])
        text = self.pending_text()
        self.assertIn("custom:", text)
        self.assertIn('"why_us": "I like the mission."', text)
        hit = answer_cache.get(self.home, "Why do you want to work here?")
        self.assertEqual((hit["hit"], hit["answer"], hit["source"]), (True, "I like the mission.", "custom"))
        self.assertIn("answers.pending.yaml", out["message"])
        self.assertEqual(self.status(), "needs-human")  # the owner merges first, then re-queues

    def test_without_a_known_question_the_key_is_the_cache_question(self):
        self.parked(reason="login-required")
        rd.act_answer(self.conn, self.home, "j1", "notice_period", "Two weeks")
        self.assertTrue(answer_cache.get(self.home, "notice_period")["hit"])

    def test_a_second_answer_for_the_same_key_replaces_the_first_and_others_stay(self):
        self.parked()
        rd.act_answer(self.conn, self.home, "j1", "why_us", "first")
        rd.act_answer(self.conn, self.home, "j1", "notice.period", "two weeks")
        rd.act_answer(self.conn, self.home, "j1", "why_us", "second")
        text = self.pending_text()
        self.assertNotIn("first", text)
        self.assertEqual(text.count('"why_us"'), 1)
        self.assertIn('"why_us": "second"', text)
        self.assertIn('"notice.period": "two weeks"', text)
        self.assertEqual(text.splitlines().count("custom:"), 1)

    def test_the_pending_file_is_valid_yaml_with_awkward_values(self):
        try:
            import yaml
        except ImportError:
            self.skipTest("PyYAML is not installed")
        self.parked()
        values = {"a": 'He said "hi"\nand left: # not a comment', "no": "yes", "null": "~", "uni": "café – \U0001F600", "colon": "k: v", "tail": "x\\"}
        for k, v in values.items():
            rd.act_answer(self.conn, self.home, "j1", k, v)
        data = yaml.safe_load(self.pending_text())
        self.assertEqual(data, {"custom": values})

    def test_keys_must_be_simple_dotted_names(self):
        self.parked()
        for bad in ("", " ", "a b", "../x", "a..b", ".a", "a.", "1abc", "a/b", "a\\b", "a;b", "a:b", "a\nb", "a" * 60, "a.b.c.d.e.f.g", None, 5,
                    "custom: {x: 1}", "a#b", "a'b", 'a"b', "éa"):
            with self.assertRaises(ValueError, msg=repr(bad)):
                rd.act_answer(self.conn, self.home, "j1", bad, "v")
        for good in ("why_us", "custom.why_us", "salary.expectation", "A1.b2"):
            rd.act_answer(self.conn, self.home, "j1", good, "v")

    def test_values_are_checked(self):
        self.parked()
        for bad in ("", "   ", None, 5, "x" * 2001, "a\x00b", "a\x1bb", ["a"]):
            with self.assertRaises(ValueError, msg=repr(bad)[:20]):
                rd.act_answer(self.conn, self.home, "j1", "k", bad)
        self.assertIsNone(self.pending_text())
        rd.act_answer(self.conn, self.home, "j1", "k", "line one\r\nline two\tend")
        self.assertIn("line one\\nline two\\tend", self.pending_text())

    def test_only_parked_jobs_take_answers_and_nothing_is_written_otherwise(self):
        ledger.add_job(self.conn, {"id": "d1", "company": "C", "title": "T", "url": "https://example.com/d1"})
        for jid in ("d1", "nope"):
            with self.assertRaises(ledger.Refused):
                rd.act_answer(self.conn, self.home, jid, "k", "v")
        self.assertIsNone(self.pending_text())
        self.assertFalse(answer_cache.get(self.home, "k")["hit"])

    def test_the_answer_text_is_not_copied_into_the_event_log(self):
        self.parked()
        rd.act_answer(self.conn, self.home, "j1", "k", "PRIVATE-ANSWER-4711")
        self.assertNotIn("PRIVATE-ANSWER", json.dumps(ledger.events(self.conn)))


class OpenTest(DeskBase):
    def test_only_http_and_https_postings_can_be_opened(self):
        for i, url in enumerate(("https://example.com/a", "http://example.com/a", "https://example.com/b?x=1")):
            jid = self.parked(f"o{i}", url=url)
            self.assertEqual(rd.act_open(self.conn, jid)["url"], url)
        for i, url in enumerate(("javascript:alert(1)", "file:///etc/passwd", "data:text/html,<b>", "ftp://example.com/x", "//example.com/x",
                                 "example.com/x", "https:///nohost", "https://exa mple.com", "https://example.com/\\@evil", "", "vbscript:x",
                                 "https://example.com/\nSet-Cookie: x")):
            jid = self.parked(f"b{i}", url=url)
            with self.assertRaises(ledger.Refused, msg=url):
                rd.act_open(self.conn, jid)

    def test_the_browser_is_used_only_when_asked(self):
        jid = self.parked(url="https://example.com/a")
        with mock.patch.object(rd.webbrowser, "open") as op:
            rd.act_open(self.conn, jid)
            op.assert_not_called()
            rd.act_open(self.conn, jid, open_browser=True)
            op.assert_called_once_with("https://example.com/a")

    def test_a_bad_url_never_reaches_the_browser(self):
        jid = self.parked(url="javascript:alert(1)")
        with mock.patch.object(rd.webbrowser, "open") as op:
            with self.assertRaises(ledger.Refused):
                rd.act_open(self.conn, jid, open_browser=True)
            op.assert_not_called()

    def test_unknown_job(self):
        with self.assertRaises(ledger.Refused):
            rd.act_open(self.conn, "nope")


class DraftActionTest(DeskBase):
    def test_approve_changes_only_the_row_and_says_nothing_was_sent(self):
        self.parked()
        d = self.draft()
        out = rd.act_draft(self.conn, self.home, d["id"], "approved")
        self.assertEqual(ledger.list_drafts(self.conn)[0]["status"], "approved")
        self.assertIn("copy it from", out["message"])
        self.assertIn("send it yourself", out["message"])
        self.assertIn(Path(d["path"]).name, out["message"])
        self.assertTrue((Path(self.home) / d["path"]).is_file())  # the file is untouched

    def test_discard(self):
        self.parked()
        d = self.draft()
        out = rd.act_draft(self.conn, self.home, d["id"], "discarded")
        self.assertEqual(ledger.list_drafts(self.conn)[0]["status"], "discarded")
        self.assertNotIn("copy it from", out["message"])
        self.assertTrue((Path(self.home) / d["path"]).is_file())

    def test_ids_that_are_not_plain_numbers_are_refused(self):
        self.parked()
        self.draft()
        for bad in ("../../x", "1; DROP TABLE drafts", "1 OR 1=1", "", "-1", "0x1", "1.0", "١", None, True, "9" * 30, "..\\x"):
            with self.assertRaises(ValueError, msg=repr(bad)):
                rd.act_draft(self.conn, self.home, bad, "approved")
        self.assertEqual(ledger.list_drafts(self.conn)[0]["status"], "draft")
        self.assertEqual(ledger.list_drafts(self.conn)[0]["path"].startswith("drafts/"), True)

    def test_unknown_draft_and_repeat(self):
        self.parked()
        d = self.draft()
        with self.assertRaises(ledger.Refused):
            rd.act_draft(self.conn, self.home, 999, "approved")
        rd.act_draft(self.conn, self.home, d["id"], "discarded")
        with self.assertRaises(ledger.Refused):
            rd.act_draft(self.conn, self.home, d["id"], "approved")

    def test_a_tampered_row_pointing_outside_drafts_is_refused(self):
        self.parked()
        self.conn.execute("INSERT INTO drafts (job_id,kind,path,created,status) VALUES ('j1','reply','../../outside.md','2026-01-01T00:00:00Z','draft')")
        self.conn.commit()
        with self.assertRaises(ledger.Refused):
            rd.act_draft(self.conn, self.home, 1, "approved")
        self.assertEqual(ledger.list_drafts(self.conn)[0]["status"], "draft")


class SourceTest(unittest.TestCase):
    SRC = Path(TOOLS) / "review_desk.py"

    def test_the_desk_has_no_way_to_submit_or_call_the_door(self):
        text = self.SRC.read_text(encoding="utf-8")
        names = set()
        for node in ast.walk(ast.parse(text)):
            if isinstance(node, ast.Import):
                names |= {a.name for a in node.names}
            elif isinstance(node, ast.ImportFrom):
                names.add(node.module or "")
        for n in names:
            self.assertNotRegex(n.lower(), r"door|submit|subprocess|smtp|imap|urllib\.request|http\.client")
        for word in ("apply_door", "internal=True", "subprocess", "os.system", "eval(", "exec("):
            self.assertNotIn(word, text)
        self.assertNotIn('"submitted"', text)
        self.assertNotIn("answers.yaml'", text.replace('"answers.yaml"', ""))  # it only names answers.yaml in prose, never opens it
        self.assertNotRegex(text, r"(?m)^\s*(?:open|Path)\([^)]*answers\.yaml")

    def test_there_is_no_host_option_and_the_bind_address_is_fixed(self):
        text = self.SRC.read_text(encoding="utf-8")
        self.assertNotIn("--host", text)
        self.assertNotIn("0.0.0.0", text)
        self.assertEqual(rd.HOST, "127.0.0.1")
        code, _ = cli("--home", ".", "--serve", "--host", "0.0.0.0")
        self.assertEqual(code, 2)


class CliTest(DeskBase):
    def test_list_answer_skip_snooze_open_and_drafts(self):
        self.parked("j1")
        self.parked("j2", url="https://example.com/jobs/two")
        self.parked("j3")
        d = self.draft("j1")
        code, out = cli("--home", self.home, "--list")
        self.assertEqual((code, sorted(j["id"] for j in out["jobs"]), len(out["drafts"])), (0, ["j1", "j2", "j3"], 1))
        code, out = cli("--home", self.home, "--answer", "j1", "why_us", "Because.")
        self.assertEqual(code, 0)
        self.assertIn("answers.pending.yaml", out["message"])
        self.assertEqual(cli("--home", self.home, "--skip", "j2")[0], 0)
        self.assertEqual(self.status("j2"), "skipped")
        self.assertEqual(cli("--home", self.home, "--snooze", "j3", "5")[0], 0)
        self.assertEqual([j["id"] for j in cli("--home", self.home, "--list")[1]["jobs"]], ["j1"])
        code, out = cli("--home", self.home, "--open", "j1")
        self.assertEqual((code, out["url"]), (0, "https://example.com/jobs/j1"))
        code, out = cli("--home", self.home, "--approve-draft", str(d["id"]))
        self.assertEqual(code, 0)
        self.assertIn("copy it from", out["message"])
        self.assertEqual(cli("--home", self.home, "--discard-draft", str(d["id"]))[0], 0)

    def test_exit_codes(self):
        self.parked("j1", url="javascript:alert(1)")
        self.assertEqual(cli("--home", self.home, "--skip", "nope")[0], 3)
        self.assertEqual(cli("--home", self.home, "--open", "j1")[0], 3)
        self.assertEqual(cli("--home", self.home, "--snooze", "j1", "0")[0], 2)
        self.assertEqual(cli("--home", self.home, "--snooze", "j1", "abc")[0], 2)
        self.assertEqual(cli("--home", self.home, "--answer", "j1", "bad key", "v")[0], 2)
        self.assertEqual(cli("--home", self.home, "--approve-draft", "../../x")[0], 2)
        self.assertEqual(cli("--home", self.home, "--approve-draft", "99")[0], 3)
        self.assertEqual(cli("--home", self.home)[0], 2)               # an action is required
        self.assertEqual(cli("--home", self.home, "--list", "--skip", "j1")[0], 2)  # one action at a time
        self.assertEqual(cli("--home", self.home, "--serve", "--port", "70000")[0], 2)
        self.assertEqual(cli("--list")[0], 2)

    def test_open_browser_flag(self):
        self.parked("j1", url="https://example.com/a")
        with mock.patch.object(rd.webbrowser, "open") as op:
            cli("--home", self.home, "--open", "j1")
            op.assert_not_called()
            cli("--home", self.home, "--open", "j1", "--open-browser")
            op.assert_called_once_with("https://example.com/a")


class ServerBase(DeskBase):
    def setUp(self):
        super().setUp()
        self.server = rd.make_server(self.home, 0)
        self.port = self.server.server_address[1]
        self.token = self.server.token
        t = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        t.start()
        self.addCleanup(self.stop)

    def stop(self):
        self.server.shutdown()
        self.server.server_close()

    def req(self, method="GET", path="/", body=None, headers=None, host="default"):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        h = {"Host": f"127.0.0.1:{self.port}" if host == "default" else host}
        h.update(headers or {})
        try:
            c.request(method, path, body=body, headers=h)
            r = c.getresponse()
            data = r.read().decode("utf-8", "replace")
            return r.status, {k.lower(): v for k, v in r.getheaders()}, data
        finally:
            c.close()

    def post(self, fields, token="default", path="/act", ctype="application/x-www-form-urlencoded", **kw):
        fields = dict(fields)
        if token == "default":
            token = self.token
        if token is not None:
            fields["csrf"] = token
        return self.req("POST", path, urlencode(fields), {"Content-Type": ctype}, **kw)


class ServerSecurityTest(ServerBase):
    def test_binds_loopback_only(self):
        self.assertEqual(self.server.server_address[0], "127.0.0.1")
        self.assertEqual(self.server.socket.getsockname()[0], "127.0.0.1")

    def test_the_page_carries_the_security_headers(self):
        self.parked()
        status, h, body = self.req()
        self.assertEqual(status, 200)
        self.assertEqual(h["content-security-policy"], CSP)
        self.assertEqual(h["x-content-type-options"], "nosniff")
        self.assertEqual(h["cache-control"], "no-store")
        self.assertTrue(h["content-type"].startswith("text/html"))
        self.assertNotIn("python", h.get("server", "").lower())

    def test_every_response_carries_them_including_errors(self):
        for status, h, _ in (self.req(path="/nope"), self.req(host="evil.example"), self.req("PUT"), self.post({}, token=None)):
            self.assertGreaterEqual(status, 400)
            self.assertEqual(h["content-security-policy"], CSP)
            self.assertEqual(h["x-content-type-options"], "nosniff")
            self.assertEqual(h["cache-control"], "no-store")

    def test_no_script_no_external_resources(self):
        self.parked(url="https://example.com/jobs/1")
        self.draft()
        _, _, body = self.req()
        low = body.lower()
        for bad in ("<script", "<link", "<img", "<iframe", "<object", "<embed", "<base", " src=", "@import", "url(", "javascript:"):
            self.assertNotIn(bad, low, bad)
        self.assertNotRegex(low, r"\son[a-z]+\s*=")
        self.assertIn('rel="noopener noreferrer"', body)
        self.assertIn("<form", body)

    def test_the_host_header_must_be_loopback_with_our_port(self):
        p = self.port
        for host in (f"127.0.0.1:{p}", f"localhost:{p}", f"LOCALHOST:{p}"):
            self.assertEqual(self.req(host=host)[0], 200, host)
        for host in ("evil.example", f"evil.example:{p}", "127.0.0.1", "localhost", f"127.0.0.1:{p + 1}", f"localhost.evil.example:{p}",
                     f"127.0.0.1.evil.example:{p}", f"127.0.0.1:{p}@evil.example", f"evil.example:{p}/127.0.0.1:{p}", f"[::1]:{p}", f"0.0.0.0:{p}",
                     "", f" evil.example, 127.0.0.1:{p}"):
            self.assertEqual(self.req(host=host)[0], 403, host)

    def test_a_rebinding_post_with_the_right_token_still_changes_nothing(self):
        self.parked()
        status, _, _ = self.post({"action": "skip", "id": "j1"}, host="evil.example")
        self.assertEqual(status, 403)
        self.assertEqual(self.status(), "needs-human")

    def test_a_foreign_origin_is_refused(self):
        self.parked()
        status, _, _ = self.post({"action": "skip", "id": "j1"}, )
        self.assertEqual(status, 200)  # no Origin header (a plain client): fine with the token
        self.parked("j2")
        body = urlencode({"action": "skip", "id": "j2", "csrf": self.token})
        for origin in ("https://evil.example", "null", f"http://127.0.0.1:{self.port + 1}"):
            status, _, _ = self.req("POST", "/act", body, {"Content-Type": "application/x-www-form-urlencoded", "Origin": origin})
            self.assertEqual(status, 403, origin)
        self.assertEqual(self.status("j2"), "needs-human")
        status, _, _ = self.req("POST", "/act", body, {"Content-Type": "application/x-www-form-urlencoded", "Origin": f"http://127.0.0.1:{self.port}"})
        self.assertEqual(status, 200)

    def test_csrf_is_required_and_checked(self):
        self.parked()
        for token in (None, "", "wrong", self.token[:-1], self.token + "x", self.token.upper(), "é" * 10):
            status, _, _ = self.post({"action": "skip", "id": "j1"}, token=token)
            self.assertEqual(status, 403, repr(token))
        self.assertEqual(self.status(), "needs-human")
        status, _, _ = self.post({"action": "skip", "id": "j1"})
        self.assertEqual((status, self.status()), (200, "skipped"))

    def test_the_token_is_in_a_hidden_field_and_differs_per_server(self):
        self.parked()
        _, _, body = self.req()
        self.assertIn(f'<input type="hidden" name="csrf" value="{self.token}">', body)
        other = rd.make_server(self.home, 0)
        self.addCleanup(other.server_close)
        self.assertNotEqual(other.token, self.token)
        self.assertGreaterEqual(len(self.token), 32)

    def test_oversize_bodies_are_refused(self):
        self.parked()
        status, _, _ = self.req("POST", "/act", "x=" + "a" * 70000, {"Content-Type": "application/x-www-form-urlencoded"})
        self.assertEqual(status, 413)
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.putrequest("POST", "/act", skip_host=True)
        for k, v in (("Host", f"127.0.0.1:{self.port}"), ("Content-Type", "application/x-www-form-urlencoded"), ("Content-Length", "999999999")):
            c.putheader(k, v)
        c.endheaders()
        self.assertEqual(c.getresponse().status, 413)
        c.close()
        self.assertEqual(self.status(), "needs-human")

    def test_a_body_just_under_the_limit_is_read(self):
        self.parked()
        status, _, _ = self.post({"action": "skip", "id": "j1", "pad": "a" * 60000})
        self.assertEqual(status, 200)

    def test_only_urlencoded_forms_are_accepted(self):
        self.parked()
        body = urlencode({"action": "skip", "id": "j1", "csrf": self.token})
        for ctype in ("application/json", "multipart/form-data; boundary=x", "text/plain", "", "application/x-www-form-urlencoded2", "text/html"):
            status, _, _ = self.req("POST", "/act", body, {"Content-Type": ctype} if ctype else {})
            self.assertEqual(status, 415, ctype)
        self.assertEqual(self.status(), "needs-human")
        for ctype in ("application/x-www-form-urlencoded; charset=utf-8", "Application/X-WWW-Form-Urlencoded"):
            self.parked(f"k{len(ctype)}")
            self.assertEqual(self.req("POST", "/act", urlencode({"action": "skip", "id": f"k{len(ctype)}", "csrf": self.token}), {"Content-Type": ctype})[0], 200, ctype)

    def test_a_missing_length_and_chunked_bodies_are_refused(self):
        self.parked()
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.putrequest("POST", "/act", skip_host=True)
        c.putheader("Host", f"127.0.0.1:{self.port}")
        c.putheader("Content-Type", "application/x-www-form-urlencoded")
        c.endheaders()
        self.assertEqual(c.getresponse().status, 411)
        c.close()
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.putrequest("POST", "/act", skip_host=True)
        for k, v in (("Host", f"127.0.0.1:{self.port}"), ("Content-Type", "application/x-www-form-urlencoded"), ("Transfer-Encoding", "chunked")):
            c.putheader(k, v)
        c.endheaders()
        c.send(b"0\r\n\r\n")
        self.assertIn(c.getresponse().status, (400, 411, 501))
        c.close()
        self.assertEqual(self.status(), "needs-human")

    def test_malformed_forms(self):
        self.parked()
        good = {"action": "skip", "id": "j1"}
        # duplicate fields, invalid utf-8, too many fields, no action, unknown action
        self.assertEqual(self.req("POST", "/act", f"csrf={self.token}&csrf={self.token}&action=skip&id=j1", {"Content-Type": "application/x-www-form-urlencoded"})[0], 400)
        self.assertEqual(self.req("POST", "/act", f"csrf={self.token}&action=skip&id=%ff", {"Content-Type": "application/x-www-form-urlencoded"})[0], 400)
        many = "&".join(f"f{i}=1" for i in range(60)) + f"&csrf={self.token}&action=skip&id=j1"
        self.assertEqual(self.req("POST", "/act", many, {"Content-Type": "application/x-www-form-urlencoded"})[0], 400)
        self.assertEqual(self.post({"id": "j1"})[0], 400)
        self.assertEqual(self.post({"action": "submit", "id": "j1"})[0], 400)
        self.assertEqual(self.post({"action": "open", "id": "j1"})[0], 400)  # open is a link and a CLI command, not a form post
        self.assertEqual(self.status(), "needs-human")
        self.assertEqual(self.post(good)[0], 200)

    def test_routes_and_methods(self):
        self.assertEqual(self.req(path="/nope")[0], 404)
        self.assertEqual(self.req(path="/act")[0], 404)
        self.assertEqual(self.post({"action": "skip", "id": "j1"}, path="/")[0], 404)
        for m in ("PUT", "DELETE", "PATCH", "OPTIONS", "HEAD"):
            self.assertEqual(self.req(m)[0], 405, m)
        self.assertEqual(self.req(path="/?x=" + "a" * 200)[0], 200)


class ServerPageTest(ServerBase):
    def test_hostile_values_are_escaped_everywhere(self):
        self.parked("j1", company=XSS, title='"><img src=x onerror=alert(1)>', reason=f"needs-answer: {XSS} Why?", shot=XSS,
                    url="javascript:alert(1)")
        self.draft("j1", body="b")
        self.parked("j2", company="A&B <b>", url='https://example.com/"onmouseover="alert(1)')
        _, _, body = self.req()
        self.assertNotIn("<script>alert", body)
        self.assertNotIn("<img", body)
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", body)
        self.assertIn("A&amp;B &lt;b&gt;", body)
        self.assertNotRegex(body, r'href="javascript')
        self.assertNotIn('"onmouseover="', body)
        self.assertNotIn(' onerror=', body.replace("&quot;&gt;&lt;img src=x onerror=alert(1)&gt;", ""))

    def test_a_non_http_link_is_text_not_a_link(self):
        self.parked("j1", url="javascript:alert(1)")
        _, _, body = self.req()
        self.assertNotIn("<a href", body.split("Parked jobs", 1)[1])
        self.assertIn("javascript:alert(1)", body)

    def test_the_item_shows_reason_question_link_and_screenshot(self):
        self.parked("j1", shot="screens/j1.png")
        _, _, body = self.req()
        for text in ("needs-answer: Why do you want to work here?", "Why do you want to work here?", "https://example.com/jobs/j1", "screens/j1.png"):
            self.assertIn(text, body)
        self.assertIn('href="https://example.com/jobs/j1"', body)

    def test_answer_through_the_server_goes_to_the_pending_file(self):
        self.parked()
        status, _, body = self.post({"action": "answer", "id": "j1", "key": "why_us", "value": "Because <b>mission</b>."})
        self.assertEqual(status, 200)
        self.assertIn('"why_us": "Because <b>mission</b>."', self.pending_text())
        self.assertFalse((Path(self.home) / "profile" / "answers.yaml").exists())
        self.assertNotIn("<b>mission</b>", body)  # whatever is echoed is escaped
        self.assertTrue(answer_cache.get(self.home, "Why do you want to work here?")["hit"])

    def test_a_bad_answer_key_is_a_400_and_writes_nothing(self):
        self.parked()
        for key in ("../../x", "a b", "", XSS):
            status, _, body = self.post({"action": "answer", "id": "j1", "key": key, "value": "v"})
            self.assertEqual(status, 400, key)
            self.assertNotIn("<script>", body)
        self.assertIsNone(self.pending_text())

    def test_snooze_hides_the_item(self):
        self.parked()
        self.assertIn("ExampleCo", self.req()[2])
        status, _, _ = self.post({"action": "snooze", "id": "j1", "days": "3"})
        self.assertEqual(status, 200)
        self.assertNotIn("ExampleCo", self.req()[2])
        self.assertEqual(self.status(), "needs-human")
        self.assertEqual(self.post({"action": "snooze", "id": "j1", "days": "91"})[0], 400)
        self.assertEqual(self.post({"action": "snooze", "id": "j1", "days": "x"})[0], 400)

    def test_skip_hides_the_item(self):
        self.parked()
        self.post({"action": "skip", "id": "j1"})
        self.assertEqual(self.status(), "skipped")
        self.assertNotIn("ExampleCo", self.req()[2])

    def test_unknown_job_is_a_404(self):
        self.assertEqual(self.post({"action": "skip", "id": "nope"})[0], 404)

    def test_draft_approve_and_discard_and_path_traversal_in_ids(self):
        self.parked()
        d = self.draft()
        self.assertIn(Path(d["path"]).name, self.req()[2])
        for bad in ("../../x", "1 OR 1=1", "..%2f..%2fx", "", "-1", "1;2"):
            status, _, _ = self.post({"action": "approve-draft", "id": bad})
            self.assertEqual(status, 400, bad)
        self.assertEqual(ledger.list_drafts(self.conn)[0]["status"], "draft")
        status, _, body = self.post({"action": "approve-draft", "id": str(d["id"])})
        self.assertEqual(status, 200)
        self.assertEqual(ledger.list_drafts(self.conn)[0]["status"], "approved")
        self.assertIn("send it yourself", body)
        d2 = self.draft()
        self.assertEqual(self.post({"action": "discard-draft", "id": str(d2["id"])})[0], 200)
        self.assertEqual(ledger.list_drafts(self.conn, status="discarded")[0]["id"], d2["id"])

    def test_nothing_the_desk_does_can_submit(self):
        self.parked()
        for fields in ({"action": "skip", "id": "j1"}, {"action": "snooze", "id": "j1", "days": "2"}):
            self.post(fields)
        self.assertNotIn(self.status(), ledger.DONE_STATUSES)

    def test_an_empty_desk_still_renders(self):
        status, _, body = self.req()
        self.assertEqual(status, 200)
        self.assertIn("Nothing is parked", body)


if __name__ == "__main__":
    unittest.main()
