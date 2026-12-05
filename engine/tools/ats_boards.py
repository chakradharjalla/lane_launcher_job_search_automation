#!/usr/bin/env python3
"""Check candidate job-board names before they go into the discover config (issue #18).

One keyless request per board to the same public Greenhouse, Lever and Ashby listing APIs that ats_discover.py reads, with its pause
(never under 1.5 s), its host allowlist and its response cap. Nothing is written: no ledger, no config. A 429 or 403 stops the whole check.

Usage: python ats_boards.py verify --user-agent "name/1.0 (+https://your-contact)" greenhouse:acme lever:acme-labs ashby:acme-works
Prints one JSON line per board ({"event":"board","board","ok","listed",...}) and a summary. Exit 0 checked, 2 usage, 3 stopped by the site.
At most 50 boards per call. A board that answers but lists no jobs is ok with a note: it exists, it is just empty today.
"""
import argparse
import functools
import json
import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ats_discover as ats  # noqa: E402

MAX_BOARDS = 50


def verify(specs, fetch, sleep, emit):
    """Check each `site:token`; returns {"ok", "failed"}. Raises ValueError before any request for a bad, duplicate or too long list, ats.HardStop on 429/403."""
    specs = list(specs)
    if not specs or len(specs) > MAX_BOARDS:
        raise ValueError(f"give 1 to {MAX_BOARDS} boards")
    parsed = []
    for s in specs:
        m = ats.BOARD_RE.fullmatch(s) if isinstance(s, str) else None
        if not m:
            raise ValueError(f"bad board {s!r}: want greenhouse:token, lever:site or ashby:name")
        parsed.append((m[1], m[2]))
    if len({(s, t.lower()) for s, t in parsed}) != len(parsed):
        raise ValueError("a board is listed twice")
    ok = failed = 0
    for i, (site, token) in enumerate(parsed):
        board = f"{site}:{token}"
        if i:
            sleep(ats.MIN_PAUSE)
        try:
            status, body = fetch(ats.board_url(site, token, content=False))
        except ats.FetchError as e:
            failed += 1
            emit({"event": "board", "board": board, "ok": False, "reason": str(e)[:200]})
            continue
        if status in (429, 403):
            raise ats.HardStop("rate-limit" if status == 429 else "blocked", board)
        if status != 200 or not isinstance(body, (bytes, bytearray)) or len(body) > ats.MAX_BYTES:
            failed += 1
            emit({"event": "board", "board": board, "ok": False, "reason": f"http {status}" if status != 200 else "response unusable"})
            continue
        try:
            listed = len(ats.parse_board(site, json.loads(body)))
        except (ValueError, RecursionError, ats.BoardError) as e:
            failed += 1
            emit({"event": "board", "board": board, "ok": False, "reason": f"malformed response: {type(e).__name__}"})
            continue
        ok += 1
        emit({"event": "board", "board": board, "ok": True, "listed": listed, **({"note": "answers but lists no jobs"} if not listed else {})})
    return {"ok": ok, "failed": failed}


def main(argv=None, fetch=None, sleep=time.sleep):
    p = argparse.ArgumentParser(prog="ats_boards.py", description="Check candidate Greenhouse, Lever and Ashby board names (keyless, read-only).")
    sub = p.add_subparsers(dest="cmd", required=True)
    v = sub.add_parser("verify", help="one request per board, paced")
    v.add_argument("--user-agent", required=True, help="carries a contact (an address or a link), like the discover config's user_agent")
    v.add_argument("boards", nargs="+")
    try:
        a = p.parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    emit = lambda o: print(json.dumps(o), flush=True)  # noqa: E731
    if not ats.UA_RE.fullmatch(a.user_agent) or not re.search(r"@|https?://", a.user_agent):
        emit({"event": "error", "error": "usage: user_agent must be 10-200 printable characters and carry a contact (an address or a link)"})
        return 2
    fetch = fetch or functools.partial(ats.http_fetch, user_agent=a.user_agent)
    try:
        summary = verify(a.boards, fetch, sleep, emit)
    except ValueError as e:
        emit({"event": "error", "error": f"usage: {e}"[:300]})
        return 2
    except ats.HardStop as e:
        emit({"event": "hard-stop", "cause": e.cause, "board": e.board})
        return 3
    emit({"event": "summary", **summary})
    return 0


if __name__ == "__main__":
    sys.exit(main())
