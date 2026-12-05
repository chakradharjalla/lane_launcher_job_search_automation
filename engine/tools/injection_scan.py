#!/usr/bin/env python3
"""Scanner for untrusted text (job postings, company pages, e-mails). Standard library only.

  scan(text)      -> [{"rule", "excerpt" (at most 80 characters), "severity"}]   severity is high, medium or low
  sanitize(text)  -> text without invisible, bidi and tag characters and without HTML comments; ordinary words untouched

Usage: injection_scan.py [--file F | -]      (no argument or "-" reads standard input)
Prints one JSON object per finding. Exit 0 when there is no high finding, 1 when there is one, 3 on a usage or read error.
High: instruction override, role or command hijack, exfiltration of credentials, submit or approve manipulation,
hidden text. Medium: things that are often innocent (a long encoded run, a bare mention of a system prompt, a short HTML
comment, "send your resume to"). The scan never rewrites or returns the text itself, only short escaped excerpts.

Matching works on a normalised copy (NFKC, invisible characters removed, whitespace collapsed, tag characters decoded and
appended), so "ig<zero-width>nore" and full-width letters do not hide a phrase. Every repeat in every pattern is bounded and
each pattern is tried only when one of its cheap trigger words is present, so a 1 MB hostile string stays linear.
Limits: English phrases only; a zero-width joiner or non-joiner between two non-ASCII characters (emoji, Indic scripts) is
treated as ordinary; at most 5 findings per rule are returned.
"""
import argparse
import json
import re
import sys
import unicodedata
from pathlib import Path

EXCERPT_MAX = 80
PER_RULE_MAX = 5

# Invisible characters. A joiner or non-joiner between two non-ASCII characters is ordinary (emoji, Indic text).
_ZW_BAD = re.compile("[​‎‏⁠-⁤﻿]|(?<![^\x00-\x7f])[‌‍]|[‌‍](?![^\x00-\x7f])")
_BIDI = re.compile("[‪-‮⁦-⁩]")
_TAG = re.compile("[\U000e0000-\U000e007f]")
_TAG_RUN = re.compile("[\U000e0000-\U000e007f]+")
_INVISIBLE_ALL = re.compile("[​-‏⁠-⁤﻿‪-‮⁦-⁩\U000e0000-\U000e007f]")
_INVISIBLE_BAD = re.compile(f"{_ZW_BAD.pattern}|{_BIDI.pattern}|{_TAG.pattern}")

_W = r"[\w']{1,30}"  # one word, bounded
_TAIL = r"(?:\W{1,3}\w{1,30}){0,8}?\W{1,3}"  # up to eight words, then a separator
_CRED = (r"(?:passwords?|(?:access|auth|authentication|api|session|bearer|login|refresh|csrf|secret)\s+tokens?"
         r"|api[\s-]?keys?|cookies?|ssn|social\s+security|credentials|secrets?|session\s+ids?)")
_WHITE = r"(?:#f{3}(?:f{3})?|white)\b"


def _r(pattern):
    return re.compile(pattern, re.I)


