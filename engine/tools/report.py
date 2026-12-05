#!/usr/bin/env python3
"""Read-only report on the ledger: a funnel, what needs the owner, and one self-contained HTML page. Standard library only.

Usage: report.py --home DIR [--html OUT.html] [--json]
  default  a short text summary;  --json  the funnel data as JSON;  --html  also writes the page to OUT.html.
A home with no ledger yet prints "no ledger yet" and exits 0 (with --html an empty page is still written).
Exit 0 ok, 3 usage error or an unreadable ledger or output path. The ledger is opened read-only (sqlite mode=ro) and
nothing under the home folder is created or changed; the only file written is the --html path you give.

The HTML has inline CSS, no JavaScript, no links, no images and no remote fonts: it makes no request when opened. Every value
is HTML-escaped and cut to a sane length; a leading http:// or https:// is dropped from displayed text so no URL is live.

shortcut: a job's status is only its current one, so "reached stage N" counts jobs that are at stage N or beyond
(skipped counts as scored; needs-human as queued; failed and closed only as discovered). Upgrade when the ledger keeps history.
"""
import argparse
import html
import json
import re
import sqlite3
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ledger  # noqa: E402

PIPELINE = ("discovered", "scored", "skipped", "tailored", "queued", "filled", "validated", "needs-human", "submitted",
            "confirmed", "replied", "failed", "closed")
MAIN = ("discovered", "scored", "tailored", "queued", "filled", "validated", "submitted", "confirmed", "replied")
STAGE = {"discovered": 0, "scored": 1, "skipped": 1, "tailored": 2, "queued": 3, "needs-human": 3, "filled": 4,
         "validated": 5, "submitted": 6, "confirmed": 7, "replied": 8, "failed": 0, "closed": 0}
SUBMITTED = ("submitted", "confirmed", "replied")
CONFIRMED = ("confirmed", "replied")
SET_BACK = "python engine/tools/ledger.py --home <your home folder> set-status <job id> queued"
NEXT_STEPS = {
    "login-required": "Sign in to {site} yourself in the designated browser profile, then set {id} back to queued.",
    "email-verification-required": "Open the verification e-mail for {company} yourself and confirm it, then set {id} back to queued.",
    "needs-answer": "Add the missing answer to profile/answers.yaml, then set {id} back to queued.",
    "no-submitter-configured": "Plug a submitter into the door (see docs/TOOLS.md), then set {id} back to queued.",
    "submit-ambiguous": "Open the application on {site} and check whether it went through, then tell the door lane the result.",
}
DEFAULT_STEP = "Read why it stopped ({reason}), fix it by hand, then set {id} back to queued."
MAX_TEXT = 120


def open_readonly(home):
    """A read-only connection to <home>/ledger.db, or None when there is no ledger (or no tables) yet. Creates nothing."""
    db = Path(home) / "ledger.db"
    if not db.is_file():
        return None
    conn = sqlite3.connect(f"{db.resolve().as_uri()}?mode=ro", uri=True, timeout=5)
    try:
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA query_only=ON")
        if conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='jobs'").fetchone() is None:
            conn.close()
            return None
    except BaseException:
        conn.close()
        raise
    return conn


def _rate(n, d):
    return round(n / d, 3) if d else None


def _reason_from_event(conn, job_id):
    row = conn.execute("SELECT result FROM events WHERE action=? AND result LIKE 'needs-human%' ORDER BY id DESC LIMIT 1",
                       (f"set-status:{job_id}",)).fetchone()
    return row[0].partition(":")[2].strip() or None if row else None


