#!/usr/bin/env python3
"""Deterministic field mapper: a label-regex table fills standard fields from answers.

The model then sees only the unmapped remainder. A field is mapped only when its answers
entry is present and non-null; otherwise it stays unmapped (never guessed).
Usage: python field_mapper.py --snapshot form.json --answers answers.yaml     -> JSON {mapped, unmapped}
"""
import argparse
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from validator import _answer_for, load_answers  # noqa: E402

# (label regex, answers key). First match wins, so the specific rows come first.
TABLE = [
    (r"first\s*name|given\s*name|forename", "contact.first"),
    (r"last\s*name|family\s*name|surname", "contact.last"),
    (r"e-?mail", "contact.email"),
    (r"phone|mobile|telephone", "contact.phone"),
    (r"linked\s*in", "links.linkedin"),
    (r"git\s*hub", "links.github"),
    (r"\bcity\b.*\bstate\b|\bstate\b.*\bcity\b|location\s*\(\s*city", "contact.city_state"),
    (r"\bcity\b|town", "contact.city"),
    (r"start\s*date|available\s+to\s+start|earliest\s+start|when\s+can\s+you\s+start", "availability.start_date"),
]


def map_fields(fields, answers):
    mapped, unmapped = [], []
    for f in fields:
        key = next((k for rx, k in TABLE if re.search(rx, str(f.get("label", "")), re.I)), None)
        if key == "contact.city_state":  # composed from two answers leaves; validator traces it via explicit_values
            city = _answer_for(answers or {}, "contact.city")
            state = _answer_for(answers or {}, "contact.state")
            if isinstance(city, str) and isinstance(state, str) and city.strip() and state.strip():
                mapped.append({**f, "value": f"{city.strip()}, {state.strip()}", "source": "answers", "answer_key": None})
            else:
                unmapped.append(f)
            continue
        val = _answer_for(answers or {}, key) if key else None
        if val is None or isinstance(val, (dict, list)):
            unmapped.append(f)
        else:
            mapped.append({**f, "value": val, "source": "answers", "answer_key": key})
    return {"mapped": mapped, "unmapped": unmapped}


def main(argv=None):
    p = argparse.ArgumentParser(prog="field_mapper.py")
    p.add_argument("--snapshot", required=True)
    p.add_argument("--answers", required=True)
    try:
        a = p.parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    try:
        snap = json.loads(Path(a.snapshot).read_text(encoding="utf-8"))
        out = map_fields(snap["fields"] if isinstance(snap, dict) else snap, load_answers(a.answers))
    except (RuntimeError, ValueError, OSError, KeyError) as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return 2
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
