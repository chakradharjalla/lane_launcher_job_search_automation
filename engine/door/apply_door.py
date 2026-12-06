#!/usr/bin/env python3
"""The one guarded door through which an application may be submitted.

Structure follows the merge door of the source launcher: modes list / dry-run / single-item /
ready, exit codes 0 ok, 1 refused (reason line), 3 usage or error, every call appended to
$JOBPILOT_HOME/logs/applications.log, all policy constants in one block at the top.

  --list                         every open job with the door's verdict; changes nothing
  --ready                        only the jobs that pass every check now, with the exact command
  --job ID --form-hash H         check one job and (when allowed) submit it
  --job ID --form-hash H --dry-run   say what would happen, change nothing
  --snapshot FILE                optional: the live form as JSON {"fields": [{label, name, type, required, value, source, answer_key?}]}
                                 (at most 1 MB), re-hashed, compared with the stored hash and values, and re-validated here

The state folder is FIXED to $JOBPILOT_HOME/state (default ~/.jobpilot) and is NOT a parameter:
a caller-chosen folder would let a model point the kill switch and the caps at an empty one.
The click itself is not implemented here: the Submitter hook runs the command in state/submitter.txt,
called as `<command> -- <job id> <form hash>`. With no submitter configured the door refuses
(no-submitter-configured) before it changes anything.

A job that was submitted (or may have been: a submit started and did not end clearly) is never submitted again: the door reads
the job's status, its application rows and its own log, and refuses `already-submitted` first of all, whatever else was rewritten since.
The site allowlist reads the host of the job URL only (https, no userinfo, no odd port), never the `site` field a lane wrote.

One door call at a time: a non-blocking lock on state/door.lock covers evaluate -> submitter -> record, and a
second call is refused (door-busy, exit 1, nothing logged: the holder owns the log file). Job ids must match
JOB_ID_RE (exit 3) and form hashes FORM_HASH_RE (REFUSED bad-form-hash) before anything else happens.
"""
import argparse
import contextlib
import json
import os
import re
import shlex
import sqlite3
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "tools"))
sys.path.insert(0, str(HERE.parent / "submitter"))
import ledger  # noqa: E402
import greenhouse_submitter as gh  # noqa: E402
import validator  # noqa: E402

# ---------------------------------------------------------------- policy (the owner edits these)
GATES_PATH = HERE.parent.parent / "queue" / "gates.json"   # fixed, like the state folder
KILL_SWITCH = "apply-off.txt"
SUBMITTER_FILE = "submitter.txt"
OPEN_STATUSES = ("queued", "filled", "validated")           # jobs the door may look at
DONE_STATUSES = ledger.DONE_STATUSES                        # one definition, shared with the ledger CLI's refusal list
SUBMITTER_TIMEOUT_SECONDS = 600
SNAPSHOT_MAX_BYTES = 1_000_000
# What a bare name in gates.json autoSubmit.sites means: the domains its boards live on. A bare name not listed here matches nothing
# (write the domain instead, for example myworkdayjobs.com). A dotted entry is a domain: the host is it or a subdomain of it.
ATS_DOMAINS = {"greenhouse": ("greenhouse.io",), "lever": ("lever.co",), "ashby": ("ashbyhq.com",)}
HOST_RE = re.compile(r"[a-z0-9-]+(\.[a-z0-9-]+)+")
DOOR_APP_STATUSES = ("submitted", "submit-started", "confirmed", "submit-ambiguous", "replied")  # application rows that say a submit happened or may have
LOCK_FILE = "door.lock"
JOB_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]*")
FORM_HASH_RE = re.compile(r"[0-9a-f]{8,64}")

