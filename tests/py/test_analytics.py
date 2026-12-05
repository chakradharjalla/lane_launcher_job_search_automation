"""Weekly analytics: funnel, advance rate, reasons, reposts, time to first reply, score cut line; empty or missing ledger;
read-only guarantee; nothing private in the output.
Run: python -I -m unittest discover -s tests/py -p "test_analytics.py"
"""
import json
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parents[2] / "engine" / "tools"
SCRIPT = TOOLS_DIR / "analytics.py"
sys.path.insert(0, str(TOOLS_DIR))
import analytics  # noqa: E402
import ledger  # noqa: E402

NOW = datetime(2030, 1, 15, 12, 0, 0, tzinfo=timezone.utc)   # a 7 day window starts 2030-01-08T12:00:00Z
SECRET_MAIL = "bob@example.com"


def add_job(conn, jid, **kw):
    row = {"id": jid, "source": None, "site": None, "company": f"Co{jid}", "title": f"Role {jid}", "url": f"https://example.com/jobs/{jid}",
           "status": "discovered", "score": None, "first_seen": "2030-01-14T09:00:00Z", "stage": None, "stage_since": None, **kw}
    conn.execute(f"INSERT INTO jobs ({','.join(row)}) VALUES ({','.join('?' * len(row))})", list(row.values()))


def add_event(conn, time, action, result):
    conn.execute("INSERT INTO events (time,lane,action,result) VALUES (?,?,?,?)", (time, None, action, result))


def fixture(home):
    """9 jobs first seen in the window (5 ATS, 1 manual, 3 other), an old closed posting that was reposted, an old open one that was
    not, and three jobs with a reply (2.5, 4.5 and about 43.6 days after the submit)."""
    conn = ledger.connect(home)
    add_job(conn, "a1", source="greenhouse", status="validated", score=80)
    add_job(conn, "a2", source="greenhouse")
    add_job(conn, "a3", source="lever", status="submitted", first_seen="2030-01-13T09:00:00Z")
    add_job(conn, "a4", site="ashby", status="submitted", stage="acknowledged", stage_since="2030-01-14T12:00:00Z", first_seen="2030-01-12T09:00:00Z")
    add_job(conn, "m1", source="manual", status="queued")
    add_job(conn, "o1", source="linkedin-alert", status="skipped")
    add_job(conn, "rp1", source="greenhouse", company="ExampleCo Inc", title="Engineer")                    # repost of old1
    add_job(conn, "dz", company="ExampleCo", title="Designer")                                               # same company, other title
    add_job(conn, "b1", company="BetaCorp", title="Analyst", first_seen="2029-12-01T09:00:00Z")              # old but still open ...
    add_job(conn, "b2", company="BetaCorp", title="analyst")                                                 # ... so this is not a repost
    add_job(conn, "old1", source="greenhouse", company="ExampleCo", title="engineer", status="closed", first_seen="2029-12-01T09:00:00Z")
    add_job(conn, "x1", source="greenhouse", status="replied", first_seen="2029-12-01T09:00:00Z")
    add_job(conn, "r1", status="closed", stage="rejected", first_seen="2029-12-01T09:00:00Z")
    add_job(conn, "w1", first_seen="2030-01-02T09:00:00Z")                                                   # inside 30 days, outside 7
    conn.execute("INSERT INTO applications (job_id, submitted, status) VALUES ('a3', '2030-01-13T10:00:00Z', 'submitted')")
    for t, a, r in (("2029-12-20T00:00:00Z", "set-status:old1", "closed: rejected: ref m1"),
                    ("2029-12-01T12:00:00Z", "set-status:x1", "submitted"), ("2029-12-06T00:00:00Z", "set-status:x1", "replied: ref m2"),
                    ("2030-01-12T00:00:00Z", "set-status:a4", "submitted"), ("2030-01-14T12:00:00Z", "set-stage:a4", "acknowledged: ref m3"),
                    ("2030-01-13T10:00:00Z", "set-status:a3", "submitted"),
                    ("2030-01-14T10:00:00Z", "set-status:a2", "needs-human: needs-answer:sponsorship"),
                    ("2030-01-14T11:00:00Z", "set-status:m1", "needs-human: needs-answer:sponsorship"),
                    ("2030-01-14T12:00:00Z", "set-status:dz", "needs-human: needs-answer:salary"),
                    ("2030-01-14T13:00:00Z", "set-status:b2", f"failed: timeout after 30 s mailto:{SECRET_MAIL} https://example.com/x"),
                    ("2029-12-02T00:00:00Z", "set-status:r1", "submitted"), ("2030-01-14T14:00:00Z", "set-stage:r1", "rejected: ref m9"),
                    ("2029-12-02T00:00:00Z", "set-status:b1", "needs-human: needs-answer:sponsorship")):   # before the window: not counted
        add_event(conn, t, a, r)
    conn.commit()
    return conn


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)

    def run_cli(self, *args):
        return subprocess.run([sys.executable, "-I", str(SCRIPT), "--home", str(self.home), "--gates", str(self.home / "no-gates.json"), *args],
                              capture_output=True, text=True, timeout=60)


