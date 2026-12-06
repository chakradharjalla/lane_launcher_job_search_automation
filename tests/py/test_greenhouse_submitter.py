"""The Greenhouse submitter: one attempt, a receipt every time, a click only on a matching form.

No browser, no network and no portal: a fake page object stands in for the DevTools target, so what is
proved here is the logic and the file evidence, not a live submit. Run:
  python -I -m unittest discover -s tests/py
"""
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2] / "engine"
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "submitter"))
import build_packet  # noqa: E402
import greenhouse_submitter as gh  # noqa: E402
import ledger  # noqa: E402

URL = "https://job-boards.greenhouse.io/acme/jobs/123"
FIELDS = [
    {"label": "First name", "name": "first_name", "type": "text", "required": True, "value": "Jane", "source": "answers", "answer_key": "contact.first"},
    {"label": "Email", "name": "email", "type": "email", "required": True, "value": "jane@example.com", "source": "answers", "answer_key": "contact.email"},
]
CONFIRM = {"href": "https://job-boards.greenhouse.io/acme/jobs/123?submitted=1",
           "text": "Thank you for applying. Your application has been submitted.", "password": False, "captcha": False}


class FakePage:
    """A page target with just enough behaviour for one submit attempt."""

    def __init__(self, live=None, click=True, state=None):
        self.live = live if live is not None else [dict(f) for f in FIELDS]
        self.click_ok = click
        self.state = state or CONFIRM
        self.calls = []
        self.evaluated = []
        self.closes = 0
        self.filled = {}

    def evaluate(self, expr, timeout=None):
        self.evaluated.append(expr)
        if expr == gh.EXTRACT_JS:
            return [dict(f) for f in self.live]
        if expr == gh.PAGE_STATE_JS:
            return self.state
        if expr == "document.readyState":
            return "complete"
        if expr == "location.href":
            return self.state["href"]
        if expr == gh.CLICK_JS:
            return {"ok": self.click_ok, "label": "Submit application"} if self.click_ok else {"ok": False, "why": "no-submit-control"}
        if "const f = " in expr:
            spec = json.loads(expr.split("const f = ", 1)[1].split(";\n", 1)[0])
            self.filled[spec["name"]] = spec["value"]
            return {"ok": True}
        return None

    def call(self, method, params=None, timeout=None):
        self.calls.append((method, params or {}))
        return {}

    def close(self):
        self.closes += 1


