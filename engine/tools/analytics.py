#!/usr/bin/env python3
"""Weekly analytics over the job ledger: a plain-language report, or JSON with --json. Standard library only.

Usage: analytics.py [--home DIR] [--days 7|30] [--json] [--gates FILE]
  --home   the home folder holding ledger.db (default $JOBPILOT_HOME, else ~/.jobpilot)
  --days   the window for the funnel, the advance rates, the reasons and the reposts (default 7);
           time to first reply and the score cut line need samples, so they use the whole history
  --gates  gates.json, read only to quote the current autoSubmit.minScore (default queue/gates.json of this repo); never written
No ledger, or an empty one, prints "no data yet" and exits 0. Exit 3 for an unreadable ledger.

Read-only: the ledger is opened with sqlite mode=ro (report.open_readonly); nothing is written anywhere, gates.json is never edited.
The text holds counts, class names (ATS, manual, other), company names and short scrubbed reason words. It never holds a link, an
e-mail address, a phone number, a posting title or posting text.

shortcut: a job row keeps only its current status, so "reached" is rebuilt from the set-status events plus the application and stage
rows. A ledger whose events were not kept shows fewer advances than there were. Upgrade when the ledger keeps a status history table.
"""
import argparse
import json
import os
import re
import statistics
import sys
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ledger  # noqa: E402
import report  # noqa: E402  (open_readonly: one place that opens the ledger without creating a file)

ADVANCED = ("validated", "submitted", "confirmed", "replied")
SUBMITTED = ("submitted", "confirmed", "replied")
REPLY_STAGES = ("acknowledged", "screening", "interview", "assessment", "offer", "rejected")   # a person or a system answered
REASON_STATUSES = ("needs-human", "failed", "skipped")
ATS_BOARDS = ("greenhouse", "lever", "ashby", "workable", "smartrecruiters", "workday", "icims", "bamboohr", "recruitee",
              "teamtailor", "jobvite")
MANUAL_SOURCES = ("manual", "operator", "owner", "paste", "cli", "me", "user", "ingest")
MIN_SCORED, MIN_WINS = 10, 3          # fewer scored jobs than this, or fewer successes, and the cut line says so instead of guessing
SOURCE_CLASSES = ("ATS", "manual", "other")
DEFAULT_GATES = Path(__file__).resolve().parents[2] / "queue" / "gates.json"

_SCRUBS = ((re.compile(r"(?i)\b(?:https?|ftp)://\S+|\bwww\.\S+"), "[removed]"), (re.compile(r"[^\s@<>]+@[^\s@<>]+"), "[removed]"),
           (re.compile(r"\+?\d[\d\s().-]{7,}\d"), "[removed]"))


def scrub(text, limit=60):
    """No link, address or phone number; control characters and runs of spaces collapse; cut to `limit` characters."""
    t = str(text if text is not None else "")
    for rx, to in _SCRUBS:
        t = rx.sub(to, t)
    t = " ".join(re.sub(r"[\x00-\x1f\x7f]", " ", t).split())
    return t[:limit]


def parse_time(s):
    try:
        return datetime.strptime(str(s), ledger.TIME_FORMAT).replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return None


def source_class(job):
    src = str(job.get("source") or "").strip().lower()
    if src in MANUAL_SOURCES:
        return "manual"
    tokens = set(re.split(r"[^a-z0-9]+", src + " " + str(job.get("site") or "").lower()))
    return "ATS" if tokens & set(ATS_BOARDS) else "other"


def pct(n, d):
    return f"{round(100 * n / d)}%" if d else "n/a"


def _rows(conn, table, cols, order=""):
    if conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone() is None:
        return []
    return [dict(r) for r in conn.execute(f"SELECT {cols} FROM {table} {order}")]


