#!/usr/bin/env python3
"""Evaluation lane, code side (guide Part O2): the model fills a fixed JSON record, this file validates and decides.

The model never moves a job. Rules, all in code:
  - a posting that matches an exclusion in gates.json never reaches the model (should_call_model, asked first);
  - a score below the floor (default 4.0 on the 1-5 scale) is a skip, whatever the model recommended;
  - a `suspicious` legitimacy verdict is human-review (a below-floor score is still a skip);
  - the model's `location_ok` is checked against the owner's configured places (enforce_location): a posting that names places
    and none of them is one the owner listed gets `location_ok=false`, and `apply` with `location_ok=false` is human-review;
  - otherwise the model's recommendation stands, and it can only be more cautious than the rules.
Ledger status: apply -> scored (score stored on the 0-100 scale as round(fit_score*20)), skip -> skipped,
human-review -> needs-human. Nothing here can set a door-only status.

Usage: python evaluate.py --home DIR --job ID --record FILE|- [--min-score 4.0] [--gates gates.json]
Prints the decision as JSON. Exit 0 decided, 1 invalid record (job unchanged, event logged), 2 usage, 3 not found or refused.
"""
import argparse
import json
import math
import re
import sqlite3
import sys
from pathlib import Path
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ledger  # noqa: E402
import miniyaml  # noqa: E402
from validator import ANSWER_NAMESPACE, load_gates  # noqa: E402

MAX_TEXT = 64 * 1024            # model text or record file, characters
STR_MAX, LIST_MAX = 300, 10
RECOMMENDS = ("apply", "skip", "human-review")
STATUS_FOR = {"apply": "scored", "skip": "skipped", "human-review": "needs-human"}
MAY_EVALUATE = ("discovered", "scored", "skipped")   # a job already tailored, queued or further is past evaluation
_KEYS = ("job_id", "fit_score", "dimensions", "legitimacy", "red_flags", "gated_questions_expected", "recommend", "reasons")
_DIM_INTS = ("skills_match", "level_match", "comp_vs_floor")
_CTRL = re.compile(r"[\x00-\x1f\x7f]")


# ---------------------------------------------------------------- validation
def _num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def _obj(v, want, where, errors):
    """True when v is an object with exactly the keys in want. Key names are echoed (capped), never values."""
    if not isinstance(v, dict):
        errors.append(f"{where}: must be an object")
        return False
    errors += [f"{where}: missing key {k!r}" for k in want if k not in v]
    errors += [f"{where}: unexpected key {str(k)[:40]!r}" for k in v if k not in want]
    return all(k in v for k in want) and len(v) == len(want)


def _strings(v, where, errors, lo=0, hi=LIST_MAX, allowed=None):
    if not isinstance(v, list) or not lo <= len(v) <= hi:
        errors.append(f"{where}: must be a list of {lo} to {hi} strings")
        return
    for i, s in enumerate(v):
        if not isinstance(s, str) or not s.strip() or len(s) > STR_MAX or _CTRL.search(s):
            errors.append(f"{where}[{i}]: must be a non-empty string of at most {STR_MAX} characters without control characters")
        elif allowed is not None and s not in allowed:
            errors.append(f"{where}[{i}]: not a known gated category")


def validate_record(obj):
    """(ok, errors) for the O2 record. Strict types, no extra keys, strings capped at 300 characters, lists at 10."""
    errors = []
    if not _obj(obj, _KEYS, "record", errors):
        return False, errors
    s = obj["job_id"]
    if not isinstance(s, str) or not s.strip() or len(s) > STR_MAX or _CTRL.search(s):
        errors.append("job_id: must be a non-empty string without control characters")
    f = obj["fit_score"]
    if not (_num(f) and 1.0 <= f <= 5.0):  # NaN and infinity fail the comparison
        errors.append("fit_score: must be a number from 1.0 to 5.0")
    d = obj["dimensions"]
    if _obj(d, (*_DIM_INTS, "location_ok"), "dimensions", errors):
        errors += [f"dimensions.{k}: must be an integer from 1 to 5" for k in _DIM_INTS if not (_int(d[k]) and 1 <= d[k] <= 5)]
        if not isinstance(d["location_ok"], bool):
            errors.append("dimensions.location_ok: must be true or false")
    lg = obj["legitimacy"]
    if _obj(lg, ("verdict", "signals"), "legitimacy", errors):
        if lg["verdict"] not in ("ok", "suspicious"):
            errors.append("legitimacy.verdict: must be ok or suspicious")
        _strings(lg["signals"], "legitimacy.signals", errors)
    _strings(obj["red_flags"], "red_flags", errors)
    _strings(obj["gated_questions_expected"], "gated_questions_expected", errors, allowed=ANSWER_NAMESPACE)
    if obj["recommend"] not in RECOMMENDS:
        errors.append(f"recommend: must be one of {', '.join(RECOMMENDS)}")
    _strings(obj["reasons"], "reasons", errors, lo=1, hi=5)
    return not errors, errors


