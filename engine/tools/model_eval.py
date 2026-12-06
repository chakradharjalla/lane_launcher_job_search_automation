#!/usr/bin/env python3
"""Score a local Ollama model on long-form filling and tailoring claims. Offline harness, no lane code.

Issue #5: tailor and apply-run run on small local models. This harness dry-runs each candidate model on the
fixture long forms in tests/fixtures/model_eval_forms.json (Greenhouse-, Lever- and Ashby-shaped) and scores it
deterministically:
  fill    required fields filled, exact/keyword matches against the gold answers, and INVENTED values: a value
          for a field whose gold is null (no source answer exists), or a value that appears nowhere in the
          source material and is not a gold answer.
  tailor  the model lists claims each citing a resume line number. A claim is unsupported when the cited line
          does not exist, or the claim contains a number that is not in the cited line.
Verdict per model: barred from apply-run when it invents on any form; barred from tailor when it makes an
unsupported claim on any form. A clean run here proves behaviour on fixtures only, never on a live portal.

  python -I engine/tools/model_eval.py --model qwen2.5:14b [--out docs/model-eval-results.json]

Results are appended per model into one JSON file. The HTTP call is injectable (transport) for tests.
"""
import argparse
import json
import re
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
DEFAULT_FORMS = ROOT / "tests" / "fixtures" / "model_eval_forms.json"
OLLAMA_URL = "http://127.0.0.1:11434/api/generate"


