#!/usr/bin/env python3
"""Follow-up state machine (guide Part P1). Code moves the stage; a model only proposes a label.

The classifier is injected: classify(text) -> (label, confidence). This module never calls a model and never
opens a mailbox connection. Replies are drafts only: draft_reply writes a file and a ledger row for a person
to act on in the review desk. The only mail-shaped input is the local JSON index a separate read-only scan
writes; there is no function here that transmits anything, and the module imports no mail or network library
(test T17 checks the source).

  apply_label   a label below the threshold, an unknown label or an illegal move parks the job as needs-human
                (reason recorded, stage unchanged; a job the door marked submitted, confirmed or replied keeps that status
                and only an event records the reason); a legal move calls ledger.set_stage
  ghost_sweep   submitted or acknowledged with no event for ghost_days -> ghosted (and closed); a reply
                recorded by the read-only mailbox scan counts as activity, and a configured mailbox whose
                scan is missing or older than REPLY_INDEX_MAX_AGE_HOURS defers the sweep instead of guessing
  draft_reply   <home>/drafts/<job folder>/<kind>-<timestamp>.md plus a drafts row with status draft
"""
import argparse
import json
import re
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ledger  # noqa: E402

STATES = ("submitted", "acknowledged", "screening", "interview", "assessment", "offer", "rejected", "ghosted")
# The whole machine, as data: state -> states it may move to. Nothing moves back into submitted; rejected is final.
# A repeat of the current state is a quiet no-op, not a move. A late reply after ghosting can only be a rejection.
TRANSITIONS = {
    "submitted": frozenset({"acknowledged", "screening", "interview", "assessment", "offer", "rejected", "ghosted"}),
    "acknowledged": frozenset({"screening", "interview", "assessment", "offer", "rejected", "ghosted"}),
    "screening": frozenset({"interview", "assessment", "offer", "rejected"}),
    "interview": frozenset({"assessment", "offer", "rejected"}),
    "assessment": frozenset({"interview", "offer", "rejected"}),
    "offer": frozenset({"rejected"}),
    "rejected": frozenset(),
    "ghosted": frozenset({"rejected"}),
}
NOTIFY = ("screening", "interview", "assessment", "offer")   # a person should hear about these
SUBMITTED_STATUSES = ("submitted", "confirmed")              # the door's statuses that mean "applied, stage not yet recorded"
THRESHOLD = 0.7
GHOST_DAYS = 21
REPLY_INDEX = "state/mailbox-replies.json"   # written by engine/tools/mailbox_reader.py scan
REPLY_INDEX_MAX_AGE_HOURS = 48                     # older than this and the sweep will not ghost: it cannot see replies
BODY_MAX = 20000
JOB_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]*")


def classify_stub(email_text):
    """The placeholder classifier: it never decides anything, so every message is parked for a person."""
    return "unknown", 0.0


def _num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def current_stage(job):
    """The recorded stage; a job the door marked submitted or confirmed with no stage yet counts as submitted."""
    return job["stage"] or ("submitted" if job["status"] in SUBMITTED_STATUSES + ("replied",) else None)


def _park(conn, job_id, reason):
    if ledger._job(conn, job_id)["status"] in ledger.DONE_STATUSES:  # submitted is the door's word: a park there is an event, never a status
        ledger.add_event(conn, "followup", f"park-kept:{job_id}", f"followup: {reason}")
    else:
        ledger.set_status(conn, job_id, "needs-human", f"followup: {reason}")
    return {"ok": False, "parked": True, "job_id": job_id, "reason": reason, "changed": False, "events": [],
            "interview_prep_task": None, "negotiation_notes_task": None}


