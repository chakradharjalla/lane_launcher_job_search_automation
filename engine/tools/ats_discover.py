#!/usr/bin/env python3
"""ats_discover.py - keyless job discovery from the public Greenhouse, Lever and Ashby job-board APIs.

Code only: no model, no browser, no login. It reads the public boards named in <home>/discover.json, adds new postings
to the ledger as status `discovered` (through ledger.add_job, never internal; each new row is screened by ingest.screen_posting and
quarantined as needs-human on an injection finding), closes postings that vanished from a board
that was fetched successfully this run, and prints one JSON line per event. Posting text is untrusted data, capped at 20000 characters
and never printed. It is matched against the keywords; for each NEW row it is also stored the way ledger_mcp.add_job stores a description
(the screened, cleaned text in <home>/postings/<hash>.txt), so the score lane's get_job returns it. A dry run stores nothing.

Config (discover.json; engine/discover.example.json is the template):
  boards            ["greenhouse:token", "lever:site", "ashby:name"]
  lever_eu          ["site"]  Lever sites on the EU host (api.eu.lever.co); their board string is lever:site
  include_keywords  a posting is kept when its TITLE has one of these (whole words, any case); empty = keep all
  exclude_keywords  a posting is dropped when its title or description has one of these
  location_filter   "preferences": drop a posting only when it names places and none is one of <home>/profile/preferences.yaml `locations`
                    (a missing, bare "Remote" or unreadable location, or no list, keeps it); "off" or absent = no location filter
  max_new_per_run   cap on rows added in one run (default 50)
  queue_freeze_at   when MORE than this many rows are discovered or scored, nothing is added (default 200)
  pause_seconds     wait between two fetches; never less than 1.5, whatever the file says
  user_agent        must carry a real contact; a run (not --dry-run) refuses the example placeholder

Usage: python -I ats_discover.py --config FILE --home DIR [--dry-run] [--board greenhouse:token]
Exit codes: 0 ok, 2 usage or bad config, 3 hard stop (HTTP 429 or 403, or unreadable gates.json: stop at once, no retry,
no further writes), 1 unexpected ledger or file error.

A board is written only after its whole response parsed; a failed, non-200, oversized or malformed fetch changes no row.
Closing: a row of a board that fetched OK, whose posting is no longer listed, becomes `closed` (reason: no longer listed)
only from a pre-submission status (discovered, scored, skipped, tailored, queued, filled, validated, needs-human), never while a lane's
claim on it is younger than the ledger's stale window (an older claim, which the launcher never releases, no longer protects it), and never
when an application of the job has a submit on record. An EMPTY listing closes nothing (an API glitch must not wipe the queue).
Closed rows are not reopened.

Field names: all three boards were checked against live responses on 2026-12-04 (see docs/ats-live-check.md)
and every name read below was present in every job served: Greenhouse `greenhouse:gitlab` (231 jobs), Lever
`lever:leverdemo` (10 jobs, `createdAt` is epoch milliseconds, handled by _posted), Ashby `ashby:ashby` (72
jobs). Dry runs of this script against all three boards emitted real `new` events. One board per platform is
proved, not every board: a board that omits a field still yields an empty value for it, never a guessed one.
"""
import argparse
import functools
import html
import http.client
import json
import re
import sqlite3
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import quote, urlsplit

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import evaluate  # noqa: E402
import ingest  # noqa: E402
import ledger  # noqa: E402
import ledger_mcp  # noqa: E402   # the posting-text path and the submit-on-record rule, shared with the lane server
import validator  # noqa: E402

GATES_PATH = HERE.parent.parent / "queue" / "gates.json"   # fixed, like the door's: not a command-line parameter
ALLOWED_HOSTS = frozenset({"boards-api.greenhouse.io", "api.lever.co", "api.eu.lever.co", "api.ashbyhq.com"})
MIN_PAUSE = 1.5
MAX_BYTES = 5 * 1024 * 1024
MAX_TEXT = 20000
TIMEOUT = 20
CLOSABLE = ("discovered", "scored", "skipped", "tailored", "queued", "filled", "validated", "needs-human")   # pre-submission only: never a door-only status
KEYS = ("boards", "lever_eu", "include_keywords", "exclude_keywords", "max_new_per_run", "queue_freeze_at",
        "pause_seconds", "user_agent", "location_filter")