def funnel(conn, now=None):
    """Everything the report shows, as plain data. conn None means no ledger yet: the same shape, all zero."""
    now = now or datetime.now(timezone.utc)
    stamp, since = (t.strftime(ledger.TIME_FORMAT) for t in (now, now - timedelta(days=7)))
    jobs = ledger.list_jobs(conn) if conn is not None else []
    statuses = dict.fromkeys(PIPELINE, 0)
    for j in jobs:
        if j["status"] in statuses:
            statuses[j["status"]] += 1
    reach = [sum(n for s, n in statuses.items() if STAGE[s] >= i) for i in range(len(MAIN))]
    conversion = [{"from": MAIN[i], "to": MAIN[i + 1], "rate": _rate(reach[i + 1], reach[i])} for i in range(len(MAIN) - 1)]

    by_site = {}
    for j in jobs:
        s = by_site.setdefault(j["site"] or "(unknown)", {"jobs": 0, "submitted": 0, "confirmed": 0})
        s["jobs"] += 1
        s["submitted"] += j["status"] in SUBMITTED
        s["confirmed"] += j["status"] in CONFIRMED
    sites = [{"site": k, **v, "submit_rate": _rate(v["submitted"], v["jobs"]), "confirm_rate": _rate(v["confirmed"], v["submitted"])}
             for k, v in sorted(by_site.items(), key=lambda kv: (-kv[1]["jobs"], kv[0]))]

    needs_human, reasons = [], {}
    for j in jobs:
        if j["status"] != "needs-human":
            continue
        app = ledger.current_application(conn, j["id"])
        reason = (app["needs_human_reason"] if app else None) or _reason_from_event(conn, j["id"]) or "unspecified"
        reasons[reason] = reasons.get(reason, 0) + 1
        step = NEXT_STEPS.get(reason, DEFAULT_STEP).format(id=j["id"], site=j["site"] or "the site", company=j["company"] or "the company", reason=reason)
        needs_human.append({"job_id": j["id"], "company": j["company"], "title": j["title"], "site": j["site"], "url": j["url"],
                            "reason": reason, "next_step": step})

    scores = [j["score"] for j in jobs if j["status"] in SUBMITTED and j["score"] is not None]
    events = ledger.events(conn, since=since) if conn is not None else []
    changes = {}
    for e in events:
        if str(e["action"]).startswith("set-status:"):
            st = str(e["result"]).partition(":")[0]
            changes[st] = changes.get(st, 0) + 1
    applications = conn.execute("SELECT COUNT(*) FROM applications WHERE submitted >= ?", (since,)).fetchone()[0] if conn is not None else 0
    recent = ledger.rows(conn.execute("SELECT time, lane, action, result FROM events ORDER BY id DESC LIMIT 20")) if conn is not None else []
    return {
        "no_ledger": conn is None, "generated_at": stamp, "total_jobs": len(jobs), "statuses": statuses, "conversion": conversion,
        "sites": sites, "needs_human": needs_human, "needs_human_reasons": reasons,
        "avg_score_submitted": round(sum(scores) / len(scores), 1) if scores else None, "recent_events": recent,
        "last_7_days": {"since": since, "new_jobs": sum(1 for j in jobs if (j["first_seen"] or "") >= since),
                        "submitted": applications, "events": len(events),
                        "status_changes": {s: changes[s] for s in PIPELINE if s in changes}},
    }


# ---------------------------------------------------------------- output
def _e(value, limit=MAX_TEXT):
    s = "" if value is None else str(value)
    s = re.sub(r"(?i)\bhttps?://", "", s)
    return html.escape(s if len(s) <= limit else s[:limit - 1] + "…", quote=True)


def _pct(rate):
    return "n/a" if rate is None else f"{rate * 100:.0f}%"


def _table(caption, heads, rows):
    head = "".join(f'<th scope="col">{_e(h)}</th>' for h in heads)
    body = "".join("<tr>" + f'<th scope="row">{r[0]}</th>' + "".join(f"<td>{c}</td>" for c in r[1:]) + "</tr>" for r in rows)
    return f"<table><caption>{_e(caption)}</caption><thead><tr>{head}</tr></thead><tbody>{body}</tbody></table>"


_CSS = """:root{color-scheme:light dark;--bg:#ffffff;--fg:#1b1b1b;--muted:#4a4a4a;--line:#b8bcc4;--head:#eef1f5;--warn:#7a3e00}
@media (prefers-color-scheme:dark){:root{--bg:#14161a;--fg:#ececec;--muted:#b9bcc2;--line:#454953;--head:#22262d;--warn:#ffcf99}}
body{font:16px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;background:var(--bg);color:var(--fg);max-width:64rem;margin:0 auto;padding:1rem}
h1{font-size:1.6rem;margin:.2rem 0}h2{font-size:1.2rem;margin:2rem 0 .5rem;border-bottom:1px solid var(--line)}
p,li{max-width:46rem}.muted{color:var(--muted)}.warn{color:var(--warn);font-weight:600}
table{border-collapse:collapse;width:100%;margin:.5rem 0 1rem}caption{text-align:left;font-weight:600;padding:.3rem 0}
th,td{border:1px solid var(--line);padding:.35rem .6rem;text-align:left;vertical-align:top;overflow-wrap:anywhere}
thead th{background:var(--head)}code{font-family:ui-monospace,Consolas,monospace}"""


