import contextlib
import io
import json
import os
import sqlite3
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools"))
import ledger  # noqa: E402

# The tables exactly as an older ledger created them (no evaluation, stage, stage_since, drafts or snoozes).
OLD_SCHEMA = """
CREATE TABLE jobs (
  id TEXT PRIMARY KEY, source TEXT, company TEXT, title TEXT, url TEXT, site TEXT, location TEXT,
  posted TEXT, score REAL, score_reason TEXT, status TEXT NOT NULL DEFAULT 'discovered',
  hold INTEGER NOT NULL DEFAULT 0, first_seen TEXT, claimed_by TEXT, claimed_at TEXT,
  not_before TEXT, form_hash TEXT);
CREATE TABLE applications (
  id INTEGER PRIMARY KEY AUTOINCREMENT, job_id TEXT NOT NULL REFERENCES jobs(id), started TEXT,
  submitted TEXT, status TEXT NOT NULL, form_hash TEXT, resume_variant TEXT, confirmation_text TEXT,
  confirmation_email_id TEXT, screenshot_path TEXT, attempts INTEGER NOT NULL DEFAULT 0,
  needs_human_reason TEXT, validator_hash TEXT, verifier_hash TEXT);
CREATE TABLE fields (
  id INTEGER PRIMARY KEY AUTOINCREMENT, application_id INTEGER NOT NULL REFERENCES applications(id),
  label TEXT, value_source TEXT, value_hash TEXT);
CREATE TABLE accounts (
  id INTEGER PRIMARY KEY AUTOINCREMENT, site TEXT, company TEXT, email_alias TEXT, vault_handle TEXT,
  created TEXT, last_login TEXT);
CREATE TABLE events (
  id INTEGER PRIMARY KEY AUTOINCREMENT, time TEXT NOT NULL, lane TEXT, model TEXT, backend TEXT,
  action TEXT, result TEXT);
"""


def cli(home, *argv, stdin=None):
    out = io.StringIO()
    old_stdin = sys.stdin
    if stdin is not None:
        sys.stdin = io.StringIO(stdin)
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = ledger.main(["--home", home, *argv])
    finally:
        sys.stdin = old_stdin
    text = out.getvalue()
    return code, (json.loads(text) if text.strip() else None)


