#!/usr/bin/env python3
"""Review desk (guide Part P3): a localhost-only page and CLI over the parked queue, for a person.

Shows jobs in status needs-human (reason, posting link, screenshot, the exact unanswered question) and drafted
replies. Actions: answer, skip, snooze, open, approve-draft, discard-draft. It never submits and never calls the
door; it only reads and writes the ledger rows named below and one file under <home>/profile.

  answer         the text goes into the answer cache and, as an entry under `custom:`, into
                 <home>/profile/answers.pending.yaml. The owner approves by merging it into the real answers file;
                 the desk never opens that file.
  skip           status skipped
  snooze         hide the item for 1-90 days (the status does not change)
  open           print the posting url, only when it is http or https (with --open-browser, also open it)
  approve-draft  mark the draft row approved. Nothing is sent: copy it from the file and send it yourself.

Server rules: binds 127.0.0.1 only (there is no option to change that); the Host header must be 127.0.0.1:<port> or
localhost:<port> (DNS-rebinding defence); every POST needs the per-process CSRF token and, when sent, a same-origin
Origin; bodies over 64 KB and any type but application/x-www-form-urlencoded are refused; no JavaScript and no
external resource; every value is escaped.

Usage: python review_desk.py --home DIR (--serve [--port 8765] | --list | --answer ID KEY VALUE | --skip ID |
       --snooze ID DAYS | --open ID [--open-browser] | --approve-draft ID | --discard-draft ID)
Exit codes: 0 ok, 2 usage, 3 not found or refused. Output is JSON.
"""
import argparse
import hmac
import html
import json
import os
import re
import secrets
import socket
import sqlite3
import sys
import tempfile
import webbrowser
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import answer_cache  # noqa: E402
import ledger  # noqa: E402

HOST = "127.0.0.1"
PENDING_NAME = "answers.pending.yaml"
MAX_BODY = 64 * 1024
MAX_FIELDS = 20
FORM_TYPE = "application/x-www-form-urlencoded"
ANSWER_MAX = 2000
KEY_RE = re.compile(r"[A-Za-z][A-Za-z0-9_]{0,39}(?:\.[A-Za-z0-9_]{1,40}){0,4}")   # a simple dotted name
_CTRL = re.compile(r"[\x00-\x1f\x7f]")
_ANSWER_CTRL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")                     # a value may hold newlines and tabs
_QUESTION = re.compile(r"(?i)\b(?:needs-answer|unanswered(?: question)?)\s*[:\-]\s*(.+)")
HEADERS = (("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'"),
           ("X-Content-Type-Options", "nosniff"), ("Cache-Control", "no-store"), ("Referrer-Policy", "no-referrer"),
           ("X-Frame-Options", "DENY"))
CSS = ("body{font:16px/1.4 system-ui,sans-serif;max-width:56rem;margin:1.5rem auto;padding:0 1rem;color:#1a1a1a}"
       "section{border:1px solid #bbb;border-radius:6px;padding:.5rem 1rem;margin:1rem 0}"
       "dt{font-weight:600;float:left;clear:left;width:9rem}dd{margin:0 0 .25rem 9rem}"
       "form{display:inline-block;margin:.25rem .5rem .25rem 0}textarea,input[type=text]{font:inherit;width:22rem}"
       ".msg{background:#eef6ee;padding:.5rem 1rem;border-radius:6px}.err{background:#fbeaea}")


# ---------------------------------------------------------------- reading the queue
def question_of(reason):
    """The exact unanswered question a reason carries ('needs-answer: <question>'), or None. A bare category is not a question."""
    m = _QUESTION.search(reason or "")
    q = m.group(1).strip() if m else ""
    return q[:300] if (" " in q or q.endswith("?")) else None


def http_url(url):
    """The url when it is a plain http or https address, else None."""
    u = str(url or "").strip()
    if not u or _CTRL.search(u) or " " in u or "\\" in u:
        return None
    try:
        sp = urlsplit(u)
        return u if sp.scheme in ("http", "https") and sp.hostname else None
    except ValueError:
        return None


