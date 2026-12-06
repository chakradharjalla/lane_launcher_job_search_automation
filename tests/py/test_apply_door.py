import contextlib
import copy
import io
import json
import os
import sqlite3
import stat
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine")
sys.path.insert(0, os.path.join(ROOT, "tools"))
sys.path.insert(0, os.path.join(ROOT, "door"))
import apply_door  # noqa: E402
import ledger  # noqa: E402
import validator  # noqa: E402

NOW = datetime(2030, 1, 15, 12, 0, 0, tzinfo=timezone.utc)
GATES = {"version": 1, "updated": "2030-01-01", "holdMechanism": {"label": "hold", "source": "t"},
         "autoSubmit": {"enabled": True, "minScore": 75, "sites": ["greenhouse", "lever"], "requireVerifierPass": True, "source": "t"},
         "caps": {"perHour": 2, "perDay": 8, "perCompanyPerWeek": 1, "source": "t"},
         "excludedSites": [{"site": "linkedin.com", "reason": "r", "source": "t"}],
         "excludedCompanies": [{"company": "BadCo", "reason": "r", "source": "t"}],
         "gatedQuestions": [{"category": "salary", "source": "t"}, {"category": "work-authorization", "source": "t"}],
         "frozenItems": [{"id": "frozen1", "reason": "r", "source": "t"}], "sequencing": []}
FIELDS = [{"label": "First name", "name": "fn", "type": "text", "required": True, "value": "Jane", "source": "answers"}]
ANSWERS = {"contact": {"first": "Jane"}}
HASH = validator.form_hash(FIELDS)


def cmd_path(p):
    """A path as it is written in submitter.txt: bare when it can be, quoted when it holds a space."""
    return f'"{p}"' if " " in str(p) else str(p)


def unlock(path):
    for root, _, files in os.walk(path):
        for f in files:
            os.chmod(os.path.join(root, f), stat.S_IWRITE | stat.S_IREAD)


