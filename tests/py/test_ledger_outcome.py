"""record-outcome: the one sanctioned path from submitted to confirmed to replied (a deterministic watcher, never a lane)."""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools"))
import ledger  # noqa: E402
from test_ledger import cli  # noqa: E402


class OutcomeTest(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = self._t.name
        self.addCleanup(self._t.cleanup)
        conn = ledger.connect(self.home)
        ledger.add_job(conn, {"id": "j1", "company": "ExampleCo", "title": "Engineer", "url": "https://example.com/j1"})
        ledger.set_status(conn, "j1", "submitted", internal=True)   # what the door does
        conn.close()

    def status(self):
        return cli(self.home, "get-job", "j1")[1]["status"]

    def test_submitted_to_confirmed_then_replied(self):
        self.assertEqual(cli(self.home, "record-outcome", "j1", "--outcome", "confirmed", "--ref", "conf-1")[0], 0)
        self.assertEqual(self.status(), "confirmed")
        self.assertEqual(cli(self.home, "record-outcome", "j1", "--outcome", "replied", "--ref", "mail-9")[0], 0)
        self.assertEqual(self.status(), "replied")

    def test_a_job_that_was_never_submitted_cannot_be_confirmed(self):
        conn = ledger.connect(self.home)
        ledger.add_job(conn, {"id": "j2", "company": "OtherCo", "title": "Analyst", "url": "https://example.com/j2"})
        conn.close()
        code, out = cli(self.home, "record-outcome", "j2", "--outcome", "confirmed", "--ref", "conf-2")
        self.assertEqual(code, 3)
        self.assertFalse(out["ok"])
        self.assertEqual(cli(self.home, "get-job", "j2")[1]["status"], "discovered")

    def test_replied_needs_a_submitted_or_confirmed_job_and_an_outcome_cannot_go_backwards(self):
        cli(self.home, "record-outcome", "j1", "--outcome", "replied", "--ref", "mail-1")
        self.assertEqual(self.status(), "replied")
        self.assertEqual(cli(self.home, "record-outcome", "j1", "--outcome", "confirmed", "--ref", "conf-1")[0], 3)
        self.assertEqual(self.status(), "replied")

    def test_a_reference_is_required_and_only_two_outcomes_exist(self):
        self.assertEqual(cli(self.home, "record-outcome", "j1", "--outcome", "confirmed", "--ref", " ")[0], 3)
        self.assertEqual(cli(self.home, "record-outcome", "j1", "--outcome", "submitted", "--ref", "x")[0], 2)
        self.assertEqual(self.status(), "submitted")

    def test_the_reference_is_recorded_in_the_event_trail(self):
        cli(self.home, "record-outcome", "j1", "--outcome", "confirmed", "--ref", "conf-77")
        conn = ledger.connect(self.home)
        self.addCleanup(conn.close)
        rows = [r["result"] for r in conn.execute("SELECT result FROM events WHERE action LIKE 'set-status:j1'")]
        self.assertTrue(any("conf-77" in r for r in rows))

    def test_set_status_still_refuses_door_only_statuses(self):
        self.assertEqual(cli(self.home, "set-status", "j1", "confirmed")[0], 3)


if __name__ == "__main__":
    unittest.main()