TOKEN_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,99}")
BOARD_RE = re.compile(r"(greenhouse|lever|ashby):([A-Za-z0-9][A-Za-z0-9._-]{0,99})")
EXT_ID_RE = re.compile(r"[A-Za-z0-9_-]{1,100}")
UA_RE = re.compile(r"[\x20-\x7e]{10,200}")
PLACEHOLDER_RE = re.compile(r"[\w.+-]+@example\.(?:com|org|net)\b", re.I)


class HardStop(Exception):
    def __init__(self, cause, board=""):
        super().__init__(f"{cause} from {board}")
        self.cause, self.board = cause, board


class FetchError(Exception):
    """Transport problem (timeout, refused redirect, too large): the board failed, nothing changed."""


class BoardError(Exception):
    """The response is not a listing."""


# ---------------------------------------------------------------- network (the only part that touches it)
class _SameHostRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        old, new = urlsplit(req.full_url), urlsplit(newurl)
        if new.scheme != "https" or (new.hostname or "").lower() != (old.hostname or "").lower():
            raise FetchError(f"redirect to another host refused: {new.hostname}")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def http_fetch(url, user_agent, opener=None):
    """(status, body). A status is an answer, not an exception; transport trouble is a FetchError. https and the
    four API hosts only, no redirect to another host, at most MAX_BYTES read, TIMEOUT seconds."""
    u = urlsplit(url)
    if u.scheme != "https" or (u.hostname or "").lower() not in ALLOWED_HOSTS:
        raise FetchError("host not allowed")
    req = urllib.request.Request(url, headers={"User-Agent": user_agent, "Accept": "application/json"})
    opener = opener or urllib.request.build_opener(_SameHostRedirect)
    try:
        with opener.open(req, timeout=TIMEOUT) as r:
            status, body = r.status, r.read(MAX_BYTES + 1)
    except urllib.error.HTTPError as e:
        e.close()
        return e.code, b""
    except (urllib.error.URLError, http.client.HTTPException, OSError) as e:   # a refused redirect is already a FetchError
        raise FetchError(f"{type(e).__name__}: {e}"[:200])
    if len(body) > MAX_BYTES:
        raise FetchError("response too large")
    return status, body


def board_url(site, token, eu=False, content=True):
    t = quote(token, safe="")
    if site == "greenhouse":
        return f"https://boards-api.greenhouse.io/v1/boards/{t}/jobs" + ("?content=true" if content else "")
    if site == "lever":
        return f"https://{'api.eu.lever.co' if eu else 'api.lever.co'}/v0/postings/{t}?mode=json"
    return f"https://api.ashbyhq.com/posting-api/job-board/{t}"   # compensation is not stored, so not requested