class DoorTest(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = Path(self._t.name)
        self.addCleanup(self._t.cleanup)
        self.addCleanup(unlock, self._t.name)
        self.conn = ledger.connect(self.home)
        self.addCleanup(self.conn.close)
        self.gates = copy.deepcopy(GATES)
        self._submitter(0)  # the door refuses with no-submitter-configured otherwise

    def job(self, id="j1", company="ExampleCo", url=None, site="greenhouse", score=90,
            validator_ok=True, verifier_ok=True, hash_=HASH, **kw):
        ledger.add_job(self.conn, {"id": id, "company": company, "url": url or f"https://boards.greenhouse.io/exampleco/{id}", "site": site, "score": score, "status": "filled",
                                   "form_hash": hash_, **kw}, internal=True)
        ledger.add_application(self.conn, id)
        if validator_ok:
            ledger.record_check(self.conn, id, "validator", hash_, "PASS")
        if verifier_ok:
            ledger.record_check(self.conn, id, "verifier", hash_, "PASS")
        return id

    def ev(self, id="j1", form_hash=HASH, **kw):
        return apply_door.evaluate(self.home, self.gates, self.conn, id, form_hash, now=NOW, **kw)

    def submit_log(self, n, company="Other", minutes_ago=5, job="x"):
        """n submits logged `minutes_ago` minutes BEFORE NOW."""
        for i in range(n):
            apply_door.add_log(self.home, f"{job}{i}", company, "abc", "submitted", now=NOW - timedelta(minutes=minutes_ago))

    def status(self, id="j1"):
        return self.conn.execute("SELECT status FROM jobs WHERE id=?", (id,)).fetchone()[0]

    def test_all_checks_pass_returns_empty(self):
        self.job()
        self.assertEqual(self.ev(), "")

    def test_a_company_hosted_greenhouse_job_passes_the_site_check_on_its_embed_form(self):
        # 2026-12-05: the board links the company's own page; the form is Greenhouse's embed page, also an allowed ATS host.
        self.job(id="greenhouse:coinbase:8144836", company="Coinbase", url="https://www.coinbase.com/careers/positions/8144836?gh_jid=8144836")
        self.assertEqual(self.ev("greenhouse:coinbase:8144836"), "")

    def test_kill_switch_refuses_and_absent_is_unchanged(self):
        self.job()
        before = self.ev()
        (self.home / "state").mkdir(exist_ok=True)
        (self.home / "state" / "unrelated.txt").write_text("x")
        self.assertEqual(self.ev(), before)  # T2: other state files change nothing
        (self.home / "state" / "apply-off.txt").write_text("")
        self.assertEqual(self.ev(), "kill-switch")
        (self.home / "state" / "apply-off.txt").unlink()
        self.assertEqual(self.ev(), before)
        (self.home / "state" / "engine-off.txt").write_text("")   # the engine-wide kill switch stops the door too
        self.assertEqual(self.ev(), "kill-switch")
        (self.home / "state" / "engine-off.txt").unlink()
        self.assertEqual(self.ev(), before)

    def test_hold_flag_checked_before_everything_else(self):
        self.job(company="BadCo", site="linkedin.com", hold=1)
        self.assertEqual(self.ev(), "held-by-flag")

    def test_frozen_item_refused(self):
        self.job(id="frozen1")
        self.assertEqual(self.ev("frozen1"), "frozen")

    def test_closed_and_already_applied(self):
        self.job("c1", status="closed")
        self.job("s1", status="submitted")
        self.assertEqual(self.ev("c1"), "posting-closed")
        self.assertEqual(self.ev("s1"), "already-submitted")  # the job's own door status is evidence of a submit, checked first

    def test_excluded_site_and_company(self):
        self.job("a", site="linkedin.com", url="https://www.linkedin.com/jobs/1")
        self.job("b", company="badco")
        self.assertEqual(self.ev("a"), "site-excluded")
        self.assertEqual(self.ev("b"), "company-excluded")

    def test_auto_mode_needs_allowed_site_and_min_score(self):
        self.job("a", site="workday", url="https://example.com/x")
        self.job("b", score=10)
        self.assertEqual(self.ev("a"), "site-not-allowed")
        self.assertEqual(self.ev("b"), "score-below-min")
        self.gates["autoSubmit"]["enabled"] = False  # allowlist is for auto mode only
        self.assertEqual(self.ev("a"), "autosubmit-disabled")

    def test_validator_and_verifier_must_have_passed(self):
        self.job("a", validator_ok=False, verifier_ok=False)
        self.job("b", verifier_ok=False)
        self.assertEqual(self.ev("a"), "validator-not-passed")
        self.assertEqual(self.ev("b"), "verifier-not-passed")

    def test_verifier_optional_when_gates_say_so(self):
        self.job("b", verifier_ok=False)
        self.gates["autoSubmit"]["requireVerifierPass"] = False
        self.assertEqual(self.ev("b"), "")

    def test_passes_recorded_for_another_form_hash_refused(self):
        self.job()
        ledger.record_check(self.conn, "j1", "verifier", "oldhash", "PASS")
        ledger.record_check(self.conn, "j1", "validator", HASH, "PASS")
        self.conn.execute("UPDATE jobs SET form_hash=?", (HASH,))
        self.assertEqual(self.ev(), "form-hash-mismatch")

    def test_pin_mismatch_when_callers_hash_is_not_the_live_one(self):
        self.job()
        self.assertEqual(self.ev(form_hash="0" * 64), "pin-mismatch")

    def test_live_snapshot_rehashed_so_a_changed_form_refuses(self):
        self.job()
        changed = FIELDS + [{"label": "New question", "name": "q", "type": "text", "required": False, "value": "", "source": "answers"}]
        self.assertEqual(self.ev(form_hash=validator.form_hash(changed), snapshot_fields=changed, answers=ANSWERS), "form-changed")
        self.assertEqual(self.ev(snapshot_fields=FIELDS, answers=ANSWERS), "")

    def test_T4_unanswered_required_field_in_live_snapshot(self):
        fields = [{**FIELDS[0], "value": ""}]
        self.job(hash_=validator.form_hash(fields))
        self.assertEqual(self.ev(form_hash=validator.form_hash(fields), snapshot_fields=fields, answers=ANSWERS), "validator-fail")

    def test_T5_wrong_injected_value_in_live_snapshot(self):
        fields = [{**FIELDS[0], "value": "Mallory"}]
        self.job(hash_=validator.form_hash(fields))
        self.assertEqual(self.ev(form_hash=validator.form_hash(fields), snapshot_fields=fields, answers=ANSWERS), "validator-fail")

    def test_gated_question_needs_its_own_explicit_answer(self):
        fields = [{"label": "Expected salary", "name": "s", "type": "text", "required": True, "value": "90000", "source": "answers"}]
        self.job(hash_=validator.form_hash(fields))
        pin = validator.form_hash(fields)
        # 90000 is an explicit answer elsewhere in the file, but not the salary answer: it must not pass
        elsewhere = {"prefs": {"remote": True}, "custom": {"note": "90000"}, "salary": {"expected_min": None}}
        self.assertEqual(self.ev(form_hash=pin, snapshot_fields=fields, answers=elsewhere), "validator-fail")
        keyed = [{**fields[0], "answer_key": "prefs.remote"}]
        self.assertEqual(self.ev(form_hash=pin, snapshot_fields=keyed, answers=elsewhere), "validator-fail")  # a key from another namespace
        keyed = [{**fields[0], "answer_key": "salary.expected_min"}]
        self.assertEqual(self.ev(form_hash=pin, snapshot_fields=keyed, answers=elsewhere), "validator-fail")  # its own key, but null
        self.assertEqual(self.ev(form_hash=pin, snapshot_fields=keyed, answers={"salary": {"expected_min": 90000}}), "")

    def test_T3_third_submit_within_an_hour_refused(self):
        self.job()
        self.submit_log(1, company="A", job="p")
        self.assertEqual(self.ev(), "")
        self.submit_log(1, company="B", job="q")
        self.assertEqual(self.ev(), "cap-per-hour")

    def test_hourly_cap_ignores_submits_older_than_an_hour(self):
        self.job()
        apply_door.add_log(self.home, "o1", "A", "abc", "submitted", now=NOW.replace(hour=10))
        apply_door.add_log(self.home, "o2", "B", "abc", "submitted", now=NOW.replace(hour=10, minute=30))
        self.assertEqual(self.ev(), "")

    def test_daily_cap(self):
        self.job()
        self.gates["caps"]["perHour"] = 99
        for i in range(8):
            apply_door.add_log(self.home, f"d{i}", f"C{i}", "abc", "submitted", now=NOW.replace(hour=1, minute=i))
        self.assertEqual(self.ev(), "cap-per-day")

    def test_per_company_weekly_cap(self):
        self.job()
        apply_door.add_log(self.home, "w1", "exampleco", "abc", "submitted", now=NOW.replace(day=11))
        self.assertEqual(self.ev(), "cap-per-company-per-week")

    def test_cap_also_counts_ledger_submissions(self):
        self.job()
        self.job("o", company="Other")
        self.conn.execute("UPDATE applications SET submitted='2030-01-15T11:50:00Z' WHERE job_id='o'")
        self.job("o2", company="Other2")
        self.conn.execute("UPDATE applications SET submitted='2030-01-15T11:55:00Z' WHERE job_id='o2'")
        self.assertEqual(self.ev(), "cap-per-hour")

    def test_rung_0_runs_every_check_records_validated_and_refuses(self):
        self.gates["autoSubmit"]["enabled"] = False
        self.job()
        code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)
        self.assertEqual(code, 1)
        self.assertIn("autosubmit-disabled", line)
        self.assertEqual(self.conn.execute("SELECT status FROM jobs WHERE id='j1'").fetchone()[0], "validated")
        self.assertEqual(ledger.current_application(self.conn, "j1")["status"], "validated")
        self.assertIsNone(ledger.current_application(self.conn, "j1")["submitted"])

    def test_rung_0_still_refuses_on_an_earlier_failure_with_that_reason(self):
        self.gates["autoSubmit"]["enabled"] = False
        self.job(verifier_ok=False)
        self.assertIn("verifier-not-passed", apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)[1])
        self.assertEqual(self.conn.execute("SELECT status FROM jobs WHERE id='j1'").fetchone()[0], "filled")

    def test_no_submitter_refuses_before_any_status_change(self):
        self.job()
        for content in (None, "", "  " + chr(10)):
            sub = self.home / "state" / "submitter.txt"
            sub.unlink(missing_ok=True)
            if content is not None:
                sub.write_text(content)
            code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)
            self.assertEqual((code, line.split()[0]), (1, "REFUSED"), content)
            self.assertIn("no-submitter-configured", line)
            self.assertEqual(self.status(), "filled", content)  # not stranded in needs-human
            app = ledger.current_application(self.conn, "j1")
            self.assertEqual((app["status"], app["needs_human_reason"]), ("filled", None))
            self.assertEqual(self.ev(), "no-submitter-configured")
        log = apply_door.log_path(self.home).read_text()
        self.assertIn("|refused|no-submitter-configured", log)
        self.assertNotIn("submit-started", log)
        self._submitter(0)  # once one is configured the same job goes through
        self.assertEqual(apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)[0], 0)

    def test_rung_0_needs_no_submitter(self):
        self.gates["autoSubmit"]["enabled"] = False
        (self.home / "state" / "submitter.txt").unlink()
        self.job()
        self.assertEqual(self.ev(), "autosubmit-disabled")

    def _submitter(self, code):
        (self.home / "state").mkdir(exist_ok=True)
        (self.home / "state" / "submitter.txt").write_text(f'{Path(sys.executable).as_posix()} -c "import sys; sys.exit({code})"')

    def test_submitter_success_records_submitted(self):
        self.job()
        self._submitter(0)
        code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)
        self.assertEqual((code, line.split()[0]), (0, "SUBMITTED"))
        self.assertEqual(self.conn.execute("SELECT status FROM jobs WHERE id='j1'").fetchone()[0], "submitted")
        self.assertEqual(ledger.current_application(self.conn, "j1")["submitted"], "2030-01-15T12:00:00Z")
        self.assertIn("|submitted|", apply_door.log_path(self.home).read_text())

    def test_submitter_failure_is_needs_human_never_retried(self):
        self.job()
        self._submitter(1)
        code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)
        self.assertEqual(code, 1)
        self.assertIn("submit-ambiguous", line)
        self.assertEqual(self.conn.execute("SELECT status FROM jobs WHERE id='j1'").fetchone()[0], "needs-human")
        self.assertNotIn("|submitted|", apply_door.log_path(self.home).read_text())

    def test_every_call_appends_a_log_line(self):
        self.job()
        apply_door.submit_one(self.home, self.gates, self.conn, "j1", "0" * 64, now=NOW)
        apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, dry_run=True, now=NOW)
        lines = apply_door.log_path(self.home).read_text().splitlines()
        self.assertEqual([ln.split("|")[4] for ln in lines], ["refused", "dryrun"])
        self.assertEqual(lines[0].split("|")[1:4], ["j1", "ExampleCo", "00000000"])
        self.assertEqual(lines[0].split("|")[5], "pin-mismatch")

    def test_dry_run_changes_nothing(self):
        self.job()
        code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, dry_run=True, now=NOW)
        self.assertEqual((code, line.split()[1]), (0, "SUBMIT"))
        self.assertEqual(self.conn.execute("SELECT status FROM jobs WHERE id='j1'").fetchone()[0], "filled")

    def test_list_and_ready_modes(self):
        self.job("ok1")
        self.job("bad", company="BadCo")
        listed = apply_door.queue_lines(self.home, self.gates, self.conn, only_ready=False, now=NOW)
        ready = apply_door.queue_lines(self.home, self.gates, self.conn, only_ready=True, now=NOW)
        self.assertTrue(any(ln.startswith("HELD bad") and "company-excluded" in ln for ln in listed))
        self.assertEqual(len(ready), 1)
        self.assertIn(f"--job ok1 --form-hash {HASH}", ready[0])

    # ---- M1: caps
    def test_M1a_the_day_window_is_a_rolling_24_hours_not_a_calendar_date(self):
        self.job()
        self.gates["caps"]["perHour"] = 99
        for i in range(8):  # 20 hours ago is the day before on the calendar
            apply_door.add_log(self.home, f"d{i}", f"C{i}", "abc", "submitted", now=NOW - timedelta(hours=20, minutes=i))
        self.assertEqual(self.ev(), "cap-per-day")
        self.gates["caps"]["perDay"] = 9
        self.assertEqual(self.ev(), "")

    def test_M1a_a_submit_25_hours_ago_is_outside_the_day(self):
        self.job()
        self.gates["caps"]["perHour"] = 99
        for i in range(8):
            apply_door.add_log(self.home, f"d{i}", f"C{i}", "abc", "submitted", now=NOW - timedelta(hours=25, minutes=i))
        self.assertEqual(self.ev(), "")

    def test_M1b_company_match_ignores_case_spacing_punctuation_and_legal_suffix(self):
        self.job()  # ExampleCo
        apply_door.add_log(self.home, "w1", "  EXAMPLECO,   Inc. ", "abc", "submitted", now=NOW - timedelta(days=2))
        self.assertEqual(self.ev(), "cap-per-company-per-week")

    def test_M1b_the_jobs_own_company_is_normalised_too(self):
        self.job(company="ExampleCo, Inc.")
        apply_door.add_log(self.home, "w1", "EXAMPLECO", "abc", "submitted", now=NOW - timedelta(days=2))
        self.assertEqual(self.ev(), "cap-per-company-per-week")

    def test_M1b_the_ledger_side_normalises_the_company_too(self):
        self.job()
        self.job("o", company="Example Co LLC")
        self.conn.execute("UPDATE applications SET submitted='2030-01-13T09:00:00Z' WHERE job_id='o'")
        self.assertEqual(self.ev(), "")  # "example co" is another company
        self.conn.execute("UPDATE jobs SET company='ExampleCo, Ltd.' WHERE id='o'")
        self.assertEqual(self.ev(), "cap-per-company-per-week")

    def test_M1c_submits_in_the_same_second_are_counted_by_job_not_by_company(self):
        self.job()
        for i in range(2):  # same second, same company, two jobs
            apply_door.add_log(self.home, f"s{i}", "Other", "abc", "submitted", now=NOW - timedelta(minutes=5))
        self.assertEqual(self.ev(), "cap-per-hour")

    def test_M1c_the_same_submit_in_the_log_and_the_ledger_counts_once(self):
        self.job()
        self.job("o", company="Other")
        t = NOW - timedelta(minutes=5)
        apply_door.add_log(self.home, "o", "Other", "abc", "submitted", now=t)
        self.conn.execute("UPDATE applications SET submitted=? WHERE job_id='o'", (t.strftime("%Y-%m-%dT%H:%M:%SZ"),))
        self.assertEqual(self.ev(), "")  # perHour is 2 and there has been one submit

    def test_M1d_submits_dated_in_the_future_count_for_nothing(self):
        self.job()
        self.gates["caps"]["perDay"] = 2
        for i in range(2):
            apply_door.add_log(self.home, f"f{i}", f"C{i}", "abc", "submitted", now=NOW + timedelta(minutes=30 + i))
        apply_door.add_log(self.home, "f9", "ExampleCo", "abc", "submitted", now=NOW + timedelta(days=1))
        self.assertEqual(self.ev(), "")

    def test_M1e_a_started_submit_counts_whatever_its_outcome(self):
        self.job()
        t = NOW - timedelta(minutes=10)
        apply_door.add_log(self.home, "n0", "A", "abc", "needs-human", "submit-ambiguous: exit 1", now=t)
        apply_door.add_log(self.home, "n1", "B", "abc", "submit-started", now=t - timedelta(minutes=1))
        self.assertEqual(self.ev(), "cap-per-hour")

    def test_M1e_outcomes_where_nothing_was_clicked_do_not_count(self):
        self.job()
        t = NOW - timedelta(minutes=10)
        for i, (res, why) in enumerate((("needs-human", "no-submitter-configured"), ("refused", "pin-mismatch"), ("dryrun", ""),
                                        ("validated", "autosubmit-disabled"))):
            apply_door.add_log(self.home, f"z{i}", f"C{i}", "abc", res, why, now=t)
        self.assertEqual(self.ev(), "")

    def test_M1e_two_ambiguous_submits_fill_the_hourly_cap_for_a_third_job(self):
        self._submitter(1)
        for i, jid in enumerate(("a", "b", "c")):
            self.job(jid, company=f"Co{i}")
        for jid in ("a", "b"):
            self.assertEqual(apply_door.submit_one(self.home, self.gates, self.conn, jid, HASH, now=NOW)[1].split()[0], "NEEDS-HUMAN")
        code, line = apply_door.submit_one(self.home, self.gates, self.conn, "c", HASH, now=NOW)
        self.assertEqual(code, 1)
        self.assertIn("cap-per-hour", line)
        self.assertEqual(self.status("c"), "filled")

    def test_M1f_a_ledger_error_after_the_click_leaves_the_job_needs_human(self):
        self.job()
        with mock.patch.object(ledger, "set_app_status", side_effect=sqlite3.OperationalError("database is locked")):
            code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)
        self.assertEqual((code, line.split()[0]), (1, "NEEDS-HUMAN"))
        self.assertEqual(self.status(), "needs-human")
        log = apply_door.log_path(self.home).read_text()
        self.assertIn("|needs-human|submit-ambiguous: ledger-error", log)
        self.assertNotIn("|submitted|", log)
        self.assertEqual(self.ev(), "already-submitted")  # never retried: the log says a submit started

    def test_M1f_the_submit_time_in_the_log_and_the_ledger_is_one_value(self):
        self.job()
        apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)
        stamps = {ln.split("|")[0] for ln in apply_door.log_path(self.home).read_text().splitlines()}
        self.assertEqual(stamps, {ledger.current_application(self.conn, "j1")["submitted"]})

    def test_M1f_one_clock_reading_per_call(self):
        self.job()
        ticks = iter(range(1000))
        with mock.patch.object(apply_door, "utcnow", side_effect=lambda: NOW + timedelta(seconds=next(ticks))):
            apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH)
        stamps = {ln.split("|")[0] for ln in apply_door.log_path(self.home).read_text().splitlines()}
        self.assertEqual(len(stamps), 1, stamps)

    def test_H5_a_non_boolean_enabled_never_reads_as_on(self):
        self.job()
        for junk in ("false", "no", 0, None, [], "true"):
            self.gates["autoSubmit"]["enabled"] = junk
            self.assertEqual(self.ev(), "autosubmit-disabled", junk)

    # ---- M2: site match is a host match
    def test_M2_allowed_sites_match_the_host_not_a_substring(self):
        cases = {"ok-host": ("workday", "https://jobs.lever.co/x", ""),
                 "site-field-is-ignored": ("lever", "https://example.com/x1", "site-not-allowed"),
                 "site-field-case-is-ignored": ("Lever", "https://example.com/x2", "site-not-allowed"),
                 "clever": ("workday", "https://cleverjobs.example/x", "site-not-allowed"),
                 "query": ("workday", "https://example.com/apply?ref=lever", "site-not-allowed"),
                 "path": ("workday", "https://example.com/lever/apply", "site-not-allowed"),
                 "userinfo": ("workday", "https://jobs.lever.co" + "@evil.example/x", "site-not-allowed"),
                 "not-a-url": ("workday", "not a url", "site-not-allowed")}
        for name, (site, url, want) in cases.items():
            self.job(name, site=site, url=url)
            self.assertEqual(self.ev(name), want, name)

    def test_M2_excluded_sites_match_the_host_not_a_substring(self):
        self.job("sub", site="workday", url="https://www.linkedin.com/jobs/1")
        self.job("exact", site="workday", url="https://linkedin.com/jobs/1")
        self.job("lookalike", site="workday", url="https://notlinkedin.com/jobs/1")
        self.job("query", site="workday", url="https://example.com/x?next=linkedin.com")
        self.job("name", site="linkedin", url="https://apply.example.com/x")
        self.assertEqual([self.ev(i) for i in ("sub", "exact", "name")], ["site-excluded"] * 3)
        self.assertEqual([self.ev(i) for i in ("lookalike", "query")], ["site-not-allowed"] * 2)

    # ---- M4: the door re-checks resume values against the master resume
    def test_M4_resume_source_values_are_checked_against_the_resume_text(self):
        fields = [{"label": "Last employer", "name": "emp", "type": "text", "required": True, "value": "Acme", "source": "resume"}]
        h = validator.form_hash(fields)
        self.job(hash_=h)
        kw = dict(form_hash=h, snapshot_fields=fields, answers={})
        self.assertEqual(self.ev(resume_text="Worked at Other", **kw), "validator-fail")
        self.assertEqual(self.ev(resume_text="Worked at Acme", **kw), "")
        self.assertEqual(self.ev(**kw), "")  # no resume file: trusted as before, and the validator says resume-unchecked

    def test_M4_load_resume_reads_resume_txt_then_resume_md(self):
        self.assertIsNone(apply_door.load_resume(self.home))
        (self.home / "profile").mkdir()
        (self.home / "profile" / "resume.md").write_text("from md", encoding="utf-8")
        self.assertEqual(apply_door.load_resume(self.home), "from md")
        (self.home / "profile" / "resume.txt").write_text("from txt", encoding="utf-8")
        self.assertEqual(apply_door.load_resume(self.home), "from txt")

    # ---- M6: another row for the same posting
    def other(self, id, status="submitted", **kw):
        ledger.add_job(self.conn, {"id": id, "company": "Other", "title": f"title {id}", "status": status, **kw}, internal=True)

    def test_M6_same_normalised_url_done_elsewhere_is_already_applied(self):
        for done in ("submitted", "confirmed", "replied"):
            self.setUp()
            self.job("j1", url="https://boards.greenhouse.io/exampleco/j1")
            self.assertEqual(self.ev(), "", done)
            self.other("o1", done, url="HTTPS://Boards.Greenhouse.io/exampleco/j1/?utm_source=x#top")
            self.assertEqual(self.ev(), "already-applied", done)

    def test_M6_same_normalised_company_and_title_done_elsewhere_is_already_applied(self):
        self.job("j1", title="Staff Engineer")
        self.other("o1", url="https://careers.example.com/other", company="ExampleCo, Inc.", title="  staff   ENGINEER ")
        self.assertEqual(self.ev(), "already-applied")

    def test_M6_another_row_in_flight_blocks_but_a_failed_or_new_one_does_not(self):
        self.job("j1", url="https://boards.greenhouse.io/exampleco/j1")
        self.other("o1", "discovered", url="https://boards.greenhouse.io/exampleco/j1")
        self.assertEqual(self.ev(), "")  # a row nobody applied through is no reason to refuse
        self.conn.execute("INSERT INTO applications (job_id, started, status) VALUES ('o1', '2030-01-01T00:00:00Z', 'failed')")
        self.assertEqual(self.ev(), "")
        self.conn.execute("UPDATE applications SET status='needs-human' WHERE job_id='o1'")
        self.assertEqual(self.ev(), "already-applied")

    def test_M6_a_different_posting_is_not_blocked(self):
        self.job("j1", title="Staff Engineer")
        self.other("o1", url="https://boards.greenhouse.io/other/1", company="ExampleCo", title="Intern")
        self.assertEqual(self.ev(), "")

    # ---- M8: what reaches the submitter
    def test_M8_the_submitter_gets_dash_dash_before_job_id_and_form_hash(self):
        out, script = self.home / "argv.json", self.home / "sub.py"
        script.write_text(f"import json, sys\njson.dump(sys.argv[1:], open({str(out)!r}, 'w'))\n", encoding="utf-8")
        (self.home / "state" / "submitter.txt").write_text(f"{cmd_path(sys.executable)} {cmd_path(script)}")
        self.assertEqual(apply_door.run_submitter(self.home, "j1", HASH), (True, "submitted"))
        self.assertEqual(json.loads(out.read_text()), ["--", "j1", HASH])

    def test_M8_run_submitter_refuses_ids_and_hashes_that_could_be_options(self):
        for job_id, h in (("-x", HASH), ("j1", "--evil"), ("j1", "ABCDEF12"), ("j 1", HASH), ("", HASH)):
            with self.assertRaises(ValueError, msg=(job_id, h)):
                apply_door.run_submitter(self.home, job_id, h)

    def test_M8_submit_one_checks_the_arguments_first(self):
        self.job()
        self.assertEqual(apply_door.submit_one(self.home, self.gates, self.conn, "-x", HASH, now=NOW)[0], 3)
        code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", "--evil", now=NOW)
        self.assertEqual(code, 1)
        self.assertIn("bad-form-hash", line)
        self.assertEqual(self.status(), "filled")

    # ---- A: a job that was submitted is never submitted again, however its row was rewritten afterwards
    def requeue(self, id="j1"):
        """What the audit found: the owner re-queued a job after a park, and validate_form rewrote the old application row to validated."""
        self.conn.execute("UPDATE jobs SET status='queued' WHERE id=?", (id,))
        self.conn.execute("UPDATE applications SET status='validated' WHERE job_id=?", (id,))
        self.conn.commit()

    def test_A_a_door_status_on_the_job_is_already_submitted_and_comes_right_after_the_job_lookup(self):
        for done in ledger.DONE_STATUSES:
            self.job(f"d-{done}", status=done, hold=1)   # held and frozen-looking rows do not hide it
            self.assertEqual(self.ev(f"d-{done}"), "already-submitted", done)
        (self.home / "state").mkdir(exist_ok=True)
        (self.home / "state" / "apply-off.txt").write_text("")
        self.assertEqual(self.ev("d-submitted"), "kill-switch")  # the kill switch stays first
        (self.home / "state" / "apply-off.txt").unlink()
        with self.assertRaises(KeyError):
            self.ev("no-such-job")

    def test_A_every_kind_of_ledger_evidence_blocks_a_requeued_job(self):
        for i, (cols, why) in enumerate((("status='submitted'", "row submitted"), ("status='confirmed'", "row confirmed"),
                                         ("status='replied'", "row replied"), ("status='submit-started'", "row submit-started"),
                                         ("status='submit-ambiguous'", "row submit-ambiguous"),
                                         ("submitted='2030-01-01T00:00:00Z'", "submit time"))):
            jid = self.job(f"e{i}")
            self.assertEqual(self.ev(jid), "", why)
            self.conn.execute(f"UPDATE applications SET {cols} WHERE job_id=?", (jid,))
            self.conn.commit()
            self.assertEqual(self.ev(jid), "already-submitted", why)  # the job row itself still says filled

    def test_A_the_door_log_alone_blocks_after_the_rows_were_rewritten(self):
        for i, (res, why) in enumerate((("submit-started", ""), ("submitted", ""), ("needs-human", "submit-ambiguous: exit 1"),
                                        ("needs-human", "submit-ambiguous: ledger-error OperationalError"))):
            jid = self.job(f"l{i}")
            self.assertEqual(self.ev(jid), "")
            apply_door.add_log(self.home, jid, "ExampleCo", HASH, res, why, now=NOW - timedelta(days=30))
            self.assertEqual(self.ev(jid), "already-submitted", (res, why))

    def test_A_lines_that_prove_no_click_and_other_jobs_lines_block_nothing(self):
        self.job()
        for res, why in (("refused", "pin-mismatch"), ("dryrun", ""), ("validated", "autosubmit-disabled"), ("needs-human", "no-submitter-configured")):
            apply_door.add_log(self.home, "j1", "ExampleCo", HASH, res, why, now=NOW - timedelta(days=30))
        for res in ("submit-started", "submitted"):
            apply_door.add_log(self.home, "j1x", "ExampleCo", HASH, res, now=NOW - timedelta(days=30))  # another job whose id starts the same
        self.assertEqual(self.ev(), "")

    def test_A_the_refusal_starts_no_submitter_and_changes_nothing(self):
        clicks = self.home / "clicks.txt"
        script = self.home / "sub.py"
        script.write_text(f"open({str(clicks)!r}, 'a').write('x')\n", encoding="utf-8")
        (self.home / "state" / "submitter.txt").write_text(f"{cmd_path(sys.executable)} {cmd_path(script)}")
        self.job()
        self.assertEqual(apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)[0], 0)
        self.assertEqual(clicks.read_text(), "x")
        self.requeue()
        before = ([tuple(r) for r in self.conn.execute("SELECT * FROM jobs")], [tuple(r) for r in self.conn.execute("SELECT * FROM applications")],
                  [tuple(r) for r in self.conn.execute("SELECT * FROM events")])
        for dry in (False, True):
            code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, dry_run=dry, now=NOW + timedelta(hours=3))
            self.assertEqual(code, 1)
            self.assertIn("already-submitted", line)
        self.assertEqual(clicks.read_text(), "x")  # one click only
        self.assertEqual(before, ([tuple(r) for r in self.conn.execute("SELECT * FROM jobs")], [tuple(r) for r in self.conn.execute("SELECT * FROM applications")],
                                  [tuple(r) for r in self.conn.execute("SELECT * FROM events")]))
        self.assertEqual(apply_door.queue_lines(self.home, self.gates, self.conn, only_ready=True, now=NOW), [])
        self.assertTrue(any(ln.startswith("HELD j1") and "already-submitted" in ln for ln in apply_door.queue_lines(self.home, self.gates, self.conn, False, now=NOW)))

    def test_A_after_a_submit_ambiguous_a_requeue_cannot_submit_twice(self):
        self._submitter(1)
        self.job()
        self.assertEqual(apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)[1].split()[0], "NEEDS-HUMAN")
        self.assertEqual(self.status(), "needs-human")
        ledger.set_status(self.conn, "j1", "queued")          # the owner re-queues; the lane validates again (the same rewrite validate_form does)
        ledger.record_check(self.conn, "j1", "validator", HASH, "PASS")
        ledger.record_check(self.conn, "j1", "verifier", HASH, "PASS")
        ledger.set_app_status(self.conn, ledger.current_application(self.conn, "j1")["id"], "validated", form_hash=HASH)
        ledger.set_status(self.conn, "j1", "validated")
        self._submitter(0)
        code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW + timedelta(hours=2))
        self.assertEqual(code, 1)
        self.assertIn("already-submitted", line)
        self.assertEqual(self.status(), "validated")

    def test_A_the_operators_not_submitted_clears_older_log_lines_and_only_those(self):
        self.job()
        apply_door.add_log(self.home, "j1", "ExampleCo", HASH, "submit-started", now=datetime(2020, 1, 1, tzinfo=timezone.utc))
        apply_door.add_log(self.home, "j1", "ExampleCo", HASH, "needs-human", "submit-ambiguous: exit 1", now=datetime(2020, 1, 1, tzinfo=timezone.utc))
        self.assertEqual(self.ev(), "already-submitted")
        ledger.resolve_ambiguous(self.conn, "j1", "not-submitted", "checked the employer's portal: nothing there")
        self.conn.execute("UPDATE events SET time='2021-01-01T00:00:00Z' WHERE action='resolve-ambiguous:j1'")
        self.conn.commit()
        ledger.set_status(self.conn, "j1", "queued")
        self.assertEqual(self.ev(), "")
        apply_door.add_log(self.home, "j1", "ExampleCo", HASH, "submit-started", now=datetime(2022, 1, 1, tzinfo=timezone.utc))  # a later attempt counts again
        self.assertEqual(self.ev(), "already-submitted")

    def test_A_a_lanes_event_with_the_same_words_clears_nothing(self):
        self.job()
        apply_door.add_log(self.home, "j1", "ExampleCo", HASH, "submit-started", now=datetime(2020, 1, 1, tzinfo=timezone.utc))
        ledger.add_event(self.conn, "apply-run", "resolve-ambiguous:j1", "not-submitted: forged")
        self.assertEqual(self.ev(), "already-submitted")

    def test_A_the_operators_submitted_keeps_the_job_blocked_for_good(self):
        self.job()
        ledger.set_status(self.conn, "j1", "needs-human")
        ledger.resolve_ambiguous(self.conn, "j1", "submitted", "confirmation mail seen")
        self.assertEqual(self.status(), "submitted")
        self.assertEqual(self.ev(), "already-submitted")

    # ---- B: the allowlist reads the host of the URL and nothing a model wrote
    def test_B_a_model_written_site_never_opens_the_allowlist(self):
        for i, url in enumerate(("https://example.com/x", "https://careers.example.com/greenhouse/1", "https://example.com/?gh=boards.greenhouse.io")):
            jid = self.job(f"m{i}", site="greenhouse", url=url)
            self.assertEqual(self.ev(jid), "site-not-allowed", url)

    def test_B_host_tricks_are_refused_and_real_boards_pass(self):
        cases = {"evil-greenhouse.io": "https://evil-greenhouse.io/x", "greenhouse.io.evil.example": "https://greenhouse.io.evil.example/x",
                 "boards.greenhouse.io.evil.example": "https://boards.greenhouse.io.evil.example/x",
                 "evil.example.greenhouse.example": "https://evil.example.greenhouse.example/x",
                 "userinfo-first": "https://boards.greenhouse.io" + "@evil.example/x", "userinfo-real-host": "https://evil.example" + "@boards.greenhouse.io/x",
                 "empty-userinfo": "https://" + "@boards.greenhouse.io/x", "password": "https://u:p" + "@boards.greenhouse.io/x",
                 "port": "https://boards.greenhouse.io:8443/x", "bad-port": "https://boards.greenhouse.io:abc/x", "http": "http://boards.greenhouse.io/x",
                 "no-scheme": "boards.greenhouse.io/x", "ftp": "ftp://boards.greenhouse.io/x", "backslash": "https://evil.example\\.boards.greenhouse.io/x",
                 "backslash-userinfo": "https://evil.example\\" + "@boards.greenhouse.io/x", "space": "https://boards.greenhouse.io /x",
                 "non-ascii": "https://boards.greenhouse.io\u2024evil.example/x", "ip": "https://203.0.113.9/x"}
        for name, url in cases.items():
            self.job(name, site="greenhouse", url=url)
            self.assertEqual(self.ev(name), "site-not-allowed", name)
        ok = {"boards": "https://boards.greenhouse.io/exampleco/1", "job-boards": "https://job-boards.greenhouse.io/exampleco/jobs/1",
              "upper": "HTTPS://Boards.Greenhouse.IO/exampleco/2", "port-443": "https://boards.greenhouse.io:443/exampleco/3",
              "trailing-dot": "https://boards.greenhouse.io./exampleco/4", "lever": "https://jobs.lever.co/exampleco/5", "lever-eu": "https://jobs.eu.lever.co/exampleco/6"}
        for name, url in ok.items():
            self.job(name, site="workday", url=url)
            self.assertEqual(self.ev(name), "", name)

    def test_B_bare_names_mean_their_ats_domains_and_a_dotted_entry_is_a_domain(self):
        self.gates["autoSubmit"]["sites"] = ["ashby", "workday", "example.org"]
        for name, url, want in (("ashby", "https://jobs.ashbyhq.com/exampleco/1", ""), ("fake-ashby", "https://ashby.example.net/x", "site-not-allowed"),
                                ("workday", "https://exampleco.wd5.myworkdayjobs.com/x", "site-not-allowed"),   # a bare name the code does not know fails closed
                                ("dotted", "https://careers.example.org/x", ""), ("dotted-exact", "https://example.org/x", ""),
                                ("dotted-trick", "https://notexample.org/x", "site-not-allowed")):
            self.job(name, url=url)
            self.assertEqual(self.ev(name), want, name)

    def test_B_the_exclusion_list_still_reads_the_site_field_too(self):
        self.job("x", site="linkedin", url="https://apply.example.com/x")
        self.assertEqual(self.ev("x"), "site-excluded")  # a model can only make this stricter

    # ---- C: the live form is re-read, hashed and compared
    def test_C_a_snapshot_whose_hash_differs_from_the_stored_one_is_form_changed(self):
        self.job()
        for changed in (FIELDS + [{"label": "Q", "name": "q", "type": "text", "required": False, "value": "", "source": "answers"}],
                        [{**FIELDS[0], "type": "email"}], [{**FIELDS[0], "required": False}], [{**FIELDS[0], "label": "Given name"}], []):
            self.assertEqual(self.ev(form_hash=validator.form_hash(changed), snapshot_fields=changed, answers=ANSWERS), "form-changed")
        self.assertEqual(self.ev(snapshot_fields=FIELDS, answers=ANSWERS), "")

    def test_C_form_changed_comes_before_the_validator_rerun(self):
        fields = [{**FIELDS[0], "value": "Mallory", "type": "email"}]   # both a changed form and a wrong value: the form change is named first
        self.job()
        self.assertEqual(self.ev(form_hash=validator.form_hash(fields), snapshot_fields=fields, answers=ANSWERS), "form-changed")

    def test_C_values_that_differ_from_the_stored_digests_are_values_differ(self):
        self.job()
        app = ledger.current_application(self.conn, "j1")["id"]
        ledger.add_field(self.conn, app, "First name", "answers", "Jane")
        self.assertEqual(self.ev(snapshot_fields=FIELDS, answers=ANSWERS), "")
        typed = [{**FIELDS[0], "value": "Janet"}]
        self.assertEqual(self.ev(snapshot_fields=typed, answers={"contact": {"first": "Janet"}}), "values-differ")  # the answers file even agrees: still refused

    def test_C_values_are_compared_only_where_a_digest_is_stored(self):
        self.job()  # nothing in the fields table: the gap the report names; the validator re-run against answers.yaml is all there is
        typed = [{**FIELDS[0], "value": "Janet"}]
        self.assertEqual(self.ev(snapshot_fields=typed, answers={"contact": {"first": "Janet"}}), "")
        self.assertEqual(self.ev(snapshot_fields=typed, answers=ANSWERS), "validator-fail")

    def test_C_the_log_line_says_whether_a_snapshot_was_given(self):
        self.job()
        apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, dry_run=True, now=NOW)
        apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, dry_run=True, snapshot_fields=FIELDS, answers=ANSWERS, now=NOW)
        apply_door.submit_one(self.home, self.gates, self.conn, "j1", "0" * 64, now=NOW)
        lines = [ln.split("|") for ln in apply_door.log_path(self.home).read_text().splitlines()]
        self.assertEqual([ln[6] for ln in lines], ["snapshot: none", "snapshot: given", "snapshot: none"])
        self.assertEqual([ln[5] for ln in lines], ["", "", "pin-mismatch"])
        self.assertEqual(apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)[0], 0)
        self.assertEqual([ln.split("|")[6] for ln in apply_door.log_path(self.home).read_text().splitlines()[3:]], ["snapshot: none"] * 2)  # submit-started, submitted

    # ---- H2: one door call at a time
    def test_H2_a_second_call_while_the_door_is_held_is_refused_door_busy(self):
        self.job()
        with apply_door.door_lock(self.home):
            for dry in (False, True):
                code, line = apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, dry_run=dry, now=NOW)
                self.assertEqual((code, line.split()[0]), (1, "REFUSED"))
                self.assertIn("door-busy", line)
        self.assertEqual(self.status(), "filled")
        self.assertFalse(apply_door.log_path(self.home).exists())  # the holder owns the log file
        self.assertEqual(apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH, now=NOW)[0], 0)  # released

    def test_H2_two_concurrent_calls_cannot_both_submit(self):
        clicks, script = self.home / "clicks.txt", self.home / "slow.py"
        script.write_text(f"import time\nopen({str(clicks)!r}, 'a').write('x')\ntime.sleep(1.5)\n", encoding="utf-8")
        (self.home / "state" / "submitter.txt").write_text(f"{cmd_path(sys.executable)} {cmd_path(script)}")
        self.job()
        results, barrier = [], threading.Barrier(2)

        def call():
            conn = ledger.connect(self.home)
            try:
                barrier.wait()
                results.append(apply_door.submit_one(self.home, copy.deepcopy(self.gates), conn, "j1", HASH, now=NOW))
            finally:
                conn.close()
        threads = [threading.Thread(target=call) for _ in range(2)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(sorted(code for code, _ in results), [0, 1], results)
        self.assertEqual(clicks.read_text(), "x")
        self.assertEqual(sum(line.startswith("SUBMITTED") for _, line in results), 1)

    # ---- the --ready line is parsed by a script: its format is a contract
    def test_ready_line_format_is_fixed(self):
        self.job("ok1")
        self.assertEqual(apply_door.queue_lines(self.home, self.gates, self.conn, only_ready=True, now=NOW),
                         [f"READY ok1 (ExampleCo). Run exactly: python engine/door/apply_door.py --job ok1 --form-hash {HASH}"])

    def test_reasons_table_covers_every_reason_evaluate_returns(self):
        src = Path(apply_door.__file__).read_text(encoding="utf-8")
        import re
        used = set(re.findall(r'return "([a-z-]+)"', src)) - {""}
        self.assertTrue(used <= set(apply_door.REASONS), used - set(apply_door.REASONS))


class MainTest(unittest.TestCase):
    """The state folder comes only from JOBPILOT_HOME: no argument and no other variable moves it."""

    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = Path(self._t.name) / "home"
        self.other = Path(self._t.name) / "other"
        for d in (self.home / "state", self.other):
            d.mkdir(parents=True)
        self.addCleanup(self._t.cleanup)
        self.addCleanup(unlock, self._t.name)
        gates = Path(self._t.name) / "gates.json"
        import json
        gates.write_text(json.dumps(GATES), encoding="utf-8")
        self._old = (apply_door.GATES_PATH, os.environ.copy())
        apply_door.GATES_PATH = gates
        os.environ["JOBPILOT_HOME"] = str(self.home)
        conn = ledger.connect(self.home)
        ledger.add_job(conn, {"id": "j1", "company": "ExampleCo", "url": "https://jobs.lever.co/x", "site": "lever", "score": 90, "status": "filled", "form_hash": HASH})
        ledger.record_check(conn, "j1", "validator", HASH, "PASS")
        ledger.record_check(conn, "j1", "verifier", HASH, "PASS")
        conn.close()
        (self.home / "state" / "submitter.txt").write_text(f'{cmd_path(sys.executable)} -c "import sys; sys.exit(0)"')
        self.addCleanup(self._restore)

    def _restore(self):
        apply_door.GATES_PATH = self._old[0]
        os.environ.clear()
        os.environ.update(self._old[1])

    def run_main(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = apply_door.main(list(argv))
        return code, out.getvalue()

    def test_dry_run_through_main_exits_0(self):
        self.assertEqual(self.run_main("--job", "j1", "--form-hash", HASH, "--dry-run")[0], 0)

    def test_kill_switch_in_jobpilot_home_refuses_with_exit_1_and_logs(self):
        (self.home / "state" / "apply-off.txt").write_text("")
        code, out = self.run_main("--job", "j1", "--form-hash", HASH)
        self.assertEqual(code, 1)
        self.assertIn("kill-switch", out)
        self.assertIn("|refused|kill-switch", (self.home / "logs" / "applications.log").read_text())

    def test_no_argument_can_move_the_state_folder(self):
        for flag in ("--state-dir", "--state", "--home"):
            self.assertEqual(self.run_main("--job", "j1", "--form-hash", HASH, flag, str(self.other))[0], 3)

    def test_only_the_jobpilot_home_variable_names_the_state_folder(self):
        # (other variable NAMES are ignored; the value of JOBPILOT_HOME itself is the trust boundary: see the next test)
        (self.other / "apply-off.txt").write_text("")
        for name in ("JOBPILOT_STATE", "JOBPILOT_STATE_DIR", "STATE_DIR"):
            os.environ[name] = str(self.other)
        self.assertEqual(self.run_main("--job", "j1", "--form-hash", HASH, "--dry-run")[0], 0)  # the kill switch there is ignored
        self.assertTrue((self.home / "logs" / "applications.log").exists())

    def test_trust_boundary_the_starting_environment_names_the_state_folder_once(self):
        # JOBPILOT_HOME is read once, from the environment of the process that starts the door. A caller that controls
        # that environment can point the door at an empty folder (no kill switch, no log, no ledger): the door cannot
        # defend against that, so whatever launches it must own the environment.
        (self.home / "state" / "apply-off.txt").write_text("")
        real, calls = apply_door.home_dir, []
        with mock.patch.object(apply_door, "home_dir", side_effect=lambda: calls.append(1) or real()):
            self.assertEqual(self.run_main("--job", "j1", "--form-hash", HASH, "--dry-run")[0], 1)
        self.assertEqual(len(calls), 1)  # one read per process, then the value is passed down
        os.environ["JOBPILOT_HOME"] = str(self.other)  # another starting environment: the kill switch above is not seen
        code, out = self.run_main("--list")
        self.assertEqual((code, out.strip()), (0, ""))
        self.assertTrue((self.other / "ledger.db").exists())

    def test_M4_main_loads_the_master_resume_and_the_validator_uses_it(self):
        fields = [{"label": "Last employer", "name": "emp", "type": "text", "required": True, "value": "Acme", "source": "resume"}]
        h = validator.form_hash(fields)
        conn = ledger.connect(self.home)
        ledger.add_job(conn, {"id": "r1", "company": "ExampleCo", "url": "https://jobs.lever.co/r1", "site": "lever", "score": 90,
                              "status": "filled", "form_hash": h})
        ledger.record_check(conn, "r1", "validator", h, "PASS")
        ledger.record_check(conn, "r1", "verifier", h, "PASS")
        conn.close()
        snap = self.home / "snap.json"
        snap.write_text(json.dumps(fields), encoding="utf-8")
        args = ("--job", "r1", "--form-hash", h, "--snapshot", str(snap), "--dry-run")
        self.assertEqual(self.run_main(*args)[0], 0)  # no resume file: unchecked, passes as before
        (self.home / "profile").mkdir()
        (self.home / "profile" / "resume.txt").write_text("Worked at Other", encoding="utf-8")
        code, out = self.run_main(*args)
        self.assertEqual(code, 1)
        self.assertIn("validator-fail", out)
        (self.home / "profile" / "resume.txt").write_text("Worked at Acme", encoding="utf-8")
        self.assertEqual(self.run_main(*args)[0], 0)

    def test_C_main_reads_the_snapshot_and_refuses_a_changed_form_a_bad_file_and_a_big_one(self):
        snap = self.home / "snap.json"
        snap.write_text(json.dumps({"fields": FIELDS}), encoding="utf-8")
        (self.home / "profile").mkdir()
        (self.home / "profile" / "answers.yaml").write_text("contact:\n  first: Jane\n", encoding="utf-8")
        self.assertEqual(self.run_main("--job", "j1", "--form-hash", HASH, "--snapshot", str(snap), "--dry-run")[0], 0)
        snap.write_text(json.dumps({"fields": FIELDS + [{"label": "New", "name": "n", "type": "text", "required": False, "value": ""}]}), encoding="utf-8")
        code, out = self.run_main("--job", "j1", "--form-hash", HASH, "--snapshot", str(snap), "--dry-run")
        self.assertEqual(code, 1)
        self.assertIn("form-changed", out)
        for bad in ("[1, 2]", '{"fields": "x"}', '{"nope": []}', "not json", '{"fields": [{"label": "a"}, 3]}'):
            snap.write_text(bad, encoding="utf-8")
            self.assertEqual(self.run_main("--job", "j1", "--form-hash", HASH, "--snapshot", str(snap), "--dry-run")[0], 3, bad)
        snap.write_text(json.dumps({"fields": [], "pad": "x" * 1_100_000}), encoding="utf-8")
        self.assertEqual(self.run_main("--job", "j1", "--form-hash", HASH, "--snapshot", str(snap), "--dry-run")[0], 3)

    def test_M8_a_bad_job_id_is_a_usage_error_before_anything_else(self):
        conn = ledger.connect(self.home)
        ledger.add_job(conn, {"id": "-x", "company": "ExampleCo", "url": "https://jobs.lever.co/x", "site": "lever", "score": 90,
                              "status": "filled", "form_hash": HASH})
        conn.close()
        apply_door.GATES_PATH.write_text("{not json", encoding="utf-8")  # even a broken gates file does not come first
        for bad in ("-x", "-", ".x", "a b", "a;b", "a|b", "x" + chr(10) + "y"):
            code, out = self.run_main(f"--job={bad}", "--form-hash", HASH, "--dry-run")
            self.assertEqual(code, 3, repr(bad))
        self.assertFalse((self.home / "logs" / "applications.log").exists())

    def test_M8_a_bad_form_hash_is_refused_and_nothing_changes(self):
        for bad in ("--evil", "ABCDEF12", "abc", "g" * 8, "a" * 65, "0" * 64 + chr(10) + "x"):
            for extra in ((), ("--dry-run",)):
                code, out = self.run_main("--job", "j1", f"--form-hash={bad}", *extra)
                self.assertEqual(code, 1, repr(bad))
                self.assertIn("bad-form-hash", out)
        conn = ledger.connect(self.home)
        self.assertEqual(conn.execute("SELECT status FROM jobs WHERE id='j1'").fetchone()[0], "filled")
        conn.close()

    def test_M1f_a_sqlite_error_is_an_error_line_and_exit_3_not_a_traceback(self):
        with mock.patch.object(apply_door, "submit_one", side_effect=sqlite3.OperationalError("database is locked")):
            code, out = self.run_main("--job", "j1", "--form-hash", HASH)
        self.assertEqual(code, 3)
        self.assertIn("ERROR", out)

    def test_H5_a_gates_file_with_enabled_as_a_string_is_refused_not_read_as_true(self):
        bad = copy.deepcopy(GATES)
        bad["autoSubmit"]["enabled"] = "false"
        apply_door.GATES_PATH.write_text(json.dumps(bad), encoding="utf-8")
        code, out = self.run_main("--job", "j1", "--form-hash", HASH)
        self.assertEqual(code, 1)
        self.assertIn("gates-invalid", out)

    def test_usage_errors_exit_3(self):
        self.assertEqual(self.run_main()[0], 3)
        self.assertEqual(self.run_main("--job", "j1")[0], 3)
        self.assertEqual(self.run_main("--job", "nope", "--form-hash", HASH)[0], 3)

    def test_invalid_gates_fail_closed(self):
        apply_door.GATES_PATH.write_text("{not json", encoding="utf-8")
        code, out = self.run_main("--job", "j1", "--form-hash", HASH)
        self.assertEqual(code, 1)
        self.assertIn("gates-invalid", out)

    def test_list_mode(self):
        code, out = self.run_main("--list")
        self.assertEqual(code, 0)
        self.assertIn("READY j1", out)


if __name__ == "__main__":
    unittest.main()