def render_html(data):
    """One self-contained page: no script, no link, no image, no font file; every value escaped."""
    needs = data["needs_human"]
    if data["no_ledger"]:
        need_html = "<p>No ledger yet. Nothing needs you until the first lane run records something.</p>"
    elif not needs:
        need_html = "<p>Nothing needs you right now.</p>"
    else:
        rows = [(f"<code>{_e(n['job_id'])}</code><br>{_e(n['company'])}: {_e(n['title'])}<br><span class=\"muted\">{_e(n['url'])}</span>",
                 _e(n["site"] or "(unknown)"), f"<code>{_e(n['reason'])}</code>", _e(n["next_step"], 300)) for n in needs]
        need_html = (f'<p class="warn">{len(needs)} job(s) stopped and wait for you.</p>'
                     + _table("Jobs waiting for you", ("Job", "Site", "Why it stopped", "What to do"), rows)
                     + f"<p>To hand a job back to the lanes: <code>{_e(SET_BACK)}</code></p>")
    last = data["last_7_days"]
    changes = ", ".join(f"{_e(s)} {n}" for s, n in last["status_changes"].items()) or "none"
    week = _table(f"Activity since {last['since']}", ("What", "Count"),
                  [("New jobs found", str(last["new_jobs"])), ("Applications submitted", str(last["submitted"])),
                   ("Ledger events", str(last["events"])), ("Status changes", changes)])
    funnel_rows = [(_e(s), str(n)) for s, n in data["statuses"].items()]
    conv_rows = [(_e(c["from"]), _e(c["to"]), _pct(c["rate"])) for c in data["conversion"]]
    site_rows = [(_e(s["site"]), str(s["jobs"]), str(s["submitted"]), str(s["confirmed"]), _pct(s["submit_rate"]), _pct(s["confirm_rate"]))
                 for s in data["sites"]]
    reason_rows = [(f"<code>{_e(r)}</code>", str(n)) for r, n in sorted(data["needs_human_reasons"].items(), key=lambda kv: (-kv[1], kv[0]))]
    event_rows = [(_e(e["time"]), _e(e["lane"]), _e(e["action"]), _e(e["result"])) for e in data["recent_events"]]
    avg = "n/a" if data["avg_score_submitted"] is None else str(data["avg_score_submitted"])

    def section(title, body):
        ident = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")
        return f'<section aria-labelledby="{ident}"><h2 id="{ident}">{_e(title)}</h2>{body}</section>'

    parts = [
        section("What needs you", need_html),
        section("Last 7 days", week),
        section("Funnel", f"<p>{data['total_jobs']} jobs in the ledger. Average score of submitted jobs: {_e(avg)}.</p>"
                + _table("Jobs by status, in pipeline order", ("Status", "Jobs"), funnel_rows)
                + _table("Conversion between stages (jobs that got that far, or further)", ("From", "To", "Rate"), conv_rows)),
        section("By site", _table("Jobs by site", ("Site", "Jobs", "Submitted", "Confirmed", "Submit rate", "Confirm rate"), site_rows)
                if site_rows else "<p>No jobs yet.</p>"),
        section("Why jobs stopped", _table("Needs-human reasons", ("Reason", "Jobs"), reason_rows) if reason_rows else "<p>None.</p>"),
        section("Recent activity", _table("The last 20 ledger events, newest first", ("Time", "Lane", "Action", "Result"), event_rows)
                if event_rows else "<p>No events yet.</p>"),
    ]
    return ("<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n"
            "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>Job application report</title>\n"
            f"<style>\n{_CSS}\n</style>\n</head>\n<body>\n<header><h1>Job application report</h1>\n"
            f"<p class=\"muted\">Generated at <time datetime=\"{_e(data['generated_at'])}\">{_e(data['generated_at'])}</time></p></header>\n"
            "<main>\n" + "\n".join(parts) + "\n</main>\n</body>\n</html>\n")


def render_text(data):
    if data["no_ledger"]:
        return "no ledger yet"
    counts = ", ".join(f"{s} {n}" for s, n in data["statuses"].items() if n)
    lines = [f"Job report, generated {data['generated_at']}", f"{data['total_jobs']} jobs" + (f": {counts}" if counts else "")]
    needs = data["needs_human"]
    lines.append(f"Needs you: {len(needs)}")
    lines += [f"  {n['job_id']} {n['company'] or ''}: {n['reason']}" for n in needs[:10]]
    if len(needs) > 10:
        lines.append(f"  ... and {len(needs) - 10} more")
    s, c = (sum(data["statuses"][k] for k in group) for group in (SUBMITTED, CONFIRMED))
    avg = "n/a" if data["avg_score_submitted"] is None else data["avg_score_submitted"]
    last = data["last_7_days"]
    lines.append(f"Submitted {s}, confirmed {c}. Average score of submitted: {avg}")
    lines.append(f"Last 7 days: {last['new_jobs']} new jobs, {last['submitted']} submitted")
    return "\n".join(lines)


def main(argv=None):
    p = argparse.ArgumentParser(prog="report.py", description="Read-only funnel report on the job ledger.")
    p.add_argument("--home", required=True, help="the engine home folder (holds ledger.db)")
    p.add_argument("--html", help="also write the self-contained HTML page here (the folder must exist)")
    p.add_argument("--json", action="store_true", help="print the funnel data as JSON instead of the text summary")
    try:
        args = p.parse_args(argv)
    except SystemExit as e:
        return 3 if e.code else 0
    try:
        if args.html and not Path(args.html).resolve().parent.is_dir():
            raise OSError(f"folder for --html does not exist: {Path(args.html).parent}")
        conn = open_readonly(args.home)
        try:
            data = funnel(conn)
        finally:
            if conn is not None:
                conn.close()
        if args.html:
            Path(args.html).write_text(render_html(data), encoding="utf-8")
    except (sqlite3.Error, OSError) as e:
        print(f"report: {type(e).__name__}: {e}", file=sys.stderr)
        return 3
    print(json.dumps(data) if args.json else render_text(data))
    return 0


if __name__ == "__main__":
    sys.exit(main())