# Every reason the door can print after REFUSED / NEEDS-HUMAN (documented in README.md), in the order evaluate() checks them.
REASONS = ("kill-switch", "gates-invalid", "already-submitted", "held-by-flag", "frozen", "posting-closed", "already-applied", "not-eligible",
           "needs-human", "site-excluded", "site-not-allowed", "company-excluded", "score-below-min", "no-live-form-hash",
           "form-changed", "values-differ", "validator-fail", "validator-not-passed", "verifier-not-passed", "form-hash-mismatch",
           "pin-mismatch", "cap-per-hour", "cap-per-day", "cap-per-company-per-week", "autosubmit-disabled", "no-submitter-configured",
           "submit-ambiguous", "door-busy", "bad-form-hash")


def home_dir():
    return Path(os.environ.get("JOBPILOT_HOME") or Path.home() / ".jobpilot")


def utcnow():
    return datetime.now(timezone.utc)


def parse_time(s):
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


# ---------------------------------------------------------------- log (the caps read it)
def log_path(home):
    return Path(home) / "logs" / "applications.log"


def add_log(home, job_id, company, form_hash, result, reason="", now=None, snapshot=None):
    """One line: time|job|company|hash8|result|reason, and a seventh field (snapshot: none or given) when the call says it."""
    p = log_path(home)
    p.parent.mkdir(parents=True, exist_ok=True)
    line = "|".join([(now or utcnow()).strftime("%Y-%m-%dT%H:%M:%SZ"), job_id, re.sub(r"[|\r\n]", "/", company or ""),
                     (form_hash or "")[:8], result, reason.replace("|", "/").replace("\n", " ")] + ([snapshot] if snapshot else []))
    # read-only between the door's own writes, so a plain redirect from a session fails
    if p.exists():
        os.chmod(p, 0o600)
    try:
        with open(p, "a", encoding="utf-8", newline="\n") as fh:
            fh.write(line + "\n")
    finally:
        os.chmod(p, 0o444)


def read_log(home):
    p = log_path(home)
    return p.read_text(encoding="utf-8").splitlines() if p.exists() else []


def _started_submit(p):
    """A log line proving the click may have happened: submitted, submit-started, or needs-human after a started submit."""
    return p[4] in ("submitted", "submit-started") or (p[4] == "needs-human" and len(p) > 5 and "submit-ambiguous" in p[5])


def prior_submit(home, conn, job):
    """Why this job may already have been submitted, else ''. The job status can be re-queued and the application row rewritten
    (validate_form sets it back to validated), so the door's own log is read as well: a started submit stays in it for good.
    The operator's not-submitted resolution (ledger.resolve_ambiguous) ends the weight of the log lines older than itself."""
    job_id = job["id"]
    if job["status"] in DONE_STATUSES:
        return f"job is {job['status']}"
    marks = ",".join("?" * len(DOOR_APP_STATUSES))
    if conn.execute(f"SELECT 1 FROM applications WHERE job_id=? AND (status IN ({marks}) OR submitted IS NOT NULL)", (job_id, *DOOR_APP_STATUSES)).fetchone():
        return "an application row says submitted"
    cleared = ledger.cleared_at(conn, job_id) or ""
    for ln in read_log(home):
        p = ln.split("|")
        if len(p) >= 5 and p[1] == job_id and _started_submit(p) and p[0] > cleared:
            return "applications.log records a started submit"
    return ""


def cap_reason(lines, conn, company, caps, now):
    """Count started submits from the log and from the ledger. The same submit in both counts once, by (time, job id).
    Windows are rolling and end at `now`: a time in the future counts for nothing."""
    subs = {}
    for ln in lines:
        p = ln.split("|")
        if len(p) >= 5 and _started_submit(p):
            subs[(parse_time(p[0]), p[1])] = ledger.norm_company(p[2])
    for r in conn.execute("SELECT a.submitted, a.job_id, j.company FROM applications a JOIN jobs j ON j.id=a.job_id WHERE a.submitted IS NOT NULL"):
        subs[(parse_time(r["submitted"]), r["job_id"])] = ledger.norm_company(r["company"])
    inside = lambda span: [(k, c) for k, c in subs.items() if now - span < k[0] <= now]
    mine = ledger.norm_company(company)
    if len(inside(timedelta(hours=1))) >= int(caps["perHour"]):
        return "cap-per-hour"
    if len(inside(timedelta(hours=24))) >= int(caps["perDay"]):
        return "cap-per-day"
    if len([1 for _, c in inside(timedelta(days=7)) if c == mine]) >= int(caps["perCompanyPerWeek"]):
        return "cap-per-company-per-week"
    return ""