def build(jobs, apps, events):
    """One record per job: what it reached (current status, set-status events, application rows, stage), when it was submitted,
    whether and when it got a reply, when it was closed."""
    status_at, stages = defaultdict(dict), defaultdict(list)
    for e in events:
        a, r, t = str(e.get("action") or ""), str(e.get("result") or ""), str(e.get("time") or "")
        if not t:
            continue
        if a.startswith("set-status:"):
            jid, st = a[len("set-status:"):], r.partition(":")[0].strip()
            if st and (st not in status_at[jid] or t < status_at[jid][st]):
                status_at[jid][st] = t
        elif a.startswith("set-stage:"):
            stages[a[len("set-stage:"):]].append((t, r.partition(":")[0].strip()))
    by_app = defaultdict(list)
    for a in apps:
        by_app[a["job_id"]].append(a)
    info = {}
    for j in jobs:
        jid, at = j["id"], status_at.get(j["id"], {})
        reached = {j["status"]} | set(at)
        sub = [x["submitted"] for x in by_app.get(jid, []) if x.get("submitted")]
        for x in by_app.get(jid, []):
            reached.add(x["status"])
        if sub or j.get("stage"):
            reached.add("submitted")
        if "submitted" in at:
            sub.append(at["submitted"])
        reply_t = [t for t, s in stages.get(jid, []) if s in REPLY_STAGES] + ([at["replied"]] if "replied" in at else [])
        replied = "replied" in reached or j.get("stage") in REPLY_STAGES or any(s in REPLY_STAGES for _, s in stages.get(jid, []))
        if replied and not reply_t and j.get("stage_since"):
            reply_t = [j["stage_since"]]   # shortcut: the stage time is the latest stage, not the first reply
        info[jid] = {"class": source_class(j), "reached": reached, "advanced": bool(reached & set(ADVANCED)),
                     "submitted": bool(reached & set(SUBMITTED)), "replied": replied,
                     "submit_time": min(sub) if sub else None, "reply_time": min(reply_t) if reply_t else None,
                     "closed": "closed" in reached, "closed_time": at.get("closed")}
    return info


def funnel(cohort):
    order = {s: i for i, s in enumerate(ledger.STATUSES)}
    by_status = Counter(j["status"] for j in cohort)
    out = {"total": len(cohort), "by_status": {s: by_status[s] for s in sorted(by_status, key=lambda s: order.get(s, 99))}, "by_source": {}}
    for c in SOURCE_CLASSES:
        sub = Counter(j["status"] for j in cohort if j["_class"] == c)
        out["by_source"][c] = {"total": sum(sub.values()), "by_status": {s: sub[s] for s in sorted(sub, key=lambda s: order.get(s, 99))}}
    return out


def advance(cohort, info):
    out = {}
    for c in SOURCE_CLASSES + ("all",):
        js = [j for j in cohort if c == "all" or j["_class"] == c]
        adv, sub, rep = (sum(1 for j in js if info[j["id"]][k]) for k in ("advanced", "submitted", "replied"))
        out[c] = {"discovered": len(js), "advanced": adv, "submitted": sub, "replied": rep,
                  "advance_rate": round(adv / len(js), 3) if js else None}
    return out


def _reason(text):
    return re.sub(r"\d+", "#", scrub(text, 40).lower()) or "no reason recorded"


def reasons(events, cutoff):
    """Top parked / turned-away reasons from the events in the window. Only a scrubbed, number-free, shortened reason is kept."""
    c = Counter()
    for e in events:
        t, a, r = str(e.get("time") or ""), str(e.get("action") or ""), str(e.get("result") or "")
        if t < cutoff:
            continue
        if a.startswith("set-status:"):
            st, _, why = r.partition(":")
            if st.strip() in REASON_STATUSES:
                c[f"{st.strip()}: {_reason(why)}"] += 1
        elif a.startswith("park-kept:"):
            c["parked after submit: " + _reason(r.replace("followup:", ""))] += 1
        elif a.startswith("set-stage:"):
            st = r.partition(":")[0].strip()
            if st in ("rejected", "ghosted"):
                c["employer rejected" if st == "rejected" else "ghosted (no reply)"] += 1
    return [{"reason": k, "count": n} for k, n in sorted(c.items(), key=lambda kv: (-kv[1], kv[0]))[:5]]


def reposts(jobs, info, cutoff):
    """A row whose company and title were seen before on a row that is closed, first seen after that row and after it closed."""
    groups = defaultdict(list)
    for j in jobs:
        key = (ledger.norm_company(j.get("company")), ledger._norm_title(j.get("title")))
        if key[0] and key[1] and j.get("first_seen"):
            groups[key].append(j)
    found = Counter()
    for rows in groups.values():
        rows.sort(key=lambda j: (j["first_seen"], j["id"]))
        for i, r in enumerate(rows):
            if r["first_seen"] < cutoff:
                continue
            for p in rows[:i]:
                pi = info[p["id"]]
                if pi["closed"] and p["first_seen"] < r["first_seen"] and (not pi["closed_time"] or r["first_seen"] >= pi["closed_time"]):
                    found[scrub(r.get("company"), 40)] += 1
                    break
    return {"count": sum(found.values()), "companies": [{"company": k, "count": n} for k, n in sorted(found.items(), key=lambda kv: (-kv[1], kv[0]))[:5]]}


