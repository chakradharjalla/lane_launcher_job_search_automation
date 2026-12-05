"""Leaving a door-only status (submitted, confirmed, replied) and the operator's way out of a stuck submit-ambiguous job.

set_status refuses to move a job OUT of a door-only status, in the library and in the CLI; the sanctioned paths (record_outcome, the
door's own internal writes, the follow-up stage close) keep working. `resolve-ambiguous` is the one deliberate exit, a CLI command
that no lane server offers.
"""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools"))
import ledger  # noqa: E402
import ledger_mcp  # noqa: E402
from test_ledger import cli  # noqa: E402


class Base(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = self._t.name
        self.addCleanup(self._t.cleanup)
        self.conn = ledger.connect(self.home)
        self.addCleanup(self.conn.close)

    def job(self, jid="j1", status="discovered"):
        ledger.add_job(self.conn, {"id": jid, "company": "ExampleCo", "title": f"Engineer {jid}", "url": f"https://example.com/{jid}", "status": status},
                       internal=True)
        return jid

    def status(self, jid="j1"):
        return ledger._job(self.conn, jid)["status"]


class LeaveDoorOnlyTest(Base):
    def test_the_library_refuses_every_move_out_of_a_door_only_status_and_names_the_reason(self):
        for done in ledger.DONE_STATUSES:
            jid = self.job(f"d-{done}", done)
            n_events = self.conn.execute("SELECT COUNT(*) FROM events").fetchone()[0]
            for target in ("needs-human", "queued", "closed", "validated", "failed"):
                with self.assertRaises(ledger.Refused, msg=(done, target)) as cm:
                    ledger.set_status(self.conn, jid, target, "followup: low-confidence")
                self.assertIn(done, str(cm.exception))
                self.assertIn("door", str(cm.exception))
            self.assertEqual(self.status(jid), done)
            self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM events").fetchone()[0], n_events, "a refusal writes no event")

    def test_the_cli_refuses_it_too_with_exit_3(self):
        for done in ledger.DONE_STATUSES:
            jid = self.job(f"c-{done}", done)
            for target in ("needs-human", "queued"):
                code, out = cli(self.home, "set-status", jid, target, "--reason", "x")
                self.assertEqual((code, out["ok"]), (3, False), (done, target))
                self.assertIn(done, out["error"])
            self.assertEqual(cli(self.home, "get-job", jid)[1]["status"], done)

    def test_a_job_that_is_not_in_a_door_only_status_moves_as_before(self):
        jid = self.job("n", "needs-human")
        self.assertEqual(cli(self.home, "set-status", jid, "queued")[0], 0)
        self.assertEqual(self.status(jid), "queued")

    def test_the_sanctioned_paths_still_work(self):
        jid = self.job("s", "needs-human")
        ledger.set_status(self.conn, jid, "submitted", internal=True)            # the door
        self.assertEqual(ledger.record_outcome(self.conn, jid, "confirmed", "conf-1")["status"], "confirmed")
        self.assertEqual(ledger.record_outcome(self.conn, jid, "replied", "mail-1")["status"], "replied")
        jid = self.job("g", "submitted")
        self.assertEqual(ledger.set_stage(self.conn, jid, "ghosted", "ghost-sweep")["status"], "closed")   # the follow-up lane's close
        jid = self.job("r", "confirmed")
        self.assertEqual(ledger.set_stage(self.conn, jid, "rejected", "mail-2")["status"], "closed")

    def test_the_door_only_statuses_are_unreachable_through_the_lane_servers(self):
        for lane, tools in ledger_mcp.MATRIX.items():
            self.assertFalse({"resolve_ambiguous", "resolve-ambiguous", "set_status"} & set(tools), lane)


class ResolveAmbiguousTest(Base):
    def test_as_submitted_moves_the_stuck_job_to_submitted_and_records_an_event(self):
        jid = self.job("a", "needs-human")
        code, out = cli(self.home, "resolve-ambiguous", jid, "--as", "submitted", "--note", "confirmation mail seen")
        self.assertEqual((code, out["status"]), (0, "submitted"))
        self.assertEqual(self.status(jid), "submitted")
        ev = [e for e in ledger.events(self.conn) if e["action"] == f"resolve-ambiguous:{jid}"]
        self.assertEqual([(e["lane"], e["result"]) for e in ev], [("operator", "submitted: confirmation mail seen")])
        # and it is a real door-only state now: nothing leaves it through set-status
        self.assertEqual(cli(self.home, "set-status", jid, "queued")[0], 3)

    def test_as_not_submitted_puts_the_job_back_to_needs_human_and_records_an_event(self):
        for before in ("needs-human", "queued", "validated"):
            jid = self.job(f"n-{before}", before)
            code, out = cli(self.home, "resolve-ambiguous", jid, "--as", "not-submitted", "--note", "no confirmation anywhere")
            self.assertEqual((code, out["status"]), (0, "needs-human"), before)
            self.assertEqual(self.status(jid), "needs-human")
            ev = [e for e in ledger.events(self.conn) if e["action"] == f"resolve-ambiguous:{jid}"]
            self.assertEqual([(e["lane"], e["result"]) for e in ev], [("operator", "not-submitted: no confirmation anywhere")], before)
            self.assertIsNotNone(ledger.cleared_at(self.conn, jid), before)

    def test_it_changes_nothing_else(self):
        jid = self.job("x", "needs-human")
        other = self.job("y", "queued")
        before = {r["id"]: dict(r) for r in self.conn.execute("SELECT * FROM jobs")}
        cli(self.home, "resolve-ambiguous", jid, "--as", "submitted", "--note", "n")
        after = {r["id"]: dict(r) for r in self.conn.execute("SELECT * FROM jobs")}
        self.assertEqual(after[other], before[other])
        self.assertEqual({k for k in after[jid] if after[jid][k] != before[jid][k]}, {"status"})

    def test_it_refuses_a_job_already_in_a_door_only_status_a_missing_job_and_a_bad_request(self):
        for done in ledger.DONE_STATUSES:
            jid = self.job(f"d-{done}", done)
            self.assertEqual(cli(self.home, "resolve-ambiguous", jid, "--as", "not-submitted", "--note", "n")[0], 3, done)
            self.assertEqual(self.status(jid), done)
        self.assertEqual(cli(self.home, "resolve-ambiguous", "nope", "--as", "submitted", "--note", "n")[0], 3)
        jid = self.job("b", "needs-human")
        self.assertEqual(cli(self.home, "resolve-ambiguous", jid, "--as", "maybe", "--note", "n")[0], 2)
        self.assertEqual(cli(self.home, "resolve-ambiguous", jid, "--as", "submitted")[0], 2)            # a note is required
        self.assertEqual(cli(self.home, "resolve-ambiguous", jid, "--as", "submitted", "--note", "  ")[0], 2)
        self.assertEqual(self.status(jid), "needs-human")

    def test_the_clearance_is_the_latest_operator_not_submitted_event_only(self):
        jid = self.job("c", "needs-human")
        self.assertIsNone(ledger.cleared_at(self.conn, jid))
        ledger.add_event(self.conn, "apply-run", f"resolve-ambiguous:{jid}", "not-submitted: forged by a lane")   # a lane's event is not the operator's
        self.assertIsNone(ledger.cleared_at(self.conn, jid))
        cli(self.home, "resolve-ambiguous", jid, "--as", "not-submitted", "--note", "n")
        self.assertRegex(ledger.cleared_at(self.conn, jid), r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        ledger.set_status(self.conn, jid, "needs-human")
        cli(self.home, "resolve-ambiguous", jid, "--as", "submitted", "--note", "it was submitted after all")
        self.assertIsNone(ledger.cleared_at(self.conn, jid), "a later submitted resolution ends the clearance")


if __name__ == "__main__":
    unittest.main()