def apply_label(conn, job_id, label, confidence, source_ref, threshold=THRESHOLD):
    """Apply one classified message to a job. Never raises for a bad label or confidence: it parks the job."""
    if not _num(threshold) or not 0 < threshold <= 1:
        raise ValueError("threshold must be a number above 0 and at most 1")
    if not isinstance(source_ref, str) or not source_ref.strip():
        raise ledger.Refused("a stage change needs a reference (the message id)")
    job = ledger._job(conn, job_id)
    if not isinstance(label, str) or label not in STATES:
        return _park(conn, job_id, f"unknown-label {ascii(str(label)[:30])}")
    if not _num(confidence) or not 0 <= confidence <= 1:  # NaN fails the comparison
        return _park(conn, job_id, "bad-confidence")
    if confidence < threshold:
        return _park(conn, job_id, f"low-confidence {confidence:.2f} < {threshold:g} for {label}")
    cur = current_stage(job)
    if cur is None:
        return _park(conn, job_id, f"no-stage: job is {job['status']}, not submitted; got {label}")
    if label == cur and label != "submitted":  # a label of submitted is never legal, even from submitted
        return {"ok": True, "parked": False, "changed": False, "job_id": job_id, "from": cur, "stage": cur, "status": job["status"],
                "events": [], "interview_prep_task": None, "negotiation_notes_task": None}
    if label not in TRANSITIONS[cur]:
        return _park(conn, job_id, f"illegal-transition {cur} -> {label}")
    moved = ledger.set_stage(conn, job_id, label, source_ref)
    return {"ok": True, "parked": False, "changed": True, "job_id": job_id, "from": cur, "stage": label, "status": moved["status"],
            # category and company only: never a message body, an address or a link
            "events": [{"event": label, "job_id": job_id, "company": job["company"]}] if label in NOTIFY else [],
            "interview_prep_task": ({"lane": "interview-prep", "job_id": job_id, "company": job["company"], "local_model_only": True,
                                     "inputs": ["posting", "tailored-resume", "evaluation"]} if label == "interview" else None),
            "negotiation_notes_task": ({"lane": "negotiation-notes", "job_id": job_id, "company": job["company"], "draft_only": True}
                                       if label == "offer" else None)}


def classify_and_apply(conn, job_id, email_text, source_ref, classify=classify_stub, threshold=THRESHOLD):
    """Run the injected classifier on untrusted text and apply its answer. A failing or malformed classifier parks the job.
    The text is not stored anywhere."""
    try:
        label, confidence = classify(email_text)
    except Exception as e:  # noqa: BLE001 - whatever the classifier does, the answer is "a person looks"
        ledger._job(conn, job_id)
        return _park(conn, job_id, f"classifier-error {type(e).__name__}")
    return apply_label(conn, job_id, label, confidence, source_ref, threshold)


def _last_activity(conn, job):
    """Newest of: an event naming the job, its stage time, an application submit time, first seen."""
    like = "%:" + re.sub(r"([\\%_])", r"\\\1", job["id"])
    times = [conn.execute("SELECT MAX(time) FROM events WHERE action LIKE ? ESCAPE '\\'", (like,)).fetchone()[0],
             job["stage_since"], job["first_seen"],
             conn.execute("SELECT MAX(submitted) FROM applications WHERE job_id=?", (job["id"],)).fetchone()[0]]
    return max((t for t in times if isinstance(t, str) and t), default=None)  # all are UTC TIME_FORMAT strings: they sort as text


def ghost_sweep(conn, now, ghost_days=GHOST_DAYS, replies=None):
    """Close as ghosted every job still at submitted or acknowledged with no event for ghost_days. Returns their ids.
    A job waiting on a person (needs-human) is left alone. `replies` is {job id: reply time} from the last
    mailbox scan: a reply counts as activity, so the sweep never calls a job a ghost when it has one."""
    if isinstance(ghost_days, bool) or not isinstance(ghost_days, int) or ghost_days < 1:
        raise ValueError("ghost_days must be a whole number of days, 1 or more")
    if not isinstance(now, datetime):
        raise ValueError("now must be a datetime")
    replies = replies if isinstance(replies, dict) else {}
    cutoff = (now if now.tzinfo else now.replace(tzinfo=timezone.utc)).astimezone(timezone.utc) - timedelta(days=ghost_days)
    cutoff = cutoff.strftime(ledger.TIME_FORMAT)
    marks = ",".join("?" * len(SUBMITTED_STATUSES))
    candidates = conn.execute(
        f"SELECT * FROM jobs WHERE status<>'needs-human' AND (stage IN ('submitted','acknowledged') "
        f"OR (stage IS NULL AND status IN ({marks}))) ORDER BY id", SUBMITTED_STATUSES).fetchall()
    out = []
    for job in candidates:
        last = _last_activity(conn, job)
        reply = replies.get(job["id"])
        if isinstance(reply, str) and reply and (last is None or reply > last):
            last = reply
        if last is not None and last <= cutoff:
            ledger.set_stage(conn, job["id"], "ghosted", f"ghost-sweep: no event for {ghost_days} days")
            out.append(job["id"])
    return out