class V4Base(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = self._t.name
        self.addCleanup(self._t.cleanup)
        self.conn = ledger.connect(self.home)
        self.addCleanup(self.conn.close)

    def job(self, jid="j1", **kw):
        j = {"id": jid, "company": "ExampleCo", "title": "Engineer", "url": f"https://example.com/{jid}"}
        j.update(kw)
        ledger.add_job(self.conn, j, internal=True)
        return jid


class MigrationTest(unittest.TestCase):
    def test_old_database_keeps_its_rows_and_gains_the_v4_parts(self):
        with tempfile.TemporaryDirectory() as home:
            old = sqlite3.connect(os.path.join(home, "ledger.db"))
            old.executescript(OLD_SCHEMA)
            old.execute("INSERT INTO jobs (id,company,title,url,status,score,first_seen) VALUES "
                        "('old-1','OldCo','Dev','https://example.com/old-1','submitted',81,'2026-01-01T00:00:00Z')")
            old.execute("INSERT INTO applications (job_id,started,status) VALUES ('old-1','2026-01-02T00:00:00Z','submitted')")
            old.execute("INSERT INTO events (time,action,result) VALUES ('2026-01-02T00:00:00Z','a','r')")
            old.commit()
            old.close()
            conn = ledger.connect(home)
            try:
                job = ledger._job(conn, "old-1")
                self.assertEqual((job["company"], job["status"], job["score"]), ("OldCo", "submitted", 81))
                self.assertIsNone(job["evaluation"])
                self.assertIsNone(job["stage"])
                self.assertIsNone(job["stage_since"])
                self.assertEqual(conn.execute("SELECT COUNT(*) FROM applications").fetchone()[0], 1)
                self.assertEqual(conn.execute("SELECT COUNT(*) FROM events").fetchone()[0], 1)
                names = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
                self.assertTrue({"drafts", "snoozes"} <= names)
                # and the new API works on the migrated database
                ledger.set_stage(conn, "old-1", "acknowledged", "msg-1")
                self.assertEqual(ledger._job(conn, "old-1")["stage"], "acknowledged")
            finally:
                conn.close()

    def test_connect_twice_is_idempotent(self):
        with tempfile.TemporaryDirectory() as home:
            for _ in range(3):
                ledger.connect(home).close()
            conn = ledger.connect(home)
            try:
                cols = [r[1] for r in conn.execute("PRAGMA table_info(jobs)")]
                self.assertEqual(len(cols), len(set(cols)))
                self.assertEqual(cols.count("evaluation"), 1)
            finally:
                conn.close()

    def test_a_lost_race_on_the_alter_is_not_an_error(self):
        with tempfile.TemporaryDirectory() as home:
            conn = ledger.connect(home)
            try:
                conn.execute("ALTER TABLE jobs DROP COLUMN stage_since")
                conn.commit()
                class Racy:  # another process adds the column between our table_info and our ALTER
                    def __init__(self, c):
                        self.c = c
                    def execute(self, sql, *a):
                        if sql.startswith("ALTER TABLE jobs ADD COLUMN stage_since"):
                            self.c.execute(sql)
                        return self.c.execute(sql, *a)
                    def executescript(self, s):
                        return self.c.executescript(s)
                    def commit(self):
                        return self.c.commit()
                ledger._migrate(Racy(conn))
                self.assertIn("stage_since", [r[1] for r in conn.execute("PRAGMA table_info(jobs)")])
            finally:
                conn.close()

    def test_existing_functions_still_work_on_a_fresh_database(self):
        with tempfile.TemporaryDirectory() as home:
            self.assertEqual(cli(home, "add-job", "--json", "-", stdin=json.dumps({"id": "a", "company": "C", "title": "T", "url": "https://example.com/a"}))[0], 0)
            self.assertEqual(cli(home, "set-status", "a", "scored")[0], 0)
            self.assertEqual(cli(home, "set-status", "a", "submitted")[0], 3)  # door-only statuses are still refused
            self.assertEqual(cli(home, "stats")[0], 0)


class EvaluationTest(V4Base):
    def test_save_evaluation_stores_canonical_json_and_score_without_touching_status(self):
        self.job()
        ledger.save_evaluation(self.conn, "j1", '{"b": 1, "a": [2]}', score=84, score_reason="fits")
        row = ledger._job(self.conn, "j1")
        self.assertEqual(row["evaluation"], '{"a":[2],"b":1}')
        self.assertEqual((row["score"], row["score_reason"], row["status"]), (84, "fits", "discovered"))

    def test_save_evaluation_without_score_keeps_the_old_score(self):
        self.job(score=70)
        ledger.save_evaluation(self.conn, "j1", "{}")
        self.assertEqual(ledger._job(self.conn, "j1")["score"], 70)

    def test_save_evaluation_refuses_bad_input(self):
        self.job()
        for bad in ("[1]", "not json", '{"a": NaN}', '{"a": Infinity}', "x" * (ledger.EVAL_MAX + 1), 5, None):
            with self.assertRaises(ValueError, msg=repr(bad)[:30]):
                ledger.save_evaluation(self.conn, "j1", bad)
        for bad_score in (101, -1, True, "80"):
            with self.assertRaises(ValueError):
                ledger.save_evaluation(self.conn, "j1", "{}", score=bad_score)
        with self.assertRaises(ledger.Refused):
            ledger.save_evaluation(self.conn, "nope", "{}")
        self.assertIsNone(ledger._job(self.conn, "j1")["evaluation"])

    def test_cli_save_evaluation(self):
        self.job()
        self.assertEqual(cli(self.home, "save-evaluation", "j1", "--json", "-", "--score", "90", stdin='{"x": 1}')[0], 0)
        self.assertEqual(cli(self.home, "get-job", "j1")[1]["evaluation"], '{"x":1}')
        self.assertEqual(cli(self.home, "save-evaluation", "j1", "--json", "-", stdin="oops")[0], 2)
        self.assertEqual(cli(self.home, "save-evaluation", "zz", "--json", "-", stdin="{}")[0], 3)


class StageTest(V4Base):
    def test_every_stage_is_recorded_with_an_event(self):
        for i, st in enumerate(ledger.STAGES):
            jid = self.job(f"s{i}")
            out = ledger.set_stage(self.conn, jid, st, f"ref-{i}")
            self.assertEqual(out["stage"], st)
            row = ledger._job(self.conn, jid)
            self.assertEqual(row["stage"], st)
            self.assertTrue(row["stage_since"].endswith("Z"))
            self.assertTrue(any(e["action"] == f"set-stage:{jid}" and f"ref ref-{i}" in e["result"] for e in ledger.events(self.conn)))

    def test_rejected_and_ghosted_close_the_job_others_leave_the_status(self):
        for st, expect in (("rejected", "closed"), ("ghosted", "closed"), ("interview", "scored"), ("offer", "scored"), ("submitted", "scored")):
            jid = self.job(f"s-{st}", status="scored")
            ledger.set_stage(self.conn, jid, st, "r")
            self.assertEqual(ledger._job(self.conn, jid)["status"], expect, st)

    def test_no_stage_sets_a_door_only_status(self):
        for i, st in enumerate(ledger.STAGES):
            jid = self.job(f"d{i}", status="scored")
            ledger.set_stage(self.conn, jid, st, "r")
            self.assertNotIn(ledger._job(self.conn, jid)["status"], ledger.DONE_STATUSES)

    def test_unknown_stage_and_missing_reference_and_missing_job(self):
        self.job()
        with self.assertRaises(ValueError):
            ledger.set_stage(self.conn, "j1", "hired", "r")
        for ref in ("", "  ", None):
            with self.assertRaises(ledger.Refused):
                ledger.set_stage(self.conn, "j1", "screening", ref)
        with self.assertRaises(ledger.Refused):
            ledger.set_stage(self.conn, "nope", "screening", "r")
        self.assertIsNone(ledger._job(self.conn, "j1")["stage"])

    def test_cli_set_stage(self):
        self.job(status="scored")
        self.assertEqual(cli(self.home, "set-stage", "j1", "screening", "--ref", "m1")[0], 0)
        self.assertEqual(cli(self.home, "set-stage", "j1", "bogus", "--ref", "m1")[0], 2)
        self.assertEqual(cli(self.home, "set-stage", "zz", "screening", "--ref", "m1")[0], 3)
        self.assertEqual(cli(self.home, "set-stage", "j1", "rejected", "--ref", "m2")[1]["status"], "closed")
        # the old door-only refusal is unchanged
        self.assertEqual(cli(self.home, "set-status", "j1", "replied")[0], 3)


class DraftTest(V4Base):
    def test_add_list_and_status_flow(self):
        self.job()
        d = ledger.add_draft(self.conn, "j1", "reply", "drafts/j1/reply-1.md")
        self.assertEqual((d["status"], d["id"]), ("draft", 1))
        self.assertEqual([x["id"] for x in ledger.list_drafts(self.conn, status="draft")], [1])
        ledger.set_draft_status(self.conn, 1, "approved")
        self.assertEqual(ledger.list_drafts(self.conn, "j1")[0]["status"], "approved")
        self.assertEqual(ledger.list_drafts(self.conn, status="draft"), [])
        ledger.set_draft_status(self.conn, 1, "discarded")
        with self.assertRaises(ledger.Refused):
            ledger.set_draft_status(self.conn, 1, "approved")  # discarded is final

    def test_bad_draft_input(self):
        self.job()
        for kind, path in (("Reply", "drafts/j1/a.md"), ("re ply", "drafts/j1/a.md"), ("", "drafts/j1/a.md"),
                           ("reply", "/etc/passwd"), ("reply", "drafts/../x.md"), ("reply", "drafts/j1/../../x.md"),
                           ("reply", "other/j1/a.md"), ("reply", "drafts\\j1\\a.md"), ("reply", "drafts/j:1/a.md"),
                           ("reply", "drafts/a.md"), ("reply", "C:/x/y/z.md"), ("reply", "drafts//a.md"), ("reply", 5)):
            with self.assertRaises(ValueError, msg=(kind, path)):
                ledger.add_draft(self.conn, "j1", kind, path)
        with self.assertRaises(ledger.Refused):
            ledger.add_draft(self.conn, "nope", "reply", "drafts/j1/a.md")
        with self.assertRaises(ValueError):
            ledger.set_draft_status(self.conn, 1, "sent")
        with self.assertRaises(ValueError):
            ledger.set_draft_status(self.conn, "1; DROP", "approved")
        with self.assertRaises(ledger.Refused):
            ledger.set_draft_status(self.conn, 99, "approved")
        self.assertEqual(ledger.list_drafts(self.conn), [])

    def test_there_is_no_sent_status(self):
        self.assertNotIn("sent", ledger.DRAFT_STATUSES)

    def test_cli(self):
        self.job()
        code, out = cli(self.home, "add-draft", "j1", "--kind", "reply", "--path", "drafts/j1/reply-1.md")
        self.assertEqual((code, out["status"]), (0, "draft"))
        self.assertEqual(len(cli(self.home, "list-drafts", "--status", "draft")[1]), 1)
        self.assertEqual(cli(self.home, "set-draft-status", "1", "approved")[0], 0)
        self.assertEqual(cli(self.home, "set-draft-status", "1", "sent")[0], 2)
        self.assertEqual(cli(self.home, "set-draft-status", "abc", "approved")[0], 2)
        self.assertEqual(cli(self.home, "set-draft-status", "9", "approved")[0], 3)
        self.assertEqual(cli(self.home, "add-draft", "j1", "--kind", "reply", "--path", "../x")[0], 2)


class SnoozeTest(V4Base):
    def test_snooze_replace_unsnooze_and_active_filter(self):
        self.job()
        now = datetime(2026, 12, 4, 12, 0, tzinfo=timezone.utc)
        ledger.snooze(self.conn, "j1", "2026-12-10", "later")
        self.assertEqual(ledger.list_snoozes(self.conn)[0]["until"], "2026-12-10T00:00:00Z")
        self.assertEqual(len(ledger.list_snoozes(self.conn, now)), 1)
        self.assertEqual(ledger.list_snoozes(self.conn, now + timedelta(days=7)), [])  # expired
        ledger.snooze(self.conn, "j1", "2026-12-20T00:00:00Z")
        self.assertEqual(len(ledger.list_snoozes(self.conn)), 1)  # replaced, not added
        self.assertTrue(ledger.unsnooze(self.conn, "j1")["unsnoozed"])
        self.assertFalse(ledger.unsnooze(self.conn, "j1")["unsnoozed"])

    def test_bad_snooze_input(self):
        self.job()
        for bad in ("tomorrow", "2026-13-01", "", "2026-12-04 10:00"):
            with self.assertRaises(ValueError, msg=bad):
                ledger.snooze(self.conn, "j1", bad)
        with self.assertRaises(ledger.Refused):
            ledger.snooze(self.conn, "nope", "2026-12-10")

    def test_cli(self):
        self.job()
        self.assertEqual(cli(self.home, "snooze", "j1", "--until", "2999-01-01", "--note", "n")[0], 0)
        self.assertEqual(len(cli(self.home, "list-snoozes", "--active")[1]), 1)
        self.assertEqual(cli(self.home, "snooze", "j1", "--until", "soon")[0], 2)
        self.assertEqual(cli(self.home, "snooze", "zz", "--until", "2999-01-01")[0], 3)
        self.assertTrue(cli(self.home, "unsnooze", "j1")[1]["unsnoozed"])
        self.assertEqual(cli(self.home, "list-snoozes")[1], [])


if __name__ == "__main__":
    unittest.main()
