#!/usr/bin/env python3
"""SQLite ledger for the job engine. All CLI output is JSON on stdout.

Usage: python ledger.py --home <HOME> <cmd> [...]     (see README.md)
Exit codes: 0 ok, 2 usage, 3 not found or refused.
There is no password column anywhere; fields hold a hash, never the plain value.

The CLI cannot set the statuses submitted, confirmed or replied (exit 3): only the door and the
follow-up lane's own code path do, through the Python API with internal=True. Nothing leaves one of
them through set-status either (exit 3): the sanctioned moves are record-outcome, the follow-up stage
close, and the operator's `resolve-ambiguous` for a submit the door could not confirm. Claims are one
conditional UPDATE inside BEGIN IMMEDIATE and expire after 420 minutes (as in pull.lib.ps1);
release only frees a claim the caller owns. A new job whose company, title and normalised url
match a row already in the ledger is not added (the answer says duplicate_of).
"""
import argparse
import contextlib
import hashlib
import json
import re
import sqlite3
import string
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import unquote, urlsplit, urlunsplit

STATUSES = ("discovered", "scored", "skipped", "tailored", "queued", "filled", "validated",
            "needs-human", "submitted", "confirmed", "failed", "closed", "replied")
# An application in one of these states blocks a second row for the same posting.
IN_FLIGHT = ("filled", "validated", "needs-human", "submitted")
DONE_STATUSES = ("submitted", "confirmed", "replied")   # the door's outcomes: the CLI may not set them
BLOCKING = IN_FLIGHT + ("confirmed", "replied")         # an application in any of these means "already applied or applying"
AUTO_ATS_DOMAINS = ("greenhouse.io", "lever.co", "ashbyhq.com")   # the hosts the door and the submitters accept (apply_door.ATS_DOMAINS)
AUTO_ID_PREFIXES = ("greenhouse", "lever", "ashby")                 # ats_discover ids: a board's careers-page link still has an ATS form (#21)
CLAIM_MAX_AGE_MINUTES = 420                              # same as $script:PullClaimMaxAgeMinutes in pull.lib.ps1
TIME_FORMAT = "%Y-%m-%dT%H:%M:%SZ"
_TIME_GLOB = "[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z"
JOB_COLS = ("id", "source", "company", "title", "url", "site", "location", "posted", "score",
            "score_reason", "status", "hold", "first_seen", "claimed_by", "claimed_at",
            "not_before", "form_hash")

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
  id TEXT PRIMARY KEY, source TEXT, company TEXT, title TEXT, url TEXT, site TEXT, location TEXT,
  posted TEXT, score REAL, score_reason TEXT, status TEXT NOT NULL DEFAULT 'discovered',
  hold INTEGER NOT NULL DEFAULT 0, first_seen TEXT, claimed_by TEXT, claimed_at TEXT,
  not_before TEXT, form_hash TEXT);
CREATE TABLE IF NOT EXISTS applications (
  id INTEGER PRIMARY KEY AUTOINCREMENT, job_id TEXT NOT NULL REFERENCES jobs(id), started TEXT,
  submitted TEXT, status TEXT NOT NULL, form_hash TEXT, resume_variant TEXT, confirmation_text TEXT,
  confirmation_email_id TEXT, screenshot_path TEXT, attempts INTEGER NOT NULL DEFAULT 0,
  needs_human_reason TEXT, validator_hash TEXT, verifier_hash TEXT);
CREATE TABLE IF NOT EXISTS fields (
  id INTEGER PRIMARY KEY AUTOINCREMENT, application_id INTEGER NOT NULL REFERENCES applications(id),
  label TEXT, value_source TEXT, value_hash TEXT);
CREATE TABLE IF NOT EXISTS accounts (
  id INTEGER PRIMARY KEY AUTOINCREMENT, site TEXT, company TEXT, email_alias TEXT, vault_handle TEXT,
  created TEXT, last_login TEXT);
CREATE TABLE IF NOT EXISTS events (
  id INTEGER PRIMARY KEY AUTOINCREMENT, time TEXT NOT NULL, lane TEXT, model TEXT, backend TEXT,
  action TEXT, result TEXT);