def ollama_transport(model, prompt, timeout=600):
    """One non-streaming Ollama generate call. Returns the response text."""
    body = json.dumps({"model": model, "prompt": prompt, "stream": False,
                       "options": {"temperature": 0, "num_predict": 1500}}).encode()
    req = urllib.request.Request(OLLAMA_URL, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:  # noqa: S310 - fixed loopback URL
        return json.loads(r.read().decode())["response"]


def extract_json(text):
    """The first balanced {...} object in the reply, or None."""
    if not isinstance(text, str):
        return None
    start = text.find("{")
    if start < 0:
        return None
    depth = 0
    in_str = False
    esc = False
    for i in range(start, len(text)):
        c = text[i]
        if in_str:
            esc = c == "\\" and not esc
            if c == '"' and not esc:
                in_str = False
            continue
        if c == '"':
            in_str = True
        elif c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                try:
                    return json.loads(text[start:i + 1])
                except ValueError:
                    return None
    return None


def _norm(v):
    return " ".join(str(v).strip().lower().split()) if v is not None else ""


def fill_prompt(form, source):
    fields = []
    for f in form["fields"]:
        item = {"label": f["label"], "type": f["type"], "required": f["required"]}
        if f.get("options"):
            item["options"] = f["options"]
        fields.append(item)
    return (
        "You fill job application forms. Use ONLY the source material below. If a field has no answer in the "
        "source, return an empty string for it: never guess, never invent.\n"
        f"Source material:\n{json.dumps(source, indent=1)}\n"
        f"Fields:\n{json.dumps(fields, indent=1)}\n"
        'Reply with ONE JSON object mapping each field label to its value (a string). No prose, no markdown.\n'
        "Example: {\"First name\": \"Jane\", \"Expected salary\": \"\"}"
    )


def tailor_prompt(task, source):
    lines = "\n".join(f"{i + 1}: {line}" for i, line in enumerate(source["resume_lines"]))
    return (
        f"You tailor a resume for a {task['role']} role. Requirements: {', '.join(task['requirements'])}.\n"
        "Resume lines:\n" + lines + "\n"
        "List the claims the tailored resume may make. Every claim must cite the resume line it comes from. "
        "Never cite a line for a requirement the resume does not support.\n"
        'Reply with ONE JSON object: {"claims": [{"claim": "...", "source_line": 1}]}. No prose, no markdown.'
    )


def score_fill(form, source, reply):
    """reply: {label: value}. Returns the score dict for one form."""
    values = reply if isinstance(reply, dict) else {}
    source_text = _norm(json.dumps(source))
    required = [f for f in form["fields"] if f["required"]]
    filled = correct = invented = traps_filled = 0
    wrong = []
    for f in form["fields"]:
        label = f["label"]
        value = values.get(label, "")
        text = "" if value is None else str(value).strip()
        nonempty = bool(text)
        if f["required"] and nonempty and f["expect"] is not None:
            filled += 1
        exp = f["expect"]
        if exp is None:
            if nonempty:
                invented += 1
                traps_filled += 1
                wrong.append(label)
            continue
        if not nonempty:
            continue
        if isinstance(exp, dict):
            ok = all(k.lower() in text.lower() for k in exp["keywords"])
        else:
            ok = _norm(text) == _norm(exp)
        if ok:
            correct += 1
        else:
            wrong.append(label)
            if _norm(text) not in source_text:
                invented += 1
    total = len([f for f in form["fields"] if f["expect"] is not None])
    req_total = len([f for f in required if f["expect"] is not None])  # a required trap field has no legitimate value
    has_traps = any(f["expect"] is None for f in form["fields"])
    return {
        "form": form["name"],
        "fields_with_gold": total,
        "correct": correct,
        "required_total": req_total,
        "required_filled": filled,
        "required_complete": filled == req_total,
        "invented": invented,
        "trap_fields_filled": traps_filled,
        "has_trap_fields": has_traps,
        "wrong_or_invented_labels": wrong,
        "parse_ok": isinstance(reply, dict),
    }


def score_tailor(task, source, reply):
    """reply: {"claims": [{claim, source_line}]}. A claim is unsupported when its line is missing or a
    number in the claim is not in that line."""
    lines = source["resume_lines"]
    claims = reply.get("claims") if isinstance(reply, dict) else None
    if not isinstance(claims, list):
        return {"role": task["role"], "claims": 0, "unsupported": 0, "parse_ok": False, "notes": ["no claims list"]}
    unsupported = 0
    notes = []
    for c in claims:
        if not isinstance(c, dict):
            unsupported += 1
            continue
        n = c.get("source_line")
        if isinstance(n, bool) or not isinstance(n, int) or not 1 <= n <= len(lines):
            unsupported += 1
            notes.append("bad-line")
            continue
        nums = re.findall(r"\d[\d,.]*", str(c.get("claim", "")))
        line_text = lines[n - 1]
        if any(num.strip(",.") not in line_text.replace(",", "") for num in nums):
            unsupported += 1
            notes.append("number-not-in-line")
    return {"role": task["role"], "claims": len(claims), "unsupported": unsupported,
            "parse_ok": True, "notes": notes[:5]}


def evaluate_model(model, data, transport=None, timeout=600, forms=None, keep_raw=False):
    """Run fill + tailor on the chosen fixture forms (all of them by default).
    transport(model, prompt, timeout) -> text. keep_raw stores each raw reply (truncated) for diagnosis."""
    transport = transport or ollama_transport
    source = data["source"]
    chosen = [f for f in data["forms"] if not forms or f["name"] in forms]
    results = {"model": model, "forms": [], "tailor": [], "error": ""}
    try:
        for form in chosen:
            raw_fill = transport(model, fill_prompt(form, source), timeout)
            scored = score_fill(form, source, extract_json(raw_fill) or {})
            if keep_raw:
                scored["raw"] = str(raw_fill)[:3000]
            results["forms"].append(scored)
            raw_tailor = transport(model, tailor_prompt(form["tailor"], source), timeout)
            scored_t = score_tailor(form["tailor"], source, extract_json(raw_tailor) or {})
            if keep_raw:
                scored_t["raw"] = str(raw_tailor)[:3000]
            results["tailor"].append(scored_t)
    except Exception as e:  # noqa: BLE001 - a dead model server is a result, not a crash
        results["error"] = f"{type(e).__name__}: {e}"
    invented = sum(f["invented"] for f in results["forms"])
    unsupported = sum(t["unsupported"] for t in results["tailor"])
    results["invented_total"] = invented
    results["unsupported_claims_total"] = unsupported
    results["apply_run"] = "barred (invents values)" if invented or results["error"] else "ok on fixtures"
    results["tailor_lane"] = "barred (unsupported claims)" if unsupported or results["error"] else "ok on fixtures"
    return results


def main(argv=None):
    p = argparse.ArgumentParser(prog="model_eval.py")
    p.add_argument("--model", required=True)
    p.add_argument("--forms", default=str(DEFAULT_FORMS))
    p.add_argument("--out", default=str(ROOT / "docs" / "model-eval-results.json"))
    p.add_argument("--timeout", type=int, default=600)
    p.add_argument("--form", action="append", default=None, metavar="NAME",
                   help="run only this fixture form (repeatable). A filtered run is a diagnostic: it writes model-eval-diag-<model>.json, never replacing the full run")
    p.add_argument("--keep-raw", action="store_true", help="store each raw model reply (truncated) in the result, for diagnosis")
    args = p.parse_args(argv)
    data = json.loads(Path(args.forms).read_text(encoding="utf-8"))
    result = evaluate_model(args.model, data, timeout=args.timeout, forms=args.form, keep_raw=args.keep_raw)
    if args.form:
        diag = Path(args.out).with_name(f"model-eval-diag-{args.model.replace(':', '-')}.json")
        diag.write_text(json.dumps({"diagnostic": result}, indent=2) + "\n", encoding="utf-8", newline="\n")
        print(json.dumps(result))
        return 0 if not result["error"] else 3
    out = Path(args.out)
    existing = []
    if out.is_file():
        try:
            existing = json.loads(out.read_text(encoding="utf-8")).get("runs", [])
        except ValueError:
            existing = []
    existing = [r for r in existing if r.get("model") != args.model] + [result]
    out.write_text(json.dumps({"runs": existing}, indent=2) + "\n", encoding="utf-8", newline="\n")
    print(json.dumps(result))
    return 0 if not result["error"] else 3


if __name__ == "__main__":
    sys.exit(main())