class FunnelTests(Base):
    def setUp(self):
        super().setUp()
        self.conn = fixture(self.home)
        self.addCleanup(self.conn.close)
        self.res = analytics.analyze(self.conn, 7, now=NOW, min_score=75)

    def test_a_funnel_counts_per_status_and_per_source_for_jobs_first_seen_in_the_window(self):
        f = self.res["funnel"]
        self.assertEqual(f["total"], 9)
        self.assertEqual(f["by_status"], {"discovered": 4, "skipped": 1, "queued": 1, "validated": 1, "submitted": 2})
        self.assertEqual({c: v["total"] for c, v in f["by_source"].items()}, {"ATS": 5, "manual": 1, "other": 3})
        self.assertEqual(f["by_source"]["ATS"]["by_status"], {"discovered": 2, "validated": 1, "submitted": 2})

    def test_a_thirty_day_window_takes_in_the_older_jobs(self):
        self.assertEqual(analytics.analyze(self.conn, 30, now=NOW)["funnel"]["total"], 10)

    def test_b_advance_rate_per_source(self):
        a = self.res["advance"]
        self.assertEqual(a["ATS"], {"discovered": 5, "advanced": 3, "submitted": 2, "replied": 1, "advance_rate": 0.6})
        self.assertEqual((a["manual"]["advanced"], a["manual"]["advance_rate"]), (0, 0.0))
        self.assertEqual((a["other"]["discovered"], a["other"]["advanced"]), (3, 0))
        self.assertEqual((a["all"]["discovered"], a["all"]["advanced"], a["all"]["advance_rate"]), (9, 3, 0.333))

    def test_c_top_reasons_are_grouped_scrubbed_and_limited_to_the_window(self):
        r = self.res["reasons"]
        self.assertEqual(r[0], {"reason": "needs-human: needs-answer:sponsorship", "count": 2})   # the 2029 event is outside the window
        self.assertEqual({x["reason"] for x in r},
                         {"needs-human: needs-answer:sponsorship", "needs-human: needs-answer:salary", "employer rejected",
                          "failed: timeout after # s [removed] [removed]"})
        self.assertLessEqual(len(r), 5)
        self.assertNotIn(SECRET_MAIL, json.dumps(self.res))

    def test_c_only_five_reasons_are_kept(self):
        for i in range(8):
            add_event(self.conn, "2030-01-14T15:00:00Z", f"set-status:a2", f"needs-human: reason number {chr(97 + i)}")
        self.assertEqual(len(analytics.analyze(self.conn, 7, now=NOW)["reasons"]), 5)

    def test_d_a_repost_needs_an_earlier_closed_row_with_the_same_company_and_title(self):
        self.assertEqual(self.res["reposts"], {"count": 1, "companies": [{"company": "ExampleCo Inc", "count": 1}]})   # b2 repeats b1, which is open

    def test_d_a_row_first_seen_before_the_close_is_not_a_repost(self):
        add_job(self.conn, "rp2", company="Exampleco", title="ENGINEER", first_seen="2029-12-10T00:00:00Z")   # old1 closed on 12-20
        self.assertEqual(analytics.analyze(self.conn, 30, now=NOW)["reposts"]["count"], 1)

    def test_e_time_to_first_reply_is_a_median_over_timed_replies(self):
        self.assertEqual(self.res["time_to_reply"], {"submitted": 4, "replied": 3, "timed": 3, "median_days": 4.5})

    def test_e_no_replies_yet_is_said_not_invented(self):
        home = self.home / "h2"
        conn = ledger.connect(home)
        add_job(conn, "s1", status="submitted")
        conn.commit()
        res = analytics.analyze(conn, 7, now=NOW)
        conn.close()
        self.assertEqual(res["time_to_reply"], {"submitted": 1, "replied": 0, "timed": 0, "median_days": None})
        self.assertIn("no replies yet (1 submitted)", analytics.render(res))

    def test_f_the_fixture_has_too_few_scored_jobs_to_judge_a_cut(self):
        cl = self.res["cut_line"]
        self.assertEqual((cl["scored"], cl["verdict"], cl["suggested_min_score"]), (1, "not-enough-data", None))
        self.assertIn("not enough data", cl["text"])

    def test_the_text_report_has_every_section_and_nothing_private(self):
        text = analytics.render(self.res)
        for part in ("Summary:", "1. Funnel", "2. Advance rate", "3. Why jobs", "4. Reposts", "5. Time to first reply", "6. Score cut line"):
            self.assertIn(part, text)
        for private in (SECRET_MAIL, "http", "example.com", "@", "Role ", "Designer", "Analyst"):
            self.assertNotIn(private, text)
        self.assertIn("ExampleCo Inc", text)   # a company name is allowed, a posting title is not


