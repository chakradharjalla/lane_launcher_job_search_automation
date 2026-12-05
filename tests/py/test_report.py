"""report: read-only funnel and a self-contained HTML page. Run: python -I -m unittest discover -s tests/py -p "test_report.py" """
import contextlib
import io
import json
import os
import re
import sqlite3
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools"))
import ledger  # noqa: E402
import report  # noqa: E402

NOW = datetime(2026, 12, 4, 12, 0, 0, tzinfo=timezone.utc)
XSS = "<script>alert(1)</script>"


def iso(days_ago):
    return (NOW - timedelta(days=days_ago)).strftime(ledger.TIME_FORMAT)


def job(i, status="discovered", **kw):
    return dict({"id": f"job-{i}", "company": f"Company {i}", "title": "Engineer", "url": f"https://example.com/jobs/{i}",
                 "site": "greenhouse", "score": 70.0, "status": status, "first_seen": iso(1)}, **kw)


def populate(home):
    """12 jobs spread over the pipeline; two sites; two needs-human with different reasons; events."""
    conn = ledger.connect(home)
    rows = [job(1, "discovered", score=None), job(2, "scored", score=60), job(3, "skipped", score=20),
            job(4, "tailored"), job(5, "queued"), job(6, "filled"),
            job(7, "submitted", score=80), job(8, "confirmed", score=90, site="lever"), job(9, "replied", score=70, site="lever"),
            job(10, "needs-human", site="lever"), job(11, "needs-human"), job(12, "failed", first_seen=iso(30))]
    for r in rows:
        ledger.add_job(conn, r, internal=True)
    ledger.add_application(conn, "job-10", status="needs-human")
    ledger.set_status(conn, "job-10", "needs-human", reason="login-required")      # reason lands on the application row
    ledger.set_status(conn, "job-11", "needs-human", reason="needs-answer")        # no application: the reason is only in the event
    conn.close()


def events(home, n, lane="tailor"):
    conn = ledger.connect(home)
    for i in range(n):
        ledger.add_event(conn, lane, f"act-{i}", f"ok-{i}")
    conn.close()