# ---------------------------------------------------------------- the decision
def _host(url):
    try:
        return (urlsplit(url or "").hostname or "").lower().rstrip(".")
    except ValueError:
        return ""


def _posting_host(url):
    """The host a posting URL really points at, lower-case, or '' when anything about it is odd: not https, userinfo, a port other than 443,
    a backslash, space or control character, a host that is not plain ASCII labels. This is the only thing the allowlist reads."""
    u = str(url or "")
    try:
        sp = urlsplit(u)
        host, port = (sp.hostname or "").lower().rstrip("."), sp.port
    except ValueError:
        return ""
    if sp.scheme != "https" or "@" in sp.netloc or port not in (None, 443) or re.search(r"[\\\s\x00-\x1f\x7f]", u):
        return ""
    return host if HOST_RE.fullmatch(host) else ""


def _allowed_host(entry, url):
    """One autoSubmit.sites entry against the job URL's host: the host is a domain the entry names, or a subdomain of it."""
    t = (entry or "").strip().lower()
    host = _posting_host(url)
    return bool(host) and any(host == d or host.endswith("." + d) for d in ((t,) if "." in t else ATS_DOMAINS.get(t, ())))


def _site_hit(token, job):
    """A dotted token (linkedin.com) is the host or a parent domain of it; a bare token (lever) is one whole label of
    the host or the job's `site` value. Same rule as Test-GateSiteMatch in gates.lib.ps1. Never the path or query."""
    t = (token or "").strip().lower()
    if not t:
        return False
    host, site = _host(job["url"]), (job["site"] or "").strip().lower()
    if "." in t:
        return host == t or host.endswith("." + t) or bool(site and (site == t or t.startswith(site + ".") or site.endswith("." + t)))
    return t in host.split(".") or t == site


def _values_differ(conn, job_id, fields):
    """True when a live field's value no longer hashes to the digest the ledger holds for that label on the current application
    (ledger.add_field). Labels with no digest are not compared (validate_form stores one per label on a PASS; a repeated label is stored as 'Label [n]' and skipped here)."""
    app = ledger.current_application(conn, job_id)
    if app is None:
        return False
    stored = {r["label"]: r["value_hash"] for r in conn.execute("SELECT label, value_hash FROM fields WHERE application_id=? ORDER BY id", (app["id"],))}
    return any(f.get("label") in stored and ledger.value_digest(f.get("value", "")) != stored[f["label"]] for f in fields)


def submitter_command(state):
    f = Path(state) / SUBMITTER_FILE
    return f.read_text(encoding="utf-8").strip() if f.exists() else ""


def load_resume(home):
    """The master resume text, profile/resume.txt or resume.md under the home folder; None when neither exists."""
    for name in ("resume.txt", "resume.md"):
        p = Path(home) / "profile" / name
        if p.is_file():
            return p.read_text(encoding="utf-8")
    return None


