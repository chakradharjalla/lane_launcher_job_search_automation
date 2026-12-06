"""The AIHawk submitter: AIHawk (the required apply engine, issue #22) behind the door's submitter contract.

AIHawk itself is not imported here: a fake runner stands in for it, so this proves the contract (what is checked before AIHawk is
called, how its outcome becomes an exit code, one attempt and a receipt every time), not a live send. Run:
  python -I -m unittest discover -s tests/py -p "test_aihawk_submitter.py"
"""
import copy
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2] / "engine"
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "submitter"))
sys.path.insert(0, str(ROOT / "aihawk_bridge"))
sys.path.insert(0, str(ROOT / "door"))
import apply_door  # noqa: E402
import ledger  # noqa: E402
import aihawk_submitter as ah  # noqa: E402
from test_apply_door import GATES, HASH as DOOR_HASH, cmd_path, unlock  # noqa: E402

URL = "https://job-boards.greenhouse.io/acme/jobs/123"
HASH = "ab12cd34ef56"


class FakeRunner:
    def __init__(self, outcome=None, error=None):
        self.outcome, self.error, self.calls = outcome, error, []

    def __call__(self, job, dry_run):
        self.calls.append((job, dry_run, os.environ.get("AIHAWK_DRY_RUN")))
        if self.error:
            raise self.error
        return self.outcome


def outcome(status, reason="", summary="done", url=""):
    return {"status": status, "reason": reason, "summary": summary, "final_url": url}