# ---------------------------------------------------------------- the code rules around the model
def decide(record, min_score=4.0, excluded=False):
    """The final decision for one posting. Raises ValueError for an invalid record (it is an error, not a decision)."""
    if not _num(min_score) or not 1.0 <= min_score <= 5.0:
        raise ValueError("min_score must be a number from 1.0 to 5.0")
    if not isinstance(excluded, bool):
        raise ValueError("excluded must be true or false")
    if excluded:  # never reached the model; whatever record exists is ignored
        jid = record.get("job_id") if isinstance(record, dict) and isinstance(record.get("job_id"), str) else None
        return {"job_id": jid, "recommend": "skip", "status": "skipped", "score": None, "rule": "excluded",
                "reason": "excluded", "overridden": False}
    ok, errors = validate_record(record)
    if not ok:
        raise ValueError("invalid record: " + "; ".join(errors[:3]))
    fit, model = record["fit_score"], record["recommend"]
    if fit < min_score:  # T15: below the floor is a skip whatever the model said, suspicious or not
        final, rule, reason = "skip", "below-floor", f"score {fit} is below the floor {min_score}"
    elif record["legitimacy"]["verdict"] == "suspicious":
        final, rule = "human-review", "suspicious"
        reason = "suspicious legitimacy: " + "; ".join(record["legitimacy"]["signals"])[:200]
    elif model == "apply" and not record["dimensions"]["location_ok"]:  # the model contradicts itself: apply on a place it says does not fit
        final, rule, reason = "human-review", "location", "location_ok is false but the model recommends apply"
    else:
        final, rule, reason = model, "model", f"model recommends {model}: {record['reasons'][0]}"
    return {"job_id": record["job_id"], "recommend": final, "status": STATUS_FOR[final], "score": round(fit * 20),
            "rule": rule, "reason": reason, "overridden": final != model}


_BARE_PLACES = ("remote", "anywhere", "worldwide", "global")
_REMOTE_WORD = re.compile(r"\b(?:remote|anywhere)\b")
_ONLY_COUNTRY = re.compile(r"(?:united states(?: of america)?|u\.?s\.?a?\.?)")


def preferred_locations(home):
    """The `locations` list of <home>/profile/preferences.yaml; [] when the file is absent, unreadable or has no list (then nothing is overridden)."""
    try:
        data = miniyaml.load(Path(home) / "profile" / "preferences.yaml")
        locs = data.get("locations") if isinstance(data, dict) else None
        return [x for x in locs if isinstance(x, str)] if isinstance(locs, list) else []
    except Exception:  # noqa: BLE001 - a profile that cannot be read must never stop a score; the model's own location_ok then stands
        return []


def _wanted_locations(locations):
    """Each entry as (kind, words): "remote" for "Remote (United States)" (a place this machine may be), "near" for "Nashville, TN"."""
    wanted = []
    for loc in locations or ():
        if not isinstance(loc, str) or not loc.strip():
            continue
        s = loc.strip().lower()
        if s.startswith("remote"):
            m = re.search(r"\(([^)]*)\)|,\s*(.+)$", s)
            w = (m.group(1) or m.group(2)).strip() if m else ""
            if w:
                wanted.append(("remote", w))
        else:
            w = s.split(",")[0].strip()
            if w:
                wanted.append(("near", w))
    return wanted