# ---------------------------------------------------------------- parsing (untrusted input: every field checked)
class _Text(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts, self.skip = [], 0

    def handle_starttag(self, tag, attrs):
        if tag in ("script", "style"):
            self.skip += 1
        self.parts.append(" ")

    def handle_endtag(self, tag):
        if tag in ("script", "style"):
            self.skip = max(0, self.skip - 1)
        self.parts.append(" ")

    def handle_data(self, data):
        if not self.skip:
            self.parts.append(data)


def strip_html(s):
    """Markup to plain text, capped at MAX_TEXT. Greenhouse sends the markup entity-escaped, so it is unescaped first."""
    if not isinstance(s, str):
        return ""
    s = s[:4 * MAX_TEXT]   # bound the parser's work
    if "<" not in s:
        s = html.unescape(s)
    p = _Text()
    try:
        p.feed(s)
        p.close()
    except Exception:   # shortcut: a parser failure yields no text (so no description keyword matches), upgrade if it ever shows up
        return ""
    return re.sub(r"\s+", " ", "".join(p.parts)).strip()[:MAX_TEXT]


def _s(v, n):
    return re.sub(r"[\x00-\x1f\x7f]+", " ", v).strip()[:n] if isinstance(v, str) else ""


def _posted(v):
    if isinstance(v, (int, float)) and not isinstance(v, bool):   # Lever: milliseconds since the epoch
        try:
            return datetime.fromtimestamp(v / 1000, timezone.utc).strftime("%Y-%m-%d")
        except (OverflowError, OSError, ValueError):
            return ""
    return _s(v, 40)


def _url(v):
    if not isinstance(v, str) or len(v) > 2000 or re.search(r"[\x00-\x20\x7f]", v):
        return ""
    try:
        u = urlsplit(v)
    except ValueError:
        return ""
    return v if u.scheme == "https" and u.hostname else ""


def _plain_or_html(j, plain, html_key):
    v = j.get(plain)
    return v if isinstance(v, str) else strip_html(j.get(html_key))


def _lever_text(j):
    """Lever splits a posting: the opening, then `lists` (heading + <li> html each), then the closing. Plain text beats html."""
    parts = [_plain_or_html(j, "descriptionPlain", "description")]
    lists = j.get("lists")
    for x in lists[:30] if isinstance(lists, list) else ():
        if isinstance(x, dict):
            parts += [_s(x.get("text"), 200), strip_html(x.get("content"))]
    parts.append(_plain_or_html(j, "additionalPlain", "additional"))
    return "\n".join(p.strip() for p in parts if p.strip())


def _posting(site, j):
    """One compact record, or None when the item has no usable id (or Ashby says it is not listed). Field names live-checked 2026-12-04 (docs/ats-live-check.md)."""
    if site == "greenhouse":
        loc = j.get("location")
        ext, title, url = j.get("id"), j.get("title"), j.get("absolute_url")
        loc = loc.get("name") if isinstance(loc, dict) else None
        posted, text, remote = j.get("first_published") or j.get("updated_at"), strip_html(j.get("content")), False
    elif site == "lever":
        cat = j.get("categories")
        ext, title, url = j.get("id"), j.get("text"), j.get("hostedUrl")
        loc = cat.get("location") if isinstance(cat, dict) else None
        posted, text, remote = j.get("createdAt"), _lever_text(j), j.get("workplaceType") == "remote"
    else:
        if j.get("isListed") is False:
            return None
        ext, title, url, loc = j.get("id"), j.get("title"), j.get("jobUrl"), j.get("location")
        posted, text, remote = j.get("publishedAt"), _plain_or_html(j, "descriptionPlain", "descriptionHtml"), j.get("isRemote") is True
    if isinstance(ext, bool) or not isinstance(ext, (str, int)) or not EXT_ID_RE.fullmatch(str(ext)):
        return None
    loc = _s(loc, 200)
    if remote and "remote" not in loc.lower():
        loc = f"{loc} (remote)".strip()
    return {"ext": str(ext), "title": _s(title, 300), "url": _url(url), "location": loc, "posted": _posted(posted),
            "text": text[:MAX_TEXT] if isinstance(text, str) else ""}


def parse_board(site, data):
    """All postings of one response. BoardError when it is not a listing: nothing may be inferred from it."""
    raw = data if site == "lever" else (data.get("jobs") if isinstance(data, dict) else None)
    if not isinstance(raw, list):
        raise BoardError("unexpected response shape")
    out = [p for p in (_posting(site, j) if isinstance(j, dict) else None for j in raw) if p]
    if raw and not out:
        raise BoardError("no usable posting in a non-empty listing")
    return out


# ---------------------------------------------------------------- filters
def _kw(words):
    return re.compile("|".join(r"(?<!\w)" + re.escape(w) + r"(?!\w)" for w in words), re.I) if words else None


def wanted(p, inc, exc):
    if inc and not inc.search(p["title"]):
        return False
    return not (exc and (exc.search(p["title"]) or exc.search(p["text"])))


def _host(url):
    try:
        return (urlsplit(url or "").hostname or "").lower().rstrip(".")
    except ValueError:
        return ""


def site_hit(token, url, site):
    """Same rule as the door's: a dotted token (linkedin.com) is the host or a parent domain of it; a bare token (lever) is a whole
    label of the host or the site name. Never the path or query."""
    t = (token or "").strip().lower()
    if not t:
        return False
    host, site = _host(url), (site or "").strip().lower()
    if "." in t:
        return host == t or host.endswith("." + t) or bool(site and (site == t or t.startswith(site + ".") or site.endswith("." + t)))
    return t in host.split(".") or t == site


def _forms(name):
    return {re.sub(r"[^a-z0-9]", "", s) for s in (str(name).lower(), ledger.norm_company(name))} - {""}


def excluded(gates, site, url, company):
    """The reason a posting (or a whole board, with the API url) may not be queued, else None."""
    if any(site_hit(e["site"], url, site) for e in gates.get("excludedSites", [])):
        return "site-excluded"
    mine = _forms(company)
    if any(mine & _forms(e["company"]) for e in gates.get("excludedCompanies", [])):
        return "company-excluded"
    return None


# ---------------------------------------------------------------- config
def _num(raw, key, default, lo, hi, kind=int):
    v = raw.get(key, default)
    if isinstance(v, bool) or not isinstance(v, int if kind is int else (int, float)) or not lo <= v <= hi:
        raise ValueError(f"{key} must be a number from {lo} to {hi}")
    return kind(v)


def _words(raw, key):
    v = raw.get(key, [])
    if not isinstance(v, list) or len(v) > 100 or any(not isinstance(w, str) or not w.strip() or len(w) > 80 for w in v):
        raise ValueError(f"{key} must be a list of short non-empty strings")
    return [w.strip() for w in v]


def load_config(path):
    raw = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise ValueError("config must be a JSON object")
    bad = [k for k in raw if k not in KEYS and not str(k).startswith("_")]
    if bad:
        raise ValueError(f"unknown config key: {bad[0]}")
    listed, eu = raw.get("boards", []), raw.get("lever_eu", [])
    if not isinstance(listed, list) or not isinstance(eu, list):
        raise ValueError("boards and lever_eu must be lists")
    boards = []
    for b in listed:
        m = BOARD_RE.fullmatch(b) if isinstance(b, str) else None
        if not m:
            raise ValueError(f"bad board {b!r}: want greenhouse:token, lever:site or ashby:name")
        boards.append((m[1], m[2], False))
    for t in eu:
        if not isinstance(t, str) or not TOKEN_RE.fullmatch(t):
            raise ValueError(f"bad lever_eu site {t!r}")
        boards.append(("lever", t, True))
    if not boards:
        raise ValueError("no boards configured")
    if len({(s, t.lower()) for s, t, _ in boards}) != len(boards):
        raise ValueError("a board is listed twice")
    ua = raw.get("user_agent")
    if not isinstance(ua, str) or not UA_RE.fullmatch(ua) or not re.search(r"@|https?://", ua):
        raise ValueError("user_agent must be 10-200 printable characters and carry a contact (an address or a link)")
    lf = raw.get("location_filter", "off")
    if lf not in ("off", "preferences"):
        raise ValueError('location_filter must be "preferences" or "off"')
    return {"boards": boards, "location_filter": lf, "include": _words(raw, "include_keywords"), "exclude": _words(raw, "exclude_keywords"),
            "max_new_per_run": _num(raw, "max_new_per_run", 50, 1, 500),
            "queue_freeze_at": _num(raw, "queue_freeze_at", 200, 1, 100000),
            "pause_seconds": _num(raw, "pause_seconds", MIN_PAUSE, 0, 3600, float), "user_agent": ua}


# ---------------------------------------------------------------- the run
def _print(obj):
    print(json.dumps(obj), flush=True)


def _claim_protects(r, now):
    """True while a lane's claim on the row is younger than the ledger's stale window (an unreadable claim time stays active, as in ledger.claim)."""
    if not r["claimed_by"]:
        return False
    try:
        at = datetime.strptime(r["claimed_at"], ledger.TIME_FORMAT).replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return True
    return at >= now - timedelta(minutes=ledger.CLAIM_MAX_AGE_MINUTES)


ZERO_YIELD_ALERT = 3   # empty runs in a row (boards answered, nothing new) before a loud event


def _zero_yield(home, ok, added, frozen, dry_run):
    """Runs in a row that had a board answer and added nothing, kept in <home>/state/discover-yield.json. A run where no board answered or the queue was
    frozen leaves the count alone (a failure or a full queue is not an empty source); a dry run reads it and never writes it. 0 without a home."""
    if not home:
        return 0
    path = Path(home) / "state" / "discover-yield.json"
    try:
        prior = int(json.loads(path.read_text(encoding="utf-8")).get("zero_yield_runs", 0))
    except (OSError, ValueError, AttributeError):
        prior = 0
    n = prior if (not ok or frozen) else (prior + 1 if added == 0 else 0)
    if not dry_run and n != prior:
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps({"zero_yield_runs": n}), encoding="utf-8")
        except OSError:
            pass   # the signal is advisory: a state folder that cannot be written never stops a discovery run
    return n


