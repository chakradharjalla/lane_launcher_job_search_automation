#!/usr/bin/env python3
"""Answer cache: a hit means no model call. Stored as JSON at <HOME>/state/answer-cache.json.

Key = normalized question (lowercase, punctuation stripped) + hash of the option list.
Only a human-approved answer should be put here (and into answers.yaml > custom).
Usage: python answer_cache.py --home H get --question Q [--options a,b]
       python answer_cache.py --home H put --question Q [--options a,b] --answer A --source custom
"""
import argparse
import hashlib
import json
import os
import re
import sys
import tempfile
from pathlib import Path

SOURCES = ("answers", "custom", "resume")


def cache_key(question, options=None):
    q = re.sub(r"\s+", " ", re.sub(r"[^\w\s]", "", str(question).lower())).strip()
    opts = sorted(re.sub(r"\s+", " ", str(o).strip().lower()) for o in (options or []))  # order-insensitive
    return q + "|" + hashlib.sha256("\n".join(opts).encode("utf-8")).hexdigest()[:16]


def _path(home):
    return Path(home) / "state" / "answer-cache.json"


def _load(home):
    p = _path(home)
    return json.loads(p.read_text(encoding="utf-8")) if p.exists() else {}


def get(home, question, options=None):
    e = _load(home).get(cache_key(question, options))
    return {"hit": True, **e} if e else {"hit": False}


def put(home, question, options, answer, source):
    if source not in SOURCES:
        raise ValueError(f"source must be one of {SOURCES}")
    data = _load(home)
    data[cache_key(question, options)] = {"answer": answer, "source": source}
    p = _path(home)
    p.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(p.parent))  # write-then-rename so a crash never leaves half a file
    with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
        json.dump(data, f, indent=1, sort_keys=True)
    os.replace(tmp, p)
    return {"ok": True}


def main(argv=None):
    p = argparse.ArgumentParser(prog="answer_cache.py")
    p.add_argument("--home", required=True)
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("get", "put"):
        s = sub.add_parser(name)
        s.add_argument("--question", required=True)
        s.add_argument("--options")
        if name == "put":
            s.add_argument("--answer", required=True)
            s.add_argument("--source", required=True)
    try:
        a = p.parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    opts = a.options.split(",") if a.options else None
    try:
        out = get(a.home, a.question, opts) if a.cmd == "get" else put(a.home, a.question, opts, a.answer, a.source)
    except (ValueError, OSError) as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return 2
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