def snapshot(root):
    return sorted((str(p.relative_to(root)), p.stat().st_mtime_ns, p.stat().st_size) for p in Path(root).rglob("*") if p.is_file())


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = os.path.join(self.tmp.name, "home")
        os.makedirs(self.home)

    def data(self, now=NOW):
        conn = report.open_readonly(self.home)
        try:
            return report.funnel(conn, now=now)
        finally:
            conn.close()

    def cli(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = report.main(list(argv))
        return code, out.getvalue()


class FunnelTests(Base):
    def test_empty_ledger(self):
        ledger.connect(self.home).close()
        d = self.data()
        self.assertEqual(d["total_jobs"], 0)
        self.assertEqual(list(d["statuses"]), ["discovered", "scored", "skipped", "tailored", "queued", "filled", "validated",
                                               "needs-human", "submitted", "confirmed", "replied", "failed", "closed"])
        self.assertEqual(set(d["statuses"].values()), {0})
        self.assertTrue(all(c["rate"] is None for c in d["conversion"]))   # no ZeroDivisionError
        self.assertEqual((d["needs_human"], d["sites"], d["recent_events"]), ([], [], []))
        self.assertIsNone(d["avg_score_submitted"])
        self.assertEqual(d["last_7_days"]["new_jobs"], 0)

    def test_counts_in_pipeline_order(self):
        populate(self.home)
        d = self.data()
        self.assertEqual(d["total_jobs"], 12)
        self.assertEqual(d["statuses"], {"discovered": 1, "scored": 1, "skipped": 1, "tailored": 1, "queued": 1, "filled": 1,
                                         "validated": 0, "needs-human": 2, "submitted": 1, "confirmed": 1, "replied": 1,
                                         "failed": 1, "closed": 0})

    def test_conversion_between_stages_uses_the_stages_a_job_has_reached(self):
        populate(self.home)
        conv = {(c["from"], c["to"]): c["rate"] for c in self.data()["conversion"]}
        # a job counts for a stage when it is there or further on: 12 reached discovered, 10 scored, 8 tailored, 7 queued, 4 filled
        self.assertEqual(conv[("discovered", "scored")], round(10 / 12, 3))
        self.assertEqual(conv[("scored", "tailored")], 0.8)
        self.assertEqual(conv[("queued", "filled")], round(4 / 7, 3))
        self.assertEqual(conv[("validated", "submitted")], 1.0)
        self.assertTrue(all(r is None or 0 <= r <= 1 for r in conv.values()), conv)
        self.assertEqual(conv[("submitted", "confirmed")], round(2 / 3, 3))
        self.assertEqual(conv[("confirmed", "replied")], 0.5)

    def test_zero_denominator_gives_none(self):
        conn = ledger.connect(self.home)
        ledger.add_job(conn, job(1, "discovered"))
        conn.close()
        conv = {(c["from"], c["to"]): c["rate"] for c in self.data()["conversion"]}
        self.assertIsNone(conv[("scored", "tailored")])
        self.assertEqual(conv[("discovered", "scored")], 0.0)

    def test_per_site_counts_and_rates(self):
        populate(self.home)
        sites = {s["site"]: s for s in self.data()["sites"]}
        self.assertEqual(sites["greenhouse"]["jobs"], 9)
        self.assertEqual((sites["greenhouse"]["submitted"], sites["greenhouse"]["confirmed"]), (1, 0))
        self.assertEqual(sites["greenhouse"]["submit_rate"], round(1 / 9, 3))
        self.assertEqual(sites["greenhouse"]["confirm_rate"], 0.0)
        self.assertEqual((sites["lever"]["jobs"], sites["lever"]["submitted"], sites["lever"]["confirmed"]), (3, 2, 2))
        self.assertEqual(sites["lever"]["confirm_rate"], 1.0)

    def test_site_without_a_name_and_site_with_no_submissions(self):
        conn = ledger.connect(self.home)
        ledger.add_job(conn, job(1, "scored", site=None))
        conn.close()
        s = self.data()["sites"][0]
        self.assertEqual((s["site"], s["jobs"], s["submit_rate"], s["confirm_rate"]), ("(unknown)", 1, 0.0, None))

    def test_needs_human_reasons_grouped_with_next_steps(self):
        populate(self.home)
        d = self.data()
        self.assertEqual(d["needs_human_reasons"], {"login-required": 1, "needs-answer": 1})
        by = {n["job_id"]: n for n in d["needs_human"]}
        self.assertEqual(by["job-10"]["reason"], "login-required")
        self.assertIn("job-10", by["job-10"]["next_step"])
        self.assertIn("Sign in", by["job-10"]["next_step"])
        self.assertEqual(by["job-11"]["reason"], "needs-answer")
        self.assertIn("answers.yaml", by["job-11"]["next_step"])

    def test_unknown_or_missing_reason_still_has_a_next_step(self):
        conn = ledger.connect(self.home)
        ledger.add_job(conn, job(1, "needs-human"))
        ledger.add_job(conn, job(2, "needs-human"))
        ledger.set_status(conn, "job-2", "needs-human", reason="something-new")
        conn.close()
        d = self.data()
        by = {n["job_id"]: n for n in d["needs_human"]}
        self.assertEqual(by["job-1"]["reason"], "unspecified")
        self.assertEqual(by["job-2"]["reason"], "something-new")
        self.assertTrue(all(n["next_step"] for n in d["needs_human"]))

    def test_average_score_of_submitted_counts_submitted_confirmed_and_replied(self):
        populate(self.home)
        self.assertEqual(self.data()["avg_score_submitted"], 80.0)

    def test_last_20_events_newest_first(self):
        populate(self.home)
        events(self.home, 25)
        ev = self.data()["recent_events"]
        self.assertEqual(len(ev), 20)
        self.assertEqual(ev[0]["action"], "act-24")
        self.assertEqual(ev[0]["result"], "ok-24")
        self.assertEqual(set(ev[0]), {"time", "lane", "action", "result"})

    def test_last_seven_days(self):
        populate(self.home)
        d = self.data()["last_7_days"]
        self.assertEqual(d["new_jobs"], 11)   # job-12 was first seen 30 days ago
        self.assertEqual(d["since"], iso(7))

    def test_a_connection_from_ledger_connect_works_too(self):
        populate(self.home)
        conn = ledger.connect(self.home)
        try:
            self.assertEqual(report.funnel(conn, now=NOW)["total_jobs"], 12)
        finally:
            conn.close()


class ReadOnlyTests(Base):
    def test_no_ledger_gives_none_and_creates_nothing(self):
        self.assertIsNone(report.open_readonly(self.home))
        self.assertEqual(os.listdir(self.home), [])

    def test_the_connection_cannot_write(self):
        populate(self.home)
        conn = report.open_readonly(self.home)
        self.addCleanup(conn.close)
        with self.assertRaises(sqlite3.OperationalError):
            conn.execute("DELETE FROM jobs")

    def test_a_db_file_without_tables_counts_as_no_ledger(self):
        Path(self.home, "ledger.db").write_bytes(b"")
        self.assertIsNone(report.open_readonly(self.home))


class HtmlTests(Base):
    def html(self, data=None):
        populate(self.home)
        events(self.home, 3)
        return report.render_html(data or self.data())

    def test_page_basics(self):
        h = self.html()
        self.assertTrue(h.startswith("<!DOCTYPE html>"))
        self.assertIn('<html lang="en">', h)
        self.assertIn("<title>", h)
        self.assertIn("2026-12-04T12:00:00Z", h)
        self.assertIn("<h1>", h)
        self.assertGreaterEqual(h.count("<h2"), 5)
        self.assertGreaterEqual(h.count("<caption>"), 4)
        self.assertIn("prefers-color-scheme", h)
        self.assertIn('name="viewport"', h)

    def test_what_needs_you_comes_first_then_last_7_days(self):
        h = self.html()
        a, b, c = h.index("What needs you"), h.index("Last 7 days"), h.index("Funnel")
        self.assertLess(a, b)
        self.assertLess(b, c)
        section = h[a:b]
        self.assertIn("login-required", section)
        self.assertIn("job-10", section)
        self.assertIn("Sign in", section)
        self.assertIn("needs-answer", section)

    def test_empty_ledger_says_nothing_needs_you(self):
        ledger.connect(self.home).close()
        h = report.render_html(self.data())
        self.assertIn("Nothing needs you", h)
        self.assertNotIn("Traceback", h)

    def test_no_ledger_page(self):
        h = report.render_html(report.funnel(None, now=NOW))
        self.assertIn("no ledger yet", h.lower())

    def test_every_value_is_escaped(self):
        conn = ledger.connect(self.home)
        ledger.add_job(conn, job(1, "needs-human", company=XSS, title='"><img src=x onerror=alert(1)>', site="<b>site</b>"))
        ledger.set_status(conn, "job-1", "needs-human", reason="<svg onload=alert(2)>")
        ledger.add_event(conn, "<i>lane</i>", "<u>act</u>", XSS)
        conn.close()
        h = report.render_html(self.data())
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", h)
        for raw in ("<script", "<img", "<svg", "<b>site", "<i>lane", "<u>act"):
            self.assertNotIn(raw, h)
        self.assertEqual(len(re.findall(r"<script", h, re.I)), 0)

    def test_no_external_references_and_no_javascript(self):
        h = self.html()
        for pattern in (r"http://", r"https://", r"src\s*=", r"<script", r"@import", r"url\(", r"<link", r"<iframe", r"<img",
                        r"href\s*=", r"\bon\w+\s*=", r"javascript:"):
            self.assertIsNone(re.search(pattern, h, re.I), pattern)

    def test_job_urls_are_shown_as_plain_text_without_a_scheme(self):
        h = self.html()
        self.assertIn("example.com/jobs/10", h)

    def test_long_values_are_cut(self):
        conn = ledger.connect(self.home)
        ledger.add_job(conn, job(1, "needs-human", company="C" * 5000))
        conn.close()
        self.assertNotIn("C" * 500, report.render_html(self.data()))

    def test_empty_ledger_has_no_division_error_in_html(self):
        ledger.connect(self.home).close()
        h = report.render_html(self.data())
        self.assertIsNone(re.search(r"(nan|inf|none|null)", h.lower()))
        self.assertIn("n/a", h.lower())


class CliTests(Base):
    def test_home_with_no_ledger_prints_no_ledger_yet(self):
        code, out = self.cli("--home", self.home)
        self.assertEqual((code, out.strip()), (0, "no ledger yet"))
        self.assertEqual(os.listdir(self.home), [])

    def test_missing_home_folder_is_no_ledger_yet_and_is_not_created(self):
        ghost = os.path.join(self.tmp.name, "ghost")
        code, out = self.cli("--home", ghost)
        self.assertEqual((code, out.strip()), (0, "no ledger yet"))
        self.assertFalse(os.path.exists(ghost))

    def test_text_summary(self):
        populate(self.home)
        code, out = self.cli("--home", self.home)
        self.assertEqual(code, 0)
        self.assertLess(len(out.splitlines()), 30)
        self.assertIn("12 jobs", out)
        self.assertIn("login-required", out)
        self.assertIn("needs you", out.lower())

    def test_json_output(self):
        populate(self.home)
        code, out = self.cli("--home", self.home, "--json")
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["total_jobs"], 12)

    def test_html_output_is_written_where_asked(self):
        populate(self.home)
        target = os.path.join(self.tmp.name, "out", "report.html")
        os.makedirs(os.path.dirname(target))
        code, _ = self.cli("--home", self.home, "--html", target)
        self.assertEqual(code, 0)
        text = Path(target).read_text(encoding="utf-8")
        self.assertIn("What needs you", text)

    def test_html_for_a_home_with_no_ledger_is_still_written(self):
        target = os.path.join(self.tmp.name, "empty.html")
        code, out = self.cli("--home", self.home, "--html", target)
        self.assertEqual((code, out.strip()), (0, "no ledger yet"))
        self.assertIn("no ledger yet", Path(target).read_text(encoding="utf-8").lower())

    def test_html_into_a_missing_folder_is_an_error_and_creates_nothing(self):
        populate(self.home)
        target = os.path.join(self.tmp.name, "nope", "r.html")
        self.assertEqual(self.cli("--home", self.home, "--html", target)[0], 3)
        self.assertFalse(os.path.exists(os.path.dirname(target)))

    def test_the_home_folder_is_not_modified(self):
        populate(self.home)
        events(self.home, 5)
        before = snapshot(self.home)
        target = os.path.join(self.tmp.name, "r.html")
        for argv in (("--home", self.home), ("--home", self.home, "--json"), ("--home", self.home, "--html", target)):
            self.assertEqual(self.cli(*argv)[0], 0)
        self.assertEqual(snapshot(self.home), before)
        self.assertEqual(sorted(os.listdir(self.home)), ["ledger.db"])

    def test_usage_errors_exit_3(self):
        self.assertEqual(self.cli()[0], 3)
        self.assertEqual(self.cli("--home")[0], 3)

    def test_a_corrupt_ledger_is_an_error_not_a_traceback(self):
        Path(self.home, "ledger.db").write_bytes(b"this is not a database" * 100)
        code, out = self.cli("--home", self.home)
        self.assertEqual(code, 3)
        self.assertNotIn("Traceback", out)


if __name__ == "__main__":
    unittest.main()