def _draft_file(home, rel):
    """The draft file for a drafts row path, only when it really lies under <home>/drafts."""
    try:
        base = (Path(home) / "drafts").resolve()
        p = (Path(home) / str(rel)).resolve()
    except (ValueError, OSError):
        raise ledger.Refused("draft path is not readable") from None
    if base not in p.parents:
        raise ledger.Refused("draft path is outside <home>/drafts")
    return p


def _reason(conn, job_id):
    app = ledger.current_application(conn, job_id)
    reason = app["needs_human_reason"] if app else None
    if not reason:
        ev = conn.execute("SELECT result FROM events WHERE action=? AND result LIKE 'needs-human%' ORDER BY id DESC LIMIT 1",
                          (f"set-status:{job_id}",)).fetchone()
        reason = ev[0].partition(":")[2].strip() if ev else None
    return reason or "unspecified"


def parked_items(conn, home, now=None):
    """{jobs: needs-human jobs not snoozed, drafts: draft replies, snoozed: how many are hidden}."""
    now = now or datetime.now(timezone.utc)
    hidden = {s["job_id"] for s in ledger.list_snoozes(conn, now)}
    jobs = []
    for j in ledger.list_jobs(conn, ["needs-human"]):
        if j["id"] in hidden:
            continue
        reason = _reason(conn, j["id"])
        app = ledger.current_application(conn, j["id"])
        jobs.append({"id": j["id"], "company": j["company"], "title": j["title"], "site": j["site"], "url": j["url"], "score": j["score"],
                     "reason": reason, "question": question_of(reason), "screenshot": (app["screenshot_path"] if app else None)})
    drafts = []
    for d in ledger.list_drafts(conn, status="draft"):
        try:
            _draft_file(home, d["path"])
        except ledger.Refused:
            continue
        job = conn.execute("SELECT company, title FROM jobs WHERE id=?", (d["job_id"],)).fetchone()
        drafts.append({**d, "company": job["company"] if job else None, "title": job["title"] if job else None})
    return {"jobs": jobs, "drafts": drafts, "snoozed": len({s["job_id"] for s in ledger.list_snoozes(conn, now)})}


# ---------------------------------------------------------------- actions
def _parked(conn, job_id):
    job = ledger._job(conn, job_id)
    if job["status"] != "needs-human":
        raise ledger.Refused(f"job {job_id} is {job['status']}: the desk only acts on parked (needs-human) jobs")
    return job


def _int(value, name, lo, hi):
    ok = (isinstance(value, int) and not isinstance(value, bool)) or (isinstance(value, str) and re.fullmatch(r"[0-9]{1,9}", value))
    if not ok or not lo <= int(value) <= hi:
        raise ValueError(f"{name} must be a whole number from {lo} to {hi}")
    return int(value)


def _queue_pending(home, key, value):
    """Add or replace one `custom:` entry in <home>/profile/answers.pending.yaml (JSON strings are valid YAML scalars)."""
    path = Path(home) / "profile" / PENDING_NAME
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = path.read_text(encoding="utf-8").splitlines() if path.exists() else [
        "# Queued by review_desk.py. Merge the entries you approve into answers.yaml under `custom:`, then delete them here.",
        "# The review desk never edits answers.yaml itself."]
    if "custom:" not in lines:
        lines.append("custom:")
    first = lines.index("custom:") + 1
    end = first
    while end < len(lines) and lines[end].startswith("  "):
        end += 1
    prefix = f"  {json.dumps(key)}: "
    entry = prefix + json.dumps(value, ensure_ascii=False)
    for i in range(first, end):
        if lines[i].startswith(prefix):
            lines[i] = entry
            break
    else:
        lines.insert(end, entry)
    fd, tmp = tempfile.mkstemp(dir=str(path.parent))  # write-then-rename so a crash never leaves half a file
    with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, path)


