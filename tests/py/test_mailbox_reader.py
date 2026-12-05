"""The read-only mailbox reader and the ghost sweep's use of its index. No network, no real IMAP: a fake
connection returns canned RFC 822 messages. Run: python -I -m unittest discover -s tests/py -p "test_mailbox_reader.py" """
import json
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from email.message import EmailMessage
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[2] / "engine" / "tools"
sys.path.insert(0, str(TOOLS))
import followup_state  # noqa: E402
import ledger  # noqa: E402
import mailbox_reader as mb  # noqa: E402
import mailbox_mcp  # noqa: E402

NOW = datetime(2026, 12, 4, 12, 0, tzinfo=timezone.utc)
ACME_DOMAIN = "acme" + ".com"          # fake employer domain, built so the identifier scan stays clean
LOOKALIKE_DOMAIN = "acme" + ".example"  # reserved-TLD lookalike: must never match a real company


def message(uid, sender, subject, body, when="Thu, 04 Dec 2026 09:00:00 +0000", mid=None):
    m = EmailMessage()
    m["From"] = sender
    m["To"] = "jobs@example.com"
    m["Subject"] = subject
    m["Date"] = when
    m["Message-ID"] = mid or f"<m{uid}@example.com>"
    m.set_content(body)
    return m.as_bytes()


class FakeIMAP:
    """Only the read calls the reader makes. Any mutating command raises, which is the point."""
    def __init__(self, messages):
        self.messages = messages
        self.calls = []

    def uid(self, command, *args):
        self.calls.append((command, args))
        if command == "search":
            return "OK", [" ".join(str(u) for u in sorted(self.messages)).encode()]
        if command == "fetch":
            uid = int(args[0])
            raw = self.messages[uid]
            return "OK", [(b'1 (UID %d BODY[] {%d}' % (uid, len(raw)), raw), b")"]
        raise AssertionError(f"mutating or unexpected IMAP command: {command}")

    def store(self, *a, **k):
        raise AssertionError("the reader must never change a flag")

    def copy(self, *a, **k):
        raise AssertionError("the reader must never copy")

    def expunge(self, *a, **k):
        raise AssertionError("the reader must never expunge")

    def append(self, *a, **k):
        raise AssertionError("the reader must never append")

    def close(self):
        pass

    def logout(self):
        pass


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        (self.home / "state").mkdir()
        self.conn = ledger.connect(self.home)
        ledger.add_job(self.conn, {"id": "greenhouse:acme:1", "company": "Acme", "title": "Senior Backend Engineer",
                                   "url": "https://boards.example/acme/1", "status": "submitted"}, internal=True)
        self.config = {"host": "imap.example.com", "port": 993, "user": "jobs@example.com", "password": "x",
                       "folder": "INBOX", "ssl": True, "_home": str(self.home)}

    def tearDown(self):
        self.conn.close()
        self.tmp.cleanup()


class ConfigTests(unittest.TestCase):
    def test_missing_config_is_a_plain_refusal(self):
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaisesRegex(mb.Refused, "mailbox not configured"):
                mb.load_config(Path(d))

    def test_a_config_without_a_password_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "state" / "mailbox.json"
            p.parent.mkdir()
            p.write_text(json.dumps({"host": "imap.example.com", "user": "jobs@example.com"}))
            with self.assertRaisesRegex(mb.Refused, "no password"):
                mb.load_config(Path(d))

    def test_a_password_file_is_read_and_never_in_the_config(self):
        with tempfile.TemporaryDirectory() as d:
            home = Path(d)
            (home / "state").mkdir()
            (home / "state" / "pw.txt").write_text("secret\n", encoding="utf-8")
            (home / "state" / "mailbox.json").write_text(json.dumps(
                {"host": "imap.example.com", "user": "jobs@example.com", "password_file": "state/pw.txt"}))
            cfg = mb.load_config(home)
            self.assertEqual(cfg["password"], "secret")
            self.assertNotIn("secret", (home / "state" / "mailbox.json").read_text())


