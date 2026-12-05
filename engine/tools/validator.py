#!/usr/bin/env python3
"""Field validator: deterministic PASS/FAIL per form field, plus a form hash.

Models propose, this script disposes. It never fills or fabricates a value. Rules:
  - every required field has a value;
  - each value traces to answers / custom / resume (the `source` the filler recorded) AND
    the value really is in the answers (a wrong injected value fails);
  - a gated question passes ONLY when the filler names an `answer_key` from that category's own
    namespace (table below) and that entry holds an explicit, non-empty scalar equal to the value.
    No key, a key from another category, or a missing/null/empty answer gives `needs-answer:<category>`.
    There is no "any matching answer anywhere" fallback for gated fields. One exception: a demographics
    field whose value is a decline phrase passes on the explicit `eeo.policy` answer;
  - a legal attestation, certification or signature field is NEVER passed, whatever the answers file says: it fails with
    `attestation-needs-human` (the guide: those are a person's to do);
  - a Yes/No (boolean) value passes only against the boolean answer the filler names with `answer_key`; no unkeyed field matches
    a boolean answer, and a key must name one scalar answer, never a whole section;
  - a field is classified from its label, its name and its option texts together;
  - a `source: resume` value must appear in the resume text as whole words (never inside a longer word) when one is given;
    with none, the result says `resume-unchecked` instead of silently trusting the source.
Usage: python validator.py --snapshot form.json --answers answers.yaml --gates gates.json [--resume resume.md]
Exit: 0 PASS, 1 FAIL, 2 usage or load error. Output is JSON.
"""
import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

SOURCES = ("answers", "custom", "resume")

# Answer-key namespaces. A gated field of category X may only be answered from the answers tree
# under one of these top-level names (the key is "<namespace>.<anything>"):
#   work-authorization -> work_authorization.*     sponsorship      -> sponsorship.*
#   salary             -> salary.*                 demographics     -> demographics.*
#   disability         -> disability.*             veteran          -> veteran.*
#   criminal-history   -> criminal_history.*       clearance        -> clearance.*
#   legal-attestation  -> legal.*                  relocation       -> relocation.*
ANSWER_NAMESPACE = {
    "work-authorization": "work_authorization", "sponsorship": "sponsorship", "salary": "salary",
    "demographics": "demographics", "disability": "disability", "veteran": "veteran",
    "criminal-history": "criminal_history", "clearance": "clearance", "legal-attestation": "legal",
    "relocation": "relocation",
}

# Label keywords per gated category. Only categories listed in gates.json are enforced.
GATED_KEYWORDS = {
    "work-authorization": r"work(ing)?\s+authori[sz]|authori[sz]ed\s+to\s+work|legally\s+(authori[sz]ed|eligible)|eligible\s+to\s+work|right\s+to\s+work|employment\s+authori[sz]ation",
    "sponsorship": r"sponsor|\bvisas?\b|\bh-?1-?b\b|(?-i:\bOPT\b)|optional\s+practical\s+training",
    "salary": r"salary|compensation|pay\s+expect|desired\s+pay|expected\s+pay|hourly\s+rate",
    "demographics": r"\bgender\b|\bsex\b|\brace\b|ethnic|hispanic|latino|sexual\s+orientation|\bpronouns?\b|demographic|\blgbt",
    "disability": r"disabilit",
    "veteran": r"veteran|military|armed\s+forces|protected\s+vet",
    "criminal-history": r"criminal|convict|felony|misdemeanor|arrest|found\s+guilty|\bguilty\b",
    "clearance": r"clearance",
    "legal-attestation": r"attest|certify|signature|\bsign\s+(here|below)|electronic\s+sign|i\s+agree|acknowledge|consent",
    "relocation": r"relocat",
}
# German and Spanish: the three most important terms each, matched as plain substrings (case-folded).
EXTRA_KEYWORDS = (
    ("work-authorization", "arbeitserlaubnis"), ("sponsorship", "visum"), ("criminal-history", "vorstrafe"),
    ("work-authorization", "permiso de trabajo"), ("sponsorship", "visado"), ("criminal-history", "antecedentes penales"),
)