def location_fits(posting, locations):
    """False only when the posting names places and none of them can be worked from the owner's list; True when one can; None when
    it cannot tell (no list, no places, a bare "Remote", or the bare country with no word saying how). A remote entry must also say
    remote: "Cottonwood Heights, Utah, United States" is not "Remote (United States)" just because both name the country.
    shortcut: substring match on city or region words, no geocoding; upgrade when a real miss shows up."""
    wanted = _wanted_locations(locations)
    places = [x.strip().lower() for x in re.split(r"[;|]", posting) if x.strip()] if isinstance(posting, str) else []
    if not wanted or not places or any(p in _BARE_PLACES for p in places):
        return None
    hit = lambda w, p: w in p or (w == "united states" and re.search(r"(?<!\w)(usa|us|u\.s\.)(?!\w)", p) is not None)  # noqa: E731
    unknown = False
    for kind, w in wanted:
        for p in places:
            if not hit(w, p):
                continue
            if kind == "near" or _REMOTE_WORD.search(p):
                return True
            if _ONLY_COUNTRY.fullmatch(p.strip()):   # "United States" alone: how it is worked is not said
                unknown = True
    return None if unknown else False


def enforce_location(record, posting, locations):
    """A copy of the record with dimensions.location_ok forced to false when the posting cannot fit. It only ever lowers: the model can
    be more careful than this check, never less."""
    if location_fits(posting, locations) is False and isinstance(record.get("dimensions"), dict):
        return {**record, "dimensions": {**record["dimensions"], "location_ok": False}}
    return record


def _host(value):
    """Lower-case host without www. or a trailing dot; '' for nothing; None when it cannot be read. Backslashes
    count as slashes (as a browser reads them), so 'linkedin.com\\@evil.test' is linkedin.com."""
    s = str(value or "").strip().replace("\\", "/")
    if not s:
        return ""
    try:
        host = urlsplit(s if "//" in s else "//" + s).hostname or ""
    except ValueError:
        return None
    host = host.lower().rstrip(".")
    return host[4:] if host.startswith("www.") else host


def should_call_model(job, gates):
    """(True, None) when the posting may go to the model, else (False, why). Ask this before any model call.
    Site: the host of the posting url (or the site field) is the excluded site or a subdomain of it, never a look-alike.
    Company: the normalised name (case, punctuation and legal suffix ignored) equals an excluded company."""
    if not isinstance(job, dict) or not isinstance(gates, dict):
        raise ValueError("job and gates must be objects")
    hosts = [_host(job.get("url")), _host(job.get("site"))]
    if None in hosts:
        return False, "unparseable-url"  # cannot tell where it points: fail closed
    for e in gates.get("excludedSites") or []:
        site = _host(e.get("site") if isinstance(e, dict) else e)
        if site and any(h == site or h.endswith("." + site) for h in hosts):
            return False, f"excluded-site:{site}"
    company = ledger.norm_company(job.get("company"))
    if company and any(company == ledger.norm_company(e.get("company") if isinstance(e, dict) else e)
                       for e in gates.get("excludedCompanies") or []):
        return False, "excluded-company"
    return True, None


# ---------------------------------------------------------------- model text -> one object
_FENCE = re.compile(r"[^`{}]*```(?:json)?[ \t]*\r?\n(?P<body>.*?)\r?\n?```", re.S)


def _refuse_constant(name):
    raise ValueError(f"{name} is not allowed in JSON")


def _finite_float(text):
    v = float(text)
    if not math.isfinite(v):
        raise ValueError("number out of range")
    return v