def time_to_reply(jobs, info):
    submitted = [j for j in jobs if info[j["id"]]["submitted"]]
    replied = [j for j in submitted if info[j["id"]]["replied"]]
    days = []
    for j in replied:
        s, r = parse_time(info[j["id"]]["submit_time"]), parse_time(info[j["id"]]["reply_time"])
        if s and r and r >= s:
            days.append((r - s).total_seconds() / 86400)
    return {"submitted": len(submitted), "replied": len(replied), "timed": len(days),
            "median_days": round(statistics.median(days), 1) if days else None}


def cut_line(scored, min_score):
    """scored: [(score, advanced, replied)]. A suggestion, never a gate change; it says so when the data cannot support one."""
    n = len(scored)
    out = {"scored": n, "min_score": min_score, "verdict": "not-enough-data", "metric": None, "suggested_min_score": None}
    if n < MIN_SCORED:
        out["text"] = f"not enough data to say: {n} scored job(s), at least {MIN_SCORED} are needed."
        return out
    use_replies = sum(1 for _, _, r in scored if r) >= MIN_WINS
    out["metric"] = "replies" if use_replies else "advances (validated or later)"
    rows = [(s, bool(r if use_replies else a)) for s, a, r in scored]
    wins = sorted(s for s, w in rows if w)
    if len(wins) < MIN_WINS:
        out["text"] = f"not enough outcomes to say: {n} scored jobs, but only {len(wins)} with {out['metric']} (at least {MIN_WINS} are needed)."
        return out
    low = wins[len(wins) // 4]   # the 25th percentile of the scores that worked
    out["lowest_win"], out["win_p25"] = wins[0], low
    if min_score is None:
        out["verdict"] = "no-current-cut"
        out["text"] = f"gates.json minScore could not be read. Jobs with {out['metric']} scored from {wins[0]:.0f} (25th percentile {low:.0f}) upward."
        return out
    below = [s for s in wins if s < min_score]
    if len(below) >= 2 and len(below) / len(wins) >= 0.25:
        out["verdict"], out["suggested_min_score"] = "too-high", int(low // 5 * 5)
        out["text"] = (f"minScore {min_score:g} looks too high: {len(below)} of {len(wins)} jobs with {out['metric']} scored below it "
                       f"(lowest {wins[0]:.0f}). Consider trying {out['suggested_min_score']}. Nothing was changed.")
        return out
    band = [w for s, w in rows if min_score <= s < min_score + 10]
    top = [w for s, w in rows if s >= min_score + 10]
    if len(band) >= 5 and len(top) >= 5 and sum(top) and sum(band) / len(band) <= (sum(top) / len(top)) / 3:
        out["verdict"], out["suggested_min_score"] = "too-low", int(min_score + 10)
        out["text"] = (f"minScore {min_score:g} looks too low: jobs scoring {min_score:g} to {min_score + 9:g} rarely get {out['metric']} "
                       f"({sum(band)} of {len(band)}) against {sum(top)} of {len(top)} above that. Consider trying {out['suggested_min_score']}. Nothing was changed.")
        return out
    out["verdict"] = "about-right"
    tried_below = any(s < min_score for s, _ in rows)
    out["text"] = (f"minScore {min_score:g} looks about right for {out['metric']}."
                   + ("" if tried_below else " No job below the cut was tried, so a lower cut cannot be judged from this data."))
    return out


def min_score_from(path):
    try:
        v = json.loads(Path(path).read_text(encoding="utf-8"))["autoSubmit"]["minScore"]
        return v if isinstance(v, (int, float)) and not isinstance(v, bool) else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def analyze(conn, days=7, now=None, min_score=None):
    now = now or datetime.now(timezone.utc)
    cutoff = (now - timedelta(days=days)).strftime(ledger.TIME_FORMAT)
    jobs = _rows(conn, "jobs", "*")
    if not jobs:
        return {"no_data": True, "days": days}
    apps = _rows(conn, "applications", "job_id, submitted, status")
    events = _rows(conn, "events", "time, action, result", "ORDER BY id")
    info = build(jobs, apps, events)
    for j in jobs:
        j["_class"] = info[j["id"]]["class"]
    cohort = [j for j in jobs if str(j.get("first_seen") or "") >= cutoff]
    scored = [(float(j["score"]), info[j["id"]]["advanced"], info[j["id"]]["replied"]) for j in jobs if j.get("score") is not None]
    adv = advance(cohort, info)
    return {"no_data": False, "days": days, "generated": now.strftime(ledger.TIME_FORMAT), "jobs_total": len(jobs),
            "funnel": funnel(cohort), "advance": adv, "reasons": reasons(events, cutoff), "reposts": reposts(jobs, info, cutoff),
            "time_to_reply": time_to_reply(jobs, info), "cut_line": cut_line(scored, min_score),
            "summary": f"{len(cohort)} new jobs in the last {days} days, {adv['all']['submitted']} submitted, {adv['all']['replied']} with a reply"}


def _counts(d):
    return ", ".join(f"{k} {v}" for k, v in d.items()) or "none"


def render(res):
    if res["no_data"]:
        return "JobPilot analytics: no data yet (the ledger has no jobs).\n"
    d, f, ttr = res["days"], res["funnel"], res["time_to_reply"]
    o = [f"JobPilot analytics, last {d} days (generated {res['generated']})",
         f"Summary: {res['summary']}",
         f"The ledger holds {res['jobs_total']} jobs in all. Sections 1 to 4 look at jobs first seen, or events recorded, in the last {d} days; "
         "sections 5 and 6 use the whole history because they need more samples.", "",
         f"1. Funnel: {f['total']} jobs first seen in the last {d} days, by where each stands now", f"   {_counts(f['by_status'])}"]
    o += [f"   {c}: {f['by_source'][c]['total']} ({_counts(f['by_source'][c]['by_status'])})" for c in SOURCE_CLASSES if f["by_source"][c]["total"]]
    o += ["", "2. Advance rate by source (share of discovered jobs that reached validated, submitted or replied)"]
    for c in SOURCE_CLASSES + ("all",):
        a = res["advance"][c]
        if a["discovered"]:
            o.append(f"   {c}: {a['advanced']} of {a['discovered']} advanced ({pct(a['advanced'], a['discovered'])}), {a['submitted']} submitted, {a['replied']} with a reply")
    if not res["advance"]["all"]["discovered"]:
        o.append("   no jobs first seen in this window")
    o += ["", f"3. Why jobs were parked or turned away (top 5, events in the last {d} days)"]
    o += [f"   {r['count']} x {r['reason']}" for r in res["reasons"]] or ["   none recorded"]
    rp = res["reposts"]
    o += ["", f"4. Reposts: {rp['count']} posting(s) first seen in the last {d} days had the same company and title as a closed one"]
    o += [f"   {r['company']}: {r['count']}" for r in rp["companies"]]
    o += ["", "5. Time to first reply (submitted to first reply or stage change, whole history)"]
    if not ttr["submitted"]:
        o.append("   no submissions yet")
    elif not ttr["replied"]:
        o.append(f"   no replies yet ({ttr['submitted']} submitted)")
    elif ttr["median_days"] is None:
        o.append(f"   {ttr['replied']} of {ttr['submitted']} submitted got a reply, but none has a usable time")
    else:
        o.append(f"   median {ttr['median_days']:g} days over {ttr['timed']} reply time(s); {ttr['replied']} of {ttr['submitted']} submitted got a reply")
    cl = res["cut_line"]
    o += ["", "6. Score cut line (a suggestion from the data so far; gates.json is never changed)", f"   {cl['text']}"]
    return "\n".join(o) + "\n"


def main(argv=None):
    ap = argparse.ArgumentParser(description="Read-only weekly analytics over the ledger")
    ap.add_argument("--home", default=os.environ.get("JOBPILOT_HOME") or str(Path.home() / ".jobpilot"))
    ap.add_argument("--days", type=int, choices=(7, 30), default=7)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--gates", default=str(DEFAULT_GATES))
    args = ap.parse_args(argv)
    try:
        conn = report.open_readonly(args.home)
        res = {"no_data": True, "days": args.days} if conn is None else analyze(conn, args.days, min_score=min_score_from(args.gates))
        if conn is not None:
            conn.close()
    except Exception as e:  # noqa: BLE001 - say the kind of failure, never the text (it could quote a path or a row)
        print(f"analytics: the ledger could not be read ({type(e).__name__})", file=sys.stderr)
        return 3
    print(json.dumps(res, indent=2) if args.json else render(res), end="\n" if args.json else "")
    return 0


if __name__ == "__main__":
    sys.exit(main())