def run(cfg, conn, fetch, sleep, gates, dry_run=False, only=None, emit=_print, home=None):
    """One pass over the configured boards. fetch(url) -> (status, bytes); sleep(seconds). Raises HardStop.
    With a `home` (and no dry run) the screened text of every new row is stored in <home>/postings for get_job."""
    pause, cap = max(MIN_PAUSE, float(cfg.get("pause_seconds", MIN_PAUSE))), int(cfg.get("max_new_per_run", 50))
    inc, exc = _kw(cfg.get("include", [])), _kw(cfg.get("exclude", []))
    places = evaluate.preferred_locations(home) if home and cfg.get("location_filter") == "preferences" else []   # [] = no filter (fail open)
    dropped = {"keywords": 0, "location": 0}
    queue = len(ledger.list_jobs(conn, ["discovered", "scored"]))
    frozen = queue > int(cfg.get("queue_freeze_at", 200))
    if frozen:
        emit({"event": "frozen", "queue": queue, "limit": int(cfg.get("queue_freeze_at", 200)), "note": "queue too large, nothing is added"})
    added = closed = ok = failed = 0
    fetched_one = False
    for site, token, eu in cfg["boards"]:
        board = f"{site}:{token}"
        if only and only != board:
            continue
        url = board_url(site, token, eu)
        why = excluded(gates, site, url, token)
        if why:
            emit({"event": "board", "board": board, "status": "excluded", "reason": why})
            continue
        if fetched_one:
            sleep(pause)
        fetched_one = True

        def fail(reason):
            emit({"event": "board", "board": board, "status": "failed", "reason": reason})
        try:
            status, body = fetch(url)
        except FetchError as e:
            failed += 1
            fail(str(e)[:200])
            continue
        if status in (429, 403):
            raise HardStop("rate-limit" if status == 429 else "blocked", board)
        if status != 200 or not isinstance(body, (bytes, bytearray)):
            failed += 1
            fail(f"http {status}")
            continue
        if len(body) > MAX_BYTES:
            failed += 1
            fail("response too large")
            continue
        try:
            postings = parse_board(site, json.loads(body))
        except (ValueError, RecursionError, BoardError) as e:
            failed += 1
            fail(f"malformed response: {type(e).__name__}")
            continue
        ok += 1
        prefix, listing = f"{site}:{token}:", {}
        for p in postings:
            listing.setdefault(p["ext"], p)
        existing = {r["id"] for r in ledger.list_jobs(conn)}
        n_new = n_closed = 0
        for ext, p in listing.items():
            jid = prefix + ext
            if jid in existing or frozen or added >= cap or not p["title"] or not p["url"]:
                continue
            if not wanted(p, inc, exc) or excluded(gates, site, p["url"], token):
                dropped["keywords"] += 1
                continue
            if places and evaluate.location_fits(p["location"], places) is False:   # only when it is sure; None keeps the posting
                dropped["location"] += 1
                continue
            job = {"id": jid, "source": board, "company": token, "title": p["title"], "url": p["url"], "site": site,
                   "location": p["location"], "posted": p["posted"], "status": "discovered"}
            quarantined = False
            if not dry_run:
                if not ledger.add_job(conn, job).get("added"):
                    continue
                seen = ingest.screen_posting(conn, jid, {"title": p["title"], "company": token, "location": p["location"],
                                                         "url": p["url"], "description": p["text"]})
                quarantined = any(f["severity"] == "high" for f in seen["findings"])
                text = seen["cleaned"]["description"]   # the text that is stored is the cleaned one, as in ledger_mcp.add_job
                if home and text:
                    path = ledger_mcp._desc_path(home, jid)
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text(text, encoding="utf-8")
            added += 1
            n_new += 1
            emit({"event": "new", "id": jid, "company": token, "title": p["title"], "url": p["url"], "site": site,
                  "location": p["location"], "dry_run": dry_run, **({"quarantined": True} if quarantined else {})})
        if listing:   # an empty listing closes nothing
            now = datetime.now(timezone.utc)
            for r in ledger.list_jobs(conn, list(CLOSABLE)):   # read fresh, right before the writes
                if (not r["id"].startswith(prefix) or r["id"][len(prefix):] in listing or _claim_protects(r, now)
                        or ledger_mcp.submit_on_record(conn, r["id"])):
                    continue
                try:
                    if not dry_run:
                        ledger.set_status(conn, r["id"], "closed", "no longer listed")
                except ledger.Refused:
                    continue
                closed += 1
                n_closed += 1
                emit({"event": "closed", "id": r["id"], "reason": "no longer listed", "dry_run": dry_run})
        emit({"event": "board", "board": board, "status": "ok", "listed": len(listing), "new": n_new, "closed": n_closed})
    summary = {"event": "summary", "added": added, "closed": closed, "boards_ok": ok, "boards_failed": failed,
               "frozen": frozen, "dry_run": dry_run, "dropped": dropped, "zero_yield_runs": _zero_yield(home, ok, added, frozen, dry_run)}
    if summary["zero_yield_runs"] >= ZERO_YIELD_ALERT:
        emit({"event": "zero-yield", "runs": summary["zero_yield_runs"], "note": "boards answered but nothing new passed the filters, run after run: widen the boards or the keywords, or accept there is no fit"})
    emit(summary)
    return summary