def act_answer(conn, home, job_id, key, value):
    if not isinstance(key, str) or not KEY_RE.fullmatch(key):
        raise ValueError("key must be a simple dotted name such as why_us or salary.expectation")
    if not isinstance(value, str):
        raise ValueError("answer must be text")
    value = value.replace("\r\n", "\n").strip()
    if not value or len(value) > ANSWER_MAX or _ANSWER_CTRL.search(value):
        raise ValueError(f"answer must be 1 to {ANSWER_MAX} characters of text")
    job = _parked(conn, job_id)
    question = question_of(_reason(conn, job["id"])) or key
    answer_cache.put(home, question, None, value, "custom")
    _queue_pending(home, key, value)
    ledger.add_event(conn, "review-desk", f"answer:{job_id}", f"queued {key}")  # the answer text itself stays out of the log
    return {"id": job_id, "key": key, "message": f"Answer saved to the cache and queued in profile/{PENDING_NAME}. Merge it into "
            f"answers.yaml (custom) yourself, then set the job back to queued."}


def act_skip(conn, job_id):
    _parked(conn, job_id)
    ledger.set_status(conn, job_id, "skipped", "skipped at the review desk")
    return {"id": job_id, "status": "skipped", "message": "Skipped."}


def act_snooze(conn, job_id, days, now=None):
    days = _int(days, "days", 1, 90)
    _parked(conn, job_id)
    until = ((now or datetime.now(timezone.utc)) + timedelta(days=days)).strftime(ledger.TIME_FORMAT)
    ledger.snooze(conn, job_id, until, "review desk")
    return {"id": job_id, "until": until, "message": f"Hidden until {until}."}


def act_open(conn, job_id, open_browser=False):
    url = http_url(ledger._job(conn, job_id)["url"])
    if url is None:
        raise ledger.Refused(f"job {job_id}: the posting address is not a plain http or https link")
    if open_browser:
        webbrowser.open(url)
    return {"id": job_id, "url": url, "message": url}


def act_draft(conn, home, draft_id, status):
    """Approve or discard a draft: the row changes, nothing is sent, no file is touched."""
    draft_id = _int(draft_id, "draft id", 1, 999_999_999)
    row = conn.execute("SELECT * FROM drafts WHERE id=?", (draft_id,)).fetchone()
    if row is None:
        raise ledger.Refused(f"draft not found: {draft_id}")
    path = _draft_file(home, row["path"])
    ledger.set_draft_status(conn, draft_id, status)
    msg = f"Approved. Nothing was sent: copy it from {path} and send it yourself." if status == "approved" else "Discarded. Nothing was sent or deleted."
    return {"id": draft_id, "status": status, "path": row["path"], "message": msg}


# ---------------------------------------------------------------- the page
def render_page(items, token, message=None, error=False):
    e = html.escape

    def form(action, ident, fields, button):
        return (f'<form method="post" action="/act"><input type="hidden" name="csrf" value="{e(token)}">'
                f'<input type="hidden" name="action" value="{action}"><input type="hidden" name="id" value="{e(str(ident))}">'
                f'{fields}<button type="submit">{button}</button></form>')

    out = [f'<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Review desk</title><style>{CSS}</style></head><body>',
           "<h1>Review desk</h1>", "<p>Nothing here submits an application. Approving a draft sends nothing.</p>"]
    if message:
        out.append(f'<p class="msg{" err" if error else ""}" role="status">{e(str(message))}</p>')
    jobs, drafts = items["jobs"], items["drafts"]
    if not jobs and not drafts:
        out.append("<p>Nothing is parked.</p>")
    out.append(f"<h2>Parked jobs ({len(jobs)})</h2>")
    for j in jobs:
        url = http_url(j["url"])
        link = f'<a href="{e(url)}" rel="noopener noreferrer">{e(url)}</a>' if url else e(str(j["url"] or "none"))
        out.append(f"<section><h3>{e(str(j['company'] or '(no company)'))} - {e(str(j['title'] or '(no title)'))}</h3><dl>"
                   f"<dt>Job</dt><dd><code>{e(j['id'])}</code> {e(str(j['site'] or ''))}</dd><dt>Reason</dt><dd>{e(j['reason'])}</dd>")
        if j["question"]:
            out.append(f"<dt>Question</dt><dd>{e(j['question'])}</dd>")
        out.append(f"<dt>Posting</dt><dd>{link}</dd>")
        if j["screenshot"]:
            out.append(f"<dt>Screenshot</dt><dd>{e(str(j['screenshot']))}</dd>")
        out.append("</dl>")
        out.append(form("answer", j["id"], '<label>Key <input type="text" name="key" maxlength="200" required></label> '
                        f'<label>Answer <textarea name="value" rows="2" maxlength="{ANSWER_MAX}" required></textarea></label>', "Queue answer"))
        out.append(form("snooze", j["id"], '<label>Days <input type="text" name="days" value="7" size="3" maxlength="2"></label>', "Snooze"))
        out.append(form("skip", j["id"], "", "Skip"))
        out.append("</section>")
    if items["snoozed"]:
        out.append(f"<p>{items['snoozed']} snoozed item(s) hidden.</p>")
    out.append(f"<h2>Draft replies ({len(drafts)})</h2>")
    for d in drafts:
        out.append(f"<section><h3>{e(d['kind'])} for {e(str(d['company'] or d['job_id']))}</h3><dl>"
                   f"<dt>File</dt><dd>{e(d['path'])}</dd><dt>Created</dt><dd>{e(str(d['created']))}</dd></dl>"
                   + form("approve-draft", d["id"], "", "Approve (sends nothing)") + form("discard-draft", d["id"], "", "Discard") + "</section>")
    out.append("</body></html>")
    return "".join(out)


