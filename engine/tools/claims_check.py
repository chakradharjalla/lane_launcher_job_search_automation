#!/usr/bin/env python3
"""Truthfulness gate for tailored output. Standard library only.

The tailor lane writes staging/<job id>/claims.json: a list of {"claim": "...", "source": "..."} where source is the
exact line of profile/resume.md that supports the claim. This tool checks, with no model involved:
  (a) the source occurs in the master resume (NFKC, whitespace collapsed, case folded; an empty source never matches);
  (b) every number, year, percent and proper-noun-looking token of the claim is in the master resume;
  (c) every number and proper-noun-looking token in each tailored output file is in the master resume, the posting
      text or the answers text (pass those as files).
Usage: claims_check.py --resume FILE --claims FILE --output FILE [--output FILE ...] [--posting FILE] [--answers FILE]
Prints one JSON object. Exit 0 PASS, 1 any FAIL, 3 usage or unreadable input. Reads only the files it is given.

Known limits (shortcuts, tighten when a real miss shows up):
  - a claim is checked against the whole resume, not only its own source line;
  - a single capitalised word at the start of a sentence is treated as an ordinary word, so an invented one-word
    employer in that position is missed (it is caught anywhere else, and as a pair such as "Globex Corporation");
  - spelled-out numbers are understood for two to twelve and twenty to fifty only ("one" is too common a word);
  - a name is matched as a whole word, so "Acme Corporation" does not support "Acme Corp".
"""
import argparse
import json
import re
import sys
import unicodedata
from pathlib import Path

# NFKC does not fold these, so map them by hand: zero-width and soft-hyphen characters vanish, dashes and quotes go ASCII.
_TABLE = {**dict.fromkeys(map(ord, "­​‌‍‎‏⁠﻿")),
          **{ord(c): "-" for c in "‐‑‒–—―−"},
          **{ord(c): "'" for c in "‘’‚‛′"},
          **{ord(c): '"' for c in "“”„‟"}}

# Words that look like names but are not claims about the owner: months, days, common acronyms, greetings, headings.
ALLOW = tuple("""january february march april may june july august september october november december
jan feb mar apr jun jul aug sep sept oct nov dec monday tuesday wednesday thursday friday saturday sunday
mon tue tues wed thu thur thurs fri sat sun
ceo cfo cto coo vp hr it qa pm us u.s usa uk eu api faq pdf id ok am
dear hello hi hiring manager regards sincerely thanks thank best kind cheers
summary experience skills education projects certifications profile professional objective contact references awards
publications languages technical work history employment""".split())

_WORD = re.compile(r"[^\W_]+(?:[.'&][^\W_]+)*(?:\+\+|[+#])?")
_NUM = re.compile(r"(?<!\w)(\d+(?:[.,]\d+)*)(?:[ ]?(k|m|b|thousand|million|billion|%|percent|percentage)(?!\w))?", re.I)
_UNIT = {"k": "k", "thousand": "k", "m": "m", "million": "m", "b": "b", "billion": "b", "%": "%", "percent": "%", "percentage": "%"}
_WORDNUM = {w: str(n) for w, n in (("two", 2), ("three", 3), ("four", 4), ("five", 5), ("six", 6), ("seven", 7), ("eight", 8),
                                   ("nine", 9), ("ten", 10), ("eleven", 11), ("twelve", 12), ("twenty", 20), ("thirty", 30),
                                   ("forty", 40), ("fifty", 50))}
_WORDNUM_RE = re.compile(r"\b(" + "|".join(_WORDNUM) + r")\b", re.I)
_LISTNO = re.compile(r"(?m)^[ \t]*\d+[.)][ \t]+")   # "1. " at the start of a line is list numbering, not a fact
_BREAK = re.compile(r"[.!?:;\n]")                    # a gap holding one of these between two words starts a sentence
SNIPPET = 80


def clean(text):
    """NFKC, zero-width characters gone, dashes and quotes plain. Keeps case and line breaks."""
    return unicodedata.normalize("NFKC", str(text)).translate(_TABLE)


def norm(text):
    return " ".join(clean(text).split()).casefold()