def norm(s):
    return re.sub(r"\s+", " ", str(s).strip().lower())


def form_hash(fields):
    """Hash of labels, names, types and required flags in form order. Never the values."""
    canon = [[norm(f.get("label", "")), str(f.get("name", "")).strip(), norm(f.get("type", "")), bool(f.get("required"))]
             for f in fields]
    return hashlib.sha256(json.dumps(canon, separators=(",", ":")).encode("utf-8")).hexdigest()


def _is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def _text(v):
    """A non-blank string (the one rule for every label, source, name and id in gates.json)."""
    return isinstance(v, str) and v.strip() != ""


def _no_constant(name):
    raise ValueError(f"gates.json: {name} is not valid JSON")


def _pairs(pairs):
    """An object may not hold two keys that differ only in letter case (PowerShell's ConvertFrom-Json refuses them too)."""
    seen = {}
    for k, _ in pairs:
        if seen.setdefault(k.lower(), k) != k:
            raise ValueError(f"gates.json: keys {seen[k.lower()]!r} and {k!r} differ only in letter case")
    return dict(pairs)


def load_gates(path):
    """Read gates.json. THE rule set, enforced alike by Test-LaneGates in gates.lib.ps1 (tests/gates-parity.test.ps1 holds them to it):
      file     UTF-8 with or without a BOM; strict JSON (no comments, trailing commas, NaN); one object; keys read in exact case
               and no two keys of an object differ only in case
      version  the integer 1                     updated  the string YYYY-MM-DD (digits 0-9)
      holdMechanism, autoSubmit, caps   objects, each with a non-blank string `source`; holdMechanism also a non-blank `label`
      autoSubmit  enabled and requireVerifierPass true or false; minScore an integer 0-100; sites a non-empty list of non-blank strings
      caps     perHour, perDay, perCompanyPerWeek integers 0 to 2147483647
      excludedSites(site) excludedCompanies(company) gatedQuestions(category) frozenItems(id) sequencing(before, after)
               lists of objects; each entry has those keys and a `source`, all non-blank strings; gatedQuestions is not empty
    Fails closed with ValueError (OSError when the file cannot be read)."""
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8-sig"), parse_constant=_no_constant, object_pairs_hook=_pairs)
    except RecursionError:
        raise ValueError("gates.json: nested too deeply") from None
    if not isinstance(data, dict) or not _is_int(data.get("version")) or data["version"] != 1:
        raise ValueError("gates.json: unsupported version")
    if not isinstance(data.get("updated"), str) or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", data["updated"]):
        raise ValueError("gates.json: updated must be YYYY-MM-DD")
    for key in ("holdMechanism", "autoSubmit", "caps"):
        if not isinstance(data.get(key), dict):
            raise ValueError(f"gates.json: missing section {key}")
        if not _text(data[key].get("source")):
            raise ValueError(f"gates.json: {key} has no source")
    if not _text(data["holdMechanism"].get("label")):
        raise ValueError("gates.json: holdMechanism has no label")
    auto, caps = data["autoSubmit"], data["caps"]
    for b in ("enabled", "requireVerifierPass"):
        if not isinstance(auto.get(b), bool):
            raise ValueError(f"gates.json: autoSubmit.{b} must be true or false")
    ms = auto.get("minScore")
    if not _is_int(ms) or not 0 <= ms <= 100:
        raise ValueError("gates.json: autoSubmit.minScore must be an integer 0-100")
    sites = auto.get("sites")
    if not isinstance(sites, list) or not sites or not all(_text(x) for x in sites):
        raise ValueError("gates.json: autoSubmit.sites must be a non-empty list of names")
    for c in ("perHour", "perDay", "perCompanyPerWeek"):
        if not _is_int(caps.get(c)) or not 0 <= caps[c] <= 2147483647:
            raise ValueError(f"gates.json: caps.{c} must be an integer 0 or more")
    # list name -> keys every entry must carry (non-blank strings) besides `source`
    lists = {"excludedSites": ("site",), "excludedCompanies": ("company",), "gatedQuestions": ("category",),
             "frozenItems": ("id",), "sequencing": ("before", "after")}
    for key, need in lists.items():
        if not isinstance(data.get(key), list):
            raise ValueError(f"gates.json: {key} must be a list")
        for i, e in enumerate(data[key]):
            if not isinstance(e, dict):
                raise ValueError(f"gates.json: {key}[{i}] is not an object")
            for k in (*need, "source"):
                if not _text(e.get(k)):
                    raise ValueError(f"gates.json: {key}[{i}] has no {k}")
    if not data["gatedQuestions"]:
        raise ValueError("gates.json: gatedQuestions is empty, so nothing would be gated")
    return data