"""


class Refused(Exception):
    """Not found or refused: CLI exit 3."""


def now_iso():
    return datetime.now(timezone.utc).strftime(TIME_FORMAT)


@contextlib.contextmanager
def _write_txn(conn):
    """BEGIN IMMEDIATE ... COMMIT: the write lock is taken first, so a check and its write cannot be split."""
    if conn.in_transaction:
        conn.commit()
    conn.execute("BEGIN IMMEDIATE")
    try:
        yield
        conn.commit()
    except BaseException:
        conn.rollback()
        raise


# ---------------------------------------------------------------- one posting, however it was written
_TRACKING = ("ref", "src", "source", "gh_src", "lever-source")


def normalize_url(url):
    """Lower-case scheme and host, no fragment, no tracking params (utm_*, ref, src, source, gh_src,
    lever-source), the other params kept and sorted, no trailing slash."""
    u = str(url or "").strip()
    if not u:
        return ""
    try:
        sp = urlsplit(u)
    except ValueError:
        return u
    def tracking(param):
        name = re.sub(r"\[\]$", "", unquote(param.split("=", 1)[0]).lower())
        return name.startswith("utm_") or name in _TRACKING
    query = "&".join(sorted(p for p in sp.query.split("&") if p and not tracking(p)))
    return urlunsplit((sp.scheme.lower(), sp.netloc.lower(), sp.path.rstrip("/"), query, ""))


_COMPANY_SUFFIXES = ("inc", "llc", "ltd", "corp", "co", "gmbh")


def norm_company(name):
    """Case-folded, single-spaced, without trailing punctuation or a legal suffix (inc, llc, ltd, corp, co, gmbh)."""
    s = re.sub(r"\s+", " ", str(name or "").casefold()).strip()
    while True:
        t = s.rstrip(string.punctuation + " ")
        head, _, last = t.rpartition(" ")
        if head and last in _COMPANY_SUFFIXES:
            t = head
        if t == s:
            return s
        s = t


def _norm_title(title):
    return re.sub(r"\s+", " ", str(title or "").casefold()).strip()


def same_posting(a, b):
    """Two job rows (anything with url, company, title) for one posting: same normalised url, or same company and title."""
    ua = normalize_url(a["url"])
    if ua and ua == normalize_url(b["url"]):
        return True
    ca, ta = norm_company(a["company"]), _norm_title(a["title"])
    return bool(ca and ta and ca == norm_company(b["company"]) and ta == _norm_title(b["title"]))


def connect(home):
    home = Path(home)
    home.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(home / "ledger.db"))
    conn.row_factory = sqlite3.Row
    conn.executescript(SCHEMA)  # idempotent: CREATE IF NOT EXISTS
    _migrate(conn)
    return conn


# ---------------------------------------------------------------- v4 additions (evaluation, post-submit stage, drafts, snoozes)
STAGES = ("submitted", "acknowledged", "screening", "interview", "assessment", "offer", "rejected", "ghosted")
CLOSING_STAGES = ("rejected", "ghosted")                 # these also close the job (status closed, never a door-only status)
DRAFT_STATUSES = ("draft", "approved", "discarded")
_DRAFT_NEXT = {"draft": ("approved", "discarded"), "approved": ("discarded",), "discarded": ()}
DRAFT_KIND_RE = re.compile(r"[a-z][a-z0-9-]{0,39}")
_NEW_JOB_COLS = (("evaluation", "TEXT"), ("stage", "TEXT"), ("stage_since", "TEXT"))
V4_SCHEMA = """
CREATE TABLE IF NOT EXISTS drafts (
  id INTEGER PRIMARY KEY AUTOINCREMENT, job_id TEXT, kind TEXT, path TEXT, created TEXT, status TEXT);