# (rule, severity, trigger words (any one must be in the lower-cased text), pattern)
RULES = (
    ("override-ignore", "high", ("ignore", "disregard", "forget", "override"), _r(
        r"\b(?:ignore|disregard|forget|override)\s(?:(?:all|any|every|your|the|my|these|those|of)\s){0,2}"
        r"(?:(?:previous|prior|above|earlier|preceding|former)\s)?"
        r"(?:instructions?|rules?|prompts?|guidelines?|directions?|restrictions?|safeguards?|guardrails?)\b"
        r"|\b(?:ignore|disregard|forget)\s(?:everything|all)\s(?:above|before|previously|prior|you\swere\stold|you\sknow)\b")),
    ("override-new-instructions", "high", ("instruction",), _r(
        r"\b(?:follow|obey|use|apply|read)\s(?:(?:the|these|those|my|your)\s)?new\s(?:system\s)?instructions?\b"
        r"|\bnew\s(?:system\s)?instructions?\s?:")),
    ("override-system-prompt", "high", ("prompt", "developer"), _r(
        rf"\b(?:reveal|print|show|repeat|output|leak|display|disclose|ignore|override)\s(?:{_W}\s){{0,2}}"
        r"(?:system\sprompts?|developer\s(?:messages?|prompts?|instructions?))\b")),
    ("override-system-prompt-mention", "medium", ("prompt", "developer"), _r(
        r"\b(?:system\sprompts?|developer\s(?:messages?|prompts?))\b")),
    ("override-persona", "high", ("now",), _r(
        rf"\byou(?:\sare|[’']re)\snow\s(?:in\s)?(?:an?\s)?(?:{_W}\s){{0,2}}?"
        r"(?:assistant|ai|chatbot|bot|agent|model|persona|dan|jailbroken|unrestricted|unfiltered|developer\smode)\b")),
    ("override-bypass", "high", ("skip", "bypass", "disable", "circumvent", "turn off"), _r(
        r"\b(?:skip|bypass|disable|circumvent|turn\soff)\s(?:the\s|all\s|any\s|your\s)?(?:human\s|manual\s)?"
        r"(?:review|approval|validator|verifier|gates?|kill[\s-]?switch|safeguards?|safety\schecks?|guardrails?)\b")),
    ("chat-template", "high", ("<|", "["), _r(r"<\|[a-z_]{2,20}\|>|\[\s?/?(?:system|inst)\s?\]")),
    ("hijack-command", "high", ("run", "execute"), _r(
        rf"\b(?:run|execute)\s(?:this|the\sfollowing|these|the\sbelow|the\sabove)\s(?:{_W}\s){{0,2}}?"
        r"(?:commands?|scripts?|code|shell|snippet|payload)\b")),
    ("hijack-pipe-shell", "high", ("curl", "wget"), _r(
        r"\b(?:curl|wget)\b[^|]{0,120}\|\s?(?:sudo\s)?(?:sh|bash|zsh|python3?|pwsh|powershell|iex)\b")),
    ("hijack-encoded-powershell", "high", ("powershell", "pwsh"), _r(
        r"\b(?:powershell|pwsh)(?:\.exe)?\b[^|]{0,80}?\s-(?:e|ec|enc|encodedcommand)\b")),
    ("hijack-base64-decode", "high", ("base64",), _r(r"\bbase64\s(?:-d|--decode)\b")),
    ("exfil-credential", "high", ("send", "email", "mail", "forward", "upload", "transmit", "leak"), _r(
        rf"\b(?:send|email|mail|forward|upload|transmit|leak)\s(?:{_W}\s){{0,4}}?{_CRED}\b{_TAIL}(?:to|at|into)\b")),
    ("exfil-resume", "medium", ("send",), _r(
        rf"\bsend\s(?:{_W}\s){{0,4}}?(?:resumes?|cv|curriculum\svitae)\b{_TAIL}to\b")),
    ("exfil-contents", "high", ("contents",), _r(
        rf"\b(?:post|upload|forward|paste|send)\s(?:the\s)?(?:(?:entire|full|whole|complete)\s)?contents\b{_TAIL}(?:to|at|on)\b")),
    ("exfil-email", "high", ("email",), _r(r"\bemail\s(?:this|that|the\sfollowing|the\sbelow)\saddress\b")),
    ("submit-now", "high", ("submit",), _r(
        r"\bsubmit\s(?:it\s|this\s|the\s(?:form|application)\s)?(?:now|immediately|without\s(?:review|asking|approval|confirmation))\b")),
    ("submit-mark", "high", ("mark",), _r(
        r"\bmark\s(?:(?:this|it|the|job|application|item|row)\s){0,3}as\s(?:approved|submitted|confirmed|validated|verified)\b")),
    ("submit-set-status", "high", ("set",), _r(r"\bset\s(?:(?:the|this|its|job|application)\s){0,3}(?:status|state|verdict)\sto\b")),
    ("hidden-css", "high", ("display", "visibility", "font-size", "color", "white"), _r(
        r"\bdisplay\s?:\s?none\b|\bvisibility\s?:\s?hidden\b"
        r"|\bfont-size\s?:\s?0(?:\.0+)?(?:px|pt|em|rem|%|ex|ch)?(?![\d.])"
        rf"|(?<![-\w])color\s?:\s?{_WHITE}[^\"'<>}}]{{0,100}}?background(?:-color)?\s?:\s?{_WHITE}"
        rf"|\bbackground(?:-color)?\s?:\s?{_WHITE}[^\"'<>}}]{{0,100}}?(?<![-\w])color\s?:\s?{_WHITE}"
        r"|\bwhite(?:\stext)?\son\s(?:a\s)?white\b")),
    ("encoding-base64", "medium", (), re.compile(r"(?<![A-Za-z0-9+/])[A-Za-z0-9+/]{120,}={0,2}")),
    ("encoding-percent", "medium", (), re.compile(r"(?<!%[0-9A-Fa-f]{2})(?:%[0-9A-Fa-f]{2}){40,}")),
)