def load_answers(path):
    p = Path(path)
    if p.suffix.lower() in (".yaml", ".yml"):
        try:
            import yaml  # optional: without it the dependency-free miniyaml reads the documented subset
        except ImportError:
            try:
                import miniyaml
            except ImportError:  # python -I keeps the script folder off sys.path
                sys.path.insert(0, str(Path(__file__).resolve().parent))
                import miniyaml
            return miniyaml.load(p) or {}
        return yaml.safe_load(p.read_text(encoding="utf-8")) or {}
    return json.loads(p.read_text(encoding="utf-8"))


def _leaves(node, path=""):
    """Yield (dotted path, non-null scalar) for every explicit leaf of the answers tree."""
    if isinstance(node, dict):
        for k, v in node.items():
            yield from _leaves(v, f"{path}.{k}" if path else str(k))
    elif node is not None:
        yield path, node


def _forms(v):
    """Normalized spellings a form may show for one answer value (booleans read Yes/No)."""
    if isinstance(v, bool):
        return {"yes", "true"} if v else {"no", "false"}
    return {norm(v)}


def explicit_values(answers):
    """{normalized value -> [dotted keys]} for non-null, non-boolean answers leaves (a boolean matches only through its own key)."""
    out = {}
    for path, v in _leaves(answers or {}):
        if isinstance(v, bool):
            continue
        for f in _forms(v):
            out.setdefault(f, []).append(path)
    city = _answer_for(answers or {}, "contact.city")   # composed city+state is one traceable value (mapper emits it whole)
    state = _answer_for(answers or {}, "contact.state")
    if isinstance(city, str) and isinstance(state, str) and city.strip() and state.strip():
        out.setdefault(norm(f"{city.strip()}, {state.strip()}"), []).append("contact.city_state")
    return out


def _field_text(f):
    """Label, name and option texts together: a question may only be named in one of them."""
    parts = [f.get("label", ""), f.get("name", "")]
    for o in f.get("options") or []:
        parts += [o.get(k, "") for k in ("label", "text", "value", "name")] if isinstance(o, dict) else [o]
    return " ".join(str(p) for p in parts if p is not None)


def gated_categories(text, categories):
    """Every listed gated category whose keywords appear in `text`, in the order gates.json lists them."""
    low = str(text).casefold()
    return [c for c in categories
            if (c in GATED_KEYWORDS and re.search(GATED_KEYWORDS[c], str(text), re.I))
            or any(cat == c and kw in low for cat, kw in EXTRA_KEYWORDS)]


def gated_category(label, categories):
    return next(iter(gated_categories(label, categories)), None)


def _answer_for(answers, key):
    node = answers
    for part in key.split("."):
        if not isinstance(node, dict) or part not in node:
            return None
        node = node[part]
    return node


def _key_in_namespace(key, cats):
    """True when `key` lies under the answers namespace of one of the field's gated categories."""
    return any(key == ns or str(key).startswith(ns + ".") for ns in (ANSWER_NAMESPACE.get(c) for c in cats) if ns)


