"""build_packet: the one file the submitter reads. Run: python -I -m unittest discover -s tests/py"""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2] / "engine"
sys.path.insert(0, str(ROOT / "tools"))
import build_packet  # noqa: E402
import ledger  # noqa: E402
import validator  # noqa: E402

URL = "https://job-boards.greenhouse.io/acme/jobs/123"
FIELDS = [
    {"label": "First name", "name": "first_name", "type": "text", "required": True, "value": "Jane", "source": "answers", "answer_key": "contact.first"},
    {"label": "Email", "name": "email", "type": "email", "required": True, "value": "jane@example.com", "source": "answers", "answer_key": "contact.email"},
]


class BuildPacketTest(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = Path(self._t.name)
        self.addCleanup(self._t.cleanup)

    def build(self, **kw):
        args = {"home": self.home, "job_id": "j1", "snapshot": {"fields": FIELDS}, "url": URL}
        args.update(kw)
        return build_packet.build(**args)

    def test_packet_holds_the_fields_and_hashes_to_the_validated_form(self):
        packet, path = self.build(company="Acme", title="Engineer")
        build_packet.write_packet(packet, path)
        saved = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(saved["form_hash"], validator.form_hash(FIELDS))
        self.assertEqual((saved["job_id"], saved["company"], saved["title"]), ("j1", "Acme", "Engineer"))
        self.assertEqual(saved["files"], {})
        self.assertEqual(path, self.home / "staging" / "j1" / "submit-packet.json")

    def test_a_wrong_expected_hash_is_refused(self):
        with self.assertRaises(build_packet.Refused) as e:
            self.build(expect_form_hash="0" * 64)
        self.assertIn("form-changed", str(e.exception))

    def test_the_hash_ignores_values_so_a_retyped_answer_does_not_change_it(self):
        other = [dict(FIELDS[0], value="Janet"), FIELDS[1]]
        self.assertEqual(validator.form_hash(FIELDS), validator.form_hash(other))

    def test_a_required_empty_field_is_refused(self):
        fields = [dict(FIELDS[0], value="")]
        with self.assertRaises(build_packet.Refused) as e:
            self.build(snapshot={"fields": fields})
        self.assertIn("required field", str(e.exception))

    def test_a_non_greenhouse_url_is_refused(self):
        with self.assertRaises(build_packet.Refused) as e:
            self.build(url="https://evil.example/acme")
        self.assertIn("allowed ATS", str(e.exception))

    def test_a_loopback_url_needs_the_test_switch(self):
        old = os.environ.pop("JOBPILOT_SUBMITTER_TEST_LOCAL", None)
        try:
            with self.assertRaises(build_packet.Refused):
                self.build(url="https://127.0.0.1/x")
            os.environ["JOBPILOT_SUBMITTER_TEST_LOCAL"] = "1"
            packet, _ = self.build(url="https://127.0.0.1/x")
            self.assertEqual(packet["url"], "https://127.0.0.1/x")
        finally:
            os.environ.pop("JOBPILOT_SUBMITTER_TEST_LOCAL", None)
            if old is not None:
                os.environ["JOBPILOT_SUBMITTER_TEST_LOCAL"] = old

    def test_a_resume_inside_the_home_folder_is_recorded_and_one_outside_is_refused(self):
        (self.home / "docs").mkdir()
        resume = self.home / "docs" / "resume.pdf"
        resume.write_bytes(b"%PDF-1.4 test")
        fields = FIELDS + [{"label": "Resume", "name": "resume", "type": "file", "required": True, "value": "", "source": "resume"}]
        packet, _ = self.build(snapshot={"fields": fields}, resume=str(resume))
        self.assertEqual(packet["files"], {"resume": str(resume.resolve())})

        outside = Path(tempfile.gettempdir()) / "jp-resume-outside.pdf"
        outside.write_bytes(b"%PDF-1.4 test")
        self.addCleanup(lambda: outside.unlink(missing_ok=True))
        with self.assertRaises(build_packet.Refused) as e:
            self.build(snapshot={"fields": fields}, resume=str(outside))
        self.assertIn("outside the private home", str(e.exception))

    def test_a_file_field_naming_no_file_is_refused(self):
        fields = FIELDS + [{"label": "Resume", "name": "resume", "type": "file", "required": True, "value": "", "source": "resume"}]
        with self.assertRaises(build_packet.Refused) as e:
            self.build(snapshot={"fields": fields})
        self.assertIn("names no file", str(e.exception))

    def test_the_ledger_url_and_status_are_checked_when_a_connection_is_given(self):
        conn = ledger.connect(self.home)
        self.addCleanup(conn.close)
        ledger.add_job(conn, {"id": "j1", "company": "Acme", "title": "Engineer", "url": URL, "status": "queued", "score": 90})
        packet, _ = self.build(conn=conn)
        self.assertEqual(packet["url"], URL)
        with self.assertRaises(build_packet.Refused) as e:
            self.build(conn=conn, url="https://job-boards.greenhouse.io/acme/jobs/999")
        self.assertIn("ledger's URL", str(e.exception))
        ledger.set_status(conn, "j1", "needs-human")
        with self.assertRaises(build_packet.Refused) as e:
            self.build(conn=conn)
        self.assertIn("needs-human", str(e.exception))

    def test_a_bad_job_id_is_refused(self):
        with self.assertRaises(build_packet.Refused):
            self.build(job_id="../escape")

    def test_a_company_hosted_greenhouse_job_builds_a_packet_on_the_embed_form(self):
        # 2026-12-05: the board links the company's own careers page; the form is Greenhouse's, served at its embed page.
        conn = ledger.connect(self.home)
        self.addCleanup(conn.close)
        company = "https://www.coinbase.com/careers/positions/8144836?gh_jid=8144836"
        ledger.add_job(conn, {"id": "greenhouse:coinbase:8144836", "company": "Coinbase", "title": "Staff Data Engineer",
                              "url": company, "status": "queued", "score": 90})
        packet, _ = self.build(job_id="greenhouse:coinbase:8144836", url=company, conn=conn)
        self.assertEqual(packet["url"], "https://job-boards.greenhouse.io/embed/job_app?for=coinbase&token=8144836")
        with self.assertRaises(build_packet.Refused) as e:   # another board's form is not this job's URL
            self.build(job_id="greenhouse:coinbase:8144836", url="https://job-boards.greenhouse.io/embed/job_app?for=other&token=1", conn=conn)
        self.assertIn("ledger's URL", str(e.exception))

    def test_an_unreadable_snapshot_is_a_usage_error_from_main(self):
        bad = self.home / "bad.json"
        bad.write_text("{not json", encoding="utf-8")
        code = build_packet.main(["--home", str(self.home), "--job", "j1", "--snapshot", str(bad), "--url", URL])
        self.assertEqual(code, 2)


if __name__ == "__main__":
    unittest.main()