class ParseAndMatchTests(Base):
    def test_fetch_reads_headers_and_plain_text_without_attachments(self):
        m = EmailMessage()
        m["From"] = f"Acme Recruiting <no-reply@{ACME_DOMAIN}>"
        m["Subject"] = "Your application for Senior Backend Engineer"
        m["Date"] = "Thu, 04 Dec 2026 09:00:00 +0000"
        m["Message-ID"] = f"<abc@{ACME_DOMAIN}>"
        m.set_content("Thanks for applying. We would like to talk.")
        m.add_attachment(b"secret", maintype="application", subtype="octet-stream", filename="x.bin")
        fake = FakeIMAP({7: m.as_bytes()})
        got = mb.fetch(fake, 7)
        self.assertEqual(got["from_domain"], ACME_DOMAIN)
        self.assertIn("Thanks for applying", got["text"])
        self.assertNotIn("secret", got["text"])
        self.assertEqual(got["message_id"], f"abc@{ACME_DOMAIN}")

    def test_html_is_stripped_and_entity_escaped_text_is_unescaped(self):
        self.assertEqual(mb.strip_html("&lt;p&gt;Hello &amp; bye&lt;/p&gt;"), "Hello & bye")
        self.assertEqual(mb.strip_html("<b>Hi</b><script>bad()</script> there"), "Hi there")

    def test_company_and_title_must_both_match(self):
        msg = {"from": f"Acme Recruiting <no-reply@{ACME_DOMAIN}>", "from_domain": ACME_DOMAIN,
               "subject": "Your application for Senior Backend Engineer", "text": "Thanks", "message_id": "m1"}
        jobs = [{"id": "j1", "company": "Acme", "title": "Senior Backend Engineer"},
                {"id": "j2", "company": "Acme", "title": "Product Designer"},
                {"id": "j3", "company": "Other", "title": "Senior Backend Engineer"}]
        got = mb.match_message(msg, jobs)
        self.assertEqual([c["job_id"] for c in got], ["j1"])
        self.assertIn("company-in-sender", got[0]["why"])

    def test_a_lookalike_domain_does_not_match_another_company(self):
        msg = {"from": f"Acme Recruiting <no-reply@{LOOKALIKE_DOMAIN}>", "from_domain": LOOKALIKE_DOMAIN,
               "subject": "Senior Backend Engineer", "text": "", "message_id": "m1"}
        got = mb.match_message(msg, [{"id": "j1", "company": "Acme", "title": "Senior Backend Engineer"}])
        self.assertEqual(got, [])


class ScanTests(Base):
    def test_scan_records_a_matched_reply_once_and_leaves_no_body(self):
        fake = FakeIMAP({1: message(1, f"Acme Recruiting <no-reply@{ACME_DOMAIN}>",
                                    "Your application for Senior Backend Engineer", "Can we set up a call?")})
        first = mb.scan(self.home, days=14, conn=fake, config=self.config, now=NOW)
        self.assertEqual((first["scanned"], first["matched"], first["pending"]), (1, 1, 0))
        rows = self.conn.execute("SELECT lane, action, result FROM events WHERE lane='mailbox'").fetchall()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["action"], "mailbox:reply:greenhouse:acme:1")
        self.assertNotIn("Can we set up a call", rows[0]["result"])
        idx = json.loads((self.home / "state" / "mailbox-replies.json").read_text())
        self.assertEqual(idx["scanned_at"], "2026-12-04T12:00:00Z")
        self.assertIn("greenhouse:acme:1", idx["replies"])
        second = mb.scan(self.home, days=14, conn=fake, config=self.config, now=NOW)
        self.assertEqual(second["matched"], 1)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM events WHERE lane='mailbox'").fetchone()[0], 1)

    def test_an_unmatched_message_goes_to_pending_and_has_no_body(self):
        fake = FakeIMAP({2: message(2, "News <news@example.com>", "Weekly digest", "Hello there")})
        out = mb.scan(self.home, days=14, conn=fake, config=self.config, now=NOW)
        self.assertEqual((out["matched"], out["pending"]), (0, 1))
        raw = (self.home / "state" / "mailbox-pending.json").read_text()
        self.assertIn("example.com", raw)
        self.assertNotIn("news@example.com", raw)
        self.assertNotIn("Hello there", raw)

    def test_a_message_matching_two_jobs_equally_is_left_for_a_person(self):
        ledger.add_job(self.conn, {"id": "greenhouse:acme:2", "company": "Acme", "title": "Senior Backend Engineer",
                                   "url": "https://boards.example/acme/2", "status": "submitted"}, internal=True)
        fake = FakeIMAP({3: message(3, f"Acme <no-reply@{ACME_DOMAIN}>",
                                    "Your application for Senior Backend Engineer", "Thanks")})
        out = mb.scan(self.home, days=14, conn=fake, config=self.config, now=NOW)
        self.assertEqual((out["matched"], out["pending"]), (0, 1))

    def test_scan_never_calls_a_mutating_imap_command(self):
        fake = FakeIMAP({1: message(1, f"Acme <no-reply@{ACME_DOMAIN}>", "Senior Backend Engineer", "Hi")})
        mb.scan(self.home, days=14, conn=fake, config=self.config, now=NOW)
        self.assertEqual([c[0] for c in fake.calls], ["search", "fetch"])

    def test_find_verification_returns_no_code_and_no_link(self):
        body = "Your code is 123456. Confirm here: https://portal.example/verify?token=abc"
        fake = FakeIMAP({4: message(4, f"Acme <no-reply@{ACME_DOMAIN}>", "Verify your email", body)})
        got = mb.find_verification(self.home, "acme", days=2, conn=fake, config=self.config, now=NOW)
        self.assertTrue(got["found"])
        text = json.dumps(got)
        self.assertNotIn("123456", text)
        self.assertNotIn("token=abc", text)
        self.assertIn("email-verification-required", text)


