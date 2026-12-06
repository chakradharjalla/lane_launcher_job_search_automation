"""OPT-IN live-browser proof for the CDP submitter: a real Chromium-family browser (Edge or Chrome) over the
loopback DevTools port, against a local HTTPS fake application page. Skipped unless JOBPILOT_LIVE_BROWSER_TEST=1
(CI never sets it: no browser there). Proves the transport, filling, file upload, one click and evidence capture
against a real browser engine; it does NOT prove a live Greenhouse portal (the loopback test switch is used).

Run: $env:JOBPILOT_LIVE_BROWSER_TEST=1; python -I -m unittest discover -s tests/py -t tests/py -p "test_submitter_live_browser.py"
Optional: JOBPILOT_BROWSER_EXE=<path to msedge/chrome>, JOBPILOT_BROWSER_PORT (default 9223).
"""
import json
import os
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "engine" / "tools"))
sys.path.insert(0, str(ROOT / "engine" / "submitter"))
import cdp  # noqa: E402
import greenhouse_submitter as gs  # noqa: E402
import ledger  # noqa: E402
import validator  # noqa: E402

JOB = "greenhouse:demo:1"
URL = "https://127.0.0.1/jobs/1"
PAGE = """<!doctype html><html><body>
<h1>Backend Engineer</h1>
<form id="app" onsubmit="return false">
<label for="first_name">First name</label><input id="first_name" name="first_name" type="text" required>
<label for="email">Email</label><input id="email" name="email" type="email" required>
<label for="work_auth">Work authorization</label>
<select id="work_auth" name="work_auth" required><option value="">Select</option><option value="Yes">Yes</option><option value="No">No</option></select>
<label for="resume">Resume</label><input id="resume" name="resume" type="file" required>
<button id="submit_app" type="button">Submit Application</button>
</form>
<script>
document.getElementById('submit_app').addEventListener('click', () => {
  document.body.innerHTML = '<h1>Thank you</h1><p>Your application has been submitted.</p>';
});
</script></body></html>"""


class _Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = PAGE.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def _browser_exe():
    cand = os.environ.get("JOBPILOT_BROWSER_EXE")
    if cand:
        return cand
    for p in (r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
              r"C:\Program Files\Google\Chrome\Application\chrome.exe",
              "/usr/bin/google-chrome", "/usr/bin/chromium", "/usr/bin/microsoft-edge"):
        if Path(p).is_file():
            return p
    return shutil.which("msedge") or shutil.which("google-chrome") or shutil.which("chromium")


@unittest.skipUnless(os.environ.get("JOBPILOT_LIVE_BROWSER_TEST") == "1", "set JOBPILOT_LIVE_BROWSER_TEST=1 for the live-browser proof")
class LiveBrowserSubmitterTest(unittest.TestCase):
    def test_submit_against_a_real_browser_engine(self):
        exe = _browser_exe()
        if not exe:
            self.skipTest("no Edge/Chrome found (set JOBPILOT_BROWSER_EXE)")
        self.assertTrue(shutil.which("openssl") or Path(r"C:\Program Files\Git\usr\bin\openssl.exe").is_file(),
                        "openssl is needed for the loopback certificate")
        home = Path(tempfile.mkdtemp(prefix="submitter-live-"))
        staging = home / "staging" / JOB.replace(":", "_")
        staging.mkdir(parents=True)
        resume = staging / "resume.pdf"
        resume.write_bytes(b"%PDF-1.4 fake resume for the live-browser proof\n")
        fields = [
            {"label": "First name", "name": "first_name", "type": "text", "required": True, "value": "Jane"},
            {"label": "Email", "name": "email", "type": "email", "required": True, "value": "jane@example.com"},
            {"label": "Work authorization", "name": "work_auth", "type": "select", "required": True, "value": "Yes"},
            {"label": "Resume", "name": "resume", "type": "file", "required": True, "value": ""},
        ]
        form_hash = validator.form_hash(fields)
        packet = {"job_id": JOB, "form_hash": form_hash, "url": URL, "company": "DemoCo",
                  "title": "Backend Engineer", "fields": fields, "files": {"resume": str(resume)}}
        (staging / "submit-packet.json").write_text(json.dumps(packet, indent=2), encoding="utf-8")
        conn = ledger.connect(home)
        ledger.add_job(conn, {"id": JOB, "company": "DemoCo", "title": "Backend Engineer",
                              "url": URL, "status": "discovered"}, internal=True)
        conn.execute("UPDATE jobs SET status='validated' WHERE id=?", (JOB,))
        conn.commit()

        cert, key = home / "cert.pem", home / "key.pem"
        openssl = shutil.which("openssl") or r"C:\Program Files\Git\usr\bin\openssl.exe"
        subprocess.run([openssl, "req", "-x509", "-newkey", "rsa:2048", "-keyout", str(key), "-out", str(cert),
                        "-days", "2", "-nodes", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"],
                       check=True, capture_output=True, timeout=60)
        httpd = ThreadingHTTPServer(("127.0.0.1", 443), _Handler)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cert, key)
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()

        port = int(os.environ.get("JOBPILOT_BROWSER_PORT") or 9223)
        proc = subprocess.Popen([exe, "--headless=new", f"--remote-debugging-port={port}",
                                 f"--user-data-dir={home / 'browser-profile'}", "--ignore-certificate-errors",
                                 "--no-first-run", "--disable-gpu", "about:blank"],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        old_env = {k: os.environ.get(k) for k in ("JOBPILOT_HOME", "JOBPILOT_BROWSER_PORT", "JOBPILOT_SUBMITTER_TEST_LOCAL")}
        try:
            os.environ.update(JOBPILOT_HOME=str(home), JOBPILOT_BROWSER_PORT=str(port), JOBPILOT_SUBMITTER_TEST_LOCAL="1")
            version = None
            for _ in range(60):
                try:
                    version = cdp.browser_version(port)
                    break
                except Exception:  # noqa: BLE001 - browser still starting
                    time.sleep(0.5)
            self.assertIsNotNone(version, "browser DevTools port never came up")
            self.assertTrue(version.get("Browser"), version)
            code, receipt = gs.attempt(home, JOB, form_hash, conn=conn)
            self.assertEqual(code, 0, receipt)
            self.assertEqual(receipt["status"], "submitted")
            folder = Path(home) / "receipts" / JOB.replace(":", "_")
            shots = list(folder.rglob("shot.png"))
            self.assertTrue(shots and shots[0].stat().st_size > 0, "screenshot evidence missing")
            conf = list(folder.rglob("confirmation.txt"))
            self.assertIn("submitted", conf[0].read_text(encoding="utf-8").lower())
        finally:
            conn.close()
            for k, v in old_env.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except Exception:  # noqa: BLE001
                proc.kill()
            httpd.shutdown()


if __name__ == "__main__":
    unittest.main()