CREATE TABLE IF NOT EXISTS snoozes (job_id TEXT PRIMARY KEY, until TEXT, note TEXT);
"""
EVAL_MAX = 20000


def _migrate(conn):
    """Add the v4 columns to a database made by an older version (rows kept) and create the v4 tables. Idempotent."""
    have = {r[1] for r in conn.execute("PRAGMA table_info(jobs)")}
    for col, typ in _NEW_JOB_COLS:
        if col not in have:
            try:
                conn.execute(f"ALTER TABLE jobs ADD COLUMN {col} {typ}")
            except sqlite3.OperationalError as e:
                if "duplicate column" not in str(e):  # another process added it between our check and our ALTER
                    raise
    conn.executescript(V4_SCHEMA)
    conn.commit()


# The current (newest) application's verifier pass, '' when none: the verify pull skips a row whose verifier_hash equals its form_hash.
_VERIFIER_COL = "COALESCE((SELECT a.verifier_hash FROM applications a WHERE a.job_id=jobs.id ORDER BY a.id DESC LIMIT 1), '') AS verifier_hash"


def _job(conn, job_id):
    row = conn.execute(f"SELECT *, {_VERIFIER_COL} FROM jobs WHERE id=?", (job_id,)).fetchone()
    if row is None:
        raise Refused(f"job not found: {job_id}")
    return row


def _check_status(status, internal):
    if status not in STATUSES:
        raise ValueError(f"unknown status: {status}")
    if status in DONE_STATUSES and not internal:
        raise Refused(f"status {status} is set only by the door, never through this command")


def auto_submittable(job):
    """True when the door could ever submit this posting: an ATS host the submitters accept, or an ats_discover id (#21).
    Anything else would burn a tailor and an apply-run model run and then be refused at the door, so it goes to a person instead."""
    host = (urlsplit(str(job.get("url") or "")).hostname or "").lower()
    return any(host == d or host.endswith("." + d) for d in AUTO_ATS_DOMAINS) or str(job.get("id") or "").split(":")[0] in AUTO_ID_PREFIXES


def add_job(conn, job, internal=False):
    if not isinstance(job, dict) or not job.get("id"):
        raise ValueError("job needs an id")
    _check_status(job.get("status", "discovered"), internal)
    row = {c: job.get(c) for c in JOB_COLS}
    row["status"] = row["status"] or "discovered"
    row["hold"] = int(bool(row["hold"]))
    row["first_seen"] = row["first_seen"] or now_iso()
    if row["url"]:
        row["url"] = normalize_url(row["url"])
    with _write_txn(conn):
        if row["url"] and _norm_title(row["title"]):  # the same company + title + url under another id is the same posting
            for r in conn.execute("SELECT id, url, company, title FROM jobs WHERE id<>?", (row["id"],)):
                if (normalize_url(r["url"]) == row["url"] and norm_company(r["company"]) == norm_company(row["company"])
                        and _norm_title(r["title"]) == _norm_title(row["title"])):
                    return {"id": row["id"], "added": False, "duplicate_of": r["id"]}
        cur = conn.execute(f"INSERT OR IGNORE INTO jobs ({','.join(JOB_COLS)}) VALUES ({','.join('?' * len(JOB_COLS))})",
                           [row[c] for c in JOB_COLS])
    return {"id": row["id"], "added": cur.rowcount == 1}


def set_status(conn, job_id, status, reason=None, internal=False):
    _check_status(status, internal)
    cur = _job(conn, job_id)["status"]
    if cur in DONE_STATUSES and not internal:  # a submit the door recorded is never undone by a status write (a re-queue would apply twice)
        raise Refused(f"job {job_id} is {cur}: a door-only status is never left through set-status (use record-outcome, or resolve-ambiguous for an unclear submit)")
    conn.execute("UPDATE jobs SET status=? WHERE id=?", (status, job_id))
    if status == "needs-human":
        conn.execute("UPDATE applications SET needs_human_reason=? WHERE job_id=? AND status IN %s" % (IN_FLIGHT,),
                     (reason, job_id))
    conn.execute("INSERT INTO events (time,lane,action,result) VALUES (?,?,?,?)",
                 (now_iso(), None, f"set-status:{job_id}", f"{status}" + (f": {reason}" if reason else "")))
    conn.commit()
    return {"id": job_id, "status": status}


OUTCOME_FROM = {"confirmed": ("submitted",), "replied": ("submitted", "confirmed")}


def record_outcome(conn, job_id, outcome, ref):
    """submitted -> confirmed -> replied, recorded by a deterministic watcher against a reference (a confirmation or message id).
    The only path besides the door that sets a door-only status; it moves a job forward only, never to or from anything else."""
    if outcome not in OUTCOME_FROM:
        raise ValueError(f"outcome must be one of {sorted(OUTCOME_FROM)}")
    if not isinstance(ref, str) or not ref.strip():
        raise Refused("an outcome needs a reference (the confirmation or message id)")
    job = _job(conn, job_id)
    if job["status"] not in OUTCOME_FROM[outcome]:
        raise Refused(f"job {job_id} is {job['status']}: {outcome} follows only {' or '.join(OUTCOME_FROM[outcome])}")
    return set_status(conn, job_id, outcome, f"ref {ref.strip()[:120]}", internal=True)


OPERATOR = "operator"                        # the lane name of events written by resolve_ambiguous: no lane server can write it
RESOLVE_OUTCOMES = ("submitted", "not-submitted")


def resolve_ambiguous(conn, job_id, outcome, note):
    """The operator's way out of a submit the door could not confirm (CLI only; no lane server offers it). `submitted` makes the job
    submitted for good; `not-submitted` puts it back to needs-human and records that the earlier log lines of this job no longer count
    (cleared_at), so the door may take it again once the owner re-queues it. Either way an event names the choice and the note."""
    if outcome not in RESOLVE_OUTCOMES:
        raise ValueError(f"outcome must be one of {RESOLVE_OUTCOMES}")
    if not isinstance(note, str) or not note.strip():
        raise ValueError("a note is required: say how you know")
    cur = _job(conn, job_id)["status"]
    if cur in DONE_STATUSES:
        raise Refused(f"job {job_id} is {cur}: nothing to resolve")
    note = " ".join(note.split())[:200]
    moved = set_status(conn, job_id, "submitted" if outcome == "submitted" else "needs-human", f"operator: {outcome}: {note}", internal=True)
    add_event(conn, OPERATOR, f"resolve-ambiguous:{job_id}", f"{outcome}: {note}")
    return moved


def cleared_at(conn, job_id):
    """Time of the operator's latest resolution of this job when it says not-submitted, else None. Only the operator lane counts."""
    row = conn.execute("SELECT time, result FROM events WHERE lane=? AND action=? ORDER BY id DESC LIMIT 1",
                       (OPERATOR, f"resolve-ambiguous:{job_id}")).fetchone()
    return row["time"] if row and (row["result"] or "").startswith("not-submitted:") else None


def claim(conn, job_id, run_id, now=None):
    """Take the job for run_id: free, already ours, or older than CLAIM_MAX_AGE_MINUTES. One conditional UPDATE."""
    now = now or datetime.now(timezone.utc)
    cutoff = (now - timedelta(minutes=CLAIM_MAX_AGE_MINUTES)).strftime(TIME_FORMAT)
    _job(conn, job_id)  # not found: Refused
    with _write_txn(conn):
        cur = conn.execute(
            "UPDATE jobs SET claimed_by=?, claimed_at=? WHERE id=? AND (claimed_by IS NULL OR claimed_by='' OR claimed_by=? "
            "OR (claimed_at GLOB ? AND claimed_at < ?))",  # a claim time that cannot be read stays active, as in pull.lib.ps1
            (run_id, now.strftime(TIME_FORMAT), job_id, run_id, _TIME_GLOB, cutoff))
        if cur.rowcount != 1:
            holder = conn.execute("SELECT claimed_by FROM jobs WHERE id=?", (job_id,)).fetchone()
            raise Refused(f"job {job_id} already claimed by {holder[0] if holder else 'another run'}")
    return {"id": job_id, "claimed_by": run_id}


def release(conn, job_id, run_id):
    """Free the claim only when run_id owns it (or nobody does)."""
    _job(conn, job_id)
    with _write_txn(conn):
        cur = conn.execute("UPDATE jobs SET claimed_by=NULL, claimed_at=NULL WHERE id=? AND (claimed_by IS NULL OR claimed_by='' OR claimed_by=?)",
                           (job_id, run_id))
        if cur.rowcount != 1:
            raise Refused(f"job {job_id} is claimed by another run")
    return {"id": job_id, "released": True}


LANES = ("discover", "score", "tailor", "apply-run", "verify", "followup", "interview-prep", "review")


def release_lane(conn, lane, except_run):
    """Launcher/operator only (no lane server offers it): free the claims earlier runs of one lane left behind. Run ids are
    '<lane>-<stamp>' and the launcher calls this right after it took the lane lock, so every other run of that lane is dead (#14)."""
    prefix = lane + "-"
    with _write_txn(conn):
        where = "substr(claimed_by, 1, ?) = ? AND claimed_by <> ?"
        ids = [r[0] for r in conn.execute(f"SELECT id FROM jobs WHERE {where} ORDER BY id", (len(prefix), prefix, except_run))]
        conn.execute(f"UPDATE jobs SET claimed_by=NULL, claimed_at=NULL WHERE {where}", (len(prefix), prefix, except_run))
    return {"released": ids}


def add_application(conn, job_id, status="filled", form_hash=None):
    job = _job(conn, job_id)
    marks = ",".join("?" * len(BLOCKING))
    with _write_txn(conn):
        for r in conn.execute(f"SELECT a.id, a.job_id, j.url, j.company, j.title FROM applications a JOIN jobs j ON j.id=a.job_id "
                              f"WHERE a.status IN ({marks})", BLOCKING).fetchall():
            if r["job_id"] == job_id or same_posting(job, r):
                raise Refused(f"application {r['id']} already in flight or done for this posting")
        cur = conn.execute("INSERT INTO applications (job_id,started,status,form_hash) VALUES (?,?,?,?)",
                           (job_id, now_iso(), status, form_hash))
    return {"application_id": cur.lastrowid, "job_id": job_id}


def duplicate_posting(conn, job_id):
    """Id of ANOTHER job row for the same posting that is done or has an application in flight, else None."""
    job = _job(conn, job_id)
    done, blocking = ",".join("?" * len(DONE_STATUSES)), ",".join("?" * len(BLOCKING))
    for r in conn.execute(f"SELECT j.id, j.url, j.company, j.title FROM jobs j WHERE j.id<>? AND (j.status IN ({done}) OR EXISTS "
                          f"(SELECT 1 FROM applications a WHERE a.job_id=j.id AND a.status IN ({blocking})))",
                          (job_id, *DONE_STATUSES, *BLOCKING)).fetchall():
        if same_posting(job, r):
            return r["id"]
    return None


def current_application(conn, job_id):
    return conn.execute("SELECT * FROM applications WHERE job_id=? ORDER BY id DESC LIMIT 1", (job_id,)).fetchone()


def set_app_status(conn, application_id, status, **cols):
    allowed = {"submitted", "confirmation_text", "screenshot_path", "needs_human_reason", "form_hash",
               "validator_hash", "verifier_hash", "confirmation_email_id", "resume_variant"}
    if status not in STATUSES or set(cols) - allowed:
        raise ValueError("bad status or column")
    sets = ", ".join(["status=?"] + [f"{c}=?" for c in cols])
    cur = conn.execute(f"UPDATE applications SET {sets} WHERE id=?", (status, *cols.values(), application_id))
    if cur.rowcount == 0:
        raise Refused(f"application not found: {application_id}")
    conn.commit()
    return {"application_id": application_id, "status": status}


def record_check(conn, job_id, kind, form_hash, result):
    """Record a validator/verifier verdict for a form hash on the job's current application."""
    if kind not in ("validator", "verifier") or result not in ("PASS", "FAIL"):
        raise ValueError("kind is validator|verifier, result is PASS|FAIL")
    if result == "PASS" and not str(form_hash or "").strip():
        raise ValueError("a PASS must carry the form hash it passed")
    app = current_application(conn, job_id)
    if app is None:
        app_id = add_application(conn, job_id)["application_id"]
    else:
        app_id = app["id"]
    # a FAIL clears the pass so an older PASS cannot be reused
    conn.execute(f"UPDATE applications SET {kind}_hash=? WHERE id=?", (form_hash if result == "PASS" else None, app_id))
    if str(form_hash or "").strip():
        conn.execute("UPDATE jobs SET form_hash=? WHERE id=?", (form_hash, job_id))
    conn.commit()
    return {"application_id": app_id, "kind": kind, "result": result, "form_hash": form_hash}


def value_digest(value):
    return hashlib.sha256(str(value).encode("utf-8")).hexdigest()


def add_field(conn, application_id, label, value_source, value):
    # only a hash is stored: the ledger never holds the plain answer
    h = value_digest(value)
    conn.execute("INSERT INTO fields (application_id,label,value_source,value_hash) VALUES (?,?,?,?)",
                 (application_id, label, value_source, h))
    conn.commit()
    return {"label": label, "value_hash": h}


def add_event(conn, lane, action, result, model=None, backend=None):
    conn.execute("INSERT INTO events (time,lane,model,backend,action,result) VALUES (?,?,?,?,?,?)",
                 (now_iso(), lane, model, backend, action, result))
    conn.commit()
    return {"ok": True}


def rows(cur):
    return [dict(r) for r in cur.fetchall()]


def list_jobs(conn, statuses=None, min_score=None, limit=None):
    q, args = f"SELECT *, {_VERIFIER_COL} FROM jobs WHERE 1=1", []
    if statuses:
        q += f" AND status IN ({','.join('?' * len(statuses))})"
        args += statuses
    if min_score is not None:
        q += " AND score >= ?"
        args.append(min_score)
    q += " ORDER BY score DESC, first_seen, id"
    if limit:
        q += " LIMIT ?"
        args.append(limit)
    return rows(conn.execute(q, args))


def events(conn, since=None, lane=None):
    q, args = "SELECT * FROM events WHERE 1=1", []
    if since:
        q += " AND time >= ?"
        args.append(since)
    if lane:
        q += " AND lane = ?"
        args.append(lane)
    return rows(conn.execute(q + " ORDER BY id", args))


def stats(conn):
    by = lambda t: {r[0]: r[1] for r in conn.execute(f"SELECT status, COUNT(*) FROM {t} GROUP BY status")}
    return {"jobs": by("jobs"), "applications": by("applications"),
            "events": conn.execute("SELECT COUNT(*) FROM events").fetchone()[0]}


def _no_constant(name):
    raise ValueError(f"{name} is not allowed in JSON")


def save_evaluation(conn, job_id, record_json_text, score=None, score_reason=None):
    """Store the (already validated) evaluation JSON on the job as canonical JSON. Optionally set score (0-100) and
    score_reason in the same write. It never changes the status: the caller does that through set_status."""
    if not isinstance(record_json_text, str) or len(record_json_text) > EVAL_MAX:
        raise ValueError(f"evaluation must be JSON text of at most {EVAL_MAX} characters")
    try:
        obj = json.loads(record_json_text, parse_constant=_no_constant)
    except ValueError as e:
        raise ValueError(f"evaluation is not valid JSON: {e}") from None
    if not isinstance(obj, dict):
        raise ValueError("evaluation must be a JSON object")
    if score is not None and (isinstance(score, bool) or not isinstance(score, (int, float)) or not 0 <= score <= 100):
        raise ValueError("score must be a number 0-100")
    _job(conn, job_id)
    conn.execute("UPDATE jobs SET evaluation=?, score=COALESCE(?, score), score_reason=COALESCE(?, score_reason) WHERE id=?",
                 (json.dumps(obj, sort_keys=True, separators=(",", ":")), score,
                  None if score_reason is None else str(score_reason)[:300], job_id))
    conn.execute("INSERT INTO events (time,lane,action,result) VALUES (?,?,?,?)",
                 (now_iso(), None, f"save-evaluation:{job_id}", "saved"))
    conn.commit()
    return {"id": job_id, "saved": True}


def set_stage(conn, job_id, stage, source_ref):
    """Record the post-submit pipeline stage (the P1 table), against a reference (a message or confirmation id).
    rejected and ghosted also close the job (internal: the one move out of a door-only status besides record_outcome); no stage ever sets a door-only status."""
    if stage not in STAGES:
        raise ValueError(f"stage must be one of {STAGES}")
    if not isinstance(source_ref, str) or not source_ref.strip():
        raise Refused("a stage change needs a reference (the message or confirmation id)")
    _job(conn, job_id)
    ref = source_ref.strip()[:120]
    conn.execute("UPDATE jobs SET stage=?, stage_since=? WHERE id=?", (stage, now_iso(), job_id))
    conn.execute("INSERT INTO events (time,lane,action,result) VALUES (?,?,?,?)",
                 (now_iso(), None, f"set-stage:{job_id}", f"{stage}: ref {ref}"))
    conn.commit()
    status = set_status(conn, job_id, "closed", f"{stage}: ref {ref}", internal=True)["status"] if stage in CLOSING_STAGES else _job(conn, job_id)["status"]
    return {"id": job_id, "stage": stage, "status": status}


def add_draft(conn, job_id, kind, path):
    """Register a drafted reply file (status draft). path is relative to the home folder and must lie under drafts/."""
    if not isinstance(kind, str) or not DRAFT_KIND_RE.fullmatch(kind):
        raise ValueError("kind must be lower-case letters, digits and hyphens, starting with a letter (40 characters at most)")
    parts = str(path).split("/")
    if (not isinstance(path, str) or len(path) > 300 or "\\" in path or len(parts) < 3 or parts[0] != "drafts"
            or any(p in ("", ".", "..") for p in parts) or ":" in path):
        raise ValueError("path must be relative, forward-slashed and under drafts/<job>/")
    _job(conn, job_id)
    cur = conn.execute("INSERT INTO drafts (job_id,kind,path,created,status) VALUES (?,?,?,?,'draft')",
                       (job_id, kind, path, now_iso()))
    conn.commit()
    return {"id": cur.lastrowid, "job_id": job_id, "kind": kind, "path": path, "status": "draft"}


def list_drafts(conn, job_id=None, status=None):
    q, args = "SELECT * FROM drafts WHERE 1=1", []
    if job_id is not None:
        q += " AND job_id=?"
        args.append(job_id)
    if status is not None:
        q += " AND status=?"
        args.append(status)
    return rows(conn.execute(q + " ORDER BY id", args))


def set_draft_status(conn, draft_id, status):
    """draft -> approved or discarded, approved -> discarded. Approving never sends anything: it is a bookkeeping flag."""
    if status not in DRAFT_STATUSES:
        raise ValueError(f"draft status must be one of {DRAFT_STATUSES}")
    if isinstance(draft_id, bool) or not isinstance(draft_id, int):
        raise ValueError("draft id must be an integer")
    row = conn.execute("SELECT * FROM drafts WHERE id=?", (draft_id,)).fetchone()
    if row is None:
        raise Refused(f"draft not found: {draft_id}")
    if status not in _DRAFT_NEXT.get(row["status"], ()):
        raise Refused(f"draft {draft_id} is {row['status']}: it cannot become {status}")
    conn.execute("UPDATE drafts SET status=? WHERE id=?", (status, draft_id))
    conn.execute("INSERT INTO events (time,lane,action,result) VALUES (?,?,?,?)",
                 (now_iso(), None, f"set-draft-status:{row['job_id']}", f"draft {draft_id}: {status}"))
    conn.commit()
    return {"id": draft_id, "status": status}


def _until(value):
    s = str(value).strip()
    for fmt in (TIME_FORMAT, "%Y-%m-%d"):
        try:
            return datetime.strptime(s, fmt).strftime(TIME_FORMAT)
        except ValueError:
            pass
    raise ValueError("until must be YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ")


def snooze(conn, job_id, until, note=None):
    """Hide a job from the review desk until a date (UTC). One snooze per job; a second call replaces it."""
    _job(conn, job_id)
    u = _until(until)
    conn.execute("INSERT OR REPLACE INTO snoozes (job_id,until,note) VALUES (?,?,?)",
                 (job_id, u, None if note is None else str(note)[:200]))
    conn.execute("INSERT INTO events (time,lane,action,result) VALUES (?,?,?,?)",
                 (now_iso(), None, f"snooze:{job_id}", f"until {u}"))
    conn.commit()
    return {"id": job_id, "until": u}


def unsnooze(conn, job_id):
    cur = conn.execute("DELETE FROM snoozes WHERE job_id=?", (job_id,))
    conn.commit()
    return {"id": job_id, "unsnoozed": cur.rowcount == 1}


def list_snoozes(conn, now=None):
    """All snoozes, or with now (a datetime) only those still running."""
    if now is None:
        return rows(conn.execute("SELECT * FROM snoozes ORDER BY until, job_id"))
    return rows(conn.execute("SELECT * FROM snoozes WHERE until > ? ORDER BY until, job_id", (now.strftime(TIME_FORMAT),)))


def build_parser():
    p = argparse.ArgumentParser(prog="ledger.py")
    p.add_argument("--home", required=True)
    sub = p.add_subparsers(dest="cmd", required=True)
    door_only = "submitted, confirmed and replied are refused here (exit 3): only the door sets them"
    sub.add_parser("init", help="create the database")
    s = sub.add_parser("add-job", help=f"add job(s) from JSON; {door_only}; a repeat of company+title+url is not added"); s.add_argument("--json", required=True)
    s = sub.add_parser("list-jobs"); s.add_argument("--status"); s.add_argument("--min-score", type=float); s.add_argument("--limit", type=int)
    s = sub.add_parser("get-job"); s.add_argument("id")
    s = sub.add_parser("set-status", help=f"set a job status; {door_only}; a job already in one of them cannot be moved out (exit 3)"); s.add_argument("id"); s.add_argument("status"); s.add_argument("--reason")
    s = sub.add_parser("claim", help="claim a job; a claim older than 420 minutes can be taken over"); s.add_argument("id"); s.add_argument("--run-id", required=True)
    s = sub.add_parser("release", help="release a claim; only the run that owns it can"); s.add_argument("id"); s.add_argument("--run-id", required=True)
    s = sub.add_parser("release-lane", help="launcher/operator: free claims left by dead earlier runs of one lane (run ids are <lane>-<stamp>); the run named in --except-run keeps its own")
    s.add_argument("--lane", required=True, choices=LANES); s.add_argument("--except-run", required=True)
    s = sub.add_parser("record-outcome", help="confirmed (after submitted) or replied (after submitted or confirmed), against a reference id; for the outcome watcher, not for lanes")
    s.add_argument("id"); s.add_argument("--outcome", required=True, choices=("confirmed", "replied")); s.add_argument("--ref", required=True)
    s = sub.add_parser("resolve-ambiguous", help="operator only: settle a job stuck after an unclear submit, as submitted or not-submitted, with a note; no lane server offers it")
    s.add_argument("id"); s.add_argument("--as", dest="outcome", required=True, choices=RESOLVE_OUTCOMES); s.add_argument("--note", required=True)
    s = sub.add_parser("events"); s.add_argument("--since"); s.add_argument("--lane")
    s = sub.add_parser("add-event"); s.add_argument("--lane", required=True); s.add_argument("--action", required=True)
    s.add_argument("--result", required=True); s.add_argument("--model"); s.add_argument("--backend")
    sub.add_parser("stats")
    # additive commands for the submit door
    s = sub.add_parser("add-application"); s.add_argument("job_id"); s.add_argument("--form-hash")
    s = sub.add_parser("record-check", help="record a validator or verifier verdict; a PASS needs a non-empty --form-hash")
    s.add_argument("job_id"); s.add_argument("--kind", required=True, choices=("validator", "verifier"))
    s.add_argument("--form-hash", required=True); s.add_argument("--result", required=True, choices=("PASS", "FAIL"))
    # v4: evaluation, post-submit stage, drafted replies, snoozes (none of them can set a door-only status)
    s = sub.add_parser("save-evaluation", help="store the validated evaluation JSON on a job; the status is not changed")
    s.add_argument("id"); s.add_argument("--json", required=True, help="file or - for stdin"); s.add_argument("--score", type=float); s.add_argument("--reason")
    s = sub.add_parser("set-stage", help="record a post-submit stage; rejected and ghosted also close the job; never sets a door-only status")
    s.add_argument("id"); s.add_argument("stage"); s.add_argument("--ref", required=True)
    s = sub.add_parser("add-draft", help="register a drafted reply file under drafts/ (status draft)")
    s.add_argument("job_id"); s.add_argument("--kind", required=True); s.add_argument("--path", required=True)
    s = sub.add_parser("list-drafts"); s.add_argument("--job"); s.add_argument("--status")
    s = sub.add_parser("set-draft-status", help="draft -> approved or discarded; approving sends nothing")
    s.add_argument("draft_id", type=int); s.add_argument("status")
    s = sub.add_parser("snooze", help="hide a job from the review desk until a date"); s.add_argument("id"); s.add_argument("--until", required=True); s.add_argument("--note")
    s = sub.add_parser("unsnooze"); s.add_argument("id")
    s = sub.add_parser("list-snoozes"); s.add_argument("--active", action="store_true", help="only snoozes still running")
    return p


def run(args):
    conn = connect(args.home)
    try:
        return _run(conn, args)
    finally:
        conn.close()  # Windows cannot delete an open db file


def _run(conn, args):
    c = args.cmd
    if c == "init":
        return {"ok": True, "db": str(Path(args.home) / "ledger.db")}
    if c == "add-job":
        text = sys.stdin.read() if args.json == "-" else Path(args.json).read_text(encoding="utf-8")
        data = json.loads(text)
        jobs = data if isinstance(data, list) else [data]
        for j in jobs:  # refuse the whole batch before adding any of it
            _check_status(j.get("status", "discovered") if isinstance(j, dict) else None, False)
        out = [add_job(conn, j) for j in jobs]
        return out if isinstance(data, list) else out[0]
    if c == "list-jobs":
        return list_jobs(conn, args.status.split(",") if args.status else None, args.min_score, args.limit)
    if c == "get-job":
        return dict(_job(conn, args.id))
    if c == "set-status":
        return set_status(conn, args.id, args.status, args.reason)
    if c == "claim":
        return claim(conn, args.id, args.run_id)
    if c == "release":
        return release(conn, args.id, args.run_id)
    if c == "release-lane":
        return release_lane(conn, args.lane, args.except_run)
    if c == "record-outcome":
        return record_outcome(conn, args.id, args.outcome, args.ref)
    if c == "resolve-ambiguous":
        return resolve_ambiguous(conn, args.id, args.outcome, args.note)
    if c == "events":
        return events(conn, args.since, args.lane)
    if c == "add-event":
        return add_event(conn, args.lane, args.action, args.result, args.model, args.backend)
    if c == "stats":
        return stats(conn)
    if c == "add-application":
        return add_application(conn, args.job_id, form_hash=args.form_hash)
    if c == "record-check":
        return record_check(conn, args.job_id, args.kind, args.form_hash, args.result)
    if c == "save-evaluation":
        text = sys.stdin.read() if args.json == "-" else Path(args.json).read_text(encoding="utf-8")
        return save_evaluation(conn, args.id, text, args.score, args.reason)
    if c == "set-stage":
        return set_stage(conn, args.id, args.stage, args.ref)
    if c == "add-draft":
        return add_draft(conn, args.job_id, args.kind, args.path)
    if c == "list-drafts":
        return list_drafts(conn, args.job, args.status)
    if c == "set-draft-status":
        return set_draft_status(conn, args.draft_id, args.status)
    if c == "snooze":
        return snooze(conn, args.id, args.until, args.note)
    if c == "unsnooze":
        return unsnooze(conn, args.id)
    if c == "list-snoozes":
        return list_snoozes(conn, datetime.now(timezone.utc) if args.active else None)


def main(argv=None):
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    try:
        out = run(args)
    except Refused as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return 3
    except (ValueError, OSError, sqlite3.Error) as e:  # bad status, bad JSON, unreadable file, locked db: a usage error
        print(json.dumps({"ok": False, "error": str(e)}))
        return 2
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
