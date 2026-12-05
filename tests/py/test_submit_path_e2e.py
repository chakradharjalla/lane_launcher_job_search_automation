"""The re-queue scenario end to end in a temp ledger: door -> follow-up park -> owner re-queue -> lane re-validate -> door again.

A fake submitter counts its clicks. Nothing here may click twice for one posting, and the operator's resolve-ambiguous is the one
deliberate way to let a stuck job try again.
"""
import copy
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine")
sys.path.insert(0, os.path.join(ROOT, "tools"))
sys.path.insert(0, os.path.join(ROOT, "door"))
import apply_door  # noqa: E402
import followup_state  # noqa: E402
import ledger  # noqa: E402
from test_apply_door import GATES, HASH, cmd_path, unlock  # noqa: E402
from test_ledger import cli  # noqa: E402


class SubmitPathTest(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = Path(self._t.name)
        self.addCleanup(self._t.cleanup)
        self.addCleanup(unlock, self._t.name)
        self.conn = ledger.connect(self.home)
        self.addCleanup(self.conn.close)
        self.gates = copy.deepcopy(GATES)
        self.gates["caps"]["perCompanyPerWeek"] = 5   # a started submit counts toward the caps even after the operator says not-submitted
        self.clicks = self.home / "clicks.txt"
        self.verdict = self.home / "verdict.txt"          # the exit code the fake submitter returns
        script = self.home / "submitter.py"
        script.write_text(f"import sys\nopen({str(self.clicks)!r}, 'a').write('x')\nsys.exit(int(open({str(self.verdict)!r}).read()))\n", encoding="utf-8")
        (self.home / "state").mkdir()
        (self.home / "state" / "submitter.txt").write_text(f"{cmd_path(Path(sys.executable).as_posix())} {cmd_path(script)}")
        self.verdict.write_text("0")
        ledger.add_job(self.conn, {"id": "j1", "company": "ExampleCo", "title": "Engineer", "url": "https://boards.greenhouse.io/exampleco/j1",
                                   "site": "greenhouse", "score": 90, "status": "filled", "form_hash": HASH}, internal=True)
        ledger.add_application(self.conn, "j1")
        self.revalidate()

    def revalidate(self):
        """What validate_form does on a PASS (ledger_mcp.validate_form): record the check, the application row, the job status."""
        ledger.record_check(self.conn, "j1", "validator", HASH, "PASS")
        ledger.record_check(self.conn, "j1", "verifier", HASH, "PASS")
        ledger.set_app_status(self.conn, ledger.current_application(self.conn, "j1")["id"], "validated", form_hash=HASH)
        ledger.set_status(self.conn, "j1", "validated")

    def door(self):
        return apply_door.submit_one(self.home, self.gates, self.conn, "j1", HASH)

    def n_clicks(self):
        return len(self.clicks.read_text()) if self.clicks.exists() else 0

    def status(self):
        return ledger._job(self.conn, "j1")["status"]

    def test_submitted_job_parked_by_the_follow_up_lane_cannot_be_requeued_or_resubmitted(self):
        self.assertEqual(self.door()[0], 0)
        self.assertEqual((self.status(), self.n_clicks()), ("submitted", 1))
        out = followup_state.classify_and_apply(self.conn, "j1", "unclear mail", "msg-1")      # the stub classifier: every message is parked
        self.assertEqual((out["ok"], out["parked"]), (False, True))
        self.assertEqual(self.status(), "submitted")                                          # an event, not a status
        self.assertTrue([e for e in ledger.events(self.conn) if e["action"] == "park-kept:j1"])
        code, res = cli(str(self.home), "set-status", "j1", "queued")                          # the owner's re-queue is refused
        self.assertEqual((code, res["ok"]), (3, False))
        self.assertEqual(self.status(), "submitted")
        code, line = self.door()
        self.assertEqual(code, 1)
        self.assertIn("already-submitted", line)
        self.assertEqual(self.n_clicks(), 1)

    def test_a_job_an_older_build_already_moved_and_rewrote_is_still_not_submitted_twice(self):
        self.assertEqual(self.door()[0], 0)
        self.conn.execute("UPDATE jobs SET status='needs-human' WHERE id='j1'")   # what the unguarded park did
        self.conn.execute("UPDATE jobs SET status='queued' WHERE id='j1'")        # the owner re-queued it
        self.conn.commit()
        self.revalidate()                                                          # validate_form wrote the application back to validated
        self.assertEqual(ledger.current_application(self.conn, "j1")["status"], "validated")
        self.assertEqual(apply_door.queue_lines(self.home, self.gates, self.conn, only_ready=True), [])
        code, line = self.door()
        self.assertEqual(code, 1)
        self.assertIn("already-submitted", line)
        self.assertEqual(self.n_clicks(), 1)

    def test_submit_ambiguous_then_requeue_does_not_click_again_until_the_operator_says_not_submitted(self):
        self.verdict.write_text("1")
        code, line = self.door()
        self.assertEqual((code, line.split()[0]), (1, "NEEDS-HUMAN"))
        self.assertEqual((self.status(), self.n_clicks()), ("needs-human", 1))
        ledger.set_status(self.conn, "j1", "queued")                              # the owner re-queues; the lane validates again
        self.revalidate()
        self.verdict.write_text("0")
        self.assertIn("already-submitted", self.door()[1])
        self.assertEqual(self.n_clicks(), 1)
        ledger.set_status(self.conn, "j1", "needs-human", "owner looked")
        code, res = cli(str(self.home), "resolve-ambiguous", "j1", "--as", "not-submitted", "--note", "nothing in the employer portal")
        self.assertEqual((code, res["status"]), (0, "needs-human"))
        ledger.set_status(self.conn, "j1", "queued")
        self.revalidate()
        code, line = self.door()
        self.assertEqual((code, line.split()[0]), (0, "SUBMITTED"), line)
        self.assertEqual(self.n_clicks(), 2)
        self.assertEqual(self.status(), "submitted")
        self.assertIn("already-submitted", self.door()[1])                         # and once it is submitted that is final
        self.assertEqual(self.n_clicks(), 2)

    def test_resolve_as_submitted_ends_the_matter(self):
        self.verdict.write_text("1")
        self.door()
        self.assertEqual(cli(str(self.home), "resolve-ambiguous", "j1", "--as", "submitted", "--note", "confirmation mail arrived")[0], 0)
        self.assertEqual(self.status(), "submitted")
        self.assertEqual(cli(str(self.home), "set-status", "j1", "queued")[0], 3)
        self.assertEqual(ledger.record_outcome(self.conn, "j1", "confirmed", "conf-1")["status"], "confirmed")


if __name__ == "__main__":
    unittest.main()