def numbers(text):
    """Numbers in order of appearance, as strings: '3', '35%', '120k', '2019'. Spelled-out two..twelve become digits."""
    t = _LISTNO.sub("", clean(text))
    out = [m.group(1).replace(",", "") + _UNIT.get((m.group(2) or "").casefold(), "") for m in _NUM.finditer(t)]
    out += [_WORDNUM[m.group(1).casefold()] for m in _WORDNUM_RE.finditer(t)]
    return list(dict.fromkeys(out))


def _key(token):
    k = token.casefold()
    return k[:-2] if k.endswith("'s") else k


def words(text):
    """[(token, starts_a_sentence)] for every word-like token."""
    t, out, prev_end = clean(text), [], None
    for m in _WORD.finditer(t):
        out.append((m.group(0), prev_end is None or bool(_BREAK.search(t, prev_end, m.start()))))
        prev_end = m.end()
    return out


def vocab(text):
    v = set()
    for tok, _ in words(text):
        k = _key(tok)
        v.add(k)
        if "." in k:
            v.update(p for p in k.split(".") if p)
    return v


def _name_like(tok, at_start):
    if len(tok) < 2 or tok[0].isdigit() or not any(c.isupper() for c in tok) or _key(tok) in ALLOW:
        return False
    return not (at_start and tok[0].isupper() and tok[1:].islower() and tok.isalpha())   # "Built", "Using": ordinary words


def unsupported(text, ok_numbers, ok_vocab):
    """Reasons for every number or name in text that is in neither set: unsupported-number:N, unsupported-name:Token."""
    reasons = [f"unsupported-number:{n}" for n in numbers(text) if n not in ok_numbers]
    seen = set()
    for tok, at_start in words(text):
        k = _key(tok)
        if k not in seen and _name_like(tok, at_start) and k not in ok_vocab:
            seen.add(k)
            reasons.append("unsupported-name:" + re.sub(r"(?i)'s$", "", tok))
    return reasons


def check(resume, claims, outputs, posting="", answers=""):
    """claims: the parsed claims.json list. outputs: {name: text}. Returns {"overall", "claims": [...], "outputs": [...]}."""
    master, master_nums, master_vocab = norm(resume), set(numbers(resume)), vocab(resume)
    results = []
    for item in claims:
        ok = isinstance(item, dict) and isinstance(item.get("claim"), str) and isinstance(item.get("source"), str)
        claim, source = (item["claim"], item["source"]) if ok else ("", "")
        reasons = [] if ok else ["malformed-claim"]
        if ok:
            src = norm(source)
            if not src or src not in master:
                reasons.append("source-not-in-resume")
            reasons += unsupported(claim, master_nums, master_vocab)
        results.append({"claim": (claim if ok else str(item))[:SNIPPET], "result": "FAIL" if reasons else "PASS",
                        "reason": ",".join(reasons), "reasons": reasons})
    allowed = "\n".join((resume, posting, answers))
    allowed_nums, allowed_vocab = set(numbers(allowed)), vocab(allowed)
    checked = []
    for name, text in outputs.items():
        reasons = unsupported(text, allowed_nums, allowed_vocab)
        checked.append({"file": name, "result": "FAIL" if reasons else "PASS", "reasons": reasons})
    failed = any(r["result"] == "FAIL" for r in results + checked)
    return {"overall": "FAIL" if failed else "PASS", "claims": results, "outputs": checked}


def _read(path):
    return Path(path).read_text(encoding="utf-8", errors="replace")


def main(argv=None):
    p = argparse.ArgumentParser(prog="claims_check.py", description="Truthfulness gate for the tailor lane's claims and outputs.")
    p.add_argument("--resume", required=True)
    p.add_argument("--claims", required=True)
    p.add_argument("--output", action="append", required=True, help="a tailored file to check; repeat for each")
    p.add_argument("--posting")
    p.add_argument("--answers")
    try:
        args = p.parse_args(argv)
    except SystemExit as e:
        return 3 if e.code else 0
    try:
        claims = json.loads(_read(args.claims))
        if not isinstance(claims, list):
            raise ValueError("claims file must hold a JSON list")
        result = check(_read(args.resume), claims, {o: _read(o) for o in args.output},
                       _read(args.posting) if args.posting else "", _read(args.answers) if args.answers else "")
    except (OSError, ValueError) as e:  # unreadable file, bad JSON
        print(f"claims_check: {type(e).__name__}: {e}", file=sys.stderr)
        return 3
    print(json.dumps(result))
    return 0 if result["overall"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