def evaluate(home, gates, conn, job_id, form_hash=None, snapshot_fields=None, answers=None, now=None, state_dir=None, resume_text=None):
    """Return '' when the door would submit now, else the first refusing reason (see REASONS)."""
    now = now or utcnow()
    state = Path(state_dir) if state_dir else Path(home) / "state"
    if (state / KILL_SWITCH).exists() or (state / "engine-off.txt").exists():   # engine-off stops everything, the door included
        return "kill-switch"
    job = conn.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
    if job is None:
        raise KeyError(job_id)
    if prior_submit(home, conn, job):  # before every other rule, and before anything that could change a row
        return "already-submitted"
    if job["hold"]:
        return "held-by-flag"
    if any(fz.get("id") == job_id for fz in gates.get("frozenItems", [])):
        return "frozen"
    if job["status"] == "closed":
        return "posting-closed"
    if job["status"] == "needs-human":
        return "needs-human"
    if job["status"] not in OPEN_STATUSES:
        return "not-eligible"
    if ledger.duplicate_posting(conn, job_id):  # the same posting under another row is done or in flight
        return "already-applied"
    auto = gates["autoSubmit"]
    enabled = auto["enabled"] is True  # anything but a real true is "off"
    for ex in gates.get("excludedSites", []):
        if _site_hit(ex["site"], job):
            return "site-excluded"
    form = gh.form_url(job["id"], job["url"])   # a Greenhouse posting linked from a company page is filled on Greenhouse's embed form
    if enabled and not any(_allowed_host(s, form) for s in auto.get("sites", [])):  # never the `site` field: a lane wrote it
        return "site-not-allowed"
    if any(ledger.norm_company(job["company"]) == ledger.norm_company(ex["company"]) for ex in gates.get("excludedCompanies", [])):
        return "company-excluded"
    if enabled and (job["score"] or 0) < auto.get("minScore", 0):
        return "score-below-min"
    live = validator.form_hash(snapshot_fields) if snapshot_fields is not None else job["form_hash"]
    if not live:
        return "no-live-form-hash"
    if snapshot_fields is not None:  # the live form was read again: it must be the form that was validated, with the values typed then
        if live != (job["form_hash"] or ""):
            return "form-changed"
        if _values_differ(conn, job_id, snapshot_fields):
            return "values-differ"
        # gated questions are re-checked against the explicit answers, not trusted from a record
        if validator.validate(snapshot_fields, answers or {}, gates, resume_text)["overall"] != "PASS":
            return "validator-fail"
    app = ledger.current_application(conn, job_id)
    if app is None or not app["validator_hash"]:
        return "validator-not-passed"
    if auto.get("requireVerifierPass", True) and not app["verifier_hash"]:
        return "verifier-not-passed"
    need = [app["validator_hash"]] + ([app["verifier_hash"]] if auto.get("requireVerifierPass", True) else [])
    if any(h != live for h in need):
        return "form-hash-mismatch"
    if form_hash is not None and form_hash != live:
        return "pin-mismatch"
    cap = cap_reason(read_log(home), conn, job["company"], gates["caps"], now)
    if cap:
        return cap
    if not enabled:
        return "autosubmit-disabled"
    if not submitter_command(state):  # nothing could click: refuse now, before any status changes
        return "no-submitter-configured"
    return ""


class DoorBusy(Exception):
    """Another door call holds the lock."""


@contextlib.contextmanager
def door_lock(home):
    """Exclusive, non-blocking lock on state/door.lock for the whole evaluate -> submitter -> record sequence."""
    p = Path(home) / "state" / LOCK_FILE
    p.parent.mkdir(parents=True, exist_ok=True)
    fh = open(p, "a+b")
    try:
        try:
            if os.name == "nt":
                import msvcrt
                fh.seek(0)
                msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise DoorBusy() from None
        try:
            yield
        finally:
            if os.name == "nt":
                fh.seek(0)
                msvcrt.locking(fh.fileno(), msvcrt.LK_UNLCK, 1)
    finally:
        fh.close()