# ---------------------------------------------------------------- the server
class Handler(BaseHTTPRequestHandler):
    server_version = "review-desk"
    sys_version = ""
    protocol_version = "HTTP/1.0"   # one request per connection
    timeout = 10

    def log_message(self, *args):
        pass

    # every response, errors included, goes through here so none misses a security header
    def _send(self, code, body, ctype="text/html; charset=utf-8"):
        data = body.encode("utf-8")
        self.send_response(code)
        for k, v in HEADERS:
            self.send_header(k, v)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if getattr(self, "command", None) != "HEAD":
            self.wfile.write(data)
        self.wfile.flush()
        if getattr(self, "command", None) == "POST":  # read what the client is still sending, so closing does not reset the connection mid-response
            try:
                self.connection.shutdown(socket.SHUT_WR)
                self.connection.settimeout(0.5)
                while self.connection.recv(65536):
                    pass
            except OSError:
                pass

    def send_error(self, code, message=None, explain=None):
        self.close_connection = True
        self._send(code, f"{code} {self.responses.get(code, ('error',))[0]}\n", "text/plain; charset=utf-8")

    def _page(self, code=200, message=None, error=False):
        conn = ledger.connect(self.server.home)
        try:
            body = render_page(parked_items(conn, self.server.home), self.server.token, message, error)
        finally:
            conn.close()
        self._send(code, body)

    def _host_ok(self):
        hosts = self.headers.get_all("Host") or []
        port = self.server.server_address[1]
        return len(hosts) == 1 and hosts[0].strip().lower() in (f"{HOST}:{port}", f"localhost:{port}")

    def do_GET(self):
        if not self._host_ok():
            return self.send_error(403)
        if self.path.split("?", 1)[0] != "/":
            return self.send_error(404)
        self._page()

    def do_POST(self):
        if not self._host_ok():
            return self.send_error(403)
        if self.path.split("?", 1)[0] != "/act":
            return self.send_error(404)
        port = self.server.server_address[1]
        origin = self.headers.get("Origin")
        if origin is not None and origin not in (f"http://{HOST}:{port}", f"http://localhost:{port}"):
            return self.send_error(403)
        if (self.headers.get("Content-Type") or "").split(";", 1)[0].strip().lower() != FORM_TYPE:
            return self.send_error(415)
        if self.headers.get("Transfer-Encoding") is not None:
            return self.send_error(400)
        length = (self.headers.get("Content-Length") or "").strip()
        if not length:
            return self.send_error(411)
        if not re.fullmatch(r"[0-9]{1,12}", length):
            return self.send_error(400)
        if int(length) > MAX_BODY:
            return self.send_error(413)
        raw = self.rfile.read(int(length))
        if len(raw) != int(length):
            return self.send_error(400)
        try:
            pairs = parse_qs(raw.decode("ascii"), keep_blank_values=True, errors="strict", max_num_fields=MAX_FIELDS)
        except ValueError:  # not ASCII, bad percent-encoding, too many fields
            return self.send_error(400)
        if any(len(v) != 1 for v in pairs.values()):
            return self.send_error(400)
        form = {k: v[0] for k, v in pairs.items()}
        if not hmac.compare_digest(form.get("csrf", "").encode("utf-8"), self.server.token.encode("ascii")):
            return self.send_error(403)
        conn = ledger.connect(self.server.home)
        try:
            self._act(conn, form)
        finally:
            conn.close()

    def _act(self, conn, form):
        home, action, ident = self.server.home, form.get("action"), form.get("id", "")
        try:
            if action == "answer":
                res = act_answer(conn, home, ident, form.get("key", ""), form.get("value", ""))
            elif action == "skip":
                res = act_skip(conn, ident)
            elif action == "snooze":
                res = act_snooze(conn, ident, form.get("days", ""))
            elif action in ("approve-draft", "discard-draft"):
                res = act_draft(conn, home, ident, "approved" if action == "approve-draft" else "discarded")
            else:
                raise ValueError("unknown action")
        except ValueError as ex:
            return self._page(400, str(ex), True)
        except ledger.Refused as ex:
            return self._page(404 if "not found" in str(ex) else 409, str(ex), True)
        except (OSError, sqlite3.Error) as ex:
            return self._page(500, f"could not complete that: {type(ex).__name__}", True)
        self._page(200, res["message"])

    def _no(self):
        self.send_error(405)

    do_HEAD = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = _no