def build_parser():
    p = argparse.ArgumentParser(prog="ats_discover.py", description="Keyless job discovery from public ATS boards (no model).")
    p.add_argument("--config", required=True)
    p.add_argument("--home", required=True)
    p.add_argument("--dry-run", action="store_true", help="fetch and report, write nothing")
    p.add_argument("--board", help="only this board, as written in the config (for example greenhouse:acme)")
    return p


def _open_ledger(home, dry_run):
    """A dry run never creates or alters ledger.db: with no file yet it reads an empty in-memory ledger."""
    if dry_run and not (Path(home) / "ledger.db").is_file():
        conn = sqlite3.connect(":memory:")
        conn.row_factory = sqlite3.Row
        conn.executescript(ledger.SCHEMA)
        return conn
    return ledger.connect(home)


def main(argv=None, fetch=None, sleep=time.sleep):
    try:
        a = build_parser().parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    try:
        cfg = load_config(a.config)
        if a.board and not BOARD_RE.fullmatch(a.board):
            raise ValueError("--board must look like greenhouse:token")
        if a.board and a.board not in {f"{s}:{t}" for s, t, _ in cfg["boards"]}:
            raise ValueError(f"--board {a.board} is not in the config")
        if not a.dry_run and PLACEHOLDER_RE.search(cfg["user_agent"]):
            raise ValueError("user_agent still holds the example contact: put a real address or link in it (or use --dry-run)")
    except (OSError, ValueError) as e:
        _print({"event": "error", "error": f"usage: {e}"[:300]})
        return 2
    try:
        gates = validator.load_gates(GATES_PATH)
    except (OSError, ValueError) as e:
        _print({"event": "hard-stop", "cause": "gates-invalid", "error": str(e)[:200]})
        return 3
    fetch = fetch or functools.partial(http_fetch, user_agent=cfg["user_agent"])
    try:
        conn = _open_ledger(a.home, a.dry_run)
    except (OSError, sqlite3.Error) as e:
        _print({"event": "error", "error": f"ledger: {e}"[:300]})
        return 1
    try:
        run(cfg, conn, fetch, sleep, gates, a.dry_run, a.board, home=a.home)
    except HardStop as e:
        _print({"event": "hard-stop", "cause": e.cause, "board": e.board})
        return 3
    except (OSError, sqlite3.Error) as e:
        _print({"event": "error", "error": f"ledger: {e}"[:300]})
        return 1
    finally:
        conn.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