class AihawkSubmitterTest(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = Path(self._t.name)
        self.addCleanup(self._t.cleanup)
        self._env = os.environ.pop("AIHAWK_DRY_RUN", None)
        self.addCleanup(lambda: os.environ.pop("AIHAWK_DRY_RUN", None) if self._env is None else os.environ.__setitem__("AIHAWK_DRY_RUN", self._env))
        self.conn = ledger.connect(self.home)
        self.addCleanup(self.conn.close)
        ledger.add_job(self.conn, {"id": "j1", "company": "Acme", "title": "Engineer", "url": URL, "site": "greenhouse",
                                   "location": "Remote (US)", "status": "filled", "form_hash": HASH}, internal=True)
        ledger.add_application(self.conn, "j1")
        self.app = ledger.current_application(self.conn, "j1")
        ledger.set_app_status(self.conn, self.app["id"], "validated", form_hash=HASH)
        ledger.record_check(self.conn, "j1", "validator", HASH, "PASS")

    def door_marked(self):
        """What the door does before it runs the submitter."""
        ledger.set_status(self.conn, "j1", "needs-human", "submit started")

    def live(self, runner, job="j1", hash_=HASH):
        return ah.attempt(self.home, job, hash_, runner=runner, conn=self.conn)

    def receipt(self):
        files = sorted((self.home / "receipts").rglob("receipt.json"))
        self.assertTrue(files, "no receipt was written")
        return json.loads(files[-1].read_text(encoding="utf-8"))

    # ---- the pure parts
    def test_the_ledger_row_becomes_an_aihawk_job_addressed_by_its_url(self):
        row = self.conn.execute("SELECT * FROM jobs WHERE id='j1'").fetchone()
        job = ah.aihawk_job(row)
        self.assertEqual((job["id"], job["url"], job["apply_url"], job["company"], job["title"], job["location"], job["description"]),
                         (URL, URL, URL, "Acme", "Engineer", "Remote (US)", ""))

    def test_a_job_without_an_https_url_is_not_handed_to_aihawk(self):
        for bad in ("", "http://boards.greenhouse.io/a/1", "https://user" + chr(64) + "boards.greenhouse.io/a/1", "javascript:alert(1)"):
            with self.assertRaises(ah.Refused, msg=bad):
                ah.aihawk_job({"url": bad, "company": "A", "title": "T", "location": ""})

    def test_only_a_confirmed_send_is_exit_zero(self):
        table = {"submitted": (0, "submitted"), "unconfirmed": (1, "ambiguous"), "failed": (1, "ambiguous"),
                 "blocked": (1, "refused"), "refused": (1, "refused"), "something-new": (1, "ambiguous")}
        for status, want in table.items():
            self.assertEqual(ah.result_of(outcome(status), dry_run=False)[:2], want, status)

    def test_a_dry_run_is_exit_zero_only_when_the_form_was_filled_and_nothing_was_sent(self):
        self.assertEqual(ah.result_of(outcome("blocked", "dry_run"), dry_run=True)[:2], (0, "dry-run"))
        self.assertEqual(ah.result_of(outcome("blocked", "captcha"), dry_run=True)[:2], (1, "refused"))
        self.assertEqual(ah.result_of(outcome("submitted"), dry_run=True)[:2], (1, "ambiguous"))   # a dry run must never send: say so loudly
        self.assertEqual(ah.result_of(outcome("blocked", "dry_run"), dry_run=False)[:2], (1, "refused"))   # the door path must never dry-run silently

    def test_a_dry_run_counts_as_filled_only_when_the_trace_shows_a_field_entered(self):
        # The 2026-12-05 false pass: the page closed after a slow model answer, every tool failed, finish_form still said "ready".
        header = "[     0s] == GitLab: Backend Engineer at https://job-boards.greenhouse.io/gitlab/jobs/1 (dry run)\n"
        earlier = header + '[    5s] -> browser_type {"selector": "#first_name", "text": "A"}\n[    5s] <- typed into #first_name\n'
        failed = (header + '[   53s] -> browser_snapshot {}\n[   53s] <- {"title": "x"}\n'
                  '[  183s] -> browser_upload_files {"selector": "b", "paths": ["c"]}\n[  183s] <- ERROR Error executing tool browser_upload_files: this browser has no page open\n'
                  '[  834s] == finish_form: {"status": "ready"}\n')
        filled = (header + '[    5s] -> browser_type {"selector": "#first_name", "text": "A"}\n[    5s] <- typed into #first_name\n'
                  '[    9s] -> browser_select_option {"selector": "#c", "value": "US"}\n[    9s] <- ERROR no such option\n'
                  '[   12s] -> browser_upload_files {"selector": "b", "paths": ["c"]}\n[   12s] <- uploaded 1 file\n')
        self.assertEqual(ah.fields_entered(failed), 0)
        self.assertEqual(ah.fields_entered(earlier + failed), 0)   # only the last run's block counts: an earlier run's typing is not this run's
        self.assertEqual(ah.fields_entered(filled), 2)   # the failed select is not counted
        self.assertEqual(ah.fields_entered(""), 0)

    def test_a_model_override_must_be_a_local_http_address(self):
        ok = ("http://127.0.0.1:11434/v1", "http://localhost:11434/v1")
        for base in ok:
            self.assertEqual(ah.local_model_base({"AIHAWK_MODEL_BASE_URL": base}), base)
        self.assertIsNone(ah.local_model_base({}))
        self.assertIsNone(ah.local_model_base({"AIHAWK_MODEL_BASE_URL": "  "}))
        for bad in ("https://api.orcarouter.ai/v1", "http://192.168.1.5:11434/v1", "http://localhost.evil.example/v1",
                    "http://x" + chr(64) + "127.0.0.1/v1", "https://127.0.0.1/v1", "file:///x", "127.0.0.1:11434"):
            with self.assertRaises(ah.Refused, msg=bad):
                ah.local_model_base({"AIHAWK_MODEL_BASE_URL": bad})

    def test_the_no_key_refusal_names_every_model_route_for_claude_and_opencode_users(self):
        for route in ("ORCAROUTER_API_KEY", ah.MODEL_URL_ENV, "opencode_shim.py"):
            self.assertIn(route, ah.NO_MODEL_ROUTE)

    def test_aihawk_prerequisites_are_named_before_a_browser_is_opened(self):
        w = self.home / "aihawk-home"
        self.assertEqual(ah.missing_for_aihawk(w)[0], "no-resume")
        w.mkdir()
        (w / "cv.md").write_text("cv", encoding="utf-8")
        self.assertEqual(ah.missing_for_aihawk(w)[0], "no-cv-file")   # #24: the upload file AIHawk keeps beside its data
        (w / "data" / "cvs").mkdir(parents=True)
        (w / "data" / "cvs" / "cv-name.txt").write_text("x", encoding="utf-8")   # only the original-cv.* file counts
        self.assertEqual(ah.missing_for_aihawk(w)[0], "no-cv-file")
        (w / "data" / "cvs" / "original-cv.pdf").write_bytes(b"%PDF")
        self.assertIsNone(ah.missing_for_aihawk(w))

    # ---- the live path (what the door calls)
    def test_a_door_started_job_is_sent_once_and_the_receipt_says_so(self):
        self.door_marked()
        runner = FakeRunner(outcome("submitted", summary="Application received", url="https://job-boards.greenhouse.io/acme/jobs/123/thanks"))
        code, receipt = self.live(runner)
        self.assertEqual((code, receipt["status"], receipt["submitter"]), (0, "submitted", "aihawk/1.0"))
        self.assertEqual(len(runner.calls), 1)
        job, dry, env = runner.calls[0]
        self.assertEqual((job["url"], dry, env), (URL, False, None))
        saved = self.receipt()
        self.assertEqual((saved["job_id"], saved["form_hash"], saved["status"]), ("j1", HASH, "submitted"))
        self.assertTrue((self.home / "logs" / "submitter.log").is_file())

    def test_an_unconfirmed_send_is_ambiguous_and_never_retried(self):
        self.door_marked()
        runner = FakeRunner(outcome("unconfirmed", "no-confirmation"))
        code, receipt = self.live(runner)
        self.assertEqual((code, receipt["status"], len(runner.calls)), (1, "ambiguous", 1))

    def test_aihawk_raising_is_ambiguous_with_one_call_and_a_receipt(self):
        self.door_marked()
        runner = FakeRunner(error=RuntimeError("browser died"))
        code, receipt = self.live(runner)
        self.assertEqual((code, receipt["status"], len(runner.calls)), (1, "ambiguous", 1))
        self.assertIn("RuntimeError", receipt["reason"])
        self.assertNotIn("browser died", json.dumps(receipt))   # an exception text can carry page or form content

    def test_nothing_reaches_aihawk_when_a_check_says_no(self):
        for name, setup in {
            "kill switch": lambda: (self.home / "state").mkdir(exist_ok=True) or (self.home / "state" / "apply-off.txt").write_text("x"),
            "engine switch": lambda: (self.home / "state").mkdir(exist_ok=True) or (self.home / "state" / "engine-off.txt").write_text("x"),
            "dry-run variable set": lambda: os.environ.__setitem__("AIHAWK_DRY_RUN", "1"),
            "parked after a failed attempt": lambda: ledger.set_app_status(self.conn, self.app["id"], "needs-human", needs_human_reason="x"),
            "already submitted": lambda: ledger.set_status(self.conn, "j1", "submitted", internal=True),
        }.items():
            with self.subTest(name):
                self.door_marked() if name != "already submitted" else None
                setup()
                runner = FakeRunner(outcome("submitted"))
                code, receipt = self.live(runner)
                self.assertEqual((code, receipt["status"], len(runner.calls)), (1, "refused", 0))
                (self.home / "state" / "apply-off.txt").unlink(missing_ok=True)
                (self.home / "state" / "engine-off.txt").unlink(missing_ok=True)
                os.environ.pop("AIHAWK_DRY_RUN", None)
                ledger.set_app_status(self.conn, self.app["id"], "validated", form_hash=HASH)
                ledger.set_status(self.conn, "j1", "filled", internal=True)

    def test_a_hash_the_ledger_did_not_validate_never_reaches_aihawk(self):
        self.door_marked()
        for wrong in ("deadbeef00", HASH[:-1] + "0"):
            runner = FakeRunner(outcome("submitted"))
            code, receipt = self.live(runner, hash_=wrong)
            self.assertEqual((code, receipt["status"], len(runner.calls)), (1, "refused", 0), wrong)
        ledger.record_check(self.conn, "j1", "validator", HASH, "FAIL")   # a FAIL clears the pass: the right hash alone is not enough
        runner = FakeRunner(outcome("submitted"))
        self.assertEqual((self.live(runner)[0], len(runner.calls)), (1, 0))

    def test_a_host_outside_the_ats_allowlist_never_reaches_aihawk_even_for_a_dry_run(self):
        self.conn.execute("UPDATE jobs SET url='https://careers.example.org/jobs/1' WHERE id='j1'")
        self.door_marked()
        for dry in (False, True):
            runner = FakeRunner(outcome("blocked", "dry_run"))
            code, receipt = ah.attempt(self.home, "j1", HASH, dry_run=dry, runner=runner, conn=self.conn)
            self.assertEqual((code, receipt["status"], len(runner.calls)), (1, "refused", 0), dry)

    def test_a_company_hosted_greenhouse_link_is_filled_on_the_greenhouse_embed_form(self):
        # The board's API links the company page; the form is Greenhouse's. A dry run must reach the embed form, not be refused.
        job = ah.aihawk_job({"id": "greenhouse:coinbase:8144836", "company": "Coinbase", "title": "Staff Data Engineer",
                             "location": "Remote - USA", "url": "https://www.coinbase.com/careers/positions/8144836?gh_jid=8144836"})
        embed = "https://job-boards.greenhouse.io/embed/job_app?for=coinbase&token=8144836"
        self.assertEqual((job["id"], job["url"], job["apply_url"]), (embed, embed, embed))

    def test_a_job_that_is_not_in_the_ledger_or_has_no_ledger_is_refused(self):
        runner = FakeRunner(outcome("submitted"))
        self.assertEqual(self.live(runner, job="nope")[0], 1)
        self.assertEqual(ah.attempt(self.home, "j1", HASH, runner=runner, conn=None)[0], 1)   # live needs the ledger cross-check
        self.assertEqual(runner.calls, [])

    def test_bad_ids_and_hashes_are_usage_errors_with_no_receipt(self):
        runner = FakeRunner(outcome("submitted"))
        for job, hash_ in (("bad id!", HASH), ("j1", "NOT-HEX"), ("", HASH)):
            self.assertEqual(ah.attempt(self.home, job, hash_, runner=runner, conn=self.conn), (2, None))
        self.assertFalse((self.home / "receipts").exists())

    # ---- the dry run (a person's command, never the door's)
    def test_a_dry_run_sets_the_variable_only_around_the_call_and_changes_nothing_in_the_ledger(self):
        runner = FakeRunner(outcome("blocked", "dry_run", "filled, send control found, nothing sent"))
        code, receipt = ah.attempt(self.home, "j1", "", dry_run=True, runner=runner, conn=self.conn)
        self.assertEqual((code, receipt["status"]), (0, "dry-run"))
        self.assertEqual(runner.calls[0][1:], (True, "1"))
        self.assertNotIn("AIHAWK_DRY_RUN", os.environ)
        self.assertEqual(self.conn.execute("SELECT status FROM jobs WHERE id='j1'").fetchone()[0], "filled")

    def test_a_dry_run_refuses_a_job_that_was_already_sent(self):
        ledger.set_status(self.conn, "j1", "submitted", internal=True)
        runner = FakeRunner(outcome("blocked", "dry_run"))
        code, receipt = ah.attempt(self.home, "j1", "", dry_run=True, runner=runner, conn=self.conn)
        self.assertEqual((code, receipt["status"], len(runner.calls)), (1, "refused", 0))

    # ---- the command line
    def test_the_door_calling_convention_and_the_dry_run_flag_both_parse(self):
        self.door_marked()
        runner = FakeRunner(outcome("submitted"))
        self.assertEqual(ah.main(["--", "j1", HASH], runner=runner, home=self.home), 0)
        self.assertEqual(ah.main(["--dry-run", "--", "j1"], runner=FakeRunner(outcome("blocked", "dry_run")), home=self.home), 0)
        self.assertEqual(ah.main(["--", "j1"], runner=runner, home=self.home), 2)   # live needs the pinned hash


class AihawkThroughTheDoorTest(unittest.TestCase):
    """The real door runs the real bridge as a subprocess, as state/submitter.txt would. `aihawk` is not installed where this runs, so the
    bridge cannot reach the engine: the whole chain has to fail closed (needs-human, a receipt, never a retry) and never report a send."""

    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = Path(self._t.name)
        self.addCleanup(self._t.cleanup)
        self.addCleanup(unlock, self._t.name)
        self.conn = ledger.connect(self.home)
        self.addCleanup(self.conn.close)
        (self.home / "state").mkdir()
        script = Path(ah.__file__).resolve()
        (self.home / "state" / "submitter.txt").write_text(f"{cmd_path(Path(sys.executable).as_posix())} {cmd_path(script)}")
        ledger.add_job(self.conn, {"id": "j1", "company": "ExampleCo", "title": "Engineer", "url": URL, "site": "greenhouse", "score": 90,
                                   "status": "filled", "form_hash": DOOR_HASH}, internal=True)
        ledger.add_application(self.conn, "j1")
        ledger.record_check(self.conn, "j1", "validator", DOOR_HASH, "PASS")
        ledger.record_check(self.conn, "j1", "verifier", DOOR_HASH, "PASS")
        ledger.set_app_status(self.conn, ledger.current_application(self.conn, "j1")["id"], "validated", form_hash=DOOR_HASH)
        ledger.set_status(self.conn, "j1", "validated")

    def test_without_the_engine_the_door_ends_needs_human_with_a_receipt_and_no_second_try(self):
        env = {"JOBPILOT_HOME": str(self.home)}
        with mock.patch.dict(os.environ, env):
            os.environ.pop("AIHAWK_DRY_RUN", None)
            code, line = apply_door.submit_one(self.home, copy.deepcopy(GATES), self.conn, "j1", DOOR_HASH)
        self.assertEqual(code, 1, line)
        self.assertIn("NEEDS-HUMAN", line)
        self.assertEqual(self.conn.execute("SELECT status FROM jobs WHERE id='j1'").fetchone()[0], "needs-human")
        files = sorted((self.home / "receipts").rglob("receipt.json"))
        self.assertEqual(len(files), 1, "the bridge must have run once and written its receipt")
        receipt = json.loads(files[0].read_text(encoding="utf-8"))
        self.assertEqual((receipt["submitter"], receipt["status"]), ("aihawk/1.0", "ambiguous"))
        self.assertEqual(receipt["reason"], "ModuleNotFoundError")   # not "refused": the #23 gate let the door's own marker through
        with mock.patch.dict(os.environ, env):
            code2, line2 = apply_door.submit_one(self.home, copy.deepcopy(GATES), self.conn, "j1", DOOR_HASH)
        self.assertEqual(code2, 1)
        self.assertEqual(len(list((self.home / "receipts").rglob("receipt.json"))), 1, "a parked job is never sent to the engine again")


class SitePluginTest(unittest.TestCase):
    """Job Pilot's own Greenhouse note replaces AIHawk's bundled one (a file in <workspace>/plugins wins). Two dry runs on 2026-12-06
    (SoFi, Coinbase) typed a country and a city into the form's React-select lists and never chose an option."""

    def test_the_note_is_copied_into_the_workspace_and_nothing_else_there_is_touched(self):
        with tempfile.TemporaryDirectory() as d:
            ws = Path(d)
            (ws / "cv.md").write_text("keep", encoding="utf-8")
            ah.install_plugins(ws)
            ah.install_plugins(ws)   # every run copies again: the repo's text is the text in force
            got = ws / "plugins" / "greenhouse.md"
            self.assertEqual(got.read_text(encoding="utf-8"), (ah.PLUGINS_DIR / "greenhouse.md").read_text(encoding="utf-8"))
            self.assertEqual((ws / "cv.md").read_text(encoding="utf-8"), "keep")

    def test_the_note_has_the_front_matter_aihawk_requires_and_the_option_steps(self):
        text = (ah.PLUGINS_DIR / "greenhouse.md").read_text(encoding="utf-8")
        head = text.split("---")[1]
        self.assertIn("name: greenhouse", head)
        self.assertIn("hosts: [greenhouse.io]", head)
        self.assertIn("#react-select-<field id>-option-0", text)
        self.assertIn("Never click `#react-select-<field id>-listbox`", text)
        self.assertIn("1 result available for search term", text, "Reddit 2026-12-06: five retypes of Yes/No, never Enter")
        self.assertIn("[id='430']", text, "a digit-first id is not a valid #selector")
        self.assertIn("button[type='submit']", text, "the bundled text this one replaces must survive in it")


if __name__ == "__main__":
    unittest.main()
