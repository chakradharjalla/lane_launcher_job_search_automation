#!/usr/bin/env python3
"""Build the submit packet that the submitter reads: one file, one job, one pinned form.

The lane fills and validates an application in a browser, saves the filled form as a snapshot, and then
runs this tool. It writes

    <home>/staging/<job id>/submit-packet.json

holding the job id, the pinned form hash, the page URL, the company and title, the filled field list and
the files to upload. The submitter (engine/submitter/greenhouse_submitter.py) refuses to run unless the
packet hashes to the form hash the door pinned, so a packet is a deterministic record of what was
validated; it never carries a decision of its own.

Usage:
  python build_packet.py --home <home> --job <id> --snapshot filled.json --url <page url> \
      [--company <name>] [--title <title>] [--resume <path>] [--expect-form-hash <hash>]

Snapshot shape: a JSON list, or an object with "fields", of
  {label, name, type, required, value, source[, answer_key][, options]}
and a file field's value is the path to upload (or pass --resume when there is exactly one file field).

Exit: 0 packet written, 1 refused with a reason, 2 usage or an unreadable file. Nothing is submitted.
"""
import argparse
import json
import os
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "submitter"))
import validator  # noqa: E402
import ledger  # noqa: E402
import greenhouse_submitter as gh  # noqa: E402

BUILDER = "build-packet/1.0"
JOB_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]*")
FORM_HASH_RE = re.compile(r"[0-9a-f]{8,64}")
ATS_HOSTS = ("job-boards.greenhouse.io", "boards.greenhouse.io", "jobs.lever.co", "jobs.ashbyhq.com")
PRE_SUBMIT_STATUSES = ("queued", "filled", "validated")


class Refused(Exception):
    """The snapshot or the job is not fit to build a packet from."""


def home_dir():
    return Path(os.environ.get("JOBPILOT_HOME") or Path.home() / ".jobpilot")


def packet_path(home, job_id):
    return Path(home) / "staging" / job_id.replace(":", "_") / "submit-packet.json"


def _host(url):
    try:
        u = urlsplit(url or "")
        return (u.hostname or "").lower().rstrip("."), u.scheme, u.port
    except ValueError:
        return "", "", None


def allowed_url(url):
    """https on an ATS application host (Greenhouse, Lever, Ashby), or loopback only when the test switch is on."""
    host, scheme, port = _host(url)
    if scheme != "https" or port not in (None, 443) or "@" in (url or ""):
        return False
    if host in ATS_HOSTS:
        return True
    return os.environ.get("JOBPILOT_SUBMITTER_TEST_LOCAL") == "1" and host in ("127.0.0.1", "::1", "localhost")


def _inside(path, folder):
    try:
        path.relative_to(folder)
        return True
    except ValueError:
        return False


def _fields_from(snapshot):
    fields = snapshot.get("fields") if isinstance(snapshot, dict) else snapshot
    if not isinstance(fields, list) or not fields:
        raise Refused("the snapshot has no field list")
    out = []
    for f in fields:
        if not isinstance(f, dict):
            raise Refused("the snapshot field list holds something that is not an object")
        name = str(f.get("name") or "").strip()
        if not name:
            raise Refused("a field has no name, so the submitter could not fill it")
        out.append({k: f[k] for k in ("label", "name", "type", "required", "value", "source", "answer_key", "options")
                    if k in f})
    return out


def build(home, job_id, snapshot, url, company="", title="", resume="", expect_form_hash="", conn=None):
    """Return (packet, path). Raises Refused. The caller decides what to do with the file."""
    home = Path(home)
    if not JOB_ID_RE.fullmatch(job_id or ""):
        raise Refused("the job id is not in the allowed form")
    given = url
    url = gh.form_url(job_id, url)   # a Greenhouse job is filled on its board's embed form, which is the form itself
    if not allowed_url(url):
        raise Refused("the URL is not an allowed ATS https page")
    fields = _fields_from(snapshot)
    for f in fields:
        if str(f.get("type") or "").lower() == "file":
            continue  # a file input's value is a path resolved below, or --resume when there is one file field
        required = bool(f.get("required"))
        value = f.get("value")
        if required and (value is None or str(value).strip() == ""):
            raise Refused(f"required field {f.get('label') or f.get('name')} has no value (validate the form first)")
        if required and not f.get("source"):
            raise Refused(f"required field {f.get('label') or f.get('name')} has no source, so nobody can trace it")

    hash_ = validator.form_hash(fields)
    if expect_form_hash and hash_ != expect_form_hash:
        raise Refused("the snapshot does not hash to the form hash you passed (form-changed)")

    files = {}
    file_fields = [f for f in fields if str(f.get("type") or "").lower() == "file"]
    for f in file_fields:
        name = f["name"]
        raw = f.get("value") or (resume if len(file_fields) == 1 else "")
        if not raw:
            raise Refused(f"the file field {name} names no file to upload")
        fp = Path(str(raw)).expanduser()
        if not fp.is_absolute():
            fp = home / fp
        if not fp.is_file():
            raise Refused(f"the file field {name} names a file that does not exist")
        resolved = fp.resolve()
        if not _inside(resolved, home.resolve()):
            raise Refused(f"the file field {name} is outside the private home folder")
        files[name] = str(resolved)

    if conn is not None:
        row = conn.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
        if row is None:
            raise Refused("the job is not in the ledger")
        if not row["url"] or ledger.normalize_url(given) not in (ledger.normalize_url(row["url"]), gh.form_url(job_id, row["url"])):
            raise Refused("the URL is not the ledger's URL for this job")
        if row["status"] not in PRE_SUBMIT_STATUSES:
            raise Refused(f"the job is {row['status']}, not queued, filled or validated")
        url = gh.form_url(job_id, row["url"])  # the ledger's posting, on the page the form actually lives on

    packet = {
        "builder": BUILDER,
        "built_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "job_id": job_id,
        "form_hash": hash_,
        "url": url,
        "company": company,
        "title": title,
        "fields": fields,
        "files": files,
    }
    return packet, packet_path(home, job_id)


def write_packet(packet, path):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(packet, indent=2) + "\n", encoding="utf-8", newline="\n")
    os.replace(tmp, path)
    return path


def main(argv=None):
    p = argparse.ArgumentParser(prog="build_packet.py")
    p.add_argument("--home", default=str(home_dir()))
    p.add_argument("--job", required=True)
    p.add_argument("--snapshot", required=True)
    p.add_argument("--url", required=True)
    p.add_argument("--company", default="")
    p.add_argument("--title", default="")
    p.add_argument("--resume", default="")
    p.add_argument("--expect-form-hash", default="")
    try:
        a = p.parse_args(argv)
    except SystemExit:
        return 2
    try:
        snap = json.loads(Path(a.snapshot).read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        print(json.dumps({"ok": False, "error": f"unreadable snapshot ({type(e).__name__})"}))
        return 2
    try:
        packet, path = build(a.home, a.job, snap, a.url, a.company, a.title, a.resume, a.expect_form_hash)
    except Refused as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return 1
    write_packet(packet, path)
    print(json.dumps({"ok": True, "packet": str(path), "form_hash": packet["form_hash"],
                      "fields": len(packet["fields"]), "files": sorted(packet["files"])}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