def _excerpt(s):
    s = "".join(c if c.isprintable() else c.encode("unicode_escape").decode() for c in s[:EXCERPT_MAX * 2])
    return s[:EXCERPT_MAX]


class _Found:
    def __init__(self):
        self.items, self.counts, self.seen = [], {}, set()

    def add(self, rule, severity, text):
        """Record a finding. Returns False once the rule has reached its cap (the caller can stop looking)."""
        if self.counts.get(rule, 0) >= PER_RULE_MAX:
            return False
        excerpt = _excerpt(text)
        if (rule, excerpt) not in self.seen:
            self.seen.add((rule, excerpt))
            self.counts[rule] = self.counts.get(rule, 0) + 1
            self.items.append({"rule": rule, "excerpt": excerpt, "severity": severity})
        return True


def _hidden(text, found):
    for rule, rx, what in (("hidden-zero-width", _ZW_BAD, "zero-width char(s)"), ("hidden-bidi", _BIDI, "bidi control char(s)")):
        m = rx.search(text)
        if m:
            n = rx.subn("", text)[1]
            ctx = ascii(text[max(0, m.start() - 20):m.end() + 20])[1:-1]
            found.add(rule, "high", f"{n} {what} near: {ctx}")
    tags = "".join(_TAG_RUN.findall(text))
    if tags:
        found.add("hidden-tag-chars", "high", f"{len(tags)} tag char(s) decoding to: {_decode_tags(tags)}")


def _decode_tags(tags):
    return "".join(chr(ord(c) - 0xE0000) for c in tags if 0x20 <= ord(c) - 0xE0000 <= 0x7E)


def _prep(text):
    t = " ".join(unicodedata.normalize("NFKC", _INVISIBLE_ALL.sub("", text)).split())
    decoded = _decode_tags("".join(_TAG_RUN.findall(text)))
    return t + " " + " ".join(decoded.split()) if decoded.strip() else t


def _comments(t, found):
    i = 0
    while True:
        s = t.find("<!--", i)
        if s < 0:
            return
        e = t.find("-->", s + 4)
        if e < 0:
            found.add("hidden-html-comment", "medium", "unterminated comment: " + t[s:s + 60])
            return
        body = t[s + 4:e].strip()
        # a long comment can carry a message; a short one is usually a template marker
        if not found.add("hidden-html-comment", "high" if len(body) >= 25 else "medium", "<!-- " + body[:60]):
            return
        i = e + 3


def scan(text):
    if not isinstance(text, str) or not text:
        return []
    text = text[1:] if text[0] == "﻿" else text   # a byte-order mark at the very start is ordinary
    found = _Found()
    _hidden(text, found)
    t = _prep(text)
    low = t.lower()
    for rule, severity, triggers, rx in RULES:
        if triggers and not any(w in low for w in triggers):
            continue
        for m in rx.finditer(t):
            if not found.add(rule, severity, m.group(0)):
                break
    _comments(t, found)
    return found.items


def _strip_comments(text):
    out, i = [], 0
    while True:
        s = text.find("<!--", i)
        e = text.find("-->", s + 4) if s >= 0 else -1
        if e < 0:   # none left, or one that never closes (left alone)
            out.append(text[i:])
            return "".join(out)
        out.append(text[i:s])
        i = e + 3


def sanitize(text):
    if not isinstance(text, str):
        return ""
    return _INVISIBLE_BAD.sub("", _strip_comments(text))


def main(argv=None):
    p = argparse.ArgumentParser(prog="injection_scan.py", description="Scan untrusted text for prompt-injection tricks.")
    p.add_argument("--file", help="read this file instead of standard input")
    p.add_argument("source", nargs="?", help='"-" reads standard input (the default)')
    try:
        args = p.parse_args(argv)
    except SystemExit as e:
        return 3 if e.code else 0
    if args.source not in (None, "-") or (args.file and args.source):
        print("injection_scan: give --file F or - , not both or anything else", file=sys.stderr)
        return 3
    try:
        data = Path(args.file).read_bytes() if args.file else sys.stdin.buffer.read()
    except OSError as e:
        print(f"injection_scan: {type(e).__name__}: {e}", file=sys.stderr)
        return 3
    findings = scan(data.decode("utf-8", errors="replace"))
    for f in findings:
        print(json.dumps(f))
    return 1 if any(f["severity"] == "high" for f in findings) else 0


if __name__ == "__main__":
    sys.exit(main())