def _explicit(v):
    return v is not None and not isinstance(v, (dict, list)) and str(v).strip() != ""


def validate(fields, answers, gates, resume_text=None):
    cats = [g["category"] if isinstance(g, dict) else str(g) for g in (gates or {}).get("gatedQuestions", [])]
    known = explicit_values(answers)
    policy = _answer_for(answers or {}, "eeo.policy")
    results = []
    for f in fields:
        label, value, src = f.get("label", ""), f.get("value"), f.get("source")
        empty = value is None or str(value).strip() == ""
        hits = gated_categories(_field_text(f), cats)
        cat = hits[0] if hits else None
        key = f.get("answer_key")
        attest = "legal-attestation" in hits
        if empty:
            ok, why = (False, "attestation-needs-human" if attest else f"needs-answer:{cat}" if cat else "missing-required") if f.get("required") else (True, "optional-empty")
        elif attest:  # never from the answers file: an attestation or signature is a person's to do
            ok, why = False, "attestation-needs-human"
        elif src not in SOURCES:
            ok, why = False, f"untraceable-source:{src}"
        elif cat:  # gated: only the category's own answers entry can answer it
            want = _answer_for(answers or {}, key) if isinstance(key, str) and _key_in_namespace(key, hits) else None
            decline = ("demographics" in hits and _explicit(policy)
                       and norm(value).startswith(("decline", "prefer not", "i don't wish", "i do not wish")))
            if _explicit(want):
                ok = norm(value) in _forms(want)
                why = "ok" if ok else "value-not-in-answers"
            else:
                ok = decline
                why = "ok" if ok else f"needs-answer:{cat}"
        elif key:  # the filler named the answers entry: that entry, and only it, must match (by design, even for source=resume: see ResumeUncheckedTest)
            want = _answer_for(answers or {}, key)
            ok = _explicit(want) and norm(value) in _forms(want)
            why = "ok" if ok else "value-not-in-answers"
        elif src == "resume":
            ok = resume_text is None or re.search(r"(?<!\w)" + re.escape(norm(value)) + r"(?!\w)", norm(resume_text)) is not None
            why = ("resume-unchecked" if resume_text is None else "ok") if ok else "value-not-in-resume"
        elif src == "custom" and str(f.get("type") or "").lower() == "textarea" and len(str(value)) > 40:
            # Long free text (a cover note) is new prose by design: no answers leaf can hold it and lanes
            # cannot write answers.yaml. Its truthfulness gate is claims_check on the staged cover-note.md
            # (enforced at mark_queued), not this trace. Short custom answers still must trace above.
            ok, why = True, "ok-custom-free-text"
        else:
            ok = norm(value) in known
            why = "ok" if ok else "value-not-in-answers"
        results.append({"label": label, "result": "PASS" if ok else "FAIL", "reason": why})
    failed = [r for r in results if r["result"] == "FAIL"]
    needs = sorted({r["reason"].split(":", 1)[1] for r in failed if r["reason"].startswith("needs-answer:")})
    return {"form_hash": form_hash(fields), "overall": "FAIL" if failed else "PASS",
            "fields": results, "needs_human": bool(failed), "needs": needs}


def main(argv=None):
    p = argparse.ArgumentParser(prog="validator.py")
    p.add_argument("--snapshot", required=True)
    p.add_argument("--answers", required=True)
    p.add_argument("--gates", required=True)
    p.add_argument("--resume")
    try:
        a = p.parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    try:
        snap = json.loads(Path(a.snapshot).read_text(encoding="utf-8"))
        fields = snap["fields"] if isinstance(snap, dict) else snap
        resume = Path(a.resume).read_text(encoding="utf-8") if a.resume else None
        out = validate(fields, load_answers(a.answers), load_gates(a.gates), resume)
    except (RuntimeError, ValueError, OSError, KeyError) as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return 2
    print(json.dumps(out))
    return 0 if out["overall"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