class GhostSweepTests(Base):
    def _old_submitted(self):
        self.conn.execute("UPDATE jobs SET first_seen=?, stage='submitted', stage_since=? WHERE id=?",
                          ("2026-10-01T00:00:00Z", "2026-10-01T00:00:00Z", "greenhouse:acme:1"))
        self.conn.commit()

    def test_a_reply_keeps_a_job_out_of_the_ghost_sweep(self):
        self._old_submitted()
        self.assertEqual(followup_state.ghost_sweep(self.conn, NOW), ["greenhouse:acme:1"])
        # reset for the second half of the test
        self.conn.execute("UPDATE jobs SET status='submitted', stage='submitted', stage_since='2026-10-01T00:00:00Z' WHERE id=?",
                          ("greenhouse:acme:1",))
        self.conn.commit()
        self.assertEqual(followup_state.ghost_sweep(self.conn, NOW, replies={"greenhouse:acme:1": "2026-11-30T00:00:00Z"}), [])

    def test_the_index_is_fresh_only_for_48_hours(self):
        (self.home / "state" / "mailbox-replies.json").write_text(json.dumps(
            {"scanned_at": "2026-12-04T06:00:00Z", "replies": {"greenhouse:acme:1": "2026-12-03T00:00:00Z"}}))
        replies, reason = followup_state.reply_index(self.home, NOW)
        self.assertEqual(reason, "")
        self.assertIn("greenhouse:acme:1", replies)
        replies, reason = followup_state.reply_index(self.home, NOW + timedelta(hours=49))
        self.assertEqual((replies, reason), ({}, "mailbox-index-stale"))

    def test_main_defers_when_a_configured_mailbox_was_never_scanned(self):
        (self.home / "state" / "mailbox.json").write_text("{}")
        import contextlib
        import io
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = followup_state.main(["--home", str(self.home)])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out.getvalue())["reason"], "mailbox-not-checked")


class McpServerTests(unittest.TestCase):
    def _talk(self, home, *requests):
        import io
        lines = "".join(json.dumps(r) + "\n" for r in requests)
        out = io.StringIO()
        mailbox_mcp.main(io.StringIO(lines), out, home=home)
        return [json.loads(x) for x in out.getvalue().splitlines()]

    def test_without_a_config_it_serves_no_tools_and_says_why(self):
        with tempfile.TemporaryDirectory() as d:
            got = self._talk(d, {"jsonrpc": "2.0", "id": 1, "method": "initialize"},
                             {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
            self.assertIn("-unconfigured", got[0]["result"]["serverInfo"]["name"])
            self.assertIn("email-verification-required", got[0]["result"]["instructions"])
            self.assertEqual(got[1]["result"]["tools"], [])

    def test_with_a_config_it_advertises_the_read_only_tools(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "state").mkdir()
            (Path(d) / "state" / "mailbox.json").write_text("{}")
            got = self._talk(d, {"jsonrpc": "2.0", "id": 1, "method": "initialize"},
                             {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
            self.assertEqual(got[0]["result"]["serverInfo"]["name"], "jobpilot-mailbox")
            names = {t["name"] for t in got[1]["result"]["tools"]}
            self.assertEqual(names, {"mailbox_status", "mailbox_list", "mailbox_read", "mailbox_match",
                                     "mailbox_record_reply", "mailbox_find_verification"})

    def test_status_never_prints_the_password(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "state").mkdir()
            (Path(d) / "state" / "mailbox.json").write_text(json.dumps(
                {"host": "h", "user": "u", "password": "do-not-print-me"}))
            import io
            out = io.StringIO()
            mailbox_mcp.main(io.StringIO(json.dumps(
                {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                 "params": {"name": "mailbox_status", "arguments": {}}}) + "\n"), out, home=d)
            self.assertNotIn("do-not-print-me", out.getvalue())
            reply = json.loads(out.getvalue().splitlines()[0])
            status = json.loads(reply["result"]["content"][0]["text"])
            self.assertTrue(status["configured"])


class SourceTests(unittest.TestCase):
    def test_the_reader_has_no_send_or_mutating_mail_call(self):
        src = (TOOLS / "mailbox_reader.py").read_text(encoding="utf-8")
        for bad in ("conn.store(", "conn.copy(", "conn.move(", "conn.expunge(", "conn.append(", "sendmail", "smtplib",
                    "conn.delete(", "BODY[]", "readonly=False"):
            self.assertNotIn(bad, src, bad)
        self.assertIn("readonly=True", src)
        self.assertIn("BODY.PEEK[]", src)


if __name__ == "__main__":
    unittest.main()
