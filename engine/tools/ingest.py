#!/usr/bin/env python3
"""Posting screen for the ingest path (ledger_mcp add_job and ats_discover). Standard library only.

screen_posting(conn, job_id, fields) -> {"cleaned": fields with every string sanitized, "findings": [{"rule", "severity"}]}
It scans title, company, location, description and url with injection_scan and never returns an excerpt of the text.
A high finding quarantines the job: status needs-human (never a door-only one) with the rule names as the reason, plus an
event. A medium finding only adds an event. A value that is not a string is left alone; nothing here raises on odd input,
and a scanner crash counts as a high finding (fail closed). The job row must already exist.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import injection_scan  # noqa: E402
import ledger  # noqa: E402

SCANNED = ("title", "company", "location", "description", "url")
MAX_NAMES = 5


def _scan(text):
    try:
        return injection_scan.scan(text)
    except Exception:  # noqa: BLE001 - a text the scanner cannot read is not trusted
        return [{"rule": "scan-error", "severity": "high"}]


def screen_posting(conn, job_id, fields):
    fields = fields if isinstance(fields, dict) else {}
    cleaned = {k: injection_scan.sanitize(v) if isinstance(v, str) else v for k, v in fields.items()}
    seen = {}
    for k in SCANNED:
        if isinstance(fields.get(k), str):
            seen.update({(f["rule"], f["severity"]): None for f in _scan(fields[k])})
    findings = [{"rule": r, "severity": s} for r, s in seen]
    high = [r for r, s in seen if s == "high"]
    names = ", ".join(list(dict.fromkeys(high or [r for r, _ in seen]))[:MAX_NAMES])
    if high:
        ledger.set_status(conn, job_id, "needs-human", "injection-suspect: " + names)
        ledger.add_event(conn, "ingest", "injection-suspect:" + job_id, names)
    elif findings:
        ledger.add_event(conn, "ingest", "injection-notice:" + job_id, names)
    return {"cleaned": cleaned, "findings": findings}
