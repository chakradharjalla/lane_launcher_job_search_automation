import contextlib
import io
import json
import os
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools"))
import ledger  # noqa: E402


def cli(home, *argv):
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
        code = ledger.main(["--home", home, *argv])
    text = out.getvalue()
    return code, (json.loads(text) if text.strip() else None)


class LedgerTest(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = self._t.name
        self.addCleanup(self._t.cleanup)

    def conn(self):
        c = ledger.connect(self.home)
        self.addCleanup(c.close)
        return c

    def add(self, **kw):
        job = {"id": "j1", "company": "ExampleCo", "title": "Engineer", "url": "https://example.com/j1", "score": 80}
        job.update(kw)
        d = os.path.join(self.home, "job.json")
        with open(d, "w", encoding="utf-8") as f:
            json.dump(job, f)
        return cli(self.home, "add-job", "--json", d)

    def test_init_is_idempotent_and_has_all_tables(self):
        self.assertEqual(cli(self.home, "init")[0], 0)
        self.assertEqual(cli(self.home, "init")[0], 0)
        names = {r[0] for r in self.conn().execute("SELECT name FROM sqlite_master WHERE type='table'")}
        self.assertTrue({"jobs", "applications", "fields", "accounts", "events"} <= names)

    def test_no_password_column_anywhere(self):
        conn = self.conn()
        for (t,) in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall():
            for col in conn.execute(f"PRAGMA table_info({t})"):
                self.assertNotIn("password", col[1].lower())

    def test_add_get_list_with_filters_and_defaults(self):
        code, out = self.add()
        self.assertEqual((code, out["added"]), (0, True))
        self.assertFalse(self.add()[1]["added"])  # same id again: no duplicate
        self.add(id="j2", score=40, url="https://example.com/j2")
        _, job = cli(self.home, "get-job", "j1")
        self.assertEqual((job["status"], job["hold"], job["claimed_by"]), ("discovered", 0, None))
        self.assertTrue(job["first_seen"].endswith("Z"))
        self.assertEqual([j["id"] for j in cli(self.home, "list-jobs")[1]], ["j1", "j2"])
        self.assertEqual([j["id"] for j in cli(self.home, "list-jobs", "--min-score", "50")[1]], ["j1"])
        self.assertEqual(len(cli(self.home, "list-jobs", "--limit", "1")[1]), 1)
        self.assertEqual(cli(self.home, "list-jobs", "--status", "scored,queued")[1], [])

    def test_get_unknown_job_exits_3(self):
        self.assertEqual(cli(self.home, "get-job", "nope")[0], 3)

    def test_set_status_validates(self):
        self.add()
        self.assertEqual(cli(self.home, "set-status", "j1", "scored")[0], 0)
        self.assertEqual(cli(self.home, "get-job", "j1")[1]["status"], "scored")
        self.assertEqual(cli(self.home, "set-status", "j1", "bogus")[0], 2)
        self.assertEqual(cli(self.home, "set-status", "zz", "scored")[0], 3)

    def test_claim_marker_and_release(self):
        self.add()
        self.assertEqual(cli(self.home, "claim", "j1", "--run-id", "r1")[0], 0)
        job = cli(self.home, "get-job", "j1")[1]
        self.assertEqual(job["claimed_by"], "r1")
        self.assertTrue(job["claimed_at"].endswith("Z"))
        self.assertEqual(cli(self.home, "claim", "j1", "--run-id", "r2")[0], 3)  # taken
        self.assertEqual(cli(self.home, "release", "j1", "--run-id", "r1")[0], 0)
        self.assertIsNone(cli(self.home, "get-job", "j1")[1]["claimed_by"])
        self.assertEqual(cli(self.home, "claim", "j1", "--run-id", "r2")[0], 0)

    def test_events_filter_and_stats(self):
        self.add()
        cli(self.home, "add-event", "--lane", "score", "--action", "score", "--result", "ok", "--model", "m", "--backend", "b")
        cli(self.home, "add-event", "--lane", "tailor", "--action", "t", "--result", "ok")
        self.assertEqual(len(cli(self.home, "events", "--lane", "score")[1]), 1)
        self.assertEqual(cli(self.home, "events", "--since", "2999-01-01T00:00:00Z")[1], [])
        s = cli(self.home, "stats")[1]
        self.assertEqual(s["jobs"], {"discovered": 1})
        self.assertEqual(s["events"], 2)

    def test_second_application_in_flight_refused(self):
        self.add(url="https://example.com/j1?utm_source=x")
        self.add(id="j1-dup", title="Engineer II", url="https://EXAMPLE.com/j1/")  # same posting, other id, other title
        self.assertEqual(cli(self.home, "add-application", "j1")[0], 0)
        self.assertEqual(cli(self.home, "add-application", "j1")[0], 3)
        self.assertEqual(cli(self.home, "add-application", "j1-dup")[0], 3)

    def test_application_allowed_again_after_failed(self):
        self.add()
        conn = self.conn()
        app = ledger.add_application(conn, "j1")["application_id"]
        ledger.set_app_status(conn, app, "failed")
        self.assertEqual(cli(self.home, "add-application", "j1")[0], 0)

    def test_record_check_and_fail_clears_pass(self):
        self.add()
        cli(self.home, "record-check", "j1", "--kind", "validator", "--form-hash", "h1", "--result", "PASS")
        conn = self.conn()
        self.assertEqual(ledger.current_application(conn, "j1")["validator_hash"], "h1")
        cli(self.home, "record-check", "j1", "--kind", "validator", "--form-hash", "h1", "--result", "FAIL")
        self.assertIsNone(ledger.current_application(conn, "j1")["validator_hash"])

    def test_get_job_and_list_jobs_carry_verifier_hash_from_the_current_application(self):
        self.add()
        both = lambda: (cli(self.home, "get-job", "j1")[1], cli(self.home, "list-jobs")[1][0])
        for j in both():
            self.assertEqual((j["verifier_hash"], j["form_hash"]), ("", None))   # no application yet: empty string, not null
        cli(self.home, "record-check", "j1", "--kind", "validator", "--form-hash", "h1", "--result", "PASS")
        for j in both():
            self.assertEqual((j["verifier_hash"], j["form_hash"]), ("", "h1"))   # validated, not verified
        cli(self.home, "record-check", "j1", "--kind", "verifier", "--form-hash", "h1", "--result", "PASS")
        for j in both():
            self.assertEqual((j["verifier_hash"], j["form_hash"]), ("h1", "h1"))
        cli(self.home, "record-check", "j1", "--kind", "validator", "--form-hash", "h2", "--result", "PASS")   # the form changed
        for j in both():
            self.assertEqual((j["verifier_hash"], j["form_hash"]), ("h1", "h2"))
        cli(self.home, "record-check", "j1", "--kind", "verifier", "--form-hash", "h2", "--result", "FAIL")
        for j in both():
            self.assertEqual(j["verifier_hash"], "")   # a FAIL clears the pass

    def test_fields_store_only_a_hash(self):
        self.add()
        conn = self.conn()
        app = ledger.add_application(conn, "j1")["application_id"]
        ledger.add_field(conn, app, "Salary", "answers", "123456")
        row = conn.execute("SELECT * FROM fields").fetchone()
        self.assertNotIn("123456", json.dumps(dict(row)))
        self.assertEqual(len(row["value_hash"]), 64)

    # ---- H2 / M5: claims are one conditional update, expire after 420 minutes, release is owner-only
    def test_H2_claim_does_not_trust_an_earlier_read(self):
        self.add()
        c1, c2 = self.conn(), self.conn()
        ledger.claim(c1, "j1", "r1")
        stale = dict(c2.execute("SELECT * FROM jobs WHERE id='j1'").fetchone())
        stale.update(claimed_by=None, claimed_at=None)  # what a read taken just before r1 claimed would show
        with mock.patch.object(ledger, "_job", return_value=stale):
            with self.assertRaises(ledger.Refused):
                ledger.claim(c2, "j1", "r2")
        self.assertEqual(c1.execute("SELECT claimed_by FROM jobs WHERE id='j1'").fetchone()[0], "r1")

    def test_H2_concurrent_claims_have_one_winner(self):
        self.add()
        n, wins, errors = 8, [], []
        barrier = threading.Barrier(n)

        def worker(i):
            c = ledger.connect(self.home)
            try:
                barrier.wait()
                ledger.claim(c, "j1", f"r{i}")
                wins.append(i)
            except ledger.Refused:
                pass
            except Exception as e:  # noqa: BLE001
                errors.append(e)
            finally:
                c.close()
        threads = [threading.Thread(target=worker, args=(i,)) for i in range(n)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual((len(wins), errors), (1, []))

    def test_M5_expired_claim_is_reclaimable_and_a_fresh_one_is_not(self):
        self.add()
        c = self.conn()
        t0 = datetime(2030, 1, 15, 12, 0, 0, tzinfo=timezone.utc)
        ledger.claim(c, "j1", "r1", now=t0)
        ledger.claim(c, "j1", "r1", now=t0 + timedelta(minutes=5))  # the owner may renew
        for minutes in (6, 419, 425):  # 420 minutes after the last renewal is still active, as in pull.lib.ps1
            with self.assertRaises(ledger.Refused, msg=minutes):
                ledger.claim(c, "j1", "r2", now=t0 + timedelta(minutes=minutes))
        self.assertEqual(ledger.claim(c, "j1", "r2", now=t0 + timedelta(minutes=426))["claimed_by"], "r2")
        self.assertEqual(c.execute("SELECT claimed_at FROM jobs WHERE id='j1'").fetchone()[0], "2030-01-15T19:06:00Z")

    def test_M5_claim_with_an_unreadable_time_stays_active(self):
        self.add()
        c = self.conn()
        c.execute("UPDATE jobs SET claimed_by='r1', claimed_at='garbage'")
        c.commit()
        with self.assertRaises(ledger.Refused):
            ledger.claim(c, "j1", "r2")

    def test_M5_release_only_releases_the_callers_own_claim(self):
        self.add()
        cli(self.home, "claim", "j1", "--run-id", "r1")
        self.assertEqual(cli(self.home, "release", "j1", "--run-id", "r2")[0], 3)
        self.assertEqual(cli(self.home, "get-job", "j1")[1]["claimed_by"], "r1")
        self.assertEqual(cli(self.home, "release", "j1", "--run-id", "r1")[0], 0)
        self.assertIsNone(cli(self.home, "get-job", "j1")[1]["claimed_by"])
        self.assertEqual(cli(self.home, "release", "j1", "--run-id", "r9")[0], 0)  # nothing to release: no error
        self.assertEqual(cli(self.home, "release", "j1")[0], 2)  # the caller must say who it is

    def test_release_lane_frees_only_dead_earlier_runs_of_that_lane(self):
        # #14: a killed session leaves its claim for 420 minutes. The launcher calls release-lane right after it took the lane lock,
        # so every earlier run of that lane is dead; another lane's claim and the current run's own claim must stay.
        for jid, run in (("j1", "tailor-20261205-011603-225"), ("j2", "tailor-20261205-090000-001"),
                         ("j3", "verify-20261205-011603-225"), ("j4", None), ("j5", "apply-run-20261205-011603-225")):
            self.add(id=jid, url=f"https://example.com/{jid}")
            if run:
                cli(self.home, "claim", jid, "--run-id", run)
        code, out = cli(self.home, "release-lane", "--lane", "tailor", "--except-run", "tailor-20261205-090000-001")
        self.assertEqual((code, out), (0, {"released": ["j1"]}))
        claimed = {j: cli(self.home, "get-job", j)[1]["claimed_by"] for j in ("j1", "j2", "j3", "j4", "j5")}
        self.assertEqual(claimed, {"j1": None, "j2": "tailor-20261205-090000-001", "j3": "verify-20261205-011603-225",
                                   "j4": None, "j5": "apply-run-20261205-011603-225"})
        self.assertEqual(cli(self.home, "release-lane", "--lane", "tailor", "--except-run", "tailor-x")[1], {"released": ["j2"]})
        self.assertEqual(cli(self.home, "release-lane", "--lane", "nonsense", "--except-run", "x")[0], 2)  # lane must be a known lane
        self.assertEqual(cli(self.home, "release-lane", "--lane", "tailor")[0], 2)  # the caller must say which run is alive

    # ---- H1: the CLI cannot set the door-only statuses or forge a check
    def test_H1_cli_refuses_door_only_statuses(self):
        self.add()
        for st in ("submitted", "confirmed", "replied"):
            self.assertEqual(cli(self.home, "set-status", "j1", st)[0], 3, st)
            self.assertEqual(self.add(id=f"x-{st}", status=st)[0], 3, st)
        self.assertEqual(cli(self.home, "get-job", "j1")[1]["status"], "discovered")
        self.assertEqual([j["id"] for j in cli(self.home, "list-jobs")[1]], ["j1"])
        for st in ("queued", "needs-human", "validated", "failed", "closed"):  # everything else still works
            self.assertEqual(cli(self.home, "set-status", "j1", st)[0], 0, st)

    def test_H1_a_batch_with_one_door_only_status_adds_nothing(self):
        path = os.path.join(self.home, "batch.json")
        with open(path, "w", encoding="utf-8") as fh:
            json.dump([{"id": "ok1", "company": "A"}, {"id": "bad1", "company": "B", "status": "submitted"}], fh)
        self.assertEqual(cli(self.home, "add-job", "--json", path)[0], 3)
        self.assertEqual(cli(self.home, "list-jobs")[1], [])

    def test_H1_the_python_api_allows_door_only_statuses_only_when_told_internal(self):
        self.add()
        c = self.conn()
        with self.assertRaises(ledger.Refused):
            ledger.set_status(c, "j1", "submitted")
        with self.assertRaises(ledger.Refused):
            ledger.add_job(c, {"id": "x", "status": "confirmed"})
        self.assertEqual(ledger.set_status(c, "j1", "submitted", internal=True)["status"], "submitted")
        self.assertTrue(ledger.add_job(c, {"id": "x", "status": "replied", "company": "Z"}, internal=True)["added"])

    def test_H1_record_check_takes_only_validator_verifier_pass_fail_and_a_hash_on_pass(self):
        self.add()
        bad = (("--kind", "other", "--form-hash", "h1", "--result", "PASS"),
               ("--kind", "validator", "--form-hash", "h1", "--result", "pass"),
               ("--kind", "validator", "--form-hash", "h1", "--result", "MAYBE"),
               ("--kind", "validator", "--form-hash", "", "--result", "PASS"),
               ("--kind", "verifier", "--form-hash", "   ", "--result", "PASS"))
        for argv in bad:
            self.assertEqual(cli(self.home, "record-check", "j1", *argv)[0], 2, argv)
        c = self.conn()
        self.assertIsNone(ledger.current_application(c, "j1"))  # a refused check creates nothing
        with self.assertRaises(ValueError):
            ledger.record_check(c, "j1", "validator", None, "PASS")
        self.assertEqual(cli(self.home, "record-check", "j1", "--kind", "verifier", "--form-hash", "h1", "--result", "PASS")[0], 0)

    def test_H1_a_fail_without_a_hash_clears_the_pass_and_keeps_the_jobs_hash(self):
        self.add(form_hash="keep")
        cli(self.home, "record-check", "j1", "--kind", "validator", "--form-hash", "h1", "--result", "PASS")
        cli(self.home, "record-check", "j1", "--kind", "validator", "--form-hash", "", "--result", "FAIL")
        c = self.conn()
        self.assertIsNone(ledger.current_application(c, "j1")["validator_hash"])
        self.assertEqual(c.execute("SELECT form_hash FROM jobs").fetchone()[0], "h1")

    def test_H1_help_says_what_the_cli_refuses(self):
        text = ledger.build_parser().format_help()
        for word in ("submitted", "confirmed", "replied"):
            self.assertIn(word, text)

    # ---- M6: duplicate postings
    def test_M6_normalize_url(self):
        n = ledger.normalize_url
        self.assertEqual(n(" HTTPS://Jobs.Lever.CO/Acme/123/?utm_source=x&ref=y&src=z&source=a&gh_src=b&lever-source[]=c&UTM_x=1&keep=1&a=2#frag "),
                         "https://jobs.lever.co/Acme/123?a=2&keep=1")
        self.assertEqual(n("https://example.com/"), "https://example.com")
        self.assertEqual(n("https://example.com/j?gh_jid=77"), "https://example.com/j?gh_jid=77")
        self.assertEqual((n(None), n("")), ("", ""))

    def test_M6_norm_company(self):
        n = ledger.norm_company
        for name in ("ExampleCo, Inc.", "  EXAMPLECO   LLC ", "exampleco Ltd.", "ExampleCo Corp", "ExampleCo Co.", "ExampleCo GmbH", "exampleco,"):
            self.assertEqual(n(name), "exampleco", name)
        self.assertEqual((n("Co"), n(None), n("Acme Inc Corp")), ("co", "", "acme"))

    def test_M6_same_company_title_and_normalised_url_are_added_once(self):
        self.add(url="https://Example.com/j1?utm_source=a")
        for kw in ({"id": "j2", "url": "https://example.com/j1/#x"}, {"id": "j3", "company": "ExampleCo, Inc.", "url": "https://example.com/j1?ref=z"}):
            out = self.add(**kw)[1]
            self.assertEqual((out["added"], out.get("duplicate_of")), (False, "j1"), kw)
        self.assertTrue(self.add(id="j4", title="Other title")[1]["added"])
        self.assertTrue(self.add(id="j5", company="Elsewhere")[1]["added"])
        self.assertTrue(self.add(id="j6", url="https://example.com/other")[1]["added"])
        self.assertEqual(cli(self.home, "get-job", "j1")[1]["url"], "https://example.com/j1")  # stored normalised

    def test_M6_confirmed_and_replied_applications_still_block_a_second_one(self):
        for done in ("confirmed", "replied"):
            with self.subTest(done):
                self.setUp()
                self.add()
                self.add(id="other", title="Engineer, remote", url="https://example.com/j1?utm_campaign=q")
                c = self.conn()
                app = ledger.add_application(c, "j1")["application_id"]
                ledger.set_app_status(c, app, done)
                for job in ("j1", "other"):
                    with self.assertRaises(ledger.Refused, msg=job):
                        ledger.add_application(c, job)

    def test_M6_same_normalised_company_and_title_blocks_even_with_another_url(self):
        self.add()
        self.add(id="j9", company="ExampleCo, Inc.", url="https://careers.example.com/other/9")
        c = self.conn()
        ledger.add_application(c, "j1")
        with self.assertRaises(ledger.Refused):
            ledger.add_application(c, "j9")

    def test_usage_error_exit_2(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ledger.main(["--home", self.home]), 2)


if __name__ == "__main__":
    unittest.main()