def run_submitter(home, job_id, form_hash):
    """The Submitter hook. Returns (ok, detail). Never retried by the caller."""
    cmd = submitter_command(Path(home) / "state")
    if not cmd:
        return False, "no-submitter-configured"
    if not JOB_ID_RE.fullmatch(job_id) or not FORM_HASH_RE.fullmatch(form_hash):
        raise ValueError("job id or form hash is not in the allowed form")
    try:
        argv = shlex.split(cmd, posix=(os.name != "nt"))  # POSIX mode would eat the backslashes of a Windows path
        if os.name == "nt":  # non-POSIX mode keeps the quote marks: take them off
            argv = [a[1:-1] if len(a) > 1 and a[0] == a[-1] and a[0] in "\"'" else a for a in argv]
        r = subprocess.run([*argv, "--", job_id, form_hash], capture_output=True, text=True,  # "--": never an option
                           timeout=SUBMITTER_TIMEOUT_SECONDS, shell=False)
    except (OSError, subprocess.TimeoutExpired, ValueError) as e:
        return False, f"submit-ambiguous: {type(e).__name__}"
    return (r.returncode == 0, "submitted" if r.returncode == 0 else "submit-ambiguous: exit %d" % r.returncode)


def bad_args(job_id, form_hash):
    """None when both are well formed, else (exit code, line): a bad id is a usage error, a bad hash a refusal."""
    if not JOB_ID_RE.fullmatch(job_id or ""):
        return 3, "ERROR: the job id may only hold letters, digits and . _ : - and must start with a letter or digit."
    if not FORM_HASH_RE.fullmatch(form_hash or ""):
        return 1, f"REFUSED {job_id}: bad-form-hash. The form hash is 8 to 64 lowercase hex digits. Nothing was changed."
    return None


def submit_one(home, gates, conn, job_id, form_hash, dry_run=False, snapshot_fields=None, answers=None, now=None, resume_text=None):
    """The single-item mode. Returns (exit code, output line). One call at a time (door_lock)."""
    bad = bad_args(job_id, form_hash)
    if bad:
        return bad
    try:
        with door_lock(home):
            return _submit_locked(home, gates, conn, job_id, form_hash, dry_run, snapshot_fields, answers, now, resume_text)
    except DoorBusy:
        return 1, f"REFUSED {job_id}: door-busy. Another door call is running. Nothing was changed."


def _submit_locked(home, gates, conn, job_id, form_hash, dry_run, snapshot_fields, answers, now, resume_text):
    now = now or utcnow()  # one clock reading: every log line and the ledger's submit time of this call carry it
    job = conn.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
    company = job["company"] if job else ""
    snap = "snapshot: none" if snapshot_fields is None else "snapshot: given"
    log = lambda res, why="": add_log(home, job_id, company, form_hash, res, why, now, snap)
    why = evaluate(home, gates, conn, job_id, form_hash, snapshot_fields, answers, now, resume_text=resume_text)
    if dry_run:
        log("dryrun", why)
        return (1, f"WOULD REFUSE {job_id}: {why} (dry run, nothing changed).") if why else (0, f"WOULD SUBMIT {job_id} (dry run, nothing changed).")
    if why == "autosubmit-disabled":  # Rung 0: every check passed, record that, do not submit
        app = ledger.current_application(conn, job_id)
        ledger.set_app_status(conn, app["id"], "validated", form_hash=form_hash)
        ledger.set_status(conn, job_id, "validated")
        log("validated", why)
        return 1, f"REFUSED {job_id}: {why}. Validated and recorded; nothing was submitted."
    if why:
        log("refused", why)
        return 1, f"REFUSED {job_id}: {why}. Nothing was changed."
    # Pessimistic: needs-human BEFORE the click, so a crash or a hang can never lead to a second attempt.
    app = ledger.current_application(conn, job_id)
    ledger.set_status(conn, job_id, "needs-human", "submit started")
    log("submit-started")  # counts toward the caps from here: the click may happen
    ok, detail = run_submitter(home, job_id, form_hash)
    try:
        if ok:
            ledger.set_app_status(conn, app["id"], "submitted", submitted=now.strftime("%Y-%m-%dT%H:%M:%SZ"))
            ledger.set_status(conn, job_id, "submitted", internal=True)
            log("submitted")
            return 0, f"SUBMITTED {job_id}."
        reason = "no-submitter-configured" if detail == "no-submitter-configured" else "submit-ambiguous"
        ledger.set_app_status(conn, app["id"], "needs-human", needs_human_reason=detail)
        log("needs-human", detail)
        return 1, f"NEEDS-HUMAN {job_id}: {reason}. Not retried."
    except sqlite3.Error as e:  # the click may have happened and the ledger cannot say so: the job stays needs-human
        log("needs-human", f"submit-ambiguous: ledger-error {type(e).__name__}")
        return 1, f"NEEDS-HUMAN {job_id}: submit-ambiguous. Not retried."