class Server(ThreadingHTTPServer):
    allow_reuse_address = False   # on Windows a reusable port could be shared with another process
    daemon_threads = True


def make_server(home, port=8765):
    """A server bound to 127.0.0.1 (the only address there is) with a fresh CSRF token. Call serve_forever() on it."""
    srv = Server((HOST, port), Handler)
    srv.home = str(home)
    srv.token = secrets.token_urlsafe(32)
    return srv


# ---------------------------------------------------------------- CLI
def build_parser():
    p = argparse.ArgumentParser(prog="review_desk.py", allow_abbrev=False)
    p.add_argument("--home", required=True)
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--serve", action="store_true", help="serve the page on 127.0.0.1")
    g.add_argument("--list", action="store_true", help="print the parked items as JSON")
    g.add_argument("--answer", nargs=3, metavar=("ID", "KEY", "VALUE"), help="queue an answer in profile/answers.pending.yaml")
    g.add_argument("--skip", metavar="ID")
    g.add_argument("--snooze", nargs=2, metavar=("ID", "DAYS"), help="hide an item for 1-90 days")
    g.add_argument("--open", metavar="ID", help="print the posting url (http and https only)")
    g.add_argument("--approve-draft", metavar="DRAFT_ID", help="mark a draft approved; nothing is sent")
    g.add_argument("--discard-draft", metavar="DRAFT_ID")
    p.add_argument("--port", type=int, default=8765)
    p.add_argument("--open-browser", action="store_true", help="with --open: also open the page in the default browser")
    return p


def _run(args):
    if args.serve:
        if not 0 <= args.port <= 65535:
            raise ValueError("--port must be 0 to 65535")
        srv = make_server(args.home, args.port)
        print(json.dumps({"ok": True, "serving": f"http://{HOST}:{srv.server_address[1]}/", "stop": "Ctrl+C"}), flush=True)
        try:
            srv.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            srv.server_close()
        return None
    conn = ledger.connect(args.home)
    try:
        if args.list:
            return parked_items(conn, args.home)
        if args.answer:
            return act_answer(conn, args.home, *args.answer)
        if args.skip:
            return act_skip(conn, args.skip)
        if args.snooze:
            return act_snooze(conn, *args.snooze)
        if args.open:
            return act_open(conn, args.open, args.open_browser)
        return act_draft(conn, args.home, args.approve_draft or args.discard_draft, "approved" if args.approve_draft else "discarded")
    finally:
        conn.close()


def main(argv=None):
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    try:
        out = _run(args)
    except ledger.Refused as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return 3
    except (ValueError, OSError, sqlite3.Error) as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return 2
    if out is not None:
        print(json.dumps(out if args.list else {"ok": True, **out}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
