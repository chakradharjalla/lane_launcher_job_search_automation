import ast
import json
import os
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

TOOLS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "engine", "tools")
sys.path.insert(0, TOOLS)
import followup_state as fs  # noqa: E402
import ledger  # noqa: E402


class Base(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = self._t.name
        self.addCleanup(self._t.cleanup)
        self.conn = ledger.connect(self.home)
        self.addCleanup(self.conn.close)

    def job(self, jid="greenhouse:acme:1", status="submitted", stage=None, company="ExampleCo"):
        ledger.add_job(self.conn, {"id": jid, "company": company, "title": "Engineer", "url": f"https://example.com/{jid}", "status": status}, internal=True)
        if stage:
            ledger.set_stage(self.conn, jid, stage, "setup")
        return jid

    def row(self, jid="greenhouse:acme:1"):
        return ledger._job(self.conn, jid)


class TableTest(unittest.TestCase):
    def test_the_state_machine_is_data(self):
        self.assertEqual(set(fs.TRANSITIONS), set(fs.STATES))
        self.assertEqual(fs.STATES, ledger.STAGES)
        for src, dst in fs.TRANSITIONS.items():
            self.assertTrue(set(dst) <= set(fs.STATES), src)
            self.assertNotIn(src, dst)  # a repeat is handled as "same stage", not as a transition
            self.assertNotIn("submitted", dst, "nothing moves back into submitted")
        self.assertEqual(fs.TRANSITIONS["rejected"], frozenset())
        self.assertNotIn("screening", fs.TRANSITIONS["rejected"])

    def test_every_live_state_can_end_in_rejection_and_the_forward_path_exists(self):
        for src in ("submitted", "acknowledged", "screening", "interview", "assessment", "offer", "ghosted"):
            self.assertIn("rejected", fs.TRANSITIONS[src], src)
        self.assertIn("interview", fs.TRANSITIONS["screening"])
        self.assertIn("offer", fs.TRANSITIONS["interview"])


class ApplyLabelTest(Base):
    def test_a_legal_transition_sets_the_stage_and_notifies(self):
        jid = self.job()
        out = fs.apply_label(self.conn, jid, "screening", 0.9, "msg-1")
        self.assertEqual((out["ok"], out["changed"], out["from"], out["stage"]), (True, True, "submitted", "screening"))
        self.assertEqual(self.row()["stage"], "screening")
        self.assertEqual(out["events"], [{"event": "screening", "job_id": jid, "company": "ExampleCo"}])
        self.assertEqual(self.row()["status"], "submitted")  # a stage never rewrites the door's status

    def test_notification_events_exist_only_for_the_four_states(self):
        for label, notify in (("acknowledged", False), ("screening", True), ("interview", True), ("assessment", True), ("offer", True),
                              ("rejected", False)):
            jid = self.job(f"n-{label}")
            out = fs.apply_label(self.conn, jid, label, 0.95, "m")
            self.assertEqual([e["event"] for e in out["events"]], [label] if notify else [], label)

    def test_events_carry_category_and_company_only(self):
        jid = self.job()
        ev = fs.apply_label(self.conn, jid, "offer", 0.99, "secret-looking-ref-1234")["events"][0]
        self.assertEqual(set(ev), {"event", "job_id", "company"})

    def test_interview_returns_the_prep_task_and_offer_the_negotiation_task(self):
        jid = self.job("a")
        out = fs.apply_label(self.conn, jid, "interview", 0.8, "m")
        self.assertEqual(out["interview_prep_task"]["job_id"], jid)
        self.assertIsNone(out["negotiation_notes_task"])
        jid = self.job("b")
        out = fs.apply_label(self.conn, jid, "offer", 0.8, "m")
        self.assertEqual(out["negotiation_notes_task"]["job_id"], jid)
        self.assertIsNone(out["interview_prep_task"])
        out = fs.apply_label(self.conn, self.job("c"), "screening", 0.8, "m")
        self.assertIsNone(out["interview_prep_task"])
        self.assertIsNone(out["negotiation_notes_task"])

    def test_rejected_and_ghosted_close_the_job(self):
        jid = self.job()
        self.assertEqual(fs.apply_label(self.conn, jid, "rejected", 0.9, "m")["status"], "closed")
        self.assertEqual(self.row()["status"], "closed")

    def test_low_confidence_goes_to_needs_human_and_changes_no_stage(self):
        jid = self.job(stage="acknowledged")
        out = fs.apply_label(self.conn, jid, "interview", 0.69, "m")
        self.assertEqual((out["ok"], out["parked"]), (False, True))
        self.assertIn("low-confidence", out["reason"])
        self.assertEqual((self.row()["stage"], self.row()["status"]), ("acknowledged", "submitted"))  # the door's status is never rewritten
        self.assertEqual(out["events"], [])
        self.assertIsNone(out["interview_prep_task"])
        ev = [e for e in ledger.events(self.conn) if e["action"] == f"park-kept:{jid}"][-1]
        self.assertIn("low-confidence", ev["result"])

    def test_a_job_that_is_not_in_a_door_status_is_parked_as_needs_human_with_the_reason(self):
        jid = self.job("q", status="queued")
        out = fs.apply_label(self.conn, jid, "interview", 0.2, "m")
        self.assertEqual((out["ok"], out["parked"], out["changed"]), (False, True, False))
        self.assertEqual(self.row(jid)["status"], "needs-human")
        ev = [e for e in ledger.events(self.conn) if e["action"] == f"set-status:{jid}"][-1]
        self.assertIn("low-confidence", ev["result"])
        self.assertEqual([e for e in ledger.events(self.conn) if e["action"] == f"park-kept:{jid}"], [])

    def test_a_park_never_moves_a_submitted_confirmed_or_replied_job_and_keeps_the_return_shape(self):
        shape = None
        for st in ledger.DONE_STATUSES:
            for call in (lambda c, j: fs.apply_label(c, j, "interview", 0.1, "m"), lambda c, j: fs.apply_label(c, j, "nonsense", 0.9, "m"),
                         lambda c, j: fs.apply_label(c, j, "screening", float("nan"), "m"), lambda c, j: fs.classify_and_apply(c, j, "text", "m")):
                jid = self.job(f"k-{st}-{id(call)}", status=st)
                out = call(self.conn, jid)
                self.assertEqual((out["ok"], out["parked"], out["changed"], out["job_id"]), (False, True, False, jid), st)
                self.assertEqual(self.row(jid)["status"], st)
                self.assertEqual(len([e for e in ledger.events(self.conn) if e["action"] == f"park-kept:{jid}"]), 1, st)
                shape = shape or set(out)
                self.assertEqual(set(out), shape)
        self.assertEqual(shape, {"ok", "parked", "job_id", "reason", "changed", "events", "interview_prep_task", "negotiation_notes_task"})

    def test_the_threshold_is_inclusive_and_adjustable(self):
        self.assertTrue(fs.apply_label(self.conn, self.job("a"), "screening", 0.7, "m")["ok"])
        self.assertFalse(fs.apply_label(self.conn, self.job("b"), "screening", 0.8, "m", threshold=0.9)["ok"])
        self.assertTrue(fs.apply_label(self.conn, self.job("c"), "screening", 0.8, "m", threshold=0.5)["ok"])
        for bad in (0, -1, 1.5, True, "0.7", float("nan")):
            with self.assertRaises(ValueError):
                fs.apply_label(self.conn, self.job("d"), "screening", 0.8, "m", threshold=bad)

    def test_unknown_labels_are_parked(self):
        for label in ("other", "confirmation", "", None, 5, "SCREENING", "screening ", "interview\n", ["interview"], "x" * 500):
            jid = self.job(f"u{abs(hash(repr(label)))}", stage="acknowledged")
            out = fs.apply_label(self.conn, jid, label, 0.99, "m")
            self.assertEqual((out["ok"], out["parked"]), (False, True), repr(label)[:20])
            self.assertIn("unknown-label", out["reason"])
            self.assertEqual(self.row(jid)["stage"], "acknowledged")
            self.assertLess(len(out["reason"]), 100)
            self.assertNotIn("\n", out["reason"])

    def test_bad_confidence_is_parked(self):
        for conf in (float("nan"), "0.95", None, True, 1.01, -0.2, [0.9]):
            jid = self.job(f"c{abs(hash(repr(conf)))}")
            out = fs.apply_label(self.conn, jid, "screening", conf, "m")
            self.assertFalse(out["ok"], repr(conf))
            self.assertEqual(self.row(jid)["stage"], None)

    def test_illegal_transitions_are_parked_with_the_reason(self):
        cases = [("rejected", "screening"), ("rejected", "offer"), ("ghosted", "interview"), ("offer", "interview"),
                 ("interview", "screening"), ("screening", "acknowledged"), ("acknowledged", "submitted"),
                 ("interview", "submitted"), ("rejected", "submitted")]
        for i, (src, dst) in enumerate(cases):
            jid = self.job(f"i{i}", stage=src)
            out = fs.apply_label(self.conn, jid, dst, 0.99, "m")
            self.assertEqual((out["ok"], out["parked"]), (False, True), (src, dst))
            self.assertIn(f"illegal-transition {src} -> {dst}", out["reason"])
            self.assertEqual(self.row(jid)["stage"], src, (src, dst))
            # a job still in a door-only status is parked by an event only; one the stage already closed (rejected, ghosted) is not door-only
            self.assertEqual(self.row(jid)["status"], "needs-human" if src in ledger.CLOSING_STAGES else "submitted", (src, dst))

    def test_anything_to_submitted_is_illegal_even_from_no_stage(self):
        out = fs.apply_label(self.conn, self.job(), "submitted", 0.99, "m")
        self.assertFalse(out["ok"])
        self.assertIsNone(self.row()["stage"])

    def test_the_same_stage_again_is_a_quiet_no_op(self):
        jid = self.job(stage="interview")
        before = self.row()["stage_since"]
        out = fs.apply_label(self.conn, jid, "interview", 0.99, "m2")
        self.assertEqual((out["ok"], out["changed"], out["events"], out["interview_prep_task"]), (True, False, [], None))
        self.assertEqual(self.row()["stage_since"], before)
        self.assertNotEqual(self.row()["status"], "needs-human")

    def test_a_job_that_was_never_submitted_is_parked(self):
        jid = self.job("d", status="discovered")
        out = fs.apply_label(self.conn, jid, "screening", 0.99, "m")
        self.assertFalse(out["ok"])
        self.assertIn("no-stage", out["reason"])
        self.assertEqual(self.row(jid)["status"], "needs-human")

    def test_confirmed_and_replied_jobs_start_from_submitted(self):
        for st in ("confirmed", "replied"):
            jid = self.job(f"s-{st}", status=st)
            self.assertTrue(fs.apply_label(self.conn, jid, "interview", 0.9, "m")["ok"], st)

    def test_late_reply_after_ghosting_can_only_be_a_rejection(self):
        jid = self.job(stage="ghosted")
        self.assertFalse(fs.apply_label(self.conn, jid, "interview", 0.9, "m")["ok"])
        jid = self.job("g2", stage="ghosted")
        self.assertTrue(fs.apply_label(self.conn, jid, "rejected", 0.9, "m")["ok"])

    def test_missing_job_and_missing_reference_change_nothing(self):
        with self.assertRaises(ledger.Refused):
            fs.apply_label(self.conn, "nope", "screening", 0.9, "m")
        jid = self.job()
        for ref in ("", "  ", None):
            with self.assertRaises(ledger.Refused):
                fs.apply_label(self.conn, jid, "screening", 0.9, ref)
        self.assertIsNone(self.row()["stage"])
        self.assertEqual(self.row()["status"], "submitted")

    def test_a_stage_never_sets_a_door_only_status(self):
        jid = self.job(status="scored")
        # not submitted, so parked; the status is needs-human, never submitted/confirmed/replied
        fs.apply_label(self.conn, jid, "offer", 0.99, "m")
        self.assertNotIn(self.row()["status"], ledger.DONE_STATUSES)


class ProcessEmailTest(Base):
    def test_the_classifier_is_injected_and_its_result_applied(self):
        seen = []
        out = fs.classify_and_apply(self.conn, self.job(), "Hello, we would like a call.", "msg-9", lambda t: (seen.append(t), ("screening", 0.93))[1])
        self.assertEqual(seen, ["Hello, we would like a call."])
        self.assertTrue(out["ok"])
        self.assertEqual(self.row()["stage"], "screening")

    def test_a_failing_or_malformed_classifier_parks_the_job(self):
        def boom(_t):
            raise RuntimeError("model down")
        for fn in (boom, lambda t: None, lambda t: "interview", lambda t: ("interview",), lambda t: (1, 2), lambda t: ("interview", "high")):
            jid = self.job(f"p{id(fn)}")
            out = fs.classify_and_apply(self.conn, jid, "text", "m", fn)
            self.assertFalse(out["ok"])
            self.assertEqual(self.row(jid)["status"], "submitted")
            self.assertIsNone(self.row(jid)["stage"])
            self.assertEqual(len([e for e in ledger.events(self.conn) if e["action"] == f"park-kept:{jid}"]), 1)
            jid = self.job(f"w{id(fn)}", status="queued")  # a job that was never submitted is parked for a person as before
            self.assertFalse(fs.classify_and_apply(self.conn, jid, "text", "m", fn)["ok"])
            self.assertEqual(self.row(jid)["status"], "needs-human")

    def test_the_default_stub_never_classifies(self):
        out = fs.classify_and_apply(self.conn, self.job(), "anything", "m")
        self.assertFalse(out["ok"])
        self.assertEqual(self.row()["status"], "submitted")

    def test_the_email_text_is_never_stored(self):
        marker = "UNIQUE-BODY-MARKER-4711 person@example.com https://example.com/confirm?t=abc"
        jid = self.job()
        fs.classify_and_apply(self.conn, jid, marker, "msg-1", lambda t: ("screening", 0.9))
        dump = json.dumps([dict(r) for r in self.conn.execute("SELECT * FROM events")]) + json.dumps(dict(self.row()))
        self.assertNotIn("UNIQUE-BODY-MARKER", dump)
        self.assertNotIn("person@example.com", dump)


class GhostSweepTest(Base):
    def at(self, days):
        return datetime.now(timezone.utc) + timedelta(days=days)

    def test_jobs_with_no_event_for_21_days_become_ghosted_and_closed(self):
        a = self.job("a")                           # submitted, no stage
        b = self.job("b", stage="acknowledged")
        c = self.job("c", stage="screening")        # a conversation is under way: not swept
        d = self.job("d", status="confirmed")       # the door's confirmed counts as submitted
        e = self.job("e", status="discovered")      # never submitted
        out = fs.ghost_sweep(self.conn, self.at(22))
        self.assertEqual(sorted(out), [a, b, d])
        for jid in (a, b, d):
            self.assertEqual((self.row(jid)["stage"], self.row(jid)["status"]), ("ghosted", "closed"))
        for jid in (c, e):
            self.assertNotEqual(self.row(jid)["stage"], "ghosted")
        self.assertEqual(fs.ghost_sweep(self.conn, self.at(30)), [])  # swept once

    def test_the_boundary_is_ghost_days(self):
        self.job("a")
        self.assertEqual(fs.ghost_sweep(self.conn, self.at(20.9)), [])
        self.assertEqual(fs.ghost_sweep(self.conn, self.at(21.01)), ["a"])
        self.job("b")
        self.assertEqual(fs.ghost_sweep(self.conn, self.at(40), ghost_days=60), [])
        self.assertEqual(fs.ghost_sweep(self.conn, self.at(40), ghost_days=30), ["b"])

    def test_a_recent_event_for_the_job_keeps_it_alive(self):
        a, b = self.job("a"), self.job("b")
        old = (datetime.now(timezone.utc) - timedelta(days=100)).strftime(ledger.TIME_FORMAT)
        self.conn.execute("UPDATE events SET time=?", (old,))
        self.conn.execute("UPDATE jobs SET first_seen=?, stage_since=?", (old, old))
        self.conn.commit()
        ledger.add_event(self.conn, "followup", f"seen:{a}", "checked")  # an event for a, none for b
        self.assertEqual(fs.ghost_sweep(self.conn, self.at(1)), [b])

    def test_a_job_waiting_on_a_human_is_not_closed_under_it(self):
        jid = self.job(status="needs-human", stage="acknowledged")
        self.assertEqual(fs.ghost_sweep(self.conn, self.at(60)), [])
        self.assertEqual(self.row(jid)["status"], "needs-human")

    def test_bad_arguments(self):
        for bad in (0, -1, 1.5, True, "21", None):
            with self.assertRaises(ValueError):
                fs.ghost_sweep(self.conn, self.at(1), ghost_days=bad)
        with self.assertRaises(ValueError):
            fs.ghost_sweep(self.conn, "2026-12-04")

    def test_a_naive_clock_is_read_as_utc(self):
        self.job("a")
        naive = (datetime.now(timezone.utc) + timedelta(days=22)).replace(tzinfo=None)
        self.assertEqual(fs.ghost_sweep(self.conn, naive), ["a"])

    def test_the_scheduled_job_cli_sweeps_the_home_and_prints_the_count(self):
        import contextlib
        import io
        a, b = self.job("a"), self.job("b")
        old = (datetime.now(timezone.utc) - timedelta(days=100)).strftime(ledger.TIME_FORMAT)
        self.conn.execute("UPDATE events SET time=?", (old,))
        self.conn.execute("UPDATE jobs SET first_seen=?, stage_since=? WHERE id=?", (old, old, a))
        self.conn.commit()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(fs.main(["--home", self.home]), 0)
        self.assertEqual(json.loads(out.getvalue()), {"ghosted": 1})
        self.assertEqual((self.row(a)["stage"], self.row(b)["stage"]), ("ghosted", None))
        with self.assertRaises(ValueError):
            fs.main(["--home", self.home, "--days", "0"])


class DraftReplyTest(Base):
    def test_writes_the_file_and_the_row(self):
        jid = self.job()
        d = fs.draft_reply(self.conn, self.home, jid, "reply", "Hello,\n\nThank you for reaching out.\n")
        path = Path(self.home) / d["path"]
        self.assertTrue(path.is_file())
        self.assertEqual(path.read_text(encoding="utf-8"), "Hello,\n\nThank you for reaching out.\n")
        self.assertEqual(path.resolve().parent.parent, (Path(self.home) / "drafts").resolve())
        self.assertRegex(path.name, r"^reply-\d{8}T\d{6}Z(-\d+)?\.md$")
        self.assertEqual(path.parent.name, "greenhouse_acme_1")  # ':' is not a legal folder character on Windows
        rows = ledger.list_drafts(self.conn)
        self.assertEqual([(r["job_id"], r["kind"], r["status"], r["path"]) for r in rows], [(jid, "reply", "draft", d["path"])])

    def test_two_drafts_in_the_same_second_do_not_overwrite_each_other(self):
        jid = self.job()
        paths = {fs.draft_reply(self.conn, self.home, jid, "reply", f"body {i}")["path"] for i in range(5)}
        self.assertEqual(len(paths), 5)
        self.assertEqual({(Path(self.home) / p).read_text(encoding="utf-8") for p in paths}, {f"body {i}" for i in range(5)})

    def test_hostile_job_ids_are_refused_and_nothing_is_written(self):
        self.job()
        for bad in ("../x", "..", ".", "a/b", "a\\b", "", " ", "/abs", "C:\\x", "x/../../y", "a\x00b", ".hidden", "a b", "a.", "..\\..\\x",
                    "a" * 300, None, 5, ["a"], "-lead", "a\nb"):
            with self.assertRaises((ValueError, ledger.Refused), msg=repr(bad)):
                fs.draft_reply(self.conn, self.home, bad, "reply", "body")
        self.assertFalse((Path(self.home) / "drafts").exists())
        self.assertEqual(ledger.list_drafts(self.conn), [])

    def test_nothing_escapes_the_drafts_folder(self):
        self.job()
        before = {p for p in Path(self.home).rglob("*")}
        for bad in ("../escape", "..%2f..%2fescape"):
            with self.assertRaises((ValueError, ledger.Refused)):
                fs.draft_reply(self.conn, self.home, bad, "reply", "body")
        self.assertEqual({p for p in Path(self.home).rglob("*")}, before)

    def test_a_symlinked_job_folder_cannot_lead_out(self):
        jid = self.job("linked")
        drafts = Path(self.home) / "drafts"
        drafts.mkdir()
        with tempfile.TemporaryDirectory() as outside:
            try:
                os.symlink(outside, drafts / "linked", target_is_directory=True)
            except (OSError, NotImplementedError):
                self.skipTest("cannot create symlinks here")
            with self.assertRaises((ValueError, ledger.Refused)):
                fs.draft_reply(self.conn, self.home, jid, "reply", "body")
            self.assertEqual(list(Path(outside).iterdir()), [])
        self.assertEqual(ledger.list_drafts(self.conn), [])

    def test_bad_kind_and_body(self):
        jid = self.job()
        for kind in ("../x", "Reply", "", "a b", "reply/../x", None, "x" * 41, "-reply"):
            with self.assertRaises(ValueError, msg=repr(kind)):
                fs.draft_reply(self.conn, self.home, jid, kind, "body")
        for body in ("", "   ", None, 5, "x" * 20001):
            with self.assertRaises(ValueError, msg=repr(body)[:20]):
                fs.draft_reply(self.conn, self.home, jid, "reply", body)
        self.assertFalse((Path(self.home) / "drafts").exists())

    def test_unknown_job_is_refused_before_anything_is_written(self):
        with self.assertRaises(ledger.Refused):
            fs.draft_reply(self.conn, self.home, "nope", "reply", "body")
        self.assertFalse((Path(self.home) / "drafts").exists())

    def test_a_ledger_failure_removes_the_file_again(self):
        jid = self.job()
        with mock.patch.object(ledger, "add_draft", side_effect=ledger.Refused("no")):
            with self.assertRaises(ledger.Refused):
                fs.draft_reply(self.conn, self.home, jid, "reply", "body")
        self.assertEqual([p for p in (Path(self.home) / "drafts").rglob("*") if p.is_file()], [])


class T17DraftOnlyMailTest(Base):
    """T17: the follow-up lane never sends an email; drafts appear only as ledger rows for the review desk."""
    SRC = Path(TOOLS) / "followup_state.py"
    BANNED = {"smtplib", "imaplib", "poplib", "nntplib", "ftplib", "telnetlib", "socket", "ssl", "http", "urllib.request", "xmlrpc",
              "webbrowser", "subprocess", "asyncio", "email.mime", "requests", "httpx", "aiohttp"}

    def imports(self):
        found = set()
        for node in ast.walk(ast.parse(self.SRC.read_text(encoding="utf-8"))):
            if isinstance(node, ast.Import):
                found |= {a.name for a in node.names}
            elif isinstance(node, ast.ImportFrom):
                found.add(node.module or "")
                found |= {f"{node.module}.{a.name}" for a in node.names}
        return found

    def test_the_module_imports_nothing_that_can_send(self):
        for name in self.imports():
            for banned in self.BANNED:
                self.assertFalse(name == banned or name.startswith(banned + "."), f"{name} is a mail or network module")

    def test_the_source_has_no_send_function_and_no_transport_words(self):
        src = self.SRC.read_text(encoding="utf-8")
        tree = ast.parse(src)
        names = {n.name for n in ast.walk(tree) if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef))}
        for n in names:
            self.assertNotRegex(n.lower(), r"send|smtp|deliver|post_|mail|transmit")
        for word in ("smtplib", "imaplib", "socket", "sendmail", "send_message", "urlopen", "apply_door"):
            self.assertNotIn(word, src)

    def test_a_full_run_touches_no_socket_and_no_smtp(self):
        import smtplib
        import socket
        with mock.patch.object(socket, "socket", side_effect=AssertionError("network used")), \
                mock.patch.object(socket, "create_connection", side_effect=AssertionError("network used")), \
                mock.patch.object(smtplib.SMTP, "__init__", side_effect=AssertionError("mail used")):
            a, b = self.job("a"), self.job("b", stage="acknowledged")
            fs.apply_label(self.conn, a, "interview", 0.9, "m")
            fs.apply_label(self.conn, b, "rejected", 0.9, "m")
            fs.classify_and_apply(self.conn, self.job("c"), "text", "m", lambda t: ("screening", 0.9))
            fs.ghost_sweep(self.conn, datetime.now(timezone.utc) + timedelta(days=60))
            fs.draft_reply(self.conn, self.home, a, "reply", "Thanks, Tuesday works.")

    def test_a_draft_is_only_a_row_a_person_has_to_act_on(self):
        jid = self.job()
        fs.draft_reply(self.conn, self.home, jid, "reply", "body")
        self.assertEqual([d["status"] for d in ledger.list_drafts(self.conn)], ["draft"])
        self.assertNotIn("sent", ledger.DRAFT_STATUSES)
        self.assertFalse([m for m in dir(fs) if m.lower().startswith(("send", "mail", "deliver"))])


if __name__ == "__main__":
    unittest.main()