def queue_lines(home, gates, conn, only_ready, now=None):
    marks = ",".join("?" * len(OPEN_STATUSES))
    out = []
    for j in conn.execute(f"SELECT id, company, title, form_hash FROM jobs WHERE status IN ({marks}) ORDER BY score DESC, id", OPEN_STATUSES):
        why = evaluate(home, gates, conn, j["id"], None, now=now)
        if why:
            if not only_ready:
                out.append(f"HELD {j['id']} ({j['company']}): {why}")
        else:
            out.append(f"READY {j['id']} ({j['company']}). Run exactly: python engine/door/apply_door.py --job {j['id']} --form-hash {j['form_hash']}")
    return out


def main(argv=None):
    p = argparse.ArgumentParser(prog="apply_door.py")
    p.add_argument("--list", action="store_true")
    p.add_argument("--ready", action="store_true")
    p.add_argument("--job")
    p.add_argument("--form-hash")
    p.add_argument("--snapshot")
    p.add_argument("--dry-run", action="store_true")
    try:
        a = p.parse_args(argv)
    except SystemExit as e:
        return 3 if e.code else 0
    if not (a.list or a.ready or (a.job and a.form_hash)):
        print("give --list, --ready, or --job and --form-hash (the form hash you evaluated)")
        return 3
    if not (a.list or a.ready):
        bad = bad_args(a.job, a.form_hash)
        if bad:
            print(bad[1])
            return bad[0]
    home = home_dir()  # read once: whoever starts this process chooses the state folder (see the tests)
    try:
        gates = validator.load_gates(GATES_PATH)
    except (OSError, ValueError) as e:
        print(f"REFUSED: gates-invalid ({e}). Nothing was changed.")
        return 1 if a.job else 3
    try:
        conn = ledger.connect(home)
        try:
            if a.list or a.ready:
                print("\n".join(queue_lines(home, gates, conn, a.ready and not a.list)))
                return 0
            fields = answers = resume = None
            if a.snapshot:
                if Path(a.snapshot).stat().st_size > SNAPSHOT_MAX_BYTES:
                    raise ValueError("the snapshot is over 1 MB")
                snap = json.loads(Path(a.snapshot).read_text(encoding="utf-8"))
                fields = snap["fields"] if isinstance(snap, dict) else snap
                if not isinstance(fields, list) or not all(isinstance(f, dict) for f in fields):
                    raise ValueError("the snapshot must hold a list of field objects")
                ans = home / "profile" / "answers.yaml"
                answers = validator.load_answers(ans) if ans.exists() else {}
                resume = load_resume(home)
            if not conn.execute("SELECT 1 FROM jobs WHERE id=?", (a.job,)).fetchone():
                print(f"ERROR: no such job {a.job}")
                return 3
            code, line = submit_one(home, gates, conn, a.job, a.form_hash, a.dry_run, fields, answers, resume_text=resume)
            print(line)
            return code
        finally:
            conn.close()
    except (OSError, ValueError, KeyError, RuntimeError, sqlite3.Error) as e:
        print(f"ERROR: {e}")
        return 3


if __name__ == "__main__":
    sys.exit(main())