class SubmitterTest(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = Path(self._t.name)
        self.addCleanup(self._t.cleanup)
        packet, path = build_packet.build(self.home, "j1", {"fields": FIELDS}, URL, "Acme", "Engineer")
        build_packet.write_packet(packet, path)
        self.form_hash = packet["form_hash"]
        patcher = mock.patch.object(gh.cdp, "browser_version", lambda *a, **k: {"Browser": "fake"})
        patcher.start()
        self.addCleanup(patcher.stop)

    def attempt(self, page, hash_=None, job="j1"):
        return gh.attempt(self.home, job, hash_ or self.form_hash, page_open=lambda url: page, port=9222)

    def receipt(self):
        files = sorted((self.home / "receipts").rglob("receipt.json"))
        self.assertTrue(files, "no receipt was written")
        return json.loads(files[-1].read_text(encoding="utf-8"))

    def test_a_confirmation_page_is_submitted_and_the_receipt_records_the_evidence(self):
        page = FakePage()
        code, receipt = self.attempt(page)
        self.assertEqual((code, receipt["status"], receipt["reason"]), (0, "submitted", ""))
        self.assertEqual(page.filled, {"first_name": "Jane", "email": "jane@example.com"})
        folder = (self.home / "receipts" / "j1").iterdir()
        folder = next(iter(folder))
        self.assertIn("Thank you for applying", (folder / "confirmation.txt").read_text(encoding="utf-8"))
        self.assertTrue((self.home / "logs" / "submitter.log").is_file())
        saved = self.receipt()
        self.assertEqual((saved["company"], saved["title"], saved["form_hash"]), ("Acme", "Engineer", self.form_hash))
        self.assertEqual(saved["evidence"]["confirmation_text"], "confirmation.txt")

    def test_a_job_the_door_marked_needs_human_before_calling_us_is_still_submitted(self):
        """#23: the door writes needs-human ("submit started") BEFORE it runs the submitter, so that is the status a door call arrives with."""
        conn = ledger.connect(self.home)
        self.addCleanup(conn.close)
        ledger.add_job(conn, {"id": "j1", "company": "Acme", "title": "Engineer", "url": URL, "site": "greenhouse", "status": "filled"}, internal=True)
        ledger.add_application(conn, "j1")
        app = ledger.current_application(conn, "j1")
        ledger.set_app_status(conn, app["id"], "validated", form_hash=self.form_hash)
        ledger.set_status(conn, "j1", "needs-human", "submit started")
        code, receipt = gh.attempt(self.home, "j1", self.form_hash, conn=conn, page_open=lambda url: FakePage(), port=9222)
        self.assertEqual((code, receipt["status"]), (0, "submitted"), receipt)
        # and a job the door already parked after a failed attempt (application row needs-human) is never retried
        ledger.set_app_status(conn, app["id"], "needs-human", needs_human_reason="submit-ambiguous")
        code, receipt = gh.attempt(self.home, "j1", self.form_hash, conn=conn, page_open=lambda url: FakePage(), port=9222)
        self.assertEqual((code, receipt["status"]), (1, "refused"), receipt)

    def test_the_click_happens_exactly_once(self):
        page = FakePage()
        self.attempt(page)
        self.assertEqual(page.evaluated.count(gh.CLICK_JS), 1)

    def test_no_submit_control_is_ambiguous_never_retried(self):
        page = FakePage(click=False)
        code, receipt = self.attempt(page)
        self.assertEqual((code, receipt["status"]), (1, "ambiguous"))
        self.assertIn("no enabled Submit control", receipt["reason"])
        self.assertEqual(page.evaluated.count(gh.CLICK_JS), 1)

    def test_no_confirmation_is_ambiguous_and_the_page_is_still_screenshotted(self):
        page = FakePage(state={"href": URL, "text": "Working...", "password": False, "captcha": False})
        with mock.patch.object(gh, "confirm_or_fail", side_effect=gh.Ambiguous("no confirmation")):
            code, receipt = self.attempt(page)
        self.assertEqual((code, receipt["status"], receipt["reason"]), (1, "ambiguous", "no confirmation"))
        self.assertIn(("Page.captureScreenshot", {"format": "png"}), page.calls)

    def test_a_live_form_that_differs_is_refused_before_anything_is_typed_or_clicked(self):
        changed = [dict(FIELDS[0], label="Given name"), FIELDS[1]]
        page = FakePage(live=changed)
        code, receipt = self.attempt(page)
        self.assertEqual((code, receipt["status"]), (1, "refused"))
        self.assertIn("form-changed", receipt["reason"])
        self.assertEqual(page.filled, {})
        self.assertEqual(page.evaluated.count(gh.CLICK_JS), 0)

    def test_a_packet_hash_that_is_not_the_door_pin_is_refused_without_opening_a_page(self):
        opened = []
        code, receipt = gh.attempt(self.home, "j1", "a" * 64, page_open=lambda url: opened.append(url) or FakePage(), port=9222)
        self.assertEqual((code, receipt["status"]), (1, "refused"))
        self.assertIn("does not match", receipt["reason"])
        self.assertEqual(opened, [])

    def test_the_apply_kill_switch_refuses_before_the_packet_is_read(self):
        (self.home / "state").mkdir()
        (self.home / "state" / "apply-off.txt").write_text("off", encoding="utf-8")
        page = FakePage()
        code, receipt = self.attempt(page)
        self.assertEqual((code, receipt["status"], receipt["reason"]), (1, "refused", "the apply kill switch is on"))
        self.assertEqual((page.filled, page.closes), ({}, 0))

    def test_a_captcha_on_the_page_before_filling_is_ambiguous(self):
        page = FakePage(state={"href": URL, "text": "Apply", "password": False, "captcha": True})
        code, receipt = self.attempt(page)
        self.assertEqual((code, receipt["status"]), (1, "ambiguous"))
        self.assertIn("captcha", receipt["reason"])

    def test_usage_errors_get_no_receipt(self):
        code, receipt = gh.attempt(self.home, "../bad", self.form_hash)
        self.assertEqual((code, receipt), (2, None))
        self.assertFalse((self.home / "receipts").exists())

    def test_a_missing_packet_is_refused_with_a_pointer_to_the_builder(self):
        (self.home / "staging" / "j1" / "submit-packet.json").unlink()
        code, receipt = self.attempt(FakePage())
        self.assertEqual((code, receipt["status"]), (1, "refused"))
        self.assertIn("build_packet.py", receipt["reason"])


class MultiAtsTests(unittest.TestCase):
    """The same one-attempt submitter serves Lever and Ashby application hosts, not only Greenhouse."""

    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = Path(self._t.name)
        self.addCleanup(self._t.cleanup)
        patcher = mock.patch.object(gh.cdp, "browser_version", lambda *a, **k: {"Browser": "fake"})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_form_url_maps_a_greenhouse_job_to_its_embed_form(self):
        # 2026-12-05: a board's API links the company's own page (?gh_jid=); Coinbase's 403s on the job-boards path but the
        # embed form for the same board answers 200 with a real <form id="application-form">. And the board's job page is the
        # posting with an Apply control, not the form, so even an ATS-hosted job path maps to the form.
        coinbase = "https://www.coinbase.com/careers/positions/8144836?gh_jid=8144836"
        embed = "https://job-boards.greenhouse.io/embed/job_app?for=coinbase&token=8144836"
        self.assertEqual(gh.form_url("greenhouse:coinbase:8144836", coinbase), embed)
        ats = "https://job-boards.greenhouse.io/twilio/jobs/7782805"
        self.assertEqual(gh.form_url("greenhouse:twilio:7782805", ats),
                         "https://job-boards.greenhouse.io/embed/job_app?for=twilio&token=7782805")
        self.assertEqual(gh.form_url("greenhouse:twilio:7782805", "https://job-boards.greenhouse.io/embed/job_app?for=twilio&token=7782805"),
                         "https://job-boards.greenhouse.io/embed/job_app?for=twilio&token=7782805")   # already the form: unchanged
        self.assertEqual(gh.form_url("lever:acme:abc", "https://jobs.lever.co/acme/abc"), "https://jobs.lever.co/acme/abc")
        self.assertEqual(gh.form_url("j1", "https://careers.example.org/1"), "https://careers.example.org/1")  # not a Greenhouse id

    def test_allowed_url_covers_lever_and_ashby_and_refuses_lookalikes(self):
        self.assertTrue(gh.allowed_url("https://jobs.lever.co/acme/abc-123/apply"))
        self.assertTrue(gh.allowed_url("https://jobs.ashbyhq.com/Acme/abc/application"))
        self.assertTrue(gh.allowed_url("https://boards.greenhouse.io/acme/jobs/1"))
        self.assertFalse(gh.allowed_url("https://jobs.lever.co.evil.example/apply"))
        self.assertFalse(gh.allowed_url("https://jobs.ashbyhq.com@" + "evil.example/x"))
        self.assertFalse(gh.allowed_url("http://jobs.lever.co/acme/abc"))
        self.assertFalse(gh.allowed_url("https://jobs.lever.co:8443/acme/abc"))
        self.assertFalse(gh.allowed_url("https://boards.greenhouse.io.evil.example/jobs/1"))

    def test_build_packet_accepts_lever_and_ashby_urls(self):
        for job, url in (("j2", "https://jobs.lever.co/acme/abc-123/apply"),
                         ("j3", "https://jobs.ashbyhq.com/Acme/abc/application")):
            packet, _path = build_packet.build(self.home, job, {"fields": FIELDS}, url, "Acme", "Engineer")
            self.assertEqual(packet["url"], url)

    def _attempt_on(self, job, url, confirm_text):
        packet, path = build_packet.build(self.home, job, {"fields": FIELDS}, url, "Acme", "Engineer")
        build_packet.write_packet(packet, path)
        page = FakePage(state={"href": url, "text": confirm_text, "password": False, "captcha": False})
        return gh.attempt(self.home, job, packet["form_hash"], page_open=lambda u: page, port=9222), page

    def test_a_lever_confirmation_is_submitted(self):
        (code, receipt), page = self._attempt_on(
            "j2", "https://jobs.lever.co/acme/abc-123/apply", "Your application has been submitted!")
        self.assertEqual((code, receipt["status"]), (0, "submitted"))
        self.assertEqual(page.evaluated.count(gh.CLICK_JS), 1)

    def test_an_ashby_confirmation_is_submitted(self):
        (code, receipt), page = self._attempt_on(
            "j3", "https://jobs.ashbyhq.com/Acme/abc/application", "Thanks for applying")
        self.assertEqual((code, receipt["status"]), (0, "submitted"))
        self.assertEqual(page.evaluated.count(gh.CLICK_JS), 1)

    def test_a_lever_error_banner_is_ambiguous_not_submitted(self):
        (code, receipt), _page = self._attempt_on(
            "j4", "https://jobs.lever.co/acme/abc-123/apply", "Submission failed. Please correct the errors.")
        self.assertEqual((code, receipt["status"]), (1, "ambiguous"))


if __name__ == "__main__":
    unittest.main()