def _no_duplicates(pairs):
    keys = [k for k, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key in JSON object")
    return dict(pairs)


def _shallow(text, limit=8):
    depth, in_str, esc = 0, False, False
    for ch in text:
        if in_str:
            in_str, esc = (ch != '"' or esc), (ch == "\\" and not esc)
        elif ch == '"':
            in_str = True
        elif ch in "{[":
            depth += 1
            if depth > limit:
                return False
        elif ch in "}]":
            depth -= 1
    return True


def parse_model_output(text):
    """The one JSON object in model text: bare, or inside one ``` fence, after at most a sentence with no braces.
    Refuses two objects, anything after the object (trailing instructions), duplicate keys, NaN, Infinity and
    out-of-range numbers, deep nesting. Raises ValueError."""
    if not isinstance(text, str):
        raise ValueError("model output must be text")
    if len(text) > MAX_TEXT:
        raise ValueError("model output is too long")
    s = text.strip()
    if "```" in s:
        m = _FENCE.fullmatch(s)
        if not m:
            raise ValueError("expected exactly one fenced block and nothing after it")
        s = m.group("body")
    start = s.find("{")
    if start < 0 or "}" in s[:start]:
        raise ValueError("no single JSON object found")
    if not _shallow(s[start:]):
        raise ValueError("JSON is nested too deeply")
    try:
        obj, end = json.JSONDecoder(parse_constant=_refuse_constant, parse_float=_finite_float,
                                    object_pairs_hook=_no_duplicates).raw_decode(s, start)
    except (ValueError, RecursionError) as e:
        raise ValueError(f"not valid JSON: {e}"[:200]) from None
    if s[end:].strip():
        raise ValueError("text after the JSON object (a second object or trailing instructions)")
    return obj


# ---------------------------------------------------------------- CLI
def _read(path):
    if path == "-":
        return sys.stdin.read(MAX_TEXT + 1)
    with open(path, encoding="utf-8") as f:
        return f.read(MAX_TEXT + 1)


def _evaluate(conn, args, gates):
    job = ledger._job(conn, args.job)
    if job["status"] not in MAY_EVALUATE:
        raise ledger.Refused(f"job {args.job} is {job['status']}: only {', '.join(MAY_EVALUATE)} jobs are evaluated")
    if gates is not None:
        call, why = should_call_model(dict(job), gates)
        if not call:  # the record, if there is one, is not even read
            d = decide(None, excluded=True)
            d.update(job_id=args.job, reason=f"excluded: {why}")
            ledger.set_status(conn, args.job, d["status"], f"evaluation: {d['reason']}")
            return 0, d
    try:
        text = _read(args.record)
        if len(text) > MAX_TEXT:
            raise ValueError("record is too long")
        obj = parse_model_output(text)
        ok, errors = validate_record(obj)
        if ok and obj["job_id"] != args.job:
            ok, errors = False, ["job_id: does not match --job"]
    except UnicodeDecodeError:
        ok, errors = False, ["record is not UTF-8 text"]
    except ValueError as e:
        ok, errors = False, [str(e)]
    if not ok:
        ledger.add_event(conn, "evaluate", f"evaluate:{args.job}", ("invalid-record: " + "; ".join(errors))[:300])
        return 1, {"ok": False, "job_id": args.job, "errors": errors}
    obj = enforce_location(obj, job["location"], preferred_locations(args.home))
    d = decide(obj, args.min_score)
    ledger.save_evaluation(conn, args.job, json.dumps(obj), d["score"], d["reason"])
    ledger.set_status(conn, args.job, d["status"], f"evaluation: {d['reason']}")  # never internal: no door-only status
    return 0, d


def main(argv=None):
    p = argparse.ArgumentParser(prog="evaluate.py")
    p.add_argument("--home", required=True)
    p.add_argument("--job", required=True)
    p.add_argument("--record", required=True, help="the model's JSON record: a file, or - for stdin")
    p.add_argument("--min-score", type=float, default=4.0, help="floor on the 1-5 scale (default 4.0)")
    p.add_argument("--gates", help="gates.json: a posting it excludes is skipped without reading the record")
    try:
        args = p.parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    try:
        if not 1.0 <= args.min_score <= 5.0:
            raise ValueError("--min-score must be from 1.0 to 5.0")
        gates = load_gates(args.gates) if args.gates else None
        conn = ledger.connect(args.home)
        try:
            code, out = _evaluate(conn, args, gates)
        finally:
            conn.close()
    except ledger.Refused as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return 3
    except (ValueError, OSError, sqlite3.Error) as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return 2
    print(json.dumps(out))
    return code


if __name__ == "__main__":
    sys.exit(main())