class CutLineTests(unittest.TestCase):
    def rows(self, spec):
        """spec: [(score, n, wins)] -> scored tuples (score, advanced, replied) with `wins` of the n counted as advanced and replied."""
        return [(float(s), i < w, i < w) for s, n, w in spec for i in range(n)]

    def test_fewer_than_ten_scored_jobs_says_so(self):
        cl = analytics.cut_line(self.rows([(80, 9, 9)]), 75)
        self.assertEqual((cl["verdict"], cl["suggested_min_score"]), ("not-enough-data", None))
        self.assertIn("9 scored job(s), at least 10", cl["text"])

    def test_enough_jobs_but_too_few_outcomes_says_so(self):
        cl = analytics.cut_line(self.rows([(80, 12, 2)]), 75)
        self.assertEqual(cl["verdict"], "not-enough-data")
        self.assertIn("only 2 with", cl["text"])

    def test_good_scores_below_the_cut_say_it_is_too_high(self):
        cl = analytics.cut_line(self.rows([(60, 2, 2), (80, 3, 3), (50, 5, 0)]), 75)
        self.assertEqual((cl["verdict"], cl["suggested_min_score"], cl["metric"]), ("too-high", 60, "replies"))
        self.assertIn("minScore 75 looks too high", cl["text"])

    def test_a_weak_band_above_the_cut_says_it_is_too_low(self):
        cl = analytics.cut_line(self.rows([(80, 6, 0), (90, 6, 3)]), 75)
        self.assertEqual((cl["verdict"], cl["suggested_min_score"]), ("too-low", 85))

    def test_a_cut_that_fits_is_about_right_and_admits_what_it_cannot_see(self):
        cl = analytics.cut_line(self.rows([(80, 5, 2), (90, 5, 3)]), 75)
        self.assertEqual(cl["verdict"], "about-right")
        self.assertIn("cannot be judged", cl["text"])

    def test_advances_are_the_measure_until_three_replies_exist(self):
        rows = [(70.0, True, False)] * 4 + [(90.0, False, False)] * 8
        cl = analytics.cut_line(rows, 75)
        self.assertEqual(cl["metric"], "advances (validated or later)")
        self.assertEqual(cl["verdict"], "too-high")

    def test_an_unknown_current_cut_gives_the_scores_that_worked(self):
        cl = analytics.cut_line(self.rows([(80, 12, 4)]), None)
        self.assertEqual(cl["verdict"], "no-current-cut")