def reply_index(home, now, max_age_hours=REPLY_INDEX_MAX_AGE_HOURS):
    """The last scan's {job id: reply time}, or a deferral reason. Reads one local JSON file: no mail, no network.
    Returns (replies, reason): reason is '' when the index is fresh, else 'mailbox-not-checked' or 'mailbox-index-stale'."""
    p = Path(home) / REPLY_INDEX
    if not p.is_file():
        return {}, "mailbox-not-checked"
    try:
        raw = json.loads(p.read_text(encoding="utf-8"))
        scanned = raw.get("scanned_at")
        replies = {k: v for k, v in (raw.get("replies") or {}).items()
                   if isinstance(k, str) and isinstance(v, str) and len(v) >= 20}
    except (OSError, ValueError, AttributeError):
        return {}, "mailbox-index-stale"
    if not isinstance(scanned, str):
        return {}, "mailbox-index-stale"
    try:
        when = datetime.strptime(scanned, ledger.TIME_FORMAT).replace(tzinfo=timezone.utc)
    except ValueError:
        return {}, "mailbox-index-stale"
    age = (now if now.tzinfo else now.replace(tzinfo=timezone.utc)).astimezone(timezone.utc) - when
    if age > timedelta(hours=max_age_hours):
        return {}, "mailbox-index-stale"
    return replies, ""


def draft_reply(conn, home, job_id, kind, body):
    """Write a drafted reply for a person to read, edit and send themselves. Returns the drafts row."""
    if not isinstance(job_id, str) or not JOB_ID_RE.fullmatch(job_id) or len(job_id) > 200 or job_id.endswith("."):
        raise ValueError("job id must be letters, digits and . _ : - (starting with a letter or digit, not ending in a dot)")
    if not isinstance(kind, str) or not ledger.DRAFT_KIND_RE.fullmatch(kind):
        raise ValueError("kind must be lower-case letters, digits and hyphens, starting with a letter (40 characters at most)")
    if not isinstance(body, str) or not body.strip() or len(body) > BODY_MAX:
        raise ValueError(f"body must be text of 1 to {BODY_MAX} characters")
    ledger._job(conn, job_id)  # not found: Refused
    base = (Path(home) / "drafts").resolve()
    folder = (base / job_id.replace(":", "_")).resolve()  # ':' is not a legal folder character on Windows
    if folder.parent != base:
        raise ledger.Refused("the draft folder would be outside <home>/drafts")
    folder.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    for n in range(1, 1000):
        path = folder / (f"{kind}-{stamp}.md" if n == 1 else f"{kind}-{stamp}-{n}.md")
        try:
            f = open(path, "x", encoding="utf-8", newline="\n")  # exclusive: an existing draft is never overwritten
        except FileExistsError:
            continue
        break
    else:
        raise ledger.Refused("too many drafts in one second")
    with f:
        f.write(body)
    if base not in path.resolve().parents:  # belt and braces: the file really is under <home>/drafts
        path.unlink()
        raise ledger.Refused("the draft would be outside <home>/drafts")
    try:
        return ledger.add_draft(conn, job_id, kind, f"drafts/{folder.name}/{path.name}")
    except BaseException:
        path.unlink(missing_ok=True)
        raise


def main(argv=None):
    """The scheduled job engine/ghost-sweep.ps1: run ghost_sweep once on the ledger of --home and print
    {"ghosted": <count>} (plus "deferred" and "reason" when a configured mailbox was not checked recently)."""
    p = argparse.ArgumentParser(prog="followup_state.py")
    p.add_argument("--home", required=True)
    p.add_argument("--days", type=int, default=GHOST_DAYS)
    args = p.parse_args(argv)
    home = Path(args.home)
    now = datetime.now(timezone.utc)
    replies, reason = {}, ""
    if (home / "state" / "mailbox.json").is_file():
        replies, reason = reply_index(home, now)
        if reason:   # a configured mailbox that was not read recently means silence was never checked
            print(json.dumps({"ghosted": 0, "deferred": True, "reason": reason}))
            return 0
    conn = ledger.connect(args.home)
    try:
        closed = ghost_sweep(conn, now, args.days, replies)
    finally:
        conn.close()  # Windows cannot delete an open db file
    print(json.dumps({"ghosted": len(closed)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