class EmptyAndReadOnlyTests(Base):
    def test_a_missing_ledger_prints_no_data_yet_and_exits_zero(self):
        p = self.run_cli()
        self.assertEqual((p.returncode, "no data yet" in p.stdout), (0, True))
        self.assertEqual(list(self.home.iterdir()), [])   # nothing was created

    def test_an_empty_ledger_prints_no_data_yet_and_exits_zero(self):
        ledger.connect(self.home).close()
        for extra in ((), ("--json",), ("--days", "30")):
            p = self.run_cli(*extra)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertTrue("no data yet" in p.stdout or json.loads(p.stdout)["no_data"], p.stdout)

    def test_the_run_never_changes_the_ledger_or_leaves_a_journal(self):
        fixture(self.home).close()
        db = self.home / "ledger.db"
        before = db.read_bytes()
        for extra in ((), ("--json",), ("--days", "30")):
            self.assertEqual(self.run_cli(*extra).returncode, 0)
        self.assertEqual(db.read_bytes(), before)
        self.assertEqual(sorted(p.name for p in self.home.iterdir()), ["ledger.db"])   # no -wal, -shm or -journal

    def test_a_write_through_the_same_connection_is_refused(self):
        fixture(self.home).close()
        import report
        conn = report.open_readonly(self.home)
        self.addCleanup(conn.close)
        with self.assertRaises(Exception):
            conn.execute("DELETE FROM jobs")

    def test_json_and_text_agree_and_hold_nothing_private(self):
        fixture(self.home).close()
        j = self.run_cli("--json")
        self.assertEqual(j.returncode, 0, j.stderr)
        res = json.loads(j.stdout)
        self.assertEqual(res["time_to_reply"]["median_days"], 4.5)
        self.assertEqual(set(res), {"no_data", "days", "generated", "jobs_total", "funnel", "advance", "reasons", "reposts",
                                    "time_to_reply", "cut_line", "summary"})
        t = self.run_cli()
        self.assertIn("Score cut line", t.stdout)
        for private in (SECRET_MAIL, "http", "@", "Role "):
            self.assertNotIn(private, j.stdout + t.stdout)

    def test_the_cut_line_quotes_min_score_from_gates_json_and_never_writes_it(self):
        fixture(self.home).close()
        gates = self.home / "gates.json"
        gates.write_text(json.dumps({"autoSubmit": {"minScore": 75}}), encoding="utf-8")
        before = gates.read_bytes()
        p = subprocess.run([sys.executable, "-I", str(SCRIPT), "--home", str(self.home), "--gates", str(gates), "--json"],
                           capture_output=True, text=True, timeout=60)
        self.assertEqual(json.loads(p.stdout)["cut_line"]["min_score"], 75)
        self.assertEqual(gates.read_bytes(), before)
        self.assertIsNone(analytics.min_score_from(self.home / "missing.json"))
        gates.write_text("{not json", encoding="utf-8")
        self.assertIsNone(analytics.min_score_from(gates))

    def test_an_unreadable_ledger_exits_three_without_quoting_it(self):
        (self.home / "ledger.db").write_bytes(b"this is not a database " * 50)
        p = self.run_cli()
        self.assertEqual(p.returncode, 3)
        self.assertIn("could not be read", p.stderr)
        self.assertNotIn("this is not", p.stdout + p.stderr)

    def test_days_must_be_7_or_30(self):
        self.assertEqual(self.run_cli("--days", "5").returncode, 2)


class HelperTests(unittest.TestCase):
    def test_scrub_removes_links_addresses_and_phone_numbers(self):
        t = analytics.scrub("call +1 (555) 010-0199 or mail a.b@example.com see https://x.example/y www.x.example done", 200)
        self.assertEqual(t, "call [removed] or mail [removed] see [removed] [removed] done")
        self.assertEqual(len(analytics.scrub("x" * 200, 40)), 40)

    def test_source_classes(self):
        cls = analytics.source_class
        self.assertEqual(cls({"source": "greenhouse"}), "ATS")
        self.assertEqual(cls({"site": "boards.greenhouse.io"}), "ATS")
        self.assertEqual(cls({"source": "Manual", "site": "greenhouse"}), "manual")
        self.assertEqual(cls({"source": "linkedin-alert"}), "other")
        self.assertEqual(cls({}), "other")


if __name__ == "__main__":
    unittest.main()
